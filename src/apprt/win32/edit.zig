//! A single line text field for our own panels. Enter, escape and the arrow
//! keys are offered to the parent window first.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c.zig");
const clipboard = @import("clipboard.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// Sent to the parent with the wparam and lparam of WM_KEYDOWN. The parent
/// returns non-zero if it handled the key.
pub const WM_GHOSTTY_EDIT_KEY = c.WM_APP + 0x70;

pub const WM_COMMAND: c.UINT = 0x0111;
pub const WM_CTLCOLOREDIT: c.UINT = 0x0133;
pub const EN_SETFOCUS: u16 = 0x0100;
pub const EN_KILLFOCUS: u16 = 0x0200;
pub const EN_CHANGE: u16 = 0x0300;

const WM_SETFONT: c.UINT = 0x0030;
const EM_SETSEL: c.UINT = 0x00B1;
const EM_SETCUEBANNER: c.UINT = 0x1501;
const ES_AUTOHSCROLL: c.DWORD = 0x0080;

extern "user32" fn SendMessageW(hwnd: c.HWND, msg: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.winapi) c.LRESULT;
extern "user32" fn CallWindowProcW(prev: *const anyopaque, hwnd: c.HWND, msg: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.winapi) c.LRESULT;
extern "user32" fn GetWindowTextLengthW(hwnd: c.HWND) callconv(.winapi) c_int;
extern "user32" fn GetWindowTextW(hwnd: c.HWND, buf: [*]u16, max: c_int) callconv(.winapi) c_int;
extern "user32" fn GetParent(hwnd: c.HWND) callconv(.winapi) ?c.HWND;

/// The window procedure of the system's EDIT class. The same for all fields.
var system_proc: usize = 0;

pub fn create(parent: c.HWND, instance: ?c.HINSTANCE) ?c.HWND {
    const hwnd = c.CreateWindowExW(
        0,
        L("EDIT"),
        null,
        c.WS_CHILD | c.WS_VISIBLE | ES_AUTOHSCROLL,
        0,
        0,
        0,
        0,
        parent,
        null,
        instance,
        null,
    ) orelse return null;
    system_proc = @bitCast(c.SetWindowLongPtrW(hwnd, c.GWLP_WNDPROC, @bitCast(@intFromPtr(&wndProc))));
    return hwnd;
}

pub fn setFont(hwnd: c.HWND, font: c.HFONT) void {
    _ = SendMessageW(hwnd, WM_SETFONT, @intFromPtr(font), 1);
}

/// Set the text shown while the field is empty.
pub fn setCue(hwnd: c.HWND, cue: [:0]const u16) void {
    _ = SendMessageW(hwnd, EM_SETCUEBANNER, 1, @bitCast(@intFromPtr(cue.ptr)));
}

pub fn selectAll(hwnd: c.HWND) void {
    _ = SendMessageW(hwnd, EM_SETSEL, 0, -1);
}

pub fn setText(alloc: Allocator, hwnd: c.HWND, value: []const u8) !void {
    const wide = try clipboard.utf16FromUtf8(alloc, value);
    defer alloc.free(wide);
    _ = c.SetWindowTextW(hwnd, wide);
}

/// The text in the field. The caller owns the memory.
pub fn text(alloc: Allocator, hwnd: c.HWND) ![]u8 {
    const len: usize = @intCast(@max(0, GetWindowTextLengthW(hwnd)));
    const buf = try alloc.alloc(u16, len + 1);
    defer alloc.free(buf);
    const n: usize = @intCast(@max(0, GetWindowTextW(hwnd, buf.ptr, @intCast(buf.len))));
    return try std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..n]);
}

fn wndProc(
    hwnd: c.HWND,
    msg: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    switch (msg) {
        c.WM_KEYDOWN => if (GetParent(hwnd)) |parent| {
            // The parent may destroy us, so don't touch anything after this.
            if (SendMessageW(parent, WM_GHOSTTY_EDIT_KEY, wparam, lparam) != 0) return 0;
        },
        // The field beeps for control characters that it doesn't use.
        c.WM_CHAR => switch (wparam) {
            0x01, 0x03, 0x08, 0x16, 0x18, 0x1A => {},
            0x00, 0x02, 0x04...0x07, 0x09...0x15, 0x17, 0x19, 0x1B...0x1F => return 0,
            else => {},
        },
        else => {},
    }
    return CallWindowProcW(@ptrFromInt(system_proc), hwnd, msg, wparam, lparam);
}
