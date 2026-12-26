//! Built-in arrow mouse cursor: white fill with a 1px dark outline (~16x22).
//! Drawn by the compositor on top of every window and layer surface so the
//! pointer is always visible, even when clients never call set_cursor.
const std = @import("std");
const software = @import("software.zig");
const gles = @import("gles.zig");

pub const width: i32 = 16;
pub const height: i32 = 22;

/// '.' transparent, 'X' outline (black), 'o' fill (white).
pub const shape = [_][]const u8{
    "X...............",
    "XX..............",
    "XoX.............",
    "XooX............",
    "XoooX...........",
    "XooooX..........",
    "XoooooX.........",
    "XooooooX........",
    "XoooooooX.......",
    "XooooooooX......",
    "XoooooooooX.....",
    "XooooooooooX....",
    "XoooooooXXXXX...",
    "XooooXooX.......",
    "XoooXXooX.......",
    "XooX..XooX......",
    "XoX...XooX......",
    "XX.....XooX.....",
    "X......XooX.....",
    "........XooX....",
    "........XooX....",
    ".........XX.....",
};

pub const Pixel = enum { transparent, outline, fill };

pub fn pixelAt(x: usize, y: usize) Pixel {
    if (y >= shape.len or x >= shape[y].len) return .transparent;
    return switch (shape[y][x]) {
        'X' => .outline,
        'o' => .fill,
        else => .transparent,
    };
}

/// Clamp a pointer coordinate into [0, size-1].
pub fn clampCoord(v: f64, size: i32) f64 {
    const max: f64 = @floatFromInt(@max(size - 1, 0));
    if (!(v > 0)) return 0; // also maps NaN to 0
    return @min(v, max);
}

pub fn drawSoftware(r: *software.SoftwareRenderer, px: i32, py: i32) void {
    var y: i32 = 0;
    while (y < height) : (y += 1) {
        const ty = py + y;
        if (ty < 0 or ty >= r.height) continue;
        var x: i32 = 0;
        while (x < width) : (x += 1) {
            const tx = px + x;
            if (tx < 0 or tx >= r.width) continue;
            const color: u32 = switch (pixelAt(@intCast(x), @intCast(y))) {
                .transparent => continue,
                .outline => 0xff000000,
                .fill => 0xffffffff,
            };
            r.pixels[@intCast(ty * r.width + tx)] = color;
        }
    }
}

pub fn drawGl(g: *gles.GlesRenderer, px: i32, py: i32) void {
    drawGlScaled(g, px, py, 1);
}

pub fn drawGlScaled(g: *gles.GlesRenderer, px: i32, py: i32, scale_in: i32) void {
    const sc = @max(1, scale_in);
    var y: i32 = 0;
    while (y < height) : (y += 1) {
        var x: i32 = 0;
        while (x < width) : (x += 1) {
            const p = pixelAt(@intCast(x), @intCast(y));
            if (p == .transparent) continue;
            // Merge horizontal runs of the same colour into one rectangle.
            var run: i32 = 1;
            while (x + run < width and pixelAt(@intCast(x + run), @intCast(y)) == p) run += 1;
            g.drawRect(px + x * sc, py + y * sc, run * sc, sc, if (p == .outline) 0xff000000 else 0xffffffff);
            x += run - 1;
        }
    }
}

test "cursor shape dimensions and colours" {
    try std.testing.expectEqual(@as(usize, @intCast(height)), shape.len);
    for (shape) |row| try std.testing.expectEqual(@as(usize, @intCast(width)), row.len);
    try std.testing.expectEqual(Pixel.outline, pixelAt(0, 0));
    try std.testing.expectEqual(Pixel.fill, pixelAt(1, 2));
    try std.testing.expectEqual(Pixel.transparent, pixelAt(15, 0));
}

test "cursor clamping keeps pointer inside output" {
    try std.testing.expectEqual(@as(f64, 0), clampCoord(-5, 1920));
    try std.testing.expectEqual(@as(f64, 1919), clampCoord(5000, 1920));
    try std.testing.expectEqual(@as(f64, 42), clampCoord(42, 1920));
    try std.testing.expectEqual(@as(f64, 0), clampCoord(std.math.nan(f64), 1920));
}

test "cursor is drawn into software framebuffer and clipped at edges" {
    var r = try software.SoftwareRenderer.init(std.testing.allocator, 64, 64);
    defer r.deinit();
    r.clear(0xff102030);
    drawSoftware(&r, 10, 10);
    try std.testing.expectEqual(@as(u32, 0xff000000), r.pixels[10 * 64 + 10]);
    try std.testing.expectEqual(@as(u32, 0xffffffff), r.pixels[12 * 64 + 11]);
    try std.testing.expectEqual(@as(u32, 0xff102030), r.pixels[0]);
    // partially off-screen must not crash or write out of bounds
    drawSoftware(&r, 60, 60);
    drawSoftware(&r, -5, -5);
    try std.testing.expectEqual(@as(u32, 0xff000000), r.pixels[0]);
}
