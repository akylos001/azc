//! Command line parsing.
const std = @import("std");
const session = @import("../session/session.zig");

pub const Options = struct {
    help: bool = false,
    version: bool = false,
    mode: session.Mode = .session,
    mode_explicit: bool = false,
    headless: bool = false,
    debug: bool = false,
    config_path: ?[]const u8 = null,
    socket: ?[]const u8 = null,
    exec: ?[]const u8 = null,
    /// Exit after this many milliseconds (testing aid).
    exit_after_ms: ?u64 = null,
    /// Do not auto-start `azs` in --session mode.
    no_autostart: bool = false,
    /// Idle display sleep timeout override in seconds (0 = disabled).
    display_sleep_secs: ?u32 = null,
};

pub const max_display_sleep_secs: u32 = 7 * 24 * 3600;

fn parseSleep(v: []const u8) ParseError!u32 {
    const n = std.fmt.parseInt(u32, v, 10) catch return error.InvalidValue;
    if (n > max_display_sleep_secs) return error.InvalidValue;
    return n;
}

pub const ParseError = error{ UnknownOption, MissingValue, InvalidValue, ConflictingModes };

pub fn parse(args: []const []const u8) ParseError!Options {
    var o = Options{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            o.help = true;
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            o.version = true;
        } else if (std.mem.eql(u8, a, "--session")) {
            if (o.mode_explicit and o.mode != .session) return error.ConflictingModes;
            o.mode = .session;
            o.mode_explicit = true;
        } else if (std.mem.eql(u8, a, "--greeter")) {
            if (o.mode_explicit and o.mode != .greeter) return error.ConflictingModes;
            o.mode = .greeter;
            o.mode_explicit = true;
        } else if (std.mem.eql(u8, a, "--headless")) {
            o.headless = true;
        } else if (std.mem.eql(u8, a, "--no-autostart")) {
            o.no_autostart = true;
        } else if (std.mem.eql(u8, a, "--debug")) {
            o.debug = true;
        } else if (std.mem.eql(u8, a, "--config") or std.mem.eql(u8, a, "-c")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            o.config_path = args[i];
        } else if (std.mem.eql(u8, a, "--socket")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            o.socket = args[i];
        } else if (std.mem.eql(u8, a, "--exec") or std.mem.eql(u8, a, "-e")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            o.exec = args[i];
        } else if (std.mem.eql(u8, a, "--display-sleep")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            o.display_sleep_secs = try parseSleep(args[i]);
        } else if (std.mem.startsWith(u8, a, "--display-sleep=")) {
            o.display_sleep_secs = try parseSleep(a[16..]);
        } else if (std.mem.eql(u8, a, "--exit-after-ms")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            o.exit_after_ms = std.fmt.parseInt(u64, args[i], 10) catch return error.MissingValue;
        } else if (std.mem.startsWith(u8, a, "--config=")) {
            o.config_path = a[9..];
        } else if (std.mem.startsWith(u8, a, "--socket=")) {
            o.socket = a[9..];
        } else if (std.mem.startsWith(u8, a, "--exec=")) {
            o.exec = a[7..];
        } else return error.UnknownOption;
    }
    return o;
}

pub const help_text =
    \\AZC - AZRNOS Compositor (Wayland)
    \\
    \\Usage: azc [options]
    \\
    \\Options:
    \\  --session            Run as the normal desktop session compositor (hosts AZS) [default]
    \\  --greeter            Run as the login compositor (hosts AZG; azgd handles PAM)
    \\  --headless           Use the headless backend (no TTY/GPU takeover; for testing)
    \\  --config, -c <path>  Configuration file (default: $XDG_CONFIG_HOME/azc/config)
    \\  --socket <name>      Wayland socket name (default: auto, wayland-N)
    \\  --exec, -e <cmd>     Start <cmd> via /bin/sh with WAYLAND_DISPLAY set to this compositor
    \\  --display-sleep <s>  Idle seconds before displays turn off (DPMS); 0 disables [default 600]
    \\  --exit-after-ms <n>  Exit cleanly after n milliseconds (testing)
    \\  --debug              Verbose logging
    \\  --version, -v        Print version
    \\  --help, -h           Show this help
    \\
    \\Key bindings (defaults): Super+Return spawn terminal, Super+Q close, Super+H/J/K/L focus,
    \\  Super+Shift+H/L move, Super+F fullscreen, Super+V floating, Super+1..9 workspace,
    \\  Super+Shift+E quit.
    \\Exit: Super+Shift+E, Ctrl+Alt+Backspace, SIGTERM or SIGINT.
    \\VT switch: Ctrl+Alt+F1..F12.
    \\
;

test "cli parsing" {
    const o = try parse(&.{ "azc", "--headless", "--greeter", "--socket", "azc-1", "--exec", "azg" });
    try std.testing.expect(o.headless);
    try std.testing.expectEqual(session.Mode.greeter, o.mode);
    try std.testing.expectEqualStrings("azc-1", o.socket.?);
    try std.testing.expectEqualStrings("azg", o.exec.?);
    try std.testing.expectError(error.UnknownOption, parse(&.{ "azc", "--bogus" }));
    try std.testing.expectError(error.MissingValue, parse(&.{ "azc", "--config" }));
    try std.testing.expectError(error.ConflictingModes, parse(&.{ "azc", "--session", "--greeter" }));
}

/// Whether the session should auto-start the AZS desktop shell.
pub fn shouldAutostartShell(o: Options) bool {
    return o.mode == .session and !o.headless and o.exec == null and !o.no_autostart;
}

test "autostart flag parsing" {
    const d = try parse(&.{"azc"});
    try std.testing.expect(!d.no_autostart);
    try std.testing.expect(shouldAutostartShell(d));
    const n = try parse(&.{ "azc", "--session", "--no-autostart" });
    try std.testing.expect(n.no_autostart);
    try std.testing.expect(!shouldAutostartShell(n));
    try std.testing.expect(!shouldAutostartShell(try parse(&.{ "azc", "--greeter" })));
    try std.testing.expect(!shouldAutostartShell(try parse(&.{ "azc", "--headless" })));
    try std.testing.expect(!shouldAutostartShell(try parse(&.{ "azc", "--exec", "foot" })));
}

test "display sleep CLI parsing" {
    const d = try parse(&.{"azc"});
    try std.testing.expect(d.display_sleep_secs == null);
    try std.testing.expectEqual(@as(u32, 300), (try parse(&.{ "azc", "--display-sleep", "300" })).display_sleep_secs.?);
    try std.testing.expectEqual(@as(u32, 0), (try parse(&.{ "azc", "--display-sleep=0" })).display_sleep_secs.?);
    try std.testing.expectError(error.MissingValue, parse(&.{ "azc", "--display-sleep" }));
    try std.testing.expectError(error.InvalidValue, parse(&.{ "azc", "--display-sleep", "abc" }));
    try std.testing.expectError(error.InvalidValue, parse(&.{ "azc", "--display-sleep=-5" }));
}
