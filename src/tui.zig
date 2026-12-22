//! A program realm shares only the process runtime and its execution lock.
//! Unlike a configuration script it has no host/session management API.
const std = @import("std");
const js = @import("quickjs");
const win = @import("sdk");
const script = @import("script.zig");
const Config = @import("config.zig");
const Writer = @import("session").InputWriter;
const Streams = @import("session").PipeStreams;
const Self = @This();
const Value = js.JSValue;
const none = Value{ .tag = js.JS_TAG_UNDEFINED };
const alloc = std.heap.page_allocator;
const Timer = struct { callback: Value = none, id: i32 = 0, due: u64 = 0, period: u32 = 0 };
const Event = enum { key, mouse, resize, data, end };
const Action = enum { draw, size, width, out, err, exit, timeout, interval, cancel, key, mouse, resize, data, end };

runtime: *script.Runtime,
ctx: ?*js.JSContext = null,
host: *anyopaque,
draw: *const fn (*anyopaque, []const u8) void,
cols: u16,
rows: u16,
streams: ?Streams,
request: ?[]const u8 = null,
started: ?*bool = null,
code: ?u32 = null,
handlers: [5]Value = @splat(none),
timers: [64]Timer = @splat(.{}),
next_id: i32 = 0,
ended: bool = false,
carry: [4]u8 = undefined,
pending: usize = 0,
high: ?u16 = null,
writers: [2]?*Writer = .{ null, null },

pub fn deinit(self: *Self) void {
    for (self.writers) |writer| if (writer) |q| q.destroy();
    const ctx = self.ctx orelse return;
    const acquired = self.runtime.enter();
    defer self.runtime.leave(acquired);
    for (self.handlers) |f| js.JS_FreeValue(ctx, f);
    for (self.timers) |t| js.JS_FreeValue(ctx, t.callback);
    script.discardJobs(ctx);
    js.JS_FreeContext(ctx);
}

fn number(ctx: *js.JSContext, v: Value) ?u32 {
    var n: f64 = 0;
    if (js.JS_IsNumber(v) == 0 or js.JS_ToFloat64(ctx, &n, v) != 0 or !std.math.isFinite(n) or n < 0 or n > 0x7fffffff or @floor(n) != n) return null;
    return @intFromFloat(n);
}

fn output(self: *Self, index: usize, h: win.HANDLE, bytes: []const u8) !void {
    if (self.writers[index] == null) self.writers[index] = try Writer.start(h orelse return error.InvalidStream);
    try self.writers[index].?.enqueue(bytes);
}

pub fn drained(self: *Self) !bool {
    var ready = true;
    for (self.writers) |writer| if (writer) |q| {
        if (!try q.drained()) ready = false;
    };
    return ready;
}

fn binding(comptime action: Action) type {
    return struct {
        fn call(context: ?*js.JSContext, _: Value, argc: c_int, argv: [*c]Value) callconv(.c) Value {
            const ctx = context.?;
            const self: *Self = @ptrCast(@alignCast(js.JS_GetContextOpaque(ctx).?));
            if (self.code != null) return none;
            if (action == .size) return self.dimensions();
            if (argc < 1) return js.JS_ThrowTypeError(ctx, "missing argument");
            switch (action) {
                .size => unreachable,
                .key, .mouse, .resize, .data, .end => {
                    if (js.JS_IsFunction(ctx, argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected callback");
                    const index = @backingInt(@field(Event, @tagName(action)));
                    js.JS_FreeValue(ctx, self.handlers[index]);
                    self.handlers[index] = js.JS_DupValue(ctx, argv[0]);
                },
                .timeout, .interval => {
                    const delay = if (argc < 2) 0 else number(ctx, argv[1]) orelse return js.JS_ThrowTypeError(ctx, "invalid timeout");
                    if (js.JS_IsFunction(ctx, argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected callback");
                    for (&self.timers) |*t| {
                        if (t.id != 0) continue;
                        self.next_id = std.math.add(i32, self.next_id, 1) catch break;
                        t.* = .{ .id = self.next_id, .callback = js.JS_DupValue(ctx, argv[0]), .due = win.GetTickCount64() + delay, .period = if (action == .interval) @max(delay, 1) else 0 };
                        return js.JS_NewInt32(ctx, t.id);
                    }
                    return js.JS_ThrowTypeError(ctx, "timer limit");
                },
                .cancel => {
                    const id = number(ctx, argv[0]) orelse return none;
                    for (&self.timers) |*t| if (t.id == id) {
                        js.JS_FreeValue(ctx, t.callback);
                        t.* = .{};
                        break;
                    };
                },
                .exit => self.code = number(ctx, argv[0]) orelse return js.JS_ThrowTypeError(ctx, "expected exit code"),
                .draw, .width, .out, .err => {
                    if (js.JS_IsString(argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected text");
                    var len: usize = 0;
                    const text = js.JS_ToCStringLen2(ctx, &len, argv[0], 0) orelse return .{ .tag = js.JS_TAG_EXCEPTION };
                    defer js.JS_FreeCString(ctx, text);
                    const bytes = text[0..len];
                    if (action == .width) {
                        var it = (std.unicode.Utf8View.init(bytes) catch return js.JS_ThrowTypeError(ctx, "invalid UTF-8")).iterator();
                        var n: i32 = 0;
                        while (it.nextCodepoint()) |cp| n += @import("vt").Terminal.promptWidth(cp);
                        return js.JS_NewInt32(ctx, n);
                    }
                    if (action == .draw) {
                        self.draw(self.host, bytes);
                    } else if (self.streams) |pipes| {
                        const handle = if (action == .out) pipes.stdout else pipes.stderr orelse {
                            self.draw(self.host, bytes);
                            return none;
                        };
                        self.output(@intFromBool(action == .err), handle, bytes) catch return js.JS_ThrowTypeError(ctx, "pipe write failed");
                    } else if (self.request == null) self.draw(self.host, bytes);
                },
            }
            return none;
        }
    };
}

fn dimensions(self: *Self) Value {
    const ctx = self.ctx.?;
    const obj = js.JS_NewObject(ctx);
    _ = js.JS_SetPropertyStr(ctx, obj, "cols", js.JS_NewInt32(ctx, self.cols));
    _ = js.JS_SetPropertyStr(ctx, obj, "rows", js.JS_NewInt32(ctx, self.rows));
    return obj;
}

fn install(ctx: *js.JSContext, obj: Value, comptime name: [:0]const u8, comptime action: Action) !void {
    const f = js.JS_NewCFunction2(ctx, binding(action).call, name.ptr, 1, 0, 0);
    if (js.JS_IsException(f) != 0 or js.JS_SetPropertyStr(ctx, obj, name.ptr, f) < 0) return script.exception(ctx);
}

fn object(ctx: *js.JSContext, global: Value, name: [*:0]const u8) !Value {
    const obj = js.JS_NewObject(ctx);
    if (js.JS_IsException(obj) != 0 or js.JS_SetPropertyStr(ctx, global, name, obj) < 0) return script.exception(ctx);
    return obj;
}

pub fn start(self: *Self, source: Config.Source, cfg: *const Config, path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(source.io, path, a, .limited(1024 * 1024));
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidScriptEncoding;
    const code = try a.dupeSentinel(u8, bytes, 0);
    const filename = try a.dupeSentinel(u8, path, 0);
    const acquired = self.runtime.enter();
    defer self.runtime.leave(acquired);
    if (!acquired) return error.TuiReentry;
    if (self.runtime.ptr == null) self.runtime.ptr = js.JS_NewRuntime() orelse return error.ScriptRuntime;
    const rt = self.runtime.ptr.?;
    const ctx = js.JS_NewContext(rt) orelse return error.ScriptContext;
    self.ctx = ctx;
    js.JS_SetContextOpaque(ctx, self);
    const global = js.JS_GetGlobalObject(ctx);
    defer js.JS_FreeValue(ctx, global);
    const tty = try object(ctx, global, "tty");
    try install(ctx, tty, "write", .draw);
    try install(ctx, tty, "size", .size);
    try install(ctx, tty, "width", .width);
    try install(ctx, tty, "onKey", .key);
    try install(ctx, tty, "onMouse", .mouse);
    try install(ctx, tty, "onResize", .resize);
    const stdin = try object(ctx, global, "stdin");
    try install(ctx, stdin, "onData", .data);
    try install(ctx, stdin, "onEnd", .end);
    try install(ctx, try object(ctx, global, "stdout"), "write", .out);
    try install(ctx, try object(ctx, global, "stderr"), "write", .err);
    try install(ctx, global, "exit", .exit);
    try install(ctx, global, "setTimeout", .timeout);
    try install(ctx, global, "setInterval", .interval);
    try install(ctx, global, "clearTimeout", .cancel);
    try install(ctx, global, "clearInterval", .cancel);
    const args = js.JS_NewArray(ctx);
    if (js.JS_SetPropertyStr(ctx, global, "args", args) < 0) return script.exception(ctx);
    for (source.tui_args, 0..) |arg, i| if (js.JS_SetPropertyUint32(ctx, args, @intCast(i), js.JS_NewStringLen(ctx, arg.ptr, arg.len)) < 0) return script.exception(ctx);
    const env = try object(ctx, global, "env");
    const inherited = std.process.Environ{ .block = .global };
    var map = if (source.client_environment) |base| try base.clone(a) else try inherited.createMap(a);
    if (cfg.environment) |extra| try map.putAll(&extra);
    for (map.keys(), map.values()) |name, val| {
        const z = try a.dupeSentinel(u8, name, 0);
        if (js.JS_DefinePropertyValueStr(ctx, env, z.ptr, js.JS_NewStringLen(ctx, val.ptr, val.len), js.JS_PROP_C_W_E) < 0) return script.exception(ctx);
    }
    try self.turn(.{ .eval = .{ .source = code, .name = filename } });
}

const Call = union(enum) { eval: struct { source: [:0]const u8, name: [:0]const u8 }, callback: struct { func: Value, arg: Value } };

fn turn(self: *Self, call: Call) !void {
    const ctx = self.ctx.?;
    const rt = self.runtime.ptr.?;
    var start_time = win.GetTickCount64();
    js.JS_SetInterruptHandler(rt, script.Runtime.interrupt, &start_time);
    defer js.JS_SetInterruptHandler(rt, null, null);
    var rejections = script.Rejections{ .owner = ctx };
    js.JS_SetHostPromiseRejectionTracker(rt, script.Rejections.track, &rejections);
    defer rejections.finish(rt);
    const result = switch (call) {
        .eval => |ev| blk: {
            const compiled = js.JS_Eval(ctx, ev.source.ptr, ev.source.len, ev.name.ptr, js.JS_EVAL_TYPE_GLOBAL | js.JS_EVAL_FLAG_COMPILE_ONLY);
            if (js.JS_IsException(compiled) != 0) return script.exception(ctx);
            if (self.started) |flag| flag.* = true;
            break :blk js.JS_EvalFunction(ctx, compiled);
        },
        .callback => |cb| blk: {
            var arg = cb.arg;
            break :blk js.JS_Call(ctx, cb.func, none, 1, &arg);
        },
    };
    defer js.JS_FreeValue(ctx, result);
    if (js.JS_IsException(result) != 0) return script.exception(ctx);
    try script.Runtime.drainJobs(rt, ctx, start_time);
    try rejections.check(ctx);
}

pub fn emit(self: *Self, kind: Event, data: []const u8) !void {
    if (self.code != null) return;
    const acquired = self.runtime.enter();
    defer self.runtime.leave(acquired);
    if (!acquired) return error.TuiReentry;
    const ctx = self.ctx.?;
    const handler = self.handlers[@backingInt(kind)];
    if (handler.tag == js.JS_TAG_UNDEFINED) return;
    const arg = switch (kind) {
        .resize => self.dimensions(),
        .end => none,
        .mouse => js.JS_ParseJSON(ctx, data.ptr, data.len, "mouse"),
        else => js.JS_NewStringLen(ctx, data.ptr, data.len),
    };
    defer js.JS_FreeValue(ctx, arg);
    if (js.JS_IsException(arg) != 0) return script.exception(ctx);
    const func = js.JS_DupValue(ctx, handler);
    defer js.JS_FreeValue(ctx, func);
    try self.turn(.{ .callback = .{ .func = func, .arg = arg } });
}

pub fn key(self: *Self, w: usize) !bool {
    const name: []const u8 = switch (w) {
        win.VK_ESCAPE => "Escape",
        win.VK_RETURN => "Enter",
        win.VK_TAB => "Tab",
        win.VK_LEFT => "Left",
        win.VK_RIGHT => "Right",
        win.VK_UP => "Up",
        win.VK_DOWN => "Down",
        win.VK_PRIOR => "PageUp",
        win.VK_NEXT => "PageDown",
        win.VK_HOME => "Home",
        win.VK_END => "End",
        win.VK_DELETE => "Delete",
        win.VK_BACK => "Backspace",
        else => return false,
    };
    try self.emit(.key, name);
    return true;
}

pub fn character(self: *Self, ch: u16) !void {
    if (std.unicode.utf16IsHighSurrogate(ch)) {
        self.high = ch;
        return;
    }
    var units = [_]u16{ self.high orelse 0, ch };
    const text = if (self.high == null) units[1..] else units[0..];
    self.high = null;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf16LeToUtf8(&buf, text) catch return;
    try self.emit(.key, buf[0..n]);
}

pub fn step(self: *Self) !u32 {
    if (self.code != null) return 10;
    if (!self.ended) try self.read();
    if (self.code != null) return 0;
    var wait: u64 = if (self.ended) 100 else 10;
    const now = win.GetTickCount64();
    for (&self.timers) |*t| {
        if (t.id == 0) continue;
        if (now >= t.due) {
            const acquired = self.runtime.enter();
            defer self.runtime.leave(acquired);
            if (!acquired) return error.TuiReentry;
            const ctx = self.ctx.?;
            const func = js.JS_DupValue(ctx, t.callback);
            defer js.JS_FreeValue(ctx, func);
            if (t.period == 0) {
                js.JS_FreeValue(ctx, t.callback);
                t.* = .{};
            } else t.due = now + t.period;
            try self.turn(.{ .callback = .{ .func = func, .arg = none } });
            return 0;
        }
        wait = @min(wait, t.due - now);
    }
    if (self.ended and wait == 100) {
        for (self.timers) |t| if (t.id != 0) return 100;
        for (self.handlers[0..3]) |h| if (h.tag != js.JS_TAG_UNDEFINED) return 100;
        return error.TuiMissingExit;
    }
    return @intCast(wait);
}

fn read(self: *Self) !void {
    if (self.request) |payload| {
        self.ended = true;
        try self.emit(.data, payload);
        return self.emit(.end, "");
    }
    if (self.streams) |pipes| {
        var buf: [16388]u8 = undefined;
        var count: u32 = 0;
        // Poll only redirected input. The caller’s console must never steal TUI keys.
        const kind = win.GetFileType(pipes.stdin);
        var available: u32 = 0;
        if (kind == win.FILE_TYPE_PIPE) {
            if (win.PeekNamedPipe(pipes.stdin, null, 0, null, &available, null) == 0) {
                if (win.GetLastError() != win.ERROR_BROKEN_PIPE) return error.TuiInput;
            } else if (available == 0) return;
        } else if (kind == win.FILE_TYPE_DISK) available = 16384;
        if (available != 0) {
            @memcpy(buf[0..self.pending], self.carry[0..self.pending]);
            if (win.ReadFile(pipes.stdin, buf[self.pending..].ptr, @min(available, 16384), &count, null) == 0 and win.GetLastError() != win.ERROR_BROKEN_PIPE) return error.TuiInput;
            if (count != 0) {
                const n = self.pending + count;
                var end = n;
                // Retain just the incomplete final scalar for the next read.
                var last = n - 1;
                while (last > 0 and buf[last] & 0xc0 == 0x80) last -= 1;
                const need = try std.unicode.utf8ByteSequenceLength(buf[last]);
                if (n - last < need) end = last;
                self.pending = n - end;
                @memcpy(self.carry[0..self.pending], buf[end..n]);
                if (!std.unicode.utf8ValidateSlice(buf[0..end])) return error.InvalidUtf8;
                if (end != 0) try self.emit(.data, buf[0..end]);
                return;
            }
        }
    }
    if (self.pending != 0) return error.InvalidUtf8;
    self.ended = true;
    try self.emit(.end, "");
}
