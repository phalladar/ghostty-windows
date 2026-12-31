//! Keybinds with the `global:` prefix, registered as system-wide hotkeys.
//! Windows takes a registered combination before any window sees it, so this
//! also handles them while Ghostty is active.
const std = @import("std");
const input = @import("../../input.zig");
const App = @import("App.zig");
const c = @import("c.zig");
const keypkg = @import("key.zig");

const log = std.log.scoped(.win32);

/// Registered triggers. The hotkey id is the index.
pub const State = struct {
    triggers: std.ArrayList(input.Binding.Trigger) = .empty,
};

pub fn sync(app: *App) void {
    clear(app);
    const hwnd = app.msg_hwnd orelse return;
    const alloc = app.core_app.alloc;
    const hkl = c.GetKeyboardLayout(0);

    var it = app.config.keybind.set.bindings.iterator();
    while (it.next()) |entry| {
        const flags = switch (entry.value_ptr.*) {
            .leader => continue,
            inline .leaf, .leaf_chained => |leaf| leaf.flags,
        };
        if (!flags.global) continue;

        const trigger = entry.key_ptr.*;
        const hotkey = keypkg.hotkey(trigger, hkl) orelse {
            log.warn("global keybind has no key on this keyboard layout trigger={f}", .{trigger});
            continue;
        };
        app.hotkeys.triggers.ensureUnusedCapacity(alloc, 1) catch return;
        const id: c_int = @intCast(app.hotkeys.triggers.items.len);
        if (!c.RegisterHotKey(hwnd, id, hotkey.mods | c.MOD_NOREPEAT, hotkey.vk).toBool()) {
            log.warn("global keybind is already in use by another program trigger={f}", .{trigger});
            continue;
        }
        app.hotkeys.triggers.appendAssumeCapacity(trigger);
    }
    log.debug("global keybinds registered count={d}", .{app.hotkeys.triggers.items.len});
}

fn clear(app: *App) void {
    const hwnd = app.msg_hwnd orelse return;
    for (0..app.hotkeys.triggers.items.len) |i| _ = c.UnregisterHotKey(hwnd, @intCast(i));
    app.hotkeys.triggers.clearRetainingCapacity();
}

pub fn deinit(app: *App) void {
    clear(app);
    app.hotkeys.triggers.deinit(app.core_app.alloc);
    app.hotkeys = .{};
}

pub fn pressed(app: *App, id: usize) void {
    if (app.quitting or id >= app.hotkeys.triggers.items.len) return;
    // Look the binding up again, because a config reload frees the old one.
    const entry = app.config.keybind.set.get(app.hotkeys.triggers.items[id]) orelse return;
    const leaf: input.Binding.Set.GenericLeaf = switch (entry.value_ptr.*) {
        .leader => return,
        inline .leaf, .leaf_chained => |leaf| leaf.generic(),
    };
    app.core_app.performAllChainedAction(app, leaf.actionsSlice());
}
