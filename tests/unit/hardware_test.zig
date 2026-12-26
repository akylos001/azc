//! Unit tests for AZC 0.1.1 hardware fixes.
const std = @import("std");
const azc = @import("azc");
const km = azc.keymap;

test "Ctrl+Alt+F1..F12 VT-switch detection" {
    var i: u32 = 0;
    while (i < 12) : (i += 1) {
        const a = km.classifySystemKey(true, true, km.sym_f1 + i, km.sym_f1 + i);
        try std.testing.expect(a == .switch_vt);
        try std.testing.expectEqual(@as(u8, @intCast(i + 1)), a.switch_vt);
        const b = km.classifySystemKey(true, true, km.sym_vt_1 + i, km.sym_f1 + i);
        try std.testing.expectEqual(@as(u8, @intCast(i + 1)), b.switch_vt);
    }
    try std.testing.expect(km.classifySystemKey(false, false, km.sym_f1 + 4, km.sym_f1 + 4) == .none);
    try std.testing.expect(km.classifySystemKey(true, true, km.sym_f12 + 1, km.sym_f12 + 1) == .none);
}

test "Ctrl+Alt+Backspace emergency quit detection" {
    try std.testing.expect(km.classifySystemKey(true, true, km.sym_backspace, km.sym_backspace) == .quit);
    try std.testing.expect(km.classifySystemKey(true, true, km.sym_terminate_server, km.sym_backspace) == .quit);
    try std.testing.expect(km.classifySystemKey(false, false, km.sym_backspace, km.sym_backspace) == .none);
}

test "cursor drawing and clamping" {
    const cur = azc.cursor;
    try std.testing.expectEqual(@as(f64, 960), @as(f64, @floatFromInt(@divFloor(@as(i32, 1920), 2))));
    try std.testing.expectEqual(@as(f64, 0), cur.clampCoord(-1, 1080));
    try std.testing.expectEqual(@as(f64, 1079), cur.clampCoord(4000, 1080));
    try std.testing.expectEqual(cur.Pixel.outline, cur.pixelAt(0, 0));
    try std.testing.expectEqual(cur.Pixel.fill, cur.pixelAt(1, 2));
}

test "autostart flag parsing" {
    const cli = azc.cli;
    try std.testing.expect(cli.shouldAutostartShell(try cli.parse(&.{"azc"})));
    try std.testing.expect(!(try cli.parse(&.{"azc"})).no_autostart);
    const n = try cli.parse(&.{ "azc", "--no-autostart" });
    try std.testing.expect(n.no_autostart);
    try std.testing.expect(!cli.shouldAutostartShell(n));
    try std.testing.expect(!cli.shouldAutostartShell(try cli.parse(&.{ "azc", "--greeter" })));
    try std.testing.expect(!cli.shouldAutostartShell(try cli.parse(&.{ "azc", "--headless", "--session" })));
    try std.testing.expect(!cli.shouldAutostartShell(try cli.parse(&.{ "azc", "--exec", "azs" })));
}
