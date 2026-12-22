const std = @import("std");
const c = @import("sdk");
const Child = std.process.Child;

// Like Explorer, start with no parent console and no CREATE_NO_WINDOW or
// DETACHED_PROCESS flags. A hidden console would still allow AttachConsole.
fn checkConsoleAllocation(a: std.mem.Allocator, exe: []const u8) !void {
    if (std.os.windows.peb().OSBuildNumber < 26100) return;
    if (c.FreeConsole() == 0) return error.DetachFailed;
    const path = try std.unicode.utf8ToUtf16LeAllocZ(a, exe);
    var startup = std.mem.zeroes(c.STARTUPINFOW);
    startup.cb = @sizeOf(c.STARTUPINFOW);
    var proc: c.PROCESS_INFORMATION = undefined;
    if (c.CreateProcessW(path.ptr, null, null, null, 0, 0, null, null, &startup, &proc) == 0) return error.StartTerminal;
    defer _ = c.CloseHandle(proc.hThread);
    defer _ = c.CloseHandle(proc.hProcess);
    errdefer _ = c.TerminateProcess(proc.hProcess, 1);
    const hwnd = try windows(proc.dwProcessId, 1);
    if (c.AttachConsole(proc.dwProcessId) != 0) {
        _ = c.FreeConsole();
        return error.UnexpectedConsole;
    }
    if (c.GetLastError() != c.ERROR_INVALID_HANDLE) return error.ConsoleProbeFailed;
    if (c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0) == 0 or c.WaitForSingleObject(proc.hProcess, 10000) != 0)
        return error.CloseTimeout;
}

fn windows(pid: u32, count: usize) !c.HWND {
    for (0..500) |_| {
        var previous: c.HWND = null;
        var found: c.HWND = null;
        var n: usize = 0;
        while (c.FindWindowExW(null, previous, std.unicode.utf8ToUtf16LeStringLiteral("Termole.Zig"), null)) |hwnd| {
            previous = hwnd;
            var owner: u32 = 0;
            if (c.GetWindowThreadProcessId(hwnd, &owner) == 0 or owner != pid or c.IsWindowVisible(hwnd) == 0) continue;
            found = hwnd;
            n += 1;
        }
        if (n == count) return found;
        c.Sleep(20);
    }
    return error.WindowCountMismatch;
}

fn start(io: std.Io, exe: []const u8, pid: []const u8, dir: []const u8, script: []const u8) !Child {
    return std.process.spawn(io, .{
        .argv = &.{ exe, "--client", pid, "-D", dir, "--pipe", "--stderr", "--", "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
}

fn expectLivePrefix(comptime line: u32, io: std.Io, file: std.Io.File, comptime prefix: []const u8) !void {
    var log: [prefix.len]u8 = undefined;
    var offset: usize = 0;
    errdefer std.debug.print("Live output check failed at hosted.zig:{d}, expected {d} bytes\n", .{ line, prefix.len });
    try waitBytes(file, prefix.len);
    while (offset < log.len) offset += try file.readStreaming(io, &.{log[offset..]});
    if (!std.mem.eql(u8, &log, prefix)) return error.DiagnosticMismatch;
}

fn checkPidFile(io: std.Io, a: std.mem.Allocator, exe: []const u8) !void {
    {
        var host = try std.process.spawn(io, .{ .argv = &.{ exe, "--server", "--print-pid=2" }, .stderr = .pipe });
        defer host.kill(io);
        const pid = try std.fmt.allocPrint(a, "{d}", .{c.GetProcessId(host.id.?)});
        const line = try std.fmt.allocPrint(a, "{s}\n", .{pid});
        try waitBytes(host.stderr.?, line.len);
        try expectStream(@src().line, io, host.stderr.?, line);
        var client = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "--", "cmd.exe", "/d", "/c", "exit 19" } });
        defer client.kill(io);
        if (c.WaitForSingleObject(client.id.?, 10000) != 0) return error.PidClientTimeout;
        const result = try client.wait(io);
        if (result != .exited or result.exited != 19) return error.PidListenerNotReady;
    }
    {
        const dir = std.Io.Dir.cwd();
        const name = try std.fmt.allocPrint(a, ".zig-cache/redirected-{d}.pid", .{c.GetCurrentProcessId()});
        const path = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
        const file = try dir.createFile(io, name, .{ .exclusive = true });
        defer dir.deleteFile(io, name) catch {};
        var host = blk: {
            defer file.close(io);
            break :blk try std.process.spawn(io, .{ .argv = &.{ exe, "-s", "-p", "1" }, .stdout = .{ .file = file } });
        };
        defer host.kill(io);
        const line = try std.fmt.allocPrint(a, "{d}\n", .{c.GetProcessId(host.id.?)});
        for (0..200) |_| {
            if (c.WaitForSingleObject(host.id.?, 10) == 0) return error.PidServerExited;
            const handle = c.CreateFileW(path.ptr, c.GENERIC_READ, 0, null, c.OPEN_EXISTING, 0, null);
            if (handle == c.INVALID_HANDLE_VALUE) continue;
            defer _ = c.CloseHandle(handle);
            var bytes: [32]u8 = undefined;
            var n: u32 = 0;
            if (c.ReadFile(handle, &bytes, bytes.len, &n, null) == 0 or !std.mem.eql(u8, bytes[0..n], line)) return error.PidFileMismatch;
            break;
        } else return error.PidRedirectStillOpen;
    }
    const name = try std.fmt.allocPrint(a, ".zig-cache/托管 {d}.pid", .{c.GetCurrentProcessId()});
    const path = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
    {
        var host = try std.process.spawn(io, .{ .argv = &.{ exe, "-p", name, "-s" } });
        defer host.kill(io);
        const expected = try std.fmt.allocPrint(a, "{d}\n", .{c.GetProcessId(host.id.?)});
        for (0..500) |_| {
            if (c.WaitForSingleObject(host.id.?, 10) == 0) return error.PidServerExited;
            const file = c.CreateFileW(path.ptr, c.GENERIC_READ, c.FILE_SHARE_READ | c.FILE_SHARE_WRITE | c.FILE_SHARE_DELETE, null, c.OPEN_EXISTING, 0, null);
            if (file == c.INVALID_HANDLE_VALUE) continue;
            defer _ = c.CloseHandle(file);
            var bytes: [32]u8 = undefined;
            var n: u32 = 0;
            if (c.ReadFile(file, &bytes, bytes.len, &n, null) == 0) return error.PidFileRead;
            if (n == 0) continue;
            if (!std.mem.eql(u8, bytes[0..n], expected)) return error.PidFileMismatch;
            break;
        } else return error.PidFileTimeout;
        var duplicate = try std.process.spawn(io, .{ .argv = &.{ exe, "--server", "--print-pid", name }, .stderr = .pipe });
        defer duplicate.kill(io);
        if (c.WaitForSingleObject(duplicate.id.?, 5000) != 0) return error.PidCollision;
        try expectStream(@src().line, io, duplicate.stderr.?, "termole: CreatePidFile\n");
        const result = try duplicate.wait(io);
        if (result != .exited or result.exited != 1) return error.PidCollision;
    }
    for (0..100) |_| {
        if (c.GetFileAttributesW(path.ptr) == c.INVALID_FILE_ATTRIBUTES and c.GetLastError() == c.ERROR_FILE_NOT_FOUND) return;
        c.Sleep(10);
    }
    return error.StalePidFile;
}

fn expectRejectedReload(io: std.Io, exe: []const u8, pid: []const u8) !void {
    var rejected = try std.process.spawn(io, .{ .argv = &.{ exe, "reload", pid }, .stderr = .pipe });
    defer rejected.kill(io);
    if (c.WaitForSingleObject(rejected.id.?, 10000) != 0) return error.ReloadTimeout;
    try expectStream(@src().line, io, rejected.stderr.?, "termole: ReloadFailed\n");
    const failed = try rejected.wait(io);
    if (failed != .exited or failed.exited != 1) return error.ExpectedReloadFailure;
}

fn expectStream(comptime line: u32, io: std.Io, file: std.Io.File, expected: []const u8) !void {
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        len += file.readStreaming(io, &.{buf[len..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }
    if (!std.mem.eql(u8, expected, buf[0..len])) {
        var offset: usize = 0;
        while (offset < @min(expected.len, len) and expected[offset] == buf[offset]) offset += 1;
        std.debug.print("Stream mismatch at hosted.zig:{d} byte {d}, expected {d} bytes, received {d}, first differing byte {any}\n", .{ line, offset, expected.len, len, if (offset < len) buf[offset] else null });
        return error.StreamMismatch;
    }
}

fn finish(comptime line: u32, io: std.Io, child: *Child, bytes: []const u8, diag: []const u8, code: u8) !void {
    try child.stdin.?.writeStreamingAll(io, bytes);
    child.stdin.?.close(io);
    child.stdin = null;
    if (c.WaitForSingleObject(child.id.?, 10000) != 0) return error.ChildTimeout;
    try expectStream(line, io, child.stdout.?, bytes);
    try expectStream(line, io, child.stderr.?, diag);
    const term = try child.wait(io);
    if (term != .exited or term.exited != code) return error.ExitMismatch;
}

fn checkScriptDirectory(io: std.Io, a: std.mem.Allocator, exe: []const u8, plugin: []const u8, id: u32, pid: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const app = try cwd.realPathFileAlloc(io, exe, a);
    const base = std.fs.path.dirname(try cwd.realPathFileAlloc(io, plugin, a)) orelse return error.MissingDirectory;
    const project = try std.fs.path.join(a, &.{ base, "project" });
    for ([_]bool{ false, true }) |hosted| {
        const args: []const []const u8 = if (hosted)
            &.{ app, "--client", pid, "--pipe", "--", "cmd.exe", "/d", "/c", "exit 48" }
        else
            &.{ app, "--pipe", "--", "cmd.exe", "/d", "/c", "exit 48" };
        var plain = try std.process.spawn(io, .{ .cwd = .{ .path = project }, .argv = args, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        defer plain.kill(io);
        try finish(@src().line, io, &plain, "", "", 48);
    }
    var child = try std.process.spawn(io, .{
        .cwd = .{ .path = project },
        .argv = &.{ app, "--client", pid, "--script", "../enabled.js", "-o", "locked-title=true", "--", "cmd.exe", "/d", "/q" },
    });
    defer child.kill(io);
    try waitTitle(id, "trusted-ready");
    var reload = try std.process.spawn(io, .{ .argv = &.{ app, "reload", pid } });
    defer reload.kill(io);
    if (c.WaitForSingleObject(reload.id.?, 10000) != 0) return error.ReloadTimeout;
    const status = try reload.wait(io);
    if (status != .exited or status.exited != 0) return error.ReloadFailed;
    try waitTitle(id, "trusted-reloaded");
    child.kill(io);
    _ = try windows(id, 0);
}

fn checkClientDirectory(io: std.Io, a: std.mem.Allocator, exe: []const u8, id: u32, pid: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const name = try std.fmt.allocPrint(a, "client-cwd-{s}.js", .{pid});
    const path = try std.fs.path.join(a, &.{ ".zig-cache", name });
    const file = try cwd.createFile(io, path, .{ .exclusive = true });
    defer cwd.deleteFile(io, path) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io,
            \\termole.on('ready', () => {
            \\  termole.set('main.working-directory', '../tests');
            \\  const probe = 'cmd.exe /d /c "if exist hosted.zig (exit 42) else (exit 1)"';
            \\  termole.run(probe, first => {
            \\    if (first.code !== 42) throw Error('immediate directory');
            \\    termole.run(probe, second => {
            \\      if (second.code !== 42) throw Error('retained directory');
            \\      termole.set('main.working-directory', '.');
            \\      termole.run('cmd.exe /d /c "if exist ' + import.meta.filename.split('\\').pop() + ' (exit 43) else (exit 1)"', third => {
            \\        if (third.code !== 43) throw Error('client base changed');
            \\        termole.set('main.title', 'client-directory-ok');
            \\      });
            \\    });
            \\  });
            \\});
        );
    }
    var child = try std.process.spawn(io, .{
        .cwd = .{ .path = try cwd.realPathFileAlloc(io, ".zig-cache", a) },
        .argv = &.{ try cwd.realPathFileAlloc(io, exe, a), "--client", pid, "--script", name, "-o", "locked-title=true", "--", "cmd.exe", "/d", "/q" },
    });
    defer child.kill(io);
    try waitTitle(id, "client-directory-ok");
    child.kill(io);
    _ = try windows(id, 0);
}

fn waitTitle(pid: u32, comptime title: []const u8) !void {
    _ = try windowByTitle(pid, title);
}

// Observe two transitions from the target's own keyboard loop. A sent
// WM_NULL can overtake posted keys, and a pre-existing title proves nothing.
fn checkKeyQueue(pid: u32, hwnd: c.HWND, comptime restored: []const u8) !void {
    const empty = std.unicode.utf8ToUtf16LeStringLiteral("Find [0/0]    —  Termole");
    const original = std.unicode.utf8ToUtf16LeStringLiteral(restored);
    var owner: u32 = 0;
    const thread = c.GetWindowThreadProcessId(hwnd, &owner);
    if (thread == 0 or owner != pid) return error.WrongSearchWindow;
    for ([_]bool{ true, false }) |enter| {
        const expected: []const u16 = if (enter) empty else original;
        try reloadKey(hwnd, if (enter) c.VK_F5 else c.VK_ESCAPE);
        var title: [128]u16 = undefined;
        var actual: []const u16 = &.{};
        for (0..500) |step| {
            if (c.GetWindowThreadProcessId(hwnd, &owner) != thread or owner != pid) return error.SearchWindowReplaced;
            actual = title[0..@intCast(c.GetWindowTextW(hwnd, &title, title.len))];
            if (std.mem.eql(u16, actual, expected)) break;
            // A startup modal loop can consume a posted key before the main
            // keyboard handler sees it. Only empty search-start is idempotent.
            // Never repeat Escape or a shortcut with external side effects.
            if (enter and step == 25 and std.mem.eql(u16, actual, original) and c.IsWindowEnabled(hwnd) != 0) {
                try reloadKey(hwnd, c.VK_F5);
            }
            c.Sleep(20);
        } else {
            var bytes: [384]u8 = undefined;
            const n = std.unicode.utf16LeToUtf8(&bytes, actual) catch 0;
            std.debug.print("key queue pid={d} entering={} base='{s}' actual='{s}' enabled={}\n", .{ pid, enter, restored, bytes[0..n], c.IsWindowEnabled(hwnd) != 0 });
            return error.SearchTransitionTimeout;
        }
    }
}

fn expectResumed(pid: u32, hwnd: c.HWND, comptime phase: []const u8) !void {
    const resumed = windowByTitle(pid, "resumed-2") catch |err| {
        var title: [128]u16 = undefined;
        var bytes: [384]u8 = undefined;
        const n = c.GetWindowTextW(hwnd, &title, title.len);
        const len = std.unicode.utf16LeToUtf8(&bytes, title[0..@intCast(n)]) catch 0;
        std.debug.print("reload phase {s}, original window valid={}, title='{s}'\n", .{ phase, c.IsWindow(hwnd) != 0, bytes[0..len] });
        return err;
    };
    if (resumed != hwnd) return error.WrongReloadWindow;
}

fn windowByTitle(pid: u32, comptime title: []const u8) !c.HWND {
    for (0..500) |_| {
        var previous: c.HWND = null;
        while (c.FindWindowExW(null, previous, std.unicode.utf8ToUtf16LeStringLiteral("Termole.Zig"), std.unicode.utf8ToUtf16LeStringLiteral(title))) |hwnd| {
            previous = hwnd;
            var owner: u32 = 0;
            if (c.GetWindowThreadProcessId(hwnd, &owner) != 0 and owner == pid) return hwnd;
        }
        c.Sleep(20);
    }
    std.debug.print("Timed out waiting for test title {s} in process {d}\n", .{ title, pid });
    return error.SharedTitleTimeout;
}

fn inputProbe(io: std.Io, gate_name: [:0]const u16, slow: bool) !void {
    const input = c.GetStdHandle(c.STD_INPUT_HANDLE);
    if (c.SetConsoleMode(input, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0) return error.ConsoleMode;
    const out = std.Io.File.stdout();
    if (slow) {
        const gate = c.OpenEventW(c.SYNCHRONIZE, 0, gate_name.ptr) orelse return error.InputGate;
        defer _ = c.CloseHandle(gate);
        try out.writeStreamingAll(io, "slow-ready");
        if (c.WaitForSingleObject(gate, 20000) != 0) return error.InputGateTimeout;
    } else try out.writeStreamingAll(io, "fast-ready");
    var buf: [8192]u8 = undefined;
    const size: usize = if (slow) buf.len else 1;
    const rounds: usize = if (slow) 128 else 32;
    for (0..rounds) |i| {
        var offset: usize = 0;
        while (offset < size) {
            var n: u32 = 0;
            if (c.ReadFile(input, buf[offset..].ptr, @intCast(size - offset), &n, null) == 0 or n == 0) return error.InputRead;
            offset += n;
        }
        if (!std.mem.allEqual(u8, buf[0..size], @intCast('A' + i % 26))) return error.InputOrder;
        if (!slow) try out.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "\r\nack-{d}!", .{i + 1}));
    }
    c.ExitProcess(if (slow) 51 else 52);
}

fn concurrentInput(io: std.Io, a: std.mem.Allocator, exe: []const u8, pid: []const u8, self: []const u8, script: []const u8) !void {
    const name = try std.fmt.allocPrint(a, "Local\\Termole.Input.{s}", .{pid});
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
    const gate = c.CreateEventW(null, 1, 0, wide.ptr) orelse return error.InputGate;
    defer _ = c.CloseHandle(gate);
    if (c.GetLastError() == c.ERROR_ALREADY_EXISTS) return error.InputGateCollision;
    var slow = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "--script", script, "--", self, "--slow-input", name } });
    defer slow.kill(io);
    var fast = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "--script", script, "--", self, "--fast-input", name } });
    defer fast.kill(io);
    // The slow reader cannot drain a single byte until the other window
    // has completed every scripted request/response round trip.
    if (c.WaitForSingleObject(fast.id.?, 15000) != 0) return error.FastInputTimeout;
    const result = try fast.wait(io);
    if (result != .exited or result.exited != 52) return error.FastInputMismatch;
    if (c.WaitForSingleObject(slow.id.?, 0) != c.WAIT_TIMEOUT or c.SetEvent(gate) == 0) return error.InputGate;
    if (c.WaitForSingleObject(slow.id.?, 15000) != 0) return error.SlowInputTimeout;
    const drained = try slow.wait(io);
    if (drained != .exited or drained.exited != 51) return error.SlowInputMismatch;

    // Repeat without allowing a read. A normal window close must terminate
    // the blocked child and release this client before the gate times out.
    const server_id = try std.fmt.parseInt(u32, pid, 10);
    _ = try windows(server_id, 0);
    if (c.ResetEvent(gate) == 0) return error.InputGate;
    var blocked = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "--script", script, "--", self, "--slow-input", name } });
    defer blocked.kill(io);
    try waitTitle(server_id, "input-queued");
    if (c.PostMessageW(try windows(server_id, 1), c.WM_CLOSE, 0, 0) == 0 or
        c.WaitForSingleObject(blocked.id.?, 5000) != 0) return error.BlockedInputCloseTimeout;
    const closed = try blocked.wait(io);
    if (closed != .exited or closed.exited != 1) return error.BlockedInputCloseStatus;
}

fn inputTimeout() void {
    probeTimeout(8000);
}

// Each phase has its own blocking read and a separate deadline in the driver.
// A slow OSC 99 exchange must not consume the wheel or keyboard input budget.
fn keypadTimeout(progress: c.HANDLE) void {
    while (c.WaitForSingleObject(progress, 8000) == c.WAIT_OBJECT_0) {}
    c.ExitProcess(90);
}

fn probeTimeout(ms: u32) void {
    c.Sleep(ms);
    c.ExitProcess(90);
}

const Captures = struct {
    enabled: bool,
    failures: usize = 0,

    // Keep exercising the same live window after a failed screenshot.
    // The full suite still fails even if every byte-stream check succeeds.
    fn check(self: *Captures, hwnd: c.HWND, stage: []const u8, background: ?u32) void {
        if (!self.enabled) return;
        expectSixel(hwnd, background) catch |err| {
            self.failures += 1;
            std.debug.print("{s}: {s}\n", .{ stage, @errorName(err) });
        };
    }
};

fn expectSixel(hwnd: c.HWND, background: ?u32) !void {
    try @import("desktop_state").requireVisible();
    const previous = c.SetThreadDpiAwarenessContext(c.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.DpiAwareness;
    defer _ = c.SetThreadDpiAwarenessContext(previous);
    const dc = c.GetDC(hwnd) orelse return error.NoWindowDC;
    defer _ = c.ReleaseDC(hwnd, dc);
    const target = c.CreateCompatibleDC(dc) orelse return error.NoCaptureDC;
    defer _ = c.DeleteDC(target);
    const bitmap = c.CreateCompatibleBitmap(dc, 128, 64) orelse return error.NoBitmap;
    defer _ = c.DeleteObject(bitmap);
    const old = c.SelectObject(target, bitmap) orelse return error.SelectBitmap;
    defer _ = c.SelectObject(target, old);
    for (0..100) |_| {
        if (c.PrintWindow(hwnd, target, 3) == 0) return error.CaptureFailed;
        for (0..64) |row| {
            const y: i32 = @intCast(row);
            if (c.GetPixel(target, 40, y) != 0xff0000 or c.GetPixel(target, 90, y) != 0x0000ff) continue;
            // The image ends at x=100. Sample the default background on the same row.
            if (background) |expected| {
                const actual = c.GetPixel(target, 124, y);
                if (actual != expected) {
                    std.debug.print("DEC 5 background expected {x}, got {x}\n", .{ expected, actual });
                    return error.WrongReverseBackground;
                }
            }
            return;
        }
        c.Sleep(20);
    }
    std.debug.print("Sixel capture dpi={d} minimized={d} samples={x}/{x}\n", .{ c.GetDpiForWindow(hwnd), c.IsIconic(hwnd), c.GetPixel(target, 40, 5), c.GetPixel(target, 90, 5) });
    try @import("desktop_state").requireVisible();
    return error.MissingSixel;
}

// Run as a real console application behind the public terminal CLI.
// A blocked ReadFile cannot report progress itself. Preserve the stage and
// byte offset in the process status, without adding bytes to the VT stream.
const ProbeStage = enum(u8) {
    palette_bell = 1,
    shell_events,
    settings,
    ime,
    reload,
    initial_size,
    client_size,
    monitor_size,
    monitor_cells,
    resized,
    soft_reset,
    autowrap,
};
var mode_progress = std.atomic.Value(u32).init(0);

fn modeProgress(stage: ProbeStage, offset: usize) void {
    mode_progress.store(@as(u32, @backingInt(stage)) << 16 | @as(u16, @intCast(offset)), .monotonic);
}

fn modeTimeout(ms: u32) void {
    c.Sleep(ms);
    // 0x5aSSOOOO: SS is ProbeStage, OOOO is the next expected byte.
    c.ExitProcess(0x5a000000 | mode_progress.load(.monotonic));
}

fn checkModeStatus(io: std.Io, child: *Child) !void {
    var code: u32 = 0;
    if (c.GetExitCodeProcess(child.id.?, &code) == 0) return error.ModeStatusUnavailable;
    _ = try child.wait(io);
    if (code == 42) return;
    if (code >> 24 == 0x5a) {
        const stage = std.enums.fromInt(ProbeStage, (code >> 16) & 255);
        std.debug.print("ConPTY probe timeout in {s}, progress 0x{x:0>4}\n", .{ if (stage) |s| @tagName(s) else "startup", code & 65535 });
        return error.ModeProbeTimeout;
    }
    if (code >> 28 == 6) {
        const stage = std.enums.fromInt(ProbeStage, (code >> 24) & 15);
        std.debug.print("ConPTY mismatch in {s} at byte {d}: expected 0x{x:0>2}, received 0x{x:0>2}\n", .{
            if (stage) |s| @tagName(s) else "unknown",
            (code >> 16) & 255,
            (code >> 8) & 255,
            code & 255,
        });
    } else std.debug.print("ConPTY probe exited with 0x{x:0>8}\n", .{code});
    return error.ModeProbeMismatch;
}

fn expectModeReply(input: c.HANDLE, expected: []const u8, stage: ?ProbeStage, base: usize, failure: u32) void {
    var buf: [256]u8 = undefined;
    var offset: usize = 0;
    while (offset < expected.len) {
        if (stage) |progress| modeProgress(progress, base + offset);
        var count: u32 = 0;
        const size = @min(expected.len - offset, buf.len);
        if (c.ReadFile(input, &buf, @intCast(size), &count, null) == 0 or count == 0) c.ExitProcess(failure);
        for (buf[0..count], offset..) |byte, i| {
            const want = expected[i];
            if (byte != want) {
                const position = base + i;
                const tag: usize = if (stage != null and position <= 255)
                    (0x60 | @as(usize, @backingInt(stage.?))) << 24
                else
                    0;
                c.ExitProcess(@intCast(tag | position << 16 | @as(usize, want) << 8 | byte));
            }
        }
        offset += count;
    }
}

fn modeProbe(resize: bool) noreturn {
    if (c.SetConsoleOutputCP(65001) == 0) c.ExitProcess(124);
    const input = c.GetStdHandle(c.STD_INPUT_HANDLE);
    const output = c.GetStdHandle(c.STD_OUTPUT_HANDLE);
    if (c.SetConsoleMode(input, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0 or
        c.SetConsoleMode(output, c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) c.ExitProcess(91);
    // The resize probe also waits for minimize/restore and two config reloads.
    const watchdog = std.Thread.spawn(.{}, modeTimeout, .{@as(u32, if (resize) 45000 else 8000)}) catch c.ExitProcess(92);
    watchdog.detach();
    if (!resize) {
        const queries = "\x1b]4;5;#102030\x07\x1b[3#P\x1b]4;5;#ffffff\x07\x1b[#Q\x1b[#R\x1b]4;5;?\x07" ++
            "\x1b[?1;1S\x1b[?2;4S\x1b[?1042s\x1b[?1042l\x1b[?1042$p\x1b[?1042r\x1b[?1042$p\x07";
        const graphics = "\x1b[?2;3#Q\x1b]4;5;rgb:1010/2020/3030\x07\x1b[?1;0;1024S\x1b[?2;0;10000;10000S";
        const expected = graphics ++ "\x1b[?1042;2$y\x1b[?1042;1$ybell-ok";
        // Windows builds that answer DECRQM inside ConPTY report unknown.
        // The BEL event must still traverse the window and return exactly once.
        const intercepted = graphics ++ "\x1b[?1042;0$y\x1b[?1042;0$ybell-ok";
        var count: u32 = 0;
        if (c.WriteFile(output, queries.ptr, queries.len, &count, null) == 0 or count != queries.len) c.ExitProcess(93);
        var reply: [expected.len]u8 = undefined;
        var offset: usize = 0;
        while (offset < reply.len) {
            modeProgress(.palette_bell, offset);
            if (c.ReadFile(input, reply[offset..].ptr, @intCast(reply.len - offset), &count, null) == 0 or count == 0) c.ExitProcess(94);
            offset += count;
        }
        if (!std.mem.eql(u8, &reply, expected) and !std.mem.eql(u8, &reply, intercepted)) c.ExitProcess(95);
        if (c.SetConsoleMode(output, c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING | c.ENABLE_WRAP_AT_EOL_OUTPUT | c.DISABLE_NEWLINE_AUTO_RETURN) == 0) c.ExitProcess(117);
        const shell = "\x1b[11;1He\u{301}\x1b[2b:\x1b]66;w=3;AB\x07\x1b[2b!" ++
            "\x1b[8;44Hedge\x1b[10;1;10;4$z!\x1b[H" ++
            "\x1b[88;5;1;5;5$x\x1b[5;3;5;3$z\x1b[5;1;5;5;1;6;1;1$v\x1b[6;1;6;2;1;7$r\x1b[6;1;6;2;7$t" ++
            "\x1b]66;w=5;VT\x07ok\r\n\x1b]2;probe-title\x07\x1b[22;2t\x1b]2;nested\x07\x1b[23;2t\x1b]7;file:///D:/demo\x07" ++
            "\x1b]133;A\x07> \x1b]133;B\x07echo hi\r\n\x1b]133;C;cmdline_url=echo%20hi\x07hi\r\n\x1b]133;D;7\x07";
        if (c.WriteFile(output, shell.ptr, shell.len, &count, null) == 0 or count != shell.len) c.ExitProcess(119);
        expectModeReply(input, "ABC:echo hiD:7:null:probe-title:file:///D:/demo", .shell_events, 0, 120);
        const settings = "\x1b[2;6r\x1b[1;31m\x1b[5 q\x1bP$qr\x1b\\\x1bP$qm\x1b\\\x1bP$q q\x1b\\\x1bP$qz\x1b\\\x1bP+q544e;6162637879;436f;5846;6277;7061697273;6e656c;6e616d65\x1b\\" ++
            "\x1b[>11u\x1b[?u\x1b[<u\x1b[?u\x1b[>4;2m\x1b[>0m\x1b[?4m\x1b[>4n\x1b[?4m\x1b[>q";
        const reports = "\x1bP1$r2;6r\x1b\\\x1bP1$r0;1;31m\x1b\\\x1bP1$r5 q\x1b\\\x1bP0$r\x1b\\\x1bP1+r544e=787465726D\x1b\\\x1bP0+r6162637879\x1b\\\x1bP1+r436f=323536\x1b\\\x1bP1+r5846\x1b\\\x1bP1+r6277\x1b\\\x1bP1+r7061697273=3635353336\x1b\\\x1bP1+r6e656c=1B45\x1b\\\x1bP1+r6e616d65=787465726D\x1b\\";
        if (c.WriteFile(output, settings.ptr, settings.len, &count, null) == 0 or count != settings.len) c.ExitProcess(112);
        const modes = "\x1b[?11u\x1b[?0u\x1b[>4;2m\x1b[>4;1m\x1bP>|Termole(" ++ @import("metadata").version ++ ")\x1b\\";
        expectModeReply(input, reports ++ modes, .settings, 0, 113);
        const devices = "\x1b[3;7H\x1b[5n\x1b[6n\x1b[>c\x1b[=c\x1b[?u" ++
            "\x1b[3g\x1b[6G\x1bH\x1b[12G\x1bH\r\x1b[9I\x1b[6n\x1b[9Z\x1b[6n" ++
            "\x1b[?47h\x1b[?47s\x1b[?47l\x1b[?1047r\x1b[?1049$p\x1b[?1047l\x1b[3;6H\x1b[?1048r\x1b[H\x1b8\x1b[6n";
        if (c.WriteFile(output, devices.ptr, devices.len, &count, null) == 0 or count != devices.len) c.ExitProcess(126);
        expectModeReply(input, "\x1b[0n\x1b[3;7R\x1b[>1;" ++ @import("metadata").firmware ++ ";0c\x1bP!|5445524d\x1b\\\x1b[?0u\x1b[3;12R\x1b[3;6R\x1b[?1049;1$y\x1b[3;6R", .settings, reports.len + modes.len, 127);
        const ime = "\x1b[?737769s\x1b[?737769l\x1b[?737769$p\x1b[?737769r\x1b[?737769$p\x1b[?u";
        if (c.WriteFile(output, ime.ptr, ime.len, &count, null) == 0 or count != ime.len) c.ExitProcess(115);
        expectModeReply(input, "\x1b[?737769;2$y\x1b[?737769;1$y\x1b[?0u", .ime, 0, 116);
        const reset = "\x1b[>4;2m\x1b[>11u\x1b[?737769l\x1b[?45l\x1b[?45$p\x1b[!p\x1b[?4m\x1b[?u\x1b[?737769$p\x1b[?45$p\x1b[?1035$p\x1b]4;5;?\x07";
        if (c.WriteFile(output, reset.ptr, reset.len, &count, null) == 0 or count != reset.len) c.ExitProcess(124);
        expectModeReply(input, "\x1b[?45;2$y\x1b[>4;1m\x1b[?0u\x1b[?737769;1$y\x1b[?45;1$y\x1b[?1035;1$y\x1b]4;5;rgb:1010/2020/3030\x07", .soft_reset, 0, 125);
        // The mode probe uses a 47-column window. Setting DECAWM cancels
        // pending wrap, so X replaces A and only Y reaches the next line.
        const edge = "\x1b[1;47HA\x1b[?7hXY\x1b[6n";
        if (c.WriteFile(output, edge.ptr, edge.len, &count, null) == 0 or count != edge.len) c.ExitProcess(128);
        expectModeReply(input, "\x1b[2;2R", .autowrap, 0, 129);
    }
    var written: u32 = 0;
    if (resize) {
        const ready = "\x1b]2;visibility-ready\x07";
        if (c.WriteFile(output, ready.ptr, ready.len, &written, null) == 0) c.ExitProcess(107);
        const probes = [_]struct { []const u8, []const u8 }{
            .{ "\x1b[?998n\x1b[?2033h", "\x1b[?999;1n\x1b[?999;1n" },
            .{ "\x1b]2;visibility-minimize\x07", "\x1b[?999;2n" },
            .{ "\x1b[11t", "\x1b[2t" },
            .{ "\x1b]2;visibility-restore\x07", "\x1b[?999;1n" },
            .{ "\x1b[11t\x1b[13;2t", "\x1b[1t\x1b[3;0;0t" },
            .{ "\x1b[?996n\x1b[?2031h", "\x1b[?997;2n" },
            .{ "\x1b[1;1H👩‍💻A\x1b]133;D;0\x07", "old1:0A" },
            .{ "\x1b]2;theme-reload-ready\x07", "v" },
            .{ "\x1b[2;1H👩‍💻B\x1b]133;D\x07", "old2:nullAB" },
            .{ "\x1b[?996n", "\x1b[?997;2n" },
            .{ "\x1b]2;theme-retry-ready\x07", "\x1b[?997;1n" },
            .{ "\x1b[3;1H👩‍💻C\x1b[4;1H\x1b]66;w=0;👩‍💻\x07D\x1b]133;D;42\x07", "new1:42ABCD" },
            .{ "\x1b]2;theme-toggle-ready\x07", "\x1b[?997;2n" },
            .{ "\x1b]4;255;#224466\x07\x1b]4;255;?\x07", "\x1b]4;255;rgb:2222/4444/6666\x07" },
            .{ "\x1b]10;#aabbcc\x07\x1b]10;?\x07", "\x1b]10;rgb:aaaa/bbbb/cccc\x07" },
            .{ "\x1b]11;#112233\x07\x1b]11;?\x07", "\x1b]11;rgb:1111/2222/3333\x07" },
            .{ "\x1b]11;[50]#804020\x07\x1b]11;?\x07", "\x1b]11;rgb:8080/4040/2020\x07" },
            .{ "\x1b]11;rgba:24/68/ac/8000\x07\x1b]11;?\x07", "\x1b]11;rgb:2424/6868/acac\x07" },
            .{ "\x1b]12;#ddeeff\x07\x1b]12;?\x07", "\x1b]12;rgb:dddd/eeee/ffff\x07" },
            .{ "\x1b]17;#114477\x07\x1b]17;?\x07", "\x1b]17;rgb:1111/4444/7777\x07" },
            .{ "\x1b]19;#aaccee\x07\x1b]19;?\x07", "\x1b]19;rgb:aaaa/cccc/eeee\x07" },
        };
        for (probes, 0..) |probe, index| {
            modeProgress(.reload, index << 8);
            const request, const expected = probe;
            var byte: u8 = 0;
            if (index == 0) {
                if (c.ReadFile(input, &byte, 1, &written, null) == 0 or byte != 'v') c.ExitProcess(109);
            }
            if (c.WriteFile(output, request.ptr, @intCast(request.len), &written, null) == 0) c.ExitProcess(110);
            for (expected, 0..) |want, offset| {
                modeProgress(.reload, index << 8 | offset);
                if (c.ReadFile(input, &byte, 1, &written, null) == 0 or written != 1) c.ExitProcess(111);
                if (byte != want) c.ExitProcess(@intCast(index << 24 | offset << 16 | @as(usize, want) << 8 | byte));
            }
        }
    }
    const enable = "\x1b[?2048h";
    if (c.WriteFile(output, enable.ptr, enable.len, &written, null) == 0 or written != enable.len) c.ExitProcess(96);
    const first = readReport(input, "\x1b[48;", 4, .initial_size);
    if (first[0] != 13 or first[1] != 47 or first[2] % 13 != 0 or first[3] % 47 != 0) c.ExitProcess(102);
    const queries = "\x1b[14;2t\x1b[15t\x1b[19t";
    if (c.WriteFile(output, queries.ptr, queries.len, &written, null) == 0 or written != queries.len) c.ExitProcess(121);
    const client = readReport(input, "\x1b[4;", 2, .client_size);
    const monitor = readReport(input, "\x1b[5;", 2, .monitor_size);
    const cells = readReport(input, "\x1b[9;", 2, .monitor_cells);
    if (client[0] <= first[2] or client[1] <= first[3]) c.ExitProcess(122);
    if (cells[0] != monitor[0] / (first[2] / 13) or cells[1] != monitor[1] / (first[3] / 47)) c.ExitProcess(123);
    if (resize) {
        const ready = "\x1b]2;size-probe-ready\x07";
        if (c.WriteFile(output, ready.ptr, ready.len, &written, null) == 0) c.ExitProcess(104);
        const second = readReport(input, "\x1b[48;", 4, .resized);
        if (second[0] == 13 and second[1] == 47) c.ExitProcess(105);
        if (second[2] != second[0] * (first[2] / 13) or second[3] != second[1] * (first[3] / 47)) c.ExitProcess(106);
        var info: c.CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (c.GetConsoleScreenBufferInfo(output, &info) == 0 or info.dwSize.X != second[1] or info.dwSize.Y != second[0]) c.ExitProcess(107);
    }
    c.ExitProcess(42);
}

fn readReport(input: c.HANDLE, comptime prefix: []const u8, comptime n: usize, stage: ProbeStage) [n]u32 {
    var count: u32 = 0;
    var report: [64]u8 = undefined;
    for (&report, 0..) |*byte, i| {
        modeProgress(stage, i);
        if (c.ReadFile(input, byte, 1, &count, null) == 0 or count != 1) c.ExitProcess(97);
        if (byte.* != 't') continue;
        if (!std.mem.startsWith(u8, report[0..i], prefix)) c.ExitProcess(98);
        var fields = std.mem.splitScalar(u8, report[prefix.len..i], ';');
        var values: [n]u32 = undefined;
        for (&values) |*value| {
            value.* = std.fmt.parseInt(u32, fields.next() orelse c.ExitProcess(100), 10) catch c.ExitProcess(101);
            if (value.* == 0 or value.* > 65535) c.ExitProcess(99);
        }
        if (fields.next() != null) c.ExitProcess(102);
        return values;
    }
    c.ExitProcess(103);
}

fn checkSpawnKeys(io: std.Io, a: std.mem.Allocator, exe: []const u8, self: []const u8, pid: []const u8, server: u32) !void {
    const probe = try std.Io.Dir.cwd().realPathFileAlloc(io, self, a);
    const shell = try std.fmt.allocPrint(a, "shell=\"{s}\" --spawn-child", .{probe});
    const report = try std.Io.Dir.cwd().realPathFileAlloc(io, "tests", a);
    std.mem.replaceScalar(u8, report, '\\', '/');
    for ([_]bool{ false, true }) |hosted| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.append(a, exe);
        if (hosted) try argv.appendSlice(a, &.{ "--client", pid });
        try argv.appendSlice(a, &.{ "-D", "src", "-o", shell, "-o", "key-bindings.spawn-terminal=F6", "-o", "key-bindings.quit=F8", "--", probe, "--spawn-source", if (hosted) report else "-" });
        var source = try std.process.spawn(io, .{ .argv = argv.items });
        defer source.kill(io);
        const owner = if (hosted) server else c.GetProcessId(source.id.?);
        const parent = try windowByTitle(owner, "spawn-source-ready");
        try reloadKey(parent, c.VK_F6);
        const title = if (hosted) std.unicode.utf8ToUtf16LeStringLiteral("spawn-tests") else std.unicode.utf8ToUtf16LeStringLiteral("spawn-src");
        const child = for (0..500) |_| {
            if (c.FindWindowExW(null, null, std.unicode.utf8ToUtf16LeStringLiteral("Termole.Zig"), title)) |hwnd| break hwnd;
            c.Sleep(20);
        } else return error.SpawnWindowTimeout;
        errdefer _ = c.PostMessageW(child, c.WM_CLOSE, 0, 0);
        var child_owner: u32 = 0;
        if (child == parent or c.GetWindowThreadProcessId(child, &child_owner) == 0 or (child_owner == owner) != hosted)
            return error.SpawnWindowOwner;
        try reloadKey(child, c.VK_F8);
        _ = try windows(child_owner, if (hosted) 1 else 0);
        if (try windowByTitle(owner, "spawn-source-ready") != parent or c.WaitForSingleObject(source.id.?, 0) != c.WAIT_TIMEOUT)
            return error.SpawnParentClosed;
        try reloadKey(parent, c.VK_F8);
        if (c.WaitForSingleObject(source.id.?, 10000) != 0) return error.CloseTimeout;
        _ = try source.wait(io);
        _ = try windows(owner, 0);
    }
}

fn checkWindowKeys(hwnd: c.HWND) !void {
    const Mode = enum { normal, maximized, fullscreen, minimized };
    var original: c.RECT = undefined;
    var monitor = c.MONITORINFO{ .cbSize = @sizeOf(c.MONITORINFO) };
    if (c.GetWindowRect(hwnd, &original) == 0 or
        c.GetMonitorInfoW(c.MonitorFromWindow(hwnd, c.MONITOR_DEFAULTTONEAREST), &monitor) == 0)
        return error.WindowGeometry;
    for ([_]struct { u32, Mode }{
        .{ c.VK_F6, .maximized },
        .{ c.VK_F7, .fullscreen },
        .{ c.VK_F7, .maximized },
        .{ c.VK_F6, .normal },
        .{ c.VK_F7, .fullscreen },
        .{ c.VK_F6, .maximized },
        .{ c.VK_F6, .normal },
        .{ c.VK_F9, .minimized },
        .{ 0, .normal },
    }, 0..) |step, index| {
        if (step[0] == 0) {
            _ = c.SendMessageW(hwnd, c.WM_SYSCOMMAND, c.SC_RESTORE, 0);
        } else try reloadKey(hwnd, step[0]);
        for (0..250) |_| {
            var bounds: c.RECT = undefined;
            if (c.GetWindowRect(hwnd, &bounds) == 0) return error.WindowGeometry;
            const framed = c.GetWindowLongW(hwnd, c.GWL_STYLE) & c.WS_SYSMENU != 0;
            const matches = switch (step[1]) {
                .normal => framed and c.IsIconic(hwnd) == 0 and c.IsZoomed(hwnd) == 0 and std.meta.eql(bounds, original),
                .maximized => framed and c.IsZoomed(hwnd) != 0,
                .fullscreen => !framed and std.meta.eql(bounds, monitor.rcMonitor),
                .minimized => c.IsIconic(hwnd) != 0,
            };
            if (matches) break;
            c.Sleep(20);
        } else {
            var bounds: c.RECT = undefined;
            _ = c.GetWindowRect(hwnd, &bounds);
            std.debug.print("step {d} key {d} expected {s} style={x} rect={any} monitor={any}\n", .{ index, step[0], @tagName(step[1]), c.GetWindowLongW(hwnd, c.GWL_STYLE), bounds, monitor.rcMonitor });
            return error.WindowKeyTimeout;
        }
    }
}

fn checkLaunchGeometry(io: std.Io, a: std.mem.Allocator, exe: []const u8, pid: []const u8, server: u32) !void {
    const previous = c.SetThreadDpiAwarenessContext(c.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.DpiAwareness;
    defer _ = c.SetThreadDpiAwarenessContext(previous);
    const dir = std.Io.Dir.cwd();
    const path = try std.fmt.allocPrint(a, ".zig-cache/geometry-{s}.toml", .{pid});
    const file = try dir.createFile(io, path, .{ .exclusive = true });
    defer dir.deleteFile(io, path) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io, "[main]\ninitial-window-size-pixels='643x359'\ninitial-window-mode='windowed'\n" ++
            "[key-bindings]\nsearch-start='F5'\nminimize='F9'\nmaximize='F6'\nfullscreen='F7'\nquit='F8'\n");
    }
    const config = try dir.realPathFileAlloc(io, path, a);
    const Mode = enum { normal, maximized, fullscreen };
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    for ([_]bool{ false, true }) |hosted| for ([_]bool{ false, true }) |pipe| {
        for ([_]Mode{ .normal, .maximized, .fullscreen }) |mode| {
            argv.clearRetainingCapacity();
            try argv.append(a, exe);
            if (hosted) try argv.appendSlice(a, &.{ "--client", pid });
            try argv.appendSlice(a, &.{ "-c", config, "-T", "geometry-probe", "-o", "locked-title=true" });
            // Opposite switches must leave the last requested mode in effect.
            switch (mode) {
                .normal => {},
                .maximized => try argv.appendSlice(a, &.{ "-w", "671x373", "-F", "--maximized" }),
                .fullscreen => try argv.appendSlice(a, &.{ "--window-size-pixels=671x373", "-m", "--fullscreen" }),
            }
            if (pipe) try argv.append(a, "--pipe");
            try argv.appendSlice(a, &.{ "--", "cmd.exe", "/d", "/q" });
            var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
            defer child.kill(io);
            const owner = if (hosted) server else c.GetProcessId(child.id.?);
            const hwnd = try windows(owner, 1);
            if (try windowByTitle(owner, "geometry-probe") != hwnd) return error.LaunchTitle;
            const dpi = c.GetDpiForWindow(hwnd);
            if (dpi == 0) return error.DpiAwareness;
            if ((c.IsZoomed(hwnd) != 0) != (mode == .maximized)) return error.LaunchMaximized;
            switch (mode) {
                .normal => {},
                .maximized => _ = c.SendMessageW(hwnd, c.WM_SYSCOMMAND, c.SC_RESTORE, 0),
                .fullscreen => {
                    var monitor = c.MONITORINFO{ .cbSize = @sizeOf(c.MONITORINFO) };
                    var bounds: c.RECT = undefined;
                    if (c.GetMonitorInfoW(c.MonitorFromWindow(hwnd, c.MONITOR_DEFAULTTONEAREST), &monitor) == 0 or
                        c.GetWindowRect(hwnd, &bounds) == 0 or !std.meta.eql(bounds, monitor.rcMonitor) or
                        c.GetWindowLongW(hwnd, c.GWL_STYLE) & c.WS_SYSMENU != 0) return error.LaunchFullscreen;
                    _ = c.SendMessageW(hwnd, c.WM_SYSCOMMAND, 0x130, 0);
                },
            }
            const width = c.MulDiv(if (mode == .normal) 643 else 671, @intCast(dpi), 96);
            const height = c.MulDiv(if (mode == .normal) 359 else 373, @intCast(dpi), 96);
            var client: c.RECT = undefined;
            if (c.GetClientRect(hwnd, &client) == 0) return error.WindowGeometry;
            if (c.IsZoomed(hwnd) != 0 or client.right != width or client.bottom != height) {
                std.debug.print("launch {s} hosted={} pipe={} dpi={d} expected={d}x{d} client={d}x{d}\n", .{ @tagName(mode), hosted, pipe, dpi, width, height, client.right, client.bottom });
                return error.LaunchPixels;
            }
            if (mode == .normal) {
                // A visible HWND alone doesn't prove the keyboard loop is ready.
                // Wait for a reversible round trip before the first toggle.
                try checkKeyQueue(owner, hwnd, "geometry-probe");
                try checkWindowKeys(hwnd);
                try reloadKey(hwnd, c.VK_F8);
            } else if (c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0) == 0) return error.CloseTimeout;
            if (c.WaitForSingleObject(child.id.?, 10000) != 0) return error.CloseTimeout;
            _ = try child.wait(io);
            _ = try windows(owner, 0);
        }
    };
}

// Read the process handle directly so a test runner's exit-code type cannot
// truncate high bits or reinterpret STILL_ACTIVE after the process signals.
fn checkExitCodes(io: std.Io, exe: []const u8, self: []const u8, pid: []const u8) !void {
    for ([_]bool{ false, true }) |hosted| {
        for ([_]bool{ false, true }) |pipe| for ([_]bool{ false, true }) |custom| {
            const status: u32 = if (pipe) 0x81234567 else if (hosted) 259 else 0;
            var buf: [16]u8 = undefined;
            const value = try std.fmt.bufPrint(&buf, "{d}", .{status});
            var argv: [15][]const u8 = undefined;
            var count: usize = 1;
            argv[0] = exe;
            if (hosted) {
                argv[count..][0..2].* = .{ "--client", pid };
                count += 2;
            }
            if (custom) {
                argv[count..][0..4].* = .{ "-D", "tests", "-W", "55x12" };
                count += 4;
            }
            if (pipe) {
                argv[count..][0..2].* = .{ "--pipe", "--stderr" };
                count += 2;
            }
            argv[count..][0..5].* = .{ "--", self, "--exit-probe", value, if (pipe) "pipes" else "console" };
            count += 5;
            if (custom) {
                argv[count] = "custom";
                count += 1;
            }
            var child = try std.process.spawn(io, .{ .argv = argv[0..count], .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
            defer child.kill(io);
            if (c.WaitForSingleObject(child.id.?, 10000) != c.WAIT_OBJECT_0) return error.ExitProbeTimeout;
            var actual: u32 = 0;
            if (c.GetExitCodeProcess(child.id.?, &actual) == 0 or actual != status) return error.ExitProbeStatus;
            if (pipe) {
                try expectStream(@src().line, io, child.stdout.?, "\xff\x00\x80");
                try expectStream(@src().line, io, child.stderr.?, "diagnostic");
            }
            _ = try child.wait(io);
        };
    }
}

const byte_range = blk: {
    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i);
    break :blk bytes;
};

// The caller's streams and the interactive console must remain independent.
const eof_marker = "~Termole-EOF~";

fn postEofMarker(hwnd: c.HWND) !void {
    for (eof_marker) |byte| {
        if (c.PostMessageW(hwnd, c.WM_CHAR, byte, 1) == 0) return error.PostEofMarker;
    }
}

// CONIN$ remains open after the redirected stdin pipe reaches EOF. An
// empty successful console read supplies no protocol byte. The probe's
// watchdog still bounds the wait, and errors and unexpected bytes fail.
fn eofConsoleByte(keyboard: c.HANDLE) u8 {
    var byte: [1]u8 = undefined;
    var count: u32 = 0;
    while (true) {
        if (c.ReadFile(keyboard, &byte, 1, &count, null) == 0)
            c.ExitProcess(0x5d000000 | (c.GetLastError() & 0xffffff));
        if (count == 1) return byte[0];
        c.Sleep(1);
    }
}

fn eofProbe(io: std.Io, redirect: bool) !void {
    // The redirected case includes three reloads and four title handshakes.
    // The parent still enforces a separate timeout on every operation.
    const watchdog = try std.Thread.spawn(.{}, probeTimeout, .{@as(u32, if (redirect) 75000 else 15000)});
    watchdog.detach();
    const input = std.Io.File.stdin();
    const output = std.Io.File.stdout();
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) n += try input.readStreaming(io, &.{buf[n..]});
    try output.writeStreamingAll(io, &buf);
    if (redirect) try std.Io.File.stderr().writeStreamingAll(io, "\x00diag\xff");
    if (input.readStreaming(io, &.{buf[0..1]})) |_| return error.UnexpectedInput else |err| if (err != error.EndOfStream) return err;
    const share = c.FILE_SHARE_READ | c.FILE_SHARE_WRITE;
    const keyboard = c.CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONIN$"), 0xc0000000, share, null, c.OPEN_EXISTING, 0, null);
    if (keyboard == c.INVALID_HANDLE_VALUE) return error.NoKeyboard;
    defer _ = c.CloseHandle(keyboard);
    const display = if (redirect) c.CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$"), 0xc0000000, share, null, c.OPEN_EXISTING, 0, null) else c.GetStdHandle(c.STD_ERROR_HANDLE);
    if (display == c.INVALID_HANDLE_VALUE) return error.NoDisplay;
    defer if (redirect) {
        _ = c.CloseHandle(display);
    };
    if (c.SetConsoleMode(keyboard, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0 or c.SetConsoleMode(display, c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
    var initial: c.CONSOLE_SCREEN_BUFFER_INFO = undefined;
    if (c.GetConsoleScreenBufferInfo(display, &initial) == 0) return error.ConsoleSize;
    // Only input after the ready title belongs to this interaction. Drop
    // console events queued while the window was first being shown.
    if (c.FlushConsoleInputBuffer(keyboard) == 0) return error.FlushKeyboard;
    // A console flush cannot drain WM_CHAR messages or writes in transit.
    // Fence the same HWND -> ConPTY path before checking any protocol bytes.
    const gate = "\x1b]2;pipe-input-gate\x07";
    var size: u32 = 0;
    if (c.WriteFile(display, gate, gate.len, &size, null) == 0 or size != gate.len) return error.PromptFailed;
    var matched: usize = 0;
    for (0..buf.len + eof_marker.len) |_| {
        buf[0] = eofConsoleByte(keyboard);
        matched = if (buf[0] == eof_marker[matched]) matched + 1 else @intFromBool(buf[0] == eof_marker[0]);
        if (matched == eof_marker.len) break;
    } else return error.MissingEofMarker;
    const prompt = "\x1b[?25l\x1b[H\x1bP7;1q#1;2;100;0;0!100~$#2;2;0;0;100!50~\x1b\\\x1b[3;1HRELOAD-MARK\x1bP+q5846\x1b\\";
    if (c.WriteFile(display, prompt, prompt.len, &size, null) == 0 or size != prompt.len) return error.PromptFailed;
    // ConPTY may forward titles ahead of the preceding Sixel and text.
    expectModeReply(keyboard, "\x1bP1+r5846\x1b\\", null, 0, 96);
    const ready = "\x1b]2;pipe-after-eof\x07";
    if (c.WriteFile(display, ready, ready.len, &size, null) == 0 or size != ready.len) c.ExitProcess(97);
    // In terminal mode stderr goes to the window, so expose the failure
    // stage through the process status as well.
    buf[0] = eofConsoleByte(keyboard);
    if (buf[0] != 'k') c.ExitProcess(0x5c00 | @as(u32, buf[0]));
    const cols: i16 = if (redirect) 64 else 80;
    const rows: i16 = if (redirect) 14 else 24;
    var current: c.CONSOLE_SCREEN_BUFFER_INFO = undefined;
    if (c.GetConsoleScreenBufferInfo(display, &current) == 0) c.ExitProcess(93);
    if (initial.dwSize.X != cols or initial.dwSize.Y != rows) c.ExitProcess(94);
    if (!std.meta.eql(initial.dwSize, current.dwSize)) c.ExitProcess(95);
    try output.writeStreamingAll(io, "\xffk\x00");
    c.ExitProcess(52);
}

const ReloadPhase = enum(u2) { prepare, commit_reset, commit, cancel };

fn stageReload(hwnd: c.HWND, pid: u32, phase: ReloadPhase) !void {
    try expectStage(hwnd, pid, phase, 4);
}

fn expectStage(hwnd: c.HWND, pid: u32, phase: ReloadPhase, expected: usize) !void {
    const request = (@as(isize, c.GetCurrentProcessId()) << 2) | @backingInt(phase);
    var result: usize = 0;
    if (c.SendMessageTimeoutW(hwnd, c.WM_APP + 2, pid, request, c.SMTO_ABORTIFHUNG | c.SMTO_ERRORONEXIT, 5000, &result) == 0 or result != expected)
        return error.StageReload;
}

fn isolateProbeInput(hwnd: c.HWND) !void {
    // Keep physical desktop input out of scripted key sequences. Explicit
    // PostMessage traffic still reaches the normal terminal message loop.
    _ = c.EnableWindow(hwnd, 0);
    if (c.IsWindowEnabled(hwnd) != 0) return error.ProbeInputIsolation;
}

fn reloadKey(hwnd: c.HWND, key: u32) !void {
    // PostMessage supplies a key, not a keyboard-state snapshot. Do not
    // turn a bare test shortcut into a modified one on an active desktop.
    for (0..250) |_| {
        if (c.GetAsyncKeyState(c.VK_CONTROL) >= 0 and c.GetAsyncKeyState(c.VK_SHIFT) >= 0 and
            c.GetAsyncKeyState(c.VK_MENU) >= 0 and c.GetAsyncKeyState(c.VK_LWIN) >= 0 and
            c.GetAsyncKeyState(c.VK_RWIN) >= 0) break;
        c.Sleep(20);
    } else return error.ModifierHeld;
    const layout = c.GetKeyboardLayout(c.GetWindowThreadProcessId(hwnd, null));
    const scan: isize = @intCast(c.MapVirtualKeyExW(key, c.MAPVK_VK_TO_VSC, layout) & 0xff);
    const bits = (scan << 16) | 1;
    if (c.PostMessageW(hwnd, c.WM_KEYDOWN, key, bits) == 0 or c.PostMessageW(hwnd, c.WM_KEYUP, key, bits | 0xc0000000) == 0) return error.ReloadKey;
}

fn waitPipeTitle(hwnd: c.HWND, process: c.HANDLE, hosted: bool, redirect: bool, comptime title: []const u8) !void {
    const expected = std.unicode.utf8ToUtf16LeStringLiteral(title);
    var text: [128]u16 = undefined;
    var stage: []const u16 = &.{};
    errdefer {
        var code: u32 = 0;
        // Window teardown may precede the probe's diagnostic exit code.
        // Wait only on failure, without extending the title deadline.
        if (c.IsWindow(hwnd) == 0) _ = c.WaitForSingleObject(process, 2000);
        _ = c.GetExitCodeProcess(process, &code);
        std.debug.print("Pipe hosted={} redirect={} expected={s} last={f} exit=0x{x} window={}\n", .{
            hosted, redirect, title, std.unicode.fmtUtf16Le(stage), code, c.IsWindow(hwnd) != 0,
        });
    }
    // The client may exit while its shared Server stays alive. Watch the
    // client handle and the original HWND, not all windows of the Server.
    for (0..500) |_| {
        const len: usize = @intCast(c.GetWindowTextW(hwnd, &text, text.len));
        stage = text[0..len];
        if (std.mem.eql(u16, stage, expected)) return;
        switch (c.WaitForSingleObject(process, 20)) {
            0 => return error.PipeExitedBeforeTitle,
            c.WAIT_TIMEOUT => {},
            else => return error.PipeWaitFailed,
        }
        if (c.IsWindow(hwnd) == 0) return error.PipeWindowClosed;
    }
    return error.SharedTitleTimeout;
}

fn checkPipeEof(io: std.Io, a: std.mem.Allocator, exe: []const u8, self: []const u8, pid: []const u8, server_id: u32, captures: *Captures) !void {
    const dir = std.Io.Dir.cwd();
    const script = try std.fmt.allocPrint(a, ".zig-cache/pipe-reload-{s}.js", .{pid});
    const fixture = try dir.createFile(io, script, .{ .exclusive = true });
    fixture.close(io);
    defer dir.deleteFile(io, script) catch {};
    for ([_]bool{ false, true }) |hosted| {
        for ([_]bool{ false, true }) |redirect| {
            var argv: [15][]const u8 = undefined;
            argv[0] = exe;
            var n: usize = 1;
            if (hosted) {
                argv[n..][0..2].* = .{ "--client", pid };
                n += 2;
            }
            if (redirect) {
                try dir.writeFile(io, .{ .sub_path = script, .data =
                    \\termole.set("main.initial-window-size-chars", "72x18");
                    \\setInterval(() => {
                    \\  if (termole.sharedGet("test/pipe-replaced")) termole.send("x");
                    \\}, 10);
                    \\termole.on("reload", () => termole.send("x"));
                    \\termole.bind("F8", () => {
                    \\  termole.set("main.locked-title", true);
                    \\  termole.set("main.title", "old-realm-key");
                    \\  setTimeout(() => termole.set("main.title", "old-realm-live"), 10);
                    \\});
                });
                argv[n..][0..6].* = .{ "--script", script, "-o", "key-bindings.reload-config=F6", "-W", "64x14" };
                n += 6;
            }
            argv[n] = "--pipe";
            n += 1;
            if (redirect) {
                argv[n] = "--stderr";
                n += 1;
            }
            argv[n..][0..4].* = .{ "--", self, "--eof-probe", if (redirect) "redirect" else "terminal" };
            var child = try std.process.spawn(io, .{ .argv = argv[0 .. n + 4], .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
            defer child.kill(io);
            const owner = if (hosted) server_id else c.GetProcessId(child.id.?);
            errdefer if (child.id) |process| {
                var code: u32 = 0;
                if (c.GetExitCodeProcess(process, &code) != 0)
                    std.debug.print("Pipe probe hosted={} redirect={} exit=0x{x}\n", .{ hosted, redirect, code });
            };
            // Keep the child blocked on its very first read until input is
            // isolated, including during the binary round trip before EOF.
            const hwnd = try windows(owner, 1);
            try isolateProbeInput(hwnd);
            try child.stdin.?.writeStreamingAll(io, &byte_range);
            try expectLivePrefix(@src().line, io, child.stdout.?, &byte_range);
            if (redirect) try expectLivePrefix(@src().line, io, child.stderr.?, "\x00diag\xff");
            if (c.IsWindowEnabled(hwnd) != 0) return error.ProbeInputIsolation;
            child.stdin.?.close(io);
            child.stdin = null;
            try waitPipeTitle(hwnd, child.id.?, hosted, redirect, "pipe-input-gate");
            try postEofMarker(hwnd);
            try waitPipeTitle(hwnd, child.id.?, hosted, redirect, "pipe-after-eof");
            captures.check(hwnd, if (hosted) "hosted EOF" else "standalone EOF", null);
            if (redirect) {
                try dir.writeFile(io, .{ .sub_path = script, .data = "throw Error('rejected pipe');" });
                try expectRejectedReload(io, exe, try std.fmt.allocPrint(a, "{d}", .{owner}));
                try expectLivePrefix(@src().line, io, child.stderr.?, "termole: reload failed (ScriptEvaluation: rejected pipe)\n");
                try reloadKey(hwnd, c.VK_F8);
                try waitPipeTitle(hwnd, child.id.?, hosted, redirect, "old-realm-live");
                try dir.writeFile(io, .{ .sub_path = script, .data =
                    \\termole.set("main.locked-title", true);
                    \\let reloads = 0;
                    \\setInterval(() => {
                    \\  if (termole.sharedGet("test/pipe-replaced")) termole.send("x");
                    \\}, 10);
                    \\termole.on("reload", () => {
                    \\  if (++reloads > 1) termole.send("x");
                    \\  if (termole.text("visible").includes("RELOAD-MARK")) termole.set("main.title", "shortcut-reloaded");
                    \\});
                    \\termole.bind("F7", () => termole.reload());
                });
                try reloadKey(hwnd, c.VK_F6);
                try waitPipeTitle(hwnd, child.id.?, hosted, redirect, "shortcut-reloaded");
                try dir.writeFile(io, .{ .sub_path = script, .data =
                    \\termole.set("main.locked-title", true);
                    \\termole.on("reload", () => {
                    \\  if (termole.text("visible").includes("RELOAD-MARK")) termole.set("main.title", "script-reloaded");
                    \\});
                    \\termole.bind("F8", () => {
                    \\  termole.sharedSet("test/pipe-replaced", true);
                    \\  setTimeout(() => termole.send("k"), 150);
                    \\});
                });
                try reloadKey(hwnd, c.VK_F7);
                try waitPipeTitle(hwnd, child.id.?, hosted, redirect, "script-reloaded");
                if (try windows(owner, 1) != hwnd) return error.PipeWindowReplaced;
                captures.check(hwnd, if (hosted) "hosted reload" else "standalone reload", null);
                try reloadKey(hwnd, c.VK_F8);
            } else {
                if (c.IsWindowEnabled(hwnd) != 0) return error.ProbeInputIsolation;
                if (c.PostMessageW(hwnd, c.WM_CHAR, 'k', 1) == 0) {
                    std.debug.print("EOF key post failed: win32={d} window={}\n", .{ c.GetLastError(), c.IsWindow(hwnd) != 0 });
                    return error.PostEofInput;
                }
            }
            if (c.WaitForSingleObject(child.id.?, 10000) != 0) return error.EofInteractionTimeout;
            expectStream(@src().line, io, child.stdout.?, "\xffk\x00") catch |err| {
                var code: u32 = 0;
                _ = c.GetExitCodeProcess(child.id.?, &code);
                std.debug.print("EOF probe hosted={} redirect={} exit=0x{x}\n", .{ hosted, redirect, code });
                return err;
            };
            try expectStream(@src().line, io, child.stderr.?, "");
            const status = try child.wait(io);
            if (status != .exited or status.exited != 52) return error.EofInteractionStatus;
            _ = try windows(owner, 0);
        }
    }
}

fn waitBytes(file: std.Io.File, minimum: usize) !void {
    var n: u32 = 0;
    for (0..500) |_| {
        if (c.PeekNamedPipe(file.handle, null, 0, null, &n, null) == 0) return error.ProbePipeClosed;
        if (n >= minimum) return;
        c.Sleep(10);
    }
    std.debug.print("Pipe timeout: {d}/{d} bytes available\n", .{ n, minimum });
    return error.ProbePipeTimeout;
}

fn readPid(file: std.Io.File) !u32 {
    try waitBytes(file, 4);
    var id: u32 = 0;
    var n: u32 = 0;
    if (c.ReadFile(file.handle, &id, 4, &n, null) == 0 or n != 4 or id == 0) return error.ProbePid;
    return id;
}

// The parent enforces timeouts for each window and pipe operation. Waiting
// for its signal can span several such operations, including sibling startup.
fn awaitGate(expected: u32) !void {
    var value: u32 = 0;
    var n: u32 = 0;
    if (c.ReadFile(std.Io.File.stdin().handle, &value, 4, &n, null) == 0 or n != 4 or value != expected) return error.BadGate;
}

fn blockedCaller(io: std.Io, exe: []const u8, self: []const u8, target: []const u8, mode: []const u8) !void {
    const hosted = !std.mem.eql(u8, target, "standalone");
    const args: []const []const u8 = if (hosted)
        &.{ exe, "--client", target, "-o", "key-bindings.search-start=F5", "-o", "key-bindings.show-urls-launch=F6", "-o", "url.label-letters=12", "--pipe", "--", self, "--blocked-output", mode }
    else
        &.{ exe, "-o", "key-bindings.search-start=F5", "-o", "key-bindings.show-urls-launch=F6", "-o", "url.label-letters=12", "--pipe", "--", self, "--blocked-output", mode };
    var client = try std.process.spawn(io, .{ .argv = args, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer client.kill(io);
    const task = try readPid(client.stdout.?);
    // Stop draining stdout while the task writes a block larger than the pipe.
    const exiting = std.mem.eql(u8, mode, "exit");
    if (!exiting) try waitBytes(client.stdout.?, 1);
    const ids = [2]u32{ c.GetProcessId(client.id.?), task };
    try std.Io.File.stdout().writeStreamingAll(io, std.mem.asBytes(&ids));
    if (std.mem.eql(u8, mode, "disconnect")) {
        try awaitGate(1);
        client.kill(io);
        // Stay alive until the harness observes cleanup. Caller exit must
        // not be the reason the server releases the abandoned task.
        try awaitGate(2);
        return;
    }
    if (exiting) {
        try awaitGate(43);
        try client.stdin.?.writeStreamingAll(io, "x");
    }
    if (c.WaitForSingleObject(client.id.?, 15000) != 0) return error.BlockedClientTimeout;
    const status = try client.wait(io);
    if (status != .exited or status.exited != @as(u8, if (exiting) 43 else 1)) return error.BlockedClientStatus;
}

fn checkBlockedDiagnostics(io: std.Io, exe: []const u8, self: []const u8, pid: []const u8, server_id: u32, failure: []const u8) !void {
    for ([_]bool{ false, true }) |hosted| {
        const argv: []const []const u8 = if (hosted)
            &.{ exe, "--client", pid, "--script", failure, "--pipe", "--stderr", "--", self, "--blocked-output", "stderr" }
        else
            &.{ exe, "--script", failure, "--pipe", "--stderr", "--", self, "--blocked-output", "stderr" };
        var client = try std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        defer client.kill(io);
        const task_id = try readPid(client.stdout.?);
        const task = c.OpenProcess(c.SYNCHRONIZE, 0, task_id) orelse return error.TaskNotAlive;
        defer _ = c.CloseHandle(task);
        const owner = if (hosted) server_id else c.GetProcessId(client.id.?);
        const hwnd = try windows(owner, 1);
        try waitBytes(client.stderr.?, 1024);
        try reloadKey(hwnd, c.VK_F8);
        if (c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0) == 0) return error.CloseBlockedWindow;
        if (c.WaitForSingleObject(client.id.?, 5000) != 0) return error.DiagnosticBlockedExit;
        if (c.WaitForSingleObject(task, 5000) != 0) return error.AbandonedTask;
        const status = try client.wait(io);
        if (status != .exited or status.exited != 1) return error.BlockedClientStatus;
        _ = try windows(owner, 0);
    }
}

fn enterSystemLoop(hwnd: c.HWND, menu: bool) !void {
    const thread = c.GetWindowThreadProcessId(hwnd, null);
    if (thread == 0) return error.MissingWindowThread;
    // Use keyboard move mode so no physical mouse button needs to stay down.
    const command: usize = if (menu) c.SC_KEYMENU else c.SC_MOVE;
    if (c.PostMessageW(hwnd, c.WM_SYSCOMMAND, command, if (menu) ' ' else 0) == 0) return error.SystemCommandFailed;
    var gui = c.GUITHREADINFO{ .cbSize = @sizeOf(c.GUITHREADINFO) };
    for (0..200) |_| {
        if (c.GetGUIThreadInfo(thread, &gui) == 0) return error.ThreadInfoFailed;
        if (menu) {
            if (gui.flags & c.GUI_INMENUMODE != 0 and gui.hwndMenuOwner == hwnd) return;
        } else if (gui.flags & c.GUI_INMOVESIZE != 0 and gui.hwndMoveSize == hwnd) return;
        c.Sleep(10);
    }
    return if (menu) error.MenuNotEntered else error.MoveNotEntered;
}

// Start a second Pipe while the first has a full stdout pipe and an open
// confirmation overlay. Its own client must stay usable across peer teardown.
fn checkSibling(io: std.Io, exe: []const u8, self: []const u8, pid: []const u8, server_id: u32, blocked: c.HWND, caller: *Child, client: c.HANDLE, task: c.HANDLE) !void {
    const prompt = try waitLinkPrompt(blocked);
    var sibling = try std.process.spawn(io, .{
        .argv = &.{ exe, "--client", pid, "-W", "64x14", "--pipe", "--stderr", "--", self, "--eof-probe", "redirect" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer sibling.kill(io);
    try sibling.stdin.?.writeStreamingAll(io, &byte_range);
    try expectLivePrefix(@src().line, io, sibling.stdout.?, &byte_range);
    try expectLivePrefix(@src().line, io, sibling.stderr.?, "\x00diag\xff");
    sibling.stdin.?.close(io);
    sibling.stdin = null;
    try postEofMarker(try windowByTitle(server_id, "pipe-input-gate"));
    const hwnd = try windowByTitle(server_id, "pipe-after-eof");
    _ = try windows(server_id, 2);
    if (hwnd == blocked or c.IsWindowEnabled(hwnd) == 0 or c.IsWindowEnabled(blocked) == 0 or
        try waitLinkPrompt(blocked) != prompt or
        c.WaitForSingleObject(task, 0) != c.WAIT_TIMEOUT) return error.ModalIsolationFailed;

    const stop: u32 = 1;
    try caller.stdin.?.writeStreamingAll(io, std.mem.asBytes(&stop));
    if (c.WaitForSingleObject(client, 5000) != 0 or c.WaitForSingleObject(task, 5000) != 0) return error.ClientCleanupFailed;
    // windows() counts visible windows. Destruction on the Server's UI
    // thread can still be in progress after the client and task exit.
    for (0..500) |_| {
        if (c.IsWindowVisible(hwnd) == 0 or c.IsWindowEnabled(hwnd) == 0) return error.WrongPipeClosed;
        if (c.IsWindow(blocked) == 0 and c.IsWindow(prompt) == 0) break;
        c.Sleep(10);
    } else return error.PipeWindowCleanupTimeout;
    if (try windows(server_id, 1) != hwnd) return error.WrongPipeClosed;
    if (c.WaitForSingleObject(caller.id.?, 0) != c.WAIT_TIMEOUT) return error.PrematureCallerExit;
    const done: u32 = 2;
    try caller.stdin.?.writeStreamingAll(io, std.mem.asBytes(&done));

    if (c.PostMessageW(hwnd, c.WM_CHAR, 'k', 1) == 0) return error.PostEofInput;
    if (c.WaitForSingleObject(sibling.id.?, 10000) != 0) return error.SiblingTimeout;
    try expectStream(@src().line, io, sibling.stdout.?, "\xffk\x00");
    try expectStream(@src().line, io, sibling.stderr.?, "");
    const status = try sibling.wait(io);
    if (status != .exited or status.exited != 52) return error.SiblingStatus;
}

fn openLinkPrompt(hwnd: c.HWND, label: u32) !c.HWND {
    try reloadKey(hwnd, c.VK_F6);
    try reloadKey(hwnd, label);
    return waitLinkPrompt(hwnd);
}

fn blockedLinkPrompt(owner: u32, hwnd: c.HWND) !c.HWND {
    try checkKeyQueue(owner, hwnd, "blocked-modal-ready");
    // VK_S may translate to a different label on a non-US layout.
    const owner_window = try openLinkPrompt(hwnd, '1');
    if (promptKind(owner_window) != 1) return error.WrongPrompt;
    return owner_window;
}

fn promptKind(hwnd: c.HWND) usize {
    return @intFromPtr(c.GetPropW(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Termole.Confirmation")));
}

fn waitLinkPrompt(hwnd: c.HWND) !c.HWND {
    for (0..250) |_| {
        if (c.IsWindow(hwnd) == 0) return error.PromptOwnerClosed;
        if (promptKind(hwnd) != 0 and c.IsWindowVisible(hwnd) != 0 and c.IsWindowEnabled(hwnd) != 0) return hwnd;
        c.Sleep(20);
    }
    return error.MissingModalPrompt;
}

fn checkDiscovery(io: std.Io, a: std.mem.Allocator, exe: []const u8, profile: []const u8, id: u32, pid: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    const app = try dir.realPathFileAlloc(io, exe, a);
    const folder = try std.fs.path.join(a, &.{ profile, "Termole" });
    const config = try std.fs.path.join(a, &.{ folder, "termole.toml" });
    const script = try std.fs.path.join(a, &.{ folder, "init.js" });
    const decoy = try std.fs.path.join(a, &.{ profile, "termole.toml" });
    const explicit = try std.fs.path.join(a, &.{ profile, "explicit.toml" });
    var vars = try (std.process.Environ{ .block = .global }).createMap(a);
    try vars.put("XDG_CONFIG_HOME", profile);
    try dir.writeFile(io, .{ .sub_path = decoy, .data = "broken = [" });
    defer dir.deleteFile(io, decoy) catch {};
    try dir.writeFile(io, .{ .sub_path = explicit, .data = "[main]\ntitle='explicit'" });
    defer dir.deleteFile(io, explicit) catch {};
    try dir.createDir(io, folder, .default_dir);
    defer dir.deleteDir(io, folder) catch {};
    try dir.writeFile(io, .{ .sub_path = script, .data = "throw Error('must be explicit')" });
    defer dir.deleteFile(io, script) catch {};
    defer dir.deleteFile(io, config) catch {};
    for ([_][]const []const u8{
        &.{ app, "-C" },
        &.{ app, "-C" },
        &.{ app, "-C", "-c", "explicit.toml" },
        &.{ app, "-C", "--config=missing.toml" },
        &.{ app, "-C" },
        &.{ app, "-C", "--script", script },
    }, [_]u8{ 0, 230, 0, 230, 0, 230 }, 0..) |argv, expected, i| {
        if (i == 1) try dir.writeFile(io, .{ .sub_path = config, .data = "broken = [" });
        if (i == 4) try dir.writeFile(io, .{ .sub_path = config, .data = "[main]\nlocked-title=true\ntitle='discovery-active'" });
        var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = &vars, .cwd = .{ .path = profile }, .stderr = .ignore });
        defer child.kill(io);
        if (c.WaitForSingleObject(child.id.?, 10000) != 0) return error.DiscoveryTimeout;
        const status = try child.wait(io);
        if (status != .exited or status.exited != expected) {
            std.debug.print("profile check {d}: {any}\n", .{ i, status });
            return error.DiscoveryStatus;
        }
    }
    // With no usable XDG root, prefer HOME/.config to a legacy APPDATA file.
    const fallback = try std.fs.path.join(a, &.{ profile, ".config" });
    try dir.createDir(io, fallback, .default_dir);
    defer dir.deleteDir(io, fallback) catch {};
    const nested = try std.fs.path.join(a, &.{ fallback, "termole" });
    try dir.createDir(io, nested, .default_dir);
    defer dir.deleteDir(io, nested) catch {};
    const home_config = try std.fs.path.join(a, &.{ nested, "termole.toml" });
    try dir.writeFile(io, .{ .sub_path = home_config, .data = "broken = [" });
    defer dir.deleteFile(io, home_config) catch {};
    try vars.put("HOME", profile);
    try vars.put("APPDATA", profile);
    for ([_][]const u8{ profile, "", "relative", fallback, "" }, [_]u8{ 0, 230, 230, 230, 230 }, 0..) |base, expected, i| {
        if (i == 4) {
            try dir.deleteFile(io, home_config);
            try dir.writeFile(io, .{ .sub_path = config, .data = "broken = [" });
        }
        try vars.put("XDG_CONFIG_HOME", base);
        var child = try std.process.spawn(io, .{ .argv = &.{ app, "-C" }, .environ_map = &vars, .cwd = .{ .path = profile }, .stderr = .ignore });
        defer child.kill(io);
        if (c.WaitForSingleObject(child.id.?, 10000) != 0) return error.DiscoveryTimeout;
        const status = try child.wait(io);
        if (status != .exited or status.exited != expected) return error.XdgDiscoveryStatus;
    }
    try dir.writeFile(io, .{ .sub_path = config, .data = "[main]\nlocked-title=true\ntitle='discovery-active'" });
    // The client has a different XDG_CONFIG_HOME. -E only changes child processes.
    var client = try std.process.spawn(io, .{ .argv = &.{ app, "--client", pid, "-E", "--", "cmd.exe", "/d", "/q" }, .stderr = .pipe });
    defer client.kill(io);
    const hwnd = try windowByTitle(id, "discovery-active");
    try dir.deleteFile(io, config);
    try expectRejectedReload(io, app, pid);
    if (try windowByTitle(id, "discovery-active") != hwnd) return error.DiscoverySessionLost;
    try dir.writeFile(io, .{ .sub_path = config, .data = "[main]\nlocked-title=true\ntitle='discovery-updated'" });
    var reload = try std.process.spawn(io, .{ .argv = &.{ app, "reload", pid } });
    defer reload.kill(io);
    if (c.WaitForSingleObject(reload.id.?, 10000) != 0) return error.ReloadTimeout;
    const result = try reload.wait(io);
    if (result != .exited or result.exited != 0 or try windowByTitle(id, "discovery-updated") != hwnd) return error.DiscoveryReload;
    client.kill(io);
    _ = try windows(id, 0);
}

fn checkClientOptions(io: std.Io, a: std.mem.Allocator, exe: []const u8, probe: []const u8, id: u32, pid: []const u8) !void {
    var vars = try (std.process.Environ{ .block = .global }).createMap(a);
    try vars.put("TERMOLE_CLIENT_MARK", "第一=one");
    try vars.put("TERMOLE_OVERRIDE", "client");
    var detached = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "-E", "-N", "--", probe, "--env-window" }, .environ_map = &vars });
    defer detached.kill(io);
    if (c.WaitForSingleObject(detached.id.?, 10000) != 0) return error.ClientWaited;
    const status = try detached.wait(io);
    if (status != .exited or status.exited != 0) return error.ClientStartup;
    const hwnd = try windowByTitle(id, "client-environment-ready");
    try vars.put("TERMOLE_CLIENT_MARK", "second");
    const dir = std.Io.Dir.cwd();
    const config = try std.fmt.allocPrint(a, ".zig-cache/client-env-{s}.toml", .{pid});
    const script = try std.fmt.allocPrint(a, ".zig-cache/client-env-{s}.js", .{pid});
    const toml = try dir.createFile(io, config, .{ .exclusive = true });
    toml.close(io);
    defer dir.deleteFile(io, config) catch {};
    const js = try dir.createFile(io, script, .{ .exclusive = true });
    js.close(io);
    defer dir.deleteFile(io, script) catch {};
    try dir.writeFile(io, .{ .sub_path = config, .data =
        \\[environment]
        \\termole_override='config'
        \\TERMOLE_FROM_SCRIPT='base'
        \\TERMOLE_EMPTY=''
        \\TERMOLE_VALUE='中文=a=b'
    });
    try dir.writeFile(io, .{ .sub_path = script, .data = "termole.set('environment.TERMOLE_FROM_SCRIPT', 'script');" });
    try vars.put("TERMOLE_FROM_SCRIPT", "client");
    try vars.put("TERMOLE_EMPTY", "nonempty");
    for ([_]bool{ true, false }) |forward| {
        const prefix = [_][]const u8{ exe, "--client", pid };
        const rest = [_][]const u8{ "-c", config, "--script", script, "--pipe", "--stderr", "--", probe, "--env-stream" };
        const normal = prefix ++ rest;
        const custom = prefix ++ [_][]const u8{"--client-environment"} ++ rest;
        var child = try std.process.spawn(io, .{ .argv = if (forward) &custom else &normal, .environ_map = &vars, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        defer child.kill(io);
        if (c.WaitForSingleObject(child.id.?, 10000) != 0) return error.ClientTimeout;
        try expectStream(@src().line, io, child.stdout.?, if (forward) "second|config|absent|script||中文=a=b" else "server|config|server-only|script||中文=a=b");
        try expectStream(@src().line, io, child.stderr.?, "");
        const result = try child.wait(io);
        if (result != .exited or result.exited != 37) return error.PipeStatus;
        if (try windows(id, 1) != hwnd) return error.ClientIsolation;
    }
    if (c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0) == 0) return error.CloseTimeout;
    _ = try windows(id, 0);
    for ([_][]const []const u8{
        &.{ exe, "--client", pid, "--no-wait", "--", "termole-missing-program-18b77.exe" },
        &.{ exe, "--client", pid, "-N", "--pipe", "--", probe },
        &.{ exe, "-N", "--", probe },
        &.{ exe, "-E", "--", probe },
    }, [_]u8{ 1, 2, 2, 2 }) |argv, expected| {
        var child = try std.process.spawn(io, .{ .argv = argv, .stderr = .ignore });
        defer child.kill(io);
        if (c.WaitForSingleObject(child.id.?, 10000) != 0) return error.ClientTimeout;
        const result = try child.wait(io);
        if (result != .exited or result.exited != expected) return error.UnexpectedClientStatus;
    }
}

const test_uri = "https://example.invalid/中文?a=1&b=%20#xyz";

fn checkUrlLaunch(io: std.Io, a: std.mem.Allocator, exe: []const u8, probe: []const u8, pid: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    const path = try std.fmt.allocPrint(a, ".zig-cache/url launch-{s}.txt", .{pid});
    const marker = try dir.createFile(io, path, .{ .exclusive = true });
    marker.close(io);
    defer dir.deleteFile(io, path) catch {};
    const target = try dir.realPathFileAlloc(io, path, a);
    const config = try std.fmt.allocPrint(a, ".zig-cache/url-{s}.toml", .{pid});
    const file = try dir.createFile(io, config, .{ .exclusive = true });
    file.close(io);
    defer dir.deleteFile(io, config) catch {};
    const launch = try std.fmt.allocPrint(a,
        \\[key-bindings]
        \\regex-launch = ['[issue] F8 F9', '[hash] F10']
        \\['regex:issue']
        \\regex = 'id:([A-Z]+ [0-9]+)'
        \\launch = '"{s}" --regex-sink "{s}" issue ${{match}}'
        \\['regex:hash']
        \\regex = 'rev:([0-9a-f]+)'
        \\launch = '"{s}" --regex-sink "{s}" hash ${{match}}'
        \\[url]
        \\launch = '"{s}" --url-sink "{s}" ${{url}}'
    , .{ probe, target, probe, target, probe, target });
    try dir.writeFile(io, .{ .sub_path = config, .data = launch });
    var child = try std.process.spawn(io, .{ .argv = &.{ exe, "--hold", "-c", config, "-o", "key-bindings.show-urls-launch=F6", "-o", "key-bindings.show-urls-persistent=F7", "--", probe, "--url-source" }, .stderr = .pipe });
    defer child.kill(io);
    errdefer {
        var count: u32 = 0;
        var bytes: [2048]u8 = undefined;
        if (c.PeekNamedPipe(child.stderr.?.handle, &bytes, bytes.len, &count, null, null) != 0 and count != 0)
            std.debug.print("URL probe stderr {s}\n", .{bytes[0..count]});
    }
    const hwnd = try windowByTitle(c.GetProcessId(child.id.?), "url-launch-ready");
    const target_pid = try std.fmt.allocPrint(a, "{d}", .{c.GetProcessId(child.id.?)});
    // Pick an unshifted punctuation key on the active layout, not a US VK.
    const layout = c.GetKeyboardLayout(c.GetWindowThreadProcessId(hwnd, null));
    const punctuation = for (".,;/-=[]") |ch| {
        const mapped = c.VkKeyScanExW(ch, layout);
        if (mapped >= 0 and mapped <= 255) break .{ .letter = ch, .vk = @as(u32, @intCast(mapped)) };
    } else return error.MissingPunctuationKey;
    for (0..9) |i| {
        errdefer std.debug.print("URL/regex launch case {d} failed\n", .{i});
        if (i == 1) {
            try dir.writeFile(io, .{ .sub_path = config, .data = "[url]\nlaunch='invalid.exe'" });
            try expectRejectedReload(io, exe, target_pid);
            try expectLivePrefix(@src().line, io, child.stderr.?, "termole: reload failed (InvalidCommand)\n");
            try dir.writeFile(io, .{ .sub_path = config, .data = launch });
        }
        const popup = if (i >= 5) blk: {
            if (i == 5) try reloadKey(hwnd, c.VK_ESCAPE); // leave persistent URL mode
            const keys = [_]u32{ c.VK_F8, c.VK_F9, c.VK_F10, c.VK_F8 };
            try reloadKey(hwnd, keys[i - 5]);
            try reloadKey(hwnd, punctuation.vk);
            break :blk try waitLinkPrompt(hwnd);
        } else if (i == 2) blk: {
            if (c.PostMessageW(hwnd, c.WM_LBUTTONDOWN, c.MK_CONTROL | c.MK_SHIFT | c.MK_LBUTTON, 12 * 65536 + 20) == 0) return error.MousePost;
            if (c.PostMessageW(hwnd, c.WM_LBUTTONUP, c.MK_CONTROL | c.MK_SHIFT, 12 * 65536 + 20) == 0) return error.MousePost;
            break :blk try waitLinkPrompt(hwnd);
        } else if (i >= 3) blk: {
            if (i == 3) {
                const updated = try std.fmt.allocPrint(a, "{s}\nlabel-letters='{c}äé'", .{ launch, punctuation.letter });
                try dir.writeFile(io, .{ .sub_path = config, .data = updated });
                var refresh = try std.process.spawn(io, .{ .argv = &.{ exe, "reload", target_pid } });
                defer refresh.kill(io);
                if (c.WaitForSingleObject(refresh.id.?, 10000) != 0) return error.ReloadTimeout;
                const status = try refresh.wait(io);
                if (status != .exited or status.exited != 0) return error.ReloadFailed;
                try reloadKey(hwnd, c.VK_F7);
            }
            try reloadKey(hwnd, punctuation.vk);
            break :blk try waitLinkPrompt(hwnd);
        } else try openLinkPrompt(hwnd, 'S');
        // Only approve the probe command, never a default browser request.
        if (promptKind(popup) != @as(usize, if (i >= 5) 3 else 2)) return error.WrongPrompt;
        const expected: []const u8 = switch (i) {
            0, 5 => "",
            6, 8 => "issue:AB 42",
            7 => "hash:dead",
            else => test_uri,
        };
        if (i == 0) {
            // Mouse reporting is on. Neither a click outside the options nor
            // typed text should reach the program behind the preview.
            const point = (24 << 16) | 24;
            if (c.PostMessageW(hwnd, c.WM_LBUTTONDOWN, c.MK_LBUTTON, point) == 0 or
                c.PostMessageW(hwnd, c.WM_LBUTTONUP, 0, point) == 0 or
                c.PostMessageW(hwnd, c.WM_CHAR, 'Q', 1) == 0) return error.ModalKeyFailed;
        }
        if (expected.len != 0) try reloadKey(popup, if (i % 2 == 0) c.VK_TAB else c.VK_RIGHT);
        try reloadKey(popup, if (i == 5) c.VK_ESCAPE else c.VK_RETURN);
        for (0..250) |_| {
            if (promptKind(popup) == 0 and c.IsWindowEnabled(hwnd) != 0) break;
            c.Sleep(10);
        } else {
            std.debug.print("Prompt still open kind={d} window={} enabled={}\n", .{ promptKind(hwnd), c.IsWindow(hwnd) != 0, c.IsWindowEnabled(hwnd) != 0 });
            return error.PromptTimeout;
        }
        if (i == 0) {
            if (c.PostMessageW(hwnd, c.WM_CHAR, '!', 1) == 0) return error.ModalKeyFailed;
            try waitTitle(c.GetProcessId(child.id.?), "prompt-input-isolated");
        }
        if (expected.len != 0) try expectLivePrefix(@src().line, io, child.stderr.?, "termole: pipe process exited (23)\n");
        const actual = try dir.readFileAlloc(io, path, a, .limited(2048));
        if (!std.mem.eql(u8, actual, expected)) {
            std.debug.print("URL case {d}: {s}\n", .{ i, actual });
            return error.UrlArgument;
        }
        try dir.writeFile(io, .{ .sub_path = path, .data = "" });
    }
}

fn reloadDuringPrompt(io: std.Io, exe: []const u8, owner: u32, hwnd: c.HWND, popup: c.HWND, task: c.HANDLE) !void {
    try expectStage(hwnd, owner, .prepare, 1);
    try expectStage(hwnd, owner, .cancel, 1);
    if (try waitLinkPrompt(hwnd) != popup or c.IsWindowEnabled(hwnd) == 0) return error.PromptLostOnCancel;
    var buf: [16]u8 = undefined;
    const pid = try std.fmt.bufPrint(&buf, "{d}", .{owner});
    var reload = try std.process.spawn(io, .{ .argv = &.{ exe, "reload", pid } });
    defer reload.kill(io);
    if (c.WaitForSingleObject(reload.id.?, 10000) != 0) return error.ReloadTimeout;
    const status = try reload.wait(io);
    if (status != .exited or status.exited != 0) return error.ReloadFailed;
    for (0..100) |_| {
        if (promptKind(popup) == 0 and c.IsWindowEnabled(hwnd) != 0) break;
        c.Sleep(10);
    } else return error.StaleConfirmation;
    if (try windows(owner, 1) != hwnd or c.WaitForSingleObject(task, 0) != c.WAIT_TIMEOUT) return error.PipeWindowReplaced;
    _ = try blockedLinkPrompt(owner, hwnd);
}

fn checkBlockedExit(io: std.Io, exe: []const u8, self: []const u8, pid: []const u8, server_id: u32) !void {
    for ([_]bool{ false, true }) |hosted| {
        const Case = struct { mode: []const u8, close_window: bool = false };
        for ([_]Case{
            .{ .mode = "plain" },  .{ .mode = "plain", .close_window = true },
            .{ .mode = "prompt" }, .{ .mode = "prompt", .close_window = true },
            .{ .mode = "menu" },   .{ .mode = "menu", .close_window = true },
            .{ .mode = "move" },   .{ .mode = "move", .close_window = true },
            .{ .mode = "exit" },   .{ .mode = "disconnect" },
        }) |case| {
            const disconnect = std.mem.eql(u8, case.mode, "disconnect");
            if (disconnect and !hosted) continue;
            var caller = try std.process.spawn(io, .{ .argv = &.{ self, "--blocked-caller", exe, if (hosted) pid else "standalone", case.mode }, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
            defer caller.kill(io);
            const client_id = try readPid(caller.stdout.?);
            const task_id = try readPid(caller.stdout.?);
            const client = c.OpenProcess(c.SYNCHRONIZE, 0, client_id) orelse return error.ClientNotAlive;
            defer _ = c.CloseHandle(client);
            const task = c.OpenProcess(c.SYNCHRONIZE, 0, task_id) orelse return error.TaskNotAlive;
            defer _ = c.CloseHandle(task);
            const owner = if (hosted) server_id else client_id;
            const hwnd = try windows(owner, 1);
            if (c.WaitForSingleObject(task, 50) != c.WAIT_TIMEOUT) return error.PrematureTaskExit;
            // Confirm the nested USER32 loop is active before ending the caller
            // or closing the owner. Never approve the URL.
            if (std.mem.eql(u8, case.mode, "menu") or std.mem.eql(u8, case.mode, "move")) {
                try enterSystemLoop(hwnd, std.mem.eql(u8, case.mode, "menu"));
            } else if (!std.mem.eql(u8, case.mode, "plain")) {
                try waitTitle(owner, "blocked-modal-ready");
                const popup = blockedLinkPrompt(owner, hwnd) catch |err| {
                    std.debug.print("blocked prompt: hosted={} mode={s} close={} enabled={} ctrl={d} shift={d} alt={d}\n", .{
                        hosted,                           case.mode,                      case.close_window,             c.IsWindowEnabled(hwnd) != 0,
                        c.GetAsyncKeyState(c.VK_CONTROL), c.GetAsyncKeyState(c.VK_SHIFT), c.GetAsyncKeyState(c.VK_MENU),
                    });
                    return err;
                };
                if (std.mem.eql(u8, case.mode, "exit")) try reloadDuringPrompt(io, exe, owner, hwnd, popup, task);
            }
            if (case.close_window or std.mem.eql(u8, case.mode, "exit") or disconnect) {
                if (case.close_window) {
                    if (c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0) == 0) return error.CloseBlockedWindow;
                } else if (disconnect) {
                    try checkSibling(io, exe, self, pid, server_id, hwnd, &caller, client, task);
                } else {
                    const gate: u32 = 43;
                    try caller.stdin.?.writeStreamingAll(io, std.mem.asBytes(&gate));
                }
                if (c.WaitForSingleObject(caller.id.?, 10000) != 0) return error.CallerStillWaiting;
                const result = try caller.wait(io);
                if (result != .exited or result.exited != 0) return error.CallerStatus;
            } else caller.kill(io);
            if (c.WaitForSingleObject(client, 10000) != 0 or c.WaitForSingleObject(task, 5000) != 0) return error.AbandonedTask;
            _ = try windows(owner, 0);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    var args = try std.process.Args.Iterator.Windows.init(a, init.minimal.args.vector);
    defer args.deinit();
    const self = args.next() orelse return error.MissingExecutable;
    const first_arg = args.next() orelse return error.MissingExecutable;
    if (std.mem.eql(u8, first_arg, "--isolated")) {
        // Changing just this thread's desktop leaves descendants on Default.
        // Start the driver on a separate desktop so posted shortcuts cannot
        // pick up physical input or modifiers from the active desktop.
        const label = try std.fmt.allocPrint(a, "Termole-test-{d}-{d}", .{ c.GetCurrentProcessId(), c.GetTickCount64() });
        const desktop_name = try std.unicode.utf8ToUtf16LeAllocZ(a, label);
        const desktop = c.CreateDesktopW(desktop_name.ptr, null, null, 0, c.GENERIC_ALL, null) orelse return error.CreateDesktop;
        defer _ = c.CloseDesktop(desktop);
        var startup = std.mem.zeroes(c.STARTUPINFOW);
        c.GetStartupInfoW(&startup);
        startup.lpDesktop = desktop_name.ptr;
        // build.zig supplies the driver path and its arguments, already quoted.
        const cmd = try a.dupeSentinel(u16, std.mem.trimStart(u16, args.cmd_line[args.index..], &.{ ' ', '\t' }), 0);
        const path = try std.unicode.utf8ToUtf16LeAllocZ(a, self);
        var proc: c.PROCESS_INFORMATION = undefined;
        if (c.CreateProcessW(path.ptr, cmd.ptr, null, null, 1, 0, null, null, &startup, &proc) == 0) return error.StartDriver;
        defer _ = c.CloseHandle(proc.hThread);
        defer _ = c.CloseHandle(proc.hProcess);
        var code: u32 = 0;
        if (c.WaitForSingleObject(proc.hProcess, c.INFINITE) != 0 or c.GetExitCodeProcess(proc.hProcess, &code) == 0 or code != 0) return error.DriverFailed;
        return;
    }
    if (std.mem.eql(u8, first_arg, "--shell-driver")) {
        const dir = std.Io.Dir.cwd();
        const app = try dir.realPathFileAlloc(io, args.next() orelse return error.MissingExecutable, a);
        const script = try dir.realPathFileAlloc(io, args.next() orelse return error.MissingScript, a);
        const path = std.fs.path.dirname(app).?;
        var env = try init.environ_map.clone(a);
        try env.put("XDG_CONFIG_HOME", path);
        try env.put("FZF_DEFAULT_OPTS", "");
        try env.put("FZF_DEFAULT_OPTS_FILE", "");
        var child = try std.process.spawn(io, .{
            .argv = &.{ app, "-W", "132x40", "--script", script, "-e", "cmd.exe", "/d" },
            .cwd = .{ .path = path },
            .environ_map = &env,
        });
        defer child.kill(io);
        if (c.WaitForSingleObject(child.id.?, 60000) != 0) return error.ShellTimeout;
        const status = try child.wait(io);
        if (status != .exited or status.exited != 42) return error.ShellPipeFailed;
        try checkConsoleAllocation(a, app);
        return;
    }
    if (std.mem.eql(u8, first_arg, "--stream-driver")) {
        const app = args.next() orelse return error.MissingExecutable;
        const script = args.next() orelse return error.MissingScript;
        // Check both the exact bytes and a real command interpreter. Bound
        // the entire session independently of the three JS timer lifetimes.
        for ([_]bool{ false, true }) |shell| {
            const argv: []const []const u8 = if (shell)
                &.{ app, "--script", script, "--", "cmd.exe", "/d", "/q" }
            else
                &.{ app, "--script", script, "--", self, "--stream-exit" };
            var child = try std.process.spawn(io, .{ .argv = argv });
            defer child.kill(io);
            if (c.WaitForSingleObject(child.id.?, 60000) != c.WAIT_OBJECT_0) {
                std.debug.print("Pipe reload timed out (shell={})\n", .{shell});
                return error.StreamTimeout;
            }
            const status = try child.wait(io);
            if (status != .exited or status.exited != 43) {
                std.debug.print("Pipe reload failed (shell={}): {any}\n", .{ shell, status });
                return error.StreamExit;
            }
        }
        return;
    }
    if (std.mem.eql(u8, first_arg, "--stream-exit")) {
        const input = c.GetStdHandle(c.STD_INPUT_HANDLE);
        if (c.SetConsoleMode(input, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0) return error.ConsoleMode;
        expectModeReply(input, "exit 43\r", null, 0, 120);
        c.ExitProcess(43);
    }
    if (std.mem.eql(u8, first_arg, "--desktop")) return @import("desktop.zig").run(io, self, args.next() orelse return error.MissingExecutable);
    if (std.mem.eql(u8, first_arg, "--desktop-client")) return @import("desktop.zig").client(io);
    if (std.mem.eql(u8, first_arg, "--spawn-source") or std.mem.eql(u8, first_arg, "--spawn-child")) {
        if (c.SetConsoleOutputCP(65001) == 0 or c.SetConsoleMode(c.GetStdHandle(c.STD_OUTPUT_HANDLE), c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
        const out = std.Io.File.stdout();
        if (args.next()) |report| {
            if (!std.mem.eql(u8, report, "-"))
                try out.writeStreamingAll(io, try std.fmt.allocPrint(a, "\x1b]7;file:///{s}\x07", .{report}));
            try out.writeStreamingAll(io, "\x1b]2;spawn-source-ready\x07");
        } else {
            const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
            const name = std.mem.lastIndexOfScalar(u8, cwd, '\\') orelse return error.SpawnDirectory;
            try out.writeStreamingAll(io, try std.fmt.allocPrint(a, "\x1b]2;spawn-{s}\x07", .{cwd[name + 1 ..]}));
        }
        c.Sleep(30000);
        return;
    }
    if (std.mem.eql(u8, first_arg, "--env-window")) {
        if (!std.mem.eql(u8, init.environ_map.get("TERMOLE_CLIENT_MARK") orelse "", "第一=one") or init.environ_map.contains("TERMOLE_SERVER_ONLY")) return error.ClientIsolation;
        const output = c.GetStdHandle(c.STD_OUTPUT_HANDLE);
        if (c.SetConsoleMode(output, c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b]2;client-environment-ready\x07");
        c.Sleep(30000);
        return;
    }
    if (std.mem.eql(u8, first_arg, "--env-stream")) {
        try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}|{s}|{s}|{s}|{s}|{s}", .{
            init.environ_map.get("TERMOLE_CLIENT_MARK") orelse "absent",
            init.environ_map.get("TERMOLE_OVERRIDE") orelse "absent",
            init.environ_map.get("TERMOLE_SERVER_ONLY") orelse "absent",
            init.environ_map.get("TERMOLE_FROM_SCRIPT") orelse "absent",
            init.environ_map.get("TERMOLE_EMPTY") orelse "absent",
            init.environ_map.get("TERMOLE_VALUE") orelse "absent",
        }));
        c.ExitProcess(37);
    }
    if (std.mem.eql(u8, first_arg, "--url-source")) {
        if (c.SetConsoleOutputCP(65001) == 0) return error.ConsoleMode;
        const output = c.GetStdHandle(c.STD_OUTPUT_HANDLE);
        if (c.SetConsoleMode(output, c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
        // ConPTY may forward a title before it presents the preceding cells.
        // Make readiness depend on a reply from the terminal after the link.
        const input = c.GetStdHandle(c.STD_INPUT_HANDLE);
        if (c.SetConsoleMode(input, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0) return error.ConsoleMode;
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b]8;;" ++ test_uri ++ "\x07https://other.invalid\x1b]8;;\x07\r\nid:AB 42 rev:dead\x1bP+q5846\x1b\\");
        expectModeReply(input, "\x1bP1+r5846\x1b\\", null, 0, 126);
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b[?1000h\x1b[?1006h\x1b]2;url-launch-ready\x07");
        expectModeReply(input, "!", null, 0, 127);
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b[?1000l\x1b[?1006l\x1b]2;prompt-input-isolated\x07");
        return;
    }
    if (std.mem.eql(u8, first_arg, "--regex-sink")) {
        const path = args.next() orelse return error.MissingTarget;
        const rule = args.next() orelse return error.MissingRule;
        const capture = args.next() orelse return error.MissingCapture;
        if (args.next() != null) return error.LongCommand;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.fmt.allocPrint(a, "{s}:{s}", .{ rule, capture }) });
        c.ExitProcess(23);
    }
    if (std.mem.eql(u8, first_arg, "--url-sink")) {
        const path = args.next() orelse return error.MissingTarget;
        const uri = args.next() orelse return error.MissingUrl;
        if (args.next() != null) return error.LongCommand;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = uri });
        c.ExitProcess(23);
    }
    if (std.mem.eql(u8, first_arg, "--argv-probe")) {
        for ([_][]const u8{ "", "中文 路径\\", "a\"b", "--client", "-C", "--pipe", "--" }) |expected| {
            if (!std.mem.eql(u8, args.next() orelse return error.ShortCommand, expected)) return error.CommandChanged;
        }
        if (args.next() != null) return error.LongCommand;
        std.process.exit(57);
    }
    const pixels_only = std.mem.eql(u8, first_arg, "--pixels-only");
    var captures = Captures{ .enabled = !std.mem.eql(u8, first_arg, "--no-capture") };
    const exe = if (pixels_only or !captures.enabled) args.next() orelse return error.MissingExecutable else first_arg;
    if (std.mem.eql(u8, exe, "--check-modes")) {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        while (args.next()) |arg| try argv.append(a, arg);
        if (argv.items.len == 0) return error.MissingExecutable;
        var child = try std.process.spawn(io, .{ .argv = argv.items });
        defer child.kill(io);
        if (c.WaitForSingleObject(child.id.?, 20000) != c.WAIT_OBJECT_0) return error.ModeHostTimeout;
        return checkModeStatus(io, &child);
    }
    if (std.mem.eql(u8, exe, "--abandon-reload")) {
        // Exit between prepare and commit with a shortcut pending in the old realm.
        const server_id = try std.fmt.parseInt(u32, args.next() orelse return error.MissingPid, 10);
        const hwnd = try windows(server_id, 1);
        var result: usize = 0;
        const request = @as(isize, c.GetCurrentProcessId()) << 2;
        if (c.SendMessageTimeoutW(hwnd, c.WM_APP + 2, server_id, request, c.SMTO_ABORTIFHUNG | c.SMTO_ERRORONEXIT, 5000, &result) == 0 or result != 4) return error.ReloadPrepare;
        try reloadKey(hwnd, c.VK_F8);
        // F8 must already have been dispatched, but its callback must stay
        // suspended until this process exits and the candidate is discarded.
        try checkKeyQueue(server_id, hwnd, "ready-2");
        return;
    }
    if (std.mem.eql(u8, exe, "--blocked-caller")) {
        const app = args.next() orelse return error.MissingExecutable;
        const target = args.next() orelse return error.MissingMode;
        return blockedCaller(io, app, self, target, args.next() orelse return error.MissingMode);
    }
    if (std.mem.eql(u8, exe, "--blocked-output")) {
        const mode = args.next() orelse "";
        if (std.mem.eql(u8, mode, "prompt") or std.mem.eql(u8, mode, "exit") or std.mem.eql(u8, mode, "disconnect")) {
            const display = c.GetStdHandle(c.STD_ERROR_HANDLE);
            if (c.SetConsoleMode(display, c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
            // A title update alone need not mean the URL has reached the VT
            // grid. Wait for Termole to answer a query following the text
            // before advertising the task PID to the keyboard driver.
            const keyboard = c.CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONIN$"), 0xc0000000, c.FILE_SHARE_READ | c.FILE_SHARE_WRITE, null, c.OPEN_EXISTING, 0, null);
            if (keyboard == c.INVALID_HANDLE_VALUE) return error.NoKeyboard;
            defer _ = c.CloseHandle(keyboard);
            if (c.SetConsoleMode(keyboard, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0) return error.ConsoleMode;
            const prompt = "\x1b[Hhttps://example.invalid/\x1b]2;blocked-modal-ready\x07\x1bP+q5846\x1b\\";
            var written: u32 = 0;
            if (c.WriteFile(display, prompt, prompt.len, &written, null) == 0 or written != prompt.len) return error.PromptFailed;
            expectModeReply(keyboard, "\x1bP1+r5846\x1b\\", null, 0, 126);
        }
        const pid_bytes: u32 = c.GetCurrentProcessId();
        const out = std.Io.File.stdout();
        try out.writeStreamingAll(io, std.mem.asBytes(&pid_bytes));
        if (std.mem.eql(u8, mode, "exit")) {
            var gate: u8 = 0;
            var n: u32 = 0;
            if (c.ReadFile(c.GetStdHandle(c.STD_INPUT_HANDLE), &gate, 1, &n, null) == 0 or n != 1 or gate != 'x') return error.BadGate;
            c.ExitProcess(43);
        }
        const block: [65536]u8 = @splat(0x81);
        const stream = if (std.mem.eql(u8, mode, "stderr")) std.Io.File.stderr() else out;
        while (true) stream.writeStreamingAll(io, &block) catch {
            // Losing the reader must not let a missed caller-exit signal pass.
            c.Sleep(30000);
            return error.TaskNotTerminated;
        };
    }
    if (std.mem.eql(u8, exe, "--eof-probe")) return eofProbe(io, std.mem.eql(u8, args.next() orelse return error.MissingMode, "redirect"));
    if (std.mem.eql(u8, exe, "--exit-probe")) {
        const status = try std.fmt.parseInt(u32, args.next() orelse return error.MissingStatus, 10);
        const pipe = std.mem.eql(u8, args.next() orelse return error.MissingMode, "pipes");
        const screen = c.CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$"), c.GENERIC_READ, c.FILE_SHARE_READ | c.FILE_SHARE_WRITE, null, c.OPEN_EXISTING, 0, null);
        if (screen == c.INVALID_HANDLE_VALUE) return error.NoDisplay;
        var info: c.CONSOLE_SCREEN_BUFFER_INFO = undefined;
        const queried = c.GetConsoleScreenBufferInfo(screen, &info);
        _ = c.CloseHandle(screen);
        const custom = args.next() != null;
        const rows: i16 = if (custom) 12 else 24;
        const cols: i16 = if (custom) 55 else 80;
        if (queried == 0 or info.dwSize.X != cols or info.dwSize.Y != rows) return error.GridMismatch;
        if (custom) {
            const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
            if (!std.mem.eql(u8, std.fs.path.basename(cwd), "tests")) return error.WorkingDirectoryMismatch;
        }
        if (pipe) {
            try std.Io.File.stdout().writeStreamingAll(io, "\xff\x00\x80");
            try std.Io.File.stderr().writeStreamingAll(io, "diagnostic");
        }
        c.ExitProcess(status);
    }
    if (std.mem.eql(u8, exe, "--slow-input") or std.mem.eql(u8, exe, "--fast-input")) {
        const gate = args.next() orelse return error.InputGate;
        return inputProbe(io, try std.unicode.utf8ToUtf16LeAllocZ(a, gate), std.mem.eql(u8, exe, "--slow-input"));
    }
    if (std.mem.eql(u8, exe, "--mode-probe")) {
        if (!std.mem.startsWith(u8, self, "-") or !std.mem.eql(u8, args.next() orelse "", "login test 中文") or args.next() != null)
            return error.LoginArguments;
        modeProbe(false);
    }
    if (std.mem.eql(u8, exe, "--resize-probe")) modeProbe(true);
    const png64 = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAHUlEQVR4AQESAO3/AP8AAP//AAD/AP8AAP//AAD/R8oH+YOsvdsAAAAASUVORK5CYII=";
    if (std.mem.eql(u8, exe, "--notification-helper")) {
        const icon = args.next() orelse return error.MissingIcon;
        if (!std.fs.path.isAbsolute(icon) or !std.mem.endsWith(u8, icon, ".png")) c.ExitProcess(77);
        const png = try std.Io.Dir.cwd().readFileAlloc(io, icon, a, .limited(1024));
        var expected_png: [try std.base64.standard.Decoder.calcSizeForSlice(png64)]u8 = undefined;
        try std.base64.standard.Decoder.decode(&expected_png, png64);
        if (!std.mem.eql(u8, png, &expected_png)) c.ExitProcess(78);
        for ([_][]const u8{ "test \"quoted\"", "body text", "critical", "0", "dialog-warning", "false", "default:Activate", "1:Open file", "2:A&B" }, 0..) |expected, i| {
            if (!std.mem.eql(u8, args.next() orelse c.ExitProcess(@intCast(80 + i)), expected)) c.ExitProcess(@intCast(90 + i));
        }
        if (args.next() != null) return error.ExtraNotificationArg;
        try std.Io.File.stdout().writeStreamingAll(io, "id=42\r\nact");
        c.Sleep(20);
        try std.Io.File.stdout().writeStreamingAll(io, "ion=2\r\n");
        return;
    }
    if (std.mem.eql(u8, exe, "--tray-probe")) {
        const input = c.GetStdHandle(c.STD_INPUT_HANDLE);
        if (c.SetConsoleMode(input, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0 or
            c.SetConsoleMode(c.GetStdHandle(c.STD_OUTPUT_HANDLE), c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0)
            return error.ConsoleMode;
        const watchdog = try std.Thread.spawn(.{}, inputTimeout, .{});
        watchdog.detach();
        const stdout = std.Io.File.stdout();
        try stdout.writeStreamingAll(io, "\x1b]99;i=probe:c=1:d=0;Termole notification test\x07" ++
            "\x1b]99;i=probe:p=body;This banner closes automatically.\x07" ++
            "\x1b]99;i=other:p=close;\x07\x1b]99;i=before:p=alive;\x07");
        expectModeReply(input, "\x1b]99;i=before:p=alive;probe\x1b\\", null, 0, 91);
        c.Sleep(2500);
        try stdout.writeStreamingAll(io, "\x1b]99;i=probe:p=close;\x07\x1b]99;i=probe:p=close;\x07\x1b]99;i=after:p=alive;\x07");
        expectModeReply(input, "\x1b]99;i=probe:p=close;\x1b\\\x1b]99;i=after:p=alive;\x1b\\", null, 0, 92);
        c.ExitProcess(0);
    }
    if (std.mem.eql(u8, exe, "--notification-probe")) {
        if (c.SetConsoleOutputCP(65001) == 0) return error.ConsoleEncoding;
        const input = c.GetStdHandle(c.STD_INPUT_HANDLE);
        if (c.SetConsoleMode(input, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0 or c.SetConsoleMode(c.GetStdHandle(c.STD_OUTPUT_HANDLE), c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
        const watchdog = try std.Thread.spawn(.{}, inputTimeout, .{});
        watchdog.detach();
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b]99;g=red:p=icon:e=1;" ++ png64 ++ "\x07\x1b]99;i=x:g=red:a=report,-focus:c=1:u=2:d=0:s=d2Fybg==;test \"quoted\"\x07\x1b]99;i=x:p=body:d=0;body text\x07\x1b]99;i=x:p=buttons;Open file\u{2028}A&B\x07");
        for ("\x1b]99;i=x;2\x1b\\\x1b]99;i=x:p=close;\x1b\\clicked") |want| {
            var byte: u8 = undefined;
            var n: u32 = 0;
            if (c.ReadFile(input, &byte, 1, &n, null) == 0 or n != 1 or byte != want) return error.NotificationReply;
        }
        c.ExitProcess(46);
    }
    if (std.mem.eql(u8, exe, "--log-probe")) {
        const handle = c.GetStdHandle(c.STD_ERROR_HANDLE);
        var mode: u32 = 0;
        if (c.GetConsoleMode(handle, &mode) == 0) return error.ConsoleMode;
        const vt: u32 = c.ENABLE_VIRTUAL_TERMINAL_PROCESSING;
        defer _ = c.SetConsoleMode(handle, mode);
        const no_color = std.unicode.utf8ToUtf16LeStringLiteral("NO_COLOR");
        const set = std.unicode.utf8ToUtf16LeStringLiteral("1");
        const empty = std.unicode.utf8ToUtf16LeStringLiteral("");
        // Only this short-lived helper's environment changes.
        for ([_]struct { enabled: bool, value: ?[*:0]const u16, option: []const u8 }{
            .{ .enabled = true, .value = null, .option = "--log-colorize=auto" },
            .{ .enabled = false, .value = null, .option = "--log-colorize=auto" },
            .{ .enabled = true, .value = set, .option = "-l" },
            .{ .enabled = true, .value = set, .option = "-lalways" },
            .{ .enabled = true, .value = empty, .option = "--log-colorize" },
            .{ .enabled = true, .value = empty, .option = "-lnever" },
        }) |case| {
            if (c.SetEnvironmentVariableW(no_color, case.value) == 0 and c.GetLastError() != c.ERROR_ENVVAR_NOT_FOUND) return error.LogEnvironment;
            if (c.SetConsoleMode(handle, if (case.enabled) mode | vt else mode & ~vt) == 0) return error.ConsoleMode;
            var child = try std.process.spawn(io, .{ .argv = &.{ ".\\termole.exe", "-C", "-c", "log-probe.toml", "-dinfo", case.option } });
            defer child.kill(io);
            const status = try child.wait(io);
            if (status != .exited or status.exited != 0) return error.LogProbe;
        }
        // Interactive PowerShell can print its prompt before a GUI child fails.
        std.debug.print("PS> ", .{});
        var failed = try std.process.spawn(io, .{ .argv = &.{ ".\\termole.exe", "-c", "log-probe.toml", "-lnever", "--", "termole-missing-log-probe.exe" } });
        defer failed.kill(io);
        const result = try failed.wait(io);
        if (result != .exited or result.exited == 0) return error.ExpectedSpawnFailure;
        std.debug.print("next", .{});
        return;
    }
    if (std.mem.eql(u8, exe, "--hint-paste-probe")) {
        const input = c.GetStdHandle(c.STD_INPUT_HANDLE);
        if (c.SetConsoleMode(input, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0 or
            c.SetConsoleMode(c.GetStdHandle(c.STD_OUTPUT_HANDLE), c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0)
            return error.ConsoleMode;
        const watchdog = try std.Thread.spawn(.{}, inputTimeout, .{});
        watchdog.detach();
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b]22;pointer\x07");
        // Each selection sends one marker, even if no paste is expected.
        const selections = "\x1b[200~https://a.org\x1b[201~!!!!!";
        expectModeReply(input, selections ++ selections, null, 0, 95);
        expectModeReply(input, "\x1b[200~a.org\x1b[201~\x1b[200~primary\x1b[201~a.orgprimary", null, 0, 96);
        c.ExitProcess(42);
    }
    if (std.mem.eql(u8, exe, "--modified-key-probe")) {
        const input = c.GetStdHandle(c.STD_INPUT_HANDLE);
        if (c.SetConsoleCP(65001) == 0) return error.ConsoleCodePage;
        if (c.SetConsoleMode(input, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0 or c.SetConsoleMode(c.GetStdHandle(c.STD_OUTPUT_HANDLE), c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
        const watchdog = try std.Thread.spawn(.{}, inputTimeout, .{});
        watchdog.detach();
        const probes = [_]struct { []const u8, []const u8 }{
            .{ "\x1b]176;Termole.Probe\x07\x1b]22;pointer\x07\x1b]555;\x07\x1b[>4;2m\x1b[>0m", "\x1b[27;5;97~\x1b[27;5;97~bound\x1b[27;2;65~!" },
            .{ "\x1b[>3u", "\x1b[97;5u\x1b[97;5:2u\x1b[97;5:3ubound\x1b[57401;129;50u!" },
            .{ "\x1b[<u\x1b[>4n", "!" },
            .{ "\x1b[?1036l", "á中a!" },
            .{ "\x1b[?1034l", "a中🙂a!" },
            .{ "\x1b[?1036h", "\x1ba\x1b中\x1b🙂a!" },
        };
        for (probes, 0..) |probe, i| {
            try std.Io.File.stdout().writeStreamingAll(io, probe[0]);
            var bytes: [64]u8 = undefined;
            var count: usize = 0;
            if (i >= 4) {
                // ReadFile may convert a split surrogate pair independently.
                // Check non-BMP input as console code units before encoding.
                var units: [20]u16 = undefined;
                var used: usize = 0;
                while (used < units.len) {
                    var n: u32 = 0;
                    if (c.ReadConsoleW(input, units[used..].ptr, @intCast(units.len - used), &n, null) == 0 or n == 0) c.ExitProcess(116);
                    used += n;
                    if (units[used - 1] == '!') break;
                }
                count = std.unicode.utf16LeToUtf8(&bytes, units[0..used]) catch c.ExitProcess(117);
                if (count < probe[1].len) c.ExitProcess(118);
            }
            while (count < probe[1].len) {
                var n: u32 = 0;
                if (c.ReadFile(input, bytes[count..].ptr, @intCast(bytes.len - count), &n, null) == 0 or n == 0) c.ExitProcess(114);
                count += n;
            }
            for (probe[1], bytes[0..probe[1].len], 0..) |want, byte, offset| {
                if (byte != want) c.ExitProcess(@intCast((i + 1) << 24 | offset << 16 | @as(usize, want) << 8 | byte));
            }
            if (count != probe[1].len) c.ExitProcess(115);
        }
        // Only the alternate screen should receive page, Pipe and prompt keys.
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b[?1049h");
        expectModeReply(input, "\x1b[5;2~\x1b[6;2~\x1b[20~\x1b[23~\x1b[24~!", null, 0, 118);
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b[?1049l");
        expectModeReply(input, "!", null, 0, 119);
        expectModeReply(input, "A中!", null, 0, 121);
        c.ExitProcess(42);
    }
    if (std.mem.eql(u8, exe, "--keypad-probe")) {
        if (c.SetConsoleCP(65001) == 0) return error.ConsoleMode;
        const input = c.GetStdHandle(c.STD_INPUT_HANDLE);
        if (c.SetConsoleMode(input, c.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0 or c.SetConsoleMode(c.GetStdHandle(c.STD_OUTPUT_HANDLE), c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
        // Process-owned auto-reset event, shared with the detached watchdog
        // until ExitProcess. Only completed phases may renew the deadline.
        const progress = c.CreateEventW(null, 0, 0, null) orelse return error.InputGate;
        const watchdog = try std.Thread.spawn(.{}, keypadTimeout, .{progress});
        watchdog.detach();
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b]2;query-capability\x07\x1b]99;i=test:p=?;\x1b\\");
        const capability = "\x1b]99;i=test:p=?;p=title,body,?,close,alive,icon,buttons:a=focus,report:c=1:o=unfocused,invisible:u=0,1,2:w=1:s=system,silent,error,warn,warning,info,question\x1b\\";
        expectModeReply(input, capability, null, 0, 91);
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b]2;query-alive\x07");
        var queries: std.ArrayList(u8) = .empty;
        var expected_alive: std.ArrayList(u8) = .empty;
        for (0..32) |i| {
            try queries.print(a, "\x1b]99;i=q{d}:p=alive;\x1b\\", .{i});
            try expected_alive.print(a, "\x1b]99;i=q{d}:p=alive;\x1b\\", .{i});
        }
        try std.Io.File.stdout().writeStreamingAll(io, queries.items);
        expectModeReply(input, expected_alive.items, null, 0x8000, 92);
        for (1..17) |round| {
            try std.Io.File.stdout().writeStreamingAll(io, "\x1b]99;i=missing:p=close;\x1b\\\x1b]99;i=probe:p=alive;\x1b\\\x1b]99;i=test:p=?;\x1b\\");
            expectModeReply(input, "\x1b]99;i=probe:p=alive;\x1b\\" ++ capability, null, round << 8, 93);
        }
        if (c.SetEvent(progress) == 0) return error.InputGate;
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b[?1049h\x1b[?1007h\x1b[?1l\x1b]2;wheel-probe-ready\x07");
        expectModeReply(input, "a\x1b[Ab\x1b[Bc", null, 0, 94);
        // Synchronize each mode change before advertising readiness to the driver.
        for ([_]struct { []const u8, []const u8, []const u8 }{
            .{ "\x1b[?1007l", "wheel-disabled", "de" },
            .{ "\x1b[?1007h\x1b[?1h", "wheel-application", "\x1bOAd\x1bOBe" },
        }) |phase| {
            if (c.SetEvent(progress) == 0) return error.InputGate;
            try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}\x1bP+q5846\x1b\\", .{phase[0]}));
            expectModeReply(input, "\x1bP1+r5846\x1b\\", null, 0, 122);
            try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "\x1b]2;{s}\x07", .{phase[1]}));
            expectModeReply(input, phase[2], null, 0, 123);
        }
        if (c.SetEvent(progress) == 0) return error.InputGate;
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b[?1l\x1b[?1049l\x1b[?1000h\x1b[?1006h\x1b[?1035l\x1b=\x1b]2;keypad-probe-ready\x07");
        const expected = "gh\x1b[<64;1;1Mi" ++
            "abcdefghi\x1bOq中文\x00\x1b[A中文\x00\x1b[A\x1b[1;2P\x1b[1;2R\x1b[24;2~\x1b[<128;1;1M\x1b[<128;1;1m\x1b[<129;1;1M\x1b[<129;1;1m" ++
            "\x1b[<0;1;1M\x1b[<2;1;1M\x1b[<0;1;1m\x1b[<2;1;1m!\x1bx";
        var bytes: [expected.len]u8 = undefined;
        var offset: usize = 0;
        while (offset < bytes.len) {
            var n: u32 = 0;
            if (c.ReadFile(input, bytes[offset..].ptr, @intCast(bytes.len - offset), &n, null) == 0 or n == 0) return error.InputRead;
            offset += n;
        }
        if (!std.mem.eql(u8, &bytes, expected)) return error.KeypadInput;
        if (c.SetEvent(progress) == 0) return error.InputGate;
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b[>11u\x1b]2;kitty-probe-ready\x07");
        var reports: [192]u8 = undefined;
        offset = 0;
        while (offset < reports.len) {
            var n: u32 = 0;
            if (c.ReadFile(input, reports[offset..].ptr, @intCast(reports.len - offset), &n, null) == 0 or n == 0) return error.InputRead;
            offset += n;
            if (reports[offset - 1] == '!') break;
        }
        // Posted messages leave the desktop's Caps Lock and Num Lock intact.
        inline for (.{ "1", "65", "129", "193" }) |mods| {
            const press = if (mods.len == 1) "\x1b[32u" else "\x1b[32;" ++ mods ++ "u";
            const want = "\x1b[57447;" ++ mods ++ ":3u\x1b[57442;" ++ mods ++ ":3u" ++
                press ++ "\x1b[32;" ++ mods ++ ":2u\x1b[32;" ++ mods ++ ":3u" ++
                "\x1b[57363;" ++ mods ++ ":3u\x1b[57435;" ++ mods ++ ":3u" ++
                (if (mods.len == 1) "\x1b[57387u" else "\x1b[57387;" ++ mods ++ "u") ++
                "\x1b[57387;" ++ mods ++ ":2u\x1b[57387;" ++ mods ++ ":3u!";
            if (std.mem.eql(u8, reports[0..offset], want)) c.ExitProcess(43);
        }
        c.ExitProcess(if (offset == 1) 101 else 102);
    }
    if (std.mem.eql(u8, exe, "--pipe-source")) {
        if (c.SetConsoleOutputCP(65001) == 0 or c.SetConsoleMode(c.GetStdHandle(c.STD_OUTPUT_HANDLE), c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
        try std.Io.File.stdout().writeStreamingAll(io, "\x1b]133;A\x07> \x1b]133;B\x07cmd\r\n\x1b]133;C\x07历史\r\n\x1b]133;P;k=r\x07ABCDE\r\n末尾\r\n\x1b]133;D;0\x07\x1b]133;D\x07" ++
            "\x1b]133;A\x07prompt\r\n1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9\r\nEND\x1b]2;pipe-source-ready\x07");
        c.ExitProcess(58);
    }
    if (std.mem.eql(u8, exe, "--pipe-sink")) {
        const target = args.next() orelse return error.MissingTarget;
        const current = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
        var buf: [1024]u8 = undefined;
        var n: usize = 0;
        while (n < buf.len) n += std.Io.File.stdin().readStreaming(io, &.{buf[n..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        const data = if (args.next() != null) buf[0..n] else std.mem.trim(u8, buf[0..n], "\r\n");
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target, .data = try std.fmt.allocPrint(a, "{s}|{s}", .{ std.fs.path.basename(current), data }) });
        c.ExitProcess(23);
    }
    if (std.mem.eql(u8, exe, "--sixel-probe")) {
        const output = c.GetStdHandle(c.STD_OUTPUT_HANDLE);
        if (c.SetConsoleMode(output, c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
        const report = args.next() orelse return error.MissingDirectory;
        try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "\x1b]7;file:///{s}\x07\x1b[?25l\x1b[?5h\x1bP7;1q#1;2;100;0;0!100~$#2;2;0;0;100!50~\x1b\\\r\nEND", .{report}));
        c.ExitProcess(57);
    }
    const plugin = args.next() orelse return error.MissingScript;
    const control = args.next() orelse return error.MissingScript;
    const config = args.next() orelse return error.MissingConfig;
    const failure = args.next() orelse return error.MissingScript;
    const pressure = args.next() orelse return error.MissingScript;
    const notice_script = args.next() orelse return error.MissingScript;
    const selection_script = args.next() orelse return error.MissingScript;
    if (args.next()) |target| {
        // Keep the client alive until the parent test terminates this caller.
        var client = try start(io, exe, target, "src", "Start-Sleep -Seconds 60");
        defer client.kill(io);
        _ = try client.wait(io);
        return error.UnexpectedClientExit;
    }
    if (!pixels_only) try checkPidFile(io, a, exe);
    var server_vars = try init.environ_map.clone(a);
    const profile_path = try std.fmt.allocPrint(a, ".zig-cache/用户 配置-{d}-{d}", .{ c.GetCurrentProcessId(), c.GetTickCount64() });
    try std.Io.Dir.cwd().createDir(io, profile_path, .default_dir);
    defer std.Io.Dir.cwd().deleteDir(io, profile_path) catch {};
    const profile = try std.Io.Dir.cwd().realPathFileAlloc(io, profile_path, a);
    try server_vars.put("XDG_CONFIG_HOME", profile);
    try server_vars.put("TERMOLE_CLIENT_MARK", "server");
    try server_vars.put("TERMOLE_SERVER_ONLY", "server-only");
    var host = try std.process.spawn(io, .{ .argv = &.{ exe, "--server", "-S", "--print-pid=1" }, .stdout = .pipe, .environ_map = &server_vars });
    defer host.kill(io);
    const id = c.GetProcessId(host.id.?);
    const pid = try std.fmt.allocPrint(a, "{d}", .{id});
    const ready = try std.fmt.allocPrint(a, "{s}\n", .{pid});
    for (0..500) |_| {
        var available: u32 = 0;
        if (c.PeekNamedPipe(host.stdout.?.handle, null, 0, null, &available, null) == 0) return error.ServerExited;
        if (available >= ready.len) break;
        c.Sleep(10);
    } else return error.ServerTimeout;
    try expectStream(@src().line, io, host.stdout.?, ready);
    if (pixels_only) {
        // PrintWindow returns white for DXGI surfaces on inactive desktops.
        // Repeat the six EOF/reload captures and the held DEC 5 frame here.
        try checkPipeEof(io, a, exe, self, pid, id, &captures);
        const sink = try std.Io.Dir.cwd().realPathFileAlloc(io, self, a);
        const reported = try std.Io.Dir.cwd().realPathFileAlloc(io, "tests", a);
        std.mem.replaceScalar(u8, reported, '\\', '/');
        var terminal = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "--hold", "-T", "held terminal", "-o", "locked-title=yes", "-o", "colors.foreground=00ff00", "-o", "colors.background=000000", "-D", "src", "-e", sink, "--sixel-probe", reported } });
        defer terminal.kill(io);
        const hwnd = try windowByTitle(id, "held terminal");
        try isolateProbeInput(hwnd);
        captures.check(hwnd, "held terminal", 0x00ff00);
        if (captures.failures != 0) return error.DesktopCaptureFailures;
        if (c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0) == 0 or c.WaitForSingleObject(terminal.id.?, 10000) != 0) return error.CloseTimeout;
        const status = try terminal.wait(io);
        if (status != .exited or status.exited != 57) return error.HoldStatus;
        return;
    }
    try checkLaunchGeometry(io, a, exe, pid, id);
    try checkSpawnKeys(io, a, exe, self, pid, id);
    try checkDiscovery(io, a, exe, profile, id, pid);
    try checkClientDirectory(io, a, exe, id, pid);
    try checkScriptDirectory(io, a, exe, plugin, id, pid);
    const probe_path = try std.fmt.allocPrint(a, ".zig-cache/命令 探针-{s}.exe", .{pid});
    const probe_dir = std.Io.Dir.cwd();
    try probe_dir.copyFile(self, probe_dir, probe_path, io, .{ .replace = false });
    defer probe_dir.deleteFile(io, probe_path) catch {};
    const probe = [_][]const u8{ try probe_dir.realPathFileAlloc(io, probe_path, a), "--argv-probe", "", "中文 路径\\", "a\"b", "--client", "-C", "--pipe", "--" };
    try checkUrlLaunch(io, a, exe, probe[0], pid);
    try checkClientOptions(io, a, exe, probe[0], id, pid);
    // Run the same argument boundaries through both launch paths.
    for ([_][]const []const u8{ &.{exe}, &.{ exe, "--client", pid } }) |prefix| {
        for ([_][]const []const u8{
            &.{},
            &.{ "-T", "title with spaces", "-o", "locked-title=true" },
            &.{ "-d", "error", "-W", "55x12" },
            &.{"-e"},
            &.{"--"},
            &.{"--pipe"},
            &.{ "--pipe", "-e" },
            &.{ "--pipe", "--stderr", "-e" },
            &.{ "--working-directory", "tests", "--window-size-pixels=640x360", "--title", "中文 标题", "--" },
            &.{ "--window-size-chars=55x12", "--override", "locked-title=true", "--pipe", "--" },
        }) |options| {
            var argv: [3 + 6 + probe.len][]const u8 = undefined;
            @memcpy(argv[0..prefix.len], prefix);
            @memcpy(argv[prefix.len..][0..options.len], options);
            const offset = prefix.len + options.len;
            @memcpy(argv[offset..][0..probe.len], &probe);
            var direct = try std.process.spawn(io, .{ .argv = argv[0 .. offset + probe.len], .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
            defer direct.kill(io);
            try finish(@src().line, io, &direct, "", "", 57);
        }
    }
    for ([_][]const []const u8{
        &.{ exe, "--unknown-option" },
        &.{ exe, "--js" },
        &.{ exe, "--js", "program.js", "-e", self },
        &.{ exe, "--js", "program.js", self },
        &.{ exe, "--js", "program.js", "-H" },
        &.{ exe, "--client", pid, "-e" },
        &.{ exe, "--pipe" },
        &.{ exe, "--pipe", "-e" },
        &.{ exe, "--pipe", "--stderr", "--stderr", self },
        &.{ exe, "--stderr", "--", self },
        &.{ exe, "--pipe", "-H", self },
        &.{ exe, "--client", pid, "--pipe", "-N", self },
        &.{ exe, "--pipe", "--pipe", self },
        &.{ exe, "-C", self },
        &.{ exe, "", "arg" },
    }) |argv| {
        const invalid = try std.process.run(a, io, .{ .argv = argv });
        if (invalid.term != .exited or invalid.term.exited != 2 or invalid.stdout.len != 0 or !std.mem.startsWith(u8, invalid.stderr, "termole [")) return error.ExpectedUsage;
    }
    for ([_]struct { args: []const []const u8, diagnostic: []const u8, code: u8 }{
        .{ .args = &.{ exe, "-dinfo", "-lnever", "-C", "-c", config }, .diagnostic = "termole: configuration valid\n", .code = 0 },
        .{ .args = &.{ exe, "-C", "-dinfo", "-lnever", "--override=mouse-bindings.pipe-visible=['[first] BTN_EXTRA','[second] BTN_EXTRA-2']", "-o", "key-bindings.pipe-selected=['[old] F7','[other] F8']", "-o", "key-bindings.pipe-selected=[new] F9", "-o", "key-bindings.maximize=F7" }, .diagnostic = "termole: configuration valid\n", .code = 0 },
        .{ .args = &.{ exe, "-C", "-lnever", "-o", "key-bindings.pipe-visible=['[first] F7','[second] F7']" }, .diagnostic = "termole: DuplicateBinding\n", .code = 230 },
        .{ .args = &.{ exe, "-C", "-lnever", "-o", "key-bindings.pipe-visible=['[first] F7']\n[main]" }, .diagnostic = "termole: InvalidOverride\n", .code = 230 },
        .{ .args = &.{ exe, "-C", "-lnever", "-o", "key-bindings.pipe-visible=['[first] F7',42]" }, .diagnostic = "termole: ExpectedString\n", .code = 230 },
        .{ .args = &.{ exe, "--log-level=none", "-C", "-o", "app-id=invalid id" }, .diagnostic = "", .code = 230 },
        .{ .args = &.{ exe, "--client", pid, "-d", "error", "--log-colorize=always", "-D", "build.zig", "--", "cmd.exe" }, .diagnostic = "\x1b[31mtermole:\x1b[0m InvalidWorkingDirectory\n", .code = 1 },
        .{ .args = &.{ exe, "-d", "none", "--client", pid, "-D", "build.zig", "--", "cmd.exe" }, .diagnostic = "", .code = 1 },
        .{ .args = &.{ exe, "--client", pid, "--log-level", "info", "-lalways", "--", "cmd.exe", "/d", "/c", "exit 27" }, .diagnostic = "\x1b[36mtermole:\x1b[0m terminal started\n", .code = 27 },
    }) |case| {
        var client = try std.process.spawn(io, .{ .argv = case.args, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        defer client.kill(io);
        try finish(@src().line, io, &client, "", case.diagnostic, case.code);
    }
    try checkExitCodes(io, exe, probe[0], pid);
    try checkBlockedExit(io, exe, self, pid, id);
    try checkBlockedDiagnostics(io, exe, self, pid, id, failure);
    const command = try std.fmt.allocPrint(a, "desktop-notifications.command=\"{s}\" --notification-helper ${{icon}} ${{title}} ${{body}} ${{urgency}} ${{replace-id}} ${{sound-name}} ${{muted}} ${{action-argument}}", .{self});
    var notice = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "--script", notice_script, "-o", "desktop-notifications.inhibit-when-focused=false", "-o", command, "-o", "desktop-notifications.command-action-argument=${action-name}:${action-label}", "--", self, "--notification-probe" } });
    defer notice.kill(io);
    if (c.WaitForSingleObject(notice.id.?, 15000) != 0) return error.NotificationTimeout;
    const notice_status = try notice.wait(io);
    if (notice_status != .exited or notice_status.exited != 46) return error.NotificationFailed;
    const script = "[Console]::Error.Write((Get-Location).Path.Split('\\')[-1]);[Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput());exit ";
    var left = try std.process.spawn(io, .{
        .argv = &.{ exe, "--client", pid, "-dnone", "-lalways", "--config", config, "-o", "environment.TERMOLE_HOSTED_64C87B=cli value", "-D", "src", "--pipe", "--stderr", "--", "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "[Console]::Error.Write($env:TERMOLE_HOSTED_64C87B + '/' + $env:TERM + '/' + $env:COLORTERM + '/' + ($env:PWD -eq (Get-Location).Path) + '/');" ++ script ++ "31" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer left.kill(io);
    var right = try start(io, exe, pid, "tests", script ++ "32");
    defer right.kill(io);
    _ = try windows(id, 2);
    try finish(@src().line, io, &left, "\x00\xff\x80\r\n", "cli value/xterm-256color/truecolor/True/src", 31);
    const survivor = try windows(id, 1);
    var extra = try start(io, exe, pid, "tests", "if($env:TERMOLE_HOSTED_64C87B -in 'isolated','cli value'){exit 88};" ++ script ++ "33");
    defer extra.kill(io);
    _ = try windows(id, 2);
    if (c.PostMessageW(survivor, c.WM_CLOSE, 0, 0) == 0 or c.WaitForSingleObject(right.id.?, 10000) != 0) return error.CloseTimeout;
    const term = try right.wait(io);
    if (term != .exited or term.exited != 1) return error.CloseStatus;
    _ = try windows(id, 1);
    var caller = try std.process.spawn(io, .{ .argv = &.{ self, exe, plugin, control, config, failure, pressure, notice_script, selection_script, pid } });
    defer caller.kill(io);
    _ = try windows(id, 2);
    caller.kill(io);
    _ = try windows(id, 1);
    var abandoned = try start(io, exe, pid, "src", "Start-Sleep -Seconds 60");
    defer abandoned.kill(io);
    _ = try windows(id, 2);
    abandoned.kill(io);
    _ = try windows(id, 1);
    var failing = try std.process.spawn(io, .{
        .argv = &.{ exe, "--client", pid, "--script", failure, "--pipe", "--", "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "[Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput());exit 41" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer failing.kill(io);
    _ = try windows(id, 2);
    try finish(@src().line, io, &failing, "\xff\x00script", "termole: script callback failed (ScriptEvaluation: peer 失败)\n", 41);
    // A second caller receives its own live diagnostics before stdin EOF.
    // The first caller's stderr must still contain only its child output.
    var timed = try std.process.spawn(io, .{
        .argv = &.{ exe, "--client", pid, "-o", "tweak.render-timer=both", "--pipe", "--", "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "[Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput());exit 39" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer timed.kill(io);
    _ = try windows(id, 2);
    try expectLivePrefix(@src().line, io, timed.stderr.?, "termole: frame rendered in ");
    try timed.stdin.?.writeStreamingAll(io, "\x00\xffraw");
    timed.stdin.?.close(io);
    timed.stdin = null;
    if (c.WaitForSingleObject(timed.id.?, 10000) != 0) return error.TimerExit;
    try expectStream(@src().line, io, timed.stdout.?, "\x00\xffraw");
    const timed_status = try timed.wait(io);
    if (timed_status != .exited or timed_status.exited != 39) return error.TimerStatus;
    try finish(@src().line, io, &extra, "\xff\x00after", "tests", 33);
    _ = try windows(id, 0);
    var terminal = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "--", "cmd.exe", "/d", "/c", "exit 47" } });
    defer terminal.kill(io);
    if (c.WaitForSingleObject(terminal.id.?, 10000) != 0) return error.TerminalTimeout;
    const status = try terminal.wait(io);
    if (status != .exited or status.exited != 47) return error.TerminalStatus;
    try concurrentInput(io, a, exe, pid, self, pressure);
    _ = try windows(id, 0);
    const cwd = std.Io.Dir.cwd();
    const theme_path = try std.fmt.allocPrint(a, ".zig-cache/theme-probe-{s}.toml", .{pid});
    const defaults_path = try std.fmt.allocPrint(a, ".zig-cache/theme-base-{s}.toml", .{pid});
    (try cwd.createFile(io, defaults_path, .{ .exclusive = true })).close(io);
    defer cwd.deleteFile(io, defaults_path) catch {};
    try cwd.writeFile(io, .{ .sub_path = defaults_path, .data = "[main]\ninitial-color-theme='dark'\n[key-bindings]\nreload-config='F6'\n" });
    const theme_file = try cwd.createFile(io, theme_path, .{ .exclusive = true });
    theme_file.close(io);
    defer cwd.deleteFile(io, theme_path) catch {};
    try cwd.writeFile(io, .{ .sub_path = theme_path, .data = "[main]\ninitial-color-theme='light'\n[csd]\ncolor='123456'\nbutton-color='abcdef'\nborder-color='112233'\ndouble-click-to-maximize=false\n" });
    const shell_path = try std.fmt.allocPrint(a, ".zig-cache/shell-probe-{s}.js", .{pid});
    const shell_file = try cwd.createFile(io, shell_path, .{ .exclusive = true });
    shell_file.close(io);
    defer cwd.deleteFile(io, shell_path) catch {};
    const listener =
        \\let count = 0;
        \\termole.bind("F9", () => { throw Error("staged shortcut"); });
        \\termole.on("commandEnd", e => {
        \\  const rows = tag === "new" ? 4 : count + 1;
        \\  let marks = "";
        \\  for (let y = 0; y < rows; y++) {
        \\    const x = y >= 2 ? 4 : 2;
        \\    termole.select(x, y, x, y);
        \\    marks += termole.text("selected");
        \\  }
        \\  termole.select();
        \\  termole.send(tag + (++count) + ":" + e.exitCode + marks);
        \\});
    ;
    try cwd.writeFile(io, .{ .sub_path = shell_path, .data = "const tag = 'old';\n" ++ listener });
    const themes = try std.fmt.allocPrint(a, "main.include=['''{s}''', '''{s}''']", .{
        try cwd.realPathFileAlloc(io, defaults_path, a),
        try cwd.realPathFileAlloc(io, theme_path, a),
    });
    var resized = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "-W", "47x13", "--script", shell_path, "-o", themes, "-o", "key-bindings.color-theme-toggle=F8", "--", self, "--resize-probe" }, .stderr = .pipe });
    defer resized.kill(io);
    try waitTitle(id, "visibility-ready");
    const target = try windows(id, 1);
    // Only explicitly posted input belongs to this byte-exact probe.
    try isolateProbeInput(target);
    const previous_dpi = c.SetThreadDpiAwarenessContext(c.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.DpiAwareness;
    defer _ = c.SetThreadDpiAwarenessContext(previous_dpi);
    var original_client: c.RECT = undefined;
    if (c.GetClientRect(target, &original_client) == 0) return error.WindowGeometry;
    _ = c.SendMessageW(target, c.WM_NCLBUTTONDBLCLK, c.HTCAPTION, 0);
    if (c.IsZoomed(target) != 0) return error.CaptionMaximized;
    for ([_]bool{ false, true }) |commit| {
        try stageReload(target, id, .prepare);
        try reloadKey(target, c.VK_F9);
        // F6 is handled synchronously and fences the queued F9 callback.
        try reloadKey(target, c.VK_F6);
        try expectLivePrefix(@src().line, io, resized.stderr.?, "termole: reload-config failed (ReloadBusy)\n");
        try stageReload(target, id, if (commit) .commit_reset else .cancel);
        if (!commit) try expectLivePrefix(@src().line, io, resized.stderr.?, "termole: script callback failed (ScriptEvaluation: staged shortcut)\n");
    }
    if (c.PostMessageW(target, c.WM_CHAR, 'v', 1) == 0) return error.VisibilityInput;
    try waitTitle(id, "visibility-minimize");
    _ = c.ShowWindowAsync(target, c.SW_MINIMIZE);
    try waitTitle(id, "visibility-restore");
    _ = c.ShowWindowAsync(target, c.SW_RESTORE);
    try waitTitle(id, "theme-reload-ready");
    const dark_theme = "[main]\ninitial-color-theme='dark'\n[csd]\npreferred='none'\n[tweak]\ngrapheme-width-method='wcswidth'\n";
    try cwd.writeFile(io, .{ .sub_path = shell_path, .data = "const tag = 'new';\n" ++ listener });
    try cwd.writeFile(io, .{ .sub_path = theme_path, .data = dark_theme ++ "unknown-key=true\n" });
    expectRejectedReload(io, exe, pid) catch |err| {
        if (c.WaitForSingleObject(resized.id.?, 1000) == 0) try checkModeStatus(io, &resized);
        return err;
    };
    try expectLivePrefix(@src().line, io, resized.stderr.?, "termole: reload failed (UnknownSetting)\n");
    if (c.GetWindowLongW(target, c.GWL_STYLE) & c.WS_CAPTION == 0) return error.CaptionLost;
    if (c.PostMessageW(target, c.WM_CHAR, 'v', 1) == 0) return error.ThemeInput;
    try waitTitle(id, "theme-retry-ready");
    try cwd.writeFile(io, .{ .sub_path = theme_path, .data = dark_theme });
    try reloadKey(target, c.VK_F6);
    try waitTitle(id, "theme-toggle-ready");
    var outer: c.RECT = undefined;
    if (c.GetWindowRect(target, &outer) == 0 or outer.right - outer.left != original_client.right or outer.bottom - outer.top != original_client.bottom) {
        std.debug.print("expected {d}x{d}, got {d}x{d}, style {x}\n", .{ original_client.right, original_client.bottom, outer.right - outer.left, outer.bottom - outer.top, @as(u32, @bitCast(c.GetWindowLongW(target, c.GWL_STYLE))) });
        return error.BorderlessGeometry;
    }
    if (c.GetWindowLongW(target, c.GWL_STYLE) & (c.WS_CAPTION | c.WS_THICKFRAME) != 0) return error.BorderlessStyle;
    try reloadKey(target, c.VK_F8);
    waitTitle(id, "size-probe-ready") catch |err| {
        var probe_status: u32 = 0;
        if (c.GetExitCodeProcess(resized.id.?, &probe_status) != 0)
            std.debug.print("probe status (index/offset/expected/actual): {x:0>8}\n", .{probe_status});
        return err;
    };
    var rect: c.RECT = undefined;
    if (c.GetWindowRect(target, &rect) == 0 or c.SetWindowPos(target, null, 0, 0, rect.right - rect.left + 129, rect.bottom - rect.top + 85, c.SWP_NOMOVE | c.SWP_NOZORDER | c.SWP_NOACTIVATE) == 0) return error.ResizeFailed;
    if (c.WaitForSingleObject(resized.id.?, 10000) != 0) return error.ResizeTimeout;
    try checkModeStatus(io, &resized);
    const options = std.process.SpawnOptions{ .argv = &.{ exe, "--client", pid, "-o", "csd.hide-when-maximized=true", "--script", plugin, "--", "cmd.exe", "/d", "/q" } };
    const cfg_path = try std.fmt.allocPrint(a, ".zig-cache/hosted-reload-{s}.toml", .{pid});
    const dir = std.Io.Dir.cwd();
    const fixture = try dir.createFile(io, cfg_path, .{ .exclusive = true });
    defer dir.deleteFile(io, cfg_path) catch {};
    {
        defer fixture.close(io);
        try fixture.writeStreamingAll(io, "[csd]\npreferred='none'\n");
    }
    const js_path = try std.fmt.allocPrint(a, ".zig-cache/hosted-reload-{s}.js", .{pid});
    const source = try dir.readFileAlloc(io, plugin, a, .limited(1024 * 1024));
    const entry = try dir.createFile(io, js_path, .{ .exclusive = true });
    defer dir.deleteFile(io, js_path) catch {};
    {
        defer entry.close(io);
        try entry.writeStreamingAll(io, source);
        try entry.writeStreamingAll(io, "\ntermole.bind('F8', () => termole.set('main.title', 'resumed-' + termole.sharedGet('test/windows').count));\n");
        try entry.writeStreamingAll(io,
            \\termole.bind('F7', () => {
            \\  Promise.resolve().then(() => termole.sharedSet('test/windows', {count: 99}));
            \\  for (;;) {}
            \\});
            \\termole.bind('F9', () => {
            \\  const request = Promise.reject('recovered');
            \\  request.catch(() => termole.set('main.title', 'peer-' + termole.sharedGet('test/windows').count));
            \\  return request;
            \\});
        );
    }
    var first = try std.process.spawn(io, options);
    defer first.kill(io);
    try waitTitle(id, "ready-1");
    const framed = try windows(id, 1);
    _ = c.SendMessageW(framed, c.WM_SYSCOMMAND, c.SC_MAXIMIZE, 0);
    if (c.IsZoomed(framed) == 0 or c.GetWindowLongW(framed, c.GWL_STYLE) & c.WS_CAPTION != 0) return error.MaximizedCaption;
    _ = c.SendMessageW(framed, c.WM_SYSCOMMAND, c.SC_RESTORE, 0);
    if (c.IsZoomed(framed) != 0 or c.GetWindowLongW(framed, c.GWL_STYLE) & c.WS_CAPTION == 0) return error.RestoredCaption;
    var second = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "-c", cfg_path, "-o", "key-bindings.search-start=F5", "--script", js_path, "--", "cmd.exe", "/d", "/q" }, .stderr = .pipe });
    defer second.kill(io);
    try waitTitle(id, "ready-2");
    first.kill(io);
    const plain = try windows(id, 1);
    if (c.GetWindowLongW(plain, c.GWL_STYLE) & (c.WS_CAPTION | c.WS_THICKFRAME) != 0) return error.InitialFrame;
    _ = c.SendMessageW(plain, c.WM_SYSCOMMAND, 0x130, 0);
    if (c.GetWindowLongW(plain, c.GWL_STYLE) & c.WS_SYSMENU != 0) return error.EnterFullscreen;
    _ = c.SendMessageW(plain, c.WM_SYSCOMMAND, 0x130, 0);
    const restored = c.GetWindowLongW(plain, c.GWL_STYLE);
    if (restored & (c.WS_CAPTION | c.WS_THICKFRAME | c.WS_SYSMENU) != c.WS_SYSMENU) return error.LeaveFullscreen;
    const font_path = try std.fmt.allocPrint(a, ".zig-cache/hosted-font-{s}.toml", .{pid});
    {
        var owner = try std.process.spawn(io, .{ .argv = &.{ self, "--abandon-reload", pid } });
        defer owner.kill(io);
        if (c.WaitForSingleObject(owner.id.?, 15000) != c.WAIT_OBJECT_0) return error.ReloadOwnerTimeout;
        const owner_status = try owner.wait(io);
        if (owner_status != .exited or owner_status.exited != 0) return error.ReloadOwnerFailed;
        try expectResumed(id, plain, "owner exited");
    }
    const font_file = try dir.createFile(io, font_path, .{ .exclusive = true });
    font_file.close(io);
    defer dir.deleteFile(io, font_path) catch {};
    var third = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "-c", font_path, "--script", plugin, "--", "cmd.exe", "/d", "/q" } });
    defer third.kill(io);
    try waitTitle(id, "ready-3");
    // Stage a real DirectWrite replacement on every attempt. The failed
    // attempts discard it and the successful one adopts it.
    try dir.writeFile(io, .{ .sub_path = font_path, .data = "[main]\nfont='Consolas:pixelsize=23:fontfeatures=ss01:fontfeatures=cv01=1'\n" });
    // A later failure must preserve the other window's realm and shared data.
    try dir.writeFile(io, .{ .sub_path = cfg_path, .data = "[main]\nunknown-key=true\n" });
    try expectRejectedReload(io, exe, pid);
    try expectLivePrefix(@src().line, io, second.stderr.?, "termole: reload failed (UnknownSetting)\n");
    try dir.writeFile(io, .{ .sub_path = cfg_path, .data = "[main]\nletter-spacing=32767\n" });
    try expectRejectedReload(io, exe, pid);
    try expectLivePrefix(@src().line, io, second.stderr.?, "termole: reload failed (FontMetrics)\n");
    try waitTitle(id, "ready-3");
    try dir.writeFile(io, .{ .sub_path = cfg_path, .data = "[main]\nlocked-title=true\n" });
    // A truncated import would resolve to the candidate itself and commit.
    const malformed = try std.fmt.allocPrint(a, "import './{s}\\u0000.other';", .{std.fs.path.basename(js_path)});
    try dir.writeFile(io, .{ .sub_path = js_path, .data = malformed });
    try expectRejectedReload(io, exe, pid);
    try expectLivePrefix(@src().line, io, second.stderr.?, "termole: reload failed (ScriptEvaluation: NUL in module specifier)\n");
    try waitTitle(id, "ready-3");
    try dir.writeFile(io, .{ .sub_path = js_path, .data =
        \\termole.set('main.title','bad candidate');
        \\setTimeout(() => termole.sharedSet('test/windows',{count:90}));
        \\Promise.resolve().then(() => {
        \\  try { termole.sharedSet("test/windows", {count: 91}); }
        \\  catch (e) { if (e instanceof TypeError) throw Error("async reload failure"); throw e; }
        \\  throw Error("candidate mutated shared data");
        \\});
    });
    try expectRejectedReload(io, exe, pid);
    try expectLivePrefix(@src().line, io, second.stderr.?, "termole: reload failed (ScriptEvaluation: async reload failure)\n");
    try dir.writeFile(io, .{ .sub_path = js_path, .data =
        \\for (let i = 0; i < 1025; i++) termole.on("reload", () => {});
    });
    try expectRejectedReload(io, exe, pid);
    try expectLivePrefix(@src().line, io, second.stderr.?, "termole: reload failed (ScriptEvaluation: too many listeners for one event)\n");
    try expectResumed(id, plain, "rejected reload");
    try waitTitle(id, "ready-3");
    // A timed-out realm must not leave a self-replenishing Promise chain
    // on the shared runtime when the next client starts.
    try dir.writeFile(io, .{ .sub_path = js_path, .data =
        \\function again() { Promise.resolve().then(again); }
        \\again();
    });
    try expectRejectedReload(io, exe, pid);
    try expectLivePrefix(@src().line, io, second.stderr.?, "termole: reload failed (ScriptTimeout)\n");
    try reloadKey(plain, c.VK_F7);
    try expectLivePrefix(@src().line, io, second.stderr.?, "termole: script callback failed (ScriptTimeout)\n");
    var fourth = try std.process.spawn(io, options);
    defer fourth.kill(io);
    try waitTitle(id, "ready-4");
    try expectResumed(id, plain, "callback timeout");
    try waitTitle(id, "ready-3");
    fourth.kill(io);
    _ = try windows(id, 2);
    // The old shortcut can still read the departed peer's last shared write.
    try reloadKey(plain, c.VK_F9);
    try waitTitle(id, "peer-4");
    try waitTitle(id, "ready-3");
    try dir.writeFile(io, .{ .sub_path = js_path, .data = source });
    var reload = try std.process.spawn(io, .{ .argv = &.{ exe, "reload", pid } });
    defer reload.kill(io);
    if (c.WaitForSingleObject(reload.id.?, 10000) != 0) return error.ReloadTimeout;
    const result = try reload.wait(io);
    if (result != .exited or result.exited != 0) return error.ReloadFailed;
    try waitTitle(id, "reload-1");
    try waitTitle(id, "reload-2");
    if (c.GetWindowLongW(plain, c.GWL_STYLE) & c.WS_CAPTION == 0) return error.ReloadCaption;
    second.kill(io);
    third.kill(io);
    _ = try windows(id, 0);

    try checkPipeEof(io, a, exe, self, pid, id, &captures);
    const marker = try std.fmt.allocPrint(a, ".zig-cache/pipe-{s}.txt", .{pid});
    const file = try cwd.createFile(io, marker, .{ .exclusive = true });
    file.close(io);
    defer cwd.deleteFile(io, marker) catch {};
    const sink = try cwd.realPathFileAlloc(io, self, a);
    const target_path = try cwd.realPathFileAlloc(io, marker, a);
    const reported = try cwd.realPathFileAlloc(io, "tests", a);
    std.mem.replaceScalar(u8, reported, '\\', '/');
    const other_marker = try std.fmt.allocPrint(a, "{s}.second", .{marker});
    (try cwd.createFile(io, other_marker, .{ .exclusive = true })).close(io);
    defer cwd.deleteFile(io, other_marker) catch {};
    const other_path = try cwd.realPathFileAlloc(io, other_marker, a);
    const first_cmd = try std.fmt.allocPrint(a, "[\"{s}\" --pipe-sink \"{s}\"]", .{ sink, target_path });
    const second_cmd = try std.fmt.allocPrint(a, "[\"{s}\" --pipe-sink \"{s}\"]", .{ sink, other_path });
    const pipes_path = try std.fmt.allocPrint(a, "{s}.toml", .{marker});
    {
        const pipe_config = try cwd.createFile(io, pipes_path, .{ .exclusive = true });
        defer pipe_config.close(io);
        try pipe_config.writeStreamingAll(io, try std.fmt.allocPrint(a,
            \\[colors]
            \\foreground = "00ff00"
            \\background = "000000"
            \\[key-bindings]
            \\pipe-visible = ['''{s} F7''', '''{s} F8 F9''']
            \\[mouse-bindings]
            \\pipe-visible = ['''{s} BTN_EXTRA''', '''{s} BTN_EXTRA-2''']
        , .{ second_cmd, first_cmd, first_cmd, second_cmd }));
    }
    defer cwd.deleteFile(io, pipes_path) catch {};
    const override_targets = try std.fmt.allocPrint(a, "key-bindings.pipe-visible=['''{s} F7''', '''{s} F8 F9''']", .{ first_cmd, second_cmd });
    var held = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "--hold", "-T", "held terminal", "-o", "mouse-bindings.quit=BTN_SIDE", "-o", "locked-title=yes", "-c", pipes_path, "-o", override_targets, "-D", "src", "-e", sink, "--sixel-probe", reported }, .stderr = .pipe });
    defer held.kill(io);
    try waitTitle(id, "held terminal");
    if (c.WaitForSingleObject(held.id.?, 500) != c.WAIT_TIMEOUT) return error.PrematureClose;
    const held_hwnd = try windows(id, 1);
    try isolateProbeInput(held_hwnd);
    captures.check(held_hwnd, "held terminal", 0x00ff00);
    try reloadKey(held_hwnd, c.VK_F7);
    try expectLivePrefix(@src().line, io, held.stderr.?, "termole: pipe process exited (23)\n");
    const received = try cwd.readFileAlloc(io, marker, a, .limited(2048));
    if (!std.mem.eql(u8, received, "tests|END")) return error.PipeSnapshotMismatch;
    {
        var reapply = try std.process.spawn(io, .{ .argv = &.{ exe, "reload", pid } });
        defer reapply.kill(io);
        if (c.WaitForSingleObject(reapply.id.?, 10000) != 0) return error.ReloadTimeout;
        const reapplied = try reapply.wait(io);
        if (reapplied != .exited or reapplied.exited != 0 or try windows(id, 1) != held_hwnd) return error.ReloadFailed;
    }
    try reloadKey(held_hwnd, c.VK_F9);
    expectLivePrefix(@src().line, io, held.stderr.?, "termole: pipe process exited (23)\n") catch |err| {
        const snapshot = try cwd.readFileAlloc(io, other_marker, a, .limited(2048));
        std.debug.print("F9 after reload: receiver bytes={d} expected_data={} window={} enabled={} foreground={}\n", .{
            snapshot.len, std.mem.eql(u8, snapshot, "tests|END"), c.IsWindow(held_hwnd) != 0, c.IsWindowEnabled(held_hwnd) != 0, c.GetForegroundWindow() == held_hwnd,
        });
        return err;
    };
    if (!std.mem.eql(u8, try cwd.readFileAlloc(io, other_marker, a, .limited(2048)), "tests|END")) return error.PipeSecondTarget;
    for ([_][]const u8{ marker, other_marker }, [_]c.UINT{ c.WM_XBUTTONDOWN, c.WM_XBUTTONDBLCLK }) |path, message| {
        try cwd.writeFile(io, .{ .sub_path = path, .data = "" });
        if (c.PostMessageW(held_hwnd, message, c.XBUTTON2 << 16, 0) == 0) return error.PipeShortcut;
        try expectLivePrefix(@src().line, io, held.stderr.?, "termole: pipe process exited (23)\n");
        if (!std.mem.eql(u8, try cwd.readFileAlloc(io, path, a, .limited(2048)), "tests|END")) return error.PipeMouseTarget;
    }
    if (c.PostMessageW(try windows(id, 1), c.WM_XBUTTONDOWN, c.XBUTTON1 << 16, 0) == 0 or c.WaitForSingleObject(held.id.?, 10000) != 0) return error.CloseTimeout;
    const held_status = try held.wait(io);
    if (held_status != .exited or held_status.exited != 57) return error.HoldStatus;
    _ = try windows(id, 0);
    const actions = [_][]const u8{ "visible", "scrollback", "command-output", "selected" };
    var shortcuts: [actions.len][]const u8 = undefined;
    for (actions, 0..) |action, i| shortcuts[i] = try std.fmt.allocPrint(a, "key-bindings.pipe-{s}=[\"{s}\" --pipe-sink \"{s}\" --exact] F{d}", .{ action, sink, target_path, 7 + i });
    for ([_]bool{ true, false }) |hosted| {
        const pipe_args = [_][]const u8{ "--hold", "--script", selection_script, "-W", "47x13", "-D", "src", "-o", shortcuts[0], "-o", shortcuts[1], "-o", shortcuts[2], "-o", shortcuts[3], "-o", "key-bindings.search-start=F4", "-o", "search-bindings.find-prev=F3", "-o", "search-bindings.find-next=F2", "--", sink, "--pipe-source" };
        const client_args = [_][]const u8{ exe, "--client", pid } ++ pipe_args;
        const direct_args = [_][]const u8{exe} ++ pipe_args;
        var pipe_client = try std.process.spawn(io, .{ .argv = if (hosted) &client_args else &direct_args, .stderr = .pipe });
        defer pipe_client.kill(io);
        const owner = if (hosted) id else c.GetProcessId(pipe_client.id.?);
        try waitTitle(owner, "pipe-source-ready");
        const pipe_hwnd = try windows(owner, 1);
        try isolateProbeInput(pipe_hwnd);
        const empty_search = "Find [0/0]    —  Termole";
        try reloadKey(pipe_hwnd, c.VK_F4);
        try waitTitle(owner, empty_search);
        if (c.PostMessageW(pipe_hwnd, c.WM_CHAR, 'd', 1) == 0) return error.SearchInput;
        try waitTitle(owner, "Find [1/3]  d  —  Termole");
        try reloadKey(pipe_hwnd, c.VK_BACK);
        try waitTitle(owner, empty_search);
        if (c.PostMessageW(pipe_hwnd, c.WM_CHAR, 'D', 1) == 0) return error.SearchInput;
        try waitTitle(owner, "Find [1/2]  D  —  Termole");
        try reloadKey(pipe_hwnd, c.VK_F3);
        try waitTitle(owner, "Find [2/2]  D  —  Termole");
        try reloadKey(pipe_hwnd, c.VK_ESCAPE);
        try waitTitle(owner, "pipe-source-ready");
        try reloadKey(pipe_hwnd, c.VK_F4);
        try waitTitle(owner, empty_search);
        try reloadKey(pipe_hwnd, c.VK_F3);
        try waitTitle(owner, "Find [1/2]  D  —  Termole");
        try reloadKey(pipe_hwnd, c.VK_ESCAPE);
        try waitTitle(owner, "pipe-source-ready");
        try reloadKey(pipe_hwnd, c.VK_F4);
        try waitTitle(owner, empty_search);
        try reloadKey(pipe_hwnd, c.VK_F2);
        try waitTitle(owner, "Find [2/2]  D  —  Termole");
        try reloadKey(pipe_hwnd, c.VK_ESCAPE);
        try waitTitle(owner, "pipe-source-ready");
        const visible = "ABCDE\n末尾\nprompt\n1\n2\n3\n4\n5\n6\n7\n8\n9\nEND";
        const snapshots = [_][]const u8{ visible, "> cmd\n历史\n" ++ visible, "历史\nABCDE\n末尾\n", "BCD" };
        for (actions, snapshots, 0..) |action, expected, i| {
            if (i == 3) {
                try reloadKey(pipe_hwnd, c.VK_F6);
                try waitTitle(owner, "pipe-selected-ready");
            }
            try reloadKey(pipe_hwnd, @intCast(c.VK_F7 + i));
            try expectLivePrefix(@src().line, io, pipe_client.stderr.?, "termole: pipe process exited (23)\n");
            const actual = try cwd.readFileAlloc(io, marker, a, .limited(2048));
            if (!std.mem.startsWith(u8, actual, "src|") or !std.mem.eql(u8, actual[4..], expected)) {
                std.debug.print("pipe-{s} received {s}\n", .{ action, actual });
                return error.PipeSnapshotMismatch;
            }
        }
        if (c.PostMessageW(pipe_hwnd, c.WM_CLOSE, 0, 0) == 0 or c.WaitForSingleObject(pipe_client.id.?, 10000) != 0) return error.CloseTimeout;
        const source_status = try pipe_client.wait(io);
        if (source_status != .exited or source_status.exited != 58) return error.HoldStatus;
        _ = try windows(owner, 0);
    }
    var keys = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "-o", "text-bindings.a=Return", "-o", "text-bindings.b=KP_Enter", "-o", "text-bindings.c=Left", "-o", "text-bindings.d=KP_Left", "-o", "text-bindings.e=KP_7", "-o", "text-bindings.f=semicolon", "-o", "text-bindings.g=quoteleft", "-o", "text-bindings.h=quoteright", "-o", "text-bindings.i=R1", "-o", "text-bindings.中文\\x00\\x1b[A=F10 L1", "-o", "mouse-bindings.noop=BTN_SIDE BTN_EXTRA", "--", self, "--keypad-probe" } });
    defer keys.kill(io);
    waitTitle(id, "wheel-probe-ready") catch |err| {
        var keypad_status: u32 = 0;
        _ = c.GetExitCodeProcess(keys.id.?, &keypad_status);
        std.debug.print("keypad client status (round/offset/expected/actual) {x:0>8}\n", .{keypad_status});
        if (windows(id, 1)) |hwnd| {
            var stage_title: [128]u16 = undefined;
            const stage_len = c.GetWindowTextW(hwnd, &stage_title, stage_title.len);
            if (stage_len > 0) std.debug.print("keypad stage {s}\n", .{try std.unicode.utf16LeToUtf8Alloc(a, stage_title[0..@intCast(stage_len)])});
        } else |_| {}
        return err;
    };
    const wheel_window = try windows(id, 1);
    for ([_]i16{ 39, 1, -40 }, "abc") |delta, marker_byte| {
        const units: u16 = @bitCast(delta);
        if (c.PostMessageW(wheel_window, c.WM_MOUSEWHEEL, @as(usize, units) << 16, 0) == 0 or
            c.PostMessageW(wheel_window, c.WM_CHAR, marker_byte, 1) == 0) return error.WheelPost;
    }
    inline for (.{ "wheel-disabled", "wheel-application" }) |title| {
        try waitTitle(id, title);
        for ([_]i16{ 40, -40 }, "de") |delta, marker_byte| {
            const units: u16 = @bitCast(delta);
            if (c.PostMessageW(wheel_window, c.WM_MOUSEWHEEL, @as(usize, units) << 16, 0) == 0 or
                c.PostMessageW(wheel_window, c.WM_CHAR, marker_byte, 1) == 0) return error.WheelPost;
        }
    }
    waitTitle(id, "keypad-probe-ready") catch |err| {
        var wheel_status: u32 = 0;
        if (c.GetExitCodeProcess(keys.id.?, &wheel_status) != 0)
            std.debug.print("wheel client status (offset/expected/actual) {x:0>8}\n", .{wheel_status});
        return err;
    };
    const key_window = try windows(id, 1);
    // Mouse reporting uses whole detents even with a local multiplier of 3.
    var origin = c.POINT{ .x = 1, .y = 1 };
    if (c.ClientToScreen(key_window, &origin) == 0) return error.WheelPosition;
    const screen = (@as(isize, origin.y) << 16) | @as(u16, @truncate(@as(u32, @bitCast(origin.x))));
    for ("ghi") |marker_byte| {
        if (c.PostMessageW(key_window, c.WM_MOUSEWHEEL, 40 << 16, screen) == 0 or
            c.PostMessageW(key_window, c.WM_CHAR, marker_byte, 1) == 0) return error.WheelPost;
    }
    for ([_]struct { usize, isize }{
        .{ c.VK_RETURN, 0x1c }, .{ c.VK_RETURN, 0x11c }, .{ c.VK_LEFT, 0x14b },   .{ c.VK_LEFT, 0x4b }, .{ c.VK_NUMPAD7, 0x47 }, .{ c.VK_OEM_1, 0x27 }, .{ c.VK_OEM_3, 0x29 },
        .{ c.VK_OEM_7, 0x28 },  .{ c.VK_F21, 0x6d },     .{ c.VK_NUMPAD1, 0x4f }, .{ c.VK_F10, 0x44 },  .{ c.VK_F11, 0x57 },     .{ c.VK_F13, 0x64 },   .{ c.VK_F15, 0x66 },
        .{ c.VK_F24, 0x76 },
    }) |event| {
        const scan = (event[1] << 16) | 1;
        if (c.PostMessageW(key_window, c.WM_KEYDOWN, event[0], scan) == 0 or c.PostMessageW(key_window, c.WM_KEYUP, event[0], scan | 0xc0000000) == 0) return error.KeypadPost;
    }
    for ([_]usize{ c.XBUTTON1, c.XBUTTON2 }) |side| {
        for ([_]usize{ 0, c.MK_SHIFT }) |modifier| {
            const flags = (side << 16) | modifier;
            if (c.PostMessageW(key_window, c.WM_XBUTTONDOWN, flags, 0) == 0 or
                c.PostMessageW(key_window, c.WM_XBUTTONUP, flags, 0) == 0) return error.SidePost;
        }
    }
    // A menu or another window can take capture before the physical releases.
    // The marker must follow both synthetic releases, with no later duplicates.
    for ([_]c.UINT{ c.WM_LBUTTONDOWN, c.WM_RBUTTONDOWN, c.WM_CANCELMODE }) |msg| {
        if (c.PostMessageW(key_window, msg, 0, 0) == 0) return error.CapturePost;
    }
    if (c.PostMessageW(key_window, c.WM_CHAR, '!', 1) == 0 or
        c.PostMessageW(key_window, c.WM_LBUTTONUP, 0, 0) == 0 or
        c.PostMessageW(key_window, c.WM_RBUTTONUP, 0, 0) == 0) return error.CapturePost;
    if (c.PostMessageW(key_window, c.WM_SYSCHAR, 'x', 0x20000001) == 0) return error.KeypadPost;
    try waitTitle(id, "kitty-probe-ready");
    if (c.PostMessageW(key_window, c.WM_IME_STARTCOMPOSITION, 0, 0) == 0 or
        c.PostMessageW(key_window, c.WM_KEYUP, c.VK_SHIFT, 0xc0360001) == 0 or
        c.PostMessageW(key_window, c.WM_KEYUP, c.VK_CONTROL, 0xc01d0001) == 0 or
        c.PostMessageW(key_window, c.WM_IME_ENDCOMPOSITION, 0, 0) == 0 or
        c.PostMessageW(key_window, c.WM_KEYDOWN, c.VK_SPACE, 0x00390001) == 0 or
        c.PostMessageW(key_window, c.WM_KEYDOWN, c.VK_SPACE, 0x40390001) == 0 or
        c.PostMessageW(key_window, c.WM_KEYUP, c.VK_SPACE, 0xc0390001) == 0 or
        c.PostMessageW(key_window, c.WM_KEYUP, c.VK_APPS, 0xc15d0001) == 0 or
        c.PostMessageW(key_window, c.WM_KEYUP, c.VK_MEDIA_NEXT_TRACK, 0xc1190001) == 0 or
        c.PostMessageW(key_window, c.WM_KEYDOWN, c.VK_F24, 0x00760001) == 0 or
        c.PostMessageW(key_window, c.WM_KEYDOWN, c.VK_F24, 0x40760001) == 0 or
        c.PostMessageW(key_window, c.WM_KEYUP, c.VK_F24, 0xc0760001) == 0 or
        c.PostMessageW(key_window, c.WM_CHAR, '!', 1) == 0) return error.KittyPost;
    if (c.WaitForSingleObject(keys.id.?, 10000) != 0) return error.KeypadTimeout;
    const key_status = try keys.wait(io);
    if (key_status != .exited or key_status.exited != 43) {
        std.debug.print("keyboard probe {any}\n", .{key_status});
        return error.KeypadMismatch;
    }

    // A single scripted window manages two peers that never loaded scripts.
    var shell = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "-D", "src", "-o", "environment.TERMOLE_CHILD_MARK=from peer", "--", "cmd.exe", "/d", "/q" } });
    defer shell.kill(io);
    var pipe = try start(io, exe, pid, "src", "Start-Sleep -Seconds 60");
    defer pipe.kill(io);
    _ = try windows(id, 2);
    var controller = try std.process.spawn(io, .{ .argv = &.{ exe, "--client", pid, "--script", control, "--", "cmd.exe", "/d", "/q" } });
    defer controller.kill(io);
    try waitTitle(id, "controller-ok");
    if (c.WaitForSingleObject(shell.id.?, 10000) != 0 or c.WaitForSingleObject(pipe.id.?, 10000) != 0) return error.ControlTimeout;
    const shell_status = try shell.wait(io);
    const pipe_status = try pipe.wait(io);
    if (shell_status != .exited or shell_status.exited != 43 or pipe_status != .exited or pipe_status.exited != 1)
        return error.ControlStatus;
    _ = try windows(id, 1);
    if (captures.failures != 0) return error.DesktopCaptureFailures;
}
