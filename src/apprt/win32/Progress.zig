//! The progress bar at the top of a terminal, for OSC 9;4.
const Progress = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("../../terminal/main.zig");
const Overlay = @import("Overlay.zig");
const Surface = @import("Surface.zig");
const c = @import("c.zig");

const Report = terminal.osc.Command.ProgressReport;

const height = 2;
const timer_id: c.UINT_PTR = 2;
const timer_ms = 15;
/// A program that stops reporting has probably ended.
const timeout_ms = 15 * std.time.ms_per_s;
const change_ms = 200;
const bounce_ms = 1200;

const COLOR_HIGHLIGHT: c_int = 13;
extern "user32" fn GetSysColor(index: c_int) callconv(.winapi) c.COLORREF;

surface: ?*Surface = null,
report: ?Report = null,
/// Behind the bar while the amount isn't known. Its window has the timer.
track: Overlay = .{},
bar: Overlay = .{},
/// The amount shown when the last report came, up to 1.
from: f32 = 0,
start: u64 = 0,
/// When the bouncing began.
bounce: u64 = 0,
/// The last position, to skip steps that change nothing.
placed: c.RECT = .{},

pub fn deinit(self: *Progress, alloc: Allocator) void {
    self.report = null;
    self.track.deinit(alloc);
    self.bar.deinit(alloc);
}

pub fn set(self: *Progress, surface: *Surface, report: Report) void {
    if (report.state == .remove or !surface.app.config.@"progress-style") return self.hide();
    const now = c.GetTickCount64();
    self.surface = surface;
    self.from = if (self.report != null) self.amount(now) orelse 0 else 0;
    if (self.report == null or percent(self.report.?) != null) self.bounce = now;
    self.start = now;
    self.report = report;

    const color: c.COLORREF = switch (report.state) {
        .@"error" => 0x303BFF,
        .pause => 0x0095FF,
        else => GetSysColor(COLOR_HIGHLIGHT),
    };
    self.track.background = color;
    self.track.setAlpha(77);
    self.bar.background = color;
    self.layout();
    const hwnd = self.track.hwnd orelse return;
    if (!self.bar.visible()) return;
    _ = c.InvalidateRect(self.bar.hwnd.?, null, .FALSE);
    _ = c.InvalidateRect(hwnd, null, .FALSE);
    _ = c.SetTimer(hwnd, timer_id, timer_ms, tick);
}

fn hide(self: *Progress) void {
    self.report = null;
    if (self.track.hwnd) |hwnd| _ = c.KillTimer(hwnd, timer_id);
    self.track.hide();
    self.bar.hide();
}

/// Null if the program didn't say how far it is.
fn percent(report: Report) ?u8 {
    if (report.progress) |v| return @min(v, 100);
    return if (report.state == .pause) 100 else null;
}

fn amount(self: *const Progress, now: u64) ?f32 {
    const target = percent(self.report orelse return null) orelse return null;
    const to = @as(f32, @floatFromInt(target)) / 100;
    return self.from + (to - self.from) * ease(now - self.start, change_ms);
}

/// Slow at both ends. Goes from 0 to 1 and stays there.
fn ease(elapsed: u64, duration: u64) f32 {
    if (elapsed >= duration) return 1;
    const t = @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(duration));
    return t * t * (3 - 2 * t);
}

/// The position of the bouncing bar, from 0 at the left to 1 at the right.
fn bounceAt(elapsed: u64) f32 {
    const t = elapsed % (2 * bounce_ms);
    return ease(if (t < bounce_ms) t else 2 * bounce_ms - t, bounce_ms);
}

pub fn layout(self: *Progress) void {
    if (self.report == null) return;
    self.placed = .{};
    self.place();
}

fn place(self: *Progress) void {
    const surface = self.surface orelse return;
    const parent = surface.hwnd orelse return;
    const width: i32 = @intCast(surface.size.width);
    const h = @max(1, Overlay.scale(height, c.GetDpiForWindow(parent)));
    const now = c.GetTickCount64();
    const full: f32 = @floatFromInt(width);

    var rect: c.RECT = .{ .left = 0, .top = 0, .right = width, .bottom = h };
    const known = self.amount(now);
    if (known) |v| {
        rect.right = @intFromFloat(@round(full * v));
    } else {
        rect.left = @intFromFloat(@round(full * 0.75 * bounceAt(now - self.bounce)));
        rect.right = rect.left + @divTrunc(width, 4);
    }
    if (std.meta.eql(rect, self.placed)) return;
    self.placed = rect;

    // The track is made even if it stays hidden, because it has the timer.
    self.track.place(parent, surface.app.instance, .{
        .left = 0,
        .top = 0,
        .right = if (known == null) width else 0,
        .bottom = h,
    });
    self.bar.place(parent, surface.app.instance, rect);
}

fn tick(hwnd: c.HWND, _: c.UINT, _: c.UINT_PTR, _: c.DWORD) callconv(.winapi) void {
    const ptr: usize = @bitCast(c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA));
    if (ptr == 0) return;
    const track: *Overlay = @ptrFromInt(ptr);
    const self: *Progress = @alignCast(@fieldParentPtr("track", track));
    if (c.GetTickCount64() - self.start >= timeout_ms) return self.hide();
    // Nothing to move while the tab is hidden.
    const parent = (self.surface orelse return).hwnd orelse return;
    if (c.IsWindowVisible(parent).toBool()) self.place();
}

test "progress bar movement" {
    const testing = std.testing;
    try testing.expectEqual(@as(f32, 0), bounceAt(0));
    try testing.expectEqual(@as(f32, 1), bounceAt(bounce_ms));
    try testing.expectEqual(@as(f32, 0.5), bounceAt(bounce_ms + bounce_ms / 2));
    try testing.expectEqual(@as(f32, 0), bounceAt(2 * bounce_ms));
    try testing.expectEqual(@as(?u8, 100), percent(.{ .state = .pause }));
    try testing.expectEqual(@as(?u8, null), percent(.{ .state = .indeterminate }));
    try testing.expectEqual(@as(?u8, 100), percent(.{ .state = .set, .progress = 200 }));
}
