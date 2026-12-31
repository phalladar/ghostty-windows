//! The command palette, a popup owned by the terminal window.
const CommandPalette = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const input = @import("../../input.zig");
const App = @import("App.zig");
const Overlay = @import("Overlay.zig");
const Search = @import("Search.zig");
const Surface = @import("Surface.zig");
const TabBar = @import("TabBar.zig");
const tabmenu = @import("TabMenu.zig");
const Window = @import("Window.zig");
const c = @import("c.zig");
const clipboard = @import("clipboard.zig");
const dialogs = @import("dialogs.zig");
const edit = @import("edit.zig");

const log = std.log.scoped(.win32);
const scale = Overlay.scale;
const fill = Search.fill;

/// Runs the chosen command once the window has closed.
const WM_GHOSTTY_RUN = c.WM_APP + 0x71;

const WS_EX_TOOLWINDOW: c.DWORD = 0x00000080;

// Sizes in device independent pixels.
const width = 500;
const field_height = 48;
const row_height = 28;
const list_padding = 8;
const max_rows = 8;

const Option = struct {
    title: []const u8,
    subtitle: []const u8 = "",
    description: []const u8 = "",
    shortcut: []const u8 = "",
    color: tabmenu.Color = .none,
    target: Target,
};

const Target = union(enum) {
    action: input.Binding.Action,
    surface: *Surface,
};

window: ?*Window = null,
hwnd: ?c.HWND = null,
field: ?c.HWND = null,
font: ?c.HFONT = null,
brush: ?c.HBRUSH = null,
active: bool = false,

/// Holds the options, valid until the next open.
arena: ?std.heap.ArenaAllocator = null,
options: []const Option = &.{},
/// Indexes into options that match the query, best first.
matches: std.ArrayList(usize) = .empty,
selected: ?usize = null,
top: usize = 0,
wheel: i32 = 0,

/// The surface that was active when the palette opened.
surface: ?*Surface = null,
pending: ?Target = null,

pub fn deinit(self: *CommandPalette, alloc: Allocator) void {
    self.active = false;
    if (self.hwnd) |hwnd| {
        self.hwnd = null;
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
    }
    if (self.font) |v| _ = c.DeleteObject(v);
    if (self.brush) |v| _ = c.DeleteObject(v);
    self.font = null;
    self.brush = null;
    self.matches.deinit(alloc);
    self.matches = .empty;
    if (self.arena) |*arena| arena.deinit();
    self.arena = null;
}

pub fn toggle(self: *CommandPalette, window: *Window) bool {
    if (self.active) {
        self.close();
        return true;
    }
    self.open(window) catch |err| {
        log.warn("error opening command palette err={}", .{err});
        self.close();
        return false;
    };
    return true;
}

pub fn close(self: *CommandPalette) void {
    if (!self.active) return;
    self.active = false;
    const hwnd = self.hwnd orelse return;
    // Give the focus back first so that no other window is activated.
    if (c.GetForegroundWindow() == hwnd) {
        if (self.window) |window| if (window.hwnd) |owner| {
            _ = c.SetForegroundWindow(owner);
        };
    }
    _ = c.ShowWindow(hwnd, c.SW_HIDE);
}

fn open(self: *CommandPalette, window: *Window) !void {
    const alloc = window.app.core_app.alloc;
    const owner = window.hwnd orelse return error.WindowNotCreated;
    self.window = window;
    self.surface = window.activeSurface() orelse return error.NoSurface;
    self.pending = null;

    if (self.arena) |*arena| arena.deinit();
    self.options = &.{};
    self.arena = .init(alloc);
    self.options = try collect(self.arena.?.allocator(), window.app);

    const hwnd = self.hwnd orelse create: {
        const hwnd = c.CreateWindowExW(
            WS_EX_TOOLWINDOW,
            App.palette_class_name,
            null,
            c.WS_POPUP | c.WS_CLIPCHILDREN,
            0,
            0,
            0,
            0,
            owner,
            null,
            window.app.instance,
            self,
        ) orelse return error.CreateWindowFailed;
        errdefer {
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            _ = c.DestroyWindow(hwnd);
        }
        const field = edit.create(hwnd, window.app.instance) orelse return error.CreateWindowFailed;
        edit.setCue(field, std.unicode.utf8ToUtf16LeStringLiteral("Execute a command…"));
        self.field = field;
        self.hwnd = hwnd;
        break :create hwnd;
    };
    const field = self.field.?;

    self.selected = null;
    self.top = 0;
    self.wheel = 0;
    try edit.setText(alloc, field, "");
    try self.filter("");

    self.active = true;
    self.layout(owner, hwnd, field);
    _ = c.ShowWindow(hwnd, c.SW_SHOW);
    _ = c.SetForegroundWindow(hwnd);
    _ = c.SetFocus(field);
}

fn layout(self: *CommandPalette, owner: c.HWND, hwnd: c.HWND, field: c.HWND) void {
    const dpi = c.GetDpiForWindow(owner);
    if (self.font) |v| _ = c.DeleteObject(v);
    self.font = Overlay.createFont(dpi);
    if (self.font) |font| edit.setFont(field, font);

    var client: c.RECT = .{};
    _ = c.GetClientRect(owner, &client);
    var origin: c.POINT = .{};
    _ = c.ClientToScreen(owner, &origin);
    const w = @min(scale(width, dpi), @max(scale(200, dpi), client.right - scale(32, dpi)));
    const h = scale(field_height + 1 + 2 * list_padding + max_rows * row_height, dpi);
    _ = c.SetWindowPos(
        hwnd,
        null,
        origin.x + @divTrunc(client.right - w, 2),
        origin.y + @divTrunc(client.bottom, 20),
        w,
        h,
        c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    );
    const text_h = scale(20, dpi);
    _ = c.MoveWindow(
        field,
        scale(16, dpi),
        @divTrunc(scale(field_height, dpi) - text_h, 2),
        w - scale(32, dpi),
        text_h,
        .TRUE,
    );
}

fn collect(arena: Allocator, app: *App) ![]const Option {
    const config = &app.config;
    var list: std.ArrayList(Option) = .empty;
    for (config.@"command-palette-entry".value.items) |command| {
        if (!supported(command.action)) continue;
        const shortcut = if (config.keybind.set.getTrigger(command.action)) |trigger| shortcut: {
            var buf: [64]u8 = undefined;
            break :shortcut try arena.dupe(u8, Surface.triggerLabel(&buf, trigger));
        } else "";
        try list.append(arena, .{
            .title = try arena.dupe(u8, command.title),
            .description = try arena.dupe(u8, command.description),
            .shortcut = shortcut,
            .target = .{ .action = try command.action.clone(arena) },
        });
    }
    for (app.core_app.surfaces.items) |surface| {
        if (!surface.initialized) continue;
        // Not the quick terminal, nor closed ones that undo can bring back.
        const owner = surface.window;
        if (owner.parking or owner.quick) continue;
        const tab = &owner.tabs.items[owner.tabIndex(surface) orelse continue];
        const title = tab.title_override orelse surface.getEffectiveTitle() orelse "";
        const name = if (title.len > 0) title else "Untitled";
        const pwd = try surface.core_surface.pwd(arena) orelse "";
        try list.append(arena, .{
            .title = try std.mem.concat(arena, u8, &.{ "Focus: ", name }),
            .color = tab.color,
            .subtitle = if (std.mem.indexOf(u8, name, pwd) == null) pwd else "",
            .target = .{ .surface = surface },
        });
    }
    std.mem.sort(Option, list.items, {}, lessThan);
    return list.items;
}

/// Case insensitive, with ":" before a space so "Foo:" is before "Foo Bar:".
fn lessThan(_: void, a: Option, b: Option) bool {
    const n = @min(a.title.len, b.title.len);
    for (a.title[0..n], b.title[0..n]) |x, y| {
        const kx = sortKey(x);
        const ky = sortKey(y);
        if (kx != ky) return kx < ky;
    }
    return a.title.len < b.title.len;
}

fn sortKey(ch: u8) u8 {
    return if (ch == ':') '\t' else std.ascii.toLower(ch);
}

/// Commands that do nothing on Windows.
fn supported(action: input.Binding.Action) bool {
    return switch (action) {
        .check_for_updates,
        .show_gtk_inspector,
        .show_on_screen_keyboard,
        .toggle_secure_input,
        => false,
        else => true,
    };
}

fn filter(self: *CommandPalette, raw: []const u8) !void {
    const alloc = self.window.?.app.core_app.alloc;
    const query = std.mem.trim(u8, raw, " \t\r\n");
    self.matches.clearRetainingCapacity();
    try self.matches.ensureTotalCapacity(alloc, self.options.len);
    if (query.len == 0) {
        for (0..self.options.len) |i| self.matches.appendAssumeCapacity(i);
        return;
    }
    // A title match is better than a subtitle match and that is better than
    // a description match.
    var rank: u8 = 3;
    while (rank > 0) : (rank -= 1) {
        for (self.options, 0..) |option, i| {
            if (score(option, query) == rank) self.matches.appendAssumeCapacity(i);
        }
    }
}

fn score(option: Option, query: []const u8) u8 {
    if (matchesText(option.title, query)) return 3;
    if (matchesText(option.subtitle, query)) return 2;
    if (matchesText(option.description, query)) return 1;
    return 0;
}

/// True if the text contains the query, or the first letters of its words do
/// in order.
pub fn matchesText(value: []const u8, query: []const u8) bool {
    var start: usize = 0;
    while (start + query.len <= value.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(value[start..][0..query.len], query)) return true;
    }
    var i: usize = 0;
    var words = std.mem.tokenizeAny(u8, value, " \t");
    while (words.next()) |word| {
        if (std.ascii.toLower(word[0]) == std.ascii.toLower(query[i])) {
            i += 1;
            if (i == query.len) return true;
        }
    }
    return false;
}

test matchesText {
    const testing = std.testing;
    try testing.expect(matchesText("Split Right", "right"));
    try testing.expect(matchesText("Split Right", "sr"));
    try testing.expect(matchesText("Copy Terminal Title", "ct"));
    try testing.expect(!matchesText("Split Right", "rs"));
    try testing.expect(!matchesText("", "a"));
}

test lessThan {
    const testing = std.testing;
    const a: Option = .{ .title = "Foo:", .target = .{ .action = .reset } };
    const b: Option = .{ .title = "foo bar", .target = .{ .action = .reset } };
    try testing.expect(lessThan({}, a, b));
    try testing.expect(!lessThan({}, b, a));
}

fn queryChanged(self: *CommandPalette) void {
    if (!self.active) return;
    const alloc = self.window.?.app.core_app.alloc;
    const query = edit.text(alloc, self.field orelse return) catch return;
    defer alloc.free(query);
    self.filter(query) catch return;

    // Typing selects the first match, and clearing the query unselects it.
    if (std.mem.trim(u8, query, " \t\r\n").len > 0) {
        if (self.selected == null) self.selected = 0;
    } else if (self.selected == 0) self.selected = null;
    if (self.selected) |v| {
        self.selected = if (self.matches.items.len == 0) 0 else @min(v, self.matches.items.len - 1);
    }
    self.top = 0;
    self.reveal();
}

fn reveal(self: *CommandPalette) void {
    if (self.selected) |v| {
        if (v < self.top) self.top = v;
        if (v >= self.top + max_rows) self.top = v + 1 - max_rows;
    }
    self.invalidate();
}

fn invalidate(self: *CommandPalette) void {
    if (self.hwnd) |hwnd| _ = c.InvalidateRect(hwnd, null, .FALSE);
}

fn key(self: *CommandPalette, vk: c.WPARAM) bool {
    const count = self.matches.items.len;
    const ctrl = c.GetKeyState(c.VK_CONTROL) < 0;
    const step: enum { up, down } = switch (vk) {
        c.VK_ESCAPE => {
            self.close();
            return true;
        },
        c.VK_RETURN => {
            if (self.selected) |v| self.run(v) else self.close();
            return true;
        },
        c.VK_UP => .up,
        c.VK_DOWN => .down,
        'P' => if (ctrl) .up else return false,
        'N' => if (ctrl) .down else return false,
        else => return false,
    };
    if (count == 0) return true;
    self.selected = switch (step) {
        .up => if (self.selected) |v| (if (v == 0) count - 1 else v - 1) else count - 1,
        .down => if (self.selected) |v| (if (v + 1 >= count) 0 else v + 1) else 0,
    };
    self.reveal();
    return true;
}

fn rowAt(self: *const CommandPalette, hwnd: c.HWND, lparam: c.LPARAM) ?usize {
    const y: i16 = @bitCast(c.hiword(lparam));
    const dpi = c.GetDpiForWindow(hwnd);
    const offset = @as(i32, y) - scale(field_height + 1 + list_padding, dpi);
    if (offset < 0) return null;
    const row: usize = @intCast(@divTrunc(offset, scale(row_height, dpi)));
    if (row >= max_rows or self.top + row >= self.matches.items.len) return null;
    return self.top + row;
}

fn scroll(self: *CommandPalette, wparam: c.WPARAM) void {
    const delta: i16 = @bitCast(c.hiword(@bitCast(wparam)));
    self.wheel += delta;
    const rows = @divTrunc(self.wheel, 40);
    self.wheel -= rows * 40;
    const last = self.matches.items.len -| max_rows;
    self.top = if (rows > 0)
        self.top -| @as(usize, @intCast(rows))
    else
        @min(last, self.top + @as(usize, @intCast(-rows)));
    self.invalidate();
}

/// Close and run the command from a message of its own, because the command
/// may destroy our window.
fn run(self: *CommandPalette, index: usize) void {
    if (index >= self.matches.items.len) return self.close();
    self.pending = self.options[self.matches.items[index]].target;
    self.close();
    if (self.hwnd) |hwnd| _ = c.PostMessageW(hwnd, WM_GHOSTTY_RUN, 0, 0);
}

fn runPending(self: *CommandPalette) void {
    const target = self.pending orelse return;
    self.pending = null;
    const window = self.window orelse return;
    const app = window.app;
    switch (target) {
        .surface => |surface| {
            for (app.core_app.surfaces.items) |v| {
                if (v != surface) continue;
                surface.present();
                surface.highlight();
                return;
            }
        },
        .action => |action| {
            const surface = self.surface orelse return;
            if (!dialogs.liveSurface(app, surface, window)) return;
            // We may be destroyed after this.
            _ = surface.core_surface.performBindingAction(action) catch |err| {
                log.warn("error performing command err={}", .{err});
            };
        },
    }
}

fn paint(self: *CommandPalette, hwnd: c.HWND) void {
    var ps: c.PAINTSTRUCT = .{};
    const screen = c.BeginPaint(hwnd, &ps) orelse return;
    defer _ = c.EndPaint(hwnd, &ps);
    var rect: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &rect);

    const hdc = c.CreateCompatibleDC(screen) orelse return;
    defer _ = c.DeleteDC(hdc);
    const bitmap = c.CreateCompatibleBitmap(screen, rect.right, rect.bottom) orelse return;
    defer _ = c.DeleteObject(bitmap);
    const old_bitmap = c.SelectObject(hdc, bitmap);
    defer if (old_bitmap) |v| {
        _ = c.SelectObject(hdc, v);
    };

    self.draw(hdc, rect, c.GetDpiForWindow(hwnd));
    _ = c.BitBlt(screen, 0, 0, rect.right, rect.bottom, hdc, 0, 0, c.SRCCOPY);
}

fn draw(self: *CommandPalette, hdc: c.HDC, rect: c.RECT, dpi: c.UINT) void {
    const window = self.window orelse return;
    const config = &window.app.config;
    const palette: TabBar.Palette = .init(config);
    fill(hdc, rect, palette.separator);
    fill(hdc, .{ .left = 1, .top = 1, .right = rect.right - 1, .bottom = rect.bottom - 1 }, palette.active);
    const line = scale(field_height, dpi);
    fill(hdc, .{ .left = 0, .top = line, .right = rect.right, .bottom = line + 1 }, palette.separator);

    const old = if (self.font) |f| c.SelectObject(hdc, f) else null;
    defer if (old) |v| {
        _ = c.SelectObject(hdc, v);
    };
    _ = c.SetBkMode(hdc, c.TRANSPARENT);

    const top = scale(field_height + 1 + list_padding, dpi);
    const row_h = scale(row_height, dpi);
    const pad = scale(list_padding, dpi);
    if (self.matches.items.len == 0) {
        var row: c.RECT = .{ .left = 2 * pad, .top = top, .right = rect.right - 2 * pad, .bottom = top + row_h };
        _ = self.text(hdc, "No matches", &row, palette.text_inactive, 0);
        return;
    }

    const end = @min(self.matches.items.len, self.top + max_rows);
    for (self.top..end) |i| {
        const option = self.options[self.matches.items[i]];
        const y = top + @as(i32, @intCast(i - self.top)) * row_h;
        var row: c.RECT = .{ .left = pad, .top = y, .right = rect.right - pad, .bottom = y + row_h };
        var background = palette.active;
        if (self.selected == i) {
            background = TabBar.Palette.mixColor(config.background, config.foreground, 0.2);
            fill(hdc, row, background);
        }
        row.left += pad;
        if (option.color != .none) {
            const size = scale(8, dpi);
            option.color.dot(hdc, row.left, y + @divTrunc(row_h - size, 2), size, background);
            row.left += size + scale(6, dpi);
        }
        row.right -= pad;
        if (option.shortcut.len > 0) {
            const w = self.text(hdc, option.shortcut, &row, palette.text_inactive, c.DT_RIGHT);
            row.right -= w + pad;
        }
        const w = self.text(hdc, option.title, &row, palette.text, 0);
        if (option.subtitle.len > 0) {
            row.left += w + pad;
            if (row.left < row.right) _ = self.text(hdc, option.subtitle, &row, palette.text_inactive, 0);
        }
    }
}

/// Draw a line of text and return its width.
fn text(
    self: *CommandPalette,
    hdc: c.HDC,
    value: []const u8,
    rect: *c.RECT,
    color: c.COLORREF,
    flags: c.UINT,
) i32 {
    const alloc = self.window.?.app.core_app.alloc;
    const wide = clipboard.utf16FromUtf8(alloc, value) catch return 0;
    defer alloc.free(wide);
    const base = c.DT_SINGLELINE | c.DT_VCENTER | c.DT_NOPREFIX;
    var size: c.RECT = .{};
    _ = c.DrawTextW(hdc, wide.ptr, @intCast(wide.len), &size, base | c.DT_CALCRECT);
    _ = c.SetTextColor(hdc, color);
    _ = c.DrawTextW(hdc, wide.ptr, @intCast(wide.len), rect, base | c.DT_END_ELLIPSIS | flags);
    return size.right - size.left;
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
    const self: *CommandPalette = @ptrFromInt(ptr);

    switch (msg) {
        c.WM_PAINT => {
            self.paint(hwnd);
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_ACTIVATE => if (c.loword(@bitCast(wparam)) == c.WA_INACTIVE) {
            self.close();
            return 0;
        },
        c.WM_CLOSE => {
            self.close();
            return 0;
        },
        c.WM_NCDESTROY => {
            // The owner is being destroyed and takes us with it.
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            self.hwnd = null;
            self.field = null;
            self.active = false;
        },
        c.WM_LBUTTONUP => {
            if (self.rowAt(hwnd, lparam)) |row| self.run(row);
            return 0;
        },
        c.WM_MOUSEWHEEL => {
            self.scroll(wparam);
            return 0;
        },
        WM_GHOSTTY_RUN => {
            self.runPending();
            return 0;
        },
        edit.WM_GHOSTTY_EDIT_KEY => return @intFromBool(self.key(wparam)),
        edit.WM_COMMAND => if (c.hiword(@bitCast(wparam)) == edit.EN_CHANGE) {
            self.queryChanged();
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
