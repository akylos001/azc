//! Idle tracking, built-in display sleep and idle-notification state.
//!
//! Pure logic (no DRM / Wayland calls) so it can be unit tested. Time values
//! are monotonic nanoseconds.
const std = @import("std");

pub const ns_per_ms: i128 = 1_000_000;
pub const ns_per_s: i128 = 1_000_000_000;

/// Default built-in display sleep timeout: 10 minutes. 0 disables it.
pub const default_display_sleep_secs: u32 = 600;

pub const Power = struct {
    /// Monotonic time of the last user input.
    last_input_ns: i128,
    /// Built-in display sleep timeout in seconds (0 = disabled).
    sleep_secs: u32 = default_display_sleep_secs,
    display_on: bool = true,
    /// Number of active idle inhibitors (zwp_idle_inhibitor_v1).
    inhibitors: u32 = 0,
    /// Key / button whose press woke the display; its release is absorbed too.
    absorbed_key: ?u32 = null,
    absorbed_button: ?u32 = null,

    pub fn init(now_ns: i128, sleep_secs: u32) Power {
        return .{ .last_input_ns = now_ns, .sleep_secs = sleep_secs };
    }

    pub fn timeoutNs(self: *const Power) i128 {
        return @as(i128, self.sleep_secs) * ns_per_s;
    }

    pub fn idleForNs(self: *const Power, now_ns: i128) i128 {
        return @max(0, now_ns - self.last_input_ns);
    }

    /// Record user activity. Returns true if the display was off and must be
    /// turned back on.
    pub fn noteActivity(self: *Power, now_ns: i128) bool {
        self.last_input_ns = now_ns;
        if (!self.display_on) {
            self.display_on = true;
            return true;
        }
        return false;
    }

    /// Whether the built-in timer should turn the display off now.
    pub fn shouldSleep(self: *const Power, now_ns: i128) bool {
        if (!self.display_on or self.sleep_secs == 0 or self.inhibitors > 0) return false;
        return self.idleForNs(now_ns) >= self.timeoutNs();
    }

    pub fn setDisplay(self: *Power, on: bool) void {
        self.display_on = on;
        if (on) {
            self.absorbed_key = null;
            self.absorbed_button = null;
        }
    }
};

/// One ext_idle_notification_v1 object.
pub const Notification = struct {
    timeout_ms: u32,
    /// Created with get_input_idle_notification: idle inhibitors are ignored.
    ignore_inhibitors: bool = false,
    idled: bool = false,

    pub const Event = enum { none, idled, resumed };

    /// Evaluate against the current idle state. Returns the event to send.
    pub fn evaluate(self: *Notification, p: *const Power, now_ns: i128) Event {
        const inhibited = !self.ignore_inhibitors and p.inhibitors > 0;
        // A zero timeout means "as soon as possible": idle immediately while inactive.
        const idle = !inhibited and (self.timeout_ms == 0 or p.idleForNs(now_ns) >= @as(i128, self.timeout_ms) * ns_per_ms);
        if (idle and !self.idled) {
            self.idled = true;
            return .idled;
        }
        if (!idle and self.idled) {
            self.idled = false;
            return .resumed;
        }
        return .none;
    }

    /// User activity arrived: an idled notification resumes.
    pub fn onActivity(self: *Notification) Event {
        if (self.idled) {
            self.idled = false;
            return .resumed;
        }
        return .none;
    }
};

/// wlr-output-power-management mode values.
pub const mode_off: u32 = 0;
pub const mode_on: u32 = 1;

/// Map a protocol power mode to display on/off; null = invalid mode.
pub fn modeToOn(mode: u32) ?bool {
    return switch (mode) {
        mode_off => false,
        mode_on => true,
        else => null,
    };
}

pub fn onToMode(on: bool) u32 {
    return if (on) mode_on else mode_off;
}

/// Input classification for wake absorption.
pub const InputEdge = enum { key_press, key_release, button_press, button_release, other };

/// Decide whether an input event must be swallowed because it only woke the
/// display. `was_off` is true if the display was off before this event.
pub fn absorbWakeInput(p: *Power, was_off: bool, edge: InputEdge, code: u32) bool {
    switch (edge) {
        .key_press => {
            if (was_off) {
                p.absorbed_key = code;
                return true;
            }
        },
        .key_release => {
            if (p.absorbed_key != null and p.absorbed_key.? == code) {
                p.absorbed_key = null;
                return true;
            }
            if (was_off) return true;
        },
        .button_press => {
            if (was_off) {
                p.absorbed_button = code;
                return true;
            }
        },
        .button_release => {
            if (p.absorbed_button != null and p.absorbed_button.? == code) {
                p.absorbed_button = null;
                return true;
            }
            if (was_off) return true;
        },
        .other => return was_off,
    }
    return false;
}

test "power: default timeout is 600s and fires after idle" {
    var p = Power.init(0, default_display_sleep_secs);
    try std.testing.expectEqual(@as(u32, 600), p.sleep_secs);
    try std.testing.expect(!p.shouldSleep(599 * ns_per_s));
    try std.testing.expect(p.shouldSleep(600 * ns_per_s));
}

test "power: activity resets the idle timer" {
    var p = Power.init(0, 600);
    try std.testing.expect(!p.noteActivity(500 * ns_per_s));
    try std.testing.expect(!p.shouldSleep(1099 * ns_per_s));
    try std.testing.expect(p.shouldSleep(1100 * ns_per_s));
}

test "power: zero timeout disables display sleep" {
    const p = Power.init(0, 0);
    try std.testing.expect(!p.shouldSleep(1_000_000 * ns_per_s));
}

test "power: inhibitor blocks built-in sleep" {
    var p = Power.init(0, 10);
    p.inhibitors = 1;
    try std.testing.expect(!p.shouldSleep(20 * ns_per_s));
    p.inhibitors = 0;
    try std.testing.expect(p.shouldSleep(20 * ns_per_s));
}

test "power: DPMS state transitions off by timer, on by input" {
    var p = Power.init(0, 10);
    try std.testing.expect(p.display_on);
    try std.testing.expect(p.shouldSleep(10 * ns_per_s));
    p.setDisplay(false);
    try std.testing.expect(!p.display_on);
    try std.testing.expect(!p.shouldSleep(30 * ns_per_s)); // already off
    try std.testing.expect(p.noteActivity(31 * ns_per_s)); // wake
    try std.testing.expect(p.display_on);
    try std.testing.expect(!p.noteActivity(32 * ns_per_s)); // already on
    try std.testing.expect(!p.shouldSleep(41 * ns_per_s));
    try std.testing.expect(p.shouldSleep(42 * ns_per_s));
}

test "power: waking key press and its release are absorbed" {
    var p = Power.init(0, 10);
    p.setDisplay(false);
    const was_off = !p.display_on;
    _ = p.noteActivity(20 * ns_per_s);
    try std.testing.expect(absorbWakeInput(&p, was_off, .key_press, 30));
    // release of the waking key is absorbed even though display is on now
    try std.testing.expect(absorbWakeInput(&p, false, .key_release, 30));
    // next press is delivered normally
    try std.testing.expect(!absorbWakeInput(&p, false, .key_press, 30));
    try std.testing.expect(!absorbWakeInput(&p, false, .key_release, 30));
}

test "power: waking button and motion are absorbed, later input is not" {
    var p = Power.init(0, 10);
    try std.testing.expect(absorbWakeInput(&p, true, .button_press, 0x110));
    try std.testing.expect(absorbWakeInput(&p, false, .button_release, 0x110));
    try std.testing.expect(!absorbWakeInput(&p, false, .other, 0));
    try std.testing.expect(absorbWakeInput(&p, true, .other, 0));
}

test "idle notification: idled then resumed state machine" {
    var p = Power.init(0, 600);
    var n = Notification{ .timeout_ms = 1000 };
    try std.testing.expectEqual(Notification.Event.none, n.evaluate(&p, 999 * ns_per_ms));
    try std.testing.expectEqual(Notification.Event.idled, n.evaluate(&p, 1000 * ns_per_ms));
    try std.testing.expectEqual(Notification.Event.none, n.evaluate(&p, 5000 * ns_per_ms));
    try std.testing.expectEqual(Notification.Event.resumed, n.onActivity());
    try std.testing.expectEqual(Notification.Event.none, n.onActivity());
    _ = p.noteActivity(5000 * ns_per_ms);
    try std.testing.expectEqual(Notification.Event.none, n.evaluate(&p, 5500 * ns_per_ms));
    try std.testing.expectEqual(Notification.Event.idled, n.evaluate(&p, 6000 * ns_per_ms));
    // activity evaluated through evaluate() also resumes
    _ = p.noteActivity(6000 * ns_per_ms);
    try std.testing.expectEqual(Notification.Event.resumed, n.evaluate(&p, 6001 * ns_per_ms));
}

test "idle notification: inhibitors only affect non-input notifications" {
    var p = Power.init(0, 600);
    p.inhibitors = 1;
    var normal = Notification{ .timeout_ms = 100 };
    var input = Notification{ .timeout_ms = 100, .ignore_inhibitors = true };
    try std.testing.expectEqual(Notification.Event.none, normal.evaluate(&p, ns_per_s));
    try std.testing.expectEqual(Notification.Event.idled, input.evaluate(&p, ns_per_s));
    p.inhibitors = 0;
    try std.testing.expectEqual(Notification.Event.idled, normal.evaluate(&p, ns_per_s));
}

test "idle notification: zero timeout idles as soon as possible" {
    const p = Power.init(0, 600);
    var n = Notification{ .timeout_ms = 0 };
    try std.testing.expectEqual(Notification.Event.idled, n.evaluate(&p, 0));
}

test "output power: protocol mode mapping" {
    try std.testing.expectEqual(@as(?bool, false), modeToOn(0));
    try std.testing.expectEqual(@as(?bool, true), modeToOn(1));
    try std.testing.expectEqual(@as(?bool, null), modeToOn(2));
    try std.testing.expectEqual(@as(u32, 0), onToMode(false));
    try std.testing.expectEqual(@as(u32, 1), onToMode(true));
    // client turns the output off, input turns it back on
    var p = Power.init(0, 0);
    p.setDisplay(modeToOn(mode_off).?);
    try std.testing.expect(!p.display_on);
    try std.testing.expect(p.noteActivity(5));
    try std.testing.expectEqual(mode_on, onToMode(p.display_on));
    p.setDisplay(modeToOn(mode_on).?);
    try std.testing.expect(p.display_on);
}
