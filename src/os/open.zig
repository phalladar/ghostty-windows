const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const build_config = @import("../build_config.zig");
const apprt = @import("../apprt.zig");
const global = @import("../global.zig");
const homedir = @import("homedir.zig");
const windows = @import("windows.zig");

const log = std.log.scoped(.@"os-open");

/// Open a URL in the default handling application.
///
/// Any output on stderr is logged as a warning in the application logs.
/// Output on stdout is ignored.
///
/// This function is purposely simple for the sake of providing some portable
/// way to open URLs. If you are implementing an apprt for Ghostty, you should
/// consider doing something special-cased for your platform.
///
/// On macOS, untrusted kinds (`unknown`, `osc8`) return `error.UntrustedLink`
/// because the apprt must check them first.
pub fn open(
    kind: apprt.action.OpenUrl.Kind,
    url: []const u8,
) !void {
    // If an embedder declines an untrusted URL, refuse it rather than skip
    // the apprt's safety checks by passing it to `open`.
    if (comptime builtin.target.os.tag == .macos) {
        switch (kind) {
            .unknown, .osc8 => return error.UntrustedLink,
            .text, .html => {},
        }
    }

    var spawn_opts: std.process.SpawnOptions = switch (builtin.target.os.tag) {
        .linux, .freebsd => .{ .argv = &.{ "xdg-open", url } },
        .windows => return openWindows(kind, url),
        .macos => switch (kind) {
            .text => .{ .argv = &.{ "open", "-t", url } },
            .html => .{ .argv = &.{ "open", url } },
            .unknown, .osc8 => unreachable,
        },
        .ios => return error.Unimplemented,
        else => @compileError("unsupported OS"),
    };
    // Ignore anything from stdout. This must be set before spawning the
    // process.
    spawn_opts.stdout = .ignore;
    // Pipe stderr so we can log the stderr from the command. This must be set
    // before spawning the process.
    spawn_opts.stderr = .pipe;

    const exe = if (comptime build_config.snap) local_env: {
        // In the snap on Linux the launcher exports LD_LIBRARY_PATH
        // pointing at the snap's bundled libraries. Leaking this into
        // child process can can be problematic, so let's drop it from the
        // env.
        //
        // Note that `spawn` copies the passed in `Environ.Map` into a
        // fresh `Environ` block, so this is safe to release immediately
        // after spawn.
        var environ_map = try global.environMap();
        defer environ_map.deinit();
        _ = environ_map.orderedRemove("LD_LIBRARY_PATH");
        spawn_opts.environ_map = &environ_map;
        break :local_env try std.process.spawn(global.io(), spawn_opts);
    } else
        // Non-snap releases don't need to alter the env.
        try std.process.spawn(global.io(), spawn_opts);

    const thread = try std.Thread.spawn(.{}, openThread, .{ global.io(), exe });
    thread.detach();
}

test "macOS untrusted links have no generic opener fallback" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    try std.testing.expectError(
        error.UntrustedLink,
        open(.osc8, "file:///tmp/payload.command"),
    );
    try std.testing.expectError(
        error.UntrustedLink,
        open(.unknown, "file:///tmp/payload.command"),
    );
}

const windows_path_max = 4096;

/// Why a link from terminal output isn't opened directly. The apprt can ask
/// the user about an unsupported scheme, the others are never opened.
pub const WindowsLinkError = error{
    UnsafeCharacter,
    MalformedURL,
    UnsupportedScheme,
    RemoteFile,
    InaccessibleFile,
    UnsafeFile,
};

const windows_unsafe_extensions = [_][]const u8{
    "exe",  "bat",        "cmd",         "com",               "lnk",          "ps1",
    "psm1", "vbs",        "vbe",         "js",                "jse",          "wsf",
    "wsh",  "msi",        "msp",         "scr",               "pif",          "cpl",
    "hta",  "msc",        "reg",         "url",               "scf",          "inf",
    "jar",  "appref-ms",  "application", "settingcontent-ms", "gadget",       "py",
    "pyw",  "pyc",        "pyz",         "rb",                "pl",           "sh",
    "bash", "php",        "chm",         "xll",               "website",      "msix",
    "appx", "msixbundle", "appxbundle",  "iso",               "img",          "vhd",
    "vhdx", "library-ms", "search-ms",   "jnlp",              "diagcab",      "ps1xml",
    "psc1", "wsc",        "sct",         "shb",               "appinstaller",
};

/// Open a target, unless it comes from terminal output and isn't safe.
pub fn openWindows(kind: apprt.action.OpenUrl.Kind, url: []const u8) !void {
    var path_buf: [windows_path_max:0]u16 = undefined;
    const path: ?[:0]const u16 = switch (kind) {
        .text, .html => null,
        .osc8, .unknown => target: {
            const result = if (kind == .osc8 or hasScheme(url))
                windowsUrlTarget(url, &path_buf)
            else
                windowsPlainPathTarget(url, &path_buf);
            break :target result catch |err| {
                log.warn("not opening link err={} url={s}", .{ err, url });
                return err;
            };
        },
    };

    const alloc = global.alloc();
    const target: [:0]u16 = if (path) |p|
        try alloc.dupeSentinel(u16, p, 0)
    else
        try std.unicode.utf8ToUtf16LeAllocZ(alloc, url);
    try startShellExecute(target);
}

/// Open a link with an unsupported scheme that the user has confirmed.
pub fn openWindowsConfirmed(url: []const u8) !void {
    try startShellExecute(try std.unicode.utf8ToUtf16LeAllocZ(global.alloc(), url));
}

fn startShellExecute(target: [:0]u16) !void {
    errdefer global.alloc().free(target);
    // The core calls this with the renderer lock held, and ShellExecuteW
    // pumps messages until the handler starts, so it must not run here.
    const thread = try std.Thread.spawn(.{}, shellExecuteThread, .{target});
    thread.detach();
}

fn shellExecuteThread(target: [:0]u16) void {
    defer global.alloc().free(target);
    const hr = windows.exp.ole32.CoInitializeEx(
        null,
        windows.COINIT_APARTMENTTHREADED | windows.COINIT_DISABLE_OLE1DDE,
    );
    defer if (hr >= 0) windows.exp.ole32.CoUninitialize();

    const result = windows.exp.shell32.ShellExecuteW(
        null,
        std.unicode.utf8ToUtf16LeStringLiteral("open"),
        target,
        null,
        null,
        windows.SW_SHOWNORMAL,
    );
    const code = @intFromPtr(result);
    if (code <= 32) {
        log.warn("ShellExecuteW failed code={} target={f}", .{ code, std.unicode.fmtUtf16Le(target) });
        return;
    }
    log.debug("opened target={f}", .{std.unicode.fmtUtf16Le(target)});
}

fn windowsUrlTarget(
    url: []const u8,
    buf: *[windows_path_max:0]u16,
) WindowsLinkError!?[:0]const u16 {
    try checkCharacters(url);
    if (!hasScheme(url)) return error.MalformedURL;

    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return error.MalformedURL;
    const scheme = url[0..colon];
    const rest = url[colon + 1 ..];

    if (std.ascii.eqlIgnoreCase(scheme, "http") or
        std.ascii.eqlIgnoreCase(scheme, "https"))
    {
        if (!std.mem.startsWith(u8, rest, "//")) return error.MalformedURL;
        const authority = rest[2..];
        const end = std.mem.indexOfAny(u8, authority, "/?#") orelse authority.len;
        if (end == 0) return error.MalformedURL;
        return null;
    }

    if (std.ascii.eqlIgnoreCase(scheme, "mailto")) {
        if (rest.len == 0) return error.MalformedURL;
        return null;
    }

    if (std.ascii.eqlIgnoreCase(scheme, "file")) return try windowsFileTarget(rest, buf);

    return error.UnsupportedScheme;
}

fn windowsFileTarget(
    rest: []const u8,
    buf: *[windows_path_max:0]u16,
) WindowsLinkError![:0]const u16 {
    if (!std.mem.startsWith(u8, rest, "//")) return error.MalformedURL;
    if (std.mem.indexOfAny(u8, rest, "?#") != null) return error.MalformedURL;
    const after = rest[2..];
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse return error.MalformedURL;
    const host = after[0..slash];
    if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return error.RemoteFile;

    const encoded = after[slash..];
    if (encoded.len >= windows_path_max) return error.MalformedURL;
    var decoded_buf: [windows_path_max]u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (i < encoded.len) : (i += 1) {
        var b = encoded[i];
        if (b == '%') {
            if (i + 2 >= encoded.len) return error.MalformedURL;
            b = std.fmt.parseInt(u8, encoded[i + 1 .. i + 3], 16) catch return error.MalformedURL;
            i += 2;
        }
        if (b < 0x20 or b == 0x7F) return error.UnsafeCharacter;
        decoded_buf[len] = if (b == '/') '\\' else b;
        len += 1;
    }
    const decoded = decoded_buf[0..len];

    if (decoded.len < 3 or
        decoded[0] != '\\' or
        !std.ascii.isAlphabetic(decoded[1]) or
        decoded[2] != ':' or
        (decoded.len > 3 and decoded[3] != '\\'))
    {
        return error.MalformedURL;
    }
    const local = decoded[1..];
    if (std.mem.indexOfScalarPos(u8, local, 2, ':') != null) return error.UnsafeFile;

    const wlen = std.unicode.utf8ToUtf16Le(buf, local) catch return error.MalformedURL;
    var end = wlen;
    if (local.len == 2) {
        buf[end] = '\\';
        end += 1;
    }
    buf[end] = 0;
    const path = buf[0..end :0];

    try checkFile(path, local);
    return path;
}

/// Check a plain path that was matched in terminal output.
fn windowsPlainPathTarget(
    text: []const u8,
    buf: *[windows_path_max:0]u16,
) WindowsLinkError!?[:0]const u16 {
    try checkCharacters(text);

    var home_buf: [windows_path_max]u8 = undefined;
    const expanded = if (std.mem.startsWith(u8, text, "~/") or std.mem.startsWith(u8, text, "~\\")) expanded: {
        var dir_buf: [windows_path_max]u8 = undefined;
        var environ_map = global.environMap() catch return error.InaccessibleFile;
        defer environ_map.deinit();
        const dir = (homedir.home(global.io(), &environ_map, &dir_buf) catch null) orelse
            return error.InaccessibleFile;
        break :expanded std.fmt.bufPrint(&home_buf, "{s}{s}", .{ dir, text[1..] }) catch
            return error.InaccessibleFile;
    } else text;
    if (expanded.len >= windows_path_max) return error.InaccessibleFile;

    var local_buf: [windows_path_max]u8 = undefined;
    const local = local_buf[0..expanded.len];
    for (expanded, local) |b, *out| out.* = if (b == '/') '\\' else b;

    if (std.mem.startsWith(u8, local, "\\\\")) {
        // The files of WSL look like a share but are on this computer.
        for ([_][]const u8{ "\\\\wsl.localhost\\", "\\\\wsl$\\" }) |prefix| {
            if (std.ascii.startsWithIgnoreCase(local, prefix)) break;
        } else return error.RemoteFile;
    } else if (!std.mem.startsWith(u8, local, "\\") and
        !(local.len >= 3 and std.ascii.isAlphabetic(local[0]) and local[1] == ':' and local[2] == '\\'))
    {
        // The core resolves a relative path that exists. ShellExecuteW would
        // search for any other.
        return error.InaccessibleFile;
    }

    const len = std.unicode.utf8ToUtf16Le(buf, local) catch return error.MalformedURL;
    buf[len] = 0;
    const path = buf[0..len :0];
    try checkFile(path, local);
    return path;
}

fn checkFile(path: [:0]const u16, local: []const u8) WindowsLinkError!void {
    const attrs = windows.exp.kernel32.GetFileAttributesW(path.ptr);
    if (attrs == windows.INVALID_FILE_ATTRIBUTES) return error.InaccessibleFile;
    if (attrs & windows.FILE_ATTRIBUTE_DIRECTORY != 0) return;
    // A stream of a file, not a file.
    if (std.mem.indexOfScalarPos(u8, local, 2, ':') != null) return error.UnsafeFile;
    if (windowsUnsafeExtension(local)) return error.UnsafeFile;
}

/// Whether a text starts with the scheme of a URL. A single letter is a drive.
fn hasScheme(text: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return false;
    if (colon < 2 or !std.ascii.isAlphabetic(text[0])) return false;
    for (text[0..colon]) |b| switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', '+', '-', '.' => {},
        else => return false,
    };
    return true;
}

fn checkCharacters(text: []const u8) WindowsLinkError!void {
    const view = std.unicode.Utf8View.init(text) catch return error.UnsafeCharacter;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (unsafeLinkCodepoint(cp)) return error.UnsafeCharacter;
}

/// Characters that are invisible, break the line or reverse the text, the same
/// as on macOS.
pub fn unsafeLinkCodepoint(cp: u21) bool {
    return switch (cp) {
        0x00...0x1F, 0x7F...0x9F => true,
        0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069 => true,
        0x2028...0x2029 => true,
        0x2060, 0xFEFF => true,
        else => false,
    };
}

fn windowsUnsafeExtension(path: []const u8) bool {
    const base_start = if (std.mem.lastIndexOfAny(u8, path, "\\/")) |idx| idx + 1 else 0;
    const base = std.mem.trimEnd(u8, path[base_start..], ". ");
    // Windows drops a last component such as "." or "x\..", so the file is an
    // earlier component: "cmd.exe\." is cmd.exe.
    if (base.len == 0) return true;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return false;
    const ext = base[dot + 1 ..];
    for (windows_unsafe_extensions) |unsafe| {
        if (std.ascii.eqlIgnoreCase(ext, unsafe)) return true;
    }
    return false;
}

test "windows OSC 8 link safety" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var buf: [windows_path_max:0]u16 = undefined;

    try testing.expectEqual(null, try windowsUrlTarget("https://example.com/a", &buf));
    try testing.expectEqual(null, try windowsUrlTarget("mailto:a@example.com", &buf));
    try testing.expectError(error.MalformedURL, windowsUrlTarget("https:relative", &buf));
    try testing.expectError(error.UnsafeCharacter, windowsUrlTarget("https://a\x1b.com", &buf));
    try testing.expectError(error.UnsupportedScheme, windowsUrlTarget("ms-msdt:/id", &buf));
    try testing.expectError(error.MalformedURL, windowsUrlTarget("C:\\Windows", &buf));
    try testing.expectError(error.RemoteFile, windowsUrlTarget("file://server/share/a.txt", &buf));
    try testing.expectError(error.MalformedURL, windowsUrlTarget("file:///C:/Windows?x", &buf));
    try testing.expectError(error.UnsafeFile, windowsUrlTarget("file:///C:/Windows/System32/cmd.exe", &buf));
    try testing.expectError(error.UnsafeFile, windowsUrlTarget("file:///C:/Windows/System32/cmd%2EEXE", &buf));
    try testing.expectError(error.UnsafeFile, windowsUrlTarget("file:///C:/a.txt:b.exe", &buf));
    try testing.expectError(error.InaccessibleFile, windowsUrlTarget("file:///C:/definitely-not-here.txt", &buf));
    try testing.expect((try windowsUrlTarget("file:///C:/Windows", &buf)) != null);
    try testing.expect((try windowsUrlTarget("file://localhost/C:/Windows/", &buf)) != null);

    try testing.expect(windowsUnsafeExtension("C:\\x\\run.Bat. "));
    try testing.expect(!windowsUnsafeExtension("C:\\x.exe\\notes.txt"));
    try testing.expect(!windowsUnsafeExtension("C:\\x\\README"));
    try testing.expect(windowsUnsafeExtension("C:\\x\\run.exe\\"));
    try testing.expect(windowsUnsafeExtension("C:\\x\\run.exe\\."));
    try testing.expect(windowsUnsafeExtension("C:\\x\\run.exe\\y\\.."));
    try testing.expect(!windowsUnsafeExtension("C:\\x\\..\\notes.txt"));
}

fn openThread(io: std.Io, exe_: std.process.Child) void {
    // Copy the exe so it is non-const. This is necessary because wait()
    // requires a mutable reference and we can't have one as a thread
    // param.
    var exe = exe_;
    if (exe.stderr) |stderr| {
        var buffer: [256]u8 = undefined;
        var stream = stderr.readerStreaming(io, &buffer);
        const reader = &stream.interface;
        while (true) {
            // Read inclusively so the delimiter is consumed:
            // takeDelimiterExclusive leaves the '\n' buffered, so once the
            // child writes a line this loop would receive an empty slice
            // forever, pinning a core and spamming empty warnings.
            const line = reader.takeDelimiterInclusive('\n') catch |outer| switch (outer) {
                error.EndOfStream => break,
                error.ReadFailed => break,
                error.StreamTooLong => reader.take(buffer.len) catch |inner| switch (inner) {
                    error.ReadFailed => break,
                    error.EndOfStream => break,
                },
            };
            log.warn("open stderr={s}", .{std.mem.trimEnd(u8, line, "\n")});
        }
    }
    _ = exe.wait(io) catch {};
}

test "windows plain path link safety" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var buf: [windows_path_max:0]u16 = undefined;

    _ = try windowsPlainPathTarget("C:\\Windows", &buf);
    _ = try windowsPlainPathTarget("C:/Windows/", &buf);
    _ = try windowsPlainPathTarget("C:\\Windows\\System32\\drivers\\etc\\hosts", &buf);
    _ = try windowsPlainPathTarget("C:\\Windows\\System32\\..", &buf);
    try testing.expectError(error.UnsafeFile, windowsPlainPathTarget("C:\\Windows\\System32\\cmd.exe", &buf));
    try testing.expectError(error.UnsafeFile, windowsPlainPathTarget("C:\\Windows\\System32\\cmd.exe\\.", &buf));
    try testing.expectError(error.UnsafeFile, windowsPlainPathTarget("C:\\Windows\\System32\\cmd.exe\\x\\..", &buf));
    try testing.expectError(error.UnsafeFile, windowsPlainPathTarget("C:/Windows/System32/cmd.exe/.", &buf));
    try testing.expectError(error.InaccessibleFile, windowsPlainPathTarget("C:\\definitely-not-here.txt", &buf));
    try testing.expectError(error.InaccessibleFile, windowsPlainPathTarget("cmd", &buf));
    try testing.expectError(error.InaccessibleFile, windowsPlainPathTarget("src/main.zig", &buf));
    try testing.expectError(error.RemoteFile, windowsPlainPathTarget("\\\\server\\share\\a.txt", &buf));
    try testing.expectError(error.RemoteFile, windowsPlainPathTarget("//?/C:/Windows", &buf));
    try testing.expectError(error.UnsafeCharacter, windowsPlainPathTarget("C:\\Win\u{202E}dows", &buf));
}

test "link scheme" {
    const testing = std.testing;
    try testing.expect(hasScheme("https://example.com"));
    try testing.expect(hasScheme("ms-settings:display"));
    try testing.expect(!hasScheme("C:\\Windows"));
    try testing.expect(!hasScheme("src/main.zig:12"));
    try testing.expect(!hasScheme("\\\\server\\share"));
    try testing.expect(!hasScheme(":a"));
    try testing.expect(!hasScheme("a"));
}
