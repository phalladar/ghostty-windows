//! Window transparency for `background-opacity`. The renderer writes alpha
//! itself, but GDI always writes zero alpha, so everything we draw with GDI
//! in a transparent window needs its alpha set afterwards.
const configpkg = @import("../../config.zig");
const Window = @import("Window.zig");
const c = @import("c.zig");

/// Opacity of the background from 0 to 255.
pub fn opacity(config: *const configpkg.Config) u8 {
    return @intFromFloat(@round(@max(0, @min(1, config.@"background-opacity")) * 255));
}

/// Make the desktop compositor use the alpha of the window, or ignore it.
pub fn apply(hwnd: c.HWND, config: *const configpkg.Config) void {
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
    const a: u32 = opacity(config);
    var color = config.background;
    color.r = @intCast(color.r * a / 255);
    color.g = @intCast(color.g * a / 255);
    color.b = @intCast(color.b * a / 255);
    return Window.Chrome.colorRef(color);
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
