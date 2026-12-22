const std = @import("std");
const win = std.os.windows;
const H = win.HANDLE;
const pty = @import("conpty.zig");
const Coord = pty.Coord;
const Startup = extern struct { info: win.STARTUPINFOW, attributes: H };

extern "kernel32" fn CreatePipe(*H, *H, ?*anyopaque, u32) i32;
extern "kernel32" fn CloseHandle(H) i32;
extern "kernel32" fn CancelSynchronousIo(H) i32;
extern "kernel32" fn CreateEventW(?H, i32, i32, ?[*:0]const u16) ?H;
extern "kernel32" fn SetEvent(H) i32;
extern "kernel32" fn ResetEvent(H) i32;
extern "kernel32" fn GetCurrentProcess() H;
extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, ?[*]u16, ?*?[*]u16) u32;
extern "kernel32" fn DuplicateHandle(H, H, H, *H, u32, i32, u32) i32;
extern "kernel32" fn InitializeProcThreadAttributeList(?H, u32, u32, *usize) i32;
extern "kernel32" fn DeleteProcThreadAttributeList(H) void;
extern "kernel32" fn UpdateProcThreadAttribute(H, u32, usize, H, usize, ?H, ?*usize) i32;
extern "kernel32" fn CreateProcessW(?[*:0]const u16, [*:0]u16, ?H, ?H, i32, u32, ?*const anyopaque, ?[*:0]const u16, *Startup, *win.PROCESS.INFORMATION) i32;
extern "kernel32" fn WriteFile(H, [*]const u8, u32, *u32, ?H) i32;
extern "kernel32" fn ReadFile(H, [*]u8, u32, *u32, ?H) i32;
extern "kernel32" fn WaitForSingleObject(H, u32) u32;
extern "kernel32" fn ResumeThread(H) u32;
extern "kernel32" fn GetExitCodeProcess(H, *u32) i32;
extern "kernel32" fn CreateJobObjectW(?H, ?[*:0]const u16) ?H;
extern "kernel32" fn SetInformationJobObject(H, u32, *const JobLimits, u32) i32;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const H, i32, u32) u32;
extern "kernel32" fn GetLastError() u32;
extern "kernel32" fn GetConsoleMode(H, *u32) i32;

// JOBOBJECT_EXTENDED_LIMIT_INFORMATION on Windows x64.
const JobLimits = extern struct {
    process_time: i64 = 0,
    job_time: i64 = 0,
    flags: u32 = 0x2000, // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    min_working_set: usize = 0,
    max_working_set: usize = 0,
    active_processes: u32 = 0,
    affinity: usize = 0,
    priority: u32 = 0,
    scheduling: u32 = 0,
    io_counters: [6]u64 = @splat(0),
    memory_limits_and_peaks: [4]usize = @splat(0),
};

fn geometry(cols: u16, rows: u16) !Coord {
    if (cols == 0 or rows == 0 or cols > 32767 or rows > 32767) return error.InvalidGeometry;
    return .{ .x = @intCast(cols), .y = @intCast(rows) };
}

// Borrowed only during launch. A null stderr keeps diagnostics on ConPTY.
// Redirected sessions always track the process owning the external streams.
pub const PipeConnection = struct { caller: H, streams: PipeStreams };
pub const PipeStreams = struct { stdin: H, stdout: H, stderr: ?H = null };

// A console handle belongs to the caller's console, not the new ConPTY.
// Keep it in the client and give the child a real pipe, just like a shell
// capture. Already redirected files and pipes must stay byte-transparent.
pub const ConsoleOutput = struct {
    writer: H,
    thread: std.Thread,

    pub fn connect(self: *?ConsoleOutput, target: H) !H {
        var mode: u32 = 0;
        if (GetConsoleMode(target, &mode) == 0) return target;
        var reader: H = undefined;
        var writer: H = undefined;
        if (CreatePipe(&reader, &writer, null, 0) == 0) return error.PipeFailed;
        errdefer _ = CloseHandle(reader);
        errdefer _ = CloseHandle(writer);
        self.* = .{ .writer = writer, .thread = try std.Thread.spawn(.{}, pump, .{ reader, target }) };
        return writer;
    }

    fn pump(reader: H, target: H) void {
        defer _ = CloseHandle(reader);
        var buf: [8192]u8 = undefined;
        var n: u32 = 0;
        while (ReadFile(reader, &buf, buf.len, &n, null) != 0 and n != 0)
            Session.writeAll(target, buf[0..n]) catch return;
    }

    pub fn finish(self: ConsoleOutput) void {
        _ = CloseHandle(self.writer);
        // Drain the last result before the calling shell prints its prompt.
        // A disconnected server or paused outer console must not hold us forever.
        const handle = self.thread.getHandle();
        if (WaitForSingleObject(handle, 3000) == 258) {
            while (WaitForSingleObject(handle, 10) == 258) _ = CancelSynchronousIo(handle);
        }
        self.thread.join();
    }
};

const Environment = std.process.Environ;
const unicode_environment = 0x400;
const Order = struct {
    keys: []const []const u8,
    fn upper(cp: u21) u21 {
        return if (std.math.cast(u16, cp)) |u| win.toUpperWtf16(u) else cp;
    }
    pub fn lessThan(self: Order, lhs: usize, rhs: usize) bool {
        var l = std.unicode.Wtf8View.initUnchecked(self.keys[lhs]).iterator();
        var r = std.unicode.Wtf8View.initUnchecked(self.keys[rhs]).iterator();
        while (l.nextCodepoint()) |left| {
            const right = r.nextCodepoint() orelse return false;
            if (upper(left) != upper(right)) return upper(left) < upper(right);
        }
        return r.nextCodepoint() != null;
    }
};

// Never edit the host environment: several server threads may launch at once.
fn terminalDefaults(vars: *Environment.Map, cwd: ?[:0]const u16) !void {
    // A newly created ConPTY cannot use the outer terminal's window IDs or
    // control sockets. Explicit [environment] entries are applied afterwards.
    for ([_][]const u8{
        "WT_SESSION",             "WT_PROFILE_ID",                     "TERM_PROGRAM",            "TERM_PROGRAM_VERSION",
        "TERMINAL_NAME",          "TERMINAL_VERSION_STRING",           "TERMINAL_VERSION_TRIPLE", "XTERM_SHELL",
        "XTERM_VERSION",          "XTERM_LOCALE",                      "MLTERM",                  "ZUTTY_VERSION",
        "GHOSTTY_BIN_DIR",        "GHOSTTY_SHELL_INTEGRATION_NO_SUDO", "GHOSTTY_RESOURCES_DIR",   "KITTY_WINDOW_ID",
        "KITTY_PID",              "KITTY_PUBLIC_KEY",                  "KITTY_LISTEN_ON",         "KITTY_INSTALLATION_DIR",
        "CONTOUR_PROFILE",        "WEZTERM_PANE",                      "WEZTERM_EXECUTABLE",      "WEZTERM_CONFIG_FILE",
        "WEZTERM_EXECUTABLE_DIR", "WEZTERM_UNIX_SOCKET",               "WEZTERM_CONFIG_DIR",      "ALACRITTY_LOG",
        "ALACRITTY_WINDOW_ID",    "ALACRITTY_SOCKET",                  "VTE_VERSION",             "GNOME_TERMINAL_SERVICE",
        "GNOME_TERMINAL_SCREEN",
    }) |name| {
        if (vars.array_hash_map.fetchSwapRemove(name)) |entry| {
            vars.allocator.free(entry.key);
            vars.allocator.free(entry.value);
        }
    }
    try vars.put("COLORTERM", "truecolor");
    const dir = if (cwd) |value| value.ptr else std.unicode.utf8ToUtf16LeStringLiteral(".");
    const length = GetFullPathNameW(dir, 0, null, null);
    if (length == 0 or length > 32768) return error.InvalidWorkingDirectory;
    const path = try vars.allocator.alloc(u16, length);
    defer vars.allocator.free(path);
    const n = GetFullPathNameW(dir, length, path.ptr, null);
    if (n == 0 or n >= path.len) return error.InvalidWorkingDirectory;
    const pwd = try std.unicode.wtf16LeToWtf8Alloc(vars.allocator, path[0..n]);
    defer vars.allocator.free(pwd);
    try vars.put("PWD", pwd);
}

const ChildKind = union(enum) { terminal: ?[:0]const u16, redirected };

pub const ChildEnvironment = struct {
    base: ?*const Environment.Map = null,
    overrides: ?Environment.Map = null,
};

fn childEnvironment(a: std.mem.Allocator, env: ChildEnvironment, kind: ChildKind) !?Environment.WindowsBlock {
    if (kind == .redirected and env.base == null and env.overrides == null) return null;
    const inherited = Environment{ .block = .global };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var vars = if (env.base) |base| try base.clone(arena.allocator()) else try inherited.createMap(arena.allocator());
    if (kind == .terminal) try terminalDefaults(&vars, kind.terminal);
    if (env.overrides) |extra| try vars.putAll(&extra);
    vars.array_hash_map.sort(Order{ .keys = vars.keys() });
    return try vars.createWindowsBlock(a, .{});
}

extern "kernel32" fn AcquireSRWLockExclusive(*win.SRWLOCK) void;
extern "kernel32" fn ReleaseSRWLockExclusive(*win.SRWLOCK) void;

// Only the writer writes to the pipe. The UI and VT callbacks enqueue whole
// messages, so neither holds the runtime or terminal lock during WriteFile.
pub const InputWriter = struct {
    const limit = 16 * 1024 * 1024;
    const a = std.heap.page_allocator;
    pipe: H,
    wake: H,
    thread: std.Thread = undefined,
    lock: win.SRWLOCK = .{},
    pending: std.ArrayList(u8) = .empty,
    outstanding: usize = 0,
    stopped: bool = false,
    finishing: bool = false,
    diagnostics: bool,
    diagnostic_bytes: std.atomic.Value(usize) = .init(0),

    pub fn start(pipe: H) !*InputWriter {
        return startWriter(pipe, false);
    }

    fn startWriter(pipe: H, diagnostics: bool) !*InputWriter {
        const self = try a.create(InputWriter);
        errdefer a.destroy(self);
        self.* = .{ .pipe = pipe, .diagnostics = diagnostics, .wake = CreateEventW(null, 0, 0, null) orelse return error.PipeFailed };
        errdefer _ = CloseHandle(self.wake);
        self.thread = try std.Thread.spawn(.{}, pump, .{self});
        return self;
    }

    pub fn startDiagnostics(pipe: H) !*InputWriter {
        return startWriter(pipe, true);
    }

    pub fn enqueue(self: *InputWriter, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        if (self.stopped or self.finishing) return error.WriteFailed;
        const capacity: usize = if (self.diagnostics) 256 * 1024 else limit;
        if (bytes.len > capacity - self.outstanding) return error.InputQueueFull;
        const empty = self.pending.items.len == 0;
        try self.pending.appendSlice(a, bytes);
        if (empty and SetEvent(self.wake) == 0) {
            self.pending.clearRetainingCapacity();
            return error.WriteFailed;
        }
        self.outstanding += bytes.len;
    }

    fn stop(self: *InputWriter) void {
        AcquireSRWLockExclusive(&self.lock);
        self.stopped = true;
        ReleaseSRWLockExclusive(&self.lock);
    }

    fn pump(self: *InputWriter) void {
        var batch: std.ArrayList(u8) = .empty;
        defer batch.deinit(a);
        defer self.stop();
        while (WaitForSingleObject(self.wake, 0xffffffff) == 0) {
            AcquireSRWLockExclusive(&self.lock);
            const stopped = self.stopped or (self.finishing and self.pending.items.len == 0);
            if (!stopped) std.mem.swap(std.ArrayList(u8), &batch, &self.pending);
            ReleaseSRWLockExclusive(&self.lock);
            if (stopped) return;
            if (!self.diagnostics) {
                Session.writeAll(self.pipe, batch.items) catch return;
            } else {
                // A single large synchronous write can remain pending while
                // the reader consumes several pipe buffers. Report progress
                // only after bytes have actually reached the pipe.
                var remaining = batch.items;
                while (remaining.len != 0) {
                    const n = @min(4096, remaining.len);
                    Session.writeAll(self.pipe, remaining[0..n]) catch return;
                    _ = self.diagnostic_bytes.fetchAdd(n, .monotonic);
                    remaining = remaining[n..];
                }
            }
            AcquireSRWLockExclusive(&self.lock);
            self.outstanding -= batch.items.len;
            const finished = self.finishing and self.outstanding == 0;
            ReleaseSRWLockExclusive(&self.lock);
            if (finished) return;
            if (batch.capacity > 65536) batch.clearAndFree(a) else batch.clearRetainingCapacity();
        }
    }

    pub fn finishDiagnostics(self: *InputWriter) void {
        AcquireSRWLockExclusive(&self.lock);
        self.finishing = true;
        ReleaseSRWLockExclusive(&self.lock);
        _ = SetEvent(self.wake);
        // Keep the stalled-reader deadline, but let a draining reader
        // finish. Bound shutdown even when progress is extremely slow.
        var sent = self.diagnostic_bytes.load(.monotonic);
        for (0..8) |_| {
            if (WaitForSingleObject(self.thread.getHandle(), 250) != 258) break;
            const current = self.diagnostic_bytes.load(.monotonic);
            if (current == sent) break;
            sent = current;
        }
        self.destroy();
    }

    pub fn drained(self: *InputWriter) !bool {
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        if (self.stopped and self.outstanding != 0) return error.WriteFailed;
        return self.outstanding == 0;
    }

    pub fn destroy(self: *InputWriter) void {
        self.stop();
        _ = SetEvent(self.wake);
        // Cancellation can race the start of a synchronous write.
        while (WaitForSingleObject(self.thread.getHandle(), 10) == 258)
            _ = CancelSynchronousIo(self.thread.getHandle());
        self.thread.join();
        self.pending.deinit(a);
        _ = CloseHandle(self.wake);
        a.destroy(self);
    }
};

extern "kernel32" fn SearchPathW(?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, u32, [*]u16, ?*[*]u16) u32;

// Windows normally derives the image path from argv[0]. Resolve the original
// executable separately so the login prefix is visible only to the child.
fn loginCommand(a: std.mem.Allocator, command: []const u8) !struct { image: [:0]u16, command: []u8 } {
    const trimmed = std.mem.trimStart(u8, command, " \t");
    if (trimmed.len == 0) return error.InvalidCommand;
    const quoted = trimmed[0] == '"';
    const start: usize = @intFromBool(quoted);
    const end = if (quoted)
        (std.mem.indexOfScalarPos(u8, trimmed, 1, '"') orelse return error.InvalidCommand)
    else
        std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
    if (end <= start or (quoted and end + 1 < trimmed.len and trimmed[end + 1] != ' ' and trimmed[end + 1] != '\t')) return error.InvalidCommand;
    const name = try std.unicode.wtf8ToWtf16LeAllocZ(a, trimmed[start..end]);
    defer a.free(name);
    const ext = std.unicode.utf8ToUtf16LeStringLiteral(".exe");
    const path = try a.alloc(u16, 32768);
    defer a.free(path);
    const size = SearchPathW(null, name.ptr, ext, @intCast(path.len), path.ptr, null);
    if (size == 0 or size >= path.len) return error.SpawnFailed;
    const image = try a.allocSentinel(u16, size, 0);
    @memcpy(image, path[0..size]);
    errdefer a.free(image);
    const line = try std.mem.concat(a, u8, &.{ trimmed[0..start], "-", trimmed[start..] });
    return .{ .image = image, .command = line };
}

test "login command resolves the image before prefixing only argv zero" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "cmd", "\"cmd.exe\"" }) |name| {
        const command = try std.mem.concat(a, u8, &.{ name, " /c \"echo 中文\"" });
        defer a.free(command);
        const shell = try loginCommand(a, command);
        defer a.free(shell.image);
        defer a.free(shell.command);
        try std.testing.expectEqualStrings(if (name[0] == '"') "\"-cmd.exe\" /c \"echo 中文\"" else "-cmd /c \"echo 中文\"", shell.command);
        try std.testing.expect(std.mem.endsWith(u16, shell.image, std.unicode.utf8ToUtf16LeStringLiteral("cmd.exe")));
    }
    for ([_][]const u8{ " ", "\"\"", "\"cmd", "\"cmd\"suffix" }) |bad| try std.testing.expectError(error.InvalidCommand, loginCommand(a, bad));
    try std.testing.expectError(error.SpawnFailed, loginCommand(a, "termole-missing-23934.exe"));
}

pub const Session = struct {
    pub const Owners = struct {
        caller: ?H = null,
        client: ?H = null,

        pub fn check(self: Owners) !void {
            for ([_]?H{ self.caller, self.client }) |owner| {
                const process = owner orelse continue;
                switch (WaitForSingleObject(process, 0)) {
                    258 => {},
                    0 => return error.CallerExited,
                    else => return error.WaitFailed,
                }
            }
        }
    };

    input: H,
    writer: *InputWriter,
    output: H,
    console: H,
    runtime: pty.Runtime,
    process: H,
    job: H,
    reader: std.Thread,

    // The sink runs on the output thread and must outlive close().
    pub fn start(allocator: std.mem.Allocator, command: []const u8, cols: u16, rows: u16, sink: anytype) !Session {
        return launch(allocator, command, cols, rows, sink, null, null, null);
    }

    pub fn launch(allocator: std.mem.Allocator, command: []const u8, cols: u16, rows: u16, sink: anytype, streams: ?PipeStreams, directory: ?[]const u8, environment: ?Environment.Map) !Session {
        return launchWithLogin(allocator, command, cols, rows, sink, streams, directory, .{ .overrides = environment }, false, .{});
    }

    pub fn launchWithLogin(allocator: std.mem.Allocator, command: []const u8, cols: u16, rows: u16, sink: anytype, streams: ?PipeStreams, directory: ?[]const u8, environment: ChildEnvironment, login: bool, owners: Owners) !Session {
        const size = try geometry(cols, rows);
        if (command.len == 0 or std.mem.indexOfScalar(u8, command, 0) != null) return error.InvalidCommand;
        const shell = if (login and streams == null) try loginCommand(allocator, command) else null;
        defer if (shell) |s| {
            allocator.free(s.image);
            allocator.free(s.command);
        };
        const line = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, if (shell) |s| s.command else command);
        defer allocator.free(line);
        if (line.len >= 32767) return error.InvalidCommand;
        const cwd = if (directory) |path| try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) else null;
        defer if (cwd) |path| allocator.free(path);

        var input: H = undefined;
        var child_in: H = undefined;
        if (CreatePipe(&child_in, &input, null, 0) == 0) return error.PipeFailed;
        defer _ = CloseHandle(child_in);
        errdefer _ = CloseHandle(input);
        var output: H = undefined;
        var child_out: H = undefined;
        // Leave room for a second ConPTY write while the reader parses
        // the previous batch. ReadFile still returns on the first bytes.
        if (CreatePipe(&output, &child_out, null, 64 * 1024) == 0) return error.PipeFailed;
        errdefer _ = CloseHandle(output);
        // On launch failure close the console and the local write end before
        // joining the reader. Its ReadFile must see EOF while output is valid.
        var reader: ?std.Thread = null;
        errdefer if (reader) |thread| thread.join();
        defer _ = CloseHandle(child_out);

        var console: H = undefined;
        const runtime = pty.Runtime.init();
        errdefer runtime.deinit();
        if (runtime.create(size, child_in, child_out, 0, &console) < 0) return error.ConsoleFailed;
        errdefer runtime.close(console);
        var bytes: usize = 0;
        var job = CreateJobObjectW(null, null) orelse return error.JobCreationFailed;
        errdefer _ = CloseHandle(job);
        if (SetInformationJobObject(job, 9, &.{}, @sizeOf(JobLimits)) == 0) return error.JobLimitsFailed;
        const attribute_count: u32 = if (streams != null) 3 else 2;
        var handles: [3]H = undefined;
        var count: usize = 0;
        defer for (handles[0..count]) |handle| {
            _ = CloseHandle(handle);
        };
        _ = InitializeProcThreadAttributeList(null, attribute_count, 0, &bytes);
        if (bytes == 0) return error.AttributesFailed;
        const buffer = try allocator.alignedAlloc(u8, .@"8", bytes);
        defer allocator.free(buffer);
        const attrs: H = @ptrCast(buffer.ptr);
        if (InitializeProcThreadAttributeList(attrs, attribute_count, 0, &bytes) == 0) return error.AttributesFailed;
        defer DeleteProcThreadAttributeList(attrs);
        // Assign during process creation so no descendant can race assignment.
        const job_list = 0x0002000d;
        if (UpdateProcThreadAttribute(attrs, 0, job_list, @ptrCast(&job), @sizeOf(H), null, null) == 0)
            return error.AttributesFailed;
        const pseudo_console_attribute = 0x00020016;
        if (UpdateProcThreadAttribute(attrs, 0, pseudo_console_attribute, console, @sizeOf(H), null, null) == 0)
            return error.AttributesFailed;
        var startup = Startup{ .info = std.mem.zeroes(win.STARTUPINFOW), .attributes = attrs };
        startup.info.cb = @sizeOf(Startup);
        // Let ConPTY supply console handles even when the host has redirected stdio.
        startup.info.dwFlags = 0x100; // STARTF_USESTDHANDLES
        const invalid: H = @ptrFromInt(std.math.maxInt(usize));
        startup.info.hStdInput = invalid;
        startup.info.hStdOutput = invalid;
        startup.info.hStdError = invalid;
        if (streams) |io| {
            const current = GetCurrentProcess();
            for ([_]?H{ io.stdin, io.stdout, io.stderr }) |maybe_handle| {
                const handle = maybe_handle orelse break;
                if (handle == invalid or DuplicateHandle(current, handle, current, &handles[count], 0, 1, 2) == 0)
                    return error.InvalidStream;
                count += 1;
            }
            // Only this session's duplicates may cross the process boundary.
            const handle_list = 0x00020002;
            if (UpdateProcThreadAttribute(attrs, 0, handle_list, @ptrCast(&handles), count * @sizeOf(H), null, null) == 0)
                return error.AttributesFailed;
            startup.info.hStdInput = handles[0];
            startup.info.hStdOutput = handles[1];
            startup.info.hStdError = if (count == 3) handles[2] else null;
        }
        var pi: win.PROCESS.INFORMATION = undefined;
        const extended_startup = 0x00080000;
        const block = try childEnvironment(allocator, environment, .{ .terminal = cwd });
        defer if (block) |b| b.deinit(allocator);
        const guarded = owners.caller != null or owners.client != null;
        const suspended: u32 = if (guarded) 0x00000004 else 0;
        // No child entry point can run if either I/O thread fails to start.
        const writer = try InputWriter.start(input);
        errdefer writer.destroy();
        reader = try std.Thread.spawn(.{}, drain, .{ output, sink });
        if (CreateProcessW(if (shell) |s| s.image.ptr else null, line.ptr, null, null, @intFromBool(streams != null), extended_startup | unicode_environment | suspended, if (block) |b| @ptrCast(b.slice.ptr) else null, if (cwd) |path| path.ptr else null, &startup, &pi) == 0)
            return error.SpawnFailed;
        defer _ = CloseHandle(pi.hThread);
        errdefer _ = CloseHandle(pi.hProcess);
        // An owner can exit during ConPTY setup. On failure the kill-on-close
        // job disposes of the suspended child without running its entry point.
        if (guarded) {
            try owners.check();
            if (ResumeThread(pi.hThread) == 0xffffffff) return error.ResumeFailed;
        }
        return .{ .input = input, .writer = writer, .output = output, .console = console, .runtime = runtime, .process = pi.hProcess, .job = job, .reader = reader.? };
    }

    fn drain(output: H, sink: anytype) void {
        var buf: [32 * 1024]u8 = undefined;
        while (true) {
            var count: u32 = 0;
            if (ReadFile(output, &buf, buf.len, &count, null) == 0) {
                const code = GetLastError();
                if (code != 109) sink.failed(code);
                return;
            }
            if (count != 0) sink.write(buf[0..count]);
        }
    }

    pub fn send(self: *const Session, data: []const u8) !void {
        return self.writer.enqueue(data);
    }

    fn writeAll(handle: H, data: []const u8) !void {
        var remaining = data;
        while (remaining.len != 0) {
            var n: u32 = 0;
            if (WriteFile(handle, remaining.ptr, @intCast(@min(remaining.len, 65536)), &n, null) == 0 or n == 0)
                return error.WriteFailed;
            remaining = remaining[n..];
        }
    }

    pub fn resize(self: *const Session, cols: u16, rows: u16) !void {
        if (self.runtime.resize(self.console, try geometry(cols, rows)) < 0) return error.ResizeFailed;
    }

    pub fn wait(self: *const Session, timeout_ms: u32) !u32 {
        switch (WaitForSingleObject(self.process, timeout_ms)) {
            0 => {},
            258 => return error.Timeout,
            else => return error.WaitFailed,
        }
        var code: u32 = undefined;
        if (GetExitCodeProcess(self.process, &code) == 0) return error.WaitFailed;
        return code;
    }

    // The owner keeps the caller handle alive until this wait returns.
    pub fn waitWithCaller(self: *const Session, caller: H, timeout_ms: u32) !u32 {
        const handles = [_]H{ self.process, caller };
        return switch (WaitForMultipleObjects(handles.len, &handles, 0, timeout_ms)) {
            0 => self.wait(0),
            1 => error.CallerExited,
            258 => error.Timeout,
            else => error.WaitFailed,
        };
    }

    // Consumes the session on either exit, including a failed wait.
    pub fn finishWithCaller(self: *Session, caller: H) !u32 {
        defer self.close();
        return self.waitWithCaller(caller, 0xffffffff);
    }

    pub fn close(self: *Session) void {
        _ = CloseHandle(self.job);
        _ = WaitForSingleObject(self.process, 5000);
        self.writer.destroy();
        _ = CloseHandle(self.input);
        self.runtime.close(self.console);
        self.runtime.deinit();
        self.reader.join();
        _ = CloseHandle(self.output);
        _ = CloseHandle(self.process);
        self.* = undefined;
    }
};

test "a broken input pipe rejects further sends and still joins" {
    var read: H = undefined;
    var write: H = undefined;
    if (CreatePipe(&read, &write, null, 4096) == 0) return error.PipeFailed;
    _ = CloseHandle(read);
    defer _ = CloseHandle(write);
    const writer = try InputWriter.start(write);
    defer writer.destroy();
    try writer.enqueue("first");
    try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(writer.thread.getHandle(), 5000));
    try std.testing.expectError(error.WriteFailed, writer.enqueue("second"));
}

test "diagnostic shutdown preserves a stream while its reader keeps making progress" {
    var read: H = undefined;
    var write: H = undefined;
    if (CreatePipe(&read, &write, null, 4096) == 0) return error.PipeFailed;
    defer _ = CloseHandle(read);
    const closer = struct {
        fn finish(writer: *InputWriter, pipe: H) void {
            writer.finishDiagnostics();
            _ = CloseHandle(pipe);
        }
    };
    const expected = try std.testing.allocator.alloc(u8, 4096 * 12);
    defer std.testing.allocator.free(expected);
    for (expected, 0..) |*byte, i| byte.* = @truncate(i / 4096);
    const thread = blk: {
        errdefer _ = CloseHandle(write);
        const writer = try InputWriter.startDiagnostics(write);
        errdefer writer.finishDiagnostics();
        try writer.enqueue(expected);
        break :blk try std.Thread.spawn(.{}, closer.finish, .{ writer, write });
    };
    defer thread.join();
    var buf: [4096]u8 = undefined;
    var offset: usize = 0;
    while (offset < expected.len) {
        Sleep(40);
        var n: u32 = 0;
        if (ReadFile(read, &buf, buf.len, &n, null) == 0 or n == 0) break;
        try std.testing.expectEqualSlices(u8, expected[offset..][0..n], buf[0..n]);
        offset += n;
    }
    try std.testing.expectEqual(expected.len, offset);
}

test "diagnostic writer drains complete records in order and bounds a stalled pipe" {
    var read: H = undefined;
    var write: H = undefined;
    if (CreatePipe(&read, &write, null, 4096) == 0) return error.PipeFailed;
    defer _ = CloseHandle(read);
    defer _ = CloseHandle(write);
    {
        const writer = try InputWriter.startDiagnostics(write);
        defer writer.finishDiagnostics();
        try writer.enqueue("first\n");
        try writer.enqueue("second\n");
    }
    const expected = "first\nsecond\n";
    var bytes: [expected.len]u8 = undefined;
    var n: u32 = 0;
    if (ReadFile(read, &bytes, bytes.len, &n, null) == 0) return error.ReadFailed;
    try std.testing.expectEqualStrings(expected, bytes[0..n]);
    const writer = try InputWriter.startDiagnostics(write);
    defer writer.finishDiagnostics();
    const full = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(full);
    @memset(full, 'a');
    try writer.enqueue(full);
    try std.testing.expectError(error.InputQueueFull, writer.enqueue("extra\n"));
}

test "input writer owns bytes, preserves order and cancels a stalled pipe" {
    var read: H = undefined;
    var write: H = undefined;
    if (CreatePipe(&read, &write, null, 4096) == 0) return error.PipeFailed;
    defer _ = CloseHandle(read);
    defer _ = CloseHandle(write);
    const writer = try InputWriter.start(write);
    defer writer.destroy();
    var first = [_]u8{ 0, 255, 128 };
    try writer.enqueue(&first);
    @memset(&first, 0);
    try writer.enqueue("");
    try writer.enqueue("abc");
    var received: [6]u8 = undefined;
    var offset: usize = 0;
    while (offset < received.len) {
        var n: u32 = 0;
        if (ReadFile(read, received[offset..].ptr, @intCast(received.len - offset), &n, null) == 0 or n == 0) return error.ReadFailed;
        offset += n;
    }
    try std.testing.expectEqualStrings("\x00\xff\x80abc", &received);
    const large = try std.testing.allocator.alloc(u8, InputWriter.limit);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    for (0..500) |_| {
        writer.enqueue(large) catch |err| {
            if (err != error.InputQueueFull) return err;
            Sleep(1);
            continue;
        };
        break;
    } else return error.InputTimeout;
    // A byte from the large batch proves the worker entered WriteFile.
    var count: u32 = 0;
    if (ReadFile(read, &received, 1, &count, null) == 0 or count != 1) return error.ReadFailed;
    try std.testing.expectEqual(@as(u8, 'x'), received[0]);
    try std.testing.expectError(error.InputQueueFull, writer.enqueue("overflow"));
    // The read handle stays open through destroy(), with no further reads.
}

const Capture = struct {
    ready: std.atomic.Value(bool) = .init(false),
    terminal: @import("vt").Terminal,
    failure: ?u32 = null,

    fn write(self: *Capture, data: []const u8) void {
        self.terminal.write(data);
        if (!self.ready.load(.monotonic)) {
            const text = self.terminal.text(std.heap.page_allocator, .visible) catch return;
            defer std.heap.page_allocator.free(text);
            if (std.mem.indexOf(u8, text, "number:") != null) self.ready.store(true, .release);
        }
    }
    fn failed(self: *Capture, code: u32) void {
        self.failure = code;
    }
};

extern "kernel32" fn Sleep(u32) void;

test "ConPTY passes OSC 52 primary selection data to the VT queue" {
    const a = std.testing.allocator;
    var capture = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer capture.terminal.deinit();
    capture.terminal.clipboardPolicy(.@"copy-enabled");
    {
        var session = try Session.launch(a, "cmd.exe /d /q /c echo \x1b]52;p;5Lit5paH\x07", 80, 24, &capture, null, null, Environment.Map.init(a));
        defer session.close();
        _ = try session.wait(5000);
    }
    try std.testing.expect(capture.failure == null);
    var requests = capture.terminal.takeClipboard();
    defer requests.clear();
    try std.testing.expectEqual(1, requests.count);
    try std.testing.expectEqual(@as(u8, 'p'), requests.items[0].target);
    try std.testing.expectEqualStrings("中文", requests.items[0].text.?);
}

test "ConPTY preserves OSC 52 target order and query terminators" {
    const a = std.testing.allocator;
    const stream = "\x1b]52;cp;5Lit5paH\x07\x1b]52;pc;?\x1b\\\x1b]52;sc;?\x07";
    const Wire = struct {
        bytes: [4096]u8 = undefined,
        used: usize = 0,
        failure: bool = false,
        fn write(self: *@This(), data: []const u8) void {
            if (data.len > self.bytes.len - self.used) {
                self.failure = true;
                return;
            }
            @memcpy(self.bytes[self.used..][0..data.len], data);
            self.used += data.len;
        }
        fn failed(self: *@This(), _: u32) void {
            self.failure = true;
        }
    };
    var wire = Wire{};
    {
        var session = try Session.launch(a, "cmd.exe /d /q /c echo " ++ stream, 80, 24, &wire, null, null, Environment.Map.init(a));
        defer session.close();
        _ = try session.wait(5000);
    }
    try std.testing.expect(!wire.failure);
    const bytes = wire.bytes[0..wire.used];
    errdefer std.debug.print("ConPTY bytes: {x}\n", .{bytes});
    var terminal = try @import("vt").Terminal.init(80, 24);
    defer terminal.deinit();
    terminal.clipboardPolicy(.enabled);
    for (bytes) |byte| terminal.write(&.{byte});
    var requests = terminal.takeClipboard();
    defer requests.clear();
    try std.testing.expectEqual(3, requests.count);
    for (requests.items[0..3], "cps", "pcc", [_]bool{ true, false, true }) |r, first, second, bel| {
        try std.testing.expectEqual(first, r.target);
        try std.testing.expectEqual(@as(?u8, second), r.alternate);
        try std.testing.expectEqual(bel, r.bel);
    }
    try std.testing.expectEqualStrings("中文", requests.items[0].text.?);
    try std.testing.expect(requests.items[1].text == null and requests.items[2].text == null);
}

test "ConPTY initial focus report precedes DEC 1042 and BEL in the same session" {
    const a = std.testing.allocator;
    inline for (.{ "h", "l", "l\x1b[?1042s\x1b[?1042h\x1b[?1042r", "h\x1b[?1042s\x1b[?1042l\x1b[?1042r" }, .{ true, false, false, true }) |action, expected| {
        var capture = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
        defer capture.terminal.deinit();
        const focused = action.len == 1;
        capture.terminal.setFocused(focused);
        {
            var session = try Session.launch(a, "cmd.exe /d /q /c echo \x1b[?1042" ++ action ++ "\x1b[?1042$p\x07", 80, 24, &capture, null, null, Environment.Map.init(a));
            defer session.close();
            _ = try session.wait(5000);
        }
        try std.testing.expect(capture.failure == null);
        const alerts = capture.terminal.takeAlerts();
        try std.testing.expectEqual(expected, alerts.ring);
        // Packaged ConPTY probes primary attributes and enables DEC 1004.
        const startup = "\x1b[?62;4;22;28c" ++ (if (focused) "\x1b[I" else "\x1b[O");
        try std.testing.expectEqualStrings(startup ++ (if (expected) "\x1b[?1042;1$y" else "\x1b[?1042;2$y"), alerts.replies());
    }
}

test "terminal identity is isolated from the outer console" {
    const a = std.testing.allocator;
    var vars = Environment.Map.init(a);
    defer vars.deinit();
    for ([_][]const u8{ "wt_session", "TERM_PROGRAM", "Kitty_Window_Id", "WEZTERM_PANE", "COLORTERM", "PWD", "TERM" }) |key|
        try vars.put(key, "outer");
    try terminalDefaults(&vars, null);
    for ([_][]const u8{ "WT_SESSION", "TERM_PROGRAM", "KITTY_WINDOW_ID", "WEZTERM_PANE" }) |key|
        try std.testing.expect(vars.get(key) == null);
    try std.testing.expectEqualStrings("outer", vars.get("TERM").?);
    try std.testing.expectEqualStrings("truecolor", vars.get("colorterm").?);
    const pwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(pwd);
    try std.testing.expectEqualStrings(pwd, vars.get("pwd").?);
    try std.testing.expect(try childEnvironment(a, .{}, .redirected) == null);
}

test "concurrent sessions receive independent inherited Unicode environments" {
    const a = std.testing.allocator;
    var env = Environment.Map.init(a);
    defer env.deinit();
    const key = "TERMOLE_TEST_64C87B";
    try env.put(key, "first中文");
    try env.put("TERMOLE_EMPTY", "");
    const block = (try childEnvironment(a, .{ .overrides = env }, .{ .terminal = null })).?;
    defer block.deinit(a);
    var check = Environment.Map.init(a);
    defer check.deinit();
    try check.putWindowsBlock(block.view());
    try std.testing.expectEqualStrings("", check.get("termole_empty").?);
    try std.testing.expect(check.get("SystemRoot") != null);
    var first = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer first.terminal.deinit();
    var second = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer second.terminal.deinit();
    {
        const command = "cmd.exe /d /q /c \"set /p x=number: & echo %TERMOLE_TEST_64C87B%/%COLORTERM%/%TERM_PROGRAM%\"";
        var one = try Session.launch(a, command, 80, 24, &first, null, null, env);
        defer one.close();
        try env.put("termole_test_64c87b", "second=2");
        try env.put("colorterm", "custom");
        try env.put("term_program", "configured");
        var two = try Session.launch(a, command, 80, 24, &second, null, null, env);
        defer two.close();
        for (0..500) |_| {
            if (first.ready.load(.acquire) and second.ready.load(.acquire)) break;
            Sleep(10);
        } else return error.PromptTimeout;
        try one.send("1\r");
        try two.send("2\r");
        _ = try one.wait(5000);
        _ = try two.wait(5000);
    }
    const left = try first.terminal.text(a, .scrollback);
    defer a.free(left);
    const right = try second.terminal.text(a, .scrollback);
    defer a.free(right);
    try std.testing.expect(std.mem.indexOf(u8, left, "first中文/truecolor/") != null);
    try std.testing.expect(std.mem.indexOf(u8, left, "configured") == null);
    try std.testing.expect(std.mem.indexOf(u8, right, "second=2/custom/configured") != null);
    const inherited = Environment{ .block = .global };
    var current = try inherited.createMap(a);
    defer current.deinit();
    try std.testing.expect(current.get(key) == null);
}

test "interactive ConPTY input, output and process status" {
    const a = std.testing.allocator;
    var capture = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer capture.terminal.deinit();
    {
        var session = try Session.start(a, "cmd.exe /d /q /v:on /c \"set /p n=number: & set /a result=n*456 >nul & echo !result! & echo diagnostic 1>&2 & exit 37\"", 80, 24, &capture);
        defer session.close();
        try std.testing.expectError(error.Timeout, session.wait(0));
        try std.testing.expectError(error.InvalidGeometry, session.resize(0, 10));
        for (0..500) |_| {
            if (capture.ready.load(.acquire)) break;
            Sleep(10);
        } else return error.PromptTimeout;
        try session.resize(81, 24);
        try session.send("123\r");
        try std.testing.expectEqual(@as(u32, 37), try session.wait(5000));
    }
    try std.testing.expect(capture.failure == null);
    const snapshot = try capture.terminal.text(a, .scrollback);
    defer a.free(snapshot);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "56088") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "diagnostic") != null);
}

test "invalid and missing commands" {
    const a = std.testing.allocator;
    var capture = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer capture.terminal.deinit();
    try std.testing.expectError(error.InvalidCommand, Session.start(a, "bad\x00name", 80, 24, &capture));
    try std.testing.expectError(error.SpawnFailed, Session.start(a, "termole-missing-23934.exe", 80, 24, &capture));
}

extern "kernel32" fn PeekNamedPipe(H, ?H, u32, ?*u32, *u32, ?*u32) i32;

fn expectBytes(pipe: H, expected: []const u8) !void {
    var buf: [64]u8 = undefined;
    for (0..500) |_| {
        var available: u32 = 0;
        if (PeekNamedPipe(pipe, null, 0, null, &available, null) == 0) return error.ReadFailed;
        if (available >= expected.len) {
            var n: u32 = 0;
            if (ReadFile(pipe, &buf, @intCast(expected.len), &n, null) == 0) return error.ReadFailed;
            return std.testing.expectEqualSlices(u8, expected, buf[0..n]);
        }
        Sleep(10);
    }
    return error.Timeout;
}

test "pipe streams preserve binary output before EOF and separate diagnostics" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |redirect| {
        var capture = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
        defer capture.terminal.deinit();
        var input: H = undefined;
        var writer: H = undefined;
        if (CreatePipe(&input, &writer, null, 0) == 0) return error.PipeFailed;
        defer _ = CloseHandle(input);
        var open = true;
        defer if (open) {
            _ = CloseHandle(writer);
        };
        var output: H = undefined;
        var reader: H = undefined;
        if (CreatePipe(&reader, &output, null, 0) == 0) return error.PipeFailed;
        defer _ = CloseHandle(output);
        defer _ = CloseHandle(reader);
        var diag: H = undefined;
        var errors: H = undefined;
        if (CreatePipe(&errors, &diag, null, 0) == 0) return error.PipeFailed;
        defer _ = CloseHandle(diag);
        defer _ = CloseHandle(errors);
        const command = "powershell.exe -NoLogo -NoProfile -NonInteractive -Command \"" ++
            "$i=[Console]::OpenStandardInput();$o=[Console]::OpenStandardOutput();" ++
            "[Console]::Error.Write('diagnostic');while(($b=$i.ReadByte()) -ge 0){$o.WriteByte($b);$o.Flush()};" ++
            "$o.WriteByte(42);exit 23\"";
        {
            var session = try Session.launch(a, command, 80, 24, &capture, .{
                .stdin = input,
                .stdout = output,
                .stderr = if (redirect) diag else null,
            }, null, null);
            defer session.close();
            const payload = "\x00\xff\x80\r\n\x1b";
            var written: u32 = 0;
            if (WriteFile(writer, payload, payload.len, &written, null) == 0 or written != payload.len)
                return error.WriteFailed;
            try expectBytes(reader, payload);
            try std.testing.expectError(error.Timeout, session.wait(0));
            if (redirect) try expectBytes(errors, "diagnostic");
            _ = CloseHandle(writer);
            open = false;
            try expectBytes(reader, "*");
            try std.testing.expectEqual(@as(u32, 23), try session.wait(5000));
        }
        const snapshot = try capture.terminal.text(a, .scrollback);
        defer a.free(snapshot);
        try std.testing.expectEqual(!redirect, std.mem.indexOf(u8, snapshot, "diagnostic") != null);
        try std.testing.expect(capture.failure == null);
    }
}

const JobProcesses = extern struct {
    assigned: u32,
    listed: u32,
    ids: [8]usize,
};
extern "kernel32" fn QueryInformationJobObject(H, u32, *JobProcesses, u32, ?*u32) i32;
extern "kernel32" fn OpenProcess(u32, i32, u32) ?H;
extern "kernel32" fn GetProcessId(H) u32;

fn waitForDescendant(job: H, process: H) !H {
    const root = GetProcessId(process);
    for (0..500) |_| {
        var processes: JobProcesses = undefined;
        if (QueryInformationJobObject(job, 3, &processes, @sizeOf(JobProcesses), null) == 0)
            return error.ProcessQueryFailed;
        for (processes.ids[0..processes.listed]) |pid| {
            if (pid != root) return OpenProcess(0x100000, 0, @intCast(pid)) orelse error.OpenFailed;
        }
        Sleep(10);
    }
    return error.Timeout;
}

test "failed Terminal and Pipe launches release readers and preserve caller streams" {
    const a = std.testing.allocator;
    var sink = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer sink.terminal.deinit();
    var reader: H = undefined;
    var writer: H = undefined;
    if (CreatePipe(&reader, &writer, null, 0) == 0) return error.PipeFailed;
    defer _ = CloseHandle(reader);
    defer _ = CloseHandle(writer);
    var input: H = undefined;
    var sender: H = undefined;
    if (CreatePipe(&input, &sender, null, 0) == 0) return error.PipeFailed;
    defer _ = CloseHandle(input);
    defer _ = CloseHandle(sender);
    const streams = PipeStreams{ .stdin = input, .stdout = writer, .stderr = writer };
    for ([_]?PipeStreams{ null, streams }) |io| {
        try std.testing.expectError(error.SpawnFailed, Session.launch(a, "termole-missing-session-23934.exe", 80, 24, &sink, io, null, null));
        try std.testing.expectEqual(null, sink.failure);
    }
    try Session.writeAll(sender, "42\r\n");
    var retry = try Session.launch(a, "cmd.exe /d /q /v:on /c \"set /p n= & echo !n!& exit !n!\"", 80, 24, &sink, streams, null, null);
    defer retry.close();
    try std.testing.expectEqual(42, try retry.wait(5000));
    try expectBytes(reader, "42\r\n");
}

test "startup rejects either exited owner before resuming the command" {
    const a = std.testing.allocator;
    var sink = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer sink.terminal.deinit();
    // Waiting on the process does not join its ConPTY reader.
    var owner_sink = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer owner_sink.terminal.deinit();
    var exited = try Session.start(a, "cmd.exe /d /q /c exit 42", 80, 24, &owner_sink);
    defer exited.close();
    try std.testing.expectEqual(42, try exited.wait(5000));
    const live = GetCurrentProcess();
    const owners = [_]Session.Owners{
        .{ .caller = exited.process },
        .{ .client = exited.process },
        .{ .caller = live, .client = exited.process },
        .{ .caller = exited.process, .client = live },
    };
    for (owners) |pair| {
        try std.testing.expectError(error.CallerExited, Session.launchWithLogin(a, "cmd.exe /d /q /c exit 3", 80, 24, &sink, null, null, .{}, false, pair));
    }
    var next = try Session.launchWithLogin(a, "cmd.exe /d /q /c exit 7", 80, 24, &sink, null, null, .{}, false, .{ .client = live });
    defer next.close();
    try std.testing.expectEqual(7, try next.wait(5000));
}

test "caller exit wakes owner and closing the task kills only its process tree" {
    const a = std.testing.allocator;
    var caller_sink = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer caller_sink.terminal.deinit();
    var caller = try Session.start(a, "cmd.exe /d /q", 80, 24, &caller_sink);
    defer caller.close();
    var task_sink = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer task_sink.terminal.deinit();
    var other_sink = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer other_sink.terminal.deinit();
    var other = try Session.start(a, "cmd.exe /d /q", 80, 24, &other_sink);
    defer other.close();
    var descendant: H = undefined;
    {
        var task = try Session.start(a, "cmd.exe /d /q /c cmd.exe /d /q", 80, 24, &task_sink);
        var owned = true;
        defer if (owned) task.close();
        descendant = try waitForDescendant(task.job, task.process);
        errdefer _ = CloseHandle(descendant);
        try std.testing.expectError(error.Timeout, task.waitWithCaller(caller.process, 0));
        try caller.send("exit 12\r");
        try std.testing.expectError(error.CallerExited, task.waitWithCaller(caller.process, 5000));
        try std.testing.expectEqual(@as(u32, 12), try caller.wait(0));
        try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(descendant, 0));
        owned = false;
        try std.testing.expectError(error.CallerExited, task.finishWithCaller(caller.process));
    }
    defer _ = CloseHandle(descendant);
    try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(descendant, 5000));
    try std.testing.expectError(error.Timeout, other.wait(0));
    try other.send("exit 42\r");
    try std.testing.expectEqual(@as(u32, 42), try other.wait(5000));
}

test "a completed root preserves its status and leaves no detached child" {
    const a = std.testing.allocator;
    var sink = Capture{ .terminal = try @import("vt").Terminal.init(80, 24) };
    defer sink.terminal.deinit();
    var session = try Session.start(a, "cmd.exe /d /q /c \"start /b powershell.exe -NoProfile -NonInteractive -Command Start-Sleep 30 & exit 19\"", 80, 24, &sink);
    var owned = true;
    defer if (owned) session.close();
    const descendant = try waitForDescendant(session.job, session.process);
    defer _ = CloseHandle(descendant);
    try std.testing.expectEqual(@as(u32, 19), try session.wait(5000));
    try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(descendant, 0));
    const caller = OpenProcess(0x100000, 0, GetProcessId(GetCurrentProcess())) orelse return error.OpenFailed;
    defer _ = CloseHandle(caller);
    owned = false;
    try std.testing.expectEqual(@as(u32, 19), try session.finishWithCaller(caller));
    try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(descendant, 5000));
}

extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?H, u32, u32, ?H) H;
pub const External = struct {
    const a = std.heap.page_allocator;
    const sdk = @import("sdk");

    // External moves between owners during reload. Only borrow stable worker
    // pointers, and join the callback before freeing any of their handles.
    const ExitWork = struct {
        work: sdk.PTP_WORK,
        wake: H,
        stdout: *Reader = undefined,
        stderr: *Reader = undefined,
        input: ?*Input = null,
        done: std.atomic.Value(bool) = .init(false),

        fn create(wake: H) !*ExitWork {
            const self = try a.create(ExitWork);
            errdefer a.destroy(self);
            self.* = .{
                .wake = wake,
                .work = sdk.CreateThreadpoolWork(run, self, null) orelse return error.OutOfMemory,
            };
            return self;
        }

        fn run(_: sdk.PTP_CALLBACK_INSTANCE, data: sdk.PVOID, _: sdk.PTP_WORK) callconv(.c) void {
            const self: *ExitWork = @ptrCast(@alignCast(data.?));
            self.stdout.interruptRead();
            self.stderr.interruptRead();
            if (self.input) |input| input.cancel();
            self.done.store(true, .release);
            _ = SetEvent(self.wake);
        }

        fn destroy(self: *ExitWork) void {
            sdk.WaitForThreadpoolWorkCallbacks(self.work, 1);
            sdk.CloseThreadpoolWork(self.work);
            a.destroy(self);
        }
    };

    const Input = struct {
        writer: H,
        snapshot: []u8,
        thread: std.Thread = undefined,
        failed: bool = false,
        wake: ?H,
        complete: std.atomic.Value(bool) = .init(false),

        fn start(writer: H, data: []const u8, wake: ?H) !*Input {
            const input = try a.create(Input);
            errdefer a.destroy(input);
            input.* = .{ .writer = writer, .snapshot = try a.dupe(u8, data), .wake = wake };
            errdefer a.free(input.snapshot);
            input.thread = try std.Thread.spawn(.{}, feed, .{input});
            return input;
        }

        fn cancel(self: *Input) void {
            // Cancellation may race the next WriteFile.
            while (WaitForSingleObject(self.thread.getHandle(), 10) == 258)
                _ = CancelSynchronousIo(self.thread.getHandle());
        }

        fn feed(self: *Input) void {
            defer if (self.wake) |wake| {
                self.complete.store(true, .release);
                _ = SetEvent(wake);
            };
            defer _ = CloseHandle(self.writer);
            defer a.free(self.snapshot);
            Session.writeAll(self.writer, self.snapshot) catch {
                self.failed = true;
            };
        }
    };
    // Each reader owns one bounded block. It cannot overwrite the block until
    // the window has copied it, including across Pipe script replacement.
    const Reader = struct {
        pipe: H,
        wake: H,
        consumed: H,
        thread: std.Thread = undefined,
        stopping: std.atomic.Value(bool) = .init(false),
        finishing: std.atomic.Value(bool) = .init(false),
        draining: std.atomic.Value(bool) = .init(false),
        ready: std.atomic.Value(bool) = .init(false),
        data: [65536]u8 = undefined,
        size: u32 = 0,
        failed: bool = false,

        fn start(pipe: H, wake: H) !*Reader {
            const r = try a.create(Reader);
            errdefer a.destroy(r);
            r.* = .{ .pipe = pipe, .wake = wake, .consumed = CreateEventW(null, 0, 0, null) orelse return error.PipeFailed };
            errdefer _ = CloseHandle(r.consumed);
            r.thread = try std.Thread.spawn(.{}, read, .{r});
            return r;
        }

        fn read(r: *Reader) void {
            var remaining: ?u32 = null;
            while (!r.stopping.load(.acquire)) {
                // Snapshot the queued tail once. A handle retained by the host
                // must neither delay EOF nor extend the result indefinitely.
                if (remaining == null and r.finishing.load(.acquire)) {
                    r.draining.store(true, .release);
                    var available: u32 = 0;
                    if (PeekNamedPipe(r.pipe, null, 0, null, &available, null) == 0) {
                        const err = GetLastError();
                        if (err == 995) continue;
                        r.failed = err != 109;
                        available = 0;
                    }
                    remaining = available;
                }
                var n: u32 = 0;
                const limit = @min(remaining orelse r.data.len, r.data.len);
                if (limit != 0) {
                    if (ReadFile(r.pipe, &r.data, limit, &n, null) == 0) {
                        const err = GetLastError();
                        if (err == 995 and r.finishing.load(.acquire)) continue;
                        r.failed = err != 109;
                        n = 0;
                    } else if (n == 0) continue;
                    if (remaining) |*left| left.* -= n;
                }
                r.size = n;
                r.ready.store(true, .release);
                _ = SetEvent(r.wake);
                if (n == 0 or WaitForSingleObject(r.consumed, 0xffffffff) != 0) return;
                if (r.ready.load(.acquire)) return; // Shutdown without consuming the pending block.
            }
        }

        fn interruptRead(r: *Reader) void {
            // The reader may be between checking finishing and entering
            // ReadFile. Only interrupt the initial unbounded read.
            while (!r.ready.load(.acquire) and !r.draining.load(.acquire)) {
                if (CancelSynchronousIo(r.thread.getHandle()) != 0) break;
                if (WaitForSingleObject(r.thread.getHandle(), 1) != 258) break;
            }
        }

        fn stop(r: *Reader) void {
            r.stopping.store(true, .release);
            _ = SetEvent(r.consumed);
            while (WaitForSingleObject(r.thread.getHandle(), 10) == 258) _ = CancelSynchronousIo(r.thread.getHandle());
            r.thread.join();
            _ = CloseHandle(r.consumed);
            a.destroy(r);
        }
    };

    const Stream = struct {
        reader: H,
        worker: *Reader,
        eof: bool = false,
        bytes: std.ArrayList(u8) = .empty,

        // A single reader owns this pipe. Never wait for output on the UI thread.
        fn drain(self: *Stream) !bool {
            if (self.eof) return true;
            const r = self.worker;
            if (!r.ready.load(.acquire)) return false;
            if (r.failed) return error.ReadFailed;
            const count = r.size;
            if (count == 0) {
                self.eof = true;
                return true;
            }
            if (self.bytes.items.len + count > 4 * 1024 * 1024) return error.OutputTooLarge;
            try self.bytes.appendSlice(a, r.data[0..count]);
            r.ready.store(false, .release);
            if (SetEvent(r.consumed) == 0) return error.ReadFailed;
            return false;
        }

        fn close(self: *Stream) void {
            self.worker.stop();
            _ = CloseHandle(self.reader);
            self.bytes.deinit(a);
        }
    };

    job: ?H,
    process: H,
    stdout: Stream,
    stderr: Stream,
    exit_work: *ExitWork,
    wake: H,
    code: ?u32 = null,
    failure: ?anyerror = null,
    input: ?*Input = null,
    stream_writer: ?H = null,
    notify_write: bool = false,
    write_complete: bool = false,

    pub fn start(command: []const u8, directory: ?[]const u8) !External {
        return startWithInput(command, directory, null);
    }

    pub fn startWithInput(command: []const u8, directory: ?[]const u8, bytes: ?[]const u8) !External {
        return spawn(command, directory, bytes, false, .{});
    }

    pub fn startStream(command: []const u8, directory: ?[]const u8) !External {
        return spawn(command, directory, "", true, .{});
    }

    pub fn spawn(command: []const u8, directory: ?[]const u8, bytes: ?[]const u8, streaming: bool, environment: ChildEnvironment) !External {
        var reader: H = undefined;
        var writer: ?H = null;
        if (bytes) |data| {
            if (data.len > 4 * 1024 * 1024) return error.InputTooLarge;
            var handle: H = undefined;
            if (CreatePipe(&reader, &handle, null, 65536) == 0) return error.PipeFailed;
            writer = handle;
        } else {
            reader = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), 0x80000000, 3, null, 3, 0, null);
            if (@intFromPtr(reader) == std.math.maxInt(usize)) return error.InvalidStream;
        }
        // If spawn fails, close the last read end before joining a writer
        // that may already have filled the pipe.
        var initial: ?*Input = null;
        errdefer if (initial) |input| {
            input.thread.join();
            a.destroy(input);
        };
        defer _ = CloseHandle(reader);
        defer if (writer) |handle| {
            _ = CloseHandle(handle);
        };
        var out: H = undefined;
        var output: H = undefined;
        if (CreatePipe(&out, &output, null, 65536) == 0) return error.PipeFailed;
        defer _ = CloseHandle(output);
        errdefer _ = CloseHandle(out);
        var err: H = undefined;
        var diagnostic: H = undefined;
        if (CreatePipe(&err, &diagnostic, null, 65536) == 0) return error.PipeFailed;
        defer _ = CloseHandle(diagnostic);
        errdefer _ = CloseHandle(err);
        const job = CreateJobObjectW(null, null) orelse return error.JobCreationFailed;
        errdefer _ = CloseHandle(job);
        if (SetInformationJobObject(job, 9, &.{}, @sizeOf(JobLimits)) == 0) return error.JobLimitsFailed;
        const wake = CreateEventW(null, 1, 0, null) orelse return error.PipeFailed;
        errdefer _ = CloseHandle(wake);
        const stdout = try Reader.start(out, wake);
        errdefer stdout.stop();
        const stderr = try Reader.start(err, wake);
        errdefer stderr.stop();
        const exit_work = try ExitWork.create(wake);
        errdefer exit_work.destroy();
        if (!streaming and bytes != null and bytes.?.len != 0) {
            initial = try Input.start(writer.?, bytes.?, null);
            writer = null;
        }
        var task = External{
            .exit_work = exit_work,
            .input = initial,
            .wake = wake,
            .job = job,
            .process = try spawnRedirected(command, directory, .{ reader, output, diagnostic }, job, environment),
            .stdout = .{ .reader = out, .worker = stdout },
            .stderr = .{ .reader = err, .worker = stderr },
        };
        if (streaming) {
            task.stream_writer = writer;
            writer = null;
        }
        return task;
    }

    pub fn writeChunk(self: *External, data: []const u8) !bool {
        return self.writeChunkNotify(data, false);
    }

    pub fn writeChunkNotify(self: *External, data: []const u8, notify: bool) !bool {
        const writer = self.stream_writer orelse return error.InputClosed;
        if (data.len > 4 * 1024 * 1024) return error.InputTooLarge;
        // A script can submit again before the event loop polls the process.
        switch (WaitForSingleObject(self.process, 0)) {
            0 => return error.InputClosed,
            258 => {},
            else => return error.WaitFailed,
        }
        // Do not let another submission consume an unreported completion.
        if (self.notify_write) return false;
        if (self.input) |input| {
            switch (WaitForSingleObject(input.thread.getHandle(), 0)) {
                0 => self.finishInput(),
                258 => return false,
                else => return error.WaitFailed,
            }
        }
        if (self.failure != null or self.code != null) return error.InputClosed;
        self.notify_write = notify;
        errdefer self.notify_write = false;
        if (data.len == 0) {
            if (notify and SetEvent(self.wake) == 0) return error.WaitFailed;
            return true;
        }
        // A pending write keeps its own handle until the final byte is sent.
        const current = GetCurrentProcess();
        var copy: H = undefined;
        if (DuplicateHandle(current, writer, current, &copy, 0, 0, 2) == 0) return error.InvalidStream;
        errdefer _ = CloseHandle(copy);
        self.input = try Input.start(copy, data, if (notify) self.wake else null);
        return true;
    }

    pub fn endInput(self: *External) void {
        if (self.stream_writer) |writer| _ = CloseHandle(writer);
        self.stream_writer = null;
    }

    fn finishInput(self: *External) void {
        const input = self.input orelse return;
        input.thread.join();
        if (input.failed and self.failure == null) self.failure = error.WriteFailed;
        a.destroy(input);
        self.input = null;
    }

    pub fn ready(self: *const External) bool {
        return WaitForSingleObject(self.wake, 0) != 258 or (self.code == null and WaitForSingleObject(self.process, 0) != 258);
    }

    pub fn poll(self: *External) !bool {
        // Clear before sampling both readers so concurrent publication cannot be lost.
        if (ResetEvent(self.wake) == 0) return error.WaitFailed;
        self.write_complete = false;
        errdefer if (self.job) |job| {
            _ = CloseHandle(job);
            self.job = null;
        };
        if (self.job) |job| {
            switch (WaitForSingleObject(self.process, 0)) {
                0 => {
                    var code: u32 = undefined;
                    if (GetExitCodeProcess(self.process, &code) == 0) return error.ExitCodeFailed;
                    self.code = code;
                    _ = CloseHandle(job);
                    self.job = null;
                    self.endInput();
                    self.exit_work.stdout = self.stdout.worker;
                    self.exit_work.stderr = self.stderr.worker;
                    self.exit_work.input = self.input;
                    self.stdout.worker.finishing.store(true, .release);
                    self.stderr.worker.finishing.store(true, .release);
                    sdk.SubmitThreadpoolWork(self.exit_work.work);
                },
                258 => {},
                else => return error.WaitFailed,
            }
        }
        // Once exit is observed, report any outstanding write with the final
        // status. A data-only callback must not signal another submission.
        if (self.code == null and self.notify_write and (self.input == null or self.input.?.complete.load(.acquire))) {
            self.finishInput();
            self.notify_write = false;
            self.write_complete = true;
        }
        const out_done = try self.stdout.drain();
        const err_done = try self.stderr.drain();
        if (self.code == null or !out_done or !err_done or !self.exit_work.done.load(.acquire)) return false;
        self.finishInput();
        if (self.notify_write) {
            self.notify_write = false;
            self.write_complete = true;
        }
        return true;
    }

    pub fn close(self: *External) void {
        if (self.job) |job| _ = CloseHandle(job);
        self.exit_work.destroy();
        self.endInput();
        if (self.input) |input| input.cancel();
        self.finishInput();
        _ = CloseHandle(self.process);
        self.stdout.close();
        self.stderr.close();
        _ = CloseHandle(self.wake);
    }
};

test "silent external stream waits for data then drains both streams through exit" {
    var task = try External.startStream("powershell.exe -NoProfile -NonInteractive -Command \"$null=[Console]::ReadLine();[Console]::Out.Write('out');[Console]::Error.Write('err');exit 29\"", null);
    defer task.close();
    try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(task.wake, 50));
    try std.testing.expect(!task.ready());
    try std.testing.expect(try task.writeChunk("go\r\n"));
    task.endInput();
    for (0..12) |_| {
        if (!task.ready()) {
            const result = WaitForSingleObject(task.wake, 3000);
            try std.testing.expect(result == 0 or task.ready());
        }
        if (try task.poll()) break;
    } else return error.MissingCompletion;
    try std.testing.expectEqual(29, task.code.?);
    try std.testing.expectEqualStrings("out", task.stdout.bytes.items);
    try std.testing.expectEqualStrings("err", task.stderr.bytes.items);
}

test "stream writes wake the caller without child output and release backpressure exactly once" {
    var task = try External.startStream("powershell.exe -NoProfile -NonInteractive -Command \"$m=New-Object IO.MemoryStream;[Console]::OpenStandardInput().CopyTo($m);[Console]::Write($m.Length);exit 31\"", null);
    defer task.close();
    const data = try std.testing.allocator.alloc(u8, 262144);
    defer std.testing.allocator.free(data);
    @memset(data, 0xfa);
    for ([_][]const u8{ data, "", data }) |part| {
        try std.testing.expect(try task.writeChunkNotify(part, true));
        try std.testing.expect(!try task.writeChunk("busy"));
        try std.testing.expectEqual(0, WaitForSingleObject(task.wake, 10000));
        try std.testing.expect(!try task.poll());
        try std.testing.expect(task.write_complete and task.input == null and task.failure == null);
        try std.testing.expect(!try task.poll());
        try std.testing.expect(!task.write_complete and !task.ready());
    }
    task.endInput();
    for (0..16) |_| {
        if (!task.ready()) _ = WaitForSingleObject(task.wake, 1000);
        if (try task.poll()) break;
    } else return error.MissingCompletion;
    try std.testing.expectEqualStrings("524288", task.stdout.bytes.items);
    try std.testing.expectEqual(31, task.code.?);
}

test "stream completion observed with exit is delivered once with final status" {
    var task = try External.startStream("cmd.exe /d /q /c \"set /p n= & echo done& exit 39\"", null);
    defer task.close();
    try std.testing.expect(try task.writeChunkNotify("go\r\n", true));
    try std.testing.expectEqual(0, WaitForSingleObject(task.process, 5000));
    try std.testing.expectEqual(0, WaitForSingleObject(task.input.?.thread.getHandle(), 5000));
    for (0..500) |_| {
        if (task.stdout.worker.ready.load(.acquire)) break;
        Sleep(2);
    } else return error.MissingOutput;
    // The first poll observes exit, but the published block still precedes EOF.
    try std.testing.expect(!try task.poll());
    try std.testing.expect(!task.write_complete);
    try std.testing.expectEqualStrings("done\r\n", task.stdout.bytes.items);
    for (0..16) |_| {
        if (!task.ready() and WaitForSingleObject(task.wake, 1000) != 0) return error.MissingWake;
        if (try task.poll()) break;
        try std.testing.expect(!task.write_complete);
    } else return error.MissingCompletion;
    try std.testing.expect(task.write_complete and !task.notify_write);
    try std.testing.expectEqual(39, task.code.?);
    try std.testing.expectEqual(null, task.failure);
}

test "stream rejects input after client exit even before the first poll" {
    var task = try External.startStream("cmd.exe /d /q /c exit 23", null);
    defer task.close();
    try std.testing.expectEqual(0, WaitForSingleObject(task.process, 5000));
    try std.testing.expectError(error.InputClosed, task.writeChunkNotify("", true));
    try std.testing.expectError(error.InputClosed, task.writeChunk("late"));
    try std.testing.expect(task.input == null and !task.notify_write);
}

test "stream input applies backpressure and cancellation releases blocked writers" {
    const data = try std.testing.allocator.alloc(u8, 4194305);
    defer std.testing.allocator.free(data);
    @memset(data, 42);
    var task = try External.startStream("powershell.exe -NoProfile -NonInteractive -Command Start-Sleep 60", null);
    defer task.close();
    try std.testing.expectError(error.InputTooLarge, task.writeChunk(data));
    try std.testing.expect(try task.writeChunkNotify(data[1..], true));
    try std.testing.expect(!try task.writeChunk("busy"));
    task.endInput();
    task.endInput();
    try std.testing.expectError(error.InputClosed, task.writeChunk("closed"));
}

test "failed external launch releases a prestarted writer larger than the pipe" {
    const data = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(data);
    @memset(data, 42);
    try std.testing.expectError(error.SpawnFailed, External.startWithInput("termole-missing-input-23934.exe", null, data));
    try std.testing.expectError(error.InvalidCommand, External.startWithInput("", null, data));
}

test "external poll returns before a delayed reader starts its final drain" {
    const Gate = struct {
        timed_out: std.atomic.Value(bool) = .init(false),

        fn delayed(self: *@This(), reader: *External.Reader) void {
            if (WaitForSingleObject(reader.consumed, 3000) != 0) self.timed_out.store(true, .release);
            reader.read();
        }
    };
    var gate = Gate{};
    var task = try External.start("cmd.exe /d /q /c exit 17", null);
    defer task.close();
    try std.testing.expectEqual(0, WaitForSingleObject(task.process, 5000));
    // Retain the real pipe but replace the worker with one that cannot
    // enter ReadFile until the window has finished its first poll.
    {
        const reader = try External.a.create(External.Reader);
        errdefer External.a.destroy(reader);
        reader.* = .{
            .pipe = task.stdout.reader,
            .wake = task.wake,
            .consumed = CreateEventW(null, 0, 0, null) orelse return error.PipeFailed,
        };
        errdefer _ = CloseHandle(reader.consumed);
        reader.thread = try std.Thread.spawn(.{}, Gate.delayed, .{ &gate, reader });
        task.stdout.worker.stop();
        task.stdout.worker = reader;
    }
    defer _ = SetEvent(task.stdout.worker.consumed);
    try std.testing.expect(!try task.poll());
    try std.testing.expectEqual(17, task.code.?);
    try std.testing.expect(!task.stdout.worker.ready.load(.acquire));
    try std.testing.expect(SetEvent(task.stdout.worker.consumed) != 0);
    for (0..12) |_| {
        if (!task.ready() and WaitForSingleObject(task.wake, 1000) != 0) return error.MissingWake;
        if (try task.poll()) break;
    } else return error.MissingCompletion;
    try std.testing.expect(!gate.timed_out.load(.acquire));
    try std.testing.expect(task.stdout.eof and task.stderr.eof);
}

test "external exit drains buffered bytes without waiting for unrelated output writers" {
    var task = try External.start("cmd.exe /d /q /c exit 43", null);
    defer task.close();
    try std.testing.expectEqual(0, WaitForSingleObject(task.process, 5000));
    // Keep both writers open outside the job. One reader is blocked, the
    // other has a published block and more bytes queued in the pipe.
    var writers: [2]H = undefined;
    var count: usize = 0;
    defer for (writers[0..count]) |handle| {
        _ = CloseHandle(handle);
    };
    for ([_]*External.Stream{ &task.stdout, &task.stderr }) |stream| {
        var reader: H = undefined;
        if (CreatePipe(&reader, &writers[count], null, 65536) == 0) return error.PipeFailed;
        count += 1;
        errdefer _ = CloseHandle(reader);
        const worker = try External.Reader.start(reader, task.wake);
        stream.close();
        stream.* = .{ .reader = reader, .worker = worker };
    }
    try Session.writeAll(writers[0], "head");
    for (0..500) |_| {
        if (task.stdout.worker.ready.load(.acquire)) break;
        Sleep(2);
    } else return error.MissingOutput;
    try Session.writeAll(writers[0], "\x00\xfftail");
    for (0..12) |_| {
        if (!task.ready() and WaitForSingleObject(task.wake, 1000) != 0) return error.MissingWake;
        if (try task.poll()) break;
    } else return error.MissingCompletion;
    try std.testing.expectEqual(43, task.code.?);
    try std.testing.expectEqual(null, task.failure);
    try std.testing.expectEqualStrings("head\x00\xfftail", task.stdout.bytes.items);
    try std.testing.expectEqual(0, task.stderr.bytes.items.len);
}

test "external exit does not wait on a stalled input reader outside the job" {
    const Poller = struct {
        result: anyerror!void = error.Timeout,

        fn run(self: *@This(), task: *External) void {
            for (0..500) |_| {
                const done = task.poll() catch |err| {
                    self.result = err;
                    return;
                };
                if (done) {
                    self.result = {};
                    return;
                }
                Sleep(2);
            }
        }
    };
    var task = try External.startStream("cmd.exe /d /q /c \"set /p n= & echo done& exit 41\"", null);
    defer task.close();
    // Keep the client waiting on its real stdin while a hosted reader stalls.
    var reader: H = undefined;
    var writer: H = undefined;
    if (CreatePipe(&reader, &writer, null, 4096) == 0) return error.PipeFailed;
    const client_input = task.stream_writer.?;
    defer _ = CloseHandle(client_input);
    task.stream_writer = writer;
    var poller = Poller{};
    {
        var thread: ?std.Thread = null;
        defer if (thread) |worker| worker.join();
        // Release the writer even if the regression causes a timeout.
        defer _ = CloseHandle(reader);
        const data = try std.testing.allocator.alloc(u8, 262144);
        defer std.testing.allocator.free(data);
        @memset(data, 42);
        try std.testing.expect(try task.writeChunkNotify(data, true));
        try expectBytes(reader, "****");
        try std.testing.expectEqual(258, WaitForSingleObject(task.input.?.thread.getHandle(), 20));
        try Session.writeAll(client_input, "go\r\n");
        try std.testing.expectEqual(0, WaitForSingleObject(task.process, 5000));
        thread = try std.Thread.spawn(.{}, Poller.run, .{ &poller, &task });
        try std.testing.expectEqual(0, WaitForSingleObject(thread.?.getHandle(), 3000));
    }
    try poller.result;
    try std.testing.expectEqual(41, task.code.?);
    try std.testing.expectEqualStrings("done\r\n", task.stdout.bytes.items);
    try std.testing.expectEqual(error.WriteFailed, task.failure.?);
    try std.testing.expect(task.input == null and task.write_complete);
}

test "early external process exit unblocks input and retains its exit status" {
    const data = try std.testing.allocator.alloc(u8, 1048576);
    defer std.testing.allocator.free(data);
    @memset(data, 42);
    var task = try External.startWithInput("cmd.exe /d /c exit 27", null, data);
    defer task.close();
    for (0..1000) |_| {
        if (try task.poll()) break;
        Sleep(5);
    } else return error.Timeout;
    try std.testing.expectEqual(@as(u32, 27), task.code.?);
    try std.testing.expectEqual(error.WriteFailed, task.failure.?);
    try std.testing.expect(task.input == null);
}

test "external tasks bound output and cancel descendants with the job" {
    {
        var task = try External.start("powershell.exe -NoProfile -NonInteractive -Command \"$b=New-Object byte[] 4194305;[Console]::OpenStandardOutput().Write($b,0,$b.Length);Start-Sleep 60\"", null);
        defer task.close();
        for (0..2000) |_| {
            const completed = task.poll() catch |err| {
                try std.testing.expectEqual(error.OutputTooLarge, err);
                break;
            };
            if (completed) return error.ExpectedOutputLimit;
            Sleep(5);
        } else return error.Timeout;
        try std.testing.expect(task.stdout.bytes.items.len <= 4 * 1024 * 1024);
        try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(task.process, 5000));
    }
    const descendant = blk: {
        var task = try External.start("cmd.exe /d /q /c powershell.exe -NoProfile -NonInteractive -Command Start-Sleep 60", null);
        defer task.close();
        break :blk try waitForDescendant(task.job.?, task.process);
    };
    defer _ = CloseHandle(descendant);
    try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(descendant, 5000));
}

// The UI thread owns the workers. Closing a window cancels outstanding
// transfers and waits, but does not kill editors launched by the user.
pub const Pipes = struct {
    pub const Reporter = struct {
        data: *anyopaque,
        notify: *const fn (*anyopaque, ?u32) void,
    };
    client_environment: ?*const Environment.Map = null,
    reporter: ?Reporter = null,
    stop: ?H = null,
    workers: std.ArrayList(std.Thread) = .empty,
    const alloc = std.heap.page_allocator;

    fn reap(self: *Pipes) void {
        var i = self.workers.items.len;
        while (i > 0) {
            i -= 1;
            if (WaitForSingleObject(self.workers.items[i].getHandle(), 0) == 0)
                self.workers.swapRemove(i).join();
        }
    }

    pub fn deinit(self: *Pipes) void {
        if (self.stop) |event| {
            _ = SetEvent(event);
            for (self.workers.items) |worker| _ = CancelSynchronousIo(worker.getHandle());
            for (self.workers.items) |worker| {
                // Cancellation can race a worker entering WriteFile.
                while (WaitForSingleObject(worker.getHandle(), 10) == 258) _ = CancelSynchronousIo(worker.getHandle());
                worker.join();
            }
            _ = CloseHandle(event);
        }
        self.workers.deinit(alloc);
        self.* = .{};
    }

    // Only stdin and NUL are inheritable. Snapshot ownership transfers on success.
    pub fn start(self: *Pipes, command: []const u8, snapshot: []u8, directory: ?[]const u8, environment: ?Environment.Map) !void {
        self.reap();
        try self.workers.ensureUnusedCapacity(alloc, 1);
        if (self.stop == null) self.stop = CreateEventW(null, 1, 0, null) orelse return error.PipeFailed;
        var reader: H = undefined;
        var writer: H = undefined;
        if (CreatePipe(&reader, &writer, null, 0) == 0) return error.PipeFailed;
        defer _ = CloseHandle(reader);
        errdefer _ = CloseHandle(writer);
        const nul = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), 0x40000000, 3, null, 3, 0, null);
        if (@intFromPtr(nul) == std.math.maxInt(usize)) return error.InvalidStream;
        defer _ = CloseHandle(nul);
        // The receiver must never run unless its writer thread exists.
        // Keep borrowed command, directory and environment alive until launch.
        var launch = Launch{
            .ready = CreateEventW(null, 1, 0, null) orelse return error.PipeFailed,
            .command = command,
            .directory = directory,
            .environment = .{ .base = self.client_environment, .overrides = environment },
            .streams = .{ reader, nul, nul },
        };
        defer _ = CloseHandle(launch.ready);
        const worker = try std.Thread.spawn(.{}, Launch.run, .{ &launch, writer, snapshot, self.stop.?, self.reporter });
        // Private event, held open until this non-alertable wait returns.
        if (WaitForSingleObject(launch.ready, 0xffffffff) != 0) unreachable;
        if (launch.failure) |err| {
            worker.join();
            return err;
        }
        self.workers.appendAssumeCapacity(worker);
    }

    const Launch = struct {
        ready: H,
        command: []const u8,
        directory: ?[]const u8,
        environment: ChildEnvironment,
        streams: [3]H,
        failure: ?anyerror = null,

        fn run(self: *Launch, writer: H, snapshot: []u8, stop: H, reporter: ?Reporter) void {
            const process = spawnRedirected(self.command, self.directory, self.streams, null, self.environment) catch |err| {
                self.failure = err;
                _ = SetEvent(self.ready);
                return;
            };
            // Signalling releases the caller's stack frame and borrowed inputs.
            _ = SetEvent(self.ready);
            feedPipe(writer, snapshot, process, stop, reporter);
        }
    };
};

test "Pipe launch failure keeps the snapshot for retry and reports receiver status" {
    const Result = struct {
        status: ?u32 = null,
        count: usize = 0,
        fn report(data: *anyopaque, code: ?u32) void {
            const result: *@This() = @ptrCast(@alignCast(data));
            result.status = code;
            result.count += 1;
        }
    };
    var result = Result{};
    var pipes = Pipes{ .reporter = .{ .data = &result, .notify = Result.report } };
    defer pipes.deinit();
    {
        const snapshot = try Pipes.alloc.dupe(u8, "42\r\n");
        errdefer Pipes.alloc.free(snapshot);
        try std.testing.expectError(error.InvalidCommand, pipes.start("invalid\x00command", snapshot, null, null));
        try std.testing.expectError(error.SpawnFailed, pipes.start("termole-missing-pipe-recipient.exe", snapshot, null, null));
        try std.testing.expectEqual(0, pipes.workers.items.len);
        try std.testing.expectEqual(0, result.count);
        try std.testing.expectEqualStrings("42\r\n", snapshot);
        try pipes.start("cmd.exe /d /q /v:on /c \"set /p n= & exit !n!\"", snapshot, null, null);
    }
    try std.testing.expectEqual(0, WaitForSingleObject(pipes.workers.items[0].getHandle(), 5000));
    pipes.reap();
    try std.testing.expectEqual(0, pipes.workers.items.len);
    try std.testing.expectEqual(1, result.count);
    try std.testing.expectEqual(@as(?u32, 42), result.status);
}

test "closing Pipe cancels a blocked write while the reader remains open" {
    var pipes = Pipes{};
    defer pipes.deinit();
    pipes.stop = CreateEventW(null, 1, 0, null) orelse return error.PipeFailed;
    try pipes.workers.ensureUnusedCapacity(Pipes.alloc, 1);
    var reader: H = undefined;
    var writer: H = undefined;
    if (CreatePipe(&reader, &writer, null, 4096) == 0) return error.PipeFailed;
    defer _ = CloseHandle(reader);
    {
        errdefer _ = CloseHandle(writer);
        const wait_handle = CreateEventW(null, 1, 0, null) orelse return error.PipeFailed;
        errdefer _ = CloseHandle(wait_handle);
        const bytes = try Pipes.alloc.alloc(u8, 1024 * 1024);
        errdefer Pipes.alloc.free(bytes);
        @memset(bytes, 42);
        pipes.workers.appendAssumeCapacity(try std.Thread.spawn(.{}, feedPipe, .{ writer, bytes, wait_handle, pipes.stop.?, null }));
    }
    try expectBytes(reader, "****");
    try std.testing.expectEqual(258, WaitForSingleObject(pipes.workers.items[0].getHandle(), 20));
    pipes.deinit();
    try std.testing.expectEqual(0, pipes.workers.items.len);
    try std.testing.expectError(error.SpawnFailed, pipes.start("termole-missing-pipe-recipient.exe", &.{}, null, null));
}

fn spawnRedirected(command: []const u8, directory: ?[]const u8, streams: [3]H, job: ?H, environment: ChildEnvironment) !H {
    const a = std.heap.page_allocator;
    if (command.len == 0 or command.len > 32767 * 3 or std.mem.indexOfScalar(u8, command, 0) != null) return error.InvalidCommand;
    const line = try std.unicode.utf8ToUtf16LeAllocZ(a, command);
    defer a.free(line);
    if (line.len >= 32767) return error.InvalidCommand;
    const cwd = if (directory) |path| try std.unicode.wtf8ToWtf16LeAllocZ(a, path) else null;
    defer if (cwd) |path| a.free(path);
    var handles: [3]H = undefined;
    const current = GetCurrentProcess();
    var count: usize = 0;
    defer for (handles[0..count]) |h| {
        _ = CloseHandle(h);
    };
    for (streams, 0..) |handle, i| {
        if (DuplicateHandle(current, handle, current, &handles[i], 0, 1, 2) == 0) return error.InvalidStream;
        count += 1;
    }
    var size: usize = 0;
    var job_handle: H = undefined;
    const n: u32 = if (job != null) 2 else 1;
    _ = InitializeProcThreadAttributeList(null, n, 0, &size);
    if (size == 0) return error.AttributesFailed;
    const buffer = try a.alignedAlloc(u8, .@"8", size);
    defer a.free(buffer);
    const attrs: H = @ptrCast(buffer.ptr);
    if (InitializeProcThreadAttributeList(attrs, n, 0, &size) == 0) return error.AttributesFailed;
    defer DeleteProcThreadAttributeList(attrs);
    if (job) |handle| {
        job_handle = handle;
        if (UpdateProcThreadAttribute(attrs, 0, 0x2000d, @ptrCast(&job_handle), @sizeOf(H), null, null) == 0) return error.AttributesFailed;
    }
    if (UpdateProcThreadAttribute(attrs, 0, 0x20002, @ptrCast(&handles), @sizeOf(@TypeOf(handles)), null, null) == 0)
        return error.AttributesFailed;
    var startup = Startup{ .info = std.mem.zeroes(win.STARTUPINFOW), .attributes = attrs };
    startup.info.cb = @sizeOf(Startup);
    startup.info.dwFlags = 0x100;
    startup.info.hStdInput = handles[0];
    startup.info.hStdOutput = handles[1];
    startup.info.hStdError = handles[2];
    var pi: win.PROCESS.INFORMATION = undefined;
    const block = try childEnvironment(a, environment, .redirected);
    defer if (block) |b| b.deinit(a);
    if (CreateProcessW(null, line.ptr, null, null, 1, 0x08080000 | unicode_environment, if (block) |b| @ptrCast(b.slice.ptr) else null, if (cwd) |path| path.ptr else null, &startup, &pi) == 0) return error.SpawnFailed;
    defer _ = CloseHandle(pi.hThread);
    return pi.hProcess;
}

fn feedPipe(writer: H, snapshot: []u8, process: H, stop: H, reporter: ?Pipes.Reporter) void {
    defer _ = CloseHandle(process);
    {
        defer std.heap.page_allocator.free(snapshot);
        defer _ = CloseHandle(writer);
        if (WaitForSingleObject(stop, 0) == 0) return;
        Session.writeAll(writer, snapshot) catch {
            if (WaitForSingleObject(stop, 0) != 0) {
                if (reporter) |r| r.notify(r.data, null);
            }
        };
    }
    var code: u32 = 0;
    const handles = [_]H{ stop, process };
    if (WaitForMultipleObjects(handles.len, &handles, 0, 0xffffffff) == 1 and GetExitCodeProcess(process, &code) != 0 and code != 0) {
        if (reporter) |r| r.notify(r.data, code);
    }
}
