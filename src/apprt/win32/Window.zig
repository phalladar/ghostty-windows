const Window = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const configpkg = @import("../../config.zig");
const App = @import("App.zig");
const CoreSurface = @import("../../Surface.zig");
const Surface = @import("Surface.zig");
const TabBar = @import("TabBar.zig");
const CommandPalette = @import("CommandPalette.zig");
const TabOverview = @import("TabOverview.zig");
const statepkg = @import("state.zig");
const tabmenu = @import("TabMenu.zig");
const SplitView = @import("SplitView.zig");
const backdrop = @import("backdrop.zig");
const c = @import("c.zig");
const dialogs = @import("dialogs.zig");
const quickpkg = @import("quick.zig");
const undopkg = @import("undo.zig");

const log = std.log.scoped(.win32);

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const style = c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN;
const ex_style: c.DWORD = 0;
const ws_caption: c.DWORD = 0x00C00000;
const default_columns = 80;
const default_rows = 24;
const cascade_step = 32;
const WM_ENDSESSION: c.UINT = 0x0016;
const WM_GHOSTTY_QUICK_BLUR = c.WM_APP + 0x61;

app: *App,
/// Identifies the window in undo operations.
id: u64,
hwnd: ?c.HWND = null,
tabs: std.ArrayList(Tab) = .empty,
active: usize = 0,
tab_bar: TabBar = .{},
split_view: SplitView = .{},
drag: ?SplitView.Handle = null,
sizing: bool = false,
size_limit: apprt.action.SizeLimit = .{
    .min_width = 0,
    .min_height = 0,
    .max_width = 0,
    .max_height = 0,
},
title_override: ?[:0]const u8 = null,
palette: CommandPalette = .{},
overview: TabOverview = .{},
/// Size from window-width/window-height, in unscaled client pixels.
initial_size: ?apprt.action.InitialSize = null,
bell_ringing: bool = false,
/// Whether the desktop behind the window is blurred.
blurred: bool = false,
/// The background a program has set in the terminal at the top, if any. The
/// title bar and the tab bar follow it.
background: ?configpkg.Config.Color = null,
fullscreen_saved: ?FullscreenSaved = null,
/// Whether this is the quick terminal, which has a single tab.
quick: bool = false,
/// Whether this is the hidden window that holds closed terminals for an undo.
/// It never has tabs.
parking: bool = false,

pub const Tab = struct {
    /// Identifies the tab in undo operations.
    id: u64,
    tree: SplitView.Tree,
    focused: *Surface,
    title_override: ?[:0]const u8 = null,
    color: tabmenu.Color = .none,
};

/// What a closed window needs besides its tabs to be opened again.
pub const Shell = struct {
    placement: c.WINDOWPLACEMENT,
    size_limit: apprt.action.SizeLimit,
};

const Kind = enum { normal, quick, parking };

const FullscreenSaved = struct {
    style: c.LONG_PTR,
    placement: c.WINDOWPLACEMENT,
};

pub const Chrome = struct {
    dark: bool = true,
    caption: ?c.COLORREF = null,
    text: ?c.COLORREF = null,

    pub fn init(config: *const configpkg.Config, scheme: apprt.ColorScheme) Chrome {
        return switch (config.@"window-theme") {
            .auto => .{ .dark = isDark(config.background) },
            .system => .{ .dark = scheme == .dark },
            .light => .{ .dark = false },
            .dark => .{ .dark = true },
            .ghostty => ghostty: {
                const bg = config.@"window-titlebar-background" orelse config.background;
                const fg = config.@"window-titlebar-foreground" orelse config.foreground;
                break :ghostty .{
                    .dark = isDark(bg),
                    .caption = colorRef(bg),
                    .text = colorRef(fg),
                };
            },
        };
    }

    /// The colors when a program has changed the background.
    fn withBackground(self: Chrome, config: *const configpkg.Config, bg: configpkg.Config.Color) Chrome {
        if (config.@"window-theme" != .ghostty or config.@"window-titlebar-background" != null) return self;
        return .{
            .dark = isDark(bg),
            .caption = colorRef(bg),
            .text = if (config.@"window-titlebar-foreground" != null)
                self.text
            else
                colorRef(readable(config, bg)),
        };
    }

    /// The foreground, unless it can't be read on this background.
    pub fn readable(config: *const configpkg.Config, bg: configpkg.Config.Color) configpkg.Config.Color {
        const dark = isDark(bg);
        if (isDark(config.foreground) != dark) return config.foreground;
        return if (dark) .{ .r = 0xFF, .g = 0xFF, .b = 0xFF } else .{ .r = 0, .g = 0, .b = 0 };
    }

    pub fn isDark(color: configpkg.Config.Color) bool {
        return color.toTerminalRGB().perceivedLuminance() <= 0.5;
    }

    pub fn colorRef(color: configpkg.Config.Color) c.COLORREF {
        return @as(c.COLORREF, color.r) |
            (@as(c.COLORREF, color.g) << 8) |
            (@as(c.COLORREF, color.b) << 16);
    }
};

pub fn create(app: *App) !*Window {
    const self = try createInitial(app);
    undopkg.register(app, .{ .discard_window = self.id });
    return self;
}

/// The window opened at startup, which can't be undone.
pub fn createInitial(app: *App) !*Window {
    const prev = app.activeWindow();
    const self = try createHost(app, .normal);
    const hwnd = self.hwnd.?;
    errdefer _ = c.DestroyWindow(hwnd);

    _ = try self.addTab(null, .window);
    self.place(prev);

    self.applyChrome(app.chrome);
    _ = c.ShowWindow(hwnd, if (app.config.maximize) c.SW_MAXIMIZE else c.SW_SHOWNORMAL);
    if (app.config.fullscreen != .false) self.toggleFullscreen();
    _ = c.UpdateWindow(hwnd);
    if (self.activeSurface()) |surface| surface.created_ms = c.GetTickCount64();
    log.debug("window created hwnd={x}", .{@intFromPtr(hwnd)});
    return self;
}

/// The quick terminal's window, hidden and without a tab.
pub fn createQuick(app: *App) !*Window {
    return createHost(app, .quick);
}

pub fn createParking(app: *App) !*Window {
    return createHost(app, .parking);
}

fn createHost(app: *App, kind: Kind) !*Window {
    const alloc = app.core_app.alloc;
    const quick = kind == .quick;
    const self = try alloc.create(Window);
    self.* = .{
        .app = app,
        .id = undopkg.nextId(app),
        .quick = quick,
        .parking = kind == .parking,
    };

    const hwnd = c.CreateWindowExW(
        if (quick) c.WS_EX_TOPMOST | c.WS_EX_TOOLWINDOW else ex_style,
        App.window_class_name,
        L("Ghostty"),
        if (quick) c.WS_POPUP | c.WS_CLIPCHILDREN else style,
        c.CW_USEDEFAULT,
        c.CW_USEDEFAULT,
        c.CW_USEDEFAULT,
        c.CW_USEDEFAULT,
        null,
        null,
        app.instance,
        self,
    ) orelse {
        alloc.destroy(self);
        return error.CreateWindowFailed;
    };
    errdefer _ = c.DestroyWindow(hwnd);

    self.blurred = backdrop.apply(hwnd, &app.config, false);

    // CreateWindowEx always adds the caption, so remove it afterwards.
    if (app.config.@"window-decoration" == .none) self.toggleDecorations();

    if (kind == .normal) try app.addWindow(self);
    try self.tab_bar.create(hwnd, app.instance);
    return self;
}

pub fn destroy(self: *Window) void {
    self.destroyTabs();
    if (self.hwnd) |hwnd| _ = c.DestroyWindow(hwnd);
}

fn destroyTabs(self: *Window) void {
    self.cancelDrag();
    self.split_view.clear();
    while (self.tabs.pop()) |tab| freeTab(self.app.core_app.alloc, tab);
    self.active = 0;
}

/// The surfaces are destroyed unless an undo operation still holds them.
pub fn freeTab(alloc: std.mem.Allocator, tab: Tab) void {
    var tree = tab.tree;
    if (tab.title_override) |v| alloc.free(v);
    tree.deinit();
}

pub fn requestClose(self: *Window) void {
    if (self.hwnd) |hwnd| _ = c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0);
}

pub fn activeSurface(self: *const Window) ?*Surface {
    if (self.active >= self.tabs.items.len) return null;
    return self.tabs.items[self.active].focused;
}

pub fn configChanged(self: *Window, chrome: Chrome) void {
    self.tab_bar.updateFont();
    self.applyChrome(chrome);
    self.updateDimming();
    self.updateBackdrop();
    self.palette.close();
    self.overview.close();
}

pub fn tabIndex(self: *const Window, surface: *const Surface) ?usize {
    for (self.tabs.items, 0..) |*tab, i| {
        if (tab.tree.locate(surface) != null) return i;
    }
    return null;
}

pub fn tabById(self: *const Window, id: u64) ?usize {
    for (self.tabs.items, 0..) |*tab, i| if (tab.id == id) return i;
    return null;
}

pub fn isSplit(self: *const Window, surface: *const Surface) bool {
    const index = self.tabIndex(surface) orelse return false;
    return self.tabs.items[index].tree.isSplit();
}

pub fn tabTitle(self: *const Window, index: usize) []const u8 {
    const tab = self.tabs.items[index];
    return tab.title_override orelse tab.focused.getEffectiveTitle() orelse "Ghostty";
}

fn tabBarVisible(self: *const Window, count: usize) bool {
    if (self.quick) return false;
    return switch (self.app.config.@"window-show-tab-bar") {
        .always => true,
        .auto => count > 1,
        .never => false,
    };
}

pub fn contentRect(self: *const Window, count: usize) c.RECT {
    var rect: c.RECT = .{};
    const hwnd = self.hwnd orelse return rect;
    _ = c.GetClientRect(hwnd, &rect);
    if (self.tabBarVisible(count)) rect.top = @min(rect.bottom, rect.top + self.tab_bar.height());
    if (self.quick) quickpkg.inset(self, &rect);
    return rect;
}

pub fn newTab(self: *Window, parent: ?*CoreSurface) void {
    if (self.quick) return dialogs.info(
        self.hwnd,
        L("Ghostty"),
        L("Cannot Create New Tab"),
        L("Tabs aren't supported in the Quick Terminal."),
    );
    self.overview.close();
    const p = parent orelse if (self.activeSurface()) |s| s.core() else null;
    const surface = self.addTab(p, .tab) catch |err| {
        log.warn("error creating tab err={}", .{err});
        return;
    };
    const index = self.tabIndex(surface) orelse return;
    undopkg.register(self.app, .{ .discard_tab = self.tabs.items[index].id });
}

pub fn addTab(
    self: *Window,
    parent: ?*CoreSurface,
    context: apprt.surface.NewSurfaceContext,
) !*Surface {
    const alloc = self.app.core_app.alloc;
    try self.tabs.ensureUnusedCapacity(alloc, 1);
    const count = self.tabs.items.len;
    const index = switch (self.app.config.@"window-new-tab-position") {
        .current => if (count == 0) 0 else @min(self.active + 1, count),
        .end => count,
    };
    const prev = self.activeSurface();
    const surface = try Surface.create(self, self.contentRect(count + 1), context, parent, null);
    errdefer surface.unref();
    const tree = try SplitView.Tree.init(alloc, surface);
    self.tabs.insertAssumeCapacity(index, .{
        .id = undopkg.nextId(self.app),
        .tree = tree,
        .focused = surface,
    });
    // The tree holds it now.
    surface.unref();
    self.activate(index, prev);
    return surface;
}

fn activate(self: *Window, index: usize, prev: ?*Surface) void {
    if (index >= self.tabs.items.len) return;
    const focus = self.shouldFocus(prev);
    if (index != self.active) self.cancelDrag();
    self.active = index;
    self.layout();
    if (focus) self.focusActive();
    self.tab_bar.invalidate();
    self.refreshTitle();
}

fn shouldFocus(self: *const Window, prev: ?*Surface) bool {
    const hwnd = self.hwnd orelse return false;
    if (prev) |p| if (p.hwnd) |h| if (c.GetFocus() == h) return true;
    return c.GetForegroundWindow() == hwnd and !c.IsIconic(hwnd).toBool();
}

pub fn focusActive(self: *Window) void {
    if (self.overview.active) {
        if (self.overview.field) |field| _ = c.SetFocus(field);
        return;
    }
    const surface = self.activeSurface() orelse return;
    if (surface.hwnd) |h| _ = c.SetFocus(h);
}

/// The child window that gets the keyboard when this window is activated.
fn focusTarget(self: *const Window) ?c.HWND {
    if (self.overview.active) return self.overview.field;
    const surface = self.activeSurface() orelse return null;
    return surface.focusTarget();
}

pub fn selectSurface(self: *Window, surface: *Surface) void {
    const index = self.tabIndex(surface) orelse return;
    if (index == self.active) return self.focusSplit(index, surface);
    self.retarget(&self.tabs.items[index], surface);
    self.selectTab(index);
}

pub fn selectTab(self: *Window, index: usize) void {
    if (index == self.active) return;
    self.activate(index, self.activeSurface());
}

pub fn gotoTab(self: *Window, tab: apprt.action.GotoTab) bool {
    const total = self.tabs.items.len;
    if (total == 0) return false;
    const current = @min(self.active, total - 1);
    const target: usize = switch (tab) {
        .previous => if (current > 0) current - 1 else total - 1,
        .next => if (current < total - 1) current + 1 else 0,
        .last => total - 1,
        _ => n: {
            const n = std.math.cast(usize, @backingInt(tab)) orelse return false;
            if (n == 0) return false;
            break :n @min(n - 1, total - 1);
        },
    };
    if (target == current) return false;
    self.selectTab(target);
    return true;
}

pub fn moveTab(self: *Window, surface: *Surface, amount: isize) bool {
    const total = self.tabs.items.len;
    if (total <= 1) return false;
    const pos = self.tabIndex(surface) orelse return false;
    const max: isize = @intCast(total - 1);
    const initial: isize = @as(isize, @intCast(pos)) + amount;
    const desired: usize = @intCast(if (initial < 0)
        @max(0, max + initial + 1)
    else if (initial > max)
        @min(max, initial - max - 1)
    else
        initial);
    if (desired == pos) return false;
    const active = self.activeSurface();
    const tab = self.tabs.orderedRemove(pos);
    self.tabs.insertAssumeCapacity(desired, tab);
    if (active) |a| self.active = self.tabIndex(a) orelse self.active;
    self.tab_bar.invalidate();
    return true;
}

pub fn moveTabToNewWindow(self: *Window, surface: *Surface) bool {
    const index = self.tabIndex(surface) orelse return false;
    if (self.tabs.items.len <= 1) return false;
    return self.tearOffTab(index, null, 0);
}

pub fn detachTab(self: *Window, index: usize, pt: c.POINT, grab: i32) ?*Window {
    if (self.tabs.items.len <= 1) return null;
    return self.spawnWindow(index, pt, grab, true);
}

pub fn dropTab(self: *Window, index: usize, pt: c.POINT, grab: i32) void {
    const root = if (c.WindowFromPoint(pt)) |h| c.GetAncestor(h, c.GA_ROOT) else null;
    if (root) |r| for (self.app.windows.items) |target| {
        if (target == self or target.hwnd != r) continue;
        const at = target.tab_bar.dropIndex(pt) orelse break;
        if (!self.transferTab(index, target, at)) return;
        if (target.hwnd) |h| _ = c.SetForegroundWindow(h);
        return;
    };
    _ = self.tearOffTab(index, pt, grab);
}

fn tearOffTab(self: *Window, index: usize, drop: ?c.POINT, grab: i32) bool {
    const hwnd = self.hwnd orelse return false;
    if (index >= self.tabs.items.len) return false;
    const dpi = c.GetDpiForWindow(hwnd);
    var frame: c.RECT = .{};
    _ = c.AdjustWindowRectExForDpi(&frame, currentStyle(hwnd), .FALSE, ex_style, dpi);

    if (self.tabs.items.len == 1) {
        const pt = drop orelse return false;
        const bar = self.tabBarHeight();
        const x = pt.x - grab + frame.left;
        const y = pt.y - @divTrunc(bar, 2) + frame.top;
        _ = c.SetWindowPos(hwnd, null, x, y, 0, 0, c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE);
        return true;
    }
    return self.spawnWindow(index, drop, grab, false) != null;
}

fn spawnWindow(self: *Window, index: usize, drop: ?c.POINT, grab: i32, live: bool) ?*Window {
    const hwnd = self.hwnd orelse return null;
    if (index >= self.tabs.items.len) return null;
    const dpi = c.GetDpiForWindow(hwnd);
    var frame: c.RECT = .{};
    _ = c.AdjustWindowRectExForDpi(&frame, currentStyle(hwnd), .FALSE, ex_style, dpi);

    const content = self.contentRect(self.tabs.items.len);
    const target = createHost(self.app, .normal) catch |err| {
        log.warn("error creating window for tab err={}", .{err});
        return null;
    };
    const target_hwnd = target.hwnd.?;
    const bar = if (target.tabBarVisible(1)) target.tab_bar.height() else 0;
    const size = outerSize(
        target_hwnd,
        @intCast(@max(1, content.right - content.left)),
        @intCast(@max(1, content.bottom - content.top + bar)),
    );

    var x: i32 = 0;
    var y: i32 = 0;
    if (drop) |pt| {
        x = pt.x - grab + frame.left;
        y = if (bar > 0) pt.y - @divTrunc(bar, 2) + frame.top else pt.y + @divTrunc(frame.top, 2);
    } else {
        var rect: c.RECT = .{};
        _ = c.GetWindowRect(hwnd, &rect);
        const step: i32 = @intCast(@divTrunc(cascade_step * dpi, 96));
        x = rect.left + step;
        y = rect.top + step;
    }
    const monitor = c.MonitorFromPoint(drop orelse .{ .x = x, .y = y }, c.MONITOR_DEFAULTTONEAREST);
    var info: c.MONITORINFO = .{};
    if (!live and monitor != null and c.GetMonitorInfoW(monitor.?, &info).toBool()) {
        const work = info.rcWork;
        x = @max(work.left, @min(x, work.right - size.x));
        y = @max(work.top, @min(y, work.bottom - size.y));
    }
    const on: c.BOOL = .TRUE;
    _ = c.DwmSetWindowAttribute(target_hwnd, c.DWMWA_CLOAK, &on, @sizeOf(c.BOOL));
    if (live) target.setTransitions(false);
    target.applyChrome(self.app.chrome);
    _ = c.SetWindowPos(target_hwnd, null, x, y, size.x, size.y, c.SWP_NOACTIVATE);

    if (!self.transferTab(index, target, 0)) {
        _ = c.DestroyWindow(target_hwnd);
        return null;
    }
    _ = c.ShowWindow(target_hwnd, if (live) c.SW_SHOWNA else c.SW_SHOWNORMAL);
    _ = c.UpdateWindow(target_hwnd);
    target.presentActive(reveal_timeout_ms);
    const off: c.BOOL = .FALSE;
    _ = c.DwmSetWindowAttribute(target_hwnd, c.DWMWA_CLOAK, &off, @sizeOf(c.BOOL));
    return target;
}

const reveal_timeout_ms = 80;

pub fn setTransitions(self: *Window, enabled: bool) void {
    const hwnd = self.hwnd orelse return;
    const disabled: c.BOOL = if (enabled) .FALSE else .TRUE;
    _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_TRANSITIONS_FORCEDISABLED, &disabled, @sizeOf(c.BOOL));
}

/// Hide the window without an effect on the focus or the mouse capture.
pub fn setCloaked(self: *Window, cloaked: bool) void {
    const hwnd = self.hwnd orelse return;
    const value: c.BOOL = if (cloaked) .TRUE else .FALSE;
    _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_CLOAK, &value, @sizeOf(c.BOOL));
}

fn presentActive(self: *Window, timeout_ms: u32) void {
    if (self.active >= self.tabs.items.len) return;
    const tab = &self.tabs.items[self.active];
    const n: u32 = @intCast(@max(1, tab.tree.nodes.len));
    var it = tab.tree.iterator();
    while (it.next()) |entry| {
        if (!entry.view.presentFresh(@max(10, timeout_ms / n))) {
            log.debug("reveal present timed out", .{});
        }
    }
}

/// Move the surfaces of a tree into this window.
fn adopt(self: *Window, tree: *const SplitView.Tree) void {
    const hwnd = self.hwnd orelse return;
    const dpi = c.GetDpiForWindow(hwnd);
    const scale = @as(f32, @floatFromInt(dpi)) / 96.0;
    var it = tree.iterator();
    while (it.next()) |entry| {
        const surface = entry.view;
        if (surface.window == self) continue;
        surface.window = self;
        if (surface.hwnd) |h| _ = c.SetParent(h, hwnd);
        surface.inspector.reparent(hwnd);
        if (surface.content_scale.x != scale) surface.dpiChanged(dpi);
        surface.refresh();
    }
}

/// Hide the surfaces of a closed tree that `keep` doesn't have, and move them
/// out of this window so that they outlive it.
fn park(self: *Window, tree: *const SplitView.Tree, keep: ?*const SplitView.Tree) void {
    const parking = self.app.undo.parking orelse return;
    const parking_hwnd = parking.hwnd orelse return;
    var it = tree.iterator();
    while (it.next()) |entry| {
        const surface = entry.view;
        if (keep) |k| if (k.locate(surface) != null) continue;
        // It moved to another window or tab.
        if (surface.window != self or self.tabIndex(surface) != null) continue;
        surface.window = parking;
        const h = surface.hwnd orelse continue;
        _ = c.ShowWindow(h, c.SW_HIDE);
        surface.setVisible(false);
        _ = c.SetParent(h, parking_hwnd);
        surface.inspector.hide();
        surface.inspector.reparent(parking_hwnd);
    }
}

/// Keep the tree a tab had before a change, so that the change can be undone.
fn retireTree(self: *Window, tab_id: u64, old: SplitView.Tree, focused: *Surface) void {
    var tree = old;
    const index = self.tabById(tab_id) orelse return tree.deinit();
    if (!undopkg.enabled(self.app)) return tree.deinit();
    self.park(&tree, &self.tabs.items[index].tree);
    undopkg.register(self.app, .{ .tree = .{ .tab = tab_id, .tree = tree, .focused = focused } });
}

/// Replace the tree of a tab for undo and redo. Returns what it had.
pub fn swapTree(
    self: *Window,
    index: usize,
    tree: SplitView.Tree,
    focused: *Surface,
) struct { tree: SplitView.Tree, focused: *Surface } {
    self.cancelDrag();
    const tab = &self.tabs.items[index];
    const old = tab.tree;
    const old_focused = tab.focused;
    const focus = index == self.active and self.shouldFocus(old_focused);
    self.adopt(&tree);
    tab.tree = tree;
    tab.focused = focused;
    self.layout();
    if (focus) self.focusActive();
    self.park(&old, &tree);
    self.tab_bar.invalidate();
    self.refreshTitle();
    self.selectTab(index);
    return .{ .tree = old, .focused = old_focused };
}

/// Add a closed tab again. Returns its new id.
pub fn insertTab(self: *Window, tab: Tab, at: usize, select: bool) !u64 {
    try self.tabs.ensureUnusedCapacity(self.app.core_app.alloc, 1);
    var new = tab;
    new.id = undopkg.nextId(self.app);
    const prev = self.activeSurface();
    self.adopt(&new.tree);
    const pos = @min(at, self.tabs.items.len);
    self.tabs.insertAssumeCapacity(pos, new);
    if (select) {
        self.activate(pos, prev);
    } else {
        if (pos <= self.active) self.active += 1;
        self.layout();
        self.tab_bar.invalidate();
        self.refreshTitle();
    }
    return new.id;
}

/// Open a closed window again. Takes the tabs only if it succeeds.
pub fn restore(app: *App, tabs: []const Tab, active: usize, saved: Shell) !*Window {
    const self = try createHost(app, .normal);
    const hwnd = self.hwnd.?;
    errdefer _ = c.DestroyWindow(hwnd);
    try self.tabs.ensureTotalCapacity(app.core_app.alloc, tabs.len);

    const on: c.BOOL = .TRUE;
    _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_CLOAK, &on, @sizeOf(c.BOOL));
    self.size_limit = saved.size_limit;
    self.applyChrome(app.chrome);
    for (tabs) |tab| {
        var new = tab;
        new.id = undopkg.nextId(app);
        self.adopt(&new.tree);
        self.tabs.appendAssumeCapacity(new);
    }
    self.active = @min(active, tabs.len -| 1);
    _ = c.SetWindowPlacement(hwnd, &saved.placement);
    self.layout();
    self.tab_bar.invalidate();
    self.refreshTitle();
    _ = c.UpdateWindow(hwnd);
    self.presentActive(reveal_timeout_ms);
    const off: c.BOOL = .FALSE;
    _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_CLOAK, &off, @sizeOf(c.BOOL));
    return self;
}

/// Open a window from the last time Ghostty ran.
pub fn restoreSaved(app: *App, saved: *const statepkg.SavedWindow) !*Window {
    const self = try createHost(app, .normal);
    const hwnd = self.hwnd.?;
    const on: c.BOOL = .TRUE;
    _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_CLOAK, &on, @sizeOf(c.BOOL));
    self.applyChrome(app.chrome);
    // Windows moves it to a monitor if it would be out of sight.
    const placement: c.WINDOWPLACEMENT = .{
        .showCmd = if (saved.maximized) c.SW_MAXIMIZE else c.SW_SHOWNORMAL,
        .rcNormalPosition = .{
            .left = saved.left,
            .top = saved.top,
            .right = saved.right,
            .bottom = saved.bottom,
        },
    };
    _ = c.SetWindowPlacement(hwnd, &placement);

    for (saved.tabs) |*tab| self.addSavedTab(tab) catch |err| {
        log.warn("error restoring tab err={}", .{err});
    };
    if (self.tabs.items.len == 0) _ = try self.addTab(null, .window);
    self.showSavedTabs(saved.active);
    if (saved.fullscreen) self.toggleFullscreen();
    _ = c.UpdateWindow(hwnd);
    self.presentActive(reveal_timeout_ms);
    const off: c.BOOL = .FALSE;
    _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_CLOAK, &off, @sizeOf(c.BOOL));
    return self;
}

/// Add a tab from the last time Ghostty ran, with new shells. Call
/// `showSavedTabs` afterwards.
pub fn addSavedTab(self: *Window, saved: *const statepkg.SavedTab) !void {
    if (!statepkg.valid(saved.nodes)) return error.InvalidState;
    const alloc = self.app.core_app.alloc;
    try self.tabs.ensureUnusedCapacity(alloc, 1);
    const rect = self.contentRect(self.tabs.items.len + 1);

    var arena: std.heap.ArenaAllocator = .init(alloc);
    errdefer arena.deinit();
    const nodes = try arena.allocator().alloc(SplitView.Tree.Node, saved.nodes.len);
    var done: usize = 0;
    errdefer for (nodes[0..done]) |node| switch (node) {
        .leaf => |surface| surface.unref(),
        .split => {},
    };
    var focused: ?*Surface = null;
    for (saved.nodes, nodes, 0..) |*from, *to, i| {
        if (from.split) |split| {
            to.* = .{ .split = .{
                .layout = if (split.vertical) .vertical else .horizontal,
                .ratio = @floatCast(split.ratio),
                .left = @fromBackingInt(@intCast(split.left)),
                .right = @fromBackingInt(@intCast(split.right)),
            } };
        } else {
            const surface = try Surface.create(self, rect, .tab, null, &from.surface.?);
            // The tree takes over our reference.
            to.* = .{ .leaf = surface };
            if (focused == null or i == saved.focused) focused = surface;
        }
        done = i + 1;
    }

    const title: ?[:0]const u8 = if (saved.title) |v| try alloc.dupeSentinel(u8, v, 0) else null;
    self.tabs.appendAssumeCapacity(.{
        .id = undopkg.nextId(self.app),
        .tree = .{
            .arena = arena,
            .nodes = nodes,
            .zoomed = if (saved.zoomed) |v| if (v < nodes.len) @fromBackingInt(@intCast(v)) else null else null,
        },
        .focused = focused.?,
        .title_override = title,
        .color = saved.color,
    });

    // The shells replace these titles if they set their own.
    for (saved.nodes, nodes) |from, node| {
        const surface = switch (node) {
            .leaf => |v| v,
            .split => continue,
        };
        self.setSavedTitles(surface, from.surface.?) catch |err| {
            log.warn("error restoring title err={}", .{err});
        };
    }
}

fn setSavedTitles(self: *Window, surface: *Surface, saved: statepkg.SavedSurface) !void {
    const alloc = self.app.core_app.alloc;
    if (saved.title) |v| {
        const title = try alloc.dupeSentinel(u8, v, 0);
        defer alloc.free(title);
        try surface.setTitle(title);
    }
    if (saved.title_override) |v| {
        const title = try alloc.dupeSentinel(u8, v, 0);
        defer alloc.free(title);
        try surface.setTitleOverride(title);
    }
}

pub fn showSavedTabs(self: *Window, active: usize) void {
    self.active = @min(active, self.tabs.items.len -| 1);
    self.layout();
    if (self.shouldFocus(null)) self.focusActive();
    self.tab_bar.invalidate();
    self.refreshTitle();
}

pub fn bringForward(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    if (c.IsIconic(hwnd).toBool()) _ = c.ShowWindow(hwnd, c.SW_RESTORE);
    _ = c.SetForegroundWindow(hwnd);
}

pub fn shell(self: *const Window) Shell {
    var placement: c.WINDOWPLACEMENT = .{};
    if (self.fullscreen_saved) |saved| {
        placement = saved.placement;
    } else if (self.hwnd) |hwnd| {
        _ = c.GetWindowPlacement(hwnd, &placement);
    }
    if (placement.showCmd != c.SW_MAXIMIZE) placement.showCmd = c.SW_SHOWNORMAL;
    return .{ .placement = placement, .size_limit = self.size_limit };
}

pub fn transferTab(self: *Window, index: usize, target: *Window, at: usize) bool {
    if (target.hwnd == null) return false;
    if (index >= self.tabs.items.len) return false;
    target.tabs.ensureUnusedCapacity(self.app.core_app.alloc, 1) catch return false;
    self.cancelDrag();
    target.cancelDrag();
    const tab = self.tabs.orderedRemove(index);

    target.adopt(&tab.tree);
    const prev = target.activeSurface();
    const pos = @min(at, target.tabs.items.len);
    target.tabs.insertAssumeCapacity(pos, tab);
    target.activate(pos, prev);

    const remaining = self.tabs.items.len;
    if (remaining == 0) {
        self.active = 0;
        self.split_view.clear();
        if (self.hwnd) |h| _ = c.DestroyWindow(h);
        return true;
    }
    if (index < self.active) {
        self.active -= 1;
    } else if (index == self.active) {
        self.activate(@min(index, remaining - 1), null);
    }
    self.layout();
    self.tab_bar.invalidate();
    self.refreshTitle();
    return true;
}

pub fn setTabTitle(self: *Window, surface: *Surface, title: [:0]const u8) !void {
    const index = self.tabIndex(surface) orelse return;
    const alloc = self.app.core_app.alloc;
    const copy: ?[:0]const u8 = if (title.len == 0) null else try alloc.dupeSentinel(u8, title, 0);
    const tab = &self.tabs.items[index];
    if (tab.title_override) |v| alloc.free(v);
    tab.title_override = copy;
    self.tab_bar.invalidate();
    if (index == self.active) self.refreshTitle();
}

pub fn surfaceTitleChanged(self: *Window, surface: *Surface) void {
    self.tab_bar.invalidate();
    if (self.activeSurface() == surface) self.refreshTitle();
}

/// Focus the split below the mouse, only if we are the active window.
pub fn focusFollowsMouse(self: *Window, surface: *Surface) void {
    if (c.GetForegroundWindow() != self.hwnd or self.palette.active or self.overview.active) return;
    const child = surface.hwnd orelse return;
    _ = c.SetFocus(child);
}

pub fn surfaceFocused(self: *Window, surface: *Surface) void {
    const index = self.tabIndex(surface) orelse return;
    const tab = &self.tabs.items[index];
    if (tab.focused == surface) return;
    tab.focused = surface;
    self.updateDimming();
    self.tab_bar.invalidate();
    if (index == self.active) self.refreshTitle();
}

pub fn needsConfirm(self: *Window) bool {
    for (0..self.tabs.items.len) |i| if (self.tabNeedsConfirm(i)) return true;
    return false;
}

pub fn tabNeedsConfirm(self: *Window, index: usize) bool {
    var it = self.tabs.items[index].tree.iterator();
    while (it.next()) |entry| {
        if (entry.view.core().needsConfirmQuit()) return true;
    }
    return false;
}

pub fn closeTabAt(self: *Window, index: usize) void {
    if (index >= self.tabs.items.len) return;
    const id = self.tabs.items[index].id;
    if (self.tabNeedsConfirm(index) and !dialogs.confirmClose(self.hwnd, .tab)) return;
    self.closeTabIds(&.{id});
}

pub fn closeTabs(self: *Window, surface: *Surface, mode: apprt.action.CloseTabMode) void {
    if (self.quick) return;
    const pos = self.tabIndex(surface) orelse return;
    if (mode == .this) return self.closeTabAt(pos);

    const alloc = self.app.core_app.alloc;
    var targets: std.ArrayList(u64) = .empty;
    defer targets.deinit(alloc);
    var confirm = false;
    for (self.tabs.items, 0..) |tab, i| {
        const close = switch (mode) {
            .this => unreachable,
            .other => i != pos,
            .right => i > pos,
        };
        if (!close) continue;
        targets.append(alloc, tab.id) catch return;
        if (!confirm) confirm = self.tabNeedsConfirm(i);
    }
    if (targets.items.len == 0) return;
    if (confirm and !dialogs.confirmClose(self.hwnd, .tab)) return;
    self.closeTabIds(targets.items);
}

/// Close tabs without asking, as one operation for undo. Closes the window
/// when no tabs are left.
pub fn closeTabIds(self: *Window, ids: []const u64) void {
    var count: usize = 0;
    for (ids) |id| {
        if (self.tabById(id) != null) count += 1;
    }
    if (count == 0) return;
    if (count >= self.tabs.items.len) return self.closeNow();

    const app = self.app;
    const alloc = app.core_app.alloc;
    const undoable = undopkg.enabled(app);
    var closed: std.ArrayList(undopkg.Saved) = .empty;
    for (ids) |id| {
        const index = self.tabById(id) orelse continue;
        const tab = self.takeTab(index);
        undopkg.forgetTab(app, id);
        if (undoable) keep: {
            closed.append(alloc, .{ .tab = tab, .index = index }) catch break :keep;
            self.park(&tab.tree, null);
            continue;
        }
        freeTab(alloc, tab);
    }
    if (closed.items.len == 0) return;
    undopkg.register(app, .{ .restore_tabs = .{
        .window = self.id,
        .tabs = closed,
        .shell = self.shell(),
    } });
}

/// Remove a tab that isn't the only one. Its surfaces stay in this window.
fn takeTab(self: *Window, index: usize) Tab {
    self.cancelDrag();
    const tab = self.tabs.orderedRemove(index);
    if (index < self.active) {
        self.active -= 1;
    } else if (index == self.active) {
        self.activate(@min(index, self.tabs.items.len - 1), tab.focused);
    }
    self.layout();
    self.tab_bar.invalidate();
    self.refreshTitle();
    return tab;
}

/// Take a tab out. Without tabs the window closes.
pub fn removeTab(self: *Window, index: usize) Tab {
    if (self.tabs.items.len > 1) return self.takeTab(index);
    self.cancelDrag();
    self.split_view.clear();
    const tab = self.tabs.orderedRemove(index);
    self.active = 0;
    if (self.quick) quickpkg.hide(self.app, true);
    if (self.hwnd) |hwnd| _ = c.DestroyWindow(hwnd);
    return tab;
}

/// Close the window without asking.
pub fn closeNow(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    const app = self.app;
    for (self.tabs.items) |tab| undopkg.forgetTab(app, tab.id);
    if (self.quick) {
        self.destroyTabs();
        quickpkg.hide(app, true);
    } else if (self.tabs.items.len > 0 and undopkg.enabled(app)) {
        const saved = self.shell();
        const active = self.active;
        const tabs = self.tabs;
        self.cancelDrag();
        self.split_view.clear();
        self.tabs = .empty;
        self.active = 0;
        if (c.GetForegroundWindow() == hwnd) _ = c.SetFocus(hwnd);
        for (tabs.items) |*tab| self.park(&tab.tree, null);
        undopkg.register(app, .{ .restore_window = .{
            .tabs = tabs,
            .active = active,
            .shell = saved,
        } });
    }
    _ = c.DestroyWindow(hwnd);
}

pub fn closeSurface(self: *Window, surface: *Surface) void {
    // A terminal kept for an undo shows that its process exited, as on macOS.
    const index = self.tabIndex(surface) orelse return;
    const tab = &self.tabs.items[index];
    if (!tab.tree.isSplit()) return self.closeTabIds(&.{tab.id});

    const alloc = self.app.core_app.alloc;
    const handle = tab.tree.locate(surface) orelse return;
    const next = nextFocused(alloc, tab, handle, surface);
    const tree = tab.tree.remove(alloc, handle) catch |err| {
        log.warn("error removing split err={}", .{err});
        return;
    };
    const focus = index == self.active and self.shouldFocus(surface);
    self.cancelDrag();
    const id = tab.id;
    const old = tab.tree;
    const old_focused = tab.focused;
    tab.tree = tree;
    tab.focused = next;
    self.layout();
    if (focus) self.focusActive();
    self.retireTree(id, old, old_focused);
    self.tab_bar.invalidate();
    self.refreshTitle();
}

/// The terminal that gets the focus when one goes away.
fn nextFocused(alloc: std.mem.Allocator, tab: *Tab, handle: SplitView.Handle, surface: *Surface) *Surface {
    if (tab.focused != surface) return tab.focused;
    const h = (tab.tree.goto(alloc, handle, .previous) catch null) orelse
        (tab.tree.goto(alloc, handle, .next) catch null) orelse
        return tab.focused;
    return tab.tree.nodes[h.idx()].leaf;
}

/// Move a terminal next to another one, which can be in another window.
pub fn moveSplit(self: *Window, surface: *Surface, target: *Surface, direction: SplitView.Direction) !void {
    if (surface == target) return;
    const app = self.app;
    const alloc = app.core_app.alloc;
    const other = target.window;
    const from = self.tabIndex(surface) orelse return;
    const to = other.tabIndex(target) orelse return;
    const source = &self.tabs.items[from];
    const dest = &other.tabs.items[to];
    var single = try SplitView.Tree.init(alloc, surface);
    defer single.deinit();

    if (source == dest) {
        var rest = try source.tree.remove(alloc, source.tree.locate(surface) orelse return);
        defer rest.deinit();
        const handle = rest.locate(target) orelse return;
        const tree = try rest.split(alloc, handle, direction, 0.5, &single);
        const id = source.id;
        const old = self.swapTree(from, tree, surface);
        undopkg.register(app, .{ .tree = .{ .tab = id, .tree = old.tree, .focused = old.focused } });
        return;
    }

    const handle = dest.tree.locate(target) orelse return;
    var tree = try dest.tree.split(alloc, handle, direction, 0.5, &single);
    errdefer tree.deinit();
    const side = try self.sideWithout(source, surface);
    undopkg.move(app, side, .{ .tree = .{ .tab = dest.id, .tree = tree, .focused = surface } });
}

/// Move a split to a new window of the same size with its corner at a point.
pub fn detachSplit(self: *Window, surface: *Surface, pt: c.POINT) !void {
    const hwnd = self.hwnd orelse return;
    const alloc = self.app.core_app.alloc;
    const tab = &self.tabs.items[self.tabIndex(surface) orelse return];
    if (!tab.tree.isSplit()) return;

    const bar = if (self.app.config.@"window-show-tab-bar" == .always) self.tab_bar.height() else 0;
    const size = outerSize(hwnd, surface.size.width, surface.size.height + @as(u32, @intCast(bar)));
    var x = pt.x;
    var y = pt.y;
    var info: c.MONITORINFO = .{};
    if (c.MonitorFromPoint(pt, c.MONITOR_DEFAULTTONEAREST)) |monitor| {
        if (c.GetMonitorInfoW(monitor, &info).toBool()) {
            x = @max(info.rcWork.left, @min(x, info.rcWork.right - size.x));
            y = @max(info.rcWork.top, @min(y, info.rcWork.bottom - size.y));
        }
    }

    var single = try SplitView.Tree.init(alloc, surface);
    errdefer single.deinit();
    const side = try self.sideWithout(tab, surface);
    undopkg.move(self.app, side, .{ .create = .{
        .window = 0,
        .saved = .{ .tab = .{ .id = 0, .tree = single, .focused = surface }, .index = 0 },
        .shell = .{
            .placement = .{
                .showCmd = c.SW_SHOWNORMAL,
                .rcNormalPosition = .{ .left = x, .top = y, .right = x + size.x, .bottom = y + size.y },
            },
            .size_limit = .{ .min_width = 0, .min_height = 0, .max_width = 0, .max_height = 0 },
        },
    } });
}

/// What becomes of a tab when a terminal leaves it.
fn sideWithout(self: *Window, tab: *Tab, surface: *Surface) !undopkg.Side {
    if (!tab.tree.isSplit()) return .{ .remove = tab.id };
    const alloc = self.app.core_app.alloc;
    const handle = tab.tree.locate(surface) orelse return error.SurfaceNotFound;
    const next = nextFocused(alloc, tab, handle, surface);
    return .{ .tree = .{ .tab = tab.id, .tree = try tab.tree.remove(alloc, handle), .focused = next } };
}

fn replaceTree(self: *Window, tab: *Tab, tree: SplitView.Tree) void {
    self.cancelDrag();
    tab.tree.deinit();
    tab.tree = tree;
}

fn retarget(self: *Window, tab: *Tab, surface: *Surface) void {
    tab.focused = surface;
    const zoomed = tab.tree.zoomed orelse return;
    const handle = tab.tree.locate(surface) orelse return;
    if (zoomed == handle) return;
    if (self.app.config.@"split-preserve-zoom".navigation) {
        tab.tree.zoom(handle);
    } else {
        tab.tree.zoomed = null;
    }
}

fn focusSplit(self: *Window, index: usize, surface: *Surface) void {
    const tab = &self.tabs.items[index];
    const focus = index == self.active and self.shouldFocus(tab.focused);
    self.retarget(tab, surface);
    self.layout();
    if (focus) self.focusActive();
    self.tab_bar.invalidate();
    self.refreshTitle();
}

pub fn newSplit(self: *Window, surface: *Surface, direction: apprt.action.SplitDirection) !void {
    const hwnd = self.hwnd orelse return;
    const alloc = self.app.core_app.alloc;
    const dir: SplitView.Direction = switch (direction) {
        .right => .right,
        .down => .down,
        .left => .left,
        .up => .up,
    };
    const index = self.tabIndex(surface) orelse return;
    const current = if (index == self.active) self.split_view.rectOf(surface) else null;
    const rect = SplitView.newRect(
        current orelse self.contentRect(self.tabs.items.len),
        dir,
        SplitView.gap(c.GetDpiForWindow(hwnd)),
    );
    const focus = index == self.active and self.shouldFocus(surface);

    const new = try Surface.create(self, rect, .split, surface.core(), null);
    errdefer new.unref();
    var single = try SplitView.Tree.init(alloc, new);
    defer single.deinit();

    const i = self.tabIndex(surface) orelse return error.SurfaceNotFound;
    const tab = &self.tabs.items[i];
    const handle = tab.tree.locate(surface) orelse return error.SurfaceNotFound;
    const tree = try tab.tree.split(alloc, handle, dir, 0.5, &single);
    // The tree holds it now.
    new.unref();
    self.cancelDrag();
    const id = tab.id;
    const old = tab.tree;
    tab.tree = tree;
    tab.focused = new;
    self.layout();
    if (focus) self.focusActive();
    self.retireTree(id, old, surface);
    self.tab_bar.invalidate();
    self.refreshTitle();
    log.debug("new split direction={t} nodes={}", .{ direction, tree.nodes.len });
}

pub fn gotoSplit(self: *Window, surface: *Surface, to: apprt.action.GotoSplit) bool {
    const index = self.tabIndex(surface) orelse return false;
    const tab = &self.tabs.items[index];
    const from = tab.tree.locate(surface) orelse return false;
    const goto: SplitView.Tree.Goto = switch (to) {
        .previous => .previous_wrapped,
        .next => .next_wrapped,
        .up => .{ .spatial = .up },
        .down => .{ .spatial = .down },
        .left => .{ .spatial = .left },
        .right => .{ .spatial = .right },
    };
    const alloc = self.app.core_app.alloc;
    const target = (tab.tree.goto(alloc, from, goto) catch return false) orelse return false;
    if (target == from) return false;
    self.focusSplit(index, tab.tree.nodes[target.idx()].leaf);
    log.debug("goto split {t} from={} target={}", .{ to, from.idx(), target.idx() });
    return true;
}

pub fn resizeSplit(self: *Window, surface: *Surface, value: apprt.action.ResizeSplit) bool {
    if (value.amount == 0) return false;
    const index = self.tabIndex(surface) orelse return false;
    const tab = &self.tabs.items[index];
    if (!tab.tree.isSplit()) return false;
    const from = tab.tree.locate(surface) orelse return false;
    const content = self.contentRect(self.tabs.items.len);
    const width: f32 = @floatFromInt(content.right - content.left);
    const height: f32 = @floatFromInt(content.bottom - content.top);
    if (width <= 0 or height <= 0) return false;
    const amount = @as(f32, @floatFromInt(value.amount)) * surface.content_scale.x;
    const delta: f32 = switch (value.direction) {
        .right => amount / width,
        .left => -amount / width,
        .down => amount / height,
        .up => -amount / height,
    };
    const orientation: SplitView.Layout = switch (value.direction) {
        .left, .right => .horizontal,
        .up, .down => .vertical,
    };
    const tree = tab.tree.resize(
        self.app.core_app.alloc,
        from,
        orientation,
        @floatCast(std.math.clamp(delta, -1, 1)),
    ) catch return false;
    self.replaceTree(tab, tree);
    self.layout();
    return true;
}

pub fn equalizeSplits(self: *Window, surface: *Surface) bool {
    const index = self.tabIndex(surface) orelse return false;
    const tab = &self.tabs.items[index];
    if (!tab.tree.isSplit()) return false;
    const tree = tab.tree.equalize(self.app.core_app.alloc) catch return false;
    self.replaceTree(tab, tree);
    self.layout();
    return true;
}

pub fn toggleSplitZoom(self: *Window, surface: *Surface) bool {
    const index = self.tabIndex(surface) orelse return false;
    const tab = &self.tabs.items[index];
    if (!tab.tree.isSplit()) return false;
    if (tab.tree.zoomed != null) {
        tab.tree.zoomed = null;
    } else {
        tab.tree.zoom(tab.tree.locate(surface) orelse return false);
        tab.focused = surface;
    }
    self.layout();
    self.tab_bar.invalidate();
    self.refreshTitle();
    return true;
}

pub fn setTitleOverride(self: *Window, title: [:0]const u8) !void {
    const alloc = self.app.core_app.alloc;
    const copy: ?[:0]const u8 = if (title.len == 0) null else try alloc.dupeSentinel(u8, title, 0);
    if (self.title_override) |v| alloc.free(v);
    self.title_override = copy;
    self.refreshTitle();
}

/// Follow the background of the terminal at the top, as on macOS.
pub fn syncBackground(self: *Window) void {
    const background = if (self.active < self.tabs.items.len)
        topSurface(&self.tabs.items[self.active]).background
    else
        null;
    if (std.meta.eql(background, self.background)) return;
    self.background = background;
    self.setCaption(self.app.chrome);
    self.tab_bar.invalidate();
}

/// The focused terminal if it touches the top, else the one at the top left.
fn topSurface(tab: *const Tab) *Surface {
    const tree = &tab.tree;
    if (tree.nodes.len == 0) return tab.focused;
    if (touchesTop(tree, .root, tab.focused)) return tab.focused;
    var handle: SplitView.Tree.Node.Handle = .root;
    while (true) switch (tree.nodes[handle.idx()]) {
        .leaf => |surface| return surface,
        .split => |split| handle = split.left,
    };
}

fn touchesTop(tree: *const SplitView.Tree, handle: SplitView.Tree.Node.Handle, surface: *const Surface) bool {
    return switch (tree.nodes[handle.idx()]) {
        .leaf => |leaf| leaf == surface,
        .split => |split| touchesTop(tree, split.left, surface) or
            (split.layout == .horizontal and touchesTop(tree, split.right, surface)),
    };
}

fn refreshTitle(self: *Window) void {
    self.syncBackground();
    const hwnd = self.hwnd orelse return;
    const alloc = self.app.core_app.alloc;
    const base: []const u8 = self.title_override orelse
        if (self.active < self.tabs.items.len) self.tabTitle(self.active) else "Ghostty";
    const prefix: []const u8 = if (self.bell_ringing) "\u{1F514} " else "";
    // With tabs, the tab shows this.
    const zoomed = self.active < self.tabs.items.len and
        self.tabs.items[self.active].tree.zoomed != null and
        !self.tabBarVisible(self.tabs.items.len);
    const zoom: []const u8 = if (zoomed) "\u{1F50D} " else "";
    const full = std.mem.concat(alloc, u8, &.{ prefix, zoom, base }) catch return;
    defer alloc.free(full);
    const wide = std.unicode.utf8ToUtf16LeAllocZ(alloc, full) catch return;
    defer alloc.free(wide);
    _ = c.SetWindowTextW(hwnd, wide);
}

pub fn applyChrome(self: *Window, chrome: Chrome) void {
    self.setCaption(chrome);
    self.layout();
    self.tab_bar.invalidate();
}

fn setCaption(self: *Window, base: Chrome) void {
    const hwnd = self.hwnd orelse return;
    const chrome = if (self.background) |bg| base.withBackground(&self.app.config, bg) else base;
    const dark: c.BOOL = if (chrome.dark) .TRUE else .FALSE;
    _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, @sizeOf(c.BOOL));
    // Blur makes the default title bar black, so use the terminal's color.
    const caption = chrome.caption orelse if (self.blurred)
        Chrome.colorRef(self.background orelse self.app.config.background)
    else
        c.DWMWA_COLOR_DEFAULT;
    _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_CAPTION_COLOR, &caption, @sizeOf(c.COLORREF));
    const text = chrome.text orelse c.DWMWA_COLOR_DEFAULT;
    _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_TEXT_COLOR, &text, @sizeOf(c.COLORREF));
    log.debug("window chrome dark={} caption={?x} text={?x}", .{ chrome.dark, chrome.caption, chrome.text });
}

fn playBell(self: *Window) !void {
    const config = &self.app.config;
    const path: []const u8 = switch (config.@"bell-audio-path" orelse return) {
        inline else => |v| v,
    };
    const volume: u32 = @intFromFloat(std.math.clamp(config.@"bell-audio-volume", 0, 1) * 1000);

    // The previous sound is closed first, so a new bell starts it over.
    _ = c.mciSendStringW(L("close ghostty_bell"), null, 0, null);
    const alloc = self.app.core_app.alloc;
    const open = try alloc.print("open \"{s}\" type mpegvideo alias ghostty_bell", .{path});
    defer alloc.free(open);
    try sendMci(alloc, open);
    const set = try alloc.print("setaudio ghostty_bell volume to {d}", .{volume});
    defer alloc.free(set);
    try sendMci(alloc, set);
    try sendMci(alloc, "play ghostty_bell");
}

fn sendMci(alloc: std.mem.Allocator, command: []const u8) !void {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, command);
    defer alloc.free(wide);
    const code = c.mciSendStringW(wide.ptr, null, 0, null);
    if (code == 0) return;
    log.warn("mci command failed code={d} command={s}", .{ code, command });
    return error.MciFailed;
}

pub fn ringBell(self: *Window, surface: *Surface) void {
    if (self.parking) return;
    const hwnd = self.hwnd orelse return;
    const features = self.app.config.@"bell-features";
    if (features.system) _ = c.MessageBeep(c.MB_OK);
    if (features.audio) self.playBell() catch |err| log.warn("error playing bell audio err={}", .{err});
    if (features.border) surface.setBellBorder(true);
    if (c.GetForegroundWindow() == hwnd) return;
    if (features.attention) {
        const info: c.FLASHWINFO = .{
            .hwnd = hwnd,
            .dwFlags = c.FLASHW_TRAY,
            .uCount = 3,
        };
        _ = c.FlashWindowEx(&info);
        log.debug("bell flashed taskbar", .{});
    }
    if (features.title and !self.bell_ringing) {
        self.bell_ringing = true;
        self.refreshTitle();
    }
}

fn clearBell(self: *Window) void {
    if (!self.bell_ringing) return;
    self.bell_ringing = false;
    self.refreshTitle();
}

pub fn toggleMaximize(self: *Window) void {
    if (self.quick) return;
    const hwnd = self.hwnd orelse return;
    if (self.fullscreen_saved != null) return;
    _ = c.ShowWindow(hwnd, if (c.IsZoomed(hwnd).toBool()) c.SW_RESTORE else c.SW_MAXIMIZE);
}

/// Apply a changed background opacity.
pub fn updateBackdrop(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    const was_blurred = self.blurred;
    self.blurred = backdrop.apply(hwnd, &self.app.config, was_blurred);
    if (self.blurred != was_blurred) self.applyChrome(self.app.chrome);
    _ = c.InvalidateRect(hwnd, null, .FALSE);
    self.tab_bar.invalidate();
}

pub fn toggleDecorations(self: *Window) void {
    if (self.quick) return;
    const hwnd = self.hwnd orelse return;
    if (self.fullscreen_saved) |*saved| {
        const bits: usize = @bitCast(saved.style);
        saved.style = @bitCast(bits ^ @as(usize, ws_caption));
        return;
    }
    const bits: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWL_STYLE));
    _ = c.SetWindowLongPtrW(hwnd, c.GWL_STYLE, @bitCast(bits ^ @as(usize, ws_caption)));
    _ = c.SetWindowPos(
        hwnd,
        null,
        0,
        0,
        0,
        0,
        c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE | c.SWP_FRAMECHANGED,
    );
}

pub fn toggleFullscreen(self: *Window) void {
    if (self.quick) quickpkg.finishSlide(self.app);
    const hwnd = self.hwnd orelse return;
    if (self.fullscreen_saved) |saved| {
        self.fullscreen_saved = null;
        _ = c.SetWindowLongPtrW(hwnd, c.GWL_STYLE, saved.style);
        _ = c.SetWindowPlacement(hwnd, &saved.placement);
        _ = c.SetWindowPos(
            hwnd,
            null,
            0,
            0,
            0,
            0,
            c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOOWNERZORDER | c.SWP_FRAMECHANGED,
        );
        return;
    }

    var placement: c.WINDOWPLACEMENT = .{};
    if (!c.GetWindowPlacement(hwnd, &placement).toBool()) return;
    const monitor = c.MonitorFromWindow(hwnd, c.MONITOR_DEFAULTTONEAREST) orelse return;
    var info: c.MONITORINFO = .{};
    if (!c.GetMonitorInfoW(monitor, &info).toBool()) return;

    const current = c.GetWindowLongPtrW(hwnd, c.GWL_STYLE);
    self.fullscreen_saved = .{ .style = current, .placement = placement };
    const current_bits: usize = @bitCast(current);
    const new_bits = (current_bits & ~@as(usize, c.WS_OVERLAPPEDWINDOW)) | c.WS_POPUP;
    _ = c.SetWindowLongPtrW(hwnd, c.GWL_STYLE, @bitCast(new_bits));
    const r = info.rcMonitor;
    _ = c.SetWindowPos(
        hwnd,
        null,
        r.left,
        r.top,
        r.right - r.left,
        r.bottom - r.top,
        c.SWP_NOZORDER | c.SWP_NOOWNERZORDER | c.SWP_FRAMECHANGED,
    );
}

pub fn setSizeLimit(self: *Window, limit: apprt.action.SizeLimit) void {
    self.size_limit = limit;
}

pub fn setInitialSize(self: *Window, width: u32, height: u32) void {
    // Sized by quick-terminal-size instead.
    if (self.quick) return;
    const hwnd = self.hwnd orelse return;
    if (c.IsWindowVisible(hwnd).toBool()) return;
    self.initial_size = .{ .width = width, .height = height };
    const size = self.initialOuterSize(hwnd, width, height);
    _ = c.SetWindowPos(
        hwnd,
        null,
        0,
        0,
        size.x,
        size.y,
        c.SWP_NOMOVE | c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    );
}

fn initialOuterSize(self: *const Window, hwnd: c.HWND, width: u32, height: u32) c.POINT {
    const scale = @as(f32, @floatFromInt(c.GetDpiForWindow(hwnd))) / 96.0;
    const client_w: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(width)) * scale));
    const client_h: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(height)) * scale));
    return outerSize(hwnd, @intCast(@max(0, client_w)), @intCast(@max(0, client_h + self.tabBarHeight())));
}

/// The size of a window with the default grid, used when the configuration
/// doesn't set one.
fn gridOuterSize(self: *const Window, hwnd: c.HWND, surface: *Surface) c.POINT {
    const config = &self.app.config;
    const cell = surface.core_surface.size.cell;
    const px_per_pt_x = surface.content_scale.x * 96.0 / 72.0;
    const px_per_pt_y = surface.content_scale.y * 96.0 / 72.0;
    const pad_x = config.@"window-padding-x";
    const pad_y = config.@"window-padding-y";
    const pad_w: u32 = @intFromFloat(@floor(@as(f32, @floatFromInt(pad_x.top_left)) * px_per_pt_x) +
        @floor(@as(f32, @floatFromInt(pad_x.bottom_right)) * px_per_pt_x));
    const pad_h: u32 = @intFromFloat(@floor(@as(f32, @floatFromInt(pad_y.top_left)) * px_per_pt_y) +
        @floor(@as(f32, @floatFromInt(pad_y.bottom_right)) * px_per_pt_y));
    const bar_h: u32 = @intCast(self.tabBarHeight());
    return outerSize(hwnd, default_columns * cell.width + pad_w, default_rows * cell.height + pad_h + bar_h);
}

/// True if the window manager or fullscreen controls our size.
fn sizeLocked(self: *const Window, hwnd: c.HWND) bool {
    return self.quick or
        self.fullscreen_saved != null or
        c.IsZoomed(hwnd).toBool() or
        c.IsIconic(hwnd).toBool() or
        c.IsWindowArranged(hwnd).toBool();
}

/// Resize keeping the top-left corner, clamped to the monitor's work area.
fn applyOuterSize(hwnd: c.HWND, width: i32, height: i32) void {
    const monitor = c.MonitorFromWindow(hwnd, c.MONITOR_DEFAULTTONEAREST) orelse return;
    var info: c.MONITORINFO = .{};
    if (!c.GetMonitorInfoW(monitor, &info).toBool()) return;
    var rect: c.RECT = .{};
    if (!c.GetWindowRect(hwnd, &rect).toBool()) return;
    const work = info.rcWork;
    const w = @min(width, work.right - work.left);
    const h = @min(height, work.bottom - work.top);
    const x = @max(work.left, @min(rect.left, work.right - w));
    const y = @max(work.top, @min(rect.top, work.bottom - h));
    _ = c.SetWindowPos(hwnd, null, x, y, w, h, c.SWP_NOZORDER | c.SWP_NOACTIVATE);
}

pub fn resetSize(self: *Window) bool {
    const hwnd = self.hwnd orelse return false;
    if (self.fullscreen_saved != null) return false;
    const surface = self.activeSurface() orelse return false;
    if (c.IsZoomed(hwnd).toBool()) _ = c.ShowWindow(hwnd, c.SW_RESTORE);
    const size = if (self.initial_size) |v|
        self.initialOuterSize(hwnd, v.width, v.height)
    else
        self.gridOuterSize(hwnd, surface);
    applyOuterSize(hwnd, size.x, size.y);
    return true;
}

/// Handle CSI 8 t. A zero dimension keeps the current size. Only done when
/// the surface is the only terminal in the window.
pub fn resizeSurface(self: *Window, surface: *Surface, size: apprt.action.ResizeWindow) bool {
    const hwnd = self.hwnd orelse return false;
    if (self.sizeLocked(hwnd)) return false;
    if (self.tabs.items.len != 1 or self.tabs.items[0].tree.isSplit()) return false;
    var rect: c.RECT = .{};
    if (!c.GetWindowRect(hwnd, &rect).toBool()) return false;
    const dw = resizeDelta(size.width, surface.content_scale.x, surface.size.width);
    const dh = resizeDelta(size.height, surface.content_scale.y, surface.size.height);
    applyOuterSize(hwnd, rect.right - rect.left + dw, rect.bottom - rect.top + dh);
    return true;
}

fn resizeDelta(requested: u32, scale: f32, current: u32) i32 {
    if (requested == 0) return 0;
    const px = @round(@as(f32, @floatFromInt(requested)) * scale);
    return @intFromFloat(std.math.clamp(px - @as(f32, @floatFromInt(current)), -32768, 32767));
}

fn place(self: *Window, prev: ?*Window) void {
    const hwnd = self.hwnd orelse return;
    const surface = self.activeSurface() orelse return;
    const config = &self.app.config;
    const dpi = c.GetDpiForWindow(hwnd);

    var rect: c.RECT = .{};
    _ = c.GetWindowRect(hwnd, &rect);
    var w = rect.right - rect.left;
    var h = rect.bottom - rect.top;
    if (config.@"window-width" == 0 or config.@"window-height" == 0) {
        const size = self.gridOuterSize(hwnd, surface);
        w = size.x;
        h = size.y;
    }

    const anchor = if (prev) |p| p.hwnd orelse hwnd else hwnd;
    const monitor = c.MonitorFromWindow(anchor, c.MONITOR_DEFAULTTONEAREST) orelse return;
    var info: c.MONITORINFO = .{};
    if (!c.GetMonitorInfoW(monitor, &info).toBool()) return;
    var work = info.rcWork;
    w = @min(w, work.right - work.left);
    h = @min(h, work.bottom - work.top);

    var x = rect.left;
    var y = rect.top;
    if (prev) |p| {
        var prev_rect: c.RECT = .{};
        const prev_hwnd = p.hwnd orelse hwnd;
        if (prev_hwnd != hwnd and c.GetWindowRect(prev_hwnd, &prev_rect).toBool()) {
            const step: i32 = @intCast(@divTrunc(cascade_step * dpi, 96));
            x = prev_rect.left + step;
            y = prev_rect.top + step;
            if (x + w > work.right) x = work.left;
            if (y + h > work.bottom) y = work.top;
        }
    } else if (config.@"window-position-x" != null and config.@"window-position-y" != null) {
        // Relative to the primary monitor, whose origin is always zero.
        const primary = c.MonitorFromPoint(.{ .x = 0, .y = 0 }, c.MONITOR_DEFAULTTONEAREST) orelse return;
        if (!c.GetMonitorInfoW(primary, &info).toBool()) return;
        work = info.rcWork;
        x = work.left + config.@"window-position-x".?;
        y = work.top + config.@"window-position-y".?;
    }
    x = @max(work.left, @min(x, work.right - w));
    y = @max(work.top, @min(y, work.bottom - h));

    _ = c.SetWindowPos(hwnd, null, x, y, w, h, c.SWP_NOZORDER | c.SWP_NOACTIVATE);
}

/// The style of the window, which changes with the window decorations.
fn currentStyle(hwnd: c.HWND) c.DWORD {
    const bits: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWL_STYLE));
    return @truncate(bits);
}

fn outerSize(hwnd: c.HWND, width: u32, height: u32) c.POINT {
    var rect: c.RECT = .{
        .right = @intCast(@min(width, std.math.maxInt(i32))),
        .bottom = @intCast(@min(height, std.math.maxInt(i32))),
    };
    _ = c.AdjustWindowRectExForDpi(&rect, currentStyle(hwnd), .FALSE, ex_style, c.GetDpiForWindow(hwnd));
    return .{ .x = rect.right - rect.left, .y = rect.bottom - rect.top };
}

fn tabBarHeight(self: *const Window) i32 {
    return if (self.tabBarVisible(self.tabs.items.len)) self.tab_bar.height() else 0;
}

/// Place everything again after a terminal's inspector changed.
pub fn relayout(self: *Window) void {
    self.layout();
}

/// The part of the window that a terminal in the active tab shares with its
/// inspector.
pub fn leafRect(self: *const Window, surface: *const Surface) ?c.RECT {
    return self.split_view.rectOf(surface);
}

fn layout(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    var client: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &client);
    const content = self.contentRect(self.tabs.items.len);
    const w = client.right - client.left;
    if (self.tab_bar.hwnd) |bar| {
        if (!self.quick and content.top > client.top) {
            _ = c.MoveWindow(bar, 0, 0, w, content.top - client.top, .TRUE);
            if (!c.IsWindowVisible(bar).toBool()) _ = c.ShowWindow(bar, c.SW_SHOWNA);
        } else if (c.IsWindowVisible(bar).toBool()) {
            _ = c.ShowWindow(bar, c.SW_HIDE);
        }
    }
    self.layoutSplits(content);
    self.overview.sync();
    self.syncBackground();
}

fn layoutSplits(self: *Window, content: c.RECT) void {
    const hwnd = self.hwnd orelse return;
    const alloc = self.app.core_app.alloc;
    const minimized = c.IsIconic(hwnd).toBool();
    const gap = SplitView.gap(c.GetDpiForWindow(hwnd));

    var count: usize = 0;
    for (self.tabs.items) |*tab| count += tab.tree.nodes.len;
    var changed: std.ArrayList(*Surface) = .empty;
    defer changed.deinit(alloc);

    var pos: SplitView.Positioner = .begin(count);
    for (self.tabs.items, 0..) |*tab, i| {
        if (i != self.active) self.placeTab(tab, false, content, gap, minimized, &pos, &changed);
    }
    if (self.active < self.tabs.items.len) {
        self.placeTab(&self.tabs.items[self.active], true, content, gap, minimized, &pos, &changed);
    } else {
        self.split_view.clear();
    }
    pos.end();

    for (changed.items) |surface| {
        const shown = if (surface.hwnd) |h| isShown(h) else false;
        surface.setVisible(shown and !minimized);
    }
    self.updateDimming();
    _ = c.InvalidateRect(hwnd, &content, .FALSE);
}

/// Dim every split except the focused one of each tab.
pub fn updateDimming(self: *Window) void {
    for (self.tabs.items) |*tab| {
        const split = tab.tree.isSplit() and tab.tree.zoomed == null;
        var it = tab.tree.iterator();
        while (it.next()) |entry| entry.view.setDimmed(split and entry.view != tab.focused);
    }
}

fn placeTab(
    self: *Window,
    tab: *Tab,
    active: bool,
    content: c.RECT,
    gap: i32,
    minimized: bool,
    pos: *SplitView.Positioner,
    changed: *std.ArrayList(*Surface),
) void {
    const alloc = self.app.core_app.alloc;
    self.split_view.compute(alloc, &tab.tree, content, gap) catch |err| {
        log.warn("error computing split layout err={}", .{err});
        self.split_view.clear();
    };
    var it = tab.tree.iterator();
    while (it.next()) |entry| {
        const surface = entry.view;
        const child = surface.hwnd orelse continue;
        const leaf = self.split_view.rectOf(surface);
        const show = active and leaf != null and !self.overview.active;
        const rect = if (minimized) leaf else surface.inspector.place(leaf, show);
        var flags: c.UINT = c.SWP_NOZORDER | c.SWP_NOACTIVATE;
        if (rect == null or minimized) flags |= c.SWP_NOMOVE | c.SWP_NOSIZE;
        if (show != isShown(child)) {
            flags |= if (show) c.SWP_SHOWWINDOW else c.SWP_HIDEWINDOW;
            changed.append(alloc, surface) catch {};
        }
        pos.move(child, rect orelse content, flags);
    }
}

fn syncPresent(self: *Window) void {
    if (self.active >= self.tabs.items.len or self.overview.active) return;
    var it = self.tabs.items[self.active].tree.iterator();
    while (it.next()) |entry| {
        if (!entry.view.waitPresented(present_timeout_ms)) {
            log.debug("resize present timed out", .{});
            break;
        }
    }
    if (self.sizing) _ = c.DwmFlush();
}

const present_timeout_ms = 50;

fn isShown(hwnd: c.HWND) bool {
    const bits: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWL_STYLE));
    return bits & c.WS_VISIBLE != 0;
}

fn setTabVisible(self: *Window, visible: bool) void {
    if (self.active >= self.tabs.items.len) return;
    var it = self.tabs.items[self.active].tree.iterator();
    while (it.next()) |entry| {
        const child = entry.view.hwnd orelse continue;
        if (isShown(child)) entry.view.setVisible(visible);
    }
}

fn cancelDrag(self: *Window) void {
    if (self.drag == null) return;
    self.drag = null;
    if (self.hwnd) |hwnd| {
        if (c.GetCapture() == hwnd) _ = c.ReleaseCapture();
    }
}

fn dragTo(self: *Window, pt: c.POINT) void {
    const handle = self.drag orelse return;
    const hwnd = self.hwnd orelse return;
    if (self.active >= self.tabs.items.len) return self.cancelDrag();
    const divider = self.split_view.find(handle) orelse return self.cancelDrag();
    const tab = &self.tabs.items[self.active];
    const ratio = SplitView.ratioAt(divider, pt, SplitView.gap(c.GetDpiForWindow(hwnd)));
    if (tab.tree.nodes[handle.idx()].split.ratio == ratio) return;
    tab.tree.resizeInPlace(handle, ratio);
    self.layout();
}

fn dividerCursor(self: *Window) ?c.HCURSOR {
    const orientation: SplitView.Layout = if (self.drag) |handle| orientation: {
        const divider = self.split_view.find(handle) orelse return null;
        break :orientation divider.layout;
    } else orientation: {
        const hwnd = self.hwnd orelse return null;
        var pt: c.POINT = .{};
        if (!c.GetCursorPos(&pt).toBool()) return null;
        _ = c.ScreenToClient(hwnd, &pt);
        const divider = self.split_view.hit(pt) orelse return null;
        break :orientation divider.layout;
    };
    return c.LoadCursorW(null, switch (orientation) {
        .horizontal => c.IDC_SIZEWE,
        .vertical => c.IDC_SIZENS,
    });
}

fn paint(self: *Window, hdc: c.HDC, dirty: c.RECT) void {
    const hwnd = self.hwnd orelse return;
    const config = &self.app.config;
    const line = if (config.@"split-divider-color") |color|
        Chrome.colorRef(color)
    else
        TabBar.Palette.init(config).separator;
    const dpi = c.GetDpiForWindow(hwnd);
    const alpha = backdrop.opacity(config);
    if (alpha < 255) {
        if (backdrop.Buffer.begin(hdc, dirty)) |buffer| {
            defer buffer.end();
            self.split_view.paint(buffer.hdc, dirty, dpi, backdrop.premultiplied(config), line, .{ buffer, alpha });
            return;
        }
    }
    self.split_view.paint(hdc, dirty, dpi, Chrome.colorRef(config.background), line, null);
}

fn pointFromLparam(lparam: c.LPARAM) c.POINT {
    const x: i16 = @bitCast(c.loword(lparam));
    const y: i16 = @bitCast(c.hiword(lparam));
    return .{ .x = x, .y = y };
}

fn handleClose(self: *Window) void {
    if (self.quick) return quickpkg.hide(self.app, true);
    if (self.needsConfirm() and !dialogs.confirmClose(self.hwnd, .window)) return;
    // Closing the last window usually quits, and by then its tabs are gone.
    if (self.app.windows.items.len == 1) statepkg.save(self.app, .exit);
    self.closeNow();
}

/// Limit a manual resize to whole cells, for window-step-resize.
fn snapSize(self: *const Window, edge: c.WPARAM, rect: *c.RECT) void {
    const hwnd = self.hwnd orelse return;
    const surface = self.activeSurface() orelse return;
    const cell = surface.core_surface.size.cell;
    if (cell.width == 0 or cell.height == 0) return;
    var current: c.RECT = .{};
    if (!c.GetWindowRect(hwnd, &current).toBool()) return;

    const w = snapLength(current.right - current.left, rect.right - rect.left, @intCast(cell.width));
    const h = snapLength(current.bottom - current.top, rect.bottom - rect.top, @intCast(cell.height));
    switch (edge) {
        c.WMSZ_LEFT, c.WMSZ_TOPLEFT, c.WMSZ_BOTTOMLEFT => rect.left = rect.right - w,
        else => rect.right = rect.left + w,
    }
    switch (edge) {
        c.WMSZ_TOP, c.WMSZ_TOPLEFT, c.WMSZ_TOPRIGHT => rect.top = rect.bottom - h,
        else => rect.bottom = rect.top + h,
    }
}

fn snapLength(current: i32, wanted: i32, step: i32) i32 {
    return current + @divTrunc(wanted - current, step) * step;
}

test "window step resize" {
    const testing = std.testing;
    try testing.expectEqual(@as(i32, 800), snapLength(800, 809, 10));
    try testing.expectEqual(@as(i32, 810), snapLength(800, 815, 10));
    try testing.expectEqual(@as(i32, 800), snapLength(800, 791, 10));
    try testing.expectEqual(@as(i32, 780), snapLength(800, 775, 10));
}

pub fn confirmClose(hwnd: ?c.HWND) bool {
    return dialogs.confirmClose(hwnd, .surface);
}

pub fn wndProc(
    hwnd: c.HWND,
    msg: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    if (msg == c.WM_NCCREATE) {
        const cs: *const c.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        const self: *Window = @ptrCast(@alignCast(cs.lpCreateParams.?));
        self.hwnd = hwnd;
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
        return c.DefWindowProcW(hwnd, msg, wparam, lparam);
    }

    const ptr: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA));
    if (ptr == 0) return c.DefWindowProcW(hwnd, msg, wparam, lparam);
    const self: *Window = @ptrFromInt(ptr);

    switch (msg) {
        c.WM_SIZE => {
            const minimized = wparam == c.SIZE_MINIMIZED;
            self.setTabVisible(!minimized);
            if (!minimized) {
                self.layout();
                self.syncPresent();
            }
            return 0;
        },

        c.WM_ENTERSIZEMOVE => self.sizing = true,

        c.WM_SIZING => if (self.app.config.@"window-step-resize") {
            self.snapSize(wparam, @ptrFromInt(@as(usize, @bitCast(lparam))));
            return 1;
        },

        c.WM_EXITSIZEMOVE => {
            self.sizing = false;
            if (self.quick) quickpkg.resized(self.app, self);
        },

        c.WM_NCHITTEST => if (self.quick) {
            if (quickpkg.hitTest(self, lparam)) |result| return result;
        },

        WM_GHOSTTY_QUICK_BLUR => {
            quickpkg.focusLost(self.app);
            return 0;
        },

        c.WM_GETMINMAXINFO => {
            const info: *c.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (self.fullscreen_saved != null) return 0;
            const limit = self.size_limit;
            if (limit.min_width > 0 or limit.min_height > 0) {
                info.ptMinTrackSize = outerSize(hwnd, limit.min_width, limit.min_height);
            }
            if (limit.max_width > 0 and limit.max_height > 0) {
                info.ptMaxTrackSize = outerSize(hwnd, limit.max_width, limit.max_height);
            }
            return 0;
        },

        c.WM_DPICHANGED => {
            const dpi = c.loword(@bitCast(wparam));
            for (self.tabs.items) |*tab| {
                var it = tab.tree.iterator();
                while (it.next()) |entry| entry.view.dpiChanged(dpi);
            }
            if (self.quick) {
                quickpkg.dpiChanged(self.app, self);
            } else {
                const rect: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                _ = c.SetWindowPos(
                    hwnd,
                    null,
                    rect.left,
                    rect.top,
                    rect.right - rect.left,
                    rect.bottom - rect.top,
                    c.SWP_NOZORDER | c.SWP_NOACTIVATE,
                );
            }
            self.layout();
            self.tab_bar.invalidate();
            return 0;
        },

        c.WM_SETFOCUS => {
            if (self.focusTarget()) |child| _ = c.SetFocus(child);
            return 0;
        },

        c.WM_ACTIVATE => {
            const active = c.loword(@bitCast(wparam)) != c.WA_INACTIVE;
            const minimized = c.hiword(@bitCast(wparam)) != 0;
            if (active and !self.quick) self.app.windowActivated(self);
            // Posted, because the window that gets the focus isn't active yet.
            if (!active and self.quick) _ = c.PostMessageW(hwnd, WM_GHOSTTY_QUICK_BLUR, 0, 0);
            if (active and !minimized) {
                self.clearBell();
                if (self.focusTarget()) |child| {
                    _ = c.SetFocus(child);
                    return 0;
                }
            }
        },

        c.WM_SHOWWINDOW => {
            self.setTabVisible(wparam != 0);
        },

        WM_ENDSESSION => {
            if (wparam != 0) statepkg.save(self.app, .session_end);
            return 0;
        },

        c.WM_CLOSE => {
            self.handleClose();
            return 0;
        },

        c.WM_PAINT => {
            var ps: c.PAINTSTRUCT = .{};
            const hdc = c.BeginPaint(hwnd, &ps) orelse return 0;
            self.paint(hdc, ps.rcPaint);
            _ = c.EndPaint(hwnd, &ps);
            return 0;
        },

        c.WM_SETCURSOR => if (wparam == @intFromPtr(hwnd) and c.loword(lparam) == c.HTCLIENT) {
            if (self.dividerCursor()) |cursor| {
                _ = c.SetCursor(cursor);
                return 1;
            }
        },

        c.WM_LBUTTONDOWN => if (self.split_view.hit(pointFromLparam(lparam))) |divider| {
            self.drag = divider.handle;
            _ = c.SetCapture(hwnd);
            return 0;
        },

        c.WM_MOUSEMOVE => if (self.drag != null) {
            self.dragTo(pointFromLparam(lparam));
            return 0;
        },

        c.WM_LBUTTONUP => if (self.drag != null) {
            self.dragTo(pointFromLparam(lparam));
            self.cancelDrag();
            return 0;
        },

        c.WM_CAPTURECHANGED => if (lparam != @as(c.LPARAM, @bitCast(@intFromPtr(hwnd)))) {
            self.drag = null;
        },

        c.WM_SETTINGCHANGE => if (lparam != 0) {
            const name: [*:0]const u16 = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (std.mem.eql(u16, std.mem.span(name), L("ImmersiveColorSet"))) {
                self.app.systemColorSchemeChanged();
            }
        },

        c.WM_DESTROY => {
            self.destroyTabs();
            return 0;
        },

        c.WM_NCDESTROY => {
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            self.hwnd = null;
            const app = self.app;
            if (self.title_override) |v| app.core_app.alloc.free(v);
            self.palette.deinit(app.core_app.alloc);
            self.overview.deinit(app.core_app.alloc);
            self.tabs.deinit(app.core_app.alloc);
            self.split_view.deinit(app.core_app.alloc);
            app.removeWindow(self);
            app.core_app.alloc.destroy(self);
            log.debug("window destroyed", .{});
            return 0;
        },

        else => {},
    }

    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}
