//! Keyboard state via libxkbcommon, plus compositor keybinding matching.
const std = @import("std");
const c = @import("c");
const config = @import("../config/config.zig");
const log = @import("../core/log.zig");

pub const Keymap = struct {
    context: ?*c.struct_xkb_context = null,
    keymap: ?*c.struct_xkb_keymap = null,
    state: ?*c.struct_xkb_state = null,
    text: ?[:0]u8 = null,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, layout: []const u8, variant: []const u8, options: []const u8) !Keymap {
        var self = Keymap{ .gpa = gpa };
        self.context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContext;
        var layout_buf: [128]u8 = undefined;
        var variant_buf: [128]u8 = undefined;
        var options_buf: [256]u8 = undefined;
        const names = c.struct_xkb_rule_names{
            .rules = null,
            .model = null,
            .layout = zcopy(&layout_buf, layout),
            .variant = if (variant.len == 0) null else zcopy(&variant_buf, variant),
            .options = if (options.len == 0) null else zcopy(&options_buf, options),
        };
        self.keymap = c.xkb_keymap_new_from_names(self.context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS);
        if (self.keymap == null) {
            log.warn("xkb: cannot compile layout '{s}', falling back to 'us'", .{layout});
            const fallback = c.struct_xkb_rule_names{ .rules = null, .model = null, .layout = "us", .variant = null, .options = null };
            self.keymap = c.xkb_keymap_new_from_names(self.context, &fallback, c.XKB_KEYMAP_COMPILE_NO_FLAGS);
            if (self.keymap == null) return error.XkbKeymap;
        }
        self.state = c.xkb_state_new(self.keymap) orelse return error.XkbState;
        const s = c.xkb_keymap_get_as_string(self.keymap, c.XKB_KEYMAP_FORMAT_TEXT_V1) orelse return error.XkbString;
        defer std.c.free(s);
        self.text = try gpa.dupeSentinel(u8, std.mem.span(@as([*:0]const u8, @ptrCast(s))), 0);
        return self;
    }

    pub fn deinit(self: *Keymap) void {
        if (self.text) |t| self.gpa.free(t);
        if (self.state) |s| c.xkb_state_unref(s);
        if (self.keymap) |k| c.xkb_keymap_unref(k);
        if (self.context) |x| c.xkb_context_unref(x);
    }

    /// Update state for an evdev keycode. Returns true.
    pub fn update(self: *Keymap, evdev_key: u32, pressed: bool) void {
        _ = c.xkb_state_update_key(self.state, evdev_key + 8, if (pressed) c.XKB_KEY_DOWN else c.XKB_KEY_UP);
    }

    fn active(self: *const Keymap, name: [*:0]const u8) bool {
        return c.xkb_state_mod_name_is_active(self.state, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
    }

    pub fn mods(self: *const Keymap) struct { depressed: u32, latched: u32, locked: u32, group: u32 } {
        return .{
            .depressed = c.xkb_state_serialize_mods(self.state, c.XKB_STATE_MODS_DEPRESSED),
            .latched = c.xkb_state_serialize_mods(self.state, c.XKB_STATE_MODS_LATCHED),
            .locked = c.xkb_state_serialize_mods(self.state, c.XKB_STATE_MODS_LOCKED),
            .group = c.xkb_state_serialize_layout(self.state, c.XKB_STATE_LAYOUT_EFFECTIVE),
        };
    }

    /// Detect VT switch / emergency quit keys for an evdev keycode.
    pub fn systemAction(self: *const Keymap, evdev_key: u32) SystemAction {
        const alt = self.active(c.XKB_MOD_NAME_ALT);
        const ctrl = self.active(c.XKB_MOD_NAME_CTRL);
        var syms: [*c]const c.xkb_keysym_t = null;
        const n = c.xkb_state_key_get_syms(self.state, evdev_key + 8, &syms);
        const sym: u32 = if (n >= 1) syms[0] else 0;
        var base_syms: [*c]const c.xkb_keysym_t = null;
        const layout_index = c.xkb_state_key_get_layout(self.state, evdev_key + 8);
        const bn = c.xkb_keymap_key_get_syms_by_level(self.keymap, evdev_key + 8, layout_index, 0, &base_syms);
        const base: u32 = if (bn >= 1) base_syms[0] else 0;
        return classifySystemKey(ctrl, alt, sym, base);
    }

    /// Match a pressed evdev key against configured bindings.
    pub fn matchBind(self: *const Keymap, binds: []const config.Bind, evdev_key: u32) ?config.Action {
        const super = self.active(c.XKB_MOD_NAME_LOGO);
        const alt = self.active(c.XKB_MOD_NAME_ALT);
        const ctrl = self.active(c.XKB_MOD_NAME_CTRL);
        const shift = self.active(c.XKB_MOD_NAME_SHIFT);
        var syms: [*c]const c.xkb_keysym_t = null;
        // Use the unshifted level-0 symbol so Shift+key bindings match.
        const layout_index = c.xkb_state_key_get_layout(self.state, evdev_key + 8);
        const n = c.xkb_keymap_key_get_syms_by_level(self.keymap, evdev_key + 8, layout_index, 0, &syms);
        if (n < 1) return null;
        var name_buf: [64]u8 = undefined;
        const len = c.xkb_keysym_get_name(syms[0], &name_buf, name_buf.len);
        if (len <= 0) return null;
        const name = name_buf[0..@intCast(len)];
        for (binds) |b| {
            if (b.super == super and b.alt == alt and b.ctrl == ctrl and b.shift == shift and std.ascii.eqlIgnoreCase(b.key, name)) return b.action;
        }
        return null;
    }
};

pub const SystemAction = union(enum) {
    none,
    /// Switch to virtual terminal 1..12.
    switch_vt: u8,
    /// Emergency quit (Ctrl+Alt+Backspace).
    quit,
};

pub const sym_backspace: u32 = 0xff08;
pub const sym_terminate_server: u32 = 0xfed5;
pub const sym_f1: u32 = 0xffbe;
pub const sym_f12: u32 = 0xffc9;
pub const sym_vt_1: u32 = 0x1008fe01;
pub const sym_vt_12: u32 = 0x1008fe0c;

/// Pure classification of compositor-level system keys (VT switch / emergency quit).
/// `sym` is the symbol produced with current modifiers, `base` the level-0 symbol.
pub fn classifySystemKey(ctrl: bool, alt: bool, sym: u32, base: u32) SystemAction {
    if (sym >= sym_vt_1 and sym <= sym_vt_12) return .{ .switch_vt = @intCast(sym - sym_vt_1 + 1) };
    if (base >= sym_vt_1 and base <= sym_vt_12) return .{ .switch_vt = @intCast(base - sym_vt_1 + 1) };
    if (!(ctrl and alt)) return .none;
    if (sym == sym_backspace or base == sym_backspace or sym == sym_terminate_server or base == sym_terminate_server) return .quit;
    if (sym >= sym_f1 and sym <= sym_f12) return .{ .switch_vt = @intCast(sym - sym_f1 + 1) };
    if (base >= sym_f1 and base <= sym_f12) return .{ .switch_vt = @intCast(base - sym_f1 + 1) };
    return .none;
}

fn zcopy(buf: []u8, s: []const u8) [*:0]const u8 {
    const len = @min(s.len, buf.len - 1);
    @memcpy(buf[0..len], s[0..len]);
    buf[len] = 0;
    return @ptrCast(buf.ptr);
}

test "keymap compiles and matches bindings" {
    var km = try Keymap.init(std.testing.allocator, "us", "", "");
    defer km.deinit();
    try std.testing.expect(km.text.?.len > 0);
    var cfg = config.Config.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.loadDefaults();
    // KEY_LEFTMETA = 125, KEY_H = 35
    km.update(125, true);
    const a = km.matchBind(cfg.binds.items, 35);
    try std.testing.expect(a != null and a.? == .focus_left);
    km.update(42, true); // KEY_LEFTSHIFT
    const b = km.matchBind(cfg.binds.items, 35);
    try std.testing.expect(b != null and b.? == .move_left);
    km.update(42, false);
    km.update(125, false);
    try std.testing.expect(km.matchBind(cfg.binds.items, 35) == null);
}

test "system keys: Ctrl+Alt+F1..F12 switch VT" {
    var i: u32 = 0;
    while (i < 12) : (i += 1) {
        const a = classifySystemKey(true, true, sym_f1 + i, sym_f1 + i);
        try std.testing.expect(a == .switch_vt);
        try std.testing.expectEqual(@as(u8, @intCast(i + 1)), a.switch_vt);
    }
    // xkb normally translates Ctrl+Alt+Fn into XF86Switch_VT_n
    const b = classifySystemKey(true, true, sym_vt_1 + 2, sym_f1 + 2);
    try std.testing.expectEqual(@as(u8, 3), b.switch_vt);
    const d = classifySystemKey(false, false, sym_vt_12, sym_vt_12);
    try std.testing.expectEqual(@as(u8, 12), d.switch_vt);
    // plain F1 without Ctrl+Alt is not a VT switch
    try std.testing.expect(classifySystemKey(false, false, sym_f1, sym_f1) == .none);
    try std.testing.expect(classifySystemKey(true, false, sym_f1, sym_f1) == .none);
}

test "system keys: Ctrl+Alt+Backspace emergency quit" {
    try std.testing.expect(classifySystemKey(true, true, sym_backspace, sym_backspace) == .quit);
    try std.testing.expect(classifySystemKey(true, true, sym_terminate_server, sym_backspace) == .quit);
    try std.testing.expect(classifySystemKey(false, true, sym_backspace, sym_backspace) == .none);
    try std.testing.expect(classifySystemKey(true, false, sym_backspace, sym_backspace) == .none);
}

test "system keys: real xkb state with Ctrl+Alt held" {
    var km = try Keymap.init(std.testing.allocator, "us", "", "");
    defer km.deinit();
    // KEY_LEFTCTRL = 29, KEY_LEFTALT = 56, KEY_F2 = 60, KEY_BACKSPACE = 14
    km.update(29, true);
    km.update(56, true);
    const a = km.systemAction(60);
    try std.testing.expect(a == .switch_vt and a.switch_vt == 2);
    try std.testing.expect(km.systemAction(14) == .quit);
    km.update(56, false);
    km.update(29, false);
    try std.testing.expect(km.systemAction(60) == .none);
}
