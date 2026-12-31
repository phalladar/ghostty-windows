//! The context menu of a tab and the colors that can be given to tabs.
const std = @import("std");
const App = @import("App.zig");
const Window = @import("Window.zig");
const c = @import("c.zig");

const log = std.log.scoped(.win32);
const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// The same colors as on macOS.
pub const Color = enum(u8) {
    none,
    blue,
    purple,
    pink,
    red,
    orange,
    yellow,
    green,
    teal,
    graphite,

    fn rgb(self: Color) ?[3]u8 {
        return switch (self) {
            .none => null,
            .blue => .{ 0x00, 0x7A, 0xFF },
            .purple => .{ 0xAF, 0x52, 0xDE },
            .pink => .{ 0xFF, 0x2D, 0x55 },
            .red => .{ 0xFF, 0x3B, 0x30 },
            .orange => .{ 0xFF, 0x95, 0x00 },
            .yellow => .{ 0xFF, 0xCC, 0x00 },
            .green => .{ 0x34, 0xC7, 0x59 },
            .teal => .{ 0x00, 0xC7, 0xBE },
            .graphite => .{ 0x8E, 0x8E, 0x93 },
        };
    }

    fn label(self: Color) c.LPCWSTR {
        return switch (self) {
            .none => L("None"),
            .blue => L("Blue"),
            .purple => L("Purple"),
            .pink => L("Pink"),
            .red => L("Red"),
            .orange => L("Orange"),
            .yellow => L("Yellow"),
            .green => L("Green"),
            .teal => L("Teal"),
            .graphite => L("Graphite"),
        };
    }

    /// Draw a circle on a background of one color.
    pub fn dot(self: Color, hdc: c.HDC, left: i32, top: i32, size: i32, background: c.COLORREF) void {
        const color = self.rgb() orelse return;
        var y: i32 = 0;
        while (y < size) : (y += 1) {
            var x: i32 = 0;
            while (x < size) : (x += 1) {
                const alpha = coverage(x, y, size);
                if (alpha == 0) continue;
                var result: c.COLORREF = 0;
                for (color, 0..) |v, i| {
                    const shift: u5 = @intCast(i * 8);
                    const below = (background >> shift) & 0xFF;
                    result |= ((v * alpha + below * (255 - alpha) + 127) / 255) << shift;
                }
                _ = SetPixelV(hdc, left + x, top + y, result);
            }
        }
    }

    fn bitmap(self: Color, size: i32) ?c.HBITMAP {
        const color = self.rgb() orelse return null;
        const info: BITMAPINFOHEADER = .{ .biWidth = size, .biHeight = -size };
        var bits: ?[*]u8 = null;
        const result = CreateDIBSection(null, &info, 0, &bits, null, 0) orelse return null;
        const pixels = bits orelse {
            _ = c.DeleteObject(result);
            return null;
        };
        const n: usize = @intCast(size);
        for (0..n) |y| for (0..n) |x| {
            const alpha = coverage(@intCast(x), @intCast(y), size);
            const pixel = pixels[(y * n + x) * 4 ..][0..4];
            // Blue, green and red with premultiplied alpha.
            for (0..3) |i| pixel[i] = @intCast((color[2 - i] * alpha + 127) / 255);
            pixel[3] = @intCast(alpha);
        };
        return result;
    }
};

/// How much of a pixel is in a circle that fills a square, up to 255.
pub fn coverage(x: i32, y: i32, size: i32) u32 {
    const samples = 4;
    const radius = size * samples;
    var inside: u32 = 0;
    for (0..samples) |sy| for (0..samples) |sx| {
        // In units of an eighth of a pixel, from the center.
        const dx = (x * samples + @as(i32, @intCast(sx))) * 2 + 1 - radius;
        const dy = (y * samples + @as(i32, @intCast(sy))) * 2 + 1 - radius;
        if (dx * dx + dy * dy <= radius * radius) inside += 1;
    };
    return inside * 255 / (samples * samples);
}

const Item = enum(u16) {
    close = 1,
    close_others,
    close_right,
    detach,
    overview,
    rename,
};

/// Added to a color for its menu id.
const first_color = 100;

const MF_GRAYED: c.UINT = 0x1;
const MF_POPUP: c.UINT = 0x10;
const MIIM_BITMAP: c.UINT = 0x80;

const MENUITEMINFOW = extern struct {
    cbSize: c.UINT = @sizeOf(MENUITEMINFOW),
    fMask: c.UINT = 0,
    fType: c.UINT = 0,
    fState: c.UINT = 0,
    wID: c.UINT = 0,
    hSubMenu: ?c.HMENU = null,
    hbmpChecked: ?c.HBITMAP = null,
    hbmpUnchecked: ?c.HBITMAP = null,
    dwItemData: usize = 0,
    dwTypeData: ?[*:0]u16 = null,
    cch: c.UINT = 0,
    hbmpItem: ?c.HBITMAP = null,
};

pub const BITMAPINFOHEADER = extern struct {
    biSize: c.DWORD = 40,
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: c.DWORD = 0,
    biSizeImage: c.DWORD = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: c.DWORD = 0,
    biClrImportant: c.DWORD = 0,
};

extern "user32" fn SetMenuItemInfoW(menu: c.HMENU, item: c.UINT, by_position: c.BOOL, info: *const MENUITEMINFOW) callconv(.winapi) c.BOOL;
extern "gdi32" fn SetPixelV(hdc: c.HDC, x: c_int, y: c_int, color: c.COLORREF) callconv(.winapi) c.BOOL;
pub extern "gdi32" fn CreateDIBSection(
    hdc: ?c.HDC,
    info: *const BITMAPINFOHEADER,
    usage: c.UINT,
    bits: *?[*]u8,
    section: ?*anyopaque,
    offset: c.DWORD,
) callconv(.winapi) ?c.HBITMAP;

/// Show the menu of a tab at the mouse and do what is picked.
pub fn show(window: *Window, index: usize) void {
    if (index >= window.tabs.items.len) return;
    const hwnd = window.hwnd orelse return;
    const app = window.app;
    const id = window.tabs.items[index].id;
    const count = window.tabs.items.len;

    const menu = c.CreatePopupMenu() orelse return;
    defer _ = c.DestroyMenu(menu);
    const others: c.UINT = if (count > 1) 0 else MF_GRAYED;
    const right: c.UINT = if (index + 1 < count) 0 else MF_GRAYED;
    append(menu, .close, L("Close Tab"), 0);
    append(menu, .close_others, L("Close Other Tabs"), others);
    append(menu, .close_right, L("Close Tabs to the Right"), right);
    append(menu, .detach, L("Move Tab to New Window"), others);
    append(menu, .overview, L("Show All Tabs"), 0);
    _ = c.AppendMenuW(menu, c.MF_SEPARATOR, 0, null);
    append(menu, .rename, L("Rename Tab..."), 0);

    const colors = std.enums.values(Color);
    var bitmaps: [colors.len]?c.HBITMAP = @splat(null);
    defer for (bitmaps) |v| if (v) |bitmap| {
        _ = c.DeleteObject(bitmap);
    };
    if (c.CreatePopupMenu()) |submenu| {
        const dpi: i32 = @intCast(c.GetDpiForWindow(hwnd));
        const size = @divTrunc(14 * dpi, 96);
        for (colors, &bitmaps) |color, *bitmap| {
            const item: c.UINT = first_color + @as(c.UINT, @backingInt(color));
            const checked: c.UINT = if (window.tabs.items[index].color == color) c.MF_CHECKED else 0;
            _ = c.AppendMenuW(submenu, c.MF_STRING | checked, item, color.label());
            bitmap.* = color.bitmap(size) orelse continue;
            const info: MENUITEMINFOW = .{ .fMask = MIIM_BITMAP, .hbmpItem = bitmap.* };
            _ = SetMenuItemInfoW(submenu, item, .FALSE, &info);
        }
        // The menu owns the submenu once it is added.
        if (!c.AppendMenuW(menu, c.MF_STRING | MF_POPUP, @intFromPtr(submenu), L("Tab Color")).toBool())
            _ = c.DestroyMenu(submenu);
    }

    var pt: c.POINT = .{ .x = 0, .y = 0 };
    _ = c.GetCursorPos(&pt);
    const picked = c.TrackPopupMenu(menu, c.TPM_RIGHTBUTTON | c.TPM_RETURNCMD, pt.x, pt.y, 0, hwnd, null);
    if (picked <= 0) return;

    // The menu runs a message loop, so the tab may be gone.
    if (std.mem.indexOfScalar(*Window, app.windows.items, window) == null) return;
    const now = window.tabById(id) orelse return;
    if (picked >= first_color) {
        const color = std.enums.fromInt(Color, @as(u8, @intCast(picked - first_color))) orelse return;
        window.tabs.items[now].color = color;
        window.tab_bar.invalidate();
        return;
    }
    const surface = window.tabs.items[now].focused;
    switch (std.enums.fromInt(Item, @as(u16, @intCast(picked))) orelse return) {
        .close => window.closeTabAt(now),
        .close_others => window.closeTabs(surface, .other),
        .close_right => window.closeTabs(surface, .right),
        .detach => _ = window.moveTabToNewWindow(surface),
        .overview => perform(surface, .toggle_tab_overview),
        .rename => perform(surface, .prompt_tab_title),
    }
}

fn append(menu: c.HMENU, item: Item, text: c.LPCWSTR, flags: c.UINT) void {
    _ = c.AppendMenuW(menu, c.MF_STRING | flags, @backingInt(item), text);
}

fn perform(surface: anytype, action: @import("../../input.zig").Binding.Action) void {
    if (!surface.initialized) return;
    _ = surface.core_surface.performBindingAction(action) catch |err| {
        log.warn("error performing tab menu action err={}", .{err});
    };
}

test "tab color circle" {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 0), coverage(0, 0, 14));
    try testing.expectEqual(@as(u32, 255), coverage(7, 7, 14));
    try testing.expectEqual(coverage(1, 3, 14), coverage(12, 10, 14));
}
