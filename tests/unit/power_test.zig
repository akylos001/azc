//! Display sleep / DPMS / idle protocol tests.
const std = @import("std");
const c = @import("c");
const azc = @import("azc");

test "config: display_sleep_secs defaults to 600 (10 minutes)" {
    var cfg = azc.config.Config.init(std.testing.allocator);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u32, 600), cfg.display_sleep_secs);
}

test "config: display_sleep_secs and aliases parse, invalid keeps default" {
    var cfg = azc.config.Config.init(std.testing.allocator);
    defer cfg.deinit();
    _ = try cfg.parse("[power]\ndisplay_sleep_secs = 300\n");
    try std.testing.expectEqual(@as(u32, 300), cfg.display_sleep_secs);
    _ = try cfg.parse("dpms_timeout_secs = 0\n");
    try std.testing.expectEqual(@as(u32, 0), cfg.display_sleep_secs);
    _ = try cfg.parse("display_sleep = 1200 # twenty minutes\n");
    try std.testing.expectEqual(@as(u32, 1200), cfg.display_sleep_secs);
    const before = cfg.warnings;
    _ = try cfg.parse("display_sleep_secs = soon\n");
    try std.testing.expectEqual(@as(u32, 1200), cfg.display_sleep_secs);
    try std.testing.expect(cfg.warnings > before);
}

test "cli: --display-sleep overrides config" {
    const o = try azc.cli.parse(&.{ "azc", "--display-sleep", "60" });
    try std.testing.expectEqual(@as(u32, 60), o.display_sleep_secs.?);
    const z = try azc.cli.parse(&.{ "azc", "--display-sleep=0" });
    try std.testing.expectEqual(@as(u32, 0), z.display_sleep_secs.?);
}

fn ifaceName(i: *const c.wl_interface) []const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(i.name)));
}

test "protocol: idle and output power interfaces generated" {
    try std.testing.expectEqualStrings("ext_idle_notifier_v1", ifaceName(&c.ext_idle_notifier_v1_interface));
    try std.testing.expectEqualStrings("ext_idle_notification_v1", ifaceName(&c.ext_idle_notification_v1_interface));
    try std.testing.expect(c.ext_idle_notifier_v1_interface.version >= 2);
    try std.testing.expectEqualStrings("zwlr_output_power_manager_v1", ifaceName(&c.zwlr_output_power_manager_v1_interface));
    try std.testing.expectEqualStrings("zwlr_output_power_v1", ifaceName(&c.zwlr_output_power_v1_interface));
    try std.testing.expectEqualStrings("zwp_idle_inhibit_manager_v1", ifaceName(&c.zwp_idle_inhibit_manager_v1_interface));
}

const Seen = struct {
    idle: bool = false,
    power: bool = false,
    inhibit: bool = false,
    output_name: u32 = 0,
    seat_name: u32 = 0,
    idle_name: u32 = 0,
    power_name: u32 = 0,
};

fn onGlobal(data: ?*anyopaque, _: ?*c.wl_registry, name: u32, iface_c: [*c]const u8, _: u32) callconv(.c) void {
    const s: *Seen = @ptrCast(@alignCast(data.?));
    const iface = std.mem.span(@as([*:0]const u8, @ptrCast(iface_c)));
    if (std.mem.eql(u8, iface, "ext_idle_notifier_v1")) {
        s.idle = true;
        s.idle_name = name;
    } else if (std.mem.eql(u8, iface, "zwlr_output_power_manager_v1")) {
        s.power = true;
        s.power_name = name;
    } else if (std.mem.eql(u8, iface, "zwp_idle_inhibit_manager_v1")) {
        s.inhibit = true;
    } else if (std.mem.eql(u8, iface, "wl_output")) {
        s.output_name = name;
    } else if (std.mem.eql(u8, iface, "wl_seat")) {
        s.seat_name = name;
    }
}
fn onRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}
const registry_listener = c.wl_registry_listener{ .global = onGlobal, .global_remove = onRemove };

var power_modes: [8]u32 = @splat(99);
var power_mode_count: usize = 0;
var power_failed: bool = false;

fn onMode(_: ?*anyopaque, _: ?*c.zwlr_output_power_v1, mode: u32) callconv(.c) void {
    if (power_mode_count < power_modes.len) {
        power_modes[power_mode_count] = mode;
        power_mode_count += 1;
    }
}
fn onFailed(_: ?*anyopaque, _: ?*c.zwlr_output_power_v1) callconv(.c) void {
    power_failed = true;
}
const power_listener = c.zwlr_output_power_v1_listener{ .mode = onMode, .failed = onFailed };

var idled_count: u32 = 0;
var resumed_count: u32 = 0;
fn onIdled(_: ?*anyopaque, _: ?*c.ext_idle_notification_v1) callconv(.c) void {
    idled_count += 1;
}
fn onResumed(_: ?*anyopaque, _: ?*c.ext_idle_notification_v1) callconv(.c) void {
    resumed_count += 1;
}
const idle_listener = c.ext_idle_notification_v1_listener{ .idled = onIdled, .resumed = onResumed };

fn sleepMs(ms: u64) void {
    _ = std.os.linux.nanosleep(&.{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) }, null);
}

test "headless: output power toggles DPMS state and idle notification fires" {
    const socket = "azc-power-023";
    var child = try std.process.spawn(std.testing.io, .{ .argv = &.{ "zig-out/bin/azc", "--headless", "--socket", socket, "--display-sleep", "0", "--exit-after-ms", "8000" }, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(std.testing.io);
    var display: ?*c.wl_display = null;
    var i: usize = 0;
    while (i < 100 and display == null) : (i += 1) {
        display = c.wl_display_connect(socket);
        if (display == null) sleepMs(25);
    }
    const d = display orelse return error.ConnectFailed;
    defer c.wl_display_disconnect(d);

    var seen = Seen{};
    const registry = c.wl_display_get_registry(d);
    _ = c.wl_registry_add_listener(registry, &registry_listener, &seen);
    _ = c.wl_display_roundtrip(d);
    try std.testing.expect(seen.idle);
    try std.testing.expect(seen.power);
    try std.testing.expect(seen.inhibit);

    const output: ?*c.wl_output = @ptrCast(c.wl_registry_bind(registry, seen.output_name, &c.wl_output_interface, 1));
    const seat: ?*c.wl_seat = @ptrCast(c.wl_registry_bind(registry, seen.seat_name, &c.wl_seat_interface, 1));
    const mgr: ?*c.zwlr_output_power_manager_v1 = @ptrCast(c.wl_registry_bind(registry, seen.power_name, &c.zwlr_output_power_manager_v1_interface, 1));
    const notifier: ?*c.ext_idle_notifier_v1 = @ptrCast(c.wl_registry_bind(registry, seen.idle_name, &c.ext_idle_notifier_v1_interface, 2));

    power_mode_count = 0;
    power_failed = false;
    const pw = c.zwlr_output_power_manager_v1_get_output_power(mgr, output);
    _ = c.zwlr_output_power_v1_add_listener(pw, &power_listener, null);
    _ = c.wl_display_roundtrip(d);
    try std.testing.expect(!power_failed);
    try std.testing.expectEqual(@as(usize, 1), power_mode_count);
    try std.testing.expectEqual(@as(u32, 1), power_modes[0]); // on

    c.zwlr_output_power_v1_set_mode(pw, 0);
    _ = c.wl_display_roundtrip(d);
    try std.testing.expectEqual(@as(u32, 0), power_modes[power_mode_count - 1]); // off

    c.zwlr_output_power_v1_set_mode(pw, 1);
    _ = c.wl_display_roundtrip(d);
    try std.testing.expectEqual(@as(u32, 1), power_modes[power_mode_count - 1]); // on again

    // Idle notification with a short timeout fires `idled` with no input.
    idled_count = 0;
    resumed_count = 0;
    const note = c.ext_idle_notifier_v1_get_idle_notification(notifier, 150, seat);
    _ = c.ext_idle_notification_v1_add_listener(note, &idle_listener, null);
    var waited: usize = 0;
    while (waited < 60 and idled_count == 0) : (waited += 1) {
        _ = c.wl_display_roundtrip(d);
        sleepMs(25);
    }
    try std.testing.expectEqual(@as(u32, 1), idled_count);
    try std.testing.expectEqual(@as(u32, 0), resumed_count);
    c.ext_idle_notification_v1_destroy(note);
    c.zwlr_output_power_v1_destroy(pw);
    _ = c.wl_display_roundtrip(d);
}

test "headless: built-in display sleep turns output off after the timeout" {
    const socket = "azc-sleep-023";
    var child = try std.process.spawn(std.testing.io, .{ .argv = &.{ "zig-out/bin/azc", "--headless", "--socket", socket, "--display-sleep", "1", "--exit-after-ms", "8000" }, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(std.testing.io);
    var display: ?*c.wl_display = null;
    var i: usize = 0;
    while (i < 100 and display == null) : (i += 1) {
        display = c.wl_display_connect(socket);
        if (display == null) sleepMs(25);
    }
    const d = display orelse return error.ConnectFailed;
    defer c.wl_display_disconnect(d);
    var seen = Seen{};
    const registry = c.wl_display_get_registry(d);
    _ = c.wl_registry_add_listener(registry, &registry_listener, &seen);
    _ = c.wl_display_roundtrip(d);
    const output: ?*c.wl_output = @ptrCast(c.wl_registry_bind(registry, seen.output_name, &c.wl_output_interface, 1));
    const mgr: ?*c.zwlr_output_power_manager_v1 = @ptrCast(c.wl_registry_bind(registry, seen.power_name, &c.zwlr_output_power_manager_v1_interface, 1));
    power_mode_count = 0;
    const pw = c.zwlr_output_power_manager_v1_get_output_power(mgr, output);
    _ = c.zwlr_output_power_v1_add_listener(pw, &power_listener, null);
    _ = c.wl_display_roundtrip(d);
    try std.testing.expectEqual(@as(u32, 1), power_modes[0]);
    var waited: usize = 0;
    while (waited < 120 and power_modes[power_mode_count - 1] != 0) : (waited += 1) {
        _ = c.wl_display_roundtrip(d);
        sleepMs(25);
    }
    try std.testing.expectEqual(@as(u32, 0), power_modes[power_mode_count - 1]);
}
