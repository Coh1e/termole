const std = @import("std");
const c = @import("sdk");
const Clipboard = @This();

owner: c.HWND,
// Tests exercise the same movable HGLOBAL without publishing user data.
test_block: if (@import("builtin").is_test) ?*c.HGLOBAL else void = if (@import("builtin").is_test) null else {},
test_renderer: if (@import("builtin").is_test) c.HWND else void = if (@import("builtin").is_test) null else {},

pub fn hasText(self: Clipboard) bool {
    if (@import("builtin").is_test) return (self.test_block orelse return false).* != null;
    return c.IsClipboardFormatAvailable(c.CF_UNICODETEXT) != 0;
}

pub fn read(self: Clipboard, allocator: std.mem.Allocator) ![]u8 {
    return self.readLimited(allocator, null);
}

pub fn readLimited(self: Clipboard, allocator: std.mem.Allocator, limit: ?usize) ![]u8 {
    if (@import("builtin").is_test) {
        const slot = self.test_block orelse return error.MissingTestClipboard;
        if (slot.* == null and self.test_renderer != null)
            _ = c.SendMessageW(self.test_renderer, c.WM_RENDERFORMAT, c.CF_UNICODETEXT, 0);
        return decode(allocator, slot.* orelse return error.NoClipboardText, limit);
    }
    return self.readNative(allocator, limit);
}

pub fn readNative(self: Clipboard, allocator: std.mem.Allocator, limit: ?usize) ![]u8 {
    if (c.OpenClipboard(self.owner) == 0) return error.ClipboardBusy;
    defer _ = c.CloseClipboard();
    if (c.IsClipboardFormatAvailable(c.CF_UNICODETEXT) == 0) return error.NoClipboardText;
    const block = c.GetClipboardData(c.CF_UNICODETEXT) orelse return error.ClipboardRead;
    return decode(allocator, block, limit);
}

fn decode(allocator: std.mem.Allocator, block: c.HGLOBAL, limit: ?usize) ![]u8 {
    const count = c.GlobalSize(block) / @sizeOf(u16);
    const data: [*]const u16 = @ptrCast(@alignCast(c.GlobalLock(block) orelse return error.ClipboardRead));
    defer _ = c.GlobalUnlock(block);
    // Each UTF-16 code unit needs at least one UTF-8 byte. Allow for
    // the terminator and ignore unused allocation space after it.
    const scan = if (limit) |max| @min(count, max +| 1) else count;
    const end = std.mem.indexOfScalar(u16, data[0..scan], 0) orelse
        return if (scan < count) error.ClipboardReplyTooLarge else error.InvalidClipboard;
    if (limit) |max| {
        var remaining = max;
        var it = std.unicode.Utf16LeIterator.init(data[0..end]);
        while (try it.nextCodepoint()) |cp| {
            const bytes = try std.unicode.utf8CodepointSequenceLength(cp);
            if (bytes > remaining) return error.ClipboardReplyTooLarge;
            remaining -= bytes;
        }
    }
    return std.unicode.utf16LeToUtf8Alloc(allocator, data[0..end]);
}

pub fn write(self: Clipboard, allocator: std.mem.Allocator, text: []const u8) !void {
    if (!@import("builtin").is_test and self.owner == null) return error.InvalidOwner;
    if (std.mem.indexOfScalar(u8, text, 0) != null) return error.EmbeddedNul;
    const chars = try std.unicode.utf8ToUtf16LeAllocZ(allocator, text);
    defer allocator.free(chars);
    const units = try std.math.add(usize, chars.len, 1);
    const block = c.GlobalAlloc(c.GMEM_MOVEABLE, try std.math.mul(usize, units, @sizeOf(u16))) orelse return error.OutOfMemory;
    errdefer _ = c.GlobalFree(block);
    const data: [*]u16 = @ptrCast(@alignCast(c.GlobalLock(block) orelse return error.OutOfMemory));
    @memcpy(data[0..units], chars[0..units]);
    _ = c.GlobalUnlock(block);
    if (@import("builtin").is_test) {
        const slot = self.test_block orelse return error.MissingTestClipboard;
        if (slot.*) |old| _ = c.GlobalFree(old);
        slot.* = block;
        return;
    }
    if (c.OpenClipboard(self.owner) == 0) return error.ClipboardBusy;
    defer _ = c.CloseClipboard();
    if (c.EmptyClipboard() == 0 or c.SetClipboardData(c.CF_UNICODETEXT, block) == null)
        return error.ClipboardWrite;
    // SetClipboardData transfers ownership of the allocation to Windows.
}
