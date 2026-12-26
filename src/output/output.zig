//! Output (monitor) description.
const window = @import("../window/window.zig");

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
};
