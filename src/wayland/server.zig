//! AZC Wayland display server (libwayland-server).
//!
//! Implements: wl_compositor, wl_surface, wl_region, wl_shm (+pool/buffer),
//! wl_seat (+pointer/keyboard), wl_output, wl_data_device_manager (clipboard),
//! xdg_wm_base (xdg_surface, xdg_toplevel, xdg_popup, xdg_positioner) and
//! zwlr_layer_shell_v1 (zwlr_layer_surface_v1).
//!
//! Client mistakes never crash the compositor: protocol violations are
//! reported with wl_resource_post_error (which disconnects only that client)
//! and all object lifetimes are driven by libwayland destroy listeners.
const std = @import("std");
const c = @import("c");

const Point = struct { x: i32, y: i32 };
const log = @import("../core/log.zig");
const config_mod = @import("../config/config.zig");
const ws_mod = @import("../workspace/workspace.zig");
const window = @import("../window/window.zig");
const backend_mod = @import("../backend/backend.zig");
const software = @import("../renderer/software.zig");
const damage_mod = @import("../renderer/damage.zig");
const keymap_mod = @import("../input/keymap.zig");
const cursor = @import("../renderer/cursor.zig");
const dmabuf_mod = @import("../renderer/dmabuf.zig");
const input_mod = @import("../input/input.zig");
const idle_mod = @import("../power/idle.zig");
const session = @import("../session/session.zig");

pub const Rect = window.Rect;

const Role = enum { none, toplevel, popup, layer, cursor, subsurface_like, subsurface };

pub const Buffer = struct {
    resource: *c.wl_resource,
    server: *Server,
};

pub const Surface = struct {
    server: *Server,
    resource: *c.wl_resource,
    client: *c.wl_client,
    role: Role = .none,
    role_object_alive: bool = false,

    pending_buffer: ?*c.wl_resource = null,
    pending_attached: bool = false,
    buffer: ?*c.wl_resource = null,

    callbacks: std.ArrayList(*c.wl_resource) = .empty,

    pixels: ?[]u8 = null,
    buf_w: i32 = 0,
    buf_h: i32 = 0,
    buffer_scale: i32 = 1,
    pending_buffer_scale: i32 = 1,
    entered_output: bool = false,
    opaque_format: bool = true,
    mapped: bool = false,

    xdg: ?*XdgSurface = null,
    layer: ?*LayerSurface = null,
    popup: ?*Popup = null,

    win_id: window.WindowId = 0,

    /// DMA-BUF backing the current content (null for wl_shm).
    dmabuf: ?*DmaBuf = null,
    /// DMA-BUF wl_buffer currently held by the compositor (released on replace).
    held_buffer: ?*c.wl_resource = null,
    dmabuf_warned: bool = false,
    sub: ?*Subsurface = null,
    children: std.ArrayList(*Subsurface) = .empty,
    /// Number of children stacked below this surface.
    below_count: usize = 0,

    pub fn logicalWidth(self: *const Surface) i32 {
        return @divTrunc(self.buf_w, @max(1, self.buffer_scale));
    }

    pub fn logicalHeight(self: *const Surface) i32 {
        return @divTrunc(self.buf_h, @max(1, self.buffer_scale));
    }

    fn deinit(self: *Surface) void {
        const gpa = self.server.gpa;
        if (self.pixels) |p| gpa.free(p);
        self.callbacks.deinit(gpa);
        self.children.deinit(gpa);
    }
};

pub const Subsurface = struct {
    server: *Server,
    resource: ?*c.wl_resource,
    surface: *Surface,
    parent: *Surface,
    x: i32 = 0,
    y: i32 = 0,
    pending_x: i32 = 0,
    pending_y: i32 = 0,
    sync: bool = true,
    cached: bool = false,
    cached_buffer: ?*c.wl_resource = null,
    cached_attached: bool = false,
    parent_gone: bool = false,
};

pub const DmaBuf = struct {
    server: *Server,
    resource: ?*c.wl_resource = null,
    width: i32,
    height: i32,
    fourcc: u32,
    modifier: u64,
    planes: [4]dmabuf_mod.Plane = @splat(.{}),
    plane_count: u8 = 0,
    refs: u32 = 1,

    fn unref(self: *DmaBuf) void {
        self.refs -= 1;
        if (self.refs == 0) {
            for (self.planes[0..self.plane_count]) |p| {
                if (p.fd >= 0) _ = c.close(p.fd);
            }
            self.server.gpa.destroy(self);
        }
    }

    fn desc(self: *const DmaBuf) dmabuf_mod.ImageDesc {
        return .{ .width = self.width, .height = self.height, .fourcc = self.fourcc, .modifier = self.modifier, .planes = self.planes, .plane_count = self.plane_count };
    }
};

pub const XdgSurface = struct {
    server: *Server,
    resource: *c.wl_resource,
    surface: *Surface,
    configured: bool = false,
    configure_sent: bool = false,
    acked: bool = false,
    toplevel: ?*Toplevel = null,
    popup: ?*Popup = null,
    last_serial: u32 = 0,
    geom: Rect = .{},
};

pub const Toplevel = struct {
    server: *Server,
    resource: *c.wl_resource,
    xdg: *XdgSurface,
    title: [128]u8 = @splat(0),
    app_id: [128]u8 = @splat(0),
    mapped_in_wm: bool = false,
    last_sent: Rect = .{ .w = -1, .h = -1 },
    last_state_bits: u32 = 0xffff_ffff,
    pending_fullscreen: ?bool = null,
    minimized_requested: bool = false,
};

pub const Popup = struct {
    server: *Server,
    resource: *c.wl_resource,
    xdg: *XdgSurface,
    parent: ?*Surface = null,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    configured: bool = false,
};

pub const LayerSurface = struct {
    server: *Server,
    resource: *c.wl_resource,
    surface: *Surface,
    output_index: usize = 0,
    layer: u32 = 0,
    pending_layer: u32 = 0,
    anchor: u32 = 0,
    exclusive_zone: i32 = 0,
    exclusive_edge: u32 = 0,
    margin: [4]i32 = .{ 0, 0, 0, 0 }, // top right bottom left
    desired_w: u32 = 0,
    desired_h: u32 = 0,
    keyboard: u32 = 0,
    configured: bool = false,
    acked: bool = false,
    closed: bool = false,
    rect: Rect = .{},
    last_w: u32 = 0,
    last_h: u32 = 0,
    namespace: [64]u8 = @splat(0),
};

const SeatClient = struct {
    pointers: std.ArrayList(*c.wl_resource) = .empty,
    keyboards: std.ArrayList(*c.wl_resource) = .empty,
};

const DataSource = struct {
    server: *Server,
    resource: *c.wl_resource,
    mimes: std.ArrayList([]u8) = .empty,
};

const DataOffer = struct {
    server: *Server,
    resource: *c.wl_resource,
    source: ?*DataSource,
};

const DataDevice = struct {
    server: *Server,
    resource: *c.wl_resource,
    client: *c.wl_client,
};

const OutputResource = struct {
    resource: *c.wl_resource,
    index: usize,
};

pub const Child = struct {
    pid: c.pid_t,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    display: *c.wl_display,
    loop: *c.wl_event_loop,
    socket_name: [:0]u8,
    cfg: *config_mod.Config,
    backend: *backend_mod.Backend,
    mode: session.Mode,
    wm: ws_mod.Manager,

    surfaces: std.ArrayList(*Surface) = .empty,
    layers: std.ArrayList(*LayerSurface) = .empty,
    popups: std.ArrayList(*Popup) = .empty,
    output_resources: std.ArrayList(OutputResource) = .empty,
    pointers: std.ArrayList(*c.wl_resource) = .empty,
    keyboards: std.ArrayList(*c.wl_resource) = .empty,
    data_devices: std.ArrayList(*DataDevice) = .empty,

    selection: ?*DataSource = null,
    next_window_id: window.WindowId = 1,

    keymap: keymap_mod.Keymap,
    keymap_fd: c_int = -1,
    keymap_size: usize = 0,

    pointer_x: f64 = 0,
    pointer_y: f64 = 0,
    pointer_focus: ?*Surface = null,
    keyboard_focus: ?*Surface = null,
    button_grab: ?*Surface = null,

    damage: damage_mod.DamageTracker = .{},
    placements: std.ArrayList(window.Placement) = .empty,
    needs_render: bool = true,
    running: bool = true,
    frames: u64 = 0,

    children: std.ArrayList(c.pid_t) = .empty,
    shell_pid: ?c.pid_t = null,
    shell_cmd: ?[]u8 = null,
    shell_started_ms: i64 = 0,
    shell_restarts: u32 = 0,
    shell_restart_at_ms: i64 = 0,

    /// Idle tracking and built-in display sleep.
    power: idle_mod.Power = idle_mod.Power.init(0, idle_mod.default_display_sleep_secs),
    idle_notifications: std.ArrayList(*IdleNotification) = .empty,
    output_powers: std.ArrayList(*OutputPower) = .empty,
    idle_inhibitors: std.ArrayList(*IdleInhibitor) = .empty,
    wake_key_pending: bool = false,
    wake_key_was_off: bool = false,

    pub fn create(gpa: std.mem.Allocator, cfg: *config_mod.Config, be: *backend_mod.Backend, mode: session.Mode, socket: ?[]const u8) !*Server {
        const display = c.wl_display_create() orelse return error.DisplayCreateFailed;
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .display = display,
            .loop = c.wl_display_get_event_loop(display).?,
            .socket_name = undefined,
            .cfg = cfg,
            .backend = be,
            .mode = mode,
            .wm = ws_mod.Manager.init(gpa, .{
                .gaps = cfg.gaps,
                .border = cfg.border_width,
                .default_column_width = cfg.default_column_width,
                .workspace_count = cfg.workspace_count,
            }),
            .keymap = try keymap_mod.Keymap.init(gpa, cfg.keyboard_layout, cfg.keyboard_variant, cfg.keyboard_options),
            .power = idle_mod.Power.init(nowNs(), cfg.display_sleep_secs),
        };
        g_server = self;

        // Outputs -> window manager
        var i: usize = 0;
        while (i < be.outputCount()) : (i += 1) {
            const info = be.outputInfo(i);
            try self.wm.addOutput(info.id, info.nameSlice(), info.logicalRect());
        }

        try self.createKeymapFd();

        const d = display;
        _ = c.wl_global_create(d, &c.wl_compositor_interface, 5, self, bindCompositor) orelse return error.GlobalFailed;
        if (c.wl_display_init_shm(d) != 0) return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.wl_seat_interface, 7, self, bindSeat) orelse return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.wl_data_device_manager_interface, 3, self, bindDataDeviceManager) orelse return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.xdg_wm_base_interface, 6, self, bindXdgWmBase) orelse return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.zwlr_layer_shell_v1_interface, 4, self, bindLayerShell) orelse return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.wl_subcompositor_interface, 1, self, bindSubcompositor) orelse return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.zxdg_decoration_manager_v1_interface, 1, self, bindDecorationManager) orelse return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.zwp_linux_dmabuf_v1_interface, 4, self, bindDmabuf) orelse return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.ext_idle_notifier_v1_interface, 2, self, bindIdleNotifier) orelse return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.zwlr_output_power_manager_v1_interface, 1, self, bindOutputPowerManager) orelse return error.GlobalFailed;
        _ = c.wl_global_create(d, &c.zwp_idle_inhibit_manager_v1_interface, 1, self, bindInhibitManager) orelse return error.GlobalFailed;

        if (socket) |name| {
            const z = try gpa.dupeSentinel(u8, name, 0);
            defer gpa.free(z);
            if (c.wl_display_add_socket(d, z.ptr) != 0) {
                log.err("cannot bind Wayland socket '{s}' (already in use or XDG_RUNTIME_DIR not writable)", .{name});
                return error.SocketFailed;
            }
            self.socket_name = try gpa.dupeSentinel(u8, name, 0);
        } else {
            const n = c.wl_display_add_socket_auto(d) orelse {
                log.err("cannot create Wayland socket (check XDG_RUNTIME_DIR)", .{});
                return error.SocketFailed;
            };
            self.socket_name = try gpa.dupeSentinel(u8, std.mem.span(n), 0);
        }
        _ = c.setenv("WAYLAND_DISPLAY", self.socket_name.ptr, 1);
        log.info("Wayland display '{s}' ready ({s} mode)", .{ self.socket_name, mode.name() });
        return self;
    }

    fn createKeymapFd(self: *Server) !void {
        const text = self.keymap.text orelse return error.NoKeymap;
        const fd = @as(c_int, @intCast(std.os.linux.memfd_create("azc-keymap", 1)));
        if (fd < 0) return error.MemfdFailed;
        const size = text.len + 1;
        var written: usize = 0;
        while (written < size) {
            const n = c.write(fd, text.ptr + written, size - written);
            if (n <= 0) return error.MemfdFailed;
            written += @intCast(n);
        }
        self.keymap_fd = fd;
        self.keymap_size = size;
    }

    pub fn destroy(self: *Server) void {
        for (self.children.items) |pid| _ = c.kill(-pid, c.SIGTERM);
        // Destroy clients first so that all resources are released cleanly.
        c.wl_display_destroy_clients(self.display);
        c.wl_display_destroy(self.display);
        self.wm.deinit();
        self.surfaces.deinit(self.gpa);
        self.layers.deinit(self.gpa);
        self.popups.deinit(self.gpa);
        self.output_resources.deinit(self.gpa);
        self.pointers.deinit(self.gpa);
        self.keyboards.deinit(self.gpa);
        self.data_devices.deinit(self.gpa);
        self.placements.deinit(self.gpa);
        self.idle_notifications.deinit(self.gpa);
        self.output_powers.deinit(self.gpa);
        self.idle_inhibitors.deinit(self.gpa);
        if (self.shell_cmd) |sc| self.gpa.free(sc);
        self.children.deinit(self.gpa);
        self.keymap.deinit();
        if (self.keymap_fd >= 0) _ = c.close(self.keymap_fd);
        self.gpa.free(self.socket_name);
        const gpa = self.gpa;
        gpa.destroy(self);
        g_server = null;
    }

    // ---------------------------------------------------------------- utils

    pub fn nowMs() u32 {
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        const ms: u64 = @as(u64, @intCast(ts.tv_sec)) * 1000 + @as(u64, @intCast(ts.tv_nsec)) / 1_000_000;
        return @truncate(ms);
    }

    pub fn spawn(self: *Server, cmd: []const u8) void {
        _ = self.spawnPid(cmd);
    }

    fn spawnPid(self: *Server, cmd: []const u8) ?c.pid_t {
        const z = self.gpa.dupeSentinel(u8, cmd, 0) catch return null;
        defer self.gpa.free(z);
        const pid = c.fork();
        if (pid < 0) {
            log.err("fork failed for '{s}'", .{cmd});
            return null;
        }
        if (pid == 0) {
            _ = c.setsid();
            _ = c.setenv("WAYLAND_DISPLAY", self.socket_name.ptr, 1);
            _ = c.unsetenv("DISPLAY");
            const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", z.ptr };
            _ = c.execvp("/bin/sh", @ptrCast(@constCast(&argv)));
            c._exit(127);
        }
        self.children.append(self.gpa, pid) catch {};
        log.info("spawned '{s}' (pid {d}) on WAYLAND_DISPLAY={s}", .{ cmd, pid, self.socket_name });
        return pid;
    }

    /// Spawn a supervised desktop shell (in --session mode, restarted with
    /// bounded backoff if it exits unexpectedly).
    pub fn spawnShell(self: *Server, cmd: []const u8) void {
        if (self.shell_cmd) |old| self.gpa.free(old);
        self.shell_cmd = self.gpa.dupe(u8, cmd) catch null;
        self.shell_restarts = 0;
        self.shell_restart_at_ms = 0;
        self.shell_pid = self.spawnPid(cmd);
        self.shell_started_ms = monotonicMs();
    }

    /// Startup hardware diagnostics (stderr + /tmp/azc.log).
    pub fn logDiagnostics(self: *Server) void {
        switch (self.backend.*) {
            .headless => |*h| {
                log.info("diag: backend=headless renderer=pixman output {s} {d}x{d}", .{ h.info.nameSlice(), h.info.width, h.info.height });
            },
            .drm => |*d| {
                log.info("diag: DRM device {s}", .{std.mem.sliceTo(&d.drm_path, 0)});
                for (d.outputs[0..d.output_count], 0..) |*o, i| {
                    log.info("diag: output {d}: {s} {d}x{d}", .{ i, o.info.nameSlice(), o.info.width, o.info.height });
                }
                log.info("diag: renderer = {s}", .{if (d.use_gl) "EGL/GLESv2" else "pixman fallback"});
                var keyboards: usize = 0;
                var pointers: usize = 0;
                if (d.input) |*in| {
                    in.dispatch();
                    while (in.nextEvent()) |ev| {
                        defer c.libinput_event_destroy(ev);
                        if (input_mod.classify(ev) != .device_added) continue;
                        const dev = c.libinput_event_get_device(ev);
                        const nm = c.libinput_device_get_name(dev);
                        const name: []const u8 = if (nm != null) std.mem.span(@as([*:0]const u8, @ptrCast(nm))) else "?";
                        const is_kb = c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_KEYBOARD) != 0;
                        const is_ptr = c.libinput_device_has_capability(dev, c.LIBINPUT_DEVICE_CAP_POINTER) != 0;
                        if (is_kb) keyboards += 1;
                        if (is_ptr) pointers += 1;
                        log.info("diag: input device '{s}' keyboard={} pointer={}", .{ name, is_kb, is_ptr });
                    }
                }
                log.info("diag: libinput keyboards={d} pointers={d}", .{ keyboards, pointers });
                if (keyboards == 0) log.warn("diag: no libinput keyboard opened", .{});
                if (pointers == 0) log.warn("diag: no libinput pointer opened", .{});
            },
        }
    }

    /// Session mode: start the AZS desktop shell if it can be found.
    pub fn autostartShell(self: *Server) void {
        var buf: [1024]u8 = undefined;
        var searched: [4096]u8 = undefined;
        var searched_len: usize = 0;
        if (findExecutable("azs", &buf, &searched, &searched_len)) |path| {
            log.info("session: found azs at {s}; auto-starting it", .{path});
            self.spawnShell(path);
        } else {
            log.warn("session: 'azs' not found; searched: {s}", .{searched[0..searched_len]});
            log.warn("session: continuing without the desktop shell (install azs next to azc, e.g. ~/.local/bin/azs, or use --exec)", .{});
        }
    }

    pub fn requestQuit(self: *Server) void {
        self.running = false;
    }

    fn surfaceFromResource(r: ?*c.wl_resource) ?*Surface {
        const res = r orelse return null;
        const data = c.wl_resource_get_user_data(res) orelse return null;
        return @ptrCast(@alignCast(data));
    }

    fn findSurfaceById(self: *Server, id: window.WindowId) ?*Surface {
        for (self.surfaces.items) |s| if (s.win_id == id and s.role == .toplevel) return s;
        return null;
    }

    // ------------------------------------------------------------- rendering

    pub fn scheduleRender(self: *Server) void {
        self.needs_render = true;
    }

    fn outputIndexForLayer(self: *Server, l: *LayerSurface) usize {
        _ = self;
        return l.output_index;
    }

    /// Recompute exclusive zones for each output from mapped layer surfaces.
    fn updateReserved(self: *Server) void {
        var oi: usize = 0;
        while (oi < self.backend.outputCount()) : (oi += 1) {
            var reserved = [4]i32{ 0, 0, 0, 0 };
            for (self.layers.items) |l| {
                if (l.output_index != oi or !l.surface.mapped or l.exclusive_zone <= 0) continue;
                const edge = exclusiveEdge(l) orelse continue;
                const amount = l.exclusive_zone + switch (edge) {
                    0 => l.margin[3],
                    1 => l.margin[0],
                    2 => l.margin[1],
                    else => l.margin[2],
                };
                if (amount > reserved[edge]) reserved[edge] = amount;
            }
            const info = self.backend.outputInfo(oi);
            self.wm.setReserved(info.id, reserved);
        }
    }

    fn layerArea(self: *Server, oi: usize) Rect {
        // Non-exclusive layers (-1) cover the full output; others use the usable area.
        const info = self.backend.outputInfo(oi);
        return .{ .w = info.logicalWidth(), .h = info.logicalHeight() };
    }

    fn arrangeLayer(self: *Server, l: *LayerSurface) void {
        const oi = l.output_index;
        const out = self.layerArea(oi);
        var area = out;
        if (l.exclusive_zone >= 0) {
            if (self.wm.outputIndexById(self.backend.outputInfo(oi).id)) |mi| {
                area = self.wm.outputs.items[mi].usable();
            }
        }
        const bw = l.surface.logicalWidth();
        const bh = l.surface.logicalHeight();
        var w: i32 = @intCast(l.desired_w);
        var h: i32 = @intCast(l.desired_h);
        const a = l.anchor;
        const left = a & anchor_left != 0;
        const right = a & anchor_right != 0;
        const top = a & anchor_top != 0;
        const bottom = a & anchor_bottom != 0;
        if (w == 0) w = if (left and right) area.w - l.margin[3] - l.margin[1] else bw;
        if (h == 0) h = if (top and bottom) area.h - l.margin[0] - l.margin[2] else bh;
        var x: i32 = undefined;
        var y: i32 = undefined;
        if (left and !right) {
            x = area.x + l.margin[3];
        } else if (right and !left) {
            x = area.x + area.w - w - l.margin[1];
        } else {
            x = area.x + @divFloor(area.w - w, 2);
        }
        if (top and !bottom) {
            y = area.y + l.margin[0];
        } else if (bottom and !top) {
            y = area.y + area.h - h - l.margin[2];
        } else {
            y = area.y + @divFloor(area.h - h, 2);
        }
        l.rect = .{ .x = x, .y = y, .w = @max(w, 0), .h = @max(h, 0) };
    }

    fn sendLayerConfigureIfNeeded(self: *Server, l: *LayerSurface) void {
        if (l.closed) return;
        self.arrangeLayer(l);
        const w: u32 = @intCast(@max(l.rect.w, 1));
        const h: u32 = @intCast(@max(l.rect.h, 1));
        if (!l.configured or w != l.last_w or h != l.last_h) {
            const serial = c.wl_display_next_serial(self.display);
            c.zwlr_layer_surface_v1_send_configure(l.resource, serial, w, h);
            l.configured = true;
            l.last_w = w;
            l.last_h = h;
        }
    }

    fn toplevelStates(self: *Server, p: window.Placement, buf: *c.wl_array) void {
        c.wl_array_init(buf);
        var states: [4]u32 = undefined;
        var n: usize = 0;
        if (p.focused and self.mode == .session or p.focused) {
            states[n] = c.XDG_TOPLEVEL_STATE_ACTIVATED;
            n += 1;
        }
        if (p.fullscreen) {
            states[n] = c.XDG_TOPLEVEL_STATE_FULLSCREEN;
            n += 1;
        }
        if (!p.floating and !p.fullscreen) {
            states[n] = c.XDG_TOPLEVEL_STATE_TILED_LEFT;
            n += 1;
            states[n] = c.XDG_TOPLEVEL_STATE_TILED_RIGHT;
            n += 1;
        }
        for (states[0..n]) |s| {
            const slot = c.wl_array_add(buf, @sizeOf(u32)) orelse break;
            const ptr: *u32 = @ptrCast(@alignCast(slot));
            ptr.* = s;
        }
    }

    /// Send xdg_toplevel configure events for changed sizes / focus.
    fn configureToplevels(self: *Server) void {
        var oi: usize = 0;
        while (oi < self.backend.outputCount()) : (oi += 1) {
            self.wm.arrange(oi, &self.placements) catch return;
            for (self.placements.items) |p| {
                const s = self.findSurfaceById(p.id) orelse continue;
                const xdg = s.xdg orelse continue;
                const tl = xdg.toplevel orelse continue;
                var bits: u32 = 0;
                if (p.focused) bits |= 1;
                if (p.fullscreen) bits |= 2;
                if (p.floating) bits |= 4;
                if (tl.last_sent.w == p.content_w and tl.last_sent.h == p.content_h and tl.last_state_bits == bits and xdg.configure_sent) continue;
                var states: c.wl_array = undefined;
                self.toplevelStates(p, &states);
                const w: i32 = if (p.floating and !p.fullscreen) 0 else p.content_w;
                const h: i32 = if (p.floating and !p.fullscreen) 0 else p.content_h;
                c.xdg_toplevel_send_configure(tl.resource, w, h, &states);
                c.wl_array_release(&states);
                const serial = c.wl_display_next_serial(self.display);
                c.xdg_surface_send_configure(xdg.resource, serial);
                xdg.last_serial = serial;
                xdg.configure_sent = true;
                tl.last_sent = .{ .w = p.content_w, .h = p.content_h };
                tl.last_state_bits = bits;
            }
        }
    }

    fn drawSurfaceSoftware(r: *software.SoftwareRenderer, s: *Surface, x: i32, y: i32, w: i32, h: i32) void {
        const px = s.pixels orelse return;
        if (s.buf_w <= 0 or s.buf_h <= 0) return;
        r.blit(.{
            .data = px.ptr,
            .width = s.buf_w,
            .height = s.buf_h,
            .stride = s.buf_w * 4,
            .opaque_format = s.opaque_format,
        }, x, y, if (w > 0) w else s.buf_w, if (h > 0) h else s.buf_h);
    }

    fn drawTreeSoftware(r: *software.SoftwareRenderer, s: *Surface, x: i32, y: i32, w: i32, h: i32) void {
        for (s.children.items) |ch| {
            if (ch.parent_gone or !ch.surface.mapped) continue;
            if (isBelow(s, ch)) drawTreeSoftware(r, ch.surface, x + ch.x, y + ch.y, 0, 0);
        }
        drawSurfaceSoftware(r, s, x, y, w, h);
        for (s.children.items) |ch| {
            if (ch.parent_gone or !ch.surface.mapped) continue;
            if (!isBelow(s, ch)) drawTreeSoftware(r, ch.surface, x + ch.x, y + ch.y, 0, 0);
        }
    }

    fn drawTreeGl(self: *Server, g: *@import("../renderer/gles.zig").GlesRenderer, s: *Surface, x: i32, y: i32, w: i32, h: i32, scale: i32) void {
        const sc = @max(1, scale);
        for (s.children.items) |ch| {
            if (ch.parent_gone or !ch.surface.mapped) continue;
            if (isBelow(s, ch)) self.drawTreeGl(g, ch.surface, x + ch.x, y + ch.y, 0, 0, sc);
        }
        const lw = if (w > 0) w else s.logicalWidth();
        const lh = if (h > 0) h else s.logicalHeight();
        drawSurfaceGl(g, s, x * sc, y * sc, lw * sc, lh * sc);
        for (s.children.items) |ch| {
            if (ch.parent_gone or !ch.surface.mapped) continue;
            if (!isBelow(s, ch)) self.drawTreeGl(g, ch.surface, x + ch.x, y + ch.y, 0, 0, sc);
        }
    }

    fn composeSoftware(self: *Server, r: *software.SoftwareRenderer, oi: usize) void {
        r.clear(self.cfg.background);
        const border = self.cfg.border_width;
        // background layer
        for ([_]u32{ 0, 1 }) |layer_id| {
            for (self.layers.items) |l| {
                if (l.layer != layer_id or l.output_index != oi or !l.surface.mapped) continue;
                self.arrangeLayer(l);
                drawTreeSoftware(r, l.surface, l.rect.x, l.rect.y, l.rect.w, l.rect.h);
            }
        }
        // windows
        self.wm.arrange(oi, &self.placements) catch {};
        for (self.placements.items) |p| {
            if (!p.visible) continue;
            const s = self.findSurfaceById(p.id) orelse continue;
            if (!p.fullscreen and border > 0) {
                const color: u32 = if (p.focused) 0xff89b4fa else 0xff45475a;
                r.fillRect(.{ .x = p.rect.x - border, .y = p.rect.y - border, .w = p.rect.w + 2 * border, .h = p.rect.h + 2 * border }, color);
            }
            if (s.mapped) {
                drawTreeSoftware(r, s, p.rect.x, p.rect.y, p.rect.w, p.rect.h);
            } else {
                r.fillRect(p.rect, 0xff313244);
            }
        }
        // popups (above windows)
        for (self.popups.items) |pp| {
            const s = pp.xdg.surface;
            if (!s.mapped) continue;
            const pos = self.popupPosition(pp);
            drawTreeSoftware(r, s, pos.x, pos.y, s.buf_w, s.buf_h);
        }
        for ([_]u32{ 2, 3 }) |layer_id| {
            for (self.layers.items) |l| {
                if (l.layer != layer_id or l.output_index != oi or !l.surface.mapped) continue;
                self.arrangeLayer(l);
                drawTreeSoftware(r, l.surface, l.rect.x, l.rect.y, l.rect.w, l.rect.h);
            }
        }
        if (oi == 0) cursor.drawSoftware(r, @intFromFloat(self.pointer_x), @intFromFloat(self.pointer_y));
    }

    fn popupPosition(self: *Server, pp: *Popup) Point {
        var base = Rect{};
        if (pp.parent) |parent| {
            if (parent.layer) |l| base = l.rect;
            if (parent.popup) |p2| {
                const b2 = self.popupPosition(p2);
                base = .{ .x = b2.x, .y = b2.y };
            }
        }
        return .{ .x = base.x + pp.x, .y = base.y + pp.y };
    }

    fn sendFrameCallbacks(self: *Server) void {
        const t = nowMs();
        for (self.surfaces.items) |s| {
            // Detach the pending list before firing: wl_resource_destroy()
            // runs callbackDestroyed(), which removes the callback from
            // s.callbacks (orderedRemove poisons the vacated slot with
            // undefined). Iterating the live list while destroying would hand
            // a dangling 0xAA.. pointer to wl_callback_send_done as soon as a
            // surface has two or more pending frame callbacks.
            var pending = s.callbacks;
            s.callbacks = .empty;
            defer pending.deinit(self.gpa);
            for (pending.items) |cb| {
                c.wl_callback_send_done(cb, t);
                c.wl_resource_destroy(cb);
            }
        }
    }

    pub fn render(self: *Server) void {
        switch (self.backend.*) {
            .drm => |*d| if (d.needs_repaint and d.active) {
                d.needs_repaint = false;
                self.needs_render = true;
            },
            else => {},
        }
        if (!self.backend.isDisplayOn()) {
            // Display is off (DPMS): do not render or submit page flips, but
            // keep clients running by completing their frame callbacks.
            self.sendFrameCallbacks();
            c.wl_display_flush_clients(self.display);
            return;
        }
        if (!self.needs_render) return;
        self.needs_render = false;
        self.updateReserved();
        self.configureToplevels();
        for (self.layers.items) |l| self.sendLayerConfigureIfNeeded(l);

        switch (self.backend.*) {
            .headless => |*h| {
                self.composeSoftware(&h.renderer, 0);
                h.present();
            },
            .drm => |*d| {
                if (d.active and !d.anyFlipPending()) {
                    var oi: usize = 0;
                    while (oi < d.output_count) : (oi += 1) {
                        const o = &d.outputs[oi];
                        if (!o.active) continue;
                        if (d.use_gl) {
                            if (d.renderer) |*g| {
                                _ = c.eglMakeCurrent(g.display, o.egl_surface, o.egl_surface, g.context);
                                g.width = o.info.width;
                                g.height = o.info.height;
                                self.composeGl(g, oi);
                                _ = g.swap();
                            }
                        } else if (o.sw) |*sw| {
                            self.composeSoftware(sw, oi);
                        }
                        d.presentOutput(oi);
                    }
                }
            },
        }
        self.frames += 1;
        self.sendFrameCallbacks();
        c.wl_display_flush_clients(self.display);
    }

    fn drawSurfaceGl(g: *@import("../renderer/gles.zig").GlesRenderer, s: *Surface, x: i32, y: i32, w: i32, h: i32) void {
        if (s.pixels == null) {
            const db = s.dmabuf orelse return;
            if (s.buf_w <= 0 or s.buf_h <= 0) return;
            const tex = @import("../renderer/gles.zig").GlesRenderer.createTexture();
            defer @import("../renderer/gles.zig").GlesRenderer.destroyTexture(tex);
            const img = dmabuf_mod.importToTexture(g.display, tex, db.desc()) orelse {
                if (!s.dmabuf_warned) {
                    s.dmabuf_warned = true;
                    log.warn("dmabuf: EGL import failed (format 0x{x}, modifier 0x{x})", .{ db.fourcc, db.modifier });
                }
                return;
            };
            defer dmabuf_mod.destroyImage(g.display, img);
            if (s.opaque_format) c.glDisable(c.GL_BLEND);
            g.drawTexture(tex, x, y, if (w > 0) w else s.buf_w, if (h > 0) h else s.buf_h);
            if (s.opaque_format) c.glEnable(c.GL_BLEND);
            return;
        }
        const px = s.pixels orelse return;
        if (s.buf_w <= 0 or s.buf_h <= 0) return;
        const tex = @import("../renderer/gles.zig").GlesRenderer.createTexture();
        defer @import("../renderer/gles.zig").GlesRenderer.destroyTexture(tex);
        @import("../renderer/gles.zig").GlesRenderer.uploadShm(tex, .{
            .data = px.ptr,
            .width = s.buf_w,
            .height = s.buf_h,
            .stride = s.buf_w * 4,
            .opaque_format = s.opaque_format,
        });
        // XRGB8888 buffers may carry undefined/zero alpha bytes; blending is
        // premultiplied (GL_ONE, GL_ONE_MINUS_SRC_ALPHA), so draw them opaque.
        if (s.opaque_format) c.glDisable(c.GL_BLEND);
        g.drawTexture(tex, x, y, if (w > 0) w else s.buf_w, if (h > 0) h else s.buf_h);
        if (s.opaque_format) c.glEnable(c.GL_BLEND);
    }

    fn composeGl(self: *Server, g: *@import("../renderer/gles.zig").GlesRenderer, oi: usize) void {
        g.begin(self.cfg.background);
        const sc = @max(1, self.backend.outputInfo(oi).scale);
        const border = self.cfg.border_width;
        for ([_]u32{ 0, 1 }) |layer_id| {
            for (self.layers.items) |l| {
                if (l.layer != layer_id or l.output_index != oi or !l.surface.mapped) continue;
                self.arrangeLayer(l);
                self.drawTreeGl(g, l.surface, l.rect.x, l.rect.y, l.rect.w, l.rect.h, sc);
            }
        }
        self.wm.arrange(oi, &self.placements) catch {};
        for (self.placements.items) |p| {
            if (!p.visible) continue;
            const s = self.findSurfaceById(p.id) orelse continue;
            const draw_w = if (p.floating and !p.fullscreen and s.logicalWidth() > 0) s.logicalWidth() else p.rect.w;
            const draw_h = if (p.floating and !p.fullscreen and s.logicalHeight() > 0) s.logicalHeight() else p.rect.h;
            if (!p.fullscreen and border > 0) {
                g.drawRect((p.rect.x - border) * sc, (p.rect.y - border) * sc, (draw_w + 2 * border) * sc, (draw_h + 2 * border) * sc, if (p.focused) 0xff89b4fa else 0xff45475a);
            }
            if (s.mapped) self.drawTreeGl(g, s, p.rect.x, p.rect.y, draw_w, draw_h, sc) else g.drawRect(p.rect.x * sc, p.rect.y * sc, draw_w * sc, draw_h * sc, 0xff313244);
        }
        for (self.popups.items) |pp| {
            const s = pp.xdg.surface;
            if (!s.mapped) continue;
            const pos = self.popupPosition(pp);
            self.drawTreeGl(g, s, pos.x, pos.y, s.logicalWidth(), s.logicalHeight(), sc);
        }
        for ([_]u32{ 2, 3 }) |layer_id| {
            for (self.layers.items) |l| {
                if (l.layer != layer_id or l.output_index != oi or !l.surface.mapped) continue;
                self.arrangeLayer(l);
                self.drawTreeGl(g, l.surface, l.rect.x, l.rect.y, l.rect.w, l.rect.h, sc);
            }
        }
        if (oi == 0) cursor.drawGlScaled(g, @as(i32, @intFromFloat(self.pointer_x)) * sc, @as(i32, @intFromFloat(self.pointer_y)) * sc, sc);
    }

    // ------------------------------------------------------------ focus/input

    fn focusedSurface(self: *Server) ?*Surface {
        // Exclusive layer keyboard focus wins (top/overlay layers).
        var best: ?*LayerSurface = null;
        for (self.layers.items) |l| {
            if (!l.surface.mapped or l.keyboard != 1 or l.layer < 2) continue;
            if (best == null or l.layer >= best.?.layer) best = l;
        }
        if (best) |b| return b.surface;
        if (self.mode == .greeter) {
            // Greeter: prefer an on-demand interactive layer, then any toplevel.
            for (self.layers.items) |l| if (l.surface.mapped and l.keyboard == 2) return l.surface;
        }
        const id = self.wm.focusedWindow() orelse {
            for (self.layers.items) |l| if (l.surface.mapped and l.keyboard == 2) return l.surface;
            return null;
        };
        const s = self.findSurfaceById(id) orelse return null;
        return s;
    }

    fn keyboardOf(res: *c.wl_resource) bool {
        return c.wl_resource_instance_of(res, &c.wl_keyboard_interface, &keyboard_impl) != 0;
    }

    pub fn updateKeyboardFocus(self: *Server) void {
        if (!self.running) return;
        const target = self.focusedSurface();
        if (target == self.keyboard_focus) return;
        const serial = c.wl_display_next_serial(self.display);
        if (self.keyboard_focus) |old| {
            for (self.keyboards.items) |k| {
                if (c.wl_resource_get_client(k) == old.client) c.wl_keyboard_send_leave(k, serial, old.resource);
            }
        }
        self.keyboard_focus = target;
        if (target) |t| {
            var keys: c.wl_array = undefined;
            c.wl_array_init(&keys);
            for (self.keyboards.items) |k| {
                if (c.wl_resource_get_client(k) == t.client) c.wl_keyboard_send_enter(k, serial, t.resource, &keys);
            }
            c.wl_array_release(&keys);
        }
        self.scheduleRender();
    }

    fn sendModifiers(self: *Server, k: *c.wl_resource) void {
        const m = self.keymap.mods();
        c.wl_keyboard_send_modifiers(k, c.wl_display_next_serial(self.display), m.depressed, m.latched, m.locked, m.group);
    }

    pub fn handleKey(self: *Server, evdev_key: u32, pressed: bool) void {
        self.keymap.update(evdev_key, pressed);
        // System keys are handled by the compositor itself, before any binding
        // or client sees them, independent of which surface has keyboard focus.
        const sys = self.keymap.systemAction(evdev_key);
        // A key (and the release of a key) that only woke the display is not
        // delivered to bindings or clients. Ctrl/Alt system keys still work.
        if (self.wake_key_pending and sys == .none) {
            self.wake_key_pending = false;
            const edge: idle_mod.InputEdge = if (pressed) .key_press else .key_release;
            if (idle_mod.absorbWakeInput(&self.power, self.wake_key_was_off, edge, evdev_key)) {
                log.debug("power: absorbed wake key {d}", .{evdev_key});
                return;
            }
        }
        switch (sys) {
            .none => {},
            .switch_vt => |vt| {
                if (pressed) {
                    switch (self.backend.*) {
                        .drm => |*d| d.switchSession(vt),
                        else => log.info("VT switch to tty{d} ignored on headless backend", .{vt}),
                    }
                }
                return;
            },
            .quit => {
                if (pressed) {
                    log.info("Ctrl+Alt+Backspace: emergency quit", .{});
                    self.requestQuit();
                }
                return;
            },
        }
        if (pressed) {
            if (self.keymap.matchBind(self.cfg.binds.items, evdev_key)) |action| {
                self.runAction(action);
                return;
            }
        }
        const t = self.keyboard_focus orelse return;
        const serial = c.wl_display_next_serial(self.display);
        for (self.keyboards.items) |k| {
            if (c.wl_resource_get_client(k) == t.client) {
                c.wl_keyboard_send_key(k, serial, nowMs(), evdev_key, if (pressed) 1 else 0);
                self.sendModifiers(k);
            }
        }
    }

    pub fn runAction(self: *Server, action: config_mod.Action) void {
        switch (action) {
            .spawn => |cmd| self.spawn(cmd),
            .close => {
                if (self.wm.focusedWindow()) |id| {
                    if (self.findSurfaceById(id)) |s| {
                        if (s.xdg) |x| if (x.toplevel) |tl| c.xdg_toplevel_send_close(tl.resource);
                    }
                }
            },
            .quit => self.requestQuit(),
            .focus_left => self.wm.focusDirection(.left),
            .focus_right => self.wm.focusDirection(.right),
            .focus_up => self.wm.focusDirection(.up),
            .focus_down => self.wm.focusDirection(.down),
            .move_left => self.wm.moveDirection(.left),
            .move_right => self.wm.moveDirection(.right),
            .move_up => self.wm.moveDirection(.up),
            .move_down => self.wm.moveDirection(.down),
            .resize_grow => self.wm.resizeFocused(80),
            .resize_shrink => self.wm.resizeFocused(-80),
            .fullscreen => self.wm.toggleFullscreen(),
            .toggle_floating => self.wm.toggleFloating(),
            .workspace_next => self.wm.workspaceNext(),
            .workspace_prev => self.wm.workspacePrev(),
            .workspace => |n| self.wm.switchWorkspace(n),
            .move_to_workspace => |n| self.wm.moveFocusedToWorkspace(n),
            .focus_output_next => self.wm.focusNextOutput(),
        }
        self.scheduleRender();
        self.updateKeyboardFocus();
    }

    const Hit = struct { surface: *Surface, x: i32, y: i32 };

    fn surfaceAt(self: *Server, px: i32, py: i32) ?Hit {
        // top-most first: overlay, top, popups, windows, bottom, background
        var i = self.layers.items.len;
        for ([_]u32{ 3, 2 }) |lid| {
            i = self.layers.items.len;
            while (i > 0) {
                i -= 1;
                const l = self.layers.items[i];
                if (l.layer == lid and l.surface.mapped and l.rect.contains(px, py)) return .{ .surface = l.surface, .x = l.rect.x, .y = l.rect.y };
            }
        }
        i = self.popups.items.len;
        while (i > 0) {
            i -= 1;
            const pp = self.popups.items[i];
            const s = pp.xdg.surface;
            if (!s.mapped) continue;
            const pos = self.popupPosition(pp);
            if ((Rect{ .x = pos.x, .y = pos.y, .w = s.logicalWidth(), .h = s.logicalHeight() }).contains(px, py)) return .{ .surface = s, .x = pos.x, .y = pos.y };
        }
        const oi: usize = 0;
        if (self.wm.windowAt(oi, px, py, &self.placements)) |id| {
            for (self.placements.items) |p| {
                if (p.id == id) {
                    if (self.findSurfaceById(id)) |s| return .{ .surface = s, .x = p.rect.x, .y = p.rect.y };
                }
            }
        }
        for ([_]u32{ 1, 0 }) |lid| {
            i = self.layers.items.len;
            while (i > 0) {
                i -= 1;
                const l = self.layers.items[i];
                if (l.layer == lid and l.surface.mapped and l.rect.contains(px, py)) return .{ .surface = l.surface, .x = l.rect.x, .y = l.rect.y };
            }
        }
        return null;
    }

    fn fixed(v: f64) c.wl_fixed_t {
        return c.wl_fixed_from_double(v);
    }

    pub fn pointerMotion(self: *Server, x: f64, y: f64) void {
        const info = self.backend.outputInfo(0);
        self.pointer_x = cursor.clampCoord(x, info.logicalWidth());
        self.pointer_y = cursor.clampCoord(y, info.logicalHeight());
        self.scheduleRender();
        const px: i32 = @intFromFloat(self.pointer_x);
        const py: i32 = @intFromFloat(self.pointer_y);
        const hit = if (self.button_grab) |g| Hit{ .surface = g, .x = 0, .y = 0 } else self.surfaceAt(px, py);
        const serial = c.wl_display_next_serial(self.display);
        if (hit == null or hit.?.surface != self.pointer_focus) {
            if (self.pointer_focus) |old| {
                for (self.pointers.items) |p| {
                    if (c.wl_resource_get_client(p) == old.client) {
                        c.wl_pointer_send_leave(p, serial, old.resource);
                        if (c.wl_resource_get_version(p) >= 5) c.wl_pointer_send_frame(p);
                    }
                }
            }
            self.pointer_focus = if (hit) |h| h.surface else null;
            if (hit) |h| {
                for (self.pointers.items) |p| {
                    if (c.wl_resource_get_client(p) == h.surface.client) {
                        c.wl_pointer_send_enter(p, serial, h.surface.resource, fixed(self.pointer_x - @as(f64, @floatFromInt(h.x))), fixed(self.pointer_y - @as(f64, @floatFromInt(h.y))));
                        if (c.wl_resource_get_version(p) >= 5) c.wl_pointer_send_frame(p);
                    }
                }
            }
            return;
        }
        if (hit) |h| {
            const origin = self.surfaceOrigin(h.surface);
            for (self.pointers.items) |p| {
                if (c.wl_resource_get_client(p) == h.surface.client) {
                    c.wl_pointer_send_motion(p, nowMs(), fixed(self.pointer_x - @as(f64, @floatFromInt(origin.x))), fixed(self.pointer_y - @as(f64, @floatFromInt(origin.y))));
                    if (c.wl_resource_get_version(p) >= 5) c.wl_pointer_send_frame(p);
                }
            }
        }
    }

    fn surfaceOrigin(self: *Server, s: *Surface) Point {
        if (s.layer) |l| return .{ .x = l.rect.x, .y = l.rect.y };
        if (s.popup) |pp| return self.popupPosition(pp);
        if (s.role == .toplevel) {
            self.wm.arrange(0, &self.placements) catch {};
            for (self.placements.items) |p| if (p.id == s.win_id) return .{ .x = p.rect.x, .y = p.rect.y };
        }
        return .{ .x = 0, .y = 0 };
    }

    pub fn pointerButton(self: *Server, button: u32, pressed: bool) void {
        const px: i32 = @intFromFloat(self.pointer_x);
        const py: i32 = @intFromFloat(self.pointer_y);
        if (pressed) {
            if (self.surfaceAt(px, py)) |h| {
                if (h.surface.role == .toplevel) _ = self.wm.focusWindow(h.surface.win_id);
                self.button_grab = h.surface;
            }
        }
        if (self.pointer_focus) |f| {
            const serial = c.wl_display_next_serial(self.display);
            for (self.pointers.items) |p| {
                if (c.wl_resource_get_client(p) == f.client) {
                    c.wl_pointer_send_button(p, serial, nowMs(), button, if (pressed) 1 else 0);
                    if (c.wl_resource_get_version(p) >= 5) c.wl_pointer_send_frame(p);
                }
            }
        }
        if (!pressed) self.button_grab = null;
        self.updateKeyboardFocus();
        self.scheduleRender();
    }

    pub fn pointerAxis(self: *Server, axis: u32, value: f64) void {
        self.pointerAxisDiscrete(axis, value, 0);
    }

    pub fn pointerAxisDiscrete(self: *Server, axis: u32, value: f64, v120: i32) void {
        const f = self.pointer_focus orelse return;
        for (self.pointers.items) |p| {
            if (c.wl_resource_get_client(p) == f.client) {
                const ver = c.wl_resource_get_version(p);
                if (ver >= 5) c.wl_pointer_send_axis_source(p, c.WL_POINTER_AXIS_SOURCE_WHEEL);
                if (ver >= 8 and v120 != 0) {
                    c.wl_pointer_send_axis_value120(p, axis, v120);
                } else if (ver >= 5 and v120 != 0) {
                    var steps = @divTrunc(v120, 120);
                    if (steps == 0) steps = if (v120 > 0) 1 else -1;
                    c.wl_pointer_send_axis_discrete(p, axis, steps);
                }
                c.wl_pointer_send_axis(p, nowMs(), axis, fixed(value));
                if (ver >= 5) c.wl_pointer_send_frame(p);
            }
        }
    }

    pub fn processInput(self: *Server) void {
        const d = switch (self.backend.*) {
            .drm => |*d| d,
            else => return,
        };
        const in = if (d.input) |*i| i else return;
        in.dispatch();
        while (in.nextEvent()) |ev| {
            defer c.libinput_event_destroy(ev);
            switch (input_mod.classify(ev)) {
                .device_added => {
                    const dev = c.libinput_event_get_device(ev);
                    const name = c.libinput_device_get_name(dev);
                    log.info("input: device added: {s}", .{if (name != null) std.mem.span(@as([*:0]const u8, @ptrCast(name))) else "?"});
                },
                .key => {
                    const k = c.libinput_event_get_keyboard_event(ev);
                    const key = c.libinput_event_keyboard_get_key(k);
                    const pressed = c.libinput_event_keyboard_get_key_state(k) == c.LIBINPUT_KEY_STATE_PRESSED;
                    const was_off = noteActivity(self);
                    self.wake_key_pending = true;
                    self.wake_key_was_off = was_off;
                    self.handleKey(key, pressed);
                    self.wake_key_pending = false;
                },
                .motion => {
                    const p = c.libinput_event_get_pointer_event(ev);
                    const was_off = noteActivity(self);
                    if (!was_off) self.pointerMotion(self.pointer_x + c.libinput_event_pointer_get_dx(p), self.pointer_y + c.libinput_event_pointer_get_dy(p));
                },
                .motion_absolute => {
                    const p = c.libinput_event_get_pointer_event(ev);
                    const info = self.backend.outputInfo(0);
                    const was_off = noteActivity(self);
                    if (!was_off) self.pointerMotion(
                        c.libinput_event_pointer_get_absolute_x_transformed(p, @intCast(info.logicalWidth())),
                        c.libinput_event_pointer_get_absolute_y_transformed(p, @intCast(info.logicalHeight())),
                    );
                },
                .button => {
                    const p = c.libinput_event_get_pointer_event(ev);
                    const pressed = c.libinput_event_pointer_get_button_state(p) == c.LIBINPUT_BUTTON_STATE_PRESSED;
                    const button = c.libinput_event_pointer_get_button(p);
                    const was_off = noteActivity(self);
                    const edge: idle_mod.InputEdge = if (pressed) .button_press else .button_release;
                    if (!idle_mod.absorbWakeInput(&self.power, was_off, edge, button)) self.pointerButton(button, pressed);
                },
                .axis => {
                    const was_off = noteActivity(self);
                    if (was_off) continue;
                    const p = c.libinput_event_get_pointer_event(ev);
                    if (c.libinput_event_pointer_has_axis(p, c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL) != 0) {
                        self.pointerAxisDiscrete(0, c.libinput_event_pointer_get_scroll_value(p, c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL), @intFromFloat(c.libinput_event_pointer_get_scroll_value_v120(p, c.LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL)));
                    }
                    if (c.libinput_event_pointer_has_axis(p, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL) != 0) {
                        self.pointerAxisDiscrete(1, c.libinput_event_pointer_get_scroll_value(p, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL), @intFromFloat(c.libinput_event_pointer_get_scroll_value_v120(p, c.LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL)));
                    }
                },
                else => {},
            }
        }
    }
};

var g_server: ?*Server = null;

const anchor_top: u32 = 1;
const anchor_bottom: u32 = 2;
const anchor_left: u32 = 4;
const anchor_right: u32 = 8;

fn exclusiveEdge(l: *LayerSurface) ?usize {
    if (l.exclusive_edge != 0) {
        return switch (l.exclusive_edge) {
            anchor_left => 0,
            anchor_top => 1,
            anchor_right => 2,
            anchor_bottom => 3,
            else => null,
        };
    }
    const a = l.anchor;
    const horiz = a & (anchor_left | anchor_right);
    const vert = a & (anchor_top | anchor_bottom);
    if (vert == anchor_top and horiz != anchor_left and horiz != anchor_right) return 1;
    if (vert == anchor_bottom and horiz != anchor_left and horiz != anchor_right) return 3;
    if (horiz == anchor_left and vert != anchor_top and vert != anchor_bottom) return 0;
    if (horiz == anchor_right and vert != anchor_top and vert != anchor_bottom) return 2;
    // anchored to one edge only
    if (a == anchor_top) return 1;
    if (a == anchor_bottom) return 3;
    if (a == anchor_left) return 0;
    if (a == anchor_right) return 2;
    return null;
}

fn serverOf(data: ?*anyopaque) *Server {
    return @ptrCast(@alignCast(data.?));
}

fn cast(comptime T: type, data: ?*anyopaque) *T {
    return @ptrCast(@alignCast(data.?));
}

fn removePtr(comptime T: type, list: *std.ArrayList(T), item: T) void {
    for (list.items, 0..) |x, i| {
        if (x == item) {
            _ = list.orderedRemove(i);
            return;
        }
    }
}

// =============================================================== wl_compositor

fn regionDestroy(client: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    _ = client;
    c.wl_resource_destroy(resource);
}
fn regionAdd(_: ?*c.wl_client, _: ?*c.wl_resource, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}
fn regionSubtract(_: ?*c.wl_client, _: ?*c.wl_resource, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}

const region_impl = c.struct_wl_region_interface{
    .destroy = regionDestroy,
    .add = regionAdd,
    .subtract = regionSubtract,
};

fn compositorCreateSurface(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.wl_surface_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const s = server.gpa.create(Surface) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    s.* = .{ .server = server, .resource = res, .client = client.? };
    server.surfaces.append(server.gpa, s) catch {
        server.gpa.destroy(s);
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &surface_impl, s, surfaceDestroyed);
}

fn compositorCreateRegion(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32) callconv(.c) void {
    const res = c.wl_resource_create(client, &c.wl_region_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &region_impl, null, null);
}

const compositor_impl = c.struct_wl_compositor_interface{
    .create_surface = compositorCreateSurface,
    .create_region = compositorCreateRegion,
};

fn bindCompositor(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const res = c.wl_resource_create(client, &c.wl_compositor_interface, @intCast(@min(version, 5)), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &compositor_impl, data, null);
}

// ================================================================== wl_surface

fn surfaceDestroyReq(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}

fn surfaceAttach(_: ?*c.wl_client, resource: ?*c.wl_resource, buffer: ?*c.wl_resource, _: i32, _: i32) callconv(.c) void {
    const s = cast(Surface, c.wl_resource_get_user_data(resource));
    s.pending_buffer = buffer;
    s.pending_attached = true;
}

fn surfaceDamage(_: ?*c.wl_client, _: ?*c.wl_resource, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}
fn surfaceDamageBuffer(_: ?*c.wl_client, _: ?*c.wl_resource, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}

fn callbackDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const s = cast(Surface, c.wl_resource_get_user_data(resource));
    removePtr(*c.wl_resource, &s.callbacks, resource.?);
}

fn surfaceFrame(client: ?*c.wl_client, resource: ?*c.wl_resource, callback: u32) callconv(.c) void {
    const s = cast(Surface, c.wl_resource_get_user_data(resource));
    const cb = c.wl_resource_create(client, &c.wl_callback_interface, 1, callback) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(cb, null, s, callbackDestroyed);
    s.callbacks.append(s.server.gpa, cb) catch {
        c.wl_resource_destroy(cb);
        return;
    };
    s.server.scheduleRender();
}

fn surfaceSetOpaqueRegion(_: ?*c.wl_client, _: ?*c.wl_resource, _: ?*c.wl_resource) callconv(.c) void {}
fn surfaceSetInputRegion(_: ?*c.wl_client, _: ?*c.wl_resource, _: ?*c.wl_resource) callconv(.c) void {}
fn surfaceSetBufferTransform(_: ?*c.wl_client, _: ?*c.wl_resource, _: i32) callconv(.c) void {}
fn surfaceSetBufferScale(_: ?*c.wl_client, resource: ?*c.wl_resource, scale: i32) callconv(.c) void {
    if (scale < 1) {
        c.wl_resource_post_error(resource, c.WL_SURFACE_ERROR_INVALID_SCALE, "buffer scale must be >= 1");
        return;
    }
    const s = cast(Surface, c.wl_resource_get_user_data(resource));
    s.pending_buffer_scale = scale;
}
fn surfaceOffset(_: ?*c.wl_client, _: ?*c.wl_resource, _: i32, _: i32) callconv(.c) void {}

fn releaseBuffer(b: ?*c.wl_resource) void {
    if (b) |buf| {
        if (c.wl_shm_buffer_get(buf) != null or true) c.wl_buffer_send_release(buf);
    }
}

fn copyBuffer(s: *Surface, buf: *c.wl_resource) void {
    const shm = c.wl_shm_buffer_get(buf);
    if (shm == null) {
        if (dmabufFromBuffer(buf)) |db| {
            attachDmabuf(s, db, buf);
            return;
        }
        log.warn("client attached an unknown buffer type; ignored", .{});
        return;
    }
    if (s.dmabuf) |old| {
        old.unref();
        s.dmabuf = null;
    }
    const w = c.wl_shm_buffer_get_width(shm);
    const h = c.wl_shm_buffer_get_height(shm);
    const stride = c.wl_shm_buffer_get_stride(shm);
    const format = c.wl_shm_buffer_get_format(shm);
    if (w <= 0 or h <= 0 or w > 16384 or h > 16384 or stride < w * 4) return;
    const data = c.wl_shm_buffer_get_data(shm) orelse return;
    const size: usize = @intCast(w * h * 4);
    if (s.pixels == null or s.pixels.?.len != size) {
        if (s.pixels) |p| s.server.gpa.free(p);
        s.pixels = s.server.gpa.alloc(u8, size) catch {
            s.pixels = null;
            return;
        };
    }
    c.wl_shm_buffer_begin_access(shm);
    const src: [*]const u8 = @ptrCast(data);
    var y: i32 = 0;
    while (y < h) : (y += 1) {
        const so: usize = @intCast(y * stride);
        const do: usize = @intCast(y * w * 4);
        @memcpy(s.pixels.?[do..][0..@intCast(w * 4)], src[so..][0..@intCast(w * 4)]);
    }
    c.wl_shm_buffer_end_access(shm);
    s.buf_w = w;
    s.buf_h = h;
    s.opaque_format = format == c.WL_SHM_FORMAT_XRGB8888;
}

/// Apply a surface's pending buffer (shared by normal and cached subsurface commits).
fn applyAttached(s: *Surface, attached: bool, new_buf: ?*c.wl_resource) void {
    if (!attached) return;
    if (new_buf) |nb| {
        const is_dma = c.wl_shm_buffer_get(nb) == null and dmabufFromBuffer(nb) != null;
        if (s.held_buffer) |hb| {
            if (hb != nb) c.wl_buffer_send_release(hb);
            s.held_buffer = null;
        }
        copyBuffer(s, nb);
        if (is_dma) {
            // Keep the DMA-BUF until it is replaced: the GPU may still sample it.
            s.held_buffer = nb;
        } else {
            releaseBuffer(nb);
        }
        s.mapped = s.pixels != null or s.dmabuf != null;
    } else {
        if (s.held_buffer) |hb| {
            c.wl_buffer_send_release(hb);
            s.held_buffer = null;
        }
        if (s.dmabuf) |old| {
            old.unref();
            s.dmabuf = null;
        }
        s.mapped = false;
    }
}

fn effectiveSync(sub: *Subsurface) bool {
    var cur: ?*Subsurface = sub;
    while (cur) |ss| {
        if (ss.sync) return true;
        cur = ss.parent.sub;
    }
    return false;
}

/// Apply cached state of synchronized children (recursively) when parent commits.
fn applyCachedChildren(parent: *Surface) void {
    for (parent.children.items) |ch| {
        if (!ch.cached) continue;
        ch.cached = false;
        applyAttached(ch.surface, ch.cached_attached, ch.cached_buffer);
        ch.cached_attached = false;
        ch.cached_buffer = null;
        ch.x = ch.pending_x;
        ch.y = ch.pending_y;
        applyCachedChildren(ch.surface);
    }
}

fn surfaceCommit(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    const s = cast(Surface, c.wl_resource_get_user_data(resource));
    const server = s.server;
    if (s.sub) |sub| {
        if (effectiveSync(sub)) {
            if (s.pending_attached) {
                if (sub.cached_attached and sub.cached_buffer != null and sub.cached_buffer != s.pending_buffer) {
                    // superseded cached buffer: release it
                    c.wl_buffer_send_release(sub.cached_buffer.?);
                }
                sub.cached_attached = true;
                sub.cached_buffer = s.pending_buffer;
                s.pending_attached = false;
                s.pending_buffer = null;
            }
            sub.cached = true;
            server.scheduleRender();
            return;
        }
        sub.x = sub.pending_x;
        sub.y = sub.pending_y;
    }
    s.buffer_scale = s.pending_buffer_scale;
    if (!s.entered_output) sendSurfaceEnter(server, s);
    applyCachedChildren(s);
    if (s.pending_attached) {
        const attached = true;
        const nb = s.pending_buffer;
        s.pending_attached = false;
        s.pending_buffer = null;
        applyAttached(s, attached, nb);
    }
    role_switch: switch (s.role) {
        .toplevel => {
            const xdg = s.xdg orelse break :role_switch;
            const tl = xdg.toplevel orelse break :role_switch;
            if (!xdg.configure_sent) {
                // initial commit: register with the window manager and configure
                if (!tl.mapped_in_wm) {
                    s.win_id = server.next_window_id;
                    server.next_window_id += 1;
                    server.wm.addWindow(s.win_id) catch {};
                    tl.mapped_in_wm = true;
                    if (tl.pending_fullscreen) |fs| server.wm.setFullscreen(s.win_id, fs);
                }
                server.updateReserved();
                server.configureToplevels();
                server.scheduleRender();
                break :role_switch;
            }
            if (!s.mapped and tl.mapped_in_wm) {
                // unmapped: keep managed but invisible
            }
        },
        .popup => {
            const xdg = s.xdg orelse break :role_switch;
            const pp = xdg.popup orelse break :role_switch;
            if (!pp.configured) {
                pp.configured = true;
                c.xdg_popup_send_configure(pp.resource, pp.x, pp.y, @max(pp.w, 1), @max(pp.h, 1));
                c.xdg_surface_send_configure(xdg.resource, c.wl_display_next_serial(server.display));
            }
        },
        .layer => {
            const l = s.layer orelse break :role_switch;
            if (!l.configured) {
                server.updateReserved();
                server.sendLayerConfigureIfNeeded(l);
                break :role_switch;
            }
        },
        else => {},
    }
    server.scheduleRender();
    server.updateKeyboardFocus();
}

const surface_impl = c.struct_wl_surface_interface{
    .destroy = surfaceDestroyReq,
    .attach = surfaceAttach,
    .damage = surfaceDamage,
    .frame = surfaceFrame,
    .set_opaque_region = surfaceSetOpaqueRegion,
    .set_input_region = surfaceSetInputRegion,
    .commit = surfaceCommit,
    .set_buffer_transform = surfaceSetBufferTransform,
    .set_buffer_scale = surfaceSetBufferScale,
    .damage_buffer = surfaceDamageBuffer,
    .offset = surfaceOffset,
};

fn surfaceDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const s = cast(Surface, c.wl_resource_get_user_data(resource));
    const server = s.server;
    if (s.role == .toplevel and s.xdg != null) {
        if (s.xdg.?.toplevel) |tl| {
            if (tl.mapped_in_wm) server.wm.removeWindow(s.win_id);
            tl.mapped_in_wm = false;
        }
    }
    if (server.pointer_focus == s) server.pointer_focus = null;
    if (server.button_grab == s) server.button_grab = null;
    if (server.keyboard_focus == s) server.keyboard_focus = null;
    if (s.held_buffer) |hb| {
        c.wl_buffer_send_release(hb);
        s.held_buffer = null;
    }
    if (s.dmabuf) |db| {
        db.unref();
        s.dmabuf = null;
    }
    if (s.sub) |sub| {
        removeSubsurfaceFromParent(sub);
        if (sub.cached_buffer) |cb2| c.wl_buffer_send_release(cb2);
        sub.surface.sub = null;
        server.gpa.destroy(sub);
        s.sub = null;
    }
    for (s.children.items) |ch| {
        ch.parent_gone = true;
    }
    for (s.callbacks.items) |cb| c.wl_resource_set_destructor(cb, null);
    removePtr(*Surface, &server.surfaces, s);
    s.deinit();
    server.gpa.destroy(s);
    server.scheduleRender();
    server.updateKeyboardFocus();
}

// ====================================================================== wl_shm
// wl_shm (pools and buffers) is provided by libwayland itself via
// wl_display_init_shm(); AZC only reads buffers through wl_shm_buffer_get().

// ===================================================================== wl_seat

fn pointerSetCursor(_: ?*c.wl_client, _: ?*c.wl_resource, _: u32, _: ?*c.wl_resource, _: i32, _: i32) callconv(.c) void {}
fn pointerRelease(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
const pointer_impl = c.struct_wl_pointer_interface{
    .set_cursor = pointerSetCursor,
    .release = pointerRelease,
};
fn pointerDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const server = g_server orelse return;
    removePtr(*c.wl_resource, &server.pointers, resource.?);
}

fn keyboardRelease(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
const keyboard_impl = c.struct_wl_keyboard_interface{ .release = keyboardRelease };
fn keyboardDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const server = g_server orelse return;
    removePtr(*c.wl_resource, &server.keyboards, resource.?);
}

fn touchRelease(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
const touch_impl = c.struct_wl_touch_interface{ .release = touchRelease };

fn seatGetPointer(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.wl_pointer_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &pointer_impl, server, pointerDestroyed);
    server.pointers.append(server.gpa, res) catch {};
}

fn seatGetKeyboard(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const version = c.wl_resource_get_version(resource);
    const res = c.wl_resource_create(client, &c.wl_keyboard_interface, version, id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &keyboard_impl, server, keyboardDestroyed);
    server.keyboards.append(server.gpa, res) catch {};
    if (server.keymap_fd >= 0) {
        c.wl_keyboard_send_keymap(res, c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, server.keymap_fd, @intCast(server.keymap_size));
    }
    if (version >= 4) c.wl_keyboard_send_repeat_info(res, server.cfg.repeat_rate, server.cfg.repeat_delay);
    if (server.keyboard_focus) |f| {
        if (f.client == client.?) {
            var keys: c.wl_array = undefined;
            c.wl_array_init(&keys);
            c.wl_keyboard_send_enter(res, c.wl_display_next_serial(server.display), f.resource, &keys);
            c.wl_array_release(&keys);
        }
    }
}

fn seatGetTouch(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32) callconv(.c) void {
    const res = c.wl_resource_create(client, &c.wl_touch_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &touch_impl, null, null);
}

fn seatReleaseReq(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}

const seat_impl = c.struct_wl_seat_interface{
    .get_pointer = seatGetPointer,
    .get_keyboard = seatGetKeyboard,
    .get_touch = seatGetTouch,
    .release = seatReleaseReq,
};

fn bindSeat(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const v = @min(version, 7);
    const res = c.wl_resource_create(client, &c.wl_seat_interface, @intCast(v), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &seat_impl, data, null);
    c.wl_seat_send_capabilities(res, c.WL_SEAT_CAPABILITY_POINTER | c.WL_SEAT_CAPABILITY_KEYBOARD);
    if (v >= 2) c.wl_seat_send_name(res, "seat0");
}

// =================================================================== wl_output

fn outputRelease(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
const output_impl = c.struct_wl_output_interface{ .release = outputRelease };

fn outputDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const server = g_server orelse return;
    for (server.output_resources.items, 0..) |o, i| {
        if (o.resource == resource.?) {
            _ = server.output_resources.orderedRemove(i);
            return;
        }
    }
}

fn bindOutput(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const server = serverOf(data);
    const v = @min(version, 4);
    const res = c.wl_resource_create(client, &c.wl_output_interface, @intCast(v), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    // The global is shared; each output is a separate global in a full implementation.
    // AZC advertises one wl_output global per output (see createOutputGlobals).
    const index: usize = @intCast(@intFromPtr(data) & 0); // placeholder, replaced below
    _ = index;
    const oi = output_bind_index;
    c.wl_resource_set_implementation(res, &output_impl, server, outputDestroyed);
    server.output_resources.append(server.gpa, .{ .resource = res, .index = oi }) catch {};
    const info = server.backend.outputInfo(@min(oi, server.backend.outputCount() - 1));
    c.wl_output_send_geometry(res, info.x, info.y, info.phys_w, info.phys_h, c.WL_OUTPUT_SUBPIXEL_UNKNOWN, "AZRNOS", info.nameSlice().ptr, c.WL_OUTPUT_TRANSFORM_NORMAL);
    c.wl_output_send_mode(res, c.WL_OUTPUT_MODE_CURRENT | c.WL_OUTPUT_MODE_PREFERRED, info.width, info.height, info.refresh_mhz);
    if (v >= 2) {
        c.wl_output_send_scale(res, info.scale);
    }
    if (v >= 4) {
        c.wl_output_send_name(res, info.nameSlice().ptr);
        c.wl_output_send_description(res, "AZRNOS output");
    }
    if (v >= 2) {
        c.wl_output_send_done(res);
    }
    for (server.surfaces.items) |s| {
        if (s.client == client and !s.entered_output) {
            c.wl_surface_send_enter(s.resource, res);
            s.entered_output = true;
        }
    }
}

var output_bind_index: usize = 0;

// ====================================================== wl_data_device_manager

fn dataSourceOffer(_: ?*c.wl_client, resource: ?*c.wl_resource, mime: [*c]const u8) callconv(.c) void {
    const src = cast(DataSource, c.wl_resource_get_user_data(resource));
    if (mime == null or src.mimes.items.len > 256) return;
    const dup = src.server.gpa.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(mime)))) catch return;
    src.mimes.append(src.server.gpa, dup) catch src.server.gpa.free(dup);
}
fn dataSourceDestroy(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
fn dataSourceSetActions(_: ?*c.wl_client, _: ?*c.wl_resource, _: u32) callconv(.c) void {}
const data_source_impl = c.struct_wl_data_source_interface{
    .offer = dataSourceOffer,
    .destroy = dataSourceDestroy,
    .set_actions = dataSourceSetActions,
};
fn dataSourceDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const src = cast(DataSource, c.wl_resource_get_user_data(resource));
    const server = src.server;
    if (server.selection == src) server.selection = null;
    for (src.mimes.items) |m| server.gpa.free(m);
    src.mimes.deinit(server.gpa);
    server.gpa.destroy(src);
}

fn dataOfferAccept(_: ?*c.wl_client, _: ?*c.wl_resource, _: u32, _: [*c]const u8) callconv(.c) void {}
fn dataOfferReceive(_: ?*c.wl_client, resource: ?*c.wl_resource, mime: [*c]const u8, fd: i32) callconv(.c) void {
    const offer = cast(DataOffer, c.wl_resource_get_user_data(resource));
    if (offer.source) |src| {
        // Ask the source to write into fd; the source closes nothing, we close our copy.
        c.wl_data_source_send_send(src.resource, mime, fd);
    }
    _ = c.close(fd);
}
fn dataOfferDestroy(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
fn dataOfferFinish(_: ?*c.wl_client, _: ?*c.wl_resource) callconv(.c) void {}
fn dataOfferSetActions(_: ?*c.wl_client, _: ?*c.wl_resource, _: u32, _: u32) callconv(.c) void {}
const data_offer_impl = c.struct_wl_data_offer_interface{
    .accept = dataOfferAccept,
    .receive = dataOfferReceive,
    .destroy = dataOfferDestroy,
    .finish = dataOfferFinish,
    .set_actions = dataOfferSetActions,
};
fn dataOfferDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const offer = cast(DataOffer, c.wl_resource_get_user_data(resource));
    offer.server.gpa.destroy(offer);
}

fn sendSelectionTo(server: *Server, dev: *DataDevice) void {
    const version = c.wl_resource_get_version(dev.resource);
    const src = server.selection orelse {
        c.wl_data_device_send_selection(dev.resource, null);
        return;
    };
    const offer_res = c.wl_resource_create(dev.client, &c.wl_data_offer_interface, version, 0) orelse return;
    const offer = server.gpa.create(DataOffer) catch {
        c.wl_resource_destroy(offer_res);
        return;
    };
    offer.* = .{ .server = server, .resource = offer_res, .source = src };
    c.wl_resource_set_implementation(offer_res, &data_offer_impl, offer, dataOfferDestroyed);
    c.wl_data_device_send_data_offer(dev.resource, offer_res);
    for (src.mimes.items) |m| {
        const z = server.gpa.dupeSentinel(u8, m, 0) catch continue;
        defer server.gpa.free(z);
        c.wl_data_offer_send_offer(offer_res, z.ptr);
    }
    c.wl_data_device_send_selection(dev.resource, offer_res);
}

fn dataDeviceStartDrag(_: ?*c.wl_client, _: ?*c.wl_resource, _: ?*c.wl_resource, _: ?*c.wl_resource, _: ?*c.wl_resource, _: u32) callconv(.c) void {
    // Drag and drop is accepted but not yet acted upon.
}

fn dataDeviceSetSelection(_: ?*c.wl_client, resource: ?*c.wl_resource, source: ?*c.wl_resource, _: u32) callconv(.c) void {
    const dev = cast(DataDevice, c.wl_resource_get_user_data(resource));
    const server = dev.server;
    const old = server.selection;
    var new_src: ?*DataSource = null;
    if (source) |s| {
        if (c.wl_resource_instance_of(s, &c.wl_data_source_interface, &data_source_impl) != 0) {
            new_src = cast(DataSource, c.wl_resource_get_user_data(s));
        }
    }
    if (old != null and old != new_src) c.wl_data_source_send_cancelled(old.?.resource);
    server.selection = new_src;
    // Only the focused client receives the selection.
    const focus = server.keyboard_focus;
    for (server.data_devices.items) |d| {
        if (focus != null and d.client == focus.?.client) sendSelectionTo(server, d);
    }
}

fn dataDeviceRelease(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
const data_device_impl = c.struct_wl_data_device_interface{
    .start_drag = dataDeviceStartDrag,
    .set_selection = dataDeviceSetSelection,
    .release = dataDeviceRelease,
};
fn dataDeviceDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const dev = cast(DataDevice, c.wl_resource_get_user_data(resource));
    const server = dev.server;
    removePtr(*DataDevice, &server.data_devices, dev);
    server.gpa.destroy(dev);
}

fn ddmCreateDataSource(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.wl_data_source_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const src = server.gpa.create(DataSource) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    src.* = .{ .server = server, .resource = res };
    c.wl_resource_set_implementation(res, &data_source_impl, src, dataSourceDestroyed);
}

fn ddmGetDataDevice(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, _: ?*c.wl_resource) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.wl_data_device_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const dev = server.gpa.create(DataDevice) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    dev.* = .{ .server = server, .resource = res, .client = client.? };
    c.wl_resource_set_implementation(res, &data_device_impl, dev, dataDeviceDestroyed);
    server.data_devices.append(server.gpa, dev) catch {};
}

const ddm_impl = c.struct_wl_data_device_manager_interface{
    .create_data_source = ddmCreateDataSource,
    .get_data_device = ddmGetDataDevice,
};

fn bindDataDeviceManager(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const res = c.wl_resource_create(client, &c.wl_data_device_manager_interface, @intCast(@min(version, 3)), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &ddm_impl, data, null);
}

// ================================================================= xdg_wm_base

const Positioner = struct {
    w: i32 = 1,
    h: i32 = 1,
    anchor_rect: Rect = .{},
    off_x: i32 = 0,
    off_y: i32 = 0,
};

fn positionerDestroy(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
fn positionerSetSize(_: ?*c.wl_client, resource: ?*c.wl_resource, w: i32, h: i32) callconv(.c) void {
    const p = cast(Positioner, c.wl_resource_get_user_data(resource));
    if (w <= 0 or h <= 0) {
        c.wl_resource_post_error(resource, c.XDG_POSITIONER_ERROR_INVALID_INPUT, "invalid positioner size");
        return;
    }
    p.w = w;
    p.h = h;
}
fn positionerSetAnchorRect(_: ?*c.wl_client, resource: ?*c.wl_resource, x: i32, y: i32, w: i32, h: i32) callconv(.c) void {
    const p = cast(Positioner, c.wl_resource_get_user_data(resource));
    if (w < 0 or h < 0) {
        c.wl_resource_post_error(resource, c.XDG_POSITIONER_ERROR_INVALID_INPUT, "invalid anchor rect");
        return;
    }
    p.anchor_rect = .{ .x = x, .y = y, .w = w, .h = h };
}
fn positionerSetAnchor(_: ?*c.wl_client, _: ?*c.wl_resource, _: u32) callconv(.c) void {}
fn positionerSetGravity(_: ?*c.wl_client, _: ?*c.wl_resource, _: u32) callconv(.c) void {}
fn positionerSetConstraint(_: ?*c.wl_client, _: ?*c.wl_resource, _: u32) callconv(.c) void {}
fn positionerSetOffset(_: ?*c.wl_client, resource: ?*c.wl_resource, x: i32, y: i32) callconv(.c) void {
    const p = cast(Positioner, c.wl_resource_get_user_data(resource));
    p.off_x = x;
    p.off_y = y;
}
fn positionerSetReactive(_: ?*c.wl_client, _: ?*c.wl_resource) callconv(.c) void {}
fn positionerSetParentSize(_: ?*c.wl_client, _: ?*c.wl_resource, _: i32, _: i32) callconv(.c) void {}
fn positionerSetParentConfigure(_: ?*c.wl_client, _: ?*c.wl_resource, _: u32) callconv(.c) void {}

const positioner_impl = c.struct_xdg_positioner_interface{
    .destroy = positionerDestroy,
    .set_size = positionerSetSize,
    .set_anchor_rect = positionerSetAnchorRect,
    .set_anchor = positionerSetAnchor,
    .set_gravity = positionerSetGravity,
    .set_constraint_adjustment = positionerSetConstraint,
    .set_offset = positionerSetOffset,
    .set_reactive = positionerSetReactive,
    .set_parent_size = positionerSetParentSize,
    .set_parent_configure = positionerSetParentConfigure,
};
fn positionerDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const p = cast(Positioner, c.wl_resource_get_user_data(resource));
    if (g_server) |s| s.gpa.destroy(p);
}

fn wmBaseDestroy(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}

fn wmBaseCreatePositioner(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.xdg_positioner_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const p = server.gpa.create(Positioner) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    p.* = .{};
    c.wl_resource_set_implementation(res, &positioner_impl, p, positionerDestroyed);
}

fn wmBaseGetXdgSurface(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, surface_res: ?*c.wl_resource) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const s = Server.surfaceFromResource(surface_res) orelse {
        c.wl_resource_post_error(resource, c.XDG_WM_BASE_ERROR_ROLE, "invalid surface");
        return;
    };
    if (s.role != .none or s.xdg != null) {
        c.wl_resource_post_error(resource, c.XDG_WM_BASE_ERROR_ROLE, "surface already has a role");
        return;
    }
    if (s.mapped) {
        c.wl_resource_post_error(resource, c.XDG_WM_BASE_ERROR_INVALID_SURFACE_STATE, "surface already has a buffer");
        return;
    }
    const res = c.wl_resource_create(client, &c.xdg_surface_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const xdg = server.gpa.create(XdgSurface) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    xdg.* = .{ .server = server, .resource = res, .surface = s };
    s.xdg = xdg;
    s.role = .subsurface_like; // xdg_surface without a role object yet
    s.role_object_alive = true;
    c.wl_resource_set_implementation(res, &xdg_surface_impl, xdg, xdgSurfaceDestroyed);
}

fn wmBasePong(_: ?*c.wl_client, _: ?*c.wl_resource, _: u32) callconv(.c) void {}

const wm_base_impl = c.struct_xdg_wm_base_interface{
    .destroy = wmBaseDestroy,
    .create_positioner = wmBaseCreatePositioner,
    .get_xdg_surface = wmBaseGetXdgSurface,
    .pong = wmBasePong,
};

fn bindXdgWmBase(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const res = c.wl_resource_create(client, &c.xdg_wm_base_interface, @intCast(@min(version, 6)), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &wm_base_impl, data, null);
}

// ================================================================= xdg_surface

fn xdgSurfaceDestroy(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    const xdg = cast(XdgSurface, c.wl_resource_get_user_data(resource));
    if (xdg.toplevel != null or xdg.popup != null) {
        c.wl_resource_post_error(resource, c.XDG_SURFACE_ERROR_DEFUNCT_ROLE_OBJECT, "xdg_surface destroyed before its role object");
        return;
    }
    c.wl_resource_destroy(resource);
}

fn xdgSurfaceGetToplevel(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32) callconv(.c) void {
    const xdg = cast(XdgSurface, c.wl_resource_get_user_data(resource));
    const server = xdg.server;
    if (xdg.toplevel != null or xdg.popup != null) {
        c.wl_resource_post_error(resource, c.XDG_SURFACE_ERROR_ALREADY_CONSTRUCTED, "xdg_surface already has a role object");
        return;
    }
    const res = c.wl_resource_create(client, &c.xdg_toplevel_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const tl = server.gpa.create(Toplevel) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    tl.* = .{ .server = server, .resource = res, .xdg = xdg };
    xdg.toplevel = tl;
    xdg.surface.role = .toplevel;
    c.wl_resource_set_implementation(res, &toplevel_impl, tl, toplevelDestroyed);
}

fn createPopup(client: ?*c.wl_client, xdg: *XdgSurface, id: u32, parent_surface: ?*Surface, positioner_res: ?*c.wl_resource) void {
    const server = xdg.server;
    if (xdg.toplevel != null or xdg.popup != null) {
        c.wl_resource_post_error(xdg.resource, c.XDG_SURFACE_ERROR_ALREADY_CONSTRUCTED, "xdg_surface already has a role object");
        return;
    }
    const res = c.wl_resource_create(client, &c.xdg_popup_interface, c.wl_resource_get_version(xdg.resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const pp = server.gpa.create(Popup) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    pp.* = .{ .server = server, .resource = res, .xdg = xdg, .parent = parent_surface };
    if (positioner_res) |pr| {
        if (c.wl_resource_instance_of(pr, &c.xdg_positioner_interface, &positioner_impl) != 0) {
            const p = cast(Positioner, c.wl_resource_get_user_data(pr));
            pp.x = p.anchor_rect.x + p.anchor_rect.w + p.off_x;
            pp.y = p.anchor_rect.y + p.off_y;
            pp.w = p.w;
            pp.h = p.h;
        }
    }
    xdg.popup = pp;
    xdg.surface.role = .popup;
    xdg.surface.popup = pp;
    server.popups.append(server.gpa, pp) catch {};
    c.wl_resource_set_implementation(res, &popup_impl, pp, popupDestroyed);
}

fn xdgSurfaceGetPopup(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, parent: ?*c.wl_resource, positioner: ?*c.wl_resource) callconv(.c) void {
    const xdg = cast(XdgSurface, c.wl_resource_get_user_data(resource));
    var parent_surface: ?*Surface = null;
    if (parent) |p| {
        if (c.wl_resource_instance_of(p, &c.xdg_surface_interface, &xdg_surface_impl) != 0) {
            parent_surface = cast(XdgSurface, c.wl_resource_get_user_data(p)).surface;
        }
    }
    createPopup(client, xdg, id, parent_surface, positioner);
}

fn xdgSurfaceSetWindowGeometry(_: ?*c.wl_client, resource: ?*c.wl_resource, x: i32, y: i32, w: i32, h: i32) callconv(.c) void {
    const xdg = cast(XdgSurface, c.wl_resource_get_user_data(resource));
    if (w <= 0 or h <= 0) return; // ignore invalid geometry rather than killing the client
    xdg.geom = .{ .x = x, .y = y, .w = w, .h = h };
}

fn xdgSurfaceAckConfigure(_: ?*c.wl_client, resource: ?*c.wl_resource, _: u32) callconv(.c) void {
    const xdg = cast(XdgSurface, c.wl_resource_get_user_data(resource));
    xdg.acked = true;
    xdg.configured = true;
}

const xdg_surface_impl = c.struct_xdg_surface_interface{
    .destroy = xdgSurfaceDestroy,
    .get_toplevel = xdgSurfaceGetToplevel,
    .get_popup = xdgSurfaceGetPopup,
    .set_window_geometry = xdgSurfaceSetWindowGeometry,
    .ack_configure = xdgSurfaceAckConfigure,
};

fn xdgSurfaceDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const xdg = cast(XdgSurface, c.wl_resource_get_user_data(resource));
    const server = xdg.server;
    // The wl_surface may already be destroyed; check it is still alive.
    for (server.surfaces.items) |s| {
        if (s == xdg.surface) {
            s.xdg = null;
            break;
        }
    }
    server.gpa.destroy(xdg);
}

// ================================================================ xdg_toplevel

fn toplevelDestroy(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
fn toplevelSetParent(_: ?*c.wl_client, _: ?*c.wl_resource, _: ?*c.wl_resource) callconv(.c) void {}
fn copyStr(dst: []u8, src: [*c]const u8) void {
    if (src == null) return;
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(src)));
    const n = @min(s.len, dst.len - 1);
    @memcpy(dst[0..n], s[0..n]);
    dst[n] = 0;
}
fn toplevelSetTitle(_: ?*c.wl_client, resource: ?*c.wl_resource, title: [*c]const u8) callconv(.c) void {
    const tl = cast(Toplevel, c.wl_resource_get_user_data(resource));
    copyStr(&tl.title, title);
}
fn toplevelSetAppId(_: ?*c.wl_client, resource: ?*c.wl_resource, app_id: [*c]const u8) callconv(.c) void {
    const tl = cast(Toplevel, c.wl_resource_get_user_data(resource));
    copyStr(&tl.app_id, app_id);
}
fn toplevelShowWindowMenu(_: ?*c.wl_client, _: ?*c.wl_resource, _: ?*c.wl_resource, _: u32, _: i32, _: i32) callconv(.c) void {}
fn toplevelMove(_: ?*c.wl_client, _: ?*c.wl_resource, _: ?*c.wl_resource, _: u32) callconv(.c) void {}
fn toplevelResize(_: ?*c.wl_client, _: ?*c.wl_resource, _: ?*c.wl_resource, _: u32, _: u32) callconv(.c) void {}
fn toplevelSetMaxSize(_: ?*c.wl_client, resource: ?*c.wl_resource, w: i32, h: i32) callconv(.c) void {
    const tl = cast(Toplevel, c.wl_resource_get_user_data(resource));
    const s = tl.xdg.surface;
    if (tl.mapped_in_wm) if (tl.server.wm.windowPtr(s.win_id)) |wp| {
        wp.max_w = @max(w, 0);
        wp.max_h = @max(h, 0);
    };
}
fn toplevelSetMinSize(_: ?*c.wl_client, resource: ?*c.wl_resource, w: i32, h: i32) callconv(.c) void {
    const tl = cast(Toplevel, c.wl_resource_get_user_data(resource));
    const s = tl.xdg.surface;
    if (tl.mapped_in_wm) if (tl.server.wm.windowPtr(s.win_id)) |wp| {
        wp.min_w = @max(w, 0);
        wp.min_h = @max(h, 0);
    };
}
fn toplevelSetMaximized(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    const tl = cast(Toplevel, c.wl_resource_get_user_data(resource));
    tl.last_state_bits = 0xffff_ffff; // force reconfigure
    tl.server.scheduleRender();
}
fn toplevelUnsetMaximized(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    const tl = cast(Toplevel, c.wl_resource_get_user_data(resource));
    tl.last_state_bits = 0xffff_ffff;
    tl.server.scheduleRender();
}
fn toplevelSetFullscreen(_: ?*c.wl_client, resource: ?*c.wl_resource, _: ?*c.wl_resource) callconv(.c) void {
    const tl = cast(Toplevel, c.wl_resource_get_user_data(resource));
    const s = tl.xdg.surface;
    if (tl.mapped_in_wm) tl.server.wm.setFullscreen(s.win_id, true) else tl.pending_fullscreen = true;
    tl.server.scheduleRender();
}
fn toplevelUnsetFullscreen(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    const tl = cast(Toplevel, c.wl_resource_get_user_data(resource));
    const s = tl.xdg.surface;
    if (tl.mapped_in_wm) tl.server.wm.setFullscreen(s.win_id, false) else tl.pending_fullscreen = false;
    tl.server.scheduleRender();
}
fn toplevelSetMinimized(_: ?*c.wl_client, _: ?*c.wl_resource) callconv(.c) void {}

const toplevel_impl = c.struct_xdg_toplevel_interface{
    .destroy = toplevelDestroy,
    .set_parent = toplevelSetParent,
    .set_title = toplevelSetTitle,
    .set_app_id = toplevelSetAppId,
    .show_window_menu = toplevelShowWindowMenu,
    .move = toplevelMove,
    .resize = toplevelResize,
    .set_max_size = toplevelSetMaxSize,
    .set_min_size = toplevelSetMinSize,
    .set_maximized = toplevelSetMaximized,
    .unset_maximized = toplevelUnsetMaximized,
    .set_fullscreen = toplevelSetFullscreen,
    .unset_fullscreen = toplevelUnsetFullscreen,
    .set_minimized = toplevelSetMinimized,
};

fn toplevelDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const tl = cast(Toplevel, c.wl_resource_get_user_data(resource));
    const server = tl.server;
    const s = tl.xdg.surface;
    if (tl.mapped_in_wm) {
        // surface may already be gone; removeWindow is idempotent
        server.wm.removeWindow(s.win_id);
        tl.mapped_in_wm = false;
    }
    tl.xdg.toplevel = null;
    server.gpa.destroy(tl);
    server.scheduleRender();
    server.updateKeyboardFocus();
}

// =================================================================== xdg_popup

fn popupDestroy(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}
fn popupGrab(_: ?*c.wl_client, _: ?*c.wl_resource, _: ?*c.wl_resource, _: u32) callconv(.c) void {}
fn popupReposition(_: ?*c.wl_client, resource: ?*c.wl_resource, positioner: ?*c.wl_resource, token: u32) callconv(.c) void {
    const pp = cast(Popup, c.wl_resource_get_user_data(resource));
    if (positioner) |pr| {
        if (c.wl_resource_instance_of(pr, &c.xdg_positioner_interface, &positioner_impl) != 0) {
            const p = cast(Positioner, c.wl_resource_get_user_data(pr));
            pp.x = p.anchor_rect.x + p.anchor_rect.w + p.off_x;
            pp.y = p.anchor_rect.y + p.off_y;
            pp.w = p.w;
            pp.h = p.h;
        }
    }
    if (c.wl_resource_get_version(resource) >= 3) c.xdg_popup_send_repositioned(resource, token);
    c.xdg_popup_send_configure(resource, pp.x, pp.y, @max(pp.w, 1), @max(pp.h, 1));
    c.xdg_surface_send_configure(pp.xdg.resource, c.wl_display_next_serial(pp.server.display));
    pp.server.scheduleRender();
}
const popup_impl = c.struct_xdg_popup_interface{
    .destroy = popupDestroy,
    .grab = popupGrab,
    .reposition = popupReposition,
};
fn popupDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const pp = cast(Popup, c.wl_resource_get_user_data(resource));
    const server = pp.server;
    removePtr(*Popup, &server.popups, pp);
    pp.xdg.popup = null;
    for (server.surfaces.items) |s| if (s == pp.xdg.surface) {
        s.popup = null;
    };
    server.gpa.destroy(pp);
    server.scheduleRender();
}

// ======================================================== zwlr_layer_shell_v1

fn layerShellGetLayerSurface(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, surface_res: ?*c.wl_resource, output_res: ?*c.wl_resource, layer: u32, namespace: [*c]const u8) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const s = Server.surfaceFromResource(surface_res) orelse {
        c.wl_resource_post_error(resource, c.ZWLR_LAYER_SHELL_V1_ERROR_ROLE, "invalid surface");
        return;
    };
    if (s.role != .none) {
        c.wl_resource_post_error(resource, c.ZWLR_LAYER_SHELL_V1_ERROR_ROLE, "surface already has a role");
        return;
    }
    if (layer > 3) {
        c.wl_resource_post_error(resource, c.ZWLR_LAYER_SHELL_V1_ERROR_INVALID_LAYER, "invalid layer");
        return;
    }
    var oi: usize = 0;
    if (output_res) |ores| {
        for (server.output_resources.items) |o| if (o.resource == ores) {
            oi = o.index;
        };
    }
    if (oi >= server.backend.outputCount()) oi = 0;
    const res = c.wl_resource_create(client, &c.zwlr_layer_surface_v1_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const l = server.gpa.create(LayerSurface) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    l.* = .{ .server = server, .resource = res, .surface = s, .output_index = oi, .layer = layer, .pending_layer = layer };
    copyStr(&l.namespace, namespace);
    s.role = .layer;
    s.layer = l;
    server.layers.append(server.gpa, l) catch {};
    c.wl_resource_set_implementation(res, &layer_surface_impl, l, layerSurfaceDestroyed);
    log.debug("layer surface created (layer {d})", .{layer});
}

fn layerShellDestroy(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}

const layer_shell_impl = c.struct_zwlr_layer_shell_v1_interface{
    .get_layer_surface = layerShellGetLayerSurface,
    .destroy = layerShellDestroy,
};

fn bindLayerShell(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const res = c.wl_resource_create(client, &c.zwlr_layer_shell_v1_interface, @intCast(@min(version, 4)), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &layer_shell_impl, data, null);
}

fn layerSetSize(_: ?*c.wl_client, resource: ?*c.wl_resource, w: u32, h: u32) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    l.desired_w = @min(w, 16384);
    l.desired_h = @min(h, 16384);
}

fn layerSetAnchor(_: ?*c.wl_client, resource: ?*c.wl_resource, anchor: u32) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    if (anchor & ~@as(u32, 15) != 0) {
        c.wl_resource_post_error(resource, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_ANCHOR, "invalid anchor");
        return;
    }
    l.anchor = anchor;
}

fn layerSetExclusiveZone(_: ?*c.wl_client, resource: ?*c.wl_resource, zone: i32) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    l.exclusive_zone = std.math.clamp(zone, -1, 16384);
    l.server.scheduleRender();
}

fn layerSetMargin(_: ?*c.wl_client, resource: ?*c.wl_resource, top: i32, right: i32, bottom: i32, left: i32) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    l.margin = .{ top, right, bottom, left };
}

fn layerSetKeyboard(_: ?*c.wl_client, resource: ?*c.wl_resource, k: u32) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    const max: u32 = if (c.wl_resource_get_version(resource) >= 4) 2 else 1;
    if (k > max) {
        c.wl_resource_post_error(resource, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_KEYBOARD_INTERACTIVITY, "invalid keyboard interactivity");
        return;
    }
    l.keyboard = k;
    l.server.updateKeyboardFocus();
}

fn layerGetPopup(_: ?*c.wl_client, resource: ?*c.wl_resource, popup: ?*c.wl_resource) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    if (popup == null) return;
    const pr = popup.?;
    if (c.wl_resource_instance_of(pr, &c.xdg_popup_interface, &popup_impl) != 0) {
        const pp = cast(Popup, c.wl_resource_get_user_data(pr));
        pp.parent = l.surface;
    }
}

fn layerAckConfigure(_: ?*c.wl_client, resource: ?*c.wl_resource, _: u32) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    l.acked = true;
}

fn layerDestroyReq(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}

fn layerSetLayer(_: ?*c.wl_client, resource: ?*c.wl_resource, layer: u32) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    if (layer > 3) {
        c.wl_resource_post_error(resource, c.ZWLR_LAYER_SHELL_V1_ERROR_INVALID_LAYER, "invalid layer");
        return;
    }
    l.layer = layer;
    l.server.scheduleRender();
}

fn layerSetExclusiveEdge(_: ?*c.wl_client, resource: ?*c.wl_resource, edge: u32) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    if (edge != 0 and edge != 1 and edge != 2 and edge != 4 and edge != 8) {
        c.wl_resource_post_error(resource, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_EXCLUSIVE_EDGE, "invalid exclusive edge");
        return;
    }
    l.exclusive_edge = edge;
    l.server.scheduleRender();
}

const layer_surface_impl = c.struct_zwlr_layer_surface_v1_interface{
    .set_size = layerSetSize,
    .set_anchor = layerSetAnchor,
    .set_exclusive_zone = layerSetExclusiveZone,
    .set_margin = layerSetMargin,
    .set_keyboard_interactivity = layerSetKeyboard,
    .get_popup = layerGetPopup,
    .ack_configure = layerAckConfigure,
    .destroy = layerDestroyReq,
    .set_layer = layerSetLayer,
    .set_exclusive_edge = layerSetExclusiveEdge,
};

fn layerSurfaceDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const l = cast(LayerSurface, c.wl_resource_get_user_data(resource));
    const server = l.server;
    removePtr(*LayerSurface, &server.layers, l);
    for (server.surfaces.items) |s| {
        if (s == l.surface) {
            s.layer = null;
            s.mapped = false;
        }
    }
    if (server.pointer_focus == l.surface) server.pointer_focus = null;
    if (server.keyboard_focus == l.surface) server.keyboard_focus = null;
    server.gpa.destroy(l);
    server.scheduleRender();
    server.updateKeyboardFocus();
}

// =================================================================== run loop

fn onSignal(_: c_int, data: ?*anyopaque) callconv(.c) c_int {
    const server = serverOf(data);
    log.info("signal received, shutting down", .{});
    server.running = false;
    return 0;
}

fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
    const server = serverOf(data);
    server.running = false;
    return 0;
}

fn onRenderTimer(data: ?*anyopaque) callconv(.c) c_int {
    const server = serverOf(data);
    checkIdle(server);
    server.render();
    _ = c.wl_event_source_timer_update(render_timer, 16);
    return 0;
}

var render_timer: ?*c.wl_event_source = null;

fn onDrmFd(_: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const server = serverOf(data);
    switch (server.backend.*) {
        .drm => |*d| {
            d.handleDrmEvents();
            if (!d.anyFlipPending()) server.scheduleRender();
        },
        else => {},
    }
    return 0;
}

fn onSeatFd(_: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const server = serverOf(data);
    switch (server.backend.*) {
        .drm => |*d| {
            const was_active = d.active;
            d.dispatchSeat();
            if (!was_active and d.active and !server.power.display_on) {
                // Coming back from another VT: the display is lit again.
                server.power.setDisplay(true);
                notifyOutputPower(server);
            }
            if (d.needs_repaint) {
                d.needs_repaint = false;
                server.scheduleRender();
            }
        },
        else => {},
    }
    return 0;
}

fn onInputFd(_: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const server = serverOf(data);
    server.processInput();
    return 0;
}

const max_shell_restarts: u32 = 5;

fn monotonicMs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

fn sendSurfaceEnter(server: *Server, s: *Surface) void {
    for (server.output_resources.items) |o| {
        if (c.wl_resource_get_client(o.resource) == s.client) {
            c.wl_surface_send_enter(s.resource, o.resource);
            s.entered_output = true;
        }
    }
}

pub fn shellRestartBackoffMs(attempt: u32) i64 {
    const shift: u5 = @intCast(@min(attempt, 4));
    return @as(i64, 500) << shift;
}

fn reapChildren(server: *Server) void {
    var i: usize = 0;
    while (i < server.children.items.len) {
        var status: c_int = 0;
        const pid = server.children.items[i];
        const r = std.c.waitpid(pid, &status, c.WNOHANG);
        if (r == pid) {
            const sig = status & 0x7f;
            const code = (status >> 8) & 0xff;
            if (sig != 0) {
                log.warn("child {d} killed by signal {d}", .{ pid, sig });
            } else if (code != 0) {
                log.warn("child {d} exited with code {d}", .{ pid, code });
            } else {
                log.info("child {d} exited cleanly (code 0)", .{pid});
            }
            _ = server.children.orderedRemove(i);
            if (server.shell_pid != null and server.shell_pid.? == pid) {
                server.shell_pid = null;
                const now = monotonicMs();
                if (now - server.shell_started_ms >= 30_000) server.shell_restarts = 0;
                if (server.mode == .session and server.running and server.shell_cmd != null and server.shell_restarts < max_shell_restarts) {
                    const backoff = shellRestartBackoffMs(server.shell_restarts);
                    server.shell_restarts += 1;
                    server.shell_restart_at_ms = now + backoff;
                    log.warn("session: shell exited unexpectedly; scheduling restart {d}/{d} in {d}ms", .{ server.shell_restarts, max_shell_restarts, backoff });
                } else if (server.shell_restarts >= max_shell_restarts) {
                    log.err("session: shell reached max restarts ({d}); not restarting again", .{max_shell_restarts});
                }
            }
        } else i += 1;
    }
}

fn maybeRestartShell(server: *Server) void {
    if (server.shell_pid != null or server.shell_restart_at_ms == 0) return;
    const cmd = server.shell_cmd orelse return;
    const now = monotonicMs();
    if (now < server.shell_restart_at_ms) return;
    server.shell_restart_at_ms = 0;
    log.info("session: restarting shell '{s}' (attempt {d}/{d})", .{ cmd, server.shell_restarts, max_shell_restarts });
    server.shell_pid = server.spawnPid(cmd);
    server.shell_started_ms = now;
}

/// Create one wl_output global per backend output.
pub fn createOutputGlobals(server: *Server) !void {
    var i: usize = 0;
    while (i < server.backend.outputCount()) : (i += 1) {
        const slot = try server.gpa.create(usize);
        slot.* = i;
        _ = c.wl_global_create(server.display, &c.wl_output_interface, 4, slot, bindOutputIndexed) orelse return error.GlobalFailed;
    }
}

fn bindOutputIndexed(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const slot = cast(usize, data);
    output_bind_index = slot.*;
    bindOutput(client, g_server, version, id);
}

pub fn run(server: *Server, exit_after_ms: ?u64) void {
    _ = c.wl_event_loop_add_signal(server.loop, c.SIGTERM, onSignal, server);
    _ = c.wl_event_loop_add_signal(server.loop, c.SIGINT, onSignal, server);
    _ = c.signal(c.SIGPIPE, c.SIG_IGN);

    var exit_timer: ?*c.wl_event_source = null;
    if (exit_after_ms) |ms| {
        exit_timer = c.wl_event_loop_add_timer(server.loop, onTimer, server);
        _ = c.wl_event_source_timer_update(exit_timer, @intCast(@min(ms, std.math.maxInt(c_int))));
    }
    render_timer = c.wl_event_loop_add_timer(server.loop, onRenderTimer, server);
    _ = c.wl_event_source_timer_update(render_timer, 16);

    switch (server.backend.*) {
        .drm => |*d| {
            _ = c.wl_event_loop_add_fd(server.loop, d.drm_fd, c.WL_EVENT_READABLE, onDrmFd, server);
            _ = c.wl_event_loop_add_fd(server.loop, d.seatFd(), c.WL_EVENT_READABLE, onSeatFd, server);
            if (d.input) |*in| _ = c.wl_event_loop_add_fd(server.loop, in.fd(), c.WL_EVENT_READABLE, onInputFd, server);
        },
        else => {},
    }
    {
        const info = server.backend.outputInfo(0);
        server.pointer_x = @floatFromInt(@divFloor(info.logicalWidth(), 2));
        server.pointer_y = @floatFromInt(@divFloor(info.logicalHeight(), 2));
        server.scheduleRender();
    }
    server.logDiagnostics();
    while (server.running) {
        c.wl_display_flush_clients(server.display);
        _ = c.wl_event_loop_dispatch(server.loop, 50);
        reapChildren(server);
        maybeRestartShell(server);
    }
    log.info("shutting down after {d} frames", .{server.frames});
}

test "shellRestartBackoffMs grows exponentially and caps" {
    try std.testing.expectEqual(@as(i64, 500), shellRestartBackoffMs(0));
    try std.testing.expectEqual(@as(i64, 1000), shellRestartBackoffMs(1));
    try std.testing.expectEqual(@as(i64, 2000), shellRestartBackoffMs(2));
    try std.testing.expectEqual(@as(i64, 4000), shellRestartBackoffMs(3));
    try std.testing.expectEqual(@as(i64, 8000), shellRestartBackoffMs(4));
    try std.testing.expectEqual(@as(i64, 8000), shellRestartBackoffMs(9));
}

test {
    _ = @import("../output/output.zig");
    _ = @import("../renderer/software.zig");
    _ = @import("../renderer/damage.zig");
    _ = @import("../input/keymap.zig");
    _ = @import("../renderer/cursor.zig");
    _ = @import("../renderer/egl_config.zig");
    _ = @import("../renderer/dmabuf.zig");
    _ = @import("../session/env.zig");
    _ = @import("../core/cli.zig");
    _ = @import("../power/idle.zig");
    _ = @import("../config/config.zig");
    _ = @import("../workspace/workspace.zig");
}

fn isExecutable(path: [:0]const u8) bool {
    return c.access(path.ptr, c.X_OK) == 0;
}

fn noteSearched(searched: []u8, len: *usize, path: []const u8) void {
    const sep: []const u8 = if (len.* == 0) "" else ", ";
    if (len.* + sep.len + path.len > searched.len) return;
    @memcpy(searched[len.*..][0..sep.len], sep);
    len.* += sep.len;
    @memcpy(searched[len.*..][0..path.len], path);
    len.* += path.len;
}

fn tryCandidate(buf: []u8, searched: []u8, len: *usize, dir: []const u8, name: []const u8) ?[]const u8 {
    const d = if (dir.len > 1 and dir[dir.len - 1] == '/') dir[0 .. dir.len - 1] else dir;
    const p = std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ d, name }, 0) catch return null;
    noteSearched(searched, len, buf[0..p.len]);
    if (isExecutable(p)) return buf[0..p.len];
    return null;
}

pub const SearchDirs = struct {
    /// Directory containing the running azc binary.
    exe_dir: ?[]const u8 = null,
    path: ?[]const u8 = null,
    home: ?[]const u8 = null,
};

/// Directory of the running executable, from /proc/self/exe.
pub fn selfExeDir(buf: []u8) ?[]const u8 {
    var tmp: [1024]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &tmp, tmp.len);
    if (n <= 0) return null;
    const full = tmp[0..@intCast(n)];
    const slash = std.mem.lastIndexOfScalar(u8, full, '/') orelse return null;
    const dir = if (slash == 0) full[0..1] else full[0..slash];
    if (dir.len > buf.len) return null;
    @memcpy(buf[0..dir.len], dir);
    return buf[0..dir.len];
}

/// Search order: directory of the azc binary, PATH, $HOME/.local/bin,
/// /usr/local/bin, /usr/bin. Every candidate is appended to `searched`.
pub fn findExecutableIn(name: []const u8, buf: []u8, dirs: SearchDirs, searched: []u8, searched_len: *usize) ?[]const u8 {
    searched_len.* = 0;
    if (dirs.exe_dir) |d| {
        if (d.len > 0) if (tryCandidate(buf, searched, searched_len, d, name)) |p| return p;
    }
    if (dirs.path) |path| {
        var it = std.mem.splitScalar(u8, path, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            if (tryCandidate(buf, searched, searched_len, dir, name)) |p| return p;
        }
    }
    if (dirs.home) |home| {
        if (home.len > 0) {
            var hb: [1024]u8 = undefined;
            if (std.fmt.bufPrint(&hb, "{s}/.local/bin", .{home})) |d| {
                if (tryCandidate(buf, searched, searched_len, d, name)) |p| return p;
            } else |_| {}
        }
    }
    for ([_][]const u8{ "/usr/local/bin", "/usr/bin" }) |dir| {
        if (tryCandidate(buf, searched, searched_len, dir, name)) |p| return p;
    }
    return null;
}

pub fn findExecutable(name: []const u8, buf: []u8, searched: []u8, searched_len: *usize) ?[]const u8 {
    var exe_buf: [1024]u8 = undefined;
    return findExecutableIn(name, buf, .{
        .exe_dir = selfExeDir(&exe_buf),
        .path = log.getenv("PATH"),
        .home = log.getenv("HOME"),
    }, searched, searched_len);
}

// ============================================================ wl_subcompositor

fn removeSubsurfaceFromParent(sub: *Subsurface) void {
    if (sub.parent_gone) return;
    removePtr(*Subsurface, &sub.parent.children, sub);
}

fn resourceDestroyReq(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}

fn subsurfaceSetPosition(_: ?*c.wl_client, resource: ?*c.wl_resource, x: i32, y: i32) callconv(.c) void {
    const sub = cast(Subsurface, c.wl_resource_get_user_data(resource));
    sub.pending_x = x;
    sub.pending_y = y;
}

fn indexOfChild(parent: *Surface, ch: *Subsurface) ?usize {
    for (parent.children.items, 0..) |x, i| if (x == ch) return i;
    return null;
}

fn restack(sub: *Subsurface, sibling_res: ?*c.wl_resource, above: bool) void {
    const sib_surface = Server.surfaceFromResource(sibling_res) orelse return;
    if (sub.parent_gone) return;
    const parent = sub.parent;
    if (sib_surface != parent) {
        const ss = sib_surface.sub orelse return;
        if (ss.parent != parent or ss.parent_gone) return;
    }
    const was_below = isBelow(parent, sub);
    removePtr(*Subsurface, &parent.children, sub);
    if (was_below and parent.below_count > 0) parent.below_count -= 1;
    var at: usize = 0;
    if (sib_surface == parent) {
        at = if (above) parent.below_count else parent.below_count;
        if (!above) {
            // place directly below parent: end of below section
            at = parent.below_count;
            parent.children.insert(parent.server.gpa, at, sub) catch {};
            parent.below_count += 1;
        } else {
            // directly above parent: start of above section
            at = parent.below_count;
            parent.children.insert(parent.server.gpa, at, sub) catch {};
        }
    } else {
        const sib = sib_surface.sub.?;
        const si = indexOfChild(parent, sib) orelse parent.children.items.len;
        const sib_below = si < parent.below_count;
        at = if (above) si + 1 else si;
        parent.children.insert(parent.server.gpa, @min(at, parent.children.items.len), sub) catch {};
        if (sib_below) parent.below_count += 1;
    }
    sub.server.scheduleRender();
}

fn subsurfacePlaceAbove(_: ?*c.wl_client, resource: ?*c.wl_resource, sibling: ?*c.wl_resource) callconv(.c) void {
    restack(cast(Subsurface, c.wl_resource_get_user_data(resource)), sibling, true);
}
fn subsurfacePlaceBelow(_: ?*c.wl_client, resource: ?*c.wl_resource, sibling: ?*c.wl_resource) callconv(.c) void {
    restack(cast(Subsurface, c.wl_resource_get_user_data(resource)), sibling, false);
}
fn subsurfaceSetSync(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    cast(Subsurface, c.wl_resource_get_user_data(resource)).sync = true;
}
fn subsurfaceSetDesync(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    const sub = cast(Subsurface, c.wl_resource_get_user_data(resource));
    sub.sync = false;
    if (sub.cached and !effectiveSync(sub)) {
        sub.cached = false;
        applyAttached(sub.surface, sub.cached_attached, sub.cached_buffer);
        sub.cached_attached = false;
        sub.cached_buffer = null;
        sub.x = sub.pending_x;
        sub.y = sub.pending_y;
        sub.server.scheduleRender();
    }
}

fn subsurfaceDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const sub = cast(Subsurface, c.wl_resource_get_user_data(resource));
    sub.resource = null;
    if (sub.surface.sub == sub) {
        removeSubsurfaceFromParent(sub);
        if (sub.cached_buffer) |cb| c.wl_buffer_send_release(cb);
        sub.surface.sub = null;
        sub.surface.role = .none;
        sub.server.scheduleRender();
        sub.server.gpa.destroy(sub);
    }
}

const subsurface_impl = c.struct_wl_subsurface_interface{
    .destroy = resourceDestroyReq,
    .set_position = subsurfaceSetPosition,
    .place_above = subsurfacePlaceAbove,
    .place_below = subsurfacePlaceBelow,
    .set_sync = subsurfaceSetSync,
    .set_desync = subsurfaceSetDesync,
};

fn isAncestor(maybe_ancestor: *Surface, s: *Surface) bool {
    var cur: ?*Surface = s;
    var depth: usize = 0;
    while (cur) |x| : (depth += 1) {
        if (x == maybe_ancestor) return true;
        if (depth > 64) return true;
        const sub = x.sub orelse return false;
        if (sub.parent_gone) return false;
        cur = sub.parent;
    }
    return false;
}

fn subcompositorGetSubsurface(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, surface_res: ?*c.wl_resource, parent_res: ?*c.wl_resource) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const s = Server.surfaceFromResource(surface_res) orelse return;
    const parent = Server.surfaceFromResource(parent_res) orelse return;
    if (s == parent or s.sub != null or (s.role != .none and s.role != .subsurface) or isAncestor(s, parent)) {
        c.wl_resource_post_error(resource, c.WL_SUBCOMPOSITOR_ERROR_BAD_SURFACE, "invalid subsurface");
        return;
    }
    const res = c.wl_resource_create(client, &c.wl_subsurface_interface, 1, id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const sub = server.gpa.create(Subsurface) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    sub.* = .{ .server = server, .resource = res, .surface = s, .parent = parent };
    s.sub = sub;
    s.role = .subsurface;
    parent.children.append(server.gpa, sub) catch {};
    c.wl_resource_set_implementation(res, &subsurface_impl, sub, subsurfaceDestroyed);
}

const subcompositor_impl = c.struct_wl_subcompositor_interface{
    .destroy = resourceDestroyReq,
    .get_subsurface = subcompositorGetSubsurface,
};

fn bindSubcompositor(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = version;
    const res = c.wl_resource_create(client, &c.wl_subcompositor_interface, 1, id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &subcompositor_impl, data, null);
}

// ======================================================= xdg-decoration

const deco_mode_server_side: u32 = 2;

fn decoSetMode(_: ?*c.wl_client, resource: ?*c.wl_resource, _: u32) callconv(.c) void {
    c.zxdg_toplevel_decoration_v1_send_configure(resource, deco_mode_server_side);
}
fn decoUnsetMode(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.zxdg_toplevel_decoration_v1_send_configure(resource, deco_mode_server_side);
}

const deco_impl = c.struct_zxdg_toplevel_decoration_v1_interface{
    .destroy = resourceDestroyReq,
    .set_mode = decoSetMode,
    .unset_mode = decoUnsetMode,
};

fn decoGetToplevelDecoration(client: ?*c.wl_client, _: ?*c.wl_resource, id: u32, _: ?*c.wl_resource) callconv(.c) void {
    const res = c.wl_resource_create(client, &c.zxdg_toplevel_decoration_v1_interface, 1, id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &deco_impl, null, null);
    c.zxdg_toplevel_decoration_v1_send_configure(res, deco_mode_server_side);
}

const deco_manager_impl = c.struct_zxdg_decoration_manager_v1_interface{
    .destroy = resourceDestroyReq,
    .get_toplevel_decoration = decoGetToplevelDecoration,
};

fn bindDecorationManager(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = version;
    const res = c.wl_resource_create(client, &c.zxdg_decoration_manager_v1_interface, 1, id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &deco_manager_impl, data, null);
}

// ========================================================== linux-dmabuf

const dmabuf_formats = [_]u32{ 0x34325258, 0x34325241, 0x34324258, 0x34324241 }; // XR24 AR24 XB24 AB24
const dmabuf_modifiers = [_]u64{ dmabuf_mod.mod_invalid, dmabuf_mod.mod_linear };

fn dmabufFromBuffer(buf: *c.wl_resource) ?*DmaBuf {
    if (c.wl_resource_instance_of(buf, &c.wl_buffer_interface, &dmabuf_buffer_impl) == 0) return null;
    const data = c.wl_resource_get_user_data(buf) orelse return null;
    return @ptrCast(@alignCast(data));
}

fn dmabufBufferDestroy(_: ?*c.wl_client, resource: ?*c.wl_resource) callconv(.c) void {
    c.wl_resource_destroy(resource);
}

fn dmabufBufferDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const db = cast(DmaBuf, c.wl_resource_get_user_data(resource));
    db.resource = null;
    db.unref();
}

const dmabuf_buffer_impl = c.struct_wl_buffer_interface{
    .destroy = dmabufBufferDestroy,
};

/// Software fallback: map a linear DMA-BUF and copy it into the surface pixels.
fn copyDmabufLinear(s: *Surface, db: *DmaBuf) bool {
    if (db.modifier != dmabuf_mod.mod_linear and db.modifier != dmabuf_mod.mod_invalid) return false;
    if (db.plane_count < 1) return false;
    const p = db.planes[0];
    const stride: usize = p.stride;
    if (stride < @as(usize, @intCast(db.width * 4))) return false;
    const len = @as(usize, p.offset) + stride * @as(usize, @intCast(db.height));
    const map = c.mmap(null, len, c.PROT_READ, c.MAP_SHARED, p.fd, 0);
    if (map == c.MAP_FAILED or map == null) return false;
    defer _ = c.munmap(map, len);
    const size: usize = @intCast(db.width * db.height * 4);
    if (s.pixels == null or s.pixels.?.len != size) {
        if (s.pixels) |old| s.server.gpa.free(old);
        s.pixels = s.server.gpa.alloc(u8, size) catch {
            s.pixels = null;
            return false;
        };
    }
    const src: [*]const u8 = @ptrCast(map);
    var y: usize = 0;
    while (y < @as(usize, @intCast(db.height))) : (y += 1) {
        const so = @as(usize, p.offset) + y * stride;
        const do = y * @as(usize, @intCast(db.width * 4));
        @memcpy(s.pixels.?[do..][0..@intCast(db.width * 4)], src[so..][0..@intCast(db.width * 4)]);
    }
    // ABGR/XBGR are stored R,G,B,A in memory; convert to B,G,R,A.
    if (db.fourcc == 0x34324241 or db.fourcc == 0x34324258) {
        var i: usize = 0;
        while (i + 3 < size) : (i += 4) {
            const t = s.pixels.?[i];
            s.pixels.?[i] = s.pixels.?[i + 2];
            s.pixels.?[i + 2] = t;
        }
    }
    return true;
}

fn attachDmabuf(s: *Surface, db: *DmaBuf, buf: *c.wl_resource) void {
    _ = buf;
    if (s.dmabuf) |old| old.unref();
    db.refs += 1;
    s.dmabuf = db;
    s.buf_w = db.width;
    s.buf_h = db.height;
    s.opaque_format = dmabuf_mod.isOpaqueFourcc(db.fourcc);
    const use_gl = switch (s.server.backend.*) {
        .drm => |*d| d.use_gl,
        else => false,
    };
    if (s.pixels) |old| {
        s.server.gpa.free(old);
        s.pixels = null;
    }
    if (!use_gl or !dmabuf_mod.importSupported()) {
        if (!copyDmabufLinear(s, db)) log.warn("dmabuf: cannot map buffer for software rendering", .{});
    }
}

const Params = struct {
    server: *Server,
    planes: [4]?dmabuf_mod.Plane = @splat(null),
    modifier: u64 = dmabuf_mod.mod_invalid,
    used: bool = false,
};

fn paramsAdd(_: ?*c.wl_client, resource: ?*c.wl_resource, fd: i32, plane_idx: u32, offset: u32, stride: u32, modifier_hi: u32, modifier_lo: u32) callconv(.c) void {
    const p = cast(Params, c.wl_resource_get_user_data(resource));
    if (plane_idx >= 4) {
        _ = c.close(fd);
        c.wl_resource_post_error(resource, c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_IDX, "plane index out of range");
        return;
    }
    if (p.planes[plane_idx] != null) {
        _ = c.close(fd);
        c.wl_resource_post_error(resource, c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_SET, "plane already set");
        return;
    }
    p.planes[plane_idx] = .{ .fd = fd, .offset = offset, .stride = stride };
    p.modifier = (@as(u64, modifier_hi) << 32) | modifier_lo;
}

fn paramsCreateBuffer(client: ?*c.wl_client, resource: ?*c.wl_resource, buffer_id: ?u32, width: i32, height: i32, format: u32, flags: u32) ?*c.wl_resource {
    _ = flags;
    const p = cast(Params, c.wl_resource_get_user_data(resource));
    if (p.used) {
        c.wl_resource_post_error(resource, c.ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params already used");
        return null;
    }
    p.used = true;
    var count: u8 = 0;
    while (count < 4 and p.planes[count] != null) : (count += 1) {}
    if (count == 0 or width <= 0 or height <= 0) {
        if (buffer_id == null) c.zwp_linux_buffer_params_v1_send_failed(resource);
        return null;
    }
    const db = p.server.gpa.create(DmaBuf) catch return null;
    db.* = .{ .server = p.server, .width = width, .height = height, .fourcc = format, .modifier = p.modifier, .plane_count = count };
    var i: usize = 0;
    while (i < count) : (i += 1) db.planes[i] = p.planes[i].?;
    // ownership of fds moves to the DmaBuf
    i = 0;
    while (i < 4) : (i += 1) p.planes[i] = null;
    const id: u32 = buffer_id orelse 0;
    const buf = c.wl_resource_create(client, &c.wl_buffer_interface, 1, id) orelse {
        db.unref();
        c.wl_client_post_no_memory(client);
        return null;
    };
    db.resource = buf;
    c.wl_resource_set_implementation(buf, &dmabuf_buffer_impl, db, dmabufBufferDestroyed);
    return buf;
}

fn paramsCreate(client: ?*c.wl_client, resource: ?*c.wl_resource, width: i32, height: i32, format: u32, flags: u32) callconv(.c) void {
    if (paramsCreateBuffer(client, resource, null, width, height, format, flags)) |buf| {
        c.zwp_linux_buffer_params_v1_send_created(resource, buf);
    } else {
        c.zwp_linux_buffer_params_v1_send_failed(resource);
    }
}

fn paramsCreateImmed(client: ?*c.wl_client, resource: ?*c.wl_resource, buffer_id: u32, width: i32, height: i32, format: u32, flags: u32) callconv(.c) void {
    _ = paramsCreateBuffer(client, resource, buffer_id, width, height, format, flags);
}

fn paramsDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const p = cast(Params, c.wl_resource_get_user_data(resource));
    for (p.planes) |pl| if (pl) |x| {
        if (x.fd >= 0) _ = c.close(x.fd);
    };
    p.server.gpa.destroy(p);
}

const params_impl = c.struct_zwp_linux_buffer_params_v1_interface{
    .destroy = resourceDestroyReq,
    .add = paramsAdd,
    .create = paramsCreate,
    .create_immed = paramsCreateImmed,
};

fn dmabufCreateParams(client: ?*c.wl_client, resource: ?*c.wl_resource, params_id: u32) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.zwp_linux_buffer_params_v1_interface, c.wl_resource_get_version(resource), params_id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const p = server.gpa.create(Params) catch {
        c.wl_resource_destroy(res);
        c.wl_client_post_no_memory(client);
        return;
    };
    p.* = .{ .server = server };
    c.wl_resource_set_implementation(res, &params_impl, p, paramsDestroyed);
}

fn mainDevice(server: *Server) u64 {
    switch (server.backend.*) {
        .drm => |*d| {
            var st: c.struct_stat = std.mem.zeroes(c.struct_stat);
            if (d.drm_fd >= 0 and c.fstat(d.drm_fd, &st) == 0) return @intCast(st.st_rdev);
        },
        else => {},
    }
    return 0;
}

fn sendFeedback(server: *Server, fb: *c.wl_resource) void {
    const entries = dmabuf_formats.len * dmabuf_modifiers.len;
    const size: usize = entries * 16;
    const fd = @as(c_int, @intCast(std.os.linux.memfd_create("azc-dmabuf-formats", 1)));
    if (fd < 0) return;
    defer _ = c.close(fd);
    var table: [dmabuf_formats.len * dmabuf_modifiers.len * 16]u8 = @splat(0);
    var n: usize = 0;
    for (dmabuf_formats) |f| for (dmabuf_modifiers) |m| {
        std.mem.writeInt(u32, table[n * 16 ..][0..4], f, .little);
        std.mem.writeInt(u64, table[n * 16 + 8 ..][0..8], m, .little);
        n += 1;
    };
    _ = c.write(fd, &table, size);
    var dev: c.wl_array = undefined;
    c.wl_array_init(&dev);
    if (c.wl_array_add(&dev, 8)) |slot| {
        const ptr: *u64 = @ptrCast(@alignCast(slot));
        ptr.* = mainDevice(server);
    }
    c.zwp_linux_dmabuf_feedback_v1_send_format_table(fb, fd, @intCast(size));
    c.zwp_linux_dmabuf_feedback_v1_send_main_device(fb, &dev);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_target_device(fb, &dev);
    var idx: c.wl_array = undefined;
    c.wl_array_init(&idx);
    var i: u16 = 0;
    while (i < entries) : (i += 1) {
        if (c.wl_array_add(&idx, 2)) |slot| {
            const ptr: *u16 = @ptrCast(@alignCast(slot));
            ptr.* = i;
        }
    }
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_formats(fb, &idx);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_flags(fb, 0);
    c.zwp_linux_dmabuf_feedback_v1_send_tranche_done(fb);
    c.zwp_linux_dmabuf_feedback_v1_send_done(fb);
    c.wl_array_release(&dev);
    c.wl_array_release(&idx);
}

fn dmabufGetFeedback(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.zwp_linux_dmabuf_feedback_v1_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &feedback_impl, null, null);
    sendFeedback(server, res);
}

fn dmabufGetSurfaceFeedback(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, _: ?*c.wl_resource) callconv(.c) void {
    dmabufGetFeedback(client, resource, id);
}

const feedback_impl = c.struct_zwp_linux_dmabuf_feedback_v1_interface{
    .destroy = resourceDestroyReq,
};

const dmabuf_impl = c.struct_zwp_linux_dmabuf_v1_interface{
    .destroy = resourceDestroyReq,
    .create_params = dmabufCreateParams,
    .get_default_feedback = dmabufGetFeedback,
    .get_surface_feedback = dmabufGetSurfaceFeedback,
};

fn bindDmabuf(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const v: u32 = @min(version, 4);
    const res = c.wl_resource_create(client, &c.zwp_linux_dmabuf_v1_interface, @intCast(v), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &dmabuf_impl, data, null);
    if (v < 4) {
        for (dmabuf_formats) |f| {
            c.zwp_linux_dmabuf_v1_send_format(res, f);
            if (v >= 3) {
                for (dmabuf_modifiers) |m| {
                    c.zwp_linux_dmabuf_v1_send_modifier(res, f, @truncate(m >> 32), @truncate(m));
                }
            }
        }
    }
}

fn isBelow(parent: *Surface, ch: *Subsurface) bool {
    for (parent.children.items[0..@min(parent.below_count, parent.children.items.len)]) |x| {
        if (x == ch) return true;
    }
    return false;
}

// ============================================ idle / DPMS / power protocols

pub fn nowNs() i128 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
}

const IdleNotification = struct {
    server: *Server,
    resource: *c.wl_resource,
    state: idle_mod.Notification,
};

const OutputPower = struct {
    server: *Server,
    resource: *c.wl_resource,
    output_index: usize,
    inert: bool = false,
};

const IdleInhibitor = struct {
    server: *Server,
    resource: *c.wl_resource,
};

/// Record user activity. Returns true if the display was off before (the
/// event woke it and should be absorbed).
fn noteActivity(self: *Server) bool {
    const was_off = !self.power.display_on;
    _ = self.power.noteActivity(nowNs());
    if (was_off) {
        log.info("power: user activity, waking display", .{});
        self.backend.setPower(true);
        self.needs_render = true;
        notifyOutputPower(self);
    }
    for (self.idle_notifications.items) |n| {
        if (n.state.onActivity() == .resumed) c.ext_idle_notification_v1_send_resumed(n.resource);
    }
    return was_off;
}

/// Change display power (internal idle timer or output-power client).
fn setDisplayPower(self: *Server, on: bool) void {
    if (self.power.display_on == on) return;
    self.power.setDisplay(on);
    self.backend.setPower(on);
    if (on) self.needs_render = true;
    log.info("power: display {s}", .{if (on) "on" else "off"});
    notifyOutputPower(self);
}

fn notifyOutputPower(self: *Server) void {
    const mode = idle_mod.onToMode(self.power.display_on);
    for (self.output_powers.items) |p| {
        if (!p.inert) c.zwlr_output_power_v1_send_mode(p.resource, mode);
    }
}

/// Periodic check: built-in display sleep and idle notifications.
fn checkIdle(self: *Server) void {
    const now = nowNs();
    if (self.power.shouldSleep(now)) {
        log.info("power: idle for {d}s, turning display off", .{self.power.sleep_secs});
        setDisplayPower(self, false);
    }
    for (self.idle_notifications.items) |n| {
        switch (n.state.evaluate(&self.power, now)) {
            .idled => c.ext_idle_notification_v1_send_idled(n.resource),
            .resumed => c.ext_idle_notification_v1_send_resumed(n.resource),
            .none => {},
        }
    }
}

fn recountInhibitors(self: *Server) void {
    self.power.inhibitors = @intCast(self.idle_inhibitors.items.len);
}

// ----------------------------------------------------- ext-idle-notify-v1

fn idleNotificationDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const n = cast(IdleNotification, c.wl_resource_get_user_data(resource) orelse return);
    removePtr(*IdleNotification, &n.server.idle_notifications, n);
    n.server.gpa.destroy(n);
}

const idle_notification_impl = c.struct_ext_idle_notification_v1_interface{
    .destroy = resourceDestroyReq,
};

fn createIdleNotification(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, timeout: u32, ignore_inhibitors: bool) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.ext_idle_notification_v1_interface, c.wl_resource_get_version(resource), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const n = server.gpa.create(IdleNotification) catch {
        c.wl_resource_set_implementation(res, &idle_notification_impl, null, null);
        c.wl_client_post_no_memory(client);
        return;
    };
    n.* = .{ .server = server, .resource = res, .state = .{ .timeout_ms = timeout, .ignore_inhibitors = ignore_inhibitors } };
    c.wl_resource_set_implementation(res, &idle_notification_impl, n, idleNotificationDestroyed);
    server.idle_notifications.append(server.gpa, n) catch {};
}

fn idleGetNotification(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, timeout: u32, _: ?*c.wl_resource) callconv(.c) void {
    createIdleNotification(client, resource, id, timeout, false);
}

fn idleGetInputNotification(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, timeout: u32, _: ?*c.wl_resource) callconv(.c) void {
    createIdleNotification(client, resource, id, timeout, true);
}

const idle_notifier_impl = c.struct_ext_idle_notifier_v1_interface{
    .destroy = resourceDestroyReq,
    .get_idle_notification = idleGetNotification,
    .get_input_idle_notification = idleGetInputNotification,
};

fn bindIdleNotifier(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const res = c.wl_resource_create(client, &c.ext_idle_notifier_v1_interface, @intCast(@min(version, 2)), id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &idle_notifier_impl, data, null);
}

// ------------------------------------------ wlr-output-power-management-v1

fn outputPowerDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const p = cast(OutputPower, c.wl_resource_get_user_data(resource) orelse return);
    removePtr(*OutputPower, &p.server.output_powers, p);
    p.server.gpa.destroy(p);
}

fn outputPowerSetMode(_: ?*c.wl_client, resource: ?*c.wl_resource, mode: u32) callconv(.c) void {
    const p = cast(OutputPower, c.wl_resource_get_user_data(resource) orelse return);
    if (p.inert) return;
    const on = idle_mod.modeToOn(mode) orelse {
        c.wl_resource_post_error(resource, c.ZWLR_OUTPUT_POWER_V1_ERROR_INVALID_MODE, "invalid power mode %u", mode);
        return;
    };
    const before = p.server.power.display_on;
    setDisplayPower(p.server, on);
    // A change is broadcast to every power object; otherwise confirm to the requester.
    if (before == p.server.power.display_on)
        c.zwlr_output_power_v1_send_mode(p.resource, idle_mod.onToMode(p.server.power.display_on));
}

const output_power_impl = c.struct_zwlr_output_power_v1_interface{
    .set_mode = outputPowerSetMode,
    .destroy = resourceDestroyReq,
};

fn outputPowerGet(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, output_res: ?*c.wl_resource) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.zwlr_output_power_v1_interface, 1, id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    var index: ?usize = null;
    if (output_res) |ores| {
        for (server.output_resources.items) |o| if (o.resource == ores) {
            index = o.index;
        };
    }
    const p = server.gpa.create(OutputPower) catch {
        c.wl_resource_set_implementation(res, &output_power_impl, null, null);
        c.wl_client_post_no_memory(client);
        return;
    };
    p.* = .{ .server = server, .resource = res, .output_index = index orelse 0, .inert = index == null };
    c.wl_resource_set_implementation(res, &output_power_impl, p, outputPowerDestroyed);
    server.output_powers.append(server.gpa, p) catch {};
    if (p.inert) {
        c.zwlr_output_power_v1_send_failed(res);
        return;
    }
    c.zwlr_output_power_v1_send_mode(res, idle_mod.onToMode(server.power.display_on));
}

const output_power_manager_impl = c.struct_zwlr_output_power_manager_v1_interface{
    .get_output_power = outputPowerGet,
    .destroy = resourceDestroyReq,
};

fn bindOutputPowerManager(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = version;
    const res = c.wl_resource_create(client, &c.zwlr_output_power_manager_v1_interface, 1, id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &output_power_manager_impl, data, null);
}

// ------------------------------------------------- idle-inhibit-unstable-v1

fn inhibitorDestroyed(resource: ?*c.wl_resource) callconv(.c) void {
    const inh = cast(IdleInhibitor, c.wl_resource_get_user_data(resource) orelse return);
    removePtr(*IdleInhibitor, &inh.server.idle_inhibitors, inh);
    recountInhibitors(inh.server);
    inh.server.gpa.destroy(inh);
}

const inhibitor_impl = c.struct_zwp_idle_inhibitor_v1_interface{
    .destroy = resourceDestroyReq,
};

fn inhibitCreate(client: ?*c.wl_client, resource: ?*c.wl_resource, id: u32, _: ?*c.wl_resource) callconv(.c) void {
    const server = serverOf(c.wl_resource_get_user_data(resource));
    const res = c.wl_resource_create(client, &c.zwp_idle_inhibitor_v1_interface, 1, id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    const inh = server.gpa.create(IdleInhibitor) catch {
        c.wl_resource_set_implementation(res, &inhibitor_impl, null, null);
        c.wl_client_post_no_memory(client);
        return;
    };
    inh.* = .{ .server = server, .resource = res };
    c.wl_resource_set_implementation(res, &inhibitor_impl, inh, inhibitorDestroyed);
    server.idle_inhibitors.append(server.gpa, inh) catch {};
    recountInhibitors(server);
}

const inhibit_manager_impl = c.struct_zwp_idle_inhibit_manager_v1_interface{
    .destroy = resourceDestroyReq,
    .create_inhibitor = inhibitCreate,
};

fn bindInhibitManager(client: ?*c.wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = version;
    const res = c.wl_resource_create(client, &c.zwp_idle_inhibit_manager_v1_interface, 1, id) orelse {
        c.wl_client_post_no_memory(client);
        return;
    };
    c.wl_resource_set_implementation(res, &inhibit_manager_impl, data, null);
}
