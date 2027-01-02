const Surface = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const global = @import("../../global.zig");
const CoreSurface = @import("../../Surface.zig");
const input = @import("../../input.zig");
const renderer = @import("../../renderer.zig");
const terminal = @import("../../terminal/main.zig");
const configpkg = @import("../../config.zig");
const App = @import("App.zig");
const TabBar = @import("TabBar.zig");
const Window = @import("Window.zig");
const statepkg = @import("state.zig");
const taskbarpkg = @import("taskbar.zig");
const droppkg = @import("drop.zig");
const c = @import("c.zig");
const clipboard = @import("clipboard.zig");
const key = @import("key.zig");
const accessibilitypkg = @import("accessibility.zig");
const dialogs = @import("dialogs.zig");
const ime = @import("ime.zig");
const Overlay = @import("Overlay.zig");
const Progress = @import("Progress.zig");
const SplitHandle = @import("SplitHandle.zig");
const Search = @import("Search.zig");
const Scrollbar = @import("Scrollbar.zig");
const Inspector = @import("Inspector.zig");
const hotkeys = @import("hotkeys.zig");
const quickpkg = @import("quick.zig");

const log = std.log.scoped(.win32);

core_surface: CoreSurface,
app: *App,
window: *Window,
hwnd: ?c.HWND = null,
/// Held by the split trees of tabs and undo operations.
refs: usize = 1,
initialized: bool = false,
size: apprt.SurfaceSize = .{ .width = 800, .height = 600 },
content_scale: apprt.ContentScale = .{ .x = 1, .y = 1 },
cursor_pos: apprt.CursorPos = .{ .x = -1, .y = -1 },
title: ?[:0]const u8 = null,
title_override: ?[:0]const u8 = null,
/// Whether this was opened for a certain command. It isn't saved then.
custom_command: bool = false,
key_utf8: [32]u8 = undefined,
sys_char_passthrough: bool = false,
dead_key_pending: bool = false,
preedit_utf8: [8]u8 = undefined,
key_down_pending: bool = false,
char_decoder: key.CharDecoder = .{},
ime_state: ime.State = .{},
focused: bool = false,
mouse_shape: terminal.MouseShape = .text,
mouse_hidden: bool = false,
mouse_tracking: bool = false,
mouse_buttons: u16 = 0,
/// Set when a right press asked for the context menu, shown on release.
menu_pending: bool = false,
readonly: bool = false,
/// The background that a program has set with an escape sequence.
background: ?configpkg.Config.Color = null,

dimmed: bool = false,
dim_overlay: Overlay = .{},
resize_overlay: Overlay = .{},
link_overlay: Overlay = .{},
key_overlay: Overlay = .{},
/// The label for keys was moved to the top.
key_top: bool = false,
label_press: ?LabelPress = null,
/// Set while a click also activates the window.
activating: bool = false,
/// The left button was used to focus us, so its release is skipped too.
focus_click: bool = false,
/// Only exists once a screen reader asked for it.
accessibility: ?*accessibilitypkg.Provider = null,
readonly_overlay: Overlay = .{},
search: Search = .{},
scrollbar: Scrollbar = .{},
bell_overlay: Overlay = .{},
highlight_overlay: Overlay = .{},
health_overlay: Overlay = .{},
healthy: bool = true,
progress: Progress = .{},
exit_overlay: Overlay = .{},
split_handle: SplitHandle = .{},
/// Where a dragged terminal would go.
drop_overlay: Overlay = .{},
exit_info: ?apprt.surface.Message.ChildExited = null,
/// Height of the bar about the exit, which hides while the mouse is there.
exit_height: i32 = 0,
/// Text waiting for a file name from the user.
export_text: ?[]const u8 = null,
drop_target: droppkg.Target = .{},
/// Text that was dropped and waits to be pasted.
drop_text: ?[]const u8 = null,
inspector: Inspector = .{},
link_url: ?[]const u8 = null,
key_sequence: std.ArrayList(u8) = .empty,
key_tables: std.ArrayList([]const u8) = .empty,

/// State to decide if a size change shows the resize overlay.
/// When we were ready to be shown. No resize label appears just after this.
created_ms: u64 = 0,
focused_ms: u64 = 0,
overlay_size: apprt.SurfaceSize = .{ .width = 0, .height = 0 },

const WM_GHOSTTY_FOCUS = c.WM_APP + 0x50;
/// A click on a label, with the label in wparam.
const WM_GHOSTTY_LABEL = c.WM_APP + 0x52;

const Label = enum(u8) { readonly, keys };

const LabelPress = struct { label: Label, y: i32, moved: bool = false };
const resize_overlay_timer_id: c.UINT_PTR = 0x6701;

/// Size changes this soon after creation or focus come from layout and not
/// from the user, so they don't show the resize overlay.
const resize_overlay_quiet_ms = 500;

pub fn create(
    window: *Window,
    rect: c.RECT,
    context: apprt.surface.NewSurfaceContext,
    parent_surface: ?*CoreSurface,
    saved: ?*const statepkg.SavedSurface,
) !*Surface {
    const app = window.app;
    const alloc = app.core_app.alloc;
    const parent = window.hwnd orelse return error.WindowNotCreated;

    const self = try alloc.create(Surface);
    errdefer alloc.destroy(self);
    self.* = .{
        .core_surface = undefined,
        .app = app,
        .window = window,
        .created_ms = std.math.maxInt(u64),
    };

    const hwnd = c.CreateWindowExW(
        0,
        App.surface_class_name,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS,
        rect.left,
        rect.top,
        rect.right - rect.left,
        rect.bottom - rect.top,
        parent,
        null,
        app.instance,
        self,
    ) orelse return error.CreateWindowFailed;
    errdefer {
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
    }

    self.updateSize();
    self.updateContentScale();
    log.debug("surface hwnd created size={}x{} scale={d}", .{
        self.size.width,
        self.size.height,
        self.content_scale.x,
    });

    try app.core_app.addSurface(self);
    errdefer app.core_app.deleteSurface(self);
    log.debug("surface added to core app", .{});

    var config = try apprt.surface.newConfig(app.core_app, &app.config, context);
    defer config.deinit();
    if (parent_surface) |p| {
        if (apprt.surface.shouldInheritWorkingDirectory(context, &app.config)) {
            if (try p.pwd(config._arena.?.allocator())) |pwd| config.@"working-directory" = .{ .path = pwd };
        }
    }
    if (saved) |v| {
        config.@"working-directory" = app.config.@"working-directory";
        if (v.pwd) |pwd| if (directoryExists(pwd)) {
            config.@"working-directory" = .{ .path = try config._arena.?.allocator().dupe(u8, pwd) };
        };
    }
    try app.ipc.applyOverrides(&config);
    if (app.ipc.overrides) |v| self.custom_command = v.command != null;
    if (window.quick) {
        // Cloned, because the map is still shared with the app's config.
        const arena = config._arena.?.allocator();
        config.env = try config.env.clone(arena);
        try config.env.map.put(arena, "GHOSTTY_QUICK_TERMINAL", "1");
    }

    // As on macOS, a new quick terminal starts with the configured size.
    const font_points: ?f32 = points: {
        if (!app.config.@"window-inherit-font-size") break :points null;
        const p = parent_surface orelse if (window.quick) null else app.core_app.focusedSurface();
        break :points if (p) |v| v.font_size.points else null;
    };

    try self.core_surface.init(alloc, &config, app.core_app, app, self);
    self.initialized = true;
    if (font_points) |points| if (points != self.core_surface.font_size.points) {
        var font_size = self.core_surface.font_size;
        font_size.points = points;
        self.core_surface.setFontSize(font_size) catch |err| {
            log.warn("error inheriting font size err={}", .{err});
        };
    };
    self.drop_target.register(self, hwnd);
    log.debug("core surface initialized", .{});

    self.updateSize();
    self.split_handle.update(self);
    self.core_surface.sizeCallback(self.size) catch |err| {
        log.warn("error in size callback err={}", .{err});
    };
    self.created_ms = c.GetTickCount64();

    return self;
}

pub fn deinit(self: *Surface) void {
    if (!self.initialized) return;
    self.inspector.close();
    self.initialized = false;
    self.app.core_app.deleteSurface(self);
    self.core_surface.deinit();
    log.debug("core surface deinitialized", .{});
}

fn destroy(self: *Surface) void {
    const alloc = self.app.core_app.alloc;
    log.debug("surface destroy", .{});
    taskbarpkg.dismiss(self);

    self.deinit();

    self.search.deinit();
    self.scrollbar.deinit();
    self.dim_overlay.deinit(alloc);
    self.resize_overlay.deinit(alloc);
    self.link_overlay.deinit(alloc);
    self.key_overlay.deinit(alloc);
    self.readonly_overlay.deinit(alloc);
    self.bell_overlay.deinit(alloc);
    self.highlight_overlay.deinit(alloc);
    self.health_overlay.deinit(alloc);
    self.progress.deinit(alloc);
    self.exit_overlay.deinit(alloc);
    self.split_handle.deinit();
    self.drop_overlay.deinit(alloc);
    if (self.export_text) |v| alloc.free(v);
    if (self.drop_text) |v| alloc.free(v);
    if (self.link_url) |v| alloc.free(v);
    self.key_sequence.deinit(alloc);
    for (self.key_tables.items) |v| alloc.free(v);
    self.key_tables.deinit(alloc);

    if (self.hwnd) |hwnd| {
        self.hwnd = null;
        self.drop_target.revoke(hwnd);
        accessibilitypkg.deinit(self, hwnd);
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
    }

    if (self.title) |v| alloc.free(v);
    if (self.title_override) |v| alloc.free(v);
    alloc.destroy(self);
}

fn directoryExists(path: []const u8) bool {
    const io = global.io();
    const dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

pub fn core(self: *Surface) *CoreSurface {
    return &self.core_surface;
}

pub fn ref(self: *Surface) *Surface {
    self.refs += 1;
    return self;
}

pub fn unref(self: *Surface) void {
    self.refs -= 1;
    if (self.refs == 0) self.destroy();
}

pub fn rtApp(self: *const Surface) *App {
    return self.app;
}

pub fn close(self: *Surface, process_active: bool) void {
    // Closing the quick terminal only hides it while its shell is running.
    if (self.window.quick and !self.core_surface.child_exited and !self.window.isSplit(self)) {
        return quickpkg.hide(self.app, true);
    }
    if (process_active and !Window.confirmClose(self.window.hwnd)) return;
    self.window.closeSurface(self);
}

/// Whether this terminal gets what the user types.
pub fn hasFocus(self: *const Surface) bool {
    const hwnd = self.hwnd orelse return false;
    const focus = c.GetFocus() orelse return false;
    if (c.GetForegroundWindow() != self.window.hwnd) return false;
    return focus == hwnd;
}

pub fn present(self: *Surface) void {
    self.window.selectSurface(self);
    if (self.window.hwnd) |hwnd| _ = c.SetForegroundWindow(hwnd);
    if (self.hwnd) |hwnd| _ = c.SetFocus(hwnd);
}

pub fn setTitle(self: *Surface, title: [:0]const u8) !void {
    const alloc = self.app.core_app.alloc;
    const copy = try alloc.dupeSentinel(u8, title, 0);
    if (self.title) |v| alloc.free(v);
    self.title = copy;
    self.window.surfaceTitleChanged(self);
}

pub fn getTitle(self: *Surface) ?[:0]const u8 {
    return self.title;
}

pub fn getEffectiveTitle(self: *Surface) ?[:0]const u8 {
    return self.title_override orelse self.title;
}

pub fn setTitleOverride(self: *Surface, title: [:0]const u8) !void {
    const alloc = self.app.core_app.alloc;
    const copy: ?[:0]const u8 = if (title.len == 0) null else try alloc.dupeSentinel(u8, title, 0);
    if (self.title_override) |v| alloc.free(v);
    self.title_override = copy;
    self.window.surfaceTitleChanged(self);
}

pub fn getContentScale(self: *const Surface) !apprt.ContentScale {
    return self.content_scale;
}

pub fn getSize(self: *const Surface) !apprt.SurfaceSize {
    return self.size;
}

pub fn getCursorPos(self: *const Surface) !apprt.CursorPos {
    return self.cursor_pos;
}

fn updateSize(self: *Surface) void {
    const hwnd = self.hwnd orelse return;
    var rect: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &rect);
    self.size = .{
        .width = @intCast(@max(0, rect.right - rect.left)),
        .height = @intCast(@max(0, rect.bottom - rect.top)),
    };
}

fn updateContentScale(self: *Surface) void {
    const hwnd = self.hwnd orelse return;
    self.setDpi(c.GetDpiForWindow(hwnd));
}

fn setDpi(self: *Surface, dpi: c.UINT) void {
    if (dpi == 0) return;
    const scale: f32 = @as(f32, @floatFromInt(dpi)) / 96.0;
    self.content_scale = .{ .x = scale, .y = scale };
}

pub fn dpiChanged(self: *Surface, dpi: c.UINT) void {
    self.setDpi(dpi);
    if (!self.initialized) return;
    self.core_surface.contentScaleCallback(self.content_scale) catch |err| {
        log.warn("error in content scale callback err={}", .{err});
    };
}

pub fn setVisible(self: *Surface, visible: bool) void {
    if (!self.initialized) return;
    self.core_surface.occlusionCallback(visible) catch |err| {
        log.warn("error in occlusion callback err={}", .{err});
    };
    self.split_handle.update(self);
}

pub fn refresh(self: *Surface) void {
    if (!self.initialized) return;
    self.core_surface.refreshCallback() catch |err| {
        log.warn("error in refresh callback err={}", .{err});
    };
}

/// Ask for a picture of the terminal, also while it is hidden. Follow it with
/// `takePicture`.
pub fn requestPicture(self: *Surface) void {
    if (!self.initialized) return;
    const context = &self.core_surface.renderer.api.context;
    if (context.captured.swap(null, .acq_rel)) |old| old.destroy(self.core_surface.renderer.api.alloc);
    context.capture_wanted.store(true, .release);
    // Becoming visible always draws. This only tells the renderer, because
    // programs can ask to be told about real changes.
    self.setRendererVisible(false);
    self.setRendererVisible(true);
}

/// The caller owns the picture and must free it with the renderer's allocator.
pub fn takePicture(self: *Surface, timeout_ms: u32) ?*@import("../../renderer/opengl/wgl.zig").Capture {
    if (!self.initialized) return null;
    defer if (!self.core_surface.visible) self.setRendererVisible(false);
    return self.core_surface.renderer.api.context.waitCapture(timeout_ms);
}

pub fn freePicture(self: *Surface, picture: anytype) void {
    picture.destroy(self.core_surface.renderer.api.alloc);
}

fn setRendererVisible(self: *Surface, visible: bool) void {
    const thread = &self.core_surface.renderer_thread;
    _ = thread.mailbox.push(global.io(), .{ .visible = visible }, .{ .forever = {} });
    thread.wakeup.notify() catch |err| log.warn("error waking renderer err={}", .{err});
}

pub fn presentFresh(self: *Surface, timeout_ms: u32) bool {
    if (!self.initialized) return true;
    self.core_surface.renderer.api.context.presented_size.store(0, .release);
    self.refresh();
    return self.waitPresented(timeout_ms);
}

pub fn waitPresented(self: *Surface, timeout_ms: u32) bool {
    if (!self.initialized or !self.core_surface.visible) return true;
    const hwnd = self.hwnd orelse return true;
    if (!c.IsWindowVisible(hwnd).toBool()) return true;
    if (self.size.width == 0 or self.size.height == 0) return true;
    return self.core_surface.renderer.api.context.waitPresented(
        self.size.width,
        self.size.height,
        timeout_ms,
    );
}

/// Dim this surface because it is an unfocused split. Safe to call again
/// with the same value to pick up a new size or configuration.
pub fn setDimmed(self: *Surface, dimmed: bool) void {
    self.dimmed = dimmed;
    const hwnd = self.hwnd orelse return;
    const config = &self.app.config;
    const alpha: u8 = @intFromFloat(@round((1 - config.@"unfocused-split-opacity") * 255));
    if (!dimmed or alpha == 0) return self.dim_overlay.hide();
    self.dim_overlay.background = Window.Chrome.colorRef(
        config.@"unfocused-split-fill" orelse config.background,
    );
    self.dim_overlay.setAlpha(alpha);
    self.dim_overlay.cover(hwnd, self.app.instance);
}

/// Show or hide the border of `bell-features = border`.
pub fn setBellBorder(self: *Surface, on: bool) void {
    if (!on) {
        if (self.bell_overlay.visible()) self.bell_overlay.fadeTo(0, bell_fade_ms, false);
        return;
    }
    const hwnd = self.hwnd orelse return;
    self.bell_overlay.background = 0x00CCFF;
    if (!self.bell_overlay.visible()) self.bell_overlay.setAlpha(0);
    defer self.bell_overlay.fadeTo(128, bell_fade_ms, false);
    self.bell_overlay.frame(hwnd, self.app.instance, Overlay.scale(3, c.GetDpiForWindow(hwnd)));
}

const bell_fade_ms = 300;
const highlight_ms = 400;
const COLOR_HIGHLIGHT: c_int = 13;
extern "user32" fn GetSysColor(index: c_int) callconv(.winapi) c.COLORREF;

/// Briefly show a border so that this terminal is easy to find.
pub fn highlight(self: *Surface) void {
    const hwnd = self.hwnd orelse return;
    self.highlight_overlay.background = GetSysColor(COLOR_HIGHLIGHT);
    if (!self.highlight_overlay.visible()) self.highlight_overlay.setAlpha(0);
    self.highlight_overlay.frame(hwnd, self.app.instance, Overlay.scale(4, c.GetDpiForWindow(hwnd)));
    self.highlight_overlay.fadeTo(204, highlight_ms, true);
}

/// Cover the terminal with a message while it can't be drawn.
pub fn setHealthy(self: *Surface, healthy: bool) void {
    self.healthy = healthy;
    if (healthy) return self.health_overlay.hide();
    const hwnd = self.hwnd orelse return;
    const config = &self.app.config;
    self.health_overlay.background = Window.Chrome.colorRef(config.background);
    self.health_overlay.foreground = Window.Chrome.colorRef(config.foreground);
    self.health_overlay.notice(
        self.app.core_app.alloc,
        hwnd,
        self.app.instance,
        "The renderer has failed. This is usually due to exhausting available GPU memory. " ++
            "Please free up available resources.",
    );
}

/// Show that the program ended. Returns false if the terminal has to say it.
pub fn showChildExited(self: *Surface, info: apprt.surface.Message.ChildExited) bool {
    // Without a running time it failed to start.
    if (self.hwnd == null or info.runtime_ms == 0) return false;
    self.exit_info = info;
    self.updateExitBar();
    return true;
}

fn updateExitBar(self: *Surface) void {
    const info = self.exit_info orelse return;
    const hwnd = self.hwnd orelse return;
    const config = &self.app.config;
    const abnormal = info.runtime_ms <= config.@"abnormal-command-exit-runtime";

    var buf: [128]u8 = undefined;
    const text: []const u8 = if (!abnormal)
        "Process exited. Press any key to close the terminal."
    else if (info.runtime_ms > 1000)
        std.fmt.bufPrint(&buf, "Process exited after {d:.1} sec. Press any key to close the terminal.", .{
            @as(f64, @floatFromInt(info.runtime_ms)) / 1000,
        }) catch return
    else
        std.fmt.bufPrint(&buf, "Process exited after {d} ms. Press any key to close the terminal.", .{
            info.runtime_ms,
        }) catch return;

    self.exit_overlay.background = if (abnormal or info.exit_code != 0)
        TabBar.Palette.mixColor(config.background, .{ .r = 0xFF, .g = 0x3B, .b = 0x30 }, 0.5)
    else
        Window.Chrome.colorRef(config.background);
    self.exit_overlay.foreground = Window.Chrome.colorRef(config.foreground);
    self.exit_height = self.exit_overlay.bottomBar(self.app.core_app.alloc, hwnd, self.app.instance, text);
}

fn hoverExitBar(self: *Surface, y: ?i32) void {
    if (self.exit_info == null) return;
    const height: i32 = @intCast(self.size.height);
    const over = if (y) |v| v >= height - self.exit_height and v < height else false;
    if (over) return self.exit_overlay.hide();
    if (!self.exit_overlay.visible()) self.updateExitBar();
}

fn showLabel(self: *Surface, overlay: *Overlay, text: []const u8, anchor: Overlay.Anchor) void {
    self.showLabelColor(overlay, text, anchor, Window.Chrome.colorRef(self.app.config.foreground));
}

fn showLabelColor(self: *Surface, overlay: *Overlay, text: []const u8, anchor: Overlay.Anchor, color: c.COLORREF) void {
    const hwnd = self.hwnd orelse return;
    overlay.background = Window.Chrome.colorRef(self.app.config.background);
    overlay.foreground = color;
    overlay.label(self.app.core_app.alloc, hwnd, self.app.instance, text, anchor);
}

/// Move the overlays that depend on our size.
fn layoutOverlays(self: *Surface) void {
    if (self.dimmed) self.setDimmed(true);
    // A border that fades out keeps doing so.
    if (self.bell_overlay.visible() and self.bell_overlay.alpha > 0 and
        (self.bell_overlay.fade == null or self.bell_overlay.fade.?.to > 0)) self.setBellBorder(true);
    if (!self.healthy) self.setHealthy(false);
    self.progress.layout();
    self.updateExitBar();
    self.showLinkPreview();
    self.showKeyState();
    self.setReadonly(self.readonly);
    self.search.layout();
    self.scrollbar.layout();
    self.split_handle.update(self);
}

/// The window that gets the keyboard when our terminal window is activated.
pub fn focusTarget(self: *const Surface) ?c.HWND {
    if (self.inspector.focused) return self.inspector.hwnd;
    if (self.search.active and self.search.focused) return self.search.field;
    return self.hwnd;
}

fn showResizeOverlay(self: *Surface) void {
    const hwnd = self.hwnd orelse return;
    const config = &self.app.config;

    // Hiding and showing a tab or restoring a window isn't a resize.
    const prev = self.overlay_size;
    if (prev.width == self.size.width and prev.height == self.size.height) return;
    self.overlay_size = self.size;

    const now = c.GetTickCount64();
    switch (config.@"resize-overlay") {
        .never => return,
        .always => {},
        .@"after-first" => {
            if (now -| self.created_ms < resize_overlay_quiet_ms) return;
            if (now -| self.focused_ms < resize_overlay_quiet_ms) return;
        },
    }

    const grid = self.core_surface.size.grid();
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d} ⨯ {d}", .{ grid.columns, grid.rows }) catch return;
    self.showLabel(&self.resize_overlay, text, switch (config.@"resize-overlay-position") {
        .center => .{ .x = .center, .y = .center },
        .@"top-left" => .{ .x = .left, .y = .top },
        .@"top-center" => .{ .x = .center, .y = .top },
        .@"top-right" => .{ .x = .right, .y = .top },
        .@"bottom-left" => .{ .x = .left, .y = .bottom },
        .@"bottom-center" => .{ .x = .center, .y = .bottom },
        .@"bottom-right" => .{ .x = .right, .y = .bottom },
    });
    const duration = config.@"resize-overlay-duration".asMilliseconds();
    if (c.SetTimer(hwnd, resize_overlay_timer_id, duration, null) == 0) self.resize_overlay.hide();
}

/// Show the target of the hovered link. Empty hides it.
pub fn setLinkPreview(self: *Surface, url: []const u8) void {
    const alloc = self.app.core_app.alloc;
    const copy: ?[]const u8 = if (url.len == 0) null else alloc.dupe(u8, url) catch null;
    if (self.link_url) |v| alloc.free(v);
    self.link_url = copy;
    self.showLinkPreview();
}

fn showLinkPreview(self: *Surface) void {
    const url = self.link_url orelse return self.link_overlay.hide();
    self.showLabel(&self.link_overlay, url, .{ .x = .left, .y = .bottom });

    // Get out of the way if the mouse is where the label goes.
    const hwnd = self.link_overlay.hwnd orelse return;
    var rect: c.RECT = .{};
    var pt: c.POINT = .{ .x = 0, .y = 0 };
    if (!c.GetWindowRect(hwnd, &rect).toBool() or !c.GetCursorPos(&pt).toBool()) return;
    if (pt.x >= rect.left and pt.x < rect.right and pt.y >= rect.top and pt.y < rect.bottom) {
        self.showLabel(&self.link_overlay, url, .{ .x = .right, .y = .bottom });
    }
}

pub fn setReadonly(self: *Surface, readonly: bool) void {
    self.readonly = readonly;
    if (!readonly) return self.readonly_overlay.hide();
    self.showLabelColor(&self.readonly_overlay, "Read-only", .{ .x = .right, .y = .top }, 0x6697CC);
}

pub fn colorChanged(self: *Surface, value: apprt.action.ColorChange) void {
    if (value.kind != .background) return;
    const color: configpkg.Config.Color = .{ .r = value.r, .g = value.g, .b = value.b };
    self.background = if (std.meta.eql(color, self.app.config.background)) null else color;
    self.window.syncBackground();
}

/// The label under a point that can be clicked.
fn labelAt(self: *const Surface, x: i32, y: i32) ?Label {
    if (self.onOverlay(&self.readonly_overlay, x, y)) return .readonly;
    if (self.onOverlay(&self.key_overlay, x, y)) return .keys;
    return null;
}

fn onOverlay(self: *const Surface, overlay: *const Overlay, x: i32, y: i32) bool {
    if (!overlay.visible()) return false;
    const hwnd = overlay.hwnd orelse return false;
    var rect: c.RECT = .{};
    if (!c.GetClientRect(hwnd, &rect).toBool()) return false;
    var pt: c.POINT = .{ .x = x, .y = y };
    if (!c.ClientToScreen(self.hwnd orelse return false, &pt).toBool()) return false;
    if (!c.ScreenToClient(hwnd, &pt).toBool()) return false;
    return pt.x >= 0 and pt.x < rect.right and pt.y >= 0 and pt.y < rect.bottom;
}

fn pressLabel(self: *Surface, hwnd: c.HWND, lparam: c.LPARAM) bool {
    if (self.mouse_buttons != 0) return false;
    const y: i32 = @as(i16, @bitCast(c.hiword(lparam)));
    const label = self.labelAt(@as(i16, @bitCast(c.loword(lparam))), y) orelse return false;
    self.label_press = .{ .label = label, .y = y };
    _ = c.SetCapture(hwnd);
    return true;
}

/// Dragging the label for keys far enough moves it to the other edge.
fn dragLabel(self: *Surface, hwnd: c.HWND, lparam: c.LPARAM) bool {
    const press = if (self.label_press) |*v| v else return false;
    if (press.label != .keys) return true;
    const y: i32 = @as(i16, @bitCast(c.hiword(lparam)));
    const needed = Overlay.scale(50, c.GetDpiForWindow(hwnd));
    const delta = if (self.key_top) y - press.y else press.y - y;
    if (delta <= needed) return true;
    press.moved = true;
    press.y = y;
    self.key_top = !self.key_top;
    self.showKeyState();
    return true;
}

fn releaseLabel(self: *Surface, hwnd: c.HWND, lparam: c.LPARAM) bool {
    const press = self.label_press orelse return false;
    self.label_press = null;
    if (c.GetCapture() == hwnd) _ = c.ReleaseCapture();
    if (press.moved) return true;
    const label = self.labelAt(@as(i16, @bitCast(c.loword(lparam))), @as(i16, @bitCast(c.hiword(lparam))));
    if (label == press.label) _ = c.PostMessageW(hwnd, WM_GHOSTTY_LABEL, @backingInt(press.label), 0);
    return true;
}

/// Explain key tables and key sequences.
fn explainKeys(self: *Surface) void {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    if (self.key_tables.items.len > 0) return dialogs.info(
        self.window.hwnd,
        L("Ghostty"),
        L("Key Table"),
        L("A key table is a named set of keybindings, activated by some other key. " ++
            "Keys are interpreted using this table until it is deactivated."),
    );
    if (self.key_sequence.items.len > 0) return dialogs.info(
        self.window.hwnd,
        L("Ghostty"),
        L("Key Sequence"),
        L("A key sequence is a series of key presses that trigger an action. " ++
            "A pending key sequence is currently active."),
    );
}

/// Explain the read-only mode and offer to end it.
fn askReadonly(self: *Surface) void {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const app = self.app;
    const owner = self.window;
    if (!dialogs.confirm(owner.hwnd, .{
        .main = L("Read-Only Mode"),
        .content = L("This terminal is in read-only mode. You can still view, select, and scroll through " ++
            "the content, but no input events will be sent to the running application."),
        .yes = L("Disable"),
        .icon = .information,
    })) return;
    if (!dialogs.liveSurface(app, self, owner) or !self.readonly) return;
    _ = self.core_surface.performBindingAction(.toggle_readonly) catch |err|
        log.warn("error ending read-only mode err={}", .{err});
}

pub fn keySequence(self: *Surface, value: apprt.action.KeySequence) !void {
    const alloc = self.app.core_app.alloc;
    switch (value) {
        .trigger => |trigger| {
            var buf: [64]u8 = undefined;
            const label = triggerLabel(&buf, trigger);
            if (self.key_sequence.items.len > 0) try self.key_sequence.append(alloc, ' ');
            try self.key_sequence.appendSlice(alloc, label);
        },
        .end => self.key_sequence.clearRetainingCapacity(),
    }
    self.showKeyState();
}

pub fn keyTable(self: *Surface, value: apprt.action.KeyTable) !void {
    const alloc = self.app.core_app.alloc;
    switch (value) {
        .activate => |name| {
            const copy = try alloc.dupe(u8, name);
            errdefer alloc.free(copy);
            try self.key_tables.append(alloc, copy);
        },
        .deactivate => if (self.key_tables.pop()) |v| alloc.free(v),
        .deactivate_all => {
            for (self.key_tables.items) |v| alloc.free(v);
            self.key_tables.clearRetainingCapacity();
        },
    }
    self.showKeyState();
}

/// Show the active key tables and the keys pressed so far in a sequence.
fn showKeyState(self: *Surface) void {
    if (self.key_tables.items.len == 0 and self.key_sequence.items.len == 0) {
        return self.key_overlay.hide();
    }
    const alloc = self.app.core_app.alloc;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    self.formatKeyState(alloc, &text) catch return;
    self.showLabel(&self.key_overlay, text.items, .{
        .x = .center,
        .y = if (self.key_top) .top else .bottom,
    });
}

fn formatKeyState(self: *const Surface, alloc: std.mem.Allocator, text: *std.ArrayList(u8)) !void {
    for (self.key_tables.items, 0..) |name, i| {
        if (i > 0) try text.appendSlice(alloc, " › ");
        try text.appendSlice(alloc, name);
    }
    if (self.key_sequence.items.len == 0) return;
    if (text.items.len > 0) try text.appendSlice(alloc, "  |  ");
    try text.appendSlice(alloc, self.key_sequence.items);
    try text.appendSlice(alloc, " …");
}

/// A readable name for a key, such as "Ctrl+Shift+P".
pub fn triggerLabel(buf: []u8, trigger: input.Binding.Trigger) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writeTriggerLabel(&writer, trigger) catch {};
    return writer.buffered();
}

fn writeTriggerLabel(writer: *std.Io.Writer, trigger: input.Binding.Trigger) std.Io.Writer.Error!void {
    if (trigger.mods.super) try writer.writeAll("Win+");
    if (trigger.mods.ctrl) try writer.writeAll("Ctrl+");
    if (trigger.mods.alt) try writer.writeAll("Alt+");
    if (trigger.mods.shift) try writer.writeAll("Shift+");
    switch (trigger.key) {
        .physical => |k| {
            const name = @tagName(k);
            const short = if (std.mem.startsWith(u8, name, "key_")) name["key_".len..] else name;
            for (short, 0..) |ch, i| try writer.writeByte(switch (ch) {
                '_' => ' ',
                else => if (i == 0) std.ascii.toUpper(ch) else ch,
            });
        },
        .unicode => |cp| if (cp < 128)
            try writer.writeByte(std.ascii.toUpper(@intCast(cp)))
        else
            try writer.print("{u}", .{cp}),
        .catch_all => try writer.writeAll("Any"),
    }
}

const MenuItem = enum(u16) {
    copy = 1,
    paste,
    split_right,
    split_left,
    split_down,
    split_up,
    close,
    reset,
    inspector,
    readonly,
    tab_title,
    terminal_title,

    fn action(self: MenuItem) input.Binding.Action {
        return switch (self) {
            .copy => .{ .copy_to_clipboard = .mixed },
            .paste => .paste_from_clipboard,
            .split_right => .{ .new_split = .right },
            .split_left => .{ .new_split = .left },
            .split_down => .{ .new_split = .down },
            .split_up => .{ .new_split = .up },
            .close => .close_surface,
            .reset => .reset,
            .inspector => .{ .inspector = .toggle },
            .readonly => .toggle_readonly,
            .tab_title => .prompt_tab_title,
            .terminal_title => .prompt_surface_title,
        };
    }
};

fn showContextMenu(self: *Surface) void {
    const hwnd = self.hwnd orelse return;
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const menu = c.CreatePopupMenu() orelse return;
    defer _ = c.DestroyMenu(menu);

    const Entry = struct { item: ?MenuItem, text: ?c.LPCWSTR = null };
    const entries = [_]Entry{
        .{ .item = .copy, .text = L("Copy") },
        .{ .item = .paste, .text = L("Paste") },
        .{ .item = null },
        .{ .item = .split_right, .text = L("Split Right") },
        .{ .item = .split_left, .text = L("Split Left") },
        .{ .item = .split_down, .text = L("Split Down") },
        .{ .item = .split_up, .text = L("Split Up") },
        .{ .item = null },
        .{ .item = .close, .text = L("Close Split") },
        .{ .item = null },
        .{ .item = .reset, .text = L("Reset Terminal") },
        .{ .item = .inspector, .text = L("Toggle Terminal Inspector") },
        .{ .item = .readonly, .text = L("Terminal Read-only") },
        .{ .item = null },
        .{ .item = .tab_title, .text = L("Change Tab Title...") },
        .{ .item = .terminal_title, .text = L("Change Terminal Title...") },
    };
    for (entries) |entry| {
        const item = entry.item orelse {
            _ = c.AppendMenuW(menu, c.MF_SEPARATOR, 0, null);
            continue;
        };
        if (item == .copy and !self.core_surface.hasSelection()) continue;
        const checked: c.UINT = if (item == .readonly and self.readonly) c.MF_CHECKED else 0;
        _ = c.AppendMenuW(menu, c.MF_STRING | checked, @backingInt(item), entry.text);
    }

    // The menu runs a message loop, so we may be destroyed when it returns.
    const app = self.app;
    const window = self.window;
    var pt: c.POINT = .{ .x = 0, .y = 0 };
    _ = c.GetCursorPos(&pt);
    const id = c.TrackPopupMenu(menu, c.TPM_RIGHTBUTTON | c.TPM_RETURNCMD, pt.x, pt.y, 0, hwnd, null);
    if (id <= 0 or !dialogs.liveSurface(app, self, window)) return;

    const item = std.enums.fromInt(MenuItem, @as(u16, @intCast(id))) orelse return;
    _ = self.core_surface.performBindingAction(item.action()) catch |err| {
        log.warn("error performing menu action err={}", .{err});
    };
}

fn focusChanged(self: *Surface, focused: bool) void {
    self.focused = focused;
    if (focused) self.focused_ms = c.GetTickCount64();
    const hwnd = self.hwnd orelse return;
    _ = c.PostMessageW(hwnd, WM_GHOSTTY_FOCUS, 0, 0);
}

fn applyFocus(self: *Surface) void {
    if (!self.initialized) return;
    self.core_surface.focusCallback(self.focused) catch |err| {
        log.warn("error in focus callback err={}", .{err});
    };
    self.app.core_app.focusEvent(self.focused);
}

pub fn setMouseShape(self: *Surface, shape: terminal.MouseShape) void {
    self.mouse_shape = shape;
    if (self.mouse_tracking) _ = c.SetCursor(self.currentCursor());
}

pub fn setMouseVisibility(self: *Surface, visible: bool) void {
    self.mouse_hidden = !visible;
    if (self.mouse_tracking) _ = c.SetCursor(self.currentCursor());
    if (self.initialized) self.split_handle.update(self);
}

fn currentCursor(self: *const Surface) ?c.HCURSOR {
    if (self.mouse_hidden) return null;
    if (self.labelAt(@intFromFloat(self.cursor_pos.x), @intFromFloat(self.cursor_pos.y)) != null)
        return c.LoadCursorW(null, c.IDC_HAND);
    return c.LoadCursorW(null, switch (self.mouse_shape) {
        .default, .context_menu, .alias, .copy, .zoom_in, .zoom_out => c.IDC_ARROW,
        .help => c.IDC_HELP,
        .pointer => c.IDC_HAND,
        .progress => c.IDC_APPSTARTING,
        .wait => c.IDC_WAIT,
        .cell, .crosshair => c.IDC_CROSS,
        .text, .vertical_text => c.IDC_IBEAM,
        .move, .grab, .grabbing, .all_scroll => c.IDC_SIZEALL,
        .no_drop, .not_allowed => c.IDC_NO,
        .col_resize, .e_resize, .w_resize, .ew_resize => c.IDC_SIZEWE,
        .row_resize, .n_resize, .s_resize, .ns_resize => c.IDC_SIZENS,
        .ne_resize, .sw_resize, .nesw_resize => c.IDC_SIZENESW,
        .nw_resize, .se_resize, .nwse_resize => c.IDC_SIZENWSE,
    });
}

fn mouseMods(wparam: c.WPARAM) input.Mods {
    return .{
        .shift = wparam & c.MK_SHIFT != 0,
        .ctrl = wparam & c.MK_CONTROL != 0,
        .alt = c.GetKeyState(c.VK_MENU) < 0,
        .super = c.GetKeyState(c.VK_LWIN) < 0 or c.GetKeyState(c.VK_RWIN) < 0,
    };
}

fn trackMouseLeave(self: *Surface) void {
    if (self.mouse_tracking) return;
    var tme: c.TRACKMOUSEEVENT = .{ .dwFlags = c.TME_LEAVE, .hwndTrack = self.hwnd };
    if (c.TrackMouseEvent(&tme).toBool()) self.mouse_tracking = true;
}

fn mouseMove(self: *Surface, wparam: c.WPARAM, lparam: c.LPARAM) void {
    self.trackMouseLeave();
    const x: i16 = @bitCast(c.loword(lparam));
    const y: i16 = @bitCast(c.hiword(lparam));
    const pos: apprt.CursorPos = .{ .x = @floatFromInt(x), .y = @floatFromInt(y) };
    if (pos.x == self.cursor_pos.x and pos.y == self.cursor_pos.y) return;
    // The first position only means that we appeared below the mouse.
    const moved = self.cursor_pos.x >= 0;
    self.cursor_pos = pos;
    if (moved and !self.focused and self.mouse_buttons == 0 and
        self.app.config.@"focus-follows-mouse") self.window.focusFollowsMouse(self);
    if (!self.initialized) return;
    if (self.mouse_buttons == 0) self.scrollbar.hover(self, x);
    self.hoverExitBar(y);
    self.split_handle.update(self);
    self.core_surface.cursorPosCallback(pos, mouseMods(wparam)) catch |err| {
        log.warn("error in cursor pos callback err={}", .{err});
    };
}

fn mouseLeave(self: *Surface) void {
    self.mouse_tracking = false;
    if (self.mouse_buttons != 0) return;
    self.cursor_pos = .{ .x = -1, .y = -1 };
    if (!self.initialized) return;
    self.core_surface.cursorPosCallback(self.cursor_pos, null) catch |err| {
        log.warn("error in cursor pos callback err={}", .{err});
    };
}

/// A click that only moves the focus inside of the active window isn't for
/// the program, as on macOS.
fn focusClick(self: *Surface, hwnd: c.HWND) bool {
    const activating = self.activating;
    self.activating = false;
    self.focus_click = false;
    if (activating or self.mouse_buttons != 0 or c.GetFocus() == hwnd) return false;
    _ = c.SetFocus(hwnd);
    self.focus_click = true;
    return true;
}

fn mouseButton(
    self: *Surface,
    state: input.MouseButtonState,
    button: input.MouseButton,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) void {
    const hwnd = self.hwnd orelse return;
    if (state == .press and button == .left) _ = c.SetFocus(hwnd);
    self.mouseMove(wparam, lparam);

    const bit = @as(u16, 1) << @intCast(@backingInt(button));
    switch (state) {
        .press => {
            if (self.mouse_buttons == 0) _ = c.SetCapture(hwnd);
            self.mouse_buttons |= bit;
        },
        .release => {
            self.mouse_buttons &= ~bit;
            if (self.mouse_buttons == 0 and c.GetCapture() == hwnd) _ = c.ReleaseCapture();
        },
    }

    if (!self.initialized) return;
    const consumed = self.core_surface.mouseButtonCallback(state, button, mouseMods(wparam)) catch |err| err: {
        log.warn("error in mouse button callback err={}", .{err});
        break :err true;
    };
    if (button != .right) return;
    switch (state) {
        .press => self.menu_pending = !consumed and
            self.app.config.@"right-click-action" == .@"context-menu",
        .release => if (self.menu_pending) {
            self.menu_pending = false;
            self.showContextMenu();
        },
    }
}

fn captureLost(self: *Surface) void {
    const buttons = self.mouse_buttons;
    self.mouse_buttons = 0;
    // Our own release of the capture gets here with no buttons left.
    if (buttons != 0) self.menu_pending = false;
    self.mouse_tracking = false;
    self.trackMouseLeave();
    if (buttons == 0 or !self.initialized) return;

    var wparam: c.WPARAM = 0;
    if (c.GetKeyState(c.VK_SHIFT) < 0) wparam |= c.MK_SHIFT;
    if (c.GetKeyState(c.VK_CONTROL) < 0) wparam |= c.MK_CONTROL;
    const mods = mouseMods(wparam);
    for (std.enums.values(input.MouseButton)) |button| {
        const bit = @as(u16, 1) << @intCast(@backingInt(button));
        if (buttons & bit == 0) continue;
        _ = self.core_surface.mouseButtonCallback(.release, button, mods) catch |err| {
            log.warn("error in mouse button callback err={}", .{err});
        };
    }
}

fn wheelSetting(action: c.UINT, default: c.UINT) c.UINT {
    var value: c.UINT = default;
    if (!c.SystemParametersInfoW(action, 0, &value, 0).toBool()) return default;
    return value;
}

fn mouseWheel(self: *Surface, wparam: c.WPARAM, horizontal: bool) void {
    if (!self.initialized) return;
    const delta: i16 = @bitCast(c.hiword(@bitCast(wparam)));
    const notches = @as(f64, @floatFromInt(delta)) / c.WHEEL_DELTA;
    const precision = @rem(delta, 120) != 0;
    const off: f64 = if (!precision) notches else off: {
        const size = self.core_surface.size;
        if (horizontal) {
            const chars = wheelSetting(c.SPI_GETWHEELSCROLLCHARS, 3);
            break :off notches * @as(f64, @floatFromInt(chars)) *
                @as(f64, @floatFromInt(size.cell.width));
        }
        const lines = switch (wheelSetting(c.SPI_GETWHEELSCROLLLINES, 3)) {
            c.WHEEL_PAGESCROLL => size.grid().rows,
            else => |v| v,
        };
        break :off notches * @as(f64, @floatFromInt(lines)) *
            @as(f64, @floatFromInt(size.cell.height));
    };
    self.core_surface.scrollCallback(
        if (horizontal) off else 0,
        if (horizontal) 0 else off,
        .{ .precision = precision },
    ) catch |err| {
        log.warn("error in scroll callback err={}", .{err});
    };
}

pub fn supportsClipboard(
    self: *const Surface,
    clipboard_type: apprt.Clipboard,
) bool {
    _ = self;
    return switch (clipboard_type) {
        .standard => true,
        .selection, .primary => false,
    };
}

pub fn clipboardRequest(
    self: *Surface,
    clipboard_type: apprt.Clipboard,
    state: apprt.ClipboardRequest,
) !apprt.ClipboardReadResult {
    if (!self.supportsClipboard(clipboard_type)) return .unsupported;

    switch (state) {
        .osc_52_write => unreachable,
        .kitty_write => |kitty| {
            const text = textContent(kitty.contents);
            if (kitty.contents.len > 0 and text == null) return .unsupported;
            self.completeClipboard(state, .{}, text orelse "");
            return .started;
        },
        .list => {
            const available: []const []const u8 = if (clipboard.hasText()) &.{"text/plain"} else &.{};
            self.completeClipboard(state, .{ .available = available }, "");
            return .started;
        },
        .paste, .osc_52_read, .kitty_read => {},
    }

    const alloc = self.app.core_app.alloc;
    const text = clipboard.readText(alloc, self.hwnd) catch |err| switch (err) {
        error.ClipboardBusy => {
            log.warn("clipboard is held by another application", .{});
            return .unavailable;
        },
        else => |e| return e,
    } orelse return .unavailable;
    defer alloc.free(text);

    const contents = [_]terminal.clipboard.Content{.{ .mime = "text/plain", .data = text }};
    self.completeClipboard(state, .{
        .contents = &contents,
        .available = &.{"text/plain"},
    }, text);
    return .started;
}

pub fn setClipboard(
    self: *Surface,
    clipboard_type: apprt.Clipboard,
    contents: []const apprt.ClipboardContent,
    confirm: bool,
) !void {
    if (!self.supportsClipboard(clipboard_type)) return;
    const text = textContent(contents) orelse return;
    if (confirm and !self.confirmClipboard(.write, text)) return;
    try clipboard.writeText(self.app.core_app.alloc, self.hwnd, text);
}

fn textContent(contents: []const apprt.ClipboardContent) ?[:0]const u8 {
    for (contents) |content| {
        if (terminal.clipboard.isTextMime(content.mime)) return content.data;
    }
    return null;
}

/// Paste the paths of dropped files, through the same checks as a paste.
fn dropFiles(self: *Surface, drop: c.HDROP) !void {
    const alloc = self.app.core_app.alloc;
    const text = try droppkg.fileText(alloc, drop) orelse return;
    defer alloc.free(text);
    self.pasteDropped(text);
}

/// Dropped text is untrusted, so it gets the same protection as a paste.
fn pasteDropped(self: *Surface, text: []const u8) void {
    const contents = [_]terminal.clipboard.Content{.{ .mime = "text/plain", .data = text }};
    self.completeClipboard(.{ .paste = .standard }, .{
        .contents = &contents,
        .available = &.{"text/plain"},
    }, text);
}

fn completeClipboard(
    self: *Surface,
    req: apprt.ClipboardRequest,
    complete: CoreSurface.CompleteClipboard,
    preview: []const u8,
) void {
    self.core_surface.completeClipboardRequest(req, complete) catch |err| switch (err) {
        error.UnsafePaste, error.UnauthorizedPaste => {
            const prompt: ClipboardPrompt = switch (req) {
                .paste, .list => .paste,
                .osc_52_read, .kitty_read => .read,
                .osc_52_write, .kitty_write => .write,
            };
            if (!self.confirmClipboard(prompt, preview)) {
                self.core_surface.denyClipboardRequest(req);
                return;
            }
            var confirmed = complete;
            confirmed.confirmed = true;
            self.core_surface.completeClipboardRequest(req, confirmed) catch |err2| {
                log.warn("error completing clipboard request err={}", .{err2});
            };
        },
        else => log.warn("error completing clipboard request err={}", .{err}),
    };
}

const ClipboardPrompt = enum { paste, read, write };

fn confirmClipboard(self: *Surface, prompt: ClipboardPrompt, text: []const u8) bool {
    const alloc = self.app.core_app.alloc;
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const title: [:0]const u16, const body: []const u8 = switch (prompt) {
        .paste => .{
            L("Warning: Potentially Unsafe Paste"),
            "Pasting this text into the terminal may be dangerous as it looks like some commands may be executed.",
        },
        .read => .{
            L("Authorize Clipboard Access"),
            "An application is attempting to read from the clipboard. The current clipboard contents are shown below.",
        },
        .write => .{
            L("Authorize Clipboard Access"),
            "An application is attempting to write to the clipboard. The current clipboard contents are shown below.",
        },
    };

    var end = @min(text.len, 1024);
    while (end < text.len and end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    const ellipsis = if (end < text.len) "\n…" else "";
    const message = alloc.print("{s}\n\n{s}{s}", .{ body, text[0..end], ellipsis }) catch return false;
    defer alloc.free(message);
    const wide = clipboard.utf16FromUtf8(alloc, message) catch return false;
    defer alloc.free(wide);

    return dialogs.confirm(self.window.hwnd, .{
        .main = title,
        .content = wide,
        .yes = L("Allow"),
        .no = L("Deny"),
        .default_yes = false,
    });
}

pub fn defaultTermioEnv(self: *Surface) !std.process.Environ.Map {
    _ = self;
    return try global.environMap();
}

pub fn renderDeviceOptions(self: *const Surface) !renderer.Device.Options {
    // WGL contexts come from the window itself, so there is nothing to pass.
    _ = self;
    return .{};
}

pub fn skipTranslate(msg: *const c.MSG) bool {
    switch (msg.message) {
        c.WM_KEYDOWN, c.WM_KEYUP, c.WM_SYSKEYDOWN, c.WM_SYSKEYUP => {},
        else => return false,
    }
    const vk: c.UINT = @truncate(msg.wParam & 0xFFFF);
    if (vk == c.VK_PACKET or vk == c.VK_PROCESSKEY) return false;
    const hwnd = msg.hwnd orelse return false;
    const proc: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWLP_WNDPROC));
    return proc == @intFromPtr(&wndProc);
}

fn keyMessage(
    self: *Surface,
    hwnd: c.HWND,
    msg: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) c.LRESULT {
    const sys_down = msg == c.WM_SYSKEYDOWN;
    if (sys_down) self.sys_char_passthrough = false;
    if (sys_down or msg == c.WM_KEYDOWN) self.setBellBorder(false);
    if (!self.initialized) return c.DefWindowProcW(hwnd, msg, wparam, lparam);

    const vk: c.UINT = @truncate(wparam & 0xFFFF);
    const ime_composing = self.ime_state.onKey(hwnd, msg, vk);
    switch (vk) {
        c.VK_PACKET => {
            self.key_down_pending = false;
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.VK_PROCESSKEY => return c.DefWindowProcW(hwnd, msg, wparam, lparam),
        c.VK_SHIFT, c.VK_CONTROL, c.VK_MENU, c.VK_LWIN, c.VK_RWIN, c.VK_CAPITAL => {},
        else => self.key_down_pending = msg == c.WM_KEYDOWN or sys_down,
    }
    if (key.isSyntheticAltGrCtrl(vk, lparam)) return 0;

    var event = key.translate(
        msg,
        wparam,
        lparam,
        c.GetKeyboardLayout(0),
        &self.key_utf8,
    ) orelse return c.DefWindowProcW(hwnd, msg, wparam, lparam);

    var preedit: ?[]const u8 = null;
    if (ime_composing) {
        event.composing = true;
        event.utf8 = "";
    } else if (event.composing) {
        const len = @min(event.utf8.len, self.preedit_utf8.len);
        @memcpy(self.preedit_utf8[0..len], event.utf8[0..len]);
        preedit = self.preedit_utf8[0..len];
        event.utf8 = "";
    } else if (self.dead_key_pending and event.utf8.len > 0) {
        self.dead_key_pending = false;
        self.core_surface.preeditCallback(null) catch |err| {
            log.warn("error in preedit callback err={}", .{err});
        };
    }

    const effect = self.core_surface.keyCallback(event) catch |err| err: {
        log.warn("error in key callback err={}", .{err});
        break :err .ignored;
    };
    if (effect == .closed) return 0;

    if (preedit) |text| {
        self.dead_key_pending = true;
        self.core_surface.preeditCallback(text) catch |err| {
            log.warn("error in preedit callback err={}", .{err});
        };
    }

    if (vk == c.VK_LWIN or vk == c.VK_RWIN) return c.DefWindowProcW(hwnd, msg, wparam, lparam);

    switch (effect) {
        .closed, .consumed => return 0,
        .ignored => {
            if (!sys_down) return 0;
            self.sys_char_passthrough = true;
            const translate_msg: c.MSG = .{
                .hwnd = hwnd,
                .message = msg,
                .wParam = wparam,
                .lParam = lparam,
                .time = @bitCast(c.GetMessageTime()),
            };
            _ = c.TranslateMessage(&translate_msg);
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
    }
}

fn charMessage(self: *Surface, unit: u16) void {
    if (!self.initialized) return;
    const cp = self.char_decoder.push(unit) orelse return;
    var buf: [4]u8 = undefined;
    const event = key.charEvent(cp, &buf) orelse return;
    _ = self.core_surface.keyCallback(event) catch |err| {
        log.warn("error in key callback err={}", .{err});
    };
}

pub fn imePreedit(self: *Surface, text: ?[]const u8) void {
    if (!self.initialized) return;
    self.dead_key_pending = false;
    self.core_surface.preeditCallback(text) catch |err| {
        log.warn("error in preedit callback err={}", .{err});
    };
}

pub fn imeCommit(self: *Surface, text: []const u8) void {
    if (!self.initialized) return;
    _ = self.core_surface.keyCallback(.{
        .action = .press,
        .key = .unidentified,
        .utf8 = text,
    }) catch |err| {
        log.warn("error in key callback err={}", .{err});
    };
}

pub fn imeCaret(self: *Surface) ?ime.Caret {
    if (!self.initialized) return null;
    const pos = self.core_surface.imePoint();
    const sx: f64 = self.content_scale.x;
    const sy: f64 = self.content_scale.y;
    const cell_w: f64 = @floatFromInt(self.core_surface.size.cell.width);
    const height = pos.height * sy;
    return .{
        .x = @intFromFloat(@max(0, pos.x * sx - cell_w / 2)),
        .y = @intFromFloat(@max(0, pos.y * sy - height)),
        .width = @intFromFloat(@max(1, pos.width * sx)),
        .height = @intFromFloat(@max(1, height)),
    };
}

pub fn wndProc(
    hwnd: c.HWND,
    msg: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    if (msg == c.WM_NCCREATE) {
        const cs: *const c.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        const self: *Surface = @ptrCast(@alignCast(cs.lpCreateParams.?));
        self.hwnd = hwnd;
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
        return c.DefWindowProcW(hwnd, msg, wparam, lparam);
    }

    const ptr: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA));
    if (ptr == 0) return c.DefWindowProcW(hwnd, msg, wparam, lparam);
    const self: *Surface = @ptrFromInt(ptr);

    if (self.ime_state.handle(self, self.app.core_app.alloc, hwnd, msg, wparam, lparam)) |result| return result;

    switch (msg) {
        c.WM_SIZE => {
            self.size = .{ .width = c.loword(lparam), .height = c.hiword(lparam) };
            if (self.initialized and self.size.width > 0 and self.size.height > 0) {
                self.core_surface.sizeCallback(self.size) catch |err| {
                    log.warn("error in size callback err={}", .{err});
                };
                self.layoutOverlays();
                self.showResizeOverlay();
            }
            return 0;
        },

        c.WM_TIMER => if (wparam == resize_overlay_timer_id) {
            _ = c.KillTimer(hwnd, resize_overlay_timer_id);
            self.resize_overlay.hide();
            return 0;
        },

        c.WM_DPICHANGED_AFTERPARENT => {
            self.dpiChanged(c.GetDpiForWindow(hwnd));
            return 0;
        },

        c.WM_PAINT => {
            _ = c.ValidateRect(hwnd, null);
            return 0;
        },

        c.WM_ERASEBKGND => return 1,

        c.WM_SETFOCUS => {
            taskbarpkg.dismiss(self);
            self.search.focused = false;
            self.inspector.focused = false;
            self.setBellBorder(false);
            self.focusChanged(true);
            self.window.surfaceFocused(self);
            return 0;
        },

        c.WM_KILLFOCUS => {
            self.focusChanged(false);
            return 0;
        },

        WM_GHOSTTY_LABEL => {
            if (wparam == @backingInt(Label.readonly)) self.askReadonly() else self.explainKeys();
            return 0;
        },

        c.WM_GETOBJECT => if (accessibilitypkg.getObject(self, hwnd, wparam, lparam)) |result| return result,

        accessibilitypkg.WM_GHOSTTY_SELECTION => {
            accessibilitypkg.raiseSelectionChanged(self);
            return 0;
        },

        // Sent for a click before it activates the window.
        c.WM_MOUSEACTIVATE => self.activating = c.GetForegroundWindow() != self.window.hwnd,

        WM_GHOSTTY_FOCUS => {
            self.applyFocus();
            return 0;
        },
        dialogs.WM_GHOSTTY_EXPORT => {
            dialogs.exportText(self);
            return 0;
        },
        dialogs.WM_GHOSTTY_PROMPT_TITLE => {
            dialogs.promptTitle(self, std.enums.fromInt(apprt.action.PromptTitle, wparam) orelse return 0);
            return 0;
        },

        // A child window, such as the scrollbar, asks its parent first. Without
        // an answer it shows its own cursor.
        c.WM_SETCURSOR => if (wparam != @intFromPtr(hwnd)) {
            return 0;
        } else if (c.loword(lparam) == c.HTCLIENT) {
            _ = c.SetCursor(self.currentCursor());
            return 1;
        },

        c.WM_MOUSEMOVE => {
            if (self.dragLabel(hwnd, lparam)) return 0;
            self.mouseMove(wparam, lparam);
            return 0;
        },

        c.WM_MOUSELEAVE => {
            self.mouseLeave();
            self.hoverExitBar(null);
            self.split_handle.update(self);
            return 0;
        },

        c.WM_LBUTTONDOWN => {
            if (self.pressLabel(hwnd, lparam)) return 0;
            if (self.focusClick(hwnd)) return 0;
            self.mouseButton(.press, .left, wparam, lparam);
            return 0;
        },

        c.WM_LBUTTONUP => {
            if (self.releaseLabel(hwnd, lparam)) return 0;
            if (self.focus_click) {
                self.focus_click = false;
                return 0;
            }
            self.mouseButton(.release, .left, wparam, lparam);
            return 0;
        },

        c.WM_RBUTTONDOWN => {
            self.mouseButton(.press, .right, wparam, lparam);
            return 0;
        },

        c.WM_RBUTTONUP => {
            self.mouseButton(.release, .right, wparam, lparam);
            return 0;
        },

        c.WM_MBUTTONDOWN => {
            self.mouseButton(.press, .middle, wparam, lparam);
            return 0;
        },

        c.WM_MBUTTONUP => {
            self.mouseButton(.release, .middle, wparam, lparam);
            return 0;
        },

        c.WM_XBUTTONDOWN, c.WM_XBUTTONUP => {
            const button: input.MouseButton = switch (c.hiword(@bitCast(wparam))) {
                c.XBUTTON1 => .eight,
                c.XBUTTON2 => .nine,
                else => .unknown,
            };
            const state: input.MouseButtonState = if (msg == c.WM_XBUTTONDOWN) .press else .release;
            self.mouseButton(state, button, wparam, lparam);
            return 1;
        },

        c.WM_CAPTURECHANGED => {
            if (@as(usize, @bitCast(lparam)) != @intFromPtr(hwnd)) {
                self.label_press = null;
                self.captureLost();
            }
            return 0;
        },

        c.WM_MOUSEWHEEL => {
            self.mouseWheel(wparam, false);
            return 0;
        },

        c.WM_MOUSEHWHEEL => {
            self.mouseWheel(wparam, true);
            return 0;
        },

        c.WM_KEYDOWN,
        c.WM_KEYUP,
        c.WM_SYSKEYDOWN,
        c.WM_SYSKEYUP,
        => return self.keyMessage(hwnd, msg, wparam, lparam),

        c.WM_CHAR => {
            if (!self.key_down_pending and !self.ime_state.dedup.skip(@truncate(wparam), c.GetMessageTime())) self.charMessage(@truncate(wparam));
            return 0;
        },

        droppkg.WM_GHOSTTY_DROP => {
            const text = self.drop_text orelse return 0;
            self.drop_text = null;
            defer self.app.core_app.alloc.free(text);
            if (self.initialized) self.pasteDropped(text);
            return 0;
        },

        c.WM_DROPFILES => {
            const drop: c.HDROP = @ptrFromInt(wparam);
            defer c.DragFinish(drop);
            self.dropFiles(drop) catch |err| log.warn("error dropping files err={}", .{err});
            return 0;
        },

        c.WM_INPUTLANGCHANGE => {
            log.debug("keyboard layout changed hkl=0x{x}", .{@as(usize, @bitCast(lparam))});
            hotkeys.sync(self.app);
        },

        c.WM_SYSCHAR => {
            if (self.sys_char_passthrough) return c.DefWindowProcW(hwnd, msg, wparam, lparam);
            return 0;
        },

        else => {},
    }

    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}
