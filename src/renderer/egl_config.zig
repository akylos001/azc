//! Pure EGL config selection helpers (no EGL calls), unit-testable.
//!
//! Mesa may return configs whose EGL_NATIVE_VISUAL_ID differs from the GBM
//! surface format (e.g. ABGR8888 or XRGB2101010 first). Creating a window
//! surface on a GBM surface with a mismatched config fails with EGL_BAD_MATCH,
//! so the compositor must scan all configs and pick one whose visual ID equals
//! the GBM format.
const std = @import("std");

/// fourcc codes, identical to GBM_FORMAT_XRGB8888 / GBM_FORMAT_ARGB8888.
fn fourcc(a: u8, b: u8, c: u8, d: u8) u32 {
    return @as(u32, a) | (@as(u32, b) << 8) | (@as(u32, c) << 16) | (@as(u32, d) << 24);
}
pub const format_xrgb8888: u32 = fourcc('X', 'R', '2', '4');
pub const format_argb8888: u32 = fourcc('A', 'R', '2', '4');

/// GBM formats to try, in order.
pub const format_order = [_]u32{ format_xrgb8888, format_argb8888 };

/// Index of the first config whose native visual ID equals `format`, or null.
pub fn findConfigForFormat(visual_ids: []const u32, format: u32) ?usize {
    for (visual_ids, 0..) |v, i| {
        if (v == format) return i;
    }
    return null;
}

pub const Choice = struct { format: u32, index: usize };

/// Pick a (GBM format, config index) pair: XRGB8888 first, then ARGB8888.
/// `format_available` says whether a GBM surface could be created for that format.
pub fn chooseFormatAndConfig(visual_ids: []const u32, format_available: [format_order.len]bool) ?Choice {
    for (format_order, 0..) |fmt, fi| {
        if (!format_available[fi]) continue;
        if (findConfigForFormat(visual_ids, fmt)) |idx| return .{ .format = fmt, .index = idx };
    }
    return null;
}

pub fn formatName(fmt: u32) []const u8 {
    return switch (fmt) {
        format_xrgb8888 => "XRGB8888",
        format_argb8888 => "ARGB8888",
        else => "other",
    };
}

test "visual id matching skips mismatched configs" {
    const abgr = fourcc('A', 'B', '2', '4');
    const xrgb2101010 = fourcc('X', 'R', '3', '0');
    const ids = [_]u32{ abgr, xrgb2101010, format_argb8888, format_xrgb8888 };
    try std.testing.expectEqual(@as(?usize, 3), findConfigForFormat(&ids, format_xrgb8888));
    try std.testing.expectEqual(@as(?usize, 2), findConfigForFormat(&ids, format_argb8888));
    try std.testing.expectEqual(@as(?usize, null), findConfigForFormat(ids[0..2], format_xrgb8888));
}

test "format fallback: XRGB8888 preferred, ARGB8888 fallback" {
    const ids_both = [_]u32{ format_argb8888, format_xrgb8888 };
    const a = chooseFormatAndConfig(&ids_both, .{ true, true }).?;
    try std.testing.expectEqual(format_xrgb8888, a.format);
    try std.testing.expectEqual(@as(usize, 1), a.index);

    const ids_argb = [_]u32{ fourcc('A', 'B', '2', '4'), format_argb8888 };
    const b = chooseFormatAndConfig(&ids_argb, .{ true, true }).?;
    try std.testing.expectEqual(format_argb8888, b.format);
    try std.testing.expectEqual(@as(usize, 1), b.index);

    // XRGB config exists but GBM could not create an XRGB surface -> ARGB.
    const c = chooseFormatAndConfig(&ids_both, .{ false, true }).?;
    try std.testing.expectEqual(format_argb8888, c.format);

    try std.testing.expect(chooseFormatAndConfig(&ids_both, .{ false, false }) == null);
    try std.testing.expect(chooseFormatAndConfig(&[_]u32{fourcc('A', 'B', '2', '4')}, .{ true, true }) == null);
}
