//! Saving and restoring windows for `window-save-state`: their placement,
//! tabs, splits, titles and working directories, and the quick terminal.
//!
//! With `default` the windows are only saved when Windows ends the session,
//! for example to install updates. The file is used once: opening Ghostty
//! while it already runs doesn't restore the same windows again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const cli = @import("../../cli.zig");
const compat_file = @import("../../lib/compat/file.zig");
const global = @import("../../global.zig");
const internal_os = @import("../../os/main.zig");
const App = @import("App.zig");
const Surface = @import("Surface.zig");
const Window = @import("Window.zig");
const tabmenu = @import("TabMenu.zig");
const c = @import("c.zig");

const log = std.log.scoped(.win32);

const version = 1;
const max_file_size = 16 * 1024 * 1024;

const RESTART_NO_CRASH: c.DWORD = 1;
const RESTART_NO_HANG: c.DWORD = 2;
extern "kernel32" fn RegisterApplicationRestart(
    command: ?c.LPCWSTR,
    flags: c.DWORD,
) callconv(.winapi) c.HRESULT;

pub const State = struct {
    /// Whether this process saves its windows. One that was started for a
    /// certain command or directory doesn't, so that it can't replace the
    /// windows of another.
    enabled: bool = true,
    /// The quick terminal from the file, until it is first shown.
    quick: ?Quick = null,

    const Quick = struct { arena: ArenaAllocator, tab: SavedTab };
};

const Saved = struct {
    version: u32 = version,
    windows: []const SavedWindow = &.{},
    /// Index of the window that was used last.
    active: usize = 0,
    quick: ?SavedTab = null,
};

pub const SavedWindow = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    maximized: bool = false,
    fullscreen: bool = false,
    active: usize = 0,
    tabs: []const SavedTab,
};

pub const SavedTab = struct {
    title: ?[]const u8 = null,
    color: tabmenu.Color = .none,
    /// Indexes into nodes.
    focused: usize = 0,
    zoomed: ?usize = null,
    /// The split tree in its own order, with the root first.
    nodes: []const SavedNode,
};

pub const SavedNode = struct {
    surface: ?SavedSurface = null,
    split: ?SavedSplit = null,
};

pub const SavedSurface = struct {
    pwd: ?[]const u8 = null,
    title: ?[]const u8 = null,
    title_override: ?[]const u8 = null,
};

const SavedSplit = struct {
    vertical: bool,
    ratio: f32,
    left: usize,
    right: usize,
};

pub const Reason = enum { exit, session_end };

/// Save the windows if the configuration asks for it.
pub fn save(app: *App, reason: Reason) void {
    if (!app.state.enabled) return;
    switch (app.config.@"window-save-state") {
        .never => return,
        .default => if (reason == .exit) return,
        .always => {},
    }
    var arena: ArenaAllocator = .init(app.core_app.alloc);
    defer arena.deinit();
    write(arena.allocator(), app) catch |err| {
        log.warn("error saving window state err={}", .{err});
    };
}

fn write(arena: Allocator, app: *App) !void {
    var windows: std.ArrayList(SavedWindow) = .empty;
    var active: usize = 0;
    const last = app.activeWindow();
    for (app.windows.items) |window| {
        const saved = try saveWindow(arena, window) orelse continue;
        if (last == window) active = windows.items.len;
        try windows.append(arena, saved);
    }
    const quick: ?SavedTab = quick: {
        // One that wasn't shown since it was restored is still pending.
        if (app.state.quick) |v| break :quick v.tab;
        const window = app.quick.window orelse break :quick null;
        if (window.tabs.items.len == 0) break :quick null;
        break :quick try saveTab(arena, &window.tabs.items[0]);
    };
    // Keep what was saved when the last window closed.
    if (windows.items.len == 0 and quick == null) return;

    const saved: Saved = .{ .windows = windows.items, .active = active, .quick = quick };
    const text = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(saved, .{})});
    const path = try filePath(arena, app);
    const io = global.io();
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll(text);
    try writer.end();
    log.debug("saved window state windows={}", .{windows.items.len});
}

fn saveWindow(arena: Allocator, window: *Window) !?SavedWindow {
    var tabs: std.ArrayList(SavedTab) = .empty;
    var active: usize = 0;
    for (window.tabs.items, 0..) |*tab, i| {
        const saved = try saveTab(arena, tab) orelse continue;
        if (i == window.active) active = tabs.items.len;
        try tabs.append(arena, saved);
    }
    if (tabs.items.len == 0) return null;
    const placement = window.shell().placement;
    const r = placement.rcNormalPosition;
    return .{
        .left = r.left,
        .top = r.top,
        .right = r.right,
        .bottom = r.bottom,
        .maximized = placement.showCmd == c.SW_MAXIMIZE,
        .fullscreen = window.fullscreen_saved != null,
        .active = active,
        .tabs = tabs.items,
    };
}

/// Null for a tab that was opened for a certain command, as on macOS.
fn saveTab(arena: Allocator, tab: *const Window.Tab) !?SavedTab {
    const nodes = try arena.alloc(SavedNode, tab.tree.nodes.len);
    var focused: usize = 0;
    for (tab.tree.nodes, nodes, 0..) |node, *saved, i| switch (node) {
        .leaf => |surface| {
            if (surface.custom_command) return null;
            if (surface == tab.focused) focused = i;
            saved.* = .{ .surface = .{
                .pwd = if (surface.initialized) try surface.core_surface.pwd(arena) else null,
                .title = try dupe(arena, surface.title),
                .title_override = try dupe(arena, surface.title_override),
            } };
        },
        .split => |split| saved.* = .{ .split = .{
            .vertical = split.layout == .vertical,
            .ratio = @floatCast(split.ratio),
            .left = split.left.idx(),
            .right = split.right.idx(),
        } },
    };
    return .{
        .title = try dupe(arena, tab.title_override),
        .color = tab.color,
        .focused = focused,
        .zoomed = if (tab.tree.zoomed) |v| v.idx() else null,
        .nodes = nodes,
    };
}

fn dupe(arena: Allocator, value: ?[:0]const u8) !?[]const u8 {
    return try arena.dupe(u8, value orelse return null);
}

/// Open the saved windows. Returns whether there were any.
pub fn restore(app: *App) bool {
    const alloc = app.core_app.alloc;
    const args = scanArgs(alloc);
    app.state.enabled = !args.specific;
    if (!app.state.enabled) return false;

    const setting = app.config.@"window-save-state";
    if (setting != .never and !args.any) {
        // Lets Windows open Ghostty again after a restart, if the user has
        // turned that on for their apps.
        _ = RegisterApplicationRestart(null, RESTART_NO_CRASH | RESTART_NO_HANG);
    }

    var arena: ArenaAllocator = .init(alloc);
    var keep = false;
    defer if (!keep) arena.deinit();
    const saved = read(arena.allocator(), app) catch |err| {
        log.warn("error reading window state err={}", .{err});
        return false;
    } orelse return false;
    if (setting == .never) return false;

    var last: ?*Window = null;
    for (saved.windows, 0..) |*window, i| {
        const created = Window.restoreSaved(app, window) catch |err| {
            log.warn("error restoring window err={}", .{err});
            continue;
        };
        if (i == saved.active or last == null) last = created;
    }
    if (last) |window| window.bringForward();
    if (saved.quick) |tab| if (valid(tab.nodes)) {
        app.state.quick = .{ .arena = arena, .tab = tab };
        keep = true;
    };
    return last != null;
}

/// Read the file and delete it.
fn read(arena: Allocator, app: *App) !?Saved {
    const path = try filePath(arena, app);
    const io = global.io();
    const text = text: {
        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.close(io);
        break :text try compat_file.readToEndAlloc(file, arena, max_file_size);
    };
    try std.Io.Dir.cwd().deleteFile(io, path);
    const saved = try std.json.parseFromSliceLeaky(Saved, arena, text, .{
        .ignore_unknown_fields = true,
    });
    return if (saved.version == version) saved else null;
}

/// Create the tab of the quick terminal from the file. Returns false if there
/// is none.
pub fn restoreQuick(app: *App, window: *Window) bool {
    var quick = app.state.quick orelse return false;
    app.state.quick = null;
    defer quick.arena.deinit();
    window.addSavedTab(&quick.tab) catch |err| {
        log.warn("error restoring quick terminal err={}", .{err});
        return false;
    };
    window.showSavedTabs(0);
    return true;
}

pub fn deinit(app: *App) void {
    if (app.state.quick) |*quick| quick.arena.deinit();
    app.state.quick = null;
}

pub const Args = struct {
    any: bool = false,
    /// Whether they ask for a certain command or directory.
    specific: bool = false,
};

pub fn scanArgs(alloc: Allocator) Args {
    var result: Args = .{};
    var iter = cli.args.argsIterator(alloc, global.args()) catch return result;
    defer iter.deinit();
    while (iter.next()) |arg| {
        result.any = true;
        if (std.mem.eql(u8, arg, "-e")) {
            result.specific = true;
            break;
        }
        for ([_][]const u8{ "--command=", "--initial-command=", "--working-directory=" }) |prefix| {
            if (std.mem.startsWith(u8, arg, prefix)) result.specific = true;
        }
    }
    return result;
}

fn filePath(arena: Allocator, app: *App) ![]const u8 {
    var env = try global.environMap();
    defer env.deinit();
    const dir = try internal_os.xdg.state(global.io(), arena, &env, .{ .subdir = "ghostty" });
    const name = if (app.config.class) |class| name: {
        const safe = try arena.dupe(u8, class);
        for (safe) |*ch| if (!std.ascii.isAlphanumeric(ch.*)) {
            ch.* = '_';
        };
        break :name try std.fmt.allocPrint(arena, "windows-{s}.json", .{safe});
    } else "windows.json";
    return try std.fs.path.join(arena, &.{ dir, name });
}

/// Whether the nodes form a single tree from the first one.
pub fn valid(nodes: []const SavedNode) bool {
    if (nodes.len == 0 or nodes.len >= std.math.maxInt(u16)) return false;
    var children: usize = 0;
    for (nodes, 0..) |node, i| {
        if ((node.surface == null) == (node.split == null)) return false;
        const split = node.split orelse continue;
        if (!(split.ratio >= 0 and split.ratio <= 1)) return false;
        if (split.left == split.right) return false;
        for ([_]usize{ split.left, split.right }) |child| {
            if (child == 0 or child == i or child >= nodes.len) return false;
        }
        children += 2;
    }
    if (children != nodes.len - 1) return false;

    // With the right number of edges it is a tree if every node is reached.
    var reached: usize = 0;
    return count(nodes, 0, &reached) and reached == nodes.len;
}

fn count(nodes: []const SavedNode, i: usize, reached: *usize) bool {
    reached.* += 1;
    if (reached.* > nodes.len) return false;
    const split = nodes[i].split orelse return true;
    return count(nodes, split.left, reached) and count(nodes, split.right, reached);
}

test "saved split tree is checked" {
    const testing = std.testing;
    const leaf: SavedNode = .{ .surface = .{} };
    try testing.expect(valid(&.{leaf}));
    try testing.expect(!valid(&.{}));
    try testing.expect(!valid(&.{.{}}));
    try testing.expect(!valid(&.{ leaf, leaf }));
    try testing.expect(valid(&.{
        .{ .split = .{ .vertical = false, .ratio = 0.5, .left = 1, .right = 2 } },
        leaf,
        leaf,
    }));
    try testing.expect(!valid(&.{
        .{ .split = .{ .vertical = false, .ratio = 0.5, .left = 1, .right = 3 } },
        leaf,
        leaf,
    }));
    // Two nodes that only lead to each other.
    try testing.expect(!valid(&.{
        leaf,
        .{ .split = .{ .vertical = false, .ratio = 0.5, .left = 2, .right = 3 } },
        .{ .split = .{ .vertical = false, .ratio = 0.5, .left = 1, .right = 4 } },
        leaf,
        leaf,
    }));
}

test "saved windows can be read back" {
    const testing = std.testing;
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const saved: Saved = .{ .windows = &.{.{
        .left = -5,
        .top = 1,
        .right = 800,
        .bottom = 600,
        .tabs = &.{.{ .title = "a \"b\"", .nodes = &.{.{ .surface = .{ .pwd = "C:\\dev" } }} }},
    }} };
    const text = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(saved, .{})});
    const back = try std.json.parseFromSliceLeaky(Saved, alloc, text, .{});
    try testing.expectEqual(@as(i32, -5), back.windows[0].left);
    try testing.expectEqualStrings("a \"b\"", back.windows[0].tabs[0].title.?);
    try testing.expectEqualStrings("C:\\dev", back.windows[0].tabs[0].nodes[0].surface.?.pwd.?);
    try testing.expect(back.quick == null);
}
