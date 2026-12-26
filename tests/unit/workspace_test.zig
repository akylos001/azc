const std = @import("std");
const azc = @import("azc");
const Manager = azc.Manager;

fn setup(m: *Manager) !void {
    try m.addOutput(1, "HEADLESS-1", .{ .w = 1920, .h = 1080 });
}

test "workspace: new windows open as columns to the right and take focus" {
    var m = Manager.init(std.testing.allocator, .{});
    defer m.deinit();
    try setup(&m);
    try m.addWindow(1);
    try m.addWindow(2);
    try m.addWindow(3);
    const ws = &m.outputs.items[0].workspaces.items[0];
    try std.testing.expectEqual(@as(usize, 3), ws.columns.items.len);
    try std.testing.expectEqual(@as(?u64, 3), m.focusedWindow());
    try std.testing.expectEqual(@as(u64, 1), ws.columns.items[0].windows.items[0]);
    try std.testing.expectEqual(@as(u64, 3), ws.columns.items[2].windows.items[0]);
    // trailing empty workspace exists
    try std.testing.expectEqual(@as(usize, 2), m.outputs.items[0].workspaces.items.len);
}

test "workspace: focus and move between columns" {
    var m = Manager.init(std.testing.allocator, .{});
    defer m.deinit();
    try setup(&m);
    try m.addWindow(1);
    try m.addWindow(2);
    try m.addWindow(3);
    m.focusDirection(.left);
    try std.testing.expectEqual(@as(?u64, 2), m.focusedWindow());
    m.focusDirection(.left);
    m.focusDirection(.left); // stays at first column
    try std.testing.expectEqual(@as(?u64, 1), m.focusedWindow());
    m.moveDirection(.right);
    const ws = &m.outputs.items[0].workspaces.items[0];
    try std.testing.expectEqual(@as(u64, 2), ws.columns.items[0].windows.items[0]);
    try std.testing.expectEqual(@as(u64, 1), ws.columns.items[1].windows.items[0]);
    try std.testing.expectEqual(@as(?u64, 1), m.focusedWindow());
}

test "workspace: consume into column, move up/down, expel" {
    var m = Manager.init(std.testing.allocator, .{});
    defer m.deinit();
    try setup(&m);
    try m.addWindow(1);
    try m.addWindow(2);
    m.consumeIntoLeft();
    var ws = &m.outputs.items[0].workspaces.items[0];
    try std.testing.expectEqual(@as(usize, 1), ws.columns.items.len);
    try std.testing.expectEqual(@as(usize, 2), ws.columns.items[0].windows.items.len);
    m.focusDirection(.up);
    try std.testing.expectEqual(@as(?u64, 1), m.focusedWindow());
    m.moveDirection(.down);
    ws = &m.outputs.items[0].workspaces.items[0];
    try std.testing.expectEqual(@as(u64, 2), ws.columns.items[0].windows.items[0]);
    try std.testing.expectEqual(@as(u64, 1), ws.columns.items[0].windows.items[1]);
    m.moveDirection(.right); // expel into new column
    ws = &m.outputs.items[0].workspaces.items[0];
    try std.testing.expectEqual(@as(usize, 2), ws.columns.items.len);
}

test "workspace: removing focused window refocuses a neighbour" {
    var m = Manager.init(std.testing.allocator, .{});
    defer m.deinit();
    try setup(&m);
    try m.addWindow(1);
    try m.addWindow(2);
    m.removeWindow(2);
    try std.testing.expectEqual(@as(?u64, 1), m.focusedWindow());
    m.removeWindow(1);
    try std.testing.expectEqual(@as(?u64, null), m.focusedWindow());
    try std.testing.expectEqual(@as(usize, 0), m.windowCount());
    m.removeWindow(42); // unknown id is harmless
}

test "workspace: resize, fullscreen, floating" {
    var m = Manager.init(std.testing.allocator, .{});
    defer m.deinit();
    try setup(&m);
    try m.addWindow(1);
    const before = m.outputs.items[0].workspaces.items[0].columns.items[0].width;
    m.resizeFocused(100);
    try std.testing.expectEqual(before + 100, m.outputs.items[0].workspaces.items[0].columns.items[0].width);
    m.resizeFocused(100000);
    try std.testing.expect(m.outputs.items[0].workspaces.items[0].columns.items[0].width <= 1920);

    var placements: std.ArrayList(azc.window.Placement) = .empty;
    defer placements.deinit(std.testing.allocator);

    m.toggleFullscreen();
    try m.arrange(0, &placements);
    try std.testing.expectEqual(@as(usize, 1), placements.items.len);
    try std.testing.expect(placements.items[0].fullscreen);
    try std.testing.expectEqual(@as(i32, 1920), placements.items[0].rect.w);
    m.toggleFullscreen();

    m.toggleFloating();
    const ws = &m.outputs.items[0].workspaces.items[0];
    try std.testing.expectEqual(@as(usize, 0), ws.columns.items.len);
    try std.testing.expectEqual(@as(usize, 1), ws.floating.items.len);
    try m.arrange(0, &placements);
    try std.testing.expect(placements.items[0].floating);
    m.moveDirection(.right);
    try std.testing.expect(m.windowConst(1).?.float_rect.x > 0);
    m.toggleFloating();
    try std.testing.expectEqual(@as(usize, 1), m.outputs.items[0].workspaces.items[0].columns.items.len);
}

test "workspace: switching and moving windows across workspaces" {
    var m = Manager.init(std.testing.allocator, .{});
    defer m.deinit();
    try setup(&m);
    try m.addWindow(1);
    try m.addWindow(2);
    m.switchWorkspace(2);
    try std.testing.expectEqual(@as(usize, 2), m.activeWorkspaceNumber(1));
    try std.testing.expectEqual(@as(?u64, null), m.focusedWindow());
    try m.addWindow(3);
    m.moveFocusedToWorkspace(1);
    try std.testing.expect(m.outputs.items[0].workspaces.items[0].contains(3));
    m.switchWorkspace(1);
    try std.testing.expectEqual(@as(?u64, 3), m.focusedWindow());
    m.workspaceNext();
    try std.testing.expectEqual(@as(usize, 2), m.activeWorkspaceNumber(1));
    m.workspacePrev();
    try std.testing.expectEqual(@as(usize, 1), m.activeWorkspaceNumber(1));
    m.workspacePrev(); // no-op at first workspace
    try std.testing.expectEqual(@as(usize, 1), m.activeWorkspaceNumber(1));
}

test "workspace: multi-output independent workspaces" {
    var m = Manager.init(std.testing.allocator, .{});
    defer m.deinit();
    try setup(&m);
    try m.addOutput(2, "HEADLESS-2", .{ .x = 1920, .w = 1280, .h = 720 });
    try m.addWindow(1);
    m.focusNextOutput();
    try std.testing.expectEqual(@as(usize, 1), m.focused_output);
    try m.addWindow(2);
    try std.testing.expect(m.outputs.items[1].workspaces.items[0].contains(2));
    try std.testing.expect(!m.outputs.items[0].workspaces.items[0].contains(2));
    m.switchWorkspace(3);
    try std.testing.expectEqual(@as(usize, 3), m.activeWorkspaceNumber(2));
    try std.testing.expectEqual(@as(usize, 1), m.activeWorkspaceNumber(1));
    m.switchWorkspace(1);
    m.moveFocusedToNextOutput();
    try std.testing.expect(m.outputs.items[0].workspaces.items[0].contains(2));
    // unplug output 2: nothing lost
    m.removeOutput(2);
    try std.testing.expectEqual(@as(usize, 1), m.outputs.items.len);
    try std.testing.expectEqual(@as(usize, 2), m.windowCount());
}

test "workspace: exclusive zones shrink the usable area" {
    var m = Manager.init(std.testing.allocator, .{});
    defer m.deinit();
    try setup(&m);
    m.setReserved(1, .{ 0, 32, 0, 0 });
    try m.addWindow(1);
    var placements: std.ArrayList(azc.window.Placement) = .empty;
    defer placements.deinit(std.testing.allocator);
    try m.arrange(0, &placements);
    try std.testing.expect(placements.items[0].rect.y >= 32);
    try std.testing.expect(placements.items[0].rect.y + placements.items[0].rect.h <= 1080);
}

test "workspace: scrolling brings far columns into view" {
    var m = Manager.init(std.testing.allocator, .{ .default_column_width = 0.5 });
    defer m.deinit();
    try setup(&m);
    var i: u64 = 1;
    while (i <= 5) : (i += 1) try m.addWindow(i);
    const ws = &m.outputs.items[0].workspaces.items[0];
    try std.testing.expect(ws.scroll_x > 0);
    var placements: std.ArrayList(azc.window.Placement) = .empty;
    defer placements.deinit(std.testing.allocator);
    try m.arrange(0, &placements);
    for (placements.items) |p| {
        if (p.id == 5) {
            try std.testing.expect(p.visible);
            try std.testing.expect(p.rect.x + p.rect.w <= 1920);
        }
    }
    try std.testing.expectEqual(@as(?u64, 5), m.windowAt(0, 1900, 500, &placements));
}
