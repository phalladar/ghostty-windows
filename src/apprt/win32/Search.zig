//! The search bar in a corner of a surface. It starts at the top right and can
//! be dragged to the others.
const Search = @This();

const std = @import("std");
const input = @import("../../input.zig");
const App = @import("App.zig");
const Overlay = @import("Overlay.zig");
const Surface = @import("Surface.zig");
const TabBar = @import("TabBar.zig");
const c = @import("c.zig");
const edit = @import("edit.zig");
const keypkg = @import("key.zig");

const log = std.log.scoped(.win32);
const L = std.unicode.utf8ToUtf16LeStringLiteral;
const scale = Overlay.scale;

const debounce_timer_id: c.UINT_PTR = 1;
const debounce_ms = 300;
const slide_timer_id: c.UINT_PTR = 2;
const slide_ms = 200;

// Sizes in device independent pixels.
const margin = 8;
const padding = 8;
const text_width = 180;
const count_width = 58;
const field_height = 28;
const button_size = 24;
const gap = 4;
const drag_threshold = 4;

surface: ?*Surface = null,
hwnd: ?c.HWND = null,
field: ?c.HWND = null,
font: ?c.HFONT = null,
font_dpi: c.UINT = 0,
brush: ?c.HBRUSH = null,
active: bool = false,
/// The field had the keyboard focus last, rather than the terminal.
focused: bool = false,
total: ?usize = null,
selected: ?usize = null,
corner: Corner = .top_right,
drag: ?Drag = null,
slide: ?Slide = null,

const Button = enum(u8) { next, previous, close };

const Corner = enum {
    top_left,
    top_right,
    bottom_left,
    bottom_right,

    /// The corner whose quarter of the area has the center of the bar.
    fn closest(center: c.POINT, area: c.POINT) Corner {
        const left = center.x * 2 < area.x;
        if (center.y * 2 < area.y) return if (left) .top_left else .top_right;
        return if (left) .bottom_left else .bottom_right;
    }

    /// The position of a bar of this size.
    fn position(self: Corner, size: c.POINT, area: c.POINT, space: i32) c.POINT {
        return .{
            .x = switch (self) {
                .top_left, .bottom_left => space,
                .top_right, .bottom_right => @max(0, area.x - size.x - space),
            },
            .y = switch (self) {
                .top_left, .top_right => space,
                .bottom_left, .bottom_right => @max(0, area.y - size.y - space),
            },
        };
    }
};

const Drag = struct {
    /// The pointer on the screen and the bar in the surface at the start.
    pointer: c.POINT,
    origin: c.POINT,
    moved: bool = false,
};

/// The move to a corner after the bar is let go.
const Slide = struct { from: c.POINT, start: u64 };

pub fn deinit(self: *Search) void {
    self.active = false;
    if (self.hwnd) |hwnd| {
        self.hwnd = null;
        self.field = null;
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
    }
    if (self.font) |v| _ = c.DeleteObject(v);
    if (self.brush) |v| _ = c.DeleteObject(v);
    self.font = null;
    self.brush = null;
}

fn ensure(self: *Search, surface: *Surface) ?c.HWND {
    if (self.hwnd) |hwnd| return hwnd;
    self.surface = surface;
    const hwnd = c.CreateWindowExW(
        c.WS_EX_LAYERED,
        App.search_class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
        0,
        0,
        0,
        0,
        surface.hwnd orelse return null,
        null,
        surface.app.instance,
        self,
    ) orelse {
        log.warn("error creating search bar", .{});
        return null;
    };
    _ = c.SetLayeredWindowAttributes(hwnd, 0, 255, c.LWA_ALPHA);
    self.field = edit.create(hwnd, surface.app.instance) orelse {
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
        return null;
    };
    self.hwnd = hwnd;
    return hwnd;
}

/// Show the bar and focus it. An empty needle keeps the current text.
pub fn start(self: *Search, surface: *Surface, needle: []const u8) bool {
    const hwnd = self.ensure(surface) orelse return false;
    const field = self.field orelse return false;
    if (!self.active) self.corner = .top_right;
    self.active = true;
    self.layout();
    _ = c.ShowWindow(hwnd, c.SW_SHOWNA);
    // The first paint is lost if it waits in the queue.
    _ = c.UpdateWindow(hwnd);
    if (needle.len > 0) edit.setText(surface.app.core_app.alloc, field, needle) catch |err| {
        log.warn("error setting search text err={}", .{err});
    };
    _ = c.SetFocus(field);
    edit.selectAll(field);
    return true;
}

/// Hide the bar because the search ended.
pub fn end(self: *Search) void {
    if (!self.active) return;
    self.active = false;
    self.total = null;
    self.selected = null;
    const hwnd = self.hwnd orelse return;
    _ = c.KillTimer(hwnd, debounce_timer_id);
    self.stopMoving(hwnd);
    const had_focus = c.GetFocus() == self.field;
    self.focused = false;
    if (self.field) |field| _ = c.SetWindowTextW(field, L(""));
    _ = c.ShowWindow(hwnd, c.SW_HIDE);
    if (had_focus) {
        if (self.surface) |surface| _ = c.SetFocus(surface.hwnd);
    }
}

pub fn setTotal(self: *Search, total: ?usize) void {
    self.total = total;
    self.invalidate();
}

pub fn setSelected(self: *Search, selected: ?usize) void {
    self.selected = selected;
    self.invalidate();
}

fn invalidate(self: *Search) void {
    if (self.hwnd) |hwnd| _ = c.InvalidateRect(hwnd, null, .FALSE);
}

/// Place the bar in the surface. Call when the size or DPI changes.
pub fn layout(self: *Search) void {
    if (!self.active) return;
    const hwnd = self.hwnd orelse return;
    const field = self.field orelse return;
    const surface = self.surface orelse return;
    const dpi = c.GetDpiForWindow(hwnd);

    if (self.font == null or self.font_dpi != dpi) {
        const old = self.font;
        self.font = Overlay.createFont(dpi);
        self.font_dpi = dpi;
        if (self.font) |font| edit.setFont(field, font);
        if (old) |v| _ = c.DeleteObject(v);
    }

    self.stopMoving(hwnd);
    const w = scale(2 * padding + text_width + count_width + 3 * (gap + button_size), dpi);
    const h = scale(2 * padding + field_height, dpi);
    const pos = self.corner.position(.{ .x = w, .y = h }, surfaceArea(surface), scale(margin, dpi));
    _ = c.SetWindowPos(
        hwnd,
        null,
        pos.x,
        pos.y,
        w,
        h,
        c.SWP_NOACTIVATE,
    );
    const text_h = scale(18, dpi);
    _ = c.MoveWindow(
        field,
        scale(padding + 8, dpi),
        @divTrunc(h - text_h, 2),
        scale(text_width - 8, dpi),
        text_h,
        .TRUE,
    );
    self.invalidate();
}

fn surfaceArea(surface: *const Surface) c.POINT {
    return .{ .x = @intCast(surface.size.width), .y = @intCast(surface.size.height) };
}

/// The position of the bar in the surface.
fn origin(self: *const Search, hwnd: c.HWND) ?c.POINT {
    const parent = (self.surface orelse return null).hwnd orelse return null;
    var pt: c.POINT = .{ .x = 0, .y = 0 };
    if (!c.ClientToScreen(hwnd, &pt).toBool()) return null;
    if (!c.ScreenToClient(parent, &pt).toBool()) return null;
    return pt;
}

fn move(hwnd: c.HWND, pos: c.POINT) void {
    _ = c.SetWindowPos(hwnd, null, pos.x, pos.y, 0, 0, c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE);
}

fn stopMoving(self: *Search, hwnd: c.HWND) void {
    if (self.slide != null) {
        self.slide = null;
        _ = c.KillTimer(hwnd, slide_timer_id);
    }
    if (self.drag != null) {
        // Cleared first because releasing sends WM_CAPTURECHANGED.
        self.drag = null;
        _ = c.ReleaseCapture();
    }
}

fn beginDrag(self: *Search, hwnd: c.HWND) void {
    self.stopMoving(hwnd);
    var pointer: c.POINT = .{ .x = 0, .y = 0 };
    if (!c.GetCursorPos(&pointer).toBool()) return;
    self.drag = .{ .pointer = pointer, .origin = self.origin(hwnd) orelse return };
    _ = c.SetCapture(hwnd);
}

fn dragTo(self: *Search, hwnd: c.HWND) void {
    const drag = if (self.drag) |*v| v else return;
    var pointer: c.POINT = .{ .x = 0, .y = 0 };
    if (!c.GetCursorPos(&pointer).toBool()) return;
    const dx = pointer.x - drag.pointer.x;
    const dy = pointer.y - drag.pointer.y;
    const limit = scale(drag_threshold, c.GetDpiForWindow(hwnd));
    if (!drag.moved and @abs(dx) < limit and @abs(dy) < limit) return;
    drag.moved = true;
    move(hwnd, .{ .x = drag.origin.x + dx, .y = drag.origin.y + dy });
}

/// Let go of the bar, which then slides to the closest corner.
fn endDrag(self: *Search, hwnd: c.HWND) void {
    const drag = self.drag orelse return;
    self.stopMoving(hwnd);
    if (!drag.moved) return;
    const from = self.origin(hwnd) orelse return self.layout();
    const surface = self.surface orelse return;
    var rect: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &rect);
    self.corner = .closest(.{
        .x = from.x + @divTrunc(rect.right, 2),
        .y = from.y + @divTrunc(rect.bottom, 2),
    }, surfaceArea(surface));
    self.slide = .{ .from = from, .start = c.GetTickCount64() };
    if (c.SetTimer(hwnd, slide_timer_id, 10, null) == 0) self.layout();
}

fn slideStep(self: *Search, hwnd: c.HWND) void {
    const slide = self.slide orelse return;
    const surface = self.surface orelse return;
    const elapsed = c.GetTickCount64() - slide.start;
    if (elapsed >= slide_ms) return self.layout();
    var rect: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &rect);
    const to = self.corner.position(
        .{ .x = rect.right, .y = rect.bottom },
        surfaceArea(surface),
        scale(margin, c.GetDpiForWindow(hwnd)),
    );
    const left = 1 - @as(f32, @floatFromInt(elapsed)) / slide_ms;
    move(hwnd, .{
        .x = to.x + rest(slide.from.x - to.x, left),
        .y = to.y + rest(slide.from.y - to.y, left),
    });
}

/// What is left of a distance. Slows down toward the end.
fn rest(distance: i32, left: f32) i32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(distance)) * left * left));
}

fn buttonRect(button: Button, dpi: c.UINT) c.RECT {
    const i: i32 = @backingInt(button);
    const left = padding + text_width + count_width + gap + i * (button_size + gap);
    const top = padding + @divTrunc(field_height - button_size, 2);
    return .{
        .left = scale(left, dpi),
        .top = scale(top, dpi),
        .right = scale(left + button_size, dpi),
        .bottom = scale(top + button_size, dpi),
    };
}

fn perform(self: *Search, action: input.Binding.Action) void {
    const surface = self.surface orelse return;
    if (!surface.initialized) return;
    _ = surface.core_surface.performBindingAction(action) catch |err| {
        log.warn("error performing search action err={}", .{err});
    };
}

fn changed(self: *Search, hwnd: c.HWND) void {
    if (!self.active) return;
    _ = c.KillTimer(hwnd, debounce_timer_id);
    const surface = self.surface orelse return;
    const alloc = surface.app.core_app.alloc;
    const needle = edit.text(alloc, self.field orelse return) catch return;
    defer alloc.free(needle);

    // Short needles match a lot, so wait to see if more is typed.
    if (needle.len > 0 and needle.len < 3 and
        c.SetTimer(hwnd, debounce_timer_id, debounce_ms, null) != 0) return;
    self.perform(.{ .search = needle });
}

fn searchNow(self: *Search) void {
    const surface = self.surface orelse return;
    const alloc = surface.app.core_app.alloc;
    const needle = edit.text(alloc, self.field orelse return) catch return;
    defer alloc.free(needle);
    self.perform(.{ .search = needle });
}

/// The direction that a key binding steps in, if it is one for that. The
/// terminal doesn't get the keys while the field has the focus.
fn bindingStep(set: *const input.Binding.Set, event: input.KeyEvent) ?input.Binding.Action.NavigateSearch {
    const entry = set.getEvent(event) orelse return null;
    return switch (entry.value_ptr.*) {
        .leaf => |leaf| switch (leaf.action) {
            .navigate_search => |v| v,
            else => null,
        },
        else => null,
    };
}

fn key(self: *Search, vk: c.WPARAM, lparam: c.LPARAM) bool {
    switch (vk) {
        c.VK_RETURN => {
            const previous = c.GetKeyState(c.VK_SHIFT) < 0;
            self.perform(.{ .navigate_search = if (previous) .previous else .next });
        },
        // The first escape goes back to the terminal and keeps the results.
        c.VK_ESCAPE => {
            const surface = self.surface orelse return false;
            const alloc = surface.app.core_app.alloc;
            const needle = edit.text(alloc, self.field orelse return false) catch return false;
            defer alloc.free(needle);
            if (needle.len == 0) {
                self.perform(.end_search);
            } else {
                _ = c.SetFocus(surface.hwnd);
            }
        },
        else => {
            const surface = self.surface orelse return false;
            const event = keypkg.translateBinding(vk, lparam, c.GetKeyboardLayout(0));
            const step = bindingStep(&surface.app.config.keybind.set, event) orelse return false;
            self.perform(.{ .navigate_search = step });
        },
    }
    return true;
}

fn click(self: *Search, hwnd: c.HWND, lparam: c.LPARAM) void {
    const x: i16 = @bitCast(c.loword(lparam));
    const y: i16 = @bitCast(c.hiword(lparam));
    const dpi = c.GetDpiForWindow(hwnd);
    for (std.enums.values(Button)) |button| {
        const r = buttonRect(button, dpi);
        if (x < r.left or x >= r.right or y < r.top or y >= r.bottom) continue;
        self.perform(switch (button) {
            .next => .{ .navigate_search = .next },
            .previous => .{ .navigate_search = .previous },
            .close => .end_search,
        });
        return;
    }
    if (self.field) |field| _ = c.SetFocus(field);
    self.beginDrag(hwnd);
}

fn fieldColor(self: *const Search) c.COLORREF {
    const config = &self.surface.?.app.config;
    return TabBar.Palette.mixColor(config.background, config.foreground, 0.1);
}

fn paint(self: *Search, hwnd: c.HWND) void {
    var ps: c.PAINTSTRUCT = .{};
    const hdc = c.BeginPaint(hwnd, &ps) orelse return;
    defer _ = c.EndPaint(hwnd, &ps);
    const surface = self.surface orelse return;
    const palette: TabBar.Palette = .init(&surface.app.config);
    const dpi = c.GetDpiForWindow(hwnd);
    var rect: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &rect);

    fill(hdc, rect, palette.separator);
    rect.left += 1;
    rect.top += 1;
    rect.right -= 1;
    rect.bottom -= 1;
    fill(hdc, rect, palette.active);

    var field: c.RECT = .{
        .left = scale(padding, dpi),
        .top = scale(padding, dpi),
        .right = scale(padding + text_width + count_width, dpi),
        .bottom = scale(padding + field_height, dpi),
    };
    fill(hdc, field, self.fieldColor());

    var buf: [64]u8 = undefined;
    const label: []const u8 = label: {
        if (self.selected) |selected| {
            if (self.total) |total| break :label std.fmt.bufPrint(&buf, "{d}/{d}", .{ selected + 1, total }) catch "";
            break :label std.fmt.bufPrint(&buf, "{d}/?", .{selected + 1}) catch "";
        }
        if (self.total) |total| break :label std.fmt.bufPrint(&buf, "-/{d}", .{total}) catch "";
        break :label "";
    };
    if (label.len > 0) {
        var wide: [64]u16 = undefined;
        for (label, 0..) |ch, i| wide[i] = ch;
        const old = if (self.font) |f| c.SelectObject(hdc, f) else null;
        defer if (old) |o| {
            _ = c.SelectObject(hdc, o);
        };
        _ = c.SetBkMode(hdc, c.TRANSPARENT);
        _ = c.SetTextColor(hdc, palette.text_inactive);
        field.left = scale(padding + text_width, dpi);
        field.right -= scale(6, dpi);
        _ = c.DrawTextW(
            hdc,
            &wide,
            @intCast(label.len),
            &field,
            c.DT_SINGLELINE | c.DT_VCENTER | c.DT_NOPREFIX | c.DT_RIGHT,
        );
    }

    const pen = c.CreatePen(c.PS_SOLID, @max(1, scale(1, dpi)), palette.text) orelse return;
    defer _ = c.DeleteObject(pen);
    const old_pen = c.SelectObject(hdc, pen);
    defer if (old_pen) |o| {
        _ = c.SelectObject(hdc, o);
    };
    for (std.enums.values(Button)) |button| {
        const r = buttonRect(button, dpi);
        const x = @divTrunc(r.left + r.right, 2);
        const y = @divTrunc(r.top + r.bottom, 2);
        const s = scale(4, dpi);
        switch (button) {
            .next => {
                _ = c.MoveToEx(hdc, x - s, y + @divTrunc(s, 2), null);
                _ = c.LineTo(hdc, x, y - @divTrunc(s, 2));
                _ = c.LineTo(hdc, x + s + 1, y + @divTrunc(s, 2) + 1);
            },
            .previous => {
                _ = c.MoveToEx(hdc, x - s, y - @divTrunc(s, 2), null);
                _ = c.LineTo(hdc, x, y + @divTrunc(s, 2));
                _ = c.LineTo(hdc, x + s + 1, y - @divTrunc(s, 2) - 1);
            },
            .close => {
                _ = c.MoveToEx(hdc, x - s, y - s, null);
                _ = c.LineTo(hdc, x + s + 1, y + s + 1);
                _ = c.MoveToEx(hdc, x + s, y - s, null);
                _ = c.LineTo(hdc, x - s - 1, y + s + 1);
            },
        }
    }
}

pub fn fill(hdc: c.HDC, rect: c.RECT, color: c.COLORREF) void {
    const brush = c.CreateSolidBrush(color) orelse return;
    defer _ = c.DeleteObject(brush);
    _ = c.FillRect(hdc, &rect, brush);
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
    const self: *Search = @ptrFromInt(ptr);

    switch (msg) {
        c.WM_PAINT => {
            self.paint(hwnd);
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_LBUTTONDOWN => {
            self.click(hwnd, lparam);
            return 0;
        },
        // Don't let these reach the terminal below.
        c.WM_RBUTTONDOWN, c.WM_RBUTTONUP => return 0,
        c.WM_MOUSEMOVE => {
            self.dragTo(hwnd);
            return 0;
        },
        c.WM_LBUTTONUP, c.WM_CAPTURECHANGED => {
            self.endDrag(hwnd);
            return 0;
        },
        c.WM_TIMER => if (wparam == debounce_timer_id) {
            _ = c.KillTimer(hwnd, debounce_timer_id);
            self.searchNow();
            return 0;
        } else if (wparam == slide_timer_id) {
            self.slideStep(hwnd);
            return 0;
        },
        edit.WM_GHOSTTY_EDIT_KEY => return @intFromBool(self.key(wparam, lparam)),
        edit.WM_COMMAND => switch (c.hiword(@bitCast(wparam))) {
            edit.EN_CHANGE => {
                self.changed(hwnd);
                return 0;
            },
            edit.EN_SETFOCUS => {
                self.focused = true;
                if (self.surface) |surface| surface.window.surfaceFocused(surface);
                return 0;
            },
            else => {},
        },
        edit.WM_CTLCOLOREDIT => {
            const surface = self.surface orelse return 0;
            const hdc: c.HDC = @ptrFromInt(wparam);
            const color = self.fieldColor();
            _ = c.SetBkColor(hdc, color);
            _ = c.SetTextColor(hdc, TabBar.Palette.init(&surface.app.config).text);
            const brush = c.CreateSolidBrush(color) orelse return 0;
            if (self.brush) |v| _ = c.DeleteObject(v);
            self.brush = brush;
            return @bitCast(@intFromPtr(brush));
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

test "search field key bindings" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var set: input.Binding.Set = .{};
    defer set.deinit(alloc);
    try set.putFlags(alloc, .{ .key = .{ .physical = .f3 } }, .{ .navigate_search = .next }, .{ .performable = true });
    try set.putFlags(alloc, .{ .key = .{ .physical = .f3 }, .mods = .{ .shift = true } }, .{ .navigate_search = .previous }, .{ .performable = true });
    try set.put(alloc, .{ .key = .{ .physical = .f4 } }, .{ .new_tab = {} });

    try testing.expectEqual(.next, bindingStep(&set, .{ .key = .f3 }));
    try testing.expectEqual(.previous, bindingStep(&set, .{ .key = .f3, .mods = .{ .shift = true } }));
    try testing.expectEqual(null, bindingStep(&set, .{ .key = .f4 }));
    try testing.expectEqual(null, bindingStep(&set, .{ .key = .key_a }));
}

test "search bar corners" {
    const testing = std.testing;
    const area: c.POINT = .{ .x = 1000, .y = 600 };
    const size: c.POINT = .{ .x = 300, .y = 40 };
    for (std.enums.values(Corner)) |corner| {
        const pos = corner.position(size, area, 8);
        const center: c.POINT = .{ .x = pos.x + 150, .y = pos.y + 20 };
        try testing.expectEqual(corner, Corner.closest(center, area));
    }
    try testing.expectEqual(c.POINT{ .x = 692, .y = 552 }, Corner.bottom_right.position(size, area, 8));
    // A surface that is smaller than the bar.
    try testing.expectEqual(c.POINT{ .x = 0, .y = 8 }, Corner.top_right.position(size, .{ .x = 100, .y = 30 }, 8));
}
