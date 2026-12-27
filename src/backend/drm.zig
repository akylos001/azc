//! DRM/KMS backend: libseat (session/device access), libdrm (modesetting),
//! GBM + EGL/GLESv2 (rendering), libinput (devices).
//!
//! Multi-output: every connected connector gets its own CRTC, GBM surface and
//! EGL surface. Outputs are laid out left-to-right.
const std = @import("std");
const c = @import("c");
const log = @import("../core/log.zig");
const output = @import("../output/output.zig");
const gles = @import("../renderer/gles.zig");
const egl_config = @import("../renderer/egl_config.zig");
const software = @import("../renderer/software.zig");
const input = @import("../input/input.zig");

pub const max_outputs = 8;

const DumbBuffer = struct {
    handle: u32 = 0,
    fb: u32 = 0,
    pitch: u32 = 0,
    size: u64 = 0,
    map: ?[*]u8 = null,
};

pub const DrmOutput = struct {
    info: output.OutputInfo,
    connector_id: u32 = 0,
    crtc_id: u32 = 0,
    mode: c.drmModeModeInfo = std.mem.zeroes(c.drmModeModeInfo),
    gbm_surface: ?*c.struct_gbm_surface = null,
    egl_surface: c.EGLSurface = null,
    prev_bo: ?*c.struct_gbm_bo = null,
    prev_fb: u32 = 0,
    flip_pending: bool = false,
    modeset_done: bool = false,
    /// Connector "DPMS" property id (0 = not found).
    dpms_prop: u32 = 0,
    dumb: [2]DumbBuffer = .{ .{}, .{} },
    front: usize = 0,
    sw: ?software.SoftwareRenderer = null,
    active: bool = false,
};

const SeatState = struct {
    enabled: bool = false,
    changed: bool = false,
};

var seat_state = SeatState{};

fn seatEnable(_: ?*c.struct_libseat, _: ?*anyopaque) callconv(.c) void {
    seat_state.enabled = true;
    seat_state.changed = true;
}

fn seatDisable(seat: ?*c.struct_libseat, _: ?*anyopaque) callconv(.c) void {
    seat_state.enabled = false;
    seat_state.changed = true;
    _ = c.libseat_disable_seat(seat);
}

const seat_listener = c.struct_libseat_seat_listener{
    .enable_seat = seatEnable,
    .disable_seat = seatDisable,
};

const DeviceEntry = struct { fd: c_int, id: c_int };

pub const Drm = struct {
    gpa: std.mem.Allocator,
    seat: ?*c.struct_libseat = null,
    seat_name: [64:0]u8 = @splat(0),
    drm_fd: c_int = -1,
    drm_path: [64:0]u8 = @splat(0),
    gbm: ?*c.struct_gbm_device = null,
    outputs: [max_outputs]DrmOutput = undefined,
    output_count: usize = 0,
    renderer: ?gles.GlesRenderer = null,
    input: ?input.Input = null,
    devices: [64]DeviceEntry = undefined,
    device_count: usize = 0,
    use_gl: bool = true,
    gbm_format: u32 = 0,
    flip_error_logged: bool = false,
    active: bool = true,
    needs_repaint: bool = true,
    /// Display power (DPMS). While false no page flips are submitted.
    display_on: bool = true,

    pub const Error = error{ NoSeat, SeatInactive, NoDrmDevice, NoConnectedOutput, OutOfMemory };

    pub fn init(gpa: std.mem.Allocator) Error!Drm {
        var self = Drm{ .gpa = gpa };
        for (&self.outputs) |*o| o.* = .{ .info = .{ .id = 0 } };
        try self.openSeat();
        errdefer self.deinit();
        try self.openDrm();
        self.setupOutputs();
        if (self.output_count == 0) {
            log.err("drm: no connected connector found on {s}", .{std.mem.sliceTo(&self.drm_path, 0)});
            return error.NoConnectedOutput;
        }
        self.setupRendering();
        self.setupInput();
        return self;
    }

    fn openSeat(self: *Drm) Error!void {
        seat_state = .{};
        self.seat = c.libseat_open_seat(&seat_listener, null);
        if (self.seat == null) {
            log.err("drm: cannot open a seat via libseat.", .{});
            log.err("drm: AZC must run from a logged-in seat session (systemd-logind), or seatd must be running.", .{});
            log.err("drm: for testing without taking over a TTY use: azc --headless --exec <client>", .{});
            return error.NoSeat;
        }
        var tries: usize = 0;
        while (!seat_state.enabled and tries < 50) : (tries += 1) {
            _ = c.libseat_dispatch(self.seat, 100);
        }
        if (!seat_state.enabled) {
            log.err("drm: seat did not become active (is this session in the foreground?)", .{});
            _ = c.libseat_close_seat(self.seat);
            self.seat = null;
            return error.SeatInactive;
        }
        const name = c.libseat_seat_name(self.seat);
        const s = if (name != null) std.mem.span(@as([*:0]const u8, @ptrCast(name))) else "seat0";
        const len = @min(s.len, 63);
        @memcpy(self.seat_name[0..len], s[0..len]);
        self.seat_name[len] = 0;
        log.info("drm: seat '{s}' opened", .{s});
    }

    pub fn openDevice(self: *Drm, path: [*:0]const u8, flags: c_int) c_int {
        _ = flags;
        var fd: c_int = -1;
        const id = c.libseat_open_device(self.seat, path, &fd);
        if (id < 0) return -1;
        if (self.device_count < self.devices.len) {
            self.devices[self.device_count] = .{ .fd = fd, .id = id };
            self.device_count += 1;
        }
        return fd;
    }

    pub fn closeDevice(self: *Drm, fd: c_int) void {
        for (self.devices[0..self.device_count], 0..) |d, i| {
            if (d.fd == fd) {
                _ = c.libseat_close_device(self.seat, d.id);
                self.devices[i] = self.devices[self.device_count - 1];
                self.device_count -= 1;
                return;
            }
        }
        _ = c.close(fd);
    }

    fn openDrm(self: *Drm) Error!void {
        var i: usize = 0;
        while (i < 8) : (i += 1) {
            var path: [32:0]u8 = undefined;
            _ = std.fmt.bufPrintSentinel(&path, "/dev/dri/card{d}", .{i}, 0) catch continue;
            const fd = self.openDevice(&path, c.O_RDWR | c.O_CLOEXEC);
            if (fd < 0) continue;
            const res = c.drmModeGetResources(fd);
            if (res == null) {
                self.closeDevice(fd);
                continue;
            }
            const has_connectors = res.*.count_connectors > 0;
            c.drmModeFreeResources(res);
            if (!has_connectors) {
                self.closeDevice(fd);
                continue;
            }
            self.drm_fd = fd;
            @memcpy(self.drm_path[0..path.len], path[0..path.len]);
            self.drm_path[path.len] = 0;
            log.info("drm: using {s}", .{std.mem.sliceTo(&path, 0)});
            return;
        }
        log.err("drm: no usable KMS device found in /dev/dri (no GPU, or no permission).", .{});
        log.err("drm: check that the kernel DRM driver is loaded; use --headless to test without hardware.", .{});
        return error.NoDrmDevice;
    }

    fn setupOutputs(self: *Drm) void {
        const res = c.drmModeGetResources(self.drm_fd) orelse return;
        defer c.drmModeFreeResources(res);
        var used_crtcs: u32 = 0;
        var x: i32 = 0;
        var i: c_int = 0;
        while (i < res.*.count_connectors and self.output_count < max_outputs) : (i += 1) {
            const conn = c.drmModeGetConnector(self.drm_fd, res.*.connectors[@intCast(i)]) orelse continue;
            defer c.drmModeFreeConnector(conn);
            if (conn.*.connection != c.DRM_MODE_CONNECTED or conn.*.count_modes == 0) continue;

            var mode = conn.*.modes[0];
            var m: c_int = 0;
            while (m < conn.*.count_modes) : (m += 1) {
                if (conn.*.modes[@intCast(m)].type & c.DRM_MODE_TYPE_PREFERRED != 0) {
                    mode = conn.*.modes[@intCast(m)];
                    break;
                }
            }
            const crtc = findCrtc(self.drm_fd, res, conn, &used_crtcs) orelse {
                log.warn("drm: no free CRTC for connector {d}", .{conn.*.connector_id});
                continue;
            };
            var o = DrmOutput{ .info = .{ .id = 0 } };
            o.connector_id = conn.*.connector_id;
            o.crtc_id = crtc;
            o.mode = mode;
            o.info.id = @intCast(self.output_count + 1);
            o.info.x = x;
            o.info.width = mode.hdisplay;
            o.info.height = mode.vdisplay;
            o.info.scale = output.defaultScale(o.info.width, o.info.height);
            o.info.refresh_mhz = @as(i32, @intCast(mode.vrefresh)) * 1000;
            o.info.phys_w = @intCast(conn.*.mmWidth);
            o.info.phys_h = @intCast(conn.*.mmHeight);
            var nb: [32]u8 = undefined;
            const nm = std.fmt.bufPrint(&nb, "{s}-{d}", .{ connectorTypeName(conn.*.connector_type), conn.*.connector_type_id }) catch "DRM";
            o.info.setName(nm);
            o.active = true;
            o.dpms_prop = findConnectorProperty(self.drm_fd, conn.*.connector_id, "DPMS");
            x += o.info.logicalWidth();
            self.outputs[self.output_count] = o;
            self.output_count += 1;
            log.info("drm: output {s}: {d}x{d}@{d}Hz scale={d} logical={d}x{d} (connector {d}, crtc {d})", .{ nm, mode.hdisplay, mode.vdisplay, mode.vrefresh, o.info.scale, o.info.logicalWidth(), o.info.logicalHeight(), conn.*.connector_id, crtc });
        }
    }

    fn destroyGbmSurfaces(self: *Drm) void {
        for (self.outputs[0..self.output_count]) |*o| {
            if (o.gbm_surface) |gs| c.gbm_surface_destroy(gs);
            o.gbm_surface = null;
            o.egl_surface = null;
        }
    }

    /// Create GBM surfaces for `format`; false if any output failed.
    fn createGbmSurfaces(self: *Drm, format: u32) bool {
        var ok = true;
        for (self.outputs[0..self.output_count]) |*o| {
            o.gbm_surface = c.gbm_surface_create(self.gbm, @intCast(o.info.width), @intCast(o.info.height), format, c.GBM_BO_USE_SCANOUT | c.GBM_BO_USE_RENDERING);
            if (o.gbm_surface == null) {
                log.warn("drm: gbm_surface_create({s}, {d}x{d}) failed for {s}", .{ egl_config.formatName(format), o.info.width, o.info.height, o.info.nameSlice() });
                ok = false;
            }
        }
        return ok;
    }

    fn setupRendering(self: *Drm) void {
        self.gbm = c.gbm_create_device(self.drm_fd);
        var all_ok = false;
        if (self.gbm != null) {
            // Try XRGB8888 first, then ARGB8888. Each attempt needs a GBM surface
            // and an EGL config whose EGL_NATIVE_VISUAL_ID equals that format.
            for (egl_config.format_order) |format| {
                self.destroyGbmSurfaces();
                if (!self.createGbmSurfaces(format)) continue;
                const first = &self.outputs[0];
                if (gles.GlesRenderer.init(self.gbm, first.gbm_surface, first.info.width, first.info.height, format)) |r| {
                    self.renderer = r;
                    first.egl_surface = r.surface;
                    all_ok = true;
                    for (self.outputs[1..self.output_count]) |*o| {
                        o.egl_surface = self.renderer.?.createSurfaceFor(@ptrCast(o.gbm_surface)) orelse c.EGL_NO_SURFACE;
                        if (o.egl_surface == c.EGL_NO_SURFACE) all_ok = false;
                    }
                    if (all_ok) {
                        self.gbm_format = format;
                        log.info("drm: EGL/GLESv2 ready, GBM format {s} (0x{x})", .{ egl_config.formatName(format), format });
                        break;
                    }
                    log.warn("drm: EGL surface failed for a secondary output with {s}", .{egl_config.formatName(format)});
                } else |e| {
                    log.warn("drm: EGL/GLES init failed ({s}) with GBM format {s}", .{ @errorName(e), egl_config.formatName(format) });
                }
                if (self.renderer) |*r| {
                    r.deinit();
                    self.renderer = null;
                }
                all_ok = false;
            }
            if (!all_ok) {
                self.destroyGbmSurfaces();
                log.warn("drm: EGL/GLES unavailable; falling back to software rendering", .{});
            }
        } else {
            log.warn("drm: gbm_create_device failed; falling back to software rendering", .{});
        }
        self.use_gl = all_ok;
        if (!self.use_gl) {
            if (self.renderer) |*r| {
                r.deinit();
                self.renderer = null;
            }
            for (self.outputs[0..self.output_count]) |*o| {
                self.createDumb(o) catch {
                    log.err("drm: cannot allocate dumb buffers for {s}", .{o.info.nameSlice()});
                    o.active = false;
                    continue;
                };
                o.sw = software.SoftwareRenderer.init(self.gpa, o.info.width, o.info.height) catch null;
                if (o.sw == null) o.active = false;
            }
        }
        log.info("drm: renderer = {s}", .{if (self.use_gl) "EGL/GLESv2" else "software (pixman) + dumb buffers"});
    }

    fn createDumb(self: *Drm, o: *DrmOutput) !void {
        for (&o.dumb) |*d| {
            var create = std.mem.zeroes(c.struct_drm_mode_create_dumb);
            create.width = @intCast(o.info.width);
            create.height = @intCast(o.info.height);
            create.bpp = 32;
            if (c.drmIoctl(self.drm_fd, c.DRM_IOCTL_MODE_CREATE_DUMB, &create) != 0) return error.DumbFailed;
            d.handle = create.handle;
            d.pitch = create.pitch;
            d.size = create.size;
            var handles = [_]u32{ d.handle, 0, 0, 0 };
            var pitches = [_]u32{ d.pitch, 0, 0, 0 };
            var offsets = [_]u32{ 0, 0, 0, 0 };
            if (c.drmModeAddFB2(self.drm_fd, create.width, create.height, c.GBM_FORMAT_XRGB8888, &handles, &pitches, &offsets, &d.fb, 0) != 0) return error.FbFailed;
            var map = std.mem.zeroes(c.struct_drm_mode_map_dumb);
            map.handle = d.handle;
            if (c.drmIoctl(self.drm_fd, c.DRM_IOCTL_MODE_MAP_DUMB, &map) != 0) return error.MapFailed;
            const ptr = c.mmap(null, @intCast(d.size), c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, self.drm_fd, @intCast(map.offset));
            if (ptr == c.MAP_FAILED) return error.MapFailed;
            d.map = @ptrCast(ptr);
        }
    }

    fn setupInput(self: *Drm) void {
        const Ctx = struct {
            fn open(ctx: *anyopaque, path: [*:0]const u8, flags: c_int) c_int {
                const d: *Drm = @ptrCast(@alignCast(ctx));
                return d.openDevice(path, flags);
            }
            fn close(ctx: *anyopaque, fd: c_int) void {
                const d: *Drm = @ptrCast(@alignCast(ctx));
                d.closeDevice(fd);
            }
        };
        self.input = input.Input.init(&self.seat_name, .{ .open = Ctx.open, .close = Ctx.close, .ctx = self }) catch |e| blk: {
            log.warn("drm: libinput unavailable ({s}); continuing without input devices", .{@errorName(e)});
            break :blk null;
        };
    }

    /// Ask libseat to switch to virtual terminal `vt` (1..12).
    pub fn switchSession(self: *Drm, vt: u8) void {
        if (self.seat == null) return;
        const rc = c.libseat_switch_session(self.seat, @intCast(vt));
        if (rc < 0) {
            log.warn("drm: VT switch to tty{d} failed (rc {d})", .{ vt, rc });
        } else {
            log.info("drm: requested VT switch to tty{d}", .{vt});
        }
    }

    pub fn seatFd(self: *Drm) c_int {
        return c.libseat_get_fd(self.seat);
    }

    pub fn dispatchSeat(self: *Drm) void {
        _ = c.libseat_dispatch(self.seat, 0);
        if (seat_state.changed) {
            seat_state.changed = false;
            self.active = seat_state.enabled;
            if (self.input) |*in| {
                if (self.active) in.resumeInput() else in.suspendInput();
            }
            // A page flip issued before the switch never completes; drop it so
            // rendering is not blocked forever after coming back.
            for (self.outputs[0..self.output_count]) |*o| {
                o.flip_pending = false;
                if (self.active) o.modeset_done = false;
            }
            if (self.active) {
                self.needs_repaint = true;
                self.display_on = true;
            }
            log.info("drm: seat {s}", .{if (self.active) "enabled" else "disabled"});
        }
    }

    /// Called when a page flip completes on any CRTC.
    pub fn handleDrmEvents(self: *Drm) void {
        var ctx = std.mem.zeroes(c.drmEventContext);
        ctx.version = 2;
        ctx.page_flip_handler = pageFlipHandler;
        _ = c.drmHandleEvent(self.drm_fd, &ctx);
    }

    pub fn anyFlipPending(self: *Drm) bool {
        for (self.outputs[0..self.output_count]) |o| if (o.flip_pending) return true;
        return false;
    }

    /// Present one output. `paint_sw` fills the software framebuffer when GL is off.
    pub fn presentOutput(self: *Drm, index: usize) void {
        const o = &self.outputs[index];
        if (!o.active or !self.active) return;
        // amdgpu may stall or reject drmModePageFlip while DPMS is off.
        if (!self.display_on) return;
        if (self.use_gl) {
            const bo = c.gbm_surface_lock_front_buffer(o.gbm_surface) orelse return;
            const fb = fbForBo(self.drm_fd, bo) orelse {
                c.gbm_surface_release_buffer(o.gbm_surface, bo);
                return;
            };
            if (!o.modeset_done) {
                var conn = [_]u32{o.connector_id};
                if (c.drmModeSetCrtc(self.drm_fd, o.crtc_id, fb, 0, 0, &conn, 1, &o.mode) == 0) {
                    o.modeset_done = true;
                } else {
                    log.err("drm: drmModeSetCrtc failed for {s}", .{o.info.nameSlice()});
                }
                if (o.prev_bo != null) c.gbm_surface_release_buffer(o.gbm_surface, o.prev_bo);
                o.prev_bo = bo;
                o.prev_fb = fb;
                return;
            }
            if (c.drmModePageFlip(self.drm_fd, o.crtc_id, fb, c.DRM_MODE_PAGE_FLIP_EVENT, @ptrCast(o)) == 0) {
                o.flip_pending = true;
                flip_owner = self;
                // previous buffer is released in the flip handler; stash new one
                pending_bo[index] = bo;
                pending_fb[index] = fb;
            } else {
                // The buffer was never queued; give it back to GBM and retry later.
                c.gbm_surface_release_buffer(o.gbm_surface, bo);
                if (!self.flip_error_logged) {
                    self.flip_error_logged = true;
                    log.err("drm: drmModePageFlip failed for {s} (fb {d}); frame dropped, will retry", .{ o.info.nameSlice(), fb });
                }
                self.needs_repaint = true;
            }
        } else {
            const back = 1 - o.front;
            const d = o.dumb[back];
            if (o.sw) |*sw| if (d.map) |m| sw.copyTo(m, @intCast(d.pitch));
            if (!o.modeset_done) {
                var conn = [_]u32{o.connector_id};
                if (c.drmModeSetCrtc(self.drm_fd, o.crtc_id, d.fb, 0, 0, &conn, 1, &o.mode) == 0) o.modeset_done = true;
                o.front = back;
                return;
            }
            if (c.drmModePageFlip(self.drm_fd, o.crtc_id, d.fb, c.DRM_MODE_PAGE_FLIP_EVENT, @ptrCast(o)) == 0) {
                o.flip_pending = true;
                o.front = back;
                flip_owner = self;
            }
        }
    }

    pub fn isDisplayOn(self: *const Drm) bool {
        return self.display_on;
    }

    /// Turn all outputs off (DPMS_OFF) or on (DPMS_ON).
    ///
    /// Off: the connector DPMS property is set to OFF; rendering/page flips
    /// are skipped until the display is turned on again.
    /// On: DPMS is set to ON, stale pending flips are dropped, every output is
    /// re-modeset with a freshly rendered frame so the screen wakes instantly.
    pub fn setPower(self: *Drm, on: bool) void {
        if (on == self.display_on) return;
        var applied = false;
        for (self.outputs[0..self.output_count]) |*o| {
            if (o.dpms_prop == 0) continue;
            const value: u64 = if (on) c.DRM_MODE_DPMS_ON else c.DRM_MODE_DPMS_OFF;
            if (c.drmModeConnectorSetProperty(self.drm_fd, o.connector_id, o.dpms_prop, value) == 0) {
                applied = true;
            } else {
                log.warn("drm: setting DPMS {s} failed for {s}", .{ if (on) "on" else "off", o.info.nameSlice() });
            }
        }
        self.display_on = on;
        if (on) {
            for (self.outputs[0..self.output_count], 0..) |*o, i| {
                if (o.flip_pending and self.use_gl and pending_bo[i] != null) {
                    // The flip queued before power-off will not complete.
                    c.gbm_surface_release_buffer(o.gbm_surface, pending_bo[i]);
                    pending_bo[i] = null;
                }
                o.flip_pending = false;
                o.modeset_done = false;
            }
            self.needs_repaint = true;
        }
        log.info("drm: display power {s}{s}", .{ if (on) "on" else "off", if (applied) "" else " (no DPMS property; state tracked only)" });
    }

    pub fn deinit(self: *Drm) void {
        if (!self.display_on and self.active) self.setPower(true);
        if (self.input) |*in| in.deinit();
        self.input = null;
        for (self.outputs[0..self.output_count]) |*o| {
            if (o.prev_bo != null and o.gbm_surface != null) c.gbm_surface_release_buffer(o.gbm_surface, o.prev_bo);
            o.prev_bo = null;
            if (o.modeset_done and o.crtc_id != 0) _ = c.drmModeSetCrtc(self.drm_fd, o.crtc_id, 0, 0, 0, null, 0, null);
        }
        if (self.renderer) |*r| r.deinit();
        self.renderer = null;
        for (self.outputs[0..self.output_count]) |*o| {
            if (o.gbm_surface) |s| c.gbm_surface_destroy(s);
            o.gbm_surface = null;
            if (o.sw) |*s| s.deinit();
            o.sw = null;
        }
        if (self.gbm) |g| c.gbm_device_destroy(g);
        self.gbm = null;
        if (self.drm_fd >= 0) self.closeDevice(self.drm_fd);
        self.drm_fd = -1;
        if (self.seat) |s| _ = c.libseat_close_seat(s);
        self.seat = null;
    }
};

var flip_owner: ?*Drm = null;
var pending_bo: [max_outputs]?*c.struct_gbm_bo = @splat(null);
var pending_fb: [max_outputs]u32 = @splat(0);

fn pageFlipHandler(_: c_int, _: c_uint, _: c_uint, _: c_uint, data: ?*anyopaque) callconv(.c) void {
    const o: *DrmOutput = @ptrCast(@alignCast(data orelse return));
    o.flip_pending = false;
    const owner = flip_owner orelse return;
    const idx = o.info.id - 1;
    if (owner.use_gl and idx < max_outputs) {
        if (o.prev_bo != null) {
            c.gbm_surface_release_buffer(o.gbm_surface, o.prev_bo);
            // Do NOT remove prev_fb here: the DRM FB stays cached on the gbm_bo
            // (see fbForBo) and Mesa may reuse that bo later. The FB is removed
            // in destroyFb when the gbm_bo itself is destroyed.
        }
        o.prev_bo = pending_bo[idx];
        o.prev_fb = pending_fb[idx];
        pending_bo[idx] = null;
    }
    owner.needs_repaint = true;
}

const FbMap = struct { bo: ?*c.struct_gbm_bo = null, fb: u32 = 0 };
var fb_cache: [max_outputs * 4]FbMap = @splat(.{});

/// Called by GBM when a bo is destroyed: remove the DRM FB cached on it.
fn destroyFb(bo: ?*c.struct_gbm_bo, data: ?*anyopaque) callconv(.c) void {
    const fb: u32 = @truncate(@intFromPtr(data orelse return));
    if (fb == 0) return;
    const dev = c.gbm_bo_get_device(bo) orelse return;
    _ = c.drmModeRmFB(c.gbm_device_get_fd(dev), fb);
}

fn fbForBo(fd: c_int, bo: *c.struct_gbm_bo) ?u32 {
    const existing = c.gbm_bo_get_user_data(bo);
    if (existing != null) return @intCast(@intFromPtr(existing));
    var handles = [_]u32{ c.gbm_bo_get_handle(bo).u32, 0, 0, 0 };
    var pitches = [_]u32{ c.gbm_bo_get_stride(bo), 0, 0, 0 };
    var offsets = [_]u32{ 0, 0, 0, 0 };
    var fb: u32 = 0;
    const bo_format = c.gbm_bo_get_format(bo);
    if (c.drmModeAddFB2(fd, c.gbm_bo_get_width(bo), c.gbm_bo_get_height(bo), bo_format, &handles, &pitches, &offsets, &fb, 0) != 0) {
        log.warn("drm: drmModeAddFB2 failed for GBM format 0x{x}; trying drmModeAddFB", .{bo_format});
        if (c.drmModeAddFB(fd, c.gbm_bo_get_width(bo), c.gbm_bo_get_height(bo), 24, 32, c.gbm_bo_get_stride(bo), handles[0], &fb) != 0) {
            log.err("drm: drmModeAddFB failed too; cannot scan out GBM buffer", .{});
            return null;
        }
    }
    c.gbm_bo_set_user_data(bo, @ptrFromInt(fb), destroyFb);
    return fb;
}

fn findConnectorProperty(fd: c_int, connector_id: u32, name: []const u8) u32 {
    const props = c.drmModeObjectGetProperties(fd, connector_id, c.DRM_MODE_OBJECT_CONNECTOR) orelse return 0;
    defer c.drmModeFreeObjectProperties(props);
    var i: u32 = 0;
    while (i < props.*.count_props) : (i += 1) {
        const prop = c.drmModeGetProperty(fd, props.*.props[i]) orelse continue;
        defer c.drmModeFreeProperty(prop);
        if (std.mem.eql(u8, std.mem.sliceTo(&prop.*.name, 0), name)) return prop.*.prop_id;
    }
    return 0;
}

fn findCrtc(fd: c_int, res: c.drmModeResPtr, conn: c.drmModeConnectorPtr, used: *u32) ?u32 {
    if (conn.*.encoder_id != 0) {
        if (c.drmModeGetEncoder(fd, conn.*.encoder_id)) |enc| {
            defer c.drmModeFreeEncoder(enc);
            var k: c_int = 0;
            while (k < res.*.count_crtcs and k < 32) : (k += 1) {
                if (res.*.crtcs[@intCast(k)] == enc.*.crtc_id and used.* & (@as(u32, 1) << @intCast(k)) == 0) {
                    used.* |= @as(u32, 1) << @intCast(k);
                    return enc.*.crtc_id;
                }
            }
        }
    }
    var e: c_int = 0;
    while (e < conn.*.count_encoders) : (e += 1) {
        const enc = c.drmModeGetEncoder(fd, conn.*.encoders[@intCast(e)]) orelse continue;
        defer c.drmModeFreeEncoder(enc);
        var k: c_int = 0;
        while (k < res.*.count_crtcs and k < 32) : (k += 1) {
            if (enc.*.possible_crtcs & (@as(u32, 1) << @intCast(k)) != 0 and used.* & (@as(u32, 1) << @intCast(k)) == 0) {
                used.* |= @as(u32, 1) << @intCast(k);
                return res.*.crtcs[@intCast(k)];
            }
        }
    }
    return null;
}

fn connectorTypeName(t: u32) []const u8 {
    return switch (t) {
        c.DRM_MODE_CONNECTOR_VGA => "VGA",
        c.DRM_MODE_CONNECTOR_DVII => "DVI-I",
        c.DRM_MODE_CONNECTOR_DVID => "DVI-D",
        c.DRM_MODE_CONNECTOR_DVIA => "DVI-A",
        c.DRM_MODE_CONNECTOR_LVDS => "LVDS",
        c.DRM_MODE_CONNECTOR_DisplayPort => "DP",
        c.DRM_MODE_CONNECTOR_HDMIA => "HDMI-A",
        c.DRM_MODE_CONNECTOR_HDMIB => "HDMI-B",
        c.DRM_MODE_CONNECTOR_eDP => "eDP",
        c.DRM_MODE_CONNECTOR_VIRTUAL => "Virtual",
        c.DRM_MODE_CONNECTOR_DSI => "DSI",
        else => "Unknown",
    };
}
