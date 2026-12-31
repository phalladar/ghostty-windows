//! Dropping files and text on a terminal. WM_DROPFILES only knows files, so
//! this is an OLE drop target.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Surface = @import("Surface.zig");
const c = @import("c.zig");
const clipboard = @import("clipboard.zig");
const taskbarpkg = @import("taskbar.zig");

const log = std.log.scoped(.win32);
const GUID = taskbarpkg.GUID;

/// Posted to the surface once it holds the dropped text, so that a question
/// about unsafe text doesn't block the program it came from.
pub const WM_GHOSTTY_DROP = c.WM_APP + 0x51;

const S_OK: c.HRESULT = 0;
const E_NOINTERFACE: c.HRESULT = @bitCast(@as(u32, 0x80004002));
const CF_HDROP: u16 = 15;
const DVASPECT_CONTENT: c.DWORD = 1;
const TYMED_HGLOBAL: c.DWORD = 1;
const DROPEFFECT_NONE: c.DWORD = 0;
const DROPEFFECT_COPY: c.DWORD = 1;
const DROPEFFECT_LINK: c.DWORD = 4;

const IID_IUnknown: GUID = .{
    .data1 = 0x00000000,
    .data2 = 0x0000,
    .data3 = 0x0000,
    .data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};

const IID_IDropTarget: GUID = .{
    .data1 = 0x00000122,
    .data2 = 0x0000,
    .data3 = 0x0000,
    .data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};

const FORMATETC = extern struct {
    cfFormat: u16,
    ptd: ?*anyopaque = null,
    dwAspect: c.DWORD = DVASPECT_CONTENT,
    lindex: i32 = -1,
    tymed: c.DWORD = TYMED_HGLOBAL,
};

const STGMEDIUM = extern struct {
    tymed: c.DWORD = 0,
    handle: ?*anyopaque = null,
    pUnkForRelease: ?*anyopaque = null,
};

const IDataObject = extern struct {
    vtable: *const VTable,

    const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const anyopaque,
        GetData: *const fn (*IDataObject, *const FORMATETC, *STGMEDIUM) callconv(.winapi) c.HRESULT,
        GetDataHere: *const anyopaque,
        QueryGetData: *const fn (*IDataObject, *const FORMATETC) callconv(.winapi) c.HRESULT,
    };

    fn has(self: *IDataObject, format: u16) bool {
        const etc: FORMATETC = .{ .cfFormat = format };
        return self.vtable.QueryGetData(self, &etc) == S_OK;
    }

    fn get(self: *IDataObject, format: u16) ?STGMEDIUM {
        const etc: FORMATETC = .{ .cfFormat = format };
        var medium: STGMEDIUM = .{};
        if (self.vtable.GetData(self, &etc, &medium) != S_OK) return null;
        if (medium.tymed == TYMED_HGLOBAL and medium.handle != null) return medium;
        ReleaseStgMedium(&medium);
        return null;
    }
};

extern "ole32" fn RegisterDragDrop(hwnd: c.HWND, target: *Target) callconv(.winapi) c.HRESULT;
extern "ole32" fn RevokeDragDrop(hwnd: c.HWND) callconv(.winapi) c.HRESULT;
extern "ole32" fn ReleaseStgMedium(medium: *STGMEDIUM) callconv(.winapi) void;
pub extern "ole32" fn OleInitialize(reserved: ?*anyopaque) callconv(.winapi) c.HRESULT;
pub extern "ole32" fn OleUninitialize() callconv(.winapi) void;

/// Lives in the surface, which revokes it before it is destroyed, so it
/// doesn't count references.
pub const Target = extern struct {
    vtable: *const VTable = &target_vtable,
    surface: ?*Surface = null,
    accepts: bool = false,

    const VTable = extern struct {
        QueryInterface: *const fn (*Target, *const GUID, *?*anyopaque) callconv(.winapi) c.HRESULT,
        AddRef: *const fn (*Target) callconv(.winapi) u32,
        Release: *const fn (*Target) callconv(.winapi) u32,
        DragEnter: *const fn (*Target, *IDataObject, c.DWORD, c.POINT, *c.DWORD) callconv(.winapi) c.HRESULT,
        DragOver: *const fn (*Target, c.DWORD, c.POINT, *c.DWORD) callconv(.winapi) c.HRESULT,
        DragLeave: *const fn (*Target) callconv(.winapi) c.HRESULT,
        Drop: *const fn (*Target, *IDataObject, c.DWORD, c.POINT, *c.DWORD) callconv(.winapi) c.HRESULT,
    };

    pub fn register(self: *Target, surface: *Surface, hwnd: c.HWND) void {
        self.surface = surface;
        const hr = RegisterDragDrop(hwnd, self);
        if (hr == S_OK) return;
        log.warn("RegisterDragDrop failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        self.surface = null;
        // Files still work this way.
        c.DragAcceptFiles(hwnd, .TRUE);
    }

    pub fn revoke(self: *Target, hwnd: c.HWND) void {
        if (self.surface == null) return;
        self.surface = null;
        _ = RevokeDragDrop(hwnd);
    }

    fn choose(self: *const Target, effect: *c.DWORD) void {
        const allowed = effect.*;
        effect.* = if (!self.accepts)
            DROPEFFECT_NONE
        else if (allowed & DROPEFFECT_COPY != 0)
            DROPEFFECT_COPY
        else
            allowed & DROPEFFECT_LINK;
    }
};

const target_vtable: Target.VTable = .{
    .QueryInterface = queryInterface,
    .AddRef = addRef,
    .Release = addRef,
    .DragEnter = dragEnter,
    .DragOver = dragOver,
    .DragLeave = dragLeave,
    .Drop = dropped,
};

fn queryInterface(self: *Target, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
    if (std.meta.eql(iid.*, IID_IUnknown) or std.meta.eql(iid.*, IID_IDropTarget)) {
        out.* = self;
        return S_OK;
    }
    out.* = null;
    return E_NOINTERFACE;
}

fn addRef(_: *Target) callconv(.winapi) u32 {
    return 1;
}

fn dragEnter(
    self: *Target,
    data: *IDataObject,
    _: c.DWORD,
    _: c.POINT,
    effect: *c.DWORD,
) callconv(.winapi) c.HRESULT {
    self.accepts = data.has(CF_HDROP) or data.has(@intCast(c.CF_UNICODETEXT));
    self.choose(effect);
    return S_OK;
}

fn dragOver(self: *Target, _: c.DWORD, _: c.POINT, effect: *c.DWORD) callconv(.winapi) c.HRESULT {
    self.choose(effect);
    return S_OK;
}

fn dragLeave(self: *Target) callconv(.winapi) c.HRESULT {
    self.accepts = false;
    return S_OK;
}

fn dropped(
    self: *Target,
    data: *IDataObject,
    _: c.DWORD,
    _: c.POINT,
    effect: *c.DWORD,
) callconv(.winapi) c.HRESULT {
    self.choose(effect);
    self.accepts = false;
    if (effect.* == DROPEFFECT_NONE) return S_OK;
    const surface = self.surface orelse return S_OK;
    const alloc = surface.app.core_app.alloc;
    const text = read(alloc, data) catch |err| {
        log.warn("error reading dropped data err={}", .{err});
        effect.* = DROPEFFECT_NONE;
        return S_OK;
    } orelse {
        effect.* = DROPEFFECT_NONE;
        return S_OK;
    };
    if (surface.drop_text) |v| alloc.free(v);
    surface.drop_text = text;
    if (surface.hwnd) |hwnd| _ = c.PostMessageW(hwnd, WM_GHOSTTY_DROP, 0, 0);
    return S_OK;
}

/// Files come first, because their source may offer their names as text too.
fn read(alloc: Allocator, data: *IDataObject) !?[]const u8 {
    if (data.get(CF_HDROP)) |v| {
        var medium = v;
        defer ReleaseStgMedium(&medium);
        if (try fileText(alloc, @ptrCast(medium.handle.?))) |text| return text;
    }
    if (data.get(@intCast(c.CF_UNICODETEXT))) |v| {
        var medium = v;
        defer ReleaseStgMedium(&medium);
        const mem: c.HGLOBAL = @ptrCast(medium.handle.?);
        const ptr: [*]const u16 = @ptrCast(@alignCast(c.GlobalLock(mem) orelse return null));
        defer _ = c.GlobalUnlock(mem);
        const units = ptr[0 .. c.GlobalSize(mem) / 2];
        const len = std.mem.indexOfScalar(u16, units, 0) orelse units.len;
        if (len == 0) return null;
        return try clipboard.pasteTextFromUtf16(alloc, units[0..len]);
    }
    return null;
}

/// The quoted paths, separated by spaces.
pub fn fileText(alloc: Allocator, drop: c.HDROP) !?[]const u8 {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..c.DragQueryFileW(drop, 0xFFFFFFFF, null, 0)) |i| {
        const len = c.DragQueryFileW(drop, @intCast(i), null, 0);
        const wide = try alloc.alloc(u16, len + 1);
        defer alloc.free(wide);
        const n = c.DragQueryFileW(drop, @intCast(i), wide.ptr, len + 1);
        const path = try clipboard.pasteTextFromUtf16(alloc, wide[0..n]);
        defer alloc.free(path);
        if (text.items.len > 0) try text.append(alloc, ' ');
        try clipboard.appendQuotedPath(alloc, &text, path);
    }
    if (text.items.len == 0) return null;
    return try alloc.dupe(u8, text.items);
}

test "drop target effect" {
    const testing = std.testing;
    var target: Target = .{};
    var effect: c.DWORD = DROPEFFECT_COPY | 2;
    target.choose(&effect);
    try testing.expectEqual(DROPEFFECT_NONE, effect);
    target.accepts = true;
    effect = DROPEFFECT_COPY | 2;
    target.choose(&effect);
    try testing.expectEqual(DROPEFFECT_COPY, effect);
    effect = 2;
    target.choose(&effect);
    try testing.expectEqual(DROPEFFECT_NONE, effect);
}
