//! Workspace and scrolling-tiling window manager.
//!
//! Pure Zig, no Wayland dependency, so it is fully unit-testable.
//! Each output owns an independent list of dynamic workspaces (like Niri).
const std = @import("std");
const window = @import("../window/window.zig");
pub const layout = @import("../window/layout.zig");

pub const Rect = window.Rect;
pub const WindowId = window.WindowId;
pub const Placement = window.Placement;
const Column = layout.Column;

pub const Direction = enum { left, right, up, down };

pub const Workspace = struct {
    columns: std.ArrayList(Column) = .empty,
    floating: std.ArrayList(WindowId) = .empty,
    focused: ?WindowId = null,
    focused_col: usize = 0,
    scroll_x: i32 = 0,

    pub fn isEmpty(self: *const Workspace) bool {
        return self.columns.items.len == 0 and self.floating.items.len == 0;
    }

    pub fn tiledCount(self: *const Workspace) usize {
        var n: usize = 0;
        for (self.columns.items) |c| n += c.windows.items.len;
        return n;
    }

    /// Locate a tiled window: column index + row index.
    pub fn findTiled(self: *const Workspace, id: WindowId) ?struct { col: usize, row: usize } {
        for (self.columns.items, 0..) |c, ci| {
            if (c.indexOf(id)) |ri| return .{ .col = ci, .row = ri };
        }
        return null;
    }

    pub fn contains(self: *const Workspace, id: WindowId) bool {
        if (self.findTiled(id) != null) return true;
        for (self.floating.items) |f| if (f == id) return true;
        return false;
    }

    fn deinit(self: *Workspace, gpa: std.mem.Allocator) void {
        for (self.columns.items) |*c| c.windows.deinit(gpa);
        self.columns.deinit(gpa);
        self.floating.deinit(gpa);
    }
};

pub const Output = struct {
    id: u32,
    name: []const u8 = "",
    /// Full output rectangle in global coordinates.
    rect: Rect,
    /// Area reserved by layer-shell exclusive zones (left, top, right, bottom).
    reserved: [4]i32 = .{ 0, 0, 0, 0 },
    workspaces: std.ArrayList(Workspace) = .empty,
    active: usize = 0,

    pub fn usable(self: *const Output) Rect {
        return .{
            .x = self.reserved[0],
            .y = self.reserved[1],
            .w = @max(1, self.rect.w - self.reserved[0] - self.reserved[2]),
            .h = @max(1, self.rect.h - self.reserved[1] - self.reserved[3]),
        };
    }
};

const Location = struct { output: usize, workspace: usize };

pub const Options = struct {
    gaps: i32 = 8,
    border: i32 = 2,
    default_column_width: f32 = 0.5,
    workspace_count: u8 = 6,
};

pub const Manager = struct {
    gpa: std.mem.Allocator,
    outputs: std.ArrayList(Output) = .empty,
    windows: std.ArrayList(window.Window) = .empty,
    focused_output: usize = 0,
    opts: Options = .{},

    pub fn init(gpa: std.mem.Allocator, opts: Options) Manager {
        return .{ .gpa = gpa, .opts = opts };
    }

    pub fn deinit(self: *Manager) void {
        for (self.outputs.items) |*o| {
            for (o.workspaces.items) |*ws| ws.deinit(self.gpa);
            o.workspaces.deinit(self.gpa);
        }
        self.outputs.deinit(self.gpa);
        self.windows.deinit(self.gpa);
    }

    pub fn addOutput(self: *Manager, id: u32, name: []const u8, rect: Rect) !void {
        var o = Output{ .id = id, .name = name, .rect = rect };
        // Niri-style: always keep one empty workspace at the end.
        try o.workspaces.append(self.gpa, .{});
        try self.outputs.append(self.gpa, o);
    }

    pub fn outputIndexById(self: *const Manager, id: u32) ?usize {
        for (self.outputs.items, 0..) |o, i| if (o.id == id) return i;
        return null;
    }

    /// Remove an output; its windows migrate to the first remaining output.
    pub fn removeOutput(self: *Manager, id: u32) void {
        const idx = self.outputIndexById(id) orelse return;
        if (self.outputs.items.len == 1) return; // keep at least one logical output
        var removed = self.outputs.orderedRemove(idx);
        const target = &self.outputs.items[0];
        for (removed.workspaces.items) |*ws| {
            for (ws.columns.items) |*c| {
                for (c.windows.items) |wid| {
                    self.appendTiled(&target.workspaces.items[0], wid) catch {};
                }
            }
            for (ws.floating.items) |wid| target.workspaces.items[0].floating.append(self.gpa, wid) catch {};
        }
        for (removed.workspaces.items) |*ws| ws.deinit(self.gpa);
        removed.workspaces.deinit(self.gpa);
        if (self.focused_output >= self.outputs.items.len) self.focused_output = 0;
        self.ensureTrailingEmpty(0);
    }

    pub fn resizeOutput(self: *Manager, id: u32, w: i32, h: i32) void {
        const idx = self.outputIndexById(id) orelse return;
        self.outputs.items[idx].rect.w = w;
        self.outputs.items[idx].rect.h = h;
    }

    pub fn setReserved(self: *Manager, id: u32, reserved: [4]i32) void {
        const idx = self.outputIndexById(id) orelse return;
        self.outputs.items[idx].reserved = reserved;
    }

    pub fn windowPtr(self: *Manager, id: WindowId) ?*window.Window {
        for (self.windows.items) |*w| if (w.id == id) return w;
        return null;
    }

    pub fn windowConst(self: *const Manager, id: WindowId) ?*const window.Window {
        for (self.windows.items) |*w| if (w.id == id) return w;
        return null;
    }

    fn locate(self: *const Manager, id: WindowId) ?Location {
        for (self.outputs.items, 0..) |o, oi| {
            for (o.workspaces.items, 0..) |ws, wi| {
                if (ws.contains(id)) return .{ .output = oi, .workspace = wi };
            }
        }
        return null;
    }

    pub fn windowCount(self: *const Manager) usize {
        return self.windows.items.len;
    }

    fn defaultColumnWidth(self: *const Manager, o: *const Output) i32 {
        const area = o.usable();
        const w: i32 = @intFromFloat(@as(f32, @floatFromInt(area.w)) * self.opts.default_column_width);
        return layout.clampWidth(w, area.w, self.opts.gaps);
    }

    fn appendTiled(self: *Manager, ws: *Workspace, id: WindowId) !void {
        var col = Column{ .width = 0 };
        try col.windows.append(self.gpa, id);
        try ws.columns.append(self.gpa, col);
    }

    /// Add a new toplevel. It opens as a new column to the right of the focused
    /// column on the active workspace of the focused output, and gets focus.
    pub fn addWindow(self: *Manager, id: WindowId) !void {
        if (self.outputs.items.len == 0) try self.addOutput(0, "default", .{ .w = 1920, .h = 1080 });
        try self.windows.append(self.gpa, .{ .id = id });
        const oi = self.focused_output;
        const o = &self.outputs.items[oi];
        const ws = &o.workspaces.items[o.active];
        var col = Column{ .width = self.defaultColumnWidth(o) };
        try col.windows.append(self.gpa, id);
        const at: usize = if (ws.columns.items.len == 0) 0 else @min(ws.focused_col + 1, ws.columns.items.len);
        try ws.columns.insert(self.gpa, at, col);
        ws.focused_col = at;
        ws.focused = id;
        self.ensureTrailingEmpty(oi);
        self.scrollToFocus(oi);
    }

    pub fn removeWindow(self: *Manager, id: WindowId) void {
        if (self.locate(id)) |loc| {
            const ws = &self.outputs.items[loc.output].workspaces.items[loc.workspace];
            self.detach(ws, id);
            if (ws.focused != null and ws.focused.? == id) self.refocus(ws);
            self.ensureTrailingEmpty(loc.output);
            self.scrollToFocus(loc.output);
        }
        for (self.windows.items, 0..) |w, i| {
            if (w.id == id) {
                _ = self.windows.orderedRemove(i);
                break;
            }
        }
    }

    /// Remove a window from a workspace without touching focus bookkeeping.
    fn detach(self: *Manager, ws: *Workspace, id: WindowId) void {
        if (ws.findTiled(id)) |p| {
            var col = &ws.columns.items[p.col];
            _ = col.windows.orderedRemove(p.row);
            if (col.focused >= col.windows.items.len and col.windows.items.len > 0) col.focused = col.windows.items.len - 1;
            if (col.windows.items.len == 0) {
                col.windows.deinit(self.gpa);
                _ = ws.columns.orderedRemove(p.col);
                if (ws.focused_col >= ws.columns.items.len and ws.columns.items.len > 0) ws.focused_col = ws.columns.items.len - 1;
            }
            return;
        }
        for (ws.floating.items, 0..) |f, i| {
            if (f == id) {
                _ = ws.floating.orderedRemove(i);
                return;
            }
        }
    }

    fn refocus(self: *Manager, ws: *Workspace) void {
        _ = self;
        if (ws.columns.items.len > 0) {
            if (ws.focused_col >= ws.columns.items.len) ws.focused_col = ws.columns.items.len - 1;
            const col = &ws.columns.items[ws.focused_col];
            if (col.focused >= col.windows.items.len) col.focused = col.windows.items.len - 1;
            ws.focused = col.windows.items[col.focused];
        } else if (ws.floating.items.len > 0) {
            ws.focused = ws.floating.items[ws.floating.items.len - 1];
        } else ws.focused = null;
    }

    /// Keep exactly one empty workspace after the last non-empty one (Niri-style
    /// dynamic workspaces) while keeping workspace numbers stable.
    fn ensureTrailingEmpty(self: *Manager, oi: usize) void {
        const o = &self.outputs.items[oi];
        var last_used: ?usize = null;
        for (o.workspaces.items, 0..) |ws, i| {
            if (!ws.isEmpty()) last_used = i;
        }
        var keep: usize = if (last_used) |lu| lu + 2 else 1;
        if (o.active + 1 > keep) keep = o.active + 1;
        while (o.workspaces.items.len > keep) {
            var ws = o.workspaces.pop().?;
            ws.deinit(self.gpa);
        }
        while (o.workspaces.items.len < keep) {
            o.workspaces.append(self.gpa, .{}) catch return;
        }
        if (o.active >= o.workspaces.items.len) o.active = o.workspaces.items.len - 1;
    }

    fn scrollToFocus(self: *Manager, oi: usize) void {
        const o = &self.outputs.items[oi];
        const ws = &o.workspaces.items[o.active];
        if (ws.columns.items.len == 0) {
            ws.scroll_x = 0;
            return;
        }
        const area = o.usable();
        ws.scroll_x = layout.ensureVisible(ws.columns.items, ws.focused_col, ws.scroll_x, area.w, self.opts.gaps);
    }

    pub fn focusedWindow(self: *const Manager) ?WindowId {
        if (self.outputs.items.len == 0) return null;
        const o = self.outputs.items[self.focused_output];
        return o.workspaces.items[o.active].focused;
    }

    pub fn focusWindow(self: *Manager, id: WindowId) bool {
        const loc = self.locate(id) orelse return false;
        self.focused_output = loc.output;
        const o = &self.outputs.items[loc.output];
        o.active = loc.workspace;
        const ws = &o.workspaces.items[loc.workspace];
        ws.focused = id;
        if (ws.findTiled(id)) |p| {
            ws.focused_col = p.col;
            ws.columns.items[p.col].focused = p.row;
        } else {
            // raise floating window
            for (ws.floating.items, 0..) |f, i| {
                if (f == id) {
                    _ = ws.floating.orderedRemove(i);
                    ws.floating.append(self.gpa, id) catch {};
                    break;
                }
            }
        }
        self.scrollToFocus(loc.output);
        return true;
    }

    fn activeWs(self: *Manager) ?*Workspace {
        if (self.outputs.items.len == 0) return null;
        const o = &self.outputs.items[self.focused_output];
        return &o.workspaces.items[o.active];
    }

    pub fn focusDirection(self: *Manager, dir: Direction) void {
        const ws = self.activeWs() orelse return;
        const id = ws.focused orelse return;
        const p = ws.findTiled(id) orelse return;
        switch (dir) {
            .left, .right => {
                if (dir == .left and p.col == 0) return;
                if (dir == .right and p.col + 1 >= ws.columns.items.len) return;
                ws.focused_col = if (dir == .left) p.col - 1 else p.col + 1;
                const col = &ws.columns.items[ws.focused_col];
                if (col.focused >= col.windows.items.len) col.focused = col.windows.items.len - 1;
                ws.focused = col.windows.items[col.focused];
            },
            .up, .down => {
                const col = &ws.columns.items[p.col];
                if (dir == .up and p.row == 0) return;
                if (dir == .down and p.row + 1 >= col.windows.items.len) return;
                col.focused = if (dir == .up) p.row - 1 else p.row + 1;
                ws.focused = col.windows.items[col.focused];
            },
        }
        self.scrollToFocus(self.focused_output);
    }

    /// Move the focused window: left/right moves its column (or moves the window
    /// out into a new column when it shares a column), up/down reorders in column.
    pub fn moveDirection(self: *Manager, dir: Direction) void {
        const ws = self.activeWs() orelse return;
        const id = ws.focused orelse return;
        const w = self.windowConst(id) orelse return;
        if (w.floating) {
            const wp = self.windowPtr(id).?;
            const step: i32 = 40;
            switch (dir) {
                .left => wp.float_rect.x -= step,
                .right => wp.float_rect.x += step,
                .up => wp.float_rect.y -= step,
                .down => wp.float_rect.y += step,
            }
            return;
        }
        const p = ws.findTiled(id) orelse return;
        switch (dir) {
            .left, .right => {
                const col = &ws.columns.items[p.col];
                if (col.windows.items.len > 1) {
                    // Expel into a new column beside the current one.
                    const width = col.width;
                    _ = col.windows.orderedRemove(p.row);
                    if (col.focused >= col.windows.items.len) col.focused = col.windows.items.len - 1;
                    var nc = Column{ .width = width };
                    nc.windows.append(self.gpa, id) catch return;
                    const at = if (dir == .left) p.col else p.col + 1;
                    ws.columns.insert(self.gpa, at, nc) catch return;
                    ws.focused_col = at;
                } else {
                    if (dir == .left and p.col == 0) return;
                    if (dir == .right and p.col + 1 >= ws.columns.items.len) return;
                    const other = if (dir == .left) p.col - 1 else p.col + 1;
                    std.mem.swap(Column, &ws.columns.items[p.col], &ws.columns.items[other]);
                    ws.focused_col = other;
                }
            },
            .up, .down => {
                const col = &ws.columns.items[p.col];
                if (dir == .up and p.row == 0) return;
                if (dir == .down and p.row + 1 >= col.windows.items.len) return;
                const other = if (dir == .up) p.row - 1 else p.row + 1;
                std.mem.swap(WindowId, &col.windows.items[p.row], &col.windows.items[other]);
                col.focused = other;
            },
        }
        self.scrollToFocus(self.focused_output);
    }

    /// Stack the focused window into the column on its left (consume).
    pub fn consumeIntoLeft(self: *Manager) void {
        const ws = self.activeWs() orelse return;
        const id = ws.focused orelse return;
        const p = ws.findTiled(id) orelse return;
        if (p.col == 0) return;
        self.detach(ws, id);
        const left = &ws.columns.items[p.col - 1];
        left.windows.append(self.gpa, id) catch return;
        left.focused = left.windows.items.len - 1;
        ws.focused_col = p.col - 1;
        ws.focused = id;
        self.scrollToFocus(self.focused_output);
    }

    pub fn resizeFocused(self: *Manager, delta: i32) void {
        const ws = self.activeWs() orelse return;
        const id = ws.focused orelse return;
        const wp = self.windowPtr(id) orelse return;
        if (wp.floating) {
            wp.float_rect.w = @max(64, wp.float_rect.w + delta);
            wp.float_rect.h = @max(64, wp.float_rect.h + delta);
            return;
        }
        const p = ws.findTiled(id) orelse return;
        const area = self.outputs.items[self.focused_output].usable();
        const col = &ws.columns.items[p.col];
        col.width = layout.clampWidth(col.width + delta, area.w, self.opts.gaps);
        self.scrollToFocus(self.focused_output);
    }

    pub fn setFullscreen(self: *Manager, id: WindowId, on: bool) void {
        const wp = self.windowPtr(id) orelse return;
        wp.fullscreen = on;
    }

    pub fn toggleFullscreen(self: *Manager) void {
        const id = self.focusedWindow() orelse return;
        const wp = self.windowPtr(id).?;
        wp.fullscreen = !wp.fullscreen;
    }

    pub fn setFloating(self: *Manager, id: WindowId, floating: bool) void {
        const wp = self.windowPtr(id) orelse return;
        if (wp.floating == floating) return;
        const loc = self.locate(id) orelse return;
        const ws = &self.outputs.items[loc.output].workspaces.items[loc.workspace];
        self.detach(ws, id);
        wp.floating = floating;
        if (floating) {
            const area = self.outputs.items[loc.output].usable();
            wp.float_rect = .{
                .x = area.x + @divFloor(area.w - @min(area.w, wp.float_rect.w), 2),
                .y = area.y + @divFloor(area.h - @min(area.h, wp.float_rect.h), 2),
                .w = @min(area.w, wp.float_rect.w),
                .h = @min(area.h, wp.float_rect.h),
            };
            ws.floating.append(self.gpa, id) catch return;
        } else {
            var col = Column{ .width = self.defaultColumnWidth(&self.outputs.items[loc.output]) };
            col.windows.append(self.gpa, id) catch return;
            const at: usize = if (ws.columns.items.len == 0) 0 else @min(ws.focused_col + 1, ws.columns.items.len);
            ws.columns.insert(self.gpa, at, col) catch return;
        }
        ws.focused = id;
        if (ws.findTiled(id)) |p| ws.focused_col = p.col;
        self.scrollToFocus(loc.output);
    }

    pub fn toggleFloating(self: *Manager) void {
        const id = self.focusedWindow() orelse return;
        const wp = self.windowPtr(id).?;
        self.setFloating(id, !wp.floating);
    }

    pub fn closeFocused(self: *Manager) ?WindowId {
        return self.focusedWindow();
    }

    /// Switch to workspace `n` (1-based) on the focused output.
    pub fn switchWorkspace(self: *Manager, n: usize) void {
        if (self.outputs.items.len == 0 or n == 0) return;
        const oi = self.focused_output;
        const o = &self.outputs.items[oi];
        while (o.workspaces.items.len < n) o.workspaces.append(self.gpa, .{}) catch return;
        o.active = n - 1;
        const ws = &o.workspaces.items[o.active];
        if (ws.focused == null) self.refocus(ws);
        self.ensureTrailingEmpty(oi);
        self.scrollToFocus(oi);
    }

    pub fn activeWorkspaceNumber(self: *const Manager, output_id: u32) usize {
        const oi = self.outputIndexById(output_id) orelse return 1;
        return self.outputs.items[oi].active + 1;
    }

    pub fn workspaceNext(self: *Manager) void {
        if (self.outputs.items.len == 0) return;
        const o = self.outputs.items[self.focused_output];
        self.switchWorkspace(o.active + 2);
    }

    pub fn workspacePrev(self: *Manager) void {
        if (self.outputs.items.len == 0) return;
        const o = self.outputs.items[self.focused_output];
        if (o.active == 0) return;
        self.switchWorkspace(o.active);
    }

    /// Move the focused window to workspace `n` (1-based) on the same output.
    pub fn moveFocusedToWorkspace(self: *Manager, n: usize) void {
        if (n == 0) return;
        const id = self.focusedWindow() orelse return;
        const oi = self.focused_output;
        const o = &self.outputs.items[oi];
        while (o.workspaces.items.len < n) o.workspaces.append(self.gpa, .{}) catch return;
        const src = o.active;
        if (src == n - 1) return;
        const wp = self.windowPtr(id).?;
        {
            const ws = &self.outputs.items[oi].workspaces.items[src];
            self.detach(ws, id);
            if (ws.focused != null and ws.focused.? == id) self.refocus(ws);
        }
        const dst = &self.outputs.items[oi].workspaces.items[n - 1];
        if (wp.floating) {
            dst.floating.append(self.gpa, id) catch return;
        } else {
            var col = Column{ .width = self.defaultColumnWidth(&self.outputs.items[oi]) };
            col.windows.append(self.gpa, id) catch return;
            dst.columns.append(self.gpa, col) catch return;
            dst.focused_col = dst.columns.items.len - 1;
        }
        dst.focused = id;
        self.ensureTrailingEmpty(oi);
    }

    /// Move focused window to the next output.
    pub fn moveFocusedToNextOutput(self: *Manager) void {
        if (self.outputs.items.len < 2) return;
        const id = self.focusedWindow() orelse return;
        const src = self.focused_output;
        const dst = (src + 1) % self.outputs.items.len;
        const wp = self.windowPtr(id).?;
        {
            const o = &self.outputs.items[src];
            const ws = &o.workspaces.items[o.active];
            self.detach(ws, id);
            if (ws.focused != null and ws.focused.? == id) self.refocus(ws);
        }
        {
            const o = &self.outputs.items[dst];
            const ws = &o.workspaces.items[o.active];
            if (wp.floating) ws.floating.append(self.gpa, id) catch return else {
                var col = Column{ .width = self.defaultColumnWidth(o) };
                col.windows.append(self.gpa, id) catch return;
                ws.columns.append(self.gpa, col) catch return;
            }
            ws.focused = id;
            if (ws.findTiled(id)) |p| ws.focused_col = p.col;
        }
        self.focused_output = dst;
        self.ensureTrailingEmpty(src);
        self.ensureTrailingEmpty(dst);
        self.scrollToFocus(dst);
    }

    pub fn focusNextOutput(self: *Manager) void {
        if (self.outputs.items.len < 2) return;
        self.focused_output = (self.focused_output + 1) % self.outputs.items.len;
    }

    /// Compute placements for all windows on the active workspace of output `oi`.
    /// Order: tiled, floating, fullscreen (bottom to top).
    pub fn arrange(self: *Manager, oi: usize, out: *std.ArrayList(Placement)) !void {
        out.clearRetainingCapacity();
        if (oi >= self.outputs.items.len) return;
        const o = &self.outputs.items[oi];
        const ws = &o.workspaces.items[o.active];
        const area = o.usable();
        const gaps = self.opts.gaps;
        const border = self.opts.border;
        ws.scroll_x = if (ws.columns.items.len == 0) 0 else layout.ensureVisible(ws.columns.items, @min(ws.focused_col, ws.columns.items.len - 1), ws.scroll_x, area.w, gaps);

        var fullscreen_ids: [64]WindowId = undefined;
        var fs_count: usize = 0;

        for (ws.columns.items, 0..) |col, ci| {
            const cx = layout.columnX(ws.columns.items, ci, gaps) - ws.scroll_x;
            for (col.windows.items, 0..) |id, ri| {
                const w = self.windowConst(id) orelse continue;
                if (w.fullscreen) {
                    if (fs_count < fullscreen_ids.len) {
                        fullscreen_ids[fs_count] = id;
                        fs_count += 1;
                    }
                    continue;
                }
                const r = layout.tileRect(area, cx, col.width, col.windows.items.len, ri, gaps, border);
                const visible = r.x + r.w > 0 and r.x < o.rect.w;
                try out.append(self.gpa, .{
                    .id = id,
                    .rect = r,
                    .content_w = r.w,
                    .content_h = r.h,
                    .visible = visible,
                    .focused = ws.focused != null and ws.focused.? == id,
                    .fullscreen = false,
                    .floating = false,
                });
            }
        }
        for (ws.floating.items) |id| {
            const w = self.windowConst(id) orelse continue;
            if (w.fullscreen) {
                if (fs_count < fullscreen_ids.len) {
                    fullscreen_ids[fs_count] = id;
                    fs_count += 1;
                }
                continue;
            }
            try out.append(self.gpa, .{
                .id = id,
                .rect = w.float_rect,
                .content_w = w.float_rect.w,
                .content_h = w.float_rect.h,
                .visible = true,
                .focused = ws.focused != null and ws.focused.? == id,
                .fullscreen = false,
                .floating = true,
            });
        }
        for (fullscreen_ids[0..fs_count]) |id| {
            try out.append(self.gpa, .{
                .id = id,
                .rect = .{ .x = 0, .y = 0, .w = o.rect.w, .h = o.rect.h },
                .content_w = o.rect.w,
                .content_h = o.rect.h,
                .visible = true,
                .focused = ws.focused != null and ws.focused.? == id,
                .fullscreen = true,
                .floating = false,
            });
        }
    }

    /// Find the topmost window at output-local coordinates on the active workspace.
    pub fn windowAt(self: *Manager, oi: usize, x: i32, y: i32, scratch: *std.ArrayList(Placement)) ?WindowId {
        self.arrange(oi, scratch) catch return null;
        var i = scratch.items.len;
        while (i > 0) {
            i -= 1;
            const p = scratch.items[i];
            if (p.visible and p.rect.contains(x, y)) return p.id;
        }
        return null;
    }
};
