//! Protocol-level checks that do not need a running compositor process:
//! generated protocol metadata (interface names, versions) and CLI parsing.
const std = @import("std");
const c = @import("c");
const azc = @import("azc");

fn ifaceName(i: *const c.wl_interface) []const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(i.name)));
}

test "protocol: generated interfaces have expected names" {
    try std.testing.expectEqualStrings("xdg_wm_base", ifaceName(&c.xdg_wm_base_interface));
    try std.testing.expectEqualStrings("xdg_toplevel", ifaceName(&c.xdg_toplevel_interface));
    try std.testing.expectEqualStrings("xdg_popup", ifaceName(&c.xdg_popup_interface));
    try std.testing.expectEqualStrings("zwlr_layer_shell_v1", ifaceName(&c.zwlr_layer_shell_v1_interface));
    try std.testing.expectEqualStrings("zwlr_layer_surface_v1", ifaceName(&c.zwlr_layer_surface_v1_interface));
    try std.testing.expect(c.zwlr_layer_shell_v1_interface.version >= 4);
    try std.testing.expect(c.xdg_wm_base_interface.version >= 6);
}

test "protocol: bundled XML files are present for offline builds" {
    for ([_][]const u8{ "protocols/xdg-shell.xml", "protocols/wlr-layer-shell-unstable-v1.xml" }) |p| {
        const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, p, std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(data);
        try std.testing.expect(std.mem.indexOf(u8, data, "<protocol") != null);
    }
}

test "protocol: CLI accepts session/greeter/headless combinations" {
    const o = try azc.cli.parse(&.{ "azc", "--session", "--headless", "--exec=azs", "--socket=azc-x" });
    try std.testing.expect(o.headless);
    try std.testing.expectEqualStrings("azs", o.exec.?);
    try std.testing.expectEqualStrings("azc-x", o.socket.?);
}
