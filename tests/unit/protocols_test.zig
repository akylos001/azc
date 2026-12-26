//! AZC 0.2.0: session environment, DMA-BUF attributes, new globals.
const std = @import("std");
const azc = @import("azc");
const c = @import("c");

test "session env: standard Wayland variables are listed" {
    const vars = azc.session_env.session_vars;
    const want = [_][]const u8{ "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP", "XDG_SESSION_DESKTOP", "ELECTRON_OZONE_PLATFORM_HINT", "QT_QPA_PLATFORM", "GDK_BACKEND", "SDL_VIDEODRIVER", "MOZ_ENABLE_WAYLAND" };
    for (want) |w| {
        var found = false;
        for (vars) |v| if (std.mem.eql(u8, std.mem.span(v.name), w)) {
            found = true;
        };
        try std.testing.expect(found);
    }
    for (vars) |v| {
        if (std.mem.eql(u8, std.mem.span(v.name), "XDG_CURRENT_DESKTOP")) try std.testing.expectEqualStrings("AZRNOS", std.mem.span(v.value));
        if (std.mem.eql(u8, std.mem.span(v.name), "QT_QPA_PLATFORM")) try std.testing.expectEqualStrings("wayland", std.mem.span(v.value));
    }
}

test "session env: D-Bus address only when the bus socket exists" {
    var buf: [512]u8 = undefined;
    try std.testing.expect(azc.session_env.dbusAddressFor("/nonexistent-azc-dir", &buf) == null);
    _ = std.c.mkdir("/tmp/azc-env-test", 0o700);
    const fd = std.c.open("/tmp/azc-env-test/bus", .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o600));
    if (fd >= 0) _ = std.c.close(fd);
    const addr = azc.session_env.dbusAddressFor("/tmp/azc-env-test", &buf) orelse return error.NoAddress;
    try std.testing.expectEqualStrings("unix:path=/tmp/azc-env-test/bus", addr);
}

test "dmabuf: attribute lists" {
    // covered in detail by renderer/dmabuf.zig tests; check opaque detection here
    try std.testing.expect(azc.dmabuf.isOpaqueFourcc(0x34325258));
    try std.testing.expect(!azc.dmabuf.isOpaqueFourcc(0x34325241));
}

var seen_sub = false;
var seen_deco = false;
var seen_dma = false;
var dma_version: u32 = 0;

fn onGlobal(_: ?*anyopaque, _: ?*c.wl_registry, _: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
    const iface = std.mem.span(@as([*:0]const u8, @ptrCast(iface_c)));
    if (std.mem.eql(u8, iface, "wl_subcompositor")) seen_sub = true;
    if (std.mem.eql(u8, iface, "zxdg_decoration_manager_v1")) seen_deco = true;
    if (std.mem.eql(u8, iface, "zwp_linux_dmabuf_v1")) {
        seen_dma = true;
        dma_version = version;
    }
}
fn onRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}
const listener = c.wl_registry_listener{ .global = onGlobal, .global_remove = onRemove };

test "headless: wl_subcompositor, xdg-decoration and linux-dmabuf globals are registered" {
    const socket = "azc-proto-020";
    var child = try std.process.spawn(std.testing.io, .{ .argv = &.{ "zig-out/bin/azc", "--headless", "--socket", socket, "--exit-after-ms", "4000" }, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(std.testing.io);
    var display: ?*c.wl_display = null;
    var i: usize = 0;
    while (i < 100 and display == null) : (i += 1) {
        display = c.wl_display_connect(socket);
        if (display == null) _ = std.os.linux.nanosleep(&.{ .sec = 0, .nsec = 25_000_000 }, null);
    }
    const d = display orelse return error.ConnectFailed;
    const registry = c.wl_display_get_registry(d);
    _ = c.wl_registry_add_listener(registry, &listener, null);
    _ = c.wl_display_roundtrip(d);
    try std.testing.expect(seen_sub);
    try std.testing.expect(seen_deco);
    try std.testing.expect(seen_dma);
    try std.testing.expect(dma_version >= 4);
    c.wl_display_disconnect(d);
}
