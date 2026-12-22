const c = @import("ghostty");
const std = @import("std");
const Mouse = @This();

// A report may arrive before the first layout supplies cell metrics.
size: @FieldType(c.input.MouseEncodeOptions, "size") = .{
    .screen = .{ .width = 1, .height = 1 },
    .cell = .{ .width = 1, .height = 1 },
    .padding = .{},
},

last: [128]u8 = undefined,
last_len: usize = 0,

pub const Button = enum(c_uint) {
    left = @backingInt(c.input.MouseButton.left),
    right = @backingInt(c.input.MouseButton.right),
    middle = @backingInt(c.input.MouseButton.middle),
    wheel_up = @backingInt(c.input.MouseButton.four),
    wheel_down = @backingInt(c.input.MouseButton.five),
    wheel_left = @backingInt(c.input.MouseButton.six),
    wheel_right = @backingInt(c.input.MouseButton.seven),
    side = @backingInt(c.input.MouseButton.eight),
    extra = @backingInt(c.input.MouseButton.nine),
};

// Drag reports belong to the oldest button still down. Wheel events are
// instantaneous and never own Win32 capture.
pub const Capture = struct {
    buttons: [5]Button = undefined,
    count: usize = 0,

    pub fn first(self: *const Capture) ?Button {
        return if (self.count == 0) null else self.buttons[0];
    }

    pub fn contains(self: *const Capture, button: Button) bool {
        return std.mem.indexOfScalar(Button, self.buttons[0..self.count], button) != null;
    }

    pub fn press(self: *Capture, button: Button) void {
        switch (button) {
            .left, .right, .middle, .side, .extra => {},
            else => return,
        }
        if (self.contains(button)) return;
        self.buttons[self.count] = button;
        self.count += 1;
    }

    pub fn release(self: *Capture, button: Button) void {
        const i = std.mem.indexOfScalar(Button, self.buttons[0..self.count], button) orelse return;
        self.count -= 1;
        std.mem.copyForwards(Button, self.buttons[i..self.count], self.buttons[i + 1 .. self.count + 1]);
    }
};

pub const Event = struct {
    action: enum { press, release, motion },
    button: ?Button,
    x: i32,
    y: i32,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,

    pub fn withFocus(self: Event, focused: bool) Event {
        if (focused) return self;
        var event = self;
        event.ctrl = false;
        event.alt = false;
        event.shift = false;
        return event;
    }
};

pub fn init() !Mouse {
    return .{};
}
pub fn deinit(self: *Mouse) void {
    self.* = undefined;
}

pub fn resize(self: *Mouse, cols: u16, rows: u16, width: u16, height: u16) !void {
    self.last_len = 0;
    if (cols == 0 or rows == 0 or width == 0 or height == 0) return error.InvalidGeometry;
    self.size = .{ .screen = .{ .width = @as(u32, cols) * width, .height = @as(u32, rows) * height }, .cell = .{ .width = width, .height = height }, .padding = .{} };
}

pub fn trackingEnabled(terminal: *c.Terminal) !bool {
    return terminal.modes.get(.mouse_event_x10) or terminal.modes.get(.mouse_event_normal) or terminal.modes.get(.mouse_event_button) or terminal.modes.get(.mouse_event_any);
}

fn modeEnabled(terminal: *c.Terminal, number: u16) !bool {
    return terminal.modes.get(c.modes.modeFromInt(number, false) orelse return false);
}

// null delegates to local selection/scrolling. An empty report is consumed.
pub fn encode(self: *Mouse, terminal: *c.Terminal, input: Event, buf: []u8) !?[]const u8 {
    const tracking = try trackingEnabled(terminal);
    if (!tracking or input.action != .motion) self.last_len = 0;
    if (!tracking) return null;
    var opts = c.input.MouseEncodeOptions.fromTerminal(terminal, self.size);
    const pressed = input.action != .release and input.button != null;
    opts.any_button_pressed = pressed;
    var flags = c.input.KeyMods{ .ctrl = input.ctrl, .shift = input.shift, .alt = input.alt };

    const pixels = try modeEnabled(terminal, 1016);
    // Classic and urxvt releases use a fixed button code of 3. SGR keeps
    // the original button and modifiers and changes the final byte to 'm'.
    if (input.action == .release and !pixels and !try modeEnabled(terminal, 1006) and !try modeEnabled(terminal, 1005)) flags = .{};

    // libghostty-vt 1.0.1 converts cell coordinates to one-based positions
    // but emits SGR pixel coordinates verbatim.
    const offset: u32 = @intFromBool(pixels);
    var w = std.Io.Writer.fixed(buf);
    try c.input.encodeMouse(&w, .{ .action = switch (input.action) {
        .press => .press,
        .release => .release,
        .motion => .motion,
    }, .button = if (input.button) |b| @fromBackingInt(@intCast(@backingInt(b))) else null, .mods = flags, .pos = .{
        .x = @floatFromInt(@as(u32, @intCast(@max(0, input.x))) + offset),
        .y = @floatFromInt(@as(u32, @intCast(@max(0, input.y))) + offset),
    } }, opts);
    const n = w.end;

    if (input.action == .motion and n <= self.last.len) {
        if (std.mem.eql(u8, self.last[0..self.last_len], buf[0..n])) return &.{};
        @memcpy(self.last[0..n], buf[0..n]);
        self.last_len = n;
    }
    return buf[0..n];
}
