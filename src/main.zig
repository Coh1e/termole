// VT extensions handled by Termole can trigger upstream parser warnings.
// Keep diagnostics out of the child standard streams.
pub const std_options: std.Options = .{ .log_level = .err };
const std = @import("std");
const win = std.os.windows;
const H = win.HANDLE;
const window = @import("window.zig");
pub const testIsolatedClipboard = window.testIsolatedClipboard;
const server = @import("server.zig");
const log = @import("log.zig");
const Config = @import("config.zig");
test {
    _ = server;
    _ = window;
    _ = Config;
    _ = @import("regex.zig");
    _ = @import("script.zig");
}

extern "kernel32" fn GetCurrentProcess() H;
extern "kernel32" fn OpenProcess(u32, i32, u32) ?H;
extern "kernel32" fn GetProcessTimes(H, *u64, *u64, *u64, *u64) i32;
extern "kernel32" fn CloseHandle(H) i32;
extern "kernel32" fn ExitProcess(u32) noreturn;
extern "kernel32" fn AttachConsole(u32) i32;
extern "kernel32" fn GetStdHandle(u32) ?H;
extern "kernel32" fn SetStdHandle(u32, H) i32;
extern "kernel32" fn GetFileType(H) u32;
extern "ole32" fn CoInitializeEx(?*anyopaque, u32) i32;
extern "ole32" fn CoUninitialize() void;

fn attachCaller() void {
    // AttachConsole can replace standard handles. Keep redirected pipes and
    // files, including independent stderr for Pipe diagnostics.
    const slots = [_]u32{ 0xfffffff6, 0xfffffff5, 0xfffffff4 };
    var saved: [3]?H = @splat(null);
    for (slots, &saved) |slot, *dst| {
        const handle = GetStdHandle(slot) orelse continue;
        if (GetFileType(handle) != 0) dst.* = handle;
    }
    if (AttachConsole(0xffffffff) == 0) return;
    for (slots, saved) |slot, item| {
        if (item) |handle| _ = SetStdHandle(slot, handle);
    }
}

fn created(process: H) !u64 {
    var times: [4]u64 = undefined;
    if (GetProcessTimes(process, &times[0], &times[1], &times[2], &times[3]) == 0)
        return error.ProcessTimeUnavailable;
    return times[0];
}

fn openCaller() !H {
    var info: win.PROCESS.BASIC_INFORMATION = undefined;
    const self = GetCurrentProcess();
    if (win.ntdll.NtQueryInformationProcess(self, .BasicInformation, &info, @sizeOf(@TypeOf(info)), null) != .SUCCESS)
        return error.CallerUnavailable;
    const pid = std.math.cast(u32, info.InheritedFromUniqueProcessId) orelse return error.CallerUnavailable;
    const caller = OpenProcess(0x101000, 0, pid) orelse return error.CallerUnavailable;
    errdefer _ = CloseHandle(caller);
    // A recycled PID must not extend the lifetime of this task.
    if (try created(caller) > try created(self)) return error.CallerExited;
    return caller;
}

const usage = "termole [--borderless] [-c FILE] [--script FILE] [-o [SECTION.]KEY=VALUE]... [--working-directory DIR] [-W COLSxROWS | -w WIDTHxHEIGHT] [-m | -F] [-H | --pipe [--stderr]] [[-- | -e] PROGRAM [ARG ...]]\ntermole [OPTIONS] [--pipe [--stderr]] [--borderless] --js FILE [-- ARGS...]\ntermole --check-config [OPTIONS...]\ntermole reload PID\n-c, --config FILE    -o, --override [SECTION.]KEY=VALUE    -C, --check-config\n-f, --font FONT    -t, --term TERM    -T, --title TITLE    -a, --app-id ID\n-H, --hold (without --pipe)    -e PROGRAM [ARG ...]\n";

// Save the UTF-16 offset before decoding each possible option. A positional
// command must include the executable's original quotes in CreateProcessW.
fn nextOption(args: *std.process.Args.Iterator.Windows, start: *usize) ?[:0]const u8 {
    start.* = args.index;
    return args.next();
}

fn run(io: std.Io, a: std.mem.Allocator, line: []const u16, peer: ?server.Peer) anyerror!u32 {
    // The Windows 10 1809 ICU entry points require COM on each calling
    // thread. Server requests run on independent window threads.
    const com = CoInitializeEx(null, 2);
    if (com < 0 and com != @as(i32, @bitCast(@as(u32, 0x80010106)))) return error.ComInitializationFailed;
    defer if (com >= 0) CoUninitialize();
    var args = try std.process.Args.Iterator.Windows.init(a, line);
    defer args.deinit();
    _ = args.next();
    var source = Config.Source{ .io = io, .path = null };
    var overrides: std.ArrayList([]const u8) = .empty;
    defer overrides.deinit(a);
    var dedicated: std.ArrayList([]const u8) = .empty;
    defer dedicated.deinit(a);
    var check_config = false;
    var option_start: usize = undefined;
    var first = nextOption(&args, &option_start);
    var pid_target: ?u32 = null;
    var client_environment = false;
    var serve = false;
    var no_syslog = false;
    var print_pid: ?[]const u8 = null;
    while (first) |flag| {
        if (try log.option(flag, &args)) {
            first = nextOption(&args, &option_start);
            continue;
        } else if (std.mem.eql(u8, flag, "-S") or std.mem.eql(u8, flag, "--log-no-syslog")) {
            no_syslog = true;
        } else if (std.mem.eql(u8, flag, "--server") or std.mem.eql(u8, flag, "-s")) {
            if (serve) return error.Usage;
            serve = true;
        } else if (std.mem.eql(u8, flag, "-p") or std.mem.eql(u8, flag, "--print-pid") or std.mem.startsWith(u8, flag, "--print-pid=")) {
            if (print_pid != null) return error.Usage;
            const target = if (std.mem.startsWith(u8, flag, "--print-pid=")) flag["--print-pid=".len..] else args.next() orelse return error.Usage;
            if (target.len == 0) return error.Usage;
            print_pid = target;
        } else break;
        first = nextOption(&args, &option_start);
    }
    if (serve or print_pid != null or no_syslog) {
        if (!serve or peer != null or first != null) return error.Usage;
        try window.register();
        return server.serve(io, print_pid, run);
    }
    if (std.mem.eql(u8, first orelse "", "--client")) {
        const pid = std.fmt.parseInt(u32, args.next() orelse return error.Usage, 10) catch return error.Usage;
        if (pid == 0) return error.Usage;
        if (peer == null) pid_target = pid;
        first = nextOption(&args, &option_start);
    } else if (peer != null) return error.Usage;
    var piped = false;
    var redirect = false;
    options: while (first) |flag| {
        if (try log.option(flag, &args)) {
            first = nextOption(&args, &option_start);
            continue;
        }
        inline for (.{ .{ "-f", "font" }, .{ "-t", "term" }, .{ "-T", "title" }, .{ "-a", "app-id" }, .{ "-a", "class" } }) |opt| {
            const long = "--" ++ opt[1];
            const value = if (std.mem.eql(u8, flag, opt[0]) or std.mem.eql(u8, flag, long))
                args.next() orelse return error.Usage
            else if (std.mem.startsWith(u8, flag, long ++ "="))
                flag[long.len + 1 ..]
            else
                null;
            if (value) |v| {
                const key = if (comptime std.mem.eql(u8, opt[1], "class")) "app-id" else opt[1];
                try dedicated.append(a, try std.fmt.allocPrint(a, key ++ "={s}", .{v}));
                first = nextOption(&args, &option_start);
                continue :options;
            }
        }
        if (std.mem.eql(u8, flag, "--js") and source.tui_path == null) {
            source.tui_path = args.next() orelse return error.Usage;
        } else if (std.mem.eql(u8, flag, "--borderless") and !source.borderless) {
            source.borderless = true;
        } else if (std.mem.eql(u8, flag, "--pipe")) {
            if (piped) return error.Usage;
            piped = true;
        } else if (std.mem.eql(u8, flag, "--stderr")) {
            if (redirect) return error.Usage;
            redirect = true;
        } else if (std.mem.eql(u8, flag, "-N") or std.mem.eql(u8, flag, "--no-wait")) {
            if (pid_target == null and peer == null) return error.Usage;
            source.no_wait = true;
        } else if (std.mem.eql(u8, flag, "-E") or std.mem.eql(u8, flag, "--client-environment")) {
            if (pid_target == null and peer == null) return error.Usage;
            client_environment = true;
        } else if (std.mem.eql(u8, flag, "-C") or std.mem.eql(u8, flag, "--check-config")) {
            if (check_config or pid_target != null or peer != null) return error.Usage;
            check_config = true;
        } else if (std.mem.eql(u8, flag, "-L") or std.mem.eql(u8, flag, "--login-shell")) {
            try dedicated.append(a, "login-shell=true");
        } else if (std.mem.eql(u8, flag, "-H") or std.mem.eql(u8, flag, "--hold")) {
            source.hold = true;
        } else if (std.mem.eql(u8, flag, "-o") or std.mem.eql(u8, flag, "--override")) {
            try overrides.append(a, args.next() orelse return error.Usage);
        } else if (std.mem.startsWith(u8, flag, "--override=")) {
            try overrides.append(a, flag["--override=".len..]);
        } else if ((std.mem.eql(u8, flag, "--config") or std.mem.eql(u8, flag, "-c")) and source.path == null) {
            source.path = args.next() orelse return error.Usage;
        } else if (std.mem.startsWith(u8, flag, "--config=") and source.path == null) {
            source.path = flag["--config=".len..];
        } else if (std.mem.eql(u8, flag, "--script") and source.js_path == null) {
            source.js_path = args.next() orelse return error.Usage;
        } else if ((std.mem.eql(u8, flag, "--working-directory") or std.mem.eql(u8, flag, "-D")) and source.working_directory == null) {
            source.working_directory = args.next() orelse return error.Usage;
        } else if (std.mem.startsWith(u8, flag, "--working-directory=") and source.working_directory == null) {
            source.working_directory = flag["--working-directory=".len..];
        } else if (std.mem.eql(u8, flag, "-m") or std.mem.eql(u8, flag, "--maximized")) {
            source.initial_mode = .maximized;
        } else if (std.mem.eql(u8, flag, "-F") or std.mem.eql(u8, flag, "--fullscreen")) {
            source.initial_mode = .fullscreen;
        } else if (source.initial_size == null and (std.mem.eql(u8, flag, "-W") or std.mem.eql(u8, flag, "--window-size-chars") or
            std.mem.eql(u8, flag, "-w") or std.mem.eql(u8, flag, "--window-size-pixels")))
        {
            const pixels = std.mem.eql(u8, flag, "-w") or std.mem.eql(u8, flag, "--window-size-pixels");
            source.initial_size = Config.WindowSize.fromString(args.next() orelse return error.Usage, pixels) catch return error.Usage;
        } else if (source.initial_size == null and (std.mem.startsWith(u8, flag, "--window-size-chars=") or std.mem.startsWith(u8, flag, "--window-size-pixels="))) {
            const sep = std.mem.indexOfScalar(u8, flag, '=').?;
            source.initial_size = Config.WindowSize.fromString(flag[sep + 1 ..], std.mem.startsWith(u8, flag, "--window-size-pixels=")) catch return error.Usage;
        } else break;
        first = nextOption(&args, &option_start);
    }
    if (source.tui_path != null) {
        if (check_config or source.hold or source.no_wait) return error.Usage;
        if (first) |sep| {
            if (!std.mem.eql(u8, sep, "--")) return error.Usage;
            var values: std.ArrayList([]const u8) = .empty;
            while (args.next()) |arg| try values.append(a, arg);
            source.tui_args = values.items;
            first = null;
        }
    }
    if (redirect and !piped) return error.Usage;
    if (piped and (check_config or source.hold or source.no_wait or (first == null and source.tui_path == null))) return error.Usage;
    try overrides.appendSlice(a, dedicated.items);
    source.overrides = overrides.items;
    if (check_config) {
        if (first != null) return error.Usage;
        source.discover(a) catch |err| {
            log.write(.err, @import("script.zig").diagnostic(err));
            return 230;
        };
        var runtime = Config.Runtime{};
        defer runtime.deinit();
        const cfg = source.load(a, &runtime) catch |err| {
            log.write(.err, @import("script.zig").diagnostic(err));
            return 230;
        };
        defer cfg.context.deinit();
        log.write(.info, "configuration valid");
        return 0;
    }
    if (peer) |p| {
        source.client_directory = p.cwd;
        if (client_environment != (p.environment != null)) return error.InvalidRequest;
        source.client_environment = p.environment;
        if (source.path) |path| source.path = try std.fs.path.resolveAlloc(a, &.{ p.cwd, path });
        if (source.tui_path) |path| source.tui_path = try std.fs.path.resolveAlloc(a, &.{ p.cwd, path });
        if (source.js_path) |path| source.js_path = try std.fs.path.resolveAlloc(a, &.{ p.cwd, path });
    }
    const mode = first orelse "";
    if (piped and std.mem.eql(u8, mode, "reload")) return error.Usage;
    if (std.mem.eql(u8, mode, "-v") or std.mem.eql(u8, mode, "--version")) {
        if (peer != null) return error.Usage;
        try std.Io.File.stdout().writeStreamingAll(io, "termole " ++ @import("metadata").version ++ "\n");
        return 0;
    }
    if (std.mem.eql(u8, mode, "--licenses")) {
        if (peer != null or args.next() != null) return error.Usage;
        inline for (.{ "project-license", "notices", "vt-license", "uucode-LICENSE.md", "LICENSE_Bjoern_Hoehrmann", "LICENSE_unicode", "wuffs-LICENSE-MIT", "highway-LICENSE-BSD3", "simdutf-LICENSE-MIT", "js-license", "toml-license", "console-license" }) |name| {
            try std.Io.File.stdout().writeStreamingAll(io, "\n--- " ++ name ++ " ---\n" ++ @embedFile(name) ++ "\n");
        }
        return 0;
    }
    if (std.mem.eql(u8, mode, "--help") or std.mem.eql(u8, mode, "-h")) {
        if (peer != null) return error.Usage;
        try std.Io.File.stdout().writeStreamingAll(io, "termole --server [--print-pid FILE|1|2]\n-s, --server    -p, --print-pid FILE|1|2\ntermole --client PID [OPTIONS...]\n-E, --client-environment    -N, --no-wait (client without --pipe)\n" ++ usage ++
            "--pipe    connect caller stdin/stdout (requires PROGRAM or --js)    --stderr    also redirect stderr\n--class ID (alias for --app-id)    -D, --working-directory DIR\n" ++
            "-W, --window-size-chars COLSxROWS    -w, --window-size-pixels WIDTHxHEIGHT\n" ++
            "-m, --maximized    -F, --fullscreen    -L, --login-shell\n" ++
            "-d, --log-level info|warning|error|none    -l, --log-colorize[=never|always|auto]\n" ++
            "-S, --log-no-syslog (Server only)    -h, --help    -v, --version    --licenses\n");
        return 0;
    }
    if (std.mem.eql(u8, mode, "reload")) {
        if (peer != null or pid_target != null or source.hold) return error.Usage;
        if (source.overrides.len != 0 or source.path != null or source.js_path != null or source.initial_size != null or source.initial_mode != null or source.working_directory != null)
            return error.Usage;
        const digits = args.next() orelse return error.Usage;
        for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.Usage;
        const pid = std.fmt.parseInt(u32, digits, 10) catch return error.Usage;
        if (pid == 0 or args.next() != null) return error.Usage;
        try window.reloadProcess(pid);
        return 0;
    }
    const separator = std.mem.eql(u8, mode, "--") or std.mem.eql(u8, mode, "-e");
    if (first != null and !separator and (mode.len == 0 or mode[0] == '-')) return error.Usage;
    // Preserve the child's original Windows quoting, including empty arguments.
    const start = if (separator) args.index else option_start;
    const tail = std.mem.trimStart(u16, args.cmd_line[start..], &.{ ' ', '\t' });
    if (separator and (args.next() orelse return error.Usage).len == 0) return error.Usage;
    const command = if (first != null) try std.unicode.wtf16LeToWtf8Alloc(a, tail) else null;
    if (pid_target == null) try source.discover(a);
    if (peer == null and pid_target == null) try window.register();
    const ConsoleOutput = @import("session").ConsoleOutput;
    var output: ?ConsoleOutput = null;
    var diagnostic: ?ConsoleOutput = null;
    defer if (output) |relay| relay.finish();
    defer if (diagnostic) |relay| relay.finish();
    var connection = if (piped) try connectStreams(peer, redirect) else null;
    defer if (connection) |p| {
        _ = CloseHandle(p.caller);
        // Only the server owns duplicated stream handles. Local stdio is borrowed.
        if (peer != null) {
            _ = CloseHandle(p.streams.stdin);
            _ = CloseHandle(p.streams.stdout);
            if (p.streams.stderr) |h| _ = CloseHandle(h);
        }
    };
    if (peer == null) {
        if (connection) |*p| {
            p.streams.stdout = try ConsoleOutput.connect(&output, p.streams.stdout);
            if (p.streams.stderr) |h| p.streams.stderr = try ConsoleOutput.connect(&diagnostic, h);
        }
    }
    if (pid_target) |pid| return server.request(io, pid, line, connection, client_environment);
    return window.run(source, command, connection, peer);
}

fn connectStreams(peer: ?server.Peer, redirect: bool) !@import("session").PipeConnection {
    if (peer) |p| {
        const caller = try p.duplicate(0);
        errdefer _ = CloseHandle(caller);
        const input = try p.duplicate(1);
        errdefer _ = CloseHandle(input);
        const output = try p.duplicate(2);
        errdefer _ = CloseHandle(output);
        return .{ .caller = caller, .streams = .{
            .stdin = input,
            .stdout = output,
            .stderr = if (redirect) try p.duplicate(3) else null,
        } };
    }
    return .{ .caller = try openCaller(), .streams = .{
        .stdin = std.Io.File.stdin().handle,
        .stdout = std.Io.File.stdout().handle,
        .stderr = if (redirect) std.Io.File.stderr().handle else null,
    } };
}

pub fn main(init: std.process.Init) void {
    attachCaller();
    log.init();
    const code = run(init.io, init.arena.allocator(), init.minimal.args.vector, null) catch |err| {
        if (err == error.Usage) {
            log.finish();
            std.debug.print(usage, .{});
            ExitProcess(2);
        }
        log.write(.err, @import("script.zig").diagnostic(err));
        log.finish();
        ExitProcess(1);
    };
    log.finish();
    ExitProcess(code);
}
