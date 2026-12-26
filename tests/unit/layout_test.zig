const std = @import("std");
const azc = @import("azc");
const layout = azc.layout;
const Column = layout.Column;

test "layout: scrolling keeps focused column visible" {
    const cols = [_]Column{ .{ .width = 600 }, .{ .width = 600 }, .{ .width = 600 }, .{ .width = 600 } };
    const view: i32 = 1280;
    var s: i32 = 0;
    s = layout.ensureVisible(&cols, 1, s, view, 8);
    try std.testing.expectEqual(@as(i32, 0), s);
    s = layout.ensureVisible(&cols, 2, s, view, 8);
    // column 2: x=1224, right edge + gap = 1832 -> scroll 552
    try std.testing.expectEqual(@as(i32, 552), s);
    s = layout.ensureVisible(&cols, 3, s, view, 8);
    // clamped to strip end: strip = 8 + 4*608 = 2440, max scroll = 1160
    try std.testing.expectEqual(@as(i32, 1160), s);
    s = layout.ensureVisible(&cols, 0, s, view, 8);
    try std.testing.expectEqual(@as(i32, 0), s);
}

test "layout: wide column aligns left" {
    const cols = [_]Column{ .{ .width = 300 }, .{ .width = 2000 } };
    const s = layout.ensureVisible(&cols, 1, 0, 1280, 8);
    try std.testing.expectEqual(@as(i32, 308), s);
}

test "layout: clampWidth bounds" {
    try std.testing.expectEqual(@as(i32, 64), layout.clampWidth(10, 1000, 8));
    try std.testing.expectEqual(@as(i32, 984), layout.clampWidth(5000, 1000, 8));
    try std.testing.expectEqual(@as(i32, 500), layout.clampWidth(500, 1000, 8));
}

test "layout: vertical tiling covers usable height without overlap" {
    const area = layout.Rect{ .x = 0, .y = 30, .w = 1920, .h = 1050 };
    var prev_bottom: i32 = 30;
    for (0..3) |i| {
        const r = layout.tileRect(area, 8, 900, 3, i, 8, 2);
        try std.testing.expect(r.y >= prev_bottom);
        try std.testing.expect(r.y + r.h <= 30 + 1050);
        try std.testing.expectEqual(@as(i32, 896), r.w);
        prev_bottom = r.y + r.h;
    }
}
