//! CPU compositor based on pixman. Used by the headless backend and as a
//! fallback for the DRM backend when EGL/GLES is unavailable.
const std = @import("std");
const c = @import("c");
const window = @import("../window/window.zig");

pub const Rect = window.Rect;

/// A source image in 32-bit BGRA/BGRX (wl_shm ARGB8888/XRGB8888) memory.
pub const Source = struct {
    data: [*]const u8,
    width: i32,
    height: i32,
    stride: i32,
    opaque_format: bool,
};

pub const SoftwareRenderer = struct {
    gpa: std.mem.Allocator,
    width: i32,
    height: i32,
    pixels: []u32,
    image: ?*c.pixman_image_t,
    frames: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, width: i32, height: i32) !SoftwareRenderer {
        const pixels = try gpa.alloc(u32, @intCast(width * height));
        @memset(pixels, 0xff000000);
        const img = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, width, height, pixels.ptr, width * 4);
        if (img == null) {
            gpa.free(pixels);
            return error.PixmanImageFailed;
        }
        return .{ .gpa = gpa, .width = width, .height = height, .pixels = pixels, .image = img };
    }

    pub fn deinit(self: *SoftwareRenderer) void {
        if (self.image) |i| _ = c.pixman_image_unref(i);
        self.gpa.free(self.pixels);
    }

    pub fn resize(self: *SoftwareRenderer, width: i32, height: i32) !void {
        if (width == self.width and height == self.height) return;
        const gpa = self.gpa;
        self.deinit();
        self.* = try init(gpa, width, height);
    }

    pub fn clear(self: *SoftwareRenderer, argb: u32) void {
        @memset(self.pixels, argb | 0xff000000);
    }

    pub fn fillRect(self: *SoftwareRenderer, r: Rect, argb: u32) void {
        const color = c.pixman_color_t{
            .red = @as(u16, @intCast((argb >> 16) & 0xff)) * 257,
            .green = @as(u16, @intCast((argb >> 8) & 0xff)) * 257,
            .blue = @as(u16, @intCast(argb & 0xff)) * 257,
            .alpha = 0xffff,
        };
        var rect = c.pixman_rectangle16_t{
            .x = @intCast(std.math.clamp(r.x, -32000, 32000)),
            .y = @intCast(std.math.clamp(r.y, -32000, 32000)),
            .width = @intCast(std.math.clamp(r.w, 0, 32000)),
            .height = @intCast(std.math.clamp(r.h, 0, 32000)),
        };
        _ = c.pixman_image_fill_rectangles(c.PIXMAN_OP_SRC, self.image, &color, 1, &rect);
    }

    /// Blit a client buffer at (x, y), scaled to (dst_w, dst_h) with nearest neighbour.
    pub fn blit(self: *SoftwareRenderer, src: Source, x: i32, y: i32, dst_w: i32, dst_h: i32) void {
        if (src.width <= 0 or src.height <= 0 or dst_w <= 0 or dst_h <= 0) return;
        if (dst_w == src.width and dst_h == src.height) {
            const img = c.pixman_image_create_bits_no_clear(
                if (src.opaque_format) c.PIXMAN_x8r8g8b8 else c.PIXMAN_a8r8g8b8,
                src.width,
                src.height,
                @ptrCast(@alignCast(@constCast(src.data))),
                src.stride,
            ) orelse return;
            defer _ = c.pixman_image_unref(img);
            const op: c.pixman_op_t = if (src.opaque_format) c.PIXMAN_OP_SRC else c.PIXMAN_OP_OVER;
            c.pixman_image_composite32(op, img, null, self.image, 0, 0, 0, 0, x, y, dst_w, dst_h);
            return;
        }
        // Scaled path: nearest neighbour copy.
        var dy: i32 = 0;
        while (dy < dst_h) : (dy += 1) {
            const ty = y + dy;
            if (ty < 0 or ty >= self.height) continue;
            const sy = @divFloor(dy * src.height, dst_h);
            var dx: i32 = 0;
            while (dx < dst_w) : (dx += 1) {
                const tx = x + dx;
                if (tx < 0 or tx >= self.width) continue;
                const sx = @divFloor(dx * src.width, dst_w);
                const sp: *const u32 = @ptrCast(@alignCast(src.data + @as(usize, @intCast(sy * src.stride + sx * 4))));
                const s = sp.*;
                const di: usize = @intCast(ty * self.width + tx);
                if (src.opaque_format) {
                    self.pixels[di] = s | 0xff000000;
                } else {
                    self.pixels[di] = blend(self.pixels[di], s);
                }
            }
        }
    }

    /// Copy the composed frame into a destination buffer with the given stride (bytes).
    pub fn copyTo(self: *const SoftwareRenderer, dst: [*]u8, dst_stride: i32) void {
        var y: i32 = 0;
        while (y < self.height) : (y += 1) {
            const src = self.pixels[@intCast(y * self.width)..][0..@intCast(self.width)];
            const d = dst + @as(usize, @intCast(y * dst_stride));
            @memcpy(d[0..@intCast(self.width * 4)], std.mem.sliceAsBytes(src));
        }
    }

    pub fn checksum(self: *const SoftwareRenderer) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(self.pixels));
    }
};

fn blend(dst: u32, src: u32) u32 {
    const a = (src >> 24) & 0xff;
    if (a == 255) return src | 0xff000000;
    if (a == 0) return dst;
    var out: u32 = 0xff000000;
    inline for (.{ 0, 8, 16 }) |shift| {
        const s = (src >> shift) & 0xff;
        const d = (dst >> shift) & 0xff;
        const v = @min(255, s + (d * (255 - a) + 127) / 255);
        out |= @as(u32, v) << @intCast(shift);
    }
    return out;
}

test "software renderer clears and blits" {
    var r = try SoftwareRenderer.init(std.testing.allocator, 16, 16);
    defer r.deinit();
    r.clear(0xff102030);
    try std.testing.expectEqual(@as(u32, 0xff102030), r.pixels[0]);
    var buf: [4]u32 = @splat(0xffff0000);
    r.blit(.{ .data = @ptrCast(&buf), .width = 2, .height = 2, .stride = 8, .opaque_format = true }, 4, 4, 2, 2);
    try std.testing.expectEqual(@as(u32, 0xffff0000), r.pixels[4 * 16 + 4]);
    try std.testing.expectEqual(@as(u32, 0xff102030), r.pixels[0]);
}
