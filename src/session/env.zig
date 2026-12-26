//! Wayland session environment exported to child processes.
const std = @import("std");
const c = @import("c");
const log = @import("../core/log.zig");

pub const Var = struct { name: [*:0]const u8, value: [*:0]const u8 };

pub const session_vars = [_]Var{
    .{ .name = "XDG_SESSION_TYPE", .value = "wayland" },
    .{ .name = "XDG_CURRENT_DESKTOP", .value = "AZRNOS" },
    .{ .name = "XDG_SESSION_DESKTOP", .value = "AZRNOS" },
    .{ .name = "ELECTRON_OZONE_PLATFORM_HINT", .value = "auto" },
    .{ .name = "QT_QPA_PLATFORM", .value = "wayland" },
    .{ .name = "GDK_BACKEND", .value = "wayland" },
    .{ .name = "SDL_VIDEODRIVER", .value = "wayland" },
    .{ .name = "MOZ_ENABLE_WAYLAND", .value = "1" },
};

/// Build the D-Bus session bus address for `$XDG_RUNTIME_DIR/bus`, if that socket exists.
pub fn dbusAddressFor(runtime_dir: []const u8, buf: []u8) ?[:0]u8 {
    var pb: [512]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&pb, "{s}/bus", .{runtime_dir}, 0) catch return null;
    if (c.access(sock.ptr, c.F_OK) != 0) return null;
    const s = std.fmt.bufPrintSentinel(buf, "unix:path={s}/bus", .{runtime_dir}, 0) catch return null;
    return buf[0..s.len :0];
}

/// Export session variables (session mode). Existing values are overwritten so
/// toolkits pick native Wayland instead of X11.
pub fn applySessionEnv() void {
    for (session_vars) |v| _ = c.setenv(v.name, v.value, 1);
    _ = c.unsetenv("DISPLAY");
    if (log.getenv("DBUS_SESSION_BUS_ADDRESS") == null) {
        if (log.getenv("XDG_RUNTIME_DIR")) |rt| {
            var buf: [512]u8 = undefined;
            if (dbusAddressFor(rt, &buf)) |addr| {
                _ = c.setenv("DBUS_SESSION_BUS_ADDRESS", addr.ptr, 1);
                log.info("env: DBUS_SESSION_BUS_ADDRESS={s}", .{addr});
            }
        }
    }
    log.info("env: Wayland session variables exported (XDG_CURRENT_DESKTOP=AZRNOS)", .{});
}
