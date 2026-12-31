//! The tab overview: a picture of every tab in a grid that covers the window,
//! with a search field. The pictures are taken once and don't move.
const TabOverview = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const input = @import("../../input.zig");
const App = @import("App.zig");
const CommandPalette = @import("CommandPalette.zig");
const Overlay = @import("Overlay.zig");
const Search = @import("Search.zig");
const SplitView = @import("SplitView.zig");
const TabBar = @import("TabBar.zig");
const Window = @import("Window.zig");
const c = @import("c.zig");
const clipboard = @import("clipboard.zig");
const edit = @import("edit.zig");
const key = @import("key.zig");

const log = std.log.scoped(.win32);
const scale = Overlay.scale;
const fill = Search.fill;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

// Sizes in device independent pixels.
const card_width = 280;
const card_gap = 24;
const title_height = 28;
const header_height = 56;
const field_width = 280;
const close_size = 20;
const border = 3;

const VK_LEFT: c.WPARAM = 0x25;
const VK_RIGHT: c.WPARAM = 0x27;
const COLOR_HIGHLIGHT: c_int = 13;
pub const HALFTONE: c_int = 4;
const BI_BITFIELDS: c.DWORD = 3;

const capture_timer: c.UINT_PTR = 1;
const capture_timeout_ms = 250;
const capture_budget_ms = 100;

/// A BITMAPINFOHEADER and the masks for RGBA.
pub const BITMAPINFO = extern struct {
    biSize: c.DWORD = 40,
    biWidth: i32,
    /// Positive for a picture with the bottom row first.
    biHeight: i32,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: c.DWORD = BI_BITFIELDS,
    biSizeImage: c.DWORD = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: c.DWORD = 0,
    biClrImportant: c.DWORD = 0,
    masks: [3]c.DWORD = .{ 0x000000FF, 0x0000FF00, 0x00FF0000 },
};

pub extern "gdi32" fn StretchDIBits(
    hdc: c.HDC,
    x: c_int,
    y: c_int,
    w: c_int,
    h: c_int,
    sx: c_int,
    sy: c_int,
    sw: c_int,
    sh: c_int,
    bits: [*]const u8,
    info: *const BITMAPINFO,
    usage: c.UINT,
    rop: c.DWORD,
) callconv(.winapi) c_int;
extern "user32" fn GetSysColor(index: c_int) callconv(.winapi) c.COLORREF;
pub extern "gdi32" fn SetStretchBltMode(hdc: c.HDC, mode: c_int) callconv(.winapi) c_int;
extern "gdi32" fn StretchBlt(
    dst: c.HDC,
    x: c_int,
    y: c_int,
    w: c_int,
    h: c_int,
    src: c.HDC,
    sx: c_int,
    sy: c_int,
    sw: c_int,
    sh: c_int,
    rop: c.DWORD,
) callconv(.winapi) c.BOOL;

/// A picture of a tab.
const Shot = struct {
    tab: u64,
    bitmap: c.HBITMAP,
    width: i32,
    height: i32,
};

const Hit = union(enum) {
    tab: usize,
    close: usize,
    new,
};

window: ?*Window = null,
hwnd: ?c.HWND = null,
field: ?c.HWND = null,
font: ?c.HFONT = null,
brush: ?c.HBRUSH = null,
active: bool = false,

shots: std.ArrayList(Shot) = .empty,
/// Ids of the tabs that match the query, in the order of the tab bar.
matches: std.ArrayList(u64) = .empty,
selected: usize = 0,
/// The active tab at the last layout, to select another once it is active.
last_active: ?u64 = null,
hover: ?Hit = null,
/// What the mouse button went down on.
pressed: ?Hit = null,
top: i32 = 0,

pub fn deinit(self: *TabOverview, alloc: Allocator) void {
    self.active = false;
    self.clearShots();
    self.shots.deinit(alloc);
    self.shots = .empty;
    self.matches.deinit(alloc);
    self.matches = .empty;
    if (self.hwnd) |hwnd| {
        self.hwnd = null;
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
    }
    if (self.font) |v| _ = c.DeleteObject(v);
    if (self.brush) |v| _ = c.DeleteObject(v);
    self.font = null;
    self.brush = null;
}

fn clearShots(self: *TabOverview) void {
    for (self.shots.items) |shot| _ = c.DeleteObject(shot.bitmap);
    self.shots.clearRetainingCapacity();
}

pub fn toggle(self: *TabOverview, window: *Window) bool {
    if (window.quick) return false;
    if (self.active) {
        self.close();
        return true;
    }
    self.open(window) catch |err| {
        log.warn("error opening tab overview err={}", .{err});
        self.close();
        return false;
    };
    return true;
}

fn open(self: *TabOverview, window: *Window) !void {
    const parent = window.hwnd orelse return error.WindowNotCreated;
    const alloc = window.app.core_app.alloc;
    self.window = window;
    const hwnd = self.hwnd orelse create: {
        const hwnd = c.CreateWindowExW(
            // Layered so that it is opaque over a transparent window.
            c.WS_EX_LAYERED,
            App.overview_class_name,
            null,
            c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
            0,
            0,
            0,
            0,
            parent,
            null,
            window.app.instance,
            self,
        ) orelse return error.CreateWindowFailed;
        errdefer {
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            _ = c.DestroyWindow(hwnd);
        }
        _ = c.SetLayeredWindowAttributes(hwnd, 0, 255, c.LWA_ALPHA);
        const field = edit.create(hwnd, window.app.instance) orelse return error.CreateWindowFailed;
        edit.setCue(field, L("Search Tabs"));
        self.field = field;
        self.hwnd = hwnd;
        break :create hwnd;
    };
    const field = self.field.?;
    window.palette.close();

    self.clearShots();
    self.captureMissing(capture_budget_ms);
    self.top = 0;
    self.hover = null;
    self.pressed = null;
    try edit.setText(alloc, field, "");
    try self.filter();
    self.last_active = null;
    self.selectActive();

    // From here on the layout hides the terminals and places us.
    self.active = true;
    window.relayout();
    _ = c.ShowWindow(hwnd, c.SW_SHOWNA);
    _ = c.SetFocus(field);
}

pub fn close(self: *TabOverview) void {
    if (!self.active) return;
    self.active = false;
    self.clearShots();
    if (self.hwnd) |hwnd| _ = c.KillTimer(hwnd, capture_timer);
    const window = self.window orelse return;
    window.relayout();
    if (self.field) |field| if (c.GetFocus() == field) window.focusActive();
    if (self.hwnd) |hwnd| _ = c.ShowWindow(hwnd, c.SW_HIDE);
}

/// Request a repaint, for example after a title changed.
pub fn refresh(self: *TabOverview) void {
    if (!self.active) return;
    if (self.hwnd) |hwnd| _ = c.InvalidateRect(hwnd, null, .FALSE);
}

/// Follow the size and the tabs of the window.
pub fn sync(self: *TabOverview) void {
    if (!self.active) return;
    const window = self.window orelse return;
    const hwnd = self.hwnd orelse return;
    var client: c.RECT = .{};
    _ = c.GetClientRect(window.hwnd orelse return, &client);
    const HWND_TOP: ?c.HWND = null;
    _ = c.SetWindowPos(hwnd, HWND_TOP, 0, 0, client.right, client.bottom, c.SWP_NOACTIVATE);

    const dpi = c.GetDpiForWindow(hwnd);
    if (self.font) |v| _ = c.DeleteObject(v);
    self.font = Overlay.createFont(dpi);
    if (self.field) |field| {
        if (self.font) |font| edit.setFont(field, font);
        const f = fieldRect(client, dpi);
        const pad = scale(8, dpi);
        const h = scale(18, dpi);
        _ = c.MoveWindow(
            field,
            f.left + pad,
            @divTrunc(f.top + f.bottom - h, 2),
            @max(0, f.right - f.left - 2 * pad),
            h,
            .TRUE,
        );
    }
    self.filter() catch |err| log.warn("error updating tab overview err={}", .{err});
    self.selectActive();
    self.reveal();
    // From the timer, so that the layout is finished by then.
    for (window.tabs.items) |tab| if (!self.hasShot(tab.id)) {
        _ = c.SetTimer(hwnd, capture_timer, 10, null);
        break;
    };
}

fn filter(self: *TabOverview) !void {
    const window = self.window orelse return;
    const alloc = window.app.core_app.alloc;
    const raw = try edit.text(alloc, self.field orelse return);
    defer alloc.free(raw);
    const query = std.mem.trim(u8, raw, " \t\r\n");
    const current: ?u64 = if (self.selected < self.matches.items.len) self.matches.items[self.selected] else null;
    self.matches.clearRetainingCapacity();
    for (window.tabs.items, 0..) |tab, i| {
        if (query.len > 0 and !CommandPalette.matchesText(window.tabTitle(i), query)) continue;
        try self.matches.append(alloc, tab.id);
    }
    self.selected = @min(self.selected, self.matches.items.len -| 1);
    if (current) |id| self.select(id);
    self.hover = null;
    self.reveal();
    self.refresh();
}

fn selectActive(self: *TabOverview) void {
    const window = self.window orelse return;
    if (window.active >= window.tabs.items.len) return;
    const id = window.tabs.items[window.active].id;
    if (self.last_active == id) return;
    self.last_active = id;
    self.select(id);
}

fn select(self: *TabOverview, id: u64) void {
    self.selected = std.mem.indexOfScalar(u64, self.matches.items, id) orelse return;
}

/// Take the pictures that are missing. The first ones are taken at once and
/// the rest one at a time from a timer, so that many tabs don't delay it.
fn captureMissing(self: *TabOverview, budget_ms: u64) void {
    const window = self.window orelse return;
    const hwnd = self.hwnd orelse return;
    const start = c.GetTickCount64();
    for (window.tabs.items) |*tab| {
        if (self.hasShot(tab.id)) continue;
        if (c.GetTickCount64() - start >= budget_ms) {
            _ = c.SetTimer(hwnd, capture_timer, 10, null);
            return;
        }
        // Without a size, for example while minimized, the next layout tries.
        if (!self.capture(window, tab)) break;
        self.refresh();
    }
    _ = c.KillTimer(hwnd, capture_timer);
}

fn hasShot(self: *const TabOverview, id: u64) bool {
    for (self.shots.items) |shot| if (shot.tab == id) return true;
    return false;
}

/// Take a picture of a tab. A tab whose terminal didn't draw in time stays
/// empty there. Returns false if it can't be taken now.
fn capture(self: *TabOverview, window: *Window, tab: *const Window.Tab) bool {
    const alloc = window.app.core_app.alloc;
    const parent = window.hwnd orelse return false;
    const content = window.contentRect(window.tabs.items.len);
    const full_w = content.right - content.left;
    const full_h = content.bottom - content.top;
    if (full_w <= 0 or full_h <= 0) return false;
    const w = @min(full_w, scale(card_width, c.GetDpiForWindow(parent)));
    const h = @max(1, ratio(full_h, w, full_w));

    const screen = c.GetDC(null) orelse return false;
    defer _ = c.ReleaseDC(null, screen);
    const dst = c.CreateCompatibleDC(screen) orelse return false;
    defer _ = c.DeleteDC(dst);
    const bitmap = c.CreateCompatibleBitmap(screen, w, h) orelse return false;
    {
        const old = c.SelectObject(dst, bitmap);
        defer if (old) |v| {
            _ = c.SelectObject(dst, v);
        };
        _ = SetStretchBltMode(dst, HALFTONE);
        const bg = window.app.config.background;
        fill(dst, .{ .left = 0, .top = 0, .right = w, .bottom = h }, Window.Chrome.colorRef(bg));

        var view: SplitView = .{};
        defer view.deinit(alloc);
        view.compute(alloc, &tab.tree, content, SplitView.gap(c.GetDpiForWindow(parent))) catch {};
        for (view.leaves.items) |leaf| leaf.surface.requestPicture();
        for (view.leaves.items) |leaf| {
            const picture = leaf.surface.takePicture(capture_timeout_ms) orelse continue;
            defer leaf.surface.freePicture(picture);
            const child = leaf.surface.hwnd orelse continue;
            var rect: c.RECT = .{};
            if (!c.GetWindowRect(child, &rect).toBool()) continue;
            var pos: c.POINT = .{ .x = rect.left, .y = rect.top };
            _ = c.ScreenToClient(parent, &pos);

            blend(picture.pixels, .{ bg.r, bg.g, bg.b });
            if (leaf.surface.dimmed) {
                const config = &window.app.config;
                const color = config.@"unfocused-split-fill" orelse bg;
                dim(picture.pixels, .{ color.r, color.g, color.b }, @floatCast(config.@"unfocused-split-opacity"));
            }
            const info: BITMAPINFO = .{
                .biWidth = @intCast(picture.width),
                .biHeight = @intCast(picture.height),
            };
            _ = StretchDIBits(
                dst,
                ratio(pos.x - content.left, w, full_w),
                ratio(pos.y - content.top, h, full_h),
                ratio(rect.right - rect.left, w, full_w),
                ratio(rect.bottom - rect.top, h, full_h),
                0,
                0,
                info.biWidth,
                info.biHeight,
                picture.pixels.ptr,
                &info,
                0,
                c.SRCCOPY,
            );
        }
    }
    self.shots.append(alloc, .{ .tab = tab.id, .bitmap = bitmap, .width = w, .height = h }) catch {
        _ = c.DeleteObject(bitmap);
        return false;
    };
    return true;
}

/// Cover opaque pixels like the overlay of an unfocused split does.
fn dim(pixels: []u8, color: [3]u8, opacity: f32) void {
    const keep: u32 = @intFromFloat(@round(std.math.clamp(opacity, 0, 1) * 255));
    for (pixels, 0..) |*v, i| {
        if (i % 4 == 3) continue;
        v.* = @intCast((v.* * keep + color[i % 4] * (255 - keep) + 127) / 255);
    }
}

/// Put premultiplied pixels on an opaque background.
pub fn blend(pixels: []u8, bg: [3]u8) void {
    var i: usize = 0;
    while (i + 4 <= pixels.len) : (i += 4) {
        const rest: u32 = 255 - @as(u32, pixels[i + 3]);
        if (rest == 0) continue;
        for (0..3) |n| {
            const v = pixels[i + n] + (bg[n] * rest + 127) / 255;
            pixels[i + n] = @intCast(@min(v, 255));
        }
        pixels[i + 3] = 255;
    }
}

fn ratio(v: i32, to: i32, from: i32) i32 {
    return @intCast(@divTrunc(@as(i64, v) * to, from));
}

fn fieldRect(client: c.RECT, dpi: c.UINT) c.RECT {
    const w = @min(scale(field_width, dpi), @max(0, client.right - scale(120, dpi)));
    const h = scale(30, dpi);
    const left = @divTrunc(client.right - w, 2);
    const top = @divTrunc(scale(header_height, dpi) - h, 2);
    return .{ .left = left, .top = top, .right = left + w, .bottom = top + h };
}

const Grid = struct {
    client: c.RECT,
    dpi: c.UINT,
    columns: usize,
    count: usize,
    left: i32,
    card: i32,
    picture: i32,
    top: i32,

    fn init(client: c.RECT, dpi: c.UINT, content: c.RECT, count: usize, top: i32) Grid {
        const gap = scale(card_gap, dpi);
        const card = @min(scale(card_width, dpi), @max(1, client.right - 2 * gap));
        const fit: usize = @intCast(@max(1, @divTrunc(client.right - gap, card + gap)));
        const columns = @max(1, @min(fit, count));
        const n: i32 = @intCast(columns);
        const w = content.right - content.left;
        const h = content.bottom - content.top;
        return .{
            .client = client,
            .dpi = dpi,
            .columns = columns,
            .count = count,
            .left = @divTrunc(client.right - (n * card + (n - 1) * gap), 2),
            .card = card,
            .picture = if (w > 0 and h > 0) @max(1, ratio(card, h, w)) else 1,
            .top = top,
        };
    }

    fn rowHeight(self: Grid) i32 {
        return self.picture + scale(title_height + card_gap, self.dpi);
    }

    /// How far the grid can scroll.
    fn range(self: Grid) i32 {
        const rows: i32 = @intCast(std.math.divCeil(usize, self.count, self.columns) catch 0);
        const height = scale(header_height + card_gap, self.dpi) + rows * self.rowHeight();
        return @max(0, height - self.client.bottom);
    }

    fn cell(self: Grid, i: usize) c.RECT {
        const col: i32 = @intCast(i % self.columns);
        const row: i32 = @intCast(i / self.columns);
        const left = self.left + col * (self.card + scale(card_gap, self.dpi));
        const y = scale(header_height + 8, self.dpi) + row * self.rowHeight() - self.top;
        return .{ .left = left, .top = y, .right = left + self.card, .bottom = y + self.picture };
    }

    fn closeButton(self: Grid, i: usize) c.RECT {
        const r = self.cell(i);
        const inset = scale(6, self.dpi);
        const size = scale(close_size, self.dpi);
        return .{
            .left = r.left + inset,
            .top = r.top + inset,
            .right = r.left + inset + size,
            .bottom = r.top + inset + size,
        };
    }

    fn newButton(self: Grid) c.RECT {
        const size = scale(30, self.dpi);
        const y = @divTrunc(scale(header_height, self.dpi) - size, 2);
        const right = self.client.right - scale(16, self.dpi);
        return .{ .left = right - size, .top = y, .right = right, .bottom = y + size };
    }

    fn hit(self: Grid, x: i32, y: i32) ?Hit {
        if (TabBar.contains(self.newButton(), x, y)) return .new;
        if (y < scale(header_height, self.dpi)) return null;
        for (0..self.count) |i| {
            if (TabBar.contains(self.closeButton(i), x, y)) return .{ .close = i };
            var r = self.cell(i);
            r.bottom += scale(title_height, self.dpi);
            if (TabBar.contains(r, x, y)) return .{ .tab = i };
        }
        return null;
    }
};

fn grid(self: *const TabOverview) ?Grid {
    const window = self.window orelse return null;
    const hwnd = self.hwnd orelse return null;
    var client: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &client);
    const content = window.contentRect(window.tabs.items.len);
    return .init(client, c.GetDpiForWindow(hwnd), content, self.matches.items.len, self.top);
}

/// Scroll so that the selected tab is visible.
fn reveal(self: *TabOverview) void {
    const g = self.grid() orelse return;
    if (self.matches.items.len > 0) {
        const r = g.cell(self.selected);
        const above = scale(header_height + 8, g.dpi) - r.top;
        const below = r.bottom + scale(title_height + 8, g.dpi) - g.client.bottom;
        if (above > 0) self.top -= above else if (below > 0) self.top += below;
    }
    self.top = std.math.clamp(self.top, 0, g.range());
}

fn paint(self: *TabOverview, hwnd: c.HWND) void {
    var ps: c.PAINTSTRUCT = .{};
    const screen = c.BeginPaint(hwnd, &ps) orelse return;
    defer _ = c.EndPaint(hwnd, &ps);
    var rect: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &rect);
    if (rect.right <= 0 or rect.bottom <= 0) return;

    const hdc = c.CreateCompatibleDC(screen) orelse return;
    defer _ = c.DeleteDC(hdc);
    const bitmap = c.CreateCompatibleBitmap(screen, rect.right, rect.bottom) orelse return;
    defer _ = c.DeleteObject(bitmap);
    const old_bitmap = c.SelectObject(hdc, bitmap);
    defer if (old_bitmap) |v| {
        _ = c.SelectObject(hdc, v);
    };
    self.draw(hdc, rect);

    _ = c.BitBlt(screen, 0, 0, rect.right, rect.bottom, hdc, 0, 0, c.SRCCOPY);
}

fn draw(self: *TabOverview, hdc: c.HDC, rect: c.RECT) void {
    const window = self.window orelse return;
    const palette: TabBar.Palette = .init(&window.app.config);
    const g = self.grid() orelse return;
    fill(hdc, rect, palette.bar);
    _ = c.SetBkMode(hdc, c.TRANSPARENT);
    const old_font = if (self.font) |f| c.SelectObject(hdc, f) else null;
    defer if (old_font) |v| {
        _ = c.SelectObject(hdc, v);
    };

    for (self.matches.items, 0..) |id, i| {
        const r = g.cell(i);
        if (r.top >= rect.bottom or r.bottom + scale(title_height, g.dpi) < 0) continue;
        self.drawTab(hdc, palette, g, i, id, r);
    }

    // The header covers tabs that scrolled under it.
    fill(hdc, .{ .left = 0, .top = 0, .right = rect.right, .bottom = scale(header_height, g.dpi) }, palette.bar);
    fill(hdc, fieldRect(rect, g.dpi), palette.active);
    const new = g.newButton();
    const over_new = if (self.hover) |h| h == .new else false;
    if (over_new) fill(hdc, new, palette.hover);
    TabBar.cross(hdc, new, if (over_new) palette.text else palette.text_inactive, scale(12, g.dpi), true);
}

fn drawTab(
    self: *TabOverview,
    hdc: c.HDC,
    palette: TabBar.Palette,
    g: Grid,
    i: usize,
    id: u64,
    r: c.RECT,
) void {
    const window = self.window orelse return;
    const alloc = window.app.core_app.alloc;
    const index = window.tabById(id) orelse return;

    const b = scale(border, g.dpi);
    fill(hdc, .{
        .left = r.left - b,
        .top = r.top - b,
        .right = r.right + b,
        .bottom = r.bottom + b,
    }, if (i == self.selected) GetSysColor(COLOR_HIGHLIGHT) else palette.separator);
    fill(hdc, r, palette.active);

    for (self.shots.items) |shot| {
        if (shot.tab != id) continue;
        const mem = c.CreateCompatibleDC(hdc) orelse break;
        defer _ = c.DeleteDC(mem);
        const old = c.SelectObject(mem, shot.bitmap);
        defer if (old) |v| {
            _ = c.SelectObject(mem, v);
        };
        _ = SetStretchBltMode(hdc, HALFTONE);
        _ = StretchBlt(
            hdc,
            r.left,
            r.top,
            r.right - r.left,
            r.bottom - r.top,
            mem,
            0,
            0,
            shot.width,
            shot.height,
            c.SRCCOPY,
        );
        break;
    }

    var title: c.RECT = .{
        .left = r.left,
        .top = r.bottom + b,
        .right = r.right,
        .bottom = r.bottom + scale(title_height, g.dpi),
    };
    _ = c.SetTextColor(hdc, if (index == window.active) palette.text else palette.text_inactive);
    if (clipboard.utf16FromUtf8(alloc, window.tabTitle(index))) |wide| {
        defer alloc.free(wide);
        _ = c.DrawTextW(
            hdc,
            wide.ptr,
            @intCast(wide.len),
            &title,
            c.DT_SINGLELINE | c.DT_CENTER | c.DT_VCENTER | c.DT_NOPREFIX | c.DT_END_ELLIPSIS,
        );
    } else |_| {}

    const over_close = if (self.hover) |h| std.meta.eql(h, Hit{ .close = i }) else false;
    const hovered = over_close or if (self.hover) |h| std.meta.eql(h, Hit{ .tab = i }) else false;
    if (!hovered) return;
    const button = g.closeButton(i);
    fill(hdc, button, if (over_close) palette.separator else palette.bar);
    TabBar.cross(hdc, button, palette.text, scale(8, g.dpi), false);
}

fn hitAt(self: *const TabOverview, lparam: c.LPARAM) ?Hit {
    const g = self.grid() orelse return null;
    return g.hit(
        @as(i16, @bitCast(c.loword(lparam))),
        @as(i16, @bitCast(c.hiword(lparam))),
    );
}

fn setHover(self: *TabOverview, hit: ?Hit) void {
    if (std.meta.eql(self.hover, hit)) return;
    self.hover = hit;
    self.refresh();
}

/// This may destroy the window and us with it.
fn click(self: *TabOverview, hit: Hit) void {
    const window = self.window orelse return;
    switch (hit) {
        .tab => |i| self.choose(i),
        .close => |i| {
            if (i >= self.matches.items.len) return;
            window.closeTabAt(window.tabById(self.matches.items[i]) orelse return);
        },
        .new => window.newTab(null),
    }
}

fn choose(self: *TabOverview, i: usize) void {
    if (i >= self.matches.items.len) return;
    const window = self.window orelse return;
    const index = window.tabById(self.matches.items[i]);
    self.close();
    if (index) |v| window.selectTab(v);
}

/// Handle a key from the search field. Returns whether it was used.
fn keyDown(self: *TabOverview, vk: c.WPARAM) bool {
    const window = self.window orelse return false;
    const count = self.matches.items.len;
    const columns = if (self.grid()) |g| g.columns else 1;
    switch (vk) {
        c.VK_ESCAPE => self.close(),
        c.VK_RETURN => self.choose(self.selected),
        c.VK_UP => if (self.selected >= columns) self.moveTo(self.selected - columns),
        c.VK_DOWN => if (self.selected + columns < count) self.moveTo(self.selected + columns),
        VK_LEFT, VK_RIGHT => {
            // With text in the field these move its caret.
            const alloc = window.app.core_app.alloc;
            const text = edit.text(alloc, self.field orelse return false) catch return false;
            defer alloc.free(text);
            if (text.len > 0) return false;
            if (vk == VK_LEFT) {
                if (self.selected > 0) self.moveTo(self.selected - 1);
            } else if (self.selected + 1 < count) {
                self.moveTo(self.selected + 1);
            }
        },
        else => return self.shortcut(vk),
    }
    return true;
}

/// The shortcuts for this overview and for a new tab work in here too.
fn shortcut(self: *TabOverview, vk: c.WPARAM) bool {
    const window = self.window orelse return false;
    var buf: [32]u8 = undefined;
    const event = key.translate(c.WM_KEYDOWN, vk, 0, c.GetKeyboardLayout(0), &buf) orelse return false;
    if (!event.mods.ctrl and !event.mods.alt and !event.mods.super) return false;
    const entry = window.app.config.keybind.set.getEvent(event) orelse return false;
    const leaf: input.Binding.Set.Leaf = switch (entry.value_ptr.*) {
        .leaf => |v| v,
        else => return false,
    };
    switch (leaf.action) {
        .toggle_tab_overview => self.close(),
        .new_tab => window.newTab(null),
        else => return false,
    }
    return true;
}

fn moveTo(self: *TabOverview, i: usize) void {
    self.selected = i;
    self.reveal();
    self.refresh();
}

fn scroll(self: *TabOverview, wparam: c.WPARAM) void {
    const g = self.grid() orelse return;
    const delta: i32 = @as(i16, @bitCast(c.hiword(@bitCast(wparam))));
    self.top = std.math.clamp(self.top - @divTrunc(delta * scale(90, g.dpi), 120), 0, g.range());
    self.refresh();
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
    const self: *TabOverview = @ptrFromInt(ptr);

    switch (msg) {
        c.WM_PAINT => {
            self.paint(hwnd);
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_TIMER => {
            if (wparam == capture_timer) self.captureMissing(1);
            return 0;
        },
        c.WM_NCDESTROY => {
            // The window is being destroyed and takes us with it.
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            self.hwnd = null;
            self.field = null;
            self.active = false;
        },
        c.WM_MOUSEMOVE => {
            self.setHover(self.hitAt(lparam));
            return 0;
        },
        c.WM_LBUTTONDOWN => {
            self.pressed = self.hitAt(lparam);
            if (self.field) |field| _ = c.SetFocus(field);
            return 0;
        },
        c.WM_LBUTTONUP => {
            const pressed = self.pressed orelse return 0;
            self.pressed = null;
            const hit = self.hitAt(lparam) orelse return 0;
            if (std.meta.eql(pressed, hit)) self.click(hit);
            return 0;
        },
        c.WM_RBUTTONDOWN, c.WM_RBUTTONUP => return 0,
        c.WM_MOUSEWHEEL => {
            self.scroll(wparam);
            return 0;
        },
        edit.WM_GHOSTTY_EDIT_KEY => return @intFromBool(self.keyDown(wparam)),
        edit.WM_COMMAND => if (c.hiword(@bitCast(wparam)) == edit.EN_CHANGE) {
            if (self.active) self.filter() catch |err| {
                log.warn("error filtering tabs err={}", .{err});
            };
            return 0;
        },
        edit.WM_CTLCOLOREDIT => {
            const window = self.window orelse return 0;
            const palette: TabBar.Palette = .init(&window.app.config);
            const hdc: c.HDC = @ptrFromInt(wparam);
            _ = c.SetBkColor(hdc, palette.active);
            _ = c.SetTextColor(hdc, palette.text);
            const brush = c.CreateSolidBrush(palette.active) orelse return 0;
            if (self.brush) |v| _ = c.DeleteObject(v);
            self.brush = brush;
            return @bitCast(@intFromPtr(brush));
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

test "tab overview grid" {
    const testing = std.testing;
    const client: c.RECT = .{ .left = 0, .top = 0, .right = 1000, .bottom = 600 };
    const g: Grid = .init(client, 96, client, 5, 0);
    try testing.expectEqual(@as(usize, 3), g.columns);
    try testing.expectEqual(@as(i32, 168), g.picture);
    try testing.expectEqual(g.cell(0).left, g.cell(3).left);
    try testing.expectEqual(g.cell(0).top + g.rowHeight(), g.cell(3).top);
    const r = g.cell(4);
    try testing.expectEqual(Hit{ .tab = 4 }, g.hit(r.right - 1, r.bottom - 1).?);
    try testing.expectEqual(Hit{ .close = 0 }, g.hit(g.closeButton(0).left, g.closeButton(0).top).?);
    try testing.expect(g.hit(1, 300) == null);
}

test "tab overview dims unfocused splits" {
    var pixels = [_]u8{ 200, 100, 0, 255 };
    dim(&pixels, .{ 0, 100, 200 }, 1);
    try std.testing.expectEqualSlices(u8, &.{ 200, 100, 0, 255 }, &pixels);
    dim(&pixels, .{ 0, 100, 200 }, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0, 100, 200, 255 }, &pixels);
}

test "tab overview blends transparent pixels" {
    const testing = std.testing;
    var pixels = [_]u8{ 10, 20, 30, 255, 0, 0, 0, 0, 50, 50, 50, 128 };
    blend(&pixels, .{ 100, 100, 100 });
    try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255, 100, 100, 100, 255, 100, 100, 100, 255 }, &pixels);
}
