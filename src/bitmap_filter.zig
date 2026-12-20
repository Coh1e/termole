const std = @import("std");

pub const Filter = enum {
    none,
    nearest,
    bilinear,
    impulse,
    box,
    linear,
    cubic,
    gaussian,
    lanczos2,
    lanczos3,
    @"lanczos3-stretched",

    fn sinc(x: f32) f32 {
        if (x == 0) return 1;
        const angle = x * std.math.pi;
        return @sin(angle) / angle;
    }

    fn weight(self: Filter, x: f32) f32 {
        return switch (self) {
            .none, .nearest, .impulse => unreachable,
            .box => if (x <= 0.5) 1 else 0,
            .linear, .bilinear => @max(0, 1 - x),
            .cubic => if (x < 1) 1 + x * x * (1.5 * x - 2.5) else if (x < 2) 2 + x * (-4 + x * (2.5 - 0.5 * x)) else 0,
            .gaussian => @exp(-2 * x * x),
            .lanczos2 => sinc(x) * sinc(x / 2),
            .lanczos3 => sinc(x) * sinc(x / 3),
            .@"lanczos3-stretched" => sinc(x * 0.75) * sinc(x / 3),
        };
    }

    const Sample = @Vector(4, f32);
    const Kernel = struct {
        first: usize,
        weights: []const f32,
        total: f32,

        fn apply(self: Kernel, pixels: anytype, stride: usize) Sample {
            if (self.weights.len == 0) return toFloat(pixels[self.first * stride]);
            var sum: Sample = @splat(0);
            for (self.weights, self.first..) |w, i| sum += toFloat(pixels[i * stride]) * @as(Sample, @splat(w));
            return sum / @as(Sample, @splat(self.total));
        }
    };

    fn kernel(self: Filter, a: std.mem.Allocator, len: usize, dest: usize, index: usize) !Kernel {
        const ratio = @as(f32, @floatFromInt(len)) / @as(f32, @floatFromInt(dest));
        const center = (@as(f32, @floatFromInt(index)) + 0.5) * ratio;
        const nearest = Kernel{ .first = @min(len - 1, @as(usize, @intFromFloat(center))), .weights = &.{}, .total = 1 };
        if (self == .nearest or self == .impulse or dest == len) return nearest;
        const scale = if (self == .bilinear) 1 else ratio;
        const radius: f32 = switch (self) {
            .box => 0.5,
            .bilinear, .linear => 1,
            .cubic, .gaussian, .lanczos2 => 2,
            else => 3,
        };
        const first: usize = @intFromFloat(@max(0, @ceil(center - radius * scale - 0.5)));
        const last = @min(len, @as(usize, @intFromFloat(@floor(center + radius * scale + 0.5))));
        const weights = try a.alloc(f32, last - first);
        var total: f32 = 0;
        for (weights, first..) |*w, i| {
            w.* = self.weight(@abs(@as(f32, @floatFromInt(i)) + 0.5 - center) / scale);
            total += w.*;
        }
        return if (total > 0.00001) .{ .first = first, .weights = weights, .total = total } else nearest;
    }

    const Horizontal = struct {
        src: []const [4]u8,
        sw: usize,
        tmp: []Sample,
        kernels: []const Kernel,

        pub fn rows(self: *const Horizontal, start: usize, end: usize) void {
            for (start..end) |y| {
                const row = self.src[y * self.sw ..];
                for (self.kernels, 0..) |k, x| self.tmp[y * self.kernels.len + x] = k.apply(row, 1);
            }
        }
    };

    const Vertical = struct {
        tmp: []const Sample,
        dw: usize,
        result: [][4]u8,
        kernels: []const Kernel,

        pub fn rows(self: *const Vertical, start: usize, end: usize) void {
            for (start..end) |y| {
                for (0..self.dw) |x| {
                    const v = self.kernels[y].apply(self.tmp[x..], self.dw);
                    const alpha = std.math.clamp(v[3], 0, 255);
                    inline for (0..4) |k| self.result[y * self.dw + x][k] = @intFromFloat(@round(std.math.clamp(v[k], 0, alpha)));
                }
            }
        }
    };

    fn toFloat(pixel: anytype) Sample {
        if (@TypeOf(pixel) == Sample) return pixel;
        return @floatFromInt(@as(@Vector(4, u8), pixel));
    }

    // Keep both passes premultiplied. Negative lobes must not leave RGB in
    // fully transparent pixels or produce channels brighter than alpha.
    pub fn shrink(self: Filter, a: std.mem.Allocator, src: []const [4]u8, sw: usize, dw: usize, dh: usize, workers: ?u32) ![][4]u8 {
        if (self == .none or dw == 0 or dh == 0 or dw > sw or src.len % sw != 0 or dh > src.len / sw) return error.InvalidBitmapSize;
        const sh = src.len / sw;
        const tmp = try a.alloc(Sample, dw * sh);
        defer a.free(tmp);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        const horizontal = try scratch.alloc(Kernel, dw);
        const vertical = try scratch.alloc(Kernel, dh);
        for (horizontal, 0..) |*k, x| k.* = try self.kernel(scratch, sw, dw, x);
        for (vertical, 0..) |*k, y| k.* = try self.kernel(scratch, sh, dh, y);
        const result = try a.alloc([4]u8, dw * dh);
        const run = @import("render_rows.zig").run;
        const first = Horizontal{ .src = src, .sw = sw, .tmp = tmp, .kernels = horizontal };
        const second = Vertical{ .tmp = tmp, .dw = dw, .result = result, .kernels = vertical };
        run(&first, sh, tmp.len / 16384, workers);
        run(&second, dh, result.len / 16384, workers);
        return result;
    }
};

test "offscreen Direct2D bitmap filters preserve alpha and distinguish area from nearest" {
    const a = std.testing.allocator;
    const src = [_][4]u8{ .{ 0, 0, 255, 255 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 255, 255 } };
    inline for (std.meta.tags(Filter)) |kind| {
        if (kind != .none) {
            const out = try kind.shrink(a, &src, 2, 1, 1, null);
            defer a.free(out);
            try std.testing.expectEqual(out[0][2], out[0][3]);
            if (kind == .nearest or kind == .impulse) try std.testing.expectEqual(255, out[0][3]) else try std.testing.expect(out[0][3] == 127 or out[0][3] == 128);
        }
    }
}
