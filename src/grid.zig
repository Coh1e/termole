const c = @import("ghostty");
const std = @import("std");

pub const Rgb = c.GhosttyColorRgb;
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
    none = c.GHOSTTY_SGR_UNDERLINE_NONE,
    single = c.GHOSTTY_SGR_UNDERLINE_SINGLE,
    double = c.GHOSTTY_SGR_UNDERLINE_DOUBLE,
    curly = c.GHOSTTY_SGR_UNDERLINE_CURLY,
    dotted = c.GHOSTTY_SGR_UNDERLINE_DOTTED,
    dashed = c.GHOSTTY_SGR_UNDERLINE_DASHED,
};
pub const CursorStyle = enum(c_int) {
    beam = c.GHOSTTY_CURSOR_STYLE_BAR,
    block = c.GHOSTTY_CURSOR_STYLE_BLOCK,
    underline = c.GHOSTTY_CURSOR_STYLE_UNDERLINE,
    hollow = c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW,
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
    table: ?*Compositions = null,
    items: []const []const u8 = &.{},

    marker: ?[Sized.marker_len]u8 = null,
    columns: u16 = std.math.maxInt(u16),
    state: c.GhosttyRenderState = null,
    rows: c.GhosttyRenderStateRowIterator = null,
    cells: c.GhosttyRenderStateRowCells = null,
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
    scrollbar: c.GhosttyTerminalScrollbar = .{},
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
        var grid = Grid{};
        errdefer grid.deinit();
        try check(c.ghostty_render_state_new(null, &grid.state));
        try check(c.ghostty_render_state_row_iterator_new(null, &grid.rows));
        try check(c.ghostty_render_state_row_cells_new(null, &grid.cells));
        return grid;
    }

    pub fn deinit(self: *Grid) void {
        self.snapshot(null);
        if (self.cells != null) c.ghostty_render_state_row_cells_free(self.cells);
        if (self.rows != null) c.ghostty_render_state_row_iterator_free(self.rows);
        if (self.state != null) c.ghostty_render_state_free(self.state);
    }

    fn check(result: c.GhosttyResult) !void {
        if (result != c.GHOSTTY_SUCCESS) return error.RenderState;
    }

    // Only the first phase touches the live terminal.
    pub fn begin(self: *Grid, terminal: c.GhosttyTerminal) !void {
        if (self.configured_fg != null or self.configured_bg != null) {
            var reverse = c.GhosttyTerminalModeConfig{ .mode = c.GHOSTTY_MODE_REVERSE_COLORS };
            try check(c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_MODE, &reverse));
            self.reverse_colors = reverse.value;
        }
        self.dec_cursor_blink = false;
        self.hollow_block = false;
        try check(c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &self.scrollbar));
        try check(c.ghostty_render_state_begin_update(self.state, terminal));
    }

    fn color(self: *Grid, key: c.GhosttyRenderStateRowCellsData, fallback: Rgb) !Rgb {
        var rgb: Rgb = undefined;
        const result = c.ghostty_render_state_row_cells_get(self.cells, key, &rgb);
        if (result == c.GHOSTTY_NO_VALUE) return fallback;
        try check(result);
        return rgb;
    }

    fn cluster(self: *Grid, arena: std.mem.Allocator, forced: *u16, spacer: *bool) ![]const u16 {
        var scratch: [64]u8 = undefined;
        var buf = c.GhosttyBuffer{ .ptr = &scratch, .cap = scratch.len };
        const key = c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8;
        const result = c.ghostty_render_state_row_cells_get(self.cells, key, &buf);
        if (result == c.GHOSTTY_OUT_OF_SPACE) {
            buf.ptr = (try arena.alloc(u8, buf.len)).ptr;
            buf.cap = buf.len;
            try check(c.ghostty_render_state_row_cells_get(self.cells, key, &buf));
        } else try check(result);
        if (buf.len == 0) return &.{};
        if (self.marker) |*marker| if (std.mem.startsWith(u8, buf.ptr[0..buf.len], marker)) {
            const sized = Sized.decode(buf.ptr[0..buf.len], self.items);
            forced.* = sized.columns;
            spacer.* = sized.columns == 0;
            return std.unicode.utf8ToUtf16LeAlloc(arena, sized.payload());
        };
        return std.unicode.utf8ToUtf16LeAlloc(arena, buf.ptr[0..buf.len]);
    }

    fn sizedWidthAt(self: *Grid, x: u16) !?u16 {
        try check(c.ghostty_render_state_row_cells_select(self.cells, x));
        var scratch: [Sized.max_len]u8 = undefined;
        var buf = c.GhosttyBuffer{ .ptr = &scratch, .cap = scratch.len };
        const result = c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &buf);
        if (result == c.GHOSTTY_OUT_OF_SPACE) return null;
        try check(result);
        if (!std.mem.startsWith(u8, scratch[0..buf.len], &self.marker.?)) return null;
        return Sized.decode(scratch[0..buf.len], self.items).columns;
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
        try check(c.ghostty_render_state_end_update(self.state));
        try check(c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_COLS, &self.columns));
        try check(c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_CURSOR_VISUAL_STYLE, &self.cursor_style));
        if (self.hollow_block and self.cursor_style == .block) self.cursor_style = .hollow;
        try check(c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_CURSOR_BLINKING, &self.cursor_blink));
        self.cursor_blink = self.cursor_blink or self.dec_cursor_blink;
        var cursor: Rgb = undefined;
        const result = c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_COLOR_CURSOR, &cursor);
        if (result != c.GHOSTTY_NO_VALUE) try check(result);
        self.cursor_color = if (result == c.GHOSTTY_SUCCESS) cursor else null;
        try check(c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_COLOR_BACKGROUND, &self.background));
        try check(c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_COLOR_FOREGROUND, &self.foreground));
        // Preserve explicit defaults when ConPTY initializes the screen colors.
        // Ghostty already reverses its own defaults. Match that order for overrides.
        const fg_override = if (self.reverse_colors) self.configured_bg else self.configured_fg;
        const bg_override = if (self.reverse_colors) self.configured_fg else self.configured_bg;
        if (fg_override) |fg| self.foreground = fg;
        if (bg_override) |bg| self.background = bg;
        try check(c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, @ptrCast(&self.rows)));
        var glyphs: std.ArrayList(Glyph) = .empty;
        var palette: [256]Rgb = undefined;
        try check(c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_COLOR_PALETTE, &palette));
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
        while (c.ghostty_render_state_row_iterator_next(self.rows)) : (y += 1) {
            var row: c.GhosttyRow = undefined;
            var has_links = false;
            try check(c.ghostty_render_state_row_get(self.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_RAW, &row));
            try check(c.ghostty_row_get(row, c.GHOSTTY_ROW_DATA_HYPERLINK, &has_links));
            var range = c.GhosttyRenderStateRowSelection{ .size = @sizeOf(c.GhosttyRenderStateRowSelection) };
            const status = c.ghostty_render_state_row_get(self.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &range);
            if (status != c.GHOSTTY_NO_VALUE) try check(status);
            if (status == c.GHOSTTY_SUCCESS) self.last_selected_row = y;
            try check(c.ghostty_render_state_row_get(self.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, @ptrCast(&self.cells)));
            if (status == c.GHOSTTY_SUCCESS and self.marker != null) {
                range.start_x = try self.selectionEdge(range.start_x, true, self.columns);
                range.end_x = try self.selectionEdge(range.end_x, false, self.columns);
                try check(c.ghostty_render_state_row_get(self.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, @ptrCast(&self.cells)));
            }
            var x: u16 = 0;
            var head: ?usize = null;
            var remaining: u16 = 0;
            while (c.ghostty_render_state_row_cells_next(self.cells)) : (x += 1) {
                var style: c.GhosttyStyle = undefined;
                try check(c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style));
                var fg = try self.color(c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, self.foreground);
                var bg: Rgb = undefined;
                const bg_status = c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg);
                if (bg_status == c.GHOSTTY_NO_VALUE) bg = self.background else try check(bg_status);
                const inverted = style.flags & c.GHOSTTY_STYLE_FLAG_INVERSE != 0;
                if (inverted) std.mem.swap(Rgb, &fg, &bg);
                var selected = status == c.GHOSTTY_SUCCESS and x >= range.start_x and x <= range.end_x;
                var raw: c.GhosttyCell = undefined;
                var width: c.GhosttyCellWide = undefined;
                try check(c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw));
                try check(c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &width));
                // A block can clip either half of a wide glyph independently on
                // each row. Highlight the same complete glyph the formatter copies.
                if (status == c.GHOSTTY_SUCCESS and (x +| 1 == range.start_x or x == range.end_x +| 1)) {
                    selected = if (x < range.start_x) width == c.GHOSTTY_CELL_WIDE_WIDE else width == c.GHOSTTY_CELL_WIDE_SPACER_TAIL;
                }
                const hidden = !selected and style.flags & c.GHOSTTY_STYLE_FLAG_INVISIBLE != 0;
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
                if (style.flags & c.GHOSTTY_STYLE_FLAG_FAINT != 0) fg = self.intensity.faint(fg, &palette);
                const bold = style.flags & c.GHOSTTY_STYLE_FLAG_BOLD != 0;
                if (bold) fg = self.intensity.bright(fg, &palette);
                var linked = false;
                if (has_links) {
                    try check(c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_HAS_HYPERLINK, &linked));
                }
                const kind = (style.flags & c.GHOSTTY_STYLE_UNDERLINE_MASK) >> c.GHOSTTY_STYLE_UNDERLINE_SHIFT;
                const underline: Underline = if (hidden or kind > c.GHOSTTY_SGR_UNDERLINE_DASHED) .none else @fromBackingInt(@intCast(kind));
                const overline = !hidden and style.flags & c.GHOSTTY_STYLE_FLAG_OVERLINE != 0;
                const strike = !hidden and style.flags & c.GHOSTTY_STYLE_FLAG_STRIKETHROUGH != 0;
                const explicit_bg = selected or inverted or bg_status == c.GHOSTTY_SUCCESS;
                if (text.len == 0 and !linked and underline == .none and !overline and !strike and !explicit_bg) continue;
                const blink = !hidden and style.flags & c.GHOSTTY_STYLE_FLAG_BLINK != 0 and
                    (overline or strike or underline != .none or (text.len != 0 and !(text.len == 1 and text[0] == ' ')));
                self.has_blink = self.has_blink or blink;
                try glyphs.append(arena, .{
                    .explicit_bg = explicit_bg,
                    .forced = forced != 0,
                    .columns = if (width == c.GHOSTTY_CELL_WIDE_WIDE) 2 else 1,
                    .blink = blink,
                    .x = x,
                    .y = y,
                    .text = text,
                    .fg = fg,
                    .bg = bg,
                    .underline = underline,
                    .overline = overline,
                    .underline_color = if (underline == .none) null else switch (style.underline_color.tag) {
                        c.GHOSTTY_STYLE_COLOR_RGB => style.underline_color.value.rgb,
                        c.GHOSTTY_STYLE_COLOR_PALETTE => palette[style.underline_color.value.palette],
                        else => null,
                    },
                    .linked = linked and !hidden,
                    .strike = strike,
                    .bold = bold,
                    .italic = style.flags & c.GHOSTTY_STYLE_FLAG_ITALIC != 0,
                });
            }
        }
        try check(c.ghostty_render_state_clean(self.state));
        return glyphs.items;
    }
};
