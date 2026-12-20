const std = @import("std");
const Keys = @import("bindings.zig");
const Action = Keys.Action;
const Bindings = @This();

pub const Button = enum { BTN_LEFT, BTN_RIGHT, BTN_MIDDLE, BTN_SIDE, BTN_EXTRA, BTN_WHEEL_BACK, BTN_WHEEL_FORWARD, BTN_WHEEL_LEFT, BTN_WHEEL_RIGHT };
pub const shift: u4 = 1;
pub const ctrl: u4 = 2;
pub const alt: u4 = 4;
pub const super: u4 = 8;

pub const Combo = struct {
    button: Button,
    mods: u4 = 0,
    count: u8 = 1,
};

override: u4 = shift,
buttons: std.EnumArray(Action, []const Combo) = .initDefault(&.{}, .{
    .@"select-begin" = &.{.{ .button = .BTN_LEFT }},
    .@"select-begin-block" = &.{.{ .button = .BTN_LEFT, .mods = ctrl }},
    .@"select-word" = &.{.{ .button = .BTN_LEFT, .count = 2 }},
    .@"select-word-whitespace" = &.{.{ .button = .BTN_LEFT, .mods = ctrl, .count = 2 }},
    .@"select-quote" = &.{.{ .button = .BTN_LEFT, .count = 3 }},
    .@"select-row" = &.{.{ .button = .BTN_LEFT, .count = 4 }},
    .@"select-extend" = &.{.{ .button = .BTN_RIGHT }},
    .@"select-extend-character-wise" = &.{.{ .button = .BTN_RIGHT, .mods = ctrl }},
    .@"primary-paste" = &.{.{ .button = .BTN_MIDDLE }},
    .@"scrollback-up-mouse" = &.{.{ .button = .BTN_WHEEL_BACK }},
    .@"scrollback-down-mouse" = &.{.{ .button = .BTN_WHEEL_FORWARD }},
    .@"font-increase" = &.{.{ .button = .BTN_WHEEL_BACK, .mods = ctrl }},
    .@"font-decrease" = &.{.{ .button = .BTN_WHEEL_FORWARD, .mods = ctrl }},
}),
commands: std.EnumArray(Action, ?[]const u8) = .{ .values = @splat(null) },
targets: Keys.Targets = .{},

fn modifiers(text: []const u8) !u4 {
    var result: u4 = 0;
    var parts = std.mem.splitScalar(u8, text, '+');
    while (parts.next()) |part| {
        const flag: u4 = switch (try Keys.Modifier.parse(part)) {
            .ctrl => ctrl,
            .shift => shift,
            .alt => alt,
            .super => super,
        };
        if (result & flag != 0) return error.InvalidModifier;
        result |= flag;
    }
    return result;
}

fn parse(text: []const u8) !Combo {
    const plus = std.mem.lastIndexOfScalar(u8, text, '+');
    const name = if (plus) |i| text[i + 1 ..] else text;
    var parts = std.mem.splitScalar(u8, name, '-');
    const button = std.meta.stringToEnum(Button, parts.next().?) orelse return error.InvalidMouseButton;
    var combo = Combo{ .button = button, .mods = if (plus) |i| try modifiers(text[0..i]) else 0 };
    if (parts.next()) |digits| {
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidClickCount;
        combo.count = std.fmt.parseInt(u8, digits, 10) catch return error.InvalidClickCount;
        if (combo.count == 0 or parts.next() != null or (combo.count > 1 and isWheel(button))) return error.InvalidClickCount;
    }
    return combo;
}

pub fn isWheel(button: Button) bool {
    return switch (button) {
        .BTN_LEFT, .BTN_RIGHT, .BTN_MIDDLE, .BTN_SIDE, .BTN_EXTRA => false,
        else => true,
    };
}

pub fn set(self: *Bindings, arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "selection-override-modifiers")) {
        self.override = if (std.mem.eql(u8, value, "none")) 0 else try modifiers(value);
        return;
    }
    const binding = try Keys.parseBinding(arena, key, value);
    var list: std.ArrayList(Combo) = .empty;
    if (!std.mem.eql(u8, binding.shortcuts, "none")) {
        var parts = std.mem.tokenizeAny(u8, binding.shortcuts, " \t");
        while (parts.next()) |part| try list.append(arena, try parse(part));
        if (list.items.len == 0) return error.InvalidMouseButton;
    }
    self.buttons.set(binding.action, list.items);
    self.commands.set(binding.action, binding.command);
    self.targets.groups.set(binding.action, &.{});
}

pub fn copyTo(self: *Bindings, arena: std.mem.Allocator) !void {
    try self.targets.copyTo(arena);
    for (&self.buttons.values) |*list| list.* = try arena.dupe(Combo, list.*);
    for (&self.commands.values) |*line| {
        if (line.*) |text| line.* = try arena.dupe(u8, text);
    }
}

pub fn validate(self: *const Bindings) !void {
    var seen: std.StaticBitSet(@typeInfo(Button).@"enum".field_names.len * 16 * 256) = .empty;
    for (self.buttons.values) |list| for (list) |combo| {
        if (combo.mods & self.override != 0) return error.ReservedMouseModifier;
        const id = (@as(usize, @backingInt(combo.button)) * 16 + combo.mods) * 256 + combo.count;
        if (seen.isSet(id)) return error.DuplicateMouseBinding;
        seen.set(id);
    };
}

pub fn bypass(self: *const Bindings, mods: u4) bool {
    return self.override != 0 and mods & self.override == self.override;
}

pub fn lookup(self: *const Bindings, input: Combo) ?Action {
    return (self.resolve(input) orelse return null).action;
}

pub const Match = struct { action: Action, command: ?[]const u8 };
pub fn resolve(self: *const Bindings, input: Combo) ?Match {
    var result: ?Match = null;
    var best: u8 = 0;
    for (self.buttons.values, 0..) |list, i| for (list, 0..) |combo, j| {
        if (combo.button == input.button and combo.mods == input.mods & ~self.override and combo.count <= input.count and combo.count > best) {
            best = combo.count;
            const action: Action = @fromBackingInt(@intCast(i));
            result = .{ .action = action, .command = self.commands.get(action) orelse self.targets.get(action, j) };
        }
    };
    return result;
}

test "mouse defaults, overrides, counts and conflict handling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bindings = Bindings{};
    try bindings.validate();
    try std.testing.expect(bindings.bypass(ctrl | shift) and !bindings.bypass(ctrl));
    try std.testing.expect(bindings.lookup(try parse("Shift+Control+BTN_LEFT-2")) == .@"select-word-whitespace");
    try std.testing.expect(bindings.lookup(try parse("BTN_LEFT-5")) == .@"select-row");
    try bindings.set(a, "select-quote", "none");
    try std.testing.expect(bindings.lookup(try parse("BTN_LEFT-3")) == .@"select-word");
    try bindings.set(a, "fullscreen", "BTN_MIDDLE Alt+BTN_RIGHT-2");
    try std.testing.expectError(error.DuplicateMouseBinding, bindings.validate());
    try bindings.set(a, "primary-paste", "none");
    try bindings.validate();
    try std.testing.expect(bindings.lookup(try parse("Alt+BTN_RIGHT-2")) == .fullscreen);
    try bindings.set(a, "maximize", "Shift+BTN_WHEEL_LEFT");
    try std.testing.expectError(error.ReservedMouseModifier, bindings.validate());
    try bindings.set(a, "selection-override-modifiers", "none");
    try bindings.validate();
    try std.testing.expect(!bindings.bypass(shift));
    try std.testing.expect(bindings.lookup(try parse("Shift+BTN_WHEEL_LEFT")) == .maximize);
    try std.testing.expectError(error.InvalidModifier, parse("Control+Control+BTN_LEFT"));
    try bindings.set(a, "minimize", "Mod4+Mod1+BTN_EXTRA-2");
    try bindings.validate();
    try std.testing.expect(bindings.lookup(try parse("Super+Alt+BTN_EXTRA-2")) == .minimize);
    try std.testing.expect(bindings.lookup(try parse("Alt+BTN_EXTRA-2")) == null);
    try std.testing.expectError(error.InvalidModifier, parse("Super+Mod4+BTN_SIDE"));
    try bindings.set(a, "selection-override-modifiers", "Super");
    try std.testing.expectError(error.ReservedMouseModifier, bindings.validate());
    try std.testing.expectError(error.InvalidMouseButton, parse("BTN_UNKNOWN"));
    inline for (.{ "BTN_LEFT-0", "BTN_LEFT-256", "BTN_LEFT--", "BTN_WHEEL_BACK-2" }) |bad|
        try std.testing.expectError(error.InvalidClickCount, parse(bad));
}
