const std = @import("std");
const Regex = @import("regex.zig");
const Message = @import("vt").Terminal.Notification;
const win = @import("sdk");

pub fn needsIcon(args: Template) bool {
    for (args) |arg| if (std.mem.indexOf(u8, arg, "${icon}") != null) return true;
    return false;
}

// Owned by the active notification, independent of the VT icon cache and
// the settings arena. Close the writer before invoking ordinary image readers.
pub const IconFile = struct {
    path: [:0]u16,

    pub fn create(io: std.Io, png: []const u8) !IconFile {
        if (png.len == 0 or png.len > 256 * 1024) return error.InvalidIcon;
        var dir: [32768]u16 = undefined;
        const n = win.GetTempPathW(dir.len, &dir);
        if (n == 0 or n >= dir.len) return error.IconDirectory;
        var nonce: u128 = undefined;
        io.random(std.mem.asBytes(&nonce));
        var buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "termole-{s}.png", .{&std.fmt.hex(nonce)});
        const path = try std.heap.page_allocator.allocSentinel(u16, n + name.len, 0);
        errdefer std.heap.page_allocator.free(path);
        @memcpy(path[0..n], dir[0..n]);
        for (name, 0..) |ch, i| path[n + i] = ch;
        const file = win.CreateFileW(path.ptr, 0x40000000, 0, null, win.CREATE_NEW, win.FILE_ATTRIBUTE_TEMPORARY, null);
        if (file == win.INVALID_HANDLE_VALUE) return switch (win.GetLastError()) {
            win.ERROR_ACCESS_DENIED => error.IconDirectoryAccessDenied,
            win.ERROR_PATH_NOT_FOUND => error.IconDirectoryMissing,
            else => error.IconCreateFailed,
        };
        errdefer _ = win.DeleteFileW(path.ptr);
        defer _ = win.CloseHandle(file);
        var rest = png;
        while (rest.len != 0) {
            var written: u32 = 0;
            if (win.WriteFile(file, rest.ptr, @intCast(rest.len), &written, null) == 0 or written == 0) return error.IconWriteFailed;
            rest = rest[written..];
        }
        return .{ .path = path };
    }

    pub fn remove(self: IconFile) !void {
        defer std.heap.page_allocator.free(self.path);
        if (win.DeleteFileW(self.path.ptr) == 0 and win.GetLastError() != win.ERROR_FILE_NOT_FOUND) return error.IconCleanupFailed;
    }
};

pub const Template = []const []const u8;

pub fn cloneTemplate(arena: std.mem.Allocator, args: Template) !Template {
    const copy = try arena.alloc([]const u8, args.len);
    for (args, copy) |arg, *dest| dest.* = try arena.dupe(u8, arg);
    return copy;
}
pub const Kind = enum { command, action, close };

test "notification IDs, actions, oversized records and incomplete final lines" {
    var reply = Reply{};
    try std.testing.expect(reply.feed("4294967296\n17\r\n3\naction=", false, 2) == null);
    try std.testing.expectEqual(17, reply.id.?);
    try std.testing.expectEqual(2, reply.feed("2", true, 2).?);
    reply = .{};
    const long: [129]u8 = @splat('1');
    try std.testing.expect(reply.feed(&long, false, 1) == null);
    try std.testing.expectEqual(0, reply.feed("default\nid=21\nxdgtoken=abc\ndefault\n", true, 1).?);
    try std.testing.expectEqual(21, reply.id.?);
    reply = .{};
    try std.testing.expectEqual(1, reply.feed("123\n1\n", false, 1).?);
}

test "notification templates reject executable interpolation and keep metadata literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "${title} --show", "tool ${invalid}", "tool ${body", "tool --arg=${action-argument}" }) |bad| {
        try std.testing.expectError(error.InvalidNotificationCommand, parse(a, bad, .command));
    }
    const close = try parse(a, "tool --close=${id}", .close);
    var message = Message{};
    const title = std.unicode.utf8ToUtf16LeStringLiteral("${body} \"q\" \\");
    @memcpy(message.title[0..title.len], title);
    const values = Values{ .message = &message, .id = 31 };
    try std.testing.expectEqualStrings("\"tool\" \"--close=31\"", try values.command(a, close, &.{}));
    const show = try parse(a, "tool ${title} ${replace-id} ${body}", .command);
    const result = try values.command(a, show, &.{});
    var it = try std.process.Args.Iterator.Windows.init(a, try std.unicode.utf8ToUtf16LeAlloc(a, result));
    defer it.deinit();
    for ([_][]const u8{ "tool", "${body} \"q\" \\", "31", "" }) |expected| try std.testing.expectEqualStrings(expected, it.next().?);
    try std.testing.expect(it.next() == null);
}

pub const Reply = struct {
    id: ?u32 = null,
    tail: [128]u8 = undefined,
    len: usize = 0,

    fn line(self: *Reply, raw: []const u8, count: u8) ?u8 {
        const s = std.mem.trim(u8, raw, " \r\t");
        const action = std.mem.startsWith(u8, s, "action=");
        const explicit = std.mem.startsWith(u8, s, "id=");
        const token = if (action) s[7..] else if (explicit) s[3..] else s;
        if (!explicit and std.mem.eql(u8, token, "default")) return 0;
        for (token) |ch| if (!std.ascii.isDigit(ch)) return null;
        const n = std.fmt.parseInt(u32, token, 10) catch return null;
        if (explicit or (!action and self.id == null)) {
            self.id = n;
            return null;
        }
        return if (n != 0 and n <= count) @intCast(n) else null;
    }

    pub fn feed(self: *Reply, bytes: []const u8, done: bool, count: u8) ?u8 {
        for (bytes) |ch| {
            if (ch == '\n') {
                const n = self.len;
                self.len = 0;
                if (n <= self.tail.len) if (self.line(self.tail[0..n], count)) |button| return button;
            } else if (self.len <= self.tail.len) {
                if (self.len < self.tail.len) self.tail[self.len] = ch;
                self.len += 1;
            }
        }
        if (done and self.len <= self.tail.len) return self.line(self.tail[0..self.len], count);
        return null;
    }
};

fn known(kind: Kind, name: []const u8) bool {
    const keys: []const []const u8 = switch (kind) {
        .command => &.{ "app-id", "window-title", "title", "body", "category", "urgency", "muted", "sound-name", "icon", "expire-time", "replace-id" },
        .action => &.{ "action-name", "action-label" },
        .close => &.{"id"},
    };
    for (keys) |key| if (std.mem.eql(u8, name, key)) return true;
    return false;
}

pub fn parse(a: std.mem.Allocator, raw: []const u8, kind: Kind) !Template {
    if (raw.len == 0) return &.{};
    if (raw.len > 32767 or std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidNotificationCommand;
    var it = try std.process.Args.Iterator.Windows.init(a, try std.unicode.utf8ToUtf16LeAlloc(a, raw));
    defer it.deinit();
    var args: std.ArrayList([]const u8) = .empty;
    while (it.next()) |arg| {
        if (args.items.len == 0 and kind != .action and (arg.len == 0 or std.mem.indexOf(u8, arg, "${") != null)) return error.InvalidNotificationCommand;
        if (!(kind == .command and std.mem.eql(u8, arg, "${action-argument}"))) {
            var rest = arg;
            while (std.mem.indexOf(u8, rest, "${")) |i| {
                rest = rest[i + 2 ..];
                const end = std.mem.indexOfScalar(u8, rest, '}') orelse return error.InvalidNotificationCommand;
                if (!known(kind, rest[0..end])) return error.InvalidNotificationCommand;
                rest = rest[end + 1 ..];
            }
        }
        try args.append(a, try a.dupe(u8, arg));
    }
    if (args.items.len == 0) return error.InvalidNotificationCommand;
    return args.items;
}

pub const Values = struct {
    message: *const Message,
    app: []const u8 = "Termole",
    window: []const u8 = "",
    icon: []const u8 = "",
    id: u32 = 0,
    action: usize = 0,

    fn value(v: Values, a: std.mem.Allocator, key: []const u8) ![]const u8 {
        const m = v.message;
        const eq = std.mem.eql;
        if (eq(u8, key, "title")) return std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(&m.title, 0));
        if (eq(u8, key, "body")) return std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(&m.body, 0));
        if (eq(u8, key, "category")) return std.mem.sliceTo(&m.metadata.category, 0);
        if (eq(u8, key, "app-id")) return if (m.metadata.appName[0] != 0) std.mem.sliceTo(&m.metadata.appName, 0) else v.app;
        if (eq(u8, key, "window-title")) return v.window;
        if (eq(u8, key, "icon")) return v.icon;
        if (eq(u8, key, "urgency")) return @tagName(m.urgency);
        if (eq(u8, key, "muted")) return if (m.silent) "true" else "false";
        if (eq(u8, key, "sound-name")) return m.sound();
        if (eq(u8, key, "expire-time")) return if (m.timeout_ms) |ms| try std.fmt.allocPrint(a, "{d}", .{ms}) else "-1";
        if (eq(u8, key, "action-name")) return if (v.action == 0) "default" else try std.fmt.allocPrint(a, "{d}", .{v.action});
        if (eq(u8, key, "action-label")) return if (v.action == 0) "Activate" else try std.unicode.utf16LeToUtf8Alloc(a, m.buttons.label(v.action - 1));
        return std.fmt.allocPrint(a, "{d}", .{v.id});
    }

    fn append(v: Values, a: std.mem.Allocator, line: *std.ArrayList(u8), arg: []const u8) !void {
        var rest = arg;
        var expanded: std.ArrayList(u8) = .empty;
        while (std.mem.indexOf(u8, rest, "${")) |i| {
            try expanded.appendSlice(a, rest[0..i]);
            rest = rest[i + 2 ..];
            const end = std.mem.indexOfScalar(u8, rest, '}') orelse return error.InvalidNotificationCommand;
            try expanded.appendSlice(a, try v.value(a, rest[0..end]));
            if (expanded.items.len > 32767 * 3) return error.InvalidNotificationCommand;
            rest = rest[end + 1 ..];
        }
        try expanded.appendSlice(a, rest);
        if (line.items.len != 0) try line.append(a, ' ');
        try Regex.quoted(a, line, expanded.items);
        if (line.items.len > 32767 * 3) return error.InvalidNotificationCommand;
    }

    pub fn command(v: Values, a: std.mem.Allocator, args: Template, actions: Template) ![]const u8 {
        var line: std.ArrayList(u8) = .empty;
        for (args) |arg| {
            if (std.mem.eql(u8, arg, "${action-argument}")) {
                var button = v;
                for (0..@as(usize, v.message.buttons.count) + 1) |i| {
                    button.action = i;
                    for (actions) |part| try button.append(a, &line, part);
                }
            } else try v.append(a, &line, arg);
        }
        return line.items;
    }
};
