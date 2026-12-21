const std = @import("std");
const Bindings = @This();

pub const Action = enum {
    @"clipboard-copy",
    @"clipboard-paste",
    @"primary-paste",
    @"search-start",
    @"spawn-terminal",
    @"unicode-input",
    @"show-urls-launch",
    @"show-urls-copy",
    @"regex-copy",
    @"regex-launch",
    @"show-urls-persistent",
    @"prompt-prev",
    @"prompt-next",
    @"reload-config",
    @"font-increase",
    @"font-decrease",
    @"font-reset",
    @"scrollback-up-page",
    @"scrollback-down-page",
    @"scrollback-up-half-page",
    @"scrollback-down-half-page",
    @"scrollback-up-line",
    @"scrollback-down-line",
    @"scrollback-home",
    @"scrollback-end",
    minimize,
    maximize,
    fullscreen,
    noop,
    quit,
    @"color-theme-switch-dark",
    @"color-theme-switch-light",
    @"color-theme-toggle",
    @"pipe-visible",
    @"pipe-scrollback",
    @"pipe-selected",
    @"pipe-command-output",
    @"scrollback-up-mouse",
    @"scrollback-down-mouse",
    @"select-begin",
    @"select-begin-block",
    @"select-word",
    @"select-word-whitespace",
    @"select-quote",
    @"select-row",
    @"select-extend",
    @"select-extend-character-wise",

    pub fn mouseOnly(self: Action) bool {
        return @backingInt(self) >= @backingInt(Action.@"scrollback-up-mouse");
    }
};

pub const Modifier = enum {
    ctrl,
    shift,
    alt,
    super,

    pub fn parse(part: []const u8) !Modifier {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(part, "Control")) return .ctrl;
        if (eq(part, "Shift")) return .shift;
        if (eq(part, "Alt") or eq(part, "Mod1")) return .alt;
        if (eq(part, "Super") or eq(part, "Mod4")) return .super;
        return error.InvalidModifier;
    }
};

pub const Chord = struct {
    // WM_APPCOMMAND has no corresponding virtual key.
    pub const Command = enum {
        none,
        copy,
        paste,
        cut,
        undo,
        redo,
        find,
        open,
        close,
        save,
        print,
        new,
        help,
        mail_reply,
        mail_send,
        mail_forward,
        pause,
        record,
        fast_forward,
        rewind,
        mic_mute,
        channel_up,
        channel_down,
    };
    vk: u8,
    command: Command = .none,
    // Enter and navigation keys share a Windows VK with the keypad.
    keypad: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,

    pub fn parse(s: []const u8) !Chord {
        var parts = std.mem.splitScalar(u8, s, '+');
        var result = Chord{ .vk = 0 };
        while (parts.next()) |part| {
            if (parts.peek() == null) {
                result.vk = try result.virtualKey(part);
                if (result.alt and (result.vk == 0x73 or result.vk == 9 or result.vk == 27)) return error.ReservedKey;
                return result;
            }
            const flag = switch (try Modifier.parse(part)) {
                .ctrl => &result.ctrl,
                .shift => &result.shift,
                .alt => &result.alt,
                .super => &result.super,
            };
            if (flag.*) return error.InvalidModifier;
            flag.* = true;
        }
        return error.InvalidKey;
    }

    fn virtualKey(self: *Chord, s: []const u8) !u8 {
        const commands = .{
            .XF86Copy = .copy,
            .XF86Paste = .paste,
            .XF86Cut = .cut,
            .Undo = .undo,
            .Redo = .redo,
            .Find = .find,
            .Help = .help,
            .XF86Open = .open,
            .XF86Close = .close,
            .XF86Save = .save,
            .XF86Print = .print,
            .XF86New = .new,
            .XF86Reply = .mail_reply,
            .XF86Send = .mail_send,
            .XF86MailForward = .mail_forward,
            .XF86AudioPause = .pause,
            .XF86AudioRecord = .record,
            .XF86AudioForward = .fast_forward,
            .XF86AudioRewind = .rewind,
            .XF86AudioMicMute = .mic_mute,
            .XF86ChannelUp = .channel_up,
            .XF86ChannelDown = .channel_down,
        };
        inline for (@typeInfo(@TypeOf(commands)).@"struct".field_names) |field| {
            if (std.ascii.eqlIgnoreCase(s, field)) self.command = @field(commands, field);
        }
        if (self.command != .none) return 0;
        if (std.ascii.eqlIgnoreCase(s, "ISO_Left_Tab")) {
            self.shift = true;
            return 9;
        }
        if (s.len == 1 and std.ascii.isAlphanumeric(s[0])) return std.ascii.toUpper(s[0]);
        if (std.ascii.startsWithIgnoreCase(s, "KP_")) {
            const name = navigationAlias(s[3..]);
            if (name.len == 1 and std.ascii.isDigit(name[0])) return 96 + (name[0] - '0');
            const keypad = .{ .Enter = 13, .Begin = 12, .Page_Up = 33, .Page_Down = 34, .End = 35, .Home = 36, .Left = 37, .Up = 38, .Right = 39, .Down = 40, .Insert = 45, .Delete = 46, .Multiply = 106, .Add = 107, .Separator = 108, .Subtract = 109, .Decimal = 110, .Divide = 111 };
            inline for (@typeInfo(@TypeOf(keypad)).@"struct".field_names) |field| {
                if (std.ascii.eqlIgnoreCase(name, field)) {
                    const vk = @field(keypad, field);
                    self.keypad = vk < 96;
                    return vk;
                }
            }
            return error.InvalidKey;
        }
        // Windows OEM virtual keys, named by their US keyboard positions.
        const symbols = [_]struct { u8, []const u8, []const u8 }{
            .{ 186, "semicolon", "colon" }, .{ 187, "equal", "plus" },              .{ 188, "comma", "less" },          .{ 189, "minus", "underscore" },
            .{ 190, "period", "greater" },  .{ 191, "slash", "question" },          .{ 192, "grave", "asciitilde" },    .{ 219, "bracketleft", "braceleft" },
            .{ 220, "backslash", "bar" },   .{ 221, "bracketright", "braceright" }, .{ 222, "apostrophe", "quotedbl" }, .{ '1', "1", "exclam" },
            .{ '2', "2", "at" },            .{ '3', "3", "numbersign" },            .{ '4', "4", "dollar" },            .{ '5', "5", "percent" },
            .{ '6', "6", "asciicircum" },   .{ '7', "7", "ampersand" },             .{ '8', "8", "asterisk" },          .{ '9', "9", "parenleft" },
            .{ '0', "0", "parenright" },
        };
        for (symbols) |symbol| {
            if (std.ascii.eqlIgnoreCase(s, symbol[1])) return symbol[0];
            if (std.ascii.eqlIgnoreCase(s, symbol[2])) {
                self.shift = true;
                return symbol[0];
            }
        }
        // XKB's left and right function banks alias F11–F20 and F21–F35.
        // Windows virtual keys stop at F24.
        if (s.len >= 2 and s.len <= 3) {
            const bank = std.ascii.toUpper(s[0]);
            if (bank == 'F' or bank == 'L' or bank == 'R') {
                const n = std.fmt.parseInt(u8, s[1..], 10) catch return error.InvalidKey;
                if (n == 0 or (bank != 'F' and s[1] == '0')) return error.InvalidKey;
                if (bank == 'F' and n <= 24) return 0x70 + n - 1;
                if (bank == 'L' and n <= 10) return 0x7a + n - 1;
                if (bank == 'R' and n <= 4) return 0x84 + n - 1;
                return error.InvalidKey;
            }
        }
        const named = .{
            .quoteleft = 192,
            .quoteright = 222,
            .BackSpace = 8,
            .Tab = 9,
            .Return = 13,
            .Escape = 27,
            .space = 32,
            .Page_Up = 33,
            .Page_Down = 34,
            .End = 35,
            .Home = 36,
            .Left = 37,
            .Up = 38,
            .Right = 39,
            .Down = 40,
            .Insert = 45,
            .Delete = 46,
            .Pause = 19,
            .Print = 44,
            .Menu = 93,
            .Scroll_Lock = 145,
            .Caps_Lock = 20,
            .Num_Lock = 144,
            .XF86Back = 0xa6,
            .XF86Forward = 0xa7,
            .XF86Refresh = 0xa8,
            .XF86Stop = 0xa9,
            .XF86Search = 0xaa,
            .XF86Favorites = 0xab,
            .XF86HomePage = 0xac,
            .XF86Mail = 0xb4,
            .XF86AudioMedia = 0xb5,
            .XF86Launch1 = 0xb6,
            .XF86Launch2 = 0xb7,
            .XF86AudioMute = 0xad,
            .XF86AudioLowerVolume = 0xae,
            .XF86AudioRaiseVolume = 0xaf,
            .XF86AudioNext = 0xb0,
            .XF86AudioPrev = 0xb1,
            .XF86AudioStop = 0xb2,
            .XF86AudioPlay = 0xb3,
            .XF86AudioPlayPause = 0xb3,
        };
        inline for (@typeInfo(@TypeOf(named)).@"struct".field_names) |field| {
            if (std.ascii.eqlIgnoreCase(navigationAlias(s), field)) return @field(named, field);
        }
        return error.InvalidKey;
    }

    fn navigationAlias(name: []const u8) []const u8 {
        if (std.ascii.eqlIgnoreCase(name, "Prior")) return "Page_Up";
        if (std.ascii.eqlIgnoreCase(name, "Next")) return "Page_Down";
        return name;
    }
};

keys: std.EnumArray(Action, []const Chord) = .initDefault(&.{}, .{
    .fullscreen = &.{.{ .vk = 0x7a, .ctrl = true, .shift = true }},
    .@"clipboard-copy" = &.{ .{ .vk = 'C', .ctrl = true, .shift = true }, .{ .vk = 0, .command = .copy } },
    .@"clipboard-paste" = &.{ .{ .vk = 'V', .ctrl = true, .shift = true }, .{ .vk = 0, .command = .paste } },
    .@"search-start" = &.{.{ .vk = 'R', .ctrl = true, .shift = true }},
    .@"spawn-terminal" = &.{.{ .vk = 'N', .ctrl = true, .shift = true }},
    .@"unicode-input" = &.{.{ .vk = 'U', .ctrl = true, .shift = true }},
    .@"show-urls-launch" = &.{.{ .vk = 'O', .ctrl = true, .shift = true }},
    .@"prompt-prev" = &.{.{ .vk = 'Z', .ctrl = true, .shift = true }},
    .@"prompt-next" = &.{.{ .vk = 'X', .ctrl = true, .shift = true }},
    .@"reload-config" = &.{.{ .vk = 0x74, .ctrl = true, .shift = true }},
    .@"font-increase" = &.{ .{ .vk = 187, .ctrl = true }, .{ .vk = 187, .ctrl = true, .shift = true }, .{ .vk = 107, .ctrl = true } },
    .@"font-decrease" = &.{ .{ .vk = 189, .ctrl = true }, .{ .vk = 109, .ctrl = true } },
    .@"font-reset" = &.{ .{ .vk = '0', .ctrl = true }, .{ .vk = 96, .ctrl = true } },
    .@"scrollback-up-page" = &.{.{ .vk = 33, .shift = true }},
    .@"scrollback-down-page" = &.{.{ .vk = 34, .shift = true }},
}),

commands: std.EnumArray(Action, ?[]const u8) = .{ .values = @splat(null) },
targets: Targets = .{},
default_primary: bool = true,
text: std.StringHashMapUnmanaged([]const Chord) = .empty,

pub fn setText(self: *Bindings, arena: std.mem.Allocator, encoded: []const u8, shortcuts: []const u8) !void {
    if (encoded.len == 0) return error.InvalidTextBinding;
    const bytes = try arena.alloc(u8, encoded.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < encoded.len) : (n += 1) {
        if (std.mem.startsWith(u8, encoded[i..], "\\x")) {
            if (encoded.len - i < 4 or !std.ascii.isHex(encoded[i + 2]) or !std.ascii.isHex(encoded[i + 3])) return error.InvalidTextBinding;
            bytes[n] = try std.fmt.parseInt(u8, encoded[i + 2 .. i + 4], 16);
            i += 4;
        } else {
            bytes[n] = encoded[i];
            i += 1;
        }
    }
    const keys_for_text = try parseChords(arena, shortcuts);
    if (keys_for_text.len == 0) {
        _ = self.text.remove(bytes[0..n]);
    } else try self.text.put(arena, bytes[0..n], keys_for_text);
}

pub fn textFor(self: *const Bindings, key: Chord) ?[]const u8 {
    var it = self.text.iterator();
    while (it.next()) |entry| {
        for (entry.value_ptr.*) |chord| if (std.meta.eql(chord, key)) return entry.key_ptr.*;
    }
    return null;
}

pub fn taken(self: *const Bindings, key: Chord) bool {
    return self.assigned(key) != null or self.textFor(key) != null;
}

pub fn parseBinding(arena: std.mem.Allocator, key: []const u8, value: []const u8) !struct { action: Action, shortcuts: []const u8, command: ?[]const u8 } {
    const action = std.meta.stringToEnum(Action, key) orelse return error.UnknownAction;
    var shortcuts = value;
    var command: ?[]const u8 = null;
    if ((std.mem.startsWith(u8, key, "pipe-") or std.mem.startsWith(u8, key, "regex-")) and !std.mem.eql(u8, value, "none")) {
        const end = std.mem.lastIndexOfScalar(u8, value, ']') orelse return error.InvalidCommand;
        if (value[0] != '[' or end < 2) return error.InvalidCommand;
        const line = std.mem.trim(u8, value[1..end], " \t");
        if (line.len == 0) return error.InvalidCommand;
        command = try arena.dupe(u8, line);
        shortcuts = std.mem.trim(u8, value[end + 1 ..], " \t");
    }
    return .{ .action = action, .shortcuts = shortcuts, .command = command };
}

pub fn set(self: *Bindings, arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    const binding = try parseBinding(arena, key, value);
    const action = binding.action;
    if (action.mouseOnly()) return error.UnknownAction;
    self.keys.set(action, try parseChords(arena, binding.shortcuts));
    if (action == .@"primary-paste") self.default_primary = false;
    self.commands.set(action, binding.command);
    self.targets.groups.set(action, &.{});
}

// Each group ends at an exclusive index in the ordinary shortcut list.
// This keeps conflict detection and mouse click precedence independent of targets.
pub const Targets = struct {
    const Group = struct { end: usize, command: []const u8 };
    groups: std.EnumArray(Action, []const Group) = .{ .values = @splat(&.{}) },

    pub fn get(self: *const Targets, action: Action, index: usize) ?[]const u8 {
        for (self.groups.get(action)) |group| if (index < group.end) return group.command;
        return null;
    }

    pub fn copyTo(self: *Targets, arena: std.mem.Allocator) !void {
        for (&self.groups.values) |*list| {
            if (list.len == 0) continue;
            const copy = try arena.dupe(Group, list.*);
            for (copy) |*group| group.command = try arena.dupe(u8, group.command);
            list.* = copy;
        }
    }
};

pub fn setMany(bindings: anytype, arena: std.mem.Allocator, key: []const u8, values: []const []const u8) !void {
    const keyboard = @TypeOf(bindings) == *Bindings;
    const field = if (keyboard) "keys" else "buttons";
    const Key = if (keyboard) Chord else @import("mouse_bindings.zig").Combo;
    const action = std.meta.stringToEnum(Action, key) orelse return error.UnknownAction;
    if (!std.mem.startsWith(u8, key, "pipe-") and !std.mem.startsWith(u8, key, "regex-")) return error.InvalidCommand;
    var all: std.ArrayList(Key) = .empty;
    const groups = try arena.alloc(Targets.Group, values.len);
    var part = bindings.*;
    for (values, groups) |value, *group| {
        try part.set(arena, key, value);
        const keys = @field(part, field).get(action);
        if (keys.len == 0) return error.InvalidCommand;
        try all.appendSlice(arena, keys);
        group.* = .{ .end = all.items.len, .command = part.commands.get(action) orelse return error.InvalidCommand };
    }
    @field(bindings, field).set(action, all.items);
    bindings.commands.set(action, null);
    bindings.targets.groups.set(action, groups);
}

pub fn commandFor(self: *const Bindings, action: Action, chord: Chord) ?[]const u8 {
    if (self.commands.get(action)) |command| return command;
    for (self.keys.get(action), 0..) |key, i| if (std.meta.eql(key, chord)) return self.targets.get(action, i);
    return null;
}

fn parseChords(arena: std.mem.Allocator, shortcuts: []const u8) ![]const Chord {
    var chords: std.ArrayList(Chord) = .empty;
    if (!std.mem.eql(u8, shortcuts, "none")) {
        var words = std.mem.tokenizeAny(u8, shortcuts, " \t");
        while (words.next()) |word| try chords.append(arena, try Chord.parse(word));
        if (chords.items.len == 0) return error.InvalidKey;
    }
    return chords.items;
}

pub fn copyTo(self: *Bindings, arena: std.mem.Allocator) !void {
    try self.targets.copyTo(arena);
    var next: std.StringHashMapUnmanaged([]const Chord) = .empty;
    try next.ensureTotalCapacity(arena, self.text.count());
    var it = self.text.iterator();
    while (it.next()) |entry| {
        next.putAssumeCapacity(try arena.dupe(u8, entry.key_ptr.*), try arena.dupe(Chord, entry.value_ptr.*));
    }
    self.text = next;
    for (&self.keys.values) |*keys| keys.* = try arena.dupe(Chord, keys.*);
    for (&self.commands.values) |*command| {
        if (command.*) |line| command.* = try arena.dupe(u8, line);
    }
}

pub fn validate(self: *const Bindings) !void {
    var seen: ChordSet = .empty;
    for (self.keys.values) |list| try markChords(&seen, list);
    var it = self.text.valueIterator();
    while (it.next()) |list| try markChords(&seen, list.*);
}

fn validateChords(lists: []const []const Chord) !void {
    var seen: ChordSet = .empty;
    for (lists) |list| try markChords(&seen, list);
}

const ChordSet = std.StaticBitSet((255 + @typeInfo(Chord.Command).@"enum".field_names.len) * 32);

fn markChords(seen: *ChordSet, list: []const Chord) !void {
    for (list) |chord| {
        var id: usize = if (chord.command == .none) chord.vk else 255 + @as(usize, @backingInt(chord.command));
        inline for (.{ chord.ctrl, chord.shift, chord.alt, chord.super, chord.keypad }) |flag|
            id = id * 2 + @intFromBool(flag);
        if (seen.isSet(id)) return error.DuplicateBinding;
        seen.set(id);
    }
}

pub fn assigned(self: *const Bindings, key: Chord) ?Action {
    return match(Action, &self.keys.values, key);
}

fn match(comptime A: type, lists: []const []const Chord, key: Chord) ?A {
    for (lists, 0..) |list, index| for (list) |chord| {
        if (std.meta.eql(key, chord)) return @fromBackingInt(@intCast(index));
    };
    return null;
}

test "XKB quote and function bank names share binding identities" {
    for (1..15) |n| {
        var alias: [20]u8 = undefined;
        var canonical: [20]u8 = undefined;
        const bank = if (n <= 10) try std.fmt.bufPrint(&alias, "Control+L{d}", .{n}) else try std.fmt.bufPrint(&alias, "Control+R{d}", .{n - 10});
        const key = try std.fmt.bufPrint(&canonical, "Control+F{d}", .{n + 10});
        try std.testing.expectEqual(try Chord.parse(key), try Chord.parse(bank));
    }
    try std.testing.expectEqual(try Chord.parse("grave"), try Chord.parse("quoteleft"));
    try std.testing.expectEqual(try Chord.parse("Shift+apostrophe"), try Chord.parse("Shift+quoteright"));
    for ([_][]const u8{ "L0", "L01", "L11", "R0", "R5", "F25" }) |bad|
        try std.testing.expectError(error.InvalidKey, Chord.parse(bad));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bindings = Bindings{};
    try bindings.setText(arena.allocator(), "same", "Control+F24 Control+R4");
    try std.testing.expectError(error.DuplicateBinding, bindings.validate());
}

test "OEM aliases normalize shift and keypad keys have separate binding identities" {
    for ([_][]const u8{ "Prior", "Next", "KP_Prior", "KP_Next" }, [_][]const u8{ "Page_Up", "Page_Down", "KP_Page_Up", "KP_Page_Down" }, 0..) |alias, canonical, i| {
        const chord = try Chord.parse(alias);
        try std.testing.expectEqual(try Chord.parse(canonical), chord);
        try std.testing.expectEqual(i >= 2, chord.keypad);
    }
    for ([_][]const u8{ "colon", "plus", "less", "underscore", "greater", "question", "asciitilde", "braceleft", "bar", "braceright", "quotedbl", "exclam", "at", "numbersign", "dollar", "percent", "asciicircum", "ampersand", "asterisk", "parenleft", "parenright" }, [_]u8{ 186, 187, 188, 189, 190, 191, 192, 219, 220, 221, 222, '1', '2', '3', '4', '5', '6', '7', '8', '9', '0' }) |alias, vk| {
        try std.testing.expectEqual(Chord{ .vk = vk, .shift = true }, try Chord.parse(alias));
    }
    try std.testing.expectEqual(try Chord.parse("Shift+Tab"), try Chord.parse("ISO_Left_Tab"));
    try std.testing.expectError(error.ReservedKey, Chord.parse("Alt+ISO_Left_Tab"));
    try std.testing.expectEqual(Chord{ .ctrl = true, .vk = 0xb0 }, try Chord.parse("Control+XF86AudioNext"));
    try std.testing.expectEqual(try Chord.parse("XF86AudioPlay"), try Chord.parse("XF86AudioPlayPause"));
    try std.testing.expectEqual(try Chord.parse("Control+Shift+slash"), try Chord.parse("Control+question"));
    try std.testing.expectEqual(try Chord.parse("Shift+2"), try Chord.parse("at"));
    try std.testing.expectError(error.InvalidKey, Chord.parse("KP_10"));
    try std.testing.expectError(error.InvalidKey, Chord.parse("KP_Q"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bindings = Bindings{};
    var search = Search{};
    try search.set(a, "find-prev", "Control+ISO_Left_Tab");
    try std.testing.expect(search.lookup(try Chord.parse("Control+Shift+Tab")) == .@"find-prev");
    try search.set(a, "find-next", "Shift+Control+Tab");
    try std.testing.expectError(error.DuplicateBinding, search.validate());
    try bindings.setText(a, "one", "Return KP_Left KP_Decimal");
    try bindings.setText(a, "two", "KP_Enter Left period");
    try bindings.validate();
    try bindings.setText(a, "three", "Control+colon Control+Shift+semicolon");
    try std.testing.expectError(error.DuplicateBinding, bindings.validate());
}

pub const Search = struct {
    pub const Op = enum {
        cancel,
        commit,
        @"find-prev",
        @"find-next",
        @"cursor-left",
        @"cursor-right",
        @"cursor-home",
        @"cursor-end",
        @"cursor-left-word",
        @"cursor-right-word",
        @"delete-prev",
        @"delete-next",
        @"delete-prev-word",
        @"delete-next-word",
        @"delete-to-start",
        @"delete-to-end",
        @"extend-char",
        @"extend-backward-char",
        @"extend-to-word-boundary",
        @"extend-backward-to-word-boundary",
        @"extend-to-next-whitespace",
        @"extend-backward-to-next-whitespace",
        @"extend-line-up",
        @"extend-line-down",
        @"clipboard-paste",
        @"primary-paste",
        @"unicode-input",
        @"scrollback-up-page",
        @"scrollback-down-page",
        @"scrollback-up-half-page",
        @"scrollback-down-half-page",
        @"scrollback-up-line",
        @"scrollback-down-line",
        @"scrollback-home",
        @"scrollback-end",
    };
    overridden: std.EnumSet(Op) = .empty,
    keys: std.EnumArray(Op, []const Chord) = .init(.{
        .cancel = &.{ .{ .vk = 'G', .ctrl = true }, .{ .vk = 'C', .ctrl = true }, .{ .vk = 27 } },
        .commit = &.{.{ .vk = 13 }},
        .@"find-prev" = &.{.{ .vk = 'R', .ctrl = true }},
        .@"find-next" = &.{.{ .vk = 'S', .ctrl = true }},
        .@"cursor-left" = &.{ .{ .vk = 37 }, .{ .vk = 'B', .ctrl = true } },
        .@"cursor-right" = &.{ .{ .vk = 39 }, .{ .vk = 'F', .ctrl = true } },
        .@"cursor-home" = &.{ .{ .vk = 36 }, .{ .vk = 'A', .ctrl = true } },
        .@"cursor-end" = &.{ .{ .vk = 35 }, .{ .vk = 'E', .ctrl = true } },
        .@"cursor-left-word" = &.{ .{ .vk = 37, .ctrl = true }, .{ .vk = 'B', .alt = true } },
        .@"cursor-right-word" = &.{ .{ .vk = 39, .ctrl = true }, .{ .vk = 'F', .alt = true } },
        .@"delete-prev" = &.{.{ .vk = 8 }},
        .@"delete-next" = &.{.{ .vk = 46 }},
        .@"delete-prev-word" = &.{ .{ .vk = 8, .alt = true }, .{ .vk = 8, .ctrl = true } },
        .@"delete-next-word" = &.{ .{ .vk = 'D', .alt = true }, .{ .vk = 46, .ctrl = true } },
        .@"delete-to-start" = &.{.{ .vk = 'U', .ctrl = true }},
        .@"delete-to-end" = &.{.{ .vk = 'K', .ctrl = true }},
        .@"extend-char" = &.{.{ .vk = 39, .shift = true }},
        .@"extend-backward-char" = &.{.{ .vk = 37, .shift = true }},
        .@"extend-to-word-boundary" = &.{ .{ .vk = 39, .shift = true, .ctrl = true }, .{ .vk = 'W', .ctrl = true } },
        .@"extend-backward-to-word-boundary" = &.{.{ .vk = 37, .shift = true, .ctrl = true }},
        .@"extend-to-next-whitespace" = &.{.{ .vk = 'W', .ctrl = true, .shift = true }},
        .@"extend-backward-to-next-whitespace" = &.{},
        .@"extend-line-up" = &.{.{ .vk = 38, .shift = true }},
        .@"extend-line-down" = &.{.{ .vk = 40, .shift = true }},
        .@"clipboard-paste" = &.{ .{ .vk = 'V', .ctrl = true }, .{ .vk = 'Y', .ctrl = true }, .{ .vk = 'V', .ctrl = true, .shift = true }, .{ .vk = 0, .command = .paste } },
        .@"primary-paste" = &.{.{ .vk = 45, .shift = true }},
        .@"unicode-input" = &.{},
        .@"scrollback-up-page" = &.{.{ .vk = 33, .shift = true }},
        .@"scrollback-down-page" = &.{.{ .vk = 34, .shift = true }},
        .@"scrollback-up-half-page" = &.{},
        .@"scrollback-down-half-page" = &.{},
        .@"scrollback-up-line" = &.{},
        .@"scrollback-down-line" = &.{},
        .@"scrollback-home" = &.{},
        .@"scrollback-end" = &.{},
    }),

    pub fn set(self: *Search, arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
        const op = std.meta.stringToEnum(Op, key) orelse return error.UnknownAction;
        self.keys.set(op, try parseChords(arena, value));
        self.overridden.insert(op);
    }

    pub fn replaces(self: *const Search, action: Action) bool {
        const op = std.meta.stringToEnum(Op, @tagName(action)) orelse return false;
        return self.overridden.contains(op);
    }

    pub fn validate(self: *const Search) !void {
        try validateChords(&self.keys.values);
    }

    pub fn copyTo(self: *Search, arena: std.mem.Allocator) !void {
        for (&self.keys.values) |*keys| keys.* = try arena.dupe(Chord, keys.*);
    }

    pub fn lookup(self: *const Search, key: Chord) ?Op {
        return match(Op, &self.keys.values, key);
    }
};

pub const Url = struct {
    pub const Op = enum { cancel, @"toggle-url-visible" };
    keys: std.EnumArray(Op, []const Chord) = .init(.{
        .cancel = &.{ .{ .vk = 27 }, .{ .vk = 'C', .ctrl = true }, .{ .vk = 'G', .ctrl = true }, .{ .vk = 'D', .ctrl = true } },
        .@"toggle-url-visible" = &.{.{ .vk = 'T' }},
    }),

    pub fn set(self: *Url, arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
        const op = std.meta.stringToEnum(Op, key) orelse return error.UnknownAction;
        self.keys.set(op, try parseChords(arena, value));
    }

    pub fn validate(self: *const Url) !void {
        try validateChords(&self.keys.values);
    }

    pub fn copyTo(self: *Url, arena: std.mem.Allocator) !void {
        for (&self.keys.values) |*keys| keys.* = try arena.dupe(Chord, keys.*);
    }

    pub fn lookup(self: *const Url, key: Chord) ?Op {
        return match(Op, &self.keys.values, key);
    }
};

pub fn lookup(self: *const Bindings, vk: u8, ctrl: bool, shift: bool, alt: bool) ?Action {
    if (self.assigned(.{ .vk = vk, .ctrl = ctrl, .shift = shift, .alt = alt })) |action| return action;
    // Existing configurations explicitly bind Shift+Insert to clipboard-paste.
    if (self.default_primary and vk == 45 and shift and !ctrl and !alt) return .@"primary-paste";
    return null;
}
