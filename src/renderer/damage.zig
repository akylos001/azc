//! Damage tracking: accumulates damaged rectangles between frames and
//! collapses to the bounding box when the list overflows.
const std = @import("std");
const window = @import("../window/window.zig");
pub const Rect = window.Rect;

pub const max_rects = 32;

pub const DamageTracker = struct {
    rects: [max_rects]Rect = undefined,
    len: usize = 0,
    full: bool = true,
    bounds: Rect = .{},

    pub fn add(self: *DamageTracker, r: Rect) void {
        if (r.w <= 0 or r.h <= 0 or self.full) return;
        if (self.len == max_rects) {
            self.collapse();
            self.rects[0] = unionRect(self.rects[0], r);
            return;
        }
        self.rects[self.len] = r;
        self.len += 1;
    }

    pub fn damageFull(self: *DamageTracker) void {
        self.full = true;
        self.len = 0;
    }

    pub fn isEmpty(self: *const DamageTracker) bool {
        return !self.full and self.len == 0;
    }

    fn collapse(self: *DamageTracker) void {
        if (self.len == 0) return;
        var u = self.rects[0];
        for (self.rects[1..self.len]) |r| u = unionRect(u, r);
        self.rects[0] = u;
        self.len = 1;
    }

    /// Bounding box of pending damage, or the whole output if fully damaged.
    pub fn boundingBox(self: *const DamageTracker, output: Rect) Rect {
        if (self.full or self.len == 0) return output;
        var u = self.rects[0];
        for (self.rects[1..self.len]) |r| u = unionRect(u, r);
        return u;
    }

    pub fn reset(self: *DamageTracker) void {
        self.len = 0;
        self.full = false;
    }
};

pub fn unionRect(a: Rect, b: Rect) Rect {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.w, b.x + b.w);
    const y1 = @max(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

test "damage tracker" {
    var d = DamageTracker{};
    d.reset();
    try std.testing.expect(d.isEmpty());
    d.add(.{ .x = 0, .y = 0, .w = 10, .h = 10 });
    d.add(.{ .x = 20, .y = 20, .w = 10, .h = 10 });
    const bb = d.boundingBox(.{ .w = 100, .h = 100 });
    try std.testing.expectEqual(@as(i32, 30), bb.w);
    for (0..100) |_| d.add(.{ .x = 1, .y = 1, .w = 2, .h = 2 });
    try std.testing.expect(d.len <= max_rects);
    d.damageFull();
    try std.testing.expect(!d.isEmpty());
}
