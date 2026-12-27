//! AZC configuration: simple `key = value` / TOML-like format.
//!
//! ```
//! # comment
//! [layout]
//! gaps = 8
//! default_column_width = 0.5
//! [binds]
//! "Super+Return" = "spawn foot"
//! Super+Q = close
//! ```
//!
//! Section headers are accepted and ignored (keys are flat). Unknown keys
//! produce a warning and are skipped; invalid values keep the default.
const std = @import("std");
const log = @import("../core/log.zig");

pub const Action = union(enum) {
    spawn: []const u8,
    close,
    quit,
    focus_left,
    focus_right,
    focus_up,
    focus_down,
    move_left,
    move_right,
    move_up,
    move_down,
    resize_grow,
    resize_shrink,
    fullscreen,
    toggle_floating,
    workspace_next,
    workspace_prev,
    workspace: u8,
    move_to_workspace: u8,
    focus_output_next,
};

pub const Bind = struct {
    super: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    /// Lower-case key name, e.g. "return", "h", "1".
    key: []const u8,
    action: Action,
};

pub const Config = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,

    gaps: i32 = 8,
    border_width: i32 = 2,
    /// Fraction of the usable output width for new columns (0.1 .. 1.0).
    default_column_width: f32 = 0.5,
    workspace_count: u8 = 6,
    headless_width: i32 = 1920,
    headless_height: i32 = 1080,
    background: u32 = 0xff1e1e2e,
    keyboard_layout: []const u8 = "us",
    keyboard_variant: []const u8 = "",
    keyboard_options: []const u8 = "",
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,
    /// Command started in --session mode when --exec is not given (optional).
    session_exec: []const u8 = "",
    /// Built-in idle display sleep timeout in seconds (0 = disabled).
    display_sleep_secs: u32 = 600,
    binds: std.ArrayList(Bind) = .empty,
    warnings: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Config {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Config) void {
        self.binds.deinit(self.allocator);
        self.arena.deinit();
    }

    fn dup(self: *Config, s: []const u8) ![]const u8 {
        return self.arena.allocator().dupe(u8, s);
    }

    pub fn loadDefaults(self: *Config) !void {
        const defaults = [_][]const u8{
            "Super+Return=spawn foot",
            "Super+D=spawn azs-launcher",
            "Super+Q=close",
            "Super+Shift+E=quit",
            "Super+H=focus_left",
            "Super+L=focus_right",
            "Super+K=focus_up",
            "Super+J=focus_down",
            "Super+Left=focus_left",
            "Super+Right=focus_right",
            "Super+Up=focus_up",
            "Super+Down=focus_down",
            "Super+Shift+H=move_left",
            "Super+Shift+L=move_right",
            "Super+Shift+K=move_up",
            "Super+Shift+J=move_down",
            "Super+R=resize_grow",
            "Super+Shift+R=resize_shrink",
            "Super+F=fullscreen",
            "Super+V=toggle_floating",
            "Super+Tab=workspace_next",
            "Super+Shift+Tab=workspace_prev",
            "Super+O=focus_output_next",
        };
        for (defaults) |d| {
            const eq = std.mem.indexOfScalar(u8, d, '=').?;
            try self.addBind(d[0..eq], d[eq + 1 ..]);
        }
        for (1..10) |i| {
            var kb: [16]u8 = undefined;
            const k = try std.fmt.bufPrint(&kb, "Super+{d}", .{i});
            var ab: [32]u8 = undefined;
            const a = try std.fmt.bufPrint(&ab, "workspace {d}", .{i});
            try self.addBind(k, a);
            const k2 = try std.fmt.bufPrint(&kb, "Super+Shift+{d}", .{i});
            const a2 = try std.fmt.bufPrint(&ab, "move_to_workspace {d}", .{i});
            try self.addBind(k2, a2);
        }
    }

    pub fn addBind(self: *Config, combo: []const u8, action_text: []const u8) !void {
        var bind = parseCombo(combo) orelse {
            self.warnings += 1;
            log.warn("config: invalid key combo '{s}'", .{combo});
            return;
        };
        bind.action = parseAction(action_text) orelse {
            self.warnings += 1;
            log.warn("config: unknown action '{s}'", .{action_text});
            return;
        };
        bind.key = try self.dup(bind.key);
        if (bind.action == .spawn) bind.action = .{ .spawn = try self.dup(bind.action.spawn) };
        // Replace an existing bind with the same combo.
        for (self.binds.items) |*b| {
            if (b.super == bind.super and b.alt == bind.alt and b.ctrl == bind.ctrl and b.shift == bind.shift and std.mem.eql(u8, b.key, bind.key)) {
                b.* = bind;
                return;
            }
        }
        try self.binds.append(self.allocator, bind);
    }

    /// Parse configuration text. Returns the number of warnings.
    pub fn parse(self: *Config, text: []const u8) !usize {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var lineno: usize = 0;
        while (lines.next()) |raw| {
            lineno += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
            if (line[0] == '[') continue; // section header
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
                self.warnings += 1;
                log.warn("config:{d}: expected 'key = value'", .{lineno});
                continue;
            };
            const key = unquote(std.mem.trim(u8, line[0..eq], " \t"));
            const value = unquote(stripComment(std.mem.trim(u8, line[eq + 1 ..], " \t")));
            try self.set(key, value);
        }
        return self.warnings;
    }

    fn set(self: *Config, key: []const u8, value: []const u8) !void {
        if (std.mem.startsWith(u8, key, "bind.")) {
            try self.addBind(key[5..], value);
        } else if (isCombo(key)) {
            try self.addBind(key, value);
        } else if (eql(key, "gaps")) {
            self.gaps = parseInt(i32, value, 0, 256) orelse self.keep(key, value, self.gaps);
        } else if (eql(key, "border_width")) {
            self.border_width = parseInt(i32, value, 0, 64) orelse self.keep(key, value, self.border_width);
        } else if (eql(key, "default_column_width")) {
            const f = std.fmt.parseFloat(f32, value) catch -1;
            if (f >= 0.1 and f <= 1.0) self.default_column_width = f else self.keepWarn(key, value);
        } else if (eql(key, "workspace_count")) {
            self.workspace_count = parseInt(u8, value, 1, 32) orelse self.keep(key, value, self.workspace_count);
        } else if (eql(key, "headless_width")) {
            self.headless_width = parseInt(i32, value, 64, 16384) orelse self.keep(key, value, self.headless_width);
        } else if (eql(key, "headless_height")) {
            self.headless_height = parseInt(i32, value, 64, 16384) orelse self.keep(key, value, self.headless_height);
        } else if (eql(key, "background")) {
            self.background = parseColor(value) orelse self.keep(key, value, self.background);
        } else if (eql(key, "keyboard_layout")) {
            self.keyboard_layout = try self.dup(value);
        } else if (eql(key, "keyboard_variant")) {
            self.keyboard_variant = try self.dup(value);
        } else if (eql(key, "keyboard_options")) {
            self.keyboard_options = try self.dup(value);
        } else if (eql(key, "repeat_rate")) {
            self.repeat_rate = parseInt(i32, value, 0, 1000) orelse self.keep(key, value, self.repeat_rate);
        } else if (eql(key, "repeat_delay")) {
            self.repeat_delay = parseInt(i32, value, 0, 10000) orelse self.keep(key, value, self.repeat_delay);
        } else if (eql(key, "session_exec")) {
            self.session_exec = try self.dup(value);
        } else if (eql(key, "display_sleep_secs") or eql(key, "display_sleep") or eql(key, "dpms_timeout_secs")) {
            self.display_sleep_secs = parseInt(u32, value, 0, 7 * 24 * 3600) orelse self.keep(key, value, self.display_sleep_secs);
        } else {
            self.warnings += 1;
            log.warn("config: unknown key '{s}'", .{key});
        }
    }

    fn keep(self: *Config, key: []const u8, value: []const u8, old: anytype) @TypeOf(old) {
        self.warnings += 1;
        log.warn("config: invalid value '{s}' for '{s}', keeping default", .{ value, key });
        return old;
    }

    fn keepWarn(self: *Config, key: []const u8, value: []const u8) void {
        self.warnings += 1;
        log.warn("config: invalid value '{s}' for '{s}', keeping default", .{ value, key });
    }

    /// Load from `path`. Missing file is not an error (returns false).
    pub fn loadFile(self: *Config, io: std.Io, path: []const u8) !bool {
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => return false,
            else => return e,
        };
        defer self.allocator.free(data);
        _ = try self.parse(data);
        return true;
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) return s[1 .. s.len - 1];
    return s;
}

fn stripComment(s: []const u8) []const u8 {
    if (s.len > 0 and (s[0] == '"' or s[0] == '\'')) {
        if (std.mem.indexOfScalarPos(u8, s, 1, s[0])) |end| return unquote(s[0 .. end + 1]);
    }
    if (std.mem.indexOfScalar(u8, s, '#')) |i| return std.mem.trim(u8, s[0..i], " \t");
    return s;
}

fn parseInt(comptime T: type, s: []const u8, min: T, max: T) ?T {
    const v = std.fmt.parseInt(T, s, 10) catch return null;
    if (v < min or v > max) return null;
    return v;
}

fn parseColor(s: []const u8) ?u32 {
    var t = s;
    if (t.len > 0 and t[0] == '#') t = t[1..];
    if (std.mem.startsWith(u8, t, "0x")) t = t[2..];
    if (t.len != 6 and t.len != 8) return null;
    const v = std.fmt.parseInt(u32, t, 16) catch return null;
    return if (t.len == 6) 0xff000000 | v else v;
}

fn isCombo(key: []const u8) bool {
    return std.mem.indexOfScalar(u8, key, '+') != null;
}

pub fn parseCombo(combo: []const u8) ?Bind {
    var b = Bind{ .key = "", .action = .close };
    var it = std.mem.splitScalar(u8, combo, '+');
    var last: ?[]const u8 = null;
    while (it.next()) |part_raw| {
        const part = std.mem.trim(u8, part_raw, " \t");
        if (part.len == 0) return null;
        if (last) |l| {
            if (eql(l, "super") or eql(l, "mod4") or eql(l, "logo") or eql(l, "win")) {
                b.super = true;
            } else if (eql(l, "alt") or eql(l, "mod1")) {
                b.alt = true;
            } else if (eql(l, "ctrl") or eql(l, "control")) {
                b.ctrl = true;
            } else if (eql(l, "shift")) {
                b.shift = true;
            } else return null;
        }
        last = part;
    }
    const key = last orelse return null;
    if (eql(key, "super") or eql(key, "shift") or eql(key, "ctrl") or eql(key, "alt")) return null;
    b.key = key;
    return b;
}

pub fn parseAction(text_raw: []const u8) ?Action {
    const text = std.mem.trim(u8, text_raw, " \t");
    if (std.mem.startsWith(u8, text, "spawn ")) {
        const cmd = std.mem.trim(u8, text[6..], " \t");
        if (cmd.len == 0) return null;
        return .{ .spawn = cmd };
    }
    const simple = [_]struct { []const u8, Action }{
        .{ "close", .close },
        .{ "quit", .quit },
        .{ "focus_left", .focus_left },
        .{ "focus_right", .focus_right },
        .{ "focus_up", .focus_up },
        .{ "focus_down", .focus_down },
        .{ "move_left", .move_left },
        .{ "move_right", .move_right },
        .{ "move_up", .move_up },
        .{ "move_down", .move_down },
        .{ "resize_grow", .resize_grow },
        .{ "resize_shrink", .resize_shrink },
        .{ "fullscreen", .fullscreen },
        .{ "toggle_floating", .toggle_floating },
        .{ "workspace_next", .workspace_next },
        .{ "workspace_prev", .workspace_prev },
        .{ "focus_output_next", .focus_output_next },
    };
    for (simple) |s| if (eql(text, s[0])) return s[1];
    if (std.mem.startsWith(u8, text, "workspace ")) {
        const n = parseInt(u8, std.mem.trim(u8, text[10..], " "), 1, 32) orelse return null;
        return .{ .workspace = n };
    }
    if (std.mem.startsWith(u8, text, "move_to_workspace ")) {
        const n = parseInt(u8, std.mem.trim(u8, text[18..], " "), 1, 32) orelse return null;
        return .{ .move_to_workspace = n };
    }
    return null;
}
