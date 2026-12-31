//! The terminal inspector, below its terminal as on macOS. It is a child of
//! the terminal's window with its own OpenGL context, drawn with Dear ImGui on
//! the main thread. The strip at its top is the divider to the terminal.
const Inspector = @This();

const std = @import("std");
const cimgui = @import("dcimgui");
const apprt = @import("../../apprt.zig");
const global = @import("../../global.zig");
const input = @import("../../input.zig");
const CoreInspector = @import("../../inspector/main.zig").Inspector;
const wgl = @import("../../renderer/opengl/wgl.zig");
const App = @import("App.zig");
const SplitView = @import("SplitView.zig");
const Surface = @import("Surface.zig");
const TabBar = @import("TabBar.zig");
const c = @import("c.zig");
const key = @import("key.zig");

const log = std.log.scoped(.win32);

const frame_timer_id: c.UINT_PTR = 1;
const frame_ms = 33;

const GL_COLOR_BUFFER_BIT: c_uint = 0x4000;
const GL_SCISSOR_TEST: c_uint = 0x0C11;

extern "opengl32" fn glClear(mask: c_uint) callconv(.winapi) void;
extern "opengl32" fn glClearColor(r: f32, g: f32, b: f32, a: f32) callconv(.winapi) void;
extern "opengl32" fn glEnable(cap: c_uint) callconv(.winapi) void;
extern "opengl32" fn glDisable(cap: c_uint) callconv(.winapi) void;
extern "opengl32" fn glScissor(x: c_int, y: c_int, width: c_int, height: c_int) callconv(.winapi) void;
extern "gdi32" fn SwapBuffers(hdc: wgl.HDC) callconv(.winapi) c.BOOL;

/// Open inspectors. The OpenGL functions of Dear ImGui are shared by all.
var open_count: usize = 0;

surface: ?*Surface = null,
hwnd: ?c.HWND = null,
context: ?wgl.Context = null,
ig_context: ?*cimgui.c.ImGuiContext = null,
/// Whether it has the keyboard, or gets it when the window is activated.
focused: bool = false,
/// The part of the height that the terminal keeps.
ratio: f16 = 0.5,
dragging: bool = false,
/// The mouse buttons that are down, by their Dear ImGui number.
buttons: u8 = 0,
last_frame: ?std.Io.Timestamp = null,
char_decoder: key.CharDecoder = .{},

pub fn control(self: *Inspector, surface: *Surface, mode: apprt.action.Inspector) void {
    const show = switch (mode) {
        .toggle => self.hwnd == null,
        .show => true,
        .hide => false,
    };
    if (show == (self.hwnd != null)) return;
    if (!show) {
        const focused = self.focused;
        self.close();
        surface.window.relayout();
        if (focused) if (surface.hwnd) |hwnd| {
            _ = c.SetFocus(hwnd);
        };
        return;
    }
    self.open(surface) catch |err| {
        log.warn("error opening inspector err={}", .{err});
        self.close();
        return;
    };
    surface.window.relayout();
    if (self.hwnd) |hwnd| _ = c.SetFocus(hwnd);
}

fn open(self: *Inspector, surface: *Surface) !void {
    const parent = surface.window.hwnd orelse return error.WindowNotCreated;
    self.surface = surface;
    const hwnd = c.CreateWindowExW(
        0,
        App.inspector_class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS,
        0,
        0,
        1,
        1,
        parent,
        null,
        surface.app.instance,
        self,
    ) orelse return error.CreateWindowFailed;
    self.hwnd = hwnd;

    // Without vsync, because waiting for it would block the main thread.
    self.context = try wgl.Context.init(hwnd, false);
    try self.context.?.makeCurrent();
    defer wgl.Context.releaseCurrent();

    self.ig_context = cimgui.c.ImGui_CreateContext(null) orelse return error.ImguiFailed;
    cimgui.c.ImGui_SetCurrentContext(self.ig_context);
    const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
    io.BackendPlatformName = "ghostty_win32";
    if (!cimgui.ImGui_ImplOpenGL3_Init("#version 410")) {
        cimgui.c.ImGui_DestroyContext(self.ig_context);
        self.ig_context = null;
        return error.ImguiFailed;
    }
    open_count += 1;
    CoreInspector.setup();
    self.updateScale();

    try surface.core_surface.activateInspector();
    _ = c.SetTimer(hwnd, frame_timer_id, frame_ms, null);
}

/// Safe to call when not or only partly open.
pub fn close(self: *Inspector) void {
    if (self.surface) |surface| {
        if (surface.initialized) surface.core_surface.deactivateInspector();
    }
    if (self.ig_context) |ig_context| {
        self.ig_context = null;
        open_count -= 1;
        if (self.context) |*context| context.makeCurrent() catch {};
        cimgui.c.ImGui_SetCurrentContext(ig_context);
        // Only the last one may clear the functions that all of them use.
        if (open_count == 0) {
            cimgui.ImGui_ImplOpenGL3_ShutdownWithLoaderCleanup();
        } else {
            cimgui.ImGui_ImplOpenGL3_Shutdown();
        }
        cimgui.c.ImGui_DestroyContext(ig_context);
    }
    if (self.context) |*context| context.deinit();
    self.context = null;
    if (self.hwnd) |hwnd| {
        self.hwnd = null;
        _ = c.KillTimer(hwnd, frame_timer_id);
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
    }
    self.focused = false;
    self.dragging = false;
    self.buttons = 0;
    self.last_frame = null;
}

/// Request a new frame.
pub fn refresh(self: *Inspector) void {
    if (self.hwnd) |hwnd| _ = c.InvalidateRect(hwnd, null, .FALSE);
}

/// Follow the terminal to another window.
pub fn reparent(self: *Inspector, parent: c.HWND) void {
    const hwnd = self.hwnd orelse return;
    _ = c.SetParent(hwnd, parent);
    self.updateScale();
}

pub fn hide(self: *Inspector) void {
    if (self.hwnd) |hwnd| _ = c.ShowWindow(hwnd, c.SW_HIDE);
}

/// Place the inspector in the lower part of the terminal's rectangle. Returns
/// what is left for the terminal.
pub fn place(self: *Inspector, rect: ?c.RECT, show: bool) ?c.RECT {
    const hwnd = self.hwnd orelse return rect;
    const full = rect orelse {
        self.hide();
        return null;
    };
    const parts = SplitView.splitRect(full, .vertical, self.ratio, 0);
    var flags: c.UINT = c.SWP_NOZORDER | c.SWP_NOACTIVATE;
    flags |= if (show) c.SWP_SHOWWINDOW else c.SWP_HIDEWINDOW;
    _ = c.SetWindowPos(
        hwnd,
        null,
        parts.right.left,
        parts.right.top,
        parts.right.right - parts.right.left,
        parts.right.bottom - parts.right.top,
        flags,
    );
    return parts.left;
}

fn gripHeight(self: *const Inspector) i32 {
    return SplitView.gap(c.GetDpiForWindow(self.hwnd orelse return 0));
}

fn updateScale(self: *Inspector) void {
    const hwnd = self.hwnd orelse return;
    cimgui.c.ImGui_SetCurrentContext(self.ig_context orelse return);
    const scale = @as(f32, @floatFromInt(c.GetDpiForWindow(hwnd))) / 96.0;
    // The constructor has the right defaults, which are not all zero.
    var style: cimgui.c.ImGuiStyle = undefined;
    cimgui.ext.ImGuiStyle_ImGuiStyle(&style);
    cimgui.c.ImGuiStyle_ScaleAllSizes(&style, scale);
    // The font is loaded for a scale of 2.
    style.FontScaleDpi = scale / 2;
    const active: *cimgui.c.ImGuiStyle = cimgui.c.ImGui_GetStyle();
    active.* = style;
}

fn render(self: *Inspector) !void {
    const hwnd = self.hwnd orelse return;
    const surface = self.surface orelse return;
    if (!surface.initialized or !c.IsWindowVisible(hwnd).toBool()) return;
    const context = if (self.context) |*v| v else return;
    const ig_context = self.ig_context orelse return;

    var client: c.RECT = .{};
    _ = c.GetClientRect(hwnd, &client);
    const grip = self.gripHeight();
    const width = client.right;
    const height = client.bottom - grip;
    if (width <= 0 or height <= 0) return;

    try context.makeCurrent();
    defer wgl.Context.releaseCurrent();
    cimgui.c.ImGui_SetCurrentContext(ig_context);
    const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
    io.DisplaySize = .{ .x = @floatFromInt(width), .y = @floatFromInt(height) };
    io.DisplayFramebufferScale = .{ .x = 1, .y = 1 };

    // Twice, because some of Dear ImGui's changes only show a frame later.
    for (0..2) |_| {
        cimgui.ImGui_ImplOpenGL3_NewFrame();
        const now: std.Io.Timestamp = .now(global.io(), .awake);
        io.DeltaTime = if (self.last_frame) |last| delta: {
            const ns: f64 = @floatFromInt(last.durationTo(now).nanoseconds);
            break :delta @max(0.00001, @as(f32, @floatCast(ns / std.time.ns_per_s)));
        } else 1.0 / 60.0;
        self.last_frame = now;
        cimgui.c.ImGui_NewFrame();
        if (surface.core_surface.inspector) |inspector| inspector.render(&surface.core_surface);
        cimgui.c.ImGui_Render();
    }

    // The origin is at the bottom, so this leaves the grip at the top.
    const config = &surface.app.config;
    glDisable(GL_SCISSOR_TEST);
    clear(@import("Window.zig").Chrome.colorRef(config.background));
    const line = @max(1, @divTrunc(grip, 5));
    glEnable(GL_SCISSOR_TEST);
    glScissor(0, height + @divTrunc(grip - line, 2), width, line);
    clear(if (config.@"split-divider-color") |color|
        @import("Window.zig").Chrome.colorRef(color)
    else
        TabBar.Palette.init(config).separator);
    glDisable(GL_SCISSOR_TEST);

    cimgui.ImGui_ImplOpenGL3_RenderDrawData(cimgui.c.ImGui_GetDrawData());
    if (!SwapBuffers(context.hdc).toBool()) return error.SwapBuffersFailed;
}

fn clear(color: c.COLORREF) void {
    glClearColor(channel(color, 0), channel(color, 8), channel(color, 16), 1);
    glClear(GL_COLOR_BUFFER_BIT);
}

fn channel(color: c.COLORREF, comptime shift: u5) f32 {
    return @as(f32, @floatFromInt((color >> shift) & 0xFF)) / 255.0;
}

/// The ImGui input state, with our context made current.
fn events(self: *Inspector) ?*cimgui.c.ImGuiIO {
    cimgui.c.ImGui_SetCurrentContext(self.ig_context orelse return null);
    self.refresh();
    return cimgui.c.ImGui_GetIO();
}

fn point(lparam: c.LPARAM) c.POINT {
    return .{
        .x = @as(i16, @bitCast(c.loword(lparam))),
        .y = @as(i16, @bitCast(c.hiword(lparam))),
    };
}

fn mouseMove(self: *Inspector, pt: c.POINT) void {
    if (self.dragging) return self.drag();
    const io = self.events() orelse return;
    cimgui.c.ImGuiIO_AddMousePosEvent(
        io,
        @floatFromInt(pt.x),
        @floatFromInt(pt.y - self.gripHeight()),
    );
}

fn mouseButton(self: *Inspector, button: u3, down: bool, pt: c.POINT) void {
    const hwnd = self.hwnd orelse return;
    const bit = @as(u8, 1) << button;
    if (down) {
        _ = c.SetFocus(hwnd);
        _ = c.SetCapture(hwnd);
        if (button == cimgui.c.ImGuiMouseButton_Left and pt.y < self.gripHeight()) {
            self.dragging = true;
            return;
        }
    } else if (self.dragging) {
        _ = c.ReleaseCapture();
        return;
    }
    self.mouseMove(pt);
    if (down) self.buttons |= bit else self.buttons &= ~bit;
    if (self.events()) |io| cimgui.c.ImGuiIO_AddMouseButtonEvent(io, button, down);
    if (self.buttons == 0 and c.GetCapture() == hwnd) _ = c.ReleaseCapture();
}

/// Another window took the mouse, so we don't see the buttons go up.
fn captureLost(self: *Inspector) void {
    self.dragging = false;
    const buttons = self.buttons;
    self.buttons = 0;
    if (buttons == 0) return;
    const io = self.events() orelse return;
    for (0..3) |i| {
        if (buttons & (@as(u8, 1) << @intCast(i)) == 0) continue;
        cimgui.c.ImGuiIO_AddMouseButtonEvent(io, @intCast(i), false);
    }
}

/// Move the divider to the mouse.
fn drag(self: *Inspector) void {
    const surface = self.surface orelse return;
    const parent = surface.window.hwnd orelse return;
    const full = surface.window.leafRect(surface) orelse return;
    var pt: c.POINT = .{};
    if (!c.GetCursorPos(&pt).toBool() or !c.ScreenToClient(parent, &pt).toBool()) return;
    const height = full.bottom - full.top;
    if (height <= 0) return;
    const y: f32 = @floatFromInt(pt.y - full.top - @divTrunc(self.gripHeight(), 2));
    const ratio = std.math.clamp(y / @as(f32, @floatFromInt(height)), 0.05, 0.95);
    self.ratio = @floatCast(ratio);
    surface.window.relayout();
}

fn wheel(self: *Inspector, wparam: c.WPARAM, horizontal: bool) void {
    const io = self.events() orelse return;
    const ticks: f32 = @as(f32, @floatFromInt(@as(i16, @bitCast(c.hiword(@bitCast(wparam)))))) / 120.0;
    if (horizontal) {
        cimgui.c.ImGuiIO_AddMouseWheelEvent(io, -ticks, 0);
    } else {
        cimgui.c.ImGuiIO_AddMouseWheelEvent(io, 0, ticks);
    }
}

/// Returns true if a keybind handled the key. It may have closed us.
fn keyMessage(self: *Inspector, msg: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) bool {
    const surface = self.surface orelse return false;
    if (!surface.initialized) return false;
    var buf: [32]u8 = undefined;
    const event = key.translate(msg, wparam, lparam, c.GetKeyboardLayout(0), &buf) orelse return false;

    // As with the menu shortcuts on macOS, keybinds keep working in here.
    const mods = event.mods;
    // Keys that type text go to the inspector's own fields.
    const typed = event.utf8.len > 0 and !mods.ctrl and !mods.alt and !mods.super;
    if (event.action != .release and !typed) keybind: {
        const entry = surface.app.config.keybind.set.getEvent(event) orelse break :keybind;
        const leaf = switch (entry.value_ptr.*) {
            .leaf => |v| v,
            else => break :keybind,
        };
        const performed = surface.core_surface.performBindingAction(leaf.action) catch |err| {
            log.warn("error performing action in inspector err={}", .{err});
            return true;
        };
        if (performed) return true;
    }

    const io = self.events() orelse return false;
    cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftShift, mods.shift);
    cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftCtrl, mods.ctrl);
    cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftAlt, mods.alt);
    cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftSuper, mods.super);
    if (event.key.imguiKey()) |imgui_key| {
        cimgui.c.ImGuiIO_AddKeyEvent(io, imgui_key, event.action != .release);
    }
    return false;
}

fn char(self: *Inspector, unit: u16) void {
    const cp = self.char_decoder.push(unit) orelse return;
    if (cp < 0x20 or cp == 0x7F) return;
    var buf: [5]u8 = @splat(0);
    _ = std.unicode.utf8Encode(cp, buf[0..4]) catch return;
    const io = self.events() orelse return;
    cimgui.c.ImGuiIO_AddInputCharactersUTF8(io, &buf);
}

fn focusChanged(self: *Inspector, focused: bool) void {
    if (focused) {
        self.focused = true;
        if (self.surface) |surface| {
            surface.search.focused = false;
            surface.window.surfaceFocused(surface);
        }
    }
    const io = self.events() orelse return;
    cimgui.c.ImGuiIO_AddFocusEvent(io, focused);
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
    const self: *Inspector = @ptrFromInt(ptr);

    switch (msg) {
        c.WM_ERASEBKGND => return 1,
        c.WM_PAINT => {
            _ = c.ValidateRect(hwnd, null);
            self.render() catch |err| log.warn("error drawing inspector err={}", .{err});
            return 0;
        },
        c.WM_TIMER => if (wparam == frame_timer_id) {
            self.refresh();
            return 0;
        },
        c.WM_SIZE => {
            self.refresh();
            return 0;
        },
        c.WM_DPICHANGED_AFTERPARENT => {
            self.updateScale();
            self.refresh();
            return 0;
        },
        c.WM_SETFOCUS => {
            self.focusChanged(true);
            return 0;
        },
        c.WM_KILLFOCUS => {
            self.focusChanged(false);
            return 0;
        },
        c.WM_SETCURSOR => if (c.loword(lparam) == c.HTCLIENT) {
            var pt: c.POINT = .{};
            _ = c.GetCursorPos(&pt);
            _ = c.ScreenToClient(hwnd, &pt);
            const grip = self.dragging or pt.y < self.gripHeight();
            _ = c.SetCursor(c.LoadCursorW(null, if (grip) c.IDC_SIZENS else c.IDC_ARROW));
            return 1;
        },
        c.WM_MOUSEMOVE => {
            self.mouseMove(point(lparam));
            return 0;
        },
        c.WM_LBUTTONDOWN, c.WM_LBUTTONUP => {
            self.mouseButton(cimgui.c.ImGuiMouseButton_Left, msg == c.WM_LBUTTONDOWN, point(lparam));
            return 0;
        },
        c.WM_RBUTTONDOWN, c.WM_RBUTTONUP => {
            self.mouseButton(cimgui.c.ImGuiMouseButton_Right, msg == c.WM_RBUTTONDOWN, point(lparam));
            return 0;
        },
        c.WM_MBUTTONDOWN, c.WM_MBUTTONUP => {
            self.mouseButton(cimgui.c.ImGuiMouseButton_Middle, msg == c.WM_MBUTTONDOWN, point(lparam));
            return 0;
        },
        c.WM_CAPTURECHANGED => {
            self.captureLost();
            return 0;
        },
        c.WM_MOUSEWHEEL => {
            self.wheel(wparam, false);
            return 0;
        },
        c.WM_MOUSEHWHEEL => {
            self.wheel(wparam, true);
            return 0;
        },
        c.WM_KEYDOWN, c.WM_KEYUP, c.WM_SYSKEYDOWN, c.WM_SYSKEYUP => {
            // The keybind may have destroyed us, so touch nothing after it.
            if (self.keyMessage(msg, wparam, lparam)) return 0;
            if (msg == c.WM_KEYDOWN or msg == c.WM_KEYUP) return 0;
        },
        c.WM_CHAR => {
            self.char(@truncate(wparam));
            return 0;
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}
