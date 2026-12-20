const std = @import("std");
const c = @import("sdk");

extern fn termole_re_compile(*c_int, [*]u8, c_int, [*:0]const u8, usize, c_int, *Engine) ?[*]const u8;
extern fn termole_re_get_capture_count([*]const u8) c_int;
extern fn termole_re_get_alloc_count([*]const u8) c_int;
extern fn termole_re_exec([*]?[*]const u8, [*]const u8, [*]const u8, c_int, c_int, c_int, *Engine) c_int;

export fn termole_re_realloc(self: *Engine, ptr: ?*anyopaque, size: usize) ?*anyopaque {
    if (ptr == null) return if (size == 0) null else c.HeapAlloc(self.heap, 0, size);
    if (size == 0) {
        _ = c.HeapFree(self.heap, 0, ptr);
        return null;
    }
    return c.HeapReAlloc(self.heap, 0, ptr, size);
}
export fn termole_re_check_timeout(self: *Engine) c_int {
    return @intFromBool(c.GetTickCount64() >= self.deadline);
}
export fn termole_re_check_stack_overflow(_: *Engine, size: usize) c_int {
    var low: usize = 0;
    var high: usize = 0;
    c.GetCurrentThreadStackLimits(&low, &high);
    return @intFromBool(@intFromPtr(&low) -| low < size +| 65536);
}

fn namedClass(name: []const u8) ![]const u8 {
    const classes = .{
        .alnum = "\\p{Alphabetic}\\p{Nd}",
        .alpha = "\\p{Alphabetic}",
        .blank = "\\t\\p{Zs}",
        .cntrl = "\\p{Cc}",
        .digit = "0-9",
        .graph = "\\p{L}\\p{M}\\p{N}\\p{P}\\p{S}",
        .lower = "\\p{Lowercase}",
        .print = "\\p{L}\\p{M}\\p{N}\\p{P}\\p{S}\\p{Zs}",
        .punct = "\\p{P}\\p{S}",
        .space = "\\p{White_Space}",
        .upper = "\\p{Uppercase}",
        .xdigit = "0-9a-fA-F",
    };
    inline for (@typeInfo(@TypeOf(classes)).@"struct".field_names) |field| {
        if (std.mem.eql(u8, name, field)) return @field(classes, field);
    }
    return error.UnknownRegexClass;
}

const Pattern = struct {
    bytes: [:0]const u8,
    alternatives: bool,

    fn prepare(a: std.mem.Allocator, raw: []const u8) !Pattern {
        var buf: std.ArrayList(u8) = .empty;
        var inside = false;
        var alternate = false;
        var extended = false;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            const ch = raw[i];
            if (ch == '\\' and i + 1 < raw.len) {
                try buf.appendSlice(a, raw[i .. i + 2]);
                i += 1;
                if (!inside and (raw[i] == 'b' or raw[i] == 'B')) extended = true;
                continue;
            }
            if (inside and std.mem.startsWith(u8, raw[i..], "[:")) {
                const end = std.mem.indexOfPos(u8, raw, i + 2, ":]") orelse return error.InvalidRegex;
                try buf.appendSlice(a, try namedClass(raw[i + 2 .. end]));
                i = end + 1;
                continue;
            }
            if (!inside and ch == '[') {
                inside = true;
                try buf.append(a, ch);
                if (i + 1 < raw.len and raw[i + 1] == '^') {
                    try buf.append(a, '^');
                    i += 1;
                }
                // POSIX treats a leading ] as a literal.
                if (i + 1 < raw.len and raw[i + 1] == ']' and std.mem.indexOfScalar(u8, raw[i + 2 ..], ']') != null) {
                    try buf.appendSlice(a, "\\]");
                    i += 1;
                }
                continue;
            }
            if (!inside and ch == '|') alternate = true;
            if (!inside and (ch == '$' or std.mem.startsWith(u8, raw[i..], "(?"))) extended = true;
            if (ch == ']') inside = false;
            try buf.append(a, ch);
        }
        return .{ .bytes = try buf.toOwnedSliceSentinel(a, 0), .alternatives = alternate and !extended };
    }
};

pub const Engine = struct {
    heap: c.HANDLE,
    deadline: u64,
    code: [*]const u8 = undefined,
    anchored: ?[*]const u8 = null,
    slots: []?[*]const u8 = undefined,

    pub fn init(pattern: [:0]const u8) !Engine {
        if (pattern.len > 8192) return error.RegexTooLong;
        var self = Engine{ .heap = c.HeapCreate(0, 0, 16 * 1024 * 1024) orelse return error.OutOfMemory, .deadline = c.GetTickCount64() + 250 };
        errdefer self.deinit();
        var msg: [256]u8 = undefined;
        var len: c_int = 0;
        // LRE_FLAG_UNICODE, with a UTF-16 subject.
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const p = try Pattern.prepare(a, pattern);
        self.code = termole_re_compile(&len, &msg, msg.len, p.bytes.ptr, p.bytes.len, 1 << 4, &self) orelse return error.InvalidRegex;
        if (termole_re_get_capture_count(self.code) < 2) return error.MissingCapture;
        var n: usize = @intCast(termole_re_get_alloc_count(self.code));
        if (p.alternatives) {
            const anchored = try std.fmt.allocPrintSentinel(a, "(?:{s})$", .{p.bytes}, 0);
            self.anchored = termole_re_compile(&len, &msg, msg.len, anchored.ptr, anchored.len, (1 << 4) | (1 << 5), &self) orelse return error.InvalidRegex;
            n = @max(n, @as(usize, @intCast(termole_re_get_alloc_count(self.anchored.?))));
        }
        const buf = c.HeapAlloc(self.heap, 0, n * @sizeOf(?[*]const u8)) orelse return error.OutOfMemory;
        self.slots = @as([*]?[*]const u8, @ptrCast(@alignCast(buf)))[0..n];
        return self;
    }

    pub fn deinit(self: *Engine) void {
        _ = c.HeapDestroy(self.heap);
    }

    pub const Match = struct { start: usize, end: usize };
    pub fn next(self: *Engine, input: []const u16, cursor: *usize) !?Match {
        if (input.len > std.math.maxInt(c_int) / 2) return error.InputTooLong;
        while (cursor.* < input.len) {
            if (termole_re_check_timeout(self) != 0) return error.RegexTimeout;
            @memset(self.slots, null);
            const result = termole_re_exec(self.slots.ptr, self.code, @ptrCast(input.ptr), @intCast(cursor.*), @intCast(input.len), 1, self);
            if (result == 0) return null;
            if (result < 0) return error.RegexExecutionFailed;
            const base = @intFromPtr(input.ptr);
            var end = (@intFromPtr(self.slots[1].?) - base) / 2;
            if (self.anchored) |anchored| {
                // A sticky full match at the same start tests longer alternatives
                // without changing the capture numbering or splitting surrogates.
                const first = (@intFromPtr(self.slots[0].?) - base) / 2;
                const saved = self.slots[0..4].*;
                var limit = input.len;
                while (limit > end) : (limit -= 1) {
                    if (limit < input.len and input[limit] & 0xfc00 == 0xdc00) continue;
                    if (termole_re_check_timeout(self) != 0) return error.RegexTimeout;
                    const found = termole_re_exec(self.slots.ptr, anchored, @ptrCast(input.ptr), @intCast(first), @intCast(limit), 1, self);
                    if (found < 0) return error.RegexExecutionFailed;
                    if (found > 0) {
                        end = limit;
                        break;
                    }
                } else self.slots[0..4].* = saved;
            }
            cursor.* = end;
            if (self.slots[0] == self.slots[1]) {
                cursor.* += 1;
                if (cursor.* < input.len and input[cursor.*] & 0xfc00 == 0xdc00) cursor.* += 1;
            }
            if (self.slots[2] == null or self.slots[3] == null) continue;
            const left = (@intFromPtr(self.slots[2].?) - base) / 2;
            const right = (@intFromPtr(self.slots[3].?) - base) / 2;
            if (right > left and right <= end and left >= (@intFromPtr(self.slots[0].?) - base) / 2) return .{ .start = left, .end = right };
        }
        return null;
    }
};

test "POSIX named classes and leftmost longest alternation" {
    var engine = try Engine.init("([[:alpha:]]|[[:alpha:]]+[[:digit:]]+)");
    defer engine.deinit();
    const line = std.unicode.utf8ToUtf16LeStringLiteral("中a123😍Z");
    var i: usize = 0;
    try std.testing.expectEqual(5, (try engine.next(line, &i)).?.end);
    try std.testing.expectEqual(7, (try engine.next(line, &i)).?.start);
    try std.testing.expectError(error.UnknownRegexClass, Engine.init("([[:bad:]])"));
}

test "named classes in negated and mixed sets, escaped literals and Unicode" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const Case = struct { pattern: [:0]const u8, subject: []const u16 };
    for ([_]Case{
        .{ .pattern = "([[:alnum:]_-]+)", .subject = wide("中文_id-23") },
        .{ .pattern = "([[:blank:][:cntrl:]]+)", .subject = wide(" \t\r") },
        .{ .pattern = "([[:graph:][:space:]]+)", .subject = wide("a !") },
        .{ .pattern = "([[:lower:][:upper:][:punct:]]+)", .subject = wide("Ab!") },
        .{ .pattern = "([[:print:]]+)", .subject = wide("字 2") },
        .{ .pattern = "([[:xdigit:]]+)", .subject = wide("f01D") },
        .{ .pattern = "([^[:digit:]]+)", .subject = wide("hello") },
        .{ .pattern = "([]a]+)", .subject = wide("a]") },
        .{ .pattern = "(\\[\\[:digit:\\]\\])", .subject = wide("[[:digit:]]") },
    }) |case| {
        var engine = try Engine.init(case.pattern);
        defer engine.deinit();
        var at: usize = 0;
        const hit = (try engine.next(case.subject, &at)) orelse return error.ExpectedMatch;
        try std.testing.expectEqual(0, hit.start);
        try std.testing.expectEqual(case.subject.len, hit.end);
    }
}

test "Unicode capture offsets, missing groups and empty matches" {
    try std.testing.expectError(error.InvalidRegex, Engine.init("("));
    try std.testing.expectError(error.MissingCapture, Engine.init("abc"));
    var engine = try Engine.init("id:([0-9a-f]{3})|()");
    defer engine.deinit();
    const line = std.unicode.utf8ToUtf16LeStringLiteral("😍id:abc id:456");
    var i: usize = 0;
    try std.testing.expectEqual(5, (try engine.next(line, &i)).?.start);
    try std.testing.expectEqual(12, (try engine.next(line, &i)).?.start);
    try std.testing.expect(try engine.next(line, &i) == null);
}

test "launcher keeps match in one Windows argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sample = "中文 \" --extra \\";
    const line = try command(a, "\"test app.exe\" --value ${match}", sample);
    var args = try std.process.Args.Iterator.Windows.init(a, try std.unicode.utf8ToUtf16LeAlloc(a, line));
    defer args.deinit();
    try std.testing.expectEqualStrings("test app.exe", args.next().?);
    try std.testing.expectEqualStrings("--value", args.next().?);
    try std.testing.expectEqualStrings(sample, args.next().?);
    try std.testing.expect(args.next() == null);
    try std.testing.expectError(error.InvalidCommand, command(a, "${match} arg", sample));
}

pub const Rule = struct {
    name: []const u8,
    pattern: ?[:0]const u8 = null,
    launch: ?[]const u8 = null,
};

pub const Rules = struct {
    list: std.ArrayList(Rule) = .empty,
    pub fn find(self: Rules, name: []const u8) ?*Rule {
        for (self.list.items) |*rule| if (std.mem.eql(u8, name, rule.name)) return rule;
        return null;
    }

    pub fn set(self: *Rules, a: std.mem.Allocator, name: []const u8, key: []const u8, value: []const u8) !void {
        if (name.len == 0 or std.mem.indexOfAny(u8, name, ".[] \t") != null or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidRegex;
        const existing = self.find(name);
        var rule = if (existing) |entry| entry.* else Rule{ .name = name };
        if (std.mem.eql(u8, key, "regex")) {
            const pattern = try a.dupeSentinel(u8, value, 0);
            var compiled = try Engine.init(pattern);
            compiled.deinit();
            rule.pattern = pattern;
        } else if (std.mem.eql(u8, key, "launch")) {
            _ = try command(a, value, "test");
            rule.launch = try a.dupe(u8, value);
        } else return error.UnknownSetting;
        // A script can catch the error and continue editing this configuration.
        if (existing) |entry| {
            entry.* = rule;
        } else {
            rule.name = try a.dupe(u8, name);
            try self.list.append(a, rule);
        }
    }

    pub fn copyTo(self: *Rules, a: std.mem.Allocator) !void {
        self.list = try self.list.clone(a);
        for (self.list.items) |*rule| {
            rule.name = try a.dupe(u8, rule.name);
            if (rule.pattern) |v| rule.pattern = try a.dupeSentinel(u8, v, 0);
            if (rule.launch) |v| rule.launch = try a.dupe(u8, v);
        }
    }
};

pub fn quoted(a: std.mem.Allocator, line: *std.ArrayList(u8), arg: []const u8) !void {
    try line.append(a, '"');
    var slashes: usize = 0;
    for (arg) |ch| {
        if (ch == '\\') {
            slashes += 1;
            continue;
        }
        try line.appendNTimes(a, '\\', if (ch == '"') slashes * 2 + 1 else slashes);
        slashes = 0;
        try line.append(a, ch);
    }
    try line.appendNTimes(a, '\\', slashes * 2);
    try line.append(a, '"');
}

// Substitute only after parsing the trusted command into Windows arguments.
pub fn command(a: std.mem.Allocator, template: []const u8, match: []const u8) ![]const u8 {
    const token = "${match}";
    var args = try std.process.Args.Iterator.Windows.init(a, try std.unicode.utf8ToUtf16LeAlloc(a, template));
    defer args.deinit();
    const exe = args.next() orelse return error.InvalidCommand;
    if (exe.len == 0 or std.mem.indexOf(u8, exe, token) != null) return error.InvalidCommand;
    var line: std.ArrayList(u8) = .empty;
    try quoted(a, &line, exe);
    var used = false;
    while (args.next()) |arg| {
        try line.append(a, ' ');
        if (std.mem.eql(u8, arg, token)) {
            used = true;
            try quoted(a, &line, match);
        } else {
            if (std.mem.indexOf(u8, arg, token) != null) return error.InvalidCommand;
            try quoted(a, &line, arg);
        }
        if (line.items.len > 131068) return error.InvalidCommand;
    }
    if (!used) return error.InvalidCommand;
    return line.items;
}
