//! A small layered child window drawn on top of a surface. Used for the
//! dimming of unfocused splits and for short text labels (resize size, link
//! preview, key sequence and read-only state). Never takes input.
const Overlay = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const App = @import("App.zig");
const c = @import("c.zig");
const clipboard = @import("clipboard.zig");

const log = std.log.scoped(.win32);

const font_size = 12;
const padding_x = 8;
const padding_y = 5;

const RGN_DIFF: c_int = 4;
const DT_WORDBREAK: c.UINT = 0x10;
extern "gdi32" fn CombineRgn(dst: c.HRGN, a: c.HRGN, b: ?c.HRGN, mode: c_int) callconv(.winapi) c_int;
extern "user32" fn SetWindowRgn(hwnd: c.HWND, region: ?c.HRGN, redraw: c.BOOL) callconv(.winapi) c_int;

hwnd: ?c.HWND = null,
text: ?[:0]u16 = null,
background: c.COLORREF = 0,
foreground: c.COLORREF = 0xFFFFFF,
alpha: u8 = 255,
/// The text is a message in the middle that can have several lines.
wrap: bool = false,
centered: bool = false,
fade: ?Fade = null,

const fade_timer: c.UINT_PTR = 1;

const Fade = struct {
    from: u8,
    to: u8,
    start: u64,
    duration: u64,
    /// Fade out by itself afterwards.
    back: bool,

    fn alphaAt(self: Fade, elapsed: u64) u8 {
        if (elapsed >= self.duration) return self.to;
        const t = @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(self.duration));
        const from: f32 = @floatFromInt(self.from);
        const to: f32 = @floatFromInt(self.to);
        return @intFromFloat(@round(from + (to - from) * t * t * (3 - 2 * t)));
    }
};

pub const Anchor = struct {
    x: enum { left, center, right } = .center,
    y: enum { top, center, bottom } = .center,
};

pub fn deinit(self: *Overlay, alloc: Allocator) void {
    if (self.hwnd) |hwnd| {
        self.hwnd = null;
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
    }
    if (self.text) |v| alloc.free(v);
    self.text = null;
}

fn ensure(self: *Overlay, parent: c.HWND, instance: ?c.HINSTANCE) ?c.HWND {
    if (self.hwnd) |hwnd| return hwnd;
    const hwnd = c.CreateWindowExW(
        c.WS_EX_LAYERED | c.WS_EX_NOACTIVATE | @as(c.DWORD, c.WS_EX_TRANSPARENT),
        App.overlay_class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS,
        0,
        0,
        0,
        0,
        parent,
        null,
        instance,
        self,
    ) orelse {
        log.warn("error creating overlay window", .{});
        return null;
    };
    self.hwnd = hwnd;
    _ = c.SetLayeredWindowAttributes(hwnd, 0, self.alpha, c.LWA_ALPHA);
    return hwnd;
}

pub fn setAlpha(self: *Overlay, alpha: u8) void {
    if (self.alpha == alpha) return;
    self.alpha = alpha;
    if (self.hwnd) |hwnd| _ = c.SetLayeredWindowAttributes(hwnd, 0, alpha, c.LWA_ALPHA);
}

pub fn visible(self: *const Overlay) bool {
    const hwnd = self.hwnd orelse return false;
    const bits: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWL_STYLE));
    return bits & c.WS_VISIBLE != 0;
}

/// Fade to an opacity. Fading to 0 hides the overlay at the end.
pub fn fadeTo(self: *Overlay, alpha: u8, duration: u64, back: bool) void {
    const hwnd = self.hwnd orelse return;
    if (self.fade) |fade| if (fade.to == alpha and fade.back == back) return;
    self.fade = .{
        .from = self.alpha,
        .to = alpha,
        .start = c.GetTickCount64(),
        .duration = duration,
        .back = back,
    };
    if (c.SetTimer(hwnd, fade_timer, 15, null) != 0) return;
    self.fade = null;
    if (alpha == 0 or back) self.hide() else self.setAlpha(alpha);
}

fn fadeStep(self: *Overlay) void {
    const fade = self.fade orelse return;
    const elapsed = c.GetTickCount64() - fade.start;
    self.setAlpha(fade.alphaAt(elapsed));
    if (elapsed < fade.duration) return;
    self.stopFade();
    if (fade.back) return self.fadeTo(0, fade.duration, false);
    if (fade.to == 0) self.hide();
}

fn stopFade(self: *Overlay) void {
    if (self.fade == null) return;
    self.fade = null;
    if (self.hwnd) |hwnd| _ = c.KillTimer(hwnd, fade_timer);
}

pub fn hide(self: *Overlay) void {
    self.stopFade();
    if (self.visible()) _ = c.ShowWindow(self.hwnd.?, c.SW_HIDE);
}

/// Cover the whole parent with the background color.
pub fn cover(self: *Overlay, parent: c.HWND, instance: ?c.HINSTANCE) void {
    const hwnd = self.ensure(parent, instance) orelse return;
    var rect: c.RECT = .{};
    _ = c.GetClientRect(parent, &rect);
    // Bottom of our siblings so labels stay readable on a dimmed split.
    _ = c.SetWindowPos(
        hwnd,
        c.HWND_BOTTOM,
        0,
        0,
        rect.right,
        rect.bottom,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    );
    _ = c.InvalidateRect(hwnd, null, .FALSE);
    // The first paint is lost if it waits in the queue.
    _ = c.UpdateWindow(hwnd);
}

/// Cover the whole parent with a message.
pub fn notice(self: *Overlay, alloc: Allocator, parent: c.HWND, instance: ?c.HINSTANCE, text: []const u8) void {
    const wide = clipboard.utf16FromUtf8(alloc, text) catch return;
    if (self.text) |v| alloc.free(v);
    self.text = wide;
    self.wrap = true;
    self.cover(parent, instance);
}

/// Show the background color in a part of the parent.
pub fn place(self: *Overlay, parent: c.HWND, instance: ?c.HINSTANCE, rect: c.RECT) void {
    const hwnd = self.ensure(parent, instance) orelse return;
    _ = c.SetWindowPos(
        hwnd,
        null,
        rect.left,
        rect.top,
        rect.right - rect.left,
        rect.bottom - rect.top,
        c.SWP_NOZORDER | c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    );
    // A window that grows isn't painted by itself.
    _ = c.InvalidateRect(hwnd, null, .FALSE);
    _ = c.UpdateWindow(hwnd);
}

/// Show a text in a bar at the bottom. Returns its height.
pub fn bottomBar(self: *Overlay, alloc: Allocator, parent: c.HWND, instance: ?c.HINSTANCE, text: []const u8) i32 {
    const hwnd = self.ensure(parent, instance) orelse return 0;
    const wide = clipboard.utf16FromUtf8(alloc, text) catch return 0;
    if (self.text) |v| alloc.free(v);
    self.text = wide;
    self.centered = true;
    var area: c.RECT = .{};
    _ = c.GetClientRect(parent, &area);
    const h = @min(measure(hwnd, wide, c.GetDpiForWindow(parent)).y, area.bottom);
    self.place(parent, instance, .{
        .left = 0,
        .top = area.bottom - h,
        .right = area.right,
        .bottom = area.bottom,
    });
    _ = c.InvalidateRect(hwnd, null, .FALSE);
    _ = c.UpdateWindow(hwnd);
    return h;
}

/// Cover only the edges of the parent, `width` pixels wide.
pub fn frame(self: *Overlay, parent: c.HWND, instance: ?c.HINSTANCE, width: i32) void {
    const hwnd = self.ensure(parent, instance) orelse return;
    var rect: c.RECT = .{};
    _ = c.GetClientRect(parent, &rect);
    const region = c.CreateRectRgn(0, 0, rect.right, rect.bottom) orelse return;
    if (c.CreateRectRgn(width, width, rect.right - width, rect.bottom - width)) |inner| {
        defer _ = c.DeleteObject(inner);
        _ = CombineRgn(region, region, inner, RGN_DIFF);
    }
    // The window owns the region from here on.
    _ = SetWindowRgn(hwnd, region, .FALSE);
    _ = c.SetWindowPos(hwnd, null, 0, 0, rect.right, rect.bottom, c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW);
    _ = c.InvalidateRect(hwnd, null, .FALSE);
    _ = c.UpdateWindow(hwnd);
}

/// Show a text label sized to its text.
pub fn label(
    self: *Overlay,
    alloc: Allocator,
    parent: c.HWND,
    instance: ?c.HINSTANCE,
    text: []const u8,
    anchor: Anchor,
) void {
    const hwnd = self.ensure(parent, instance) orelse return;
    const wide = clipboard.utf16FromUtf8(alloc, text) catch return;
    if (self.text) |v| alloc.free(v);
    self.text = wide;

    const dpi = c.GetDpiForWindow(parent);
    var area: c.RECT = .{};
    _ = c.GetClientRect(parent, &area);
    const size = measure(hwnd, wide, dpi);
    const w = @min(size.x, area.right);
    const h = @min(size.y, area.bottom);
    const x = switch (anchor.x) {
        .left => 0,
        .center => @divTrunc(area.right - w, 2),
        .right => area.right - w,
    };
    const y = switch (anchor.y) {
        .top => 0,
        .center => @divTrunc(area.bottom - h, 2),
        .bottom => area.bottom - h,
    };
    _ = c.SetWindowPos(hwnd, null, x, y, w, h, c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW);
    _ = c.InvalidateRect(hwnd, null, .FALSE);
    _ = c.UpdateWindow(hwnd);
}

pub fn scale(v: i32, dpi: c.UINT) i32 {
    return @intCast(@divTrunc(v * @as(i32, @intCast(dpi)), 96));
}

pub fn createFont(dpi: c.UINT) ?c.HFONT {
    var ncm: c.NONCLIENTMETRICSW = .{};
    if (!c.SystemParametersInfoForDpi(
        c.SPI_GETNONCLIENTMETRICS,
        @sizeOf(c.NONCLIENTMETRICSW),
        &ncm,
        0,
        dpi,
    ).toBool()) return null;
    ncm.lfMessageFont.lfHeight = -scale(font_size, dpi);
    return c.CreateFontIndirectW(&ncm.lfMessageFont);
}

fn measure(hwnd: c.HWND, text: [:0]const u16, dpi: c.UINT) c.POINT {
    var rect: c.RECT = .{};
    if (c.GetDC(hwnd)) |hdc| {
        defer _ = c.ReleaseDC(hwnd, hdc);
        const font = createFont(dpi);
        defer if (font) |f| {
            _ = c.DeleteObject(f);
        };
        const old = if (font) |f| c.SelectObject(hdc, f) else null;
        defer if (old) |o| {
            _ = c.SelectObject(hdc, o);
        };
        _ = c.DrawTextW(
            hdc,
            text.ptr,
            @intCast(text.len),
            &rect,
            c.DT_SINGLELINE | c.DT_NOPREFIX | c.DT_CALCRECT,
        );
    }
    return .{
        .x = rect.right - rect.left + 2 * scale(padding_x, dpi),
        .y = rect.bottom - rect.top + 2 * scale(padding_y, dpi),
    };
}

fn paint(self: *Overlay, hwnd: c.HWND) void {
    var ps: c.PAINTSTRUCT = .{};
    const hdc = c.BeginPaint(hwnd, &ps) orelse return;
    defer _ = c.EndPaint(hwnd, &ps);
    var rect: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &rect);
    if (c.CreateSolidBrush(self.background)) |brush| {
        defer _ = c.DeleteObject(brush);
        _ = c.FillRect(hdc, &rect, brush);
    }

    const text = self.text orelse return;
    const dpi = c.GetDpiForWindow(hwnd);
    const font = createFont(dpi);
    defer if (font) |f| {
        _ = c.DeleteObject(f);
    };
    const old = if (font) |f| c.SelectObject(hdc, f) else null;
    defer if (old) |o| {
        _ = c.SelectObject(hdc, o);
    };
    _ = c.SetBkMode(hdc, c.TRANSPARENT);
    _ = c.SetTextColor(hdc, self.foreground);
    rect.left += scale(padding_x, dpi);
    rect.right -= scale(padding_x, dpi);
    if (self.wrap) {
        const flags = c.DT_NOPREFIX | c.DT_CENTER | DT_WORDBREAK;
        var needed = rect;
        _ = c.DrawTextW(hdc, text.ptr, @intCast(text.len), &needed, flags | c.DT_CALCRECT);
        rect.top += @max(0, @divTrunc(rect.bottom - (needed.bottom - needed.top), 2));
        _ = c.DrawTextW(hdc, text.ptr, @intCast(text.len), &rect, flags);
        return;
    }
    _ = c.DrawTextW(
        hdc,
        text.ptr,
        @intCast(text.len),
        &rect,
        c.DT_SINGLELINE | c.DT_VCENTER | c.DT_NOPREFIX | c.DT_END_ELLIPSIS |
            (if (self.centered) c.DT_CENTER else 0),
    );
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
    switch (msg) {
        // Let the surface below us handle the mouse.
        c.WM_NCHITTEST => return c.HTTRANSPARENT,
        c.WM_ERASEBKGND => return 1,
        c.WM_TIMER => if (wparam == fade_timer) {
            const ptr: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA));
            if (ptr != 0) @as(*Overlay, @ptrFromInt(ptr)).fadeStep();
            return 0;
        },
        c.WM_PAINT => {
            const ptr: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA));
            if (ptr != 0) {
                const self: *Overlay = @ptrFromInt(ptr);
                self.paint(hwnd);
                return 0;
            }
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

test "overlay fade" {
    const testing = std.testing;
    const fade: Fade = .{ .from = 0, .to = 128, .start = 0, .duration = 300, .back = false };
    try testing.expectEqual(@as(u8, 0), fade.alphaAt(0));
    try testing.expectEqual(@as(u8, 64), fade.alphaAt(150));
    try testing.expectEqual(@as(u8, 128), fade.alphaAt(300));
    try testing.expectEqual(@as(u8, 128), fade.alphaAt(1000));
}
