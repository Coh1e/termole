const std = @import("std");
const log = @import("log.zig");
const c = @import("sdk");
const H = std.os.windows.HANDLE;
const PipeConnection = @import("session").PipeConnection;
// Interim diagnostic records precede the final exit status. The high bit
// belongs to the length so every 32-bit child exit code remains available.
const diagnostic_flag: u32 = 1 << 31;
const normal_magic = 0x01454c4f4d524554;
const environment_magic = 0x02454c4f4d524554;
const max_environment_units = 1024 * 1024;

const Header = extern struct {
    magic: u64 = normal_magic,
    handles: [4]usize = @splat(0),
    units: u32,
    cwd_len: u32,
};

fn name(pid: u32, buf: *[64]u16) ![:0]u16 {
    var bytes: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&bytes, "\\\\.\\pipe\\Termole.Zig.{d}", .{pid});
    for (path, 0..) |ch, i| buf[i] = ch;
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

fn transfer(pipe: H, comptime writing: bool, bytes: if (writing) []const u8 else []u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        var n: u32 = 0;
        const len: u32 = @intCast(bytes.len - offset);
        const ok = if (writing) c.WriteFile(pipe, bytes[offset..].ptr, len, &n, null) else c.ReadFile(pipe, bytes[offset..].ptr, len, &n, null);
        if (ok == 0 or n == 0) return error.PipeClosed;
        offset += n;
    }
}

pub fn request(io: std.Io, pid: u32, line: []const u16, connection: ?PipeConnection, send_environment: bool) !u32 {
    var buf: [64]u16 = undefined;
    const path = try name(pid, &buf);
    var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try std.Io.Dir.cwd().realPath(io, &cwd_buf)];
    var header = Header{ .units = @intCast(line.len), .cwd_len = @intCast(cwd.len) };
    if (send_environment) header.magic = environment_magic;
    if (connection) |p| header.handles = .{ @intFromPtr(p.caller), @intFromPtr(p.streams.stdin), @intFromPtr(p.streams.stdout), @intFromPtr(p.streams.stderr) };
    var attempts: usize = 0;
    const pipe = while (attempts < 100) : (attempts += 1) {
        const h = c.CreateFileW(path.ptr, 0xc0000000, 0, null, c.OPEN_EXISTING, c.SECURITY_SQOS_PRESENT | c.SECURITY_IDENTIFICATION, null);
        if (h != c.INVALID_HANDLE_VALUE) break h.?;
        if (c.GetLastError() != c.ERROR_PIPE_BUSY) return error.ServerUnavailable;
        _ = c.WaitNamedPipeW(path.ptr, 50);
    } else return error.ServerBusy;
    defer _ = c.CloseHandle(pipe);
    var server_pid: u32 = 0;
    if (c.GetNamedPipeServerProcessId(pipe, &server_pid) == 0 or server_pid != pid) return error.WrongServer;
    try transfer(pipe, true, std.mem.asBytes(&header));
    try transfer(pipe, true, std.mem.sliceAsBytes(line));
    try transfer(pipe, true, cwd);
    if (send_environment) {
        const raw = c.GetEnvironmentStringsW() orelse return error.EnvironmentUnavailable;
        defer _ = c.FreeEnvironmentStringsW(raw);
        var n: usize = 2;
        while (raw[n - 2] != 0 or raw[n - 1] != 0) {
            if (n == max_environment_units) return error.EnvironmentTooLarge;
            n += 1;
        }
        const units: u32 = @intCast(n);
        try transfer(pipe, true, std.mem.asBytes(&units));
        try transfer(pipe, true, std.mem.sliceAsBytes(raw[0..n]));
    }
    while (true) {
        var result: [2]u32 = undefined;
        try transfer(pipe, false, std.mem.asBytes(&result));
        const len = result[1] & ~diagnostic_flag;
        var reason: [256]u8 = undefined;
        if (len > reason.len) return error.InvalidResponse;
        if (len != 0) {
            try transfer(pipe, false, reason[0..len]);
            const kind: log.Level = if (result[1] & diagnostic_flag == 0) .err else switch (result[0]) {
                0 => .err,
                1 => .warning,
                2 => .info,
                else => return error.InvalidResponse,
            };
            log.write(kind, reason[0..len]);
        }
        if (result[1] & diagnostic_flag == 0) return result[0];
    }
}

// Only accept clients from this logon at the same integrity level.
const Identity = struct {
    stats: c.TOKEN_STATISTICS = undefined,
    label: [128]u8 align(8) = undefined,

    fn query(self: *Identity, process: H) !c.PSID {
        var token: c.HANDLE = null;
        if (c.OpenProcessToken(process, c.TOKEN_QUERY, &token) == 0) return error.ClientDenied;
        defer _ = c.CloseHandle(token);
        var size: u32 = 0;
        if (c.GetTokenInformation(token, c.TokenStatistics, &self.stats, @sizeOf(c.TOKEN_STATISTICS), &size) == 0 or
            c.GetTokenInformation(token, c.TokenIntegrityLevel, &self.label, self.label.len, &size) == 0) return error.ClientDenied;
        const label: *const c.TOKEN_MANDATORY_LABEL = @ptrCast(&self.label);
        return label.Label.Sid;
    }
};

pub const Peer = struct {
    process: H,
    pipe: H,
    cwd: []const u8,
    handles: [4]usize,
    environment: ?*const std.process.Environ.Map,
    replied: *bool,

    pub fn started(self: Peer) !void {
        const result = [2]u32{ 0, 0 };
        try transfer(self.pipe, true, std.mem.asBytes(&result));
        self.replied.* = true;
        // A no-wait window may live for days. Its request arena stays alive,
        // but the connection and client process handle are no longer needed.
        _ = c.CloseHandle(self.process);
        _ = c.CloseHandle(self.pipe);
    }

    pub fn diagnostic(self: Peer, kind: log.Level, message: []const u8) !void {
        if (self.replied.*) return;
        if (message.len > 256) return error.MessageTooLong;
        const record = [2]u32{ @backingInt(kind), diagnostic_flag | @as(u32, @intCast(message.len)) };
        try transfer(self.pipe, true, std.mem.asBytes(&record));
        try transfer(self.pipe, true, message);
    }

    pub fn duplicate(self: Peer, index: usize) !H {
        const raw = self.handles[index];
        if (raw == 0 or raw > std.math.maxInt(u32)) return error.InvalidStream;
        var handle: c.HANDLE = null;
        if (c.DuplicateHandle(self.process, @ptrFromInt(raw), c.GetCurrentProcess(), &handle, 0, 0, c.DUPLICATE_SAME_ACCESS) == 0) return error.InvalidStream;
        return handle.?;
    }
};

fn readEnvironment(pipe: H, a: std.mem.Allocator) !std.process.Environ.Map {
    var units: u32 = undefined;
    try transfer(pipe, false, std.mem.asBytes(&units));
    if (units < 2 or units > max_environment_units) return error.InvalidRequest;
    const raw = try a.alloc(u16, units);
    try transfer(pipe, false, std.mem.sliceAsBytes(raw));
    return parseEnvironment(a, raw);
}

fn parseEnvironment(a: std.mem.Allocator, raw: []const u16) !std.process.Environ.Map {
    if (raw.len < 2 or (raw.len > 2 and raw[0] == 0) or
        std.mem.indexOf(u16, raw, &.{ 0, 0 }) != raw.len - 2) return error.InvalidRequest;
    var entries = std.mem.tokenizeScalar(u16, raw, 0);
    while (entries.next()) |entry| {
        // Windows drive-specific names may begin with '='.
        if (std.mem.indexOfScalar(u16, entry[1..], '=') == null) return error.InvalidRequest;
    }
    var map = std.process.Environ.Map.init(a);
    try map.putWindowsBlock(.{ .ptr = raw[0 .. raw.len - 1 :0].ptr });
    return map;
}

test "client environment validates the full Windows block before decoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const env = try parseEnvironment(a, wide("A=中文=1\x00EMPTY=\x00=C:=C:\\dir\x00\x00"));
    try std.testing.expectEqualStrings("中文=1", env.get("a").?);
    try std.testing.expectEqualStrings("", env.get("EMPTY").?);
    try std.testing.expectEqualStrings("C:\\dir", env.get("=C:").?);
    try std.testing.expectEqual(0, (try parseEnvironment(a, &.{ 0, 0 })).count());
    inline for (.{ "", "A=x\x00", "A=x\x00\x00B=y\x00\x00", "=x\x00\x00", "A\x00\x00", "\x00B=y\x00\x00" }) |bad|
        try std.testing.expectError(error.InvalidRequest, parseEnvironment(a, wide(bad)));
}

fn receive(io: std.Io, pipe: H, replied: *bool, comptime dispatch: anytype) !u32 {
    var header: Header = undefined;
    try transfer(pipe, false, std.mem.asBytes(&header));
    if ((header.magic != normal_magic and header.magic != environment_magic) or header.units == 0 or header.units > 32767 or
        header.cwd_len == 0 or header.cwd_len > std.Io.Dir.max_path_bytes) return error.InvalidRequest;
    var pid: u32 = 0;
    if (c.GetNamedPipeClientProcessId(pipe, &pid) == 0) return error.ClientDenied;
    const client = c.OpenProcess(c.PROCESS_DUP_HANDLE | c.PROCESS_QUERY_LIMITED_INFORMATION | c.SYNCHRONIZE, 0, pid) orelse return error.ClientDenied;
    defer if (!replied.*) {
        _ = c.CloseHandle(client);
    };
    var local: Identity = .{};
    var remote: Identity = .{};
    const sid = try local.query(c.GetCurrentProcess().?);
    const other = try remote.query(client);
    if (c.EqualSid(sid, other) == 0 or !std.meta.eql(local.stats.AuthenticationId, remote.stats.AuthenticationId)) return error.ClientDenied;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try a.alloc(u16, header.units);
    const cwd = try a.alloc(u8, header.cwd_len);
    try transfer(pipe, false, std.mem.sliceAsBytes(line));
    try transfer(pipe, false, cwd);
    if (std.mem.indexOfScalar(u16, line, 0) != null or std.mem.indexOfScalar(u8, cwd, 0) != null or
        !std.unicode.wtf8ValidateSlice(cwd) or !std.fs.path.isAbsolute(cwd)) return error.InvalidRequest;
    const environment = if (header.magic == environment_magic) try readEnvironment(pipe, a) else null;
    return dispatch(io, a, line, Peer{ .process = client, .pipe = pipe, .cwd = cwd, .handles = header.handles, .environment = if (environment) |*env| env else null, .replied = replied });
}

var active = std.atomic.Value(usize).init(0);

fn worker(io: std.Io, pipe: H, comptime dispatch: anytype) void {
    defer _ = active.fetchSub(1, .monotonic);
    var message: []const u8 = "";
    var replied = false;
    defer if (!replied) {
        _ = c.CloseHandle(pipe);
    };
    const code = receive(io, pipe, &replied, dispatch) catch |err| blk: {
        message = @import("script.zig").diagnostic(err);
        break :blk 1;
    };
    if (replied) return;
    const result = [2]u32{ code, @intCast(message.len) };
    transfer(pipe, true, std.mem.asBytes(&result)) catch return;
    transfer(pipe, true, message) catch return;
}

fn announce(io: std.Io, target: []const u8) !?H {
    var digits: [16]u8 = undefined;
    const line = try std.fmt.bufPrint(&digits, "{d}\n", .{c.GetCurrentProcessId()});
    if (std.mem.eql(u8, target, "1") or std.mem.eql(u8, target, "2")) {
        const output = if (target[0] == '1') std.Io.File.stdout() else std.Io.File.stderr();
        try output.writeStreamingAll(io, line);
        const kind = c.GetFileType(output.handle);
        if (kind == c.FILE_TYPE_PIPE or kind == c.FILE_TYPE_DISK) {
            _ = c.SetStdHandle(if (target[0] == '1') c.STD_OUTPUT_HANDLE else c.STD_ERROR_HANDLE, null);
            output.close(io);
        }
        return null;
    }
    if (std.mem.findNone(u8, target, "0123456789") == null) return error.InvalidPidTarget;
    const a = std.heap.page_allocator;
    const path = try std.unicode.wtf8ToWtf16LeAllocZ(a, target);
    defer a.free(path);
    // Keep the delete-on-close handle private. Windows also closes it on
    // forced termination, without a later path-based delete of a replacement.
    const raw = c.CreateFileW(path.ptr, c.GENERIC_WRITE, c.FILE_SHARE_READ | c.FILE_SHARE_DELETE, null, c.CREATE_NEW, c.FILE_FLAG_DELETE_ON_CLOSE, null);
    if (raw == c.INVALID_HANDLE_VALUE) return error.CreatePidFile;
    const file = raw.?;
    errdefer _ = c.CloseHandle(file);
    if (c.GetFileType(file) != c.FILE_TYPE_DISK) return error.InvalidPidTarget;
    transfer(file, true, line) catch return error.WritePidFile;
    return file;
}

pub fn serve(io: std.Io, print_pid: ?[]const u8, comptime dispatch: anytype) !u32 {
    var buf: [64]u16 = undefined;
    const path = try name(c.GetCurrentProcessId(), &buf);
    var pid_file: ?H = null;
    defer if (pid_file) |file| {
        _ = c.CloseHandle(file);
    };
    var first: u32 = c.FILE_FLAG_FIRST_PIPE_INSTANCE;
    while (true) {
        const h = c.CreateNamedPipeW(path.ptr, @as(u32, c.PIPE_ACCESS_DUPLEX) | first, c.PIPE_REJECT_REMOTE_CLIENTS, c.PIPE_UNLIMITED_INSTANCES, 4096, 4096, 0, null);
        if (h == c.INVALID_HANDLE_VALUE) return error.CreateServer;
        if (first != 0) {
            errdefer _ = c.CloseHandle(h);
            if (print_pid) |target| pid_file = try announce(io, target);
        }
        first = 0;
        const pipe = h.?;
        if (c.ConnectNamedPipe(pipe, null) == 0 and c.GetLastError() != c.ERROR_PIPE_CONNECTED) {
            _ = c.CloseHandle(pipe);
            continue;
        }
        // Keep an instance available for the listener even under load.
        if (active.load(.monotonic) >= 128) {
            _ = c.CloseHandle(pipe);
            continue;
        }
        _ = active.fetchAdd(1, .monotonic);
        const thread = std.Thread.spawn(.{}, worker, .{ io, pipe, dispatch }) catch {
            _ = active.fetchSub(1, .monotonic);
            _ = c.CloseHandle(pipe);
            continue;
        };
        thread.detach();
    }
}
