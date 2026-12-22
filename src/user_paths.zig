const std = @import("std");

pub const Kind = enum { config, cache };

fn absolute(value: []const u8) bool {
    return value.len >= 3 and ((std.ascii.isAlphabetic(value[0]) and value[1] == ':' and std.fs.path.isSep(value[2])) or
        (std.fs.path.isSep(value[0]) and std.fs.path.isSep(value[1]) and !std.fs.path.isSep(value[2])));
}

pub fn envPath(arena: std.mem.Allocator, comptime key: []const u8) !?[]const u8 {
    const env = std.process.Environ{ .block = .global };
    const value = env.getWindows(std.unicode.utf8ToUtf16LeStringLiteral(key)) orelse return null;
    const path = try std.unicode.wtf16LeToWtf8Alloc(arena, value);
    return if (absolute(path)) path else null;
}

pub fn homeDir(arena: std.mem.Allocator) !?[]const u8 {
    return try envPath(arena, "HOME") orelse try envPath(arena, "USERPROFILE");
}

pub fn root(arena: std.mem.Allocator, comptime kind: Kind) !?[]const u8 {
    if (try envPath(arena, if (kind == .config) "XDG_CONFIG_HOME" else "XDG_CACHE_HOME")) |dir| return dir;
    const home = try homeDir(arena) orelse return null;
    return try std.fs.path.join(arena, &.{ home, if (kind == .config) ".config" else ".cache" });
}

test "XDG roots are independent of the working directory and current drive" {
    for ([_][]const u8{ "", "relative", "D:relative", "\\rooted", "/rooted", "~/cfg" }) |s| try std.testing.expect(!absolute(s));
    for ([_][]const u8{ "D:\\用户 配置", "C:/data", "\\\\server\\share" }) |s| try std.testing.expect(absolute(s));
}
