//! libinput context whose devices are opened through libseat.
const std = @import("std");
const c = @import("c");
const log = @import("../core/log.zig");

pub const DeviceOpener = struct {
    open: *const fn (ctx: *anyopaque, path: [*:0]const u8, flags: c_int) c_int,
    close: *const fn (ctx: *anyopaque, fd: c_int) void,
    ctx: *anyopaque,
};

var opener: ?DeviceOpener = null;

fn openRestricted(path: [*c]const u8, flags: c_int, _: ?*anyopaque) callconv(.c) c_int {
    const o = opener orelse return -1;
    return o.open(o.ctx, @ptrCast(path), flags);
}

fn closeRestricted(fd: c_int, _: ?*anyopaque) callconv(.c) void {
    const o = opener orelse return;
    o.close(o.ctx, fd);
}

const interface = c.struct_libinput_interface{
    .open_restricted = openRestricted,
    .close_restricted = closeRestricted,
};

pub const Input = struct {
    li: ?*c.struct_libinput = null,
    udev: ?*c.struct_udev = null,

    pub fn init(seat_name: [*:0]const u8, o: DeviceOpener) !Input {
        opener = o;
        const udev = c.udev_new() orelse return error.UdevFailed;
        const li = c.libinput_udev_create_context(&interface, null, udev) orelse {
            _ = c.udev_unref(udev);
            return error.LibinputFailed;
        };
        if (c.libinput_udev_assign_seat(li, seat_name) != 0) {
            _ = c.libinput_unref(li);
            _ = c.udev_unref(udev);
            return error.AssignSeatFailed;
        }
        log.info("libinput initialised on seat {s}", .{std.mem.span(seat_name)});
        return .{ .li = li, .udev = udev };
    }

    pub fn deinit(self: *Input) void {
        if (self.li) |li| _ = c.libinput_unref(li);
        if (self.udev) |u| _ = c.udev_unref(u);
        self.li = null;
    }

    pub fn fd(self: *Input) c_int {
        return c.libinput_get_fd(self.li);
    }

    pub fn dispatch(self: *Input) void {
        _ = c.libinput_dispatch(self.li);
    }

    pub fn suspendInput(self: *Input) void {
        c.libinput_suspend(self.li);
    }

    pub fn resumeInput(self: *Input) void {
        _ = c.libinput_resume(self.li);
    }

    pub fn nextEvent(self: *Input) ?*c.struct_libinput_event {
        return c.libinput_get_event(self.li);
    }
};

pub const EventKind = enum { none, device_added, device_removed, key, motion, motion_absolute, button, axis };

pub fn classify(ev: ?*c.struct_libinput_event) EventKind {
    const t = c.libinput_event_get_type(ev);
    if (t == c.LIBINPUT_EVENT_DEVICE_ADDED) return .device_added;
    if (t == c.LIBINPUT_EVENT_DEVICE_REMOVED) return .device_removed;
    if (t == c.LIBINPUT_EVENT_KEYBOARD_KEY) return .key;
    if (t == c.LIBINPUT_EVENT_POINTER_MOTION) return .motion;
    if (t == c.LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE) return .motion_absolute;
    if (t == c.LIBINPUT_EVENT_POINTER_BUTTON) return .button;
    if (t == c.LIBINPUT_EVENT_POINTER_AXIS) return .axis;
    return .none;
}
