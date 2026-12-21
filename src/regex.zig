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
export fn termole_re_ere_refs(self: *Engine) c_int {
    return @intFromBool(self.ere_refs);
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
    check_longest: bool,
    has_end: bool,
    extended: bool,
    ere_refs: bool,

    // For a group that can always match empty, extra empty iterations
    // consume no input. glibc 2.43 keeps a final empty capture for two or
    // more bounded optional copies, but drops it for one or an open bound.
    fn nullableInterval(a: std.mem.Allocator, out: *std.ArrayList(u8), interval: []const u8) !bool {
        const comma = std.mem.indexOfScalar(u8, interval, ',') orelse return false;
        const lower = interval[1..comma];
        const upper = interval[comma + 1 .. interval.len - 1];
        if (lower.len == 0) return false;
        for (lower) |digit| if (!std.ascii.isDigit(digit)) return false;
        for (upper) |digit| if (!std.ascii.isDigit(digit)) return false;
        const min = std.fmt.parseInt(u16, lower, 10) catch return false;
        if (min > 32767) return false;
        if (upper.len == 0) {
            if (min <= 1) return false;
            try out.append(a, '+');
        } else {
            const max = std.fmt.parseInt(u16, upper, 10) catch return false;
            if (max <= min or max > 32767) return false;
            if (max - min == 1) {
                if (min <= 1) return false;
                try out.print(a, "{{1,{d}}}", .{max});
            } else try out.print(a, "{{{d}}}", .{max});
        }
        return true;
    }

    // Work on translated sets and escapes, after ruling out QuickJS syntax
    // anywhere in the expression. Never add a numbered capture.
    fn resolveTies(a: std.mem.Allocator, bytes: []const u8, references: bool) ![:0]const u8 {
        const Group = struct {
            start: usize,
            number: usize,
            outer_refs: u16,
            leading_run: ?usize = null,
            first: bool = true,
            anchored: bool = false,
            // A sequence needs every atom to be nullable. For alternatives
            // one nullable branch suffices. Assertions depend on position.
            nullable_sequence: bool = true,
            nullable_alternative: bool = false,
        };
        var groups: std.ArrayList(Group) = .empty;
        var captures: usize = 0;
        var available: u16 = 0;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < bytes.len) {
            const ch = bytes[i];
            // prepare replaces real end assertions in shortened subjects.
            if (ch == '$' or std.mem.startsWith(u8, bytes[i..], "(?!)")) {
                if (groups.items.len != 0) {
                    const group = &groups.items[groups.items.len - 1];
                    group.anchored = true;
                    group.nullable_sequence = false;
                }
                const end = i + @as(usize, if (ch == '$') 1 else 4);
                try out.appendSlice(a, bytes[i..end]);
                i = end;
                continue;
            }
            if (ch == '(') {
                captures += 1;
                try groups.append(a, .{ .start = out.items.len, .number = captures, .outer_refs = available });
                try out.append(a, ch);
                i += 1;
                continue;
            }
            if (ch == '|' or ch == ')') {
                if (groups.items.len != 0) {
                    const group = &groups.items[groups.items.len - 1];
                    const branch = out.items[group.start + 1 ..];
                    // glibc tries the adjacent alternative before a leading
                    // empty branch. A nullable atom is not an empty branch.
                    if (group.first and !group.anchored and branch.len > 1 and branch[0] == '|') {
                        std.mem.rotate(u8, branch, 1);
                    }
                    if (branch.len != 0) group.first = false;
                    if (ch == '|') {
                        group.nullable_alternative = group.nullable_alternative or group.nullable_sequence;
                        group.nullable_sequence = true;
                    }
                }
                if (ch == '|') {
                    // A sibling branch cannot reference an earlier branch's
                    // captures until the enclosing group has closed.
                    available = if (groups.items.len == 0) 0 else groups.items[groups.items.len - 1].outer_refs;
                    try out.append(a, ch);
                    i += 1;
                    continue;
                }
            }
            var atom = out.items.len;
            var optional_group = false;
            var begin = i;
            i += 1;
            if (ch == ')') {
                const group = groups.pop() orelse return error.InvalidRegex;
                // ([set]+|other)+ can split a run of N characters in
                // 2^(N-1) ways when the suffix fails. The enclosing + can
                // repeat the set itself. Never change an observable capture.
                if (group.leading_run) |plus| {
                    if (i < bytes.len and bytes[i] == '+' and !references and group.number != 1)
                        _ = out.orderedRemove(plus);
                }
                atom = group.start;
                optional_group = group.nullable_sequence or group.nullable_alternative;
                available = group.outer_refs;
                if (group.number <= 9) {
                    for (group.number..@min(captures, 9) + 1) |n| available |= @as(u16, 1) << @intCast(n);
                }
            } else if (ch == '[') {
                while (i < bytes.len) {
                    const c1 = bytes[i];
                    i += 1;
                    if (c1 == ']') break;
                    if (c1 == '\\' and i < bytes.len) {
                        // In a GNU ERE bracket expression both the slash
                        // and the digit are members, never a reference.
                        if (std.ascii.isDigit(bytes[i])) {
                            try out.appendSlice(a, bytes[begin..i]);
                            try out.append(a, '\\');
                            begin = i;
                        }
                        i += 1;
                    }
                }
            } else if (ch == '\\' and i < bytes.len) {
                const esc = bytes[i];
                i += 1;
                if (i < bytes.len and bytes[i] == '{' and (esc == 'u' or esc == 'p' or esc == 'P')) {
                    i = (std.mem.indexOfScalarPos(u8, bytes, i, '}') orelse return error.InvalidRegex) + 1;
                } else switch (esc) {
                    'x' => i = @min(i + 2, bytes.len),
                    'u' => i = @min(i + 4, bytes.len),
                    'c' => i = @min(i + 1, bytes.len),
                    '0' => {
                        try out.appendSlice(a, "\\x30");
                        begin = i;
                    },
                    '1'...'9' => {
                        if (available & (@as(u16, 1) << @intCast(esc - '0')) == 0) return error.InvalidRegex;
                        // GNU ERE consumes one digit. Keep the next digit
                        // literal, including any quantifier that follows it.
                        if (i < bytes.len and std.ascii.isDigit(bytes[i])) {
                            try out.print(a, "(?:\\{c})", .{esc});
                            begin = i;
                        }
                    },
                    else => {},
                }
            } else {
                while (i < bytes.len and bytes[i] & 0xc0 == 0x80) i += 1;
            }
            try out.appendSlice(a, bytes[begin..i]);
            if (i == bytes.len) break;
            const quantifier = i;
            switch (bytes[i]) {
                '*', '+', '?' => i += 1,
                '{' => i = (std.mem.indexOfScalarPos(u8, bytes, i, '}') orelse return error.InvalidRegex) + 1,
                else => {},
            }
            const interval = bytes[quantifier..i];
            if (ch == '[' and groups.items.len != 0 and std.mem.startsWith(u8, bytes[quantifier..], "+|")) {
                const parent = &groups.items[groups.items.len - 1];
                if (atom == parent.start + 1) parent.leading_run = out.items.len;
            }
            const stacked = interval.len != 0 and i < bytes.len and bytes[i] == '?';
            if (groups.items.len != 0 and !optional_group and !stacked) {
                const parent = &groups.items[groups.items.len - 1];
                const zero = if (interval.len == 0) false else switch (interval[0]) {
                    '*', '?' => true,
                    '{' => blk: {
                        const end = std.mem.indexOfScalar(u8, interval, ',') orelse interval.len - 1;
                        break :blk end > 1 and std.mem.allEqual(u8, interval[1..end], '0');
                    },
                    else => false,
                };
                if (!zero) parent.nullable_sequence = false;
            }
            if (interval.len == 0) continue;
            if (!optional_group or interval[0] != '{' or !try nullableInterval(a, &out, interval))
                try out.appendSlice(a, interval);
            // GNU ERE applies ? to the entire preceding repetition. Even
            // a{2,3}? may consume zero, two or three, but never one.
            if (stacked) {
                try out.insertSlice(a, atom, "(?:");
                try out.appendSlice(a, ")?");
                i += 1;
            }
        }
        return out.toOwnedSliceSentinel(a, 0);
    }

    fn prepare(a: std.mem.Allocator, raw: []const u8, prefix: bool) !Pattern {
        var buf: std.ArrayList(u8) = .empty;
        var inside = false;
        var alternate = false;
        var repeats: usize = 0;
        var repeated_group = false;
        var lazy = false;
        var extended = false;
        var has_end = false;
        var set_start: usize = 0;
        var range_end = false;
        var completed_range = false;
        var chained_range = false;
        var numeric = false;
        var references = false;
        var brace_open = false;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            const ch = raw[i];
            const after_dash = range_end;
            if (inside and completed_range and ch == '-' and i + 1 < raw.len and raw[i + 1] != ']')
                chained_range = true;
            if (ch & 0xc0 != 0x80) completed_range = after_dash;
            range_end = inside and !after_dash and ch == '-' and i > set_start;
            if (ch == '\\' and i + 1 < raw.len) {
                // Unicode mode rejects identity escapes such as \: and \#.
                // Encode literal punctuation without turning \- into a range.
                const escaped = raw[i + 1];
                if (std.ascii.isDigit(escaped)) {
                    numeric = true;
                    if (!inside and escaped != '0') references = true;
                }
                if (std.ascii.isPunctuation(escaped) and std.mem.indexOfScalar(u8, "^$\\.*+?()[]{}|/", escaped) == null) {
                    try buf.print(a, "\\x{x:0>2}", .{escaped});
                } else try buf.appendSlice(a, raw[i .. i + 2]);
                i += 1;
                if (!inside and (raw[i] == 'b' or raw[i] == 'B')) extended = true;
                continue;
            }
            if (inside and ch == '[' and i + 1 < raw.len and std.mem.indexOfScalar(u8, ":.=", raw[i + 1]) != null) {
                const kind = raw[i + 1];
                const end = std.mem.indexOfPos(u8, raw, i + 2, &.{ kind, ']' }) orelse return error.InvalidRegex;
                const value = raw[i + 2 .. end];
                // Classes and equivalence sets cannot be range endpoints.
                if (kind != '.' and (after_dash or (end + 3 < raw.len and raw[end + 2] == '-' and raw[end + 3] != ']'))) return error.InvalidRegex;
                if (kind == ':') {
                    try buf.appendSlice(a, try namedClass(value));
                } else {
                    // Fixed codepoint collation: accept one scalar and emit a
                    // Unicode escape so even ] and - stay literal in the set.
                    if (value.len == 0 or value.len > 4 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidRegex;
                    if ((std.unicode.utf8ByteSequenceLength(value[0]) catch return error.InvalidRegex) != value.len) return error.InvalidRegex;
                    const cp = std.unicode.utf8Decode(value) catch return error.InvalidRegex;
                    try buf.print(a, "\\u{{{x}}}", .{cp});
                }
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
                set_start = i + 1;
                if (i + 1 < raw.len and raw[i + 1] == ']' and std.mem.indexOfScalar(u8, raw[i + 2 ..], ']') != null) {
                    try buf.appendSlice(a, "\\]");
                    i += 1;
                }
                continue;
            }
            if (!inside and ch == '|') alternate = true;
            const interval = ch == '{' and i + 1 < raw.len and (std.ascii.isDigit(raw[i + 1]) or raw[i + 1] == ',');
            if (!inside and (interval or ch == '*' or ch == '+' or ch == '?')) {
                repeats += 1;
                if (i > 0 and raw[i - 1] == ')') repeated_group = true;
                if (i > 0 and ch == '?' and std.mem.indexOfScalar(u8, "*+?}", raw[i - 1]) != null) lazy = true;
                if (interval and raw[i + 1] == ',') {
                    // GNU ERE allows {,n}. Leave the digits, closing brace
                    // and any invalid upper bound to the normal compiler.
                    try buf.appendSlice(a, "{0");
                    brace_open = true;
                    continue;
                }
            }
            if (!inside and std.mem.startsWith(u8, raw[i..], "(?")) extended = true;
            if (!inside and ch == '$') {
                has_end = true;
                // A shortened subject must never satisfy a real end assertion.
                // This always-failing assertion adds no capture slots.
                if (prefix) {
                    try buf.appendSlice(a, "(?!)");
                    continue;
                }
            }
            // Unpaired closing delimiters are ordinary ERE characters.
            // Preserve braces in intervals, \p{...} and \u{...}.
            if (!inside) {
                if (ch == ']' or (ch == '}' and !brace_open)) try buf.append(a, '\\');
                if (ch == '{' or ch == '}') brace_open = ch == '{';
            }
            if (ch == ']') inside = false;
            try buf.append(a, ch);
        }
        if (chained_range and !extended) return error.InvalidRegex;
        // A greedy prefix can swallow the first character of an optional
        // suffix: (a*)(ab)? on aaab must consume all four characters.
        // A sequence of greedy single-character runs already ends as far
        // right as possible. Avoid rescanning every suffix of a dense line.
        return .{
            .bytes = if (!extended and (numeric or lazy or std.mem.indexOf(u8, raw, "(|") != null or
                (repeated_group and (std.mem.indexOf(u8, raw, "){") != null or std.mem.indexOf(u8, raw, "]+|") != null))))
                try resolveTies(a, buf.items, references)
            else
                try buf.toOwnedSliceSentinel(a, 0),
            .check_longest = (alternate or lazy or (repeated_group and repeats > 1)) and !extended,
            .has_end = has_end,
            .extended = extended,
            .ere_refs = references and !extended,
        };
    }
};

pub const Engine = struct {
    ere_refs: bool = false,
    heap: c.HANDLE,
    deadline: u64,
    code: [*]const u8 = undefined,
    anchored: ?[*]const u8 = null,
    prefix: ?[*]const u8 = null,
    restart: bool = false,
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
        const p = try Pattern.prepare(a, pattern, false);
        self.restart = !p.extended;
        self.ere_refs = p.ere_refs;
        // REG_EXTENDED without REG_NEWLINE treats separators as ordinary
        // characters. The grid already separates logical lines.
        const unicode = 1 << 4;
        const dotall = 1 << 3;
        const sticky = 1 << 5;
        const flags: c_int = if (p.extended) unicode else unicode | dotall;
        self.code = termole_re_compile(&len, &msg, msg.len, p.bytes.ptr, p.bytes.len, flags, &self) orelse return error.InvalidRegex;
        if (termole_re_get_capture_count(self.code) < 2) return error.MissingCapture;
        var n: usize = @intCast(termole_re_get_alloc_count(self.code));
        if (p.check_longest) {
            const anchored = try std.fmt.allocPrintSentinel(a, "(?:{s})$", .{p.bytes}, 0);
            self.anchored = termole_re_compile(&len, &msg, msg.len, anchored.ptr, anchored.len, flags | sticky, &self) orelse return error.InvalidRegex;
            n = @max(n, @as(usize, @intCast(termole_re_get_alloc_count(self.anchored.?))));
            if (p.has_end) {
                const shorter = try Pattern.prepare(a, pattern, true);
                const end = try std.fmt.allocPrintSentinel(a, "(?:{s})$", .{shorter.bytes}, 0);
                self.prefix = termole_re_compile(&len, &msg, msg.len, end.ptr, end.len, flags | sticky, &self) orelse return error.InvalidRegex;
                n = @max(n, @as(usize, @intCast(termole_re_get_alloc_count(self.prefix.?))));
            }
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
            // foot calls regexec on the remaining string. Keep absolute
            // offsets for the grid and the original context for extensions.
            const origin = if (self.restart) cursor.* else 0;
            const subject = input[origin..];
            const result = termole_re_exec(self.slots.ptr, self.code, @ptrCast(subject.ptr), @intCast(cursor.* - origin), @intCast(subject.len), 1, self);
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
                    const code = if (limit == input.len) anchored else self.prefix orelse anchored;
                    const found = termole_re_exec(self.slots.ptr, code, @ptrCast(subject.ptr), @intCast(first - origin), @intCast(limit - origin), 1, self);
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

test "URL labels choose longest alternatives without inventing end anchors" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const Case = struct { [:0]const u8, []const u16, usize, usize };
    for ([_]Case{
        .{ "(a|abc$)", wide("abc"), 0, 3 },
        .{ "(a|abc$)", wide("abcd"), 0, 1 },
        .{ "(a|abc$|ab)", wide("abcd"), 0, 2 },
        .{ "(a|a😀$|a😀b)", wide("Xa😀b!"), 1, 5 },
        .{ "(a|a[$]b|abc$)", wide("a$b!"), 0, 3 },
        .{ "(a|a\\$b|abc$)", wide("a$b!"), 0, 3 },
        .{ "(a|ab\\b|abc$)", wide("abc"), 0, 1 },
        .{ "(a|abc$)(?=.)", wide("abcd"), 0, 1 },
    }) |item| {
        var engine = try Engine.init(item[0]);
        defer engine.deinit();
        var offset: usize = 0;
        const found = try engine.next(item[1], &offset) orelse return error.ExpectedMatch;
        try std.testing.expectEqual(item[2], found.start);
        try std.testing.expectEqual(item[3], found.end);
    }
}

test "URL labels avoid repartitioning nested character runs on rejected suffixes" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const input = wide("id:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaz\"");
    var re = try Engine.init("(id:([a-z]+|[0-9])+[a-z])");
    defer re.deinit();
    var pos: usize = 0;
    const hit = try re.next(input, &pos) orelse return error.ExpectedMatch;
    try std.testing.expectEqual(input.len - 1, hit.end);
    try std.testing.expectEqual(hit.end, pos);
    for ([_][:0]const u8{ "([a-z]+|[0-9])+", "(([a-z]+|[0-9])+)\\2", "((?:[a-z]+|[0-9])+)" }) |pattern| {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        const p = try Pattern.prepare(scratch.allocator(), pattern, false);
        try std.testing.expectEqualStrings(pattern, p.bytes);
    }
}

test "GNU ERE backreferences require participating closed groups" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const Case = struct { [:0]const u8, []const u16, ?Engine.Match };
    for ([_]Case{
        .{ "((a)|b)\\2", wide("b"), null },
        .{ "((a)|b)\\2", wide("baa"), .{ .start = 1, .end = 2 } },
        .{ "((a)?b\\2|bb)", wide("bb"), .{ .start = 0, .end = 2 } },
        .{ "((a)|b)*\\2", wide("aba"), .{ .start = 1, .end = 2 } },
        .{ "(a)\\10", wide("aa0"), .{ .start = 0, .end = 1 } },
        .{ "(a)\\0", wide("a0"), .{ .start = 0, .end = 1 } },
        .{ "(a)\\12", wide("aa2"), .{ .start = 0, .end = 1 } },
        .{ "(a)\\10+", wide("aa00"), .{ .start = 0, .end = 1 } },
        .{ "(a)(b)(c)(d)(e)(f)(g)(h)(i)\\9", wide("abcdefghii"), .{ .start = 0, .end = 1 } },
        .{ "(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)\\10", wide("abcdefghija0"), .{ .start = 0, .end = 1 } },
        .{ "([\\1]+)", wide("\\11"), .{ .start = 0, .end = 3 } },
        .{ "([\\0]+)", wide("00\\"), .{ .start = 0, .end = 3 } },
        .{ "((a*)\\2)", wide("aaaa"), .{ .start = 0, .end = 4 } },
        .{ "((a)?b\\2|c)", wide("bc"), .{ .start = 1, .end = 2 } },
        .{ "(a*)\\1a*", wide("aaaaa"), .{ .start = 0, .end = 2 } },
        .{ "(a)(b)\\2\\1", wide("abba"), .{ .start = 0, .end = 1 } },
        .{ "(a)\\\\1", wide("a\\1"), .{ .start = 0, .end = 1 } },
        .{ "(a|ab)\\1", wide("abab"), .{ .start = 0, .end = 2 } },
        .{ "(a)(b|\\1)", wide("aa"), .{ .start = 0, .end = 1 } },
        .{ "((a*)b\\2)", wide("b"), .{ .start = 0, .end = 1 } },
        .{ "(😀)\\1", wide("😀😀"), .{ .start = 0, .end = 2 } },
        .{ "((a)|b)\\2(?=$)", wide("b"), .{ .start = 0, .end = 1 } },
        .{ "(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)\\10(?:)", wide("abcdefghijj"), .{ .start = 0, .end = 1 } },
    }) |item| {
        var engine = try Engine.init(item[0]);
        defer engine.deinit();
        var pos: usize = 0;
        try std.testing.expectEqual(item[2], try engine.next(item[1], &pos));
        if (item[2] != null) try std.testing.expectEqual(item[1].len, pos);
    }
    for ([_][:0]const u8{ "(a\\1)", "(\\2)(a)", "(a)|(b)\\1", "((a)|\\2)", "(a)\\9" }) |bad| {
        try std.testing.expectError(error.InvalidRegex, Engine.init(bad));
    }
}

test "POSIX single character collating elements and equivalence classes are literals" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const Case = struct { [:0]const u8, []const u16 };
    for ([_]Case{
        .{ "([[.a.]-[.c.]]+)", wide("abca") },
        .{ "([一-龥]+)", wide("汉字") },
        .{ "([[=é=]]+)", wide("é") },
        .{ "([a-b-]+)", wide("a-b") },
        .{ "([--0]+)", wide("-./0") },
        .{ "([a-bc-d]+)", wide("abcd") },
        .{ "([[=a=]-]+)", wide("-a") },
        .{ "([a-b-c]+)(?:)", wide("a-c") },
        .{ "([[=a=][:digit:]]+)", wide("a1a") },
        .{ "([[.].][.-.][.^.][.[.]]+)", wide("]-^[") },
        .{ "([[.😀.][=中=]]+)", wide("😀中") },
        .{ "([^ [.x.]]+)", wide("abc") },
        .{ "([-[:digit:]]+)", wide("-1") },
    }) |item| {
        var engine = try Engine.init(item[0]);
        defer engine.deinit();
        var pos: usize = 0;
        const hit = try engine.next(item[1], &pos) orelse return error.ExpectedMatch;
        try std.testing.expectEqual(Engine.Match{ .start = 0, .end = item[1].len }, hit);
    }
    for ([_][:0]const u8{ "([a-b-c])", "([[.a.]-[.b.]-c])", "([[.ab.]])", "([[=ab=]])", "([[..]])", "([[.a]])", "([[=a=]-z])", "([a-[:digit:]])", "([[:digit:]-z])" }) |bad| {
        try std.testing.expectError(error.InvalidRegex, Engine.init(bad));
    }
}

test "foot restarts anchored POSIX matches after the whole match, keeping UTF-16 capture offsets" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var engine = try Engine.init("^:(a|a😀|a😀b$)");
    defer engine.deinit();
    const line = wide(":a😀:a😀b");
    var pos: usize = 0;
    try std.testing.expectEqual(Engine.Match{ .start = 1, .end = 4 }, (try engine.next(line, &pos)).?);
    try std.testing.expectEqual(Engine.Match{ .start = 5, .end = 9 }, try engine.next(line, &pos) orelse return error.ExpectedMatch);
    try std.testing.expect(try engine.next(line, &pos) == null);
    var extended = try Engine.init("^(a)(?=a)");
    defer extended.deinit();
    pos = 0;
    try std.testing.expect(try extended.next(wide("aaa"), &pos) != null);
    try std.testing.expect(try extended.next(wide("aaa"), &pos) == null);
}

test "POSIX dot includes line separators but QuickJS extensions keep their own flags" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var engine = try Engine.init("(a|a.b|a.b.$)");
    defer engine.deinit();
    var pos: usize = 0;
    const line = wide("a\u{2028}b!a\nb\u{2029}");
    try std.testing.expectEqual(3, (try engine.next(line, &pos)).?.end);
    try std.testing.expectEqual(8, (try engine.next(line, &pos)).?.end);
    var extended = try Engine.init("(a.b)(?=!)");
    defer extended.deinit();
    pos = 0;
    try std.testing.expect(try extended.next(line, &pos) == null);
}

test "POSIX literal closing brackets and escaped punctuation coexist with Unicode escapes and intervals" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const Case = struct { [:0]const u8, []const u16 };
    for ([_]Case{
        .{ "(id\\:[[:digit:]]{2}])", wide("id:42]") },
        .{ "(x]y})", wide("x]y}") },
        .{ "(\\p{L}{1,3}})", wide("中文}") },
        .{ "(\\u{1F600}])", wide("😀]") },
        .{ "(a\\-b\\#c\\@d\\=e\\,f)", wide("a-b#c@d=e,f") },
        .{ "([\\!\\#\\:]+)", wide("!#:") },
        .{ "(x|x]y$|x])", wide("x]y") },
    }) |item| {
        var engine = try Engine.init(item[0]);
        defer engine.deinit();
        var cursor: usize = 0;
        const match = try engine.next(item[1], &cursor) orelse return error.ExpectedMatch;
        try std.testing.expectEqual(Engine.Match{ .start = 0, .end = item[1].len }, match);
    }
    try std.testing.expectError(error.InvalidRegex, Engine.init("(a{3,2})"));
    try std.testing.expectError(error.InvalidRegex, Engine.init("([abc)"));
    try std.testing.expectError(error.InvalidRegex, Engine.init("(\\p{NoSuchProperty})"));
}

test "glibc ERE capture one on tied whole matches" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const Case = struct { [:0]const u8, []const u16, usize, usize };
    for ([_]Case{
        .{ "(a|aa)(a?)", wide("aa"), 0, 1 },
        .{ "(aa|a)(a?)", wide("aa"), 0, 2 },
        .{ "(a|aa){1,2}", wide("aaa"), 1, 3 },
        .{ "((a?)*){0,2}", wide("a"), 0, 0 },
        .{ "((a?)*){1,2}", wide("a"), 0, 1 },
        .{ "((a?)*){1,3}", wide("aa"), 0, 0 },
        .{ "((a?)?){0,2}", wide("a"), 0, 0 },
        .{ "((a?)?){0,2}", wide("aa"), 1, 2 },
        .{ "((a?)?){2,3}", wide("a"), 0, 1 },
        .{ "((a?)?){2,}", wide("a"), 0, 1 },
        .{ "((a?)?){2}", wide("a"), 0, 0 },
        .{ "((a*)+){0,2}", wide("a"), 0, 0 },
        .{ "((a?)(a?)){0,2}", wide("aa"), 0, 0 },
        .{ "((a?)b?){0,2}", wide("ab"), 0, 0 },
        .{ "((a?|b)){0,2}", wide("a"), 0, 0 },
        .{ "((a|)){0,2}", wide("a"), 0, 0 },
        .{ "((a|b)?){0,2}", wide("a"), 0, 0 },
        .{ "((a?){1,2}){0,2}", wide("a"), 0, 0 },
        .{ "((a?){1,2}){2,3}", wide("a"), 0, 1 },
        .{ "((a?)*)*", wide("aa"), 0, 2 },
        .{ "((aa|a)*){0,2}", wide("aaa"), 0, 0 },
        .{ "((a)?b){0,2}", wide("ab"), 0, 2 },
        .{ "((a?)+){2,3}", wide("a"), 0, 1 },
        .{ "((a?)*){2,}", wide("a"), 0, 1 },
        .{ "((a?)*){2}", wide("a"), 0, 0 },
        .{ "((a{0,1})){0,2}", wide("a"), 0, 0 },
        .{ "((a{00,1})){0,2}", wide("a"), 0, 0 },
        .{ "((a{0}b?)a?){0,2}", wide("a"), 0, 0 },
        .{ "((a|b)?c){0,2}a", wide("a"), 0, 0 },
        .{ "((a?)(b?)){0,2}", wide("ab"), 0, 0 },
        .{ "((a?)(b?)){0,2}c", wide("abc"), 0, 0 },
        .{ "((a?)(b?)){0,2}", wide("aba"), 2, 3 },
        .{ "((a?|b)c?){0,2}", wide("a"), 0, 0 },
        .{ "((a|b?)c?){0,2}", wide("a"), 0, 0 },
        .{ "((a|b?)c){0,2}a", wide("a"), 0, 0 },
        .{ "((a?|b)c){0,2}a", wide("a"), 0, 0 },
        .{ "((a?|b)c?){2,}", wide("a"), 0, 1 },
        .{ "((a?)*){0,2}a", wide("a"), 0, 0 },
        .{ "((a?|b)){0,2}", wide("aa"), 1, 2 },
        .{ "((a|b)?){0,2}", wide("ab"), 1, 2 },
        .{ "((a?){0,2}){0,2}", wide("aaa"), 2, 3 },
        .{ "((a?){0,2}){0,2}", wide("aa"), 0, 0 },
        .{ "((a*)*){0,2}", wide("a"), 0, 0 },
        .{ "((a?)*){2,4}", wide("a"), 0, 0 },
        .{ "((a?)*){2,2}", wide("a"), 0, 0 },
        .{ "(a?){0,2}", wide("a"), 0, 0 },
        .{ "(a?){1,2}", wide("a"), 0, 1 },
        .{ "(a?){1,3}", wide("aa"), 0, 0 },
        .{ "(a?){2,3}", wide("a"), 0, 1 },
        .{ "(a?){2,}", wide("a"), 0, 1 },
        .{ "(a?){2}", wide("a"), 0, 0 },
        .{ "(a*){0,2}", wide("aa"), 0, 0 },
        .{ "(a?){0,3}", wide("aaa"), 2, 3 },
        .{ "(ab?){0,2}", wide("ab"), 0, 2 },
        .{ "(a?){0,2}(?:b?)", wide("a"), 0, 1 },
        .{ "(a+?)(a*)", wide("aa"), 0, 2 },
        .{ "(a*?)(a*)", wide("aa"), 0, 2 },
        .{ "(a??)(a*)", wide("aa"), 0, 1 },
        .{ "(a{2,3}?)(a*)", wide("aaa"), 0, 3 },
        .{ "(a{2}?)(a*)", wide("a"), 0, 0 },
        .{ "(|a|aa)a*", wide("aa"), 0, 1 },
        .{ "(|b|a)a*", wide("a"), 0, 0 },
        .{ "(b*|a)a?", wide("a"), 0, 0 },
        .{ "(|a$)a?", wide("a"), 0, 0 },
        .{ "(|a)a", wide("a"), 0, 0 },
        .{ "(|a){2}", wide("aa"), 1, 2 },
        .{ "((|a)b?)b?", wide("ab"), 0, 2 },
        .{ "([[:alpha:]]+?)(a*)", wide("aa"), 0, 2 },
        .{ "((ab)+?)(ab)*", wide("abab"), 0, 4 },
        .{ "(😀+?)(😀*)", wide("😀😀"), 0, 4 },
        .{ "(a+?)(?:a*)", wide("aa"), 0, 1 },
        .{ "(|a)(?:a*)", wide("a"), 0, 0 },
    }) |item| {
        var engine = try Engine.init(item[0]);
        defer engine.deinit();
        var at: usize = 0;
        const hit = try engine.next(item[1], &at);
        const expected: ?Engine.Match = if (item[2] == item[3]) null else .{ .start = item[2], .end = item[3] };
        try std.testing.expectEqual(expected, hit);
        try std.testing.expectEqual(item[1].len, at);
    }
}

test "POSIX repetitions maximize the whole match before returning capture one" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const Case = struct { [:0]const u8, []const u16, usize, usize };
    for ([_]Case{
        .{ "(a*(ab)?)", wide("aaab!"), 4, 4 },
        .{ "(a*)(ab)?", wide("aaab!"), 2, 4 },
        .{ "(a?(ab)?)", wide("ab!"), 2, 2 },
        .{ "(a{1,3}(ab){0,1})", wide("aaab!"), 4, 4 },
        .{ "(a*(ab)?$|a+)", wide("aaab!"), 3, 3 },
        .{ "(a*(ab$)?)", wide("aaab!"), 3, 3 },
        .{ "(a*(ab$)?)", wide("aaab"), 4, 4 },
        .{ "(a*(ab)*)", wide("aaabab!"), 6, 6 },
        .{ "(a*(ab)+)", wide("aaabab!"), 6, 6 },
        .{ "(ab{,})", wide("abbb"), 4, 4 },
        .{ "(a*(ab)?)(x)?", wide("aaabx!"), 4, 5 },
        .{ "(a+?)", wide("aaab"), 3, 3 },
        .{ "(😀*)(😀b)?", wide("😀😀b!"), 2, 5 },
        .{ "(a*(ab)?)(?=.)", wide("aaab!"), 3, 3 },
    }) |item| {
        var engine = try Engine.init(item[0]);
        defer engine.deinit();
        var at: usize = 0;
        const hit = try engine.next(item[1], &at) orelse return error.ExpectedMatch;
        try std.testing.expectEqual(Engine.Match{ .start = 0, .end = item[2] }, hit);
        try std.testing.expectEqual(item[3], at);
    }
}

test "ERE intervals with an omitted lower bound and escaped literal braces" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var engine = try Engine.init("(a{,2}b)");
    defer engine.deinit();
    var at: usize = 0;
    const line = wide("aaabb");
    try std.testing.expectEqual(Engine.Match{ .start = 1, .end = 4 }, (try engine.next(line, &at)).?);
    try std.testing.expectEqual(Engine.Match{ .start = 4, .end = 5 }, (try engine.next(line, &at)).?);
    var literal = try Engine.init("(\\{,2\\})");
    defer literal.deinit();
    at = 0;
    try std.testing.expectEqual(4, (try literal.next(wide("{,2}"), &at)).?.end);
    try std.testing.expectError(error.InvalidRegex, Engine.init("(a{,x})"));
}

test "POSIX independent greedy runs avoid suffix probes" {
    var engine = try Engine.init("([[:alpha:]]+[[:digit:]]{1,3})");
    defer engine.deinit();
    try std.testing.expect(engine.anchored == null);
    var at: usize = 0;
    const line = std.unicode.utf8ToUtf16LeStringLiteral("a1b23c456");
    for ([_]usize{ 2, 5, 9 }) |end| try std.testing.expectEqual(end, (try engine.next(line, &at)).?.end);
}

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
    return expand(a, template, "${match}", match);
}

pub fn urlCommand(a: std.mem.Allocator, template: []const u8, uri: []const u8) ![]const u8 {
    if (template.len > 32767 * 3 or uri.len > 32767 * 3 or
        std.mem.indexOfAny(u8, template, "\x00\r\n") != null) return error.InvalidCommand;
    const line = try expand(a, template, "${url}", uri);
    if (try std.unicode.calcUtf16LeLen(line) >= 32767) return error.InvalidCommand;
    return line;
}

fn expand(a: std.mem.Allocator, template: []const u8, token: []const u8, match: []const u8) ![]const u8 {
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
