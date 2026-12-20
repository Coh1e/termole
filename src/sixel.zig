const std = @import("std");

pub const defaults = [16]u32{
    0x000000, 0x3333cc, 0xcc2121, 0x33cc33, 0xcc33cc, 0x33cccc, 0xcccc33, 0x878787,
    0x424242, 0x545499, 0x994242, 0x549954, 0x995499, 0x549999, 0x999954, 0xcccccc,
};
pub const Image = struct {
    width: usize,
    height: usize,
    drawn_height: usize,
    pixels: []u32,

    pub fn deinit(self: Image, a: std.mem.Allocator) void {
        a.free(self.pixels);
    }
};

const limit = 10000;
const max_pixels = 16 * 1024 * 1024;

fn number(input: []const u8, pos: *usize) !usize {
    var n: usize = 0;
    while (pos.* < input.len and std.ascii.isDigit(input[pos.*])) : (pos.* += 1) {
        n = n * 10 + (input[pos.*] - '0');
        if (n > 65535) return error.ParameterOverflow;
    }
    return n;
}

fn params(input: []const u8, pos: *usize) ![5]usize {
    var values: [5]usize = @splat(0);
    for (&values) |*v| {
        v.* = try number(input, pos);
        if (pos.* == input.len or input[pos.*] != ';') return values;
        pos.* += 1;
    }
    return error.TooManyParameters;
}

fn rgb(p: [5]usize) u32 {
    var result: u32 = 0;
    if (p[1] == 2) {
        for (p[2..]) |v| result = (result << 8) | @as(u32, @intCast((@as(usize, @min(v, 100)) * 255 + 50) / 100));
    } else {
        // DEC HLS hue starts at blue, with red at 120 degrees.
        const hue: f64 = @floatFromInt((p[2] + 240) % 360);
        const l = @as(f64, @floatFromInt(@min(p[3], 100))) / 100;
        const s = @as(f64, @floatFromInt(@min(p[4], 100))) / 100;
        for ([_]f64{ 0, 8, 4 }) |offset| {
            const k = @mod(offset + hue / 30, 12);
            const channel = l - s * @min(l, 1 - l) * std.math.clamp(@min(k - 3, 9 - k), -1, 1);
            result = (result << 8) | @as(u32, @intFromFloat(@round(channel * 255)));
        }
    }
    return result;
}

const Size = struct { w: usize = 0, h: usize = 0, drawn: usize = 0 };

// Measure before allocation. Bound work independently of area because '$'
// can repaint the same six rows arbitrarily many times.
fn raster(data: []const u8, aspect: usize, transparent: bool, palette: []u32, dest: ?Image) !Size {
    var size = Size{};
    var x: usize = 0;
    var y: usize = 0;
    var sx: usize = 1;
    var sy = aspect;
    var color: usize = 0;
    var budget: usize = max_pixels * 8;
    var i: usize = 0;
    while (i < data.len) {
        var ch = data[i];
        i += 1;
        var count: usize = 1;
        if (ch == '!') {
            count = @max(1, try number(data, &i));
            if (i == data.len) return error.InvalidRepeat;
            ch = data[i];
            i += 1;
            if (ch < '?' or ch > '~') return error.InvalidRepeat;
        }
        switch (ch) {
            '"' => {
                if (x != 0 or y != 0 or size.w != 0 or size.h != 0) return error.InvalidRaster;
                const p = try params(data, &i);
                // Pan and Pad independently replicate rows and columns.
                sy = std.math.clamp(p[0], 1, 5);
                sx = std.math.clamp(p[1], 1, 5);
                size = .{ .w = p[2] * sx, .h = p[3] * sy };
            },
            '#' => {
                const p = try params(data, &i);
                color = @min(p[0], palette.len - 1);
                // Before any raster is allocated, register zero also defines
                // the opaque fill. Later definitions only affect new ink.
                if ((dest != null or (color == 0 and size.w == 0 and size.h == 0)) and
                    (p[1] == 1 or p[1] == 2)) palette[color] = rgb(p);
            },
            '$' => x = 0,
            '-' => {
                x = 0;
                y += 6 * sy;
                size.drawn = y;
                size.h = @max(size.h, y);
            },
            '?'...'~' => {
                const end = x + count * sx;
                const bits = ch - '?';
                const height: usize = 8 - @clz(bits);
                size.w = @max(size.w, end);
                size.h = @max(size.h, y + height * sy);
                size.drawn = @max(size.drawn, y + height * sy);
                const work = count * sx * sy * 6;
                if (work > budget) return error.ImageTooLarge;
                budget -= work;
                if (dest) |image| {
                    for (0..height) |bit| {
                        if ((bits >> @intCast(bit)) & 1 == 0) continue;
                        for (0..sy) |row| {
                            const base = (y + bit * sy + row) * image.width;
                            @memset(image.pixels[base + x .. base + end], 0xff000000 | palette[color]);
                        }
                    }
                }
                x = end;
            },
            else => {},
        }
        if (size.w > limit or size.h > limit or y > limit or size.w * size.h > max_pixels) return error.ImageTooLarge;
    }
    // Only the last six-pixel band can lose its unused transparent rows.
    // A final graphical newline or carriage return leaves the column at zero.
    if (transparent and x != 0 and y + 6 * sy >= size.h) size.h = size.drawn;
    return size;
}

pub const State = struct {
    display: bool = false,
    saved_display: bool = false,
    right: bool = false,
    saved_right: bool = false,
    private: bool = true,
    saved_private: bool = false,
    shared: ?[1024]u32 = null,
    registers: u16 = 1024,
    width: u16 = limit,
    height: u16 = limit,

    pub fn control(self: *State, p: [4]u16, width: u32, height: u32, buf: *[48]u8) ?[]const u8 {
        if (p[1] < 1 or p[1] > 4) return null;
        switch (p[0]) {
            1 => {
                if (p[1] == 2 or p[1] == 3) {
                    self.registers = if (p[1] == 2) 1024 else std.math.clamp(p[2], 2, 1024);
                    self.shared = null;
                }
                return std.fmt.bufPrint(buf, "\x1b[?1;0;{d}S", .{if (p[1] == 4) @as(u16, 1024) else self.registers}) catch unreachable;
            },
            2 => {
                if (p[1] == 2 or p[1] == 3) {
                    self.width = if (p[1] == 2) limit else @min(limit, p[2]);
                    self.height = if (p[1] == 2) limit else @min(limit, p[3]);
                }
                const w = if (p[1] == 4) self.width else @min(width, self.width);
                const h = if (p[1] == 4) self.height else @min(height, self.height);
                return std.fmt.bufPrint(buf, "\x1b[?2;0;{d};{d}S", .{ w, h }) catch unreachable;
            },
            else => return null,
        }
    }
};

pub fn decodeWithState(state: *State, a: std.mem.Allocator, payload: []const u8, colors: [16]u32, background: ?u32) !Image {
    var i: usize = 0;
    const p = try params(payload, &i);
    if (i == payload.len or payload[i] != 'q') return error.NotSixel;
    const data = payload[i + 1 ..];
    const aspect: usize = switch (p[0]) {
        2 => 5,
        3, 4 => 3,
        7...9 => 1,
        else => 2,
    };
    // Only commit shared colors once both validation and allocation succeed.
    var palette: [1024]u32 = if (!state.private and state.shared != null) state.shared.? else @splat(0);
    if (state.private or state.shared == null) @memcpy(palette[0..16], &colors);
    const registers = palette[0..state.registers];
    const transparent = p[1] == 1;
    const size = try raster(data, aspect, transparent, registers, null);
    if (size.w > state.width or size.h > state.height) return error.ImageTooLarge;
    if (size.w == 0 or size.h == 0) return error.EmptyImage;
    const pixels = try a.alloc(u32, size.w * size.h);
    errdefer a.free(pixels);
    @memset(pixels, if (transparent) 0 else 0xff000000 | (background orelse registers[0]));
    const image = Image{ .width = size.w, .height = size.h, .drawn_height = size.drawn, .pixels = pixels };
    _ = try raster(data, aspect, transparent, registers, image);
    if (!state.private) state.shared = palette;
    return image;
}

fn decode(a: std.mem.Allocator, payload: []const u8, colors: [16]u32, background: u32) !Image {
    var state = State{};
    return decodeWithState(&state, a, payload, colors, background);
}

test "sixel transparent layers, repeats, RGB and DEC hue" {
    const image = try decode(std.testing.allocator, "7;1q\"1;1;4;7#1;2;100;0;0!3@$#2;1;0;50;100A-#3@", defaults, 0);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 28), image.pixels.len);
    try std.testing.expectEqualSlices(u32, &.{ 0xffff0000, 0xffff0000, 0xffff0000, 0, 0xff0000ff }, image.pixels[0..5]);
    try std.testing.expectEqual(0xff33cc33, image.pixels[24]);
}

test "opaque fill follows register zero at allocation and shared palette changes across images" {
    var state = State{ .private = false };
    const cases = [_][]const u8{ "7q#0;2;100;0;0?#0;2;0;100;0@", "7;2q?#0@", "7;1q?#0@", "7q?#0@" };
    for (cases, [_]u32{ 0xffff0000, 0xff00ff00, 0, 0xff000000 }, 0..) |data, fill, i| {
        const image = try decodeWithState(&state, std.testing.allocator, data, defaults, if (i == 3) 0 else null);
        defer image.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(u32, &.{ fill, 0xff00ff00 }, image.pixels);
    }
}

test "transparent trim respects scaled bands, overprinting and explicit line endings" {
    const a = std.testing.allocator;
    const cases = [_][]const u8{
        "7;1q\"2;1;1;12@-C$@",
        "7;1q\"2;1;1;12@",
        "7;1q\"2;1;1;12@-@$",
        "7;1q\"2;1;1;12@-",
        "7;1q\"2;1;1;12@-?",
    };
    for (cases, [_]usize{ 18, 24, 24, 24, 12 }) |data, height| {
        const image = try decode(a, data, defaults, 0);
        defer image.deinit(a);
        try std.testing.expectEqual(height, image.height);
    }
    try std.testing.expectError(error.EmptyImage, decode(a, "7;1q\"1;1;4;6!4?", defaults, 0));
}

test "raster attributes scale each axis independently and bound both factors" {
    const a = std.testing.allocator;
    const image = try decode(a, "7;1q\"3;2;3;7#1!2@-#2@", defaults, 0);
    defer image.deinit(a);
    try std.testing.expectEqual(6, image.width);
    try std.testing.expectEqual(21, image.height);
    for (0..21) |y| {
        for (0..6) |x| {
            const expected: u32 = if (y < 3 and x < 4) 0xff3333cc else if (y >= 18 and x < 2) 0xffcc2121 else 0;
            try std.testing.expectEqual(expected, image.pixels[y * 6 + x]);
        }
    }
    const capped = try decode(a, "7q\"65535;99;1;1@", defaults, 0);
    defer capped.deinit(a);
    try std.testing.expectEqual(5, capped.width);
    try std.testing.expectEqual(5, capped.height);
    try std.testing.expectError(error.ImageTooLarge, decode(a, "7q\"3;2;5001;1@", defaults, 0));
}

test "sixel aspect, opaque background and invalid dimensions" {
    const a = std.testing.allocator;
    const image = try decode(a, "q#1?@", defaults, 0x112233);
    defer image.deinit(a);
    try std.testing.expectEqualSlices(u32, &.{ 0xff112233, 0xff3333cc, 0xff112233, 0xff3333cc }, image.pixels);
    try std.testing.expectError(error.ImageTooLarge, decode(a, "q\"1;1;9999;9999", defaults, 0));
    try std.testing.expectError(error.ParameterOverflow, decode(a, "q!9999999999999~", defaults, 0));
    try std.testing.expectError(error.InvalidRepeat, decode(a, "q!7", defaults, 0));
    const clamped = try decode(a, "7q#1024;2;100;0;0#1023@", defaults, 0);
    defer clamped.deinit(a);
    try std.testing.expectEqual(0xffff0000, clamped.pixels[0]);
    try std.testing.expectError(error.NotSixel, decode(a, "$q", defaults, 0));
}
