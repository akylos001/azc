//! Backend abstraction: headless (testing) or DRM/KMS (real session).
const headless = @import("headless.zig");
const drm = @import("drm.zig");
const output = @import("../output/output.zig");

pub const Headless = headless.Headless;
pub const Drm = drm.Drm;

pub const Kind = enum { headless, drm };

pub const Backend = union(Kind) {
    headless: Headless,
    drm: Drm,

    pub fn outputCount(self: *Backend) usize {
        return switch (self.*) {
            .headless => 1,
            .drm => |*d| d.output_count,
        };
    }

    pub fn outputInfo(self: *Backend, i: usize) *output.OutputInfo {
        return switch (self.*) {
            .headless => |*h| &h.info,
            .drm => |*d| &d.outputs[i].info,
        };
    }

    /// Turn display power on/off (DRM DPMS; tracked state on headless).
    pub fn setPower(self: *Backend, on: bool) void {
        switch (self.*) {
            .headless => |*h| h.setPower(on),
            .drm => |*d| d.setPower(on),
        }
    }

    pub fn isDisplayOn(self: *Backend) bool {
        return switch (self.*) {
            .headless => |*h| h.isDisplayOn(),
            .drm => |*d| d.isDisplayOn(),
        };
    }

    pub fn deinit(self: *Backend) void {
        switch (self.*) {
            .headless => |*h| h.deinit(),
            .drm => |*d| d.deinit(),
        }
    }
};
