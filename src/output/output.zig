//! Output (monitor) description.
const std = @import("std");
const window = @import("../window/window.zig");

/// Recommended integer wl_output scale for a physical panel resolution.
/// 2560x1440, 2560x1600, 3840x2160 (4K) and larger default to scale 2 so
/// Wayland HiDPI clients render sharp native-resolution buffers while the
/// logical workspace stays comfortably sized (e.g. 1920x1080 on 4K).
pub fn defaultScale(width: i32, height: i32) i32 {
    if (width >= 2560 and height >= 1440) return 2;
    return 1;
}

pub const OutputInfo = struct {
    id: u32,
    name: [32]u8 = @splat(0),
    name_len: usize = 0,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 1920,
    height: i32 = 1080,
    refresh_mhz: i32 = 60000,
    scale: i32 = 1,
    /// Physical size in millimetres.
    phys_w: i32 = 0,
    phys_h: i32 = 0,

    pub fn setName(self: *OutputInfo, n: []const u8) void {
        const len = @min(n.len, self.name.len - 1);
        @memcpy(self.name[0..len], n[0..len]);
        self.name[len] = 0;
        self.name_len = len;
    }

    pub fn nameSlice(self: *const OutputInfo) [:0]const u8 {
        return self.name[0..self.name_len :0];
    }

    pub fn rect(self: *const OutputInfo) window.Rect {
        return .{ .x = self.x, .y = self.y, .w = self.width, .h = self.height };
    }

    pub fn logicalWidth(self: *const OutputInfo) i32 {
        return @max(1, @divTrunc(self.width, @max(1, self.scale)));
    }

    pub fn logicalHeight(self: *const OutputInfo) i32 {
        return @max(1, @divTrunc(self.height, @max(1, self.scale)));
    }

    pub fn logicalRect(self: *const OutputInfo) window.Rect {
        return .{ .x = self.x, .y = self.y, .w = self.logicalWidth(), .h = self.logicalHeight() };
    }
};

test "defaultScale picks 2 for 4K/HiDPI and 1 for 1080p" {
    try std.testing.expectEqual(@as(i32, 1), defaultScale(1920, 1080));
    try std.testing.expectEqual(@as(i32, 1), defaultScale(1280, 720));
    try std.testing.expectEqual(@as(i32, 2), defaultScale(2560, 1440));
    try std.testing.expectEqual(@as(i32, 2), defaultScale(2560, 1600));
    try std.testing.expectEqual(@as(i32, 2), defaultScale(3840, 2160));
    const o = OutputInfo{ .id = 1, .width = 3840, .height = 2160, .scale = defaultScale(3840, 2160) };
    try std.testing.expectEqual(@as(i32, 1920), o.logicalWidth());
    try std.testing.expectEqual(@as(i32, 1080), o.logicalHeight());
}
