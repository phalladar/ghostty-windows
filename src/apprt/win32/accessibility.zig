//! Gives screen readers and other assistive programs the text of a terminal
//! through UI Automation. Like on macOS it is one text area that holds the
//! whole screen with its scrollback.

const std = @import("std");
const Allocator = std.mem.Allocator;
const global = @import("../../global.zig");
const terminal = @import("../../terminal/main.zig");
const c = @import("c.zig");
const Surface = @import("Surface.zig");
const taskbarpkg = @import("taskbar.zig");

const log = std.log.scoped(.win32);
const GUID = taskbarpkg.GUID;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// Posted to the surface after its selection changed.
pub const WM_GHOSTTY_SELECTION = c.WM_APP + 0x53;

/// The text is read again when it is older than this.
const cache_ms = 500;

const root_object_id: i32 = -25;

const S_OK: c.HRESULT = 0;
const E_NOINTERFACE: c.HRESULT = @bitCast(@as(u32, 0x80004002));
const E_OUTOFMEMORY: c.HRESULT = @bitCast(@as(u32, 0x8007000E));
const UIA_E_ELEMENTNOTAVAILABLE: c.HRESULT = @bitCast(@as(u32, 0x80040201));
const UIA_E_INVALIDOPERATION: c.HRESULT = @bitCast(@as(u32, 0x80131509));

const VT_I4: u16 = 3;
const VT_R8: u16 = 5;
const VT_BSTR: u16 = 8;
const VT_BOOL: u16 = 11;
const VT_UNKNOWN: u16 = 13;

/// ServerSideProvider and UseComThreading, so that every call comes to the
/// thread of the window.
const provider_options: c_int = 0x1 | 0x20;

const UIA_TextPatternId: c_int = 10014;
const UIA_Text_TextSelectionChangedEventId: c_int = 20014;
const UIA_ControlTypePropertyId: c_int = 30003;
const UIA_NamePropertyId: c_int = 30005;
const UIA_HasKeyboardFocusPropertyId: c_int = 30008;
const UIA_IsKeyboardFocusablePropertyId: c_int = 30009;
const UIA_HelpTextPropertyId: c_int = 30013;
const UIA_IsControlElementPropertyId: c_int = 30016;
const UIA_IsContentElementPropertyId: c_int = 30017;
const UIA_EditControlTypeId: i32 = 50004;
const SupportedTextSelection_Single: c_int = 1;

const IID_IUnknown: GUID = .{
    .data1 = 0x00000000,
    .data2 = 0x0000,
    .data3 = 0x0000,
    .data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};
const IID_IRawElementProviderSimple: GUID = .{
    .data1 = 0xD6DD68D1,
    .data2 = 0x86FD,
    .data3 = 0x4332,
    .data4 = .{ 0x86, 0x66, 0x9A, 0xBE, 0xDE, 0xA2, 0xD2, 0x4C },
};
const IID_ITextProvider: GUID = .{
    .data1 = 0x3589C92C,
    .data2 = 0x63F3,
    .data3 = 0x4367,
    .data4 = .{ 0x99, 0xBB, 0xAD, 0xA6, 0x53, 0xB7, 0x7C, 0xF2 },
};
const IID_ITextRangeProvider: GUID = .{
    .data1 = 0x5347AD7B,
    .data2 = 0xC355,
    .data3 = 0x46F8,
    .data4 = .{ 0xAF, 0xF5, 0x90, 0x90, 0x33, 0x58, 0x2F, 0x63 },
};

const VARIANT = extern struct {
    vt: u16 = 0,
    reserved: [3]u16 = .{ 0, 0, 0 },
    value: extern union {
        long: i32,
        boolean: i16,
        pointer: ?*anyopaque,
        raw: [2]u64,
    } = .{ .raw = .{ 0, 0 } },
};

const UiaPoint = extern struct { x: f64, y: f64 };
const SAFEARRAY = opaque {};
const BSTR = ?[*:0]u16;

extern "oleaut32" fn SysAllocStringLen(text: ?[*]const u16, len: c.UINT) callconv(.winapi) BSTR;
extern "oleaut32" fn SysStringLen(text: BSTR) callconv(.winapi) c.UINT;
extern "oleaut32" fn SafeArrayCreateVector(vt: u16, lower: i32, count: u32) callconv(.winapi) ?*SAFEARRAY;
extern "oleaut32" fn SafeArrayPutElement(array: *SAFEARRAY, index: *const i32, value: *anyopaque) callconv(.winapi) c.HRESULT;
extern "oleaut32" fn SafeArrayDestroy(array: *SAFEARRAY) callconv(.winapi) c.HRESULT;
extern "kernel32" fn LoadLibraryW(name: c.LPCWSTR) callconv(.winapi) ?c.HINSTANCE;
extern "kernel32" fn GetProcAddress(module: c.HINSTANCE, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;

/// Only loaded when a program asks for the text.
const Api = struct {
    ReturnRawElementProvider: *const fn (c.HWND, c.WPARAM, c.LPARAM, ?*anyopaque) callconv(.winapi) c.LRESULT,
    HostProviderFromHwnd: *const fn (c.HWND, *?*anyopaque) callconv(.winapi) c.HRESULT,
    GetReservedNotSupportedValue: *const fn (*?*anyopaque) callconv(.winapi) c.HRESULT,
    RaiseAutomationEvent: *const fn (*anyopaque, c_int) callconv(.winapi) c.HRESULT,
    ClientsAreListening: *const fn () callconv(.winapi) c.BOOL,

    var loaded: ?Api = null;
    var tried = false;

    fn get() ?*const Api {
        if (!tried) {
            tried = true;
            loaded = load();
        }
        return if (loaded) |*v| v else null;
    }

    fn load() ?Api {
        const module = LoadLibraryW(L("uiautomationcore.dll")) orelse return null;
        return .{
            .ReturnRawElementProvider = @ptrCast(GetProcAddress(module, "UiaReturnRawElementProvider") orelse return null),
            .HostProviderFromHwnd = @ptrCast(GetProcAddress(module, "UiaHostProviderFromHwnd") orelse return null),
            .GetReservedNotSupportedValue = @ptrCast(GetProcAddress(module, "UiaGetReservedNotSupportedValue") orelse return null),
            .RaiseAutomationEvent = @ptrCast(GetProcAddress(module, "UiaRaiseAutomationEvent") orelse return null),
            .ClientsAreListening = @ptrCast(GetProcAddress(module, "UiaClientsAreListening") orelse return null),
        };
    }
};

/// Answer WM_GETOBJECT.
pub fn getObject(surface: *Surface, hwnd: c.HWND, wparam: c.WPARAM, lparam: c.LPARAM) ?c.LRESULT {
    if (@as(i32, @truncate(lparam)) != root_object_id or !surface.initialized) return null;
    const api = Api.get() orelse return null;
    const provider = surface.accessibility orelse provider: {
        const alloc = surface.app.core_app.alloc;
        const provider = alloc.create(Provider) catch return null;
        provider.* = .{ .alloc = alloc, .surface = surface };
        surface.accessibility = provider;
        break :provider provider;
    };
    return api.ReturnRawElementProvider(hwnd, wparam, lparam, &provider.simple);
}

/// Other programs can keep the provider longer than the surface lives.
pub fn deinit(surface: *Surface, hwnd: c.HWND) void {
    const provider = surface.accessibility orelse return;
    surface.accessibility = null;
    provider.surface = null;
    if (Api.get()) |api| _ = api.ReturnRawElementProvider(hwnd, 0, 0, null);
    provider.release();
}

/// The core can hold the renderer lock here, so tell others later.
pub fn selectionChanged(surface: *Surface) void {
    if (surface.accessibility == null) return;
    const hwnd = surface.hwnd orelse return;
    _ = c.PostMessageW(hwnd, WM_GHOSTTY_SELECTION, 0, 0);
}

pub fn raiseSelectionChanged(surface: *Surface) void {
    const provider = surface.accessibility orelse return;
    const api = Api.get() orelse return;
    if (!api.ClientsAreListening().toBool()) return;
    _ = api.RaiseAutomationEvent(&provider.simple, UIA_Text_TextSelectionChangedEventId);
}

pub const Provider = struct {
    simple: Simple = .{},
    text: TextProvider = .{},
    refs: u32 = 1,
    alloc: Allocator,
    surface: ?*Surface,
    content: []u16 = &.{},
    content_ms: ?u64 = null,

    const Simple = extern struct { vtable: *const SimpleVTable = &simple_vtable };
    const TextProvider = extern struct { vtable: *const TextVTable = &text_vtable };

    fn retain(self: *Provider) void {
        _ = @atomicRmw(u32, &self.refs, .Add, 1, .monotonic);
    }

    fn release(self: *Provider) void {
        if (@atomicRmw(u32, &self.refs, .Sub, 1, .acq_rel) != 1) return;
        self.alloc.free(self.content);
        self.alloc.destroy(self);
    }

    fn query(self: *Provider, iid: *const GUID, out: *?*anyopaque) c.HRESULT {
        out.* = if (std.meta.eql(iid.*, IID_IUnknown) or std.meta.eql(iid.*, IID_IRawElementProviderSimple))
            &self.simple
        else if (std.meta.eql(iid.*, IID_ITextProvider))
            &self.text
        else
            null;
        if (out.* == null) return E_NOINTERFACE;
        self.retain();
        return S_OK;
    }

    /// The whole text, at most a moment old.
    fn current(self: *Provider) ![]const u16 {
        const surface = self.surface orelse return error.Closed;
        const now = c.GetTickCount64();
        if (self.content_ms) |ms| if (now -% ms < cache_ms) return self.content;

        const core = &surface.core_surface;
        const text = text: {
            core.renderer_state.mutex.lockUncancelable(global.io());
            defer core.renderer_state.mutex.unlock(global.io());
            const screen = core.renderer_state.terminal.screens.active;
            const end = screen.pages.getBottomRight(.screen) orelse return error.NoText;
            break :text try screen.selectionString(self.alloc, .{
                .sel = .init(screen.pages.getTopLeft(.screen), end, false),
                .trim = false,
            });
        };
        defer self.alloc.free(text);
        const wide = try std.unicode.utf8ToUtf16LeAlloc(self.alloc, text);
        self.alloc.free(self.content);
        self.content = wide;
        self.content_ms = now;
        return wide;
    }

    /// The selected text, or the position of the cursor.
    fn selection(self: *Provider) !Span {
        const surface = self.surface orelse return error.Closed;
        const core = &surface.core_surface;
        core.renderer_state.mutex.lockUncancelable(global.io());
        defer core.renderer_state.mutex.unlock(global.io());
        const screen = core.renderer_state.terminal.screens.active;
        const top = screen.pages.getTopLeft(.screen);

        if (screen.selection) |sel| {
            const end = try self.lengthOf(screen, .init(top, sel.bottomRight(screen), false));
            const len = try self.lengthOf(screen, sel);
            return .{ .start = end -| len, .end = end };
        }

        const text = try screen.selectionString(self.alloc, .{
            .sel = .init(top, screen.cursor.page_pin.*, false),
            .trim = false,
        });
        defer self.alloc.free(text);
        const end = try std.unicode.calcUtf16LeLen(text);
        const line_start = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0;
        const line = try std.unicode.calcUtf16LeLen(text[line_start..]);
        // The text includes the cell of the cursor if something is in it.
        const at = if (line > screen.cursor.x) end - 1 else end;
        return .{ .start = at, .end = at };
    }

    fn lengthOf(self: *Provider, screen: *terminal.Screen, sel: terminal.Selection) !usize {
        const text = try screen.selectionString(self.alloc, .{ .sel = sel, .trim = false });
        defer self.alloc.free(text);
        return try std.unicode.calcUtf16LeLen(text);
    }

    fn range(self: *Provider, span: Span, out: *?*anyopaque) c.HRESULT {
        const result = self.alloc.create(Range) catch return E_OUTOFMEMORY;
        self.retain();
        result.* = .{ .provider = self, .span = span };
        out.* = result;
        return S_OK;
    }

    fn ranges(self: *Provider, span: Span, out: *?*SAFEARRAY) c.HRESULT {
        var item: ?*anyopaque = null;
        const hr = self.range(span, &item);
        if (hr != S_OK) return hr;
        const first: *Range = @ptrCast(@alignCast(item.?));
        // The array keeps its own reference.
        defer _ = Range.releaseCom(first);
        const array = SafeArrayCreateVector(VT_UNKNOWN, 0, 1) orelse return E_OUTOFMEMORY;
        const index: i32 = 0;
        const put = SafeArrayPutElement(array, &index, first);
        if (put != S_OK) {
            _ = SafeArrayDestroy(array);
            return put;
        }
        out.* = array;
        return S_OK;
    }

    // IRawElementProviderSimple

    const SimpleVTable = extern struct {
        QueryInterface: *const fn (*Simple, *const GUID, *?*anyopaque) callconv(.winapi) c.HRESULT,
        AddRef: *const fn (*Simple) callconv(.winapi) u32,
        Release: *const fn (*Simple) callconv(.winapi) u32,
        get_ProviderOptions: *const fn (*Simple, *c_int) callconv(.winapi) c.HRESULT,
        GetPatternProvider: *const fn (*Simple, c_int, *?*anyopaque) callconv(.winapi) c.HRESULT,
        GetPropertyValue: *const fn (*Simple, c_int, *VARIANT) callconv(.winapi) c.HRESULT,
        get_HostRawElementProvider: *const fn (*Simple, *?*anyopaque) callconv(.winapi) c.HRESULT,
    };

    const simple_vtable: SimpleVTable = .{
        .QueryInterface = simpleQuery,
        .AddRef = simpleAddRef,
        .Release = simpleRelease,
        .get_ProviderOptions = simpleOptions,
        .GetPatternProvider = simplePattern,
        .GetPropertyValue = simpleProperty,
        .get_HostRawElementProvider = simpleHost,
    };

    fn ofSimple(simple: *Simple) *Provider {
        return @alignCast(@fieldParentPtr("simple", simple));
    }

    fn simpleQuery(simple: *Simple, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        return ofSimple(simple).query(iid, out);
    }

    fn simpleAddRef(simple: *Simple) callconv(.winapi) u32 {
        ofSimple(simple).retain();
        return 1;
    }

    fn simpleRelease(simple: *Simple) callconv(.winapi) u32 {
        ofSimple(simple).release();
        return 0;
    }

    fn simpleOptions(_: *Simple, out: *c_int) callconv(.winapi) c.HRESULT {
        out.* = provider_options;
        return S_OK;
    }

    fn simplePattern(simple: *Simple, id: c_int, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        out.* = null;
        if (id != UIA_TextPatternId) return S_OK;
        return ofSimple(simple).query(&IID_ITextProvider, out);
    }

    fn simpleProperty(simple: *Simple, id: c_int, out: *VARIANT) callconv(.winapi) c.HRESULT {
        out.* = .{};
        const self = ofSimple(simple);
        const surface = self.surface orelse return UIA_E_ELEMENTNOTAVAILABLE;
        switch (id) {
            UIA_ControlTypePropertyId => out.* = .{
                .vt = VT_I4,
                .value = .{ .long = UIA_EditControlTypeId },
            },
            UIA_NamePropertyId => {
                const title = surface.getEffectiveTitle() orelse "";
                const name = if (title.len > 0) title else "Terminal";
                const wide = std.unicode.utf8ToUtf16LeAlloc(self.alloc, name) catch return S_OK;
                defer self.alloc.free(wide);
                setString(out, wide);
            },
            UIA_HelpTextPropertyId => setString(out, L("Terminal content area")),
            UIA_HasKeyboardFocusPropertyId => setBool(out, surface.focused),
            UIA_IsKeyboardFocusablePropertyId,
            UIA_IsControlElementPropertyId,
            UIA_IsContentElementPropertyId,
            => setBool(out, true),
            else => {},
        }
        return S_OK;
    }

    fn setString(out: *VARIANT, text: []const u16) void {
        const string = SysAllocStringLen(text.ptr, @intCast(text.len)) orelse return;
        out.* = .{ .vt = VT_BSTR, .value = .{ .pointer = string } };
    }

    fn setBool(out: *VARIANT, value: bool) void {
        out.* = .{ .vt = VT_BOOL, .value = .{ .boolean = if (value) -1 else 0 } };
    }

    fn simpleHost(simple: *Simple, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        out.* = null;
        const surface = ofSimple(simple).surface orelse return UIA_E_ELEMENTNOTAVAILABLE;
        const hwnd = surface.hwnd orelse return UIA_E_ELEMENTNOTAVAILABLE;
        const api = Api.get() orelse return UIA_E_ELEMENTNOTAVAILABLE;
        return api.HostProviderFromHwnd(hwnd, out);
    }

    // ITextProvider

    const TextVTable = extern struct {
        QueryInterface: *const fn (*TextProvider, *const GUID, *?*anyopaque) callconv(.winapi) c.HRESULT,
        AddRef: *const fn (*TextProvider) callconv(.winapi) u32,
        Release: *const fn (*TextProvider) callconv(.winapi) u32,
        GetSelection: *const fn (*TextProvider, *?*SAFEARRAY) callconv(.winapi) c.HRESULT,
        GetVisibleRanges: *const fn (*TextProvider, *?*SAFEARRAY) callconv(.winapi) c.HRESULT,
        RangeFromChild: *const fn (*TextProvider, ?*anyopaque, *?*anyopaque) callconv(.winapi) c.HRESULT,
        RangeFromPoint: *const fn (*TextProvider, UiaPoint, *?*anyopaque) callconv(.winapi) c.HRESULT,
        get_DocumentRange: *const fn (*TextProvider, *?*anyopaque) callconv(.winapi) c.HRESULT,
        get_SupportedTextSelection: *const fn (*TextProvider, *c_int) callconv(.winapi) c.HRESULT,
    };

    const text_vtable: TextVTable = .{
        .QueryInterface = textQuery,
        .AddRef = textAddRef,
        .Release = textRelease,
        .GetSelection = textSelection,
        .GetVisibleRanges = textVisible,
        .RangeFromChild = textFromChild,
        .RangeFromPoint = textFromPoint,
        .get_DocumentRange = textDocument,
        .get_SupportedTextSelection = textSupported,
    };

    fn ofText(text: *TextProvider) *Provider {
        return @alignCast(@fieldParentPtr("text", text));
    }

    fn textQuery(text: *TextProvider, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        return ofText(text).query(iid, out);
    }

    fn textAddRef(text: *TextProvider) callconv(.winapi) u32 {
        ofText(text).retain();
        return 1;
    }

    fn textRelease(text: *TextProvider) callconv(.winapi) u32 {
        ofText(text).release();
        return 0;
    }

    fn textSelection(text: *TextProvider, out: *?*SAFEARRAY) callconv(.winapi) c.HRESULT {
        out.* = null;
        const self = ofText(text);
        const span = self.selection() catch |err| return failure(err);
        return self.ranges(span, out);
    }

    fn textVisible(text: *TextProvider, out: *?*SAFEARRAY) callconv(.winapi) c.HRESULT {
        out.* = null;
        const self = ofText(text);
        const content = self.current() catch |err| return failure(err);
        return self.ranges(.{ .start = 0, .end = content.len }, out);
    }

    fn textFromChild(_: *TextProvider, _: ?*anyopaque, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        out.* = null;
        return UIA_E_INVALIDOPERATION;
    }

    fn textFromPoint(text: *TextProvider, _: UiaPoint, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        out.* = null;
        return ofText(text).range(.{ .start = 0, .end = 0 }, out);
    }

    fn textDocument(text: *TextProvider, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        out.* = null;
        const self = ofText(text);
        const content = self.current() catch |err| return failure(err);
        return self.range(.{ .start = 0, .end = content.len }, out);
    }

    fn textSupported(_: *TextProvider, out: *c_int) callconv(.winapi) c.HRESULT {
        out.* = SupportedTextSelection_Single;
        return S_OK;
    }
};

fn failure(err: anyerror) c.HRESULT {
    return switch (err) {
        error.OutOfMemory => E_OUTOFMEMORY,
        else => UIA_E_ELEMENTNOTAVAILABLE,
    };
}

/// ITextRangeProvider. It only has positions, so it stays valid when the
/// program prints more.
const Range = extern struct {
    vtable: *const VTable = &vtable_value,
    refs: u32 = 1,
    provider: *Provider,
    span: Span,

    const VTable = extern struct {
        QueryInterface: *const fn (*Range, *const GUID, *?*anyopaque) callconv(.winapi) c.HRESULT,
        AddRef: *const fn (*Range) callconv(.winapi) u32,
        Release: *const fn (*Range) callconv(.winapi) u32,
        Clone: *const fn (*Range, *?*anyopaque) callconv(.winapi) c.HRESULT,
        Compare: *const fn (*Range, *Range, *c.BOOL) callconv(.winapi) c.HRESULT,
        CompareEndpoints: *const fn (*Range, c_int, *Range, c_int, *c_int) callconv(.winapi) c.HRESULT,
        ExpandToEnclosingUnit: *const fn (*Range, c_int) callconv(.winapi) c.HRESULT,
        FindAttribute: *const fn (*Range, c_int, VARIANT, c.BOOL, *?*anyopaque) callconv(.winapi) c.HRESULT,
        FindText: *const fn (*Range, BSTR, c.BOOL, c.BOOL, *?*anyopaque) callconv(.winapi) c.HRESULT,
        GetAttributeValue: *const fn (*Range, c_int, *VARIANT) callconv(.winapi) c.HRESULT,
        GetBoundingRectangles: *const fn (*Range, *?*SAFEARRAY) callconv(.winapi) c.HRESULT,
        GetEnclosingElement: *const fn (*Range, *?*anyopaque) callconv(.winapi) c.HRESULT,
        GetText: *const fn (*Range, c_int, *BSTR) callconv(.winapi) c.HRESULT,
        Move: *const fn (*Range, c_int, c_int, *c_int) callconv(.winapi) c.HRESULT,
        MoveEndpointByUnit: *const fn (*Range, c_int, c_int, c_int, *c_int) callconv(.winapi) c.HRESULT,
        MoveEndpointByRange: *const fn (*Range, c_int, *Range, c_int) callconv(.winapi) c.HRESULT,
        Select: *const fn (*Range) callconv(.winapi) c.HRESULT,
        AddToSelection: *const fn (*Range) callconv(.winapi) c.HRESULT,
        RemoveFromSelection: *const fn (*Range) callconv(.winapi) c.HRESULT,
        ScrollIntoView: *const fn (*Range, c.BOOL) callconv(.winapi) c.HRESULT,
        GetChildren: *const fn (*Range, *?*SAFEARRAY) callconv(.winapi) c.HRESULT,
    };

    const vtable_value: VTable = .{
        .QueryInterface = queryCom,
        .AddRef = addRefCom,
        .Release = releaseCom,
        .Clone = clone,
        .Compare = compare,
        .CompareEndpoints = compareEndpoints,
        .ExpandToEnclosingUnit = expand,
        .FindAttribute = findAttribute,
        .FindText = findText,
        .GetAttributeValue = attribute,
        .GetBoundingRectangles = rectangles,
        .GetEnclosingElement = element,
        .GetText = getText,
        .Move = move,
        .MoveEndpointByUnit = moveEndpoint,
        .MoveEndpointByRange = moveEndpointTo,
        .Select = unsupported,
        .AddToSelection = unsupported,
        .RemoveFromSelection = unsupported,
        .ScrollIntoView = scrollIntoView,
        .GetChildren = children,
    };

    fn queryCom(self: *Range, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        if (!std.meta.eql(iid.*, IID_IUnknown) and !std.meta.eql(iid.*, IID_ITextRangeProvider)) {
            out.* = null;
            return E_NOINTERFACE;
        }
        out.* = self;
        _ = addRefCom(self);
        return S_OK;
    }

    fn addRefCom(self: *Range) callconv(.winapi) u32 {
        return @atomicRmw(u32, &self.refs, .Add, 1, .monotonic) + 1;
    }

    fn releaseCom(self: *Range) callconv(.winapi) u32 {
        const before = @atomicRmw(u32, &self.refs, .Sub, 1, .acq_rel);
        if (before != 1) return before - 1;
        const provider = self.provider;
        provider.alloc.destroy(self);
        provider.release();
        return 0;
    }

    fn clone(self: *Range, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        out.* = null;
        return self.provider.range(self.span, out);
    }

    fn compare(self: *Range, other: *Range, out: *c.BOOL) callconv(.winapi) c.HRESULT {
        const same = self.provider == other.provider and
            self.span.start == other.span.start and self.span.end == other.span.end;
        out.* = if (same) .TRUE else .FALSE;
        return S_OK;
    }

    fn endpoint(self: *Range, which: c_int) *usize {
        return if (which == 0) &self.span.start else &self.span.end;
    }

    fn compareEndpoints(self: *Range, which: c_int, other: *Range, other_which: c_int, out: *c_int) callconv(.winapi) c.HRESULT {
        out.* = switch (std.math.order(self.endpoint(which).*, other.endpoint(other_which).*)) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
        return S_OK;
    }

    fn expand(self: *Range, unit: c_int) callconv(.winapi) c.HRESULT {
        const text = self.provider.current() catch |err| return failure(err);
        self.span = Unit.init(unit).around(text, self.span.start);
        return S_OK;
    }

    fn findAttribute(_: *Range, _: c_int, _: VARIANT, _: c.BOOL, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        out.* = null;
        return S_OK;
    }

    fn findText(self: *Range, needle: BSTR, backward: c.BOOL, ignore_case: c.BOOL, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        out.* = null;
        const ptr = needle orelse return S_OK;
        const text = self.provider.current() catch |err| return failure(err);
        const span = self.span.clamp(text);
        const found = find(
            text[span.start..span.end],
            ptr[0..SysStringLen(needle)],
            backward.toBool(),
            ignore_case.toBool(),
        ) orelse return S_OK;
        return self.provider.range(.{
            .start = span.start + found.start,
            .end = span.start + found.end,
        }, out);
    }

    fn attribute(_: *Range, _: c_int, out: *VARIANT) callconv(.winapi) c.HRESULT {
        out.* = .{};
        const api = Api.get() orelse return S_OK;
        var value: ?*anyopaque = null;
        const hr = api.GetReservedNotSupportedValue(&value);
        if (hr == S_OK) out.* = .{ .vt = VT_UNKNOWN, .value = .{ .pointer = value } };
        return hr;
    }

    fn rectangles(_: *Range, out: *?*SAFEARRAY) callconv(.winapi) c.HRESULT {
        out.* = SafeArrayCreateVector(VT_R8, 0, 0);
        return if (out.* == null) E_OUTOFMEMORY else S_OK;
    }

    fn children(_: *Range, out: *?*SAFEARRAY) callconv(.winapi) c.HRESULT {
        out.* = SafeArrayCreateVector(VT_UNKNOWN, 0, 0);
        return if (out.* == null) E_OUTOFMEMORY else S_OK;
    }

    fn element(self: *Range, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        return self.provider.query(&IID_IRawElementProviderSimple, out);
    }

    fn getText(self: *Range, max: c_int, out: *BSTR) callconv(.winapi) c.HRESULT {
        out.* = null;
        const text = self.provider.current() catch |err| return failure(err);
        const span = self.span.clamp(text);
        const len = if (max < 0) span.end - span.start else @min(span.end - span.start, @as(usize, @intCast(max)));
        out.* = SysAllocStringLen(text[span.start..].ptr, @intCast(len));
        return if (out.* == null) E_OUTOFMEMORY else S_OK;
    }

    fn move(self: *Range, unit: c_int, count: c_int, moved: *c_int) callconv(.winapi) c.HRESULT {
        moved.* = 0;
        const text = self.provider.current() catch |err| return failure(err);
        self.span, moved.* = Unit.init(unit).move(text, self.span.clamp(text), count);
        return S_OK;
    }

    fn moveEndpoint(self: *Range, which: c_int, unit: c_int, count: c_int, moved: *c_int) callconv(.winapi) c.HRESULT {
        moved.* = 0;
        const text = self.provider.current() catch |err| return failure(err);
        self.span = self.span.clamp(text);
        const pos, moved.* = Unit.init(unit).step(text, self.endpoint(which).*, count);
        self.setEndpoint(which, pos);
        return S_OK;
    }

    fn moveEndpointTo(self: *Range, which: c_int, other: *Range, other_which: c_int) callconv(.winapi) c.HRESULT {
        self.setEndpoint(which, other.endpoint(other_which).*);
        return S_OK;
    }

    /// An end that passes the other one takes it along.
    fn setEndpoint(self: *Range, which: c_int, pos: usize) void {
        self.endpoint(which).* = pos;
        if (self.span.start <= self.span.end) return;
        self.span = .{ .start = pos, .end = pos };
    }

    fn unsupported(_: *Range) callconv(.winapi) c.HRESULT {
        return UIA_E_INVALIDOPERATION;
    }

    fn scrollIntoView(_: *Range, _: c.BOOL) callconv(.winapi) c.HRESULT {
        return S_OK;
    }
};

const Span = extern struct {
    start: usize,
    end: usize,

    fn clamp(self: Span, text: []const u16) Span {
        const end = @min(self.end, text.len);
        return .{ .start = @min(self.start, end), .end = end };
    }
};

/// The parts of a text that a screen reader can step through.
const Unit = enum {
    character,
    word,
    line,
    document,

    /// From a TextUnit. A larger one is used for those we don't have.
    fn init(value: c_int) Unit {
        return switch (value) {
            0 => .character,
            1, 2 => .word,
            3, 4 => .line,
            else => .document,
        };
    }

    /// The start of the unit after the one at a position.
    fn next(self: Unit, text: []const u16, pos: usize) usize {
        if (pos >= text.len) return text.len;
        switch (self) {
            .character => {
                const pair = std.unicode.utf16IsHighSurrogate(text[pos]) and
                    pos + 1 < text.len and std.unicode.utf16IsLowSurrogate(text[pos + 1]);
                return pos + @as(usize, if (pair) 2 else 1);
            },
            .word => {
                var i = pos;
                while (i < text.len and !isSpace(text[i])) i += 1;
                while (i < text.len and isSpace(text[i])) {
                    i += 1;
                    if (text[i - 1] == '\n') break;
                }
                return i;
            },
            .line => return if (std.mem.indexOfScalarPos(u16, text, pos, '\n')) |i| i + 1 else text.len,
            .document => return text.len,
        }
    }

    /// The start of the unit at a position.
    fn begin(self: Unit, text: []const u16, pos: usize) usize {
        var i = @min(pos, text.len);
        switch (self) {
            .character => {
                if (i > 0 and i < text.len and std.unicode.utf16IsLowSurrogate(text[i]) and
                    std.unicode.utf16IsHighSurrogate(text[i - 1])) i -= 1;
            },
            .word => while (i > 0 and !wordStart(text, i)) {
                i -= 1;
            },
            .line => while (i > 0 and text[i - 1] != '\n') {
                i -= 1;
            },
            .document => i = 0,
        }
        return i;
    }

    fn wordStart(text: []const u16, pos: usize) bool {
        const before = text[pos - 1];
        if (before == '\n') return true;
        return pos < text.len and isSpace(before) and !isSpace(text[pos]);
    }

    fn isSpace(unit: u16) bool {
        return unit == ' ' or unit == '\t' or unit == '\n' or unit == '\r';
    }

    fn around(self: Unit, text: []const u16, pos: usize) Span {
        const start = self.begin(text, pos);
        return .{ .start = start, .end = self.next(text, start) };
    }

    /// Move a position by a number of units.
    fn step(self: Unit, text: []const u16, from: usize, count: c_int) struct { usize, c_int } {
        var pos = @min(from, text.len);
        var moved: c_int = 0;
        while (moved < count and pos < text.len) : (moved += 1) pos = self.next(text, pos);
        while (moved > count and pos > 0) : (moved -= 1) pos = self.begin(text, pos - 1);
        return .{ pos, moved };
    }

    /// Move a span by a number of units. One with text then holds one unit.
    fn move(self: Unit, text: []const u16, span: Span, count: c_int) struct { Span, c_int } {
        if (span.start == span.end) {
            const pos, const moved = self.step(text, span.start, count);
            return .{ .{ .start = pos, .end = pos }, moved };
        }
        var start = self.begin(text, span.start);
        var moved: c_int = 0;
        while (moved < count) : (moved += 1) {
            const pos = self.next(text, start);
            if (pos >= text.len) break;
            start = pos;
        }
        while (moved > count and start > 0) : (moved -= 1) start = self.begin(text, start - 1);
        return .{ .{ .start = start, .end = self.next(text, start) }, moved };
    }
};

fn find(text: []const u16, needle: []const u16, backward: bool, ignore_case: bool) ?Span {
    if (needle.len == 0 or needle.len > text.len) return null;
    const last = text.len - needle.len;
    for (0..last + 1) |n| {
        const i = if (backward) last - n else n;
        for (needle, text[i..][0..needle.len]) |a, b| {
            if (a != b and !(ignore_case and lower(a) == lower(b))) break;
        } else return .{ .start = i, .end = i + needle.len };
    }
    return null;
}

fn lower(unit: u16) u16 {
    return if (unit < 0x80) std.ascii.toLower(@intCast(unit)) else unit;
}

test "accessibility units" {
    const testing = std.testing;
    const text = L("ab  cd\n\nef \u{1F600}g");

    try testing.expectEqual(Span{ .start = 0, .end = 4 }, Unit.word.around(text, 1));
    try testing.expectEqual(Span{ .start = 4, .end = 7 }, Unit.word.around(text, 5));
    try testing.expectEqual(Span{ .start = 0, .end = 7 }, Unit.line.around(text, 6));
    try testing.expectEqual(Span{ .start = 7, .end = 8 }, Unit.line.around(text, 7));
    try testing.expectEqual(Span{ .start = 8, .end = text.len }, Unit.line.around(text, text.len));
    try testing.expectEqual(Span{ .start = 11, .end = 13 }, Unit.character.around(text, 12));
    try testing.expectEqual(Span{ .start = 0, .end = text.len }, Unit.document.around(text, 5));

    const pos, const moved = Unit.line.step(text, 0, 5);
    try testing.expectEqual(text.len, pos);
    try testing.expectEqual(3, moved);
    const back, const moved_back = Unit.line.step(text, text.len, -2);
    try testing.expectEqual(7, back);
    try testing.expectEqual(-2, moved_back);

    // A line at the end stays on the last line.
    const span, const lines = Unit.line.move(text, .{ .start = 0, .end = 7 }, 9);
    try testing.expectEqual(Span{ .start = 8, .end = text.len }, span);
    try testing.expectEqual(2, lines);
    const empty, const none = Unit.line.move(&.{}, .{ .start = 0, .end = 0 }, 1);
    try testing.expectEqual(Span{ .start = 0, .end = 0 }, empty);
    try testing.expectEqual(0, none);
}

test "accessibility find" {
    const testing = std.testing;
    const text = L("one Two one");
    try testing.expectEqual(Span{ .start = 0, .end = 3 }, find(text, L("one"), false, false).?);
    try testing.expectEqual(Span{ .start = 8, .end = 11 }, find(text, L("one"), true, false).?);
    try testing.expectEqual(null, find(text, L("two"), false, false));
    try testing.expectEqual(Span{ .start = 4, .end = 7 }, find(text, L("two"), false, true).?);
    try testing.expectEqual(null, find(text, L("something longer"), false, false));
}
