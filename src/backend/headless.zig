//! Headless backend: no TTY, no GPU, no input devices. Composes frames with
//! the pixman software renderer into memory. Used for tests, CI and for
//! verifying Wayland clients (AZS / AZG) without taking over a console.
const std = @import("std");
const software = @import("../renderer/software.zig");
const output = @import("../output/output.zig");
const log = @import("../core/log.zig");

pub const Headless = struct {
    renderer: software.SoftwareRenderer,
    info: output.OutputInfo,
    frames: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, width: i32, height: i32) !Headless {
        var info = output.OutputInfo{ .id = 1, .width = width, .height = height };
        info.setName("HEADLESS-1");
        const r = try software.SoftwareRenderer.init(gpa, width, height);
        log.info("headless backend: virtual output {d}x{d}", .{ width, height });
        return .{ .renderer = r, .info = info };
    }

    pub fn deinit(self: *Headless) void {
        self.renderer.deinit();
    }

    pub fn present(self: *Headless) void {
        self.frames += 1;
    }
};
