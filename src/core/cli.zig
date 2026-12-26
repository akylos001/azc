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
};

pub const ParseError = error{ UnknownOption, MissingValue, ConflictingModes };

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
    \\  --greeter            Run as the login compositor (hosts AZG; greetd handles PAM)
    \\  --headless           Use the headless backend (no TTY/GPU takeover; for testing)
    \\  --config, -c <path>  Configuration file (default: $XDG_CONFIG_HOME/azc/config)
    \\  --socket <name>      Wayland socket name (default: auto, wayland-N)
    \\  --exec, -e <cmd>     Start <cmd> via /bin/sh with WAYLAND_DISPLAY set to this compositor
    \\  --exit-after-ms <n>  Exit cleanly after n milliseconds (testing)
    \\  --debug              Verbose logging
    \\  --version, -v        Print version
    \\  --help, -h           Show this help
    \\
    \\Key bindings (defaults): Super+Return spawn terminal, Super+Q close, Super+H/J/K/L focus,
    \\  Super+Shift+H/L move, Super+F fullscreen, Super+V floating, Super+1..9 workspace,
    \\  Super+Shift+E quit.
    \\Exit: Super+Shift+E, SIGTERM or SIGINT.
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
