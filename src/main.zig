//! AZC - AZRNOS Compositor.
const std = @import("std");
const c = @import("c");
const log = @import("core/log.zig");
const cli_mod = @import("core/cli.zig");
const config_mod = @import("config/config.zig");
const backend_mod = @import("backend/backend.zig");
const server_mod = @import("wayland/server.zig");
const session = @import("session/session.zig");
const env_mod = @import("session/env.zig");

pub const version = "0.2.4";

/// Make sure XDG_RUNTIME_DIR exists (tests / minimal environments).
fn ensureRuntimeDir(gpa: std.mem.Allocator) void {
    if (log.getenv("XDG_RUNTIME_DIR")) |d| {
        if (d.len > 0) return;
    }
    const uid = c.getuid();
    var buf: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "/tmp/azc-runtime-{d}", .{uid}) catch return;
    buf[p.len] = 0;
    const path: [:0]u8 = buf[0..p.len :0];
    _ = std.c.mkdir(path.ptr, 0o700);
    _ = c.setenv("XDG_RUNTIME_DIR", path.ptr, 1);
    log.warn("XDG_RUNTIME_DIR not set; using {s}", .{path});
    _ = gpa;
}

fn defaultConfigPath(buf: []u8) ?[]const u8 {
    if (log.getenv("XDG_CONFIG_HOME")) |x| {
        if (x.len > 0) return std.fmt.bufPrint(buf, "{s}/azc/config", .{x}) catch null;
    }
    if (log.getenv("HOME")) |h| {
        return std.fmt.bufPrint(buf, "{s}/.config/azc/config", .{h}) catch null;
    }
    return null;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = std.heap.c_allocator;
    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(gpa);
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer it.deinit();
    while (it.next()) |a| try args_list.append(gpa, a);

    const opts = cli_mod.parse(args_list.items) catch |e| {
        log.err("invalid command line ({s}); see --help", .{@errorName(e)});
        return 2;
    };
    if (opts.help) {
        log.print("{s}", .{cli_mod.help_text});
        return 0;
    }
    if (opts.version) {
        log.print("azc {s} (AZRNOS Compositor)\n", .{version});
        return 0;
    }
    log.setDebug(opts.debug);
    log.openLogFile("/tmp/azc.log");

    var cfg = config_mod.Config.init(gpa);
    defer cfg.deinit();
    try cfg.loadDefaults();
    var path_buf: [1024]u8 = undefined;
    if (opts.config_path) |p| {
        const loaded = cfg.loadFile(init.io, p) catch |e| {
            log.err("cannot read config '{s}': {s}", .{ p, @errorName(e) });
            return 1;
        };
        if (!loaded) {
            log.err("config file '{s}' not found", .{p});
            return 1;
        }
        log.info("loaded config {s}", .{p});
    } else if (defaultConfigPath(&path_buf)) |p| {
        if (cfg.loadFile(init.io, p) catch false) log.info("loaded config {s}", .{p});
    }

    ensureRuntimeDir(gpa);

    log.info("azc {s} starting: mode={s} backend={s}", .{ version, opts.mode.name(), if (opts.headless) "headless" else "drm" });

    if (opts.display_sleep_secs) |secs| cfg.display_sleep_secs = secs;
    if (cfg.display_sleep_secs == 0) {
        log.info("display sleep: disabled", .{});
    } else {
        log.info("display sleep: after {d}s idle", .{cfg.display_sleep_secs});
    }

    var be: backend_mod.Backend = undefined;
    if (opts.headless) {
        be = .{ .headless = backend_mod.Headless.init(gpa, cfg.headless_width, cfg.headless_height) catch |e| {
            log.err("headless backend failed: {s}", .{@errorName(e)});
            return 1;
        } };
    } else {
        be = .{ .drm = backend_mod.Drm.init(gpa) catch |e| {
            log.err("DRM backend unavailable ({s}).", .{@errorName(e)});
            log.err("Run from a TTY in a seat session, or use --headless for testing.", .{});
            return 1;
        } };
    }
    defer be.deinit();

    if (opts.mode == .session) env_mod.applySessionEnv();

    const server = server_mod.Server.create(gpa, &cfg, &be, opts.mode, opts.socket) catch |e| {
        log.err("failed to start Wayland server: {s}", .{@errorName(e)});
        return 1;
    };
    defer server.destroy();
    server_mod.createOutputGlobals(server) catch |e| {
        log.err("failed to create output globals: {s}", .{@errorName(e)});
        return 1;
    };

    // Export socket name for child processes and scripts.
    const exec_cmd: ?[]const u8 = opts.exec orelse switch (opts.mode) {
        .session => if (cfg.session_exec.len > 0) cfg.session_exec else null,
        .greeter => null,
    };
    if (exec_cmd) |cmd| {
        if (opts.mode == .session) server.spawnShell(cmd) else server.spawn(cmd);
    } else if (cli_mod.shouldAutostartShell(opts) and cfg.session_exec.len == 0) {
        server.autostartShell();
    }

    server_mod.run(server, opts.exit_after_ms);
    _ = session.Mode.session;
    return 0;
}

test {
    _ = server_mod;
}

// Re-exports for the test suites in tests/.
pub const cli = @import("core/cli.zig");
pub const config = @import("config/config.zig");
pub const layout = @import("window/layout.zig");
pub const window = @import("window/window.zig");
pub const Manager = @import("workspace/workspace.zig").Manager;
pub const server_api = @import("wayland/server.zig");
pub const keymap = @import("input/keymap.zig");
pub const cursor = @import("renderer/cursor.zig");
pub const session_env = @import("session/env.zig");
pub const dmabuf = @import("renderer/dmabuf.zig");
