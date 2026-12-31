//! The quick terminal: one borderless window above all others that a keybind
//! shows and hides. Hiding it keeps its shell running.
const std = @import("std");
const App = @import("App.zig");
const Window = @import("Window.zig");
const statepkg = @import("state.zig");
const c = @import("c.zig");
const Position = @import("../../config.zig").Config.QuickTerminalPosition;

const log = std.log.scoped(.win32);

/// Width of the resize strip along the edges that can be dragged, at 96 dpi.
const grip_size = 4;

/// A timer on the message window that moves the sliding window.
pub const timer_id: c.UINT_PTR = 0x6703;
const frame_ms = 10;
const MONITOR_DEFAULTTONULL: c.DWORD = 0;

pub const State = struct {
    /// Not part of `App.windows`.
    window: ?*Window = null,
    visible: bool = false,
    /// Focused window from before the quick terminal was shown.
    previous: ?c.HWND = null,
    /// Size after a manual resize, valid for the same work area.
    resized: ?struct { work: c.RECT, size: Size } = null,
    slide: ?Slide = null,
};

const Slide = struct {
    from: c.POINT,
    to: c.POINT,
    start_ms: u64,
    duration_ms: u64,
    /// Hide the window at the end.
    hide: bool,
};

const Size = struct { width: i32, height: i32 };

const Edges = struct {
    left: bool = false,
    top: bool = false,
    right: bool = false,
    bottom: bool = false,
};

pub fn toggle(app: *App) void {
    if (app.quick.visible) hide(app, true) else show(app);
}

pub fn show(app: *App) void {
    const state = &app.quick;
    if (state.visible or app.quitting) return;
    const previous = c.GetForegroundWindow();
    const monitor = targetMonitor(app) orelse return;

    const window = state.window orelse window: {
        const created = Window.createQuick(app) catch |err| {
            log.warn("error creating quick terminal err={}", .{err});
            return;
        };
        state.window = created;
        break :window created;
    };
    const hwnd = window.hwnd orelse return;

    // Turn around from where it is if it was still sliding out.
    const from: ?c.POINT = if (state.slide != null) topLeft(hwnd) else null;
    stopSlide(app);

    // Move first, so that the size below uses the dpi of the right monitor.
    var info: c.MONITORINFO = .{};
    if (c.GetMonitorInfoW(monitor, &info).toBool()) {
        _ = c.SetWindowPos(
            hwnd,
            null,
            info.rcWork.left,
            info.rcWork.top,
            0,
            0,
            c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE,
        );
    }
    place(app, window, monitor);

    if (window.tabs.items.len == 0) {
        if (!statepkg.restoreQuick(app, window)) _ = window.addTab(null, .window) catch |err| {
            log.warn("error creating quick terminal surface err={}", .{err});
            window.destroy();
            return;
        };
        window.applyChrome(app.chrome);
    }

    state.previous = previous;
    state.visible = true;
    if (window.activeSurface()) |surface| surface.created_ms = c.GetTickCount64();
    if (topLeft(hwnd)) |to| {
        if (from orelse outside(app, hwnd)) |start| {
            if (startSlide(app, start, to, false)) move(hwnd, start);
        }
    }
    _ = c.ShowWindow(hwnd, c.SW_SHOW);
    _ = c.SetForegroundWindow(hwnd);
    _ = c.UpdateWindow(hwnd);
    log.debug("quick terminal shown", .{});
}

/// `restore` gives the focus back to the window that had it before.
pub fn hide(app: *App, restore: bool) void {
    const state = &app.quick;
    if (!state.visible) return;
    state.visible = false;
    const previous = state.previous;
    state.previous = null;

    const window = state.window orelse return;
    const hwnd = window.hwnd orelse return;
    if (window.fullscreen_saved != null) window.toggleFullscreen();
    if (restore and c.GetForegroundWindow() == hwnd) {
        if (previous) |prev| {
            if (prev != hwnd and c.IsWindowVisible(prev).toBool()) _ = c.SetForegroundWindow(prev);
        }
    }
    log.debug("quick terminal hidden", .{});
    // Without a terminal it is about to be destroyed.
    if (window.tabs.items.len > 0) {
        if (topLeft(hwnd)) |from| {
            if (outside(app, hwnd)) |to| {
                if (startSlide(app, from, to, true)) return;
            }
        }
    }
    stopSlide(app);
    _ = c.ShowWindow(hwnd, c.SW_HIDE);
}

fn topLeft(hwnd: c.HWND) ?c.POINT {
    var rect: c.RECT = .{};
    if (!c.GetWindowRect(hwnd, &rect).toBool()) return null;
    return .{ .x = rect.left, .y = rect.top };
}

fn move(hwnd: c.HWND, pt: c.POINT) void {
    _ = c.SetWindowPos(
        hwnd,
        null,
        pt.x,
        pt.y,
        0,
        0,
        c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    );
}

/// Where the window slides in from and out to. Null if another monitor is
/// there, because the window would show on it.
fn outside(app: *App, hwnd: c.HWND) ?c.POINT {
    const monitor = c.MonitorFromWindow(hwnd, c.MONITOR_DEFAULTTONEAREST) orelse return null;
    var info: c.MONITORINFO = .{};
    if (!c.GetMonitorInfoW(monitor, &info).toBool()) return null;
    var rect: c.RECT = .{};
    if (!c.GetWindowRect(hwnd, &rect).toBool()) return null;
    const size: Size = .{ .width = rect.right - rect.left, .height = rect.bottom - rect.top };
    const pos = app.config.@"quick-terminal-position";
    const end = origin(pos, info.rcWork, size);
    const screen = info.rcMonitor;
    const mid: c.POINT = .{
        .x = @divTrunc(screen.left + screen.right, 2),
        .y = @divTrunc(screen.top + screen.bottom, 2),
    };
    const start: c.POINT, const beside: c.POINT = switch (pos) {
        .top => .{ .{ .x = end.x, .y = info.rcWork.top - size.height }, .{ .x = mid.x, .y = screen.top - 1 } },
        .bottom => .{ .{ .x = end.x, .y = screen.bottom }, .{ .x = mid.x, .y = screen.bottom } },
        .left => .{ .{ .x = info.rcWork.left - size.width, .y = end.y }, .{ .x = screen.left - 1, .y = mid.y } },
        .right => .{ .{ .x = info.rcWork.right, .y = end.y }, .{ .x = screen.right, .y = mid.y } },
        // macOS starts this one a little below its place.
        .center => return .{ .x = end.x, .y = info.rcWork.top + size.width - size.height },
    };
    if (c.MonitorFromPoint(beside, MONITOR_DEFAULTTONULL) != null) return null;
    return start;
}

fn startSlide(app: *App, from: c.POINT, to: c.POINT, hiding: bool) bool {
    stopSlide(app);
    const seconds = app.config.@"quick-terminal-animation-duration";
    if (!(seconds > 0)) return false;
    if (c.SetTimer(app.msg_hwnd orelse return false, timer_id, frame_ms, null) == 0) return false;
    app.quick.slide = .{
        .from = from,
        .to = to,
        .start_ms = c.GetTickCount64(),
        .duration_ms = @intFromFloat(@min(seconds, 60) * 1000),
        .hide = hiding,
    };
    return true;
}

fn stopSlide(app: *App) void {
    if (app.quick.slide == null) return;
    app.quick.slide = null;
    if (app.msg_hwnd) |hwnd| _ = c.KillTimer(hwnd, timer_id);
}

/// Jump to the end of the slide.
pub fn finishSlide(app: *App) void {
    const slide = app.quick.slide orelse return;
    stopSlide(app);
    const window = app.quick.window orelse return;
    const hwnd = window.hwnd orelse return;
    move(hwnd, slide.to);
    if (slide.hide) _ = c.ShowWindow(hwnd, c.SW_HIDE);
}

pub fn tick(app: *App) void {
    const slide = app.quick.slide orelse return;
    const elapsed = c.GetTickCount64() -| slide.start_ms;
    if (elapsed >= slide.duration_ms) return finishSlide(app);
    const window = app.quick.window orelse return stopSlide(app);
    const hwnd = window.hwnd orelse return stopSlide(app);
    const t = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(slide.duration_ms));
    move(hwnd, .{ .x = between(slide.from.x, slide.to.x, t), .y = between(slide.from.y, slide.to.y, t) });
}

/// Starts slowly, close to the ease-in curve on macOS.
fn between(from: i32, to: i32, t: f64) i32 {
    const done = std.math.pow(f64, t, 1.7);
    return from + @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(to - from)) * done)));
}

test "quick terminal slide" {
    try std.testing.expectEqual(-400, between(-400, 0, 0));
    try std.testing.expectEqual(0, between(-400, 0, 1));
    try std.testing.expect(between(-400, 0, 0.5) < -200);
}

/// Hide after losing focus, unless it went to a dialog of the quick terminal.
pub fn focusLost(app: *App) void {
    if (!app.config.@"quick-terminal-autohide") return;
    const window = app.quick.window orelse return;
    const hwnd = window.hwnd orelse return;
    const active = c.GetForegroundWindow() orelse return;
    if (active == hwnd or c.GetAncestor(active, c.GA_ROOTOWNER) == hwnd) return;
    hide(app, false);
}

/// Keep the size after a manual resize, and centre the window again.
pub fn resized(app: *App, window: *Window) void {
    const hwnd = window.hwnd orelse return;
    if (window.fullscreen_saved != null) return;
    const monitor = c.MonitorFromWindow(hwnd, c.MONITOR_DEFAULTTONEAREST) orelse return;
    var info: c.MONITORINFO = .{};
    if (!c.GetMonitorInfoW(monitor, &info).toBool()) return;
    var rect: c.RECT = .{};
    if (!c.GetWindowRect(hwnd, &rect).toBool()) return;
    app.quick.resized = .{
        .work = info.rcWork,
        .size = .{ .width = rect.right - rect.left, .height = rect.bottom - rect.top },
    };
    place(app, window, monitor);
}

pub fn dpiChanged(app: *App, window: *Window) void {
    if (!app.quick.visible or window.fullscreen_saved != null) return;
    stopSlide(app);
    const hwnd = window.hwnd orelse return;
    place(app, window, c.MonitorFromWindow(hwnd, c.MONITOR_DEFAULTTONEAREST) orelse return);
}

fn targetMonitor(app: *App) ?c.HMONITOR {
    switch (app.config.@"quick-terminal-screen") {
        .main => if (c.GetForegroundWindow()) |hwnd| {
            return c.MonitorFromWindow(hwnd, c.MONITOR_DEFAULTTONEAREST);
        },
        .mouse => {
            var pt: c.POINT = .{};
            if (c.GetCursorPos(&pt).toBool()) return c.MonitorFromPoint(pt, c.MONITOR_DEFAULTTONEAREST);
        },
        .@"macos-menu-bar" => {},
    }
    // The primary monitor, whose origin is always zero.
    return c.MonitorFromPoint(.{ .x = 0, .y = 0 }, c.MONITOR_DEFAULTTONEAREST);
}

fn place(app: *App, window: *Window, monitor: c.HMONITOR) void {
    const hwnd = window.hwnd orelse return;
    var info: c.MONITORINFO = .{};
    if (!c.GetMonitorInfoW(monitor, &info).toBool()) return;
    const work = info.rcWork;

    const size: Size = size: {
        if (app.quick.resized) |saved| {
            if (std.meta.eql(saved.work, work)) break :size saved.size;
        }
        break :size configuredSize(app, work, c.GetDpiForWindow(hwnd));
    };
    const pos = origin(app.config.@"quick-terminal-position", work, size);
    _ = c.SetWindowPos(
        hwnd,
        c.HWND_TOPMOST,
        pos.x,
        pos.y,
        size.width,
        size.height,
        c.SWP_NOACTIVATE | c.SWP_NOOWNERZORDER,
    );
}

/// Sizes in the config are in unscaled pixels.
fn configuredSize(app: *App, work: c.RECT, dpi: c.UINT) Size {
    const scale = @as(f64, @floatFromInt(dpi)) / 96.0;
    const work_w = work.right - work.left;
    const work_h = work.bottom - work.top;
    const dims = app.config.@"quick-terminal-size".calculate(
        app.config.@"quick-terminal-position",
        .{
            .width = @intFromFloat(@ceil(@as(f64, @floatFromInt(work_w)) / scale)),
            .height = @intFromFloat(@ceil(@as(f64, @floatFromInt(work_h)) / scale)),
        },
    );
    return .{
        .width = scaled(dims.width, scale, work_w),
        .height = scaled(dims.height, scale, work_h),
    };
}

fn scaled(v: u32, scale: f64, max: i32) i32 {
    const px = @as(f64, @floatFromInt(v)) * scale;
    if (px >= @as(f64, @floatFromInt(max))) return max;
    return @max(1, @as(i32, @intFromFloat(px)));
}

fn origin(position: Position, work: c.RECT, size: Size) c.POINT {
    const center: c.POINT = .{
        .x = work.left + @divTrunc(work.right - work.left - size.width, 2),
        .y = work.top + @divTrunc(work.bottom - work.top - size.height, 2),
    };
    return switch (position) {
        .top => .{ .x = center.x, .y = work.top },
        .bottom => .{ .x = center.x, .y = work.bottom - size.height },
        .left => .{ .x = work.left, .y = center.y },
        .right => .{ .x = work.right - size.width, .y = center.y },
        .center => center,
    };
}

/// The edges with a resize strip: not the one on the screen edge, and the
/// two beside it only when the terminal does not span the screen.
fn grips(window: *const Window) Edges {
    if (window.fullscreen_saved != null) return .{};
    const config = &window.app.config;
    const sides = config.@"quick-terminal-size".secondary != null;
    return switch (config.@"quick-terminal-position") {
        .top => .{ .bottom = true, .left = sides, .right = sides },
        .bottom => .{ .top = true, .left = sides, .right = sides },
        .left => .{ .right = true, .top = sides, .bottom = sides },
        .right => .{ .left = true, .top = sides, .bottom = sides },
        .center => .{ .left = true, .top = true, .right = true, .bottom = true },
    };
}

/// Remove the resize strips from the client area.
pub fn inset(window: *const Window, rect: *c.RECT) void {
    const hwnd = window.hwnd orelse return;
    const edges = grips(window);
    const n = gripWidth(hwnd);
    if (edges.left) rect.left = @min(rect.right, rect.left + n);
    if (edges.top) rect.top = @min(rect.bottom, rect.top + n);
    if (edges.right) rect.right = @max(rect.left, rect.right - n);
    if (edges.bottom) rect.bottom = @max(rect.top, rect.bottom - n);
}

/// The WM_NCHITTEST result for a point on a resize strip.
pub fn hitTest(window: *const Window, lparam: c.LPARAM) ?c.LRESULT {
    const hwnd = window.hwnd orelse return null;
    var pt: c.POINT = .{
        .x = @as(i16, @bitCast(c.loword(lparam))),
        .y = @as(i16, @bitCast(c.hiword(lparam))),
    };
    _ = c.ScreenToClient(hwnd, &pt);
    var rect: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &rect);
    const edges = grips(window);
    const n = gripWidth(hwnd);
    if (edges.bottom and pt.y >= rect.bottom - n) return c.HTBOTTOM;
    if (edges.top and pt.y < rect.top + n) return c.HTTOP;
    if (edges.left and pt.x < rect.left + n) return c.HTLEFT;
    if (edges.right and pt.x >= rect.right - n) return c.HTRIGHT;
    return null;
}

fn gripWidth(hwnd: c.HWND) i32 {
    return @intCast(@divTrunc(grip_size * c.GetDpiForWindow(hwnd), 96));
}

test "quick terminal position" {
    const testing = std.testing;
    const work: c.RECT = .{ .left = 100, .top = 0, .right = 1100, .bottom = 800 };
    const size: Size = .{ .width = 600, .height = 400 };
    const expected = [_]struct { Position, i32, i32 }{
        .{ .top, 300, 0 },
        .{ .bottom, 300, 400 },
        .{ .left, 100, 200 },
        .{ .right, 500, 200 },
        .{ .center, 300, 200 },
    };
    for (expected) |e| {
        const pos = origin(e[0], work, size);
        try testing.expectEqual(e[1], pos.x);
        try testing.expectEqual(e[2], pos.y);
    }
    try testing.expectEqual(@as(i32, 600), scaled(400, 1.5, 1000));
    try testing.expectEqual(@as(i32, 1000), scaled(700, 1.5, 1000));
}
