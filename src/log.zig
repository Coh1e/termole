const std = @import("std");
const c = @import("sdk");

pub const Level = enum(u32) { err, warning, info, none };
const Color = enum { never, always, auto };

// Each request runs on its own window thread. The caller formats IPC records
// using its own stderr handle, never the server's console capabilities.
threadlocal var level: Level = .warning;
threadlocal var color: Color = .auto;

const Writer = @import("session").InputWriter;
threadlocal var pipe: ?std.os.windows.HANDLE = null;
threadlocal var writer: ?*Writer = null;

// Probe before the Pipe inherits stderr. Even a console-mode query can
// queue behind a synchronous write on the shared pipe handle.
pub fn init() void {
    const handle = std.Io.File.stderr().handle;
    if (c.GetFileType(handle) == c.FILE_TYPE_PIPE) pipe = handle;
}

pub fn finish() void {
    if (writer) |w| w.finishDiagnostics();
    writer = null;
    pipe = null;
}

pub fn option(flag: []const u8, args: anytype) !bool {
    const eq = std.mem.eql;
    const starts = std.mem.startsWith;
    const raw: ?[]const u8 = if (eq(u8, flag, "-d") or eq(u8, flag, "--log-level"))
        args.next() orelse return error.Usage
    else if (starts(u8, flag, "--log-level="))
        flag["--log-level=".len..]
    else if (starts(u8, flag, "-d"))
        flag[2..]
    else blk: {
        const mode = if (eq(u8, flag, "-l") or eq(u8, flag, "--log-colorize"))
            "auto"
        else if (starts(u8, flag, "--log-colorize="))
            flag["--log-colorize=".len..]
        else if (starts(u8, flag, "-l"))
            flag[2..]
        else
            return false;
        color = std.meta.stringToEnum(Color, mode) orelse return error.Usage;
        break :blk null;
    };
    if (raw) |name| {
        level = if (eq(u8, name, "error")) .err else if (eq(u8, name, "err")) return error.Usage else std.meta.stringToEnum(Level, name) orelse return error.Usage;
    }
    return true;
}

pub fn enabled(kind: Level) bool {
    return level != .none and @backingInt(kind) <= @backingInt(level);
}

pub fn write(kind: Level, message: []const u8) void {
    if (!enabled(kind)) return;
    var mode: u32 = 0;
    var probe: [1]u16 = undefined;
    const ansi = color == .always or (color == .auto and pipe == null and
        c.GetConsoleMode(std.Io.File.stderr().handle, &mode) != 0 and
        mode & c.ENABLE_VIRTUAL_TERMINAL_PROCESSING != 0 and
        c.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("NO_COLOR"), &probe, probe.len) == 0);
    const prefix: []const u8 = if (!ansi) "" else switch (kind) {
        .err => "\x1b[31m",
        .warning => "\x1b[33m",
        .info => "\x1b[36m",
        .none => return,
    };
    const reset: []const u8 = if (ansi) "\x1b[0m" else "";
    const format = "{s}termole:{s} {s}\n";
    if (pipe) |handle| {
        if (writer == null) writer = Writer.startDiagnostics(handle) catch return;
        var buffer: [512]u8 = undefined;
        const bytes = std.fmt.bufPrint(&buffer, format, .{ prefix, reset, message }) catch return;
        writer.?.enqueue(bytes) catch {};
    } else {
        // The parent shell may already be editing a new prompt when we fail.
        var screen: c.CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (c.GetConsoleScreenBufferInfo(std.Io.File.stderr().handle, &screen) != 0) {
            const start: []const u8 = if (screen.dwCursorPosition.X == 0) "" else "\r\n";
            std.debug.print("{s}{s}termole:{s} {s}\r\n", .{ start, prefix, reset, message });
        } else std.debug.print(format, .{ prefix, reset, message });
    }
}
