const std = @import("std");
const azc = @import("azc");
const config = azc.config;

test "config: defaults" {
    var cfg = config.Config.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.loadDefaults();
    try std.testing.expectEqual(@as(i32, 8), cfg.gaps);
    try std.testing.expect(cfg.binds.items.len >= 20);
}

test "config: parse key = value, sections, comments and binds" {
    var cfg = config.Config.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.loadDefaults();
    const text =
        \\ # AZC config
        \\ [layout]
        \\ gaps = 12
        \\ border_width=4   # inline comment
        \\ default_column_width = 0.33
        \\ workspace_count = 4
        \\ [output]
        \\ headless_width = 1280
        \\ headless_height = 720
        \\ background = "#112233"
        \\ [input]
        \\ keyboard_layout = us,cn
        \\ [binds]
        \\ "Super+Return" = "spawn alacritty"
        \\ Super+Shift+Q = close
        \\ bind.Alt+F4 = close
        \\ Super+3 = "workspace 3"
    ;
    const warnings = try cfg.parse(text);
    try std.testing.expectEqual(@as(usize, 0), warnings);
    try std.testing.expectEqual(@as(i32, 12), cfg.gaps);
    try std.testing.expectEqual(@as(i32, 4), cfg.border_width);
    try std.testing.expectApproxEqAbs(@as(f32, 0.33), cfg.default_column_width, 0.0001);
    try std.testing.expectEqual(@as(u8, 4), cfg.workspace_count);
    try std.testing.expectEqual(@as(i32, 1280), cfg.headless_width);
    try std.testing.expectEqual(@as(i32, 720), cfg.headless_height);
    try std.testing.expectEqual(@as(u32, 0xff112233), cfg.background);
    try std.testing.expectEqualStrings("us,cn", cfg.keyboard_layout);

    var found_spawn = false;
    var alt_f4 = false;
    for (cfg.binds.items) |b| {
        if (b.super and !b.shift and std.mem.eql(u8, b.key, "Return")) {
            found_spawn = true;
            try std.testing.expectEqualStrings("alacritty", b.action.spawn);
        }
        if (b.alt and std.mem.eql(u8, b.key, "F4")) alt_f4 = true;
    }
    try std.testing.expect(found_spawn);
    try std.testing.expect(alt_f4);
}

test "config: invalid values and unknown keys warn but keep defaults" {
    var cfg = config.Config.init(std.testing.allocator);
    defer cfg.deinit();
    const warnings = try cfg.parse(
        \\gaps = -5
        \\default_column_width = 7
        \\nonsense = 1
        \\no equals sign
        \\Super+X = fly_away
        \\workspace_count = 3
    );
    try std.testing.expectEqual(@as(usize, 5), warnings);
    try std.testing.expectEqual(@as(i32, 8), cfg.gaps);
    try std.testing.expectEqual(@as(f32, 0.5), cfg.default_column_width);
    try std.testing.expectEqual(@as(u8, 3), cfg.workspace_count);
}

test "config: combo and action parsing" {
    const b = config.parseCombo("Ctrl+Alt+Shift+Super+t").?;
    try std.testing.expect(b.ctrl and b.alt and b.shift and b.super);
    try std.testing.expectEqualStrings("t", b.key);
    try std.testing.expect(config.parseCombo("Hyper+t") == null);
    try std.testing.expect(config.parseCombo("Super+") == null);
    try std.testing.expectEqual(@as(u8, 7), config.parseAction("move_to_workspace 7").?.move_to_workspace);
    try std.testing.expect(config.parseAction("spawn") == null);
}
