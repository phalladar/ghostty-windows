const internal_os = @import("../os/main.zig");

pub const App = @import("win32/App.zig");
pub const Surface = @import("win32/Surface.zig");
pub const resourcesDir = internal_os.resourcesDir;

pub const c = @import("win32/c.zig");
pub const clipboard = @import("win32/clipboard.zig");
pub const ime = @import("win32/ime.zig");
pub const ipc = @import("win32/ipc.zig");
pub const key = @import("win32/key.zig");

test {
    @import("std").testing.refAllDecls(@This());

    // Files with tests that nothing above references.
    _ = @import("win32/accessibility.zig");
    _ = @import("win32/backdrop.zig");
    _ = @import("win32/CommandPalette.zig");
    _ = @import("win32/quick.zig");
    _ = @import("win32/SplitView.zig");
    _ = @import("win32/state.zig");
    _ = @import("win32/drop.zig");
    _ = @import("win32/Search.zig");
    _ = @import("win32/SplitHandle.zig");
    _ = @import("win32/Progress.zig");
    _ = @import("win32/TabBar.zig");
    _ = @import("win32/TabMenu.zig");
    _ = @import("win32/Overlay.zig");
    _ = @import("win32/links.zig");
    _ = @import("win32/TabOverview.zig");
    _ = @import("win32/undo.zig");
    _ = @import("win32/Window.zig");
}
