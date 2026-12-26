//! Window model shared by the window manager and the Wayland layer.
const std = @import("std");

pub const WindowId = u64;

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn contains(r: Rect, px: i32, py: i32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }

    pub fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
    }
};

pub const Role = enum { toplevel, popup, layer };

/// A managed top-level window.
pub const Window = struct {
    id: WindowId,
    floating: bool = false,
    fullscreen: bool = false,
    /// Geometry used while floating (output-local coordinates).
    float_rect: Rect = .{ .x = 80, .y = 80, .w = 800, .h = 600 },
    min_w: i32 = 0,
    min_h: i32 = 0,
    max_w: i32 = 0,
    max_h: i32 = 0,
};

/// Result of layout: where a window should be placed.
pub const Placement = struct {
    id: WindowId,
    rect: Rect,
    /// Size the client should be configured to (content size).
    content_w: i32,
    content_h: i32,
    visible: bool,
    focused: bool,
    fullscreen: bool,
    floating: bool,
};
