//! DMA-BUF helpers: EGL image attribute list construction (pure, testable) and
//! runtime import through EGL_EXT_image_dma_buf_import.
const std = @import("std");
const c = @import("c");

pub const EGL_LINUX_DMA_BUF_EXT: c.EGLenum = 0x3270;
pub const EGL_LINUX_DRM_FOURCC_EXT: c.EGLint = 0x3271;
pub const EGL_DMA_BUF_PLANE0_FD_EXT: c.EGLint = 0x3272;
pub const EGL_DMA_BUF_PLANE0_OFFSET_EXT: c.EGLint = 0x3273;
pub const EGL_DMA_BUF_PLANE0_PITCH_EXT: c.EGLint = 0x3274;
pub const EGL_DMA_BUF_PLANE1_FD_EXT: c.EGLint = 0x3275;
pub const EGL_DMA_BUF_PLANE1_OFFSET_EXT: c.EGLint = 0x3276;
pub const EGL_DMA_BUF_PLANE1_PITCH_EXT: c.EGLint = 0x3277;
pub const EGL_DMA_BUF_PLANE2_FD_EXT: c.EGLint = 0x3278;
pub const EGL_DMA_BUF_PLANE2_OFFSET_EXT: c.EGLint = 0x3279;
pub const EGL_DMA_BUF_PLANE2_PITCH_EXT: c.EGLint = 0x327A;
pub const EGL_DMA_BUF_PLANE3_FD_EXT: c.EGLint = 0x3440;
pub const EGL_DMA_BUF_PLANE3_OFFSET_EXT: c.EGLint = 0x3441;
pub const EGL_DMA_BUF_PLANE3_PITCH_EXT: c.EGLint = 0x3442;
pub const EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT: c.EGLint = 0x3443;
pub const EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT: c.EGLint = 0x3444;
pub const EGL_WIDTH: c.EGLint = 0x3057;
pub const EGL_HEIGHT: c.EGLint = 0x3056;
pub const EGL_NONE: c.EGLint = 0x3038;

pub const mod_invalid: u64 = 0x00ff_ffff_ffff_ffff;
pub const mod_linear: u64 = 0;

const plane_fd = [4]c.EGLint{ EGL_DMA_BUF_PLANE0_FD_EXT, EGL_DMA_BUF_PLANE1_FD_EXT, EGL_DMA_BUF_PLANE2_FD_EXT, EGL_DMA_BUF_PLANE3_FD_EXT };
const plane_off = [4]c.EGLint{ EGL_DMA_BUF_PLANE0_OFFSET_EXT, EGL_DMA_BUF_PLANE1_OFFSET_EXT, EGL_DMA_BUF_PLANE2_OFFSET_EXT, EGL_DMA_BUF_PLANE3_OFFSET_EXT };
const plane_pitch = [4]c.EGLint{ EGL_DMA_BUF_PLANE0_PITCH_EXT, EGL_DMA_BUF_PLANE1_PITCH_EXT, EGL_DMA_BUF_PLANE2_PITCH_EXT, EGL_DMA_BUF_PLANE3_PITCH_EXT };
const plane_mod_lo = [4]c.EGLint{ 0x3443, 0x3445, 0x3447, 0x3449 };
const plane_mod_hi = [4]c.EGLint{ 0x3444, 0x3446, 0x3448, 0x344A };

pub const Plane = struct { fd: c_int = -1, offset: u32 = 0, stride: u32 = 0 };

pub const ImageDesc = struct {
    width: i32,
    height: i32,
    fourcc: u32,
    modifier: u64 = mod_invalid,
    planes: [4]Plane = @splat(.{}),
    plane_count: u8 = 1,
};

/// Maximum attribute list length: width/height/fourcc + 4 planes * 5 pairs + NONE.
pub const max_attribs = 6 + 4 * 10 + 2;

/// Build the EGL_LINUX_DMA_BUF_EXT attribute list. Returns the used slice.
pub fn buildAttribs(d: ImageDesc, out: *[max_attribs]c.EGLint) []c.EGLint {
    var n: usize = 0;
    const put = struct {
        fn f(o: *[max_attribs]c.EGLint, i: *usize, k: c.EGLint, v: c.EGLint) void {
            o[i.*] = k;
            o[i.* + 1] = v;
            i.* += 2;
        }
    }.f;
    put(out, &n, EGL_WIDTH, d.width);
    put(out, &n, EGL_HEIGHT, d.height);
    put(out, &n, EGL_LINUX_DRM_FOURCC_EXT, @bitCast(d.fourcc));
    const count = @min(d.plane_count, 4);
    var p: usize = 0;
    while (p < count) : (p += 1) {
        const pl = d.planes[p];
        put(out, &n, plane_fd[p], pl.fd);
        put(out, &n, plane_off[p], @bitCast(pl.offset));
        put(out, &n, plane_pitch[p], @bitCast(pl.stride));
        if (d.modifier != mod_invalid) {
            put(out, &n, plane_mod_lo[p], @bitCast(@as(u32, @truncate(d.modifier))));
            put(out, &n, plane_mod_hi[p], @bitCast(@as(u32, @truncate(d.modifier >> 32))));
        }
    }
    out[n] = EGL_NONE;
    n += 1;
    return out[0..n];
}

/// DRM fourcc formats whose pixels have no alpha (treat as opaque).
pub fn isOpaqueFourcc(f: u32) bool {
    const xrgb: u32 = 0x34325258; // XR24
    const xbgr: u32 = 0x34324258; // XB24
    const xbgr2101010: u32 = 0x30334258;
    const xrgb2101010: u32 = 0x30335258;
    return f == xrgb or f == xbgr or f == xbgr2101010 or f == xrgb2101010;
}

const CreateImageFn = *const fn (c.EGLDisplay, c.EGLContext, c.EGLenum, c.EGLClientBuffer, [*c]const c.EGLint) callconv(.c) c.EGLImage;
const DestroyImageFn = *const fn (c.EGLDisplay, c.EGLImage) callconv(.c) c.EGLBoolean;
const TargetTexFn = *const fn (c.GLenum, c.GLeglImageOES) callconv(.c) void;

var create_image: ?CreateImageFn = null;
var destroy_image: ?DestroyImageFn = null;
var target_tex: ?TargetTexFn = null;
var loaded = false;

fn load() void {
    if (loaded) return;
    loaded = true;
    if (c.eglGetProcAddress("eglCreateImageKHR")) |p| create_image = @ptrCast(p);
    if (c.eglGetProcAddress("eglDestroyImageKHR")) |p| destroy_image = @ptrCast(p);
    if (c.eglGetProcAddress("glEGLImageTargetTexture2DOES")) |p| target_tex = @ptrCast(p);
}

pub fn importSupported() bool {
    load();
    return create_image != null and destroy_image != null and target_tex != null;
}

/// Import a DMA-BUF into `texture` (bound by caller). Returns the EGLImage, or null.
pub fn importToTexture(dpy: c.EGLDisplay, texture: c.GLuint, d: ImageDesc) ?c.EGLImage {
    load();
    const ci = create_image orelse return null;
    const tt = target_tex orelse return null;
    var attribs: [max_attribs]c.EGLint = undefined;
    const list = buildAttribs(d, &attribs);
    const img = ci(dpy, c.EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, null, list.ptr);
    if (img == null) return null;
    c.glBindTexture(c.GL_TEXTURE_2D, texture);
    tt(c.GL_TEXTURE_2D, img);
    return img;
}

pub fn destroyImage(dpy: c.EGLDisplay, img: c.EGLImage) void {
    if (destroy_image) |di| _ = di(dpy, img);
}

test "dmabuf attribs without modifier" {
    var out: [max_attribs]c.EGLint = undefined;
    const list = buildAttribs(.{ .width = 64, .height = 32, .fourcc = 0x34325258, .planes = .{ .{ .fd = 7, .offset = 0, .stride = 256 }, .{}, .{}, .{} } }, &out);
    // width,height,fourcc (6) + one plane fd/off/pitch (6) + NONE
    try std.testing.expectEqual(@as(usize, 13), list.len);
    try std.testing.expectEqual(EGL_WIDTH, list[0]);
    try std.testing.expectEqual(@as(c.EGLint, 64), list[1]);
    try std.testing.expectEqual(@as(c.EGLint, 7), list[7]);
    try std.testing.expectEqual(@as(c.EGLint, 256), list[11]);
    try std.testing.expectEqual(EGL_NONE, list[list.len - 1]);
}

test "dmabuf attribs with modifier and multiple planes" {
    var out: [max_attribs]c.EGLint = undefined;
    const m: u64 = 0x0100_0000_0000_0002;
    const list = buildAttribs(.{
        .width = 8,
        .height = 8,
        .fourcc = 0x3231564e,
        .modifier = m,
        .plane_count = 2,
        .planes = .{ .{ .fd = 3, .stride = 8 }, .{ .fd = 3, .offset = 64, .stride = 8 }, .{}, .{} },
    }, &out);
    try std.testing.expectEqual(@as(usize, 6 + 2 * 10 + 1), list.len);
    var found_hi = false;
    var i: usize = 0;
    while (i + 1 < list.len) : (i += 2) {
        if (list[i] == EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT) {
            found_hi = true;
            try std.testing.expectEqual(@as(c.EGLint, 0x0100_0000), list[i + 1]);
        }
    }
    try std.testing.expect(found_hi);
    try std.testing.expect(isOpaqueFourcc(0x34325258));
    try std.testing.expect(!isOpaqueFourcc(0x34325241));
}
