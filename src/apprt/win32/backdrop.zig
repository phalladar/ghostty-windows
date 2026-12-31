//! Window transparency for `background-opacity`. The renderer writes alpha
//! itself, but GDI always writes zero alpha, so everything we draw with GDI
//! in a transparent window needs its alpha set afterwards.
const std = @import("std");
const configpkg = @import("../../config.zig");
const Window = @import("Window.zig");
const c = @import("c.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// Opacity of the background from 0 to 255.
pub fn opacity(config: *const configpkg.Config) u8 {
    return @intFromFloat(@round(@max(0, @min(1, config.@"background-opacity")) * 255));
}

pub fn blurred(config: *const configpkg.Config) bool {
    return opacity(config) < 255 and config.@"background-blur".enabled();
}

/// Blur what is behind the window. Windows has no documented way to do this
/// for a window with its own alpha, so do nothing if the function is gone.
fn setBlur(hwnd: c.HWND, enable: bool) void {
    const user32 = c.GetModuleHandleW(L("user32.dll")) orelse return;
    const proc = c.GetProcAddress(user32, "SetWindowCompositionAttribute") orelse return;
    const setAttribute: c.SetWindowCompositionAttribute = @ptrCast(@alignCast(proc));
    var policy: c.ACCENT_POLICY = .{
        .AccentState = if (enable) c.ACCENT_ENABLE_BLURBEHIND else c.ACCENT_DISABLED,
    };
    const data: c.WINDOWCOMPOSITIONATTRIBDATA = .{
        .Attrib = c.WCA_ACCENT_POLICY,
        .pvData = &policy,
        .cbData = @sizeOf(c.ACCENT_POLICY),
    };
    _ = setAttribute(hwnd, &data);
}

/// Make the desktop compositor use the alpha of the window, or ignore it.
/// `was_blurred` is the previous result, which this returns anew.
pub fn apply(hwnd: c.HWND, config: *const configpkg.Config, was_blurred: bool) bool {
    const blur = blurred(config);
    if (blur != was_blurred) setBlur(hwnd, blur);
    setTransparent(hwnd, config);
    return blur;
}

fn setTransparent(hwnd: c.HWND, config: *const configpkg.Config) void {
    if (opacity(config) == 255) {
        const bb: c.DWM_BLURBEHIND = .{ .dwFlags = c.DWM_BB_ENABLE };
        _ = c.DwmEnableBlurBehindWindow(hwnd, &bb);
        return;
    }
    // An empty region gives us the alpha without any blur.
    const region = c.CreateRectRgn(0, 0, -1, -1) orelse return;
    defer _ = c.DeleteObject(region);
    const bb: c.DWM_BLURBEHIND = .{
        .dwFlags = c.DWM_BB_ENABLE | c.DWM_BB_BLURREGION,
        .fEnable = .TRUE,
        .hRgnBlur = region,
    };
    _ = c.DwmEnableBlurBehindWindow(hwnd, &bb);
}

/// The background color as it must be drawn for the given opacity.
pub fn premultiplied(config: *const configpkg.Config) c.COLORREF {
    const a = @as(f32, @floatFromInt(opacity(config))) / 255;
    const linear = config.@"alpha-blending".isLinear();
    var color = config.background;
    color.r = scaled(color.r, a, linear);
    color.g = scaled(color.g, a, linear);
    color.b = scaled(color.b, a, linear);
    return Window.Chrome.colorRef(color);
}

/// Multiply a channel by alpha in the color space the renderer uses.
fn scaled(channel: u8, a: f32, linear: bool) u8 {
    const v = @as(f32, @floatFromInt(channel)) / 255;
    const result = if (linear) encode(decode(v) * a) else v * a;
    return @intFromFloat(@round(@max(0, @min(1, result)) * 255));
}

fn decode(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn encode(v: f32) f32 {
    return if (v <= 0.0031308) v * 12.92 else std.math.pow(f32, v, 1.0 / 2.4) * 1.055 - 0.055;
}

test "scale a channel like the renderer" {
    const testing = std.testing;
    try testing.expectEqual(@as(u8, 20), scaled(40, 0.5, false));
    try testing.expectEqual(@as(u8, 40), scaled(40, 1, true));
    try testing.expectEqual(@as(u8, 26), scaled(40, 0.5, true));
}

/// A drawing buffer whose alpha can be set before it goes on screen.
pub const Buffer = struct {
    handle: c.HPAINTBUFFER,
    hdc: c.HDC,

    pub fn begin(target: c.HDC, rect: c.RECT) ?Buffer {
        var hdc: ?c.HDC = null;
        const handle = c.BeginBufferedPaint(target, &rect, c.BPBF_TOPDOWNDIB, null, &hdc) orelse return null;
        return .{ .handle = handle, .hdc = hdc orelse {
            _ = c.EndBufferedPaint(handle, .FALSE);
            return null;
        } };
    }

    pub fn setAlpha(self: Buffer, rect: ?c.RECT, alpha: u8) void {
        _ = c.BufferedPaintSetAlpha(self.handle, if (rect) |*r| r else null, alpha);
    }

    pub fn end(self: Buffer) void {
        _ = c.EndBufferedPaint(self.handle, .TRUE);
    }
};
