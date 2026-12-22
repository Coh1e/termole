const std = @import("std");
const t = @import("toml");
const Rgb = @import("vt").grid.Rgb;
const Intensity = @import("vt").grid.Intensity;
const Config = @This();
const script = @import("script.zig");
pub const Runtime = script.Runtime;

bindings: @import("bindings.zig") = .{},
mouse_bindings: @import("mouse_bindings.zig") = .{},
hide_when_typing: bool = false,
long_press_delay: u32 = 400,
alternate_scroll_mode: bool = true,
search_bindings: @import("bindings.zig").Search = .{},
url_bindings: @import("bindings.zig").Url = .{},
context: script.Context = .{},
shell: []const u8 = "cmd.exe",
login_shell: bool = false,
working_directory: ?[]const u8 = null,
// Stable launch base for relative changes made by hosted script callbacks.
client_directory: ?[]const u8 = null,
environment: ?std.process.Environ.Map = null,
client_environment: ?*const std.process.Environ.Map = null,
initial_size: ?WindowSize = null,
resize_by_cells: bool = true,
resize_keep_grid: bool = true,
resize_delay_ms: u32 = 100,
workers: ?u32 = null,
initial_mode: WindowMode = .windowed,
caption_color: ?Rgb = null,
caption_text: ?Rgb = null,
border_color: ?Rgb = null,
border_width: u16 = 0,
caption_size: ?u16 = null,
caption_font: ?FontVariant = null,
button_width: ?u16 = null,
button_colors: [3]?Rgb = @splat(null),
double_click_maximize: bool = true,
decorations: Decorations = .server,
hide_when_maximized: bool = false,
title: ?[:0]const u16 = null,
app_id: ?[:0]const u16 = null,
locked_title: bool = false,
tui: struct {
    paste: ?[]const u8 = null,
    url: ?[]const u8 = null,
    launcher: ?[]const u8 = null,
    command: ?[]const u8 = null,
    clipboard: ?[]const u8 = null,
    primary: ?[]const u8 = null,
} = .{},
osc52: @import("vt").Terminal.ClipboardPolicy = .disabled,
selection_target: SelectionTarget = .primary,
word_breaks: []const u32 = &@import("vt").Terminal.word_breaks,
family: [:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral("Consolas"),
box_font: bool = false,
gamma_correct: bool = false,
damage_whole_window: bool = false,
scaling_filter: @import("bitmap_filter.zig").Filter = .lanczos3,
surface_bit_depth: enum { auto, @"8-bit", @"10-bit", @"16-bit" } = .auto,
font_monospace_warn: bool = true,
grapheme_shaping: bool = true,
grapheme_width_method: @import("vt").Terminal.WidthMethod = .@"double-width",
sixel: bool = true,
overflowing_glyphs: bool = true,
render_timer: enum { none, osd, log, both } = .none,
render_lower_ns: u32 = 500_000,
render_upper_ns: u32 = 8_333_333,
box_solid: bool = true,
box_thickness: f32 = 0.04,
font_px: f32 = 16.37,
font_pixels: bool = false,
font_style: FaceStyle = .{},
font_overrides: Overrides = @splat(null),
dpi_aware: bool = false,
font_adjustment: FontAdjustment = .{ .points = 0.5 },
variants: [3]?FontVariant = @splat(null),
layout: FontLayout = .{},
initial_theme: Theme = .dark,
bold_bright: @FieldType(Intensity, "bold") = .off,
bold_amount: f32 = 1.3,
dim_amount: f32 = 1.5,
theme: Theme = .dark,
dark: Colors = .{},
light: Colors = .{
    .dim_target = .white,
    .foreground = .{ .r = 0, .g = 0, .b = 0 },
    .background = .{ .r = 255, .g = 255, .b = 255 },
},
multiplier: f32 = 3,
scrollback_lines: u32 = 1000,
indicator_position: IndicatorPosition = .relative,
indicator_format: []const u16 = &.{},

cursor_style: @import("vt").grid.CursorStyle = .block,
cursor_blink: bool = false,
blink_rate: u32 = 500,
unfocused_style: enum { unchanged, hollow, none } = .hollow,
beam_thickness: Thickness = .{ .size = 1.5 },
underline_thickness: ?Thickness = null,
url_letters: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("SADFJKLEWCMPGH"),
url_regex: ?[:0]const u8 = null,
url_launch: ?[]const u8 = null,
rules: @import("regex.zig").Rules = .{},
uppercase_insert: bool = true,
url_style: @import("vt").grid.Underline = .dotted,
osc8_underline: enum { always, @"url-mode" } = .@"url-mode",
bell_system: bool = true,
bell_urgent: bool = false,
bell_visual: bool = false,
bell_notify: bool = false,
bell_command: ?[]const u8 = null,
bell_command_focused: bool = false,
inhibit_focused: bool = true,
notifications: bool = true,
notification_command: ?@import("notify.zig").Template = null,
notification_action: @import("notify.zig").Template = &.{},
notification_close: @import("notify.zig").Template = &.{},

pub const Theme = enum { dark, light };
pub const Colors = struct {
    alpha: f32 = 1,
    blur: bool = false,
    alpha_mode: enum { default, matching, all } = .default,
    dim_target: @FieldType(Intensity, "dim_target") = .black,
    dim: [8]?Rgb = @splat(null),
    foreground: ?Rgb = null,
    background: ?Rgb = null,
    palette: [256]?Rgb = @splat(null),
    sixel: [16]u32 = @import("vt").Terminal.Sixel.defaults,
    selection_fg: Rgb = .{ .r = 255, .g = 255, .b = 255 },
    selection_bg: Rgb = .{ .r = 38, .g = 91, .b = 152 },
    indicator_colors: ?[2]Rgb = null,
    cursor_colors: ?[2]Rgb = null,
    jump_colors: ?[2]Rgb = null,
    search_match: ?[2]Rgb = null,
    search_miss: ?[2]Rgb = null,
    url_color: ?Rgb = null,
    flash: Rgb = .{ .r = 127, .g = 127, .b = 0 },
    flash_alpha: f32 = 0.5,
};

pub fn activeColors(self: *const Config) *const Colors {
    return if (self.theme == .dark) &self.dark else &self.light;
}

fn isColors(section: []const u8) bool {
    return eq(u8, section, "colors") or eq(u8, section, "colors-dark") or eq(u8, section, "colors-light");
}

pub const IndicatorPosition = enum { none, fixed, relative };
pub const SelectionTarget = enum { none, primary, clipboard, both };

pub const FaceStyle = struct {
    pub const Weight = enum(u16) {
        thin = 100,
        extralight = 200,
        light = 300,
        semilight = 350,
        regular = 400,
        medium = 500,
        semibold = 600,
        bold = 700,
        extrabold = 800,
        black = 900,
        extrablack = 950,
    };
    pub const Slant = enum(u8) { roman = 0, oblique = 1, italic = 2 };
    weight: Weight = .regular,
    slant: Slant = .roman,
    antialias: bool = true,
    features: [16]Feature = @splat(.{}),
    feature_count: u8 = 0,

    pub const Feature = struct { tag: u32 = 0, value: u32 = 0 };

    fn addFeature(self: *FaceStyle, text: []const u8) !void {
        if (text.len < 4 or (text.len != 4 and (text.len < 6 or text[4] != '='))) return error.InvalidFont;
        for (text[0..4]) |ch| if (!std.ascii.isAlphanumeric(ch)) return error.InvalidFont;
        const tag = std.mem.readInt(u32, text[0..4], .little);
        const value = if (text.len == 4) 1 else blk: {
            for (text[5..]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidFont;
            break :blk std.fmt.parseInt(u32, text[5..], 10) catch return error.InvalidFont;
        };
        for (self.features[0..self.feature_count]) |*feature| {
            if (feature.tag == tag) {
                feature.value = value;
                return;
            }
        }
        if (self.feature_count == self.features.len) return error.InvalidFont;
        self.features[self.feature_count] = .{ .tag = tag, .value = value };
        self.feature_count += 1;
    }

    pub fn variant(self: FaceStyle, index: usize) FaceStyle {
        var result = self;
        if (index & 1 != 0 and @backingInt(self.weight) < 700) result.weight = .bold;
        if (index & 2 != 0 and self.slant == .roman) result.slant = .italic;
        return result;
    }
};

const FaceOptions = struct {
    size: ?f32 = null,
    pixels: bool = false,
    style: FaceStyle = .{},
};
const Overrides = [7]?FaceOptions;

fn parseFace(options: []const u8) !FaceOptions {
    var spec = FaceOptions{};
    var weight: ?FaceStyle.Weight = null;
    var slant: ?FaceStyle.Slant = null;
    var antialias: ?bool = null;
    var parts = std.mem.splitScalar(u8, options, ':');
    _ = parts.first();
    while (parts.next()) |part| {
        if (std.mem.startsWith(u8, part, "size=") and spec.size == null) {
            const points = std.fmt.parseFloat(f32, part[5..]) catch return error.InvalidFont;
            if (!std.math.isFinite(points) or points < 4 or points > 96) return error.InvalidFont;
            spec.size = points * 96 / 72;
        } else if (std.mem.startsWith(u8, part, "pixelsize=") and spec.size == null) {
            const px = std.fmt.parseFloat(f32, part["pixelsize=".len..]) catch return error.InvalidFont;
            if (!std.math.isFinite(px) or px < 1 or px > 128) return error.InvalidFont;
            spec.size = px;
            spec.pixels = true;
        } else if (std.mem.startsWith(u8, part, "weight=") and weight == null) {
            const name = part["weight=".len..];
            weight = if (eq(u8, name, "normal")) .regular else if (eq(u8, name, "demibold")) .semibold else if (eq(u8, name, "heavy")) .black else std.meta.stringToEnum(FaceStyle.Weight, name) orelse return error.InvalidFont;
        } else if (std.mem.startsWith(u8, part, "slant=") and slant == null) {
            const name = part["slant=".len..];
            slant = if (eq(u8, name, "normal")) .roman else std.meta.stringToEnum(FaceStyle.Slant, name) orelse return error.InvalidFont;
        } else if (std.mem.startsWith(u8, part, "fontfeatures=")) {
            try spec.style.addFeature(part["fontfeatures=".len..]);
        } else if (std.mem.startsWith(u8, part, "antialias=") and antialias == null) {
            const name = part["antialias=".len..];
            antialias = if (eq(u8, name, "true")) true else if (eq(u8, name, "false")) false else return error.InvalidFont;
        } else return error.InvalidFont;
    }
    spec.style.weight = weight orelse .regular;
    spec.style.slant = slant orelse .roman;
    spec.style.antialias = antialias orelse true;
    return spec;
}

fn parseFamilies(arena: std.mem.Allocator, font: []const u8) !FontVariant {
    // A suffix only on the last name is the original list-wide syntax.
    const comma = std.mem.lastIndexOfScalar(u8, font, ',') orelse 0;
    const individual = std.mem.indexOfScalar(u8, font[0..comma], ':') != null;
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(arena);
    var entries = std.mem.splitScalar(u8, font, ',');
    var count: usize = 0;
    var base = FaceOptions{};
    var overrides: Overrides = @splat(null);
    while (entries.next()) |raw| : (count += 1) {
        const entry = std.mem.trim(u8, raw, " \t");
        const name = std.mem.trim(u8, entry[0 .. std.mem.indexOfScalar(u8, entry, ':') orelse entry.len], " \t");
        if (count >= 8 or name.len == 0 or name.len > 255) return error.InvalidFont;
        if (count != 0) try names.append(arena, ',');
        try names.appendSlice(arena, name);
        const options = try parseFace(entry);
        if (!individual or count == 0) {
            base = options;
        } else {
            overrides[count - 1] = options;
        }
    }
    return .{ .family = try std.unicode.utf8ToUtf16LeAllocZ(arena, names.items), .size = base.size, .pixels = base.pixels, .style = base.style, .overrides = overrides };
}

pub const FontVariant = struct {
    family: [:0]const u16,
    overrides: Overrides = @splat(null),
    size: ?f32 = null,
    pixels: bool = false,
    style: FaceStyle = .{},
};

pub fn customCaption(self: *const Config) bool {
    return self.decorations != .none and (self.caption_font != null or self.caption_size != null or self.button_width != null or
        self.button_colors[0] != null or self.button_colors[1] != null or self.button_colors[2] != null);
}

pub fn sameFonts(self: *const Config, other: *const Config) bool {
    if (self.customCaption() != other.customCaption()) return false;
    if (self.customCaption() and (self.caption_size != other.caption_size or self.button_width != other.button_width or self.hide_when_maximized != other.hide_when_maximized)) return false;
    if (self.border_width != other.border_width) return false;
    if (self.border_width != 0 and (self.decorations != other.decorations or self.hide_when_maximized != other.hide_when_maximized)) return false;
    if (!std.meta.eql(self.font_style, other.font_style)) return false;
    if (!std.meta.eql(self.font_overrides, other.font_overrides)) return false;
    if (self.dpi_aware != other.dpi_aware or self.font_pixels != other.font_pixels) return false;
    if (!std.meta.eql(self.layout, other.layout)) return false;
    if (self.font_px != other.font_px or !eq(u16, self.family, other.family)) return false;
    for (self.variants ++ .{self.caption_font}, other.variants ++ .{other.caption_font}) |left, right| {
        if (left) |l| {
            const r = right orelse return false;
            if (!std.meta.eql(l.overrides, r.overrides)) return false;
            if (l.size != r.size or l.pixels != r.pixels or !std.meta.eql(l.style, r.style) or !eq(u16, l.family, r.family)) return false;
        } else if (right != null) return false;
    }
    return true;
}

pub const FontLayout = struct {
    pad: Padding = .{},
    line_height: ?Length = null,
    spacing: Length = .{ .size = 0 },
    x: Length = .{ .size = 0 },
    y: Length = .{ .size = 0 },
    underline_offset: ?Length = null,
    underline: ?Length = null,
    strike: ?Length = null,
};

pub const Padding = struct {
    left: u16 = 8,
    top: u16 = 6,
    right: u16 = 8,
    bottom: u16 = 6,
    mode: enum { never, always, fullscreen, maximized_or_fullscreen } = .never,

    fn parse(input: []const u8) !Padding {
        var words = std.mem.tokenizeAny(u8, input, " \t");
        var parts = std.mem.splitScalar(u8, words.next() orelse return error.InvalidPadding, 'x');
        var sides: [4]u16 = undefined;
        var count: usize = 0;
        while (parts.next()) |part| {
            if (count == sides.len or part.len == 0) return error.InvalidPadding;
            for (part) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPadding;
            sides[count] = std.fmt.parseInt(u16, part, 10) catch return error.InvalidPadding;
            count += 1;
        }
        if (count == 2) sides = .{ sides[0], sides[1], sides[0], sides[1] } else if (count != 4) return error.InvalidPadding;
        var result = Padding{ .left = sides[0], .top = sides[1], .right = sides[2], .bottom = sides[3] };
        if (words.next()) |mode| {
            result.mode = if (std.ascii.eqlIgnoreCase(mode, "center")) .always else if (std.ascii.eqlIgnoreCase(mode, "center-when-fullscreen")) .fullscreen else if (std.ascii.eqlIgnoreCase(mode, "center-when-maximized-and-fullscreen")) .maximized_or_fullscreen else return error.InvalidPadding;
            if (words.next() != null) return error.InvalidPadding;
        }
        return result;
    }
};

test "padding syntax" {
    try std.testing.expectEqual(Padding{}, try Padding.parse("8x6"));
    for ([_][]const u8{ "", "-1x2", "1x", "1x2x3", "1x2x3x4x5", "65536x0", "0x0 none", "1x2 center extra" }) |input|
        try std.testing.expectError(error.InvalidPadding, Padding.parse(input));
}

pub const Thickness = Length;
pub const FontAdjustment = union(enum) {
    points: f64,
    pixels: f64,
    percent: f64,

    fn parseValue(value: Value) !FontAdjustment {
        if (value == .str and std.mem.endsWith(u8, value.str, "%")) {
            const n = std.fmt.parseFloat(f64, value.str[0 .. value.str.len - 1]) catch return error.InvalidFontAdjustment;
            if (!std.math.isFinite(n) or n <= 0 or n > 32767 or 1 + n / 100 == 1) return error.InvalidFontAdjustment;
            return .{ .percent = n };
        }
        const length = Length.parseValue(value) catch return error.InvalidFontAdjustment;
        return if (length.pixels) .{ .pixels = length.size } else .{ .points = length.size };
    }
};

pub const Length = struct {
    size: f32,
    pixels: bool = false,

    fn parseValue(value: Value) !Length {
        const length = try parseSigned(value);
        if (length.size <= 0) return error.InvalidThickness;
        return length;
    }

    fn parseSigned(value: Value) !Length {
        const pixels = value == .str;
        const size = switch (value) {
            .number => value.number,
            .str => |s| blk: {
                if (!std.mem.endsWith(u8, s, "px")) return error.InvalidThickness;
                break :blk std.fmt.parseFloat(f64, s[0 .. s.len - 2]) catch return error.InvalidThickness;
            },
            else => return error.InvalidType,
        };
        if (!std.math.isFinite(size) or @abs(size) > 32767) return error.InvalidThickness;
        return .{ .size = @floatCast(size), .pixels = pixels };
    }

    pub fn physical(self: Length, dpi: u32) f32 {
        const factor = if (self.pixels) 1 else @as(f32, @floatFromInt(dpi)) / 72;
        return self.size * factor;
    }

    pub fn resolve(self: Length, dpi: u32, limit: f32) f32 {
        return std.math.clamp(@round(self.physical(dpi)), 1, limit);
    }
};

pub const WindowMode = enum { windowed, maximized, fullscreen };

pub const WindowSize = struct {
    unit: enum { chars, pixels },
    width: u16,
    height: u16,

    pub fn fromString(bytes: []const u8, pixels: bool) !WindowSize {
        var parts = std.mem.splitScalar(u8, bytes, 'x');
        var dimensions: [2]u16 = undefined;
        for (&dimensions) |*n| {
            const part = parts.next() orelse return error.InvalidWindowSize;
            for (part) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidWindowSize;
            n.* = std.fmt.parseInt(u16, part, 10) catch return error.InvalidWindowSize;
            if (n.* == 0 or n.* > 32767) return error.InvalidWindowSize;
        }
        if (parts.next() != null) return error.InvalidWindowSize;
        return .{ .unit = if (pixels) .pixels else .chars, .width = dimensions[0], .height = dimensions[1] };
    }
};

pub const Source = struct {
    overrides: []const []const u8 = &.{},
    hold: bool = false,
    io: std.Io,
    path: ?[]const u8,
    tui_path: ?[]const u8 = null,
    tui_args: []const []const u8 = &.{},
    borderless: bool = false,
    js_path: ?[]const u8 = null,
    working_directory: ?[]const u8 = null,
    client_directory: ?[]const u8 = null,
    client_environment: ?*const std.process.Environ.Map = null,
    no_wait: bool = false,
    initial_size: ?WindowSize = null,
    initial_mode: ?WindowMode = null,

    // Resolve once per window. A missing file is optional only at startup:
    // losing an active configuration during reload must preserve the session.
    pub fn discover(self: *Source, arena: std.mem.Allocator) !void {
        if (self.path != null) return;
        const paths = @import("user_paths");
        if (try paths.root(arena, .config)) |base| {
            if (try self.tryConfig(arena, base, "termole")) return;
        }
        // Only read an existing legacy profile. Never create or migrate it.
        if (try paths.envPath(arena, "APPDATA")) |base| _ = try self.tryConfig(arena, base, "Termole");
    }

    fn tryConfig(self: *Source, arena: std.mem.Allocator, base: []const u8, folder: []const u8) !bool {
        const path = try std.fs.path.join(arena, &.{ base, folder, "termole.toml" });
        _ = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        self.path = path;
        return true;
    }

    pub fn reloadable(self: Source) bool {
        return self.path != null or self.js_path != null or self.overrides.len != 0;
    }

    pub fn load(self: Source, arena: std.mem.Allocator, runtime: *Runtime) !Config {
        var cfg = Config{ .client_environment = self.client_environment };
        if (self.path) |path| {
            var loader = Loader{ .io = self.io, .arena = arena };
            try loader.file(&cfg, path);
        }
        if (self.js_path) |path| {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(1024 * 1024));
            const entry = try std.Io.Dir.cwd().realPathFileAlloc(self.io, path, arena);
            cfg.context = try runtime.evaluate(self.io, arena, &cfg, bytes, entry);
        }
        errdefer cfg.context.deinit();
        for (self.overrides) |item| try cfg.applyOverride(self.io, arena, item);
        if (self.borderless) {
            cfg.decorations = .none;
            cfg.border_width = 0;
        }
        if (self.initial_size) |size| cfg.initial_size = size;
        if (self.initial_mode) |mode| cfg.initial_mode = mode;
        if (self.working_directory) |path| cfg.working_directory = path;
        if (self.client_directory) |base| {
            cfg.client_directory = try arena.dupe(u8, base);
            cfg.working_directory = if (cfg.working_directory) |path| blk: {
                if (path.len == 0) return error.InvalidWorkingDirectory;
                break :blk try std.fs.path.resolveAlloc(arena, &.{ base, path });
            } else base;
        }
        try cfg.validate(self.io, arena);
        return cfg;
    }
};

test "login shell defaults off and accepts only booleans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!(try parse(a, "[main]")).login_shell);
    try std.testing.expect((try parse(a, "[main]\nlogin-shell=true")).login_shell);
    try std.testing.expectError(error.InvalidType, parse(a, "[main]\nlogin-shell='yes'"));
}

fn applyOverride(cfg: *Config, io: std.Io, a: std.mem.Allocator, item: []const u8) !void {
    const sep = std.mem.indexOfScalar(u8, item, '=') orelse return error.InvalidOverride;
    const name = item[0..sep];
    const raw = item[sep + 1 ..];
    const dot = std.mem.indexOfScalar(u8, name, '.');
    const section = if (dot) |i| name[0..i] else "main";
    const key = if (dot) |i| name[i + 1 ..] else name;
    if (section.len == 0 or key.len == 0) return error.InvalidOverride;
    const include = eq(u8, section, "main") and eq(u8, key, "include");
    // A single [command] shortcut ends in a key name. Only parse a complete
    // bracketed list, and never interpret additional settings from the value.
    const list = std.mem.trim(u8, raw, " \t\r\n");
    if ((include or eq(u8, section, "key-bindings") or eq(u8, section, "mouse-bindings")) and
        list.len >= 2 and list[0] == '[' and list[list.len - 1] == ']')
    {
        const input = try std.fmt.allocPrint(a, "value = {s}", .{list});
        const parsed = t.toml_parse(input.ptr, @intCast(input.len));
        defer t.toml_free(parsed);
        if (!parsed.ok or parsed.toptab.u.tab.size != 1) return error.InvalidOverride;
        const array = t.toml_get(parsed.toptab, "value");
        if (include) return cfg.includeFiles(io, a, try strings(a, array, .paths));
        return cfg.setTargets(a, section, key, try strings(a, array, .targets));
    }
    if (include) return cfg.includeFiles(io, a, &.{raw});
    // Preserve literal values such as six-digit colors and numeric titles.
    cfg.set(a, section, key, .{ .str = raw }) catch |err| switch (err) {
        error.InvalidType, error.InvalidThickness, error.InvalidFontAdjustment, error.InvalidBoldBrightness, error.InvalidScrollbackLines, error.InvalidMultiplier => {
            const value: Value = if (std.ascii.eqlIgnoreCase(raw, "true") or std.ascii.eqlIgnoreCase(raw, "yes")) .{ .boolean = true } else if (std.ascii.eqlIgnoreCase(raw, "false") or std.ascii.eqlIgnoreCase(raw, "no")) .{ .boolean = false } else .{ .number = std.fmt.parseFloat(f64, raw) catch return err };
            try cfg.set(a, section, key, value);
        },
        else => return err,
    };
}

fn validate(cfg: *Config, io: std.Io, arena: std.mem.Allocator) !void {
    try cfg.validateSettings();
    try cfg.resolveDirectory(io, arena);
}

fn validateSettings(cfg: *Config) !void {
    if (cfg.render_upper_ns != 0 and cfg.render_lower_ns >= cfg.render_upper_ns) return error.InvalidRenderDelay;
    try cfg.bindings.validate();
    try cfg.mouse_bindings.validate();
    try cfg.search_bindings.validate();
    try cfg.url_bindings.validate();
    for (cfg.rules.list.items) |rule| if (rule.pattern == null) return error.MissingRegex;
    for ([_]@import("bindings.zig").Action{ .@"regex-copy", .@"regex-launch" }) |action| {
        inline for (.{ &cfg.bindings, &cfg.mouse_bindings }) |bindings| {
            if (bindings.commands.get(action)) |name| try cfg.checkRule(name, action == .@"regex-launch");
            for (bindings.targets.groups.get(action)) |group| try cfg.checkRule(group.command, action == .@"regex-launch");
        }
    }
    try cfg.context.validateBindings(&cfg.bindings);
}

fn checkRule(cfg: *Config, name: []const u8, launch: bool) !void {
    const rule = cfg.rules.find(name) orelse return error.UnknownRegex;
    if (launch and rule.launch == null) return error.InvalidCommand;
}

pub const max_binding_targets = 1024;

fn strings(arena: std.mem.Allocator, value: t.toml_datum_t, kind: enum { paths, targets }) ![]const []const u8 {
    if (value.type != t.TOML_ARRAY or value.u.arr.size < 0) return error.InvalidType;
    switch (kind) {
        .paths => if (value.u.arr.size > max_config_files) return error.TooManyConfigFiles,
        .targets => if (value.u.arr.size > max_binding_targets) return error.InvalidCommand,
    }
    const list = try arena.alloc([]const u8, @intCast(value.u.arr.size));
    for (list, 0..) |*line, i| line.* = try string(value.u.arr.elem[i]);
    return list;
}

pub fn setTargets(cfg: *Config, arena: std.mem.Allocator, section: []const u8, key: []const u8, list: []const []const u8) !void {
    if (list.len == 0 or list.len > max_binding_targets) return error.InvalidCommand;
    for (list) |line| _ = try (Value{ .str = line }).text();
    const bindings = @import("bindings.zig");
    if (eq(u8, section, "key-bindings")) return bindings.setMany(&cfg.bindings, arena, key, list);
    if (eq(u8, section, "mouse-bindings")) return bindings.setMany(&cfg.mouse_bindings, arena, key, list);
    return error.InvalidType;
}

fn resolveDirectory(cfg: *Config, io: std.Io, arena: std.mem.Allocator) !void {
    if (cfg.working_directory) |path| {
        if (path.len == 0) return error.InvalidWorkingDirectory;
        const dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return error.InvalidWorkingDirectory;
        defer dir.close(io);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try dir.realPath(io, &buffer);
        cfg.working_directory = try arena.dupe(u8, buffer[0..len]);
    }
}

pub const CallbackUpdate = union(enum) { none, reload, settings: Config };

// Keep the JS context but detach all settings from the previous frame's arena.
pub fn callbackUpdate(self: *const Config, io: std.Io, arena: std.mem.Allocator) !CallbackUpdate {
    var cfg = self.*;
    switch (try self.context.tick(io, arena, &cfg)) {
        .none => return .none,
        .reload => return .reload,
        .settings => {},
    }
    try cfg.validateSettings();
    // A callback starts with a shallow copy. Reassigning the directory
    // allocates a new slice, even when the script repeats the same path.
    // Keep inherited paths independent of later filesystem changes.
    if (cfg.working_directory) |path| {
        if (self.working_directory != null and path.ptr == self.working_directory.?.ptr) {
            cfg.working_directory = try arena.dupe(u8, path);
        } else try cfg.resolveDirectory(io, arena);
    }
    if (cfg.client_directory) |base| cfg.client_directory = try arena.dupe(u8, base);
    inline for (@typeInfo(@TypeOf(cfg.tui)).@"struct".field_names) |f| {
        if (@field(cfg.tui, f)) |path| @field(cfg.tui, f) = try arena.dupe(u8, path);
    }
    try cfg.bindings.copyTo(arena);
    try cfg.mouse_bindings.copyTo(arena);
    try cfg.search_bindings.copyTo(arena);
    try cfg.url_bindings.copyTo(arena);
    try cfg.rules.copyTo(arena);
    if (cfg.environment) |env| cfg.environment = try env.clone(arena);
    cfg.family = try arena.dupeSentinel(u16, cfg.family, 0);
    if (cfg.caption_font) |*font| font.family = try arena.dupeSentinel(u16, font.family, 0);
    for (&cfg.variants) |*variant| {
        if (variant.*) |*font| font.family = try arena.dupeSentinel(u16, font.family, 0);
    }
    if (cfg.title) |title| cfg.title = try arena.dupeSentinel(u16, title, 0);
    if (cfg.app_id) |id| cfg.app_id = try arena.dupeSentinel(u16, id, 0);
    const notify = @import("notify.zig");
    if (cfg.notification_command) |args| cfg.notification_command = try notify.cloneTemplate(arena, args);
    cfg.notification_action = try notify.cloneTemplate(arena, cfg.notification_action);
    cfg.notification_close = try notify.cloneTemplate(arena, cfg.notification_close);
    cfg.shell = try arena.dupe(u8, cfg.shell);
    cfg.url_letters = try arena.dupe(u16, cfg.url_letters);
    if (cfg.url_regex) |pattern| cfg.url_regex = try arena.dupeSentinel(u8, pattern, 0);
    if (cfg.url_launch) |launch| cfg.url_launch = try arena.dupe(u8, launch);
    cfg.word_breaks = try arena.dupe(u32, cfg.word_breaks);
    cfg.indicator_format = try arena.dupe(u16, cfg.indicator_format);
    if (cfg.bell_command) |command| cfg.bell_command = try arena.dupe(u8, command);
    return .{ .settings = cfg };
}

fn string(value: t.toml_datum_t) ![]const u8 {
    if (value.type != t.TOML_STRING or value.u.str.len < 0) return error.ExpectedString;
    if (value.u.str.len == 0) return "";
    const bytes = value.u.str.ptr[0..@intCast(value.u.str.len)];
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidString;
    return bytes;
}

const Decorations = enum { server, client, none };

pub fn frameColors(cfg: *const Config) [3]u32 {
    var result: [3]u32 = undefined;
    for ([_]?Rgb{ cfg.caption_color, cfg.caption_text, cfg.border_color }, &result) |color, *ref| {
        // Windows COLORREF uses 0x00BBGGRR. DWMWA_COLOR_DEFAULT restores system colors.
        ref.* = if (color) |rgb_value| @as(u32, rgb_value.r) | (@as(u32, rgb_value.g) << 8) | (@as(u32, rgb_value.b) << 16) else 0xffffffff;
    }
    return result;
}

test "native frame colors and caption double click" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = Config{};
    try std.testing.expect(defaults.double_click_maximize);
    try std.testing.expect(defaults.decorations == .server and !defaults.hide_when_maximized);
    const client = try parse(a, "[csd]\npreferred='client'\nhide-when-maximized=true");
    try std.testing.expect(client.decorations == .client and client.hide_when_maximized);
    const bordered = try parse(a, "[csd]\nborder-width=3");
    try std.testing.expectEqual(3, bordered.border_width);
    try std.testing.expect(!defaults.sameFonts(&bordered));
    try std.testing.expectError(error.InvalidBorderWidth, parse(a, "[csd]\nborder-width=1.5"));
    try std.testing.expectError(error.InvalidBorderWidth, parse(a, "[csd]\nborder-width=-1"));
    try std.testing.expectError(error.InvalidBorderWidth, parse(a, "[csd]\nborder-width=32768"));
    try std.testing.expectError(error.InvalidType, parse(a, "[csd]\nborder-width='1'"));
    const caption = try parse(a, "[csd]\nsize=0\nbutton-width=21\nbutton-close-color='fe2345'");
    try std.testing.expect(caption.customCaption());
    try std.testing.expectEqual(21, caption.button_width.?);
    try std.testing.expectEqual(254, caption.button_colors[2].?.r);
    try std.testing.expectError(error.InvalidCaptionSize, parse(a, "[csd]\nsize=-1"));
    try std.testing.expectError(error.InvalidCaptionSize, parse(a, "[csd]\nbutton-width=2.5"));
    try std.testing.expectError(error.InvalidColor, parse(a, "[csd]\nbutton-minimize-color='xxx'"));
    const title = try parse(a, "[csd]\nfont='Missing:size=20, Segoe UI:pixelsize=60:weight=bold'");
    try std.testing.expect(title.customCaption());
    try std.testing.expect(title.caption_font.?.size == null);
    try std.testing.expect(title.caption_font.?.overrides[0].?.size == null);
    const equivalent = try parse(a, "[csd]\nfont='Missing:pixelsize=12, Segoe UI:size=10:weight=bold'");
    try std.testing.expect(title.sameFonts(&equivalent));
    const changed = try parse(a, "[csd]\nfont='Missing:pixelsize=12, Segoe UI:size=10:weight=regular'");
    try std.testing.expect(!title.sameFonts(&changed));
    try std.testing.expectError(error.InvalidFont, parse(a, "[csd]\nfont='Consolas,,Segoe UI'"));
    try std.testing.expectError(error.InvalidDecorations, parse(a, "[csd]\npreferred='other'"));
    try std.testing.expectError(error.InvalidType, parse(a, "[csd]\nhide-when-maximized='yes'"));
    try std.testing.expectEqual([_]u32{ 0xffffffff, 0xffffffff, 0xffffffff }, defaults.frameColors());
    const cfg = try parse(a, "[csd]\ncolor='123456'\nbutton-color='abcdef'\nborder-color='112233'\ndouble-click-to-maximize=false");
    try std.testing.expect(!cfg.double_click_maximize);
    try std.testing.expectEqual([_]u32{ 0x563412, 0xefcdab, 0x332211 }, cfg.frameColors());
    try std.testing.expectError(error.InvalidColor, parse(a, "[csd]\ncolor='ffffff00'"));
    try std.testing.expectError(error.InvalidType, parse(a, "[csd]\ndouble-click-to-maximize=0"));
}

fn rgb(bytes: []const u8) !Rgb {
    if (bytes.len != 6) return error.InvalidColor;
    for (bytes) |ch| if (!std.ascii.isHex(ch)) return error.InvalidColor;
    const n = try std.fmt.parseInt(u24, bytes, 16);
    return .{ .r = @truncate(n >> 16), .g = @truncate(n >> 8), .b = @truncate(n) };
}

fn colorIndex(key: []const u8) !u8 {
    inline for (.{ "regular", "bright" }, 0..) |prefix, group| {
        if (key.len == prefix.len + 1 and std.mem.startsWith(u8, key, prefix)) {
            const digit = key[prefix.len];
            if (digit < '0' or digit > '7') return error.InvalidColorIndex;
            return @intCast(group * 8 + (digit - '0'));
        }
    }
    if (key.len == 0) return error.UnknownSetting;
    for (key) |digit| if (!std.ascii.isDigit(digit)) return error.UnknownSetting;
    return std.fmt.parseInt(u8, key, 10) catch error.InvalidColorIndex;
}

fn field(table: t.toml_datum_t, i: usize) []const u8 {
    return table.u.tab.key[i][0..@intCast(table.u.tab.len[i])];
}

const eq = std.mem.eql;
pub const max_config_files = 128;
const Loader = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    stack: [16][]const u8 = undefined,
    depth: usize = 0,
    remaining: usize = 8 * 1024 * 1024,
    files: usize = 0,

    fn file(self: *Loader, cfg: *Config, path: []const u8) anyerror!void {
        if (self.depth == self.stack.len) return error.IncludeDepthExceeded;
        if (self.files == max_config_files) return error.TooManyConfigFiles;
        self.files += 1;
        const cwd = std.Io.Dir.cwd();
        const canonical = try cwd.realPathFileAlloc(self.io, path, self.arena);
        for (self.stack[0..self.depth]) |active| if (std.ascii.eqlIgnoreCase(active, canonical)) return error.IncludeCycle;
        self.stack[self.depth] = canonical;
        self.depth += 1;
        defer self.depth -= 1;
        const bytes = try cwd.readFileAlloc(self.io, canonical, self.arena, .limited(@min(self.remaining, 1024 * 1024)));
        self.remaining -= bytes.len;
        try parseInto(self, cfg, bytes);
    }

    fn include(self: *Loader, cfg: *Config, path: []const u8) !void {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidIncludePath;
        const expanded = if (std.mem.startsWith(u8, path, "~/") or std.mem.startsWith(u8, path, "~\\")) blk: {
            const home = try @import("user_paths").homeDir(self.arena) orelse return error.InvalidIncludePath;
            break :blk try std.fs.path.join(self.arena, &.{ home, path[2..] });
        } else path;
        if (!std.fs.path.isAbsolute(expanded) or (std.fs.path.isSep(expanded[0]) and (expanded.len < 2 or !std.fs.path.isSep(expanded[1])))) return error.InvalidIncludePath;
        try self.file(cfg, expanded);
    }
};

pub fn includeFiles(self: *Config, io: std.Io, arena: std.mem.Allocator, paths: []const []const u8) !void {
    // A script may catch a failed import and continue editing the candidate.
    var next = self.*;
    if (self.environment) |env| next.environment = try env.clone(arena);
    next.bindings.text = try self.bindings.text.clone(arena);
    next.rules.list = try self.rules.list.clone(arena);
    var loader = Loader{ .io = io, .arena = arena };
    for (paths) |path| try loader.include(&next, path);
    self.* = next;
}

test "app-id uses the Windows UTF-16 limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = try a.alloc(u8, 256);
    for (0..64) |i| @memcpy(id[i * 4 ..][0..4], "🦀");
    var cfg = Config{};
    try std.testing.expect(cfg.app_id == null);
    try set(&cfg, a, "main", "app-id", .{ .str = id });
    try std.testing.expectEqual(128, cfg.app_id.?.len);
    try std.testing.expectError(error.InvalidAppId, set(&cfg, a, "main", "app-id", .{ .str = try std.mem.concat(a, u8, &.{ id, "x" }) }));
    try std.testing.expectError(error.InvalidAppId, parse(a, "[main]\napp-id='two words'"));
    try std.testing.expectError(error.ExpectedString, parse(a, "[main]\napp-id=42"));
}

fn parse(arena: std.mem.Allocator, input: []const u8) !Config {
    var cfg = Config{};
    var loader = Loader{ .arena = arena, .io = std.testing.io };
    try parseInto(&loader, &cfg, input);
    return cfg;
}

fn parseInto(loader: *Loader, cfg: *Config, input: []const u8) !void {
    const arena = loader.arena;
    const bytes = if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) input[3..] else input;
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null)
        return error.InvalidEncoding;
    const result = t.toml_parse(bytes.ptr, @intCast(bytes.len));
    defer t.toml_free(result);
    if (!result.ok) return error.InvalidToml;
    const root = result.toptab;
    const main_table = t.toml_get(root, "main");
    if (main_table.type == t.TOML_TABLE) {
        for (0..@intCast(main_table.u.tab.size)) |i| {
            if (!eq(u8, field(main_table, i), "include")) continue;
            const imports = main_table.u.tab.value[i];
            if (imports.type == t.TOML_ARRAY) {
                for (try strings(arena, imports, .paths)) |path| try loader.include(cfg, path);
            } else try loader.include(cfg, try string(imports));
        }
    }
    var size_seen = false;
    for (0..@intCast(root.u.tab.size)) |i| {
        const section = field(root, i);
        const table = root.u.tab.value[i];
        if (table.type != t.TOML_TABLE) return error.ExpectedSection;
        const main = eq(u8, section, "main");
        const colors = isColors(section);
        const scrollback = eq(u8, section, "scrollback");
        if (!std.mem.startsWith(u8, section, "regex:") and !eq(u8, section, "environment") and !eq(u8, section, "tui") and !eq(u8, section, "security") and !eq(u8, section, "mouse") and !eq(u8, section, "csd") and !eq(u8, section, "touch") and !eq(u8, section, "tweak") and !main and !colors and !scrollback and !eq(u8, section, "key-bindings") and !eq(u8, section, "text-bindings") and !eq(u8, section, "url-bindings") and !eq(u8, section, "search-bindings") and !eq(u8, section, "mouse-bindings") and !eq(u8, section, "cursor") and !eq(u8, section, "url") and !eq(u8, section, "bell") and !eq(u8, section, "desktop-notifications")) return error.UnknownSection;
        for (0..@intCast(table.u.tab.size)) |j| {
            const key = field(table, j);
            if (main and eq(u8, key, "include")) continue;
            const value = table.u.tab.value[j];
            if (value.type == t.TOML_ARRAY) {
                try cfg.setTargets(arena, section, key, try strings(arena, value, .targets));
                continue;
            }
            const setting: Value = switch (value.type) {
                t.TOML_STRING => .{ .str = try string(value) },
                t.TOML_INT64 => .{ .number = @floatFromInt(value.u.int64) },
                t.TOML_FP64 => .{ .number = value.u.fp64 },
                t.TOML_BOOLEAN => .{ .boolean = value.u.boolean },
                else => return error.InvalidType,
            };
            if (main and (eq(u8, key, "initial-window-size-chars") or eq(u8, key, "initial-window-size-pixels"))) {
                if (size_seen) return error.ConflictingWindowSizes;
                size_seen = true;
            }
            if (eq(u8, section, "tui")) {
                const raw = try setting.text();
                if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidTuiPath;
                if (loader.depth == 0) return error.InvalidTuiPath;
                const base = std.fs.path.dirname(loader.stack[loader.depth - 1]) orelse return error.InvalidTuiPath;
                const absolute = try std.fs.path.resolveAlloc(arena, &.{ base, raw });
                inline for (@typeInfo(@TypeOf(cfg.tui)).@"struct".field_names) |f| {
                    if (eq(u8, key, f)) {
                        @field(cfg.tui, f) = absolute;
                        break;
                    }
                } else return error.UnknownSetting;
                continue;
            }
            try cfg.set(arena, section, key, setting);
        }
    }
}

test "light and dark settings are independent and legacy colors configure dark" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a,
        \\[main]
        \\initial-color-theme='light'
        \\[colors]
        \\background='001122'
        \\[colors-dark]
        \\regular1='ff0000'
        \\[colors-light]
        \\regular1='007700'
        \\[key-bindings]
        \\color-theme-toggle='F8'
        \\quit='F9'
        \\noop='F10'
    );
    try cfg.bindings.validate();
    try std.testing.expect(cfg.theme == .light and cfg.activeColors().background.?.b == 255);
    try std.testing.expectEqual(0x77, cfg.activeColors().palette[1].?.g);
    cfg.theme = .dark;
    try std.testing.expectEqual(0x22, cfg.activeColors().background.?.b);
    try std.testing.expectEqual(255, cfg.activeColors().palette[1].?.r);
    try std.testing.expectError(error.InvalidColorTheme, parse(a, "[main]\ninitial-color-theme='other'"));
    try std.testing.expectError(error.InvalidColor, parse(a, "[colors-light]\nbackground='abc'"));
}

test "TOML data survives parser cleanup and invalid settings are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try parse(a, "\xef\xbb\xbf[main]\nshell='pwsh.exe'\nfont='Consolas:size=15'\n[colors]\nbackground='1234ff'\n[scrollback]\nmultiplier=1.5");
    try std.testing.expectEqualStrings("pwsh.exe", cfg.shell);
    try std.testing.expectEqual(@as(f32, 20), cfg.font_px);
    try std.testing.expectEqual(@as(u8, 255), cfg.dark.background.?.b);
    try std.testing.expectEqual(@as(f32, 1.5), cfg.multiplier);
    try std.testing.expectError(error.InvalidToml, parse(a, "[main"));
    try std.testing.expectError(error.InvalidColor, parse(a, "[colors]\nforeground='ff00g0'"));
    try std.testing.expectError(error.InvalidFont, parse(a, "[main]\nfont='a:size=nan'"));
    try std.testing.expectError(error.InvalidFont, parse(a, "[main]\nfont='Consolas, ,Arial'"));
    try std.testing.expectError(error.InvalidFont, parse(a, "[main]\nfont='a,b,c,d,e,f,g,h,i'"));
    try std.testing.expectError(error.InvalidMultiplier, parse(a, "[scrollback]\nmultiplier=inf"));
    try std.testing.expectError(error.UnknownSetting, parse(a, "[main]\nunknown=1"));
}

pub const Value = union(enum) {
    str: []const u8,
    number: f64,
    boolean: bool,

    fn text(self: Value) ![]const u8 {
        const bytes = try self.allowEmpty();
        if (bytes.len == 0) return error.ExpectedString;
        return bytes;
    }

    fn allowEmpty(self: Value) ![]const u8 {
        const bytes = switch (self) {
            .str => |s| s,
            else => return error.ExpectedString,
        };
        if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidString;
        return bytes;
    }
};

extern fn u_charType(cp: i32) i8;
extern fn u_hasBinaryProperty(cp: i32, property: i32) i8;

pub fn labelUnit(cp: u21) ?u16 {
    if (cp < 128) return if (cp > 32 and cp < 127) std.ascii.toUpper(@intCast(cp)) else null;
    if (cp > 0xffff) return null;
    // ICU UCharCategory: exclude marks, separators, controls, formats,
    // private-use and surrogate code points. Labels are single visible keys.
    switch (u_charType(cp)) {
        0, 6...8, 12...18 => return null,
        else => {},
    }
    const extended_pictographic = 64;
    if (u_hasBinaryProperty(cp, extended_pictographic) != 0) return null;
    return @intCast(cp);
}

pub fn set(cfg: *Config, arena: std.mem.Allocator, section: []const u8, key: []const u8, value: Value) !void {
    const main = eq(u8, section, "main");
    const term = main and eq(u8, key, "term");
    if (term or eq(u8, section, "environment")) {
        const name = if (term) "TERM" else key;
        if (!std.process.Environ.Map.validateKeyForPut(name) or name[0] == '=' or (!term and std.ascii.eqlIgnoreCase(name, "TERM"))) return error.InvalidEnvironmentName;
        const content = if (term) try value.text() else try value.allowEmpty();
        if (cfg.environment == null) cfg.environment = .init(arena);
        try cfg.environment.?.put(name, content);
        return;
    }
    const colors = isColors(section);
    const target = if (eq(u8, section, "colors-light")) &cfg.light else &cfg.dark;
    if (main and eq(u8, key, "bold-text-in-bright")) {
        cfg.bold_bright = switch (value) {
            .boolean => |enabled| if (enabled) .blend else .off,
            else => if (eq(u8, try value.text(), "palette-based")) .palette else return error.InvalidBoldBrightness,
        };
        return;
    }
    if ((main and eq(u8, key, "box-drawings-uses-font-glyphs")) or (eq(u8, section, "tweak") and eq(u8, key, "box-drawing-solid-shades"))) {
        if (value != .boolean) return error.InvalidType;
        if (main) cfg.box_font = value.boolean else cfg.box_solid = value.boolean;
        return;
    }
    if (eq(u8, section, "tweak")) {
        if (eq(u8, key, "damage-whole-window")) {
            if (value != .boolean) return error.InvalidType;
            cfg.damage_whole_window = value.boolean;
            return;
        }
        if (eq(u8, key, "grapheme-width-method")) {
            cfg.grapheme_width_method = std.meta.stringToEnum(@TypeOf(cfg.grapheme_width_method), try value.text()) orelse return error.InvalidGraphemeWidth;
            return;
        }
        if (eq(u8, key, "font-monospace-warn")) {
            if (value != .boolean) return error.InvalidType;
            cfg.font_monospace_warn = value.boolean;
            return;
        }
        if (eq(u8, key, "delayed-render-lower") or eq(u8, key, "delayed-render-upper")) {
            if (value != .number) return error.InvalidType;
            const ns = value.number;
            if (!std.math.isFinite(ns) or ns < 0 or ns > 16_666_666 or @trunc(ns) != ns) return error.InvalidRenderDelay;
            if (eq(u8, key, "delayed-render-lower")) cfg.render_lower_ns = @intFromFloat(ns) else cfg.render_upper_ns = @intFromFloat(ns);
            return;
        }
        if (eq(u8, key, "scaling-filter")) {
            cfg.scaling_filter = std.meta.stringToEnum(@TypeOf(cfg.scaling_filter), try value.text()) orelse return error.InvalidScalingFilter;
            return;
        }
        if (eq(u8, key, "surface-bit-depth")) {
            cfg.surface_bit_depth = std.meta.stringToEnum(@TypeOf(cfg.surface_bit_depth), try value.text()) orelse return error.InvalidSurfaceBitDepth;
            return;
        }
        if (eq(u8, key, "render-timer")) {
            cfg.render_timer = std.meta.stringToEnum(@TypeOf(cfg.render_timer), try value.text()) orelse return error.InvalidRenderTimer;
            return;
        }
        if (eq(u8, key, "sixel")) {
            if (value != .boolean) return error.InvalidType;
            cfg.sixel = value.boolean;
            return;
        }
        if (eq(u8, key, "grapheme-shaping") or eq(u8, key, "overflowing-glyphs")) {
            if (value != .boolean) return error.InvalidType;
            if (eq(u8, key, "grapheme-shaping")) cfg.grapheme_shaping = value.boolean else cfg.overflowing_glyphs = value.boolean;
            return;
        }
        if (eq(u8, key, "box-drawing-base-thickness")) {
            if (value != .number) return error.InvalidType;
            if (!std.math.isFinite(value.number) or value.number < 0 or value.number > std.math.floatMax(f32)) return error.InvalidThickness;
            cfg.box_thickness = @floatCast(value.number);
            return;
        }
        const slot = if (eq(u8, key, "dim-amount")) &cfg.dim_amount else if (eq(u8, key, "bold-text-in-bright-amount")) &cfg.bold_amount else return error.UnknownSetting;
        if (value != .number) return error.InvalidType;
        const amount = value.number;
        if (!std.math.isFinite(amount) or (amount != 0 and amount < 1) or amount > std.math.floatMax(f32)) return error.InvalidIntensity;
        slot.* = @floatCast(amount);
        return;
    }
    if (colors and eq(u8, key, "dim-blend-towards")) {
        target.dim_target = std.meta.stringToEnum(@TypeOf(target.dim_target), try value.text()) orelse return error.InvalidDimTarget;
        return;
    }
    if (colors and key.len == 4 and std.mem.startsWith(u8, key, "dim")) {
        if (key[3] < '0' or key[3] > '7') return error.InvalidColorIndex;
        target.dim[key[3] - '0'] = try rgb(try value.text());
        return;
    }
    if (main and eq(u8, key, "initial-color-theme")) {
        cfg.initial_theme = std.meta.stringToEnum(Theme, try value.text()) orelse return error.InvalidColorTheme;
        cfg.theme = cfg.initial_theme;
        return;
    }
    const scrollback = eq(u8, section, "scrollback");
    if (eq(u8, section, "csd")) {
        if (eq(u8, key, "font")) {
            var spec = try parseFamilies(arena, try value.text());
            spec.size = null;
            spec.pixels = false;
            for (&spec.overrides) |*item| {
                if (item.*) |*face| {
                    face.size = null;
                    face.pixels = false;
                }
            }
            cfg.caption_font = spec;
            return;
        }
        if (eq(u8, key, "size") or eq(u8, key, "button-width")) {
            if (value != .number) return error.InvalidType;
            const n = value.number;
            if (!std.math.isFinite(n) or n < 0 or n > 32767 or @trunc(n) != n) return error.InvalidCaptionSize;
            if (eq(u8, key, "size")) cfg.caption_size = @intFromFloat(n) else cfg.button_width = @intFromFloat(n);
            return;
        }
        inline for (.{ "button-minimize-color", "button-maximize-color", "button-close-color" }, 0..) |name, i| {
            if (eq(u8, key, name)) {
                cfg.button_colors[i] = try rgb(try value.text());
                return;
            }
        }
        if (eq(u8, key, "border-width")) {
            if (value != .number) return error.InvalidType;
            const width = value.number;
            if (!std.math.isFinite(width) or width < 0 or width > 32767 or @trunc(width) != width) return error.InvalidBorderWidth;
            cfg.border_width = @intFromFloat(width);
            return;
        }
        if (eq(u8, key, "preferred")) {
            cfg.decorations = std.meta.stringToEnum(Decorations, try value.text()) orelse return error.InvalidDecorations;
            return;
        }
        if (eq(u8, key, "double-click-to-maximize") or eq(u8, key, "hide-when-maximized")) {
            if (value != .boolean) return error.InvalidType;
            if (eq(u8, key, "double-click-to-maximize")) cfg.double_click_maximize = value.boolean else cfg.hide_when_maximized = value.boolean;
            return;
        }
        const slot = if (eq(u8, key, "color")) &cfg.caption_color else if (eq(u8, key, "button-color")) &cfg.caption_text else if (eq(u8, key, "border-color")) &cfg.border_color else return error.UnknownSetting;
        slot.* = try rgb(try value.text());
        return;
    }
    if (eq(u8, section, "touch")) {
        if (!eq(u8, key, "long-press-delay")) return error.UnknownSetting;
        if (value != .number) return error.InvalidType;
        const ms = value.number;
        if (!std.math.isFinite(ms) or ms < 0 or ms > 0xffffffff or @trunc(ms) != ms) return error.InvalidTouchDelay;
        cfg.long_press_delay = @intFromFloat(ms);
        return;
    }
    if (eq(u8, section, "mouse")) {
        const option = if (eq(u8, key, "hide-when-typing")) &cfg.hide_when_typing else if (eq(u8, key, "alternate-scroll-mode")) &cfg.alternate_scroll_mode else return error.UnknownSetting;
        if (value != .boolean) return error.InvalidType;
        option.* = value.boolean;
        return;
    }
    if (eq(u8, section, "security")) {
        if (!eq(u8, key, "osc52")) return error.UnknownSetting;
        cfg.osc52 = std.meta.stringToEnum(@TypeOf(cfg.osc52), try value.text()) orelse return error.InvalidClipboardPolicy;
        return;
    }
    if (eq(u8, section, "key-bindings")) return cfg.bindings.set(arena, key, try value.text());
    if (std.mem.startsWith(u8, section, "regex:")) return cfg.rules.set(arena, section[6..], key, try value.text());
    if (main and eq(u8, key, "gamma-correct-blending")) {
        if (value != .boolean) return error.InvalidType;
        cfg.gamma_correct = value.boolean;
        return;
    }
    if (main and eq(u8, key, "uppercase-regex-insert")) {
        if (value != .boolean) return error.InvalidType;
        cfg.uppercase_insert = value.boolean;
        return;
    }
    if (eq(u8, section, "text-bindings")) return cfg.bindings.setText(arena, key, try value.text());
    if (eq(u8, section, "mouse-bindings")) return cfg.mouse_bindings.set(arena, key, try value.text());
    if (eq(u8, section, "search-bindings")) return cfg.search_bindings.set(arena, key, try value.text());
    if (eq(u8, section, "url-bindings")) return cfg.url_bindings.set(arena, key, try value.text());
    if (eq(u8, section, "bell")) {
        if (eq(u8, key, "command")) {
            cfg.bell_command = try arena.dupe(u8, try value.text());
            return;
        }
        if (value != .boolean) return error.InvalidType;
        const setting = if (eq(u8, key, "system"))
            &cfg.bell_system
        else if (eq(u8, key, "urgent"))
            &cfg.bell_urgent
        else if (eq(u8, key, "visual"))
            &cfg.bell_visual
        else if (eq(u8, key, "notify"))
            &cfg.bell_notify
        else if (eq(u8, key, "command-focused"))
            &cfg.bell_command_focused
        else
            return error.UnknownSetting;
        setting.* = value.boolean;
    } else if (eq(u8, section, "desktop-notifications")) {
        const notify = @import("notify.zig");
        if (eq(u8, key, "command")) {
            cfg.notification_command = try notify.parse(arena, try value.text(), .command);
            return;
        }
        if (eq(u8, key, "command-action-argument")) {
            cfg.notification_action = try notify.parse(arena, try value.text(), .action);
            return;
        }
        if (eq(u8, key, "close")) {
            cfg.notification_close = try notify.parse(arena, try value.text(), .close);
            return;
        }
        if (value != .boolean) return error.InvalidType;
        if (eq(u8, key, "inhibit-when-focused")) {
            cfg.inhibit_focused = value.boolean;
        } else if (eq(u8, key, "enabled")) {
            cfg.notifications = value.boolean;
        } else return error.UnknownSetting;
    } else if (eq(u8, section, "url")) {
        if (eq(u8, key, "launch")) {
            const template = try value.text();
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            _ = try @import("regex.zig").urlCommand(scratch.allocator(), template, "https://a");
            cfg.url_launch = try arena.dupe(u8, template);
        } else if (eq(u8, key, "regex")) {
            const pattern = try arena.dupeSentinel(u8, try value.text(), 0);
            var engine = try @import("regex.zig").Engine.init(pattern);
            engine.deinit();
            cfg.url_regex = pattern;
        } else if (eq(u8, key, "label-letters")) {
            const text = try value.text();
            var letters: [36]u16 = undefined;
            var count: usize = 0;
            const view = std.unicode.Utf8View.init(text) catch return error.InvalidLabelLetters;
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| {
                const unit = labelUnit(cp) orelse return error.InvalidLabelLetters;
                if (count == letters.len or std.mem.indexOfScalar(u16, letters[0..count], unit) != null) return error.InvalidLabelLetters;
                letters[count] = unit;
                count += 1;
            }
            if (count < 2) return error.InvalidLabelLetters;
            cfg.url_letters = try arena.dupe(u16, letters[0..count]);
        } else if (eq(u8, key, "style")) {
            cfg.url_style = std.meta.stringToEnum(@TypeOf(cfg.url_style), try value.text()) orelse return error.InvalidUrlStyle;
        } else if (eq(u8, key, "osc8-underline")) {
            cfg.osc8_underline = std.meta.stringToEnum(@TypeOf(cfg.osc8_underline), try value.text()) orelse return error.InvalidUrlUnderline;
        } else return error.UnknownSetting;
    } else if (eq(u8, section, "cursor")) {
        if (eq(u8, key, "style")) {
            cfg.cursor_style = std.meta.stringToEnum(@TypeOf(cfg.cursor_style), try value.text()) orelse return error.InvalidCursorStyle;
        } else if (eq(u8, key, "unfocused-style")) {
            cfg.unfocused_style = std.meta.stringToEnum(@TypeOf(cfg.unfocused_style), try value.text()) orelse return error.InvalidCursorStyle;
        } else if (eq(u8, key, "beam-thickness")) {
            cfg.beam_thickness = try Thickness.parseValue(value);
        } else if (eq(u8, key, "underline-thickness")) {
            cfg.underline_thickness = try Thickness.parseValue(value);
        } else if (eq(u8, key, "blink")) {
            if (value != .boolean) return error.InvalidType;
            cfg.cursor_blink = value.boolean;
        } else if (eq(u8, key, "blink-rate")) {
            if (value != .number) return error.InvalidType;
            const ms = value.number;
            if (!std.math.isFinite(ms) or ms < 10 or ms > 0x7fffffff or @trunc(ms) != ms) return error.InvalidBlinkRate;
            cfg.blink_rate = @intFromFloat(ms);
        } else return error.UnknownSetting;
    } else if (main and eq(u8, key, "dpi-aware")) {
        if (value != .boolean) return error.InvalidType;
        cfg.dpi_aware = value.boolean;
    } else if (main and eq(u8, key, "font-size-adjustment")) {
        cfg.font_adjustment = try FontAdjustment.parseValue(value);
    } else if (main and eq(u8, key, "workers")) {
        if (value != .number) return error.InvalidType;
        const n = value.number;
        if (!std.math.isFinite(n) or n < 0 or n > std.math.maxInt(u32) or @trunc(n) != n) return error.InvalidWorkers;
        cfg.workers = @intFromFloat(n);
    } else if (main and eq(u8, key, "resize-delay-ms")) {
        if (value != .number) return error.InvalidType;
        const ms = value.number;
        if (!std.math.isFinite(ms) or ms < 0 or ms > 0x7fffffff or @trunc(ms) != ms) return error.InvalidResizeDelay;
        cfg.resize_delay_ms = @intFromFloat(ms);
    } else if (main and (eq(u8, key, "resize-by-cells") or eq(u8, key, "resize-keep-grid"))) {
        if (value != .boolean) return error.InvalidType;
        if (eq(u8, key, "resize-by-cells")) cfg.resize_by_cells = value.boolean else cfg.resize_keep_grid = value.boolean;
    } else if (main and eq(u8, key, "initial-window-mode")) {
        cfg.initial_mode = std.meta.stringToEnum(WindowMode, try value.text()) orelse return error.InvalidWindowMode;
    } else if (main and (eq(u8, key, "initial-window-size-chars") or eq(u8, key, "initial-window-size-pixels"))) {
        cfg.initial_size = try WindowSize.fromString(try value.text(), eq(u8, key, "initial-window-size-pixels"));
    } else if (main and eq(u8, key, "working-directory")) {
        const path = try value.text();
        // A callback can start a process before callbackUpdate validates settings.
        cfg.working_directory = if (cfg.client_directory != null and path.len != 0)
            try std.fs.path.resolveAlloc(arena, &.{ cfg.client_directory.?, path })
        else
            try arena.dupe(u8, path);
    } else if (main and eq(u8, key, "app-id")) {
        const id = try @import("vt").Terminal.parseAppId(try value.text());
        cfg.app_id = try arena.dupeSentinel(u16, std.mem.sliceTo(&id, 0), 0);
    } else if (main and eq(u8, key, "title")) {
        cfg.title = try std.unicode.utf8ToUtf16LeAllocZ(arena, try value.text());
    } else if (main and eq(u8, key, "selection-target")) {
        cfg.selection_target = std.meta.stringToEnum(SelectionTarget, try value.text()) orelse return error.InvalidSelectionTarget;
    } else if (main and eq(u8, key, "word-delimiters")) {
        const text = try value.allowEmpty();
        const spaces = @import("vt").Terminal.whitespace;
        const points = try arena.alloc(u32, spaces.len + try std.unicode.utf8CountCodepoints(text));
        @memcpy(points[0..spaces.len], &spaces);
        var it = (try std.unicode.Utf8View.init(text)).iterator();
        for (points[spaces.len..]) |*point| point.* = it.nextCodepoint().?;
        cfg.word_breaks = points;
    } else if (main and eq(u8, key, "locked-title")) {
        if (value != .boolean) return error.InvalidType;
        cfg.locked_title = value.boolean;
    } else if (main and eq(u8, key, "login-shell")) {
        if (value != .boolean) return error.InvalidType;
        cfg.login_shell = value.boolean;
    } else if (main and eq(u8, key, "shell")) {
        cfg.shell = try arena.dupe(u8, try value.text());
    } else if (main and eq(u8, key, "pad")) {
        cfg.layout.pad = try Padding.parse(try value.text());
    } else if (main and eq(u8, key, "line-height")) {
        cfg.layout.line_height = try Length.parseValue(value);
    } else if (main and eq(u8, key, "letter-spacing")) {
        cfg.layout.spacing = try Length.parseSigned(value);
    } else if (main and eq(u8, key, "horizontal-letter-offset")) {
        cfg.layout.x = try Length.parseSigned(value);
    } else if (main and eq(u8, key, "vertical-letter-offset")) {
        cfg.layout.y = try Length.parseSigned(value);
    } else if (main and eq(u8, key, "underline-offset")) {
        cfg.layout.underline_offset = try Length.parseSigned(value);
    } else if (main and eq(u8, key, "underline-thickness")) {
        cfg.layout.underline = try Length.parseValue(value);
    } else if (main and eq(u8, key, "strikeout-thickness")) {
        cfg.layout.strike = try Length.parseValue(value);
    } else if (main and (eq(u8, key, "font") or eq(u8, key, "font-bold") or eq(u8, key, "font-italic") or eq(u8, key, "font-bold-italic"))) {
        const regular = eq(u8, key, "font");
        const spec = try parseFamilies(arena, try value.text());
        if (regular) {
            cfg.font_style = spec.style;
            cfg.font_overrides = spec.overrides;
            cfg.family = spec.family;
            if (spec.size) |size| {
                cfg.font_px = size;
                cfg.font_pixels = spec.pixels;
            }
        } else {
            const index: usize = if (eq(u8, key, "font-bold")) 0 else if (eq(u8, key, "font-italic")) 1 else 2;
            cfg.variants[index] = spec;
        }
    } else if (colors and eq(u8, key, "flash")) {
        target.flash = try rgb(try value.text());
    } else if (colors and eq(u8, key, "blur")) {
        if (value != .boolean) return error.InvalidType;
        target.blur = value.boolean;
    } else if (colors and eq(u8, key, "alpha-mode")) {
        target.alpha_mode = std.meta.stringToEnum(@TypeOf(target.alpha_mode), try value.text()) orelse return error.InvalidAlphaMode;
    } else if (colors and (eq(u8, key, "flash-alpha") or eq(u8, key, "alpha"))) {
        if (value != .number) return error.InvalidType;
        if (!std.math.isFinite(value.number) or value.number < 0 or value.number > 1) return error.InvalidAlpha;
        if (eq(u8, key, "alpha")) target.alpha = @floatCast(value.number) else target.flash_alpha = @floatCast(value.number);
    } else if (colors and std.mem.startsWith(u8, key, "sixel")) {
        const index = std.fmt.parseInt(u4, key[5..], 10) catch return error.InvalidColor;
        const v = try rgb(try value.text());
        target.sixel[index] = (@as(u32, v.r) << 16) | (@as(u32, v.g) << 8) | v.b;
    } else if (colors and eq(u8, key, "urls")) {
        target.url_color = try rgb(try value.text());
    } else if (colors and eq(u8, key, "foreground")) {
        target.foreground = try rgb(try value.text());
    } else if (colors and eq(u8, key, "background")) {
        target.background = try rgb(try value.text());
    } else if (colors and eq(u8, key, "selection-foreground")) {
        target.selection_fg = try rgb(try value.text());
    } else if (colors and eq(u8, key, "selection-background")) {
        target.selection_bg = try rgb(try value.text());
    } else if (colors) {
        const slot = if (eq(u8, key, "cursor")) &target.cursor_colors else if (eq(u8, key, "jump-labels")) &target.jump_colors else if (eq(u8, key, "scrollback-indicator")) &target.indicator_colors else if (eq(u8, key, "search-box-match")) &target.search_match else if (eq(u8, key, "search-box-no-match")) &target.search_miss else {
            const index = try colorIndex(key);
            target.palette[index] = try rgb(try value.text());
            return;
        };
        var pair = std.mem.tokenizeAny(u8, try value.text(), " \t");
        const fg = try rgb(pair.next() orelse return error.InvalidColor);
        const bg = try rgb(pair.next() orelse return error.InvalidColor);
        if (pair.next() != null) return error.InvalidColor;
        slot.* = .{ fg, bg };
    } else if (scrollback and eq(u8, key, "indicator-position")) {
        cfg.indicator_position = std.meta.stringToEnum(IndicatorPosition, try value.text()) orelse return error.InvalidIndicatorPosition;
    } else if (scrollback and eq(u8, key, "indicator-format")) {
        const format = try value.allowEmpty();
        for (format) |ch| if (ch < 32 or ch == 127) return error.InvalidIndicatorFormat;
        cfg.indicator_format = try std.unicode.utf8ToUtf16LeAlloc(arena, format);
    } else if (scrollback and eq(u8, key, "lines")) {
        if (value != .number) return error.InvalidScrollbackLines;
        const n = value.number;
        if (!std.math.isFinite(n) or n < 0 or n > std.math.maxInt(u32) or @trunc(n) != n)
            return error.InvalidScrollbackLines;
        cfg.scrollback_lines = @intFromFloat(n);
    } else if (scrollback and eq(u8, key, "multiplier")) {
        const n = switch (value) {
            .number => |n| n,
            else => return error.InvalidMultiplier,
        };
        if (!std.math.isFinite(n) or n < 0 or n > 1000) return error.InvalidMultiplier;
        cfg.multiplier = @floatCast(n);
    } else return error.UnknownSetting;
}

test "text bindings decode literal UTF-8 and arbitrary bytes before validating shortcuts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a,
        \\[text-bindings]
        \\'中文\x00\x1b[A\xFF' = 'F7 Alt+K'
        \\'\x03' = 'Control+Shift+C'
    );
    try std.testing.expectError(error.DuplicateBinding, cfg.bindings.validate());
    try cfg.bindings.set(a, "clipboard-copy", "none");
    try cfg.bindings.validate();
    for ([_][]const u8{ "F7", "Alt+K" }) |key| {
        const chord = try @import("bindings.zig").Chord.parse(key);
        try std.testing.expectEqualStrings("中文\x00\x1b[A\xff", cfg.bindings.textFor(chord).?);
    }
    try cfg.bindings.setText(a, "abc", "F7");
    try std.testing.expectError(error.DuplicateBinding, cfg.bindings.validate());
    try cfg.bindings.setText(a, "abc", "none");
    try cfg.bindings.validate();
    for ([_][]const u8{ "", "\\x", "\\x0", "\\x+1", "\\xzz" }) |bad| try std.testing.expectError(error.InvalidTextBinding, cfg.bindings.setText(a, bad, "F9"));
}

test "named regex bindings resolve after the tables have loaded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a,
        \\[key-bindings]
        \\regex-launch='[hashes] F8'
        \\[mouse-bindings]
        \\regex-copy='[hashes] Alt+BTN_LEFT'
        \\['regex:hashes']
        \\regex='([0-9a-f]{7,40})'
    );
    try std.testing.expectError(error.InvalidCommand, cfg.validate(std.testing.io, a));
    try cfg.rules.set(a, "hashes", "launch", "tool.exe ${match}");
    try cfg.validate(std.testing.io, a);
    try cfg.bindings.set(a, "regex-launch", "[missing] F8");
    try std.testing.expectError(error.UnknownRegex, cfg.validate(std.testing.io, a));
}

test "environment preserves empty values, embedded equals and explicit TERM" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a, "[main]\nterm='xterm-256color'\n[environment]\nVAR='中文=1'\nEMPTY=''");
    try std.testing.expectEqualStrings("中文=1", cfg.environment.?.get("var").?);
    try std.testing.expectEqualStrings("", cfg.environment.?.get("empty").?);
    try std.testing.expectEqualStrings("xterm-256color", cfg.environment.?.get("term").?);
    for ([_][]const u8{ "", "tErM", "a=b", "=C:", "a\x00b" }) |bad| try std.testing.expectError(error.InvalidEnvironmentName, cfg.set(a, "environment", bad, .{ .str = "value" }));
    try std.testing.expectError(error.InvalidString, cfg.set(a, "environment", "bad", .{ .str = "bad\x00value" }));
}

test "URL shortcuts and search overrides are independent of normal keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a, "[url-bindings]\ncancel='F9'\ntoggle-url-visible='F9'\n[search-bindings]\nprimary-paste='none'\nscrollback-up-half-page='F9'");
    try std.testing.expectError(error.DuplicateBinding, cfg.url_bindings.validate());
    try cfg.url_bindings.set(a, "cancel", "Escape");
    try cfg.url_bindings.validate();
    try cfg.search_bindings.validate();
    try std.testing.expect(cfg.url_bindings.lookup(.{ .vk = 0x78 }) == .@"toggle-url-visible");
    try std.testing.expect(cfg.search_bindings.lookup(.{ .vk = 0x78 }) == .@"scrollback-up-half-page");
    try std.testing.expect(cfg.search_bindings.lookup(.{ .vk = 'Y', .ctrl = true }) == .@"clipboard-paste");
    try std.testing.expect(cfg.search_bindings.replaces(.@"primary-paste"));
    try std.testing.expect(!cfg.search_bindings.replaces(.@"unicode-input"));
}

test "search shortcuts are scoped and validate after overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a, "[key-bindings]\nmaximize='F9'\n[search-bindings]\ncursor-left='F9'\ncommit='F9'");
    try std.testing.expectError(error.DuplicateBinding, cfg.search_bindings.validate());
    try cfg.search_bindings.set(a, "commit", "none");
    try cfg.search_bindings.validate();
    try std.testing.expect(cfg.search_bindings.lookup(.{ .vk = 0x78 }) == .@"cursor-left");
    try std.testing.expect(cfg.search_bindings.lookup(.{ .vk = 13 }) == null);
    try std.testing.expect(cfg.bindings.lookup(0x78, false, false, false) == .maximize);
}

test "mouse keys and pipe commands stay independent of keyboard bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try parse(a,
        \\[key-bindings]
        \\pipe-selected = "[keyboard.exe] F9"
        \\[mouse-bindings]
        \\pipe-selected = "[mouse.exe] Alt+BTN_LEFT"
        \\scrollback-home = "BTN_WHEEL_LEFT"
    );
    try cfg.mouse_bindings.validate();
    try std.testing.expectEqualStrings("mouse.exe", cfg.mouse_bindings.commands.get(.@"pipe-selected").?);
    try std.testing.expectEqualStrings("keyboard.exe", cfg.bindings.commands.get(.@"pipe-selected").?);
    try std.testing.expectError(error.UnknownAction, parse(a, "[key-bindings]\nselect-row='F8'"));
}

test "cursor and jump color pairs are scoped to the active theme" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a, "[colors-dark]\ncursor='ff0000 00ff00'\n[colors-light]\njump-labels='123456 abcdef'");
    try std.testing.expectEqual(255, cfg.activeColors().cursor_colors.?[1].g);
    try std.testing.expect(cfg.activeColors().jump_colors == null);
    cfg.theme = .light;
    try std.testing.expectEqual(0xab, cfg.activeColors().jump_colors.?[1].r);
    try std.testing.expect(cfg.activeColors().cursor_colors == null);
    try std.testing.expectError(error.InvalidColor, parse(a, "[colors]\ncursor='abcdef'"));
    try std.testing.expectError(error.InvalidColor, parse(a, "[colors]\njump-labels='000000 123456 extra'"));
    const search = try parse(a, "[colors]\nsearch-box-match='102030 405060'\nsearch-box-no-match='ffffff ab2345'");
    try std.testing.expectEqual(0x50, search.dark.search_match.?[1].g);
    try std.testing.expectEqual(0xab, search.dark.search_miss.?[1].r);
    try std.testing.expectError(error.InvalidColor, parse(a, "[colors]\nsearch-box-match='abcdef'"));
}

test "zoom adjustment units and validation are shared by configuration setters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a, "[main]\nfont-size-adjustment='7.5%'");
    try std.testing.expectEqual(7.5, cfg.font_adjustment.percent);
    try cfg.set(a, "main", "font-size-adjustment", .{ .str = "3px" });
    try std.testing.expectEqual(3, cfg.font_adjustment.pixels);
    try cfg.set(a, "main", "font-size-adjustment", .{ .number = 0.75 });
    try std.testing.expectEqual(0.75, cfg.font_adjustment.points);
    for ([_][]const u8{ "0", "-1", "'0px'", "'nan%'", "'%'", "'10em'", "false" }) |bad| try std.testing.expectError(error.InvalidFontAdjustment, parse(a, try std.fmt.allocPrint(a, "[main]\nfont-size-adjustment={s}", .{bad})));
}

test "render workers default to automatic and accept nonnegative integers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try parse(a, "")).workers == null);
    try std.testing.expect(!(try parse(a, "")).damage_whole_window);
    try std.testing.expect((try parse(a, "[tweak]\ndamage-whole-window=true")).damage_whole_window);
    try std.testing.expectError(error.InvalidType, parse(a, "[tweak]\ndamage-whole-window=1"));
    try std.testing.expectEqual(0, (try parse(a, "[main]\nworkers=0")).workers.?);
    try std.testing.expectEqual(4, (try parse(a, "[main]\nworkers=4")).workers.?);
    for ([_][]const u8{ "-1", "2.5", "4294967296" }) |bad| try std.testing.expectError(error.InvalidWorkers, parse(a, try std.fmt.allocPrint(a, "[main]\nworkers={s}", .{bad})));
    try std.testing.expectError(error.InvalidType, parse(a, "[main]\nworkers=true"));
}

test "interactive resizing accepts only integer delays and boolean switches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = try parse(a, "");
    try std.testing.expect(defaults.resize_delay_ms == 100 and defaults.resize_by_cells and defaults.resize_keep_grid);
    const cfg = try parse(a, "[main]\nresize-delay-ms=0\nresize-by-cells=false\nresize-keep-grid=false");
    try std.testing.expect(cfg.resize_delay_ms == 0 and !cfg.resize_by_cells and !cfg.resize_keep_grid);
    try std.testing.expect((try parse(a, "[main]\nresize-keep-grid=true")).resize_keep_grid);
    try std.testing.expectError(error.InvalidType, parse(a, "[main]\nresize-keep-grid=1"));
    for ([_][]const u8{ "-1", "2.5", "2147483648" }) |bad| try std.testing.expectError(error.InvalidResizeDelay, parse(a, try std.fmt.allocPrint(a, "[main]\nresize-delay-ms={s}", .{bad})));
    try std.testing.expectError(error.InvalidType, parse(a, "[main]\nresize-by-cells=1"));
}

test "mouse defaults and strict boolean settings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = Config{};
    try std.testing.expect(!defaults.hide_when_typing and defaults.alternate_scroll_mode);
    try std.testing.expectEqual(400, defaults.long_press_delay);
    try std.testing.expectEqual(0, (try parse(a, "[touch]\nlong-press-delay=0")).long_press_delay);
    for ([_][]const u8{ "-1", "1.5", "4294967296" }) |bad| try std.testing.expectError(error.InvalidTouchDelay, parse(a, try std.fmt.allocPrint(a, "[touch]\nlong-press-delay={s}", .{bad})));
    const cfg = try parse(a, "[mouse]\nhide-when-typing=true\nalternate-scroll-mode=false");
    try std.testing.expect(cfg.hide_when_typing and !cfg.alternate_scroll_mode);
    try std.testing.expectError(error.InvalidType, parse(a, "[mouse]\nhide-when-typing='yes'"));
    try std.testing.expectError(error.UnknownSetting, parse(a, "[mouse]\nunknown=false"));
}

test "OSC 52 requires explicit permissions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((Config{}).osc52 == .disabled);
    try std.testing.expect((try parse(a, "[security]\nosc52='copy-enabled'")).osc52 == .@"copy-enabled");
    try std.testing.expectError(error.InvalidClipboardPolicy, parse(a, "[security]\nosc52='yes'"));
}

test "selection targets and Shift Insert respect explicit bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = Config{};
    try std.testing.expect(defaults.selection_target == .primary);
    try std.testing.expect(defaults.bindings.lookup(45, false, true, false) == .@"primary-paste");
    const custom = try parse(a, "[main]\nselection-target='both'\n[key-bindings]\nclipboard-paste='Control+Shift+v Shift+Insert'");
    try custom.bindings.validate();
    try std.testing.expect(custom.selection_target == .both);
    try std.testing.expect(custom.bindings.lookup(45, false, true, false) == .@"clipboard-paste");
    const disabled = try parse(a, "[key-bindings]\nprimary-paste='none'");
    try std.testing.expect(disabled.bindings.lookup(45, false, true, false) == null);
    try std.testing.expectError(error.InvalidSelectionTarget, parse(a, "[main]\nselection-target='invalid'"));
}

test "word separators retain whitespace with empty or Unicode punctuation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty = try parse(a, "[main]\nword-delimiters=''\n[scrollback]\nindicator-format=''");
    try std.testing.expectEqualSlices(u32, &@import("vt").Terminal.whitespace, empty.word_breaks);
    try std.testing.expectEqual(0, empty.indicator_format.len);
    const custom = try parse(a, "[main]\nword-delimiters='。🦀'");
    try std.testing.expectEqualSlices(u32, &.{ '。', '🦀' }, custom.word_breaks[empty.word_breaks.len..]);
    try std.testing.expectError(error.ExpectedString, parse(a, "[main]\nword-delimiters=false"));
}

test "history indicator validates position, single line text and color pair" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try parse(a, "[scrollback]\nindicator-position='fixed'\nindicator-format='历史'\n[colors]\nscrollback-indicator='abcdef 123456'");
    try std.testing.expect(cfg.indicator_position == .fixed and cfg.indicator_format.len == 2);
    try std.testing.expect(cfg.dark.indicator_colors.?[0].r == 0xab and cfg.dark.indicator_colors.?[1].b == 0x56);
    try std.testing.expectError(error.InvalidIndicatorPosition, parse(a, "[scrollback]\nindicator-position='middle'"));
    try std.testing.expectError(error.InvalidIndicatorFormat, parse(a, "[scrollback]\nindicator-format=\"a\\nb\""));
    try std.testing.expectError(error.InvalidColor, parse(a, "[colors]\nscrollback-indicator='abcdef'"));
    try std.testing.expectError(error.InvalidColor, parse(a, "[colors]\nscrollback-indicator='abcdef 123456 000000'"));
}

test "history capacity accepts only unsigned whole line counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(1000, (try parse(a, "")).scrollback_lines);
    try std.testing.expectEqual(0, (try parse(a, "[scrollback]\nlines=0")).scrollback_lines);
    try std.testing.expectEqual(5000, (try parse(a, "[scrollback]\nlines=5000")).scrollback_lines);
    inline for (.{ "-1", "0.5", "nan", "inf", "4294967296", "true", "'10'" }) |bad|
        try std.testing.expectError(error.InvalidScrollbackLines, parse(a, "[scrollback]\nlines=" ++ bad));
}

test "include limits apply across siblings but repeated imports are not cycles" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    var loader = Loader{ .io = io, .arena = a };
    try tmp.dir.writeFile(io, .{ .sub_path = "leaf.toml", .data = "[main]\nlocked-title=true" });
    var path: []const u8 = try tmp.dir.realPathFileAlloc(io, "leaf.toml", a);
    try loader.file(&cfg, path);
    try loader.file(&cfg, path);
    try std.testing.expect(cfg.locked_title and loader.depth == 0 and loader.files == 2);
    loader.files = 128;
    try std.testing.expectError(error.TooManyConfigFiles, loader.file(&cfg, path));
    loader.files = 0;
    for (0..16) |i| {
        const name = try std.fmt.allocPrint(a, "level-{d}.toml", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = try std.fmt.allocPrint(a, "[main]\ninclude='{s}'", .{path}) });
        path = try tmp.dir.realPathFileAlloc(io, name, a);
    }
    try std.testing.expectError(error.IncludeDepthExceeded, loader.file(&cfg, path));
    try std.testing.expectEqual(0, loader.depth);
}

test "nested TOML imports merge in order before local settings, scripts and CLI" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var rt = Runtime{};
    defer rt.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "基本 配色.toml", .data = "[main]\ninitial-window-size-chars='90x30'\n[environment]\nSOURCE='base'\n[colors]\nbackground='010203'\nforeground='abcdef'" });
    const base = try tmp.dir.realPathFileAlloc(io, "基本 配色.toml", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "one.toml", .data = try std.fmt.allocPrint(a, "[main]\ninclude='{s}'\n[colors]\nbackground='ffffff'", .{base}) });
    const one = try tmp.dir.realPathFileAlloc(io, "one.toml", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "two.toml", .data = "[environment]\nSOURCE='second'\n[colors]\nbackground='aaffee'" });
    const two = try tmp.dir.realPathFileAlloc(io, "two.toml", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "root.toml", .data = try std.fmt.allocPrint(a, "[colors]\nforeground='123456'\n[main]\ninclude=['{s}','{s}']\ninitial-window-size-pixels='700x500'", .{ one, two }) });
    const root = try tmp.dir.realPathFileAlloc(io, "root.toml", a);
    var src = Source{ .io = io, .path = root };
    const before = try src.load(a, &rt);
    try std.testing.expectEqualStrings("second", before.environment.?.get("SOURCE").?);
    try std.testing.expect(before.dark.background.?.r == 0xaa and before.dark.foreground.?.r == 0x12);
    try std.testing.expect(before.initial_size.?.unit == .pixels);
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.toml", .data = "[environment]\nSOURCE='leak'\n[colors]\nbackground='bad'" });
    const bad = try tmp.dir.realPathFileAlloc(io, "bad.toml", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "init.js", .data = try std.fmt.allocPrint(a,
        \\termole.set('main.include',String.raw`{s}`);
        \\try {{termole.set('main.include',String.raw`{s}`);}} catch(e) {{termole.set('colors.background','443322');}}
    , .{ base, bad }) });
    src.js_path = try tmp.dir.realPathFileAlloc(io, "init.js", a);
    src.initial_size = .{ .unit = .chars, .width = 44, .height = 12 };
    var after = try src.load(a, &rt);
    defer after.context.deinit();
    try std.testing.expect(after.dark.background.?.r == 0x44 and after.dark.foreground.?.r == 0xab and after.initial_size.?.width == 44);
    try std.testing.expectEqualStrings("base", after.environment.?.get("SOURCE").?);
    try tmp.dir.writeFile(io, .{ .sub_path = "one.toml", .data = try std.fmt.allocPrint(a, "[main]\ninclude='{s}'", .{root}) });
    try std.testing.expectError(error.IncludeCycle, src.load(a, &rt));
    try std.testing.expectEqualStrings("base", after.environment.?.get("SOURCE").?);
    try std.testing.expectError(error.InvalidIncludePath, parse(a, "[main]\ninclude='relative.toml'"));
    try std.testing.expectError(error.ExpectedString, parse(a, "[main]\ninclude=[42]"));
}

test "bindings validate after script overrides and preserve active keys on failed reload" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var rt = Runtime{};
    defer rt.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "[key-bindings]\nclipboard-copy='Control+Shift+v Alt+F8'\nsearch-start='none'" });
    try tmp.dir.writeFile(io, .{ .sub_path = "init.js", .data = "termole.set('key-bindings.clipboard-paste','Control+Shift+c');" });
    const src = Source{
        .io = io,
        .path = try tmp.dir.realPathFileAlloc(io, "config.toml", a),
        .js_path = try tmp.dir.realPathFileAlloc(io, "init.js", a),
    };
    const cfg = try src.load(a, &rt);
    defer cfg.context.deinit();
    try std.testing.expect(cfg.bindings.lookup('C', true, true, false) == .@"clipboard-paste");
    try std.testing.expect(cfg.bindings.lookup('R', true, true, false) == null);
    try std.testing.expect(cfg.bindings.lookup(0x77, false, false, true) == .@"clipboard-copy");
    try std.testing.expect(cfg.bindings.lookup(0x77, true, false, true) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "init.js", .data = "export const ok = true;" });
    try std.testing.expectError(error.DuplicateBinding, src.load(a, &rt));
    try std.testing.expect(cfg.bindings.lookup('V', true, true, false) == .@"clipboard-copy");
    try std.testing.expectError(error.InvalidModifier, parse(a, "[key-bindings]\nmaximize='Shift+Shift+m'"));
    try std.testing.expectError(error.InvalidModifier, parse(a, "[key-bindings]\nmaximize='Super+Mod4+m'"));
    const distinct = try parse(a, "[key-bindings]\nmaximize='Mod4+Mod1+m'\nminimize='Alt+m'");
    try distinct.bindings.validate();
    try std.testing.expect(distinct.bindings.assigned(.{ .vk = 'M', .alt = true, .super = true }) == .maximize);
    try std.testing.expect(distinct.bindings.lookup('M', false, false, true) == .minimize);
    const conflict = try parse(a, "[key-bindings]\nmaximize='Mod4+Mod1+m'\n[text-bindings]\nx='Super+Alt+m'");
    try std.testing.expectError(error.DuplicateBinding, conflict.bindings.validate());
    try std.testing.expectError(error.InvalidKey, parse(a, "[key-bindings]\nmaximize='Alt+F25'"));
    try std.testing.expectError(error.UnknownAction, parse(a, "[key-bindings]\nmissing='Alt+m'"));
}

test "initial dimensions reject ambiguous or malformed sizes and permit layered overrides" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    for ([_][]const u8{ "", "80", "0x24", "4x-1", "1x", "1x2x3", "65536x1", "1_2x3", " 1x2" }) |bad|
        try std.testing.expectError(error.InvalidWindowSize, WindowSize.fromString(bad, false));
    try std.testing.expectError(error.ConflictingWindowSizes, parse(a, "[main]\ninitial-window-size-chars='80x24'\ninitial-window-size-pixels='700x500'"));
    var cfg = try parse(a, "[main]\ninitial-window-size-chars='80x24'");
    try std.testing.expect(cfg.initial_mode == .windowed);
    try cfg.set(a, "main", "initial-window-mode", .{ .str = "fullscreen" });
    try std.testing.expect(cfg.initial_mode == .fullscreen);
    try std.testing.expectError(error.InvalidWindowMode, parse(a, "[main]\ninitial-window-mode='invalid'"));
    try std.testing.expect(cfg.initial_size.?.unit == .chars);
    var rt = Runtime{};
    defer rt.deinit();
    const ctx = try rt.evaluate(std.testing.io, a, &cfg, "termole.set('main.initial-window-size-pixels','720x400');", "init.js");
    defer ctx.deinit();
    try std.testing.expect(cfg.initial_size.?.unit == .pixels and cfg.initial_size.?.width == 720);
}

test "working directory resolves after TOML, JavaScript and CLI overrides" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var rt = Runtime{};
    defer rt.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg.toml", .data = "[main]\nworking-directory='src'" });
    try tmp.dir.writeFile(io, .{ .sub_path = "init.js", .data = "termole.set('main.working-directory','tests');" });
    var src = Source{ .io = io, .path = try tmp.dir.realPathFileAlloc(io, "cfg.toml", a) };
    const first = try src.load(a, &rt);
    defer first.context.deinit();
    try std.testing.expectEqualStrings("src", std.fs.path.basename(first.working_directory.?));
    src.js_path = try tmp.dir.realPathFileAlloc(io, "init.js", a);
    const second = try src.load(a, &rt);
    defer second.context.deinit();
    try std.testing.expectEqualStrings("tests", std.fs.path.basename(second.working_directory.?));
    try tmp.dir.createDir(io, "工作 目录", .default_dir);
    src.working_directory = try tmp.dir.realPathFileAlloc(io, "工作 目录", a);
    const third = try src.load(a, &rt);
    defer third.context.deinit();
    try std.testing.expectEqualStrings("工作 目录", std.fs.path.basename(third.working_directory.?));
    src.working_directory = src.path;
    try std.testing.expectError(error.InvalidWorkingDirectory, src.load(a, &rt));
}

test "offscreen Direct2D fontfeatures validate tags, values and reload differences" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    const input = "Consolas:fontfeatures=ss01:fontfeatures=cv01=1:fontfeatures=cv06=2:fontfeatures=ss01=0,Calibri:fontfeatures=onum";
    try cfg.set(a, "main", "font", .{ .str = input });
    const previous = cfg;
    try std.testing.expectEqual(3, cfg.font_style.feature_count);
    try std.testing.expectEqual(0, cfg.font_style.features[0].value);
    try std.testing.expectEqual(2, cfg.font_style.features[2].value);
    try std.testing.expectEqual(1, cfg.font_overrides[0].?.style.feature_count);
    try cfg.set(a, "main", "font", .{ .str = input });
    try std.testing.expect(cfg.sameFonts(&previous));
    inline for (.{ "abc", "abcd=", "abcd=-1", "abcde", "abcd=4294967296", "ab?d", "abcd=1_2" }) |bad|
        try std.testing.expectError(error.InvalidFont, cfg.set(a, "main", "font", .{ .str = "Consolas:fontfeatures=" ++ bad }));
    try std.testing.expect(cfg.sameFonts(&previous));
    try cfg.set(a, "main", "font", .{ .str = input ++ ":fontfeatures=onum=0" });
    try std.testing.expect(!cfg.sameFonts(&previous));
    var style = FaceStyle{};
    for (0..style.features.len) |i| {
        var tag = "ss00".*;
        tag[2] += @intCast(i / 10);
        tag[3] += @intCast(i % 10);
        try style.addFeature(&tag);
    }
    try style.addFeature("ss01=0");
    try std.testing.expectError(error.InvalidFont, style.addFeature("cv01"));
}

test "font pixel units survive family replacement and trigger remeasurement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a, "[main]\ndpi-aware=true\nfont='Consolas:pixelsize=16'\nfont-bold='Consolas:pixelsize=18.5:weight=bold'");
    try std.testing.expect(cfg.dpi_aware and cfg.font_pixels and cfg.variants[0].?.pixels);
    try std.testing.expectEqual(@as(f32, 18.5), cfg.variants[0].?.size.?);
    try cfg.set(a, "main", "font", .{ .str = "Courier New" });
    try std.testing.expect(cfg.font_pixels);
    const before = cfg;
    try cfg.set(a, "main", "font", .{ .str = "Courier New:size=12" });
    try std.testing.expectEqual(before.font_px, cfg.font_px);
    try std.testing.expect(!cfg.sameFonts(&before));
    try std.testing.expectError(error.InvalidType, parse(a, "[main]\ndpi-aware=1"));
    for ([_][]const u8{ "0", "nan", "129", "12:size=9", "12:pixelsize=9" }) |bad|
        try std.testing.expectError(error.InvalidFont, parse(a, try std.fmt.allocPrint(a, "[main]\nfont='Consolas:pixelsize={s}'", .{bad})));
}

test "font geometry accepts signed points and pixels and rejects invalid lengths" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = try parse(a,
        \\[main]
        \\pad = "1x2x3x4 center-when-fullscreen"
        \\line-height = 18
        \\letter-spacing = "-2px"
        \\horizontal-letter-offset = -1.5
        \\vertical-letter-offset = "3px"
        \\underline-offset = -2
        \\underline-thickness = "2px"
        \\strikeout-thickness = 1.5
    );
    try std.testing.expectEqual(Padding{ .left = 1, .top = 2, .right = 3, .bottom = 4, .mode = .fullscreen }, cfg.layout.pad);
    try std.testing.expectEqual(36, cfg.layout.line_height.?.physical(144));
    try std.testing.expectEqual(-2, cfg.layout.spacing.physical(144));
    try std.testing.expectEqual(-3, cfg.layout.x.physical(144));
    try std.testing.expectEqual(3, cfg.layout.y.physical(144));
    try std.testing.expectEqual(-4, cfg.layout.underline_offset.?.physical(144));
    try std.testing.expectEqual(2, cfg.layout.underline.?.physical(144));
    try std.testing.expectEqual(3, cfg.layout.strike.?.physical(144));
    const saved = cfg;
    inline for (.{ "line-height", "underline-thickness", "strikeout-thickness" }) |key| {
        try std.testing.expectError(error.InvalidThickness, cfg.set(a, "main", key, .{ .number = 0 }));
        try std.testing.expectError(error.InvalidThickness, cfg.set(a, "main", key, .{ .str = "-1px" }));
    }
    for ([_][]const u8{ "NaNpx", "infpx", "4pt", "32768px" }) |bad|
        try std.testing.expectError(error.InvalidThickness, cfg.set(a, "main", "letter-spacing", .{ .str = bad }));
    try std.testing.expect(cfg.sameFonts(&saved));
}

test "bell options and notification focus policy validate before replacement" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const defaults = Config{};
    try std.testing.expect(defaults.bell_system and defaults.inhibit_focused and !defaults.bell_visual);
    const cfg = try parse(a,
        \\[bell]
        \\system=false
        \\urgent=true
        \\visual=true
        \\notify=true
        \\command="cmd.exe /d /c exit 0"
        \\command-focused=true
        \\[desktop-notifications]
        \\inhibit-when-focused=false
        \\enabled=false
        \\[colors]
        \\flash="ff8800"
        \\flash-alpha=0.25
    );
    try std.testing.expect(!cfg.bell_system and cfg.bell_visual and cfg.bell_urgent and cfg.bell_notify);
    try std.testing.expect(!cfg.notifications and !cfg.inhibit_focused and cfg.bell_command_focused);
    try std.testing.expectEqualStrings("cmd.exe /d /c exit 0", cfg.bell_command.?);
    try std.testing.expect(cfg.dark.flash.g == 136 and cfg.dark.flash_alpha == 0.25);
    try std.testing.expectError(error.InvalidType, parse(a, "[bell]\nvisual='yes'"));
    try std.testing.expectError(error.UnknownSetting, parse(a, "[desktop-notifications]\nunknown=true"));
    try std.testing.expectError(error.InvalidAlpha, parse(a, "[colors]\nflash-alpha=-0.1"));
    try std.testing.expectError(error.InvalidAlpha, parse(a, "[colors]\nflash-alpha=1.01"));
}

test "URL labels launch template validates before replacing active settings" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = try parse(a, "[url]\nlaunch='browser.exe --open ${url}'");
    for ([_][]const u8{ "browser.exe", "${url} arg", "browser.exe --url=${url}", "browser.exe\n${url}", "browser.exe ${match}" }) |bad|
        try std.testing.expectError(error.InvalidCommand, cfg.set(a, "url", "launch", .{ .str = bad }));
    try std.testing.expectEqualStrings("browser.exe --open ${url}", cfg.url_launch.?);
    const long: [32767]u8 = @splat('x');
    try std.testing.expectError(error.InvalidCommand, @import("regex.zig").urlCommand(a, cfg.url_launch.?, &long));
}

test "URL labels validate BMP characters, underline policy and color" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = try parse(a, "[url]\nlabel-letters='zX'\nstyle='single'\nosc8-underline='always'\n[colors]\nurls='ff0088'");
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expectEqualSlices(u16, wide("ZX"), cfg.url_letters);
    try std.testing.expect(cfg.url_style == .single and cfg.osc8_underline == .always and cfg.dark.url_color.?.b == 136);
    try std.testing.expectError(error.ExpectedString, parse(a, "[url]\nlabel-letters=''"));
    for ([_][]const u8{ "a", "aA", "22", "ab cd", "ä", "éé", "a😄", "a☀", "x\u{301}", "x\u{200b}", "x\u{3000}", "abcdefghijklmnopqrstuvwxyz0123456789!" }) |bad|
        try std.testing.expectError(error.InvalidLabelLetters, cfg.set(a, "url", "label-letters", .{ .str = bad }));
    try std.testing.expectEqualSlices(u16, wide("ZX"), cfg.url_letters);
    try cfg.set(a, "url", "label-letters", .{ .str = "äéÄ!中文a" });
    try std.testing.expectEqualSlices(u16, wide("äéÄ!中文A"), cfg.url_letters);
    try cfg.set(a, "url", "label-letters", .{ .str = "a2" });
    try std.testing.expectEqualSlices(u16, wide("A2"), cfg.url_letters);
    try std.testing.expectError(error.InvalidUrlStyle, parse(a, "[url]\nstyle='bold'"));
    try std.testing.expectError(error.InvalidUrlUnderline, parse(a, "[url]\nosc8-underline='never'"));
    try std.testing.expectError(error.MissingCapture, parse(a, "[url]\nregex='https?://test'"));
    try std.testing.expectError(error.UnknownRegexClass, parse(a, "[url]\nregex='([[:wrong:]])'"));
    try std.testing.expectError(error.InvalidRegex, parse(a, "[url]\nregex='([[.ab.]])'"));
    try std.testing.expectError(error.InvalidRegex, parse(a, "['regex:bad']\nregex='([[=a=]-z])'"));
}

test "cursor defaults and blink settings are validated before reload" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = try parse(a, "[cursor]\nstyle='hollow'\nblink=true\nblink-rate=250");
    try std.testing.expect(cfg.cursor_style == .hollow and cfg.cursor_blink and cfg.blink_rate == 250);
    var rt = Runtime{};
    defer rt.deinit();
    const ctx = try rt.evaluate(std.testing.io, a, &cfg, "termole.set('cursor.blink', false);", "init.js");
    defer ctx.deinit();
    try std.testing.expect(!cfg.cursor_blink);
    try cfg.set(a, "cursor", "unfocused-style", .{ .str = "none" });
    try cfg.set(a, "cursor", "underline-thickness", .{ .str = "3px" });
    try std.testing.expect(cfg.unfocused_style == .none);
    try std.testing.expectEqual(@as(f32, 4), cfg.beam_thickness.resolve(192, 12));
    try std.testing.expectEqual(@as(f32, 3), cfg.underline_thickness.?.resolve(192, 12));
    try std.testing.expectError(error.InvalidThickness, cfg.set(a, "cursor", "beam-thickness", .{ .str = "-1px" }));
    try std.testing.expectError(error.InvalidCursorStyle, parse(a, "[cursor]\nstyle='unknown'"));
    try std.testing.expectError(error.InvalidType, parse(a, "[cursor]\nblink=1"));
    try std.testing.expectError(error.InvalidBlinkRate, parse(a, "[cursor]\nblink-rate=0"));
    try std.testing.expectError(error.InvalidBlinkRate, parse(a, "[cursor]\nblink-rate=12.5"));
}

test "render delays allow disabling either bound and validate the merged pair" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var cfg = try parse(a, "[tweak]\ndelayed-render-lower=9000000\ndelayed-render-upper=10000000");
    try cfg.validate(io, a);
    try cfg.applyOverride(io, a, "tweak.delayed-render-upper=9000000");
    try std.testing.expectError(error.InvalidRenderDelay, cfg.validate(io, a));
    try cfg.applyOverride(io, a, "tweak.delayed-render-upper=0");
    try cfg.validate(io, a);
    try cfg.applyOverride(io, a, "tweak.delayed-render-lower=0");
    try cfg.validate(io, a);
    for ([_][]const u8{ "-1", "0.5", "16666667" }) |raw| {
        try std.testing.expectError(error.InvalidRenderDelay, parse(a, try std.fmt.allocPrint(a, "[tweak]\ndelayed-render-lower={s}", .{raw})));
    }
}

test "theme opacity checks bounds and keeps flash alpha separate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try parse(a, "[colors-dark]\nalpha=0.25\nalpha-mode='matching'\nblur=true\n[colors-light]\nalpha=0\nalpha-mode='all'");
    try std.testing.expect(cfg.activeColors().blur);
    try std.testing.expectEqual(@as(f32, 0.25), cfg.activeColors().alpha);
    try std.testing.expect(cfg.activeColors().alpha_mode == .matching);
    try std.testing.expectEqual(@as(f32, 0.5), cfg.activeColors().flash_alpha);
    cfg.theme = .light;
    try std.testing.expectEqual(@as(f32, 0), cfg.activeColors().alpha);
    try std.testing.expect(cfg.activeColors().alpha_mode == .all);
    try std.testing.expect(!cfg.activeColors().blur);
    try std.testing.expectError(error.InvalidType, parse(a, "[colors]\nblur=1"));
    for ([_][]const u8{ "-0.1", "1.1", "nan", "inf" }) |v| try std.testing.expectError(error.InvalidAlpha, parse(a, try std.fmt.allocPrint(a, "[colors]\nalpha={s}", .{v})));
    try std.testing.expectError(error.InvalidAlphaMode, parse(a, "[colors]\nalpha-mode='unknown'"));
}

test "frame timer rejects unrecognized sinks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try parse(arena.allocator(), "[tweak]\nrender-timer='both'");
    try std.testing.expect(cfg.render_timer == .both);
    try std.testing.expectError(error.InvalidRenderTimer, parse(arena.allocator(), "[tweak]\nrender-timer='stdout'"));
}

test "offscreen Direct2D bitmap scaling filter configuration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((Config{}).scaling_filter == .lanczos3);
    for (std.meta.tags(@import("bitmap_filter.zig").Filter)) |filter| {
        const cfg = try parse(a, try std.fmt.allocPrint(a, "[tweak]\nscaling-filter='{s}'", .{@tagName(filter)}));
        try std.testing.expectEqual(filter, cfg.scaling_filter);
    }
    try std.testing.expectError(error.InvalidScalingFilter, parse(a, "[tweak]\nscaling-filter='unknown'"));
    try std.testing.expectError(error.ExpectedString, parse(a, "[tweak]\nscaling-filter=1"));
}

test "offscreen Direct2D surface depth configuration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ "auto", "8-bit", "10-bit", "16-bit" }) |depth| {
        const cfg = try parse(a, "[tweak]\nsurface-bit-depth='" ++ depth ++ "'");
        try std.testing.expectEqualStrings(depth, @tagName(cfg.surface_bit_depth));
    }
    try std.testing.expectError(error.InvalidSurfaceBitDepth, parse(a, "[tweak]\nsurface-bit-depth='12-bit'"));
    try std.testing.expectError(error.ExpectedString, parse(a, "[tweak]\nsurface-bit-depth=8"));
}

test "sixel palette and decoder toggle validate independently" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try parse(a, "[colors]\nsixel15='abcdef'\n[tweak]\nsixel=false");
    try std.testing.expect(!cfg.sixel);
    try std.testing.expectEqual(0xabcdef, cfg.dark.sixel[15]);
    try std.testing.expectError(error.InvalidType, parse(a, "[tweak]\nsixel=1"));
    try std.testing.expectError(error.InvalidColor, parse(a, "[colors]\nsixel16='abcdef'"));
}

test "grapheme and overflow toggles default on and require boolean values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = Config{};
    try std.testing.expect(defaults.grapheme_shaping and defaults.overflowing_glyphs);
    try std.testing.expect(defaults.grapheme_width_method == .@"double-width");
    var modified = try parse(a, "[tweak]\ngrapheme-width-method='max'");
    try std.testing.expect(modified.grapheme_width_method == .max);
    try modified.applyOverride(std.testing.io, a, "tweak.grapheme-width-method=wcswidth");
    try std.testing.expect(modified.grapheme_width_method == .wcswidth);
    try std.testing.expectError(error.InvalidGraphemeWidth, parse(a, "[tweak]\ngrapheme-width-method='wide'"));
    try std.testing.expectError(error.ExpectedString, parse(a, "[tweak]\ngrapheme-width-method=1"));
    const cfg = try parse(a, "[tweak]\ngrapheme-shaping=false\noverflowing-glyphs=false");
    try std.testing.expect(!cfg.grapheme_shaping and !cfg.overflowing_glyphs);
    try std.testing.expectError(error.InvalidType, parse(a, "[tweak]\noverflowing-glyphs=1"));
    try std.testing.expectError(error.InvalidType, parse(a, "[tweak]\ngrapheme-shaping='yes'"));
}

test "box drawing options support font fallback, patterned shades and fractional strokes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try parse(a, "[main]\nbox-drawings-uses-font-glyphs=true\n[tweak]\nbox-drawing-base-thickness=0.08\nbox-drawing-solid-shades=false");
    try std.testing.expect(cfg.box_font and !cfg.box_solid);
    try std.testing.expectEqual(@as(f32, 0.08), cfg.box_thickness);
    try std.testing.expectError(error.InvalidThickness, parse(a, "[tweak]\nbox-drawing-base-thickness=-1"));
    try std.testing.expectError(error.InvalidType, parse(a, "[main]\nbox-drawings-uses-font-glyphs=1"));
    try std.testing.expect((try parse(a, "[main]\ngamma-correct-blending=true")).gamma_correct);
    try std.testing.expectError(error.InvalidType, parse(a, "[main]\ngamma-correct-blending=1"));
    try std.testing.expect((Config{}).font_monospace_warn);
    try std.testing.expect(!(try parse(a, "[tweak]\nfont-monospace-warn=false")).font_monospace_warn);
    try std.testing.expectError(error.InvalidType, parse(a, "[tweak]\nfont-monospace-warn=1"));
}

test "bold and dim intensity settings follow theme boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try parse(a, "[main]\nbold-text-in-bright='palette-based'\n[colors]\ndim1='331122'\ndim-blend-towards='white'\n[tweak]\ndim-amount=2\nbold-text-in-bright-amount=1.75");
    try std.testing.expect(cfg.bold_bright == .palette and cfg.dark.dim[1].?.r == 51 and cfg.light.dim[1] == null);
    try std.testing.expect(cfg.light.dim_target == .white and cfg.dark.dim_target == .white and cfg.bold_amount == 1.75 and cfg.dim_amount == 2);
    try std.testing.expect((try parse(a, "[main]\nbold-text-in-bright=true")).bold_bright == .blend);
    try std.testing.expectError(error.InvalidIntensity, parse(a, "[tweak]\ndim-amount=-1"));
    try std.testing.expectError(error.InvalidDimTarget, parse(a, "[colors]\ndim-blend-towards='gray'"));
    try std.testing.expectError(error.InvalidColorIndex, parse(a, "[colors-light]\ndim8='123456'"));
}

test "color aliases and numeric palette slots share validation" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = try parse(a, "[colors]\nregular0='123456'\nbright7='ff0000'\n255='002233'\nselection-background='987654'");
    try std.testing.expectEqual(@as(u8, 0x12), cfg.dark.palette[0].?.r);
    try std.testing.expectEqual(@as(u8, 0xff), cfg.dark.palette[15].?.r);
    try std.testing.expectEqual(@as(u8, 0x33), cfg.dark.palette[255].?.b);
    try std.testing.expectEqual(@as(u8, 0x76), cfg.dark.selection_bg.g);
    try cfg.set(a, "colors", "15", .{ .str = "00ff00" });
    try std.testing.expectEqual(@as(u8, 255), cfg.dark.palette[15].?.g);
    try std.testing.expectError(error.InvalidColorIndex, parse(a, "[colors]\n256='010203'"));
    try std.testing.expectError(error.InvalidColorIndex, parse(a, "[colors]\nregular8='010203'"));
}

test "pipe action owns the command and requires a valid binding" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const cfg = try parse(a, "[key-bindings]\npipe-visible='[tool.exe \"[example]\"] Control+F7'");
    try std.testing.expectEqualStrings("tool.exe \"[example]\"", cfg.bindings.commands.get(.@"pipe-visible").?);
    try std.testing.expect(cfg.bindings.lookup(0x76, true, false, false) == .@"pipe-visible");
    try std.testing.expectError(error.InvalidCommand, parse(a, "[key-bindings]\npipe-selected='F8'"));
    try std.testing.expectError(error.InvalidCommand, parse(a, "[key-bindings]\npipe-scrollback='[ ] F8'"));
    try std.testing.expectError(error.InvalidKey, parse(a, "[key-bindings]\npipe-command-output='[tool.exe]'"));
}
