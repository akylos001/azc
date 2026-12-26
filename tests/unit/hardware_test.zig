//! Unit tests for AZC 0.1.1 hardware fixes.
const std = @import("std");
const azc = @import("azc");
const km = azc.keymap;

test "Ctrl+Alt+F1..F12 VT-switch detection" {
    var i: u32 = 0;
    while (i < 12) : (i += 1) {
        const a = km.classifySystemKey(true, true, km.sym_f1 + i, km.sym_f1 + i);
        try std.testing.expect(a == .switch_vt);
        try std.testing.expectEqual(@as(u8, @intCast(i + 1)), a.switch_vt);
        const b = km.classifySystemKey(true, true, km.sym_vt_1 + i, km.sym_f1 + i);
        try std.testing.expectEqual(@as(u8, @intCast(i + 1)), b.switch_vt);
    }
    try std.testing.expect(km.classifySystemKey(false, false, km.sym_f1 + 4, km.sym_f1 + 4) == .none);
    try std.testing.expect(km.classifySystemKey(true, true, km.sym_f12 + 1, km.sym_f12 + 1) == .none);
}

test "Ctrl+Alt+Backspace emergency quit detection" {
    try std.testing.expect(km.classifySystemKey(true, true, km.sym_backspace, km.sym_backspace) == .quit);
    try std.testing.expect(km.classifySystemKey(true, true, km.sym_terminate_server, km.sym_backspace) == .quit);
    try std.testing.expect(km.classifySystemKey(false, false, km.sym_backspace, km.sym_backspace) == .none);
}

test "cursor drawing and clamping" {
    const cur = azc.cursor;
    try std.testing.expectEqual(@as(f64, 960), @as(f64, @floatFromInt(@divFloor(@as(i32, 1920), 2))));
    try std.testing.expectEqual(@as(f64, 0), cur.clampCoord(-1, 1080));
    try std.testing.expectEqual(@as(f64, 1079), cur.clampCoord(4000, 1080));
    try std.testing.expectEqual(cur.Pixel.outline, cur.pixelAt(0, 0));
    try std.testing.expectEqual(cur.Pixel.fill, cur.pixelAt(1, 2));
}

test "autostart flag parsing" {
    const cli = azc.cli;
    try std.testing.expect(cli.shouldAutostartShell(try cli.parse(&.{"azc"})));
    try std.testing.expect(!(try cli.parse(&.{"azc"})).no_autostart);
    const n = try cli.parse(&.{ "azc", "--no-autostart" });
    try std.testing.expect(n.no_autostart);
    try std.testing.expect(!cli.shouldAutostartShell(n));
    try std.testing.expect(!cli.shouldAutostartShell(try cli.parse(&.{ "azc", "--greeter" })));
    try std.testing.expect(!cli.shouldAutostartShell(try cli.parse(&.{ "azc", "--headless", "--session" })));
    try std.testing.expect(!cli.shouldAutostartShell(try cli.parse(&.{ "azc", "--exec", "azs" })));
}

fn touch(dir: []const u8, name: []const u8) !void {
    var pb: [512]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ dir, name }, 0);
    const fd = std.c.open(p.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o755));
    if (fd < 0) return error.CreateFailed;
    _ = std.c.close(fd);
}

fn mkdirp(path: [:0]const u8) void {
    _ = std.c.mkdir(path.ptr, 0o755);
}

test "azs discovery: directory of the azc binary wins" {
    const base = "/tmp/azc-find-exe";
    mkdirp(base);
    mkdirp(base ++ "/bin");
    mkdirp(base ++ "/path");
    try touch(base ++ "/bin", "azs");
    try touch(base ++ "/path", "azs");
    var buf: [1024]u8 = undefined;
    var searched: [4096]u8 = undefined;
    var n: usize = 0;
    const found = azc.server_api.findExecutableIn("azs", &buf, .{ .exe_dir = base ++ "/bin", .path = base ++ "/path" }, &searched, &n);
    try std.testing.expect(found != null);
    try std.testing.expectEqualStrings(base ++ "/bin/azs", found.?);
}

test "azs discovery: $HOME/.local/bin when not beside azc or on PATH" {
    const base = "/tmp/azc-find-home";
    mkdirp(base);
    mkdirp(base ++ "/home");
    mkdirp(base ++ "/home/.local");
    mkdirp(base ++ "/home/.local/bin");
    mkdirp(base ++ "/empty");
    try touch(base ++ "/home/.local/bin", "azs");
    var buf: [1024]u8 = undefined;
    var searched: [4096]u8 = undefined;
    var n: usize = 0;
    const found = azc.server_api.findExecutableIn("azs", &buf, .{ .exe_dir = base ++ "/empty", .path = base ++ "/empty", .home = base ++ "/home" }, &searched, &n);
    try std.testing.expect(found != null);
    try std.testing.expectEqualStrings(base ++ "/home/.local/bin/azs", found.?);
    // not found anywhere: searched list records the candidates
    const missing = azc.server_api.findExecutableIn("azs-missing-xyz", &buf, .{ .exe_dir = base ++ "/empty", .home = base ++ "/home" }, &searched, &n);
    try std.testing.expect(missing == null);
    try std.testing.expect(std.mem.indexOf(u8, searched[0..n], base ++ "/home/.local/bin/azs-missing-xyz") != null);
    try std.testing.expect(std.mem.indexOf(u8, searched[0..n], "/usr/bin/azs-missing-xyz") != null);
}

test "azs discovery: exe dir of this test binary is resolvable" {
    var b: [1024]u8 = undefined;
    try std.testing.expect(azc.server_api.selfExeDir(&b) != null);
}
