//! Minimal leveled logging to stderr. Never logs secrets.
const std = @import("std");

pub const Level = enum(u8) { debug = 0, info = 1, warn = 2, err = 3 };

var min_level: Level = .info;
/// Optional mirror of all log lines (hardware diagnostics), e.g. /tmp/azc.log.
var file_fd: c_int = -1;

/// Mirror log output to `path` (append). Failure is ignored.
pub fn openLogFile(path: [*:0]const u8) void {
    file_fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o644));
}

pub fn setLevel(l: Level) void {
    min_level = l;
}

pub fn setDebug(on: bool) void {
    min_level = if (on) .debug else .info;
}

fn write(level: Level, comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(level) < @backingInt(min_level)) return;
    var buf: [2048]u8 = undefined;
    const tag = switch (level) {
        .debug => "debug",
        .info => "info",
        .warn => "warn",
        .err => "error",
    };
    const prefix = std.fmt.bufPrint(&buf, "azc [{s}] ", .{tag}) catch return;
    const body = std.fmt.bufPrint(buf[prefix.len..], fmt, args) catch buf[prefix.len .. buf.len - 1];
    const total = prefix.len + body.len;
    buf[total] = '\n';
    _ = std.c.write(2, buf[0 .. total + 1].ptr, total + 1);
    if (file_fd >= 0) _ = std.c.write(file_fd, buf[0 .. total + 1].ptr, total + 1);
}

pub fn debug(comptime fmt: []const u8, args: anytype) void {
    write(.debug, fmt, args);
}
pub fn info(comptime fmt: []const u8, args: anytype) void {
    write(.info, fmt, args);
}
pub fn warn(comptime fmt: []const u8, args: anytype) void {
    write(.warn, fmt, args);
}
pub fn err(comptime fmt: []const u8, args: anytype) void {
    write(.err, fmt, args);
}

/// Print to stdout (for --help / --version).
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [8192]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = std.c.write(1, s.ptr, s.len);
}

pub fn getenv(name: [*:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    return std.mem.span(v);
}
