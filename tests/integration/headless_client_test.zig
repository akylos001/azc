//! End-to-end protocol integration test: launches `azc --headless`, connects a
//! real libwayland-client, binds globals, creates xdg_toplevel and layer
//! surfaces, attaches shm buffers, and verifies clean shutdown.
const std = @import("std");
const c = @import("c");

const Globals = struct {
    compositor: ?*c.wl_compositor = null,
    shm: ?*c.wl_shm = null,
    seat: ?*c.wl_seat = null,
    output: ?*c.wl_output = null,
    ddm: ?*c.wl_data_device_manager = null,
    xdg: ?*c.xdg_wm_base = null,
    layer_shell: ?*c.zwlr_layer_shell_v1 = null,
    output_count: u32 = 0,
};

fn registryGlobal(_: ?*anyopaque, registry: ?*c.wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
    const g: *Globals = @ptrCast(@alignCast(data_ptr.?));

    const iface = std.mem.span(@as([*:0]const u8, @ptrCast(iface_c)));
    if (std.mem.eql(u8, iface, "wl_compositor")) {
        g.compositor = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_compositor_interface, @min(version, 5)));
    } else if (std.mem.eql(u8, iface, "wl_shm")) {
        g.shm = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_shm_interface, 1));
    } else if (std.mem.eql(u8, iface, "wl_seat")) {
        g.seat = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_seat_interface, @min(version, 7)));
    } else if (std.mem.eql(u8, iface, "wl_output")) {
        g.output_count += 1;
        g.output = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_output_interface, @min(version, 4)));
    } else if (std.mem.eql(u8, iface, "wl_data_device_manager")) {
        g.ddm = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_data_device_manager_interface, @min(version, 3)));
    } else if (std.mem.eql(u8, iface, "xdg_wm_base")) {
        g.xdg = @ptrCast(c.wl_registry_bind(registry, name, &c.xdg_wm_base_interface, @min(version, 6)));
    } else if (std.mem.eql(u8, iface, "zwlr_layer_shell_v1")) {
        g.layer_shell = @ptrCast(c.wl_registry_bind(registry, name, &c.zwlr_layer_shell_v1_interface, @min(version, 4)));
    }
}

var data_ptr: ?*Globals = null;

fn registryRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}

const registry_listener = c.wl_registry_listener{
    .global = registryGlobal,
    .global_remove = registryRemove,
};

var xdg_configured: u32 = 0;
var toplevel_configured: u32 = 0;
var layer_configured: u32 = 0;
var last_toplevel_size: [2]i32 = .{ -1, -1 };
var last_layer_size: [2]u32 = .{ 0, 0 };

fn xdgPing(_: ?*anyopaque, wm: ?*c.xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(wm, serial);
}
const wm_listener = c.xdg_wm_base_listener{ .ping = xdgPing };

fn xdgSurfaceConfigure(_: ?*anyopaque, xs: ?*c.xdg_surface, serial: u32) callconv(.c) void {
    xdg_configured += 1;
    c.xdg_surface_ack_configure(xs, serial);
}
const xdg_surface_listener = c.xdg_surface_listener{ .configure = xdgSurfaceConfigure };

fn toplevelConfigure(_: ?*anyopaque, _: ?*c.xdg_toplevel, w: i32, h: i32, _: ?*c.wl_array) callconv(.c) void {
    toplevel_configured += 1;
    last_toplevel_size = .{ w, h };
}
fn toplevelClose(_: ?*anyopaque, _: ?*c.xdg_toplevel) callconv(.c) void {}
const toplevel_listener = c.xdg_toplevel_listener{
    .configure = toplevelConfigure,
    .close = toplevelClose,
    .configure_bounds = null,
    .wm_capabilities = null,
};

fn layerConfigure(_: ?*anyopaque, ls: ?*c.zwlr_layer_surface_v1, serial: u32, w: u32, h: u32) callconv(.c) void {
    layer_configured += 1;
    last_layer_size = .{ w, h };
    c.zwlr_layer_surface_v1_ack_configure(ls, serial);
}
fn layerClosed(_: ?*anyopaque, _: ?*c.zwlr_layer_surface_v1) callconv(.c) void {}
const layer_listener = c.zwlr_layer_surface_v1_listener{
    .configure = layerConfigure,
    .closed = layerClosed,
};

fn createShmBuffer(shm: *c.wl_shm, w: i32, h: i32, color: u32) ?*c.wl_buffer {
    const stride = w * 4;
    const size: usize = @intCast(stride * h);
    const fd = std.os.linux.memfd_create("azc-test-shm", 1);
    const fdi: c_int = @intCast(fd);
    if (c.ftruncate(fdi, @intCast(size)) != 0) return null;
    const mem = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fdi, 0);
    if (mem == c.MAP_FAILED) return null;
    const px: [*]u32 = @ptrCast(@alignCast(mem));
    for (0..@intCast(w * h)) |i| px[i] = color;
    _ = c.munmap(mem, size);
    const pool = c.wl_shm_create_pool(shm, fdi, @intCast(size));
    const buf = c.wl_shm_pool_create_buffer(pool, 0, w, h, stride, c.WL_SHM_FORMAT_ARGB8888);
    c.wl_shm_pool_destroy(pool);
    _ = c.close(fdi);
    return buf;
}

fn socketPath(buf: []u8, name: []const u8) ![:0]u8 {
    const rt = std.c.getenv("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
    const s = try std.fmt.bufPrint(buf, "{s}/{s}", .{ std.mem.span(rt), name });
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

fn waitForSocket(name: []const u8) !void {
    var buf: [256]u8 = undefined;
    const p = try socketPath(&buf, name);
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        if (std.c.access(p.ptr, 0) == 0) return;
        _ = std.os.linux.nanosleep(&.{ .sec = 0, .nsec = 25_000_000 }, null);
    }
    return error.SocketTimeout;
}

fn spawnAzc(socket: []const u8, extra: []const []const u8) !std.process.Child {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try argv.appendSlice(std.testing.allocator, &.{ "zig-out/bin/azc", "--headless", "--socket", socket });
    try argv.appendSlice(std.testing.allocator, extra);
    return std.process.spawn(std.testing.io, .{ .argv = argv.items, .stdout = .ignore, .stderr = .ignore });
}

fn connect(name: [:0]const u8) !*c.wl_display {
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        if (c.wl_display_connect(name.ptr)) |d| return d;
        _ = std.os.linux.nanosleep(&.{ .sec = 0, .nsec = 25_000_000 }, null);
    }
    return error.ConnectFailed;
}

test "integration: headless AZC serves globals, xdg_toplevel and layer-shell to a real client" {
    const socket = "azc-itest-1";
    var child = try spawnAzc(socket, &.{});
    defer child.kill(std.testing.io);
    try waitForSocket(socket);

    const display = try connect(socket);
    var g = Globals{};
    data_ptr = &g;
    const registry = c.wl_display_get_registry(display);
    _ = c.wl_registry_add_listener(registry, &registry_listener, null);
    try std.testing.expect(c.wl_display_roundtrip(display) >= 0);

    try std.testing.expect(g.compositor != null);
    try std.testing.expect(g.shm != null);
    try std.testing.expect(g.seat != null);
    try std.testing.expect(g.output != null);
    try std.testing.expect(g.ddm != null);
    try std.testing.expect(g.xdg != null);
    try std.testing.expect(g.layer_shell != null);
    try std.testing.expectEqual(@as(u32, 1), g.output_count);

    _ = c.xdg_wm_base_add_listener(g.xdg, &wm_listener, null);

    // seat devices
    const kb = c.wl_seat_get_keyboard(g.seat);
    const ptr = c.wl_seat_get_pointer(g.seat);
    try std.testing.expect(kb != null and ptr != null);

    // clipboard objects
    const dd = c.wl_data_device_manager_get_data_device(g.ddm, g.seat);
    try std.testing.expect(dd != null);

    // xdg toplevel
    const surf = c.wl_compositor_create_surface(g.compositor);
    const xs = c.xdg_wm_base_get_xdg_surface(g.xdg, surf);
    _ = c.xdg_surface_add_listener(xs, &xdg_surface_listener, null);
    const tl = c.xdg_surface_get_toplevel(xs);
    _ = c.xdg_toplevel_add_listener(tl, &toplevel_listener, null);
    c.xdg_toplevel_set_title(tl, "azc integration test");
    c.xdg_toplevel_set_app_id(tl, "azc.test");
    c.wl_surface_commit(surf);
    try std.testing.expect(c.wl_display_roundtrip(display) >= 0);
    try std.testing.expect(toplevel_configured >= 1);
    try std.testing.expect(xdg_configured >= 1);
    // default column width 0.5 of 1920 minus gaps/borders
    try std.testing.expect(last_toplevel_size[0] > 800 and last_toplevel_size[0] < 1000);
    try std.testing.expect(last_toplevel_size[1] > 900);

    const buf = createShmBuffer(g.shm.?, 640, 480, 0xff336699) orelse return error.ShmFailed;
    c.wl_surface_attach(surf, buf, 0, 0);
    c.wl_surface_damage_buffer(surf, 0, 0, 640, 480);
    const cb = c.wl_surface_frame(surf);
    try std.testing.expect(cb != null);
    c.wl_surface_commit(surf);
    try std.testing.expect(c.wl_display_roundtrip(display) >= 0);

    // second toplevel -> second column
    const surf2 = c.wl_compositor_create_surface(g.compositor);
    const xs2 = c.xdg_wm_base_get_xdg_surface(g.xdg, surf2);
    _ = c.xdg_surface_add_listener(xs2, &xdg_surface_listener, null);
    const tl2 = c.xdg_surface_get_toplevel(xs2);
    c.wl_surface_commit(surf2);
    try std.testing.expect(c.wl_display_roundtrip(display) >= 0);
    const buf2 = createShmBuffer(g.shm.?, 300, 200, 0xffaa3333) orelse return error.ShmFailed;
    c.wl_surface_attach(surf2, buf2, 0, 0);
    c.wl_surface_commit(surf2);
    c.xdg_toplevel_set_fullscreen(tl2, null);
    try std.testing.expect(c.wl_display_roundtrip(display) >= 0);

    // layer shell (like AZS status bar)
    const lsurf = c.wl_compositor_create_surface(g.compositor);
    const layer = c.zwlr_layer_shell_v1_get_layer_surface(g.layer_shell, lsurf, null, c.ZWLR_LAYER_SHELL_V1_LAYER_TOP, "azs-panel");
    _ = c.zwlr_layer_surface_v1_add_listener(layer, &layer_listener, null);
    c.zwlr_layer_surface_v1_set_anchor(layer, c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    c.zwlr_layer_surface_v1_set_size(layer, 0, 32);
    c.zwlr_layer_surface_v1_set_exclusive_zone(layer, 32);
    c.wl_surface_commit(lsurf);
    try std.testing.expect(c.wl_display_roundtrip(display) >= 0);
    try std.testing.expect(layer_configured >= 1);
    try std.testing.expectEqual(@as(u32, 1920), last_layer_size[0]);
    try std.testing.expectEqual(@as(u32, 32), last_layer_size[1]);
    const lbuf = createShmBuffer(g.shm.?, 1920, 32, 0xff111111) orelse return error.ShmFailed;
    c.wl_surface_attach(lsurf, lbuf, 0, 0);
    c.wl_surface_commit(lsurf);
    try std.testing.expect(c.wl_display_roundtrip(display) >= 0);
    try std.testing.expectEqual(@as(c_int, 0), c.wl_display_get_error(display));

    // destroy everything in protocol order
    c.zwlr_layer_surface_v1_destroy(layer);
    c.wl_surface_destroy(lsurf);
    c.xdg_toplevel_destroy(tl2);
    c.xdg_surface_destroy(xs2);
    c.wl_surface_destroy(surf2);
    c.xdg_toplevel_destroy(tl);
    c.xdg_surface_destroy(xs);
    c.wl_surface_destroy(surf);
    try std.testing.expect(c.wl_display_roundtrip(display) >= 0);
    c.wl_display_disconnect(display);

    // clean shutdown via SIGTERM
    try std.posix.kill(child.id.?, std.posix.SIG.TERM);
    const term = try child.wait(std.testing.io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.AbnormalExit,
    }
}

test "integration: --exec client gets WAYLAND_DISPLAY and --exit-after-ms exits cleanly" {
    const socket = "azc-itest-2";
    const out = "/tmp/azc-itest-exec.txt";
    _ = std.c.unlink(out);
    var child = try spawnAzc(socket, &.{ "--greeter", "--exit-after-ms", "1500", "--exec", "echo $WAYLAND_DISPLAY > /tmp/azc-itest-exec.txt" });
    const term = try child.wait(std.testing.io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.AbnormalExit,
    }
    const f = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, out, std.testing.allocator, .limited(256));
    defer std.testing.allocator.free(f);
    try std.testing.expectEqualStrings(socket ++ "\n", f);
}

test "integration: malformed client requests do not crash the compositor" {
    const socket = "azc-itest-3";
    var child = try spawnAzc(socket, &.{});
    defer child.kill(std.testing.io);
    try waitForSocket(socket);

    // Client A: gives a wl_surface two roles (xdg + layer) -> protocol error for A only.
    {
        const display = try connect(socket);
        var g = Globals{};
        data_ptr = &g;
        const registry = c.wl_display_get_registry(display);
        _ = c.wl_registry_add_listener(registry, &registry_listener, null);
        _ = c.wl_display_roundtrip(display);
        const surf = c.wl_compositor_create_surface(g.compositor);
        _ = c.xdg_wm_base_get_xdg_surface(g.xdg, surf);
        _ = c.zwlr_layer_shell_v1_get_layer_surface(g.layer_shell, surf, null, 2, "bad");
        _ = c.wl_display_roundtrip(display);
        try std.testing.expect(c.wl_display_get_error(display) != 0);
        c.wl_display_disconnect(display);
    }
    // Client B: invalid layer value.
    {
        const display = try connect(socket);
        var g = Globals{};
        data_ptr = &g;
        const registry = c.wl_display_get_registry(display);
        _ = c.wl_registry_add_listener(registry, &registry_listener, null);
        _ = c.wl_display_roundtrip(display);
        const surf = c.wl_compositor_create_surface(g.compositor);
        _ = c.zwlr_layer_shell_v1_get_layer_surface(g.layer_shell, surf, null, 99, "bad-layer");
        _ = c.wl_display_roundtrip(display);
        try std.testing.expect(c.wl_display_get_error(display) != 0);
        c.wl_display_disconnect(display);
    }
    // Client C: well-behaved, must still be served.
    {
        const display = try connect(socket);
        var g = Globals{};
        data_ptr = &g;
        const registry = c.wl_display_get_registry(display);
        _ = c.wl_registry_add_listener(registry, &registry_listener, null);
        try std.testing.expect(c.wl_display_roundtrip(display) >= 0);
        try std.testing.expect(g.xdg != null and g.layer_shell != null);
        const surf = c.wl_compositor_create_surface(g.compositor);
        const xs = c.xdg_wm_base_get_xdg_surface(g.xdg, surf);
        const tl = c.xdg_surface_get_toplevel(xs);
        c.wl_surface_commit(surf);
        try std.testing.expect(c.wl_display_roundtrip(display) >= 0);
        try std.testing.expectEqual(@as(c_int, 0), c.wl_display_get_error(display));
        c.xdg_toplevel_destroy(tl);
        c.xdg_surface_destroy(xs);
        c.wl_surface_destroy(surf);
        c.wl_display_disconnect(display);
    }

    try std.posix.kill(child.id.?, std.posix.SIG.TERM);
    const term = try child.wait(std.testing.io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.AbnormalExit,
    }
}

// ------------------------------------------------ frame callback regression
// azc <= 0.2.3 crashed in wl_callback_send_done when a surface had two or more
// pending wl_surface.frame callbacks: destroying a fired callback removed it
// from the surface's list while that list was being iterated.

var fc_done: u32 = 0;

fn frameDone(_: ?*anyopaque, cb: ?*c.wl_callback, _: u32) callconv(.c) void {
    fc_done += 1;
    c.wl_callback_destroy(cb);
}
const frame_listener = c.wl_callback_listener{ .done = frameDone };

fn requestFrames(surf: ?*c.wl_surface, n: usize) void {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const cb = c.wl_surface_frame(surf);
        _ = c.wl_callback_add_listener(cb, &frame_listener, null);
    }
}

fn settle(display: *c.wl_display) !void {
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        if (c.wl_display_roundtrip(display) < 0) return error.CompositorGone;
        _ = std.os.linux.nanosleep(&.{ .sec = 0, .nsec = 60_000_000 }, null);
    }
}

fn bindGlobals(display: *c.wl_display, g: *Globals) !void {
    data_ptr = g;
    const registry = c.wl_display_get_registry(display);
    _ = c.wl_registry_add_listener(registry, &registry_listener, null);
    if (c.wl_display_roundtrip(display) < 0) return error.CompositorGone;
    if (g.compositor == null) return error.NoCompositor;
}

test "integration: many pending frame callbacks, early surface destroy and client disconnect" {
    const socket = "azc-itest-4";
    var child = try spawnAzc(socket, &.{});
    defer child.kill(std.testing.io);
    try waitForSocket(socket);

    // 1. Several frame callbacks queued on one surface before the next frame.
    {
        const display = try connect(socket);
        var g = Globals{};
        try bindGlobals(display, &g);
        for ([_]usize{ 2, 3, 8 }) |n| {
            fc_done = 0;
            const surf = c.wl_compositor_create_surface(g.compositor);
            requestFrames(surf, n);
            c.wl_surface_commit(surf);
            try settle(display);
            try std.testing.expectEqual(@as(u32, @intCast(n)), fc_done);
            c.wl_surface_destroy(surf);
            try std.testing.expect(c.wl_display_roundtrip(display) >= 0);
        }
        // Several surfaces, each with several callbacks.
        fc_done = 0;
        var surfs: [4]?*c.wl_surface = undefined;
        for (&surfs) |*s| {
            s.* = c.wl_compositor_create_surface(g.compositor);
            requestFrames(s.*, 3);
            c.wl_surface_commit(s.*);
        }
        try settle(display);
        try std.testing.expectEqual(@as(u32, 12), fc_done);
        for (surfs) |s| c.wl_surface_destroy(s);
        c.wl_display_disconnect(display);
    }

    // 2. Surface destroyed while its frame callbacks are still pending.
    {
        const display = try connect(socket);
        var g = Globals{};
        try bindGlobals(display, &g);
        const surf = c.wl_compositor_create_surface(g.compositor);
        requestFrames(surf, 4);
        c.wl_surface_commit(surf);
        c.wl_surface_destroy(surf);
        try settle(display);
        try std.testing.expectEqual(@as(c_int, 0), c.wl_display_get_error(display));
        c.wl_display_disconnect(display);
    }

    // 3. Client disconnects with pending frame callbacks, before they fire.
    {
        const display = try connect(socket);
        var g = Globals{};
        try bindGlobals(display, &g);
        const surf = c.wl_compositor_create_surface(g.compositor);
        requestFrames(surf, 5);
        c.wl_surface_commit(surf);
        _ = c.wl_display_flush(display);
        _ = std.os.linux.nanosleep(&.{ .sec = 0, .nsec = 2_000_000 }, null);
        c.wl_display_disconnect(display);
    }
    _ = std.os.linux.nanosleep(&.{ .sec = 0, .nsec = 200_000_000 }, null);

    // 4. A fresh client must still be served and receive its frame callbacks.
    {
        const display = try connect(socket);
        var g = Globals{};
        try bindGlobals(display, &g);
        fc_done = 0;
        const surf = c.wl_compositor_create_surface(g.compositor);
        requestFrames(surf, 3);
        c.wl_surface_commit(surf);
        try settle(display);
        try std.testing.expectEqual(@as(u32, 3), fc_done);
        c.wl_surface_destroy(surf);
        c.wl_display_disconnect(display);
    }

    try std.posix.kill(child.id.?, std.posix.SIG.TERM);
    const term = try child.wait(std.testing.io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.AbnormalExit,
    }
}
