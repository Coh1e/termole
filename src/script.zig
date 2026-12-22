const std = @import("std");
const js = @import("quickjs");
const win = @import("sdk");
const Config = @import("config.zig");
const Terminal = @import("vt").Terminal;
const External = @import("session").External;
const Http = @import("http.zig");
pub const http_limit = 16;
const process_limit = 16;
pub const wait_capacity = http_limit + 2 * process_limit;
const Bindings = @import("bindings.zig");

pub const Session = struct {
    hosted: bool = false,
    clipboard: ?@import("clipboard.zig") = null,
    data: *anyopaque,
    text: *const fn (*anyopaque, std.mem.Allocator, Terminal.Source) anyerror![]u8,
    send: *const fn (*anyopaque, []const u8) anyerror!void,
    select: *const fn (*anyopaque, ?Terminal.Range) anyerror!void,
};

pub const WindowMode = enum { windowed, maximized, minimized, fullscreen };

pub const Command = union(enum) {
    window_mode: WindowMode,
    open_terminal: []const u8,
    send: []const u8,
    select: ?Terminal.Range,
    close,

    pub fn payload(self: Command) []const u8 {
        return switch (self) {
            .send, .open_terminal => |bytes| bytes,
            else => &.{},
        };
    }
};

pub const Entry = struct {
    next: ?*Entry = null,
    id: u32 = 0,
    pipe: bool,
    data: *anyopaque,
    info: *const fn (*anyopaque, std.mem.Allocator) anyerror!Terminal.SessionInfo,
    text: *const fn (*anyopaque, std.mem.Allocator, Terminal.Source) anyerror![]u8,
    post: *const fn (*anyopaque, Command) anyerror!void,
};

extern "kernel32" fn GetTickCount64() u64;

// The shared runtime must never run another realm's jobs with this turn's
// module loader, deadline or rejection tracker.
extern fn termole_realm_job(rt: *js.JSRuntime, ctx: *js.JSContext, discard: c_int) c_int;

pub fn discardJobs(ctx: *js.JSContext) void {
    const rt = js.JS_GetRuntime(ctx).?;
    while (termole_realm_job(rt, ctx, 1) > 0) {}
}

// QuickJS reports rejections immediately, including ones that a later job
// handles. Retain the promises until this turn's microtasks have drained.
pub const Rejections = struct {
    owner: *js.JSContext,
    pending: std.array_hash_map.Auto(*anyopaque, js.JSValue) = .empty,
    exhausted: bool = false,

    pub fn track(context: ?*js.JSContext, promise: js.JSValue, _: js.JSValue, handled: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Rejections = @ptrCast(@alignCast(data.?));
        // A rejection belongs only to the context that produced it.
        if (context != self.owner) return;
        const key = promise.u.ptr.?;
        const ctx = context.?;
        if (handled != 0) {
            if (self.pending.fetchSwapRemove(key)) |entry| js.JS_FreeValue(ctx, entry.value);
            return;
        }
        if (self.exhausted) return;
        const slot = self.pending.getOrPut(std.heap.page_allocator, key) catch {
            self.exhausted = true;
            return;
        };
        if (!slot.found_existing) slot.value_ptr.* = js.JS_DupValue(ctx, promise);
    }

    pub fn check(self: *Rejections, ctx: *js.JSContext) !void {
        if (self.exhausted) return error.OutOfMemory;
        if (self.pending.count() != 0) return rejected(ctx, self.pending.values()[0]);
    }

    pub fn finish(self: *Rejections, rt: *js.JSRuntime) void {
        js.JS_SetHostPromiseRejectionTracker(rt, null, null);
        for (self.pending.values()) |value| js.JS_FreeValueRT(rt, value);
        self.pending.deinit(std.heap.page_allocator);
    }
};

pub const Runtime = struct {
    ptr: ?*js.JSRuntime = null,
    lock: win.SRWLOCK = .{},
    shared: ?js.JSValue = null,
    sessions: ?*Entry = null,
    last_id: u32 = 0,
    // All script registrations run under the runtime lock. A replacement
    // context can register listeners before it adopts existing pipe tasks.
    next_callback_id: i32 = 1,

    // Callbacks hold this same lock, so an entry cannot outlive its window.
    pub fn attach(self: *Runtime, entry: *Entry) !void {
        const acquired = self.enter();
        defer self.leave(acquired);
        self.last_id = std.math.add(u32, self.last_id, 1) catch return error.SessionIdsExhausted;
        entry.id = self.last_id;
        entry.next = self.sessions;
        self.sessions = entry;
    }

    pub fn detach(self: *Runtime, entry: *Entry) void {
        const acquired = self.enter();
        defer self.leave(acquired);
        var link = &self.sessions;
        while (link.*) |current| {
            if (current == entry) {
                link.* = current.next;
                return;
            }
            link = &current.next;
        }
        unreachable;
    }

    // QuickJS may move between UI threads only while idle. A Win32 callback
    // can synchronously enqueue an event on the current thread.
    threadlocal var owner: ?*Runtime = null;

    pub fn enter(self: *Runtime) bool {
        if (owner == self) return false;
        std.debug.assert(owner == null);
        win.AcquireSRWLockExclusive(&self.lock);
        owner = self;
        if (self.ptr) |rt| js.JS_UpdateStackTop(rt);
        return true;
    }

    pub fn leave(self: *Runtime, acquired: bool) void {
        if (!acquired) return;
        owner = null;
        win.ReleaseSRWLockExclusive(&self.lock);
    }

    pub fn clearShared(self: *Runtime) void {
        const acquired = self.enter();
        defer self.leave(acquired);
        if (self.shared) |object| js.JS_FreeValueRT(self.ptr.?, object);
        self.shared = null;
    }

    pub fn deinit(self: *Runtime) void {
        self.clearShared();
        if (self.ptr) |rt| js.JS_FreeRuntime(rt);
        self.ptr = null;
    }

    fn expired(start: u64) bool {
        return GetTickCount64() -% start >= 2000;
    }

    pub fn interrupt(_: ?*js.JSRuntime, data: ?*anyopaque) callconv(.c) c_int {
        const start: *const u64 = @ptrCast(@alignCast(data.?));
        return @intFromBool(expired(start.*));
    }

    pub fn evaluate(self: *Runtime, io: std.Io, arena: std.mem.Allocator, cfg: *Config, bytes: []const u8, path: []const u8) !Context {
        if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null)
            return error.InvalidScriptEncoding;
        const source = try arena.dupeSentinel(u8, bytes, 0);
        const name = try arena.dupeSentinel(u8, path, 0);
        const acquired = self.enter();
        defer self.leave(acquired);
        if (self.ptr == null) self.ptr = js.JS_NewRuntime() orelse return error.ScriptRuntime;
        const rt = self.ptr.?;
        const ctx = js.JS_NewContext(rt) orelse return error.ScriptContext;
        errdefer js.JS_FreeContext(ctx);
        var start = GetTickCount64();
        js.JS_SetInterruptHandler(rt, interrupt, &start);
        defer js.JS_SetInterruptHandler(rt, null, null);
        const timers = try std.heap.page_allocator.create(CallbackQueue);
        timers.* = .{ .next_id = &self.next_callback_id };
        errdefer timers.destroy(ctx);
        if (std.fs.path.dirname(path)) |dir| timers.entry_dir = try std.heap.page_allocator.dupe(u8, dir);
        var host = Host{ .io = io, .arena = arena, .config = cfg, .timers = timers };
        js.JS_SetModuleLoaderFunc(rt, normalize, loadModule, &host);
        defer js.JS_SetModuleLoaderFunc(rt, null, null, null);
        js.JS_SetContextOpaque(ctx, &host);
        defer js.JS_SetContextOpaque(ctx, null);
        const global = js.JS_GetGlobalObject(ctx);
        defer js.JS_FreeValue(ctx, global);
        inline for (.{ "setTimeout", "setInterval", "clearTimeout", "clearInterval" }, 0..) |name_js, i| {
            const func = js.JS_NewCFunction2(ctx, if (i == 0) timeout else if (i == 1) interval else cancel, name_js, if (i < 2) 2 else 1, 0, 0);
            if (js.JS_IsException(func) != 0 or js.JS_SetPropertyStr(ctx, global, name_js, func) < 0) return exception(ctx);
        }
        const api = js.JS_NewObject(ctx);
        if (js.JS_IsException(api) != 0) return exception(ctx);
        inline for (.{
            .{ "set", set, 2 },
            .{ "on", on, 2 },
            .{ "off", off, 1 },
            .{ "reload", requestReload, 0 },
            .{ "text", readText, 1 },
            .{ "send", sendText, 1 },
            .{ "select", selectText, 4 },
            .{ "selectBlock", selectBlock, 4 },
            .{ "bind", bindKey, 2 },
            .{ "clipboardRead", clipboardRead, 0 },
            .{ "clipboardWrite", clipboardWrite, 1 },
            .{ "sharedGet", sharedGet, 1 },
            .{ "sharedSet", sharedSet, 2 },
            .{ "sessions", listSessions, 0 },
            .{ "sessionInfo", sessionInfo, 1 },
            .{ "closeSession", closeSession, 1 },
            .{ "run", runProcess, 2 },
            .{ "httpGet", httpGet, 2 },
            .{ "cancelHttp", cancelHttp, 1 },
            .{ "cancelProcess", cancelProcess, 1 },
            .{ "registerCommand", registerCommand, 2 },
            .{ "executeCommand", executeCommand, 1 },
            .{ "setWindowMode", setWindowMode, 1 },
            .{ "openTerminal", openTerminal, 0 },
            .{ "writeTask", writeTask, 2 },
            .{ "endTask", endTask, 1 },
            .{ "pipeTasks", listPipeTasks, 0 },
            .{ "attachTask", attachTask, 2 },
            .{ "readFile", readFile, 1 },
            .{ "readTextFile", readTextFile, 1 },
            .{ "writeFile", writeFile, 2 },
            .{ "getenv", getenv, 1 },
        }) |method| {
            const key, const callback, const arity = method;
            const func = js.JS_NewCFunction2(ctx, callback, key, arity, 0, 0);
            if (js.JS_IsException(func) != 0 or js.JS_SetPropertyStr(ctx, api, key, func) < 0) {
                js.JS_FreeValue(ctx, api);
                return exception(ctx);
            }
        }
        if (js.JS_SetPropertyStr(ctx, global, "termole", api) < 0) return exception(ctx);
        var rejections = Rejections{ .owner = ctx };
        js.JS_SetHostPromiseRejectionTracker(rt, Rejections.track, &rejections);
        defer rejections.finish(rt);
        errdefer discardJobs(ctx);
        const compiled = js.JS_Eval(ctx, source.ptr, source.len, name.ptr, js.JS_EVAL_TYPE_MODULE | js.JS_EVAL_FLAG_COMPILE_ONLY);
        if (js.JS_IsException(compiled) != 0) return exception(ctx);
        if (!setModuleMeta(ctx, compiled, path, true)) {
            js.JS_FreeValue(ctx, compiled);
            return exception(ctx);
        }
        // JS_EvalFunction takes ownership even if execution throws.
        const result = js.JS_EvalFunction(ctx, compiled);
        defer js.JS_FreeValue(ctx, result);
        if (js.JS_IsException(result) != 0) return exception(ctx);
        try drainJobs(rt, ctx, start);
        switch (js.JS_PromiseState(ctx, result)) {
            js.JS_PROMISE_FULFILLED => {},
            js.JS_PROMISE_REJECTED => return rejected(ctx, result),
            else => return scriptFailure("module evaluation still pending"),
        }
        try rejections.check(ctx);
        return .{ .ptr = ctx, .callbacks = timers, .runtime = self };
    }

    pub fn drainJobs(rt: *js.JSRuntime, ctx: *js.JSContext, start: u64) !void {
        // The synchronous callback may already have exhausted this turn.
        // Check before the first job as well as between successive jobs.
        while (!expired(start)) {
            const result = termole_realm_job(rt, ctx, 0);
            if (result == 0) return;
            if (result < 0) {
                const failure = exception(ctx);
                return if (expired(start)) error.ScriptTimeout else failure;
            }
        }
        return error.ScriptTimeout;
    }
};

pub const Event = struct {
    pub const Kind = enum { ready, reload, focus, blur, resize, bell, notification, notificationClick, promptStart, inputStart, commandStart, commandEnd };
    kind: Kind,
    exit_code: ?i32 = null,
    detail: []const u8 = "",
    cols: u16 = 0,
    rows: u16 = 0,

    fn argument(self: Event, ctx: *js.JSContext, message: ?*const Terminal.Notification) !js.JSValue {
        const obj = js.JS_NewObject(ctx);
        if (js.JS_IsException(obj) != 0) return exception(ctx);
        errdefer js.JS_FreeValue(ctx, obj);
        const name = @tagName(self.kind);
        const value = js.JS_NewStringLen(ctx, name.ptr, name.len);
        if (js.JS_IsException(value) != 0 or js.JS_DefinePropertyValueStr(ctx, obj, "type", value, js.JS_PROP_C_W_E) < 0) return exception(ctx);
        if (self.kind == .commandStart or self.kind == .commandEnd) {
            const none = js.JSValue{ .tag = js.JS_TAG_NULL };
            const detail = if (self.detail.len == 0) none else js.JS_NewStringLen(ctx, self.detail.ptr, self.detail.len);
            if (js.JS_IsException(detail) != 0 or js.JS_DefinePropertyValueStr(ctx, obj, if (self.kind == .commandStart) "command" else "error", detail, js.JS_PROP_C_W_E) < 0) return exception(ctx);
            if (self.kind == .commandEnd and js.JS_DefinePropertyValueStr(ctx, obj, "exitCode", if (self.exit_code) |code| js.JS_NewInt32(ctx, code) else none, js.JS_PROP_C_W_E) < 0)
                return exception(ctx);
        }
        if (self.cols != 0) {
            if (js.JS_DefinePropertyValueStr(ctx, obj, "cols", js.JS_NewInt32(ctx, self.cols), js.JS_PROP_C_W_E) < 0 or
                js.JS_DefinePropertyValueStr(ctx, obj, "rows", js.JS_NewInt32(ctx, self.rows), js.JS_PROP_C_W_E) < 0) return exception(ctx);
        }
        if (message) |payload| {
            var utf8: [256 * 3]u8 = undefined;
            if (js.JS_DefinePropertyValueStr(ctx, obj, "muted", js.JS_NewBool(ctx, @intFromBool(payload.silent)), js.JS_PROP_C_W_E) < 0) return exception(ctx);
            inline for (.{ "appName", "category", "soundName" }) |key| {
                const bytes = std.mem.sliceTo(&@field(payload.metadata, key), 0);
                const text = js.JS_NewStringLen(ctx, bytes.ptr, bytes.len);
                if (js.JS_IsException(text) != 0 or js.JS_DefinePropertyValueStr(ctx, obj, key, text, js.JS_PROP_C_W_E) < 0) return exception(ctx);
            }
            const buttons = js.JS_NewArray(ctx);
            if (js.JS_IsException(buttons) != 0) return exception(ctx);
            defer js.JS_FreeValue(ctx, buttons);
            for (0..payload.buttons.count) |i| {
                const len = try std.unicode.utf16LeToUtf8(&utf8, payload.buttons.label(i));
                const label = js.JS_NewStringLen(ctx, &utf8, len);
                if (js.JS_IsException(label) != 0 or js.JS_DefinePropertyValueUint32(ctx, buttons, @intCast(i), label, js.JS_PROP_C_W_E) < 0) return exception(ctx);
            }
            if (js.JS_DefinePropertyValueStr(ctx, obj, "buttons", js.JS_DupValue(ctx, buttons), js.JS_PROP_C_W_E) < 0 or
                js.JS_DefinePropertyValueStr(ctx, obj, "button", js.JS_NewInt32(ctx, payload.button), js.JS_PROP_C_W_E) < 0) return exception(ctx);
            inline for (.{ "title", "body" }) |key| {
                const units = std.mem.sliceTo(&@field(payload.*, key), 0);
                const len = try std.unicode.utf16LeToUtf8(&utf8, units);
                const text = js.JS_NewStringLen(ctx, &utf8, len);
                if (js.JS_IsException(text) != 0 or js.JS_DefinePropertyValueStr(ctx, obj, key, text, js.JS_PROP_C_W_E) < 0) return exception(ctx);
            }
        }
        return obj;
    }
};

pub const Context = struct {
    runtime: ?*Runtime = null,
    ptr: ?*js.JSContext = null,
    callbacks: ?*CallbackQueue = null,
    session: ?Session = null,

    pub fn deinit(self: Context) void {
        if (self.ptr) |ctx| {
            const acquired = self.runtime.?.enter();
            defer self.runtime.?.leave(acquired);
            self.callbacks.?.destroy(ctx);
            discardJobs(ctx);
            js.JS_FreeContext(ctx);
        }
    }

    // Preserve the native streams and their IDs, never the old JS values.
    pub fn preparePipeTransfer(self: Context, replacement: Context) !void {
        const old = self.callbacks orelse return;
        var count: usize = 0;
        for (old.list.items) |item| {
            if (item.pipe) count += 1;
        }
        if (count == 0) return;
        const next = replacement.callbacks orelse return error.NoScriptContext;
        if (old == next or old.next_id != next.next_id) return error.InvalidScriptReplacement;
        var occupied: usize = 0;
        for (next.list.items) |item| {
            if (item.process != null) occupied += 1;
        }
        if (occupied + count > process_limit) return error.ExternalTaskLimit;
        try next.list.ensureUnusedCapacity(std.heap.page_allocator, count);
    }

    // Requires preparePipeTransfer with no intervening script callbacks.
    pub fn transferPreparedPipes(self: Context, replacement: Context) void {
        const old = self.callbacks orelse return;
        const next = replacement.callbacks orelse return;
        for (old.list.items) |*item| {
            if (!item.pipe) continue;
            next.list.appendAssumeCapacity(.{
                .id = item.id,
                .callback = .{ .tag = js.JS_TAG_UNDEFINED },
                .period = 0,
                .due = GetTickCount64(),
                .pipe = true,
                .process = item.process,
            });
            item.process = null;
        }
    }

    // Handles are borrowed until the next callback or message dispatch.
    // A request holds a worker reference through SetEvent even on teardown.
    pub fn taskHandles(self: Context, out: *[wait_capacity]win.HANDLE) u32 {
        const timers = self.callbacks orelse return 0;
        var count: u32 = 0;
        for (timers.list.items) |entry| {
            if (entry.http) |request| {
                out[count] = request.completion;
                count += 1;
            }
            if (entry.process) |process| {
                out[count] = process.wake;
                count += 1;
                if (process.code == null) {
                    out[count] = process.process;
                    count += 1;
                }
            }
        }
        return count;
    }

    pub fn waitMillis(self: Context) u32 {
        const timers = self.callbacks orelse return 0xffffffff;
        const index = timers.earliest() orelse return 0xffffffff;
        return @intCast(timers.list.items[index].due -| GetTickCount64());
    }

    pub fn validateBindings(self: Context, bindings: *const Bindings) !void {
        const queue = self.callbacks orelse return;
        for (queue.listeners.items) |listener| {
            const key = listener.chord orelse continue;
            if (bindings.taken(key)) return error.DuplicateBinding;
        }
    }

    pub fn shortcut(self: Context, key: Bindings.Chord) !bool {
        const queue = self.callbacks orelse return false;
        const acquired = self.runtime.?.enter();
        defer self.runtime.?.leave(acquired);
        for (queue.listeners.items) |listener| {
            const chord = listener.chord orelse continue;
            if (!std.meta.eql(chord, key)) continue;
            // A saturated script must not pass a bound key through to the shell.
            if (!queue.canQueueEvents(1)) return true;
            const entry = try queue.list.addOne(std.heap.page_allocator);
            entry.* = .{
                .id = listener.id,
                .callback = js.JS_DupValue(self.ptr.?, listener.callback),
                .due = GetTickCount64(),
                .period = 0,
                .shortcut = true,
            };
            return true;
        }
        return false;
    }

    // A candidate is not ticked during preparation. A resize may intervene
    // between preparing its reload callbacks and committing the new grid.
    pub fn updateReloadSize(self: Context, cols: u16, rows: u16) void {
        const queue = self.callbacks orelse return;
        for (queue.list.items) |*pending| {
            if (pending.event) |*event| {
                if (event.kind != .reload) continue;
                event.cols = cols;
                event.rows = rows;
            }
        }
    }

    // Window procedures can be re-entered by Win32. Only enqueue here.
    pub fn emit(self: Context, event: Event) !void {
        return self.emitWithMessage(event, null);
    }

    pub fn emitWithMessage(self: Context, event: Event, message: ?*const Terminal.Notification) !void {
        const queue = self.callbacks orelse return;
        if (queue.listeners.items.len == 0) return;
        const acquired = self.runtime.?.enter();
        defer self.runtime.?.leave(acquired);
        var matches: usize = 0;
        for (queue.listeners.items) |listener| {
            if (listener.kind == event.kind) matches += 1;
        }
        if (matches == 0) return;
        if (event.kind == .resize) {
            for (queue.list.items) |*pending| {
                if (pending.event != null and pending.event.?.kind == .resize) {
                    pending.event.?.cols = event.cols;
                    pending.event.?.rows = event.rows;
                    matches -= 1;
                }
            }
        }
        if (matches == 0) return;
        if (!queue.canQueueEvents(matches)) {
            if (event.kind == .reload or event.kind == .ready) return error.EventQueueFull;
            return;
        }
        try queue.list.ensureUnusedCapacity(std.heap.page_allocator, matches);
        const before = queue.list.items.len;
        errdefer while (queue.list.items.len > before) queue.list.pop().?.release(self.ptr.?);
        const now = GetTickCount64();
        listeners: for (queue.listeners.items) |listener| {
            if (listener.kind != event.kind) continue;
            if (event.kind == .resize) {
                for (queue.list.items[0..before]) |pending| {
                    if (pending.id == listener.id) continue :listeners;
                }
            }
            try queue.enqueue(self.ptr.?, listener, event, now, message);
        }
    }

    // Run one callback per message-loop turn, allowing input and exits between timers.
    pub fn tick(self: Context, io: std.Io, arena: std.mem.Allocator, cfg: *Config) !enum { none, settings, reload } {
        const timers = self.callbacks orelse return .none;
        const index = timers.earliest() orelse return .none;
        const acquired = self.runtime.?.enter();
        defer self.runtime.?.leave(acquired);
        var start = GetTickCount64();
        const timer = timers.list.items[index];
        if (timer.due > start) return .none;
        var chunk = false;
        if (timer.process) |process| {
            if (timer.pipe and js.JS_IsUndefined(timer.callback) != 0) {
                // Give reload handlers the first chance to attach before draining.
                for (timers.list.items) |pending| {
                    if (pending.event != null and pending.event.?.kind == .reload) {
                        timers.list.items[index].due = pending.due + 1;
                        return .none;
                    }
                }
                const finished = process.poll() catch true;
                if (finished) {
                    _ = timers.list.orderedRemove(index);
                    destroyProcess(process);
                } else {
                    process.stdout.bytes.clearRetainingCapacity();
                    process.stderr.bytes.clearRetainingCapacity();
                    timers.list.items[index].due = start;
                }
                return .none;
            }
            const done = process.poll() catch |err| blk: {
                process.failure = err;
                break :blk true;
            };
            if (!done) {
                timers.list.items[index].due = start;
                if (!timer.pipe or (!process.write_complete and process.stdout.bytes.items.len == 0 and process.stderr.bytes.items.len == 0)) return .none;
                chunk = true;
            }
        }
        defer if (!chunk and timer.process != null) destroyProcess(timer.process.?);
        const ctx = self.ptr.?;
        const rt = js.JS_GetRuntime(ctx).?;
        if (chunk) {
            // Keep the handler alive if it cancels its own task.
            _ = js.JS_DupValue(ctx, timer.callback);
        } else if (timer.period == 0) {
            _ = timers.list.orderedRemove(index);
        } else {
            timers.list.items[index].due = start + timer.period;
            _ = js.JS_DupValue(ctx, timer.callback);
        }
        defer timer.release(ctx);
        var host = Host{ .io = io, .arena = arena, .config = cfg, .timers = timers };
        const original = cfg.bindings;
        host.original = &original;
        host.runtime = self.runtime;
        host.allow_reload = timer.event == null or timer.event.?.kind != .reload;
        host.session = self.session;
        js.JS_SetContextOpaque(ctx, &host);
        defer js.JS_SetContextOpaque(ctx, null);
        js.JS_SetModuleLoaderFunc(rt, normalize, loadModule, &host);
        defer js.JS_SetModuleLoaderFunc(rt, null, null, null);
        js.JS_SetInterruptHandler(rt, Runtime.interrupt, &start);
        defer js.JS_SetInterruptHandler(rt, null, null);
        var arg = if (timer.http) |request| try httpArgument(ctx, request) else if (timer.process) |process| try processArgument(ctx, process, !chunk) else if (timer.event) |event| try event.argument(ctx, timer.message) else js.JSValue{ .tag = js.JS_TAG_UNDEFINED };
        defer js.JS_FreeValue(ctx, arg);
        if (chunk) {
            timer.process.?.stdout.bytes.clearRetainingCapacity();
            timer.process.?.stderr.bytes.clearRetainingCapacity();
        }
        var rejections = Rejections{ .owner = ctx };
        js.JS_SetHostPromiseRejectionTracker(rt, Rejections.track, &rejections);
        defer rejections.finish(rt);
        errdefer discardJobs(ctx);
        const result = js.JS_Call(ctx, timer.callback, .{ .tag = js.JS_TAG_UNDEFINED }, @intFromBool(timer.event != null or timer.process != null or timer.http != null), &arg);
        defer js.JS_FreeValue(ctx, result);
        const failed = js.JS_IsException(result) != 0;
        const failure: ?error{ScriptEvaluation} = if (failed) exception(ctx) else null;
        try Runtime.drainJobs(rt, ctx, start);
        if (failure) |err| return err;
        // A callback may return the original promise after attaching a
        // handler. Its state stays rejected even when recovery succeeded.
        try rejections.check(ctx);
        if (host.reload) return .reload;
        return if (host.changed) .settings else .none;
    }
};

const Host = struct {
    runtime: ?*Runtime = null,
    io: std.Io,
    arena: std.mem.Allocator,
    config: *Config,
    timers: *CallbackQueue,
    changed: bool = false,
    allow_reload: bool = false,
    reload: bool = false,
    original: ?*const Bindings = null,
    detached_text: bool = false,
    detached_rules: bool = false,
    detached_environment: bool = false,
    session: ?Session = null,
};

fn activeSession(ctx: *js.JSContext) ?Session {
    const data = js.JS_GetContextOpaque(ctx) orelse return null;
    const host: *Host = @ptrCast(@alignCast(data));
    return host.session;
}

// Store serialized values, never closures or objects tied to a window realm.
// Only committed contexts may access the store, including during reload.
fn sharedGet(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return sharedValue(context.?, argc, argv, false);
}

fn sharedSet(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return sharedValue(context.?, argc, argv, true);
}

fn sharedValue(ctx: *js.JSContext, argc: c_int, argv: [*c]js.JSValue, write: bool) js.JSValue {
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive script");
    const host: *Host = @ptrCast(@alignCast(data));
    const runtime = host.runtime orelse return js.JS_ThrowTypeError(ctx, "shared state requires a callback");
    if (argc != @as(c_int, if (write) 2 else 1) or js.JS_IsString(argv[0]) == 0)
        return js.JS_ThrowTypeError(ctx, "expected a string key");
    const missing = js.JSValue{ .tag = js.JS_TAG_UNDEFINED };
    const failed = js.JSValue{ .tag = js.JS_TAG_EXCEPTION };
    const key = js.JS_ValueToAtom(ctx, argv[0]);
    if (key == 0) return failed;
    defer js.JS_FreeAtom(ctx, key);
    if (write) {
        if (runtime.shared == null) {
            const obj = js.JS_NewObjectProto(ctx, .{ .tag = js.JS_TAG_NULL });
            if (js.JS_IsException(obj) != 0) return failed;
            runtime.shared = obj;
        }
        const encoded = js.JS_JSONStringify(ctx, argv[1], missing, missing);
        if (js.JS_IsException(encoded) != 0) return failed;
        if (js.JS_IsString(encoded) == 0) {
            js.JS_FreeValue(ctx, encoded);
            return js.JS_ThrowTypeError(ctx, "expected a JSON value");
        }
        if (js.JS_SetProperty(ctx, runtime.shared.?, key, encoded) < 0) return failed;
        return missing;
    }
    const obj = runtime.shared orelse return missing;
    const value = js.JS_GetProperty(ctx, obj, key);
    if (js.JS_IsString(value) == 0) return value;
    defer js.JS_FreeValue(ctx, value);
    var len: usize = 0;
    const text = js.JS_ToCStringLen2(ctx, &len, value, 0);
    if (text == null) return failed;
    defer js.JS_FreeCString(ctx, text);
    return js.JS_ParseJSON(ctx, text, len, "<shared>");
}

fn clipboardRead(context: ?*js.JSContext, _: js.JSValue, argc: c_int, _: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const session = activeSession(ctx) orelse return js.JS_ThrowTypeError(ctx, "session not active");
    const clipboard = session.clipboard orelse return js.JS_ThrowInternalError(ctx, "clipboard unavailable");
    if (argc != 0) return js.JS_ThrowTypeError(ctx, "expected no arguments");
    const a = std.heap.page_allocator;
    const bytes = clipboard.read(a) catch |err| switch (err) {
        error.NoClipboardText => return .{ .tag = js.JS_TAG_NULL },
        else => return js.JS_ThrowInternalError(ctx, "%s", @errorName(err).ptr),
    };
    defer a.free(bytes);
    return js.JS_NewStringLen(ctx, bytes.ptr, bytes.len);
}

fn clipboardWrite(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const session = activeSession(ctx) orelse return js.JS_ThrowTypeError(ctx, "session not active");
    const clipboard = session.clipboard orelse return js.JS_ThrowInternalError(ctx, "clipboard unavailable");
    if (argc != 1 or js.JS_IsString(argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected clipboard text");
    var len: usize = 0;
    const bytes = js.JS_ToCStringLen2(ctx, &len, argv[0], 0);
    if (bytes == null) return .{ .tag = js.JS_TAG_EXCEPTION };
    defer js.JS_FreeCString(ctx, bytes);
    clipboard.write(std.heap.page_allocator, bytes[0..len]) catch |err| return js.JS_ThrowInternalError(ctx, "%s", @errorName(err).ptr);
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

fn listSessions(context: ?*js.JSContext, _: js.JSValue, argc: c_int, _: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const session = activeSession(ctx) orelse return js.JS_ThrowTypeError(ctx, "session not active");
    if (argc != 0) return js.JS_ThrowTypeError(ctx, "expected no arguments");
    const result = js.JS_NewArray(ctx);
    if (js.JS_IsException(result) != 0) return result;
    var cursor = Runtime.owner.?.sessions;
    var index: u32 = 0;
    while (cursor) |entry| : (cursor = entry.next) {
        const item = js.JS_NewObject(ctx);
        if (js.JS_IsException(item) != 0 or
            js.JS_DefinePropertyValueStr(ctx, item, "id", js.JS_NewUint32(ctx, entry.id), js.JS_PROP_C_W_E) < 0 or
            js.JS_DefinePropertyValueStr(ctx, item, "current", js.JS_NewBool(ctx, @intFromBool(entry.data == session.data)), js.JS_PROP_C_W_E) < 0 or
            js.JS_DefinePropertyValueStr(ctx, item, "pipe", js.JS_NewBool(ctx, @intFromBool(entry.pipe)), js.JS_PROP_C_W_E) < 0)
        {
            js.JS_FreeValue(ctx, item);
            js.JS_FreeValue(ctx, result);
            return .{ .tag = js.JS_TAG_EXCEPTION };
        }
        if (js.JS_DefinePropertyValueUint32(ctx, result, index, item, js.JS_PROP_C_W_E) < 0) {
            js.JS_FreeValue(ctx, result);
            return .{ .tag = js.JS_TAG_EXCEPTION };
        }
        index += 1;
    }
    return result;
}

fn sessionInfo(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const session = activeSession(ctx) orelse return js.JS_ThrowTypeError(ctx, "session not active");
    const entry = (switch (argc) {
        0 => currentEntry(session),
        1 => lookupSession(ctx, argv[0]),
        else => null,
    }) orelse return js.JS_ThrowTypeError(ctx, "expected an active session id");
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const info = entry.info(entry.data, arena.allocator()) catch |err| return js.JS_ThrowInternalError(ctx, "%s", @errorName(err).ptr);
    const none = js.JSValue{ .tag = js.JS_TAG_NULL };
    const obj = js.JS_NewObjectProto(ctx, none);
    if (js.JS_IsException(obj) != 0) return obj;
    const fields = .{ .id = entry.id, .cols = info.cols, .rows = info.rows, .alternateScreen = info.alternate, .visible = info.visible, .title = info.title, .directoryUri = info.directory };
    inline for (comptime std.meta.fieldNames(@TypeOf(fields))) |key| {
        const field = @field(fields, key);
        const value = switch (@TypeOf(field)) {
            u16, u32 => js.JS_NewUint32(ctx, field),
            bool => js.JS_NewBool(ctx, @intFromBool(field)),
            ?[]const u8 => if (field) |s| js.JS_NewStringLen(ctx, s.ptr, s.len) else none,
            else => unreachable,
        };
        if (js.JS_IsException(value) != 0 or js.JS_SetPropertyStr(ctx, obj, key, value) < 0) {
            js.JS_FreeValue(ctx, obj);
            return .{ .tag = js.JS_TAG_EXCEPTION };
        }
    }
    return obj;
}

fn lookupSession(ctx: *js.JSContext, value: js.JSValue) ?*Entry {
    var n: f64 = 0;
    if (js.JS_IsNumber(value) == 0 or js.JS_ToFloat64(ctx, &n, value) != 0 or !std.math.isFinite(n) or
        n < 1 or n > std.math.maxInt(u32) or @trunc(n) != n) return null;
    var cursor = Runtime.owner.?.sessions;
    while (cursor) |entry| : (cursor = entry.next) {
        if (entry.id == @as(u32, @intFromFloat(n))) return entry;
    }
    return null;
}

fn postCommand(ctx: *js.JSContext, entry: *Entry, command: Command) js.JSValue {
    entry.post(entry.data, command) catch |err| return js.JS_ThrowInternalError(ctx, "%s", @errorName(err).ptr);
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

fn currentEntry(session: Session) ?*Entry {
    var cursor = Runtime.owner.?.sessions;
    while (cursor) |item| : (cursor = item.next) {
        if (item.data == session.data) return item;
    }
    return null;
}

fn openTerminal(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const session = activeSession(ctx) orelse return js.JS_ThrowTypeError(ctx, "session not active");
    if (argc > 2) return js.JS_ThrowTypeError(ctx, "expected optional command line and session id");
    var view = InputView{};
    defer view.deinit(ctx);
    var line: []const u8 = &.{};
    if (argc > 0 and js.JS_IsNull(argv[0]) == 0) {
        if (js.JS_IsString(argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected Windows command line or null");
        line = view.read(ctx, argv[0]) catch return .{ .tag = js.JS_TAG_EXCEPTION };
        if (std.mem.trim(u8, line, " \t\r\n").len == 0 or std.mem.indexOfScalar(u8, line, 0) != null or !std.unicode.utf8ValidateSlice(line)) return js.JS_ThrowTypeError(ctx, "invalid command line");
        if (line.len > 32766 * 3 or (std.unicode.calcUtf16LeLen(line) catch unreachable) > 32766) return js.JS_ThrowRangeError(ctx, "command line too long");
    }
    const entry = if (argc == 2) lookupSession(ctx, argv[1]) else currentEntry(session);
    return postCommand(ctx, entry orelse return js.JS_ThrowRangeError(ctx, "unknown session"), .{ .open_terminal = line });
}

fn setWindowMode(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const session = activeSession(ctx) orelse return js.JS_ThrowTypeError(ctx, "session not active");
    if ((argc != 1 and argc != 2) or js.JS_IsString(argv[0]) == 0)
        return js.JS_ThrowTypeError(ctx, "expected mode and optional session id");
    var len: usize = 0;
    const name = js.JS_ToCStringLen2(ctx, &len, argv[0], 0);
    if (name == null) return .{ .tag = js.JS_TAG_EXCEPTION };
    defer js.JS_FreeCString(ctx, name);
    const mode = std.meta.stringToEnum(WindowMode, name[0..len]) orelse return js.JS_ThrowRangeError(ctx, "unknown window mode");
    const entry = if (argc == 2) lookupSession(ctx, argv[1]) else currentEntry(session);
    return postCommand(ctx, entry orelse return js.JS_ThrowRangeError(ctx, "unknown session"), .{ .window_mode = mode });
}

fn closeSession(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    if (activeSession(ctx) == null or argc != 1) return js.JS_ThrowTypeError(ctx, "expected session id");
    const entry = lookupSession(ctx, argv[0]) orelse return js.JS_ThrowRangeError(ctx, "unknown session");
    return postCommand(ctx, entry, .close);
}

fn readText(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const session = activeSession(ctx) orelse return js.JS_ThrowTypeError(ctx, "session not active");
    var source: Terminal.Source = .visible;
    if (argc != 0) {
        if (argc > 2 or js.JS_IsString(argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected text source");
        var len: usize = 0;
        const name = js.JS_ToCStringLen2(ctx, &len, argv[0], 0);
        if (name == null) return .{ .tag = js.JS_TAG_EXCEPTION };
        defer js.JS_FreeCString(ctx, name);
        const key = name[0..len];
        if (std.mem.eql(u8, key, "selected")) {
            source = .active_selection;
        } else if (std.mem.eql(u8, key, "command-output")) {
            source = .command_output;
        } else if (std.mem.eql(u8, key, "scrollback")) {
            source = .scrollback;
        } else if (!std.mem.eql(u8, key, "visible")) return js.JS_ThrowTypeError(ctx, "unknown text source");
    }
    const a = std.heap.page_allocator;
    const entry = if (argc == 2) lookupSession(ctx, argv[1]) orelse return js.JS_ThrowRangeError(ctx, "unknown session") else null;
    const bytes = (if (entry) |target| target.text(target.data, a, source) else session.text(session.data, a, source)) catch |err| switch (err) {
        error.NoSelection, error.NoCommandOutput => return .{ .tag = js.JS_TAG_NULL },
        else => return js.JS_ThrowInternalError(ctx, "cannot read terminal text"),
    };
    defer a.free(bytes);
    return js.JS_NewStringLen(ctx, bytes.ptr, bytes.len);
}

fn sendText(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const session = activeSession(ctx) orelse return js.JS_ThrowTypeError(ctx, "session not active");
    if (argc != 1 and argc != 2) return js.JS_ThrowTypeError(ctx, "expected input data and optional session id");
    var view = InputView{};
    defer view.deinit(ctx);
    const bytes = view.readData(ctx, argv[0]) catch return .{ .tag = js.JS_TAG_EXCEPTION };
    if (argc == 2) {
        const entry = lookupSession(ctx, argv[1]) orelse return js.JS_ThrowRangeError(ctx, "unknown session");
        if (entry.data != session.data and bytes.len != 0) return postCommand(ctx, entry, .{ .send = bytes });
    }
    if (bytes.len != 0) session.send(session.data, bytes) catch |err| return js.JS_ThrowInternalError(ctx, "cannot queue terminal input: %s", @errorName(err).ptr);
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

fn selectText(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return selectRange(context.?, argc, argv, false);
}

fn selectBlock(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return selectRange(context.?, argc, argv, true);
}

fn selectRange(ctx: *js.JSContext, argc: c_int, argv: [*c]js.JSValue, rectangle: bool) js.JSValue {
    const session = activeSession(ctx) orelse return js.JS_ThrowTypeError(ctx, "session not active");
    var range: ?Terminal.Range = null;
    if (argc != 0 and argc != 1) {
        if (argc != 4 and argc != 5) return js.JS_ThrowTypeError(ctx, "expected x1, y1, x2, y2");
        var coords: [4]u16 = undefined;
        for (&coords, 0..) |*coord, i| {
            var n: f64 = 0;
            if (js.JS_IsNumber(argv[i]) == 0 or js.JS_ToFloat64(ctx, &n, argv[i]) != 0 or
                !std.math.isFinite(n) or n < 0 or n > 65535 or @trunc(n) != n)
                return js.JS_ThrowRangeError(ctx, "invalid cell coordinate");
            coord.* = @intFromFloat(n);
        }
        range = .{ .start = .{ .x = coords[0], .y = coords[1] }, .end = .{ .x = coords[2], .y = coords[3] }, .rectangle = rectangle };
    }
    if (argc == 1 or argc == 5) {
        const entry = lookupSession(ctx, argv[@intCast(argc - 1)]) orelse return js.JS_ThrowRangeError(ctx, "unknown session");
        if (entry.data != session.data) return postCommand(ctx, entry, .{ .select = range });
    }
    session.select(session.data, range) catch return js.JS_ThrowRangeError(ctx, "cannot select terminal cells");
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

// Do not replace a context while QuickJS is still executing its callback.
fn requestReload(context: ?*js.JSContext, _: js.JSValue, argc: c_int, _: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    if (argc != 0 or !host.allow_reload) return js.JS_ThrowTypeError(ctx, "reload requires a non-reload callback and no arguments");
    host.reload = true;
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

const CallbackQueue = struct {
    const payload_allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.c_allocator;
    const Callback = struct {
        id: i32,
        callback: js.JSValue,
        due: u64,
        period: u32,
        event: ?Event = null,
        shortcut: bool = false,
        process: ?*External = null,
        http: ?*Http = null,
        pipe: bool = false,
        message: ?*Terminal.Notification = null,

        fn release(self: Callback, ctx: *js.JSContext) void {
            if (self.http) |request| request.cancel();
            if (self.message) |payload| payload_allocator.destroy(payload);
            if (self.event) |event| if (event.detail.len != 0) payload_allocator.free(event.detail);
            js.JS_FreeValue(ctx, self.callback);
        }
    };
    const Listener = struct {
        id: i32,
        callback: js.JSValue,
        kind: ?Event.Kind = null,
        chord: ?Bindings.Chord = null,
        command: ?[]const u8 = null,

        fn deinit(self: Listener, ctx: *js.JSContext) void {
            if (self.command) |name| std.heap.page_allocator.free(name);
            js.JS_FreeValue(ctx, self.callback);
        }
    };
    entry_dir: ?[]u8 = null,
    listeners: std.ArrayList(Listener) = .empty,
    list: std.ArrayList(Callback) = .empty,
    next_id: *i32,

    const limit = 1024;

    fn canQueueEvents(self: *const CallbackQueue, count: usize) bool {
        if (count > limit) return false;
        if (self.list.items.len <= limit - count) return true;
        var available: usize = limit;
        for (self.list.items) |entry| {
            if (entry.event == null and !entry.shortcut) continue;
            available -= 1;
            if (available < count) return false;
        }
        return true;
    }

    fn lookupCommand(self: *const CallbackQueue, name: []const u8) ?js.JSValue {
        for (self.listeners.items) |listener| {
            const key = listener.command orelse continue;
            if (std.mem.eql(u8, name, key)) return listener.callback;
        }
        return null;
    }

    fn enqueue(self: *CallbackQueue, ctx: *js.JSContext, listener: Listener, event: Event, now: u64, message: ?*const Terminal.Notification) !void {
        // Alerts live on the window thread's stack only until dispatch returns.
        const snapshot = if (message) |source| blk: {
            const copy = try payload_allocator.create(Terminal.Notification);
            copy.* = source.*;
            break :blk copy;
        } else null;
        errdefer if (snapshot) |copy| payload_allocator.destroy(copy);
        var owned = event;
        if (event.detail.len != 0) owned.detail = try payload_allocator.dupe(u8, event.detail);
        self.list.appendAssumeCapacity(.{ .id = listener.id, .callback = js.JS_DupValue(ctx, listener.callback), .due = now, .period = 0, .event = owned, .message = snapshot });
    }

    fn earliest(self: *CallbackQueue) ?usize {
        var best: ?usize = null;
        for (self.list.items, 0..) |entry, i| {
            if (entry.http) |request| {
                if (!request.done.load(.acquire)) continue;
            }
            if (entry.process) |process| {
                if (!process.ready()) continue;
            }
            if (best == null or entry.due < self.list.items[best.?].due) best = i;
        }
        return best;
    }

    fn destroy(self: *CallbackQueue, ctx: *js.JSContext) void {
        if (self.entry_dir) |dir| std.heap.page_allocator.free(dir);
        for (self.listeners.items) |listener| listener.deinit(ctx);
        self.listeners.deinit(std.heap.page_allocator);
        for (self.list.items) |entry| {
            if (entry.process) |process| destroyProcess(process);
            entry.release(ctx);
        }
        self.list.deinit(std.heap.page_allocator);
        std.heap.page_allocator.destroy(self);
    }
};

fn on(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return register(context.?, argc, argv, .event);
}

fn bindKey(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return register(context.?, argc, argv, .shortcut);
}

fn registerCommand(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return register(context.?, argc, argv, .command);
}

fn executeCommand(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    if (argc < 1 or js.JS_IsString(argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected command name");
    var len: usize = 0;
    const name = js.JS_ToCStringLen2(ctx, &len, argv[0], 0);
    if (name == null) return .{ .tag = js.JS_TAG_EXCEPTION };
    defer js.JS_FreeCString(ctx, name);
    const handler = host.timers.lookupCommand(name[0..len]) orelse return js.JS_ThrowTypeError(ctx, "unknown command");
    // The handler may unregister itself or grow the listener array during the call.
    const callback = js.JS_DupValue(ctx, handler);
    defer js.JS_FreeValue(ctx, callback);
    return js.JS_Call(ctx, callback, .{ .tag = js.JS_TAG_UNDEFINED }, argc - 1, argv + 1);
}

fn register(ctx: *js.JSContext, argc: c_int, argv: [*c]js.JSValue, target: enum { event, shortcut, command }) js.JSValue {
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    if (argc != 2 or js.JS_IsString(argv[0]) == 0 or js.JS_IsFunction(ctx, argv[1]) == 0)
        return js.JS_ThrowTypeError(ctx, "expected name and callback");
    var len: usize = 0;
    const name = js.JS_ToCStringLen2(ctx, &len, argv[0], 0);
    if (name == null) return .{ .tag = js.JS_TAG_EXCEPTION };
    defer js.JS_FreeCString(ctx, name);
    const queue = host.timers;
    var entry = CallbackQueue.Listener{ .id = queue.next_id.*, .callback = argv[1] };
    if (target == .shortcut) {
        const key = Bindings.Chord.parse(name[0..len]) catch return js.JS_ThrowTypeError(ctx, "invalid shortcut");
        for (queue.listeners.items) |existing| {
            if (existing.chord) |chord| {
                if (std.meta.eql(key, chord)) return js.JS_ThrowTypeError(ctx, "duplicate shortcut");
            }
        }
        // Runtime registrations survive a later exception in the same callback.
        if (host.original) |original| {
            if (original.taken(key) or host.config.bindings.taken(key))
                return js.JS_ThrowTypeError(ctx, "shortcut already assigned");
        }
        entry.chord = key;
    } else if (target == .command) {
        if (len == 0) return js.JS_ThrowTypeError(ctx, "empty command name");
        if (!std.unicode.utf8ValidateSlice(name[0..len])) return js.JS_ThrowTypeError(ctx, "invalid command name");
        for (name[0..len]) |ch| if (ch <= 32 or ch == 127) return js.JS_ThrowTypeError(ctx, "invalid command name");
        if (queue.lookupCommand(name[0..len]) != null) return js.JS_ThrowTypeError(ctx, "duplicate command");
    } else {
        entry.kind = std.meta.stringToEnum(Event.Kind, name[0..len]) orelse return js.JS_ThrowTypeError(ctx, "unknown event");
        // Every listener for one event is enqueued as an indivisible group.
        if (queue.listeners.items.len >= CallbackQueue.limit) {
            var count: usize = 0;
            for (queue.listeners.items) |listener| {
                if (listener.kind == entry.kind) count += 1;
            }
            if (count >= CallbackQueue.limit) return js.JS_ThrowRangeError(ctx, "too many listeners for one event");
        }
    }
    if (queue.next_id.* == std.math.maxInt(i32)) return js.JS_ThrowRangeError(ctx, "listener IDs exhausted");
    queue.listeners.ensureUnusedCapacity(std.heap.page_allocator, 1) catch return js.JS_ThrowOutOfMemory(ctx);
    if (target == .command) entry.command = std.heap.page_allocator.dupe(u8, name[0..len]) catch return js.JS_ThrowOutOfMemory(ctx);
    entry.callback = js.JS_DupValue(ctx, argv[1]);
    queue.listeners.appendAssumeCapacity(entry);
    queue.next_id.* += 1;
    return js.JS_NewInt32(ctx, entry.id);
}

fn callbackId(ctx: *js.JSContext, value: js.JSValue) ?i32 {
    var n: f64 = 0;
    if (js.JS_IsNumber(value) == 0 or js.JS_ToFloat64(ctx, &n, value) != 0 or
        !std.math.isFinite(n) or n < 1 or n > std.math.maxInt(i32) or @trunc(n) != n) return null;
    return @intFromFloat(n);
}

fn off(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    const id = (if (argc == 1) callbackId(ctx, argv[0]) else null) orelse return js.JS_ThrowTypeError(ctx, "expected listener ID");
    const queue = host.timers;
    for (queue.listeners.items, 0..) |entry, i| {
        if (entry.id != id) continue;
        queue.listeners.orderedRemove(i).deinit(ctx);
        var j = queue.list.items.len;
        while (j != 0) {
            j -= 1;
            if (queue.list.items[j].id == id) queue.list.orderedRemove(j).release(ctx);
        }
        break;
    }
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

fn destroyProcess(process: *External) void {
    process.close();
    std.heap.page_allocator.destroy(process);
}

fn processArgument(ctx: *js.JSContext, process: *External, done: bool) !js.JSValue {
    const obj = js.JS_NewObject(ctx);
    if (js.JS_IsException(obj) != 0) return exception(ctx);
    errdefer js.JS_FreeValue(ctx, obj);
    const none = js.JSValue{ .tag = js.JS_TAG_NULL };
    // Inherited setters must not cancel a live task while we copy its buffers.
    if (js.JS_DefinePropertyValueStr(ctx, obj, "done", js.JS_NewBool(ctx, @intFromBool(done)), js.JS_PROP_C_W_E) < 0) return exception(ctx);
    if (js.JS_DefinePropertyValueStr(ctx, obj, "writeComplete", js.JS_NewBool(ctx, @intFromBool(process.write_complete)), js.JS_PROP_C_W_E) < 0) return exception(ctx);
    const code = if (done and process.code != null) js.JS_NewUint32(ctx, process.code.?) else none;
    if (js.JS_DefinePropertyValueStr(ctx, obj, "code", code, js.JS_PROP_C_W_E) < 0) return exception(ctx);
    const reason = if (process.failure) |err| js.JS_NewString(ctx, @errorName(err).ptr) else none;
    if (js.JS_IsException(reason) != 0 or js.JS_DefinePropertyValueStr(ctx, obj, "error", reason, js.JS_PROP_C_W_E) < 0) return exception(ctx);
    inline for (.{ "stdout", "stderr" }) |field| {
        const bytes = @field(process, field).bytes.items;
        const buf = js.JS_NewArrayBufferCopy(ctx, bytes.ptr, bytes.len);
        if (js.JS_IsException(buf) != 0 or js.JS_DefinePropertyValueStr(ctx, obj, field, buf, js.JS_PROP_C_W_E) < 0) return exception(ctx);
    }
    return obj;
}

fn httpArgument(ctx: *js.JSContext, request: *Http) !js.JSValue {
    const obj = js.JS_NewObject(ctx);
    if (js.JS_IsException(obj) != 0) return exception(ctx);
    errdefer js.JS_FreeValue(ctx, obj);
    if (js.JS_DefinePropertyValueStr(ctx, obj, "status", js.JS_NewUint32(ctx, request.status), js.JS_PROP_C_W_E) < 0) return exception(ctx);
    const reason = if (request.failure) |err| js.JS_NewString(ctx, @errorName(err).ptr) else js.JSValue{ .tag = js.JS_TAG_NULL };
    if (js.JS_IsException(reason) != 0 or js.JS_DefinePropertyValueStr(ctx, obj, "error", reason, js.JS_PROP_C_W_E) < 0) return exception(ctx);
    const bytes = request.body.items;
    const buf = js.JS_NewArrayBufferCopy(ctx, bytes.ptr, bytes.len);
    if (js.JS_IsException(buf) != 0 or js.JS_DefinePropertyValueStr(ctx, obj, "body", buf, js.JS_PROP_C_W_E) < 0) return exception(ctx);
    return obj;
}

fn httpGet(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    if (host.runtime == null or argc != 2 or js.JS_IsString(argv[0]) == 0 or js.JS_IsFunction(ctx, argv[1]) == 0) return js.JS_ThrowTypeError(ctx, "expected URL and callback in an active script");
    const queue = host.timers;
    var count: usize = 0;
    for (queue.list.items) |entry| {
        if (entry.http != null) count += 1;
    }
    if (count >= http_limit or queue.next_id.* == std.math.maxInt(i32)) return js.JS_ThrowRangeError(ctx, "HTTP task limit");
    var len: usize = 0;
    const url = js.JS_ToCStringLen2(ctx, &len, argv[0], 0) orelse return .{ .tag = js.JS_TAG_EXCEPTION };
    defer js.JS_FreeCString(ctx, url);
    queue.list.ensureUnusedCapacity(std.heap.page_allocator, 1) catch return js.JS_ThrowOutOfMemory(ctx);
    const request = Http.start(url[0..len]) catch |err| return js.JS_ThrowInternalError(ctx, "%s", @errorName(err).ptr);
    const id = queue.next_id.*;
    queue.next_id.* += 1;
    queue.list.appendAssumeCapacity(.{ .id = id, .callback = js.JS_DupValue(ctx, argv[1]), .due = GetTickCount64(), .period = 0, .http = request });
    return js.JS_NewInt32(ctx, id);
}

fn runProcess(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    // Options must not reinterpret a byte view (even one with a "pipe" property).
    if (argc == 3 and js.JS_IsObject(argv[1]) != 0) {
        const plain = js.JS_NewObject(ctx);
        if (js.JS_IsException(plain) != 0) return plain;
        defer js.JS_FreeValue(ctx, plain);
        if (js.JS_GetClassID(argv[1]) == js.JS_GetClassID(plain)) {
            const pipe = js.JS_GetPropertyStr(ctx, argv[1], "pipe");
            if (js.JS_IsException(pipe) != 0) return pipe;
            defer js.JS_FreeValue(ctx, pipe);
            if (js.JS_IsBool(pipe) == 0 or js.JS_ToBool(ctx, pipe) == 0)
                return js.JS_ThrowTypeError(ctx, "expected {pipe: true, stderr?: boolean}");
            const diag = js.JS_GetPropertyStr(ctx, argv[1], "stderr");
            if (js.JS_IsException(diag) != 0) return diag;
            defer js.JS_FreeValue(ctx, diag);
            if (js.JS_IsUndefined(diag) == 0 and js.JS_IsBool(diag) == 0)
                return js.JS_ThrowTypeError(ctx, "expected boolean stderr");
            return startTask(ctx, argc, argv, js.JS_ToBool(ctx, diag) != 0);
        }
    }
    return startTask(ctx, argc, argv, null);
}

fn pipeLine(command: []const u8, hosted: bool, redirect: bool) ![]u8 {
    const a = std.heap.page_allocator;
    if (std.mem.trim(u8, command, " \t").len == 0 or command.len > 32767 * 3 or std.mem.indexOfScalar(u8, command, 0) != null)
        return error.InvalidCommand;
    const path = try a.alloc(u16, 32768);
    defer a.free(path);
    const n = win.GetModuleFileNameW(null, path.ptr, @intCast(path.len));
    if (n == 0 or n >= path.len) return error.InvalidExecutablePath;
    const exe = try std.unicode.utf16LeToUtf8Alloc(a, path[0..n]);
    defer a.free(exe);
    var buf: [32]u8 = undefined;
    const client = if (hosted) try std.fmt.bufPrint(&buf, "--client {d} ", .{win.GetCurrentProcessId()}) else "";
    return std.fmt.allocPrint(a, "\"{s}\" {s}--pipe {s}-e {s}", .{ exe, client, if (redirect) @as([]const u8, "--stderr ") else "", command });
}

fn startTask(ctx: *js.JSContext, argc: c_int, argv: [*c]js.JSValue, redirect: ?bool) js.JSValue {
    const pipe = redirect != null;
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    if (host.runtime == null or (argc != 2 and argc != 3) or js.JS_IsString(argv[0]) == 0 or js.JS_IsFunction(ctx, argv[@intCast(argc - 1)]) == 0)
        return js.JS_ThrowTypeError(ctx, "expected command, optional input and callback in an active script");
    const queue = host.timers;
    var running: usize = 0;
    for (queue.list.items) |entry| {
        if (entry.process != null) running += 1;
    }
    if (running >= process_limit or queue.next_id.* == std.math.maxInt(i32)) return js.JS_ThrowRangeError(ctx, "external task limit");
    var len: usize = 0;
    const command = js.JS_ToCStringLen2(ctx, &len, argv[0], 0);
    if (command == null) return .{ .tag = js.JS_TAG_EXCEPTION };
    defer js.JS_FreeCString(ctx, command);
    const a = std.heap.page_allocator;
    if (pipe and host.session == null)
        return js.JS_ThrowTypeError(ctx, "expected active session");
    const line = if (pipe) pipeLine(command[0..len], host.session.?.hosted, redirect.?) catch |err|
        return js.JS_ThrowInternalError(ctx, "%s", @errorName(err).ptr) else command[0..len];
    defer if (pipe) a.free(line);
    queue.list.ensureUnusedCapacity(a, 1) catch return js.JS_ThrowOutOfMemory(ctx);
    const process = a.create(External) catch return js.JS_ThrowOutOfMemory(ctx);
    const result = if (pipe) External.spawn(line, host.config.working_directory, "", true, .{ .base = host.config.client_environment, .overrides = host.config.environment }) else startBuffered(ctx, line, host.config, if (argc == 3) argv[1] else null);
    process.* = result catch |err| {
        a.destroy(process);
        if (err == error.InputException) return .{ .tag = js.JS_TAG_EXCEPTION };
        return js.JS_ThrowInternalError(ctx, "%s", @errorName(err).ptr);
    };
    const id = queue.next_id.*;
    queue.next_id.* += 1;
    queue.list.appendAssumeCapacity(.{ .id = id, .callback = js.JS_DupValue(ctx, argv[@intCast(argc - 1)]), .due = GetTickCount64(), .period = 0, .process = process, .pipe = pipe });
    return js.JS_NewInt32(ctx, id);
}

fn getPipeTask(ctx: *js.JSContext, value: js.JSValue) ?*External {
    const data = js.JS_GetContextOpaque(ctx) orelse return null;
    const host: *Host = @ptrCast(@alignCast(data));
    const id = callbackId(ctx, value) orelse return null;
    for (host.timers.list.items) |entry| {
        if (entry.pipe and id == entry.id) return entry.process;
    }
    return null;
}

fn listPipeTasks(context: ?*js.JSContext, _: js.JSValue, argc: c_int, _: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    if (argc != 0 or activeSession(ctx) == null) return js.JS_ThrowTypeError(ctx, "expected active session and no arguments");
    const host: *Host = @ptrCast(@alignCast(js.JS_GetContextOpaque(ctx).?));
    const ids = js.JS_NewArray(ctx);
    if (js.JS_IsException(ids) != 0) return ids;
    var index: u32 = 0;
    for (host.timers.list.items) |entry| {
        if (!entry.pipe) continue;
        if (js.JS_DefinePropertyValueUint32(ctx, ids, index, js.JS_NewInt32(ctx, entry.id), js.JS_PROP_C_W_E) < 0) {
            js.JS_FreeValue(ctx, ids);
            return .{ .tag = js.JS_TAG_EXCEPTION };
        }
        index += 1;
    }
    return ids;
}

fn attachTask(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    if (argc != 2 or js.JS_IsFunction(ctx, argv[1]) == 0) return js.JS_ThrowTypeError(ctx, "expected pipe id and callback");
    const task = getPipeTask(ctx, argv[0]) orelse return js.JS_ThrowRangeError(ctx, "unknown pipe");
    const host: *Host = @ptrCast(@alignCast(js.JS_GetContextOpaque(ctx).?));
    for (host.timers.list.items) |*entry| {
        if (entry.process != task) continue;
        const old = entry.callback;
        entry.callback = js.JS_DupValue(ctx, argv[1]);
        js.JS_FreeValue(ctx, old);
        return .{ .tag = js.JS_TAG_UNDEFINED };
    }
    unreachable;
}

fn endTask(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    if (argc != 1) return js.JS_ThrowTypeError(ctx, "expected pipe id");
    const task = getPipeTask(ctx, argv[0]) orelse return js.JS_ThrowRangeError(ctx, "unknown pipe");
    task.endInput();
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

fn writeTask(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    if (argc != 2 and (argc != 3 or js.JS_IsBool(argv[2]) == 0)) return js.JS_ThrowTypeError(ctx, "expected pipe id, data and optional notification flag");
    const task = getPipeTask(ctx, argv[0]) orelse return js.JS_ThrowRangeError(ctx, "unknown pipe");
    var view = InputView{};
    defer view.deinit(ctx);
    const bytes = view.readData(ctx, argv[1]) catch return .{ .tag = js.JS_TAG_EXCEPTION };
    const accepted = task.writeChunkNotify(bytes, argc == 3 and js.JS_ToBool(ctx, argv[2]) != 0) catch |err| return js.JS_ThrowInternalError(ctx, "%s", @errorName(err).ptr);
    return js.JS_NewBool(ctx, @intFromBool(accepted));
}

fn getenv(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    if (argc != 1 or js.JS_IsString(argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected environment variable name");
    var name = InputView{};
    defer name.deinit(ctx);
    const key = name.read(ctx, argv[0]) catch return .{ .tag = js.JS_TAG_EXCEPTION };
    if (key.len == 0 or std.mem.indexOfAny(u8, key, "\x00=") != null) return js.JS_ThrowTypeError(ctx, "invalid environment variable name");
    var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer temp.deinit();
    const a = temp.allocator();
    const wide = std.unicode.utf8ToUtf16LeAllocZ(a, key) catch return js.JS_ThrowTypeError(ctx, "invalid environment variable name");
    const buf = a.alloc(u16, 32768) catch return js.JS_ThrowOutOfMemory(ctx);
    win.SetLastError(0);
    const len = win.GetEnvironmentVariableW(wide.ptr, buf.ptr, @intCast(buf.len));
    if (len == 0) switch (win.GetLastError()) {
        0 => {},
        win.ERROR_ENVVAR_NOT_FOUND => return .{ .tag = js.JS_TAG_NULL },
        else => return js.JS_ThrowInternalError(ctx, "environment lookup failed"),
    };
    if (len >= buf.len) return js.JS_ThrowRangeError(ctx, "environment variable too long");
    const value = std.unicode.utf16LeToUtf8Alloc(a, buf[0..len]) catch return js.JS_ThrowInternalError(ctx, "environment conversion failed");
    return js.JS_NewStringLen(ctx, value.ptr, value.len);
}

fn readFile(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return fileAccess(context.?, argc, argv, .bytes);
}
fn readTextFile(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return fileAccess(context.?, argc, argv, .text);
}
fn writeFile(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return fileAccess(context.?, argc, argv, .write);
}

fn fileAccess(ctx: *js.JSContext, argc: c_int, argv: [*c]js.JSValue, op: enum { bytes, text, write }) js.JSValue {
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    const expected: c_int = if (op == .write) 2 else 1;
    if (argc != expected or js.JS_IsString(argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected a file path");
    var name = InputView{};
    defer name.deinit(ctx);
    const path = name.read(ctx, argv[0]) catch return .{ .tag = js.JS_TAG_EXCEPTION };
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) return js.JS_ThrowTypeError(ctx, "invalid file path");
    // Check the caller's spelling before resolveAlloc drops trailing
    // separators and dot segments, or Win32 strips a final dot or space.
    const last = path[path.len - 1];
    const leaf = std.fs.path.basename(path);
    if (std.fs.path.isSep(last) or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, ".."))
        return js.JS_ThrowTypeError(ctx, "expected a file, not a directory");
    if (op == .write and (last == '.' or last == ' ') and !std.mem.startsWith(u8, path, "\\\\?\\"))
        return js.JS_ThrowTypeError(ctx, "ambiguous Windows file name");
    var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer temp.deinit();
    const a = temp.allocator();
    const dir = host.timers.entry_dir orelse "";
    if (std.fs.path.isAbsolute(path)) {
        if (std.fs.path.diskDesignator(path).len == 0) return js.JS_ThrowTypeError(ctx, "expected fully qualified file path");
    } else if (!std.fs.path.isAbsolute(dir) or std.mem.indexOfScalar(u8, path, ':') != null) return js.JS_ThrowTypeError(ctx, "expected entry-relative file path");
    const target = std.fs.path.resolveAlloc(a, &.{ dir, path }) catch return js.JS_ThrowOutOfMemory(ctx);
    const limit = 1024 * 1024;
    if (op == .write) {
        var view = InputView{};
        defer view.deinit(ctx);
        const bytes = view.readData(ctx, argv[1]) catch return .{ .tag = js.JS_TAG_EXCEPTION };
        if (bytes.len > limit) return js.JS_ThrowRangeError(ctx, "file exceeds 1 MiB");
        var code: u32 = 0;
        saveFile(host.io, a, target, bytes, &code) catch |err| {
            if (code != 0) return js.JS_ThrowInternalError(ctx, "writeFile: %s (Windows %u): %s", @errorName(err).ptr, code, name.string);
            return js.JS_ThrowInternalError(ctx, "writeFile: %s: %s", @errorName(err).ptr, name.string);
        };
        return .{ .tag = js.JS_TAG_UNDEFINED };
    }
    const bytes = std.Io.Dir.cwd().readFileAlloc(host.io, target, a, .limited(limit + 1)) catch |err| return js.JS_ThrowInternalError(ctx, "readFile: %s: %s", @errorName(err).ptr, name.string);
    if (bytes.len > limit) return js.JS_ThrowRangeError(ctx, "file exceeds 1 MiB");
    if (op == .bytes) return js.JS_NewArrayBufferCopy(ctx, bytes.ptr, bytes.len);
    if (!std.unicode.utf8ValidateSlice(bytes)) return js.JS_ThrowTypeError(ctx, "invalid UTF-8 file");
    return js.JS_NewStringLen(ctx, bytes.ptr, bytes.len);
}

// fileAccess has resolved the path to an absolute Windows path. Win32
// file APIs still impose MAX_PATH unless given an extended-length name.
fn writePath(arena: std.mem.Allocator, path: []const u8) ![:0]const u16 {
    if (path.len >= 32767 * 3) return error.NameTooLong;
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, path);
    if (wide.len >= 32767) return error.NameTooLong;
    if (wide.len < 260 or std.mem.startsWith(u8, path, "\\\\?\\") or std.mem.startsWith(u8, path, "\\\\.\\")) return wide;
    const unc = std.mem.startsWith(u8, path, "\\\\");
    const prefix: []const u16 = if (unc) std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\UNC\\") else std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
    const rest = if (unc) wide[2..] else wide;
    if (prefix.len + rest.len >= 32767) return error.NameTooLong;
    const result = try arena.allocSentinel(u16, prefix.len + rest.len, 0);
    @memcpy(result[0..prefix.len], prefix);
    @memcpy(result[prefix.len..], rest);
    return result;
}

fn saveFile(io: std.Io, arena: std.mem.Allocator, path: []const u8, bytes: []const u8, code: *u32) !void {
    const parent = std.fs.path.dirname(path) orelse return error.InvalidFilePath;
    var nonce: u128 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const tmp = try std.fs.path.join(arena, &.{ parent, &std.fmt.hex(nonce) });
    const from = try writePath(arena, tmp);
    const to = try writePath(arena, path);
    // Use the same Windows path interpretation for creation, replacement and cleanup.
    const file = win.CreateFileW(from.ptr, 0x40000000, 0, null, win.CREATE_NEW, win.FILE_ATTRIBUTE_NORMAL, null);
    if (file == win.INVALID_HANDLE_VALUE) {
        code.* = win.GetLastError();
        return switch (code.*) {
            win.ERROR_ACCESS_DENIED => error.TempFileAccessDenied,
            win.ERROR_PATH_NOT_FOUND => error.FileNotFound,
            else => error.TempFileCreateFailed,
        };
    }
    errdefer _ = win.DeleteFileW(from.ptr);
    {
        defer _ = win.CloseHandle(file);
        var rest = bytes;
        while (rest.len != 0) {
            var written: u32 = 0;
            if (win.WriteFile(file, rest.ptr, @intCast(rest.len), &written, null) == 0) {
                code.* = win.GetLastError();
                return error.FileWriteFailed;
            }
            if (written == 0) return error.FileWriteFailed;
            rest = rest[written..];
        }
    }
    if (win.MoveFileExW(from.ptr, to.ptr, win.MOVEFILE_REPLACE_EXISTING) == 0) {
        code.* = win.GetLastError();
        return error.FileReplaceFailed;
    }
}

fn startBuffered(ctx: *js.JSContext, line: []const u8, cfg: *const Config, value: ?js.JSValue) !External {
    var view = InputView{};
    defer view.deinit(ctx);
    return External.spawn(line, cfg.working_directory, if (value) |v| try view.readData(ctx, v) else null, false, .{ .base = cfg.client_environment, .overrides = cfg.environment });
}

const InputView = struct {
    string: [*c]const u8 = null,
    backing: js.JSValue = .{ .tag = js.JS_TAG_UNDEFINED },

    fn deinit(self: InputView, ctx: *js.JSContext) void {
        if (self.string != null) js.JS_FreeCString(ctx, self.string);
        js.JS_FreeValue(ctx, self.backing);
    }

    fn readData(self: *InputView, ctx: *js.JSContext, value: js.JSValue) ![]const u8 {
        const bytes = try self.read(ctx, value);
        // QuickJS preserves unmatched UTF-16 surrogates in its C strings.
        // Only string payloads promise UTF-8. Binary views are opaque.
        if (self.string != null and !std.unicode.utf8ValidateSlice(bytes)) {
            _ = js.JS_ThrowTypeError(ctx, "unpaired surrogate in input string");
            return error.InputException;
        }
        return bytes;
    }

    fn read(self: *InputView, ctx: *js.JSContext, value: js.JSValue) ![]const u8 {
        var size: usize = 0;
        if (js.JS_IsString(value) != 0) {
            self.string = js.JS_ToCStringLen2(ctx, &size, value, 0);
            if (self.string == null) return error.InputException;
            return self.string[0..size];
        } else {
            const raw = js.JS_GetArrayBuffer(ctx, &size, value);
            if (raw != null) {
                return raw[0..size];
            } else {
                js.JS_FreeValue(ctx, js.JS_GetException(ctx));
                var offset: usize = 0;
                var count: usize = 0;
                self.backing = js.JS_GetTypedArrayBuffer(ctx, value, &offset, &count, null);
                if (js.JS_IsException(self.backing) != 0) return error.InputException;
                const base = js.JS_GetArrayBuffer(ctx, &size, self.backing);
                if (base == null) return error.InputException;
                if (offset > size or count > size - offset) {
                    _ = js.JS_ThrowRangeError(ctx, "invalid input view");
                    return error.InputException;
                }
                return base[offset..][0..count];
            }
        }
    }
};

fn cancelProcess(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return cancelTask(context.?, argc, argv, false);
}

fn cancelHttp(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return cancelTask(context.?, argc, argv, true);
}

fn cancelTask(ctx: *js.JSContext, argc: c_int, argv: [*c]js.JSValue, http: bool) js.JSValue {
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    const id = (if (argc == 1) callbackId(ctx, argv[0]) else null) orelse return js.JS_ThrowRangeError(ctx, "invalid process id");
    for (host.timers.list.items, 0..) |entry, i| {
        if (entry.id != id or (if (http) entry.http == null else entry.process == null)) continue;
        const removed = host.timers.list.orderedRemove(i);
        if (removed.process) |process| destroyProcess(process);
        removed.release(ctx);
        return js.JS_NewBool(ctx, 1);
    }
    return js.JS_NewBool(ctx, 0);
}

fn schedule(ctx: *js.JSContext, argc: c_int, argv: [*c]js.JSValue, repeat: bool) js.JSValue {
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    if (argc < 1 or js.JS_IsFunction(ctx, argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected callback");
    var ms: f64 = 0;
    if (argc > 1 and (js.JS_IsNumber(argv[1]) == 0 or js.JS_ToFloat64(ctx, &ms, argv[1]) < 0 or !std.math.isFinite(ms) or ms < 0 or ms > 0x7fffffff))
        return js.JS_ThrowRangeError(ctx, "invalid delay");
    const delay: u32 = @intFromFloat(ms);
    const timers = host.timers;
    if (timers.next_id.* == std.math.maxInt(i32)) return js.JS_ThrowRangeError(ctx, "timer IDs exhausted");
    const entry = timers.list.addOne(std.heap.page_allocator) catch return js.JS_ThrowOutOfMemory(ctx);
    entry.* = .{ .id = timers.next_id.*, .callback = js.JS_DupValue(ctx, argv[0]), .due = GetTickCount64() + delay, .period = if (repeat) @max(1, delay) else 0 };
    timers.next_id.* += 1;
    return js.JS_NewInt32(ctx, entry.id);
}

fn timeout(ctx: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return schedule(ctx.?, argc, argv, false);
}

fn interval(ctx: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    return schedule(ctx.?, argc, argv, true);
}

fn cancel(ctx: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive context");
    const host: *Host = @ptrCast(@alignCast(data));
    if (if (argc > 0) callbackId(ctx.?, argv[0]) else null) |id| {
        for (host.timers.list.items, 0..) |entry, i| {
            if (entry.event != null or entry.shortcut or entry.process != null or entry.http != null or entry.id != id) continue;
            const removed = host.timers.list.orderedRemove(i);
            js.JS_FreeValue(ctx, removed.callback);
            break;
        }
    }
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

// Decoded paths live in the current evaluation arena. Keep URL separators
// distinct from escaped filename bytes before resolving dot segments.
fn modulePath(a: std.mem.Allocator, uri: []const u8) ![]const u8 {
    if (!std.ascii.startsWithIgnoreCase(uri, "file://")) return error.InvalidModuleUrl;
    const rest = uri["file://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidModuleUrl;
    const host = rest[0..slash];
    const path = rest[slash + 1 ..];
    const drive = path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and path[2] == '/';
    const unc = host.len != 0 and !(drive and std.ascii.eqlIgnoreCase(host, "localhost"));
    if (unc) {
        if (drive or std.mem.eql(u8, host, ".") or std.mem.eql(u8, host, "..") or path.len == 0 or path[0] == '/') return error.InvalidModuleUrl;
        for (host) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return error.InvalidModuleUrl;
    } else if (!drive) return error.InvalidModuleUrl;
    const result = try a.alloc(u8, uri.len);
    var n: usize = 0;
    if (unc) {
        @memcpy(result[0..2], "\\\\");
        @memcpy(result[2..][0..host.len], host);
        n = host.len + 2;
        result[n] = '\\';
        n += 1;
    }
    var i: usize = 0;
    while (i < path.len) : (n += 1) {
        var ch = path[i];
        i += 1;
        if (ch == '%') {
            if (path.len - i < 2 or !std.ascii.isHex(path[i]) or !std.ascii.isHex(path[i + 1])) return error.InvalidModuleUrl;
            ch = std.fmt.parseInt(u8, path[i..][0..2], 16) catch return error.InvalidModuleUrl;
            i += 2;
            if (ch == '/') return error.InvalidModuleUrl;
        } else if (ch == '#') return error.InvalidModuleUrl;
        if (ch < 32 or std.mem.indexOfScalar(u8, "\\?*\"<>|", ch) != null or (ch == ':' and (unc or n != 1))) return error.InvalidModuleUrl;
        result[n] = if (ch == '/') '\\' else ch;
    }
    if (!std.unicode.utf8ValidateSlice(result[0..n])) return error.InvalidModuleUrl;
    return result[0..n];
}

fn normalize(ctx: ?*js.JSContext, base: [*c]const u8, name: [*c]const u8, data: ?*anyopaque) callconv(.c) [*c]u8 {
    const host: *Host = @ptrCast(@alignCast(data.?));
    const raw = std.mem.span(name);
    const specifier = if (std.ascii.startsWithIgnoreCase(raw, "file://")) modulePath(host.arena, raw) catch |err| {
        if (err == error.OutOfMemory) {
            _ = js.JS_ThrowOutOfMemory(ctx);
        } else _ = js.JS_ThrowReferenceError(ctx, "invalid module URL: %s", name);
        return null;
    } else raw;
    const dir = std.fs.path.dirname(std.mem.span(base)) orelse "";
    const relative = std.mem.startsWith(u8, specifier, "./") or std.mem.startsWith(u8, specifier, "../") or
        std.mem.startsWith(u8, specifier, ".\\") or std.mem.startsWith(u8, specifier, "..\\");
    if (!std.fs.path.isAbsolute(specifier) and !(std.fs.path.isAbsolute(dir) and relative)) {
        _ = js.JS_ThrowReferenceError(ctx, "expected a local module path: %s", name);
        return null;
    }
    const path = std.fs.path.resolveAlloc(host.arena, &.{ dir, specifier }) catch {
        _ = js.JS_ThrowOutOfMemory(ctx);
        return null;
    };
    // Use the same filesystem spelling as the entry script. QuickJS compares
    // names byte-for-byte, while Windows may accept several spellings.
    const resolved = std.Io.Dir.cwd().realPathFileAlloc(host.io, path, host.arena) catch |err| switch (err) {
        error.OutOfMemory => {
            _ = js.JS_ThrowOutOfMemory(ctx);
            return null;
        },
        // An already loaded module can still be in the realm after deletion.
        // Leave a genuine read failure to loadModule.
        else => path,
    };
    return js.js_strndup(ctx, resolved.ptr, resolved.len);
}

fn moduleUrl(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var url: std.ArrayList(u8) = .empty;
    errdefer url.deinit(a);
    const extended_unc = std.ascii.startsWithIgnoreCase(path, "\\\\?\\UNC\\");
    const local = if (extended_unc) path[8..] else if (std.mem.startsWith(u8, path, "\\\\?\\")) path[4..] else path;
    const unc = extended_unc or std.mem.startsWith(u8, local, "\\\\");
    try url.appendSlice(a, if (extended_unc) "file://" else if (unc) "file:" else "file:///");
    const hex = "0123456789ABCDEF";
    for (local, 0..) |ch, i| {
        if (ch == '\\' or ch == '/') {
            try url.append(a, '/');
        } else if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~", ch) != null or (ch == ':' and i == 1 and !unc)) {
            try url.append(a, ch);
        } else try url.appendSlice(a, &.{ '%', hex[ch >> 4], hex[ch & 15] });
    }
    return url.toOwnedSlice(a);
}

fn setModuleMeta(ctx: ?*js.JSContext, compiled: js.JSValue, path: []const u8, main: bool) bool {
    const meta = js.JS_GetImportMeta(ctx, @ptrCast(@alignCast(compiled.u.ptr.?)));
    if (js.JS_IsException(meta) != 0) return false;
    defer js.JS_FreeValue(ctx, meta);
    const url = moduleUrl(std.heap.page_allocator, path) catch {
        _ = js.JS_ThrowOutOfMemory(ctx);
        return false;
    };
    defer std.heap.page_allocator.free(url);
    inline for (.{ "url", "filename", "dirname" }, .{ url, path, std.fs.path.dirname(path) orelse "" }) |key, bytes| {
        const str = js.JS_NewStringLen(ctx, bytes.ptr, bytes.len);
        if (js.JS_IsException(str) != 0 or js.JS_SetPropertyStr(ctx, meta, key, str) < 0) return false;
    }
    return js.JS_SetPropertyStr(ctx, meta, "main", js.JS_NewBool(ctx, @intFromBool(main))) >= 0;
}

fn loadModule(ctx: ?*js.JSContext, name: [*c]const u8, data: ?*anyopaque) callconv(.c) ?*js.JSModuleDef {
    const host: *Host = @ptrCast(@alignCast(data.?));
    const bytes = std.Io.Dir.cwd().readFileAlloc(host.io, std.mem.span(name), host.arena, .limited(1024 * 1024)) catch {
        _ = js.JS_ThrowReferenceError(ctx, "cannot read module: %s", name);
        return null;
    };
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) {
        _ = js.JS_ThrowSyntaxError(ctx, "invalid module encoding: %s", name);
        return null;
    }
    const source = host.arena.dupeSentinel(u8, bytes, 0) catch {
        _ = js.JS_ThrowOutOfMemory(ctx);
        return null;
    };
    const value = js.JS_Eval(ctx, source.ptr, source.len, name, js.JS_EVAL_TYPE_MODULE | js.JS_EVAL_FLAG_COMPILE_ONLY);
    if (js.JS_IsException(value) != 0) return null;
    // The context retains the compiled module in its module table.
    defer js.JS_FreeValue(ctx, value);
    if (!setModuleMeta(ctx, value, std.mem.span(name), false)) return null;
    return @ptrCast(@alignCast(value.u.ptr.?));
}

// Each hosted window has its own UI thread. Copy the message before the
// failed candidate and its QuickJS context are released.
threadlocal var failure_buf: [208]u8 = undefined;
threadlocal var failure_len: usize = 0;

pub fn diagnostic(err: anyerror) []const u8 {
    if (err == error.ScriptEvaluation and failure_len != 0) return failure_buf[0..failure_len];
    return @errorName(err);
}

fn scriptFailure(message: []const u8) error{ScriptEvaluation} {
    const prefix = "ScriptEvaluation: ";
    failure_len = 0;
    const view = std.unicode.Utf8View.init(message) catch return error.ScriptEvaluation;
    var it = view.iterator();
    var pos: usize = prefix.len;
    @memcpy(failure_buf[0..prefix.len], prefix);
    while (it.nextCodepoint()) |cp| {
        const clean = if (cp < 32 or (cp >= 127 and cp <= 159) or cp == 0x2028 or cp == 0x2029) @as(u21, ' ') else cp;
        if (pos + 4 > failure_buf.len) break;
        pos += std.unicode.utf8Encode(clean, failure_buf[pos..]) catch break;
    }
    if (pos > prefix.len) failure_len = pos;
    return error.ScriptEvaluation;
}

fn captureString(ctx: *js.JSContext, value: js.JSValue) error{ScriptEvaluation} {
    if (js.JS_IsString(value) == 0) return scriptFailure("");
    var len: usize = 0;
    const text = js.JS_ToCStringLen2(ctx, &len, value, 0);
    if (text == null) {
        js.JS_FreeValue(ctx, js.JS_GetException(ctx));
        return scriptFailure("");
    }
    defer js.JS_FreeCString(ctx, text);
    return scriptFailure(text[0..len]);
}

fn captureFailure(ctx: *js.JSContext, value: js.JSValue) error{ScriptEvaluation} {
    defer js.JS_FreeValue(ctx, value);
    if (js.JS_IsError(ctx, value) == 0) return captureString(ctx, value);
    // Never run a script getter or custom toString while processing an error.
    const atom = js.JS_NewAtom(ctx, "message");
    defer js.JS_FreeAtom(ctx, atom);
    var desc: js.JSPropertyDescriptor = undefined;
    const status = js.JS_GetOwnProperty(ctx, &desc, value, atom);
    if (status < 0) js.JS_FreeValue(ctx, js.JS_GetException(ctx));
    if (status <= 0) return scriptFailure("");
    defer js.JS_FreeValue(ctx, desc.value);
    defer js.JS_FreeValue(ctx, desc.getter);
    defer js.JS_FreeValue(ctx, desc.setter);
    return captureString(ctx, desc.value);
}

fn rejected(ctx: *js.JSContext, promise: js.JSValue) error{ScriptEvaluation} {
    return captureFailure(ctx, js.JS_PromiseResult(ctx, promise));
}

pub fn exception(ctx: *js.JSContext) error{ScriptEvaluation} {
    return captureFailure(ctx, js.JS_GetException(ctx));
}

fn set(context: ?*js.JSContext, _: js.JSValue, argc: c_int, argv: [*c]js.JSValue) callconv(.c) js.JSValue {
    const ctx = context.?;
    const data = js.JS_GetContextOpaque(ctx) orelse return js.JS_ThrowTypeError(ctx, "inactive configuration");
    const host: *Host = @ptrCast(@alignCast(data));
    if (argc != 2 or js.JS_IsString(argv[0]) == 0) return js.JS_ThrowTypeError(ctx, "expected a setting name and value");
    var len: usize = 0;
    const key = js.JS_ToCStringLen2(ctx, &len, argv[0], 0);
    if (key == null) return .{ .tag = js.JS_TAG_EXCEPTION };
    defer js.JS_FreeCString(ctx, key);
    // A setting key can itself carry text or an environment variable name.
    // Validate before parsing byte escapes or touching the configuration.
    if (!std.unicode.utf8ValidateSlice(key[0..len])) return js.JS_ThrowTypeError(ctx, "invalid setting name");
    const dot = std.mem.indexOfScalar(u8, key[0..len], '.') orelse return js.JS_ThrowTypeError(ctx, "expected section.key");
    const include = std.mem.eql(u8, key[0..len], "main.include");
    var string: [*c]const u8 = null;
    defer if (string != null) js.JS_FreeCString(ctx, string);
    var value: Config.Value = undefined;
    if (js.JS_IsString(argv[1]) != 0) {
        var size: usize = 0;
        string = js.JS_ToCStringLen2(ctx, &size, argv[1], 0);
        if (string == null) return .{ .tag = js.JS_TAG_EXCEPTION };
        value = .{ .str = string[0..size] };
    } else if (js.JS_IsBool(argv[1]) != 0) {
        value = .{ .boolean = js.JS_ToBool(ctx, argv[1]) != 0 };
    } else if (js.JS_IsNumber(argv[1]) != 0) {
        var n: f64 = 0;
        if (js.JS_ToFloat64(ctx, &n, argv[1]) < 0) return .{ .tag = js.JS_TAG_EXCEPTION };
        value = .{ .number = n };
    } else {
        const array = js.JS_IsArray(ctx, argv[1]);
        if (array < 0) return .{ .tag = js.JS_TAG_EXCEPTION };
        if (array == 0) return js.JS_ThrowTypeError(ctx, "invalid setting type");
        const length = js.JS_GetPropertyStr(ctx, argv[1], "length");
        defer js.JS_FreeValue(ctx, length);
        if (js.JS_IsException(length) != 0) return length;
        const limit: f64 = if (include) Config.max_config_files else Config.max_binding_targets;
        var n: f64 = 0;
        if (js.JS_IsNumber(length) == 0 or js.JS_ToFloat64(ctx, &n, length) != 0 or !std.math.isFinite(n) or
            n < 0 or n > limit or @trunc(n) != n) return js.JS_ThrowTypeError(ctx, "invalid setting array length");
        const lines = host.arena.alloc([]const u8, @intFromFloat(n)) catch return js.JS_ThrowOutOfMemory(ctx);
        for (lines, 0..) |*line, i| {
            const item = js.JS_GetPropertyUint32(ctx, argv[1], @intCast(i));
            defer js.JS_FreeValue(ctx, item);
            if (js.JS_IsException(item) != 0) return item;
            if (js.JS_IsString(item) == 0) return js.JS_ThrowTypeError(ctx, "expected a string array");
            var size: usize = 0;
            const bytes = js.JS_ToCStringLen2(ctx, &size, item, 0);
            if (bytes == null) return .{ .tag = js.JS_TAG_EXCEPTION };
            defer js.JS_FreeCString(ctx, bytes);
            line.* = host.arena.dupe(u8, bytes[0..size]) catch return js.JS_ThrowOutOfMemory(ctx);
        }
        if (include) return includePaths(ctx, host, lines);
        host.config.setTargets(host.arena, key[0..dot], key[dot + 1 .. len], lines) catch return js.JS_ThrowTypeError(ctx, "invalid binding list");
        host.changed = true;
        return .{ .tag = js.JS_TAG_UNDEFINED };
    }
    if (include) {
        if (value != .str) return js.JS_ThrowTypeError(ctx, "expected a TOML file path");
        return includePaths(ctx, host, &.{value.str});
    }
    // Avoid cloning the shortcut map on every timer and output event.
    if (host.original != null and !host.detached_environment and (std.mem.eql(u8, key[0..dot], "environment") or std.mem.eql(u8, key[0..len], "main.term"))) {
        if (host.config.environment) |env| host.config.environment = env.clone(host.arena) catch return js.JS_ThrowOutOfMemory(ctx);
        host.detached_environment = true;
    }
    if (host.original != null and !host.detached_text and std.mem.eql(u8, key[0..dot], "text-bindings")) {
        host.config.bindings.text = host.config.bindings.text.clone(host.arena) catch return js.JS_ThrowOutOfMemory(ctx);
        host.detached_text = true;
    }
    if (host.original != null and !host.detached_rules and std.mem.startsWith(u8, key[0..dot], "regex:")) {
        host.config.rules.list = host.config.rules.list.clone(host.arena) catch return js.JS_ThrowOutOfMemory(ctx);
        host.detached_rules = true;
    }
    host.config.set(host.arena, key[0..dot], key[dot + 1 .. len], value) catch
        return js.JS_ThrowTypeError(ctx, "invalid setting");
    host.changed = true;
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

fn includePaths(ctx: *js.JSContext, host: *Host, paths: []const []const u8) js.JSValue {
    if (paths.len == 0) return .{ .tag = js.JS_TAG_UNDEFINED };
    host.config.includeFiles(host.io, host.arena, paths) catch return js.JS_ThrowTypeError(ctx, "cannot include TOML file");
    host.detached_environment = true;
    host.detached_text = true;
    host.detached_rules = true;
    host.changed = true;
    return .{ .tag = js.JS_TAG_UNDEFINED };
}

test "script diagnostics preserve Unicode and avoid invoking accessors or retaining stale messages" {
    var rt = Runtime{};
    defer rt.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = Config{};
    const a = arena.allocator();
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(std.testing.io, a, &cfg, "throw '中文\\x00\\x1b\\r\\nend';", "throw.js"));
    try std.testing.expectEqualStrings("ScriptEvaluation: 中文    end", diagnostic(error.ScriptEvaluation));
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(std.testing.io, a, &cfg, "throw Error('🦀'.repeat(300));", "long.js"));
    const message = diagnostic(error.ScriptEvaluation);
    try std.testing.expect(message.len > 190 and message.len <= 208 and std.unicode.utf8ValidateSlice(message));
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(std.testing.io, a, &cfg, "const e=Error('old'); Object.defineProperty(e,'message',{get(){return 'invoked'}}); throw e;", "getter.js"));
    try std.testing.expectEqualStrings("ScriptEvaluation", diagnostic(error.ScriptEvaluation));
    try std.testing.expectEqualStrings("UnknownSetting", diagnostic(error.UnknownSetting));
}

test "script write paths count UTF-16 units and preserve extended UNC names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const part = try a.alloc(u8, 257);
    @memset(part, 'x');
    const drive = try std.mem.concat(a, u8, &.{ "D:\\", part });
    try std.testing.expectEqual(259, (try writePath(a, drive[0..259])).len);
    try std.testing.expectEqual(264, (try writePath(a, drive)).len);
    const unicode = try std.mem.concat(a, u8, &.{ drive[0..257], "🦀" });
    try std.testing.expectEqual(259, (try writePath(a, unicode)).len);
    const unc = try std.mem.concat(a, u8, &.{ "\\\\server\\share\\", part });
    const extended = try std.mem.concat(a, u8, &.{ "\\\\?\\UNC\\server\\share\\", part });
    const expected = try std.unicode.utf8ToUtf16LeAlloc(a, extended);
    try std.testing.expectEqualSlices(u16, expected, try writePath(a, unc));
    try std.testing.expectEqualSlices(u16, expected, try writePath(a, extended));
    const huge = try a.alloc(u8, 32763);
    @memset(huge, 'x');
    @memcpy(huge[0..3], "D:\\");
    try std.testing.expectError(error.NameTooLong, writePath(a, huge));
}

test "trusted scripts replace files in long entry-relative directories" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sub = "long-plugin-directory/";
    var path: std.ArrayList(u8) = .empty;
    for (0..13) |_| try path.appendSlice(a, sub);
    try tmp.dir.createDirPath(io, path.items);
    const dir = try tmp.dir.openDir(io, path.items, .{ .iterate = true });
    defer dir.close(io);
    try path.appendSlice(a, "状态.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = path.items, .data = "before" });
    try tmp.dir.writeFile(io, .{ .sub_path = "init.js", .data =
        \\const path = "long-plugin-directory/".repeat(13) + "状态.txt";
        \\if (termole.readTextFile(path) !== "before") throw Error("read");
        \\let rejected = false;
        \\try { termole.writeFile(path, "locked"); }
        \\catch (e) { if (!String(e).includes("FileReplaceFailed")) throw e; rejected = true; }
        \\if (!rejected || termole.readTextFile(path) !== "before") throw Error("locked replacement");
        \\setTimeout(() => {
        \\  for (const suffix of ["/", "\\", "/.", "/sub/..", ".", " "]) {
        \\    let failed = false;
        \\    try { termole.writeFile(path + suffix, "wrong"); } catch { failed = true; }
        \\    if (!failed || termole.readTextFile(path) !== "before") throw Error("directory path replaced file");
        \\  }
        \\  termole.writeFile("./" + path, "after");
        \\  if (termole.readTextFile(path) !== "after") throw Error("replace");
        \\}, 0);
    });
    var rt = Runtime{};
    defer rt.deinit();
    const src = Config.Source{ .io = io, .path = null, .js_path = try tmp.dir.realPathFileAlloc(io, "init.js", a) };
    const cfg = blk: {
        const target = try writePath(a, try tmp.dir.realPathFileAlloc(io, path.items, a));
        const file = win.CreateFileW(target.ptr, win.GENERIC_READ, win.FILE_SHARE_READ, null, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, null);
        if (file == win.INVALID_HANDLE_VALUE) return error.OpenFailed;
        defer _ = win.CloseHandle(file);
        break :blk src.load(a, &rt) catch |err| {
            std.debug.print("{s}\n", .{diagnostic(err)});
            return err;
        };
    };
    defer cfg.context.deinit();
    var entries = dir.iterate();
    try std.testing.expectEqualStrings("状态.txt", (try entries.next(io)).?.name);
    try std.testing.expect(try entries.next(io) == null);
    _ = cfg.callbackUpdate(io, a) catch |err| {
        std.debug.print("{s}\n", .{diagnostic(err)});
        return err;
    };
    try std.testing.expectEqualStrings("after", try tmp.dir.readFileAlloc(io, path.items, a, .limited(32)));
}

test "trusted files resolve against the entry across callbacks and preserve binary views" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rt = Runtime{};
    defer rt.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "init.js", .data =
        \\if (!termole.getenv("SystemRoot") || termole.getenv("TERMOLE_MISSING_2FEA763") !== null) throw Error();
        \\const file = "./插件.bin";
        \\termole.writeFile(file, "");
        \\if (termole.readFile(file).byteLength || termole.readTextFile(file)!=="") throw Error();
        \\termole.writeFile(file, new ArrayBuffer(1048576));
        \\if (termole.readFile(file).byteLength!==1048576) throw Error();
        \\termole.writeFile(file, new Uint8Array([40,0,255,128,50]).subarray(1,4));
        \\for (const bad of [()=>termole.readTextFile(file),()=>termole.readFile("missing"),
        \\    ()=>termole.writeFile(file,new ArrayBuffer(1048577)),()=>termole.writeFile(file,42),
        \\    ()=>termole.writeFile(file,"x\ud800"),
        \\    ()=>termole.readFile(file+"\0"),()=>termole.getenv("X=Y"),
        \\    ()=>termole.readFile(file+"/"),()=>termole.readTextFile(file+"/.."),
        \\    ()=>termole.writeFile(file+".","lost"),()=>termole.writeFile(file+" ","lost")]) {
        \\  let failed=false; try {bad()} catch {failed=true} if (!failed) throw Error();
        \\}
        \\if(new Uint8Array(termole.readFile(file)).join()!=="0,255,128")throw Error();
        \\termole.writeFile(file,"中\0文");
        \\setTimeout(()=>{if(termole.readTextFile(file)==="中\0文")termole.set("main.title","ok")},0);
    });
    const src = Config.Source{ .io = io, .path = null, .js_path = try tmp.dir.realPathFileAlloc(io, "init.js", a) };
    var cfg = try src.load(a, &rt);
    defer cfg.context.deinit();
    const result = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("ok"), result.title.?);
    try std.testing.expectEqualStrings("中\x00文", try tmp.dir.readFileAlloc(io, "插件.bin", a, .limited(32)));
}

test "QuickJS evaluates modules in isolated contexts and rejects invalid updates" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    try std.testing.expect(rt.ptr == null);
    const first = try rt.evaluate(std.testing.io, a, &cfg, "globalThis.temp=1; termole.set('scrollback.multiplier', 2+3);", "init.js");
    defer first.deinit();
    try std.testing.expectEqual(@as(f32, 5), cfg.multiplier);
    var candidate = Config{};
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(std.testing.io, a, &candidate, "termole.set('colors.background', 'invalid');", "init.js"));
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(std.testing.io, a, &candidate, "const = 0", "init.js"));
    const caught = try rt.evaluate(std.testing.io, a, &candidate, "try { termole.set('main.font','Wrong:size=nan'); } catch {} export const ok = true;", "init.js");
    defer caught.deinit();
    try std.testing.expectEqualSlices(u16, cfg.family, candidate.family);
    const second = try rt.evaluate(std.testing.io, a, &candidate, "if(globalThis.temp) throw Error(); termole.set('main.shell','pwsh.exe');", "init.js");
    defer second.deinit();
    try std.testing.expectEqualStrings("pwsh.exe", candidate.shell);
    try std.testing.expectEqual(@as(f32, 5), cfg.multiplier);
}

test "shared plugin data survives realm disposal, rejects failed candidates and resets" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    {
        cfg.context = try rt.evaluate(io, a, &cfg,
            \\termole.on('ready', () => {
            \\  const obj = {n:7, text:'中文'};
            \\  termole.sharedSet('__proto__', obj);
            \\  obj.n = 10;
            \\  obj.self = obj;
            \\  let rejected = 0;
            \\  for (const value of [obj, undefined, () => {}, 1n]) {
            \\    try { termole.sharedSet('__proto__', value); } catch { rejected++; }
            \\  }
            \\  if (rejected !== 4) throw Error();
            \\});
        , "writer.js");
        defer cfg.context.deinit();
        try cfg.context.emit(.{ .kind = .ready });
        try std.testing.expect(try cfg.callbackUpdate(io, a) == .none);
    }
    cfg = .{};
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &cfg, "termole.sharedSet('__proto__', false);", "bad.js"));
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\termole.on('ready', () => {
        \\  const value = termole.sharedGet('__proto__');
        \\  if (value === undefined) return;
        \\  if (value.text !== '中文') throw Error();
        \\  value.n = 99;
        \\  termole.set('scrollback.multiplier', termole.sharedGet('__proto__').n);
        \\});
    , "reader.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .ready });
    try std.testing.expectEqual(@as(f32, 7), (try cfg.callbackUpdate(io, a)).settings.multiplier);
    rt.clearShared();
    try cfg.context.emit(.{ .kind = .ready });
    try std.testing.expect(try cfg.callbackUpdate(io, a) == .none);
}

test "app id and notification templates outlive repeated callback arena replacements" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, storage.allocator(), &cfg,
        \\termole.set("main.app-id", "Termole.Test");
        \\termole.set("desktop-notifications.command", "notify.exe ${title} ${action-argument}");
        \\termole.set("desktop-notifications.command-action-argument", "--button ${action-label}");
        \\termole.set("desktop-notifications.close", "close.exe ${id}");
        \\termole.on("focus", () => termole.set("main.title", "updated"));
    , "notification-config.js");
    defer cfg.context.deinit();
    for (0..3) |_| {
        var next = std.heap.ArenaAllocator.init(std.testing.allocator);
        try cfg.context.emit(.{ .kind = .focus });
        const updated = blk: {
            errdefer next.deinit();
            const candidate = (try cfg.callbackUpdate(std.testing.io, next.allocator())).settings;
            try std.testing.expect(candidate.app_id.?.ptr != cfg.app_id.?.ptr);
            for ([_]@import("notify.zig").Template{ cfg.notification_command.?, cfg.notification_action, cfg.notification_close }, [_]@import("notify.zig").Template{ candidate.notification_command.?, candidate.notification_action, candidate.notification_close }) |old, fresh| {
                try std.testing.expect(old.ptr != fresh.ptr);
                for (old, fresh) |before, after| {
                    try std.testing.expect(before.ptr != after.ptr);
                    try std.testing.expectEqualStrings(before, after);
                }
            }
            break :blk candidate;
        };
        storage.deinit();
        storage = next;
        cfg = updated;
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Termole.Test"), cfg.app_id.?);
        try std.testing.expectEqualStrings("${title}", cfg.notification_command.?[1]);
        try std.testing.expectEqualStrings("${action-label}", cfg.notification_action[1]);
        try std.testing.expectEqualStrings("${id}", cfg.notification_close[1]);
    }
}

test "include arrays share ordering and rollback across script callbacks and CLI overrides" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rt = Runtime{};
    defer rt.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "基本.toml", .data = "[environment]\nFROM='base'\n[scrollback]\nmultiplier=3" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second.toml", .data = "[environment]\nFROM='second'\n[scrollback]\nmultiplier=7" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.toml", .data = "[environment]\nFROM='bad'\n[main]\nunknown=true" });
    const base = try tmp.dir.realPathFileAlloc(io, "基本.toml", a);
    const second = try tmp.dir.realPathFileAlloc(io, "second.toml", a);
    const bad = try tmp.dir.realPathFileAlloc(io, "bad.toml", a);
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg, try std.fmt.allocPrint(a,
        \\const base = String.raw`{s}`, second = String.raw`{s}`, bad = String.raw`{s}`;
        \\termole.set("main.include", [base, second]);
        \\termole.on("ready", () => {{
        \\  for (const paths of [[base,bad], [base,42], [base,"relative.toml"], Array(129).fill(base)]) {{
        \\    try {{ termole.set("main.include", paths); }} catch {{ continue; }}
        \\    throw Error("accepted invalid includes");
        \\  }}
        \\  termole.set("main.title", "kept");
        \\}});
    , .{ base, second, bad }), "include.js");
    defer cfg.context.deinit();
    try std.testing.expectEqualStrings("second", cfg.environment.?.get("FROM").?);
    try cfg.context.emit(.{ .kind = .ready });
    const updated = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqualStrings("second", updated.environment.?.get("FROM").?);
    try std.testing.expectEqual(7, updated.multiplier);
    const cli = try std.fmt.allocPrint(a, "main.include=['''{s}''','''{s}''']", .{ second, base });
    const source = Config.Source{ .io = io, .path = null, .overrides = &.{cli} };
    const loaded = try source.load(a, &rt);
    try std.testing.expectEqualStrings("base", loaded.environment.?.get("FROM").?);
    try std.testing.expectEqual(3, loaded.multiplier);
}

test "multi-target regex bindings validate every rule and replace atomically" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, a, &cfg,
        \\termole.set("regex:first.regex", "id([0-9]+)");
        \\termole.set("regex:second.regex", "name([a-z]+)");
        \\termole.set("key-bindings.regex-copy", ["[first] F1", "[second] F2"]);
        \\termole.on("ready", () => {
        \\    termole.set("key-bindings.regex-copy", ["[first] F3", "[missing] F4"]);
        \\});
    , "regex-list.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .ready });
    try std.testing.expectError(error.UnknownRegex, cfg.callbackUpdate(std.testing.io, a));
    try std.testing.expectEqualStrings("second", cfg.bindings.commandFor(.@"regex-copy", .{ .vk = 0x71 }).?);
    try cfg.setTargets(a, "key-bindings", "regex-copy", &.{ "[first] F3", "[second] F3" });
    try std.testing.expectError(error.DuplicateBinding, cfg.bindings.validate());
    try cfg.set(a, "key-bindings", "regex-copy", .{ .str = "none" });
    try cfg.bindings.validate();
    try std.testing.expect(cfg.bindings.targets.groups.get(.@"regex-copy").len == 0);
    try cfg.setTargets(a, "mouse-bindings", "pipe-visible", &.{ "[one] BTN_EXTRA", "[two] BTN_EXTRA" });
    try std.testing.expectError(error.DuplicateMouseBinding, cfg.mouse_bindings.validate());
}

test "caught invalid regex edits leave no partial rule in a callback" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, a, &cfg,
        \\termole.set("regex:keep.regex", "item([0-9]+)");
        \\termole.on("ready", () => {
        \\    for (const key of ["regex:new.regex", "regex:keep.regex", "regex:other.unknown"]) {
        \\        try { termole.set(key, "["); } catch (e) { continue; }
        \\        throw Error("accepted invalid setting");
        \\    }
        \\    termole.set("main.title", "valid");
        \\});
    , "regex-update.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .ready });
    const updated = (try cfg.callbackUpdate(std.testing.io, a)).settings;
    try std.testing.expectEqual(1, updated.rules.list.items.len);
    try std.testing.expectEqualStrings("item([0-9]+)", updated.rules.find("keep").?.pattern.?);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("valid"), updated.title.?);
}

test "unrelated callback edits survive removal of the session startup directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "startup", .default_dir);
    try tmp.dir.createDir(io, "other", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "init.js", .data =
        \\termole.on("ready", () => termole.set("main.title", "updated"));
        \\termole.on("blur", () => termole.set("main.working-directory", "startup"));
        \\termole.on("focus", () => termole.set("main.working-directory", "other"));
    });
    var rt = Runtime{};
    defer rt.deinit();
    var original = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer original.deinit();
    var next = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer next.deinit();
    const a = original.allocator();
    const source = Config.Source{
        .io = io,
        .path = null,
        .js_path = try tmp.dir.realPathFileAlloc(io, "init.js", a),
        .client_directory = try tmp.dir.realPathFileAlloc(io, ".", a),
        .working_directory = "startup",
    };
    var cfg = try source.load(a, &rt);
    defer cfg.context.deinit();
    try tmp.dir.deleteDir(io, "startup");
    try cfg.context.emit(.{ .kind = .ready });
    cfg = (try cfg.callbackUpdate(io, next.allocator())).settings;
    _ = original.reset(.free_all);
    try std.testing.expectEqualStrings("startup", std.fs.path.basename(cfg.working_directory.?));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("updated"), cfg.title.?);
    try cfg.context.emit(.{ .kind = .blur });
    try std.testing.expectError(error.InvalidWorkingDirectory, cfg.callbackUpdate(io, a));
    try cfg.context.emit(.{ .kind = .focus });
    const moved = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqualStrings("other", std.fs.path.basename(moved.working_directory.?));
}

test "caption font survives script callback arena replacement" {
    var rt = Runtime{};
    defer rt.deinit();
    var original = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer original.deinit();
    var next = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer next.deinit();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, original.allocator(), &cfg,
        \\termole.set("csd.font","Segoe UI:weight=bold, Consolas");
        \\termole.on("ready",()=>termole.set("csd.size",31));
    , "caption.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .ready });
    const updated = (try cfg.callbackUpdate(std.testing.io, next.allocator())).settings;
    try std.testing.expect(updated.caption_font.?.family.ptr != cfg.caption_font.?.family.ptr);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI,Consolas"), updated.caption_font.?.family);
    try std.testing.expectEqual(31, updated.caption_size.?);
}

test "HTTP script callback receives binary error response and cancellation removes handler" {
    try exerciseHttp(.response);
}

test "HTTP transport failure wakes the pending callback with no partial body" {
    try exerciseHttp(.failure);
}

test "HTTP worker completes independently after script replacement" {
    try exerciseHttp(.replace);
}

test "failed script evaluation and validation preserve a pending HTTP callback and live shortcut" {
    try exerciseHttp(.failed_reload);
}

fn exerciseHttp(mode: enum { response, failure, replace, failed_reload }) !void {
    var ws: win.WSADATA = undefined;
    try std.testing.expectEqual(0, win.WSAStartup(0x202, &ws));
    defer _ = win.WSACleanup();
    const listener = win.socket(win.AF_INET, win.SOCK_STREAM, 0);
    try std.testing.expect(listener != win.INVALID_SOCKET);
    defer _ = win.closesocket(listener);
    var addr = std.mem.zeroes(win.sockaddr_in);
    addr.sin_family = win.AF_INET;
    addr.sin_addr.S_un.S_addr = win.htonl(0x7f000001);
    var size: c_int = @sizeOf(win.sockaddr_in);
    try std.testing.expectEqual(0, win.bind(listener, @ptrCast(&addr), size));
    try std.testing.expectEqual(0, win.getsockname(listener, @ptrCast(&addr), &size));
    try std.testing.expectEqual(0, win.listen(listener, 1));
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    const code = try std.fmt.allocPrint(a,
        \\let calls = 0;
        \\termole.registerCommand("mark", () => ++calls);
        \\termole.bind("F7", () => termole.set("scrollback.multiplier", 10 + termole.executeCommand("mark")));
        \\termole.on("ready", () => {{
        \\  let invalid = 0;
        \\  for (const url of ["file:///bad","http://a:b@localhost/","http://bad\0url"]) {{
        \\    try {{ termole.httpGet(url,()=>{{}}); }} catch {{ invalid++; }}
        \\  }}
        \\  if (invalid !== 3) throw Error("url");
        \\  const url = "http://127.0.0.1:{d}/probe?q=2#ignored";
        \\  const id = termole.httpGet(url, r => {{
        \\    if ({s}) {{
        \\      if (!r.error || r.status !== 0 || r.body.byteLength !== 0) throw Error("failure");
        \\      termole.set("scrollback.multiplier", 8);
        \\      return;
        \\    }}
        \\    if (r.error !== null || r.status !== 404 || new Uint8Array(r.body).join() !== "0,255,65") throw Error("response");
        \\    const other = termole.httpGet(url, ()=>{{ throw Error("cancel"); }});
        \\    if (!termole.cancelHttp(other) || termole.cancelHttp(other)) throw Error("cancel");
        \\    termole.set("scrollback.multiplier", 8);
        \\  }});
        \\  clearTimeout(id);
        \\  if (termole.cancelProcess(id)) throw Error("wrong task");
        \\}});
    , .{ win.ntohs(addr.sin_port), if (mode == .failure) @as([]const u8, "true") else "false" });
    cfg.context = try rt.evaluate(io, a, &cfg, code, "http.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .ready });
    try std.testing.expect((try cfg.callbackUpdate(io, a)) == .none);
    var read_set = std.mem.zeroes(win.fd_set);
    read_set.fd_count = 1;
    read_set.fd_array[0] = listener;
    const wait_limit = win.timeval{ .tv_sec = 5, .tv_usec = 0 };
    try std.testing.expectEqual(1, win.select(0, &read_set, null, null, &wait_limit));
    const peer = win.accept(listener, null, null);
    try std.testing.expect(peer != win.INVALID_SOCKET);
    defer _ = win.closesocket(peer);
    const ms: u32 = 5000;
    try std.testing.expectEqual(0, win.setsockopt(peer, win.SOL_SOCKET, win.SO_RCVTIMEO, @ptrCast(&ms), 4));
    var buf: [4096]u8 = undefined;
    var used: usize = 0;
    while (std.mem.indexOf(u8, buf[0..used], "\r\n\r\n") == null) {
        const n = win.recv(peer, @ptrCast(buf[used..].ptr), @intCast(buf.len - used), 0);
        try std.testing.expect(n > 0);
        used += @intCast(n);
    }
    try std.testing.expect(std.mem.startsWith(u8, buf[0..used], "GET /probe?q=2 HTTP/"));
    var handles: [wait_capacity]win.HANDLE = undefined;
    try std.testing.expectEqual(1, cfg.context.taskHandles(&handles));
    try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
    try std.testing.expectEqual(@as(u32, win.WAIT_TIMEOUT), win.WaitForSingleObject(handles[0], 30));
    try std.testing.expect((try cfg.callbackUpdate(io, a)) == .none);
    if (mode == .failed_reload) {
        const pending = handles[0];
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const candidate =
            \\termole.bind("F7", () => termole.set("scrollback.multiplier", 99));
            \\termole.on("focus", () => { throw Error("discarded listener"); });
            \\setInterval(() => { throw Error("discarded timer"); }, 1);
        ;
        for ([_]anyerror{ error.ScriptEvaluation, error.DuplicateBinding }, 0..) |failure, i| {
            const source = if (i == 0) candidate ++ "\nthrow Error('reject');" else candidate ++ "\ntermole.set('text-bindings.bad', 'F7');";
            try tmp.dir.writeFile(io, .{ .sub_path = "candidate.js", .data = source });
            var next = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer next.deinit();
            const path = try tmp.dir.realPathFileAlloc(io, "candidate.js", next.allocator());
            const src = Config.Source{ .io = io, .path = null, .js_path = path };
            try std.testing.expectError(failure, src.load(next.allocator(), &rt));
            try std.testing.expectEqual(1, cfg.context.taskHandles(&handles));
            try std.testing.expectEqual(pending, handles[0]);
            try cfg.context.emit(.{ .kind = .focus });
            try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
            try std.testing.expect(try cfg.context.shortcut(try Bindings.Chord.parse("F7")));
            const original = try cfg.callbackUpdate(io, a);
            try std.testing.expectEqual(@as(f32, @floatFromInt(11 + i)), original.settings.multiplier);
        }
    }
    if (mode == .replace) {
        const current = win.GetCurrentProcess();
        var event: win.HANDLE = null;
        try std.testing.expect(win.DuplicateHandle(current, handles[0], current, &event, win.SYNCHRONIZE, 0, 0) != 0);
        defer _ = win.CloseHandle(event);
        var replacement = Config{};
        replacement.context = try rt.evaluate(io, a, &replacement, "termole.on('reload', () => termole.set('scrollback.multiplier', 7));", "replacement.js");
        cfg.context.deinit();
        cfg = replacement;
        try std.testing.expectEqual(0, cfg.context.taskHandles(&handles));
        try cfg.context.emit(.{ .kind = .reload });
        try std.testing.expectEqual(@as(f32, 7), (try cfg.callbackUpdate(io, a)).settings.multiplier);
        try std.testing.expectEqual(0, win.shutdown(peer, 1));
        try std.testing.expectEqual(@as(u32, win.WAIT_OBJECT_0), win.WaitForSingleObject(event, 5000));
        try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
        return;
    }
    const response = "HTTP/1.1 404 Not Found\r\nContent-Length: 3\r\nConnection: close\r\n\r\n\x00\xffA";
    if (mode == .failure) {
        const malformed = "HTTP/1.1 99999 Broken\r\n\r\n";
        try std.testing.expectEqual(@as(c_int, malformed.len), win.send(peer, malformed, malformed.len, 0));
        try std.testing.expectEqual(0, win.shutdown(peer, 1));
    } else try std.testing.expectEqual(@as(c_int, response.len), win.send(peer, response, response.len, 0));
    try std.testing.expectEqual(@as(u32, win.WAIT_OBJECT_0), win.WaitForSingleObject(handles[0], 5000));
    try std.testing.expectEqual(0, cfg.context.waitMillis());
    const update = try cfg.callbackUpdate(io, a);
    try std.testing.expectEqual(@as(f32, 8), update.settings.multiplier);
    try std.testing.expectEqual(0, cfg.context.taskHandles(&handles));
    try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
}

test "external callbacks collect binary streams independently and respect cancellation" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\termole.on('ready', () => {
        \\  let rejected = 0;
        \\  for (const command of ['', 'cmd.exe\0bad', 'termole-nonexistent-42.exe']) {
        \\    try { termole.run(command, () => {}); } catch { rejected++; }
        \\  }
        \\  if (rejected !== 3) throw Error();
        \\  const canceled = termole.run('powershell.exe -NoProfile -Command Start-Sleep 60', () => {throw Error()});
        \\  if (!termole.cancelProcess(canceled) || termole.cancelProcess(canceled)) throw Error();
        \\  let active = false;
        \\  setTimeout(() => { active = true; }, 1);
        \\  termole.set('environment.TERMOLE_RUN_TEST', '81');
        \\  const command = 'powershell.exe -NoProfile -NonInteractive -Command "if($env:TERMOLE_RUN_TEST -ne 81){exit 88};$b=New-Object byte[] 196608;$b[0]=255;[Console]::OpenStandardError().Write($b,0,$b.Length);$b[0]=128;[Console]::OpenStandardOutput().Write($b,0,$b.Length);exit 37"';
        \\  const id = termole.run(command, result => {
        \\    if (!active || result.error !== null || result.code !== 37) throw Error();
        \\    for (const [buf, first] of [[result.stdout,128],[result.stderr,255]]) {
        \\      const bytes = new Uint8Array(buf);
        \\      if (bytes.length !== 196608 || bytes[0] !== first || bytes[196607] !== 0) throw Error();
        \\    }
        \\    termole.set('scrollback.multiplier', 8);
        \\  });
        \\  clearTimeout(id);
        \\});
    , "external.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .ready });
    cfg = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqualStrings("81", cfg.environment.?.get("TERMOLE_RUN_TEST").?);
    const start = GetTickCount64();
    while (GetTickCount64() -% start < 10000) {
        const delay = cfg.context.waitMillis();
        var handles: [wait_capacity]win.HANDLE = undefined;
        const count = cfg.context.taskHandles(&handles);
        if (delay == 0xffffffff and count == 0) break;
        if (count != 0 and delay != 0) _ = win.WaitForMultipleObjects(count, &handles, 0, @min(delay, 1000));
        if (count == 0 and delay != 0) win.Sleep(@min(20, delay));
        const update = try cfg.callbackUpdate(io, a);
        if (update == .settings) {
            try std.testing.expectEqual(@as(f32, 8), update.settings.multiplier);
            try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
            return;
        }
    }
    return error.MissingExternalCallback;
}

test "external stdin snapshots typed views and drains stderr before the child reads" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\termole.on('ready', () => {
        \\  const cmd = 'powershell.exe -NoProfile -NonInteractive -Command "$b=New-Object byte[] 131072;[Console]::OpenStandardError().Write($b,0,$b.Length);[Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput());exit 23"';
        \\  const view = new Uint8Array(262146).subarray(1, -1);
        \\  view[0] = 255; view[view.length-1] = 128;
        \\  let rejected = 0;
        \\  for (const bad of [null, 42, {}, new ArrayBuffer(4194305), "\ud800", "a\udfff"]) {
        \\    try { termole.run(cmd, bad, () => {}); } catch { rejected++; }
        \\  }
        \\  if (rejected !== 6) throw Error("invalid task input accepted");
        \\  const blocked = termole.run('powershell.exe -NoProfile -Command Start-Sleep 60', view, () => {throw Error()});
        \\  if (!termole.cancelProcess(blocked)) throw Error();
        \\  let pending = 5;
        \\  termole.run('cmd.exe /d /q /c "echo done& exit 41"', view, r => {
        \\    if (!r.done || r.error !== "WriteFailed" || r.code !== 41 || r.stderr.byteLength !== 0) throw Error();
        \\    if (String.fromCharCode(...new Uint8Array(r.stdout)) !== "done\r\n") throw Error();
        \\    if (--pending === 0) termole.set("scrollback.multiplier", 9);
        \\  });
        \\  function check(input, size, expected) {
        \\    termole.run(cmd, input, r => {
        \\      if (r.error || r.code !== 23 || r.stderr.byteLength !== 131072 || r.stdout.byteLength !== size) throw Error();
        \\      const got = new Uint8Array(r.stdout);
        \\      for (const [index, value] of expected) if (got[index] !== value) throw Error();
        \\      if (--pending === 0) termole.set("scrollback.multiplier", 9);
        \\    });
        \\  }
        \\  check(view, 262144, [[0,255],[1,0],[262143,128]]);
        \\  view.fill(1);
        \\  check(new Uint8Array([0,255,10]).buffer, 3, [[0,0],[1,255],[2,10]]);
        \\  check("中\0", 4, [[0,228],[1,184],[2,173],[3,0]]);
        \\  check(new ArrayBuffer(0), 0, []);
        \\});
    , "input.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .ready });
    const start = GetTickCount64();
    while (GetTickCount64() -% start < 15000) {
        const delay = cfg.context.waitMillis();
        var handles: [wait_capacity]win.HANDLE = undefined;
        const count = cfg.context.taskHandles(&handles);
        if (delay == 0xffffffff and count == 0) break;
        if (count != 0 and delay != 0) _ = win.WaitForMultipleObjects(count, &handles, 0, @min(delay, 1000));
        if (count == 0 and delay != 0) win.Sleep(@min(20, delay));
        const update = try cfg.callbackUpdate(io, a);
        if (update == .settings) {
            try std.testing.expectEqual(@as(f32, 9), update.settings.multiplier);
            try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
            return;
        }
    }
    return error.MissingExternalCallback;
}

test "discarding a script context terminates its unfinished external process" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    var handle: win.HANDLE = null;
    defer if (handle != null) {
        _ = win.CloseHandle(handle);
    };
    {
        cfg.context = try rt.evaluate(io, a, &cfg,
            \\termole.on('ready', () => termole.run('powershell.exe -NoProfile -Command Start-Sleep 60', new Uint8Array(1048576), () => {}));
        , "dispose.js");
        defer cfg.context.deinit();
        try cfg.context.emit(.{ .kind = .ready });
        try std.testing.expect(try cfg.callbackUpdate(io, a) == .none);
        const process = cfg.context.callbacks.?.list.items[0].process.?;
        const current = win.GetCurrentProcess();
        try std.testing.expect(win.DuplicateHandle(current, process.process, current, &handle, win.SYNCHRONIZE, 0, 0) != 0);
        try std.testing.expectEqual(@as(u32, 258), win.WaitForSingleObject(handle, 0));
    }
    try std.testing.expectEqual(@as(u32, 0), win.WaitForSingleObject(handle, 5000));
}

test "invalid cancellation IDs cannot alias live listeners or timers" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, a, &cfg,
        \\const timer = setTimeout(() => termole.set('scrollback.multiplier', 17));
        \\const listener = termole.on('bell', () => termole.set('scrollback.multiplier', 23));
        \\for (const delta of [0.5, 2**32, -(2**32), NaN, Infinity]) {
        \\  clearTimeout(timer + delta);
        \\  clearInterval(timer + delta);
        \\  try { termole.off(listener + delta); } catch (e) { if (e instanceof TypeError) continue; }
        \\  throw Error('accepted invalid ID');
        \\}
    , "cancel.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .bell });
    try std.testing.expectEqual(@as(f32, 17), (try cfg.callbackUpdate(std.testing.io, a)).settings.multiplier);
    try std.testing.expectEqual(@as(f32, 23), (try cfg.callbackUpdate(std.testing.io, a)).settings.multiplier);
}

test "reload listeners fit as a group and see commit-time grid dimensions" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, a, &cfg,
        \\const f = e => {
        \\  if (e.cols !== 99 || e.rows !== 37) throw Error("stale dimensions");
        \\};
        \\const first = termole.on("reload", f);
        \\for (let i = 1; i < 1024; i++) termole.on("reload", f);
        \\termole.on("ready", f);
        \\try { termole.on("reload", f); throw Error("accepted unreachable listener"); }
        \\catch (e) { if (!(e instanceof RangeError)) throw e; }
        \\termole.off(first);
        \\termole.on("reload", f);
    , "reload.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .reload });
    try std.testing.expectError(error.EventQueueFull, cfg.context.emit(.{ .kind = .ready }));
    cfg.context.updateReloadSize(99, 37);
    try std.testing.expectEqual(1024, cfg.context.callbacks.?.list.items.len);
    _ = try cfg.callbackUpdate(std.testing.io, a);
    try std.testing.expectEqual(1023, cfg.context.callbacks.?.list.items.len);
}

test "event bursts preserve whole listener groups and refresh pending resize at capacity" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, a, &cfg,
        \\setTimeout(() => {}, 60000);
        \\termole.on('resize', () => {});
        \\termole.on('focus', () => {});
        \\termole.on('focus', () => {});
        \\termole.bind('F8', () => {});
    , "events.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .resize, .cols = 20, .rows = 5 });
    for (0..600) |_| try cfg.context.emit(.{ .kind = .focus });
    const queue = cfg.context.callbacks.?;
    try std.testing.expectEqual(1024, queue.list.items.len);
    const key = try Bindings.Chord.parse("F8");
    try std.testing.expect(try cfg.context.shortcut(key));
    try std.testing.expect(try cfg.context.shortcut(key));
    try cfg.context.emit(.{ .kind = .resize, .cols = 90, .rows = 32 });
    try std.testing.expectEqual(1025, queue.list.items.len);
    try std.testing.expectEqual(90, queue.list.items[1].event.?.cols);
    try std.testing.expectEqual(32, queue.list.items[1].event.?.rows);
    _ = try cfg.callbackUpdate(std.testing.io, a);
    try std.testing.expect(try cfg.context.shortcut(key));
    try std.testing.expectEqual(1025, queue.list.items.len);
}

test "named commands survive failed replacement and are local to each script context" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\function rejects(fn) {
        \\  try { fn(); } catch (err) { if (err instanceof TypeError) return; throw err; }
        \\  throw Error('expected TypeError');
        \\}
        \\for (const name of ['', 'a b', 'a\0b', 'bad\ud800', null]) rejects(() => termole.registerCommand(name, () => {}));
        \\rejects(() => termole.registerCommand('bad', 1));
        \\rejects(() => termole.executeCommand('unknown'));
        \\const id = termole.registerCommand('test.增加', (obj, n) => {
        \\  termole.off(id);
        \\  termole.registerCommand('test.增加', () => 19);
        \\  return obj.value + n;
        \\});
        \\rejects(() => termole.registerCommand('test.增加', () => {}));
        \\termole.registerCommand('fail', () => { throw TypeError('command failed'); });
        \\termole.bind('F8', () => {
        \\  rejects(() => termole.executeCommand('fail'));
        \\  termole.set('scrollback.multiplier', termole.executeCommand('test.增加', {value: 5}, 2));
        \\});
    , "commands.js");
    defer cfg.context.deinit();
    var next = Config{};
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &next,
        \\termole.registerCommand('test.增加', () => 99);
        \\throw Error('replacement failed');
    , "broken.js"));
    next.context = try rt.evaluate(io, a, &next,
        \\termole.registerCommand('test.增加', async () => 42);
        \\termole.bind('F8', async () => termole.set('scrollback.multiplier', await termole.executeCommand('test.增加')));
    , "new.js");
    defer next.context.deinit();
    const key = try Bindings.Chord.parse("F8");
    for ([_]f32{ 7, 19 }) |expected| {
        try std.testing.expect(try cfg.context.shortcut(key));
        try std.testing.expectEqual(expected, (try cfg.callbackUpdate(io, a)).settings.multiplier);
    }
    try std.testing.expect(try next.context.shortcut(key));
    try std.testing.expectEqual(42, (try next.callbackUpdate(io, a)).settings.multiplier);
}

test "script shortcuts match exact modifiers and can unregister queued repeats" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\const id = termole.bind('Shift+Control+v', () => {
        \\  termole.off(id);
        \\  termole.set('scrollback.multiplier', 10);
        \\  termole.bind('F8', () => termole.set('scrollback.multiplier', 11));
        \\});
        \\termole.set('key-bindings.clipboard-paste', 'none');
        \\termole.bind('Shift+Insert', () => termole.set('main.selection-target', 'none'));
        \\clearInterval(id);
    , "shortcuts.js");
    defer cfg.context.deinit();
    try cfg.context.validateBindings(&cfg.bindings);
    const key = try Bindings.Chord.parse("Control+Shift+V");
    try std.testing.expect(!try cfg.context.shortcut(try Bindings.Chord.parse("Control+V")));
    try std.testing.expect(try cfg.context.shortcut(key));
    try std.testing.expect(try cfg.context.shortcut(key));
    try std.testing.expectEqual(@as(f32, 10), (try cfg.callbackUpdate(io, a)).settings.multiplier);
    try std.testing.expect(!try cfg.context.shortcut(key));
    try std.testing.expect(try cfg.callbackUpdate(io, a) == .none);
    try std.testing.expect(try cfg.context.shortcut(try Bindings.Chord.parse("F8")));
    try std.testing.expectEqual(@as(f32, 11), (try cfg.callbackUpdate(io, a)).settings.multiplier);
    try std.testing.expect(try cfg.context.shortcut(try Bindings.Chord.parse("Shift+Insert")));
    try std.testing.expect((try cfg.callbackUpdate(io, a)).settings.selection_target == .none);
}

test "script shortcuts reject duplicates, system keys and conflicting changes" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    for ([_][]const u8{
        "termole.bind('F8',()=>{});termole.bind('f8',()=>{})",
        "termole.bind('ISO_Left_Tab',()=>{});termole.bind('Shift+Tab',()=>{})",
        "termole.bind('Alt+F4',()=>{})",
        "termole.bind('bad',()=>{})",
        "termole.bind('F8',null)",
    }) |code| try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &cfg, code, "bad.js"));
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\termole.bind('F8', () => termole.set('key-bindings.maximize','F8'));
        \\termole.on('focus', () => termole.bind('Control+Shift+c',()=>{}));
    , "conflict.js");
    defer cfg.context.deinit();
    const key = try Bindings.Chord.parse("F8");
    try std.testing.expect(try cfg.context.shortcut(key));
    try std.testing.expectError(error.DuplicateBinding, cfg.callbackUpdate(io, a));
    try cfg.context.emit(.{ .kind = .focus });
    try std.testing.expectError(error.ScriptEvaluation, cfg.callbackUpdate(io, a));
    try cfg.context.validateBindings(&cfg.bindings);
}

test "script setting names reject isolated surrogates without restricting explicit byte bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rt = Runtime{};
    defer rt.deinit();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, a, &cfg,
        \\for (const name of ['text-bindings.\ud800', 'environment.bad\udc00']) {
        \\  try { termole.set(name, 'F7'); } catch (e) { if (e instanceof TypeError) continue; throw e; }
        \\  throw Error('accepted invalid setting key');
        \\}
        \\termole.set('text-bindings.\\xed\\xa0\\x80\\x00', 'F7');
        \\termole.set('text-bindings.\ud83d\ude80', 'F8');
    , "unicode-keys.js");
    defer cfg.context.deinit();
    try std.testing.expectEqualStrings("\xed\xa0\x80\x00", cfg.bindings.textFor(try Bindings.Chord.parse("F7")).?);
    try std.testing.expectEqualStrings("🚀", cfg.bindings.textFor(try Bindings.Chord.parse("F8")).?);
    try std.testing.expect(cfg.environment == null);
}

test "failed callback cannot remove a live text binding or reuse its chord" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rt = Runtime{};
    defer rt.deinit();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, a, &cfg,
        \\termole.set('text-bindings.hello','F7');
        \\termole.bind('F8',()=>{
        \\  termole.set('text-bindings.hello','none');
        \\  termole.set('text-bindings.other','F8');
        \\});
        \\termole.on('focus',()=>termole.bind('F7',()=>{}));
    , "text.js");
    defer cfg.context.deinit();
    try std.testing.expect(try cfg.context.shortcut(try Bindings.Chord.parse("F8")));
    try std.testing.expectError(error.DuplicateBinding, cfg.callbackUpdate(std.testing.io, a));
    try std.testing.expectEqualStrings("hello", cfg.bindings.textFor(try Bindings.Chord.parse("F7")).?);
    try cfg.context.emit(.{ .kind = .focus });
    try std.testing.expectError(error.ScriptEvaluation, cfg.callbackUpdate(std.testing.io, a));
}

test "session callbacks expose VT snapshots, selection and length-delimited UTF-8 input" {
    const Fixture = struct {
        term: Terminal,
        sent: std.ArrayList(u8) = .empty,
        mode: ?WindowMode = null,

        fn post(data: *anyopaque, command: Command) !void {
            const self: *@This() = @ptrCast(@alignCast(data));
            if (command != .window_mode) return error.UnexpectedCommand;
            if (self.mode != null) return error.CommandQueueFull;
            self.mode = command.window_mode;
        }

        fn info(data: *anyopaque, a: std.mem.Allocator) !Terminal.SessionInfo {
            const self: *@This() = @ptrCast(@alignCast(data));
            return self.term.sessionInfo(a);
        }

        fn text(data: *anyopaque, a: std.mem.Allocator, source: Terminal.Source) ![]u8 {
            const self: *@This() = @ptrCast(@alignCast(data));
            return self.term.text(a, source);
        }

        fn send(data: *anyopaque, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(data));
            try self.sent.appendSlice(std.testing.allocator, bytes);
        }

        fn select(data: *anyopaque, range: ?Terminal.Range) !void {
            const self: *@This() = @ptrCast(@alignCast(data));
            if (range) |cells| try self.term.selectRange(cells) else self.term.clearSelection();
        }
    };
    var fixture = Fixture{ .term = try Terminal.init(20, 2) };
    defer fixture.term.deinit();
    defer fixture.sent.deinit(std.testing.allocator);
    fixture.term.write("history\r\nhello 世界\r\nlast");
    var rt = Runtime{};
    defer rt.deinit();
    var other = Fixture{ .term = try Terminal.init(10, 2) };
    defer other.term.deinit();
    other.term.write("\x1b]2;窗口\x07\x1b]7;file:///D:/demo\x07");
    var first = Entry{ .data = &fixture, .info = Fixture.info, .text = Fixture.text, .post = Fixture.post, .pipe = false };
    var second = Entry{ .data = &other, .info = Fixture.info, .text = Fixture.text, .post = Fixture.post, .pipe = true };
    try rt.attach(&first);
    defer rt.detach(&first);
    try rt.attach(&second);
    defer rt.detach(&second);
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &cfg, "termole.send('early')", "early.js"));
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &cfg, "termole.setWindowMode('fullscreen')", "early.js"));
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\termole.on('ready', () => {
        \\  if (termole.text() !== 'hello 世界\nlast') throw Error('visible');
        \\  Object.defineProperty(Object.prototype, 'id', {set() { throw Error('inherited id'); }});
        \\  Object.defineProperty(Array.prototype, 0, {set() { throw Error('inherited index'); }, configurable:true});
        \\  const target = termole.sessions().find(entry => !entry.current && entry.pipe);
        \\  delete Array.prototype[0];
        \\  const local = termole.sessionInfo(), remote = termole.sessionInfo(target.id);
        \\  if (local.cols !== 20 || local.title !== null || local.directoryUri !== null || local.alternateScreen) throw Error('local');
        \\  if (remote.cols !== 10 || remote.rows !== 2 || remote.id !== target.id || remote.title !== '窗口' || remote.directoryUri !== 'file:///D:/demo') throw Error('remote');
        \\  for (const args of [[0], [1.5], ['1'], [999], [target.id, 1]]) {
        \\    try { termole.sessionInfo(...args); } catch { continue; }
        \\    throw Error('invalid session accepted');
        \\  }
        \\  for (const args of [[], [1], ['bad'], ['fullscreen', 0], ['windowed', 1.5], ['maximized', 999], ['fullscreen', target.id, 1]]) {
        \\    try { termole.setWindowMode(...args); } catch { continue; }
        \\    throw Error('bad mode or session accepted');
        \\  }
        \\  termole.setWindowMode('maximized');
        \\  termole.setWindowMode('fullscreen', target.id);
        \\  let full = false;
        \\  try { termole.setWindowMode('windowed', target.id); } catch { full = true; }
        \\  if (!full) throw Error('queue error ignored');
        \\  if (!termole.text('scrollback').startsWith('history\n')) throw Error('history');
        \\  if (termole.text('command-output') !== null || termole.text('selected') !== null) throw Error('empty');
        \\  termole.select(4,0,0,0);
        \\  let rejected = 0;
        \\  for (const x of [-1, 20, 0.5, NaN, 65536]) {
        \\    try { termole.select(0,0,x,0); } catch { rejected++; }
        \\  }
        \\  if (rejected !== 5 || termole.text('selected') !== 'hello') throw Error('selection');
        \\  termole.send(termole.text('selected') + '\0世界\r');
        \\  const bytes = Uint8Array.of(1, 0, 255, 128, 2);
        \\  termole.send(bytes.subarray(1, 4));
        \\  termole.send(Uint8Array.of(27, 91, 65).buffer);
        \\  termole.send(new Uint16Array([0, 0x1234, 0]).subarray(1, 2));
        \\  const buffer = new ArrayBuffer(4, {maxByteLength: 10});
        \\  const tracking = new Uint16Array(buffer, 2);
        \\  const fixed = new Uint16Array(buffer, 2, 1);
        \\  buffer.resize(7);
        \\  tracking.set([0x2211, 0x4433]);
        \\  termole.send(tracking);
        \\  termole.send(fixed);
        \\  buffer.resize(2);
        \\  termole.send(tracking);
        \\  try { termole.send(fixed); throw Error("out of bounds view"); }
        \\  catch (err) { if (!(err instanceof TypeError)) throw err; }
        \\  bytes.fill(0);
        \\  termole.send(new ArrayBuffer(0));
        \\  termole.send("\ud83d\ude42");
        \\  termole.send(Uint8Array.of(0xed, 0xa0, 0x80));
        \\  bytes.buffer.transferToFixedLength();
        \\  for (const bad of [null, 7, {}, [1, 2], bytes, bytes.buffer, "\ud800", "a\udfff", "\ud800x"]) {
        \\    let rejected = false;
        \\    try { termole.send(bad); } catch { rejected = true; }
        \\    if (!rejected) throw Error('invalid input accepted');
        \\  }
        \\  termole.selectBlock(2,1,1,0);
        \\  if (termole.text('selected') !== 'el\nas') throw Error('block');
        \\  termole.select();
        \\  if (termole.text('selected') !== null) throw Error('clear');
        \\});
    , "session.js");
    defer cfg.context.deinit();
    cfg.context.session = .{ .data = &fixture, .text = Fixture.text, .send = Fixture.send, .select = Fixture.select };
    try cfg.context.emit(.{ .kind = .ready });
    try std.testing.expect(try cfg.callbackUpdate(io, a) == .none);
    try std.testing.expectEqualStrings("hello\x00世界\r\x00\xff\x80\x1b[A\x34\x12\x11\x22\x33\x44\x11\x22🙂\xed\xa0\x80", fixture.sent.items);
    try std.testing.expect(fixture.mode == .maximized and other.mode == .fullscreen);
}

test "reload requests are deferred, coalesced and discarded on callback error" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &cfg, "termole.reload()", "invalid.js"));
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\termole.on('reload', () => termole.reload());
        \\termole.on('focus', () => {termole.reload(); throw Error()});
        \\termole.on('blur', async () => {
        \\  await Promise.resolve();
        \\  termole.reload();
        \\  termole.reload();
        \\  termole.set('scrollback.multiplier', 9);
        \\});
    , "init.js");
    defer cfg.context.deinit();
    for ([_]Event.Kind{ .reload, .focus }) |kind| {
        try cfg.context.emit(.{ .kind = kind });
        try std.testing.expectError(error.ScriptEvaluation, cfg.callbackUpdate(io, a));
        try std.testing.expect(try cfg.callbackUpdate(io, a) == .none);
    }
    try cfg.context.emit(.{ .kind = .blur });
    try std.testing.expect(try cfg.callbackUpdate(io, a) == .reload);
    try std.testing.expect(try cfg.callbackUpdate(io, a) == .none);
    try std.testing.expectEqual(@as(f32, 3), cfg.multiplier);
}

test "events coalesce dimensions, isolate errors and allow cancellation while dispatching" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\let id = termole.on('resize', e => {
        \\  termole.off(id);
        \\  termole.off(skip);
        \\  termole.set('scrollback.multiplier', 400);
        \\  throw Error();
        \\});
        \\let skip = termole.on('resize', () => { throw Error('cancelled'); });
        \\termole.on('resize', async e => {
        \\  if (e.type !== 'resize') throw Error();
        \\  await Promise.resolve();
        \\  termole.set('scrollback.multiplier', e.cols + e.rows);
        \\});
    , "events.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .focus });
    try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
    try cfg.context.emit(.{ .kind = .resize, .cols = 80, .rows = 20 });
    try cfg.context.emit(.{ .kind = .resize, .cols = 90, .rows = 21 });
    try std.testing.expectError(error.ScriptEvaluation, cfg.callbackUpdate(io, a));
    try std.testing.expectEqual(@as(f32, 3), cfg.multiplier);
    const updated = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqual(@as(f32, 111), updated.multiplier);
    try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
    try cfg.context.emit(.{ .kind = .resize, .cols = 50, .rows = 10 });
    try std.testing.expectEqual(@as(f32, 60), (try cfg.callbackUpdate(io, a)).settings.multiplier);
    try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
}

test "shell events own their data until dispatch, cancellation or teardown" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\const id = termole.on("commandStart", e => {
        \\  if (e.command !== "echo 中" || e.cols !== 80 || e.rows !== 24) throw Error();
        \\  termole.off(id);
        \\});
        \\termole.on("commandEnd", e => {
        \\  if (e.exitCode !== null || e.error !== "failure") throw Error();
        \\});
    , "shell.js");
    defer cfg.context.deinit();
    var name = "echo 中".*;
    const start = Event{ .kind = .commandStart, .detail = &name, .cols = 80, .rows = 24 };
    try cfg.context.emit(start);
    try cfg.context.emit(start);
    @memset(&name, 0);
    _ = try cfg.callbackUpdate(io, a);
    try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
    try cfg.context.emit(.{ .kind = .commandEnd, .detail = "failure" });
    _ = try cfg.callbackUpdate(io, a);
    try cfg.context.emit(.{ .kind = .commandEnd, .detail = "pending" });
}

test "notification snapshots survive OSC replacement and are released on context teardown" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\termole.on("notification", e => {
        \\  if (e.soundName !== (e.muted ? "" : "info") || e.muted !== !e.appName) throw Error();
        \\  termole.set("main.title", e.appName + e.title + "/" + e.body + e.category);
        \\});
    , "notification.js");
    defer cfg.context.deinit();
    var peer = Config{};
    peer.context = try rt.evaluate(io, a, &peer,
        \\termole.on("notification", e => termole.set("main.title", "peer/" + e.appName + e.body + e.category));
    , "peer.js");
    defer peer.context.deinit();
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    term.write("\x1b]99;f=5bel5YW3:t=am9i:s=aW5mbw==:d=0;标题\x07\x1b]99;p=body;消息🦀\x07");
    var message = term.takeAlerts().lastNotification().?;
    try cfg.context.emitWithMessage(.{ .kind = .notification }, &message);
    try std.testing.expectEqual(@as(u32, 0xffffffff), peer.context.waitMillis());
    term.write("\x1b]777;notify;next;second\x07");
    message = term.takeAlerts().lastNotification().?;
    try peer.context.emitWithMessage(.{ .kind = .notification }, &message);
    try cfg.context.emitWithMessage(.{ .kind = .notification }, &message);
    message = .{};
    const first = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("工具标题/消息🦀job"), first.title.?);
    const second = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("next/second"), second.title.?);
    const other = (try peer.callbackUpdate(io, a)).settings;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("peer/second"), other.title.?);
    try std.testing.expectEqual(@as(u32, 0xffffffff), peer.context.waitMillis());
    try cfg.context.emitWithMessage(.{ .kind = .notification }, &message);
}

test "notification click handlers receive window dimensions and can unsubscribe" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\for (const key of ["type", "title", "cols", "button", "buttons"])
        \\  Object.defineProperty(Object.prototype, key, {set() { throw Error('inherited event setter'); }});
        \\Object.defineProperty(Array.prototype, 0, {set() { throw Error('inherited button setter'); }});
        \\const id = termole.on("notificationClick", event => {
        \\  if (event.type !== "notificationClick" || event.cols !== 90 || event.rows !== 32) throw Error();
        \\  if (event.title !== "A" || event.body !== "B") throw Error();
        \\  if (event.appName !== "工具" || event.category !== "job,done") throw Error();
        \\  if (event.button !== 2 || event.buttons.join(",") !== "A&B,打开🦀") throw Error();
        \\  termole.off(id);
        \\  termole.set("main.title", "clicked");
        \\});
    , "notification.js");
    defer cfg.context.deinit();
    const click = Event{ .kind = .notificationClick, .cols = 90, .rows = 32 };
    var message = Terminal.Notification{};
    message.title[0] = 'A';
    message.body[0] = 'B';
    @memcpy(message.metadata.appName[0..6], "工具");
    @memcpy(message.metadata.category[0..8], "job,done");
    try message.buttons.append("A&B\u{2028}打开🦀");
    message.button = 2;
    try cfg.context.emitWithMessage(click, &message);
    try cfg.context.emitWithMessage(click, &message);
    const changed = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("clicked"), changed.title.?);
    try cfg.context.emit(click);
    try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
}

test "event registrations and queued callbacks belong only to the originating context" {
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const io = std.testing.io;
    var cfg = Config{};
    {
        const first = try rt.evaluate(io, a, &cfg, "termole.on('blur', () => { throw Error() });", "old.js");
        defer first.deinit();
        try first.emit(.{ .kind = .blur });
        try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &cfg, "termole.on('missing', () => {});", "bad.js"));
        try std.testing.expectEqual(@as(u32, 0), first.waitMillis());
    }
    cfg.context = try rt.evaluate(io, a, &cfg, "termole.on('reload', () => termole.set('main.title','new'));", "new.js");
    defer cfg.context.deinit();
    try cfg.context.emit(.{ .kind = .blur });
    try std.testing.expectEqual(@as(u32, 0xffffffff), cfg.context.waitMillis());
    try cfg.context.emit(.{ .kind = .reload });
    const changed = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("new"), changed.title.?);
}

test "timer cancellation, nested callbacks and atomic changes survive arena replacement" {
    const io = std.testing.io;
    var rt = Runtime{};
    defer rt.deinit();
    var old = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer old.deinit();
    var next = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer next.deinit();
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, old.allocator(), &cfg,
        \\termole.set('main.shell', 'custom.exe');
        \\termole.set('environment.TEST.name', '中文');
        \\termole.set('main.word-delimiters', '/。');
        \\termole.set('scrollback.indicator-format', '历史');
        \\termole.set('main.font', 'Consolas:weight=medium:slant=oblique');
        \\termole.set('main.font-bold', 'Courier New:weight=bold:size=12');
        \\termole.set('key-bindings.pipe-visible', '[example.exe] F7');
        \\termole.set('key-bindings.pipe-selected', ['[a.exe] F1 F2', '[b.exe] F3']);
        \\termole.set('mouse-bindings.pipe-selected', ['[one.exe] Alt+BTN_LEFT', '[two.exe] Alt+BTN_LEFT-2']);
        \\for (const bad of [[], ['[bad.exe] F4', 'oops'], [null], new Array(1025)]) {
        \\  try { termole.set('key-bindings.pipe-selected', bad); } catch { continue; }
        \\  throw Error('accepted bad binding');
        \\}
        \\termole.set('search-bindings.cursor-home', 'F8');
        \\termole.set('regex:id.regex', 'id:([0-9]+)');
        \\termole.set('url.regex', '(https://[[:alpha:]]+)');
        \\termole.set('key-bindings.regex-copy', '[id] F10');
        \\termole.set('text-bindings.a.\\x00b', 'F6');
        \\termole.set('url-bindings.toggle-url-visible', 'F9');
        \\termole.set('mouse-bindings.pipe-visible', '[alternate.exe] Alt+BTN_RIGHT');
        \\clearTimeout(setTimeout(() => { throw Error('cancelled') }, 0));
        \\const id = setInterval(() => {
        \\  clearInterval(id);
        \\  termole.set('scrollback.multiplier', 7);
        \\  setTimeout(async () => { await Promise.resolve(); termole.set('scrollback.multiplier', 8); });
        \\}, 0);
    , "init.js");
    defer cfg.context.deinit();
    try std.testing.expectEqual(@as(u32, 0), cfg.context.waitMillis());
    const updated = (try cfg.callbackUpdate(io, next.allocator())).settings;
    _ = old.reset(.free_all);
    try std.testing.expectEqualStrings("custom.exe", updated.shell);
    try std.testing.expectEqualStrings("中文", updated.environment.?.get("test.name").?);
    try std.testing.expectEqualStrings("id:([0-9]+)", updated.rules.find("id").?.pattern.?);
    try std.testing.expectEqualStrings("(https://[[:alpha:]]+)", updated.url_regex.?);
    try std.testing.expectEqualStrings("a.\x00b", updated.bindings.textFor(.{ .vk = 0x75 }).?);
    try std.testing.expectEqualSlices(u32, &.{ '/', '。' }, updated.word_breaks[Terminal.whitespace.len..]);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("历史"), updated.indicator_format);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Courier New"), updated.variants[0].?.family);
    try std.testing.expect(updated.font_style.weight == .medium and updated.font_style.slant == .oblique);
    try std.testing.expect(updated.variants[0].?.style.weight == .bold and updated.variants[0].?.size.? == 16);
    try std.testing.expectEqualStrings("example.exe", updated.bindings.commands.get(.@"pipe-visible").?);
    try std.testing.expectEqualStrings("a.exe", updated.bindings.commandFor(.@"pipe-selected", .{ .vk = 0x71 }).?);
    try std.testing.expectEqualStrings("b.exe", updated.bindings.commandFor(.@"pipe-selected", .{ .vk = 0x72 }).?);
    try std.testing.expectEqualStrings("two.exe", updated.mouse_bindings.resolve(.{ .button = .BTN_LEFT, .mods = @import("mouse_bindings.zig").alt, .count = 3 }).?.command.?);
    try std.testing.expect(updated.search_bindings.lookup(.{ .vk = 0x77 }) == .@"cursor-home");
    try std.testing.expect(updated.url_bindings.lookup(.{ .vk = 0x78 }) == .@"toggle-url-visible");
    try std.testing.expectEqualStrings("alternate.exe", updated.mouse_bindings.commands.get(.@"pipe-visible").?);
    try std.testing.expect(updated.mouse_bindings.lookup(.{ .button = .BTN_RIGHT, .mods = @import("mouse_bindings.zig").alt }) == .@"pipe-visible");
    try std.testing.expectEqual(@as(f32, 7), updated.multiplier);
    const final = (try updated.callbackUpdate(io, old.allocator())).settings;
    try std.testing.expectEqual(@as(f32, 8), final.multiplier);
    try std.testing.expectEqual(@as(u32, 0xffffffff), final.context.waitMillis());
}

test "a queued rejection from another realm cannot invalidate a healthy window" {
    var rt = Runtime{};
    defer rt.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config{};
    const peer = try rt.evaluate(std.testing.io, a, &cfg, "", "peer.js");
    defer peer.deinit();
    {
        const acquired = rt.enter();
        defer rt.leave(acquired);
        const src = "Promise.resolve().then(() => { throw Error('peer'); });";
        const job = js.JS_Eval(peer.ptr.?, src.ptr, src.len, "peer.js", js.JS_EVAL_TYPE_GLOBAL);
        defer js.JS_FreeValue(peer.ptr.?, job);
        try std.testing.expect(js.JS_IsJobPending(rt.ptr.?) != 0);
    }
    const healthy = try rt.evaluate(std.testing.io, a, &cfg, "await Promise.resolve();", "healthy.js");
    defer healthy.deinit();
    try std.testing.expect(js.JS_IsJobPending(rt.ptr.?) != 0);
    discardJobs(healthy.ptr.?);
    try std.testing.expect(js.JS_IsJobPending(rt.ptr.?) != 0);
    discardJobs(peer.ptr.?);
    try std.testing.expect(js.JS_IsJobPending(rt.ptr.?) == 0);
}

test "a synchronous timeout discards queued jobs before they can change a peer's shared state" {
    var rt = Runtime{};
    defer rt.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, a, &cfg,
        \\setTimeout(() => {
        \\  termole.sharedSet("counter", 7);
        \\  Promise.resolve().then(() => termole.sharedSet("counter", 99));
        \\  for (;;) {}
        \\});
        \\setTimeout(() => termole.set("scrollback.multiplier", 13));
    , "timeout.js");
    defer cfg.context.deinit();
    var peer = Config{};
    peer.context = try rt.evaluate(std.testing.io, a, &peer,
        \\setTimeout(() => termole.set("scrollback.multiplier", termole.sharedGet("counter")));
    , "peer.js");
    defer peer.context.deinit();
    try std.testing.expectError(error.ScriptTimeout, cfg.callbackUpdate(std.testing.io, a));
    try std.testing.expect(js.JS_IsJobPending(rt.ptr.?) == 0);
    try std.testing.expectEqual(@as(f32, 7), (try peer.callbackUpdate(std.testing.io, a)).settings.multiplier);
    try std.testing.expectEqual(@as(f32, 13), (try cfg.callbackUpdate(std.testing.io, a)).settings.multiplier);
}

test "a timed out Promise loop cannot resume on the next timer" {
    var rt = Runtime{};
    defer rt.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config{};
    cfg.context = try rt.evaluate(std.testing.io, a, &cfg,
        \\setTimeout(function again() { Promise.resolve().then(again); });
        \\setTimeout(async () => {
        \\  await Promise.resolve();
        \\  termole.set('scrollback.multiplier', 13);
        \\});
    , "loop.js");
    defer cfg.context.deinit();
    try std.testing.expectError(error.ScriptTimeout, cfg.callbackUpdate(std.testing.io, a));
    try std.testing.expect(js.JS_IsJobPending(rt.ptr.?) == 0);
    const next = (try cfg.callbackUpdate(std.testing.io, a)).settings;
    try std.testing.expectEqual(@as(f32, 13), next.multiplier);
}

test "handled returned promises preserve peer state and allow settings and reload" {
    const io = std.testing.io;
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var peer = Config{};
    peer.context = try rt.evaluate(io, a, &peer,
        \\setTimeout(() => termole.sharedSet("peer", 17));
    , "peer.js");
    defer peer.context.deinit();
    try std.testing.expect(try peer.callbackUpdate(io, a) == .none);
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\setTimeout(() => {
        \\  const p = Promise.reject("recovered");
        \\  Promise.resolve().then(() => p.catch(() =>
        \\    termole.set("scrollback.multiplier", termole.sharedGet("peer"))));
        \\  return p;
        \\});
        \\setTimeout(() => {
        \\  const p = Promise.reject("retry");
        \\  p.catch(() => termole.reload());
        \\  return p;
        \\});
        \\setTimeout(() => {
        \\  termole.reload();
        \\  return Promise.reject("unhandled");
        \\});
    , "live.js");
    defer cfg.context.deinit();
    var candidate = Config{};
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &candidate, "await Promise.reject('failed candidate')", "candidate.js"));
    try std.testing.expectEqual(@as(f32, 17), (try cfg.callbackUpdate(io, a)).settings.multiplier);
    try std.testing.expect(try cfg.callbackUpdate(io, a) == .reload);
    try std.testing.expectError(error.ScriptEvaluation, cfg.callbackUpdate(io, a));
    try std.testing.expectEqualStrings("ScriptEvaluation: unhandled", diagnostic(error.ScriptEvaluation));
}

test "unhandled microtask failures reject a candidate and cancel only the failed turn" {
    const io = std.testing.io;
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\const caught = Promise.reject('handled in another microtask');
        \\Promise.resolve().then(() => caught.catch(() => {}));
        \\setTimeout(() => {
        \\  termole.set('scrollback.multiplier',99);
        \\  termole.reload();
        \\  Promise.resolve().then(() => { throw new Error('detached callback'); });
        \\});
        \\setTimeout(() => Promise.reject('caught').catch(() => termole.set('scrollback.multiplier',7)));
    , "init.js");
    defer cfg.context.deinit();
    var candidate = Config{};
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &candidate,
        \\const ignored = Promise.reject('caught');
        \\Promise.reject(new Error('candidate failure'));
        \\ignored.catch(() => {});
        \\setInterval(() => {},1);
    , "bad.js"));
    try std.testing.expectEqualStrings("ScriptEvaluation: candidate failure", diagnostic(error.ScriptEvaluation));
    try std.testing.expectError(error.ScriptEvaluation, cfg.callbackUpdate(io, a));
    try std.testing.expectEqualStrings("ScriptEvaluation: detached callback", diagnostic(error.ScriptEvaluation));
    try std.testing.expectEqual(@as(f32, 3), cfg.multiplier);
    const next = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqual(@as(f32, 7), next.multiplier);
    try std.testing.expectEqual(@as(u32, 0xffffffff), next.context.waitMillis());
}

test "timer failures discard pending settings and failed reloads discard timers" {
    const io = std.testing.io;
    var rt = Runtime{};
    defer rt.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    cfg.context = try rt.evaluate(io, a, &cfg,
        \\termole.set('main.term', 'original');
        \\setTimeout(() => { termole.set('main.term','discard'); termole.set('scrollback.multiplier', 99); throw Error(); });
        \\setTimeout(() => termole.set('scrollback.multiplier', 5));
    , "init.js");
    defer cfg.context.deinit();
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &cfg, "setInterval(()=>{},50); throw Error()", "bad.js"));
    try std.testing.expectError(error.ScriptEvaluation, cfg.callbackUpdate(io, a));
    try std.testing.expectEqual(@as(f32, 3), cfg.multiplier);
    try std.testing.expectEqualStrings("original", cfg.environment.?.get("TERM").?);
    const updated = (try cfg.callbackUpdate(io, a)).settings;
    try std.testing.expectEqual(@as(f32, 5), updated.multiplier);
    try std.testing.expectEqual(@as(u32, 0xffffffff), updated.context.waitMillis());
}

test "module specifiers with embedded NUL cannot load a valid path prefix" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rt = Runtime{};
    defer rt.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "插件.js", .data = "globalThis.loaded = true; export const n = 1;" });
    const path = try tmp.dir.realPathFileAlloc(io, "插件.js", a);
    const entry = try std.fs.path.join(a, &.{ std.fs.path.dirname(path).?, "init.js" });
    var cfg = Config{};
    const dynamic = try rt.evaluate(io, a, &cfg,
        \\let caught = 0;
        \\for (const name of ['./插件.js\0.other', './插件.js\u0000']) {
        \\  try { await import(name); } catch (e) { if (e instanceof ReferenceError) caught++; }
        \\}
        \\if (caught !== 2 || globalThis.loaded) throw Error('truncated dynamic import');
        \\await import('./插件.js');
        \\if (!globalThis.loaded) throw Error('valid import failed');
    , entry);
    defer dynamic.deinit();
    try std.testing.expectError(error.ScriptEvaluation, rt.evaluate(io, a, &cfg, "import './插件.js\\u0000.other';", entry));
    try std.testing.expectEqualStrings("ScriptEvaluation: NUL in module specifier", diagnostic(error.ScriptEvaluation));
}

test "module URLs round trip and reject malformed paths before file access" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    for ([_][]const u8{ "D:\\扩展\\色 #%.js", "\\\\host\\share\\a%.js", "C:\\x+y.js" }) |path|
        try std.testing.expectEqualStrings(path, try modulePath(a, try moduleUrl(a, path)));
    try std.testing.expectEqualStrings("D:\\x.js", try modulePath(a, "FILE://localhost/D:/x.js"));
    for ([_][]const u8{
        "file:",                    "file://",          "file:///relative", "file:////host/share", "file://./pipe/x",
        "file://user@host/share/a", "file://host/C:/x", "file:///C:/x:y",   "file:///C:/x?query",  "file:///C:/x#hash",
        "file:///C:/%",             "file:///C:/%0g",   "file:///C:/%00",   "file:///C:/%ff",      "file:///C:/%2f",
        "file:///C:/%5C",           "file:///C:/%22",   "file:///C:/a\\b",
    }) |invalid| try std.testing.expectError(error.InvalidModuleUrl, modulePath(a, invalid));
}

test "local imports resolve from each module and refresh on reload" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var rt = Runtime{};
    defer rt.deinit();
    try tmp.dir.createDir(io, "lib", .default_dir);
    const unc = try moduleUrl(a, "\\\\host\\share\\a%.js");
    try std.testing.expectEqualStrings("file://host/share/a%25.js", unc);
    try std.testing.expectEqualStrings(unc, try moduleUrl(a, "\\\\?\\UNC\\host\\share\\a%.js"));
    try std.testing.expectEqualStrings("file:///D:/x%23.js", try moduleUrl(a, "\\\\?\\D:\\x#.js"));
    try tmp.dir.writeFile(io, .{ .sub_path = "init.js", .data =
        \\import {n} from './lib/theme.js';
        \\import './value.js';
        \\import './VALUE.JS';
        \\if (import.meta.main !== true || !import.meta.url.endsWith('/init.js')) throw Error('entry');
        \\const theme = await import(import.meta.url.slice(0, -7) + 'lib/first%20load.js');
        \\if (theme.value !== n || theme !== await import('./lib/first load.js')) throw Error('URL first');
        \\const {location} = await import('./lib/色 #%.js');
        \\for (const specifier of [location.url, location.filename, '.\\lib\\色 #%.js', './lib/../lib/色 #%.js', './LIB/色 #%.JS']) {
        \\  if ((await import(specifier)).location !== location) throw Error('duplicate module');
        \\}
        \\for (const suffix of ['?x', '#fragment', '%', '%00', '%2F', '%5c', '%ff']) {
        \\  let rejected = false;
        \\  try { await import(location.url + suffix); } catch (e) { rejected = e instanceof ReferenceError; }
        \\  if (!rejected) throw Error('invalid module URL accepted');
        \\}
        \\if (!location.url.endsWith('/lib/%E8%89%B2%20%23%25.js') || location.main !== false ||
        \\    location.dirname !== import.meta.dirname + '\\lib' ||
        \\    location.filename !== location.dirname + '\\色 #%.js') throw Error('dynamic');
        \\termole.set('scrollback.multiplier', n);
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/配色.txt", .data = "blue" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/first load.js", .data = "export {n as value} from '../value.js';" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/色 #%.js", .data =
        \\if (termole.readTextFile(import.meta.dirname + '/配色.txt') !== 'blue') throw Error('resource');
        \\export const location = import.meta;
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/theme.js", .data =
        \\if (import.meta.main !== false || !import.meta.url.endsWith('/lib/theme.js')) throw Error('nested');
        \\export {n} from '../value.js';
    });
    const src = Config.Source{ .io = io, .path = null, .js_path = try tmp.dir.realPathFileAlloc(io, "init.js", a) };
    try std.testing.expectError(error.ScriptEvaluation, src.load(a, &rt));
    try tmp.dir.writeFile(io, .{ .sub_path = "value.js", .data = "if(globalThis.once) throw Error(); globalThis.once=true; export const n=6;" });
    const first = try src.load(a, &rt);
    defer first.context.deinit();
    try std.testing.expectEqual(@as(f32, 6), first.multiplier);
    for ([_][]const u8{ "export const =", "\xff", "throw Error(); export const n=7;" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "value.js", .data = bad });
        try std.testing.expectError(error.ScriptEvaluation, src.load(a, &rt));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "value.js", .data = "export const n=8;" });
    const next = try src.load(a, &rt);
    defer next.context.deinit();
    try std.testing.expectEqual(@as(f32, 8), next.multiplier);
    try std.testing.expectEqual(@as(f32, 6), first.multiplier);
}
