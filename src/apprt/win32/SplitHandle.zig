//! The handle at the top of a terminal that drags it to another place: next to
//! another terminal, or out of the window to get one of its own.
const SplitHandle = @This();

const std = @import("std");
const App = @import("App.zig");
const Overlay = @import("Overlay.zig");
const SplitView = @import("SplitView.zig");
const Surface = @import("Surface.zig");
const TabBar = @import("TabBar.zig");
const TabOverview = @import("TabOverview.zig");
const Window = @import("Window.zig");
const c = @import("c.zig");
const tabmenu = @import("TabMenu.zig");

const log = std.log.scoped(.win32);
const scale = Overlay.scale;

const handle_width = 80;
const handle_height = 12;
/// The mouse shows the handle in this part of the terminal, from the top.
const hover_part = 5;
/// The picture that follows the mouse is this much smaller.
const preview_part = 5;
const preview_timeout_ms = 200;

const WS_EX_TOOLWINDOW: c.DWORD = 0x00000080;
const COLOR_HIGHLIGHT: c_int = 13;
const ULW_ALPHA: c.DWORD = 2;

const BLENDFUNCTION = extern struct {
    BlendOp: u8 = 0,
    BlendFlags: u8 = 0,
    SourceConstantAlpha: u8 = 255,
    AlphaFormat: u8 = 1,
};

extern "user32" fn GetSysColor(index: c_int) callconv(.winapi) c.COLORREF;
extern "user32" fn IsChild(parent: c.HWND, hwnd: c.HWND) callconv(.winapi) c.BOOL;
extern "gdi32" fn GdiFlush() callconv(.winapi) c.BOOL;
extern "user32" fn UpdateLayeredWindow(
    hwnd: c.HWND,
    screen: ?c.HDC,
    position: ?*const c.POINT,
    size: ?*const c.POINT,
    src: ?c.HDC,
    src_position: ?*const c.POINT,
    key: c.COLORREF,
    blend: ?*const BLENDFUNCTION,
    flags: c.DWORD,
) callconv(.winapi) c.BOOL;

surface: ?*Surface = null,
hwnd: ?c.HWND = null,
hovered: bool = false,
/// What the handle shows, to draw it only when that changes.
drawn: ?Look = null,
drag: ?Drag = null,

const Look = struct { w: i32, h: i32, hovered: bool, color: c.COLORREF };

const Target = struct {
    surface: *Surface,
    side: SplitView.Direction,
};

const Drag = struct {
    start: c.POINT,
    moving: bool = false,
    preview: ?Preview = null,
    target: ?Target = null,
    /// What had the keyboard before. We take it to notice the escape key.
    focus: ?c.HWND = null,
};

pub fn deinit(self: *SplitHandle) void {
    const hwnd = self.hwnd orelse return;
    self.endDrag();
    self.hwnd = null;
    _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
    _ = c.DestroyWindow(hwnd);
}

/// Show or hide the handle, depending on the config and where the mouse is.
pub fn update(self: *SplitHandle, surface: *Surface) void {
    if (self.drag != null) return;
    self.surface = surface;
    if (wanted(surface)) return self.show(surface);
    self.hovered = false;
    const hwnd = self.hwnd orelse return;
    if (c.IsWindowVisible(hwnd).toBool()) _ = c.ShowWindow(hwnd, c.SW_HIDE);
}

fn wanted(surface: *Surface) bool {
    switch (surface.app.config.@"drag-handle") {
        .always => return true,
        .never => return false,
        .auto => {},
    }
    if (surface.mouse_hidden) return false;
    const window = surface.window;
    if (window.fullscreen_saved != null and !window.isSplit(surface)) return false;
    const hwnd = surface.hwnd orelse return false;
    var pt: c.POINT = .{};
    if (!c.GetCursorPos(&pt).toBool()) return false;
    const under = c.WindowFromPoint(pt) orelse return false;
    if (under != hwnd and !IsChild(hwnd, under).toBool()) return false;
    if (!c.ScreenToClient(hwnd, &pt).toBool()) return false;
    const height: i32 = @intCast(surface.size.height);
    const region = @max(scale(handle_height, c.GetDpiForWindow(hwnd)), @divTrunc(height, hover_part));
    return pt.y >= 0 and pt.y < @min(region, height);
}

fn show(self: *SplitHandle, surface: *Surface) void {
    const parent = surface.hwnd orelse return;
    const hwnd = self.hwnd orelse create: {
        const hwnd = c.CreateWindowExW(
            c.WS_EX_LAYERED | c.WS_EX_NOACTIVATE,
            App.split_handle_class_name,
            null,
            c.WS_CHILD | c.WS_CLIPSIBLINGS,
            0,
            0,
            0,
            0,
            parent,
            null,
            surface.app.instance,
            self,
        ) orelse {
            log.warn("error creating split handle", .{});
            return;
        };
        self.hwnd = hwnd;
        break :create hwnd;
    };
    const dpi = c.GetDpiForWindow(parent);
    const w = scale(handle_width, dpi);
    const h = scale(handle_height, dpi);
    const x = @divTrunc(@as(i32, @intCast(surface.size.width)) - w, 2);
    _ = c.SetWindowPos(hwnd, null, x, 0, w, h, c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW);
    self.draw(hwnd, surface, w, h, dpi);
}

/// Three dots on a background that can't be seen but takes the mouse.
fn draw(self: *SplitHandle, hwnd: c.HWND, surface: *Surface, w: i32, h: i32, dpi: c.UINT) void {
    const look: Look = .{
        .w = w,
        .h = h,
        .hovered = self.hovered,
        .color = Window.Chrome.colorRef(surface.app.config.foreground),
    };
    if (std.meta.eql(self.drawn, @as(?Look, look))) return;
    self.drawn = look;
    const canvas = Canvas.init(w, h) orelse return;
    defer canvas.deinit();
    for (0..canvas.pixels.len / 4) |i| canvas.pixels[i * 4 ..][0..4].* = .{ 0, 0, 0, 1 };

    const opacity: u32 = if (self.hovered) 204 else 77;
    const fg = surface.app.config.foreground;
    const color = [3]u32{ fg.b, fg.g, fg.r };
    const size = @max(2, scale(3, dpi));
    const step = 2 * size;
    const left = @divTrunc(w - 2 * step - size, 2);
    const top = @divTrunc(h - size, 2) - scale(3, dpi);
    var n: i32 = 0;
    while (n < 3) : (n += 1) {
        var y: i32 = 0;
        while (y < size) : (y += 1) {
            var x: i32 = 0;
            while (x < size) : (x += 1) {
                const alpha = tabmenu.coverage(x, y, size) * opacity / 255;
                if (alpha == 0 or top + y < 0) continue;
                const at: usize = @intCast(((top + y) * w + left + n * step + x) * 4);
                const pixel = canvas.pixels[at..][0..4];
                for (color, 0..) |v, i| pixel[i] = @intCast(v * alpha / 255);
                pixel[3] = @intCast(alpha);
            }
        }
    }
    canvas.present(hwnd);
}

/// A bitmap with premultiplied alpha that becomes the content of a window.
const Canvas = struct {
    hdc: c.HDC,
    bitmap: c.HBITMAP,
    old: ?c.HGDIOBJ,
    size: c.POINT,
    pixels: []u8,

    fn init(w: i32, h: i32) ?Canvas {
        if (w <= 0 or h <= 0) return null;
        const hdc = c.CreateCompatibleDC(null) orelse return null;
        const info: tabmenu.BITMAPINFOHEADER = .{ .biWidth = w, .biHeight = -h };
        var bits: ?[*]u8 = null;
        const bitmap = tabmenu.CreateDIBSection(null, &info, 0, &bits, null, 0) orelse {
            _ = c.DeleteDC(hdc);
            return null;
        };
        const pixels = bits orelse {
            _ = c.DeleteObject(bitmap);
            _ = c.DeleteDC(hdc);
            return null;
        };
        const len: usize = @intCast(w * h * 4);
        return .{
            .hdc = hdc,
            .bitmap = bitmap,
            .old = c.SelectObject(hdc, bitmap),
            .size = .{ .x = w, .y = h },
            .pixels = pixels[0..len],
        };
    }

    fn deinit(self: *const Canvas) void {
        if (self.old) |v| _ = c.SelectObject(self.hdc, v);
        _ = c.DeleteObject(self.bitmap);
        _ = c.DeleteDC(self.hdc);
    }

    fn present(self: *const Canvas, hwnd: c.HWND) void {
        const origin: c.POINT = .{};
        const blend: BLENDFUNCTION = .{};
        if (!UpdateLayeredWindow(hwnd, null, null, &self.size, self.hdc, &origin, 0, &blend, ULW_ALPHA).toBool())
            log.warn("error drawing split handle", .{});
    }
};

/// A small picture of the terminal that follows the mouse.
const Preview = struct {
    hwnd: c.HWND,
    size: c.POINT,

    fn create(surface: *Surface) ?Preview {
        surface.requestPicture();
        const picture = surface.takePicture(preview_timeout_ms) orelse return null;
        defer surface.freePicture(picture);
        const width: i32 = @intCast(picture.width);
        const height: i32 = @intCast(picture.height);
        const size: c.POINT = .{
            .x = @max(1, @divTrunc(width, preview_part)),
            .y = @max(1, @divTrunc(height, preview_part)),
        };
        const canvas = Canvas.init(size.x, size.y) orelse return null;
        defer canvas.deinit();
        const bg = surface.app.config.background;
        TabOverview.blend(picture.pixels, .{ bg.r, bg.g, bg.b });
        const info: TabOverview.BITMAPINFO = .{ .biWidth = width, .biHeight = height };
        _ = TabOverview.SetStretchBltMode(canvas.hdc, TabOverview.HALFTONE);
        _ = TabOverview.StretchDIBits(
            canvas.hdc,
            0,
            0,
            size.x,
            size.y,
            0,
            0,
            width,
            height,
            picture.pixels.ptr,
            &info,
            0,
            c.SRCCOPY,
        );
        _ = GdiFlush();
        for (0..canvas.pixels.len / 4) |i| canvas.pixels[i * 4 + 3] = 255;

        const hwnd = c.CreateWindowExW(
            c.WS_EX_LAYERED | c.WS_EX_NOACTIVATE | @as(c.DWORD, c.WS_EX_TRANSPARENT) |
                WS_EX_TOOLWINDOW | c.WS_EX_TOPMOST,
            App.overlay_class_name,
            null,
            c.WS_POPUP,
            0,
            0,
            size.x,
            size.y,
            null,
            null,
            surface.app.instance,
            null,
        ) orelse return null;
        canvas.present(hwnd);
        return .{ .hwnd = hwnd, .size = size };
    }

    fn move(self: Preview, pt: c.POINT) void {
        _ = c.SetWindowPos(
            self.hwnd,
            null,
            pt.x - @divTrunc(self.size.x, 2),
            pt.y - @divTrunc(self.size.y, 2),
            0,
            0,
            c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
        );
    }
};

fn beginDrag(self: *SplitHandle, hwnd: c.HWND) void {
    var pt: c.POINT = .{};
    if (self.surface == null or !c.GetCursorPos(&pt).toBool()) return;
    self.drag = .{ .start = pt };
    _ = c.SetCapture(hwnd);
}

fn dragTo(self: *SplitHandle, hwnd: c.HWND) void {
    const surface = self.surface orelse return;
    const d = if (self.drag) |*v| v else return;
    var pt: c.POINT = .{};
    if (!c.GetCursorPos(&pt).toBool()) return;
    if (!d.moving) {
        if (@abs(pt.x - d.start.x) < c.GetSystemMetrics(c.SM_CXDRAG) and
            @abs(pt.y - d.start.y) < c.GetSystemMetrics(c.SM_CYDRAG)) return;
        d.moving = true;
        d.focus = c.GetFocus();
        d.preview = Preview.create(surface);
        _ = c.SetFocus(hwnd);
        // Changing the focus can end the drag.
        if (self.drag == null) return;
    }
    if (d.preview) |preview| preview.move(pt);
    self.setTarget(findTarget(surface, pt));
}

fn setTarget(self: *SplitHandle, next: ?Target) void {
    const surface = self.surface orelse return;
    const d = if (self.drag) |*v| v else return;
    if (d.target) |old| {
        if (next) |v| if (v.surface == old.surface and v.side == old.side) return;
        const same = if (next) |v| v.surface == old.surface else false;
        if (!same and isOpen(surface.app, old.surface)) old.surface.drop_overlay.hide();
    }
    d.target = next;
    const target = next orelse return;
    const parent = target.surface.hwnd orelse return;
    var rect: c.RECT = .{};
    _ = c.GetClientRect(parent, &rect);
    const overlay = &target.surface.drop_overlay;
    overlay.background = GetSysColor(COLOR_HIGHLIGHT);
    overlay.setAlpha(77);
    overlay.place(parent, surface.app.instance, half(rect, target.side));
}

fn release(self: *SplitHandle) void {
    const surface = self.surface orelse return;
    const d = self.drag orelse return;
    const app = surface.app;
    var pt: c.POINT = .{};
    _ = c.GetCursorPos(&pt);
    self.endDrag();
    if (d.moving) {
        const window = surface.window;
        if (d.target) |target| {
            if (isOpen(app, target.surface)) window.moveSplit(surface, target.surface, target.side) catch |err|
                log.warn("error moving split err={}", .{err});
        } else if (!overWindow(app, pt)) window.detachSplit(surface, pt) catch |err|
            log.warn("error moving split to a window err={}", .{err});
    }
    self.update(surface);
}

fn endDrag(self: *SplitHandle) void {
    if (self.drag == null) return;
    self.setTarget(null);
    const d = self.drag.?;
    self.drag = null;
    if (d.preview) |preview| _ = c.DestroyWindow(preview.hwnd);
    const hwnd = self.hwnd orelse return;
    if (c.GetCapture() == hwnd) _ = c.ReleaseCapture();
    if (c.GetFocus() == hwnd) {
        const surface = self.surface orelse return;
        _ = c.SetFocus(d.focus orelse surface.hwnd orelse return);
    }
}

/// The terminal below the mouse, except the one that is dragged.
fn findTarget(surface: *Surface, pt: c.POINT) ?Target {
    const app = surface.app;
    const top = TabBar.topUnder(pt, null) orelse return null;
    const window = for (app.windows.items) |v| {
        if (v.hwnd == top) break v;
    } else app.quick.window orelse return null;
    if (window.hwnd != top or window.overview.active) return null;
    if (window.active >= window.tabs.items.len) return null;
    var it = window.tabs.items[window.active].tree.iterator();
    while (it.next()) |entry| {
        if (entry.view == surface) continue;
        const hwnd = entry.view.hwnd orelse continue;
        var rect: c.RECT = .{};
        if (!c.IsWindowVisible(hwnd).toBool() or !c.GetWindowRect(hwnd, &rect).toBool()) continue;
        if (!inside(rect, pt)) continue;
        return .{ .surface = entry.view, .side = sideAt(rect, pt) };
    }
    return null;
}

fn isOpen(app: *App, surface: *const Surface) bool {
    for (app.windows.items) |window| if (window.tabIndex(surface) != null) return true;
    const quick = app.quick.window orelse return false;
    return quick.tabIndex(surface) != null;
}

fn overWindow(app: *App, pt: c.POINT) bool {
    for (app.windows.items) |window| if (covers(window, pt)) return true;
    return covers(app.quick.window orelse return false, pt);
}

fn covers(window: *const Window, pt: c.POINT) bool {
    const hwnd = window.hwnd orelse return false;
    if (!c.IsWindowVisible(hwnd).toBool() or c.IsIconic(hwnd).toBool()) return false;
    var rect: c.RECT = .{};
    return c.GetWindowRect(hwnd, &rect).toBool() and inside(rect, pt);
}

fn inside(rect: c.RECT, pt: c.POINT) bool {
    return pt.x >= rect.left and pt.x < rect.right and pt.y >= rect.top and pt.y < rect.bottom;
}

/// The edge that is closest, relative to the size.
fn sideAt(rect: c.RECT, pt: c.POINT) SplitView.Direction {
    const w: f32 = @floatFromInt(@max(1, rect.right - rect.left));
    const h: f32 = @floatFromInt(@max(1, rect.bottom - rect.top));
    const x = @as(f32, @floatFromInt(pt.x - rect.left)) / w;
    const y = @as(f32, @floatFromInt(pt.y - rect.top)) / h;
    const min = @min(@min(x, 1 - x), @min(y, 1 - y));
    if (min == x) return .left;
    if (min == 1 - x) return .right;
    if (min == y) return .up;
    return .down;
}

fn half(rect: c.RECT, side: SplitView.Direction) c.RECT {
    var result = rect;
    const x = @divTrunc(rect.left + rect.right, 2);
    const y = @divTrunc(rect.top + rect.bottom, 2);
    switch (side) {
        .left => result.right = x,
        .right => result.left = x,
        .up => result.bottom = y,
        .down => result.top = y,
    }
    return result;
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
    const self: *SplitHandle = @ptrFromInt(ptr);
    switch (msg) {
        c.WM_ERASEBKGND => return 1,
        c.WM_SETCURSOR => {
            _ = c.SetCursor(c.LoadCursorW(null, c.IDC_SIZEALL));
            return 1;
        },
        c.WM_MOUSEMOVE => {
            if (self.drag != null) {
                self.dragTo(hwnd);
                return 0;
            }
            if (!self.hovered) {
                self.hovered = true;
                var tme: c.TRACKMOUSEEVENT = .{ .dwFlags = c.TME_LEAVE, .hwndTrack = hwnd };
                _ = c.TrackMouseEvent(&tme);
                if (self.surface) |surface| self.update(surface);
            }
            return 0;
        },
        c.WM_MOUSELEAVE => {
            self.hovered = false;
            if (self.surface) |surface| self.update(surface);
            return 0;
        },
        c.WM_LBUTTONDOWN => {
            self.beginDrag(hwnd);
            return 0;
        },
        c.WM_LBUTTONUP => {
            self.release();
            return 0;
        },
        c.WM_KEYDOWN => if (wparam == c.VK_ESCAPE and self.drag != null) {
            self.endDrag();
            return 0;
        },
        c.WM_CAPTURECHANGED, c.WM_CANCELMODE => self.endDrag(),
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

test "side of a terminal to drop on" {
    const testing = std.testing;
    const rect: c.RECT = .{ .left = 100, .top = 100, .right = 300, .bottom = 200 };
    try testing.expectEqual(SplitView.Direction.left, sideAt(rect, .{ .x = 110, .y = 150 }));
    try testing.expectEqual(SplitView.Direction.right, sideAt(rect, .{ .x = 290, .y = 150 }));
    try testing.expectEqual(SplitView.Direction.up, sideAt(rect, .{ .x = 200, .y = 110 }));
    try testing.expectEqual(SplitView.Direction.down, sideAt(rect, .{ .x = 200, .y = 190 }));
    try testing.expectEqual(@as(i32, 200), half(rect, .right).left);
    try testing.expectEqual(@as(i32, 150), half(rect, .up).bottom);
}
