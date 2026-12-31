//! Undo and redo for new and closed windows, tabs and splits. As on macOS,
//! closed terminals keep running, out of sight, until `undo-timeout` passes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const App = @import("App.zig");
const Window = @import("Window.zig");
const Surface = @import("Surface.zig");
const SplitView = @import("SplitView.zig");
const c = @import("c.zig");
const dialogs = @import("dialogs.zig");

const log = std.log.scoped(.win32);

pub const timer_id: c.UINT_PTR = 0x6702;

pub const State = struct {
    undo: Stack(Op) = .{},
    redo: Stack(Op) = .{},
    mode: enum { normal, undoing, redoing, disabled } = .normal,
    /// Hidden window that holds the closed terminals. Not in `App.windows`.
    parking: ?*Window = null,
    last_id: u64 = 0,
};

/// A closed tab and the position it had.
pub const Saved = struct { tab: Window.Tab, index: usize };

/// A split tree that a tab gets.
pub const Tree = struct { tab: u64, tree: SplitView.Tree, focused: *Surface };

/// What becomes of a tab when a terminal moves from or to it.
pub const Side = union(enum) {
    tree: Tree,
    /// The terminal was the only one in the tab.
    remove: u64,
    /// Make the tab, in a new window if that window is gone.
    create: struct { window: u64, saved: Saved, shell: Window.Shell },

    fn tab(self: Side) u64 {
        return switch (self) {
            .tree => |v| v.tab,
            .remove => |id| id,
            .create => 0,
        };
    }
};

/// What to do on undo or redo. Windows and tabs are referenced by id, because
/// they may be gone by then.
pub const Op = union(enum) {
    /// Put back an earlier split tree.
    tree: Tree,
    /// Move a terminal from one tab to another.
    move: struct { from: Side, to: Side },
    restore_tabs: struct { window: u64, tabs: std.ArrayList(Saved), shell: Window.Shell },
    restore_window: struct { tabs: std.ArrayList(Window.Tab), active: usize, shell: Window.Shell },
    /// Close restored tabs or windows again. Can be undone.
    close_tabs: std.ArrayList(u64),
    close_window: u64,
    /// Close new tabs or windows for good.
    discard_tab: u64,
    discard_window: u64,
    /// Create a tab in the window with this id.
    create_tab: u64,
    create_window,
};

pub fn nextId(app: *App) u64 {
    app.undo.last_id += 1;
    return app.undo.last_id;
}

/// Whether something closed now can be kept for an undo.
pub fn enabled(app: *App) bool {
    const state = &app.undo;
    if (app.quitting or state.mode == .disabled) return false;
    if (app.config.@"undo-timeout".asMilliseconds() == 0) return false;
    if (state.parking == null) {
        state.parking = Window.createParking(app) catch |err| {
            log.warn("error creating window for closed terminals err={}", .{err});
            return false;
        };
    }
    return true;
}

/// Takes ownership of the operation.
pub fn register(app: *App, op: Op) void {
    const state = &app.undo;
    const alloc = app.core_app.alloc;
    const timeout = app.config.@"undo-timeout".asMilliseconds();
    if (app.quitting or state.mode == .disabled or timeout == 0) return free(alloc, op);

    if (state.mode == .normal) clearStack(alloc, &state.redo);
    const stack = if (state.mode == .undoing) &state.redo else &state.undo;
    stack.push(alloc, op, c.GetTickCount64() + timeout) catch return free(alloc, op);
    log.debug("undo registered op={t} undo={d} redo={d}", .{
        std.meta.activeTag(op),
        state.undo.items.items.len,
        state.redo.items.items.len,
    });
    updateTimer(app);
}

pub const Direction = enum { undo, redo };

/// Returns false if there is nothing to undo or redo.
pub fn perform(app: *App, direction: Direction) bool {
    const state = &app.undo;
    // A confirmation of an earlier undo may still be open.
    if (app.quitting or state.mode != .normal) return false;
    expire(app);
    const stack = switch (direction) {
        .undo => &state.undo,
        .redo => &state.redo,
    };
    const op = stack.pop() orelse return false;
    log.debug("{t} op={t}", .{ direction, std.meta.activeTag(op) });

    state.mode = switch (direction) {
        .undo => .undoing,
        .redo => .redoing,
    };
    defer {
        state.mode = .normal;
        if (!app.quitting) updateTimer(app);
    }
    apply(app, op) catch |err| log.warn("error in {t} err={}", .{ direction, err });
    return true;
}

fn apply(app: *App, op_: Op) !void {
    const alloc = app.core_app.alloc;
    var op = op_;
    switch (op) {
        .tree => |v| {
            const found = findTab(app, v.tab) orelse return free(alloc, op);
            if (usedElsewhere(app, &v.tree, .{ v.tab, v.tab })) return free(alloc, op);
            const old = found.window.swapTree(found.index, v.tree, v.focused);
            register(app, .{ .tree = .{ .tab = v.tab, .tree = old.tree, .focused = old.focused } });
        },

        .move => |v| move(app, v.from, v.to),

        .restore_tabs => |*v| {
            defer free(alloc, op);
            var ids: std.ArrayList(u64) = .empty;
            errdefer ids.deinit(alloc);
            try ids.ensureTotalCapacity(alloc, v.tabs.items.len);

            // The window as it was, or else a new one.
            const single = v.tabs.items.len == 1;
            var window = findWindow(app, v.window);
            while (v.tabs.items.len > 0) {
                const saved = v.tabs.items[v.tabs.items.len - 1];
                if (window) |w| {
                    ids.appendAssumeCapacity(try w.insertTab(saved.tab, saved.index, single));
                } else {
                    const w = try Window.restore(app, &.{saved.tab}, 0, v.shell);
                    window = w;
                    ids.appendAssumeCapacity(w.tabs.items[0].id);
                }
                // The window owns it now.
                _ = v.tabs.pop();
            }
            if (window) |w| w.bringForward();
            register(app, .{ .close_tabs = ids });
        },

        .restore_window => |*v| {
            defer free(alloc, op);
            const window = try Window.restore(app, v.tabs.items, v.active, v.shell);
            v.tabs.clearRetainingCapacity();
            window.bringForward();
            register(app, .{ .close_window = window.id });
        },

        .close_tabs => |*ids| {
            defer ids.deinit(alloc);
            if (ids.items.len == 0) return;
            const found = findTab(app, ids.items[0]) orelse return;
            found.window.closeTabIds(ids.items);
        },

        .close_window => |id| if (findWindow(app, id)) |window| window.closeNow(),

        .discard_tab => |id| {
            const before = findTab(app, id) orelse return;
            const window_id = before.window.id;
            if (before.window.tabNeedsConfirm(before.index) and
                !dialogs.confirmClose(before.window.hwnd, .tab)) return;
            const found = findTab(app, id) orelse return;
            const ids = [_]u64{id};
            discard(app, found.window, &ids);
            register(app, .{ .create_tab = window_id });
        },

        .discard_window => |id| {
            const before = findWindow(app, id) orelse return;
            if (before.needsConfirm() and !dialogs.confirmClose(before.hwnd, .window)) return;
            const window = findWindow(app, id) orelse return;
            discard(app, window, null);
            register(app, .create_window);
        },

        .create_tab => |id| {
            const window = findWindow(app, id) orelse app.activeWindow() orelse {
                _ = try Window.create(app);
                return;
            };
            window.newTab(null);
        },

        .create_window => _ = try Window.create(app),
    }
}

/// Move a terminal between tabs, and register how to move it back. Takes
/// ownership of the trees.
pub fn move(app: *App, from: Side, to: Side) void {
    tryMove(app, from, to) catch |err| {
        log.warn("error moving terminal err={}", .{err});
        free(app.core_app.alloc, .{ .move = .{ .from = from, .to = to } });
    };
}

fn tryMove(app: *App, from: Side, to: Side) !void {
    // Check everything first, because we can't stop halfway.
    const tabs: [2]u64 = .{ from.tab(), to.tab() };
    const source = findTab(app, from.tab()) orelse return error.TabNotFound;
    switch (from) {
        .tree => |v| if (usedElsewhere(app, &v.tree, tabs)) return error.TerminalMoved,
        // Others that came later would go with it.
        .remove => if (source.window.tabs.items[source.index].tree.isSplit()) return error.TabNotEmpty,
        .create => unreachable,
    }

    // The new place comes first, so that the terminal is never without one.
    var target: *Window = undefined;
    const back_from: Side = switch (to) {
        .tree => |v| side: {
            const found = findTab(app, v.tab) orelse return error.TabNotFound;
            if (usedElsewhere(app, &v.tree, tabs)) return error.TerminalMoved;
            target = found.window;
            const old = target.swapTree(found.index, v.tree, v.focused);
            break :side .{ .tree = .{ .tab = v.tab, .tree = old.tree, .focused = old.focused } };
        },
        .create => |v| side: {
            if (usedElsewhere(app, &v.saved.tab.tree, tabs)) return error.TerminalMoved;
            if (findWindow(app, v.window)) |window| {
                target = window;
                break :side .{ .remove = try window.insertTab(v.saved.tab, v.saved.index, true) };
            }
            target = try Window.restore(app, &.{v.saved.tab}, 0, v.shell);
            break :side .{ .remove = target.tabs.items[0].id };
        },
        .remove => unreachable,
    };

    const old_place = findTab(app, from.tab()).?;
    const window = old_place.window;
    const back_to: Side = switch (from) {
        .tree => |v| side: {
            const old = window.swapTree(old_place.index, v.tree, v.focused);
            break :side .{ .tree = .{ .tab = v.tab, .tree = old.tree, .focused = old.focused } };
        },
        .remove => |id| side: {
            const window_id = window.id;
            const shell = window.shell();
            forgetTab(app, id);
            const removed = window.removeTab(old_place.index);
            break :side .{ .create = .{
                .window = window_id,
                .saved = .{ .tab = removed, .index = old_place.index },
                .shell = shell,
            } };
        },
        .create => unreachable,
    };
    target.bringForward();
    register(app, .{ .move = .{ .from = back_from, .to = back_to } });
}

/// Whether a terminal of a tree is open in a tab other than these.
fn usedElsewhere(app: *App, tree: *const SplitView.Tree, tabs: [2]u64) bool {
    var it = tree.iterator();
    while (it.next()) |entry| {
        const window = entry.view.window;
        const index = window.tabIndex(entry.view) orelse continue;
        const id = window.tabs.items[index].id;
        if (std.mem.indexOfScalar(u64, &tabs, id) == null) return true;
    }
    return false;
}

/// Close without keeping anything for an undo.
fn discard(app: *App, window: *Window, tabs: ?[]const u64) void {
    const mode = app.undo.mode;
    app.undo.mode = .disabled;
    defer app.undo.mode = mode;
    if (tabs) |ids| window.closeTabIds(ids) else window.closeNow();
}

/// Drop the operations on a tab that is being closed.
pub fn forgetTab(app: *App, id: u64) void {
    const alloc = app.core_app.alloc;
    for ([_]*Stack(Op){ &app.undo.undo, &app.undo.redo }) |stack| {
        var i: usize = 0;
        while (i < stack.items.items.len) {
            const drop = switch (stack.items.items[i].value) {
                .tree => |v| v.tab == id,
                .move => |v| v.from.tab() == id or v.to.tab() == id,
                .discard_tab => |v| v == id,
                .close_tabs => |*ids| drop: {
                    for (ids.items, 0..) |v, j| if (v == id) {
                        _ = ids.orderedRemove(j);
                        break;
                    };
                    break :drop ids.items.len == 0;
                },
                else => false,
            };
            if (drop) free(alloc, stack.items.orderedRemove(i).value) else i += 1;
        }
    }
}

pub fn forgetWindow(app: *App, id: u64) void {
    const alloc = app.core_app.alloc;
    for ([_]*Stack(Op){ &app.undo.undo, &app.undo.redo }) |stack| {
        var i: usize = 0;
        while (i < stack.items.items.len) {
            const drop = switch (stack.items.items[i].value) {
                .close_window, .discard_window => |v| v == id,
                else => false,
            };
            if (drop) free(alloc, stack.items.orderedRemove(i).value) else i += 1;
        }
    }
}

const Found = struct { window: *Window, index: usize };

fn findTab(app: *App, id: u64) ?Found {
    for (app.windows.items) |window| {
        if (window.tabById(id)) |index| return .{ .window = window, .index = index };
    }
    const quick = app.quick.window orelse return null;
    return .{ .window = quick, .index = quick.tabById(id) orelse return null };
}

fn findWindow(app: *App, id: u64) ?*Window {
    for (app.windows.items) |window| if (window.id == id) return window;
    return null;
}

/// Drop operations that are too old, which ends the terminals they held.
pub fn expire(app: *App) void {
    const alloc = app.core_app.alloc;
    const now = c.GetTickCount64();
    while (app.undo.undo.takeExpired(now)) |op| free(alloc, op);
    while (app.undo.redo.takeExpired(now)) |op| free(alloc, op);
    updateTimer(app);
}

fn updateTimer(app: *App) void {
    const hwnd = app.msg_hwnd orelse return;
    const a = app.undo.undo.nextExpiry();
    const b = app.undo.redo.nextExpiry();
    const next = @min(a orelse b orelse {
        _ = c.KillTimer(hwnd, timer_id);
        return;
    }, b orelse std.math.maxInt(u64));
    const wait = @max(1, @min(next -| c.GetTickCount64(), std.math.maxInt(i32)));
    _ = c.SetTimer(hwnd, timer_id, @intCast(wait), null);
}

/// Ends all closed terminals. Called when quitting.
pub fn deinit(app: *App) void {
    const alloc = app.core_app.alloc;
    clearStack(alloc, &app.undo.undo);
    clearStack(alloc, &app.undo.redo);
    app.undo.undo.items.deinit(alloc);
    app.undo.redo.items.deinit(alloc);
    app.undo.undo = .{};
    app.undo.redo = .{};
    if (app.msg_hwnd) |hwnd| _ = c.KillTimer(hwnd, timer_id);
    if (app.undo.parking) |window| {
        app.undo.parking = null;
        window.destroy();
    }
}

fn clearStack(alloc: Allocator, stack: *Stack(Op)) void {
    while (stack.pop()) |op| free(alloc, op);
}

fn free(alloc: Allocator, op_: Op) void {
    var op = op_;
    switch (op) {
        .tree => |*v| v.tree.deinit(),
        .move => |*v| for ([_]*Side{ &v.from, &v.to }) |side| switch (side.*) {
            .tree => |*t| t.tree.deinit(),
            .create => |t| Window.freeTab(alloc, t.saved.tab),
            .remove => {},
        },
        .restore_tabs => |*v| {
            for (v.tabs.items) |saved| Window.freeTab(alloc, saved.tab);
            v.tabs.deinit(alloc);
        },
        .restore_window => |*v| {
            for (v.tabs.items) |tab| Window.freeTab(alloc, tab);
            v.tabs.deinit(alloc);
        },
        .close_tabs => |*v| v.deinit(alloc),
        else => {},
    }
}

fn Stack(comptime T: type) type {
    return struct {
        const Self = @This();

        items: std.ArrayList(Item) = .empty,

        const Item = struct { value: T, expires: u64 };

        fn push(self: *Self, alloc: Allocator, value: T, expires: u64) Allocator.Error!void {
            try self.items.append(alloc, .{ .value = value, .expires = expires });
        }

        fn pop(self: *Self) ?T {
            const item = self.items.pop() orelse return null;
            return item.value;
        }

        /// Remove one value that has expired.
        fn takeExpired(self: *Self, now: u64) ?T {
            for (self.items.items, 0..) |item, i| {
                if (item.expires <= now) return self.items.orderedRemove(i).value;
            }
            return null;
        }

        fn nextExpiry(self: *const Self) ?u64 {
            var result: ?u64 = null;
            for (self.items.items) |item| {
                result = @min(result orelse item.expires, item.expires);
            }
            return result;
        }
    };
}

test "undo stack" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var stack: Stack(u32) = .{};
    defer stack.items.deinit(alloc);

    try testing.expectEqual(@as(?u64, null), stack.nextExpiry());
    try stack.push(alloc, 1, 100);
    // A shorter timeout after a config reload.
    try stack.push(alloc, 2, 50);
    try stack.push(alloc, 3, 200);
    try testing.expectEqual(@as(?u64, 50), stack.nextExpiry());

    try testing.expectEqual(@as(?u32, null), stack.takeExpired(49));
    try testing.expectEqual(@as(?u32, 1), stack.takeExpired(100));
    try testing.expectEqual(@as(?u32, 2), stack.takeExpired(100));
    try testing.expectEqual(@as(?u32, null), stack.takeExpired(100));
    try testing.expectEqual(@as(?u32, 3), stack.pop());
    try testing.expectEqual(@as(?u32, null), stack.pop());
}
