//! The OpenGL device on Windows.
//!
//! WGL contexts are created from a window's device context, so unlike EGL
//! there is no state to share between surfaces. This only exists to satisfy
//! the app-scoped device contract; see `wgl.zig` for the contexts.
const WglDevice = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Options used when creating the device. WGL has none.
pub const Options = struct {};

pub fn init(alloc: Allocator, options: Options) !*WglDevice {
    _ = options;
    const self = try alloc.create(WglDevice);
    self.* = .{};
    return self;
}

pub fn deinit(self: *WglDevice, alloc: Allocator) void {
    alloc.destroy(self);
}
