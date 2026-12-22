const std = @import("std");
const Terminal = @import("vt").Terminal;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Kind = enum(usize) {
    link = 1,
    launcher,
    command,
    paste,
    clipboard,
    primary,

    pub fn title(self: Kind) []const u16 {
        return switch (self) {
            .link => wide("Open this URL?"),
            .launcher => wide("Open URL with this command?"),
            .command => wide("Run this command?"),
            .paste => wide("Paste text that may run commands?"),
            .clipboard => wide("Read Windows clipboard?"),
            .primary => wide("Read primary selection?"),
        };
    }
};

pub const Rect = struct {
    x: usize = 0,
    y: usize = 0,
    w: usize = 0,
    h: usize = 0,

    pub fn contains(self: Rect, x: usize, y: usize) bool {
        return x >= self.x and x < self.x + self.w and y >= self.y and y < self.y + self.h;
    }
};

// Keep terminal controls and bidirectional overrides out of DirectWrite.
// This copy is for display only. The caller retains the original payload.
pub fn preview(arena: std.mem.Allocator, input: []const u16) ![]const u16 {
    const pairs = std.mem.count(u16, input, wide("\r\n"));
    const text = try arena.alloc(u16, input.len - pairs);
    var n: usize = 0;
    for (input, 0..) |unit, i| {
        if (unit == '\n' and i > 0 and input[i - 1] == '\r') continue;
        text[n] = switch (unit) {
            '\r', '\n' => '\n',
            0...9, 11, 12, 14...31 => 0x2400 + unit,
            0x7f => 0x2421,
            0x80...0x9f, 0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => 0xfffd,
            else => unit,
        };
        n += 1;
    }
    std.debug.assert(n == text.len);
    return text;
}

pub const Prompt = struct {
    kind: Kind,
    detail: []const u16,
    selected: bool = false,
    result: ?bool = null,
    pressed: ?bool = null,
    box: Rect = .{},
    buttons: [2]Rect = @splat(.{}),
    lines: std.ArrayList([]const u16) = .empty,
    wrap_width: usize = 0,
    offset: usize = 0,
    visible: usize = 0,
    header_rows: usize = 1,
    bar: bool = false,

    pub fn deinit(self: *Prompt) void {
        self.lines.deinit(std.heap.page_allocator);
    }

    fn wrap(self: *Prompt, columns: usize) !void {
        if (self.wrap_width == columns) return;
        self.wrap_width = 0;
        self.lines.clearRetainingCapacity();
        const text = self.detail;
        var start: usize = 0;
        var i: usize = 0;
        var width: usize = 0;
        while (i < text.len) {
            if (text[i] == '\n') {
                try self.lines.append(std.heap.page_allocator, text[start..i]);
                i += 1;
                start = i;
                width = 0;
                continue;
            }
            const pair = std.unicode.utf16IsHighSurrogate(text[i]) and i + 1 < text.len;
            const cp: u21 = if (pair) try std.unicode.utf16DecodeSurrogatePair(text[i..][0..2]) else text[i];
            const cells = Terminal.promptWidth(cp);
            if (width != 0 and width + cells > columns) {
                try self.lines.append(std.heap.page_allocator, text[start..i]);
                start = i;
                width = 0;
            }
            width += cells;
            i += if (pair) @as(usize, 2) else 1;
        }
        if (text.len > 0) try self.lines.append(std.heap.page_allocator, text[start..]);
        self.wrap_width = columns;
    }

    pub fn layout(self: *Prompt, cols: usize, rows: usize) !void {
        if (cols < 7 or rows == 0) return error.PromptTooSmall;
        self.bar = self.detail.len == 0 and cols >= self.kind.title().len + 18;
        const w: usize = if (self.bar) cols else @min(76, cols -| if (cols >= 40) @as(usize, 4) else 0);
        try self.wrap(w - 2);
        self.header_rows = 1 + (self.kind.title().len - 1) / (w - 2);
        const fixed = self.header_rows + 1;
        // Never accept a decision without room for the question and preview.
        if (!self.bar and (rows < fixed or (self.detail.len != 0 and rows == fixed))) return error.PromptTooSmall;
        self.visible = @min(rows -| fixed, self.lines.items.len, 12);
        const h: usize = if (self.bar) 1 else self.visible + fixed;
        self.offset = @min(self.offset, self.lines.items.len -| self.visible);
        const x = (cols - w) / 2;
        const y = if (self.bar) rows - 1 else (rows - h) / 2;
        self.box = .{ .x = x, .y = y, .w = w, .h = h };
        const bw: usize = @min(7, (w - 1) / 2);
        const left = if (self.bar) cols - 16 else x + (w - 2 * bw - 1) / 2;
        for (&self.buttons, 0..) |*button, j| button.* = .{ .x = left + j * (bw + 1), .y = y + h - 1, .w = bw, .h = 1 };
    }

    pub fn scroll(self: *Prompt, down: bool) void {
        if (down) self.offset = @min(self.offset + self.visible, self.lines.items.len -| self.visible) else self.offset -|= self.visible;
    }

    pub fn hit(self: *const Prompt, x: usize, y: usize) ?bool {
        for (self.buttons, 0..) |button, i| if (button.contains(x, y)) return i == 1;
        return null;
    }
};
