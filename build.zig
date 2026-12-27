const std = @import("std");

const Protocol = struct {
    xml: []const u8,
    name: []const u8,
};

const protocols = [_]Protocol{
    .{ .xml = "protocols/xdg-shell.xml", .name = "xdg-shell" },
    .{ .xml = "protocols/wlr-layer-shell-unstable-v1.xml", .name = "wlr-layer-shell-unstable-v1" },
    .{ .xml = "protocols/xdg-decoration-unstable-v1.xml", .name = "xdg-decoration-unstable-v1" },
    .{ .xml = "protocols/linux-dmabuf-unstable-v1.xml", .name = "linux-dmabuf-unstable-v1" },
    .{ .xml = "protocols/ext-idle-notify-v1.xml", .name = "ext-idle-notify-v1" },
    .{ .xml = "protocols/wlr-output-power-management-unstable-v1.xml", .name = "wlr-output-power-management-unstable-v1" },
    .{ .xml = "protocols/idle-inhibit-unstable-v1.xml", .name = "idle-inhibit-unstable-v1" },
};

const Generated = struct {
    server_headers: []const std.Build.LazyPath,
    client_headers: []const std.Build.LazyPath,
    code: []const std.Build.LazyPath,
};

fn scan(b: *std.Build, xml: []const u8, mode: []const u8, out: []const u8) std.Build.LazyPath {
    const run = b.addSystemCommand(&.{ "wayland-scanner", mode });
    run.addFileArg(b.path(xml));
    return run.addOutputFileArg(out);
}

fn generateProtocols(b: *std.Build) Generated {
    var server: [protocols.len]std.Build.LazyPath = undefined;
    var client: [protocols.len]std.Build.LazyPath = undefined;
    var code: [protocols.len]std.Build.LazyPath = undefined;
    inline for (protocols, 0..) |p, i| {
        server[i] = scan(b, p.xml, "server-header", p.name ++ "-server-protocol.h");
        client[i] = scan(b, p.xml, "client-header", p.name ++ "-client-protocol.h");
        code[i] = scan(b, p.xml, "private-code", p.name ++ "-protocol.c");
    }
    return .{
        .server_headers = b.allocator.dupe(std.Build.LazyPath, &server) catch @panic("OOM"),
        .client_headers = b.allocator.dupe(std.Build.LazyPath, &client) catch @panic("OOM"),
        .code = b.allocator.dupe(std.Build.LazyPath, &code) catch @panic("OOM"),
    };
}

fn addIncludeDirOf(b: *std.Build, m: *std.Build.Module, file: std.Build.LazyPath) void {
    m.addIncludePath(file.dirname());
    _ = b;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gen = generateProtocols(b);

    // Server-side C bindings.
    const wf = b.addWriteFiles();
    const server_c = wf.add("azc_server_c.h",
        \\#include <wayland-server-core.h>
        \\#include <wayland-server-protocol.h>
        \\#include <wayland-server.h>
        \\#include "xdg-shell-server-protocol.h"
        \\#include "wlr-layer-shell-unstable-v1-server-protocol.h"
        \\#include "xdg-decoration-unstable-v1-server-protocol.h"
        \\#include "linux-dmabuf-unstable-v1-server-protocol.h"
        \\#include "ext-idle-notify-v1-server-protocol.h"
        \\#include "wlr-output-power-management-unstable-v1-server-protocol.h"
        \\#include "idle-inhibit-unstable-v1-server-protocol.h"
        \\#include <libdrm/drm.h>
        \\#include <libdrm/drm_mode.h>
        \\#include <xf86drm.h>
        \\#include <xf86drmMode.h>
        \\#include <gbm.h>
        \\#include <EGL/egl.h>
        \\#include <EGL/eglext.h>
        \\#include <GLES2/gl2.h>
        \\#include <GLES2/gl2ext.h>
        \\#include <libinput.h>
        \\#include <libudev.h>
        \\#include <libseat.h>
        \\#include <xkbcommon/xkbcommon.h>
        \\#include <pixman.h>
        \\#include <fcntl.h>
        \\#include <unistd.h>
        \\#include <poll.h>
        \\#include <signal.h>
        \\#include <sys/mman.h>
        \\#include <time.h>
        \\#include <sys/wait.h>
        \\#include <sys/stat.h>
        \\#include <stdlib.h>
        \\#include <drm_fourcc.h>
    );
    const tc = b.addTranslateC(.{
        .root_source_file = server_c,
        .target = target,
        .optimize = optimize,
    });
    for (gen.server_headers) |h| tc.addIncludePath(h.dirname());
    tc.addIncludePath(.{ .cwd_relative = "/usr/include/libdrm" });
    tc.addIncludePath(.{ .cwd_relative = "/usr/include/pixman-1" });
    const c_mod = tc.createModule();

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addImport("c", c_mod);
    for (gen.server_headers) |h| addIncludeDirOf(b, exe_mod, h);
    for (gen.code) |src| exe_mod.addCSourceFile(.{ .file = src, .flags = &.{"-std=c99"} });
    linkLibs(exe_mod);

    const exe = b.addExecutable(.{ .name = "azc", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run azc").dependOn(&run_cmd.step);

    // Tests: unit tests live in the source modules.
    const unit_tests = b.addTest(.{ .root_module = exe_mod });
    const run_unit = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit, protocol and integration tests");
    test_step.dependOn(&run_unit.step);

    // Client-side bindings for protocol / integration tests.
    const client_c = wf.add("azc_client_c.h",
        \\#include <wayland-client-core.h>
        \\#include <wayland-client-protocol.h>
        \\#include <wayland-client.h>
        \\#include "xdg-shell-client-protocol.h"
        \\#include "wlr-layer-shell-unstable-v1-client-protocol.h"
        \\#include "xdg-decoration-unstable-v1-client-protocol.h"
        \\#include "linux-dmabuf-unstable-v1-client-protocol.h"
        \\#include "ext-idle-notify-v1-client-protocol.h"
        \\#include "wlr-output-power-management-unstable-v1-client-protocol.h"
        \\#include "idle-inhibit-unstable-v1-client-protocol.h"
        \\#include <sys/mman.h>
        \\#include <unistd.h>
        \\#include <fcntl.h>
    );
    const tcc = b.addTranslateC(.{
        .root_source_file = client_c,
        .target = target,
        .optimize = optimize,
    });
    for (gen.client_headers) |h| tcc.addIncludePath(h.dirname());
    const cc_mod = tcc.createModule();

    const test_files = [_][]const u8{
        "tests/unit/layout_test.zig",
        "tests/unit/workspace_test.zig",
        "tests/unit/config_test.zig",
        "tests/unit/hardware_test.zig",
        "tests/unit/protocols_test.zig",
        "tests/unit/power_test.zig",
        "tests/protocol/protocol_test.zig",
        "tests/integration/headless_client_test.zig",
    };
    for (test_files) |tf| {
        const tm = b.createModule(.{
            .root_source_file = b.path(tf),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        tm.addImport("azc", exe_mod);
        tm.addImport("c", cc_mod);
        for (gen.client_headers) |h| tm.addIncludePath(h.dirname());
        tm.linkSystemLibrary("wayland-client", .{});
        const t = b.addTest(.{ .root_module = tm });
        const rt = b.addRunArtifact(t);
        rt.step.dependOn(b.getInstallStep());
        test_step.dependOn(&rt.step);
    }
}

fn linkLibs(m: *std.Build.Module) void {
    const libs = [_][]const u8{
        "wayland-server", "drm",       "gbm",     "EGL",     "GLESv2",
        "libinput",       "xkbcommon", "libseat", "libudev", "pixman-1",
    };
    for (libs) |l| m.linkSystemLibrary(l, .{});
}
