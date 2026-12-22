const std = @import("std");
const H = std.os.windows.HANDLE;
pub const Coord = extern struct { x: i16, y: i16 };
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Path = [320]u16;
const invalid = std.math.maxInt(usize);

extern "kernel32" fn CreatePseudoConsole(Coord, H, H, u32, *H) callconv(.winapi) i32;
extern "kernel32" fn ResizePseudoConsole(H, Coord) callconv(.winapi) i32;
extern "kernel32" fn ClosePseudoConsole(H) callconv(.winapi) void;
extern "kernel32" fn GetLastError() u32;
extern "kernel32" fn CreateDirectoryW([*:0]const u16, ?H) i32;
extern "kernel32" fn GetFileAttributesW([*:0]const u16) u32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?H, u32, u32, ?H) H;
extern "kernel32" fn CloseHandle(H) i32;
extern "kernel32" fn GetFileSizeEx(H, *i64) i32;
extern "kernel32" fn ReadFile(H, [*]u8, u32, *u32, ?H) i32;
extern "kernel32" fn WriteFile(H, [*]const u8, u32, *u32, ?H) i32;
extern "kernel32" fn MoveFileW([*:0]const u16, [*:0]const u16) i32;
extern "kernel32" fn DeleteFileW([*:0]const u16) i32;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?H, u32) ?H;
extern "kernel32" fn GetProcAddress(H, [*:0]const u8) ?*const anyopaque;
extern "kernel32" fn FreeLibrary(H) i32;
extern "bcrypt" fn BCryptGenRandom(?H, [*]u8, u32, u32) callconv(.winapi) i32;

fn path(buf: *Path, base: []const u16, leaf: []const u16) ![:0]const u16 {
    const len = base.len + 1 + leaf.len;
    if (len >= 260) return error.PathTooLong;
    @memcpy(buf[0..base.len], base);
    buf[base.len] = '\\';
    @memcpy(buf[base.len + 1 .. len], leaf);
    buf[len] = 0;
    return buf[0..len :0];
}

// Publish only complete files. Concurrent first launches can race to rename
// their own temporary file. Every caller verifies the winning file below.
fn publish(dir: []const u16, dest: [:0]const u16, bytes: []const u8) !void {
    var random: [16]u8 = undefined;
    if (BCryptGenRandom(null, &random, random.len, 2) != 0) return error.NoRandom;
    var name: [32]u16 = undefined;
    for (std.fmt.hex(@as(u128, @bitCast(random))), &name) |ch, *unit| unit.* = ch;
    var buf: Path = undefined;
    const tmp = try path(&buf, dir, &name);
    const file = CreateFileW(tmp, 0x40000000, 0, null, 1, 0x80, null);
    if (@intFromPtr(file) == invalid) return error.CacheWrite;
    defer _ = DeleteFileW(tmp);
    {
        defer _ = CloseHandle(file);
        var written: u32 = 0;
        if (WriteFile(file, bytes.ptr, @intCast(bytes.len), &written, null) == 0 or written != bytes.len) return error.CacheWrite;
    }
    _ = MoveFileW(tmp, dest);
}

fn pin(dir: []const u16, dest: [:0]const u16, bytes: []const u8) !H {
    if (GetFileAttributesW(dest) == 0xffffffff) try publish(dir, dest, bytes);
    if (GetFileAttributesW(dest) & 0x410 != 0) return error.InvalidCache;
    const file = CreateFileW(dest, 0x80000000, 1, null, 3, 0x00200000, null);
    if (@intFromPtr(file) == invalid) return error.CacheRead;
    errdefer _ = CloseHandle(file);
    var size: i64 = 0;
    if (GetFileSizeEx(file, &size) == 0 or size != bytes.len) return error.InvalidCache;
    var buf: [16384]u8 = undefined;
    var offset: usize = 0;
    while (offset < bytes.len) {
        var read: u32 = 0;
        const n = @min(bytes.len - offset, buf.len);
        if (ReadFile(file, &buf, @intCast(n), &read, null) == 0 or read != n or !std.mem.eql(u8, buf[0..n], bytes[offset..][0..n])) return error.InvalidCache;
        offset += n;
    }
    return file;
}

// Only create missing components of an absolute local cache path.
fn ensureDirectory(dir: [:0]const u16) !void {
    if (GetFileAttributesW(dir) == 0xffffffff) {
        if (CreateDirectoryW(dir.ptr, null) == 0) switch (GetLastError()) {
            183 => {},
            3 => {
                const split = std.mem.lastIndexOfScalar(u16, dir, '\\') orelse return error.CacheCreate;
                if (split <= 2) return error.CacheCreate;
                var buf: Path = undefined;
                @memcpy(buf[0..split], dir[0..split]);
                buf[split] = 0;
                try ensureDirectory(buf[0..split :0]);
                if (CreateDirectoryW(dir.ptr, null) == 0 and GetLastError() != 183) return error.CacheCreate;
            },
            else => return error.CacheCreate,
        };
    }
    if (GetFileAttributesW(dir) & 0x410 != 0x10) return error.InvalidCache;
}

pub const Runtime = struct {
    create: *const @TypeOf(CreatePseudoConsole) = CreatePseudoConsole,
    resize: *const @TypeOf(ResizePseudoConsole) = ResizePseudoConsole,
    close: *const @TypeOf(ClosePseudoConsole) = ClosePseudoConsole,
    module: ?H = null,
    dll: ?H = null,
    host: ?H = null,

    pub fn init() Runtime {
        // Inbox ConPTY on build 26300 consumes queries that Termole must
        // answer. Prefer the tested pair, falling back to the OS if needed.
        return embedded() catch .{};
    }

    fn embedded() !Runtime {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const root = try @import("user_paths").root(a, .cache) orelse return error.NoLocalData;
        if (root[1] != ':') return error.NoLocalData;
        const cache = try std.fs.path.join(a, &.{ root, "termole" });
        std.mem.replaceScalar(u8, cache, '/', '\\');
        var buf: Path = undefined;
        const dir = try path(&buf, try std.unicode.wtf8ToWtf16LeAlloc(a, cache), wide("conpty-1.25.261109001"));
        try ensureDirectory(dir);
        var dll_path: Path = undefined;
        var host_path: Path = undefined;
        const file = try path(&dll_path, dir, wide("conpty.dll"));
        const dll = try pin(dir, file, @embedFile("console-dll"));
        errdefer _ = CloseHandle(dll);
        const host = try pin(dir, try path(&host_path, dir, wide("OpenConsole.exe")), @embedFile("console-host"));
        errdefer _ = CloseHandle(host);
        const module = LoadLibraryExW(file, null, 0x800) orelse return error.NoRuntime;
        errdefer _ = FreeLibrary(module);
        return .{
            .module = module,
            .host = host,
            .dll = dll,
            .create = @ptrCast(GetProcAddress(module, "ConptyCreatePseudoConsole") orelse return error.NoRuntime),
            .resize = @ptrCast(GetProcAddress(module, "ConptyResizePseudoConsole") orelse return error.NoRuntime),
            .close = @ptrCast(GetProcAddress(module, "ConptyClosePseudoConsole") orelse return error.NoRuntime),
        };
    }

    pub fn deinit(self: Runtime) void {
        if (self.module) |m| _ = FreeLibrary(m);
        if (self.host) |h| _ = CloseHandle(h);
        if (self.dll) |h| _ = CloseHandle(h);
    }
};

test "embedded console pair loads without the install directory" {
    const runtime = try Runtime.embedded();
    defer runtime.deinit();
    try std.testing.expect(runtime.module != null);
}
