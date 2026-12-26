//! Scrolling tiling layout (Niri-inspired).
//!
//! Each workspace is an infinite horizontal strip of columns; each column
//! stacks one or more windows vertically. The view scrolls horizontally so
//! that the focused column is visible. Floating and fullscreen windows are
//! placed above the tiled strip.
const std = @import("std");
const window = @import("window.zig");

pub const Rect = window.Rect;
pub const WindowId = window.WindowId;

pub const Column = struct {
    windows: std.ArrayList(WindowId) = .empty,
    /// Column width in pixels.
    width: i32,
    /// Index of the focused window within the column (remembered).
    focused: usize = 0,

    pub fn indexOf(self: *const Column, id: WindowId) ?usize {
        for (self.windows.items, 0..) |w, i| if (w == id) return i;
        return null;
    }
};

pub const LayoutParams = struct {
    /// Usable area (output minus exclusive zones), output-local.
    area: Rect,
    gaps: i32 = 8,
    border: i32 = 2,
};

/// Compute the x offset of each column (strip coordinates).
pub fn columnX(columns: []const Column, index: usize, gaps: i32) i32 {
    var x: i32 = gaps;
    for (columns[0..index]) |c| x += c.width + gaps;
    return x;
}

pub fn stripWidth(columns: []const Column, gaps: i32) i32 {
    var x: i32 = gaps;
    for (columns) |c| x += c.width + gaps;
    return x;
}

/// Scroll offset so that column `index` is visible. Keeps `scroll` if already visible.
pub fn ensureVisible(columns: []const Column, index: usize, scroll: i32, area_w: i32, gaps: i32) i32 {
    if (columns.len == 0 or index >= columns.len) return 0;
    const cx = columnX(columns, index, gaps);
    const cw = columns[index].width;
    var s = scroll;
    if (cw + 2 * gaps >= area_w) {
        // Column wider than the view: align to its left edge.
        s = cx - gaps;
    } else if (cx - gaps < s) {
        s = cx - gaps;
    } else if (cx + cw + gaps > s + area_w) {
        s = cx + cw + gaps - area_w;
    }
    const max_scroll = @max(0, stripWidth(columns, gaps) - area_w);
    if (s > max_scroll) s = max_scroll;
    if (s < 0) s = 0;
    return s;
}

/// Vertical split of a column into `n` window slots.
pub fn tileRect(area: Rect, col_x: i32, col_w: i32, n: usize, i: usize, gaps: i32, border: i32) Rect {
    const count: i32 = @intCast(@max(n, 1));
    const idx: i32 = @intCast(i);
    const avail_h = area.h - gaps * (count + 1);
    const slot_h = @max(1, @divFloor(avail_h, count));
    const y = area.y + gaps + idx * (slot_h + gaps);
    return .{
        .x = area.x + col_x + border,
        .y = y + border,
        .w = @max(1, col_w - 2 * border),
        .h = @max(1, slot_h - 2 * border),
    };
}

pub fn clampWidth(w: i32, area_w: i32, gaps: i32) i32 {
    const min_w: i32 = 64;
    const max_w: i32 = @max(min_w, area_w - 2 * gaps);
    return std.math.clamp(w, min_w, max_w);
}

test "column offsets and strip width" {
    const cols = [_]Column{ .{ .width = 100 }, .{ .width = 200 }, .{ .width = 50 } };
    try std.testing.expectEqual(@as(i32, 8), columnX(&cols, 0, 8));
    try std.testing.expectEqual(@as(i32, 116), columnX(&cols, 1, 8));
    try std.testing.expectEqual(@as(i32, 324), columnX(&cols, 2, 8));
    try std.testing.expectEqual(@as(i32, 382), stripWidth(&cols, 8));
}

test "ensureVisible scrolls minimally" {
    const cols = [_]Column{ .{ .width = 400 }, .{ .width = 400 }, .{ .width = 400 } };
    // view width 1000: column 0 visible at scroll 0
    try std.testing.expectEqual(@as(i32, 0), ensureVisible(&cols, 0, 0, 1000, 8));
    // column 2 spans 824..1224 -> needs scroll 232
    try std.testing.expectEqual(@as(i32, 232), ensureVisible(&cols, 2, 0, 1000, 8));
    // back to column 0
    try std.testing.expectEqual(@as(i32, 0), ensureVisible(&cols, 0, 232, 1000, 8));
}

test "tile rect splits column vertically" {
    const area = Rect{ .x = 0, .y = 0, .w = 1000, .h = 600 };
    const r0 = tileRect(area, 8, 500, 2, 0, 8, 0);
    const r1 = tileRect(area, 8, 500, 2, 1, 8, 0);
    try std.testing.expectEqual(@as(i32, 8), r0.x);
    try std.testing.expectEqual(@as(i32, 8), r0.y);
    try std.testing.expectEqual(@as(i32, 500), r0.w);
    try std.testing.expectEqual(r0.h, r1.h);
    try std.testing.expect(r1.y >= r0.y + r0.h);
    try std.testing.expect(r1.y + r1.h <= 600);
}
