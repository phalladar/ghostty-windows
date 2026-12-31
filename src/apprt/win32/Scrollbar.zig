//! An overlay scrollbar. The window is only the thumb, so the rest of the
//! terminal stays usable. It shows while scrolling or when the mouse is near
//! the right edge, and hides after a moment.
const Scrollbar = @This();

const std = @import("std");
const terminal = @import("../../terminal/main.zig");
const App = @import("App.zig");
const Overlay = @import("Overlay.zig");
const Search = @import("Search.zig");
const Surface = @import("Surface.zig");
const c = @import("c.zig");

const log = std.log.scoped(.win32);
const scale = Overlay.scale;

const hide_timer_id: c.UINT_PTR = 1;
const hide_ms = 1000;
const width = 8;
const margin = 2;
const min_height = 24;
/// How close to the right edge the mouse shows the scrollbar.
const hover_width = 16;

surface: ?*Surface = null,
hwnd: ?c.HWND = null,
state: terminal.Scrollbar = .{ .total = 0, .offset = 0, .len = 0 },
/// Distance from the top of the thumb to the mouse during a drag.
grab: ?i32 = null,

pub fn deinit(self: *Scrollbar) void {
    if (self.hwnd) |hwnd| {
        self.hwnd = null;
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
    }
}

fn scrollable(self: *const Scrollbar) bool {
    return self.state.len > 0 and self.state.total > self.state.len;
}

fn atBottom(self: *const Scrollbar) bool {
    return self.state.offset + self.state.len >= self.state.total;
}

pub fn update(self: *Scrollbar, surface: *Surface, state: terminal.Scrollbar) void {
    const was_bottom = self.atBottom();
    const old = self.state;
    self.state = state;
    if (!self.scrollable()) {
        if (self.grab == null) self.hide();
        return;
    }
    // Output at the bottom moves the offset too, and that isn't scrolling.
    const scrolled = old.offset != state.offset and !(was_bottom and self.atBottom());
    if (scrolled) self.show(surface) else if (self.shown()) self.place();
}

/// The mouse moved over the surface.
pub fn hover(self: *Scrollbar, surface: *Surface, x: i32) void {
    const area: i32 = @intCast(surface.size.width);
    const dpi: c.UINT = @intFromFloat(@round(surface.content_scale.x * 96));
    if (x < area - scale(hover_width, dpi) or x >= area) return;
    if (self.scrollable()) self.show(surface);
}

pub fn layout(self: *Scrollbar) void {
    if (self.shown()) self.place();
}

fn shown(self: *const Scrollbar) bool {
    return if (self.hwnd) |hwnd| c.IsWindowVisible(hwnd).toBool() else false;
}

fn hide(self: *Scrollbar) void {
    const hwnd = self.hwnd orelse return;
    _ = c.KillTimer(hwnd, hide_timer_id);
    _ = c.ShowWindow(hwnd, c.SW_HIDE);
}

fn show(self: *Scrollbar, surface: *Surface) void {
    if (surface.app.config.scrollbar == .never) return self.hide();
    self.surface = surface;
    const hwnd = self.hwnd orelse create: {
        const hwnd = c.CreateWindowExW(
            c.WS_EX_LAYERED | c.WS_EX_NOACTIVATE,
            App.scrollbar_class_name,
            null,
            c.WS_CHILD | c.WS_CLIPSIBLINGS,
            0,
            0,
            0,
            0,
            surface.hwnd orelse return,
            null,
            surface.app.instance,
            self,
        ) orelse {
            log.warn("error creating scrollbar", .{});
            return;
        };
        _ = c.SetLayeredWindowAttributes(hwnd, 0, 128, c.LWA_ALPHA);
        self.hwnd = hwnd;
        break :create hwnd;
    };
    self.place();
    if (!self.shown()) _ = c.ShowWindow(hwnd, c.SW_SHOWNA);
    _ = c.SetTimer(hwnd, hide_timer_id, hide_ms, null);
}

const Track = struct { top: i32, height: i32, thumb: i32 };

fn track(self: *const Scrollbar) ?Track {
    const surface = self.surface orelse return null;
    if (!self.scrollable()) return null;
    const dpi = c.GetDpiForWindow(self.hwnd orelse return null);
    const top = scale(margin, dpi);
    const height = @as(i32, @intCast(surface.size.height)) - 2 * top;
    if (height <= scale(min_height, dpi)) return null;
    const ratio = @as(f64, @floatFromInt(self.state.len)) / @as(f64, @floatFromInt(self.state.total));
    const thumb: i32 = @intFromFloat(@as(f64, @floatFromInt(height)) * ratio);
    return .{ .top = top, .height = height, .thumb = @max(thumb, scale(min_height, dpi)) };
}

fn place(self: *Scrollbar) void {
    if (self.grab != null) return;
    const t = self.track() orelse return self.hide();
    const range = self.state.total - self.state.len;
    const pos = @as(f64, @floatFromInt(@min(self.state.offset, range))) / @as(f64, @floatFromInt(range));
    self.move(t, @intFromFloat(@round(pos * @as(f64, @floatFromInt(t.height - t.thumb)))));
}

fn move(self: *Scrollbar, t: Track, y: i32) void {
    const hwnd = self.hwnd orelse return;
    const surface = self.surface orelse return;
    const dpi = c.GetDpiForWindow(hwnd);
    const w = scale(width, dpi);
    _ = c.SetWindowPos(
        hwnd,
        null,
        @as(i32, @intCast(surface.size.width)) - w - scale(margin, dpi),
        t.top + y,
        w,
        t.thumb,
        c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    );
    _ = c.InvalidateRect(hwnd, null, .FALSE);
}

fn mouseY(self: *const Scrollbar) ?i32 {
    const surface = self.surface orelse return null;
    var pt: c.POINT = .{};
    if (!c.GetCursorPos(&pt).toBool()) return null;
    if (!c.ScreenToClient(surface.hwnd orelse return null, &pt).toBool()) return null;
    return pt.y;
}

fn drag(self: *Scrollbar) void {
    const grab = self.grab orelse return;
    const surface = self.surface orelse return;
    const t = self.track() orelse return;
    const room = t.height - t.thumb;
    if (room <= 0) return;
    const y = std.math.clamp((self.mouseY() orelse return) - grab - t.top, 0, room);
    self.move(t, y);
    const range: f64 = @floatFromInt(self.state.total - self.state.len);
    const pos = @as(f64, @floatFromInt(y)) / @as(f64, @floatFromInt(room));
    const row: usize = @intFromFloat(@round(pos * range));
    if (!surface.initialized) return;
    _ = surface.core_surface.performBindingAction(.{ .scroll_to_row = row }) catch |err| {
        log.warn("error scrolling err={}", .{err});
    };
}

fn hovered(hwnd: c.HWND) bool {
    var pt: c.POINT = .{};
    var rect: c.RECT = .{};
    if (!c.GetCursorPos(&pt).toBool() or !c.GetWindowRect(hwnd, &rect).toBool()) return false;
    return pt.x >= rect.left and pt.x < rect.right and pt.y >= rect.top and pt.y < rect.bottom;
}

pub fn wndProc(
    hwnd: c.HWND,
    msg: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    if (msg == c.WM_NCCREATE) {
        const cs: *const c.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, @bitCast(@intFromPtr(cs.lpCreateParams)));
        return c.DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    const ptr: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA));
    if (ptr == 0) return c.DefWindowProcW(hwnd, msg, wparam, lparam);
    const self: *Scrollbar = @ptrFromInt(ptr);

    switch (msg) {
        c.WM_ERASEBKGND => return 1,
        c.WM_PAINT => {
            var ps: c.PAINTSTRUCT = .{};
            const hdc = c.BeginPaint(hwnd, &ps) orelse return 0;
            defer _ = c.EndPaint(hwnd, &ps);
            var rect: c.RECT = .{};
            _ = c.GetClientRect(hwnd, &rect);
            const surface = self.surface orelse return 0;
            Search.fill(hdc, rect, @import("Window.zig").Chrome.colorRef(surface.app.config.foreground));
            return 0;
        },
        c.WM_TIMER => if (wparam == hide_timer_id) {
            if (self.grab == null and !hovered(hwnd)) self.hide();
            return 0;
        },
        c.WM_LBUTTONDOWN => {
            var rect: c.RECT = .{};
            var pt: c.POINT = .{};
            if (!c.GetWindowRect(hwnd, &rect).toBool() or !c.GetCursorPos(&pt).toBool()) return 0;
            self.grab = pt.y - rect.top;
            _ = c.SetCapture(hwnd);
            return 0;
        },
        c.WM_MOUSEMOVE => {
            self.drag();
            return 0;
        },
        c.WM_LBUTTONUP => {
            if (c.GetCapture() == hwnd) _ = c.ReleaseCapture();
            return 0;
        },
        c.WM_CAPTURECHANGED => {
            self.grab = null;
            self.place();
            return 0;
        },
        c.WM_RBUTTONDOWN, c.WM_RBUTTONUP => return 0,
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}
