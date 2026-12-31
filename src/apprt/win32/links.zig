//! Opens links from terminal output. A target that could run code is blocked
//! and one for another program needs a confirmation, as on macOS.

const std = @import("std");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const internal_os = @import("../../os/main.zig");
const c = @import("c.zig");
const App = @import("App.zig");
const Window = @import("Window.zig");
const clipboard = @import("clipboard.zig");
const dialogs = @import("dialogs.zig");

const log = std.log.scoped(.win32);

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const WM_GHOSTTY_LINK = c.WM_APP + 6;

/// Longer targets are cut in the dialogs.
const max_shown = 1000;
const max_line = 40;

const ASSOCF_IS_PROTOCOL: c.UINT = 0x1000;
const ASSOCSTR_FRIENDLYAPPNAME: c_int = 4;

const AssocQueryStringFn = *const fn (
    flags: c.UINT,
    str: c_int,
    assoc: c.LPCWSTR,
    extra: ?c.LPCWSTR,
    out: ?[*]u16,
    len: *c.UINT,
) callconv(.winapi) c.HRESULT;

extern "kernel32" fn LoadLibraryW(name: c.LPCWSTR) callconv(.winapi) ?c.HINSTANCE;
extern "kernel32" fn GetProcAddress(module: c.HINSTANCE, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;

/// A link that waits for its dialog.
pub const Pending = struct {
    url: []u8,
    window: ?*Window,
    reason: internal_os.WindowsLinkError,
};

/// The core calls this with the renderer lock held, so the dialogs have to
/// wait for the message loop.
pub fn open(app: *App, window: ?*Window, value: apprt.action.OpenUrl) void {
    internal_os.openWindows(value.kind, value.url) catch |err| switch (err) {
        error.UnsafeCharacter,
        error.MalformedURL,
        error.UnsupportedScheme,
        error.RemoteFile,
        error.InaccessibleFile,
        error.UnsafeFile,
        => |reason| {
            const hwnd = app.msg_hwnd orelse return;
            const url = app.core_app.alloc.dupe(u8, value.url) catch return;
            deinit(app);
            app.link = .{ .url = url, .window = window, .reason = reason };
            _ = c.PostMessageW(hwnd, WM_GHOSTTY_LINK, 0, 0);
        },
        else => log.warn("error opening link err={}", .{err}),
    };
}

pub fn deinit(app: *App) void {
    const link = app.link orelse return;
    app.link = null;
    app.core_app.alloc.free(link.url);
}

pub fn show(app: *App) void {
    const link = app.link orelse return;
    app.link = null;
    const alloc = app.core_app.alloc;
    defer alloc.free(link.url);
    showLink(app, link) catch |err| log.warn("error showing link dialog err={}", .{err});
}

fn showLink(app: *App, link: Pending) !void {
    const alloc = app.core_app.alloc;
    const owner: ?c.HWND = owner: {
        const window = link.window orelse break :owner null;
        if (app.quick.window != window and
            std.mem.indexOfScalar(*Window, app.windows.items, window) == null) break :owner null;
        break :owner window.hwnd;
    };

    const target = try displayString(alloc, link.url);
    defer alloc.free(target);
    const start = cut(target);
    const more: []const u8 = if (start.len < target.len) "\u{2026}" else "";
    const shown = try wrap(alloc, start);
    defer alloc.free(shown);

    if (link.reason == error.UnsupportedScheme) {
        var name_buf: [256]u8 = undefined;
        const handler = handlerName(link.url, &name_buf);
        const text = try std.fmt.allocPrint(
            alloc,
            "This link will open in {s}. Only continue if you recognize and trust the destination.\n\n{s}{s}",
            .{ handler orelse "the default application", shown, more },
        );
        defer alloc.free(text);
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, text);
        defer alloc.free(wide);
        if (!dialogs.confirm(owner, .{
            .main = L("Open Link from Terminal Output?"),
            .content = wide,
            .yes = L("Open Link"),
            .default_yes = false,
            .fit_content = true,
        })) return;
        try internal_os.openWindowsConfirmed(link.url);
        return;
    }

    const text = try std.fmt.allocPrint(alloc, "{s}\n\n{s}{s}", .{ message(link.reason), shown, more });
    defer alloc.free(text);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, text);
    defer alloc.free(wide);
    if (!dialogs.confirm(owner, .{
        .main = L("Ghostty Blocked This Link"),
        .content = wide,
        .yes = L("Copy Link"),
        .no = L("OK"),
        .default_yes = false,
        .fit_content = true,
    })) return;
    try clipboard.writeText(alloc, app.msg_hwnd, target);
}

fn message(reason: internal_os.WindowsLinkError) []const u8 {
    return switch (reason) {
        error.UnsafeCharacter => "The target contains invisible or line-breaking characters.",
        error.MalformedURL, error.UnsupportedScheme => "The target is not a valid URL.",
        error.RemoteFile => "The target is a file on another computer.",
        error.InaccessibleFile => "The local target does not exist or cannot be read.",
        error.UnsafeFile => "Opening this local target could execute code.",
    };
}

/// The name of the program that opens a link, if one is registered.
fn handlerName(url: []const u8, buf: []u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return null;
    var scheme: [64:0]u16 = undefined;
    if (colon >= scheme.len) return null;
    // The scheme was checked, it is ASCII.
    for (url[0..colon], 0..) |b, i| scheme[i] = b;
    scheme[colon] = 0;

    const module = LoadLibraryW(L("shlwapi.dll")) orelse return null;
    const proc = GetProcAddress(module, "AssocQueryStringW") orelse return null;
    const query: AssocQueryStringFn = @ptrCast(proc);
    var name: [80]u16 = undefined;
    var len: c.UINT = name.len;
    const hr = query(ASSOCF_IS_PROTOCOL, ASSOCSTR_FRIENDLYAPPNAME, scheme[0..colon :0].ptr, null, &name, &len);
    if (hr != 0 or len < 2 or len > name.len) return null;
    // The length includes the final zero.
    const end = std.unicode.utf16LeToUtf8(buf, name[0 .. len - 1]) catch return null;
    return buf[0..end];
}

/// One line that shows characters that would be invisible.
fn displayString(alloc: Allocator, url: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < url.len) {
        const len: usize = std.unicode.utf8ByteSequenceLength(url[i]) catch 0;
        const end = @min(i + len, url.len);
        const cp: ?u21 = if (len == 0 or end - i < len)
            null
        else
            std.unicode.utf8Decode(url[i..end]) catch null;
        if (cp) |v| if (!internal_os.unsafeLinkCodepoint(v)) {
            try out.appendSlice(alloc, url[i..end]);
            i = end;
            continue;
        };
        var buf: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "\\u{{{X}}}", .{cp orelse url[i]}) catch unreachable;
        try out.appendSlice(alloc, text);
        i = if (cp != null) end else i + 1;
    }
    return try out.toOwnedSlice(alloc);
}

/// Break a target into short lines. A dialog leaves out both ends of a long
/// line, and with them the scheme.
fn wrap(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var count: usize = 0;
    for (text) |b| {
        if (b & 0xC0 != 0x80) {
            if (count > 0 and count % max_line == 0) try out.append(alloc, '\n');
            count += 1;
        }
        try out.append(alloc, b);
    }
    return try out.toOwnedSlice(alloc);
}

fn cut(text: []const u8) []const u8 {
    if (text.len <= max_shown) return text;
    var end: usize = max_shown;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

test "link display string" {
    const testing = std.testing;
    const alloc = testing.allocator;
    for ([_][2][]const u8{
        .{ "https://example.com/ä", "https://example.com/ä" },
        .{ "a\nb", "a\\u{A}b" },
        .{ "a\u{202E}b", "a\\u{202E}b" },
        .{ "a\xFFb", "a\\u{FF}b" },
        .{ "a\xE2", "a\\u{E2}" },
    }) |case| {
        const shown = try displayString(alloc, case[0]);
        defer alloc.free(shown);
        try testing.expectEqualStrings(case[1], shown);
    }

    var long: [1 + 2 * max_shown]u8 = undefined;
    long[0] = 'a';
    for (long[1..], 0..) |*b, i| b.* = "ä"[i % 2];
    const shown = cut(&long);
    try testing.expect(shown.len <= max_shown);
    try testing.expect(std.unicode.utf8ValidateSlice(shown));

    const wrapped = try wrap(alloc, shown);
    defer alloc.free(wrapped);
    try testing.expect(std.unicode.utf8ValidateSlice(wrapped));
    var lines = std.mem.splitScalar(u8, wrapped, '\n');
    var total: usize = 0;
    while (lines.next()) |line| {
        try testing.expect(try std.unicode.utf8CountCodepoints(line) <= max_line);
        total += line.len;
    }
    try testing.expectEqual(shown.len, total);
}
