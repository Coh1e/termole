const c = @import("ghostty");
const std = @import("std");

pub const Rgb = c.color.RGB;
pub const Intensity = struct {
    bold: enum { off, blend, palette } = .off,
    bold_amount: f32 = 1.3,
    dim_amount: f32 = 1.5,
    dim_target: enum { black, white } = .black,
    dim: [8]?Rgb = @splat(null),

    fn channel(value: u8, target: f32, amount: f32) u8 {
        const v: f32 = @floatFromInt(value);
        return @intFromFloat(std.math.clamp(v + (target - v) * (1 - 1 / amount), 0, 255));
    }

    fn blend(rgb: Rgb, white: bool, amount: f32) Rgb {
        if (amount == 0 or amount == 1) return rgb;
        const target: f32 = if (white) 255 else 0;
        return .{ .r = channel(rgb.r, target, amount), .g = channel(rgb.g, target, amount), .b = channel(rgb.b, target, amount) };
    }

    fn faint(self: *const Intensity, rgb: Rgb, palette: *const [256]Rgb) Rgb {
        for (self.dim, 0..) |entry, i| {
            const custom = entry orelse continue;
            if (std.meta.eql(rgb, palette[i])) return custom;
            if (std.meta.eql(rgb, palette[i + 8])) return palette[i];
        }
        return blend(rgb, self.dim_target == .white, self.dim_amount);
    }

    fn bright(self: *const Intensity, rgb: Rgb, palette: *const [256]Rgb) Rgb {
        switch (self.bold) {
            .off => return rgb,
            .blend => return blend(rgb, true, self.bold_amount),
            .palette => for (palette[0..8], 0..) |regular, i| {
                if (std.meta.eql(rgb, regular)) return palette[i + 8];
            },
        }
        return rgb;
    }
};
pub const Underline = enum(u8) {
    none,
    single,
    double,
    curly,
    dotted,
    dashed,
};
pub const CursorStyle = enum(c_int) {
    beam,
    block,
    underline,
    hollow,
};
// Only the terminal writer appends. Frame snapshots pin an immutable prefix
// so finish() can run after the session lock is released, even across RIS.
pub const Compositions = struct {
    const alloc = std.heap.page_allocator;
    refs: std.atomic.Value(usize) = .init(1),
    items: [4096][]const u8 = undefined,
    count: usize = 0,
    ids: std.StringHashMapUnmanaged(u16) = .empty,

    pub fn intern(slot: *?*Compositions, payload: []const u8) !u16 {
        if (slot.* == null) {
            const table = try alloc.create(Compositions);
            table.* = .{};
            slot.* = table;
        }
        const self = slot.*.?;
        if (self.ids.get(payload)) |id| return id;
        if (self.count == self.items.len) return error.CompositionLimit;
        const bytes = try alloc.dupe(u8, payload);
        errdefer alloc.free(bytes);
        const id: u16 = @intCast(self.count);
        try self.ids.put(alloc, bytes, id);
        self.items[id] = bytes;
        self.count += 1;
        return id;
    }

    pub fn release(self: *Compositions) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.ids.deinit(alloc);
        for (self.items[0..self.count]) |bytes| alloc.free(bytes);
        alloc.destroy(self);
    }

    pub fn prefix(table: ?*Compositions) []const []const u8 {
        return if (table) |t| t.items[0..t.count] else &.{};
    }
};

pub const Sized = struct {
    // Ghostty retains at most 64 codepoints in a cell, including the marker.
    pub const limit = 25;
    pub const marker_len = 42;
    pub const max_len = marker_len + 8 + 8 * limit;
    columns: u16 = 0,
    bytes: [limit]u8 = undefined,
    len: usize = 0,
    consumed: usize = marker_len,
    external: ?[]const u8 = null,

    pub fn payload(self: *const Sized) []const u8 {
        return self.external orelse self.bytes[0..self.len];
    }

    fn selector(word: []const u8) ?u8 {
        if (word.len < 4 or word[0] != 0xf3) return null;
        const cp = std.unicode.utf8Decode(word[0..4]) catch return null;
        if (cp < 0xe0100 or cp > 0xe0110) return null;
        return @intCast(cp - 0xe0100);
    }

    // The caller already verified the session marker. A marker without
    // metadata is a spacer; the leading cell also carries the original UTF-8.
    pub fn decode(raw: []const u8, items: []const []const u8) Sized {
        var result: Sized = .{};
        const width = selector(raw[marker_len..]) orelse return .{};
        if (width == 0 or width > 15) return .{};
        result.columns = width & 7;
        result.consumed += 4;
        while (true) {
            const hi = selector(raw[result.consumed..]) orelse return .{};
            result.consumed += 4;
            if (hi == 16) break;
            if (hi > 15 or result.len == limit) return .{};
            const lo = selector(raw[result.consumed..]) orelse return .{};
            if (lo > 15) return .{};
            result.consumed += 4;
            result.bytes[result.len] = hi * 16 + lo;
            result.len += 1;
        }
        if (width & 8 != 0) {
            if (width == 8) {
                if (result.len != 3 or result.bytes[2] < 8) return .{};
                result.columns = result.bytes[2];
            } else if (result.len != 2) return .{};
            const id = std.mem.readInt(u16, result.bytes[0..2], .little);
            if (id >= items.len) return .{};
            result.external = items[id];
        } else if (!std.unicode.utf8ValidateSlice(result.bytes[0..result.len])) return .{};
        return result;
    }
};

pub const Glyph = struct {
    forced: bool = false,
    explicit_bg: bool = false,
    columns: u16 = 1,
    x: u16,
    y: u16,
    text: []const u16,
    fg: Rgb,
    bg: Rgb,
    underline: Underline = .none,
    underline_color: ?Rgb = null,
    overline: bool = false,
    blink: bool = false,
    linked: bool = false,
    detected_url: bool = false,
    strike: bool,
    bold: bool,
    italic: bool,
};

pub const Grid = struct {
    const ascii = blk: {
        var units: [128]u16 = undefined;
        for (&units, 0..) |*unit, i| unit.* = @intCast(i);
        break :blk units;
    };

    // Scratch storage is borrowed only for the duration of a synchronous paint.
    frame: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator),

    table: ?*Compositions = null,
    items: []const []const u8 = &.{},

    marker: ?[Sized.marker_len]u8 = null,
    columns: u16 = std.math.maxInt(u16),
    state: c.RenderState = .empty,
    cells: std.MultiArrayList(c.RenderState.Cell).Slice = undefined,
    x_index: usize = 0,

    background: Rgb = .{},
    background_alpha: ?f32 = null,
    reverse_colors: bool = false,
    foreground: Rgb = .{},
    cursor_style: CursorStyle = .block,
    cursor_blink: bool = false,
    dec_cursor_blink: bool = false,
    hollow_block: bool = false,
    has_blink: bool = false,
    blink_dim: bool = false,

    cursor_color: ?Rgb = null,
    jump_colors: [2]Rgb = .{ .{}, .{} },
    scrollbar: c.PageList.Scrollbar = .{ .total = 0, .offset = 0, .len = 0 },
    indicator_fg: Rgb = .{},
    search_match: [2]Rgb = .{ .{}, .{} },
    search_miss: [2]Rgb = .{ .{}, .{} },
    last_selected_row: ?u16 = null,
    indicator_bg: Rgb = .{},
    configured_fg: ?Rgb = null,
    intensity: Intensity = .{},
    configured_bg: ?Rgb = null,
    selection_fg: Rgb = .{ .r = 255, .g = 255, .b = 255 },
    selection_bg: Rgb = .{ .r = 38, .g = 91, .b = 152 },

    pub fn foregroundFor(self: *const Grid, cell: *const Glyph) Rgb {
        return if (self.blink_dim and cell.blink) Intensity.blend(cell.fg, false, self.intensity.dim_amount) else cell.fg;
    }

    pub fn snapshot(self: *Grid, table: ?*Compositions) void {
        if (self.table != table) {
            if (table) |t| _ = t.refs.fetchAdd(1, .monotonic);
            if (self.table) |old| old.release();
            self.table = table;
        }
        self.items = Compositions.prefix(table);
    }

    pub fn init() !Grid {
        return .{};
    }

    pub fn deinit(self: *Grid) void {
        self.snapshot(null);
        self.frame.deinit();
        self.state.deinit(std.heap.page_allocator);
    }

    // Only the first phase touches the live terminal.
    pub fn begin(self: *Grid, terminal: *c.Terminal) !void {
        if (self.configured_fg != null or self.configured_bg != null) {
            self.reverse_colors = terminal.modes.get(.reverse_colors);
        }
        self.dec_cursor_blink = false;
        self.hollow_block = false;
        self.scrollbar = terminal.screens.active.pages.scrollbar();
        try self.state.beginUpdate(std.heap.page_allocator, terminal);
    }

    fn clusterBytes(self: *Grid, x: usize, scratch: []u8, arena: ?std.mem.Allocator) ![]const u8 {
        const raw = self.cells.items(.raw)[x];
        if (!raw.hasText()) return &.{};
        const rest = if (raw.hasGrapheme()) self.cells.items(.grapheme)[x] else &.{};
        var cap = 4 * (1 + rest.len);
        if (cap > scratch.len) {
            // A full OSC 66 cluster fits by encoded length, not by its worst-case bound.
            cap = try std.unicode.utf8CodepointSequenceLength(raw.codepoint());
            for (rest) |cp| cap += try std.unicode.utf8CodepointSequenceLength(cp);
        }
        const bytes = if (cap <= scratch.len) scratch else if (arena) |a| try a.alloc(u8, cap) else return &.{};
        var n: usize = try std.unicode.utf8Encode(raw.codepoint(), bytes);
        for (rest) |cp| n += try std.unicode.utf8Encode(cp, bytes[n..]);
        return bytes[0..n];
    }

    fn cluster(self: *Grid, arena: std.mem.Allocator, forced: *u16, spacer: *bool) ![]const u16 {
        const raw = self.cells.items(.raw)[self.x_index];
        if (!raw.hasText()) return &.{};
        if (!raw.hasGrapheme()) {
            const cp = raw.codepoint();
            if (cp < ascii.len) return ascii[cp..][0..1];
        }
        var scratch: [64]u8 = undefined;
        const buf = try self.clusterBytes(self.x_index, &scratch, arena);

        if (buf.len == 0) return &.{};
        if (self.marker) |*marker| if (std.mem.startsWith(u8, buf, marker)) {
            const sized = Sized.decode(buf, self.items);
            forced.* = sized.columns;
            spacer.* = sized.columns == 0;
            return std.unicode.utf8ToUtf16LeAlloc(arena, sized.payload());
        };
        return std.unicode.utf8ToUtf16LeAlloc(arena, buf);
    }

    fn sizedWidthAt(self: *Grid, x: u16) !?u16 {
        var scratch: [Sized.max_len]u8 = undefined;
        const buf = try self.clusterBytes(x, &scratch, null);

        if (!std.mem.startsWith(u8, buf, &self.marker.?)) return null;
        return Sized.decode(buf, self.items).columns;
    }

    // Resolve a rectangle before concealing text. An overwrite can separate
    // a spacer from its head, so only follow consecutive marker cells.
    fn selectionEdge(self: *Grid, x: u16, first: bool, cols: u16) !u16 {
        var head = x;
        while (true) {
            const span = try self.sizedWidthAt(head) orelse return x;
            if (span != 0) {
                if (x - head >= span) return x;
                if (first) return head;
                var end = x;
                while (end + 1 < cols and end + 1 - head < span) {
                    if (try self.sizedWidthAt(end + 1) != 0) break;
                    end += 1;
                }
                return end;
            }
            if (head == 0 or x - head >= 127) return x;
            head -= 1;
        }
    }

    // All returned text and glyphs are owned by the frame arena.
    pub fn finish(self: *Grid, arena: std.mem.Allocator) ![]Glyph {
        self.state.endUpdate();
        self.columns = self.state.cols;
        self.cursor_style = @fromBackingInt(@intCast(@backingInt(self.state.cursor.visual_style)));

        if (self.hollow_block and self.cursor_style == .block) self.cursor_style = .hollow;
        self.cursor_blink = self.state.cursor.blinking;
        self.cursor_blink = self.cursor_blink or self.dec_cursor_blink;
        self.cursor_color = self.state.colors.cursor;
        self.background = self.state.colors.background;
        self.foreground = self.state.colors.foreground;

        // Preserve explicit defaults when ConPTY initializes the screen colors.
        // Ghostty already reverses its own defaults. Match that order for overrides.
        const fg_override = if (self.reverse_colors) self.configured_bg else self.configured_fg;
        const bg_override = if (self.reverse_colors) self.configured_fg else self.configured_bg;
        if (fg_override) |fg| self.foreground = fg;
        if (bg_override) |bg| self.background = bg;

        var glyphs: std.ArrayList(Glyph) = .empty;
        try glyphs.ensureTotalCapacityPrecise(arena, @as(usize, self.columns) * self.state.rows);
        const palette = self.state.colors.palette;

        // Overlay defaults and indexed glyphs must use the same snapshot,
        // including OSC palette overrides received since the last reload.
        self.jump_colors = .{ palette[0], palette[3] };
        self.search_match = self.jump_colors;
        self.search_miss = .{ palette[0], palette[1] };
        self.indicator_fg = palette[0];
        self.indicator_bg = palette[12];
        self.last_selected_row = null;
        self.has_blink = false;
        var y: u16 = 0;
        while (y < self.state.rows) : (y += 1) {
            self.cells = self.state.row_data.items(.cells)[y].slice();
            const selection = self.state.row_data.items(.selection)[y];
            var range = selection orelse [2]u16{ 0, 0 };
            if (selection != null) self.last_selected_row = y;
            if (selection != null and self.marker != null) {
                range[0] = try self.selectionEdge(range[0], true, self.columns);
                range[1] = try self.selectionEdge(range[1], false, self.columns);
            }
            var x: u16 = 0;
            var head: ?usize = null;
            var remaining: u16 = 0;
            while (x < self.columns) : (x += 1) {
                self.x_index = x;
                const raw = self.cells.items(.raw)[x];
                const style = if (raw.hasStyling()) self.cells.items(.style)[x] else c.Style{};
                var fg = switch (style.fg_color.value()) {
                    .none => self.foreground,
                    .rgb => |rgb| rgb,
                    .palette => |idx| palette[idx],
                };
                const background = style.bg(&raw, &palette);
                var bg = background orelse self.background;
                const inverted = style.flags.inverse;

                if (inverted) std.mem.swap(Rgb, &fg, &bg);
                var selected = selection != null and x >= range[0] and x <= range[1];
                const width = raw.wide;

                // A block can clip either half of a wide glyph independently on
                // each row. Highlight the same complete glyph the formatter copies.
                if (selection != null and (x +| 1 == range[0] or x == range[1] +| 1)) {
                    selected = if (x < range[0]) width == .wide else width == .spacer_tail;
                }
                const hidden = !selected and style.flags.invisible;
                var forced: u16 = 0;
                var spacer = false;
                const text = if (hidden) &.{} else try self.cluster(arena, &forced, &spacer);
                if (spacer and remaining > 0) {
                    remaining -= 1;
                    const first = head.?;
                    glyphs.items[first].columns += 1;
                } else {
                    remaining = forced -| 1;
                    head = if (remaining > 0) glyphs.items.len else null;
                }
                if (selected) {
                    bg = self.selection_bg;
                    fg = self.selection_fg;
                }
                if (style.flags.faint) fg = self.intensity.faint(fg, &palette);
                const bold = style.flags.bold;
                if (bold) fg = self.intensity.bright(fg, &palette);
                const linked = raw.hyperlink;
                const underline: Underline = if (hidden) .none else @fromBackingInt(@intCast(@backingInt(style.flags.underline)));

                const overline = !hidden and style.flags.overline;
                const strike = !hidden and style.flags.strikethrough;
                const explicit_bg = selected or inverted or background != null;
                if (text.len == 0 and !linked and underline == .none and !overline and !strike and !explicit_bg) continue;
                const blink = !hidden and style.flags.blink and
                    (overline or strike or underline != .none or (text.len != 0 and !(text.len == 1 and text[0] == ' ')));
                self.has_blink = self.has_blink or blink;
                try glyphs.append(arena, .{
                    .explicit_bg = explicit_bg,
                    .forced = forced != 0,
                    .columns = if (width == .wide) 2 else 1,
                    .blink = blink,
                    .x = x,
                    .y = y,
                    .text = text,
                    .fg = fg,
                    .bg = bg,
                    .underline = underline,
                    .overline = overline,
                    .underline_color = if (underline == .none) null else style.underlineColor(&palette),

                    .linked = linked and !hidden,
                    .strike = strike,
                    .bold = bold,
                    .italic = style.flags.italic,
                });
            }
        }
        self.state.clean();
        return glyphs.items;
    }
};
