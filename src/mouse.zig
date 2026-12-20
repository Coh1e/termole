const c = @import("ghostty");
const std = @import("std");
const Mouse = @This();

encoder: c.GhosttyMouseEncoder,
event: c.GhosttyMouseEvent,
last: [128]u8 = undefined,
last_len: usize = 0,

pub const Button = enum(c_uint) {
    left = c.GHOSTTY_MOUSE_BUTTON_LEFT,
    right = c.GHOSTTY_MOUSE_BUTTON_RIGHT,
    middle = c.GHOSTTY_MOUSE_BUTTON_MIDDLE,
    wheel_up = c.GHOSTTY_MOUSE_BUTTON_FOUR,
    wheel_down = c.GHOSTTY_MOUSE_BUTTON_FIVE,
    wheel_left = c.GHOSTTY_MOUSE_BUTTON_SIX,
    wheel_right = c.GHOSTTY_MOUSE_BUTTON_SEVEN,
    side = c.GHOSTTY_MOUSE_BUTTON_EIGHT,
    extra = c.GHOSTTY_MOUSE_BUTTON_NINE,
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

fn check(result: c.GhosttyResult) !void {
    if (result != c.GHOSTTY_SUCCESS) return error.MouseEncodingFailed;
}

pub fn init() !Mouse {
    var encoder: c.GhosttyMouseEncoder = null;
    try check(c.ghostty_mouse_encoder_new(null, &encoder));
    errdefer c.ghostty_mouse_encoder_free(encoder);
    var event: c.GhosttyMouseEvent = null;
    try check(c.ghostty_mouse_event_new(null, &event));
    return .{ .encoder = encoder, .event = event };
}

pub fn deinit(self: *Mouse) void {
    c.ghostty_mouse_event_free(self.event);
    c.ghostty_mouse_encoder_free(self.encoder);
    self.* = undefined;
}

pub fn resize(self: *Mouse, cols: u16, rows: u16, width: u16, height: u16) !void {
    self.last_len = 0;
    if (cols == 0 or rows == 0 or width == 0 or height == 0) return error.InvalidGeometry;
    const size = c.GhosttyMouseEncoderSize{
        .size = @sizeOf(c.GhosttyMouseEncoderSize),
        .screen_width = @as(u32, cols) * width,
        .screen_height = @as(u32, rows) * height,
        .cell_width = width,
        .cell_height = height,
    };
    try check(c.ghostty_mouse_encoder_set(self.encoder, c.GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size));
    try check(c.ghostty_mouse_encoder_reset(self.encoder));
}

pub fn trackingEnabled(terminal: c.GhosttyTerminal) !bool {
    var tracking = false;
    try check(c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking));
    return tracking;
}

fn modeEnabled(terminal: c.GhosttyTerminal, number: u16) !bool {
    var mode = c.GhosttyTerminalModeConfig{ .mode = c.ghostty_mode_new(number, false) };
    try check(c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_MODE, &mode));
    return mode.value;
}

// null delegates to local selection/scrolling. An empty report is consumed.
pub fn encode(self: *Mouse, terminal: c.GhosttyTerminal, input: Event, buf: []u8) !?[]const u8 {
    const tracking = try trackingEnabled(terminal);
    if (!tracking or input.action != .motion) self.last_len = 0;
    if (!tracking) return null;
    try check(c.ghostty_mouse_encoder_set_from_terminal(self.encoder, terminal));
    const pressed = input.action != .release and input.button != null;
    try check(c.ghostty_mouse_encoder_set(self.encoder, c.GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &pressed));
    try check(c.ghostty_mouse_event_set_action(self.event, switch (input.action) {
        .press => c.GHOSTTY_MOUSE_ACTION_PRESS,
        .release => c.GHOSTTY_MOUSE_ACTION_RELEASE,
        .motion => c.GHOSTTY_MOUSE_ACTION_MOTION,
    }));
    if (input.button) |button| {
        try check(c.ghostty_mouse_event_set_button(self.event, @backingInt(button)));
    } else try check(c.ghostty_mouse_event_clear_button(self.event));
    var flags: c.GhosttyMods = 0;
    if (input.ctrl) flags |= c.GHOSTTY_MODS_CTRL;
    if (input.alt) flags |= c.GHOSTTY_MODS_ALT;
    if (input.shift) flags |= c.GHOSTTY_MODS_SHIFT;
    const pixels = try modeEnabled(terminal, 1016);
    // Classic and urxvt releases use a fixed button code of 3. SGR keeps
    // the original button and modifiers and changes the final byte to 'm'.
    if (input.action == .release and flags != 0 and !pixels and !try modeEnabled(terminal, 1006) and !try modeEnabled(terminal, 1005)) flags = 0;
    try check(c.ghostty_mouse_event_set_mods(self.event, flags));
    // libghostty-vt 1.0.1 converts cell coordinates to one-based positions
    // but emits SGR pixel coordinates verbatim.
    const offset: u32 = @intFromBool(pixels);
    try check(c.ghostty_mouse_event_set_position(self.event, .{
        .x = @floatFromInt(@as(u32, @intCast(@max(0, input.x))) + offset),
        .y = @floatFromInt(@as(u32, @intCast(@max(0, input.y))) + offset),
    }));
    var n: usize = 0;
    try check(c.ghostty_mouse_encoder_encode(self.encoder, self.event, buf.ptr, buf.len, &n));
    if (input.action == .motion and n <= self.last.len) {
        if (std.mem.eql(u8, self.last[0..self.last_len], buf[0..n])) return &.{};
        @memcpy(self.last[0..n], buf[0..n]);
        self.last_len = n;
    }
    return buf[0..n];
}
