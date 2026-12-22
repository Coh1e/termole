const std = @import("std");
const Clipboard = @import("clipboard.zig");
const Config = @import("config.zig");
const script = @import("script.zig");
const c = @import("sdk");
const Session = @import("session").Session;
const Notice = @import("notify.zig");
const Terminal = @import("vt").Terminal;
const Keyboard = @import("vt").Keyboard;
const Mouse = @import("vt").Mouse;
const MouseBindings = @import("mouse_bindings.zig");
const Regex = @import("regex.zig");
const BindingAction = @import("bindings.zig").Action;
const grid = @import("vt").grid;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const allocator = std.heap.page_allocator;

// Windows SDK propsys.h and propkey.h. Keep the identity scoped to HWND,
// since one server process can host unrelated application groups.
const app_id_key = c.PROPERTYKEY{
    .fmtid = .{ .Data1 = 0x9f4c2855, .Data2 = 0x9f79, .Data3 = 0x4b39, .Data4 = .{ 0xa8, 0xd0, 0xe1, 0xd4, 0x2d, 0xe1, 0xd5, 0xf3 } },
    .pid = 5,
};

fn windowProperties(hwnd: c.HWND) ![*c]c.IPropertyStore {
    const iid = c.GUID{ .Data1 = 0x886d8eeb, .Data2 = 0x8cf2, .Data3 = 0x4446, .Data4 = .{ 0x8d, 0x02, 0xcd, 0xba, 0x1d, 0xbd, 0xcf, 0x99 } };
    var store: ?*anyopaque = null;
    if (c.SHGetPropertyStoreForWindow(hwnd, &iid, &store) < 0 or store == null) return error.WindowProperties;
    return @ptrCast(@alignCast(store.?));
}

fn setAppId(hwnd: c.HWND, id: ?[:0]const u16) !void {
    const store = try windowProperties(hwnd);
    defer release(store);
    var value = c.PROPVARIANT{};
    if (id) |text| {
        value.unnamed_0.unnamed_0.vt = c.VT_LPWSTR;
        value.unnamed_0.unnamed_0.unnamed_0.pwszVal = @constCast(text.ptr);
    }
    if (store.*.lpVtbl.*.SetValue.?(store, &app_id_key, &value) < 0) return error.WindowAppId;
}

fn expectAppId(hwnd: c.HWND, expected: ?[]const u16) !void {
    const store = try windowProperties(hwnd);
    defer release(store);
    var value = c.PROPVARIANT{};
    try std.testing.expect(store.*.lpVtbl.*.GetValue.?(store, &app_id_key, &value) >= 0);
    defer _ = c.PropVariantClear(&value);
    const data = value.unnamed_0.unnamed_0;
    if (expected) |text| {
        try std.testing.expect(data.vt == c.VT_LPWSTR);
        try std.testing.expectEqualSlices(u16, text, std.mem.span(data.unnamed_0.pwszVal));
    } else try std.testing.expect(data.vt == c.VT_EMPTY);
}

test "taskbar identities can change independently and return to shell defaults" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const first = c.CreateWindowExW(0, window_class, wide("one"), c.WS_OVERLAPPEDWINDOW, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(first);
    const second = c.CreateWindowExW(0, window_class, wide("two"), c.WS_OVERLAPPEDWINDOW, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(second);
    try setAppId(first, wide("Termole.First"));
    defer setAppId(first, null) catch {};
    try setAppId(second, wide("Termole.Second"));
    defer setAppId(second, null) catch {};
    try expectAppId(first, wide("Termole.First"));
    try setAppId(first, wide("Termole.Updated"));
    try expectAppId(first, wide("Termole.Updated"));
    try setAppId(first, null);
    try expectAppId(first, null);
    try expectAppId(second, wide("Termole.Second"));
}

fn release(ptr: anytype) void {
    if (ptr == null) return;
    const obj: [*c]c.IUnknown = @ptrCast(ptr);
    _ = obj.*.lpVtbl.*.Release.?(obj);
}

// The Direct2D target uses 96 DPI so drawing coordinates are physical pixels.
// Round a single cell once, then use integer multiples for every grid boundary.
fn frameStyle(cfg: *const Config, maximized: bool) u32 {
    if (cfg.decorations == .none) return @as(u32, 0x80000000) | c.WS_SYSMENU | c.WS_MINIMIZEBOX | c.WS_MAXIMIZEBOX;
    if (cfg.customCaption() or (maximized and cfg.hide_when_maximized)) return @as(u32, c.WS_OVERLAPPEDWINDOW) & ~@as(u32, c.WS_CAPTION);
    return c.WS_OVERLAPPEDWINDOW;
}

extern "user32" fn IsWindowArranged(hwnd: c.HWND) c.BOOL;
// ID2D1DeviceContext inherits the ID2D1RenderTarget methods used by Renderer.
extern "d2d1" fn D2D1CreateDeviceContext(surface: [*c]c.IDXGISurface, properties: ?*const anyopaque, context: *[*c]c.ID2D1RenderTarget) c.HRESULT;

// Keep absolute increments in their original units across DPI and config
// changes. A percentage scales both the base font and previous increments.
const Zoom = struct {
    factor: f64 = 1,
    points: f64 = 0,
    pixels: f64 = 0,

    fn adjust(self: Zoom, step: Config.FontAdjustment, direction: i32) Zoom {
        if (direction == 0) return .{};
        var next = self;
        const sign: f64 = if (direction > 0) 1 else -1;
        switch (step) {
            .points => |n| next.points += sign * n,
            .pixels => |n| next.pixels += sign * n,
            .percent => |n| {
                const scale = 1 + n / 100;
                const multiplier = if (direction > 0) scale else 1 / scale;
                next.factor *= multiplier;
                next.points *= multiplier;
                next.pixels *= multiplier;
            },
        }
        return next;
    }

    fn physical(self: Zoom, dpi: u32, base: f32) f32 {
        return self.fontSize(dpi, dpi, base, false);
    }

    fn fontSize(self: Zoom, dpi: u32, base_dpi: u32, base: f32, pixels: bool) f32 {
        const scale = @as(f64, @floatFromInt(dpi)) / 96;
        const base_scale = @as(f64, @floatFromInt(base_dpi)) / 96;
        const px = base * self.factor * base_scale + self.points * 96 / 72 * scale + self.pixels;
        return @floatCast(std.math.clamp(px, if (pixels) @as(f64, 1) else 16.37 * 0.15, 384 * base_scale));
    }
};

const Metrics = struct {
    dpi: u32,
    font_dpi: u32,
    pixel_dpi: u32,
    zoom: Zoom,
    // The first usable face can have a different size and unit from the
    // first configured family. Keep its unzoomed values for limit checks.
    base_size: f32,
    base_pixels: bool,
    ratio: f32,
    width: u16,
    height: u16,
    pad: Config.Padding = .{},
    border_width: u16 = 0,
    border: u16 = 0,
    caption_height: u16 = 0,
    caption: u16 = 0,
    button: u16 = 0,
    hide_border_maximized: bool = false,
    left: u16 = 0,
    top: u16 = 0,
    font: f32,
    stroke: f32,

    fn scaled(dpi: u32, zoom: Zoom, font_px: f32) Metrics {
        return fromDpi(dpi, dpi, zoom, &.{ .font_px = font_px });
    }

    fn forWindow(hwnd: c.HWND, suggested: ?*const c.RECT, dpi: u32, zoom: Zoom, cfg: *const Config) Metrics {
        if (!cfg.dpi_aware) return fromDpi(dpi, dpi, zoom, cfg);
        const monitor = if (suggested) |rect| c.MonitorFromRect(rect, c.MONITOR_DEFAULTTONEAREST) else c.MonitorFromWindow(hwnd, c.MONITOR_DEFAULTTONEAREST);
        var x: u32 = 0;
        var y: u32 = 0;
        const raw = if (monitor != null and c.GetDpiForMonitor(monitor, c.MDT_RAW_DPI, &x, &y) >= 0 and y >= 48 and y <= 960) y else dpi;
        return fromDpi(dpi, raw, zoom, cfg);
    }

    fn fromDpi(dpi: u32, raw: u32, zoom: Zoom, cfg: *const Config) Metrics {
        const actual = std.math.clamp(dpi, 48, 960);
        const points = if (cfg.dpi_aware) raw else actual;
        const pixels = if (cfg.dpi_aware) @as(u32, 96) else actual;
        var result = Metrics{
            .dpi = actual,
            .font_dpi = points,
            .pixel_dpi = pixels,
            .zoom = zoom,
            .base_size = cfg.font_px,
            .base_pixels = cfg.font_pixels,
            .ratio = undefined,
            .width = 0,
            .height = 0,
            .font = undefined,
            .stroke = undefined,
        };
        result.measureSize();
        result.setPadding(.{}) catch unreachable;
        return result;
    }

    fn sizeAt(self: Metrics, zoom: Zoom) f32 {
        return zoom.fontSize(self.font_dpi, if (self.base_pixels) self.pixel_dpi else self.font_dpi, self.base_size, self.base_pixels);
    }

    fn measureSize(self: *Metrics) void {
        const dpi = if (self.base_pixels) self.pixel_dpi else self.font_dpi;
        self.font = self.sizeAt(self.zoom);
        self.ratio = self.font / (@as(f32, @floatFromInt(dpi)) / 96 * self.base_size);
        self.stroke = @max(1, @round(self.font / 16.37));
    }

    fn setPadding(self: *Metrics, logical: Config.Padding) !void {
        var pad = logical;
        inline for (.{ "left", "top", "right", "bottom" }) |side| {
            const px = (@as(u32, @field(logical, side)) * self.dpi + 48) / 96;
            if (px > 32767) return error.InvalidPadding;
            @field(pad, side) = @intCast(px);
        }
        self.pad = pad;
        self.left = pad.left;
        self.top = pad.top;
    }

    fn setFrame(self: *Metrics, cfg: *const Config) !void {
        try self.setPadding(cfg.layout.pad);
        self.border = 0;
        self.caption = 0;
        self.hide_border_maximized = cfg.hide_when_maximized;
        const px = if (cfg.decorations == .none) 0 else (@as(u64, cfg.border_width) * self.dpi + 48) / 96;
        if (px > 32767 - @max(self.pad.left, self.pad.right, self.pad.top, self.pad.bottom)) return error.InvalidBorderWidth;
        self.border_width = @intCast(px);
        const height = if (cfg.customCaption()) (@as(u64, cfg.caption_size orelse 26) * self.dpi + 48) / 96 else 0;
        const button = (@as(u64, cfg.button_width orelse 26) * self.dpi + 48) / 96;
        if (height + px + self.pad.top > 32767 or button > 32767) return error.InvalidCaptionSize;
        self.caption_height = @intCast(height);
        self.button = @intCast(button);
        self.applyBorder(false, false);
    }

    fn applyBorder(self: *Metrics, fullscreen: bool, maximized: bool) void {
        const border = if (fullscreen or (maximized and self.hide_border_maximized)) 0 else self.border_width;
        const caption = if (fullscreen or (maximized and self.hide_border_maximized)) 0 else self.caption_height;
        if (self.border == border and self.caption == caption) return;
        self.pad.top = self.pad.top - self.caption + caption;
        self.caption = caption;
        inline for (.{ "left", "top", "right", "bottom" }) |side| {
            @field(self.pad, side) = @field(self.pad, side) - self.border + border;
        }
        self.border = border;
        self.left = self.pad.left;
        self.top = self.pad.top;
    }

    fn alignGrid(self: *Metrics, w: u16, h: u16, fullscreen: bool, maximized: bool) void {
        self.applyBorder(fullscreen, maximized);
        const p = self.pad;
        const center = switch (p.mode) {
            .never => false,
            .always => true,
            .fullscreen => fullscreen,
            .maximized_or_fullscreen => maximized or fullscreen,
        };
        self.left = p.left;
        self.top = p.top;
        if (center) {
            self.left += (w -| p.left -| p.right -| self.cols(w) * self.width) / 2;
            self.top += (h -| p.top -| p.bottom -| self.rows(h) * self.height) / 2;
        }
    }

    fn cols(self: Metrics, pixels: u16) u16 {
        return @max(1, (pixels -| self.pad.left -| self.pad.right) / self.width);
    }

    fn rows(self: Metrics, pixels: u16) u16 {
        return @max(1, (pixels -| self.pad.top -| self.pad.bottom) / self.height);
    }

    fn clientSize(self: Metrics, configured: ?Config.WindowSize) !struct { width: u16, height: u16 } {
        const size = configured orelse Config.WindowSize{ .unit = .chars, .width = 80, .height = 24 };
        const width = switch (size.unit) {
            .chars => @as(u32, size.width) * self.width + self.pad.left + self.pad.right,
            .pixels => (@as(u32, size.width) * self.dpi + 48) / 96,
        };
        const height = switch (size.unit) {
            .chars => @as(u32, size.height) * self.height + self.pad.top + self.pad.bottom,
            .pixels => (@as(u32, size.height) * self.dpi + 48) / 96,
        };
        if (width == 0 or height == 0 or width > 32767 or height > 32767) return error.InvalidWindowSize;
        return .{ .width = @intCast(width), .height = @intCast(height) };
    }

    fn snapEdge(low: *i32, high: *i32, first: i32, step: u16, move_low: bool) void {
        const extent = @as(i64, high.*) - low.*;
        const extra: i64 = @max(0, extent - first);
        const span = first + @divFloor(extra + step / 2, step) * step;
        if (move_low) low.* = std.math.cast(i32, high.* - span) orelse low.* else high.* = std.math.cast(i32, low.* + span) orelse high.*;
    }

    fn snapRect(self: Metrics, edge: usize, rect: *c.RECT, style: u32) !void {
        const one = try self.framedRect(.{ .unit = .chars, .width = 1, .height = 1 }, style);
        switch (edge) {
            c.WMSZ_LEFT, c.WMSZ_TOPLEFT, c.WMSZ_BOTTOMLEFT => snapEdge(&rect.left, &rect.right, one.right - one.left, self.width, true),
            c.WMSZ_RIGHT, c.WMSZ_TOPRIGHT, c.WMSZ_BOTTOMRIGHT => snapEdge(&rect.left, &rect.right, one.right - one.left, self.width, false),
            else => {},
        }
        switch (edge) {
            c.WMSZ_TOP, c.WMSZ_TOPLEFT, c.WMSZ_TOPRIGHT => snapEdge(&rect.top, &rect.bottom, one.bottom - one.top, self.height, true),
            c.WMSZ_BOTTOM, c.WMSZ_BOTTOMLEFT, c.WMSZ_BOTTOMRIGHT => snapEdge(&rect.top, &rect.bottom, one.bottom - one.top, self.height, false),
            else => {},
        }
    }

    fn framedRect(self: Metrics, configured: ?Config.WindowSize, style: u32) !c.RECT {
        const size = try self.clientSize(configured);
        var rect = c.RECT{ .right = size.width, .bottom = size.height };
        if (c.AdjustWindowRectExForDpi(&rect, style, 0, 0, self.dpi) == 0) return error.WindowGeometry;
        return rect;
    }
};

test "resize snaps only dragged edges with DPI and asymmetric padding" {
    var m = Metrics.scaled(144, .{}, 16);
    m.width = 11;
    m.height = 20;
    try m.setPadding(.{ .left = 1, .right = 4, .top = 2, .bottom = 5 });
    const original = try m.framedRect(null, c.WS_OVERLAPPEDWINDOW);
    var r = original;
    r.left -= 4;
    r.top += 9;
    try m.snapRect(c.WMSZ_TOPLEFT, &r, c.WS_OVERLAPPEDWINDOW);
    try std.testing.expectEqual(original, r);
    r.right += 6;
    r.bottom += 12;
    try m.snapRect(c.WMSZ_RIGHT, &r, c.WS_OVERLAPPEDWINDOW);
    try std.testing.expectEqual(original.right + 11, r.right);
    try std.testing.expectEqual(original.bottom + 12, r.bottom);
    try m.snapRect(c.WMSZ_BOTTOMRIGHT, &r, c.WS_OVERLAPPEDWINDOW);
    try std.testing.expectEqual(original.bottom + 20, r.bottom);
    try std.testing.expect(r.left == original.left and r.top == original.top);
}

test "asymmetric padding remains stable through resize and fullscreen" {
    var m = Metrics.scaled(144, .{}, 16);
    m.width = 10;
    m.height = 20;
    try m.setPadding(.{ .left = 1, .top = 3, .right = 6, .bottom = 8, .mode = .fullscreen });
    const size = try m.clientSize(null);
    try std.testing.expect(size.width == 811 and size.height == 497);
    for (0..2) |_| {
        m.alignGrid(820, 512, true, false);
        try std.testing.expect(m.left == 6 and m.top == 12 and m.cols(820) == 80 and m.rows(512) == 24);
    }
    m.alignGrid(820, 512, false, true);
    try std.testing.expect(m.left == 2 and m.top == 5);
    m.pad.mode = .maximized_or_fullscreen;
    m.alignGrid(820, 512, false, true);
    try std.testing.expect(m.left == 6 and m.top == 12);
    m.alignGrid(1, 1, true, false);
    try std.testing.expect(m.left == 2 and m.top == 5 and m.cols(1) == 1);
    try std.testing.expectError(error.InvalidPadding, m.setPadding(.{ .left = 65535 }));
}

test "zoom increments retain their units across DPI, step changes and reset" {
    const initial = Zoom{};
    const point = initial.adjust(.{ .points = 0.5 }, 1);
    try std.testing.expectEqual(@as(f32, 31), point.physical(144, 20));
    try std.testing.expectApproxEqAbs(@as(f32, 20.666666), point.physical(96, 20), 0.00001);
    const pixel = point.adjust(.{ .pixels = 4 }, 1);
    try std.testing.expectEqual(@as(f32, 35), pixel.physical(144, 20));
    try std.testing.expectApproxEqAbs(@as(f32, 45.33333), pixel.physical(192, 20), 0.00001);
    const percent = Config.FontAdjustment{ .percent = 7.5 };
    const larger = pixel.adjust(percent, 1);
    try std.testing.expectEqual(@as(f32, 37.625), larger.physical(144, 20));
    try std.testing.expectEqual(@as(f32, 35), larger.adjust(percent, -1).physical(144, 20));
    try std.testing.expectEqual(@as(f32, 30), larger.adjust(percent, 0).physical(144, 20));
    try std.testing.expectEqual(@as(f32, 24), initial.adjust(.{ .pixels = 4 }, 1).physical(96, 20));
    try std.testing.expectEqual(@as(f32, 28), initial.adjust(.{ .pixels = 4 }, 1).physical(96, 24));
    try std.testing.expect(initial.adjust(.{ .pixels = 32767 }, -1).physical(96, 20) > 0);
}

test "fractional DPI and zoom round trip the initial grid" {
    var renderer = try Renderer.init(Metrics.scaled(96, .{}, 16.37), wide("Consolas"));
    defer renderer.deinit();
    for ([_]u32{ 96, 120, 144, 168, 192, 288 }) |dpi| {
        for ([_]f64{ 0.5, 1, 1.1, 2, 3 }) |factor| {
            var m = Metrics.scaled(dpi, .{ .factor = factor }, 16.37);
            const baseline = (try renderer.styles[0].faces[0].measure(&m, .{})).baseline;
            try std.testing.expect(baseline > 0 and baseline <= @as(f32, @floatFromInt(m.height)));
            const chars = try m.clientSize(try Config.WindowSize.fromString("109x31", false));
            try std.testing.expectEqual(@as(u16, 109), m.cols(chars.width));
            try std.testing.expectEqual(@as(u16, 31), m.rows(chars.height));
            const pixels = try m.clientSize(try Config.WindowSize.fromString("640x480", true));
            try std.testing.expectEqual(640 * dpi / 96, pixels.width);
            try std.testing.expectEqual(480 * dpi / 96, pixels.height);
            try std.testing.expectError(error.InvalidWindowSize, m.clientSize(try Config.WindowSize.fromString("32767x30", false)));
            try std.testing.expectEqual(@as(u16, 80), m.cols(80 * m.width + 2 * m.left));
            try std.testing.expectEqual(@as(u16, 24), m.rows(24 * m.height + 2 * m.top));
            try std.testing.expectEqual(@as(u16, 1), m.cols(0));
            try std.testing.expectEqual(@as(u16, 1), m.rows(0));
        }
    }
}

test "DirectWrite chooses installed faces and keeps one grid across fallback styles" {
    const m = Metrics.scaled(96, .{}, 20);
    var renderer = try Renderer.init(m, wide("TermoleMissingFont, Consolas, Segoe UI Emoji"));
    defer renderer.deinit();
    try std.testing.expectEqual(2, renderer.styles[0].count);
    try std.testing.expectEqual(11, renderer.metrics.width);
    try std.testing.expectEqual(0, renderer.styles[0].faces[0].glyph(0x1f600));
    for (0..4) |style| {
        try std.testing.expect(renderer.formatFor(wide("A"), style) == renderer.styles[style].faces[0].format);
        try std.testing.expect(renderer.formatFor(wide("😀"), style) == renderer.styles[style].faces[1].format);
        try std.testing.expect(!renderer.faceFor(wide("©︎"), style).color_layers);
        try std.testing.expect(renderer.faceFor(wide("©️"), style).color_layers);
        try std.testing.expect(renderer.faceFor(wide("👩🏽‍💻"), style).color_layers);
    }
    var courier = try Renderer.init(m, wide("Courier New"));
    defer courier.deinit();
    try std.testing.expectEqual(12, courier.metrics.width);
    var fallback = try Renderer.init(m, wide("TermoleMissingFont"));
    defer fallback.deinit();
    try std.testing.expect(fallback.faceFor(wide("©️"), 0).color_layers);
    try std.testing.expect(!fallback.faceFor(wide("©︎"), 0).color_layers);
    try std.testing.expectEqual(renderer.metrics, fallback.metrics);
}

test "grid spacing and decoration geometry follow zoom and preserve cell boundaries" {
    var cfg = Config{ .font_px = 20 };
    cfg.layout = .{
        .line_height = .{ .size = 32, .pixels = true },
        .spacing = .{ .size = 3, .pixels = true },
        .x = .{ .size = -1.5 },
        .y = .{ .size = 3, .pixels = true },
        .underline = .{ .size = 2, .pixels = true },
        .underline_offset = .{ .size = 1.5 },
        .strike = .{ .size = 3, .pixels = true },
    };
    var renderer = try Renderer.initConfigured(Metrics.scaled(96, .{}, cfg.font_px), &cfg);
    defer renderer.deinit();
    const m = renderer.metrics;
    try std.testing.expectEqual(14, m.width);
    try std.testing.expectEqual(32, m.height);
    const p = renderer.placement;
    try std.testing.expect(p.dx == -2 and p.dy == 3);
    try std.testing.expect(p.underline == p.baseline + 2 and p.underline_height == 2 and p.strike_height == 3);
    const face = renderer.styles[0].faces[0];
    var zoomed = Metrics.scaled(144, .{ .factor = 1.5 }, cfg.font_px);
    const placement = try face.measure(&zoomed, cfg.layout);
    try std.testing.expectEqual(48, zoomed.height);
    try std.testing.expect(placement.dx == -3 and placement.dy == 3);
    cfg.layout.spacing.size = -200;
    cfg.layout.underline_offset.?.size = 400;
    const clamped = try face.measure(&zoomed, cfg.layout);
    try std.testing.expectEqual(1, zoomed.width);
    try std.testing.expectEqual(46, clamped.underline);
    cfg.layout.line_height.?.size = 32767;
    try std.testing.expectError(error.FontMetrics, face.measure(&zoomed, cfg.layout));
}

test "DirectWrite keeps requested weight and slant per face across automatic and explicit variants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config{};
    try cfg.set(a, "main", "font", .{ .str = "Consolas:weight=medium, Courier New:weight=black:slant=oblique" });
    const original = cfg;
    for ([_][]const u8{ "weight=regular:weight=bold", "slant=roman:slant=italic", "weight=other", "slant=" }) |bad| {
        try std.testing.expectError(error.InvalidFont, cfg.set(a, "main", "font", .{ .str = try std.fmt.allocPrint(a, "Consolas:{s}", .{bad}) }));
        try std.testing.expect(cfg.sameFonts(&original));
    }
    try cfg.set(a, "main", "font", .{ .str = "Consolas:weight=semibold, Courier New:weight=black:slant=oblique" });
    try std.testing.expect(!cfg.sameFonts(&original));
    try cfg.set(a, "main", "font-bold-italic", .{ .str = "Consolas, Courier New:weight=light:slant=roman" });
    var renderer = try Renderer.initConfigured(Metrics.scaled(96, .{}, cfg.font_px), &cfg);
    defer renderer.deinit();
    for (&renderer.styles, [_]u32{ 600, 700, 600, 300 }, [_]u32{ 0, 0, 2, 0 }, 0..) |*list, weight, slant, i| {
        try std.testing.expectEqual(2, list.count);
        const primary = list.faces[0].format;
        const fallback = list.faces[1].format;
        try std.testing.expectEqual(weight, primary.*.lpVtbl.*.GetFontWeight.?(primary));
        try std.testing.expectEqual(slant, primary.*.lpVtbl.*.GetFontStyle.?(primary));
        try std.testing.expectEqual(if (i == 3) @as(u32, 300) else 900, fallback.*.lpVtbl.*.GetFontWeight.?(fallback));
        try std.testing.expectEqual(if (i == 3) @as(u32, 0) else 1, fallback.*.lpVtbl.*.GetFontStyle.?(fallback));
    }
}

test "per-family points and pixels follow configured positions across missing faces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config{ .dpi_aware = true };
    try cfg.set(a, "main", "font", .{ .str = "TermoleMissingFont:size=12, Consolas:pixelsize=18, Courier New:size=9" });
    try cfg.set(a, "main", "font-bold", .{ .str = "Consolas:size=10:weight=bold, Courier New:pixelsize=15" });
    var renderer = try Renderer.initConfigured(Metrics.fromDpi(144, 192, .{}, &cfg), &cfg);
    defer renderer.deinit();
    try std.testing.expectEqual(@as(f32, 18), renderer.metrics.font);
    for (renderer.styles, [_]f32{ 24, 15, 24, 24 }, 0..) |style, expected, index| {
        try std.testing.expectEqual(2, style.count);
        const format = style.faces[1].format;
        try std.testing.expectEqual(expected, format.*.lpVtbl.*.GetFontSize.?(format));
        try std.testing.expectEqual(if (index == 3) @as(u32, 700) else 400, format.*.lpVtbl.*.GetFontWeight.?(format));
    }
    const original = cfg;
    try std.testing.expectError(error.InvalidFont, cfg.set(a, "main", "font", .{ .str = "Consolas:size=10,Courier New:pixelsize=0" }));
    try std.testing.expect(cfg.sameFonts(&original));
    try cfg.set(a, "main", "font", .{ .str = "TermoleMissingFont:size=12, Consolas:pixelsize=18, Courier New:size=10" });
    try std.testing.expect(!cfg.sameFonts(&original));
}

test "raw monitor DPI sizes points independently of shell scaling and pixel variants" {
    var cfg = Config{ .font_px = 16 };
    const system = Metrics.fromDpi(144, 192, .{}, &cfg);
    try std.testing.expectEqual(@as(f32, 24), system.font);
    cfg.dpi_aware = true;
    const physical = Metrics.fromDpi(144, 192, .{}, &cfg);
    try std.testing.expectEqual(@as(f32, 32), physical.font);
    try std.testing.expectEqual(system.pad, physical.pad);
    cfg.font_pixels = true;
    cfg.variants[0] = .{ .family = wide("Consolas"), .size = 16 };
    cfg.variants[1] = .{ .family = wide("Consolas"), .size = 18, .pixels = true };
    const fixed = Metrics.fromDpi(144, 192, .{}, &cfg);
    try std.testing.expectEqual(@as(f32, 16), fixed.font);
    try std.testing.expectEqual(@as(f32, 22), Metrics.fromDpi(144, 192, .{ .points = 1.5, .pixels = 2 }, &cfg).font);
    var r = try Renderer.initConfigured(fixed, &cfg);
    defer r.deinit();
    for ([_]f32{ 16, 32, 18, 16 }, 0..) |size, index| {
        const format = r.formatFor(wide("A"), index);
        try std.testing.expectEqual(size, format.*.lpVtbl.*.GetFontSize.?(format));
    }
    cfg.dpi_aware = false;
    try std.testing.expectEqual(@as(f32, 24), Metrics.fromDpi(144, 192, .{}, &cfg).font);
}

test "font overrides preserve the base grid and allow a regular face in bold cells" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cfg = Config{};
    const m = Metrics.scaled(96, .{}, cfg.font_px);
    var regular = try Renderer.initConfigured(m, &cfg);
    defer regular.deinit();
    try cfg.set(a, "main", "font-bold", .{ .str = "Consolas" });
    try cfg.set(a, "main", "font-italic", .{ .str = "Missing, Courier New:size=12:slant=italic" });
    try cfg.set(a, "main", "font-bold-italic", .{ .str = "TermoleMissingFont" });
    const saved = cfg;
    try std.testing.expectError(error.InvalidFont, cfg.set(a, "main", "font-italic", .{ .str = "Courier New:size=nan" }));
    try std.testing.expect(cfg.sameFonts(&saved) and !cfg.sameFonts(&.{}));
    var custom = try Renderer.initConfigured(m, &cfg);
    defer custom.deinit();
    try std.testing.expectEqual(regular.metrics, custom.metrics);
    const bold = custom.formatFor(wide("A"), 1);
    const italic = custom.formatFor(wide("B"), 2);
    const both = custom.formatFor(wide("C"), 3);
    try std.testing.expectEqual(400, bold.*.lpVtbl.*.GetFontWeight.?(bold));
    try std.testing.expectApproxEqAbs(@as(f32, 16), italic.*.lpVtbl.*.GetFontSize.?(italic), 0.001);
    try std.testing.expectEqual(2, italic.*.lpVtbl.*.GetFontStyle.?(italic));
    try std.testing.expectEqual(700, both.*.lpVtbl.*.GetFontWeight.?(both));
    try std.testing.expectEqual(2, both.*.lpVtbl.*.GetFontStyle.?(both));
    try std.testing.expect(!custom.styles[0].faces[0].covers(wide("A😀")));
    try std.testing.expect(custom.styles[0].faces[0].covers(wide("e\u{0301}")));
}

const Placement = struct {
    baseline: f32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    underline: f32 = 0,
    underline_height: f32 = 1,
    // Cursor geometry uses the font before text-specific thickness and clipping.
    underline_origin: f32 = 0,
    font_underline_height: f32 = 1,
    strike: f32 = 0,
    strike_height: f32 = 1,
};

const FontFamily = struct {
    fn presentation(text: []const u16) ?bool {
        if (text.len < 2) return null;
        for (text) |unit| switch (unit) {
            0xfe0e => return false,
            0xfe0f => return true,
            else => {},
        };
        return null;
    }
    antialias: bool = true,
    color_layers: bool = false,
    bitmap_ppem: u16 = 0,
    bitmap_first: u16 = 0,
    bitmap_last: u16 = 65535,
    face: [*c]c.IDWriteFontFace = null,
    format: [*c]c.IDWriteTextFormat = null,
    typography: [*c]c.IDWriteTypography = null,

    fn textLayout(self: *const FontFamily, factory: [*c]c.IDWriteFactory, text: []const u16, width: f32, height: f32) ![*c]c.IDWriteTextLayout {
        var layout: [*c]c.IDWriteTextLayout = null;
        const n: u32 = @intCast(text.len);
        if (factory.*.lpVtbl.*.CreateTextLayout.?(factory, text.ptr, n, self.format, width, height, &layout) < 0) return error.TextLayout;
        errdefer release(layout);
        if (self.typography != null and layout.*.lpVtbl.*.SetTypography.?(layout, self.typography, .{ .length = n }) < 0)
            return error.FontFeatures;
        return layout;
    }

    fn drawText(self: *const FontFamily, factory: [*c]c.IDWriteFactory, rt: [*c]c.ID2D1RenderTarget, brush: [*c]c.ID2D1Brush, text: []const u16, rect: c.D2D1_RECT_F, flags: c.D2D1_DRAW_TEXT_OPTIONS) void {
        const api = rt.*.lpVtbl.*;
        if (self.typography != null) {
            if (self.textLayout(factory, text, rect.right - rect.left, rect.bottom - rect.top)) |layout| {
                defer release(layout);
                api.DrawTextLayout.?(rt, .{ .x = rect.left, .y = rect.top }, layout, brush, flags);
                return;
            } else |_| {}
        }
        api.DrawTextA.?(rt, text.ptr, @intCast(text.len), self.format, &rect, brush, flags, 0);
    }

    fn draw(self: *const FontFamily, r: *Renderer, text: []const u16, rect: c.D2D1_RECT_F, options: c.D2D1_DRAW_TEXT_OPTIONS) void {
        const rt = r.target;
        const api = rt.*.lpVtbl.*;
        const old = if (!self.antialias) api.GetTextAntialiasMode.?(rt) else null;
        if (old != null) api.SetTextAntialiasMode.?(rt, c.D2D1_TEXT_ANTIALIAS_MODE_ALIASED);
        defer if (old) |mode| api.SetTextAntialiasMode.?(rt, mode);
        const flags = if (presentation(text) == false) options else options | c.D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT;
        self.drawText(r.text_factory, rt, @ptrCast(r.brush), text, rect, flags);
    }

    fn bitmapSize(self: *FontFamily, requested: f32) u16 {
        const api = self.face.*.lpVtbl.*;
        var best: u16 = 0;
        inline for (.{ "CBLC", "EBLC", "sbix" }) |tag| {
            var data: ?*const anyopaque = null;
            var size: u32 = 0;
            var context: ?*anyopaque = null;
            var found: c.BOOL = 0;
            if (api.TryGetFontTable.?(self.face, std.mem.readInt(u32, tag, .little), &data, &size, &context, &found) >= 0 and found != 0) {
                defer api.ReleaseFontTable.?(self.face, context);
                if (data != null and size >= 8) {
                    const bytes = @as([*]const u8, @ptrCast(data.?))[0..size];
                    const sbix = comptime std.mem.eql(u8, tag, "sbix");
                    const stride = if (sbix) 4 else 48;
                    const count = @min(std.mem.readInt(u32, bytes[4..8], .big), (size - 8) / stride);
                    for (0..count) |i| {
                        const entry = bytes[8 + i * stride ..];
                        const ppem: u16 = if (sbix) blk: {
                            const offset = std.mem.readInt(u32, entry[0..4], .big);
                            if (offset > size - 2) continue;
                            break :blk std.mem.readInt(u16, bytes[offset..][0..2], .big);
                        } else entry[45];
                        if (ppem == 0 or ppem > 1024) continue;
                        if (best == 0 or @abs(@as(f32, @floatFromInt(ppem)) - requested) < @abs(@as(f32, @floatFromInt(best)) - requested)) {
                            best = ppem;
                            self.bitmap_first = if (sbix) 0 else std.mem.readInt(u16, entry[40..42], .big);
                            self.bitmap_last = if (sbix) 65535 else std.mem.readInt(u16, entry[42..44], .big);
                        }
                    }
                }
            }
        }
        return if (@as(f32, @floatFromInt(best)) > requested) best else 0;
    }

    // A color font can also contain ordinary monochrome glyphs. Check the
    // OpenType COLR base records before suppressing ink in the blink off phase.
    fn colorBase(self: FontFamily, index: u16) bool {
        if (!self.color_layers or index == 0) return false;
        const api = self.face.*.lpVtbl.*;
        var data: ?*const anyopaque = null;
        var size: u32 = 0;
        var context: ?*anyopaque = null;
        var found: c.BOOL = 0;
        if (api.TryGetFontTable.?(self.face, std.mem.readInt(u32, "COLR", .little), &data, &size, &context, &found) < 0 or found == 0) return false;
        defer api.ReleaseFontTable.?(self.face, context);
        if (data == null or size < 14) return false;
        const bytes = @as([*]const u8, @ptrCast(data.?))[0..size];
        const count = std.mem.readInt(u16, bytes[2..4], .big);
        const start = std.mem.readInt(u32, bytes[4..8], .big);
        if (hasBase(bytes, start, count, index)) return true;
        if (size < 18 or std.mem.readInt(u16, bytes[0..2], .big) != 1) return false;
        const list = std.mem.readInt(u32, bytes[14..18], .big);
        if (list == 0 or list > size - 4) return false;
        return hasBase(bytes, list + 4, std.mem.readInt(u32, bytes[list..][0..4], .big), index);
    }

    fn hasBase(bytes: []const u8, offset: usize, count: usize, index: u16) bool {
        if (offset > bytes.len or count > (bytes.len - offset) / 6) return false;
        var low: usize = 0;
        var high = count;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const id = std.mem.readInt(u16, bytes[offset + mid * 6 ..][0..2], .big);
            if (id == index) return true;
            if (id < index) low = mid + 1 else high = mid;
        }
        return false;
    }

    fn hasColorLayers(self: FontFamily) bool {
        const api = self.face.*.lpVtbl.*;
        for ([_]*const [4]u8{ "COLR", "CBDT", "sbix", "SVG " }) |tag| {
            var data: ?*const anyopaque = null;
            var size: u32 = 0;
            var context: ?*anyopaque = null;
            var found: c.BOOL = 0;
            if (api.TryGetFontTable.?(self.face, std.mem.readInt(u32, tag, .little), &data, &size, &context, &found) >= 0 and found != 0) {
                api.ReleaseFontTable.?(self.face, context);
                return true;
            }
        }
        return false;
    }

    fn useMask(self: FontFamily, text: []const u16) bool {
        if (!self.antialias or self.color_layers) return false;
        // A missing symbol may resolve to a color face via system fallback.
        var it = std.unicode.Utf16LeIterator.init(text);
        while (it.nextCodepoint() catch return false) |cp| {
            if (cp == 0xfe0f) return false;
            if (((cp >= 0x2000 and cp <= 0x2bff) or (cp >= 0x1f000 and cp <= 0x1faff)) and self.glyph(cp) == 0) return false;
        }
        return true;
    }

    fn deinit(self: *FontFamily) void {
        release(self.typography);
        release(self.format);
        release(self.face);
    }

    fn glyph(self: FontFamily, codepoint: u32) u16 {
        var index: u16 = 0;
        if (self.face.*.lpVtbl.*.GetGlyphIndicesA.?(self.face, &codepoint, 1, &index) < 0) return 0;
        return index;
    }

    fn covers(self: FontFamily, text: []const u16) bool {
        var it = std.unicode.Utf16LeIterator.init(text);
        while (it.nextCodepoint() catch return false) |cp| {
            switch (cp) {
                0x200c, 0x200d, 0xfe00...0xfe0f, 0xe0020...0xe007f, 0xe0100...0xe01ef => continue,
                else => if (self.glyph(cp) == 0) return false,
            }
        }
        return true;
    }

    fn variableAdvance(self: FontFamily) bool {
        var first: ?u32 = null;
        for ("ailMW") |cp| {
            const index = self.glyph(cp);
            if (index == 0) continue;
            var gm: c.DWRITE_GLYPH_METRICS = undefined;
            if (self.face.*.lpVtbl.*.GetDesignGlyphMetrics.?(self.face, &index, 1, &gm, 0) < 0) continue;
            if (first) |width| {
                if (gm.advanceWidth != width) return true;
            } else first = gm.advanceWidth;
        }
        return false;
    }

    fn measure(self: FontFamily, m: *Metrics, layout: Config.FontLayout) !Placement {
        var fm: c.DWRITE_FONT_METRICS = undefined;
        self.face.*.lpVtbl.*.GetMetrics.?(self.face, &fm);
        const index = self.glyph('0');
        var gm: c.DWRITE_GLYPH_METRICS = undefined;
        if (fm.designUnitsPerEm == 0 or index == 0 or
            self.face.*.lpVtbl.*.GetDesignGlyphMetrics.?(self.face, &index, 1, &gm, 0) < 0) return error.FontMetrics;
        const unit = m.font / @as(f32, @floatFromInt(fm.designUnitsPerEm));
        const ascent = unit * @as(f32, @floatFromInt(fm.ascent));
        const descent = unit * @as(f32, @floatFromInt(fm.descent));
        const gap = unit * @as(f32, @floatFromInt(@max(0, fm.lineGap)));
        const height = if (layout.line_height) |line| @max(1, @round(line.physical(m.font_dpi) * m.ratio)) else @ceil(ascent + descent + gap);
        const advance = @round(unit * @as(f32, @floatFromInt(gm.advanceWidth)));
        const width = @max(1, advance + @round(layout.spacing.physical(m.font_dpi)));
        if (gm.advanceWidth == 0 or width > 32767 or height < 1 or height > 32767) return error.FontMetrics;
        m.width = @intFromFloat(width);
        m.height = @intFromFloat(height);
        const baseline = std.math.clamp(@round(ascent + (height - ascent - descent) / 2), 0, height);
        const font_line = std.math.clamp(@round(unit * @as(f32, @floatFromInt(fm.underlineThickness))), 1, height);
        const u = if (layout.underline) |v| v.resolve(m.font_dpi, height) else font_line;
        const s = if (layout.strike) |v| v.resolve(m.font_dpi, height) else std.math.clamp(@round(unit * @as(f32, @floatFromInt(fm.strikethroughThickness))), 1, height);
        const offset = if (layout.underline_offset) |v| v.physical(m.font_dpi) else -unit * @as(f32, @floatFromInt(fm.underlinePosition));
        return .{
            .baseline = baseline,
            .dx = @round(layout.x.physical(m.font_dpi)),
            .dy = @round(layout.y.physical(m.font_dpi)),
            .underline = std.math.clamp(baseline + @round(offset), 0, height - u),
            .underline_height = u,
            .underline_origin = baseline + @round(offset),
            .font_underline_height = font_line,
            .strike = std.math.clamp(baseline - @round(unit * @as(f32, @floatFromInt(fm.strikethroughPosition))), 0, height - s),
            .strike_height = s,
        };
    }
};

const FontList = struct {
    faces: [8]FontFamily = @splat(.{}),
    count: usize = 0,
};

const Indicator = struct {
    fraction: f32,
    label: []const u16,

    fn resolve(view: *const grid.Grid, cfg: *const Config, buffer: *[24]u16) ?Indicator {
        const bar = view.scrollbar;
        const history = bar.total -| bar.len;
        if (cfg.indicator_position == .none or bar.offset >= history) return null;
        var label = cfg.indicator_format;
        const percent = std.mem.eql(u16, label, wide("percentage"));
        if (percent or std.mem.eql(u16, label, wide("line"))) {
            var digits: [24]u8 = undefined;
            const number = if (percent) @as(u128, bar.offset) * 100 / history else bar.offset + 1;
            const bytes = std.fmt.bufPrint(&digits, "{d}{s}", .{ number, if (percent) @as([]const u8, "%") else "" }) catch unreachable;
            for (bytes, 0..) |ch, i| buffer[i] = ch;
            label = buffer[0..bytes.len];
        }
        return .{
            .fraction = if (cfg.indicator_position == .fixed) 0 else @as(f32, @floatFromInt(bar.offset)) / @as(f32, @floatFromInt(history)),
            .label = label,
        };
    }
};

test "scrollback indicator uses the first visible row and disappears at bottom" {
    var buffer: [24]u16 = undefined;
    var view = grid.Grid{};
    var cfg = Config{ .indicator_format = wide("percentage") };
    try std.testing.expect(Indicator.resolve(&view, &cfg, &buffer) == null);
    view.scrollbar = .{ .total = 105, .len = 24, .offset = 40 };
    const middle = Indicator.resolve(&view, &cfg, &buffer).?;
    try std.testing.expectEqualSlices(u16, wide("49%"), middle.label);
    try std.testing.expect(middle.fraction > 0.49 and middle.fraction < 0.5);
    cfg.indicator_format = wide("line");
    cfg.indicator_position = .fixed;
    const fixed = Indicator.resolve(&view, &cfg, &buffer).?;
    try std.testing.expectEqualSlices(u16, wide("41"), fixed.label);
    try std.testing.expectEqual(0, fixed.fraction);
    cfg.indicator_position = .none;
    try std.testing.expect(Indicator.resolve(&view, &cfg, &buffer) == null);
    cfg.indicator_position = .relative;
    view.scrollbar.offset = 81;
    try std.testing.expect(Indicator.resolve(&view, &cfg, &buffer) == null);
}

const Peer = @import("server.zig").Peer;
const log = @import("log.zig");

fn reportLog(peer: ?Peer, kind: log.Level, message: []const u8) void {
    if (!log.enabled(kind)) return;
    if (peer) |p| p.diagnostic(kind, message) catch {} else log.write(kind, message);
}
// Both the ConPTY reader and the window loop access these deadlines under
// Window.lock. Windows relative waitable timers use units of 100 ns.
const RenderBatch = struct {
    timer: c.HANDLE = null,
    lower: u64 = 0,
    upper: u64 = 0,
    due: u64 = 0,
    limit: u64 = 0,

    fn now() u64 {
        var ticks: c.LARGE_INTEGER = undefined;
        var freq: c.LARGE_INTEGER = undefined;
        _ = c.QueryPerformanceFrequency(&freq);
        _ = c.QueryPerformanceCounter(&ticks);
        const value: u64 = @intCast(ticks.QuadPart);
        if (freq.QuadPart == 10_000_000) return value;
        return @intCast(@as(u128, value) * 10_000_000 / @as(u64, @intCast(freq.QuadPart)));
    }

    fn configure(self: *RenderBatch, cfg: *const Config) void {
        self.cancel();
        self.lower = (cfg.render_lower_ns + 99) / 100;
        self.upper = (cfg.render_upper_ns + 99) / 100;
    }

    fn cancel(self: *RenderBatch) void {
        if (self.due != 0 and self.timer != null) _ = c.CancelWaitableTimer(self.timer);
        self.due = 0;
    }

    fn extend(self: *RenderBatch, ticks: u64) void {
        if (self.due == 0) self.limit = ticks + self.upper;
        if (self.due == 0 or ticks < self.due) self.due = @min(ticks + self.lower, self.limit);
    }

    fn arm(self: *RenderBatch, ticks: u64) bool {
        if (self.due > ticks) {
            const delta: c.LARGE_INTEGER = .{ .QuadPart = -@as(i64, @intCast(self.due - ticks)) };
            if (c.SetWaitableTimer(self.timer, &delta, 0, null, null, 0) != 0) return true;
        }
        self.due = 0;
        return false;
    }

    fn schedule(self: *RenderBatch) bool {
        if (self.timer == null or self.lower == 0 or self.upper == 0) return false;
        const ticks = now();
        const pending = self.due != 0;
        self.extend(ticks);
        // The first wake checks the new deadline, avoiding a syscall on each write.
        return pending or self.arm(ticks);
    }
};

test "output coalescing respects idle gaps and the first write's upper bound" {
    var batch = RenderBatch{};
    batch.configure(&.{ .render_lower_ns = 250, .render_upper_ns = 701 });
    batch.extend(10);
    try std.testing.expectEqual(13, batch.due);
    batch.extend(12);
    try std.testing.expectEqual(15, batch.due);
    batch.extend(14);
    batch.extend(16);
    try std.testing.expectEqual(18, batch.due);
    batch.extend(20);
    try std.testing.expectEqual(18, batch.due);
    try std.testing.expect(!batch.arm(20));
    batch.extend(22);
    try std.testing.expectEqual(25, batch.due);
}

test "render timer is one-shot and disabling a pending batch restores immediate updates" {
    var batch = RenderBatch{ .timer = c.CreateWaitableTimerExW(null, null, c.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, c.TIMER_ALL_ACCESS) orelse return error.CreateRenderTimer };
    defer _ = c.CloseHandle(batch.timer);
    batch.configure(&.{});
    try std.testing.expect(batch.schedule());
    while (true) {
        try std.testing.expectEqual(0, c.WaitForSingleObject(batch.timer, 1000));
        if (!batch.arm(RenderBatch.now())) break;
    }
    try std.testing.expect(c.WaitForSingleObject(batch.timer, 1) == c.WAIT_TIMEOUT);
    try std.testing.expect(batch.schedule());
    batch.configure(&.{ .render_lower_ns = 0 });
    try std.testing.expectEqual(0, batch.due);
    try std.testing.expect(!batch.schedule());
    batch.configure(&.{ .render_upper_ns = 0 });
    try std.testing.expect(!batch.schedule());
}

const FrameTimer = struct {
    start: i64,
    frequency: i64,
    micros: ?f64 = null,

    fn begin(cfg: *const Config) ?FrameTimer {
        if (cfg.render_timer == .none) return null;
        var freq: c.LARGE_INTEGER = undefined;
        var tick: c.LARGE_INTEGER = undefined;
        if (c.QueryPerformanceFrequency(&freq) == 0 or freq.QuadPart <= 0 or c.QueryPerformanceCounter(&tick) == 0) return null;
        return .{ .start = tick.QuadPart, .frequency = freq.QuadPart };
    }

    fn sample(self: *FrameTimer) void {
        var tick: c.LARGE_INTEGER = undefined;
        if (c.QueryPerformanceCounter(&tick) == 0 or tick.QuadPart < self.start) return;
        self.micros = @as(f64, @floatFromInt(tick.QuadPart - self.start)) * 1_000_000 / @as(f64, @floatFromInt(self.frequency));
    }

    fn report(self: FrameTimer, peer: ?Peer) void {
        var buf: [96]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, "frame rendered in {d:.2} us", .{self.micros orelse return}) catch return;
        reportLog(peer, .warning, message);
    }
};

const Caption = struct {
    left: i32,
    right: i32,
    bottom: i32,
    button: i32,

    fn init(m: Metrics, width: i32) Caption {
        return .{ .left = m.border, .right = width - m.border, .bottom = @as(i32, m.border) + m.caption, .button = @min(m.button, @divTrunc(@max(0, width - 2 * @as(i32, m.border)), 3)) };
    }

    fn hit(self: Caption, point: c.POINT) ?i32 {
        if (point.x < self.left or point.x >= self.right or point.y < self.left or point.y >= self.bottom) return null;
        const distance = self.right - point.x;
        if (distance <= self.button) return c.HTCLOSE;
        if (distance <= self.button * 2) return c.HTMAXBUTTON;
        if (distance <= self.button * 3) return c.HTMINBUTTON;
        return c.HTCAPTION;
    }

    fn paint(self: Caption, r: *Renderer, cfg: *const Config, view: *const grid.Grid, overlay: Overlay) void {
        if (self.right <= self.left) return;
        const rt = r.target;
        const api = rt.*.lpVtbl.*;
        const brush: [*c]c.ID2D1Brush = @ptrCast(r.brush);
        const top: f32 = @floatFromInt(self.left);
        const bottom: f32 = @floatFromInt(self.bottom);
        const right: f32 = @floatFromInt(self.right);
        const bw: f32 = @floatFromInt(self.button);
        const fg = cfg.caption_text orelse view.background;
        r.tint(cfg.caption_color orelse view.foreground);
        api.FillRectangle.?(rt, &.{ .left = top, .top = top, .right = right, .bottom = bottom }, brush);
        const mid = (top + bottom) / 2;
        const end = right - 3 * bw;
        if (overlay.title.len > 0 and end > top + 6 and r.caption_fonts.count != 0) {
            r.tint(fg);
            api.PushAxisAlignedClip.?(rt, &.{ .left = top, .top = top, .right = end, .bottom = bottom }, c.D2D1_ANTIALIAS_MODE_ALIASED);
            const faces = r.caption_fonts.faces[0..r.caption_fonts.count];
            const selected = for (faces) |*face| {
                if (face.covers(overlay.title)) break face;
            } else &faces[0];
            selected.draw(r, overlay.title, .{ .left = top + 5, .top = top, .right = end, .bottom = bottom }, 0);
            api.PopAxisAlignedClip.?(rt);
        }
        if (bw == 0) return;
        const d = @min(bw, bottom - top) * 0.18;
        const t = @max(1, d / 4);
        for (0..3) |i| {
            const x = end + bw * @as(f32, @floatFromInt(i));
            const center = x + bw / 2;
            r.tint(cfg.button_colors[i] orelse overlay.buttons[i]);
            api.FillRectangle.?(rt, &.{ .left = x, .top = top, .right = x + bw, .bottom = bottom }, brush);
            r.tint(fg);
            switch (i) {
                0 => api.DrawLine.?(rt, .{ .x = center - d, .y = mid + d }, .{ .x = center + d, .y = mid + d }, brush, t, null),
                1 => {
                    const shift = if (overlay.maximized) d * 0.35 else 0;
                    api.DrawRectangle.?(rt, &.{ .left = center - d, .top = mid - d + shift, .right = center + d - shift, .bottom = mid + d }, brush, t, null);
                    if (overlay.maximized) api.DrawRectangle.?(rt, &.{ .left = center - d + shift, .top = mid - d, .right = center + d, .bottom = mid + d - shift }, brush, t, null);
                },
                else => {
                    api.DrawLine.?(rt, .{ .x = center - d, .y = mid - d }, .{ .x = center + d, .y = mid + d }, brush, t, null);
                    api.DrawLine.?(rt, .{ .x = center + d, .y = mid - d }, .{ .x = center - d, .y = mid + d }, brush, t, null);
                },
            }
        }
    }
};

const Confirmation = @import("confirmation.zig");

const Overlay = struct {
    prompt: ?*Confirmation.Prompt = null,
    title: []const u16 = &.{},
    buttons: [3]grid.Rgb = @splat(.{}),
    maximized: bool = false,
    images: []const Terminal.Bitmap = &.{},
    timer: ?*FrameTimer = null,
    links: ?*const Links = null,
    search: ?SearchBox = null,
};

const SearchBox = struct {
    text: []const u16,
    caret: usize,
    matched: bool,

    fn init(a: std.mem.Allocator, query: *const Query, position: usize, total: usize) !SearchBox {
        const bytes = query.text.items;
        const label = try std.fmt.allocPrint(a, "Find [{d}/{d}]  {s}│{s}", .{ position, total, bytes[0..query.cursor], bytes[query.cursor..] });
        defer a.free(label);
        const text = try std.unicode.utf8ToUtf16LeAlloc(a, label);
        for (text) |*unit| if (unit.* == '\n' or unit.* == '\r') {
            unit.* = '↵';
        };
        const tail = try std.unicode.calcUtf16LeLen(bytes[query.cursor..]);
        return .{ .text = text, .caret = text.len - tail - 1, .matched = bytes.len == 0 or total > 0 };
    }
};

const Box = struct {
    renderer: *Renderer,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    t: f32,

    fn stroke(width: f32, height: f32, dpi: u32, factor: f32) f32 {
        const diagonal = @sqrt(width * width + height * height);
        const pixels = @floor(factor * diagonal * @as(f32, @floatFromInt(dpi)) / 72);
        // Keep both rails and the gap of a double line inside the cell.
        return @max(1, @min(@floor(@min(width, height) / 3), pixels));
    }

    fn fill(b: Box, x: f32, y: f32, r: f32, d: f32) void {
        const rect = c.D2D1_RECT_F{ .left = b.x + @max(0, @round(x)), .top = b.y + @max(0, @round(y)), .right = b.x + @min(b.w, @round(r)), .bottom = b.y + @min(b.h, @round(d)) };
        if (rect.right <= rect.left or rect.bottom <= rect.top) return;
        const rt = b.renderer.target;
        rt.*.lpVtbl.*.FillRectangle.?(rt, &rect, @ptrCast(b.renderer.brush));
    }

    fn mask(b: Box, bits: u8, rows: u8) void {
        const height = b.h / @as(f32, @floatFromInt(rows));
        for (0..rows) |i| {
            const y: f32 = @floatFromInt(i);
            const pair = bits >> @intCast(2 * i);
            if (pair & 1 != 0) b.fill(0, y * height, b.w / 2, (y + 1) * height);
            if (pair & 2 != 0) b.fill(b.w / 2, y * height, b.w, (y + 1) * height);
        }
    }

    fn wedge(b: Box, cp: u21) void {
        const index = cp - 0x1fb3c;
        const shape = index % 11;
        const mirror = index % 22 >= 11;
        const upper = shape >= 5;
        const invert = (index >= 22) != upper;
        var y: f32 = 0;
        while (y < b.h) : (y += 1) {
            const v = (y + 0.5) / b.h;
            if (cp >= 0x1fb68) {
                const edge = b.w * @min(v, 1 - v);
                const direction = cp % 4;
                if (cp >= 0x1fb9a) {
                    if (cp == 0x1fb9a) b.fill(edge, y, b.w - edge, y + 1) else {
                        b.fill(0, y, edge, y + 1);
                        b.fill(b.w - edge, y, b.w, y + 1);
                    }
                } else if (direction % 2 == 0) {
                    const cut = if (direction == 0) edge else b.w - edge;
                    if ((direction == 0) == (cp >= 0x1fb6c)) b.fill(0, y, cut, y + 1) else b.fill(cut, y, b.w, y + 1);
                } else {
                    const span = b.w * (if (direction == 1) v else 1 - v);
                    if (cp >= 0x1fb6c) b.fill(span, y, b.w - span, y + 1) else {
                        b.fill(0, y, span, y + 1);
                        b.fill(b.w - span, y, b.w, y + 1);
                    }
                }
                continue;
            }
            if (shape == 10) {
                const cut = b.w * std.math.clamp(if (mirror) 3 * v - 1 else 2 - 3 * v, 0, 1);
                if (mirror != (index >= 22)) b.fill(0, y, cut, y + 1) else b.fill(cut, y, b.w, y + 1);
                continue;
            }
            const depth = @as(f32, @floatFromInt(shape % 5 / 2 + 1)) / 3;
            const span = if (shape % 5 % 2 == 0) b.w / 2 else b.w;
            const length = span * @max(0, 1 - (if (upper) v else 1 - v) / depth);
            const cut = if (mirror) b.w - length else length;
            if (mirror == invert) b.fill(0, y, cut, y + 1) else b.fill(cut, y, b.w, y + 1);
        }
    }

    fn draw(b: Box, cp: u21, solid: bool) bool {
        const w = b.w;
        const h = b.h;
        const t = b.t;
        switch (cp) {
            0x2580 => b.fill(0, 0, w, h / 2),
            0x2581...0x2588 => b.fill(0, h * @as(f32, @floatFromInt(0x2588 - cp)) / 8, w, h),
            0x2589...0x258f => b.fill(0, 0, w * @as(f32, @floatFromInt(0x2590 - cp)) / 8, h),
            0x2590 => b.fill(w / 2, 0, w, h),
            0x2591...0x2593 => {
                if (solid) {
                    const brush: [*c]c.ID2D1Brush = @ptrCast(b.renderer.brush);
                    brush.*.lpVtbl.*.SetOpacity.?(brush, @as(f32, @floatFromInt(cp - 0x2590)) / 4);
                    b.fill(0, 0, w, h);
                    brush.*.lpVtbl.*.SetOpacity.?(brush, 1);
                } else {
                    var y: f32 = 0;
                    while (y < h) : (y += t) {
                        var x: f32 = 0;
                        while (x < w) : (x += t) {
                            const row: u32 = @intFromFloat(y / t);
                            const col: u32 = @intFromFloat(x / t);
                            if ((row + col) % 2 == 0 and (cp != 0x2591 or row % 2 == 0) or (cp == 0x2593 and row % 2 == 0)) b.fill(x, y, x + t, y + t);
                        }
                    }
                }
            },
            0x2594 => b.fill(0, 0, w, h / 8),
            0x2595 => b.fill(w * 7 / 8, 0, w, h),
            0x2596...0x259f => b.mask(([_]u8{ 4, 8, 1, 13, 9, 7, 11, 2, 6, 14 })[cp - 0x2596], 2),
            0x1fb3c...0x1fb6f, 0x1fb9a, 0x1fb9b => b.wedge(cp),
            0x1fb70...0x1fb7b => {
                const k: f32 = @floatFromInt((cp - 0x1fb70) % 6 + 1);
                if (cp < 0x1fb76) b.fill(w * k / 8, 0, w * (k + 1) / 8, h) else b.fill(0, h * k / 8, w, h * (k + 1) / 8);
            },
            0x1fb7c...0x1fb81 => {
                if (cp <= 0x1fb7d) b.fill(0, 0, w / 8, h) else if (cp <= 0x1fb7f) b.fill(7 * w / 8, 0, w, h);
                if (cp != 0x1fb7c and cp != 0x1fb7f) b.fill(0, 0, w, h / 8);
                if (cp != 0x1fb7d and cp != 0x1fb7e) b.fill(0, 7 * h / 8, w, h);
                if (cp == 0x1fb81) {
                    b.fill(0, h / 4, w, 3 * h / 8);
                    b.fill(0, h / 2, w, 5 * h / 8);
                }
            },
            0x1fb82...0x1fb8b => {
                const f = ([_]f32{ 2, 3, 5, 6, 7 })[(cp - 0x1fb82) % 5] / 8;
                if (cp < 0x1fb87) b.fill(0, 0, w, h * f) else b.fill(w * (1 - f), 0, w, h);
            },
            0x1cd00...0x1cde5 => {
                // Unicode omits the octant combinations encoded in earlier blocks.
                var bits: u8 = @intCast(cp - 0x1cd00);
                for ([_]u8{ 0, 1, 2, 3, 5, 10, 15, 20, 40, 63, 64, 80, 85, 90, 95, 128, 160, 165, 170, 175, 192, 240, 245, 250, 252 }) |skip| {
                    if (bits < skip) break;
                    bits += 1;
                }
                b.mask(bits, 4);
            },
            0x1fb00...0x1fb3b => {
                const bits = cp - 0x1fb00 + 1;
                b.mask(@intCast(bits + @as(u21, @intFromBool(bits >= 21)) + @as(u21, @intFromBool(bits >= 41))), 3);
            },
            0x2800...0x28ff => {
                const size = @max(1, @floor(@min(w / 2, h / 4) * 0.7));
                for ([_]u3{ 0, 3, 1, 4, 2, 5, 6, 7 }, 0..) |bit, i| {
                    if (cp & (@as(u21, 1) << bit) == 0) continue;
                    const x = w * (0.25 + 0.5 * @as(f32, @floatFromInt(i % 2))) - size / 2;
                    const y = h * (0.125 + 0.25 * @as(f32, @floatFromInt(i / 2))) - size / 2;
                    b.fill(x, y, x + size, y + size);
                }
            },
            0x2500...0x257f => b.lines(cp),
            else => return false,
        }
        return true;
    }

    // Each digit describes one arm (left, right, up, down): absent, light, heavy or double.
    const arms = [_]*const [4]u8{
        "1100", "2200", "0011", "0022", "1100", "2200", "0011", "0022", "1100", "2200", "0011", "0022", "0101", "0201", "0102", "0202",
        "1001", "2001", "1002", "2002", "0110", "0210", "0120", "0220", "1010", "2010", "1020", "2020", "0111", "0211", "0121", "0112",
        "0122", "0221", "0212", "0222", "1011", "2011", "1021", "1012", "1022", "2021", "2012", "2022", "1101", "2101", "1201", "2201",
        "1102", "2102", "1202", "2202", "1110", "2110", "1210", "2210", "1120", "2120", "1220", "2220", "1111", "2111", "1211", "2211",
        "1121", "1112", "1122", "2121", "1221", "2112", "1212", "2221", "2212", "2122", "1222", "2222", "1100", "2200", "0011", "0022",
        "3300", "0033", "0301", "0103", "0303", "3001", "1003", "3003", "0310", "0130", "0330", "3010", "1030", "3030", "0311", "0133",
        "0333", "3011", "1033", "3033", "3301", "1103", "3303", "3310", "1130", "3330", "3311", "1133", "3333", "0101", "1001", "1010",
        "0110", "0000", "0000", "0000", "1000", "0010", "0100", "0001", "2000", "0020", "0200", "0002", "1200", "0012", "2100", "0021",
    };

    fn lines(b: Box, cp: u21) void {
        const a = arms[cp - 0x2500];
        const t = b.t;
        const cx = @floor((b.w - t) / 2) + t / 2;
        const cy = @floor((b.h - t) / 2) + t / 2;
        if (cp >= 0x256d and cp <= 0x2570) {
            const right = a[1] != '0';
            const down = a[3] != '0';
            const radius = @floor(@min(b.w, b.h) / 3);
            const ox = if (right) cx + radius else cx - radius;
            const oy = if (down) cy + radius else cy - radius;
            b.fill(if (right) ox else 0, cy - t / 2, if (right) b.w else ox, cy + t / 2);
            b.fill(cx - t / 2, if (down) oy else 0, cx + t / 2, if (down) b.h else oy);
            const rt = b.renderer.target;
            const api = rt.*.lpVtbl.*;
            api.PushAxisAlignedClip.?(rt, &.{ .left = b.x + if (right) 0 else @round(ox), .top = b.y + if (down) 0 else @round(oy), .right = b.x + if (right) @round(ox) else b.w, .bottom = b.y + if (down) @round(oy) else b.h }, c.D2D1_ANTIALIAS_MODE_ALIASED);
            defer api.PopAxisAlignedClip.?(rt);
            api.DrawEllipse.?(rt, &.{ .point = .{ .x = b.x + ox, .y = b.y + oy }, .radiusX = radius, .radiusY = radius }, @ptrCast(b.renderer.brush), t, null);
            return;
        }
        if (cp >= 0x2571 and cp <= 0x2573) {
            const rt = b.renderer.target;
            rt.*.lpVtbl.*.PushAxisAlignedClip.?(rt, &.{ .left = b.x, .top = b.y, .right = b.x + b.w, .bottom = b.y + b.h }, c.D2D1_ANTIALIAS_MODE_ALIASED);
            defer rt.*.lpVtbl.*.PopAxisAlignedClip.?(rt);
            const brush: [*c]c.ID2D1Brush = @ptrCast(b.renderer.brush);
            if (cp != 0x2571) rt.*.lpVtbl.*.DrawLine.?(rt, .{ .x = b.x, .y = b.y }, .{ .x = b.x + b.w, .y = b.y + b.h }, brush, t, null);
            if (cp != 0x2572) rt.*.lpVtbl.*.DrawLine.?(rt, .{ .x = b.x, .y = b.y + b.h }, .{ .x = b.x + b.w, .y = b.y }, brush, t, null);
            return;
        }
        const count: f32 = switch (cp) {
            0x2504...0x2507 => 3,
            0x2508...0x250b => 4,
            0x254c...0x254f => 2,
            else => 0,
        };
        if (count > 0) {
            const horizontal = a[0] != '0';
            const step = (if (horizontal) b.w else b.h) / count;
            const half = if (cp % 2 == 0) t / 2 else t;
            var i: f32 = 0;
            while (i < count) : (i += 1) {
                const start = (i + 0.15) * step;
                const end = (i + 0.85) * step;
                if (horizontal) b.fill(start, cy - half, end, cy + half) else b.fill(cx - half, start, cx + half, end);
            }
            return;
        }
        for (a, 0..) |kind, i| {
            if (kind == '0') continue;
            const horizontal = i < 2;
            const low = i % 2 == 0;
            const cross: usize = if (horizontal) 2 else 0;
            const center = if (horizontal) cx else cy;
            const axis = if (horizontal) cy else cx;
            const half = if (kind == '2') t else t / 2;
            for ([_]f32{ -1, 1 }) |side| {
                if (kind != '3' and side > 0) break;
                const pos = axis + if (kind == '3') side * t else 0;
                const near = a[cross + @as(usize, @intFromBool(side > 0))];
                const far = a[cross + @as(usize, @intFromBool(side < 0))];
                const extend = if (kind == '3' and near == '3') -t / 2 else if (near == '3' or far == '3') 1.5 * t else if (near == '2' or far == '2') t else if (near != '0' or far != '0') t / 2 else 0;
                const start = if (low) 0 else center - extend;
                const end = if (low) center + extend else if (horizontal) b.w else b.h;
                if (horizontal) b.fill(start, pos - half, end, pos + half) else b.fill(pos - half, start, pos + half, end);
            }
        }
    }
};

test "box stroke follows DPI with room for both rails at extreme settings" {
    try std.testing.expectEqual(1, Box.stroke(12, 16, 96, 0.04));
    try std.testing.expectEqual(2, Box.stroke(12, 16, 192, 0.04));
    try std.testing.expectEqual(3, Box.stroke(10, 16, 192, 100));
    try std.testing.expectEqual(1, Box.stroke(1, 2, 96, 0));
}

const GammaInk = struct {
    dc: c.HDC,
    dib: c.HBITMAP,
    saved: c.HGDIOBJ,
    pixels: [*][4]u8,
    width: u32,
    height: u32,
    target: [*c]c.ID2D1RenderTarget,
    brush: [*c]c.ID2D1SolidColorBrush,
    entries: [128]?Entry = @splat(null),
    const Entry = struct {
        text: []const u16,
        format: [*c]c.IDWriteTextFormat,
        fg: grid.Rgb,
        bg: grid.Rgb,
        over_image: bool,
        alpha: f32,
        bitmap: [*c]c.ID2D1Bitmap,
    };

    fn init(r: *Renderer) !GammaInk {
        return sized(r, @as(u32, r.metrics.width) * 3, r.metrics.height);
    }

    fn sized(r: *Renderer, w: u32, h: u32) !GammaInk {
        return createSurface(r, w, h, false);
    }

    fn createSurface(r: *Renderer, w: u32, h: u32, alpha: bool) !GammaInk {
        if (w == 0 or h == 0 or @as(u64, w) * h > 1024 * 1024) return error.InvalidMaskSize;
        const dc = c.CreateCompatibleDC(null) orelse return error.MaskDC;
        errdefer _ = c.DeleteDC(dc);
        const desc = c.BITMAPINFO{ .bmiHeader = .{
            .biSize = @sizeOf(c.BITMAPINFOHEADER),
            .biWidth = @intCast(w),
            .biHeight = -@as(i32, @intCast(h)),
            .biPlanes = 1,
            .biBitCount = 32,
            .biCompression = c.BI_RGB,
        } };
        var ptr: ?*anyopaque = null;
        const dib = c.CreateDIBSection(dc, &desc, c.DIB_RGB_COLORS, &ptr, null, 0) orelse return error.MaskBitmap;
        errdefer _ = c.DeleteObject(dib);
        const saved = c.SelectObject(dc, dib) orelse return error.MaskSelect;
        errdefer _ = c.SelectObject(dc, saved);
        var surface: [*c]c.ID2D1DCRenderTarget = null;
        if (r.factory.*.lpVtbl.*.CreateDCRenderTarget.?(r.factory, &.{
            .pixelFormat = .{ .format = c.DXGI_FORMAT_B8G8R8A8_UNORM, .alphaMode = if (alpha) c.D2D1_ALPHA_MODE_PREMULTIPLIED else c.D2D1_ALPHA_MODE_IGNORE },
            .dpiX = 96,
            .dpiY = 96,
        }, &surface) < 0) return error.MaskSurface;
        errdefer release(surface);
        if (surface.*.lpVtbl.*.BindDC.?(surface, dc, &.{ .left = 0, .top = 0, .right = @intCast(w), .bottom = @intCast(h) }) < 0) return error.MaskBind;
        const rt: [*c]c.ID2D1RenderTarget = @ptrCast(surface);
        rt.*.lpVtbl.*.SetTextAntialiasMode.?(rt, c.D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
        // Request coverage without DirectWrite's own display gamma or contrast boost.
        var params: [*c]c.IDWriteRenderingParams = null;
        if (r.text_factory.*.lpVtbl.*.CreateCustomRenderingParams.?(r.text_factory, 1, 0, 0, c.DWRITE_PIXEL_GEOMETRY_FLAT, c.DWRITE_RENDERING_MODE_DEFAULT, &params) < 0) return error.MaskParams;
        defer release(params);
        rt.*.lpVtbl.*.SetTextRenderingParams.?(rt, params);
        var brush: [*c]c.ID2D1SolidColorBrush = null;
        if (rt.*.lpVtbl.*.CreateSolidColorBrush.?(rt, &.{ .r = 1, .g = 1, .b = 1, .a = 1 }, null, &brush) < 0) return error.MaskBrush;
        return .{ .dc = dc, .dib = dib, .saved = saved, .pixels = @ptrCast(ptr.?), .width = w, .height = h, .target = rt, .brush = brush };
    }

    fn deinit(self: *GammaInk) void {
        for (&self.entries) |*entry| if (entry.*) |item| release(item.bitmap);
        release(self.brush);
        release(self.target);
        _ = c.SelectObject(self.dc, self.saved);
        _ = c.DeleteObject(self.dib);
        _ = c.DeleteDC(self.dc);
    }

    fn linear(v: u8) f32 {
        const table = comptime blk: {
            @setEvalBranchQuota(100000);
            var values: [256]f32 = undefined;
            for (&values, 0..) |*value, i| {
                const x = @as(f32, @floatFromInt(i)) / 255;
                value.* = if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
            }
            break :blk values;
        };
        return table[v];
    }

    fn mix(a: u8, b: u8, coverage: u8) u8 {
        if (coverage == 255 or a == b) return a;
        if (coverage == 0) return b;
        const t = @as(f32, @floatFromInt(coverage)) / 255;
        return @intFromFloat(@round(interpolate(a, b, t)));
    }

    // DIB glyphs arrive premultiplied in sRGB. The texture sampler decodes
    // RGB before blending, so premultiply in linear light for scRGB output.
    fn prepareColorGlyph(pixels: [][4]u8) void {
        for (pixels) |*pixel| {
            const alpha: u32 = pixel[3];
            if (alpha == 255) continue;
            if (alpha == 0) {
                pixel.* = @splat(0);
                continue;
            }
            for (pixel[0..3]) |*channel| {
                const straight = @min(255, (@as(u32, channel.*) * 255 + alpha / 2) / alpha);
                channel.* = mix(@intCast(straight), 0, @intCast(alpha));
            }
        }
    }

    fn interpolate(a: u8, b: u8, t: f32) f32 {
        const x = linear(a) * t + linear(b) * (1 - t);
        const srgb = if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
        return srgb * 255;
    }

    // Direct2D adds the uncovered part of the premultiplied destination.
    // Subtract that term from the desired linear-light result. Bright ink
    // over dark backgrounds can require an additive RGB component.
    fn source(fg: u8, bg: u8, coverage: u8, alpha: f32) u8 {
        if (coverage == 0) return 0;
        if (coverage == 255) return fg;
        const t = @as(f32, @floatFromInt(coverage)) / 255;
        const remaining = (1 - t) * alpha;
        const combined = t + remaining;
        const value = interpolate(fg, bg, t / combined) * combined - @as(f32, @floatFromInt(bg)) * remaining;
        return @intFromFloat(@round(std.math.clamp(value, 0, 255)));
    }

    const Backdrop = struct {
        alpha: f32 = 1,
        images: []const Terminal.Bitmap = &.{},
        x: i64 = 0,
        y: i64 = 0,
        cursor: ?Terminal.Cell = null,
        cursor_color: grid.Rgb = .{ .r = 0, .g = 0, .b = 0 },

        fn intersects(self: Backdrop, w: u32, h: u32) bool {
            for (self.images) |item| {
                const dx = (self.x - item.x) * w;
                const dy = (self.y - item.y) * h;
                if (dx > -3 * @as(i64, w) and dx < item.image.width and dy > -@as(i64, h) and dy < item.image.height) return true;
            }
            return false;
        }

        fn sample(self: Backdrop, w: u32, h: u32, x: u32, y: u32) ?grid.Rgb {
            if (self.cursor) |cursor| {
                if (self.y == cursor.y and self.x + x / w == cursor.x) return self.cursor_color;
            }
            // Later Sixel images cover earlier ones except where the pixel was erased.
            var i = self.images.len;
            while (i > 0) {
                i -= 1;
                const item = self.images[i];
                const dx = (self.x - item.x) * w + x;
                const dy = (self.y - item.y) * h + y;
                if (dx < 0 or dy < 0 or dx >= item.image.width or dy >= item.image.height) continue;
                const pixel = item.image.pixels[@as(usize, @intCast(dy)) * item.stride() + @as(usize, @intCast(dx))];
                if (pixel >> 24 != 0) return .{ .r = @truncate(pixel >> 16), .g = @truncate(pixel >> 8), .b = @truncate(pixel) };
            }
            return null;
        }
    };

    fn glyph(self: *GammaInk, r: *Renderer, text: []const u16, family: *const FontFamily, fg: grid.Rgb, bg: grid.Rgb, backdrop: Backdrop) ![*c]c.ID2D1Bitmap {
        const format = family.format;
        const w = self.width / 3;
        const over_image = !r.linearOutput() and backdrop.intersects(w, self.height);
        // Bound the cached bitmap payload to 16 MiB even at extreme zoom.
        const slots = @min(self.entries.len, (16 * 1024 * 1024) / (4 * self.width * self.height));
        const slot = &self.entries[std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(text)) % slots];
        if (slot.*) |e| {
            if (!over_image and !e.over_image and e.alpha == backdrop.alpha and e.format == format and std.meta.eql(fg, e.fg) and std.meta.eql(bg, e.bg) and std.mem.eql(u16, e.text, text)) return e.bitmap;
        }
        const p = r.placement;
        const bmp = try self.raster(r, text, family, fg, bg, if (over_image) backdrop else if (backdrop.alpha < 1) Backdrop{ .alpha = backdrop.alpha } else null, .{
            .left = p.dx,
            .top = p.dy,
            .right = p.dx + 2 * @as(f32, @floatFromInt(r.metrics.width)),
            .bottom = p.dy + @as(f32, @floatFromInt(self.height)),
        }, 0);
        if (slot.*) |old| release(old.bitmap);
        slot.* = .{ .text = text, .format = format, .fg = fg, .bg = bg, .bitmap = bmp, .over_image = over_image, .alpha = backdrop.alpha };
        return bmp;
    }

    fn raster(self: *GammaInk, r: *Renderer, text: []const u16, family: *const FontFamily, fg: grid.Rgb, bg: grid.Rgb, backdrop: ?Backdrop, rect: c.D2D1_RECT_F, options: c.D2D1_DRAW_TEXT_OPTIONS) ![*c]c.ID2D1Bitmap {
        const rt = self.target;
        const api = rt.*.lpVtbl.*;
        api.BeginDraw.?(rt);
        api.Clear.?(rt, &.{ .r = 0, .g = 0, .b = 0, .a = 1 });
        family.drawText(r.text_factory, @ptrCast(rt), @ptrCast(self.brush), text, rect, options);
        if (api.EndDraw.?(rt, null, null) < 0 or c.GdiFlush() == 0) return error.MaskDraw;
        for (self.pixels[0 .. self.width * self.height], 0..) |*pixel, index| {
            const a = pixel[0];
            if (a == 0) {
                pixel.* = @splat(0);
                continue;
            }
            if (r.linearOutput()) {
                // The sRGB texture is decoded before the hardware blends
                // in scRGB. Encode premultiplied linear ink, keeping the
                // coverage for the actual destination (including Sixel).
                pixel.* = .{ mix(fg.b, 0, a), mix(fg.g, 0, a), mix(fg.r, 0, a), a };
                continue;
            }
            const solid = if (backdrop != null and a != 255) backdrop.?.sample(self.width / 3, self.height, @intCast(index % self.width), @intCast(index / self.width)) else null;
            if (backdrop) |layer| {
                if (solid == null and layer.alpha < 1) {
                    pixel.* = .{ source(fg.b, bg.b, a, layer.alpha), source(fg.g, bg.g, a, layer.alpha), source(fg.r, bg.r, a, layer.alpha), a };
                    continue;
                }
            }
            const base = solid orelse bg;
            pixel.* = .{ mix(fg.b, base.b, a), mix(fg.g, base.g, a), mix(fg.r, base.r, a), 255 };
        }
        var bmp: [*c]c.ID2D1Bitmap = null;
        if (r.target.*.lpVtbl.*.CreateBitmap.?(r.target, .{ .width = self.width, .height = self.height }, self.pixels, self.width * 4, &.{
            .pixelFormat = r.bitmapFormat(),
            .dpiX = 96,
            .dpiY = 96,
        }, &bmp) < 0) return error.MaskUpload;
        return bmp;
    }

    // Render the entire label in one layout so shaping and caret positions
    // match DirectWrite, even when the search text scrolls past the left edge.
    fn label(mask: *?GammaInk, r: *Renderer, text: []const u16, family: *const FontFamily, fg: grid.Rgb, bg: grid.Rgb, rect: c.D2D1_RECT_F) !void {
        const left = @max(0, @floor(rect.left));
        const top = @max(0, @floor(rect.top));
        const width = @ceil(rect.right) - left;
        const height = @ceil(rect.bottom) - top;
        if (width <= 0 or height <= 0) return;
        const w: u32 = @intFromFloat(width);
        const h: u32 = @intFromFloat(height);
        if (mask.* == null or mask.*.?.width != w or mask.*.?.height != h) {
            if (mask.*) |*old| old.deinit();
            mask.* = null;
            mask.* = try sized(r, w, h);
        }
        const bmp = try mask.*.?.raster(r, text, family, fg, bg, null, .{
            .left = rect.left - left,
            .top = rect.top - top,
            .right = rect.right - left,
            .bottom = rect.bottom - top,
        }, c.D2D1_DRAW_TEXT_OPTIONS_CLIP);
        defer release(bmp);
        const dest = c.D2D1_RECT_F{ .left = left, .top = top, .right = left + width, .bottom = top + height };
        r.target.*.lpVtbl.*.DrawBitmap.?(r.target, bmp, &dest, 1, c.D2D1_BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR, null);
    }
};

test "offscreen Direct2D gamma backdrop respects Sixel grid offsets, right overflow and cursor priority" {
    const pixels = [_]u32{ 0xff123456, 0, 0xffffffff, 0xff112233, 0xff445566, 0xffffffff };
    const images = [_]Terminal.Bitmap{.{ .x = 3, .y = 2, .pitch = 3, .image = .{ .width = 2, .height = 2, .drawn_height = 2, .pixels = &pixels } }};
    const bg = grid.Rgb{ .r = 1, .g = 2, .b = 3 };
    var backdrop = GammaInk.Backdrop{ .images = &images, .x = 0, .y = 2 };
    try std.testing.expect(!backdrop.intersects(10, 20));
    backdrop.x = 2;
    try std.testing.expect(backdrop.intersects(10, 20));
    try std.testing.expectEqual(grid.Rgb{ .r = 0x12, .g = 0x34, .b = 0x56 }, backdrop.sample(10, 20, 10, 0) orelse bg);
    try std.testing.expectEqual(bg, backdrop.sample(10, 20, 11, 0) orelse bg);
    try std.testing.expectEqual(grid.Rgb{ .r = 0x11, .g = 0x22, .b = 0x33 }, backdrop.sample(10, 20, 10, 1) orelse bg);
    try std.testing.expectEqual(bg, backdrop.sample(10, 20, 9, 0) orelse bg);
    backdrop.cursor = .{ .x = 3, .y = 2 };
    try std.testing.expectEqual(backdrop.cursor_color, backdrop.sample(10, 20, 10, 0) orelse bg);
    backdrop.y = 1;
    try std.testing.expect(!backdrop.intersects(10, 20));
}

test "linear light glyph coverage blends in sRGB" {
    try std.testing.expectEqual(0, GammaInk.source(255, 0, 0, 0));
    try std.testing.expectEqual(128, GammaInk.source(255, 200, 128, 0));
    try std.testing.expectEqual(160, GammaInk.source(255, 0, 128, 0.5));
    try std.testing.expectEqual(64, GammaInk.source(128, 128, 128, 0.5));
    try std.testing.expectEqual(188, GammaInk.mix(255, 0, 128));
    try std.testing.expectEqual(187, GammaInk.mix(0, 255, 128));
    try std.testing.expectEqual(16, GammaInk.mix(16, 200, 255));
    try std.testing.expectEqual(9, GammaInk.mix(128, 9, 0));
}

// Direct2D cannot always target RGB10A2. Keep the requested presentation
// format and quantize the completed FP16 frame once, after blending.
const TenBitFrame = struct {
    ctx: [*c]c.ID3D11DeviceContext = null,
    buffer: [*c]c.ID3D11Texture2D = null,
    color: [*c]c.ID3D11Texture2D = null,
    read: [*c]c.ID3D11Texture2D = null,
    write: [*c]c.ID3D11Texture2D = null,
    width: usize = 0,
    height: usize = 0,

    fn deinit(self: *TenBitFrame) void {
        release(self.write);
        release(self.read);
        release(self.color);
        release(self.buffer);
        release(self.ctx);
        self.* = .{};
    }

    fn init(self: *TenBitFrame, chain: [*c]c.IDXGISwapChain) ![*c]c.ID2D1RenderTarget {
        errdefer self.deinit();
        if (chain.*.lpVtbl.*.GetBuffer.?(chain, 0, &c.IID_ID3D11Texture2D, @ptrCast(&self.buffer)) < 0) return error.BackBuffer;
        var device: [*c]c.ID3D11Device = null;
        self.buffer.*.lpVtbl.*.GetDevice.?(self.buffer, &device);
        defer release(device);
        const api = device.*.lpVtbl.*;
        api.GetImmediateContext.?(device, &self.ctx);
        var info: c.D3D11_TEXTURE2D_DESC = undefined;
        self.buffer.*.lpVtbl.*.GetDesc.?(self.buffer, &info);
        self.width = info.Width;
        self.height = info.Height;
        info.MiscFlags = 0;
        info.BindFlags = 0;
        info.Usage = c.D3D11_USAGE_STAGING;
        info.CPUAccessFlags = c.D3D11_CPU_ACCESS_WRITE;
        if (api.CreateTexture2D.?(device, &info, null, &self.write) < 0) return error.StagingTexture;
        info.Format = c.DXGI_FORMAT_R16G16B16A16_FLOAT;
        info.CPUAccessFlags = c.D3D11_CPU_ACCESS_READ;
        if (api.CreateTexture2D.?(device, &info, null, &self.read) < 0) return error.StagingTexture;
        info.CPUAccessFlags = 0;
        info.Usage = c.D3D11_USAGE_DEFAULT;
        info.BindFlags = c.D3D11_BIND_RENDER_TARGET | c.D3D11_BIND_SHADER_RESOURCE;
        if (api.CreateTexture2D.?(device, &info, null, &self.color) < 0) return error.ColorTexture;
        var surface: [*c]c.IDXGISurface = null;
        if (self.color.*.lpVtbl.*.QueryInterface.?(self.color, &c.IID_IDXGISurface, @ptrCast(&surface)) < 0) return error.SurfaceTarget;
        defer release(surface);
        var target: [*c]c.ID2D1RenderTarget = null;
        if (D2D1CreateDeviceContext(surface, null, &target) < 0) return error.SurfaceTarget;
        return target;
    }

    fn channel(bits: u16, comptime max: u32) u32 {
        if (bits >= 0x7c01) return 0;
        if (bits >= 0x3c00) return max;
        const value: f16 = @bitCast(bits);
        return @intFromFloat(@as(f32, value) * max + 0.5);
    }

    const Pack = struct {
        input: [*]const u8,
        output: [*]u8,
        src_pitch: usize,
        dst_pitch: usize,
        width: usize,
        height: usize,
        pub fn rows(self: *const Pack, start: usize, end: usize) void {
            for (start..end) |y| {
                const row: [*]align(1) const [4]u16 = @ptrCast(self.input + y * self.src_pitch);
                const packed_row: [*]align(1) u32 = @ptrCast(self.output + y * self.dst_pitch);
                for (row[0..self.width], 0..) |p, x| {
                    packed_row[x] = channel(p[0], 1023) | channel(p[1], 1023) << 10 | channel(p[2], 1023) << 20 | channel(p[3], 3) << 30;
                }
            }
        }

        fn run(self: *const Pack, workers: ?u32) void {
            @import("render_rows.zig").run(self, self.height, self.width * self.height / 65536, workers);
        }
    };

    fn convert(self: *TenBitFrame, workers: ?u32, band: ?c.RECT) !void {
        const api = self.ctx.*.lpVtbl.*;
        if (band) |rect| if (rect.top < 0 or rect.bottom <= rect.top or rect.bottom > self.height) return error.InvalidDamage;
        const top: u32 = if (band) |rect| @intCast(rect.top) else 0;
        const bottom: u32 = if (band) |rect| @intCast(rect.bottom) else @intCast(self.height);
        // Both staging textures use the first rows, regardless of screen Y.
        var box = c.D3D11_BOX{ .top = top, .bottom = bottom, .right = @intCast(self.width), .back = 1 };
        api.CopySubresourceRegion.?(self.ctx, @ptrCast(self.read), 0, 0, 0, 0, @ptrCast(self.color), 0, &box);
        {
            var src: c.D3D11_MAPPED_SUBRESOURCE = undefined;
            var dst: c.D3D11_MAPPED_SUBRESOURCE = undefined;
            if (api.Map.?(self.ctx, @ptrCast(self.read), 0, c.D3D11_MAP_READ, 0, &src) < 0) return error.Readback;
            defer api.Unmap.?(self.ctx, @ptrCast(self.read), 0);
            if (api.Map.?(self.ctx, @ptrCast(self.write), 0, c.D3D11_MAP_WRITE, 0, &dst) < 0) return error.FrameUpload;
            defer api.Unmap.?(self.ctx, @ptrCast(self.write), 0);
            var pack = Pack{ .input = @ptrCast(src.pData.?), .output = @ptrCast(dst.pData.?), .src_pitch = src.RowPitch, .dst_pitch = dst.RowPitch, .width = self.width, .height = bottom - top };
            pack.run(workers);
        }
        box.top = 0;
        box.bottom = bottom - top;
        api.CopySubresourceRegion.?(self.ctx, @ptrCast(self.buffer), 0, 0, top, 0, @ptrCast(self.write), 0, &box);
    }
};

// Filtered bitmaps belong to a single Direct2D target. Bound the pixel
// payload to 2 MiB and keep keys independent of transient grid storage.
const GlyphCache = struct {
    const Filter = @import("bitmap_filter.zig").Filter;
    const Entry = struct {
        bitmap: [*c]c.ID2D1Bitmap = null,
        format: [*c]c.IDWriteTextFormat = null,
        text: [16]u16 = undefined,
        len: usize = 0,
        fg: grid.Rgb = .{},
        filter: Filter = .none,
        rect: c.D2D1_RECT_F = .{},
        w: u32 = 0,
        h: u32 = 0,
    };
    const Bucket = struct {
        slots: [4]Entry = @splat(.{}),
        next: usize = 0,
    };
    buckets: [32]Bucket = @splat(.{}),

    fn deinit(self: *GlyphCache) void {
        for (&self.buckets) |*bucket| for (&bucket.slots) |*entry| release(entry.bitmap);
        allocator.destroy(self);
    }
};

const Damage = struct {
    const Image = struct {
        serial: u64,
        skipped: usize,
        x: u32,
        y: u16,
        width: usize,
        height: usize,

        fn from(item: Terminal.Bitmap) Image {
            return .{ .serial = item.serial, .skipped = item.skipped, .x = item.x, .y = @intCast(item.y), .width = item.image.width, .height = item.image.height };
        }

        fn include(self: Image, top: *u16, bottom: *u16, line_height: u16) void {
            top.* = @min(top.*, self.y);
            bottom.* = @max(bottom.*, self.y +| std.math.lossyCast(u16, (self.height - 1) / line_height));
        }
    };
    const State = struct {
        width: i32,
        height: i32,
        columns: u16,
        background: grid.Rgb,
        foreground: grid.Rgb,
        cursor_color: ?grid.Rgb,
        style: grid.CursorStyle,
        blink_dim: bool,
        light: bool,
        alpha: f32,
        alpha_mode: @FieldType(Config.Colors, "alpha_mode"),
        // These settings are applied after grid extraction. Store values
        // only, since the configuration arena can change between frames.
        cursor_colors: ?[2]grid.Rgb,
        beam: Config.Thickness,
        underline: ?Config.Thickness,
        url_color: ?grid.Rgb,
        url_style: grid.Underline,
        underline_links: bool,
        border: ?grid.Rgb,
        dim_amount: f32,
        gamma_correct: bool,
        scaling_filter: @FieldType(Config, "scaling_filter"),
        overflow: bool,
        box_font: bool,
        box_solid: bool,
        box_thickness: f32,
        left: u16,
        top: u16,
    };
    state: ?State = null,
    images: std.ArrayList(Image) = .empty,
    cursor: ?Terminal.Cell = null,
    cells: std.ArrayList(grid.Glyph) = .empty,
    text: std.ArrayList(u16) = .empty,

    fn deinit(self: *Damage) void {
        self.images.deinit(allocator);
        self.cells.deinit(allocator);
        self.text.deinit(allocator);
        self.* = .{};
    }

    fn same(a: grid.Glyph, b: grid.Glyph) bool {
        if (!std.mem.eql(u16, a.text, b.text)) return false;
        var copy = a;
        copy.text = b.text;
        return std.meta.eql(copy, b);
    }

    // An empty band skips presentation. Null requests a complete frame.
    fn update(self: *Damage, state: State, cells: []const grid.Glyph, cursor: ?Terminal.Cell, m: Metrics, images: []const Terminal.Bitmap) !?c.RECT {
        // Bound retained frame data independently of the terminal's history.
        if (cells.len > 4 * 1024 * 1024 / @sizeOf(grid.Glyph)) return error.FrameTooLarge;
        var band: ?c.RECT = null;
        if (std.meta.eql(self.state, @as(?State, state))) {
            const old = self.cells.items;
            var first: usize = 0;
            const len = @min(old.len, cells.len);
            while (first < len and same(old[first], cells[first])) first += 1;
            var tail: usize = 0;
            while (tail < len - first and same(old[old.len - tail - 1], cells[cells.len - tail - 1])) tail += 1;
            var top: u16 = std.math.maxInt(u16);
            var bottom: u16 = 0;
            // Layer order matters when transparent Sixels overlap.
            for (0..@max(images.len, self.images.items.len)) |i| {
                const previous = if (i < self.images.items.len) self.images.items[i] else null;
                const current = if (i < images.len) Image.from(images[i]) else null;
                if (current != null and current.?.serial != 0 and std.meta.eql(previous, current)) continue;
                if (previous) |image| image.include(&top, &bottom, m.height);
                if (current) |image| image.include(&top, &bottom, m.height);
            }
            for ([_][]const grid.Glyph{ old[first .. old.len - tail], cells[first .. cells.len - tail] }) |changed| {
                for (changed) |cell| {
                    top = @min(top, cell.y);
                    bottom = @max(bottom, cell.y);
                }
            }
            if (!std.meta.eql(cursor, self.cursor)) {
                for ([_]?Terminal.Cell{ cursor, self.cursor }) |item| if (item) |pos| {
                    top = @min(top, pos.y);
                    bottom = @max(bottom, pos.y);
                };
            }
            if (top > bottom) return c.RECT{};
            const y0 = m.top + @as(u32, top) * m.height;
            const y1 = m.top + (@as(u32, bottom) + 1) * m.height;
            if (y0 < state.height and y1 <= state.height)
                band = .{ .top = @intCast(y0), .bottom = @intCast(y1), .right = state.width };
        }
        try self.images.resize(allocator, images.len);
        for (images, self.images.items) |item, *dest| dest.* = Image.from(item);
        var units: usize = 0;
        for (cells) |cell| units = try std.math.add(usize, units, cell.text.len);
        if (units > 512 * 1024) return error.FrameTooLarge;
        try self.cells.resize(allocator, cells.len);
        try self.text.resize(allocator, units);
        var offset: usize = 0;
        for (cells, self.cells.items) |cell, *dest| {
            const text = self.text.items[offset..][0..cell.text.len];
            @memcpy(text, cell.text);
            dest.* = cell;
            dest.text = text;
            offset += text.len;
        }
        self.state = state;
        self.cursor = cursor;
        return band;
    }
};

const Renderer = struct {
    damage: Damage = .{},
    band: ?c.RECT = null,
    partial_chain: [*c]c.IDXGISwapChain1 = null,
    glyph_cache: ?*GlyphCache = null,
    ten_bit: TenBitFrame = .{},
    transparent: ?bool = null,
    blur_requested: ?bool = null,
    metrics: Metrics,
    search_caret: ?c.POINT = null,
    factory: [*c]c.ID2D1Factory = null,
    text_factory: [*c]c.IDWriteFactory = null,
    styles: [4]FontList = @splat(.{}),
    emoji: FontList = .{},
    caption_fonts: FontList = .{},
    placement: Placement = .{},
    layout: Config.FontLayout = .{},
    target: [*c]c.ID2D1RenderTarget = null,
    chain: [*c]c.IDXGISwapChain = null,
    surface_format: c.DXGI_FORMAT = c.DXGI_FORMAT_B8G8R8A8_UNORM,
    software: bool = false,
    brush: [*c]c.ID2D1SolidColorBrush = null,

    fn init(metrics: Metrics, family: [:0]const u16) !Renderer {
        return initConfigured(metrics, &.{ .family = family });
    }

    fn requestedFormat(cfg: *const Config) c.DXGI_FORMAT {
        return switch (cfg.surface_bit_depth) {
            .auto => if (cfg.gamma_correct) c.DXGI_FORMAT_R16G16B16A16_FLOAT else c.DXGI_FORMAT_B8G8R8A8_UNORM,
            .@"8-bit" => c.DXGI_FORMAT_B8G8R8A8_UNORM,
            .@"10-bit" => c.DXGI_FORMAT_R10G10B10A2_UNORM,
            .@"16-bit" => c.DXGI_FORMAT_R16G16B16A16_FLOAT,
        };
    }

    fn initConfigured(metrics: Metrics, cfg: *const Config) !Renderer {
        var r = Renderer{ .metrics = metrics, .layout = cfg.layout, .surface_format = requestedFormat(cfg) };
        try r.metrics.setFrame(cfg);
        errdefer r.deinit();
        const d2d = c.IID{ .Data1 = 0x06152247, .Data2 = 0x6f50, .Data3 = 0x465a, .Data4 = .{ 0x92, 0x45, 0x11, 0x8b, 0xfd, 0x3b, 0x60, 0x07 } };
        const dw = c.IID{ .Data1 = 0xb859ee5a, .Data2 = 0xd838, .Data3 = 0x4b5b, .Data4 = .{ 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 } };
        if (c.D2D1CreateFactory(0, &d2d, null, @ptrCast(&r.factory)) < 0) return error.Direct2D;
        var fonts: [*c]c.IDWriteFactory = null;
        if (c.DWriteCreateFactory(0, &dw, @ptrCast(&fonts)) < 0) return error.DirectWrite;
        r.text_factory = fonts;
        var collection: [*c]c.IDWriteFontCollection = null;
        if (fonts.*.lpVtbl.*.GetSystemFontCollection.?(fonts, &collection, 1) < 0) return error.FontCollection;
        defer release(collection);
        for (&r.styles, 0..) |*list, index| {
            if (index != 0) {
                if (cfg.variants[index - 1]) |custom| {
                    try r.loadFamilies(fonts, collection, list, custom);
                    if (list.count > 0) continue;
                }
            }
            var spec = Config.FontVariant{ .family = cfg.family, .style = cfg.font_style.variant(index), .overrides = cfg.font_overrides };
            for (&spec.overrides) |*override| {
                if (override.*) |*face| {
                    face.style = face.style.variant(index);
                }
            }
            try r.loadFamilies(fonts, collection, list, spec);
            if (list.count == 0) {
                spec.family = wide("Consolas");
                try r.loadFamilies(fonts, collection, list, spec);
            }
            if (list.count == 0) return error.FontUnavailable;
        }
        if (r.metrics.caption_height != 0) {
            if (cfg.caption_font) |spec| try r.loadFamilies(fonts, collection, &r.caption_fonts, spec);
            if (r.caption_fonts.count == 0) try r.loadFamilies(fonts, collection, &r.caption_fonts, .{ .family = cfg.family, .style = cfg.font_style, .overrides = cfg.font_overrides });
            if (r.caption_fonts.count == 0) try r.loadFamilies(fonts, collection, &r.caption_fonts, .{ .family = wide("Consolas") });
            if (r.caption_fonts.count == 0) return error.FontUnavailable;
        }
        // DirectWrite's ordinary fallback may stop at a monochrome base glyph.
        // Keep a color face for explicit VS16 requests outside configured lists.
        const emoji = wide("Segoe UI Emoji");
        try r.addFamily(fonts, collection, &r.emoji, .{ .family = emoji }, emoji);
        return r;
    }

    fn loadFamilies(self: *Renderer, fonts: [*c]c.IDWriteFactory, collection: [*c]c.IDWriteFontCollection, list: *FontList, spec: Config.FontVariant) !void {
        var names = std.mem.splitScalar(u16, spec.family, ',');
        var index: usize = 0;
        while (names.next()) |name| : (index += 1) {
            const trimmed = std.mem.trim(u16, name, &.{ ' ', '\t' });
            if (trimmed.len == 0 or trimmed.len > 255 or list.count == list.faces.len) return error.InvalidFont;
            var buffer: [256]u16 = undefined;
            @memcpy(buffer[0..trimmed.len], trimmed);
            buffer[trimmed.len] = 0;
            var face = spec;
            if (index > spec.overrides.len) return error.InvalidFont;
            if (index != 0) {
                if (spec.overrides[index - 1]) |override| {
                    face.size = override.size;
                    face.pixels = override.pixels;
                    face.style = override.style;
                }
            }
            try self.addFamily(fonts, collection, list, face, buffer[0..trimmed.len :0]);
        }
    }

    fn addFamily(self: *Renderer, fonts: [*c]c.IDWriteFactory, collection: [*c]c.IDWriteFontCollection, list: *FontList, spec: Config.FontVariant, family: [:0]const u16) !void {
        var id: u32 = undefined;
        var exists: c.BOOL = 0;
        if (collection.*.lpVtbl.*.FindFamilyName.?(collection, family.ptr, &id, &exists) < 0) return error.FontCollection;
        if (exists == 0) return;
        var group: [*c]c.IDWriteFontFamily = null;
        if (collection.*.lpVtbl.*.GetFontFamily.?(collection, id, &group) < 0) return error.FontFamily;
        defer release(group);
        const weight: c.DWRITE_FONT_WEIGHT = @backingInt(spec.style.weight);
        const style: c.DWRITE_FONT_STYLE = @backingInt(spec.style.slant);
        var font: [*c]c.IDWriteFont = null;
        if (group.*.lpVtbl.*.GetFirstMatchingFont.?(group, weight, 5, style, &font) < 0) return error.Font;
        defer release(font);
        const slot = &list.faces[list.count];
        slot.antialias = spec.style.antialias;
        if (font.*.lpVtbl.*.CreateFontFace.?(font, &slot.face) < 0) return error.FontFace;
        const primary = list == &self.styles[0] and list.count == 0;
        if (primary and slot.glyph('0') == 0) {
            release(slot.face);
            slot.face = null;
            return;
        }
        list.count += 1;
        if (spec.style.feature_count != 0) {
            if (fonts.*.lpVtbl.*.CreateTypography.?(fonts, &slot.typography) < 0) return error.FontFeatures;
            for (spec.style.features[0..spec.style.feature_count]) |feature| {
                if (slot.typography.*.lpVtbl.*.AddFontFeature.?(slot.typography, .{ .nameTag = feature.tag, .parameter = feature.value }) < 0)
                    return error.FontFeatures;
            }
        }
        slot.color_layers = slot.hasColorLayers();
        const m = self.metrics;
        const caption = list == &self.caption_fonts;
        const size: f32 = if (caption) @floatFromInt((m.caption_height + 1) / 2) else if (spec.size) |px| m.zoom.fontSize(m.font_dpi, if (spec.pixels) m.pixel_dpi else m.font_dpi, px, spec.pixels) else m.font;
        slot.bitmap_ppem = slot.bitmapSize(size);
        if (primary) {
            if (spec.size) |px| {
                self.metrics.base_size = px;
                self.metrics.base_pixels = spec.pixels;
                self.metrics.measureSize();
            }
            self.placement = try slot.measure(&self.metrics, self.layout);
        }
        if (fonts.*.lpVtbl.*.CreateTextFormat.?(fonts, family.ptr, collection, weight, style, 5, size, wide("en-us"), &slot.format) < 0) return error.Font;
        if (slot.format.*.lpVtbl.*.SetWordWrapping.?(slot.format, c.DWRITE_WORD_WRAPPING_NO_WRAP) < 0) return error.Font;
        if (caption) {
            if (slot.format.*.lpVtbl.*.SetParagraphAlignment.?(slot.format, c.DWRITE_PARAGRAPH_ALIGNMENT_CENTER) < 0) return error.Font;
            return;
        }
        if (slot.format.*.lpVtbl.*.SetLineSpacing.?(slot.format, c.DWRITE_LINE_SPACING_METHOD_UNIFORM, @floatFromInt(self.metrics.height), self.placement.baseline) < 0) return error.Font;
    }

    fn formatFor(self: *const Renderer, text: []const u16, style: usize) [*c]c.IDWriteTextFormat {
        return self.faceFor(text, style).format;
    }

    // Keep the entire OSC 66 layout so hidden clusters still contribute their
    // advance, including when the renderer compresses the composition.
    fn drawBlinkLayout(self: *Renderer, family: *const FontFamily, text: []const u16, rect: c.D2D1_RECT_F, origin: f32, scale: f32) bool {
        const factory = self.text_factory;
        const layout = family.textLayout(factory, text, rect.right - rect.left, rect.bottom - rect.top) catch return false;
        defer release(layout);
        const rt = self.target;
        const api = rt.*.lpVtbl.*;
        var clear: [*c]c.ID2D1SolidColorBrush = null;
        defer if (clear != null) release(clear);
        var pos: u32 = 0;
        while (pos < text.len) {
            var hit: c.DWRITE_HIT_TEST_METRICS = undefined;
            var x: f32 = undefined;
            var y: f32 = undefined;
            if (layout.*.lpVtbl.*.HitTestTextPosition.?(layout, pos, 0, &x, &y, &hit) < 0 or hit.textPosition != pos or hit.length == 0 or hit.length > text.len - pos) return false;
            if (self.blinkColor(family, text[pos..][0..hit.length])) {
                if (hit.length == text.len) return true;
                if (clear == null and api.CreateSolidColorBrush.?(rt, &.{ .r = 0, .g = 0, .b = 0, .a = 0 }, null, &clear) < 0) return false;
                if (layout.*.lpVtbl.*.SetDrawingEffect.?(layout, @ptrCast(clear), .{ .startPosition = pos, .length = hit.length }) < 0) return false;
            }
            pos += hit.length;
        }
        if (clear == null) return false;
        var old: c.D2D1_MATRIX_3X2_F = undefined;
        if (scale != 1) {
            const matrix = [6]f32{ scale, 0, 0, 1, origin * (1 - scale), 0 };
            api.GetTransform.?(rt, &old);
            api.SetTransform.?(rt, @ptrCast(&matrix));
        }
        defer if (scale != 1) api.SetTransform.?(rt, &old);
        const mode = if (!family.antialias) api.GetTextAntialiasMode.?(rt) else null;
        if (mode != null) api.SetTextAntialiasMode.?(rt, c.D2D1_TEXT_ANTIALIAS_MODE_ALIASED);
        defer if (mode) |previous| api.SetTextAntialiasMode.?(rt, previous);
        api.DrawTextLayout.?(rt, .{ .x = rect.left, .y = rect.top }, layout, @ptrCast(self.brush), 0);
        return true;
    }

    fn blinkColor(self: *const Renderer, family: *const FontFamily, text: []const u16) bool {
        if (FontFamily.presentation(text) == false) return false;
        var it = std.unicode.Utf16LeIterator.init(text);
        const cp = (it.nextCodepoint() catch return false) orelse return false;
        const index = family.glyph(cp);
        const face = if (index == 0 and self.emoji.count != 0) &self.emoji.faces[0] else family;
        if (!face.color_layers) return false;
        if (FontFamily.presentation(text) == true) return true;
        return face.colorBase(if (index == 0) face.glyph(cp) else index);
    }

    fn faceFor(self: *const Renderer, text: []const u16, style: usize) *const FontFamily {
        const list = &self.styles[style];
        if (FontFamily.presentation(text)) |color_requested| {
            for (list.faces[0..list.count]) |*family| {
                if (family.color_layers == color_requested and family.covers(text)) return family;
            }
            if (color_requested and self.emoji.count != 0 and self.emoji.faces[0].covers(text)) return &self.emoji.faces[0];
        }
        if (list.count > 1) {
            for (list.faces[0..list.count]) |*family| {
                if (family.covers(text)) return family;
            }
        }
        return &list.faces[0];
    }

    fn discardSurface(self: *Renderer) void {
        self.damage.deinit();
        self.band = null;
        if (self.glyph_cache) |cache| cache.deinit();
        self.glyph_cache = null;
        release(self.brush);
        release(self.target);
        self.ten_bit.deinit();
        self.brush = null;
        self.target = null;
    }

    fn discard(self: *Renderer) void {
        self.discardSurface();
        release(self.partial_chain);
        self.partial_chain = null;
        release(self.chain);
        self.chain = null;
    }

    fn createChain(self: *Renderer, hwnd: c.HWND, width: u32, height: u32, driver: c.D3D_DRIVER_TYPE) !void {
        var desc = c.DXGI_SWAP_CHAIN_DESC{
            .BufferDesc = .{ .Width = width, .Height = height, .Format = self.surface_format },
            .SampleDesc = .{ .Count = 1 },
            .BufferUsage = c.DXGI_USAGE_RENDER_TARGET_OUTPUT,
            .BufferCount = 1,
            .OutputWindow = hwnd,
            .Windowed = 1,
            // Blit presentation allows the software HWND target to take over
            // even when a retained back buffer prevents resizing the chain.
            .SwapEffect = c.DXGI_SWAP_EFFECT_SEQUENTIAL,
        };
        var device: [*c]c.ID3D11Device = null;
        defer release(device);
        while (c.D3D11CreateDeviceAndSwapChain(null, driver, null, c.D3D11_CREATE_DEVICE_BGRA_SUPPORT, null, 0, c.D3D11_SDK_VERSION, &desc, &self.chain, &device, null, null) < 0) {
            if (desc.SwapEffect == c.DXGI_SWAP_EFFECT_DISCARD) return error.CreateSwapChain;
            desc.SwapEffect = c.DXGI_SWAP_EFFECT_DISCARD;
        }
        errdefer self.discard();
        if (desc.SwapEffect == c.DXGI_SWAP_EFFECT_SEQUENTIAL)
            _ = self.chain.*.lpVtbl.*.QueryInterface.?(self.chain, &c.IID_IDXGISwapChain1, @ptrCast(&self.partial_chain));
        var factory: [*c]c.IDXGIFactory = null;
        if (self.chain.*.lpVtbl.*.GetParent.?(self.chain, &c.IID_IDXGIFactory, @ptrCast(&factory)) < 0) return error.DxgiFactory;
        defer release(factory);
        if (factory.*.lpVtbl.*.MakeWindowAssociation.?(factory, hwnd, c.DXGI_MWA_NO_ALT_ENTER) < 0) return error.WindowAssociation;
    }

    fn createTarget(self: *Renderer, hwnd: c.HWND, width: u32, height: u32, driver: c.D3D_DRIVER_TYPE) !void {
        while (true) {
            self.tryTarget(hwnd, width, height, driver) catch |err| {
                if (self.software or self.surface_format == c.DXGI_FORMAT_B8G8R8A8_UNORM) return err;
                self.discard();
                // ResizeBuffers can fail while an old buffer is referenced.
                // Retry the working format on a fresh chain before changing
                // precision. Only a pre-existing chain can fail this way.
                if (err == error.ResizeBuffers) continue;
                self.surface_format = if (self.surface_format == c.DXGI_FORMAT_R10G10B10A2_UNORM) c.DXGI_FORMAT_R16G16B16A16_FLOAT else c.DXGI_FORMAT_B8G8R8A8_UNORM;
                continue;
            };
            return;
        }
    }

    fn tryTarget(self: *Renderer, hwnd: c.HWND, width: u32, height: u32, driver: c.D3D_DRIVER_TYPE) !void {
        var options = c.D2D1_RENDER_TARGET_PROPERTIES{ .dpiX = 96, .dpiY = 96 };
        if (self.transparent == true) options.pixelFormat = .{ .format = c.DXGI_FORMAT_B8G8R8A8_UNORM, .alphaMode = c.D2D1_ALPHA_MODE_PREMULTIPLIED };
        if (self.software) {
            options.type = c.D2D1_RENDER_TARGET_TYPE_SOFTWARE;
            const props = c.D2D1_HWND_RENDER_TARGET_PROPERTIES{ .hwnd = hwnd, .pixelSize = .{ .width = width, .height = height } };
            var target: [*c]c.ID2D1HwndRenderTarget = null;
            if (self.factory.*.lpVtbl.*.CreateHwndRenderTarget.?(self.factory, &options, &props, &target) < 0) return error.RenderTarget;
            self.target = @ptrCast(target);
            return;
        }
        if (self.chain == null) {
            try self.createChain(hwnd, width, height, driver);
        } else if (self.chain.*.lpVtbl.*.ResizeBuffers.?(self.chain, 0, width, height, c.DXGI_FORMAT_UNKNOWN, 0) < 0) return error.ResizeBuffers;
        var surface: [*c]c.IDXGISurface = null;
        if (self.chain.*.lpVtbl.*.GetBuffer.?(self.chain, 0, &c.IID_IDXGISurface, @ptrCast(&surface)) < 0) return error.BackBuffer;
        defer release(surface);
        if (self.surface_format != c.DXGI_FORMAT_B8G8R8A8_UNORM) {
            if (D2D1CreateDeviceContext(surface, null, &self.target) < 0) {
                if (self.surface_format != c.DXGI_FORMAT_R10G10B10A2_UNORM) return error.SurfaceTarget;
                self.target = try self.ten_bit.init(self.chain);
            }
            self.target.*.lpVtbl.*.SetDpi.?(self.target, 96, 96);
            return;
        }
        if (self.transparent != true) options.pixelFormat = .{ .format = self.surface_format, .alphaMode = c.D2D1_ALPHA_MODE_IGNORE };
        if (self.factory.*.lpVtbl.*.CreateDxgiSurfaceRenderTarget.?(self.factory, surface, &options, &self.target) < 0) return error.SurfaceTarget;
    }

    fn deinit(self: *Renderer) void {
        self.discard();
        for (self.emoji.faces[0..self.emoji.count]) |*family| family.deinit();
        for (self.caption_fonts.faces[0..self.caption_fonts.count]) |*family| family.deinit();
        for (&self.styles) |*list| {
            for (list.faces[0..list.count]) |*family| family.deinit();
        }
        release(self.text_factory);
        release(self.factory);
    }

    // DWM presents FP16 swap chains as linear scRGB. The intermediate
    // surface used to pack 10-bit output still carries encoded RGB.
    fn linearOutput(self: *const Renderer) bool {
        return !self.software and self.surface_format == c.DXGI_FORMAT_R16G16B16A16_FLOAT;
    }

    fn bitmapFormat(self: *const Renderer) c.D2D1_PIXEL_FORMAT {
        return .{ .format = if (self.linearOutput()) c.DXGI_FORMAT_B8G8R8A8_UNORM_SRGB else c.DXGI_FORMAT_B8G8R8A8_UNORM, .alphaMode = c.D2D1_ALPHA_MODE_PREMULTIPLIED };
    }

    fn targetColor(self: *const Renderer, rgb: grid.Rgb) c.D2D1_COLOR_F {
        if (!self.linearOutput()) return color(rgb);
        return .{ .r = GammaInk.linear(rgb.r), .g = GammaInk.linear(rgb.g), .b = GammaInk.linear(rgb.b), .a = 1 };
    }

    fn color(rgb: grid.Rgb) c.D2D1_COLOR_F {
        return .{ .r = @as(f32, @floatFromInt(rgb.r)) / 255, .g = @as(f32, @floatFromInt(rgb.g)) / 255, .b = @as(f32, @floatFromInt(rgb.b)) / 255, .a = 1 };
    }

    fn drawLabel(self: *Renderer, mask: ?*?GammaInk, text: []const u16, family: *const FontFamily, fg: grid.Rgb, bg: grid.Rgb, rect: c.D2D1_RECT_F) void {
        if (mask != null and family.useMask(text)) {
            if (GammaInk.label(mask.?, self, text, family, fg, bg, rect)) |_| return else |_| {}
        }
        self.tint(fg);
        family.draw(self, text, rect, c.D2D1_DRAW_TEXT_OPTIONS_CLIP);
    }

    fn labelWidth(self: *const Renderer, label: []const u16, available: f32, height: f32) f32 {
        return self.styledWidth(label, available, height, 0);
    }

    fn styledWidth(self: *const Renderer, label: []const u16, available: f32, height: f32, style: usize) f32 {
        if (label.len == 0) return 0;
        const factory = self.text_factory;
        const layout = self.faceFor(label, style).textLayout(factory, label, available, height) catch return available;
        defer release(layout);
        var metrics: c.DWRITE_TEXT_METRICS = undefined;
        if (layout.*.lpVtbl.*.GetMetrics.?(layout, &metrics) < 0) return available;
        return @ceil(metrics.widthIncludingTrailingWhitespace);
    }

    fn underline(self: *Renderer, style: grid.Underline, x: f32, y: f32, offset: f32, thickness: f32) void {
        const rt = self.target;
        const api = rt.*.lpVtbl.*;
        const brush: [*c]c.ID2D1Brush = @ptrCast(self.brush);
        const width: f32 = @floatFromInt(self.metrics.width);
        const height: f32 = @floatFromInt(self.metrics.height);
        const pad_x: f32 = @floatFromInt(self.metrics.left);
        // Double and curly strokes normally occupy three pixel bands.
        // Short rows can only fit a single line or a two-level wave.
        const multi = style == .double or style == .curly;
        const step = if (multi) @min(thickness, @max(1, @floor(height / 3))) else @min(thickness, height);
        const extent = if (multi) @min(height, 3 * step) else step;
        const baseline = y + std.math.clamp(offset, 0, height - extent);
        switch (style) {
            .none => {},
            .single, .double => {
                api.FillRectangle.?(rt, &.{ .left = x, .top = baseline, .right = x + width, .bottom = baseline + step }, brush);
                if (style == .double and height >= 3) api.FillRectangle.?(rt, &.{ .left = x, .top = baseline + 2 * step, .right = x + width, .bottom = baseline + 3 * step }, brush);
            },
            .dotted, .dashed, .curly => {
                var dx: f32 = 0;
                while (dx < width) : (dx += 1) {
                    const phase: usize = @intFromFloat(@floor((x + dx - pad_x) / step));
                    if (style == .dotted and phase % 2 != 0) continue;
                    if (style == .dashed and phase % 6 >= 4) continue;
                    const wave = [_]f32{ 1, 0, 0, 1, 2, 2 };
                    const top = baseline + if (style == .curly) @min(wave[phase % wave.len] * step, extent - step) else 0;
                    api.FillRectangle.?(rt, &.{ .left = x + dx, .top = top, .right = x + dx + 1, .bottom = top + step }, brush);
                }
            },
        }
    }

    fn filteredGlyph(self: *Renderer, family: *const FontFamily, text: []const u16, fg: grid.Rgb, rect: c.D2D1_RECT_F, clip: c.D2D1_RECT_F, filter: @import("bitmap_filter.zig").Filter, workers: ?u32) !bool {
        if (text.len == 0) return false;
        const bitmap = family.bitmap_ppem != 0 and filter != .none;
        // DirectWrite emits encoded COLR palette values even on scRGB
        // targets. Rasterize those layers as sRGB before uploading them.
        const convert_color = self.linearOutput() and !family.useMask(text) and self.blinkColor(family, text);
        if (!bitmap and !convert_color) return false;
        const w: u32 = @intFromFloat(clip.right - clip.left);
        const h: u32 = @intFromFloat(clip.bottom - clip.top);
        const local = c.D2D1_RECT_F{ .left = rect.left - clip.left, .top = rect.top - clip.top, .right = rect.right - clip.left, .bottom = rect.bottom - clip.top };
        const out = self.target.*.lpVtbl.*;
        var bucket: ?*GlyphCache.Bucket = null;
        if (text.len <= 16 and @as(u64, w) * h <= 4096) {
            if (self.glyph_cache == null) {
                const cache = try allocator.create(GlyphCache);
                cache.* = .{};
                self.glyph_cache = cache;
            }
            const cache = self.glyph_cache.?;
            const hash = if (text.len == 1) text[0] else std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(text));
            bucket = &cache.buckets[hash % cache.buckets.len];
            for (&bucket.?.slots) |*entry| {
                if (entry.bitmap != null and entry.format == family.format and entry.filter == filter and entry.w == w and entry.h == h and
                    std.meta.eql(entry.fg, fg) and std.meta.eql(entry.rect, local) and std.mem.eql(u16, entry.text[0..entry.len], text))
                {
                    out.DrawBitmap.?(self.target, entry.bitmap, &clip, 1, c.D2D1_BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR, null);
                    return true;
                }
            }
        }
        var scale: f32 = 1;
        if (bitmap and family.covers(text)) {
            var it = std.unicode.Utf16LeIterator.init(text);
            const glyph = family.glyph((try it.nextCodepoint()) orelse return false);
            if (glyph >= family.bitmap_first and glyph <= family.bitmap_last) {
                const size = family.format.*.lpVtbl.*.GetFontSize.?(family.format);
                const ratio = @as(f32, @floatFromInt(family.bitmap_ppem)) / size;
                if (ratio > 1 and ratio <= 128) scale = ratio;
            }
        }
        if (scale == 1 and !convert_color) return false;
        const sw: u32 = @intFromFloat(@ceil(scale * @as(f32, @floatFromInt(w))));
        const sh: u32 = @intFromFloat(@ceil(scale * @as(f32, @floatFromInt(h))));
        var surface = try GammaInk.createSurface(self, sw, sh, true);
        defer surface.deinit();
        const rt = surface.target;
        const api = rt.*.lpVtbl.*;
        api.SetDpi.?(rt, 96 * scale, 96 * scale);
        if (!family.antialias) api.SetTextAntialiasMode.?(rt, c.D2D1_TEXT_ANTIALIAS_MODE_ALIASED);
        api.BeginDraw.?(rt);
        api.Clear.?(rt, &.{});
        surface.brush.*.lpVtbl.*.SetColor.?(surface.brush, &color(fg));
        const options: c.D2D1_DRAW_TEXT_OPTIONS = if (FontFamily.presentation(text) == false) 0 else c.D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT;
        family.drawText(self.text_factory, @ptrCast(rt), @ptrCast(surface.brush), text, local, options);
        if (api.EndDraw.?(rt, null, null) < 0 or c.GdiFlush() == 0) return error.MaskDraw;
        const raw = surface.pixels[0 .. sw * sh];
        const pixels = if (scale == 1) raw else try filter.shrink(allocator, raw, sw, w, h, workers);
        defer if (scale != 1) allocator.free(pixels);
        if (self.linearOutput()) GammaInk.prepareColorGlyph(pixels);
        var bmp: [*c]c.ID2D1Bitmap = null;
        if (out.CreateBitmap.?(self.target, .{ .width = w, .height = h }, pixels.ptr, w * 4, &.{
            .pixelFormat = self.bitmapFormat(),
            .dpiX = 96,
            .dpiY = 96,
        }, &bmp) < 0) return error.MaskBitmap;
        out.DrawBitmap.?(self.target, bmp, &clip, 1, c.D2D1_BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR, null);
        if (bucket) |b| {
            const entry = &b.slots[b.next];
            b.next = (b.next + 1) % b.slots.len;
            release(entry.bitmap);
            entry.* = .{ .bitmap = bmp, .format = family.format, .len = text.len, .fg = fg, .filter = filter, .rect = local, .w = w, .h = h };
            @memcpy(entry.text[0..text.len], text);
        } else release(bmp);
        return true;
    }

    fn tint(self: *Renderer, rgb: grid.Rgb) void {
        self.brush.*.lpVtbl.*.SetColor.?(self.brush, &self.targetColor(rgb));
    }

    fn paint(self: *Renderer, hwnd: c.HWND, cells: []const grid.Glyph, view: *const grid.Grid, cursor: ?Terminal.Cell, cfg: *const Config, overlay: Overlay, flash: bool) !void {
        self.draw(hwnd, cells, view, cursor, cfg, overlay, flash) catch {
            self.discard();
            self.software = true;
            errdefer self.discard();
            try self.draw(hwnd, cells, view, cursor, cfg, overlay, flash);
        };
    }

    fn transparencyEffects() bool {
        // Acrylic becomes a solid fill when the user turns off transparency
        // effects. Preserve the terminal's existing per-cell alpha in that case.
        var enabled: u32 = 0;
        var size: u32 = @sizeOf(u32);
        var user: c.HKEY = null;
        if (c.RegOpenCurrentUser(c.KEY_QUERY_VALUE | c.KEY_ENUMERATE_SUB_KEYS, &user) != c.ERROR_SUCCESS) return true;
        defer _ = c.RegCloseKey(user);
        const result = c.RegGetValueW(user, wide("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"), wide("EnableTransparency"), c.RRF_RT_REG_DWORD, null, &enabled, &size);
        return result != c.ERROR_SUCCESS or enabled != 0;
    }

    fn backdropType(theme: *const Config.Colors, effects: bool) u32 {
        return if (theme.alpha < 1 and theme.blur and effects) c.DWMSBT_TRANSIENTWINDOW else c.DWMSBT_NONE;
    }

    fn composition(self: *Renderer, hwnd: c.HWND, theme: *const Config.Colors) !void {
        const enabled = theme.alpha < 1;
        const blur = enabled and theme.blur;
        if (self.blur_requested != blur) {
            // DWM owns the backdrop. Unsupported systems retain normal alpha.
            const backdrop = backdropType(theme, blur and transparencyEffects());
            _ = c.DwmSetWindowAttribute(hwnd, c.DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, @sizeOf(u32));
            self.blur_requested = blur;
        }
        if (self.transparent == enabled) return;
        // Opt the client surface into DWM alpha composition without blurring text.
        const region = if (enabled) c.CreateRectRgn(-1, -1, 0, 0) orelse return error.CreateRegion else null;
        defer if (region != null) {
            _ = c.DeleteObject(region);
        };
        const options = c.DWM_BLURBEHIND{ .dwFlags = if (enabled) c.DWM_BB_ENABLE | c.DWM_BB_BLURREGION else c.DWM_BB_ENABLE, .fEnable = @intFromBool(enabled), .hRgnBlur = region };
        if (c.DwmEnableBlurBehindWindow(hwnd, &options) < 0 and enabled) return error.WindowComposition;
        self.discardSurface();
        self.transparent = enabled;
    }

    fn cellAlpha(theme: *const Config.Colors, cell: *const grid.Glyph, background: grid.Rgb) f32 {
        const same = std.meta.eql(cell.bg, background);
        return switch (theme.alpha_mode) {
            .default => if (cell.explicit_bg or !same) 1 else theme.alpha,
            .matching => if (same) theme.alpha else 1,
            .all => theme.alpha,
        };
    }

    fn draw(self: *Renderer, hwnd: c.HWND, cells: []const grid.Glyph, view: *const grid.Grid, cursor: ?Terminal.Cell, cfg: *const Config, overlay: Overlay, flash: bool) !void {
        var rc: c.RECT = undefined;
        if (c.GetClientRect(hwnd, &rc) == 0 or rc.right <= 0 or rc.bottom <= 0) return;
        var effective = cfg.activeColors().*;
        if (view.background_alpha) |alpha| effective.alpha = alpha;
        const theme = &effective;
        try self.composition(hwnd, theme);
        if (self.target == null) try self.createTarget(hwnd, @intCast(rc.right), @intCast(rc.bottom), c.D3D_DRIVER_TYPE_HARDWARE);
        var label: [24]u16 = undefined;
        self.band = null;
        if (self.partial_chain != null and !cfg.damage_whole_window and !flash and
            self.metrics.caption == 0 and overlay.links == null and overlay.timer == null and
            overlay.prompt == null and overlay.search == null and Indicator.resolve(view, cfg, &label) == null)
        {
            self.band = self.damage.update(.{
                .width = rc.right,
                .height = rc.bottom,
                .columns = view.columns,
                .background = view.background,
                .foreground = view.foreground,
                .cursor_color = view.cursor_color,
                .style = view.cursor_style,
                .blink_dim = view.blink_dim,
                .light = cfg.theme == .light,
                .alpha = theme.alpha,
                .alpha_mode = theme.alpha_mode,
                .cursor_colors = theme.cursor_colors,
                .beam = cfg.beam_thickness,
                .underline = cfg.underline_thickness,
                .url_color = theme.url_color,
                .url_style = cfg.url_style,
                .underline_links = cfg.osc8_underline == .always,
                .border = if (self.metrics.border != 0) cfg.border_color orelse cfg.caption_color else null,
                .dim_amount = view.intensity.dim_amount,
                .gamma_correct = cfg.gamma_correct,
                .scaling_filter = cfg.scaling_filter,
                .overflow = cfg.overflowing_glyphs,
                .box_font = cfg.box_font,
                .box_solid = cfg.box_solid,
                .box_thickness = cfg.box_thickness,
                .left = self.metrics.left,
                .top = self.metrics.top,
            }, cells, cursor, self.metrics, overlay.images) catch blk: {
                self.damage.deinit();
                break :blk null;
            };
            if (self.band) |rect| if (rect.bottom == 0) return;
        } else self.damage.state = null;
        errdefer self.damage.state = null;
        try self.paintFrame(rc, cells, view, cursor, cfg, theme, overlay, flash);
        if (self.chain == null) return;
        if (self.band) |*rect| {
            const params = c.DXGI_PRESENT_PARAMETERS{ .DirtyRectsCount = 1, .pDirtyRects = rect };
            const status = self.partial_chain.*.lpVtbl.*.Present1.?(self.partial_chain, 1, 0, &params);
            if (status == 0) return;
            self.damage.state = null;
            if (status > 0) return;
            // Drivers that reject dirty rectangles still support full blits.
            release(self.partial_chain);
            self.partial_chain = null;
            self.band = null;
            try self.paintFrame(rc, cells, view, cursor, cfg, theme, overlay, flash);
        }
        const status = self.chain.*.lpVtbl.*.Present.?(self.chain, 1, 0);
        if (status != 0) self.damage.state = null;
        if (status < 0) return error.PresentFailed;
    }

    fn promptRect(self: *Renderer, rect: Confirmation.Rect) c.D2D1_RECT_F {
        const m = self.metrics;
        return .{
            .left = @floatFromInt(m.left + rect.x * m.width),
            .top = @floatFromInt(m.top + rect.y * m.height),
            .right = @floatFromInt(m.left + (rect.x + rect.w) * m.width),
            .bottom = @floatFromInt(m.top + (rect.y + rect.h) * m.height),
        };
    }

    fn promptLabel(self: *Renderer, mask: ?*?GammaInk, text: []const u16, rect: Confirmation.Rect, colors: [2]grid.Rgb) void {
        if (text.len == 0) return;
        self.drawLabel(mask, text, self.faceFor(text, 0), colors[0], colors[1], self.promptRect(rect));
    }

    fn promptShade(bg: grid.Rgb, fg: grid.Rgb, percent: u16) grid.Rgb {
        var result: grid.Rgb = undefined;
        inline for (.{ "r", "g", "b" }) |field| {
            @field(result, field) = @intCast((@as(u16, @field(bg, field)) * (100 - percent) + @as(u16, @field(fg, field)) * percent + 50) / 100);
        }
        return result;
    }

    fn drawPrompt(self: *Renderer, prompt: *Confirmation.Prompt, view: *const grid.Grid, theme: *const Config.Colors, mask: ?*?GammaInk) void {
        const rt = self.target;
        const brush: [*c]c.ID2D1Brush = @ptrCast(self.brush);
        const box = prompt.box;
        const accent = theme.indicator_colors orelse [2]grid.Rgb{ view.indicator_fg, view.indicator_bg };
        const fg = view.foreground;
        const bg = view.background;
        const panel = promptShade(bg, fg, 10);
        const header = if (prompt.bar) accent else [2]grid.Rgb{ fg, panel };
        const body = [2]grid.Rgb{ fg, promptShade(bg, fg, 4) };
        const highlight = theme.search_match orelse view.search_match;
        const inactive = [2]grid.Rgb{ fg, promptShade(bg, fg, 20) };
        const bounds = self.promptRect(box);
        self.tint(header[1]);
        rt.*.lpVtbl.*.FillRectangle.?(rt, &bounds, brush);
        const title = prompt.kind.title();
        const span = if (prompt.bar) box.w - 18 else box.w - 2 * prompt.inset;
        const left = box.x + prompt.inset;
        const top = box.y + prompt.padding;
        for (0..prompt.header_rows) |i| {
            const line = title[i * span .. @min(title.len, (i + 1) * span)];
            const rect = self.promptRect(.{ .x = left, .y = top + i, .w = span, .h = 1 });
            self.drawLabel(mask, line, self.faceFor(line, 1), header[0], header[1], rect);
        }
        if (prompt.visible != 0) {
            const y = top + prompt.header_rows + prompt.padding;
            self.tint(body[1]);
            rt.*.lpVtbl.*.FillRectangle.?(rt, &self.promptRect(.{ .x = left - 1, .y = y, .w = span + 2, .h = prompt.visible }), brush);
            for (prompt.lines.items[prompt.offset..][0..prompt.visible], 0..) |line, i| {
                self.promptLabel(mask, line, .{ .x = left, .y = y + i, .w = span, .h = 1 }, body);
            }
            if (prompt.lines.items.len > prompt.visible and span >= title.len + 11)
                self.promptLabel(mask, wide("PgUp/PgDn"), .{ .x = left + span - 9, .y = top, .w = 9, .h = 1 }, header);
        }
        for (prompt.buttons, 0..) |button, i| {
            const selected = prompt.selected == (i == 1);
            const pair = if (selected) highlight else inactive;
            self.tint(pair[1]);
            rt.*.lpVtbl.*.FillRectangle.?(rt, &self.promptRect(button), brush);
            const word: []const u16 = if (button.w < 5) (if (i == 0) wide("No") else wide("Yes")) else if (i == 0) (if (selected) wide("[No]") else wide("No")) else (if (selected) wide("[Yes]") else wide("Yes"));
            // An even number of glyphs needs a half-cell inset in a seven-cell button.
            var label = self.promptRect(button);
            const width: f32 = @floatFromInt((button.w -| word.len) * self.metrics.width);
            label.left += @floor(width / 2);
            self.drawLabel(mask, word, self.faceFor(word, @intFromBool(selected)), pair[0], pair[1], label);
        }
        if (!prompt.bar) {
            // Keep the stroke inside the grid footprint even on compact layouts.
            self.tint(promptShade(accent[1], fg, 35));
            const stroke: f32 = @floatFromInt(@max(1, self.metrics.height / 16));
            const d = stroke / 2;
            rt.*.lpVtbl.*.DrawRectangle.?(rt, &.{
                .left = bounds.left + d,
                .top = bounds.top + d,
                .right = bounds.right - d,
                .bottom = bounds.bottom - d,
            }, brush, stroke, null);
        }
    }

    fn paintFrame(self: *Renderer, rc: c.RECT, cells: []const grid.Glyph, view: *const grid.Grid, cursor: ?Terminal.Cell, cfg: *const Config, theme: *const Config.Colors, overlay: Overlay, flash: bool) !void {
        const rt = self.target;
        const api = rt.*.lpVtbl.*;
        if (self.brush == null and api.CreateSolidColorBrush.?(rt, &.{ .r = 0.9, .g = 0.93, .b = 0.96, .a = 1 }, null, &self.brush) < 0)
            return error.Brush;
        api.BeginDraw.?(rt);
        if (self.band) |rect| api.PushAxisAlignedClip.?(rt, &.{
            .top = @floatFromInt(rect.top),
            .right = @floatFromInt(rect.right),
            .bottom = @floatFromInt(rect.bottom),
        }, c.D2D1_ANTIALIAS_MODE_ALIASED);
        // A fallback frame can be presented, but must not suppress a retry
        // when the next paint has the same cells and rendering settings.
        var gamma: ?GammaInk = if (cfg.gamma_correct) GammaInk.init(self) catch blk: {
            self.damage.state = null;
            break :blk null;
        } else null;
        defer if (gamma) |*ink| ink.deinit();
        var background = self.targetColor(view.background);
        background.a = theme.alpha;
        api.Clear.?(rt, &background);
        const brush: [*c]c.ID2D1Brush = @ptrCast(self.brush);
        const m = self.metrics;
        const width: f32 = @floatFromInt(m.width);
        const height: f32 = @floatFromInt(m.height);
        const pad_x: f32 = @floatFromInt(m.left);
        const pad_y: f32 = @floatFromInt(m.top);
        const block = cursor != null and view.cursor_style == .block;
        var caret = cfg.activeColors().cursor_colors orelse [2]grid.Rgb{ view.background, view.foreground };
        const thickness = Box.stroke(width, height, m.font_dpi, cfg.box_thickness);
        for (cells) |cell| {
            if (cursor != null and cell.x == cursor.?.x and cell.y == cursor.?.y and cfg.activeColors().cursor_colors == null and !std.meta.eql(cell.bg, cell.fg)) caret = .{ cell.bg, cell.fg };
            const same = std.meta.eql(cell.bg, view.background);
            const alpha = cellAlpha(theme, &cell, view.background);
            if (same and alpha == theme.alpha) continue;
            const x = pad_x + width * @as(f32, @floatFromInt(cell.x));
            const y = pad_y + height * @as(f32, @floatFromInt(cell.y));
            const bounds = c.D2D1_RECT_F{ .left = x, .top = y, .right = x + width, .bottom = y + height };
            if (alpha == 1) {
                self.tint(cell.bg);
                api.FillRectangle.?(rt, &bounds, brush);
            } else {
                // Replace the background instead of blending two translucent layers.
                var fill = self.targetColor(cell.bg);
                fill.a = alpha;
                api.PushAxisAlignedClip.?(rt, &bounds, c.D2D1_ANTIALIAS_MODE_ALIASED);
                api.Clear.?(rt, &fill);
                api.PopAxisAlignedClip.?(rt);
            }
        }
        for (overlay.images) |item| {
            const img = item.image;
            const origin = @as(usize, m.top) + @as(usize, @intCast(item.y)) * m.height;
            const first = if (self.band) |rect| @as(usize, @intCast(rect.top)) -| origin else 0;
            const end = if (self.band) |rect| @min(img.height, @as(usize, @intCast(rect.bottom)) -| origin) else img.height;
            if (first >= end) continue;
            var bitmap: [*c]c.ID2D1Bitmap = null;
            if (api.CreateBitmap.?(rt, .{ .width = @intCast(img.width), .height = @intCast(end - first) }, img.pixels[first * item.stride() ..].ptr, @intCast(item.stride() * 4), &.{
                .pixelFormat = self.bitmapFormat(),
                .dpiX = 96,
                .dpiY = 96,
            }, &bitmap) < 0) {
                // The CPU backdrop no longer matches the target for this frame.
                self.damage.state = null;
                if (gamma) |*ink| ink.deinit();
                gamma = null;
                continue;
            }
            defer release(bitmap);
            const x = pad_x + width * @as(f32, @floatFromInt(item.x));
            const y: f32 = @floatFromInt(origin + first);
            api.DrawBitmap.?(rt, bitmap, &.{ .left = x, .top = y, .right = x + @as(f32, @floatFromInt(img.width)), .bottom = @floatFromInt(origin + end) }, 1, c.D2D1_BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR, null);
        }
        if (view.cursor_color) |override| caret[1] = override;
        if (block) {
            const x = pad_x + width * @as(f32, @floatFromInt(cursor.?.x));
            const y = pad_y + height * @as(f32, @floatFromInt(cursor.?.y));
            self.tint(caret[1]);
            api.FillRectangle.?(rt, &.{ .left = x, .top = y, .right = x + width, .bottom = y + height }, brush);
        }
        for (cells) |cell| {
            if (self.band) |rect| {
                const row_top = m.top + @as(u32, cell.y) * m.height;
                if (row_top < rect.top or row_top >= rect.bottom) continue;
            }
            const x = pad_x + width * @as(f32, @floatFromInt(cell.x));
            const y = pad_y + height * @as(f32, @floatFromInt(cell.y));
            const on_cursor = block and cell.x == cursor.?.x and cell.y == cursor.?.y;
            const fg = if (on_cursor) caret[0] else view.foregroundFor(&cell);
            self.tint(fg);
            const p = self.placement;
            const rect = c.D2D1_RECT_F{ .left = x + p.dx, .top = y + p.dy, .right = x + p.dx + 2 * width, .bottom = y + p.dy + height };
            const index = @as(usize, @intFromBool(cell.bold)) + 2 * @as(usize, @intFromBool(cell.italic));
            const box = Box{ .renderer = self, .x = x, .y = y, .w = width, .h = height, .t = thickness };
            const cp: u21 = if (cell.text.len == 1) cell.text[0] else if (cell.text.len == 2 and std.unicode.utf16IsHighSurrogate(cell.text[0])) std.unicode.utf16DecodeSurrogatePair(cell.text) catch 0 else 0;
            if (cell.text.len != 0 and cp != ' ' and (cfg.box_font or !box.draw(cp, cfg.box_solid))) ink: {
                const family = self.faceFor(cell.text, index);
                const blink_off = view.blink_dim and cell.blink;
                if (blink_off and !cell.forced and self.blinkColor(family, cell.text)) break :ink;
                const span = @min(view.columns -| cell.x, cell.columns + @as(u16, @intFromBool(!cell.forced and cfg.overflowing_glyphs)));
                // Glyph offsets move the ink, never the grid's clipping boundary.
                const clip = c.D2D1_RECT_F{ .left = x, .top = y, .right = x + width * @as(f32, @floatFromInt(span)), .bottom = y + height };
                api.PushAxisAlignedClip.?(rt, &clip, c.D2D1_ANTIALIAS_MODE_ALIASED);
                defer api.PopAxisAlignedClip.?(rt);
                const available = clip.right - clip.left;
                const natural = if (cell.forced) self.styledWidth(cell.text, 65536, height, index) else 0;
                const compress = natural > available and available > 0;
                if (blink_off and cell.forced and self.drawBlinkLayout(family, cell.text, rect, x, if (compress) available / natural else 1)) break :ink;
                const filtered = !compress and (self.filteredGlyph(family, cell.text, fg, rect, clip, cfg.scaling_filter, cfg.workers) catch blk: {
                    self.damage.state = null;
                    break :blk false;
                });
                const bitmap = if (!filtered and !compress and gamma != null and family.useMask(cell.text)) gamma.?.glyph(self, cell.text, family, fg, if (on_cursor) caret[1] else cell.bg, .{
                    .images = overlay.images,
                    .alpha = if (on_cursor) 1 else cellAlpha(theme, &cell, view.background),
                    .x = cell.x,
                    .y = cell.y,
                    .cursor = if (block) cursor else null,
                    .cursor_color = caret[1],
                }) catch blk: {
                    self.damage.state = null;
                    break :blk null;
                } else null;
                if (bitmap) |bmp| {
                    api.DrawBitmap.?(rt, bmp, &.{ .left = x, .top = y, .right = x + 3 * width, .bottom = y + height }, 1, c.D2D1_BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR, null);
                } else if (compress) {
                    const scale = available / natural;
                    const matrix = [6]f32{ scale, 0, 0, 1, x * (1 - scale), 0 };
                    var old: c.D2D1_MATRIX_3X2_F = undefined;
                    api.GetTransform.?(rt, &old);
                    api.SetTransform.?(rt, @ptrCast(&matrix));
                    family.draw(self, cell.text, rect, 0);
                    api.SetTransform.?(rt, &old);
                } else if (!filtered) family.draw(self, cell.text, rect, 0);
            }
            if (cell.overline) api.FillRectangle.?(rt, &.{ .left = x, .top = y, .right = x + width, .bottom = y + p.underline_height }, brush);
            if (cell.strike) api.FillRectangle.?(rt, &.{ .left = x, .top = y + p.strike, .right = x + width, .bottom = y + p.strike + p.strike_height }, brush);
            if (cell.underline != .none) {
                if (cell.underline_color) |rgb| self.tint(rgb);
                self.underline(cell.underline, x, y, p.underline, p.underline_height);
            }
            if (cell.detected_url or (cell.linked and (overlay.links != null or cfg.osc8_underline == .always))) {
                self.tint(cfg.activeColors().url_color orelse cell.fg);
                // Detected URLs can end on a composed glyph whose blank
                // continuation cells have no separate render entries.
                for (0..cell.columns) |column| {
                    self.underline(cfg.url_style, x + width * @as(f32, @floatFromInt(column)), y, height - 3 * m.stroke, m.stroke);
                }
            }
        }
        var label_mask: ?GammaInk = null;
        defer if (label_mask) |*ink| ink.deinit();
        const labels = if (cfg.gamma_correct) &label_mask else null;
        // Anchor overlays to the content area, including when a match near
        // the last row moves the search field to the top of the window.
        const inset: f32 = @floatFromInt(m.border);
        const start: f32 = @floatFromInt(m.caption + m.border);
        const right_edge = @as(f32, @floatFromInt(rc.right)) - inset;
        const bottom_edge = @as(f32, @floatFromInt(rc.bottom)) - inset;
        const usable = @max(0, right_edge - inset);
        if (overlay.links) |mode| {
            const colors = theme.jump_colors orelse view.jump_colors;
            for (mode.items.items) |item| {
                if (!std.mem.startsWith(u16, item.label, mode.prefix[0..mode.used])) continue;
                const suffix = (if (mode.show_uri) item.detail else item.label)[mode.used..];
                const family = self.faceFor(suffix, 1);
                var span = @min(usable, width * @as(f32, @floatFromInt(suffix.len)));
                for (suffix) |unit| if (unit >= 128) {
                    span = @min(usable, @max(span, self.styledWidth(suffix, usable, height, 1)));
                    break;
                };
                if (span <= 0) continue;
                const x = @min(pad_x + width * @as(f32, @floatFromInt(item.x)), right_edge - span);
                const y = pad_y + height * @as(f32, @floatFromInt(item.y));
                const rect = c.D2D1_RECT_F{ .left = x, .top = y, .right = x + span, .bottom = y + height };
                self.tint(colors[1]);
                api.FillRectangle.?(rt, &rect, brush);
                self.drawLabel(labels, suffix, family, colors[0], colors[1], rect);
            }
        }
        self.tint(caret[1]);
        if (cursor) |cell| {
            const x = pad_x + width * @as(f32, @floatFromInt(cell.x));
            const top = pad_y + height * @as(f32, @floatFromInt(cell.y));
            const bottom = top + height;
            const beam = cfg.beam_thickness.resolve(m.font_dpi, width);
            switch (view.cursor_style) {
                .block => {},
                .beam => api.FillRectangle.?(rt, &.{ .left = x, .top = top, .right = x + beam, .bottom = bottom }, brush),
                .underline => {
                    const line = if (cfg.underline_thickness) |t| t.resolve(m.font_dpi, height) else self.placement.font_underline_height;
                    const y = top + std.math.clamp(self.placement.underline_origin + line, 0, height - line);
                    api.FillRectangle.?(rt, &.{ .left = x, .top = y, .right = x + width, .bottom = y + line }, brush);
                },
                .hollow => {
                    const stroke = @min(m.stroke, @floor((@min(width, height) - 1) / 2));
                    if (stroke < 1) {
                        api.FillRectangle.?(rt, &.{ .left = x, .top = top, .right = x + width, .bottom = bottom }, brush);
                    } else {
                        const stroke_inset = stroke / 2;
                        api.DrawRectangle.?(rt, &.{ .left = x + stroke_inset, .top = top + stroke_inset, .right = x + width - stroke_inset, .bottom = bottom - stroke_inset }, brush, stroke, null);
                    }
                },
            }
        }
        var label_buffer: [24]u16 = undefined;
        if (Indicator.resolve(view, cfg, &label_buffer)) |indicator| {
            const margin = @round(@as(f32, @floatFromInt(m.dpi)) / 32);
            const right = right_edge - margin;
            const available = bottom_edge;
            const span = self.labelWidth(indicator.label, usable, height);
            const x = right - span - margin;
            const y = start + height + @floor(indicator.fraction * @max(0, available - start - 3 * height));
            if (x >= inset + margin and y + height + margin <= available) {
                const colors = theme.indicator_colors orelse [2]grid.Rgb{ view.indicator_fg, view.indicator_bg };
                self.tint(colors[1]);
                api.FillRectangle.?(rt, &.{ .left = x - margin, .top = y - margin, .right = right, .bottom = y + height + margin }, brush);
                if (indicator.label.len != 0) {
                    const box = c.D2D1_RECT_F{ .left = x, .top = y, .right = right, .bottom = y + height + margin };
                    self.drawLabel(labels, indicator.label, self.faceFor(indicator.label, 0), colors[0], colors[1], box);
                }
            }
        }
        if (overlay.timer) |timer| {
            timer.sample();
            if (cfg.render_timer == .osd or cfg.render_timer == .both) {
                if (timer.micros) |us| {
                    var bytes: [64]u8 = undefined;
                    const label = std.fmt.bufPrint(&bytes, "{d:.2} us", .{us}) catch unreachable;
                    var text: [64]u16 = undefined;
                    for (label, 0..) |ch, i| text[i] = ch;
                    const margin = @round(@as(f32, @floatFromInt(m.dpi)) / 32);
                    const right = right_edge;
                    const left = @max(inset, right - self.labelWidth(text[0..label.len], usable, height) - 2 * margin);
                    self.tint(.{ .r = 20, .g = 20, .b = 20 });
                    api.FillRectangle.?(rt, &.{ .left = left, .top = start, .right = right, .bottom = start + height + 2 * margin }, brush);
                    const bounds = c.D2D1_RECT_F{ .left = left + margin, .top = start + margin, .right = right, .bottom = start + height + margin };
                    if (bounds.left < right) self.drawLabel(labels, text[0..label.len], self.faceFor(text[0..label.len], 0), .{ .r = 255, .g = 255, .b = 255 }, .{ .r = 20, .g = 20, .b = 20 }, bounds);
                }
            }
        }
        self.search_caret = null;
        if (overlay.search) |box| search: {
            if (usable <= 0 or bottom_edge <= start) break :search;
            const colors = if (box.matched) theme.search_match orelse view.search_match else theme.search_miss orelse view.search_miss;
            const right = right_edge;
            const bottom = bottom_edge;
            const margin = @min(@floor(width / 2), usable / 4, (bottom - start) / 4);
            const span = @min(usable, @max(24 * width, self.labelWidth(box.text, usable, height) + 2 * margin));
            const left = right - span;
            const high = height + 2 * margin;
            const overlap = if (view.last_selected_row) |row| pad_y + (@as(f32, @floatFromInt(row)) + 1) * height > bottom - high else false;
            const top = if (overlap) start else @max(start, bottom - high);
            self.tint(colors[1]);
            api.FillRectangle.?(rt, &.{ .left = left, .top = top, .right = right, .bottom = top + high }, brush);
            const until_caret = self.labelWidth(box.text[0 .. box.caret + 1], usable, height);
            const shift = @max(0, until_caret + 2 * margin + width - span);
            const clip = c.D2D1_RECT_F{ .left = left + margin, .top = top, .right = right - margin, .bottom = top + high };
            api.PushAxisAlignedClip.?(rt, &clip, c.D2D1_ANTIALIAS_MODE_ALIASED);
            const rect = c.D2D1_RECT_F{ .left = clip.left - shift, .top = top + margin, .right = clip.right, .bottom = clip.bottom };
            self.search_caret = .{
                .x = @intFromFloat(std.math.clamp(rect.left + self.labelWidth(box.text[0..box.caret], usable, height), clip.left, clip.right)),
                .y = @intFromFloat(rect.top),
            };
            self.drawLabel(labels, box.text, self.faceFor(box.text, 0), colors[0], colors[1], rect);
            api.PopAxisAlignedClip.?(rt);
        }
        if (flash) {
            var flash_color = self.targetColor(cfg.activeColors().flash);
            flash_color.a = cfg.activeColors().flash_alpha;
            self.brush.*.lpVtbl.*.SetColor.?(self.brush, &flash_color);
            api.FillRectangle.?(rt, &.{ .left = 0, .top = 0, .right = @floatFromInt(rc.right), .bottom = @floatFromInt(rc.bottom) }, brush);
        }
        if (overlay.prompt) |prompt| self.drawPrompt(prompt, view, theme, labels);
        if (m.caption != 0) Caption.init(m, rc.right).paint(self, cfg, view, overlay);
        if (m.border != 0) {
            self.tint(cfg.border_color orelse cfg.caption_color orelse view.foreground);
            const w: f32 = @floatFromInt(rc.right);
            const h: f32 = @floatFromInt(rc.bottom);
            const b: f32 = @floatFromInt(m.border);
            if (2 * b >= @min(w, h)) {
                api.FillRectangle.?(rt, &.{ .right = w, .bottom = h }, brush);
            } else {
                api.FillRectangle.?(rt, &.{ .right = w, .bottom = b }, brush);
                api.FillRectangle.?(rt, &.{ .top = h - b, .right = w, .bottom = h }, brush);
                api.FillRectangle.?(rt, &.{ .top = b, .right = b, .bottom = h - b }, brush);
                api.FillRectangle.?(rt, &.{ .left = w - b, .top = b, .right = w, .bottom = h - b }, brush);
            }
        }
        if (self.band != null) api.PopAxisAlignedClip.?(rt);
        if (api.EndDraw.?(rt, null, null) < 0) return error.DrawFailed;
        if (self.ten_bit.ctx != null) try self.ten_bit.convert(cfg.workers, self.band);
    }
};

test "offscreen Direct2D large bitmap resampling matches serial premultiplied output" {
    const a = std.testing.allocator;
    const src = try a.alloc([4]u8, 513 * 517);
    defer a.free(src);
    for (src, 0..) |*pixel, i| {
        const alpha: u8 = @truncate(i * 19);
        pixel.* = .{ alpha / 2, alpha / 3, alpha, alpha };
    }
    const Filter = @import("bitmap_filter.zig").Filter;
    for (std.meta.tags(Filter)) |filter| {
        if (filter == .none) continue;
        const expected = try filter.shrink(a, src, 513, 257, 259, 0);
        defer a.free(expected);
        const actual = try filter.shrink(a, src, 513, 257, 259, 4);
        defer a.free(actual);
        try std.testing.expectEqualSlices([4]u8, expected, actual);
        for (actual) |p| try std.testing.expect(p[0] <= p[3] and p[1] <= p[3] and p[2] == p[3]);
    }
}

test "render workers bound simultaneous callbacks and process each row exactly once" {
    const Counter = std.atomic.Value(u32);
    const Probe = struct {
        caller: u32,
        active: Counter = .init(0),
        peak: Counter = .init(0),
        foreign: Counter = .init(0),
        visits: [128]Counter = @splat(.init(0)),

        pub fn rows(self: *@This(), start: usize, end: usize) void {
            const n = self.active.fetchAdd(1, .monotonic) + 1;
            defer _ = self.active.fetchSub(1, .monotonic);
            _ = self.peak.fetchMax(n, .monotonic);
            if (self.caller != c.GetCurrentThreadId()) _ = self.foreign.fetchAdd(1, .monotonic);
            c.Sleep(1);
            for (self.visits[start..end]) |*v| _ = v.fetchAdd(1, .monotonic);
        }
    };
    const cpus = c.GetActiveProcessorCount(c.ALL_PROCESSOR_GROUPS);
    for ([_]?u32{ 0, 1, 2, 4, null, 0xffffffff }) |workers| {
        var probe = Probe{ .caller = c.GetCurrentThreadId() };
        @import("render_rows.zig").run(&probe, probe.visits.len, 8, workers);
        const limit = @max(1, @min(workers orelse cpus, cpus, 8));
        try std.testing.expect(probe.peak.load(.monotonic) <= limit);
        if (limit == 1) try std.testing.expectEqual(0, probe.foreign.load(.monotonic));
        try std.testing.expectEqual(0, probe.active.load(.monotonic));
        for (&probe.visits) |*v| try std.testing.expectEqual(1, v.load(.monotonic));
    }
}

test "offscreen Direct2D ten-bit worker batches preserve pixels and row padding" {
    const a = std.testing.allocator;
    const width = 1919;
    const height = 1081;
    const input = try a.alloc(u8, 1920 * height * 8);
    defer a.free(input);
    for (input, 0..) |*byte, i| byte.* = @truncate(i * 17 + i / 256);
    const expected = try a.alloc(u8, 1920 * height * 4);
    defer a.free(expected);
    const actual = try a.alloc(u8, expected.len);
    defer a.free(actual);
    @memset(expected, 0xab);
    var pack = TenBitFrame.Pack{ .input = input.ptr, .output = expected.ptr, .src_pitch = 1920 * 8, .dst_pitch = 1920 * 4, .width = width, .height = height };
    for ([_]?u32{ 0, 1, 4, null, 0xffffffff }) |workers| {
        @memset(actual, 0xab);
        pack.run(workers);
        if (workers == 0) {
            try std.testing.expect(expected[0] != 0xab);
            for (0..height) |y| try std.testing.expectEqualSlices(u8, &@as([4]u8, @splat(0xab)), expected[(y * 1920 + width) * 4 ..][0..4]);
            pack.output = actual.ptr;
        } else try std.testing.expectEqualSlices(u8, expected, actual);
    }
}

test "offscreen Direct2D OpenType features affect pixels and stay per face" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var hashes: [2]u64 = undefined;
    for ([_][]const u8{
        "Calibri:pixelsize=36:fontfeatures=onum=0,Consolas:fontfeatures=ss01:fontfeatures=cv06=1",
        "Calibri:pixelsize=36:fontfeatures=onum=1,Consolas:fontfeatures=ss01:fontfeatures=cv06=1",
    }, &hashes) |spec, *hash| {
        var cfg = Config{};
        try cfg.set(arena.allocator(), "main", "font", .{ .str = spec });
        var r = try Renderer.initConfigured(Metrics.scaled(96, .{}, 36), &cfg);
        defer r.deinit();
        for (&r.styles) |*list| {
            try std.testing.expectEqual(2, list.count);
            const secondary = list.faces[1].typography;
            try std.testing.expect(secondary != null);
            try std.testing.expectEqual(2, secondary.*.lpVtbl.*.GetFontFeatureCount.?(secondary));
            var item: c.DWRITE_FONT_FEATURE = undefined;
            try std.testing.expect(secondary.*.lpVtbl.*.GetFontFeature.?(secondary, 1, &item) >= 0);
            try std.testing.expectEqual(std.mem.readInt(u32, "cv06", .little), item.nameTag);
            try std.testing.expectEqual(1, item.parameter);
        }
        var surface = try GammaInk.sized(&r, 240, 80);
        defer surface.deinit();
        const rt = surface.target;
        const api = rt.*.lpVtbl.*;
        api.BeginDraw.?(rt);
        api.Clear.?(rt, &.{ .a = 1 });
        surface.brush.*.lpVtbl.*.SetColor.?(surface.brush, &.{ .r = 1, .g = 1, .b = 1, .a = 1 });
        r.styles[0].faces[0].drawText(r.text_factory, @ptrCast(rt), @ptrCast(surface.brush), wide("0123456789"), .{ .right = 240, .bottom = 80 }, 0);
        if (api.EndDraw.?(rt, null, null) < 0 or c.GdiFlush() == 0) return error.DrawFailed;
        const pixels = surface.pixels[0 .. 240 * 80];
        var ink: u32 = 0;
        for (pixels) |pixel| ink += pixel[0];
        try std.testing.expect(ink > 255);
        hash.* = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(pixels));
    }
    try std.testing.expect(hashes[0] != hashes[1]);
}

test "offscreen Direct2D reduces a Calibri bitmap strike onto a transparent glyph layer" {
    var cfg = Config{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try cfg.set(arena.allocator(), "main", "font", .{ .str = "Calibri:pixelsize=10" });
    var r = try Renderer.initConfigured(Metrics.scaled(96, .{}, 10), &cfg);
    defer r.deinit();
    const face = r.faceFor(wide("A"), 0);
    if (face.bitmap_ppem == 0) return error.SkipZigTest;
    var surface = try GammaInk.sized(&r, 32, 24);
    defer surface.deinit();
    r.target = surface.target;
    r.brush = surface.brush;
    defer {
        r.target = null;
        r.brush = null;
    }
    const api = r.target.*.lpVtbl.*;
    const rect = c.D2D1_RECT_F{ .right = 32, .bottom = 24 };
    var hashes: [2]u64 = undefined;
    for ([_]@import("bitmap_filter.zig").Filter{ .nearest, .lanczos3 }, &hashes) |filter, *hash| {
        api.BeginDraw.?(r.target);
        api.Clear.?(r.target, &.{ .b = 1, .a = 1 });
        const drawn = try r.filteredGlyph(face, wide("A"), .{ .r = 255 }, rect, rect, filter, null);
        if (api.EndDraw.?(r.target, null, null) < 0 or c.GdiFlush() == 0) return error.DrawFailed;
        try std.testing.expect(drawn);
        const pixels = surface.pixels[0 .. 32 * 24];
        var red: u32 = 0;
        for (pixels) |p| red += p[2];
        try std.testing.expect(red > 255);
        try std.testing.expectEqual(255, pixels[pixels.len - 1][0]);
        hash.* = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(pixels));
    }
    try std.testing.expect(hashes[0] != hashes[1]);
    const bucket = &r.glyph_cache.?.buckets['A' % 32];
    try std.testing.expectEqual(2, bucket.next);
    // The input storage can be recycled between frames. The same key must
    // still hit, and a new foreground must not borrow the old coverage color.
    var text = [_]u16{'A'};
    for (0..6) |i| {
        api.BeginDraw.?(r.target);
        api.Clear.?(r.target, &.{ .b = 1, .a = 1 });
        text[0] = 'A';
        const fg = grid.Rgb{ .g = @intCast(255 - i) };
        const drawn = try r.filteredGlyph(face, &text, fg, rect, rect, .lanczos3, null);
        text[0] = 'Z';
        if (api.EndDraw.?(r.target, null, null) < 0 or c.GdiFlush() == 0) return error.DrawFailed;
        try std.testing.expect(drawn);
        const next = bucket.next;
        try std.testing.expectEqual((i + 3) % 4, next);
        var green: u32 = 0;
        for (surface.pixels[0 .. 32 * 24]) |p| {
            green += p[1];
            try std.testing.expectEqual(0, p[2]);
        }
        try std.testing.expect(green > 255);
        api.BeginDraw.?(r.target);
        api.Clear.?(r.target, &.{ .b = 1, .a = 1 });
        const hit = try r.filteredGlyph(face, wide("A"), fg, rect, rect, .lanczos3, null);
        if (api.EndDraw.?(r.target, null, null) < 0 or c.GdiFlush() == 0) return error.DrawFailed;
        try std.testing.expect(hit);
        try std.testing.expectEqual(next, bucket.next);
        var repeated: u32 = 0;
        for (surface.pixels[0 .. 32 * 24]) |p| repeated += p[1];
        try std.testing.expectEqual(green, repeated);
    }
    // The test surface owns these COM objects.
    r.target = null;
    r.brush = null;
    r.discardSurface();
    try std.testing.expect(r.glyph_cache == null);
}

test "offscreen Direct2D caption font inherits the primary list independently of grid zoom" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = Config{ .caption_size = 26 };
    try cfg.set(arena.allocator(), "main", "font", .{ .str = "Consolas:pixelsize=24, Segoe UI:pixelsize=16" });
    try cfg.set(arena.allocator(), "csd", "font", .{ .str = "TermoleMissingCaption" });
    for ([_]f64{ 1, 2 }) |factor| {
        var r = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{ .factor = factor }, &cfg), &cfg);
        defer r.deinit();
        try std.testing.expectEqual(2, r.caption_fonts.count);
        for (r.caption_fonts.faces[0..r.caption_fonts.count]) |face| {
            try std.testing.expectEqual(@as(f32, 13), face.format.*.lpVtbl.*.GetFontSize.?(face.format));
        }
        try std.testing.expectEqual(@as(f32, @floatCast(24 * factor)), r.metrics.font);
    }
}

test "offscreen Direct2D caption pixels and Win32 button commands share scaled bounds" {
    var cfg = Config{ .caption_size = 20, .button_width = 16, .border_width = 2, .hide_when_maximized = true, .caption_color = .{ .r = 42 }, .caption_text = .{ .r = 255, .g = 255, .b = 255 }, .button_colors = .{ .{ .b = 255 }, .{ .g = 255 }, .{ .r = 255 } } };
    try std.testing.expect(frameStyle(&cfg, false) & c.WS_CAPTION == 0);
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Caption test"), c.WS_POPUP, 0, 0, 180, 84, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{ .hwnd = hwnd, .source = .{ .io = std.testing.io, .path = null }, .settings = cfg, .storage = std.heap.ArenaAllocator.init(std.testing.allocator), .renderer = undefined, .terminal = try Terminal.init(12, 4) };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    const r = &state.renderer;
    try cfg.set(state.storage.allocator(), "csd", "font", .{ .str = "TermoleMissingCaption:size=20, Segoe UI:pixelsize=48:weight=bold" });
    r.* = try Renderer.initConfigured(Metrics.scaled(144, .{}, 16), &cfg);
    defer r.deinit();
    try std.testing.expectEqual(1, r.caption_fonts.count);
    const title_format = r.caption_fonts.faces[0].format;
    try std.testing.expectEqual(@as(f32, 15), title_format.*.lpVtbl.*.GetFontSize.?(title_format));
    try std.testing.expectEqual(@as(u32, c.DWRITE_FONT_WEIGHT_BOLD), title_format.*.lpVtbl.*.GetFontWeight.?(title_format));
    var surface = try GammaInk.sized(r, 180, 84);
    defer surface.deinit();
    r.target = surface.target;
    r.brush = surface.brush;
    defer {
        r.target = null;
        r.brush = null;
    }
    try r.paintFrame(.{ .right = 180, .bottom = 84 }, &.{}, &.{}, null, &cfg, cfg.activeColors(), .{ .title = wide("Test") }, false);
    if (c.GdiFlush() == 0) return error.FlushFailed;
    try std.testing.expectEqual(42, surface.pixels[6 * 180 + 95][2]);
    var title_ink: usize = 0;
    for (3..33) |y| for (8..95) |x| {
        if (surface.pixels[y * 180 + x][1] > 100) title_ink += 1;
    };
    try std.testing.expect(title_ink > 15);
    try std.testing.expect(r.metrics.top >= 33);
    const search_view = grid.Grid{ .last_selected_row = 1, .search_match = .{ .{}, .{ .g = 255 } } };
    const search_box = SearchBox{ .text = wide("Find │"), .caret = 5, .matched = true };
    try r.paintFrame(.{ .right = 180, .bottom = 84 }, &.{}, &search_view, null, &cfg, cfg.activeColors(), .{ .title = wide("Test"), .search = search_box }, false);
    if (c.GdiFlush() == 0) return error.FlushFailed;
    try std.testing.expect(r.search_caret.?.y >= 33);
    try std.testing.expectEqual(255, surface.pixels[33 * 180 + 175][1]);
    const top_caret = r.search_caret.?;
    var bottom_view = search_view;
    bottom_view.last_selected_row = null;
    try r.paintFrame(.{ .right = 180, .bottom = 84 }, &.{}, &bottom_view, null, &cfg, cfg.activeColors(), .{ .search = search_box }, false);
    if (c.GdiFlush() == 0) return error.FlushFailed;
    try std.testing.expect(r.search_caret.?.y > top_caret.y);
    try std.testing.expectEqual(255, surface.pixels[80 * 180 + 175][1]);
    try std.testing.expectEqual(0, surface.pixels[81 * 180 + 175][1]);
    active = &state;
    defer active = null;
    const bar = Caption.init(r.metrics, 180);
    try std.testing.expectEqual(c.HTCAPTION, bar.hit(.{ .x = 4, .y = 4 }).?);
    try std.testing.expect(bar.hit(.{ .x = 4, .y = 33 }) == null);
    for ([_]usize{ c.HTMINBUTTON, c.HTMAXBUTTON, c.HTCLOSE }, [_]usize{ c.SC_MINIMIZE, c.SC_MAXIMIZE, c.SC_CLOSE }, 0..) |hit, command, i| {
        const x = 108 + i * 24;
        try std.testing.expectEqual(255, surface.pixels[6 * 180 + x][i]);
        const point = c.POINT{ .x = @intCast(x), .y = 6 };
        var screen = point;
        try std.testing.expect(c.ClientToScreen(hwnd, &screen) != 0);
        try std.testing.expectEqual(@as(isize, @intCast(hit)), c.SendMessageW(hwnd, c.WM_NCHITTEST, 0, Touch.packedPoint(screen)));
        for ([_]bool{ false, true }) |inside| {
            _ = c.SendMessageW(hwnd, c.WM_NCLBUTTONDOWN, hit, Touch.packedPoint(screen));
            try std.testing.expect(c.GetCapture() == hwnd);
            _ = c.SendMessageW(hwnd, c.WM_LBUTTONUP, 0, if (inside) Touch.packedPoint(point) else 0);
            try std.testing.expect(c.GetCapture() != hwnd);
            var msg: c.MSG = undefined;
            try std.testing.expectEqual(inside, c.PeekMessageW(&msg, hwnd, c.WM_SYSCOMMAND, c.WM_SYSCOMMAND, c.PM_REMOVE) != 0);
            if (inside) try std.testing.expectEqual(command, msg.wParam);
        }
    }
    try r.paintFrame(.{ .right = 180, .bottom = 36 }, &.{}, &bottom_view, null, &cfg, cfg.activeColors(), .{ .search = search_box }, false);
    try std.testing.expect(r.search_caret == null);
    r.metrics.alignGrid(180, 84, false, true);
    try std.testing.expectEqual(0, r.metrics.caption);
    cfg.caption_size = 0;
    try r.metrics.setFrame(&cfg);
    try std.testing.expectEqual(0, r.metrics.caption);
    try std.testing.expectEqual(3, r.metrics.border);
}

test "offscreen Direct2D scaled client border follows window state and padding" {
    var cfg = Config{ .border_width = 2, .hide_when_maximized = true, .border_color = .{ .r = 255 } };
    cfg.layout.pad = .{ .left = 2, .top = 4, .mode = .never };
    var renderer = try Renderer.initConfigured(Metrics.scaled(144, .{}, 16), &cfg);
    defer renderer.deinit();
    const m = &renderer.metrics;
    const w = 96;
    const h = 72;
    var surface = try GammaInk.sized(&renderer, w, h);
    defer surface.deinit();
    renderer.target = surface.target;
    renderer.brush = surface.brush;
    defer {
        renderer.target = null;
        renderer.brush = null;
    }
    for ([_]bool{ false, true, false, false }, [_]bool{ false, false, true, false }) |full, maximized| {
        m.alignGrid(w, h, full, maximized);
        const b: u16 = if (full or maximized) 0 else 3;
        try std.testing.expectEqual(3 + b, m.left);
        try std.testing.expectEqual(6 + b, m.top);
        try renderer.paintFrame(.{ .right = w, .bottom = h }, &.{}, &.{ .background = .{} }, null, &cfg, cfg.activeColors(), .{}, false);
        if (c.GdiFlush() == 0) return error.FlushFailed;
        for (0..h) |y| for (0..w) |x| {
            const edge = x < b or y < b or x + b >= w or y + b >= h;
            try std.testing.expectEqual(@as(u8, if (edge) 255 else 0), surface.pixels[y * w + x][2]);
        };
    }
    cfg.decorations = .none;
    try m.setFrame(&cfg);
    try std.testing.expectEqual(0, m.border);
    cfg.decorations = .client;
    cfg.border_width = 32767;
    try std.testing.expectError(error.InvalidBorderWidth, m.setFrame(&cfg));
}

test "offscreen Direct2D point spacing, offsets and decorations scale across DPI" {
    const white = grid.Rgb{ .r = 255, .g = 255, .b = 255 };
    const glyph = grid.Glyph{ .x = 0, .y = 0, .text = wide("I"), .fg = white, .bg = .{}, .bold = false, .italic = false, .strike = false, .underline = .none };
    var lines = glyph;
    lines.x = 1;
    lines.text = wide(" ");
    lines.underline = .single;
    lines.strike = true;
    for ([_]u32{ 96, 144, 192 }, [_]usize{ 2, 3, 4 }) |dpi, step| {
        var cfg = Config{ .font_px = 16, .gamma_correct = false };
        cfg.layout.line_height = .{ .size = 24 };
        cfg.layout.underline_offset = .{ .size = 1.5 };
        cfg.layout.underline = .{ .size = 1.5 };
        cfg.layout.strike = .{ .size = 1, .pixels = true };
        var origin: [2]usize = undefined;
        var advance: usize = undefined;
        for ([_]bool{ false, true }) |shift| {
            if (shift) {
                cfg.layout.spacing = .{ .size = 3 };
                cfg.layout.x = .{ .size = 1.5 };
                cfg.layout.y = .{ .size = -1.5 };
            }
            var r = try Renderer.initConfigured(Metrics.fromDpi(dpi, dpi, .{}, &cfg), &cfg);
            defer r.deinit();
            const m = r.metrics;
            try std.testing.expectEqual(step * 16, m.height);
            if (!shift) advance = m.width else try std.testing.expectEqual(advance + 2 * step, m.width);
            const w = 128;
            var surface = try GammaInk.sized(&r, w, 96);
            defer surface.deinit();
            r.target = surface.target;
            r.brush = surface.brush;
            defer {
                r.target = null;
                r.brush = null;
            }
            try r.paintFrame(.{ .right = w, .bottom = 96 }, &.{ glyph, lines }, &.{}, null, &cfg, cfg.activeColors(), .{}, false);
            if (c.GdiFlush() == 0) return error.FlushFailed;
            var left: usize = m.width;
            var top: usize = m.height;
            const underline_y = @as(usize, @intFromFloat(r.placement.baseline)) + step;
            const strike_y: usize = @intFromFloat(r.placement.strike);
            for (0..m.height) |y| {
                const row = surface.pixels[(m.top + y) * w + m.left ..];
                for (0..m.width) |x| {
                    if (row[x][0] != 0) {
                        left = @min(left, x);
                        top = @min(top, y);
                    }
                    const line = y == strike_y or (y >= underline_y and y < underline_y + step);
                    try std.testing.expectEqual(@as(u8, if (line) 255 else 0), row[m.width + x][0]);
                }
            }
            try std.testing.expect(left < m.width and top < m.height);
            if (!shift) {
                origin = .{ left, top };
            } else {
                try std.testing.expectEqual(origin[0] + step, left);
                try std.testing.expectEqual(origin[1], top + step);
            }
        }
    }
}

test "offscreen Direct2D overlay defaults follow OSC palette changes and explicit theme colors win" {
    var cfg = Config{};
    var r = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas"));
    defer r.deinit();
    const w = 240;
    const h = 120;
    var surface = try GammaInk.sized(&r, w, h);
    defer surface.deinit();
    r.target = surface.target;
    r.brush = surface.brush;
    defer {
        r.target = null;
        r.brush = null;
    }
    var term = try Terminal.init(12, 4);
    defer term.deinit();
    var frame = try grid.Grid.init();
    defer frame.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var palette = try term.defaultPalette();
    palette[3] = .{ .g = 255 };
    try term.setColors(&palette, null, null);
    const white = grid.Rgb{ .r = 255, .g = 255, .b = 255 };
    const red = grid.Rgb{ .r = 255 };
    const blue = grid.Rgb{ .b = 255 };
    term.write("\x1b]4;0;#ffffff;1;#0000ff;3;#ff0000;12;#123456\x07");
    for (0..3) |step| {
        if (step == 1) cfg.dark.search_match = .{ white, blue };
        if (step == 2) {
            cfg.dark.search_match = null;
            term.write("\x1b]104;3\x07");
        }
        try term.beginFrame(&frame);
        const cells = try frame.finish(arena.allocator());
        try std.testing.expectEqual(white, frame.jump_colors[0]);
        try std.testing.expectEqual(if (step == 2) palette[3] else red, frame.jump_colors[1]);
        try std.testing.expectEqual(blue, frame.search_miss[1]);
        try std.testing.expectEqual(grid.Rgb{ .r = 0x12, .g = 0x34, .b = 0x56 }, frame.indicator_bg);
        var links = Links{ .action = .copy };
        defer links.arena.deinit();
        try links.items.append(links.arena.allocator(), .{ .x = 0, .y = 0, .uri = "https://example.org", .label = wide("A") });
        frame.scrollbar = .{ .total = 8, .len = 4, .offset = 0 };
        cfg.dark.jump_colors = if (step == 1) .{ white, blue } else null;
        cfg.dark.indicator_colors = if (step == 1) .{ white, red } else null;
        cfg.dark.search_miss = if (step == 1) .{ white, red } else null;
        const expected = ([_]grid.Rgb{ red, blue, palette[3] })[step];
        for ([_]bool{ true, false }) |matched| {
            const box = SearchBox{ .text = wide("Find"), .caret = 0, .matched = matched };
            try r.paintFrame(.{ .right = w, .bottom = h }, cells, &frame, null, &cfg, cfg.activeColors(), .{ .search = box, .links = &links }, false);
            if (c.GdiFlush() == 0) return error.FlushFailed;
            const bg = if (matched) expected else if (step == 1) red else blue;
            try std.testing.expectEqualSlices(u8, &.{ bg.b, bg.g, bg.r }, surface.pixels[w * h - 1][0..3]);
            const label = @as(usize, r.metrics.top) * w + r.metrics.left;
            try std.testing.expectEqualSlices(u8, &.{ expected.b, expected.g, expected.r }, surface.pixels[label][0..3]);
            const indicator = @as(usize, r.metrics.height) * w + w - 5;
            try std.testing.expectEqualSlices(u8, if (step == 1) &.{ 0, 0, 255 } else &.{ 0x56, 0x34, 0x12 }, surface.pixels[indicator][0..3]);
        }
    }
}

test "offscreen Direct2D URL labels draw BMP suffixes after prefix filtering" {
    var cfg = Config{ .gamma_correct = false };
    var r = try Renderer.initConfigured(Metrics.scaled(96, .{}, 24), &cfg);
    defer r.deinit();
    const w = 240;
    const h = 96;
    var surface = try GammaInk.sized(&r, w, h);
    defer surface.deinit();
    r.target = surface.target;
    r.brush = surface.brush;
    defer {
        r.target = null;
        r.brush = null;
    }
    var links = Links{ .action = .copy };
    defer links.arena.deinit();
    try links.items.append(links.arena.allocator(), .{ .x = 0, .y = 0, .uri = "https://example.invalid", .label = wide("ä") });
    const view = grid.Grid{ .jump_colors = .{ .{ .r = 255 }, .{ .b = 255 } } };
    var hashes: [4]u64 = undefined;
    for ([_][]const u16{ wide("ä"), wide("é"), wide("äé"), wide("éä") }, 0..) |label, i| {
        links.items.items[0].label = label;
        links.used = @intFromBool(i >= 2);
        links.prefix[0] = 'ä';
        try r.paintFrame(.{ .right = w, .bottom = h }, &.{}, &view, null, &cfg, cfg.activeColors(), .{ .links = &links }, false);
        if (c.GdiFlush() == 0) return error.FlushFailed;
        const pixels = surface.pixels[0 .. w * h];
        hashes[i] = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(pixels));
        var ink: usize = 0;
        for (pixels) |px| ink += @intFromBool(px[2] > 32);
        try std.testing.expectEqual(i != 3, ink > 0);
    }
    try std.testing.expect(hashes[0] != hashes[1]);
    try std.testing.expectEqual(hashes[1], hashes[2]);
}

test "offscreen Direct2D hollow block survives DECSCUSR, RIS and cursor configuration changes" {
    var cfg = Config{};
    var r = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas"));
    defer r.deinit();
    r.metrics.width = 12;
    r.metrics.height = 24;
    r.metrics.left = 0;
    r.metrics.top = 0;
    // Use a matching synthetic font for this 12x24 cell: the cursor fills rows 22–23.
    r.placement.underline_origin = 20;
    r.placement.font_underline_height = 2;
    var surface = try GammaInk.sized(&r, 48, 48);
    defer surface.deinit();
    r.target = surface.target;
    r.brush = surface.brush;
    defer {
        r.target = null;
        r.brush = null;
    }
    var term = try Terminal.init(4, 2);
    defer term.deinit();
    var frame = try grid.Grid.init();
    defer frame.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try term.setCursorDefaults(.hollow, false);
    for ([_][]const u8{ "\x1b[1 q", "\x1b[6 q", "\x1b[4 q", "\x1bc\x1b[2 q", "\x1b[2 q" }, [_]grid.CursorStyle{ .hollow, .beam, .underline, .hollow, .block }, 0..) |seq, expected, i| {
        if (expected == .block) try term.setCursorDefaults(.block, false);
        term.write(seq);
        try term.beginFrame(&frame);
        const cells = try frame.finish(arena.allocator());
        try std.testing.expectEqual(expected, frame.cursor_style);
        try std.testing.expectEqual(i == 0, frame.cursor_blink);
        frame.cursor_color = .{ .r = 255 };
        try r.paintFrame(.{ .right = 48, .bottom = 48 }, cells, &frame, try term.cursor(), &cfg, cfg.activeColors(), .{}, false);
        if (c.GdiFlush() == 0) return error.FlushFailed;
        try std.testing.expectEqual(expected == .block, surface.pixels[12 * 48 + 6][2] == 255);
        try std.testing.expectEqual(expected != .underline, surface.pixels[12 * 48][2] == 255);
        try std.testing.expectEqual(expected != .beam, surface.pixels[23 * 48 + 6][2] == 255);
    }
}

test "offscreen Direct2D DEC 5 swaps defaults but preserves explicit backgrounds" {
    const cfg = Config{};
    var renderer = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas"));
    defer renderer.deinit();
    renderer.metrics.width = 12;
    renderer.metrics.height = 24;
    renderer.metrics.left = 0;
    renderer.metrics.top = 0;
    var surface = try GammaInk.sized(&renderer, 96, 48);
    defer surface.deinit();
    renderer.target = surface.target;
    renderer.brush = surface.brush;
    defer {
        renderer.target = null;
        renderer.brush = null;
    }
    var term = try Terminal.init(8, 2);
    defer term.deinit();
    var frame = try grid.Grid.init();
    defer frame.deinit();
    const palette = try term.defaultPalette();
    try term.setColors(&palette, .{ .r = 255 }, .{ .b = 255 });
    term.write("\x1b[48;2;0;255;0m \x1b[0m");
    for ([_]bool{ false, true }) |split| {
        frame.configured_fg = if (split) .{ .r = 255 } else null;
        frame.configured_bg = if (split) .{ .b = 255 } else null;
        for ([_]bool{ false, true, false }) |reverse| {
            const seq = if (reverse) "\x1b[?5h" else "\x1b[?5l";
            if (split) {
                for (seq) |byte| term.write(&.{byte});
            } else term.write(seq);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            try term.beginFrame(&frame);
            const cells = try frame.finish(arena.allocator());
            try renderer.paintFrame(.{ .right = 96, .bottom = 48 }, cells, &frame, null, &cfg, cfg.activeColors(), .{}, false);
            if (c.GdiFlush() == 0) return error.FlushFailed;
            try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, surface.pixels[6][0..3]);
            try std.testing.expectEqualSlices(u8, if (reverse) &.{ 0, 0, 255 } else &.{ 255, 0, 0 }, surface.pixels[42][0..3]);
        }
    }
}

test "offscreen Direct2D pixels preserve compressed text, selection and Sixel bounds" {
    var cfg = Config{ .box_font = true, .url_style = .single, .dark = .{ .url_color = .{ .r = 255, .g = 0, .b = 255 } } };
    var renderer = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas"));
    defer renderer.deinit();
    renderer.metrics.width = 12;
    renderer.metrics.height = 24;
    renderer.metrics.left = 0;
    renderer.metrics.top = 0;
    const w = 12 * 12;
    const h = 24 * 4;
    var surface = try GammaInk.sized(&renderer, w, h);
    defer surface.deinit();
    renderer.target = surface.target;
    renderer.brush = surface.brush;
    defer {
        renderer.target = null;
        renderer.brush = null;
    }
    var term = try Terminal.init(12, 4);
    defer term.deinit();
    try term.resize(12, 4, 12, 24);
    term.write("\x1b[48;2;0;0;0;38;2;0;255;0m \x1b]66;w=1;   █\x07 \x1b[0m");
    term.write("\x1b[1;5H\x1b[38;2;0;255;0me\u{301}\x1b[2b\x1b]66;w=2;ABC\x07\x1b[b\x1b[0m");
    cfg.dark.sixel[0] = 0x123456;
    term.configureSixel(true, cfg.dark.sixel, null);
    term.write("\x1b[2;1H\x1bP7q\"3;2;5;2#1;2;100;0;0!4B?\x1b\\");
    term.write("\x1b[3;1H \x1b[2;8;53m\x1b]66;w=5;AB\x07\x1b[0m ");
    term.write("\x1b[4;1H \x1b]66;w=5;https://a\x07 ");
    try term.selectRange(.{ .start = .{ .x = 3, .y = 2 }, .end = .{ .x = 3, .y = 2 }, .rectangle = true });
    var frame = try grid.Grid.init();
    defer frame.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const images = try term.acquireBitmaps(arena.allocator(), 24);
    defer Terminal.releaseBitmaps(images);
    try std.testing.expectEqual(1, images.len);
    try term.beginFrame(&frame);
    frame.selection_bg = .{ .r = 16, .g = 32, .b = 64 };
    frame.selection_fg = .{ .r = 120, .g = 160, .b = 200 };
    frame.intensity.dim_amount = 2;
    const cells = try frame.finish(arena.allocator());
    for (cells) |*cell| {
        if (cell.y == 3 and cell.forced) cell.detected_url = true;
    }
    for ([_]bool{ false, true }) |gamma| {
        cfg.gamma_correct = gamma;
        try renderer.paintFrame(.{ .left = 0, .top = 0, .right = w, .bottom = h }, cells, &frame, null, &cfg, cfg.activeColors(), .{ .images = images }, false);
        if (c.GdiFlush() == 0) return error.FlushFailed;
        const pixels = surface.pixels;
        var ink = false;
        var accent_ink = false;
        var sized_ink = false;
        for (0..24) |y| {
            for (21..24) |x| ink = ink or pixels[y * w + x][1] > 100;
            for (24..36) |x| try std.testing.expectEqual(0, pixels[y * w + x][1]);
            const row = pixels[y * w ..][0..w];
            for (row[48..60]) |pixel| accent_ink = accent_ink or pixel[1] > 100;
            for (row[84..108]) |pixel| sized_ink = sized_ink or pixel[1] > 100;
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(row[48..60]), std.mem.sliceAsBytes(row[60..72]));
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(row[48..60]), std.mem.sliceAsBytes(row[72..84]));
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(row[84..108]), std.mem.sliceAsBytes(row[108..132]));
        }
        try std.testing.expect(ink and accent_ink and sized_ink);
        for (24..30) |y| {
            for (0..8) |x| try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255 }, pixels[y * w + x][0..3]);
            for (8..10) |x| try std.testing.expectEqualSlices(u8, &.{ 0x56, 0x34, 0x12 }, pixels[y * w + x][0..3]);
            try std.testing.expect(!std.mem.eql(u8, pixels[y * w + 10][0..3], &.{ 0x56, 0x34, 0x12 }));
        }
        try std.testing.expect(pixels[30 * w][2] != 255);
        // The rectangle starts inside the composition. The entire overline
        // must use the same dimmed selection foreground, including its head.
        for (12..72) |x| try std.testing.expectEqualSlices(u8, &.{ 100, 80, 60 }, pixels[48 * w + x][0..3]);
        for (0..84) |x| try std.testing.expectEqual(x >= 12 and x < 72, std.mem.eql(u8, pixels[71 * w + x][0..3], &.{ 64, 32, 16 }));
        const baseline: usize = @intFromFloat(h - 3 * renderer.metrics.stroke);
        for (0..84) |x| try std.testing.expectEqual(x >= 12 and x < 72, std.mem.eql(u8, pixels[baseline * w + x][0..3], &.{ 255, 0, 255 }));
        frame.last_selected_row = null;
        frame.search_match = .{ .{ .r = 255, .g = 255, .b = 255 }, .{ .b = 128 } };
        frame.search_miss = .{ frame.search_match[0], .{ .r = 128 } };
        for ([_]UnicodeInput{ .{ .value = 0x41, .count = 4 }, .{ .value = 0xd800, .count = 4 } }, 0..) |entry, i| {
            var label: [9]u16 = undefined;
            const box = entry.box(&label);
            try std.testing.expectEqualSlices(u16, if (i == 0) wide("U+0041│") else wide("U+D800│"), box.text);
            try renderer.paintFrame(.{ .right = w, .bottom = h }, cells, &frame, null, &cfg, cfg.activeColors(), .{ .search = box }, false);
            if (c.GdiFlush() == 0) return error.FlushFailed;
            try std.testing.expectEqualSlices(u8, if (i == 0) &.{ 128, 0, 0 } else &.{ 0, 0, 128 }, pixels[(h - 1) * w][0..3]);
            var text_ink = false;
            for (pixels[(h - 36) * w .. h * w]) |pixel| text_ink = text_ink or pixel[1] > 100;
            try std.testing.expect(text_ink);
        }
    }

    term.write("\x1bc123456\x1b]66;w=3;'\x07abc\x1b]66;w=4;字\x07\x1b]66;w=2;'\x07!");
    const point = Terminal.Cell{ .x = 2, .y = 1 };
    try std.testing.expect(try term.selectRows(point, point, true, &Terminal.word_breaks));
    try term.beginFrame(&frame);
    frame.selection_bg = .{ .r = 16, .g = 32, .b = 64 };
    const quoted = try frame.finish(arena.allocator());
    for ([_]bool{ false, true }) |gamma| {
        cfg.gamma_correct = gamma;
        try renderer.paintFrame(.{ .right = w, .bottom = h }, quoted, &frame, null, &cfg, cfg.activeColors(), .{}, false);
        if (c.GdiFlush() == 0) return error.FlushFailed;
        for (0..w) |x| {
            try std.testing.expectEqual(x >= 9 * 12, std.mem.eql(u8, surface.pixels[23 * w + x][0..3], &.{ 64, 32, 16 }));
            try std.testing.expectEqual(x < 4 * 12, std.mem.eql(u8, surface.pixels[47 * w + x][0..3], &.{ 64, 32, 16 }));
        }
    }
}

// Keep all assertions about a presented frame on a single PrintWindow image.
const PixelCapture = struct {
    dc: c.HDC,
    bitmap: c.HBITMAP,
    saved: c.HGDIOBJ,

    fn init(hwnd: c.HWND) !PixelCapture {
        const dc = c.GetDC(hwnd) orelse return error.NoWindowDC;
        defer _ = c.ReleaseDC(hwnd, dc);
        const target = c.CreateCompatibleDC(dc) orelse return error.NoCaptureDC;
        errdefer _ = c.DeleteDC(target);
        const bitmap = c.CreateCompatibleBitmap(dc, 240, 126) orelse return error.NoBitmap;
        errdefer _ = c.DeleteObject(bitmap);
        const old = c.SelectObject(target, bitmap) orelse return error.SelectBitmap;
        return .{ .dc = target, .bitmap = bitmap, .saved = old };
    }

    fn deinit(self: PixelCapture) void {
        _ = c.SelectObject(self.dc, self.saved);
        _ = c.DeleteObject(self.bitmap);
        _ = c.DeleteDC(self.dc);
    }

    fn pixel(self: PixelCapture, x: i32, y: i32) u32 {
        return c.GetPixel(self.dc, x, y);
    }

    fn snapshot(frame: PixelCapture, hwnd: c.HWND) !void {
        // EndDraw on the software target can leave GDI work batched.
        // Present on DXGI can return before composition completes.
        if (c.GdiFlush() == 0 or c.DwmFlush() < 0) return error.FrameFlush;
        if (c.PrintWindow(hwnd, frame.dc, 3) == 0) return error.CaptureFailed;
    }

    fn matching(hwnd: c.HWND, x: i32, y: i32, expected: u32) !PixelCapture {
        const frame = try init(hwnd);
        errdefer frame.deinit();
        try frame.snapshot(hwnd);
        for (0..51) |attempt| {
            if (frame.pixel(x, y) == expected) return frame;
            if (attempt == 50) break;
            c.Sleep(10);
            if (c.PrintWindow(hwnd, frame.dc, 3) == 0) return error.CaptureFailed;
        }
        try @import("desktop_state").requireVisible();
        std.debug.print("Frame ({d},{d}) expected=0x{x} actual=0x{x} adjacent=0x{x}/0x{x}\n", .{
            x, y, expected, frame.pixel(x, y), frame.pixel(x + 1, y), frame.pixel(x, y + 1),
        });
        return error.FrameMismatch;
    }
};

fn expectFrame(hwnd: c.HWND, expected: u32) !void {
    try expectPixel(hwnd, 50, 50, expected);
}

fn expectPixel(hwnd: c.HWND, x: i32, y: i32, expected: u32) !void {
    const frame = try PixelCapture.matching(hwnd, x, y, expected);
    frame.deinit();
}

fn expectOverlayColors(renderer: *Renderer, hwnd: c.HWND) !void {
    const previous = renderer.metrics;
    defer renderer.metrics = previous;
    renderer.metrics.left = 50;
    renderer.metrics.top = 50;
    const green = grid.Rgb{ .r = 17, .g = 255, .b = 51 };
    const red = grid.Rgb{ .r = 220, .g = 40, .b = 32 };
    const cfg = Config{ .dark = .{ .cursor_colors = .{ red, green } } };
    var view = grid.Grid{ .jump_colors = .{ green, red } };
    {
        var term = try Terminal.init(12, 4);
        defer term.deinit();
        var frame = try grid.Grid.init();
        defer frame.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const palette = try term.defaultPalette();
        try term.setColors(&palette, null, .{ .r = 16, .g = 32, .b = 64 });
        term.write("\x1b]11;[50]#804020\x07");
        try term.beginFrame(&frame);
        try renderer.draw(hwnd, try frame.finish(arena.allocator()), &frame, null, &cfg, .{}, false);
        try expectFrame(hwnd, 0x102040);
        term.write("\x1b]111\x07");
        try term.beginFrame(&frame);
        try renderer.draw(hwnd, try frame.finish(arena.allocator()), &frame, null, &cfg, .{}, false);
        try expectFrame(hwnd, 0x402010);
    }
    {
        var term = try Terminal.init(12, 4);
        defer term.deinit();
        var selected = try grid.Grid.init();
        defer selected.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        term.setSelectionDefaults(red, green);
        term.write("AB\x1b]17;#dc2820\x07\x1b]19;#11ff33\x07");
        try term.select(.{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 });
        for ([_]bool{ false, true }) |reset| {
            if (reset) term.write("\x1b]117\x07\x1b]119\x07");
            try term.beginFrame(&selected);
            const cells = try selected.finish(arena.allocator());
            try std.testing.expectEqual(if (reset) red else green, cells[0].fg);
            try renderer.draw(hwnd, cells, &selected, null, &cfg, .{}, false);
            try expectFrame(hwnd, if (reset) 0x33ff11 else 0x2028dc);
        }
    }
    {
        var term = try Terminal.init(12, 4);
        defer term.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        term.write("\x1bP7;1q#1;2;100;0;0!10~$#2;2;0;0;100!5~\x1b\\");
        const images = try term.acquireBitmaps(arena.allocator(), renderer.metrics.height);
        defer Terminal.releaseBitmaps(images);
        try renderer.draw(hwnd, &.{}, &view, null, &cfg, .{ .images = images }, false);
        try expectPixel(hwnd, 52, 52, 0xff0000);
        try expectPixel(hwnd, 57, 52, 0x0000ff);
    }
    const pos = Terminal.Cell{ .x = 0, .y = 0 };
    for ([_]grid.CursorStyle{ .block, .beam, .hollow, .underline }) |style| {
        try renderer.draw(hwnd, &.{}, &view, null, &cfg, .{}, false);
        try expectFrame(hwnd, 0);
        // Keep the color probe at (50, 50) even when the font leaves extra
        // space below the cursor. This fixture uses unmodified font metrics.
        const line = renderer.placement.underline_height;
        const row = @min(renderer.placement.underline + line, @as(f32, @floatFromInt(renderer.metrics.height)) - line);
        renderer.metrics.top = if (style == .underline) 50 - @as(u16, @intFromFloat(row)) else 50;
        view.cursor_style = style;
        try renderer.draw(hwnd, &.{}, &view, pos, &cfg, .{}, false);
        errdefer std.debug.print("cursor {s} software={} dpi={}\n", .{ @tagName(style), renderer.software, c.GetDpiForWindow(hwnd) });
        try expectFrame(hwnd, 0x33ff11);
    }
    renderer.metrics.top = 50;
    view.cursor_style = .block;
    view.cursor_color = red;
    try renderer.draw(hwnd, &.{}, &view, pos, &cfg, .{}, false);
    try expectFrame(hwnd, 0x2028dc);
    view.cursor_color = null;
    const selected = grid.Glyph{ .x = 0, .y = 0, .text = wide(" "), .fg = green, .bg = red, .bold = false, .italic = false, .strike = false, .underline = .none };
    {
        var glyph = selected;
        glyph.text = wide("A");
        glyph.fg = .{ .r = 255, .g = 255, .b = 255 };
        glyph.bg = .{ .r = 0, .g = 0, .b = 0 };
        var ink = try GammaInk.init(renderer);
        defer ink.deinit();
        const selected_face = renderer.faceFor(glyph.text, 0);
        const first = try ink.glyph(renderer, glyph.text, selected_face, glyph.fg, glyph.bg, .{});
        try std.testing.expect(first == try ink.glyph(renderer, glyph.text, selected_face, glyph.fg, glyph.bg, .{}));
        try renderer.draw(hwnd, &.{glyph}, &view, null, &.{ .gamma_correct = true }, .{}, false);
        for (ink.pixels[0 .. ink.width * ink.height], 0..) |px, i| {
            if (px[0] < 30 or px[0] > 230 or i % ink.width >= renderer.metrics.width) continue;
            const x: i32 = @intCast(i % ink.width);
            const y: i32 = @intCast(i / ink.width);
            try expectPixel(hwnd, 50 + x, 50 + y, @as(u32, px[0]) * 0x010101);
            var lower = @as([1024]u32, @splat(0xffff0000));
            var upper = @as([1024]u32, @splat(0));
            const layers = [_]Terminal.Bitmap{
                .{ .x = 0, .y = 0, .image = .{ .width = 32, .height = 32, .drawn_height = 32, .pixels = &lower } },
                .{ .x = 0, .y = 0, .image = .{ .width = 32, .height = 32, .drawn_height = 32, .pixels = &upper } },
            };
            const edge: u32 = px[0];
            try renderer.draw(hwnd, &.{glyph}, &view, null, &.{ .gamma_correct = true }, .{ .images = &layers }, false);
            try expectPixel(hwnd, 50 + x, 50 + y, 0xff + edge * 0x010100);
            upper[@intCast(y * 32 + x)] = 0xff0000ff;
            try renderer.draw(hwnd, &.{glyph}, &view, null, &.{ .gamma_correct = true }, .{ .images = &layers }, false);
            try expectPixel(hwnd, 50 + x, 50 + y, 0xff0000 + edge * 0x0101);
            const changed = try ink.glyph(renderer, glyph.text, selected_face, red, glyph.bg, .{});
            try std.testing.expect(changed != first and ink.pixels[i][2] > ink.pixels[i][0]);
            const translucent = Config{ .gamma_correct = true, .dark = .{ .alpha = 0.5, .alpha_mode = .all } };
            _ = try ink.glyph(renderer, glyph.text, selected_face, glyph.fg, glyph.bg, .{});
            _ = try ink.glyph(renderer, glyph.text, selected_face, glyph.fg, glyph.bg, .{ .alpha = 0.5 });
            const partial = ink.pixels[i];
            try std.testing.expect(partial[3] > 0 and partial[3] < 255 and partial[0] < edge);
            try renderer.draw(hwnd, &.{glyph}, &view, null, &translucent, .{}, false);
            try expectPixel(hwnd, 50 + x, 50 + y, @as(u32, partial[0]) * 0x010101);
            var explicit = glyph;
            explicit.explicit_bg = true;
            var options = translucent;
            options.dark.alpha_mode = .default;
            try renderer.draw(hwnd, &.{explicit}, &view, null, &options, .{}, false);
            try expectPixel(hwnd, 50 + x, 50 + y, edge * 0x010101);
            options.dark.alpha_mode = .matching;
            try renderer.draw(hwnd, &.{explicit}, &view, null, &options, .{}, false);
            const previous_edge = @as(u32, partial[0]) * 0x010101;
            const previous_frame = try PixelCapture.matching(hwnd, 50 + x, 50 + y, previous_edge);
            defer previous_frame.deinit();
            // Outside the glyph, the lower bitmap has a solid red corner.
            // Use it to identify the presentation independently of the edge.
            const previous_corner = previous_frame.pixel(80, 80);
            try std.testing.expect(previous_corner != 0xff);
            const current = try PixelCapture.init(hwnd);
            defer current.deinit();
            try renderer.draw(hwnd, &.{glyph}, &view, null, &translucent, .{ .images = &layers }, false);
            try current.snapshot(hwnd);
            for (0..50) |attempt| {
                if (current.pixel(80, 80) == 0xff) break;
                // Re-present once only if both samples still identify the
                // preceding frame. A wrong edge on the new frame must fail.
                if (attempt == 1 and current.pixel(80, 80) == previous_corner and current.pixel(50 + x, 50 + y) == previous_edge) {
                    try renderer.draw(hwnd, &.{glyph}, &view, null, &translucent, .{ .images = &layers }, false);
                    try current.snapshot(hwnd);
                    continue;
                }
                c.Sleep(10);
                if (c.PrintWindow(hwnd, current.dc, 3) == 0) return error.CaptureFailed;
            }
            try std.testing.expectEqual(@as(u32, 0xff), current.pixel(80, 80));
            try std.testing.expectEqual(0xff0000 + edge * 0x0101, current.pixel(50 + x, 50 + y));
            break;
        } else return error.NoAntialiasedEdge;
    }
    try renderer.draw(hwnd, &.{selected}, &view, pos, &.{}, .{}, false);
    try expectFrame(hwnd, 0x33ff11);
    {
        const placement = renderer.placement;
        defer renderer.placement = placement;
        renderer.placement.underline = 12;
        renderer.placement.underline_height = 1;
        renderer.placement.strike = 6;
        renderer.placement.strike_height = 1;
        renderer.metrics.width = 12;
        {
            // Shift a font glyph by a whole column to isolate the overflow area.
            renderer.placement.dx = 12;
            defer renderer.placement.dx = placement.dx;
            var glyph = selected;
            glyph.text = wide("█");
            glyph.bg = .{};
            var options = Config{ .box_font = true };
            try renderer.draw(hwnd, &.{glyph}, &view, null, &options, .{}, false);
            try expectPixel(hwnd, 65, 56, 0x33ff11);
            options.overflowing_glyphs = false;
            try renderer.draw(hwnd, &.{glyph}, &view, null, &options, .{}, false);
            try expectPixel(hwnd, 65, 56, 0);
            glyph.columns = 2;
            try renderer.draw(hwnd, &.{glyph}, &view, null, &options, .{}, false);
            try expectPixel(hwnd, 65, 56, 0x33ff11);
            glyph.columns = 1;
            options.overflowing_glyphs = true;
            view.columns = 1;
            defer view.columns = std.math.maxInt(u16);
            try renderer.draw(hwnd, &.{glyph}, &view, null, &options, .{}, false);
            try expectPixel(hwnd, 65, 56, 0);
        }
        {
            var compressed = selected;
            compressed.forced = true;
            compressed.text = wide("   █");
            compressed.bg = .{};
            renderer.placement.dx = 0;
            defer renderer.placement.dx = placement.dx;
            try renderer.draw(hwnd, &.{compressed}, &view, null, &.{ .box_font = true }, .{}, false);
            try expectPixel(hwnd, 60, 56, 0x33ff11);
            try expectPixel(hwnd, 65, 56, 0);
        }
        var tiles: [4]grid.Glyph = @splat(selected);
        for (&tiles, [_][]const u16{ wide("█"), wide("█"), wide("─"), wide("─") }, 0..) |*tile, txt, i| {
            tile.x = @intCast(i);
            tile.text = txt;
            tile.bg = .{};
            tile.fg = green;
        }
        try renderer.draw(hwnd, &tiles, &view, null, &cfg, .{}, false);
        const tiles_frame = try PixelCapture.matching(hwnd, 50, 52, 0x33ff11);
        defer tiles_frame.deinit();
        for (50..74) |x| try std.testing.expectEqual(@as(u32, 0x33ff11), tiles_frame.pixel(@intCast(x), 52));
        const mid: i32 = 50 + @as(i32, (renderer.metrics.height - 1) / 2);
        for (74..98) |x| try std.testing.expectEqual(@as(u32, 0x33ff11), tiles_frame.pixel(@intCast(x), mid));
        var samples: [5]grid.Glyph = @splat(selected);
        for (&samples, [_]grid.Underline{ .single, .double, .curly, .dotted, .dashed }, 0..) |*cell, style, i| {
            cell.x = @intCast(i);
            cell.underline = style;
            cell.underline_color = green;
            cell.bg = .{};
            cell.fg = red;
            cell.overline = true;
            cell.strike = true;
        }
        const points = [_]struct { i32, i32, u32 }{
            .{ 50, 62, 0x33ff11 },
            .{ 50, 50, 0x2028dc },
            .{ 50, 56, 0x2028dc },
            .{ 50, 64, 0 },
            .{ 62, 62, 0x33ff11 },
            .{ 62, 63, 0 },
            .{ 62, 64, 0x33ff11 },
            .{ 74, 63, 0x33ff11 },
            .{ 75, 62, 0x33ff11 },
            .{ 78, 64, 0x33ff11 },
            .{ 86, 62, 0x33ff11 },
            .{ 87, 62, 0 },
            .{ 101, 62, 0x33ff11 },
            .{ 102, 62, 0 },
        };
        const decorations = try PixelCapture.init(hwnd);
        defer decorations.deinit();
        try renderer.draw(hwnd, &samples, &view, null, &cfg, .{}, false);
        try decorations.snapshot(hwnd);
        // The first green underline pixel is also green in the block frame.
        // Only re-present if every sampled pixel still matches that frame.
        wait: for (0..50) |attempt| {
            for (points) |point| {
                if (decorations.pixel(point[0], point[1]) != tiles_frame.pixel(point[0], point[1])) break :wait;
            }
            if (attempt == 1) {
                try renderer.draw(hwnd, &samples, &view, null, &cfg, .{}, false);
                try decorations.snapshot(hwnd);
            } else {
                c.Sleep(10);
                if (c.PrintWindow(hwnd, decorations.dc, 3) == 0) return error.CaptureFailed;
            }
        }
        for (points) |point| {
            const actual = decorations.pixel(point[0], point[1]);
            if (actual != point[2]) {
                try @import("desktop_state").requireVisible();
                std.debug.print("Decoration ({d},{d}) expected=0x{x} actual=0x{x} previous=0x{x}\n", .{ point[0], point[1], point[2], actual, tiles_frame.pixel(point[0], point[1]) });
                return error.FrameMismatch;
            }
        }
        samples[0].blink = true;
        view.blink_dim = true;
        view.intensity.dim_amount = 2;
        try renderer.draw(hwnd, &samples, &view, null, &cfg, .{}, false);
        try expectPixel(hwnd, 50, 56, 0x10146e);
        try expectPixel(hwnd, 62, 56, 0x2028dc);
        try expectPixel(hwnd, 50, 62, 0x33ff11);
        view.blink_dim = false;
        renderer.metrics.width = previous.width;
    }
    var links = Links{ .action = .copy };
    defer links.arena.deinit();
    try links.items.append(links.arena.allocator(), .{ .x = 0, .y = 0, .uri = "https://example.org", .label = wide("A") });
    try renderer.draw(hwnd, &.{}, &view, null, &cfg, .{ .links = &links }, false);
    try expectFrame(hwnd, 0x2028dc);
    var corrected = cfg;
    corrected.gamma_correct = true;
    try renderer.draw(hwnd, &.{}, &view, null, &corrected, .{ .links = &links }, false);
    try expectFrame(hwnd, 0x2028dc);
    renderer.metrics = previous;
    var rc: c.RECT = undefined;
    if (c.GetClientRect(hwnd, &rc) == 0) return error.WindowGeometry;
    try std.testing.expect(FrameTimer.begin(&cfg) == null);
    inline for (.{ .osd, .both, .log }) |mode| {
        var options = cfg;
        options.render_timer = mode;
        options.gamma_correct = mode == .both;
        var timing = FrameTimer.begin(&options).?;
        try renderer.draw(hwnd, &.{}, &view, null, &options, .{ .timer = &timing }, false);
        try std.testing.expect(timing.micros.? >= 0);
        try expectPixel(hwnd, rc.right - 2, 1, if (mode == .log) 0 else 0x141414);
    }
    view.search_match = .{ red, green };
    view.search_miss = .{ green, red };
    {
        const text = wide("A");
        const overlay = Overlay{ .search = .{ .text = text, .caret = 0, .matched = true } };
        try renderer.draw(hwnd, &.{}, &view, null, &corrected, overlay, false);
        const pos_text = renderer.search_caret.?;
        var mask = try GammaInk.sized(renderer, previous.width, previous.height);
        defer mask.deinit();
        const bmp = try mask.raster(renderer, text, renderer.faceFor(text, 0), red, green, null, .{
            .left = 0,
            .top = 0,
            .right = @floatFromInt(rc.right),
            .bottom = @floatFromInt(rc.bottom),
        }, c.D2D1_DRAW_TEXT_OPTIONS_CLIP);
        defer release(bmp);
        for (mask.pixels[0 .. mask.width * mask.height], 0..) |pixel, i| {
            if (pixel[3] == 0 or pixel[1] <= red.g or pixel[1] >= green.g) continue;
            const x: i32 = @intCast(i % mask.width);
            const y: i32 = @intCast(i / mask.width);
            const expected = @as(u32, pixel[0]) << 16 | @as(u32, pixel[1]) << 8 | pixel[2];
            try expectPixel(hwnd, pos_text.x + x, pos_text.y + y, expected);
            break;
        } else return error.MissingLabelEdge;
    }
    var query = Query{};
    defer query.text.deinit(allocator);
    const a = links.arena.allocator();
    try renderer.draw(hwnd, &.{}, &view, null, &cfg, .{ .search = try SearchBox.init(a, &query, 0, 0) }, false);
    try expectPixel(hwnd, rc.right - 2, rc.bottom - 2, 0x33ff11);
    try std.testing.expect(try query.insert("e\u{301}👩🏽‍💻"));
    _ = query.edit(.@"cursor-left");
    const joined = try SearchBox.init(a, &query, 0, 0);
    try std.testing.expectEqualSlices(u16, wide("│👩🏽‍💻"), joined.text[joined.caret..]);
    try renderer.draw(hwnd, &.{}, &view, null, &cfg, .{ .search = joined }, false);
    const joined_frame = try PixelCapture.matching(hwnd, rc.right - 2, rc.bottom - 2, 0x2028dc);
    defer joined_frame.deinit();
    const anchor = renderer.search_caret.?;
    var caret_pixels: usize = 0;
    for (0..previous.width) |offset| {
        const pixel = joined_frame.pixel(anchor.x + @as(i32, @intCast(offset)), anchor.y + previous.height / 2);
        if (pixel != 0x2028dc and pixel != 0xffffffff) caret_pixels += 1;
    }
    try std.testing.expect(caret_pixels != 0);
    try std.testing.expect(query.edit(.@"delete-next"));
    try std.testing.expect(query.edit(.@"delete-prev"));
    for (0..40) |_| try std.testing.expect(try query.insert("中文🦀"));
    try std.testing.expect(try query.insert("tail"));
    query.cursor -= 4;
    const miss = try SearchBox.init(a, &query, 0, 0);
    try std.testing.expectEqualSlices(u16, wide("│tail"), miss.text[miss.caret..]);
    try renderer.draw(hwnd, &.{}, &view, null, &cfg, .{ .search = miss }, false);
    const bottom_anchor = renderer.search_caret.?;
    try renderer.draw(hwnd, &.{}, &view, null, &corrected, .{ .search = miss }, false);
    try std.testing.expectEqual(bottom_anchor, renderer.search_caret.?);
    try std.testing.expect(bottom_anchor.x >= 0 and bottom_anchor.x < rc.right and bottom_anchor.y > 0);
    try expectPixel(hwnd, rc.right - 2, rc.bottom - 2, 0x2028dc);
    view.last_selected_row = @intCast(@divTrunc(rc.bottom, previous.height) - 1);
    try renderer.draw(hwnd, &.{}, &view, null, &cfg, .{ .search = try SearchBox.init(a, &query, 1, 1) }, false);
    try std.testing.expect(renderer.search_caret.?.y < bottom_anchor.y);
    const moved = try PixelCapture.matching(hwnd, rc.right - 2, 1, 0x33ff11);
    defer moved.deinit();
    try std.testing.expectEqual(@as(u32, 0), moved.pixel(rc.right - 2, rc.bottom - 2));
}

test "unavailable Pipe sources never start a receiver" {
    var state = Window{
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = undefined,
        .terminal = try Terminal.init(20, 3),
    };
    defer state.storage.deinit();
    defer state.terminal.deinit();
    defer state.pipes.deinit();
    const command = "cmd.exe /d /c exit 0";
    state.settings.bindings.commands.set(.@"pipe-selected", command);
    state.settings.bindings.commands.set(.@"pipe-command-output", command);
    state.settings.mouse_bindings.commands.set(.@"pipe-scrollback", command);
    state.terminal.write("no selection");
    try state.perform(.@"pipe-selected", false);
    try state.perform(.@"pipe-command-output", false);
    state.terminal.write("\x1b[?1049hprivate");
    try state.perform(.@"pipe-scrollback", true);
    try std.testing.expect(state.pipes.stop == null);
}

test "multi-button mouse capture follows the oldest held button until release or cancellation" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole mouse test"), c.WS_POPUP, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas")),
        .terminal = try Terminal.init(20, 4),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer state.renderer.deinit();
    state.mouse = try Mouse.init();
    defer state.mouse.deinit();
    try state.mouse.resize(20, 4, 8, 16);
    state.terminal.write("\x1b[?1002h\x1b[?1006h");
    active = &state;
    defer active = null;
    defer if (c.GetCapture() == hwnd) {
        _ = c.ReleaseCapture();
    };
    try std.testing.expect(c.GetFocus() != hwnd);
    _ = c.SendMessageW(hwnd, c.WM_LBUTTONDOWN, c.MK_LBUTTON | c.MK_CONTROL, 0);
    try std.testing.expect(state.captured.first() == .left and !state.last_pointer.ctrl);
    _ = c.SendMessageW(hwnd, c.WM_LBUTTONUP, c.MK_CONTROL, 0);
    for ([_]bool{ true, false }) |left_first| {
        _ = c.SendMessageW(hwnd, c.WM_LBUTTONDOWN, c.MK_LBUTTON, 0);
        _ = c.SendMessageW(hwnd, c.WM_RBUTTONDOWN, c.MK_LBUTTON | c.MK_RBUTTON, 0);
        try std.testing.expect(state.captured.first() == .left and c.GetCapture() == hwnd);
        _ = c.SendMessageW(hwnd, if (left_first) c.WM_LBUTTONUP else c.WM_RBUTTONUP, 0, 0);
        try std.testing.expectEqual(@as(Mouse.Button, if (left_first) .right else .left), state.captured.first().?);
        try std.testing.expect(c.GetCapture() == hwnd);
        _ = c.SendMessageW(hwnd, if (left_first) c.WM_RBUTTONUP else c.WM_LBUTTONUP, 0, 0);
        try std.testing.expect(state.captured.first() == null and c.GetCapture() != hwnd);
    }
    _ = c.SendMessageW(hwnd, c.WM_MBUTTONDOWN, 0, 0);
    _ = c.SendMessageW(hwnd, c.WM_XBUTTONDOWN, c.XBUTTON1 << 16, 0);
    try std.testing.expectEqual(2, state.captured.count);
    try std.testing.expect(c.ReleaseCapture() != 0);
    try std.testing.expect(state.captured.first() == null);
}

fn checkModalExit(state: *Window) !void {
    const ClipboardProbe = struct {
        const Action = enum { deactivate, reconfigure, soft_reset, hard_reset, grant };
        threadlocal var action: Action = .deactivate;
        threadlocal var cancelled: bool = false;
        threadlocal var timer_id: c.UINT_PTR = 100;
        threadlocal var fired: bool = false;
        fn tick(hwnd: c.HWND, _: c.UINT, id: c.UINT_PTR, _: c.DWORD) callconv(.c) void {
            _ = c.KillTimer(hwnd, id);
            if (id != timer_id or fired) return;
            const window = active.?;
            if (!window.clipboard_prompt or window.confirmation != .pending) return;
            fired = true;
            switch (action) {
                .reconfigure => window.syncFocus(false),
                .soft_reset, .hard_reset => {
                    window.write(if (action == .soft_reset) "\x1b[!p" else "\x1bc");
                    window.handleAlerts();
                },
                .deactivate => {
                    _ = c.SendMessageW(hwnd, c.WM_ACTIVATEAPP, 0, 0);
                    _ = c.SendMessageW(hwnd, c.WM_ACTIVATEAPP, 1, 0);
                },
                .grant => {
                    _ = c.SendMessageW(hwnd, c.WM_ACTIVATEAPP, 1, 0);
                    _ = c.SendMessageW(hwnd, c.WM_KEYDOWN, c.VK_TAB, 1);
                    _ = c.SendMessageW(hwnd, c.WM_KEYDOWN, c.VK_RETURN, 1);
                    return;
                },
            }
            cancelled = window.confirmation == .cancelled;
            if (!cancelled) window.cancelModal();
        }
    };
    for (std.enums.values(ClipboardProbe.Action)) |action| {
        errdefer std.debug.print("clipboard dialog {s}: fired={} cancelled={}\n", .{ @tagName(action), ClipboardProbe.fired, ClipboardProbe.cancelled });
        ClipboardProbe.action = action;
        ClipboardProbe.cancelled = false;
        ClipboardProbe.fired = false;
        // Concurrent CLI tests can activate a different window before our
        // timer runs. Only count a dialog that actually received the probe.
        for (0..8) |_| {
            ClipboardProbe.timer_id += 1;
            const id = ClipboardProbe.timer_id;
            try std.testing.expect(c.SetTimer(state.hwnd, id, 50, ClipboardProbe.tick) != 0);
            defer _ = c.KillTimer(state.hwnd, id);
            const granted = state.confirmClipboard(.clipboard);
            if (!ClipboardProbe.fired) {
                try std.testing.expect(!granted);
                continue;
            }
            try std.testing.expectEqual(action == .grant, granted);
            break;
        } else return error.ClipboardProbeNotDispatched;
        try std.testing.expectEqual(action != .grant, ClipboardProbe.cancelled);
        try std.testing.expect(state.confirmation == .idle and !state.clipboard_prompt);
    }
    {
        state.source.overrides = &.{"main.term=xterm"};
        defer state.source.overrides = &.{};
        defer state.runtime.deinit();
        try state.cliReload(c.GetCurrentProcessId(), .prepare);
        defer state.discardStaged();
        const owner = c.CreateEventW(null, 1, 0, null) orelse return error.CreateEvent;
        _ = c.CloseHandle(state.staged.?.process);
        state.staged.?.process = owner;
        state.confirmation = .pending;
        defer state.confirmation = .idle;
        _ = c.SendMessageW(state.hwnd, c.WM_TIMER, 11, 0);
        try std.testing.expect(state.staged != null);
        _ = c.SetEvent(owner);
        state.script_busy = true;
        _ = c.SendMessageW(state.hwnd, c.WM_TIMER, 11, 0);
        state.script_busy = false;
        try std.testing.expect(state.staged != null);
        _ = c.SendMessageW(state.hwnd, c.WM_TIMER, 11, 0);
        try std.testing.expect(state.staged == null and state.confirmation == .pending);
    }
    const Probe = struct {
        threadlocal var signal: c.HANDLE = null;
        threadlocal var ticks: usize = 0;
        fn tick(hwnd: c.HWND, _: c.UINT, id: c.UINT_PTR, _: c.DWORD) callconv(.c) void {
            ticks += 1;
            if (ticks == 1) {
                Window.postCommand(active.?, .close) catch return;
                _ = c.SetEvent(signal);
                // Dispatch before the modal watchdog can see the exit.
                _ = c.SendMessageW(hwnd, command_message, 0, 0);
            }
            if (ticks >= 40) {
                _ = c.KillTimer(hwnd, id);
                c.PostQuitMessage(1);
            }
        }
    };
    for (0..3) |i| {
        const signal = c.CreateEventW(null, 1, 0, null) orelse return error.CreateEvent;
        defer _ = c.CloseHandle(signal);
        Probe.signal = signal;
        Probe.ticks = 0;
        errdefer std.debug.print("modal exit case {d}: ticks={d}\n", .{ i, Probe.ticks });
        defer state.discardCommands();
        var task: Session = undefined;
        task.process = signal;
        switch (i) {
            0 => state.owners.caller = signal,
            1 => state.owners.client = signal,
            else => state.task = &task,
        }
        defer state.owners = .{};
        defer state.task = null;
        try std.testing.expect(!state.sessionExpired());
        try std.testing.expect(c.SetTimer(state.hwnd, 12, 50, Probe.tick) != 0);
        defer _ = c.KillTimer(state.hwnd, 12);
        try std.testing.expect(!state.confirm(.clipboard, &.{}));
        try std.testing.expect(Probe.ticks > 0 and Probe.ticks < 40);
        try std.testing.expectEqual(1, state.pending.items.len);
        try std.testing.expect(state.confirmation == .idle and !state.closing.load(.acquire) and state.sessionExpired());
        var path: [512]u16 = undefined;
        const n = c.GetSystemDirectoryW(&path, path.len);
        const suffix = std.unicode.utf8ToUtf16LeStringLiteral("\\cmd.exe");
        if (n == 0 or n >= path.len - suffix.len) return error.SystemDirectory;
        @memcpy(path[n..][0 .. suffix.len + 1], suffix[0 .. suffix.len + 1]);
        var line = std.unicode.utf8ToUtf16LeStringLiteral("cmd.exe /d /c exit 43").*;
        var startup = std.mem.zeroes(c.STARTUPINFOW);
        startup.cb = @sizeOf(c.STARTUPINFOW);
        var info: c.PROCESS_INFORMATION = undefined;
        if (c.CreateProcessW(&path, &line, null, null, 0, c.CREATE_NO_WINDOW | c.CREATE_SUSPENDED, null, null, &startup, &info) == 0) return error.SpawnFailed;
        defer _ = c.CloseHandle(info.hThread);
        defer _ = c.CloseHandle(info.hProcess);
        defer if (c.WaitForSingleObject(info.hProcess, 0) == c.WAIT_TIMEOUT) {
            _ = c.TerminateProcess(info.hProcess, 1);
        };
        state.source.hold = i == 2;
        try state.resumeTerminal(info);
        try std.testing.expectEqual(c.WAIT_OBJECT_0, c.WaitForSingleObject(info.hProcess, 5000));
        var code: u32 = undefined;
        try std.testing.expect(c.GetExitCodeProcess(info.hProcess, &code) != 0);
        try std.testing.expectEqual(@as(u32, if (i == 2) 43 else 1), code);
        state.source.hold = true;
        try std.testing.expectEqual(i != 2, state.sessionExpired());
        state.discardCommands();
        try Window.postCommand(state, .{ .select = null });
        try state.dispatchCommand();
        try std.testing.expectEqual(@as(usize, @intFromBool(i != 2)), state.pending.items.len);
        state.source.hold = false;
    }
}

test "clipboard application commands never extend a drag across screen changes" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole drag test"), c.WS_POPUP, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas")),
        .terminal = try Terminal.init(20, 4),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer state.renderer.deinit();
    const m = state.renderer.metrics;
    const start = (@as(isize, m.top) << 16) + m.left;
    const end = start + 3 * m.width;
    for ([_][]const u8{ "\x1b[?1049h", "\x1b[?47h\x1b[?47l", "\x1b[?1047h\x1b[!p", "\x1bc" }) |change| {
        state.terminal.write("\x1bcmain");
        try state.drag(start, .start);
        _ = c.SetCapture(hwnd);
        try std.testing.expect(c.GetCapture() == hwnd);
        state.terminal.write(change);
        state.terminal.write("\x1b[Hnext");
        try state.drag(end, .extend);
        try std.testing.expect(state.anchor == null);
        try std.testing.expect(c.GetCapture() != hwnd);
        try std.testing.expectError(error.NoSelection, state.terminal.text(std.testing.allocator, .active_selection));
    }
    state.terminal.write("\x1b[?1049h\x1b[Hkeep");
    try state.drag(start, .start);
    state.terminal.write("\x1b[?1049h going");
    try state.drag(end, .extend);
    state.finishDrag();
    const text = try state.terminal.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("keep", text);
}

test "clipboard application commands honor focus, defaults and remapping" {
    try isolatedInputTest(checkClipboardCommands, .{});
}

fn isolatedInputTest(comptime runTest: anytype, comptime args: anytype) !void {
    // WM_APPCOMMAND and mouse messages get Alt/Win from the thread queue. Keep
    // physical modifiers and unrelated activation changes out of this probe.
    var name: [80]u8 = undefined;
    const label = try std.fmt.bufPrint(&name, "TermoleInput-{d}-{d}\x00", .{ c.GetCurrentProcessId(), c.GetTickCount64() });
    const desktop = c.CreateDesktopA(label.ptr, null, null, 0, c.GENERIC_ALL, null) orelse return error.CreateDesktop;
    defer _ = c.CloseDesktop(desktop);
    const Worker = struct {
        fn run(target: c.HDESK, result: *anyerror!void) void {
            if (c.SetThreadDesktop(target) == 0 or c.GetThreadDesktop(c.GetCurrentThreadId()) != target) return;
            result.* = @call(.auto, runTest, args);
            result.* catch |err| std.debug.print("isolated input test: {s}\n", .{@errorName(err)});
        }
    };
    var result: anyerror!void = error.SetDesktop;
    const worker = try std.Thread.spawn(.{}, Worker.run, .{ desktop, &result });
    worker.join();
    return result;
}

fn checkClipboardCommands() !void {
    var stage: []const u8 = "bindings";
    errdefer std.debug.print("clipboard commands failed during {s}\n", .{stage});
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole command test"), c.WS_POPUP, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas")),
        .terminal = try Terminal.init(20, 4),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer state.renderer.deinit();
    const a = state.storage.allocator();
    const Chord = @import("bindings.zig").Chord;
    const copy = try Chord.parse("XF86Copy");
    const paste = try Chord.parse("XF86Paste");
    const keys = &state.settings.bindings;
    try keys.validate();
    try std.testing.expect(keys.assigned(copy) == .@"clipboard-copy");
    try std.testing.expect(keys.assigned(paste) == .@"clipboard-paste");
    try std.testing.expect(state.settings.search_bindings.lookup(paste) == .@"clipboard-paste");
    try keys.set(a, "unicode-input", "XF86Paste");
    try std.testing.expectError(error.DuplicateBinding, keys.validate());
    try keys.set(a, "clipboard-paste", "Control+Shift+v");
    try keys.validate();
    const command: c.LPARAM = (c.APPCOMMAND_PASTE | 0x8000) << 16;
    try std.testing.expect(Window.appChord(0) == null);
    try std.testing.expectEqual(try Chord.parse("Shift+Page_Up"), try Chord.parse("Shift+Prior"));
    try std.testing.expectEqual(try Chord.parse("KP_Page_Down"), try Chord.parse("KP_Next"));
    try std.testing.expectEqual(try Chord.parse("Control+XF86Cut"), Window.appChord((c.APPCOMMAND_CUT << 16) | c.MK_CONTROL).?);
    try std.testing.expectEqual(try Chord.parse("XF86Back"), Window.appChord(c.APPCOMMAND_BROWSER_BACKWARD << 16).?);
    try std.testing.expectEqual(try Chord.parse("XF86AudioNext"), Window.appChord(c.APPCOMMAND_MEDIA_NEXTTRACK << 16).?);
    try std.testing.expectEqual(try Chord.parse("XF86AudioMedia"), Window.appChord(c.APPCOMMAND_LAUNCH_MEDIA_SELECT << 16).?);
    try keys.set(a, "noop", "Undo Redo XF86MailForward");
    try keys.set(a, "search-start", "Find XF86Launch1 XF86Launch2 XF86AudioPause XF86AudioRecord XF86AudioForward XF86AudioRewind XF86AudioMicMute XF86ChannelUp XF86ChannelDown XF86AudioPlay");
    try keys.validate();
    try keys.set(a, "quit", "XF86MailForward");
    try std.testing.expectError(error.DuplicateBinding, keys.validate());
    try keys.set(a, "quit", "none");
    try std.testing.expectEqual(try Chord.parse("Shift+XF86Copy"), Window.appChord((c.APPCOMMAND_COPY << 16) | c.MK_SHIFT).?);
    stage = "focus and remapped paste";
    active = &state;
    defer active = null;
    _ = c.SendMessageW(hwnd, c.WM_APPCOMMAND, @intFromPtr(hwnd), command);
    try std.testing.expect(state.unicode_input == null);
    active = null;
    _ = c.SetFocus(hwnd);
    try std.testing.expect(c.GetFocus() == hwnd);
    active = &state;
    try std.testing.expectEqual(1, c.SendMessageW(hwnd, c.WM_APPCOMMAND, @intFromPtr(hwnd), command));
    try std.testing.expect(state.unicode_input != null);
    state.unicode_input = null;
    state.syncIme();
    for ([_]c.LPARAM{
        c.APPCOMMAND_FIND,                   c.APPCOMMAND_LAUNCH_APP1,        c.APPCOMMAND_LAUNCH_APP2,
        c.APPCOMMAND_MEDIA_PLAY_PAUSE,       c.APPCOMMAND_MEDIA_PLAY,         c.APPCOMMAND_MEDIA_PAUSE,
        c.APPCOMMAND_MEDIA_RECORD,           c.APPCOMMAND_MEDIA_FAST_FORWARD, c.APPCOMMAND_MEDIA_REWIND,
        c.APPCOMMAND_MICROPHONE_VOLUME_MUTE, c.APPCOMMAND_MEDIA_CHANNEL_UP,   c.APPCOMMAND_MEDIA_CHANNEL_DOWN,
    }, [_][]const u8{
        "Find",               "XF86Launch1",      "XF86Launch2",
        "XF86AudioPlayPause", "XF86AudioPlay",    "XF86AudioPause",
        "XF86AudioRecord",    "XF86AudioForward", "XF86AudioRewind",
        "XF86AudioMicMute",   "XF86ChannelUp",    "XF86ChannelDown",
    }) |id, name| {
        stage = name;
        try std.testing.expectEqual(try Chord.parse(name), Window.appChord(id << 16).?);
        try std.testing.expectEqual(1, c.SendMessageW(hwnd, c.WM_APPCOMMAND, @intFromPtr(hwnd), id << 16));
        try std.testing.expect(state.search != null);
        try state.find(.cancel);
    }
    defer state.query.text.deinit(allocator);
    defer state.last_query.deinit(allocator);
    defer if (state.search) |*search| search.deinit();
    defer if (state.primary_text) |bytes| allocator.free(bytes);
    stage = "search and primary selection";
    state.terminal.write("中文 🦀 a b");
    try state.find(.start);
    state.primary_text = try allocator.dupe(u8, "中文\r\n🦀\ra\nb");
    try state.paste(true);
    try std.testing.expectEqualStrings("中文 🦀 a b", state.query.text.items);
    try std.testing.expectEqual(1, state.search.?.total);
    try std.testing.expectEqualStrings("中文\r\n🦀\ra\nb", state.primary_text.?);
    try state.find(.cancel);
    state.terminal.write("\r\nxfooy\r\nxFooy");
    try state.find(.start);
    try state.searchInput("foo");
    try state.searchKey(.@"cursor-home");
    try state.searchKey(.@"extend-backward-char");
    try std.testing.expectEqualStrings("xfoo", state.query.text.items);
    try std.testing.expectEqual(0, state.query.cursor);
    try std.testing.expectEqual(2, state.search.?.total);
    try state.searchKey(.@"cursor-right");
    try state.searchKey(.@"extend-char");
    try std.testing.expectEqualStrings("xfooy", state.query.text.items);
    try std.testing.expectEqual(1, state.query.cursor);
    try std.testing.expectEqual(2, state.search.?.total);
    // Commit before the delayed refresh. Only the new grid's spelling can
    // become the primary selection, and a later miss leaves it intact.
    state.terminal.write("\x1b[?1049h\x1b[HXFOOY");
    try state.find(.commit);
    try std.testing.expectEqualStrings("XFOOY", state.primary_text.?);
    try state.find(.start);
    try state.searchInput("xfooy");
    state.terminal.write("\x1bcunrelated");
    try state.find(.commit);
    try std.testing.expectEqualStrings("XFOOY", state.primary_text.?);
    stage = "URL cancellation";
    try state.settings.url_bindings.set(a, "cancel", "Find");
    state.links = .{ .action = .copy, .alphabet = wide("AS") };
    defer state.endLinks();
    try std.testing.expectEqual(1, c.SendMessageW(hwnd, c.WM_APPCOMMAND, @intFromPtr(hwnd), c.APPCOMMAND_FIND << 16));
    try std.testing.expect(state.links == null and state.search == null);
    stage = "modal exit";
    try checkModalExit(&state);
    stage = "queued commands after close";
    // The prompt pumps posted commands even before the main loop can
    // observe closing. Later requests must not change the target window.
    defer state.discardCommands();
    state.terminal.clearSelection();
    try Window.postCommand(&state, .close);
    try Window.postCommand(&state, .{ .select = .{ .start = .{ .x = 0, .y = 0 }, .end = .{ .x = 1, .y = 0 }, .rectangle = true } });
    try Window.postCommand(&state, .{ .send = "stale" });
    try std.testing.expect(!state.confirm(.clipboard, &.{}));
    try std.testing.expect(state.closing.load(.acquire));
    _ = c.SendMessageW(hwnd, command_message, 0, 0);
    try std.testing.expectEqual(2, state.pending.items.len);
    try std.testing.expectEqual(5, state.pending_bytes);
    try std.testing.expect(state.drag_unit != .block);
    try std.testing.expectError(error.WindowUnavailable, Window.postCommand(&state, .{ .open_terminal = "stale" }));
}

test "IME follows a hidden insertion cell and leaves composition keys to Windows" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole IME test"), c.WS_POPUP, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas")),
        .terminal = try Terminal.init(20, 4),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer state.renderer.deinit();
    state.renderer.metrics.left = 7;
    state.renderer.metrics.top = 5;
    state.terminal.write("\x1b[?25l\x1b[3;5H");
    try std.testing.expect(try state.terminal.cursor() == null);
    const point = state.imePoint().?;
    try std.testing.expectEqual(7 + 4 * state.renderer.metrics.width, point.x);
    try std.testing.expectEqual(5 + 2 * state.renderer.metrics.height, point.y);
    state.composing = true;
    try std.testing.expect(!try state.specialKey(.{ .message = c.WM_KEYDOWN, .wParam = c.VK_RETURN }));
    const context = c.ImmGetContext(hwnd) orelse return error.SkipZigTest;
    defer _ = c.ImmReleaseContext(hwnd, context);
    state.positionIme();
    var form: c.COMPOSITIONFORM = undefined;
    try std.testing.expect(c.ImmGetCompositionWindow(context, &form) != 0);
    try std.testing.expectEqual(point, form.ptCurrentPos);
    var candidate: c.CANDIDATEFORM = undefined;
    try std.testing.expect(c.ImmGetCandidateWindow(context, 0, &candidate) != 0);
    try std.testing.expectEqual(point, candidate.ptCurrentPos);
    try std.testing.expectEqual(point.y + state.renderer.metrics.height, candidate.rcArea.bottom);
    state.terminal.write("\x1b[?737769l");
    state.handleAlerts();
    try std.testing.expect(!state.composing and state.detached_ime == context);
    try std.testing.expect(c.ImmGetContext(hwnd) == null);
    try state.find(.start);
    defer if (state.search) |*search| search.deinit();
    const search_context = c.ImmGetContext(hwnd);
    try std.testing.expect(search_context == context);
    _ = c.ImmReleaseContext(hwnd, search_context);
    try state.find(.cancel);
    try std.testing.expect(c.ImmGetContext(hwnd) == null);
    state.terminal.write("\x1bc");
    state.handleAlerts();
    const restored_context = c.ImmGetContext(hwnd);
    try std.testing.expect(restored_context == context);
    _ = c.ImmReleaseContext(hwnd, restored_context);
    state.view = try grid.Grid.init();
    defer state.view.deinit();
    defer state.endLinks();
    try state.startLinks(.copy);
    try std.testing.expect(state.links == null and state.detached_ime == null);
    state.terminal.write("https://a.org");
    try state.startLinks(.copy);
    try std.testing.expect(state.links != null and state.detached_ime == context);
    state.terminal.write("\x1b[?737769l");
    state.handleAlerts();
    state.endLinks();
    try std.testing.expect(c.ImmGetContext(hwnd) == null);
    try state.startHints(.copy, .{ .name = "domain", .pattern = "(a[.]org)" });
    try std.testing.expect(state.links != null);
    state.terminal.write("\x1b[?737769h");
    state.handleAlerts();
    try std.testing.expect(c.ImmGetContext(hwnd) == null);
    try state.linkKey(.{ .vk = c.VK_ESCAPE });
    try std.testing.expect(state.links == null and state.detached_ime == null);
    try state.find(.start);
    try state.perform(.@"unicode-input", false);
    try std.testing.expect(c.ImmGetContext(hwnd) == null);
    try std.testing.expect(try state.specialKey(.{ .message = c.WM_KEYDOWN, .wParam = c.VK_ESCAPE }));
    try std.testing.expect(state.unicode_input == null and state.search != null);
    const after_escape = c.ImmGetContext(hwnd);
    try std.testing.expect(after_escape == context);
    _ = c.ImmReleaseContext(hwnd, after_escape);
    try state.find(.cancel);
}

test "offscreen Direct2D reload changes surface precision without replacing fonts or terminal" {
    try exerciseRendererReload(.surface);
}

test "offscreen Direct2D failed Pipe transfer keeps Sixel and old callbacks" {
    try exerciseRendererReload(.failed_transfer);
}

test "offscreen Direct2D reload isolates pending bell, notification and shell events" {
    try exerciseRendererReload(.alerts);
}

test "offscreen Direct2D floating window snaps, defers reflow and preserves the grid on zoom" {
    try exerciseRendererReload(.resize);
}

fn exerciseFloatingResize(state: *Window) !void {
    const hwnd = state.hwnd;
    state.settings.decorations = .none;
    try state.syncFrame(false);
    active = state;
    defer active = null;
    const m = state.renderer.metrics;
    const target = try m.framedRect(.{ .unit = .chars, .width = 53, .height = 16 }, frameStyle(&state.settings, false));
    var proposed = target;
    proposed.right += 1;
    proposed.bottom -= 1;
    const unsnapped = proposed;
    state.settings.resize_delay_ms = 60000;
    _ = c.SendMessageW(hwnd, c.WM_ENTERSIZEMOVE, 0, 0);
    const ptr: c.LPARAM = @bitCast(@intFromPtr(&proposed));
    try std.testing.expectEqual(1, c.SendMessageW(hwnd, c.WM_SIZING, c.WMSZ_BOTTOMRIGHT, ptr));
    try std.testing.expectEqual(target, proposed);
    state.settings.resize_by_cells = false;
    proposed = unsnapped;
    _ = c.SendMessageW(hwnd, c.WM_SIZING, c.WMSZ_BOTTOMRIGHT, ptr);
    try std.testing.expectEqual(unsnapped, proposed);
    const original = state.grid_cols;
    try state.fitGrid(target);
    try std.testing.expect(state.resize_due != null);
    // A stale timer from an earlier drag must not commit the latest size.
    _ = c.SendMessageW(hwnd, c.WM_TIMER, 7, 0);
    try std.testing.expectEqual(original, state.grid_cols);
    state.resize_due = 0;
    _ = c.SendMessageW(hwnd, c.WM_TIMER, 7, 0);
    try std.testing.expect(state.resize_due == null and state.grid_cols == 53 and state.grid_rows == 16);
    var larger = target;
    larger.right += m.width;
    try state.fitGrid(larger);
    try std.testing.expect(state.resize_due != null and state.grid_cols == 53);
    _ = c.SendMessageW(hwnd, c.WM_EXITSIZEMOVE, 0, 0);
    try std.testing.expect(state.resize_due == null and state.grid_cols == 54);
    state.settings.resize_delay_ms = 0;
    _ = c.SendMessageW(hwnd, c.WM_ENTERSIZEMOVE, 0, 0);
    try state.fitGrid(target);
    try std.testing.expect(state.resize_due == null and state.grid_cols == 53);
    _ = c.SendMessageW(hwnd, c.WM_EXITSIZEMOVE, 0, 0);

    try state.changeScale(96, .{ .factor = 1.5 }, null);
    try std.testing.expect(state.grid_cols == 53 and state.grid_rows == 16);
    var zoomed: c.RECT = undefined;
    try std.testing.expect(c.GetClientRect(hwnd, &zoomed) != 0 and zoomed.right > target.right);
    state.settings.resize_keep_grid = false;
    try state.changeScale(96, .{}, null);
    var restored: c.RECT = undefined;
    try std.testing.expect(c.GetClientRect(hwnd, &restored) != 0);
    try std.testing.expectEqual(zoomed, restored);
    try std.testing.expect(state.grid_cols > 53 and state.grid_rows > 16);

    const cols = state.grid_cols;
    const rows = state.grid_rows;
    try state.replaceSettings(.{ .decorations = .none, .font_px = 24 }, std.heap.ArenaAllocator.init(std.testing.allocator));
    try std.testing.expect(state.grid_cols == cols and state.grid_rows == rows);
    var reloaded: c.RECT = undefined;
    try std.testing.expect(c.GetClientRect(hwnd, &reloaded) != 0 and reloaded.right > restored.right);
    try state.replaceSettings(.{ .decorations = .none, .resize_keep_grid = false }, std.heap.ArenaAllocator.init(std.testing.allocator));
    try std.testing.expect(c.GetClientRect(hwnd, &restored) != 0);
    try std.testing.expectEqual(reloaded, restored);
    try std.testing.expect(state.grid_cols > cols and state.grid_rows > rows);
}

test "offscreen Direct2D theme and bold settings recolor existing indexed and RGB cells" {
    try exerciseRendererReload(.colors);
}

fn expectColorBlocks(state: *Window, expected: [4]u24) !void {
    const r = &state.renderer;
    try state.view.begin(state.terminal.handle);
    const cells = try state.view.finish(state.storage.allocator());
    try r.draw(state.hwnd, cells, &state.view, null, &state.settings, .{}, false);
    const frame = try readWarpFrame(r);
    defer std.testing.allocator.free(frame.pixels);
    const m = r.metrics;
    for (expected, 0..) |want, i| {
        const color = readFrameRgb(frame.pixels.ptr, frame.pitch, r.surface_format, m.left + i * m.width + m.width / 2, m.top + m.height / 2);
        try std.testing.expectEqual(want, @as(u24, color.r) << 16 | @as(u24, color.g) << 8 | color.b);
    }
}

test "offscreen Direct2D URL styles follow OSC 8 policy and URL mode" {
    try exerciseRendererReload(.urls);
}

fn exerciseUrlStyles(state: *Window) !void {
    const cfg = &state.settings;
    try std.testing.expect(cfg.osc8_underline == .@"url-mode" and cfg.url_style == .dotted);
    const r = &state.renderer;
    const a = state.storage.allocator();
    try cfg.set(a, "colors", "urls", .{ .str = "ff00ff" });
    try state.applyColors(cfg);
    try r.createTarget(state.hwnd, 480, 240, c.D3D_DRIVER_TYPE_WARP);
    // The two lines have different targets. Skip the first label cell.
    state.terminal.write("\x1b]8;;https://a.org\x07linked text\x1b]8;;\x07\r\nhttps://b.org");
    try state.terminal.beginFrame(&state.view);
    const plain = try state.view.finish(a);
    var links = Links{ .action = .copy };
    defer links.arena.deinit();
    try links.collect(state.terminal, &state.view, cfg, null);
    try std.testing.expectEqual(2, links.items.items.len);
    const m = r.metrics;
    const step: usize = @intFromFloat(m.stroke);
    // Three rows of six stroke units. Bit zero is the leftmost sample.
    const Pattern = [3]u6;
    const blank: Pattern = .{ 0, 0, 0 };
    for ([_]struct { []const u8, Pattern }{
        .{ "none", blank },
        .{ "single", .{ 63, 0, 0 } },
        .{ "double", .{ 63, 0, 63 } },
        .{ "curly", .{ 6, 9, 48 } },
        .{ "dotted", .{ 21, 0, 0 } },
        .{ "dashed", .{ 15, 0, 0 } },
    }) |style| {
        try cfg.set(a, "url", "style", .{ .str = style[0] });
        for ([_][]const u8{ "url-mode", "always" }) |policy| {
            try cfg.set(a, "url", "osc8-underline", .{ .str = policy });
            for ([_]bool{ false, true, false }) |in_mode| {
                try r.draw(state.hwnd, if (in_mode) links.cells else plain, &state.view, null, cfg, .{ .links = if (in_mode) &links else null }, false);
                const frame = try readWarpFrame(r);
                defer std.testing.allocator.free(frame.pixels);
                for (0..2) |row| {
                    var actual = blank;
                    for (0..3) |dy| for (0..6) |dx| {
                        const x = m.left + (dx + 12) * step;
                        const y = m.top + (row + 1) * m.height - (3 - dy) * step;
                        const pixel = readFrameRgb(frame.pixels.ptr, frame.pitch, r.surface_format, x, y);
                        if (pixel.r == 255 and pixel.g == 0 and pixel.b == 255) actual[dy] |= @as(u6, 1) << @intCast(dx);
                    };
                    const visible = in_mode or (row == 0 and cfg.osc8_underline == .always);
                    errdefer std.debug.print("URL style={s} policy={s} mode={} row={d}\n", .{ style[0], policy, in_mode, row });
                    try std.testing.expectEqual(if (visible) style[1] else blank, actual);
                }
            }
        }
    }
}

fn exerciseThemeColors(state: *Window) !void {
    const cfg = &state.settings;
    const a = state.storage.allocator();
    try cfg.set(a, "colors-dark", "regular1", .{ .str = "102030" });
    try cfg.set(a, "colors-dark", "bright1", .{ .str = "506070" });
    try cfg.set(a, "colors-light", "regular1", .{ .str = "204060" });
    try cfg.set(a, "colors-light", "bright1", .{ .str = "80a0c0" });
    try state.renderer.createTarget(state.hwnd, 480, 240, c.D3D_DRIVER_TYPE_WARP);
    try state.applyColors(cfg);
    // Regular, bold indexed, bold matching dark regular1, bold unrelated RGB.
    state.terminal.write("\x1b[31m█\x1b[1m█\x1b[38;2;16;32;48m█\x1b[38;2;1;3;5m█");
    try expectColorBlocks(state, .{ 0x102030, 0x102030, 0x102030, 0x010305 });
    try cfg.set(a, "main", "bold-text-in-bright", .{ .str = "palette-based" });
    try cfg.set(a, "main", "initial-color-theme", .{ .str = "light" });
    try state.applyColors(cfg);
    try expectColorBlocks(state, .{ 0x204060, 0x80a0c0, 0x102030, 0x010305 });
    try cfg.bindings.set(a, "color-theme-switch-dark", "F6");
    try cfg.bindings.set(a, "color-theme-switch-light", "F7");
    try cfg.bindings.set(a, "color-theme-toggle", "F8");
    for ([_][]const u8{ "F6", "F6", "F7", "F7", "F8", "F8", "F6" }, [_]Config.Theme{ .dark, .dark, .light, .light, .dark, .light, .dark }) |key, theme| {
        try pressWindowBinding(state, key);
        try std.testing.expectEqual(theme, cfg.theme);
        try expectColorBlocks(state, if (theme == .dark)
            .{ 0x102030, 0x506070, 0x506070, 0x010305 }
        else
            .{ 0x204060, 0x80a0c0, 0x102030, 0x010305 });
    }
    try cfg.set(a, "main", "bold-text-in-bright", .{ .boolean = true });
    try cfg.set(a, "tweak", "bold-text-in-bright-amount", .{ .number = 2 });
    try state.applyColors(cfg);
    try expectColorBlocks(state, .{ 0x102030, 0x878f97, 0x878f97, 0x808182 });
}

test "offscreen Direct2D scrollback indicator tracks history and hides at bottom" {
    try exerciseRendererReload(.indicator);
}

fn exerciseIndicator(state: *Window) !void {
    const cfg = &state.settings;
    const a = state.storage.allocator();
    const r = &state.renderer;
    try cfg.set(a, "colors", "scrollback-indicator", .{ .str = "ffffff ff00ff" });
    try state.applyColors(cfg);
    try r.createTarget(state.hwnd, 480, 240, c.D3D_DRIVER_TYPE_WARP);
    try state.terminal.resize(40, 10, r.metrics.width, r.metrics.height);
    for (0..19) |_| state.terminal.write("row\r\n");
    state.terminal.write("end");
    var top: ?usize = null;
    for ([_]struct { Terminal.Scroll, []const u8, []const u8, ?[]const u16 }{
        .{ .top, "relative", "percentage", wide("0%") },
        .{ .{ .lines = 5 }, "relative", "percentage", wide("50%") },
        .{ .{ .lines = 0 }, "fixed", "line", wide("6") },
        .{ .{ .lines = 0 }, "fixed", "历史", wide("历史") },
        .{ .{ .lines = 0 }, "none", "历史", null },
        .{ .bottom, "relative", "percentage", null },
    }) |case| {
        try cfg.set(a, "scrollback", "indicator-position", .{ .str = case[1] });
        try cfg.set(a, "scrollback", "indicator-format", .{ .str = case[2] });
        try state.terminal.scroll(case[0]);
        try state.terminal.beginFrame(&state.view);
        const cells = try state.view.finish(a);
        var buffer: [24]u16 = undefined;
        const indicator = Indicator.resolve(&state.view, cfg, &buffer);
        if (case[3]) |label| {
            try std.testing.expect(indicator != null);
            try std.testing.expectEqualSlices(u16, label, indicator.?.label);
        } else try std.testing.expect(indicator == null);
        try r.draw(state.hwnd, cells, &state.view, null, cfg, .{}, false);
        const frame = try readWarpFrame(r);
        defer std.testing.allocator.free(frame.pixels);
        var first: ?usize = null;
        for (0..240) |y| {
            for (360..480) |x| {
                const pixel = readFrameRgb(frame.pixels.ptr, frame.pitch, r.surface_format, x, y);
                if (pixel.r == 255 and pixel.g == 0 and pixel.b == 255) {
                    first = y;
                    break;
                }
            }
            if (first != null) break;
        }
        try std.testing.expectEqual(case[3] != null, first != null);
        if (first) |y| {
            if (top == null) top = y;
            if (indicator.?.fraction == 0)
                try std.testing.expectEqual(top.?, y)
            else
                try std.testing.expect(y > top.? + r.metrics.height);
        }
    }
}

fn exerciseRendererReload(which: enum { surface, failed_transfer, alerts, resize, colors, urls, indicator }) !void {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole depth reload"), c.WS_POPUP, 0, 0, 480, 240, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = undefined,
        .terminal = try Terminal.init(40, 10),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    state.view = try grid.Grid.init();
    defer state.view.deinit();
    state.mouse = try Mouse.init();
    defer state.mouse.deinit();
    state.renderer = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &state.settings), &state.settings);
    defer state.renderer.deinit();
    try state.updateSize();
    state.builtin_palette = try state.terminal.defaultPalette();
    if (which == .resize) return exerciseFloatingResize(&state);
    if (which == .colors) return exerciseThemeColors(&state);
    if (which == .urls) return exerciseUrlStyles(&state);
    if (which == .indicator) return exerciseIndicator(&state);
    if (which == .alerts) {
        defer state.runtime.deinit();
        state.settings.context = try state.runtime.evaluate(std.testing.io, state.storage.allocator(), &state.settings, "", "old.js");
        defer state.settings.context.deinit();
        state.terminal.resetScriptEvents(true);
        const events = "\x07\x1b]9;hello\x07\x1b]133;A\x07";
        state.write(events);
        var next = std.heap.ArenaAllocator.init(std.testing.allocator);
        var cfg = Config{ .bell_system = false, .notification_command = &.{}, .inhibit_focused = false };
        cfg.context = try state.runtime.evaluate(std.testing.io, next.allocator(), &cfg,
            \\for (const kind of ["bell", "notification", "notificationClick", "promptStart"]) termole.on(kind, () => {});
        , "new.js");
        try state.replaceSettings(cfg, next);
        state.handleAlerts();
        try std.testing.expect(state.next_bell != 0 and state.next_notification != 0);
        const callbacks = state.settings.context.callbacks.?;
        try std.testing.expectEqual(0, callbacks.list.items.len);
        // Simulate a helper accepting and activating the delayed notification.
        state.helper_reply.id = 7;
        state.notification_content.focus = false;
        state.activateNotification();
        try std.testing.expect(state.helper_reply.id == null);
        try std.testing.expectEqual(0, callbacks.list.items.len);
        state.next_bell = 0;
        state.next_notification = 0;
        state.write(events);
        state.handleAlerts();
        try std.testing.expectEqual(3, callbacks.list.items.len);
        state.helper_reply.id = 8;
        state.notification_content.focus = false;
        state.activateNotification();
        try std.testing.expectEqual(4, callbacks.list.items.len);
        try std.testing.expectEqual(script.Event.Kind.notificationClick, callbacks.list.items[3].event.?.kind);
        return;
    }
    if (which == .failed_transfer) {
        defer state.runtime.deinit();
        const arena = state.storage.allocator();
        state.settings.context = try state.runtime.evaluate(std.testing.io, arena, &state.settings,
            \\setTimeout(() => {}, 60000);
            \\termole.on("bell", () => termole.set("scrollback.multiplier", 17));
        , "old.js");
        defer state.settings.context.deinit();
        // Transfer preflight only needs the Pipe marker, not a child process.
        state.settings.context.callbacks.?.list.items[0].pipe = true;
        state.terminal.write("\x1bP7q#2!6~\x1b\\\x1bP7q#2!6");
        const storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        try std.testing.expectError(error.NoScriptContext, state.replaceSettings(.{ .sixel = false }, storage));
        const before = try state.terminal.acquireBitmaps(arena, state.renderer.metrics.height);
        defer Terminal.releaseBitmaps(before);
        try std.testing.expectEqual(1, before.len);
        state.terminal.write("~\x1b\\");
        const after = try state.terminal.acquireBitmaps(arena, state.renderer.metrics.height);
        defer Terminal.releaseBitmaps(after);
        try std.testing.expectEqual(2, after.len);
        try state.settings.context.emit(.{ .kind = .bell });
        try std.testing.expectEqual(@as(f32, 17), (try state.settings.callbackUpdate(std.testing.io, arena)).settings.multiplier);
        return;
    }
    state.terminal.write("survives");
    const fonts = state.renderer.text_factory;
    const rows = state.grid_rows;
    const eight = c.DXGI_FORMAT_B8G8R8A8_UNORM;
    const ten = c.DXGI_FORMAT_R10G10B10A2_UNORM;
    const sixteen = c.DXGI_FORMAT_R16G16B16A16_FLOAT;
    try state.renderer.createTarget(hwnd, 480, 240, c.D3D_DRIVER_TYPE_WARP);
    {
        var held: [*c]c.IDXGISurface = null;
        try std.testing.expect(state.renderer.chain.*.lpVtbl.*.GetBuffer.?(state.renderer.chain, 0, &c.IID_IDXGISurface, @ptrCast(&held)) >= 0);
        defer release(held);
        state.renderer.discardSurface();
        try state.renderer.paint(hwnd, &.{}, &state.view, null, &state.settings, .{}, false);
        try std.testing.expect(state.renderer.software);
    }
    try state.replaceSettings(.{ .title = wide("unrelated") }, std.heap.ArenaAllocator.init(std.testing.allocator));
    try std.testing.expect(state.renderer.software);
    for ([_]Config{
        .{ .surface_bit_depth = .@"10-bit" },
        .{ .surface_bit_depth = .@"10-bit", .gamma_correct = true },
        .{ .gamma_correct = true },
        .{ .surface_bit_depth = .@"16-bit" },
        .{},
    }, [_]c.DXGI_FORMAT{ ten, ten, sixteen, sixteen, eight }) |cfg, format| {
        if (state.renderer.target == null) try state.renderer.createTarget(hwnd, 480, 240, c.D3D_DRIVER_TYPE_WARP);
        const old_chain = state.renderer.chain;
        const change = state.renderer.surface_format != format;
        const storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        try state.replaceSettings(cfg, storage);
        try std.testing.expectEqual(format, state.renderer.surface_format);
        try std.testing.expect(!state.renderer.software);
        try std.testing.expect(state.renderer.chain == (if (change) null else old_chain));
        try std.testing.expect(state.renderer.text_factory == fonts);
        try std.testing.expectEqual(rows, state.grid_rows);
        if (change) try state.renderer.createTarget(hwnd, 480, 240, c.D3D_DRIVER_TYPE_WARP);
        var desc: c.DXGI_SWAP_CHAIN_DESC = undefined;
        try std.testing.expect(state.renderer.chain.*.lpVtbl.*.GetDesc.?(state.renderer.chain, &desc) >= 0);
        try std.testing.expectEqual(format, desc.BufferDesc.Format);
    }
    defer state.runtime.deinit();
    state.settings.context = try state.runtime.evaluate(std.testing.io, state.storage.allocator(), &state.settings,
        \\setTimeout(() => {
        \\  termole.set("tweak.surface-bit-depth", "10-bit");
        \\  try { termole.set("tweak.surface-bit-depth", "12-bit"); }
        \\  catch (e) { return; }
        \\  throw Error("accepted invalid depth");
        \\}, 0);
    , "depth.js");
    defer state.settings.context.deinit();
    try state.tick();
    try std.testing.expect(state.settings.surface_bit_depth == .@"10-bit");
    try std.testing.expectEqual(ten, state.renderer.surface_format);
    try std.testing.expect(state.renderer.chain == null);
    try std.testing.expect(state.renderer.text_factory == fonts);
    const cols = state.grid_cols;
    for ([_]u16{ 16, 0 }) |width| {
        const storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        const cfg = Config{ .border_width = width, .resize_keep_grid = false, .context = state.settings.context };
        try state.replaceSettings(cfg, storage);
        try std.testing.expectEqual((@as(u32, width) * state.renderer.metrics.dpi + 48) / 96, state.renderer.metrics.border);
        if (width != 0) {
            try std.testing.expect(state.grid_cols < cols and state.grid_rows < rows);
        } else {
            try std.testing.expectEqual(cols, state.grid_cols);
            try std.testing.expectEqual(rows, state.grid_rows);
        }
    }
    const result = try state.terminal.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.startsWith(u8, result, "survives"));
}

test "fixed window reload updates the primary font and preserves temporary taskbar identity" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole fallback zoom"), c.WS_POPUP, 0, 0, 480, 720, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{ .font_adjustment = .{ .pixels = 2 }, .resize_keep_grid = false },
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = undefined,
        .terminal = try Terminal.init(40, 10),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    state.view = try grid.Grid.init();
    defer state.view.deinit();
    state.mouse = try Mouse.init();
    defer state.mouse.deinit();
    try state.settings.set(state.storage.allocator(), "main", "font", .{ .str = "TermoleMissingFont:pixelsize=16, Consolas:pixelsize=18" });
    state.renderer = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &state.settings), &state.settings);
    defer state.renderer.deinit();
    try state.updateSize();
    const rows = state.grid_rows;
    state.zoomBy(1);
    try std.testing.expectEqual(@as(f32, 20), state.renderer.metrics.font);
    try std.testing.expect(state.grid_rows < rows);
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    state.terminal.write("\x1b]176;Termole.BeforeReload\x07");
    state.handleAlerts();
    defer setAppId(hwnd, null) catch {};
    try expectAppId(hwnd, wide("Termole.BeforeReload"));
    var cfg = Config{ .font_adjustment = .{ .pixels = 2 }, .resize_keep_grid = false, .app_id = wide("Termole.AfterReload") };
    {
        errdefer storage.deinit();
        try cfg.set(storage.allocator(), "main", "font", .{ .str = "TermoleMissingFont:pixelsize=16, Consolas:pixelsize=14" });
        try state.replaceSettings(cfg, storage);
    }
    try expectAppId(hwnd, wide("Termole.BeforeReload"));
    state.terminal.write("\x1b]176;\x07");
    state.handleAlerts();
    try expectAppId(hwnd, wide("Termole.AfterReload"));
    try std.testing.expectEqual(@as(f32, 16), state.renderer.metrics.font);
    state.zoomBy(0);
    try std.testing.expectEqual(@as(f32, 14), state.renderer.metrics.font);
    try std.testing.expect(state.grid_rows > rows);
}

test "automatic log color follows the child's real ConPTY stderr mode" {
    const Sink = struct {
        term: Terminal,
        failure: ?u32 = null,
        pub fn write(self: *@This(), data: []const u8) void {
            self.term.write(data);
        }
        pub fn failed(self: *@This(), code: u32) void {
            self.failure = code;
        }
    };
    var sink = Sink{ .term = try Terminal.init(64, 10) };
    defer sink.term.deinit();
    {
        var task = try Session.start(std.testing.allocator, ".\\hosted-test.exe --log-probe", 64, 10, &sink);
        defer task.close();
        try std.testing.expectEqual(0, try task.wait(10000));
    }
    try std.testing.expect(sink.failure == null);
    const text = try sink.term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text);
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, text, "\n"), '\n');
    for (0..6) |_| try std.testing.expectEqualStrings("termole: configuration valid", lines.next() orelse return error.MissingLog);
    try std.testing.expectEqualStrings("PS>", std.mem.trimEnd(u8, lines.next() orelse return error.MissingPrompt, " "));
    try std.testing.expectEqualStrings("termole: SpawnFailed", lines.next() orelse return error.MissingLog);
    try std.testing.expectEqualStrings("next", lines.next() orelse return error.MissingInput);
    try std.testing.expect(lines.next() == null);
    var frame = try grid.Grid.init();
    defer frame.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try sink.term.beginFrame(&frame);
    const cells = try frame.finish(arena.allocator());
    try std.testing.expect(cells.len >= 6 * 28);
    for (cells) |cell| {
        const tinted = (cell.y == 0 or cell.y == 3 or cell.y == 4) and cell.x < 8;
        try std.testing.expectEqual(tinted, !std.meta.eql(cell.fg, frame.foreground));
    }
}

test "modified printable keys accept one Unicode scalar from Windows" {
    const pair = [_]u16{ 0xd83d, 0xde42, 0, 0 };
    try std.testing.expectEqual(@as(?u21, '🙂'), Window.layoutScalar(&pair, 2));
    try std.testing.expectEqual(@as(?u21, '中'), Window.layoutScalar(&.{ '中', 0, 0, 0 }, 1));
    try std.testing.expectEqual(null, Window.layoutScalar(&pair, 1));
    try std.testing.expectEqual(null, Window.layoutScalar(&.{ pair[1], 0, 0, 0 }, 1));
    try std.testing.expectEqual(null, Window.layoutScalar(&.{ pair[0], 'a', 0, 0 }, 2));
    try std.testing.expectEqual(null, Window.layoutScalar(&.{ 'a', 'b', 0, 0 }, 2));
    for ([_]c_int{ -1, 0, 3, 4, 5 }) |count| try std.testing.expectEqual(null, Window.layoutScalar(&pair, count));
}

test "modified printable keys reach ConPTY through the window keyboard handler" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole keyboard test"), c.WS_POPUP, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = undefined,
        .terminal = try Terminal.init(20, 4),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    state.keyboard = try Keyboard.init();
    defer state.keyboard.deinit();
    var task = try Session.start(std.testing.allocator, ".\\hosted-test.exe --modified-key-probe", 20, 4, &state);
    defer task.close();
    state.task = &task;
    try state.settings.bindings.setText(state.storage.allocator(), "bound", "Control+Alt+a");
    // Keep synthetic modifiers independent of the desktop input queue.
    const ctrl = Window.KeyState{ .ctrl = true };
    const scan = c.MapVirtualKeyW('A', c.MAPVK_VK_TO_VSC);
    for (0..6) |stage| {
        for (0..500) |_| {
            c.AcquireSRWLockExclusive(&state.lock);
            const kitty = Keyboard.kittyEnabled(state.terminal);
            const handled = Keyboard.encodePrintable(state.terminal, .{ .ctrl = true });
            const meta = state.terminal.metaMode();
            c.ReleaseSRWLockExclusive(&state.lock);
            const expected_meta: Terminal.MetaMode = switch (stage) {
                3 => .high_bit,
                4 => .plain,
                else => .escape,
            };
            if (kitty == (stage == 1) and handled == (stage < 2) and meta == expected_meta) {
                if (stage == 0) {
                    c.AcquireSRWLockExclusive(&state.lock);
                    const shape = state.terminal.pointerShape();
                    c.ReleaseSRWLockExclusive(&state.lock);
                    try std.testing.expectEqual(Terminal.Pointer.hand, shape);
                    state.handleAlerts();
                    try std.testing.expect(state.flashing and state.next_bell == 0);
                    try expectAppId(hwnd, wide("Termole.Probe"));
                    try setAppId(hwnd, null);
                    _ = c.KillTimer(hwnd, 2);
                }
                break;
            }
            if (c.WaitForSingleObject(task.process, 10) != c.WAIT_TIMEOUT) {
                std.debug.print("key probe stopped at stage {d}, exit {x}\n", .{ stage, try task.wait(0) });
                return error.UnexpectedProbeExit;
            }
        } else return error.KeyboardModeTimeout;
        const press = c.MSG{ .hwnd = hwnd, .message = c.WM_KEYDOWN, .wParam = 'A', .lParam = (scan << 16) | 1 };
        if (stage == 2) {
            try std.testing.expect(!try state.specialKeyWithState(press, ctrl));
            try task.send("!");
            continue;
        }
        if (stage > 2) {
            const text: []const u16 = if (stage == 3) wide("a中") else wide("a中🙂");
            for (text) |unit| state.input(unit, true);
            state.input('a', false);
            try task.send("!");
            continue;
        }
        try std.testing.expect(try state.specialKeyWithState(press, ctrl));
        var repeat = press;
        repeat.lParam |= 1 << 30;
        try std.testing.expect(try state.specialKeyWithState(repeat, ctrl));
        repeat.message = c.WM_KEYUP;
        repeat.lParam |= 1 << 31;
        try std.testing.expect(try state.specialKeyWithState(repeat, ctrl));
        const altgr = Window.KeyState{ .ctrl = true, .alt = true, .right_alt = true };
        try std.testing.expect(!try state.specialKeyWithState(press, altgr));
        try std.testing.expect(!try state.specialKeyWithState(repeat, altgr));
        const left_alt = Window.KeyState{ .ctrl = true, .alt = true };
        try std.testing.expect(try state.specialKeyWithState(press, left_alt));
        try std.testing.expect(try state.specialKeyWithState(repeat, left_alt));
        if (stage == 0) {
            const shifted = Window.KeyState{ .shift = true };
            try std.testing.expect(try state.specialKeyWithState(press, shifted));
            try std.testing.expect(try state.specialKeyWithState(repeat, shifted));
        }
        if (stage == 1) {
            const keypad = Window.KeyState{ .num_lock = true };
            const digit = c.MSG{ .hwnd = hwnd, .message = c.WM_KEYDOWN, .wParam = c.VK_NUMPAD2, .lParam = 0x00500001 };
            try std.testing.expect(!try state.specialKeyWithState(digit, keypad));
            c.AcquireSRWLockExclusive(&state.lock);
            state.terminal.write("\x1b[>27u");
            c.ReleaseSRWLockExclusive(&state.lock);
            try std.testing.expect(try state.specialKeyWithState(digit, keypad));
            c.AcquireSRWLockExclusive(&state.lock);
            state.terminal.write("\x1b[<u");
            c.ReleaseSRWLockExclusive(&state.lock);
        }
        // Keep the child in this mode through key-up, even when no release
        // sequence is expected. Any stray byte breaks the marker check.
        try task.send("!");
    }
    try state.settings.bindings.set(state.storage.allocator(), "prompt-prev", "F11");
    try state.settings.bindings.set(state.storage.allocator(), "prompt-next", "F12");
    try state.settings.bindings.set(state.storage.allocator(), "noop", "F10");
    for ([_]bool{ true, false }) |alternate| {
        for (0..500) |_| {
            if (try state.onAlternateScreen() == alternate) break;
            c.Sleep(10);
        } else {
            std.debug.print("waiting for alternate={}, probe status={x}\n", .{ alternate, try task.wait(1000) });
            return error.ScrollScreenTimeout;
        }
        for ([_]u32{ c.VK_PRIOR, c.VK_NEXT }, [_]c.LPARAM{ 0x01490001, 0x01510001 }) |vk, bits| {
            const shift = Window.KeyState{ .shift = true };
            try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYDOWN, .wParam = vk, .lParam = bits }, shift));
            _ = try state.specialKeyWithState(.{ .message = c.WM_KEYUP, .wParam = vk, .lParam = bits | 0xc0000000 }, shift);
        }
        if (alternate) {
            try state.settings.bindings.set(state.storage.allocator(), "pipe-scrollback", "[unused] F9");
            try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYDOWN, .wParam = c.VK_F9 }, .{}));
            _ = try state.specialKeyWithState(.{ .message = c.WM_KEYUP, .wParam = c.VK_F9 }, .{});
        }
        // F10 stays consumed on both screens, even between forwarded keys.
        for ([_]u32{ c.VK_F11, c.VK_F10, c.VK_F12 }) |vk| {
            try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYDOWN, .wParam = vk }, .{}));
            _ = try state.specialKeyWithState(.{ .message = c.WM_KEYUP, .wParam = vk }, .{});
        }
        try task.send("!");
    }
    // Invalid, cancelled and empty entries must leave no bytes between the
    // two valid code points. Include key releases to catch input leakage.
    for ([_]struct { keys: []const u8, ctrl_last: bool = false }{
        .{ .keys = "000041F\r" }, // Ignore the seventh digit.
        .{ .keys = "41\x1b" },
        .{ .keys = "41Q" },
        .{ .keys = "41C", .ctrl_last = true },
        .{ .keys = "41D", .ctrl_last = true },
        .{ .keys = "41G", .ctrl_last = true },
        .{ .keys = "\r" },
        .{ .keys = "D800\r" },
        .{ .keys = "110000 " },
        .{ .keys = "4E2F\x08D " },
    }) |entry| {
        try pressWindowBinding(&state, "Control+Shift+u");
        try std.testing.expect(state.unicode_input != null);
        for (entry.keys, 0..) |key, i| {
            const mods = Window.KeyState{ .ctrl = entry.ctrl_last and i + 1 == entry.keys.len };
            try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYDOWN, .wParam = key }, mods));
            try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYUP, .wParam = key }, mods));
        }
        try std.testing.expect(state.unicode_input == null);
    }
    try task.send("!");
    try std.testing.expectEqual(@as(u32, 42), try task.wait(5000));
}

test "window disarms the text timer when blinking content leaves the viewport" {
    try exerciseWindowTimers(.blink);
}

test "live search coalesces output and rechecks the selection on commit" {
    try exerciseWindowTimers(.search);
}

test "offscreen Direct2D cursor blink restarts on output only" {
    try exerciseWindowTimers(.cursor);
}

test "offscreen Direct2D restores the application cursor after Win32 focus changes" {
    try exerciseWindowTimers(.focus);
}

fn exerciseWindowTimers(which: enum { blink, search, cursor, focus }) !void {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole blink test"), c.WS_POPUP, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = undefined,
        .terminal = try Terminal.init(20, 2),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    state.view = try grid.Grid.init();
    defer state.view.deinit();
    state.renderer = try Renderer.init(Metrics.scaled(96, .{}, state.settings.font_px), state.settings.family);
    defer state.renderer.deinit();
    defer state.updateBlink(0, false, false);
    if (which == .focus) {
        try state.renderer.createTarget(hwnd, 240, 126, c.D3D_DRIVER_TYPE_WARP);
        state.settings.blink_rate = 10000;
        state.terminal.write("\x1b[5 q");
        const m = state.renderer.metrics;
        for ([_]?[]const u8{ null, "unchanged", "hollow", "none" }) |style| {
            if (style) |value| {
                try state.settings.set(state.storage.allocator(), "cursor", "unfocused-style", .{ .str = value });
            } else try std.testing.expect(state.settings.unfocused_style == .hollow);
            for ([_]bool{ true, false, true }) |focused| {
                _ = c.SetFocus(if (focused) hwnd else null);
                try std.testing.expectEqual(focused, c.GetFocus() == hwnd);
                try state.paint();
                try std.testing.expectEqual(@as(u32, if (focused) 10000 else 0), state.blink_interval);
                const frame = try readWarpFrame(&state.renderer);
                defer std.testing.allocator.free(frame.pixels);
                const format = state.renderer.surface_format;
                const center = readFrameRgb(frame.pixels.ptr, frame.pitch, format, m.left + m.width / 2, m.top + m.height / 2);
                const left = readFrameRgb(frame.pixels.ptr, frame.pitch, format, m.left, m.top + m.height / 2);
                const top = readFrameRgb(frame.pixels.ptr, frame.pitch, format, m.left + m.width / 2, m.top);
                try std.testing.expectEqual(focused or state.settings.unfocused_style != .none, !std.meta.eql(left, center));
                try std.testing.expectEqual(!focused and state.settings.unfocused_style == .hollow, !std.meta.eql(top, center));
            }
        }
        return;
    }
    if (which == .cursor) {
        _ = c.SetFocus(hwnd);
        try std.testing.expect(c.GetFocus() == hwnd);
        active = &state;
        defer active = null;
        try state.renderer.createTarget(hwnd, 240, 126, c.D3D_DRIVER_TYPE_WARP);
        state.settings.blink_rate = 10000;
        state.write("\x1b[?12h\x1b[5mX\x1b[0m");
        try state.paint();
        try std.testing.expectEqual(10000, state.blink_interval);
        state.blink_hidden = true;
        state.view.blink_dim = true;
        try state.paint();
        try std.testing.expect(state.blink_hidden);
        const before = try readWarpFrame(&state.renderer);
        defer std.testing.allocator.free(before.pixels);
        state.write("\x1b[C");
        try state.paint();
        try std.testing.expect(!state.blink_hidden and state.view.blink_dim);
        _ = c.SendMessageW(hwnd, c.WM_TIMER, 1, 0);
        try std.testing.expect(!state.blink_hidden);
        state.blink_due = 0;
        _ = c.SendMessageW(hwnd, c.WM_TIMER, 1, 0);
        try std.testing.expect(state.blink_hidden);
        const after = try readWarpFrame(&state.renderer);
        defer std.testing.allocator.free(after.pixels);
        const m = state.renderer.metrics;
        const x = m.left + 2 * m.width;
        const y = m.top + m.height / 2;
        try std.testing.expect(!std.meta.eql(readFrameRgb(before.pixels.ptr, before.pitch, state.renderer.surface_format, x, y), readFrameRgb(after.pixels.ptr, after.pitch, state.renderer.surface_format, x, y)));
        return;
    }
    if (which == .search) {
        defer state.query.text.deinit(allocator);
        defer state.last_query.deinit(allocator);
        defer if (state.search) |*search| search.deinit();
        defer if (state.primary_text) |bytes| allocator.free(bytes);
        state.primary_text = try allocator.dupe(u8, "previous");
        try state.find(.start);
        try state.searchInput("Foo");
        try std.testing.expectEqual(0, state.search.?.total);
        state.terminal.write("Foo");
        try state.searchKey(.@"extend-char");
        try std.testing.expectEqual(1, state.search.?.total);
        try std.testing.expectEqualStrings("Foo", state.query.text.items);
        state.terminal.write(" Foo");
        try state.paint();
        try std.testing.expect(state.search_pending);
        state.terminal.write("!");
        try state.paint();
        try state.refreshSearch();
        try std.testing.expectEqual(2, state.search.?.total);
        try std.testing.expect(!state.search_pending);
        state.terminal.write("\rbar bar");
        try state.paint();
        try std.testing.expect(state.search_pending);
        try state.searchKey(.commit);
        try std.testing.expect(!state.search_pending and c.KillTimer(hwnd, 10) == 0);
        try std.testing.expectEqualStrings("previous", state.primary_text.?);
        try state.find(.start);
        try state.searchInput("bar");
        state.terminal.write("\rBAR BAR");
        try state.searchKey(.commit);
        try std.testing.expectEqualStrings("BAR", state.primary_text.?);
        try state.find(.start);
        try state.find(.cancel);
        try state.find(.start);
        try state.searchKey(.@"find-next");
        try std.testing.expectEqualStrings("bar", state.query.text.items);
        try std.testing.expectEqual(3, state.query.cursor);
        try std.testing.expectEqual(2, state.search.?.position);
        try state.find(.cancel);
        return;
    }
    state.terminal.write("\x1b[?2026h\x1b[5mblink\x1b[25m");
    try state.paint();
    try std.testing.expect(!state.text_blink_active);
    try std.testing.expect(c.KillTimer(hwnd, 8) != 0);
    state.terminal.write("\x1b[?2026l");
    try state.paint();
    try std.testing.expect(state.text_blink_active);
    state.view.blink_dim = true;
    state.terminal.write("\r\none\r\ntwo");
    try state.paint();
    try std.testing.expect(!state.text_blink_active and !state.view.blink_dim);
    try std.testing.expect(c.KillTimer(hwnd, 6) == 0);
    try state.terminal.scroll(.top);
    try state.paint();
    try std.testing.expect(state.text_blink_active);
    state.view.intensity.dim_amount = 1;
    try state.paint();
    try std.testing.expect(!state.text_blink_active and c.KillTimer(hwnd, 6) == 0);
}

test "acrylic requires a translucent theme and system transparency effects" {
    try std.testing.expect(Renderer.backdropType(&.{ .alpha = 0.5, .blur = true }, true) == c.DWMSBT_TRANSIENTWINDOW);
    try std.testing.expect(Renderer.backdropType(&.{ .alpha = 0.5, .blur = true }, false) == c.DWMSBT_NONE);
    try std.testing.expect(Renderer.backdropType(&.{ .blur = true }, true) == c.DWMSBT_NONE);
    try std.testing.expect(Renderer.backdropType(&.{ .alpha = 0.5 }, true) == c.DWMSBT_NONE);
}

test "configured weight, per-face antialiasing and color emoji reach the window" {
    const previous = c.SetThreadDpiAwarenessContext(c.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.DpiAwareness;
    defer _ = c.SetThreadDpiAwarenessContext(previous);
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole font weight"), c.WS_POPUP, 0, 0, 160, 84, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    _ = c.ShowWindow(hwnd, c.SW_SHOWNOACTIVATE);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const glyph = grid.Glyph{ .x = 0, .y = 0, .text = wide("H"), .fg = .{ .r = 255, .g = 255, .b = 255 }, .bg = .{ .r = 0, .g = 0, .b = 0 }, .bold = false, .italic = false, .strike = false, .underline = .none };
    var coverage: [2]u32 = .{ 0, 0 };
    for ([_][]const u8{ "Consolas:pixelsize=32:weight=regular", "Consolas:pixelsize=32:weight=bold" }, 0..) |name, i| {
        var cfg = Config{ .gamma_correct = true };
        try cfg.set(arena.allocator(), "main", "font", .{ .str = name });
        var r = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &cfg), &cfg);
        defer r.deinit();
        r.metrics.left = 12;
        r.metrics.top = 12;
        try r.createChain(hwnd, 160, 84, c.D3D_DRIVER_TYPE_WARP);
        try r.draw(hwnd, &.{}, &.{ .background = .{ .r = 37, .g = 109, .b = 237 } }, null, &cfg, .{}, false);
        try expectFrame(hwnd, 0xed6d25);
        try r.draw(hwnd, &.{glyph}, &.{}, null, &cfg, .{}, false);
        var ink = try GammaInk.init(&r);
        defer ink.deinit();
        _ = try ink.glyph(&r, glyph.text, r.faceFor(glyph.text, 0), glyph.fg, glyph.bg, .{});
        const y = ink.height / 3;
        const weight = try PixelCapture.matching(hwnd, 2, 2, 0);
        defer weight.deinit();
        for (0..r.metrics.width) |x| {
            const level = ink.pixels[y * ink.width + x][0];
            try std.testing.expectEqual(@as(u32, level) * 0x010101, weight.pixel(@intCast(12 + x), @intCast(12 + y)));
            coverage[i] += level;
        }
    }
    try std.testing.expect(coverage[0] > 0 and coverage[1] > coverage[0]);
    var cfg = Config{};
    try cfg.set(arena.allocator(), "main", "font", .{ .str = "Consolas:pixelsize=32:antialias=false, Segoe UI Emoji:antialias=true" });
    try cfg.set(arena.allocator(), "main", "font-bold", .{ .str = "Consolas:antialias=true" });
    for ([_]bool{ false, true }) |software| {
        var r = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &cfg), &cfg);
        defer r.deinit();
        try std.testing.expect(!r.faceFor(wide("H"), 2).antialias);
        try std.testing.expect(r.faceFor(wide("😀"), 2).antialias);
        r.metrics.left = 12;
        r.metrics.top = 12;
        r.software = software;
        if (!software) try r.createChain(hwnd, 160, 84, c.D3D_DRIVER_TYPE_WARP);
        var smooth = glyph;
        smooth.bold = true;
        smooth.x = 2;
        var emoji = glyph;
        emoji.x = 4;
        emoji.columns = 2;
        emoji.text = wide("😀");
        var system_emoji = emoji;
        system_emoji.x = 6;
        system_emoji.bold = true; // Only Consolas was configured for this style.
        try std.testing.expect(r.faceFor(emoji.text, 0).color_layers);
        try std.testing.expect(!r.faceFor(emoji.text, 1).color_layers);
        for ([_]bool{ false, true }) |gamma| {
            cfg.gamma_correct = gamma;
            try r.draw(hwnd, &.{}, &.{ .background = .{ .r = 255, .g = 0, .b = 0 } }, null, &cfg, .{}, false);
            try expectFrame(hwnd, 0xff);
            try r.draw(hwnd, &.{ glyph, smooth, emoji, system_emoji }, &.{}, null, &cfg, .{}, false);
            const glyphs = try PixelCapture.matching(hwnd, 50, 50, 0);
            defer glyphs.deinit();
            const y = 12 + r.metrics.height / 3;
            var solid = false;
            var partial = false;
            for (0..r.metrics.width) |x| {
                const a = glyphs.pixel(@intCast(12 + x), y);
                const b = glyphs.pixel(@intCast(12 + 2 * r.metrics.width + x), y);
                try std.testing.expect(a == 0 or a == 0xffffff);
                solid = solid or a == 0xffffff;
                partial = partial or (b != 0 and b != 0xffffff);
            }
            try std.testing.expect(solid and partial);
            // A white foreground on black cannot produce a yellow interior
            // unless DirectWrite uses the font's color layers.
            for ([_]u16{ emoji.x, system_emoji.x }) |col| {
                var yellow: usize = 0;
                for (0..2 * r.metrics.width) |x| {
                    const rgb = glyphs.pixel(@intCast(12 + col * r.metrics.width + x), 12 + r.metrics.height / 2);
                    if (rgb & 255 > 180 and (rgb >> 8) & 255 > 100 and rgb >> 16 < 100) yellow += 1;
                }
                try std.testing.expect(yellow >= 4);
            }
            var heart = emoji;
            heart.x = 0;
            heart.text = wide("❤️");
            var plain = heart;
            plain.x = 3;
            plain.text = wide("❤︎");
            try r.draw(hwnd, &.{ heart, plain }, &.{ .background = .{ .r = 0, .g = 0, .b = 255 } }, null, &cfg, .{}, false);
            const hearts = try PixelCapture.matching(hwnd, 2, 2, 0xff0000);
            defer hearts.deinit();
            var reds: usize = 0;
            var whites: usize = 0;
            for (0..2 * r.metrics.width) |x| {
                const mid = 12 + r.metrics.height / 2;
                const color = hearts.pixel(@intCast(12 + x), mid);
                const mono = hearts.pixel(@intCast(12 + 3 * r.metrics.width + x), mid);
                if (color & 255 > 160 and (color >> 8) & 255 < 120 and color >> 16 < 120) reds += 1;
                if (mono == 0xffffff) whites += 1;
            }
            try std.testing.expect(reds >= 4 and whites >= 4);
        }
    }
}

fn readFrameRgb(bytes: [*]const u8, pitch: usize, format: c.DXGI_FORMAT, x: usize, y: usize) grid.Rgb {
    const row = bytes + y * pitch;
    var rgb: [3]u8 = undefined;
    switch (format) {
        c.DXGI_FORMAT_B8G8R8A8_UNORM => rgb = .{ row[x * 4 + 2], row[x * 4 + 1], row[x * 4] },
        c.DXGI_FORMAT_R16G16B16A16_FLOAT => {
            for (&rgb, 0..) |*v, i| {
                const value: f16 = @bitCast(std.mem.readInt(u16, row[x * 8 + i * 2 ..][0..2], .little));
                v.* = @intFromFloat(@round(GammaInk.interpolate(255, 0, std.math.clamp(@as(f32, value), 0, 1))));
            }
        },
        c.DXGI_FORMAT_R10G10B10A2_UNORM => {
            const pixel = std.mem.readInt(u32, row[x * 4 ..][0..4], .little);
            for (&rgb, 0..) |*v, i| v.* = @intCast((((pixel >> @intCast(i * 10)) & 1023) * 255 + 511) / 1023);
        },
        else => unreachable,
    }
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
}

fn readWarpFrame(r: *Renderer) !struct { pixels: []u8, pitch: usize } {
    var buffer: [*c]c.ID3D11Texture2D = null;
    if (r.chain.*.lpVtbl.*.GetBuffer.?(r.chain, 0, &c.IID_ID3D11Texture2D, @ptrCast(&buffer)) < 0) return error.BackBuffer;
    defer release(buffer);
    var device: [*c]c.ID3D11Device = null;
    buffer.*.lpVtbl.*.GetDevice.?(buffer, &device);
    defer release(device);
    var ctx: [*c]c.ID3D11DeviceContext = null;
    device.*.lpVtbl.*.GetImmediateContext.?(device, &ctx);
    defer release(ctx);
    var info: c.D3D11_TEXTURE2D_DESC = undefined;
    buffer.*.lpVtbl.*.GetDesc.?(buffer, &info);
    info.Usage = c.D3D11_USAGE_STAGING;
    info.BindFlags = 0;
    info.MiscFlags = 0;
    info.CPUAccessFlags = c.D3D11_CPU_ACCESS_READ;
    var staging: [*c]c.ID3D11Texture2D = null;
    if (device.*.lpVtbl.*.CreateTexture2D.?(device, &info, null, &staging) < 0) return error.StagingTexture;
    defer release(staging);
    ctx.*.lpVtbl.*.CopyResource.?(ctx, @ptrCast(staging), @ptrCast(buffer));
    var mapped: c.D3D11_MAPPED_SUBRESOURCE = undefined;
    if (ctx.*.lpVtbl.*.Map.?(ctx, @ptrCast(staging), 0, c.D3D11_MAP_READ, 0, &mapped) < 0) return error.Readback;
    defer ctx.*.lpVtbl.*.Unmap.?(ctx, @ptrCast(staging), 0);
    const bytes: [*]const u8 = @ptrCast(mapped.pData.?);
    return .{ .pixels = try std.testing.allocator.dupe(u8, bytes[0 .. @as(usize, mapped.RowPitch) * info.Height]), .pitch = mapped.RowPitch };
}

test "offscreen Direct2D cursor thickness and underline position follow font metrics" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole cursor metrics"), c.WS_POPUP, 0, 0, 160, 84, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config{ .surface_bit_depth = .@"8-bit" };
    try cfg.set(a, "main", "font", .{ .str = "Consolas:pixelsize=16" });
    try cfg.set(a, "main", "line-height", .{ .str = "40px" });
    try cfg.set(a, "main", "underline-offset", .{ .str = "1px" });
    var defaults = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &cfg), &cfg);
    const font_line: usize = @intFromFloat(defaults.placement.underline_height);
    defaults.deinit();
    try cfg.set(a, "main", "underline-thickness", .{ .str = "6px" });
    var r = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &cfg), &cfg);
    defer r.deinit();
    try r.createTarget(hwnd, 160, 84, c.D3D_DRIVER_TYPE_WARP);
    try std.testing.expectEqual(6, r.placement.underline_height);
    const m = r.metrics;
    const baseline: usize = @intFromFloat(r.placement.baseline);
    for ([_]struct { grid.CursorStyle, ?[]const u8, usize }{
        .{ .underline, null, font_line },
        .{ .underline, "3px", 3 },
        .{ .underline, "20px", 20 },
        .{ .beam, "3px", 3 },
    }) |case| {
        const beam = case[0] == .beam;
        if (case[1]) |size| try cfg.set(a, "cursor", if (beam) "beam-thickness" else "underline-thickness", .{ .str = size });
        const view = grid.Grid{ .cursor_style = case[0], .cursor_color = .{ .r = 255, .g = 255, .b = 255 } };
        try r.draw(hwnd, &.{}, &view, .{ .x = 0, .y = 0 }, &cfg, .{}, false);
        const frame = try readWarpFrame(&r);
        defer std.testing.allocator.free(frame.pixels);
        const start = @min(baseline + 1 + case[2], m.height - case[2]);
        for (0..m.height) |y| {
            for (0..m.width) |x| {
                const pixel = readFrameRgb(frame.pixels.ptr, frame.pitch, r.surface_format, m.left + x, m.top + y);
                const lit = if (beam) x < case[2] else y >= start and y < start + case[2];
                try std.testing.expectEqual(lit, pixel.r == 255);
            }
        }
    }
}

test "offscreen Direct2D short rows contain decorations and cursor through partial erasure" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole short rows"), c.WS_POPUP, 0, 0, 160, 84, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "1px", "2px", "3px" }, 1..) |line, rowsize| {
        var cfg = Config{ .surface_bit_depth = .@"8-bit", .url_style = .single };
        try cfg.set(arena.allocator(), "main", "font", .{ .str = "Consolas:pixelsize=32" });
        try cfg.set(arena.allocator(), "main", "line-height", .{ .str = line });
        var r = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &cfg), &cfg);
        defer r.deinit();
        r.metrics.left = 4;
        r.metrics.top = 8;
        const m = r.metrics;
        try std.testing.expectEqual(rowsize, m.height);
        try r.createTarget(hwnd, 160, 84, c.D3D_DRIVER_TYPE_WARP);
        const white = grid.Rgb{ .r = 255, .g = 255, .b = 255 };
        const cell = grid.Glyph{ .x = 0, .y = 2, .text = wide(" "), .fg = white, .bg = .{}, .bold = false, .italic = false, .strike = false, .underline = .double };
        var cells: [3]grid.Glyph = @splat(cell);
        cells[1].x = 1;
        cells[1].underline = .curly;
        cells[2].x = 2;
        cells[2].underline = .none;
        cells[2].detected_url = true;
        const top = m.top + 2 * m.height;
        for ([_]grid.CursorStyle{ .underline, .hollow }) |style| {
            const view = grid.Grid{ .cursor_style = style, .cursor_color = white };
            try r.draw(hwnd, &cells, &view, .{ .x = 3, .y = 2 }, &cfg, .{}, false);
            const shown = try readWarpFrame(&r);
            defer std.testing.allocator.free(shown.pixels);
            var marked: [4]bool = @splat(false);
            for (top - 4..top + m.height + 4) |y| {
                for (0..4 * m.width) |x| {
                    const color = readFrameRgb(shown.pixels.ptr, shown.pitch, r.surface_format, m.left + x, y);
                    if (color.r == 0) continue;
                    try std.testing.expect(y >= top and y < top + m.height);
                    marked[x / m.width] = true;
                }
            }
            try std.testing.expectEqual([_]bool{ true, true, true, true }, marked);
            try r.draw(hwnd, &.{}, &view, null, &cfg, .{}, false);
            try std.testing.expectEqual(top, r.band.?.top);
            try std.testing.expectEqual(top + m.height, r.band.?.bottom);
            const cleared = try readWarpFrame(&r);
            defer std.testing.allocator.free(cleared.pixels);
            for (top - 4..top + m.height + 4) |y| {
                for (0..4 * m.width) |x| try std.testing.expectEqual(grid.Rgb{}, readFrameRgb(cleared.pixels.ptr, cleared.pitch, r.surface_format, m.left + x, y));
            }
            try r.draw(hwnd, &cells, &view, .{ .x = 3, .y = 2 }, &cfg, .{}, false);
            try std.testing.expectEqual(top, r.band.?.top);
            try std.testing.expectEqual(top + m.height, r.band.?.bottom);
            const partial = try readWarpFrame(&r);
            defer std.testing.allocator.free(partial.pixels);
            for (0..84) |y| {
                try std.testing.expectEqualSlices(u8, shown.pixels[y * shown.pitch ..][0 .. 160 * 4], partial.pixels[y * partial.pitch ..][0 .. 160 * 4]);
            }
            if (style == .hollow and m.height == 3) {
                const center = m.left + 3 * m.width + m.width / 2;
                try std.testing.expectEqual(grid.Rgb{}, readFrameRgb(partial.pixels.ptr, partial.pitch, r.surface_format, center, top + 1));
            }
        }
    }
}

test "offscreen Direct2D scRGB color glyph edges preserve linear premultiplication" {
    var pixels = [_][4]u8{ .{ 128, 64, 0, 128 }, .{ 1, 2, 3, 255 }, .{ 1, 0, 0, 0 } };
    GammaInk.prepareColorGlyph(&pixels);
    try std.testing.expectEqual([4]u8{ 188, 93, 0, 128 }, pixels[0]);
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 255 }, pixels[1]);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pixels[2]);
}

test "offscreen Direct2D scRGB white glyph coverage is independent of black background opacity" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole linear alpha"), c.WS_POPUP, 0, 0, 160, 84, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    const cfg = Config{ .gamma_correct = true, .font_px = 32 };
    var r = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &cfg), &cfg);
    defer r.deinit();
    try r.createTarget(hwnd, 160, 84, c.D3D_DRIVER_TYPE_WARP);
    try std.testing.expect(r.linearOutput());
    const glyph = grid.Glyph{ .x = 0, .y = 0, .text = wide("H"), .fg = .{ .r = 255, .g = 255, .b = 255 }, .bg = .{}, .bold = false, .italic = false, .strike = false };
    const rect = c.RECT{ .right = 160, .bottom = 84 };
    var theme = cfg.activeColors().*;
    try r.paintFrame(rect, &.{glyph}, &.{}, null, &cfg, &theme, .{}, false);
    const solid = try readWarpFrame(&r);
    defer std.testing.allocator.free(solid.pixels);
    theme.alpha = 0.5;
    try r.paintFrame(rect, &.{glyph}, &.{}, null, &cfg, &theme, .{}, false);
    const translucent = try readWarpFrame(&r);
    defer std.testing.allocator.free(translucent.pixels);
    var blue = glyph;
    blue.bg = .{ .b = 255 };
    try r.paintFrame(rect, &.{blue}, &.{ .background = blue.bg }, null, &cfg, &theme, .{}, false);
    const tinted = try readWarpFrame(&r);
    defer std.testing.allocator.free(tinted.pixels);
    const pixels = try std.testing.allocator.alloc(u32, @as(usize, r.metrics.width) * r.metrics.height);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 0xff0000ff);
    const layer = Terminal.Bitmap{ .x = 0, .y = 0, .image = .{ .width = r.metrics.width, .height = r.metrics.height, .drawn_height = r.metrics.height, .pixels = pixels } };
    try r.paintFrame(rect, &.{glyph}, &.{}, null, &cfg, &theme, .{ .images = &.{layer} }, false);
    const image = try readWarpFrame(&r);
    defer std.testing.allocator.free(image.pixels);
    var edges: usize = 0;
    for (0..r.metrics.height) |dy| {
        for (0..r.metrics.width) |dx| {
            const x = r.metrics.left + dx;
            const y = r.metrics.top + dy;
            const coverage = readFrameRgb(solid.pixels.ptr, solid.pitch, r.surface_format, x, y).r;
            if (coverage < 40 or coverage > 220) continue;
            edges += 1;
            const actual = readFrameRgb(translucent.pixels.ptr, translucent.pitch, r.surface_format, x, y);
            try std.testing.expectEqual(coverage, actual.r);
            const colored = readFrameRgb(tinted.pixels.ptr, tinted.pitch, r.surface_format, x, y);
            try std.testing.expectEqual(coverage, colored.r);
            const expected = GammaInk.interpolate(255, 0, 0.5 + 0.5 * GammaInk.linear(coverage));
            try std.testing.expectApproxEqAbs(expected, @as(f32, @floatFromInt(colored.b)), 1.5);
            const composite = readFrameRgb(image.pixels.ptr, image.pitch, r.surface_format, x, y);
            try std.testing.expectEqual(coverage, composite.r);
            try std.testing.expect(composite.b >= 254);
        }
    }
    try std.testing.expect(edges != 0);
}

test "offscreen Direct2D linear blending lightens glyph edges on both backgrounds" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole gamma readback"), c.WS_POPUP, 0, 0, 240, 96, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = Config{ .surface_bit_depth = .@"8-bit" };
    try cfg.set(arena.allocator(), "main", "font", .{ .str = "Consolas:pixelsize=32" });
    var r = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &cfg), &cfg);
    defer r.deinit();
    try r.createTarget(hwnd, 240, 96, c.D3D_DRIVER_TYPE_WARP);
    const white = grid.Rgb{ .r = 255, .g = 255, .b = 255 };
    const glyphs = [_]grid.Glyph{
        .{ .x = 0, .y = 0, .text = wide("A"), .fg = white, .bg = .{}, .bold = false, .italic = false, .strike = false },
        .{ .x = 2, .y = 0, .text = wide("A"), .fg = .{}, .bg = white, .bold = false, .italic = false, .strike = false },
    };
    try r.draw(hwnd, &glyphs, &.{}, null, &cfg, .{}, false);
    const base = try readWarpFrame(&r);
    defer std.testing.allocator.free(base.pixels);
    cfg.gamma_correct = true;
    try r.draw(hwnd, &glyphs, &.{}, null, &cfg, .{}, false);
    const linear = try readWarpFrame(&r);
    defer std.testing.allocator.free(linear.pixels);
    const m = r.metrics;
    for (glyphs) |glyph| {
        var before: usize = 0;
        var after: usize = 0;
        var edges: usize = 0;
        for (0..m.height) |row| for (0..m.width) |col| {
            const x = m.left + glyph.x * m.width + col;
            const y = m.top + row;
            const old = readFrameRgb(base.pixels.ptr, base.pitch, r.surface_format, x, y).g;
            const new = readFrameRgb(linear.pixels.ptr, linear.pitch, r.surface_format, x, y).g;
            if (old == 0 or old == 255) continue;
            before += old;
            after += new;
            edges += 1;
        };
        try std.testing.expect(edges > 0 and after > before);
    }
}

test "offscreen Direct2D font weight and system emoji fallback reach WARP pixels" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole font readback"), c.WS_POPUP, 0, 0, 240, 96, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = Config{ .surface_bit_depth = .@"8-bit" };
    try cfg.set(arena.allocator(), "main", "font", .{ .str = "Consolas:pixelsize=32:weight=regular, Segoe UI Emoji" });
    try cfg.set(arena.allocator(), "main", "font-bold", .{ .str = "Consolas:pixelsize=32:weight=bold" });
    var r = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &cfg), &cfg);
    defer r.deinit();
    r.metrics.left = 8;
    r.metrics.top = 8;
    const m = r.metrics;
    try std.testing.expect(m.left + 8 * m.width <= 240 and m.top + m.height <= 96);
    try r.createTarget(hwnd, 240, 96, c.D3D_DRIVER_TYPE_WARP);
    const letter = grid.Glyph{ .x = 0, .y = 0, .text = wide("H"), .fg = .{ .r = 255, .g = 255, .b = 255 }, .bg = .{}, .bold = false, .italic = false, .strike = false };
    var glyphs: [4]grid.Glyph = @splat(letter);
    for (&glyphs, 0..) |*g, i| {
        g.x = @intCast(i * 2);
        g.bold = i % 2 == 1;
        if (i >= 2) {
            g.columns = 2;
            g.text = wide("😀");
            g.blink = true;
            g.underline = .single;
            g.underline_color = .{ .g = 255 };
        }
    }
    try std.testing.expect(r.faceFor(glyphs[2].text, 0).color_layers);
    try std.testing.expect(!r.faceFor(glyphs[3].text, 1).color_layers);
    const emoji_face = r.faceFor(glyphs[2].text, 0);
    try std.testing.expect(!r.blinkColor(emoji_face, wide("A")));
    try std.testing.expect(!r.blinkColor(emoji_face, wide("©︎")));
    try std.testing.expect(r.blinkColor(emoji_face, wide("©️")));
    try std.testing.expect(!FontFamily.hasBase(&.{ 0, 1, 0, 0, 0 }, 0, 1, 1));
    try std.testing.expect(!FontFamily.hasBase(&.{}, 1, 0, 1));
    try std.testing.expect(r.partial_chain != null);
    var previous_coverage: ?u64 = null;
    for ([_]bool{ false, true }) |gamma| {
        cfg.gamma_correct = gamma;
        try r.draw(hwnd, &glyphs, &.{}, null, &cfg, .{}, false);
        try std.testing.expect(r.band == null);
        const frame = try readWarpFrame(&r);
        defer std.testing.allocator.free(frame.pixels);
        var coverage = [_]u64{ 0, 0 };
        var yellow = [_]usize{ 0, 0 };
        for (glyphs, 0..) |g, i| {
            for (0..m.height) |y| {
                for (0..m.width * g.columns) |x| {
                    const rgb = readFrameRgb(frame.pixels.ptr, frame.pitch, r.surface_format, m.left + g.x * m.width + x, m.top + y);
                    if (i < 2) {
                        coverage[i] += rgb.g;
                    } else if (rgb.r > 180 and rgb.g > 100 and rgb.b < 100) yellow[i - 2] += 1;
                }
            }
        }
        try std.testing.expect(coverage[0] > 0 and coverage[1] > coverage[0]);
        try std.testing.expect(yellow[0] >= 4 and yellow[1] >= 4);
        try r.draw(hwnd, &glyphs, &.{ .blink_dim = true }, null, &cfg, .{}, false);
        const dark = try readWarpFrame(&r);
        defer std.testing.allocator.free(dark.pixels);
        for (glyphs[2..]) |g| {
            var green: usize = 0;
            for (0..m.height) |y| {
                for (0..m.width * g.columns) |x| {
                    const rgb = readFrameRgb(dark.pixels.ptr, dark.pitch, r.surface_format, m.left + g.x * m.width + x, m.top + y);
                    try std.testing.expect(rgb.r == 0 and rgb.b == 0);
                    if (rgb.g > 0) green += 1;
                }
            }
            try std.testing.expect(green > 0);
        }
        if (previous_coverage) |previous| try std.testing.expect(coverage[0] != previous);
        previous_coverage = coverage[0];
        for ([_][]const u16{ wide("😀H"), wide("H😀") }, 0..) |text, order| {
            var mixed = letter;
            mixed.text = text;
            mixed.blink = true;
            mixed.forced = true;
            for ([_]u16{ 2, 5 }) |cols| {
                mixed.columns = cols;
                try r.draw(hwnd, &.{mixed}, &.{ .blink_dim = true }, null, &cfg, .{}, false);
                const off = try readWarpFrame(&r);
                defer std.testing.allocator.free(off.pixels);
                var ink: [2]u64 = .{ 0, 0 };
                const span = @min(cols * m.width, @as(u32, @intFromFloat(r.styledWidth(text, 65536, @floatFromInt(m.height), 0))));
                for (0..m.height) |y| {
                    for (0..cols * m.width) |x| {
                        const rgb = readFrameRgb(off.pixels.ptr, off.pitch, r.surface_format, m.left + x, m.top + y);
                        try std.testing.expect(!(rgb.r > 180 and rgb.g > 100 and rgb.b < 100));
                        ink[@intFromBool(x >= span / 2)] += rgb.g;
                    }
                }
                try std.testing.expect(ink[1 - order] > 0 and ink[order] == 0);
            }
        }
    }
    // Force a rejected mask, then retry the same cells after recovery.
    r.metrics.width = 600;
    r.metrics.height = 600;
    try std.testing.expectError(error.InvalidMaskSize, GammaInk.init(&r));
    try r.draw(hwnd, glyphs[0..1], &.{}, null, &cfg, .{}, false);
    try std.testing.expect(r.damage.state == null);
    r.metrics = m;
    try r.draw(hwnd, glyphs[0..1], &.{}, null, &cfg, .{}, false);
    try std.testing.expect(r.band == null and r.damage.state != null);
    const recovered = try readWarpFrame(&r);
    defer std.testing.allocator.free(recovered.pixels);
    var restored: u64 = 0;
    for (0..m.height) |y| {
        for (0..m.width) |x| restored += readFrameRgb(recovered.pixels.ptr, recovered.pitch, r.surface_format, m.left + x, m.top + y).g;
    }
    try std.testing.expectEqual(previous_coverage.?, restored);
}

test "offscreen Direct2D WARP swap chain depth and resize" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole depth test"), c.WS_POPUP, 0, 0, 160, 84, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    inline for (.{ .@"8-bit", .@"10-bit", .@"16-bit", .auto }, .{ c.DXGI_FORMAT_B8G8R8A8_UNORM, c.DXGI_FORMAT_R10G10B10A2_UNORM, c.DXGI_FORMAT_R16G16B16A16_FLOAT, c.DXGI_FORMAT_R16G16B16A16_FLOAT }) |depth, format| {
        const cfg = Config{ .surface_bit_depth = depth, .gamma_correct = true };
        var r = try Renderer.initConfigured(Metrics.scaled(96, .{}, cfg.font_px), &cfg);
        defer r.deinit();
        try std.testing.expectEqual(format, r.surface_format);
        try r.createTarget(hwnd, 160, 84, c.D3D_DRIVER_TYPE_WARP);
        try std.testing.expectEqual(format, r.surface_format);
        const actual = r.surface_format;
        r.discardSurface();
        try r.createTarget(hwnd, 180, 96, c.D3D_DRIVER_TYPE_WARP);
        var view = try grid.Grid.init();
        defer view.deinit();
        view.configured_bg = .{ .r = 37, .g = 109, .b = 237 };
        var term = try Terminal.init(12, 4);
        defer term.deinit();
        const m = r.metrics;
        try term.resize(12, 4, m.width, m.height);
        term.write("\x1b[3;2H\x1bP7q#1;2;100;0;0!8~#2;2;0;0;100!8~\x1b\\");
        term.write("\x1b]12;#ff00ff\x07\x1b[2 q\x1b[1;2H\x1b[38;2;255;255;255mH\x1b[1;5H😀\x1b[2;2H  \x1b[2;8H");
        try term.selectRange(.{ .start = .{ .x = 1, .y = 1 }, .end = .{ .x = 2, .y = 1 }, .rectangle = true });
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const images = try term.acquireBitmaps(arena.allocator(), m.height);
        defer Terminal.releaseBitmaps(images);
        try std.testing.expectEqual(1, images.len);
        try term.beginFrame(&view);
        view.selection_bg = .{ .g = 255 };
        const cells = try view.finish(arena.allocator());
        const cursor = try term.cursor();
        if (r.ten_bit.ctx != null) {
            try std.testing.expectError(error.InvalidDamage, r.ten_bit.convert(cfg.workers, .{ .top = -1, .bottom = 1 }));
            try std.testing.expectError(error.InvalidDamage, r.ten_bit.convert(cfg.workers, .{ .top = 1, .bottom = 1 }));
            try std.testing.expectError(error.InvalidDamage, r.ten_bit.convert(cfg.workers, .{ .top = 1, .bottom = 97 }));
        }
        for ([_]f32{ 1, 0.65 }) |alpha| {
            const row_bytes: usize = if (actual == c.DXGI_FORMAT_R16G16B16A16_FLOAT) 180 * 8 else 180 * 4;
            view.background_alpha = alpha;
            try std.testing.expect(c.SetWindowPos(hwnd, null, 0, 0, 180, 96, c.SWP_NOZORDER | c.SWP_NOACTIVATE) != 0);
            try std.testing.expect(r.partial_chain != null);
            try r.draw(hwnd, cells, &view, .{ .x = 1, .y = 0 }, &cfg, .{}, false);
            try r.draw(hwnd, cells, &view, cursor, &cfg, .{}, false);
            const changed = r.band orelse return error.ExpectedPartialFrame;
            try std.testing.expectEqual(m.top, changed.top);
            try std.testing.expectEqual(m.top + 2 * m.height, changed.bottom);
            const partial = try readWarpFrame(&r);
            defer std.testing.allocator.free(partial.pixels);
            try r.draw(hwnd, cells, &view, cursor, &cfg, .{}, false);
            try std.testing.expectEqual(0, r.band.?.bottom);
            const edited = try arena.allocator().alloc(grid.Glyph, cells.len + 1);
            @memcpy(edited[0..cells.len], cells);
            var letter = [1]u16{'A'};
            edited[cells.len] = .{ .x = 1, .y = 2, .text = &letter, .fg = .{ .r = 255 }, .bg = view.background, .strike = false, .bold = false, .italic = false };
            for ([_]u16{ 'A', 'B' }) |unit| {
                letter[0] = unit;
                try r.draw(hwnd, edited, &view, cursor, &cfg, .{}, false);
                try std.testing.expectEqual(m.top + 2 * m.height, r.band.?.top);
                try std.testing.expectEqual(m.top + 3 * m.height, r.band.?.bottom);
                const added = try readWarpFrame(&r);
                defer std.testing.allocator.free(added.pixels);
                var different = false;
                for (0..96) |y| {
                    const same = std.mem.eql(u8, added.pixels[y * added.pitch ..][0..row_bytes], partial.pixels[y * partial.pitch ..][0..row_bytes]);
                    if (!same) {
                        try std.testing.expect(y >= r.band.?.top and y < r.band.?.bottom);
                        different = true;
                    }
                }
                try std.testing.expect(different);
            }
            try r.draw(hwnd, cells, &view, cursor, &cfg, .{}, false);
            const removed = try readWarpFrame(&r);
            defer std.testing.allocator.free(removed.pixels);
            try r.draw(hwnd, cells, &view, cursor, &cfg, .{ .images = images }, false);
            try std.testing.expectEqual(m.top + 2 * m.height, r.band.?.top);
            const shown = try readWarpFrame(&r);
            defer std.testing.allocator.free(shown.pixels);
            const px = m.left + m.width + 2;
            const py = m.top + 2 * m.height + 2;
            try std.testing.expectEqual(grid.Rgb{ .r = 255 }, readFrameRgb(shown.pixels.ptr, shown.pitch, actual, px, py));
            try r.draw(hwnd, cells, &view, cursor, &cfg, .{ .images = images }, false);
            try std.testing.expectEqual(0, r.band.?.bottom);
            var moved = images[0];
            moved.y = 1;
            try r.draw(hwnd, cells, &view, cursor, &cfg, .{ .images = &.{moved} }, false);
            try std.testing.expectEqual(m.top + m.height, r.band.?.top);
            try std.testing.expectEqual(m.top + 3 * m.height, r.band.?.bottom);
            const shifted = try readWarpFrame(&r);
            defer std.testing.allocator.free(shifted.pixels);
            try std.testing.expectEqual(grid.Rgb{ .r = 255 }, readFrameRgb(shifted.pixels.ptr, shifted.pitch, actual, px, py - m.height));
            try std.testing.expectEqual(readFrameRgb(removed.pixels.ptr, removed.pitch, actual, px, py), readFrameRgb(shifted.pixels.ptr, shifted.pitch, actual, px, py));
            const stripe = 23 * @as(usize, m.height);
            const pixels = try arena.allocator().alloc(u32, stripe * 3);
            @memset(pixels[0..stripe], 0xffff0000);
            @memset(pixels[stripe..][0..stripe], 0xff00ff00);
            @memset(pixels[stripe * 2 ..], 0xff0000ff);
            var tall = Terminal.Bitmap{ .x = 1, .y = 0, .serial = 1001, .pitch = 23, .image = .{
                .width = 16,
                .height = 3 * m.height,
                .drawn_height = 3 * m.height,
                .pixels = pixels,
            } };
            try r.draw(hwnd, cells, &view, cursor, &cfg, .{ .images = &.{tall} }, false);
            const before = try readWarpFrame(&r);
            defer std.testing.allocator.free(before.pixels);
            try r.draw(hwnd, cells, &view, null, &cfg, .{ .images = &.{tall} }, false);
            try std.testing.expectEqual(m.top + m.height, r.band.?.top);
            try std.testing.expectEqual(m.top + 2 * m.height, r.band.?.bottom);
            const middle = try readWarpFrame(&r);
            defer std.testing.allocator.free(middle.pixels);
            try std.testing.expectEqual(grid.Rgb{ .g = 255 }, readFrameRgb(middle.pixels.ptr, middle.pitch, actual, px, py - m.height));
            for (0..96) |y| {
                if (y >= r.band.?.top and y < r.band.?.bottom) continue;
                try std.testing.expectEqualSlices(u8, before.pixels[y * before.pitch ..][0..row_bytes], middle.pixels[y * middle.pitch ..][0..row_bytes]);
            }
            @memset(pixels[stripe..][0..stripe], 0);
            tall.serial += 1;
            try r.draw(hwnd, cells, &view, null, &cfg, .{ .images = &.{tall} }, false);
            const erased = try readWarpFrame(&r);
            defer std.testing.allocator.free(erased.pixels);
            try std.testing.expectEqual(view.selection_bg, readFrameRgb(erased.pixels.ptr, erased.pitch, actual, px, py - m.height));
            try r.draw(hwnd, cells, &view, cursor, &cfg, .{}, false);
            const cleared = try readWarpFrame(&r);
            defer std.testing.allocator.free(cleared.pixels);
            for (0..96) |y| try std.testing.expectEqualSlices(u8, removed.pixels[y * removed.pitch ..][0..row_bytes], cleared.pixels[y * cleared.pitch ..][0..row_bytes]);
            for (0..96) |y| try std.testing.expectEqualSlices(u8, removed.pixels[y * removed.pitch ..][0..row_bytes], partial.pixels[y * partial.pitch ..][0..row_bytes]);
            var force = cfg;
            force.damage_whole_window = true;
            try r.draw(hwnd, cells, &view, cursor, &force, .{}, false);
            try std.testing.expect(r.band == null and r.damage.state == null);
            const whole = try readWarpFrame(&r);
            defer std.testing.allocator.free(whole.pixels);
            for (0..96) |y| try std.testing.expectEqualSlices(u8, whole.pixels[y * whole.pitch ..][0..row_bytes], partial.pixels[y * partial.pitch ..][0..row_bytes]);
            if (alpha < 1) {
                try r.draw(hwnd, cells, &view, cursor, &cfg, .{}, false);
                view.background_alpha = 0.3;
                try r.draw(hwnd, cells, &view, cursor, &cfg, .{}, false);
                try std.testing.expect(r.band == null);
                const faded = try readWarpFrame(&r);
                defer std.testing.allocator.free(faded.pixels);
                try std.testing.expect(!std.mem.eql(u8, faded.pixels[0..4], whole.pixels[0..4]));
                var all = cfg;
                all.dark.alpha_mode = .all;
                all.light.alpha_mode = .all;
                try r.draw(hwnd, cells, &view, cursor, &all, .{}, false);
                try std.testing.expect(r.band == null);
                const selected = try readWarpFrame(&r);
                defer std.testing.allocator.free(selected.pixels);
                const x = (m.left + m.width + 1) * (row_bytes / 180);
                const y = m.top + m.height + 1;
                const size = row_bytes / 180;
                try std.testing.expect(!std.mem.eql(u8, faded.pixels[y * faded.pitch + x ..][0..size], selected.pixels[y * selected.pitch + x ..][0..size]));
            }
        }
        view.background_alpha = null;
        view.cursor_style = .beam;
        var dynamic = cfg;
        var runtime = Config.Runtime{};
        defer runtime.deinit();
        dynamic.context = try runtime.evaluate(std.testing.io, arena.allocator(), &dynamic,
            \\termole.set("cursor.beam-thickness", "1px");
            \\termole.on("ready", () => termole.set("cursor.beam-thickness", "4px"));
            \\termole.on("focus", () => termole.set("main.title", "native title only"));
            \\termole.on("blur", () => {
            \\    termole.set("cursor.beam-thickness", "1px");
            \\    termole.set("cursor.beam-thickness", "-1px");
            \\});
        , "damage.js");
        defer dynamic.context.deinit();
        try r.draw(hwnd, cells, &view, cursor, &dynamic, .{}, false);
        const thin = try readWarpFrame(&r);
        defer std.testing.allocator.free(thin.pixels);
        const beam_x = m.left + 7 * m.width + 2;
        const beam_y = m.top + m.height + 1;
        try std.testing.expectEqual(view.background, readFrameRgb(thin.pixels.ptr, thin.pitch, actual, beam_x, beam_y));
        try dynamic.context.emit(.{ .kind = .ready });
        dynamic = (try dynamic.callbackUpdate(std.testing.io, arena.allocator())).settings;
        try r.draw(hwnd, cells, &view, cursor, &dynamic, .{}, false);
        const thick = try readWarpFrame(&r);
        defer std.testing.allocator.free(thick.pixels);
        try std.testing.expectEqual(grid.Rgb{ .r = 255, .b = 255 }, readFrameRgb(thick.pixels.ptr, thick.pitch, actual, beam_x, beam_y));
        try dynamic.context.emit(.{ .kind = .blur });
        try std.testing.expectError(error.ScriptEvaluation, dynamic.callbackUpdate(std.testing.io, arena.allocator()));
        try std.testing.expectEqual(4, dynamic.beam_thickness.size);
        try dynamic.context.emit(.{ .kind = .focus });
        dynamic = (try dynamic.callbackUpdate(std.testing.io, arena.allocator())).settings;
        try std.testing.expectEqualSlices(u16, wide("native title only"), dynamic.title.?);
        try r.draw(hwnd, cells, &view, cursor, &dynamic, .{}, false);
        try std.testing.expectEqual(0, r.band.?.bottom);
        view.cursor_style = .block;
        try r.draw(hwnd, cells, &view, cursor, &cfg, .{}, false);
        try r.paintFrame(.{ .right = 180, .bottom = 96 }, cells, &view, cursor, &cfg, cfg.activeColors(), .{ .images = images }, false);
        if (actual == c.DXGI_FORMAT_R10G10B10A2_UNORM) {
            var translucent = cfg.activeColors().*;
            translucent.alpha = 2.0 / 3.0;
            try r.paintFrame(.{ .right = 180, .bottom = 96 }, cells, &view, cursor, &cfg, &translucent, .{ .images = images }, false);
        }
        var desc: c.DXGI_SWAP_CHAIN_DESC = undefined;
        try std.testing.expect(r.chain.*.lpVtbl.*.GetDesc.?(r.chain, &desc) >= 0);
        try std.testing.expectEqual(actual, desc.BufferDesc.Format);
        try std.testing.expectEqual(180, desc.BufferDesc.Width);
        const frame = try readWarpFrame(&r);
        defer std.testing.allocator.free(frame.pixels);
        const bytes = frame.pixels.ptr;
        const mapped = .{ .RowPitch = frame.pitch };
        const sx = m.left + m.width;
        const sy = m.top + 2 * m.height;
        try std.testing.expectEqual(view.selection_bg, readFrameRgb(bytes, mapped.RowPitch, actual, sx + 1, m.top + m.height + 1));
        try std.testing.expectEqual(grid.Rgb{ .r = 255, .b = 255 }, readFrameRgb(bytes, mapped.RowPitch, actual, m.left + 7 * m.width + 1, m.top + m.height + 1));
        try std.testing.expectEqual(grid.Rgb{ .r = 255 }, readFrameRgb(bytes, mapped.RowPitch, actual, sx + 2, sy + 2));
        try std.testing.expectEqual(grid.Rgb{ .b = 255 }, readFrameRgb(bytes, mapped.RowPitch, actual, sx + 10, sy + 2));
        var white: usize = 0;
        var yellow: usize = 0;
        for (0..m.height) |y| {
            for (0..m.width) |x| {
                const p = readFrameRgb(bytes, mapped.RowPitch, actual, sx + x, m.top + y);
                if (p.r > 180 and p.g > 180 and p.b > 180) white += 1;
            }
            for (0..2 * m.width) |x| {
                const p = readFrameRgb(bytes, mapped.RowPitch, actual, m.left + 4 * m.width + x, m.top + y);
                if (p.r > 180 and p.g > 100 and p.b < 100) yellow += 1;
            }
        }
        try std.testing.expect(white >= 4);
        try std.testing.expect(yellow >= 4);
        switch (actual) {
            c.DXGI_FORMAT_B8G8R8A8_UNORM => try std.testing.expectEqualSlices(u8, &.{ 237, 109, 37, 255 }, bytes[0..4]),
            c.DXGI_FORMAT_R16G16B16A16_FLOAT => {
                for ([_]u8{ 37, 109, 237, 255 }, 0..) |component, i| {
                    const sample: f16 = @bitCast(std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little));
                    try std.testing.expectApproxEqAbs(GammaInk.linear(component), @as(f32, sample), 0.0005);
                }
            },
            c.DXGI_FORMAT_R10G10B10A2_UNORM => {
                const pixel = std.mem.readInt(u32, bytes[0..4], .little);
                try std.testing.expectEqual(2, pixel >> 30);
                try std.testing.expectEqual(pixel, std.mem.readInt(u32, bytes[95 * mapped.RowPitch + 179 * 4 ..][0..4], .little));
                for ([_]f32{ 37, 109, 237 }, 0..) |component, i| {
                    const sample: f32 = @floatFromInt((pixel >> @intCast(i * 10)) & 1023);
                    try std.testing.expectApproxEqAbs(component / 255 * (2.0 / 3.0), sample / 1023, 0.001);
                }
            },
            else => unreachable,
        }
    }
}

test "offscreen Direct2D retained buffers do not downgrade high precision on resize" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole resize precision"), c.WS_POPUP, 0, 0, 160, 84, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    for ([_]Config{ .{ .surface_bit_depth = .@"10-bit" }, .{ .surface_bit_depth = .@"16-bit" } }) |cfg| {
        var r = try Renderer.initConfigured(Metrics.scaled(96, .{}, cfg.font_px), &cfg);
        defer r.deinit();
        const format = r.surface_format;
        try r.createTarget(hwnd, 160, 84, c.D3D_DRIVER_TYPE_WARP);
        var held: [*c]c.IDXGISurface = null;
        try std.testing.expect(r.chain.*.lpVtbl.*.GetBuffer.?(r.chain, 0, &c.IID_IDXGISurface, @ptrCast(&held)) >= 0);
        defer release(held);
        r.discardSurface();
        try r.createTarget(hwnd, 180, 96, c.D3D_DRIVER_TYPE_WARP);
        try std.testing.expectEqual(format, r.surface_format);
        const view = grid.Grid{ .background = .{ .r = 37, .g = 109, .b = 237 } };
        try r.paintFrame(.{ .right = 180, .bottom = 96 }, &.{}, &view, null, &cfg, cfg.activeColors(), .{}, false);
        const frame = try readWarpFrame(&r);
        defer std.testing.allocator.free(frame.pixels);
        try std.testing.expectEqual(view.background, readFrameRgb(frame.pixels.ptr, frame.pitch, format, 179, 95));
    }
}

test "offscreen Direct2D forced DXGI resize failure releases damage state and survives software resizes" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole fallback test"), c.WS_POPUP, 0, 0, 160, 84, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var cfg = Config{ .surface_bit_depth = .@"8-bit", .damage_whole_window = false };
    var r = try Renderer.initConfigured(Metrics.scaled(96, .{}, cfg.font_px), &cfg);
    defer r.deinit();
    var view = grid.Grid{ .columns = 12, .background = .{ .r = 16, .g = 32, .b = 64 } };
    var letter = [1]u16{'A'};
    const cells = [_]grid.Glyph{.{ .x = 1, .y = 1, .text = &letter, .fg = .{ .r = 255 }, .bg = view.background, .strike = false, .bold = false, .italic = false }};
    try r.createChain(hwnd, 160, 84, c.D3D_DRIVER_TYPE_WARP);
    try r.draw(hwnd, &cells, &view, null, &cfg, .{}, false);
    const frame = try readWarpFrame(&r);
    defer std.testing.allocator.free(frame.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 64, 32, 16 }, frame.pixels[0..3]);
    try std.testing.expect(r.partial_chain != null and r.damage.state != null);
    {
        // A live reference makes ResizeBuffers fail even on a hidden HWND.
        var held: [*c]c.IDXGISurface = null;
        try std.testing.expect(r.chain.*.lpVtbl.*.GetBuffer.?(r.chain, 0, &c.IID_IDXGISurface, @ptrCast(&held)) >= 0);
        defer release(held);
        r.discardSurface();
        try std.testing.expect(c.SetWindowPos(hwnd, null, 0, 0, 240, 126, c.SWP_NOZORDER | c.SWP_NOACTIVATE) != 0);
        try r.paint(hwnd, &cells, &view, null, &cfg, .{}, false);
        try std.testing.expect(r.software and r.chain == null and r.partial_chain == null);
        try std.testing.expect(r.damage.state == null and r.band == null and r.ten_bit.ctx == null);
    }
    for ([_]u16{ 180, 320, 160 }, [_]f32{ 0.5, 1, 1 }) |width, alpha| {
        r.discardSurface();
        try std.testing.expect(r.brush == null and r.target == null);
        try std.testing.expect(c.SetWindowPos(hwnd, null, 0, 0, width, 96, c.SWP_NOZORDER | c.SWP_NOACTIVATE) != 0);
        view.background_alpha = alpha;
        try r.paint(hwnd, &cells, &view, null, &cfg, .{}, false);
        try std.testing.expect(r.software and r.target != null and r.brush != null);
        try std.testing.expect(r.transparent == (alpha < 1));
        const target = r.target;
        try r.paint(hwnd, &cells, &view, null, &cfg, .{}, true);
        try std.testing.expect(r.target == target and r.chain == null);
    }
}

test "DXGI presentation and resize recover through a software target" {
    try exercisePresentationRecovery(c.D3D_DRIVER_TYPE_WARP);
}

test "hardware DXGI resize failure retains window pixels through software recovery" {
    exercisePresentationRecovery(c.D3D_DRIVER_TYPE_HARDWARE) catch |err| switch (err) {
        error.CreateSwapChain => return error.SkipZigTest,
        else => return err,
    };
}

fn exercisePresentationRecovery(driver: c.D3D_DRIVER_TYPE) !void {
    try @import("desktop_state").requireVisible();
    const previous = c.SetThreadDpiAwarenessContext(c.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.DpiAwareness;
    defer _ = c.SetThreadDpiAwarenessContext(previous);
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole renderer test"), c.WS_POPUP, 0, 0, 160, 84, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    _ = c.ShowWindow(hwnd, c.SW_SHOWNOACTIVATE);
    const cfg = Config{ .dark = .{ .flash_alpha = 1, .flash = .{ .r = 64, .g = 80, .b = 32 } } };
    var renderer = try Renderer.init(Metrics.scaled(96, .{}, cfg.font_px), cfg.family);
    defer renderer.deinit();
    const view = grid.Grid{ .background = .{ .r = 16, .g = 32, .b = 64 } };
    try renderer.createChain(hwnd, 160, 84, driver);
    const chain = renderer.chain;
    try renderer.draw(hwnd, &.{}, &view, null, &cfg, .{}, false);
    try expectFrame(hwnd, 0x402010);
    try expectOverlayColors(&renderer, hwnd);
    renderer.discardSurface();
    if (c.SetWindowPos(hwnd, null, 0, 0, 240, 126, c.SWP_NOZORDER | c.SWP_NOACTIVATE) == 0) return error.WindowGeometry;
    try renderer.draw(hwnd, &.{}, &view, null, &cfg, .{}, true);
    try expectFrame(hwnd, 0x205040);
    try std.testing.expect(renderer.chain == chain and !renderer.software);
    var desc: c.DXGI_SWAP_CHAIN_DESC = undefined;
    try std.testing.expect(chain.*.lpVtbl.*.GetDesc.?(chain, &desc) >= 0);
    try std.testing.expectEqual(@as(u32, 240), desc.BufferDesc.Width);
    // Holding a buffer reference deliberately makes ResizeBuffers fail.
    var held: [*c]c.IDXGISurface = null;
    try std.testing.expect(chain.*.lpVtbl.*.GetBuffer.?(chain, 0, &c.IID_IDXGISurface, @ptrCast(&held)) >= 0);
    defer release(held);
    renderer.discardSurface();
    try renderer.paint(hwnd, &.{}, &view, null, &cfg, .{}, false);
    try std.testing.expect(renderer.software and renderer.chain == null and renderer.target != null);
    try expectFrame(hwnd, 0x402010);
    try expectOverlayColors(&renderer, hwnd);
    try renderer.paint(hwnd, &.{}, &view, null, &cfg, .{}, true);
    try expectFrame(hwnd, 0x205040);
    const translucent = Config{ .dark = .{ .alpha = 0.5 } };
    try renderer.paint(hwnd, &.{}, &view, null, &translucent, .{}, false);
    try expectFrame(hwnd, 0x201008);
    try renderer.paint(hwnd, &.{}, &view, null, &cfg, .{}, false);
    try expectFrame(hwnd, 0x402010);
}

const Links = struct {
    const Item = struct {
        x: u16,
        y: u16,
        uri: []const u8,
        label: []const u16 = &.{},
        detail: []const u16 = &.{},
        end: ?Terminal.Cell = null,
        fn before(_: void, lhs: Item, rhs: Item) bool {
            return lhs.y < rhs.y or (lhs.y == rhs.y and lhs.x < rhs.x);
        }
    };
    const Action = enum { launch, copy, persistent };
    show_uri: bool = false,
    launcher: ?[]const u8 = null,
    alphabet: []const u16 = undefined,
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(allocator),
    action: Action,
    cells: []const grid.Glyph = &.{},
    items: std.ArrayList(Item) = .empty,
    prefix: [32]u16 = undefined,
    used: usize = 0,

    fn matches(self: *Links, terminal: Terminal, cells: []grid.Glyph, pattern: [:0]const u8, urls: bool) !void {
        const a = self.arena.allocator();
        var engine = try Regex.Engine.init(pattern);
        defer engine.deinit();
        var subject: std.ArrayList(u16) = .empty;
        var map: std.ArrayList(usize) = .empty;
        var i: usize = 0;
        while (i < cells.len) {
            subject.clearRetainingCapacity();
            map.clearRetainingCapacity();
            var y = cells[i].y;
            var x: usize = 0;
            while (i < cells.len) : (i += 1) {
                const cell = cells[i];
                if (cell.y != y) {
                    if (cell.y != y + 1 or !try terminal.wraps(y)) break;
                    y = cell.y;
                    x = 0;
                }
                if (cell.text.len == 0) continue;
                const spaces = cell.x -| x;
                try subject.appendNTimes(a, ' ', spaces);
                try subject.appendSlice(a, cell.text);
                try map.appendNTimes(a, i, spaces + cell.text.len);
                x = @as(usize, cell.x) + cell.columns;
            }
            var cursor: usize = 0;
            hits: while (try engine.next(subject.items, &cursor)) |hit| {
                const left = map.items[hit.start];
                const right = map.items[hit.end - 1];
                if (urls) for (cells[left .. right + 1]) |glyph| {
                    if (glyph.linked) continue :hits;
                };
                const captured = try std.unicode.utf16LeToUtf8Alloc(a, subject.items[hit.start..hit.end]);
                if (urls and self.action != .copy and !Terminal.isWebLink(captured)) continue;
                for (cells[left .. right + 1]) |*glyph| glyph.detected_url = true;
                var end = Terminal.Cell{ .x = cells[right].x, .y = cells[right].y };
                end.x +|= cells[right].columns -| 1;
                try self.items.append(a, .{ .x = cells[left].x, .y = cells[left].y, .uri = captured, .end = end });
            }
        }
    }

    fn collect(self: *Links, terminal: Terminal, view: *grid.Grid, cfg: *const Config, rule: ?Regex.Rule) !void {
        const a = self.arena.allocator();
        const letters = cfg.url_letters;
        self.alphabet = try a.dupe(u16, letters);
        try terminal.beginFrame(view);
        const cells = try view.finish(a);
        self.cells = cells;
        if (rule) |r| {
            if (self.action == .launch) self.launcher = try a.dupe(u8, r.launch orelse return error.InvalidCommand);
            try self.matches(terminal, cells, r.pattern orelse return error.MissingRegex, false);
        } else {
            if (cfg.url_regex) |pattern| try self.matches(terminal, cells, pattern, true);
            var previous: ?Item = null;

            var seen_links: std.StringHashMapUnmanaged(void) = .empty;
            defer seen_links.deinit(allocator);
            var line: ?Terminal.LinkLine = null;
            var skip: usize = 0;
            for (self.cells, 0..) |cell, i| {
                if (!cell.linked) {
                    previous = null;
                    if (cfg.url_regex != null) continue;
                    if (cell.text.len == 0 or !Terminal.linkInitial(cell.text[0])) continue;
                    if (line == null or cell.y > line.?.last) {
                        line = try terminal.linkLine(a, cell.y);
                        skip = 0;
                    }
                    const start = line.?.offset(.{ .x = cell.x, .y = cell.y });
                    if (start < skip) continue;
                    const plain = line.?.startingAt(start) orelse continue;
                    skip = start + plain.len;
                    if (self.action != .copy and !Terminal.isWebLink(plain)) continue;
                    for (cells[i..]) |*glyph| {
                        if (glyph.y > line.?.last or line.?.offset(.{ .x = glyph.x, .y = glyph.y }) >= skip) break;
                        if (!glyph.linked) glyph.detected_url = true;
                    }
                    try self.items.append(a, .{ .x = cell.x, .y = cell.y, .uri = plain });
                    continue;
                }
                const uri = try terminal.explicitLinkAt(a, .{ .x = cell.x, .y = cell.y }) orelse {
                    previous = null;
                    continue;
                };
                if (self.action != .copy and !Terminal.isWebLink(uri)) {
                    previous = null;
                    a.free(uri);
                    continue;
                }
                const item = Item{ .x = cell.x, .y = cell.y, .uri = uri };
                if (try terminal.linkIdAt(.{ .x = cell.x, .y = cell.y })) |id| {
                    previous = null;
                    // URIs contain no NUL. An id may be reused for a new
                    // destination, which must keep its own selectable label.
                    const key = try std.mem.concat(a, u8, &.{ uri, "\x00", id });
                    if ((try seen_links.getOrPut(allocator, key)).found_existing) {
                        a.free(key);
                        a.free(uri);
                        continue;
                    }
                    try self.items.append(a, item);
                    continue;
                }
                if (previous) |prev| {
                    if (i > 0 and std.mem.eql(u8, prev.uri, uri) and try terminal.followsGlyph(cells[i - 1], cell)) {
                        a.free(uri);
                        continue;
                    }
                }
                try self.items.append(a, item);
                previous = item;
            }
            if (cfg.url_regex != null) std.mem.sort(Item, self.items.items, {}, Item.before);
        }
        try self.assignLabels();
    }

    fn assignLabels(self: *Links) !void {
        const count = self.items.items.len;
        if (count == 0) return;
        const a = self.arena.allocator();
        const base = self.alphabet.len;
        var labels: std.StringHashMapUnmanaged([]const u16) = .empty;
        defer labels.deinit(allocator);
        for (self.items.items) |item| try labels.put(allocator, item.uri, &.{});
        // Number the prefix tree breadth-first with the root at zero.
        // Expanding a leaf adds base - 1 choices. The first unexpanded
        // nodes are prefix-free and need at most two adjacent key lengths.
        var node = @max(1, try std.math.divCeil(usize, labels.count() - 1, base - 1));
        var i = count;
        while (i > 0) {
            i -= 1;
            const item = &self.items.items[i];
            const entry = labels.getPtr(item.uri).?;
            if (entry.len == 0) {
                var buf: @TypeOf(self.prefix) = undefined;
                var start = buf.len;
                var n = node;
                while (n != 0) {
                    if (start == 0) return error.TooManyLabels;
                    start -= 1;
                    buf[start] = self.alphabet[(n - 1) % base];
                    n = (n - 1) / base;
                }
                entry.* = try a.dupe(u16, buf[start..]);
                node += 1;
            }
            item.label = entry.*;
        }
    }

    fn toggleUri(self: *Links) !void {
        if (!self.show_uri) for (self.items.items) |*item| {
            if (item.detail.len != 0) continue;
            const units = std.unicode.calcUtf16LeLen(item.uri) catch {
                item.detail = item.label;
                continue;
            };
            const n = item.label.len;
            const detail = try self.arena.allocator().alloc(u16, n + 1 + units);
            @memcpy(detail[0..n], item.label);
            detail[n] = ' ';
            _ = try std.unicode.utf8ToUtf16Le(detail[n + 1 ..], item.uri);
            item.detail = detail;
        };
        self.show_uri = !self.show_uri;
    }
};

var server_runtime: Config.Runtime = .{};

const SearchOp = @import("bindings.zig").Search.Op;
const Query = struct {
    const limit = 4096;
    const BreakIterator = opaque {};
    extern fn ubrk_open(kind: i32, locale: [*:0]const u8, text: [*]const u16, len: i32, status: *i32) ?*BreakIterator;
    extern fn ubrk_next(it: *BreakIterator) i32;
    extern fn ubrk_close(it: *BreakIterator) void;

    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    joined: std.StaticBitSet(limit) = .empty,

    // ICU indexes UTF-16, while the search engine and cursor use UTF-8 bytes.
    // Mark only interior scalar starts so allocation failure leaves scalar editing.
    fn resegment(self: *Query) void {
        self.joined = .empty;
        const bytes = self.text.items;
        for (bytes) |b| {
            if (!std.ascii.isAscii(b) or b == '\r') break;
        } else return;
        var buf: [limit]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(&buf, bytes) catch unreachable;
        var status: i32 = 0;
        const it = ubrk_open(0, "", &buf, @intCast(len), &status) orelse return;
        defer ubrk_close(it);
        if (status > 0) return;
        var next = ubrk_next(it);
        var offset: i32 = 0;
        var pos: usize = 0;
        while (pos < bytes.len) {
            if (offset == next) {
                next = ubrk_next(it);
            } else if (pos != 0 and offset < next) self.joined.set(pos);
            const n = std.unicode.utf8ByteSequenceLength(bytes[pos]) catch unreachable;
            offset += if (n == 4) @as(i32, 2) else 1;
            pos += n;
        }
        if (self.cursor < bytes.len and self.joined.isSet(self.cursor)) self.cursor = self.step(self.cursor, true);
    }

    fn singleLine(bytes: []u8) []const u8 {
        var n: usize = 0;
        for (bytes, 0..) |b, i| {
            if (b == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
            bytes[n] = if (b < 32 or b == 127) ' ' else b;
            n += 1;
        }
        return bytes[0..n];
    }

    fn insert(self: *Query, bytes: []const u8) !bool {
        if (bytes.len > limit - self.text.items.len or !std.unicode.utf8ValidateSlice(bytes)) return false;
        try self.text.insertSlice(allocator, self.cursor, bytes);
        self.cursor += bytes.len;
        self.resegment();
        return true;
    }

    fn step(self: *const Query, at: usize, forward: bool) usize {
        const s = self.text.items;
        var pos = at;
        if (forward) {
            if (pos < s.len) pos += 1;
            while (pos < s.len and (s[pos] & 0xc0 == 0x80 or self.joined.isSet(pos))) pos += 1;
        } else {
            pos -|= 1;
            while (pos > 0 and (s[pos] & 0xc0 == 0x80 or self.joined.isSet(pos))) pos -= 1;
        }
        return pos;
    }

    fn word(self: *const Query, forward: bool) usize {
        var pos = self.cursor;
        for ([_]bool{ !forward, forward }) |space| {
            while (true) {
                const next = self.step(pos, forward);
                if (pos == next) return pos;
                const bytes = self.text.items[@min(pos, next)..@max(pos, next)];
                const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch unreachable;
                const cp = std.unicode.utf8Decode(bytes[0..len]) catch unreachable;
                if ((std.mem.indexOfScalar(u32, &Terminal.whitespace, cp) != null) != space) break;
                pos = next;
            }
        }
        return pos;
    }

    fn edit(self: *Query, op: SearchOp) bool {
        const to = switch (op) {
            .@"cursor-left", .@"delete-prev" => self.step(self.cursor, false),
            .@"cursor-right", .@"delete-next" => self.step(self.cursor, true),
            .@"cursor-left-word", .@"delete-prev-word" => self.word(false),
            .@"cursor-right-word", .@"delete-next-word" => self.word(true),
            .@"cursor-home", .@"delete-to-start" => 0,
            .@"cursor-end", .@"delete-to-end" => self.text.items.len,
            else => unreachable,
        };
        if (to == self.cursor) return false;
        switch (op) {
            .@"delete-prev", .@"delete-next", .@"delete-prev-word", .@"delete-next-word", .@"delete-to-start", .@"delete-to-end" => {
                const first = @min(self.cursor, to);
                self.text.replaceRangeAssumeCapacity(first, @max(self.cursor, to) - first, "");
                self.cursor = first;
                self.resegment();
                return true;
            },
            else => {
                self.cursor = to;
                return false;
            },
        }
    }
};

test "search editing moves and deletes whole extended grapheme clusters" {
    var q: Query = .{};
    defer q.text.deinit(allocator);
    try std.testing.expect(try q.insert("e\u{301} 👩🏽‍💻🇨🇳❤️"));
    _ = q.edit(.@"cursor-left");
    try std.testing.expectEqual("e\u{301} 👩🏽‍💻🇨🇳".len, q.cursor);
    try std.testing.expect(q.edit(.@"delete-prev"));
    try std.testing.expect(q.edit(.@"delete-next"));
    try std.testing.expectEqualStrings("e\u{301} 👩🏽‍💻", q.text.items);
    try std.testing.expect(q.edit(.@"delete-prev-word"));
    try std.testing.expectEqualStrings("e\u{301} ", q.text.items);
    _ = q.edit(.@"cursor-home");
    try std.testing.expect(q.edit(.@"delete-next"));
    try std.testing.expect(try q.insert("👩💻"));
    _ = q.edit(.@"cursor-left");
    try std.testing.expect(try q.insert("\u{200d}"));
    try std.testing.expectEqual("👩‍💻".len, q.cursor);
    try std.testing.expect(q.edit(.@"delete-prev"));
    try std.testing.expectEqualStrings(" ", q.text.items);
    try std.testing.expect(try q.insert("🇨x🇳"));
    _ = q.edit(.@"cursor-left");
    try std.testing.expect(q.edit(.@"delete-prev"));
    try std.testing.expectEqual("🇨🇳".len, q.cursor);
    try std.testing.expect(q.edit(.@"delete-prev"));
    try std.testing.expectEqualStrings(" ", q.text.items);
}

test "search editing counts normalized paste bytes and preserves deliberate spaces" {
    var q: Query = .{};
    defer q.text.deinit(allocator);
    var mixed = "a  \r\n\r\n中\tb".*;
    try std.testing.expectEqualStrings("a    中 b", Query.singleLine(&mixed));
    const fill: [Query.limit - 1]u8 = @splat('a');
    try std.testing.expect(try q.insert(&fill));
    var newline = "\r\n".*;
    try std.testing.expect(try q.insert(Query.singleLine(&newline)));
    try std.testing.expectEqual(Query.limit, q.cursor);
    try std.testing.expect(!try q.insert("x"));
}

test "search editing respects Unicode scalar boundaries, whitespace and capacity" {
    var q: Query = .{};
    defer q.text.deinit(allocator);
    try std.testing.expect(try q.insert("中文　😍x"));
    _ = q.edit(.@"cursor-left-word");
    try std.testing.expectEqual("中文　".len, q.cursor);
    try std.testing.expect(q.edit(.@"delete-next"));
    try std.testing.expect(try q.insert("😃"));
    _ = q.edit(.@"cursor-left");
    try std.testing.expect(q.edit(.@"delete-prev-word"));
    try std.testing.expectEqualStrings("😃x", q.text.items);
    _ = q.edit(.@"cursor-right");
    try std.testing.expect(q.edit(.@"delete-to-end"));
    try std.testing.expectEqualStrings("😃", q.text.items);
    try std.testing.expect(q.edit(.@"delete-to-start"));
    try std.testing.expect(!q.edit(.@"delete-prev"));
    const fill: [4095]u8 = @splat('a');
    try std.testing.expect(try q.insert(&fill));
    try std.testing.expect(!try q.insert("中"));
    try std.testing.expect(try q.insert("b"));
    try std.testing.expectEqual(4096, q.cursor);
}

const UnicodeInput = struct {
    value: u24 = 0,
    count: u8 = 0,

    fn box(self: UnicodeInput, label: *[9]u16) SearchBox {
        label[0..2].* = .{ 'U', '+' };
        var remaining = self.value;
        for (0..self.count) |i| {
            label[1 + self.count - i] = "0123456789ABCDEF"[remaining & 15];
            remaining >>= 4;
        }
        const caret = 2 + self.count;
        label[caret] = '│';
        return .{ .text = label[0 .. caret + 1], .caret = caret, .matched = self.value <= 0x10ffff and (self.value < 0xd800 or self.value > 0xdfff) };
    }

    // null keeps editing. An empty slice exits without sending anything.
    fn press(self: *UnicodeInput, key: u8, ctrl: bool, buf: *[4]u8) ?[]const u8 {
        if (ctrl and (key == 'C' or key == 'D' or key == 'G')) return "";
        switch (key) {
            c.VK_ESCAPE, 'Q' => return "",
            c.VK_RETURN, c.VK_SPACE => {
                if (self.count == 0 or self.value > 0x10ffff) return "";
                const len = std.unicode.utf8Encode(@intCast(self.value), buf) catch return "";
                return buf[0..len];
            },
            c.VK_BACK => {
                self.count -|= 1;
                self.value >>= 4;
            },
            else => {
                if (self.count == 6) return null;
                const digit = switch (key) {
                    '0'...'9' => key - '0',
                    'A'...'F' => key - 'A' + 10,
                    c.VK_NUMPAD0...c.VK_NUMPAD9 => key - @as(u8, c.VK_NUMPAD0),
                    else => return null,
                };
                self.value = (self.value << 4) | digit;
                self.count += 1;
            },
        }
        return null;
    }
};

test "Unicode entry edits six hex digits, rejects non-scalars and cancels" {
    var buf: [4]u8 = undefined;
    for ([_][]const u8{ "01F60D0", "4E0F\x088", "D800", "110000", "", "0000" }, [_][]const u8{ "😍", "丈", "", "", "", "\x00" }) |keys, expected| {
        var mode: UnicodeInput = .{};
        for (keys) |key| try std.testing.expect(mode.press(key, false, &buf) == null);
        try std.testing.expectEqualStrings(expected, mode.press(c.VK_RETURN, false, &buf).?);
    }
    var mode: UnicodeInput = .{};
    try std.testing.expect(mode.press(c.VK_NUMPAD6, false, &buf) == null);
    try std.testing.expect(mode.press('1', false, &buf) == null);
    try std.testing.expectEqualStrings("a", mode.press(c.VK_SPACE, false, &buf).?);
    for ("CDGQ\x1b") |key| try std.testing.expectEqualStrings("", mode.press(key, true, &buf).?);
}

fn localDirectory(a: std.mem.Allocator, uri: []const u8, computer: []const u8) !?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(uri, "file://")) return null;
    const rest = uri[7..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const host = rest[0..slash];
    if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost") and !std.ascii.eqlIgnoreCase(host, computer)) return null;
    const encoded = rest[slash + 1 ..];
    if (std.mem.indexOfAny(u8, encoded, "?#") != null) return null;
    const buf = try a.alloc(u8, encoded.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < encoded.len) : (n += 1) {
        var ch = encoded[i];
        i += 1;
        if (ch == '%') {
            if (encoded.len - i < 2 or !std.ascii.isHex(encoded[i]) or !std.ascii.isHex(encoded[i + 1])) return null;
            ch = std.fmt.parseInt(u8, encoded[i .. i + 2], 16) catch return null;
            i += 2;
        }
        if (ch < 32 or ch == '"' or (ch == ':' and n != 1)) return null;
        buf[n] = if (ch == '/') '\\' else ch;
    }
    if (n < 3 or !std.ascii.isAlphabetic(buf[0]) or buf[1] != ':' or buf[2] != '\\' or !std.unicode.utf8ValidateSlice(buf[0..n])) return null;
    return buf[0..n];
}

fn appendPath(a: std.mem.Allocator, line: *std.ArrayList(u8), flag: []const u8, path: []const u8) !void {
    if (std.mem.indexOfAny(u8, path, "\"\x00") != null) return error.InvalidPath;
    try line.print(a, " {s} ", .{flag});
    try Regex.quoted(a, line, path);
}

test "OSC 7 local file URI and Windows path arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = (try localDirectory(a, "file://PC/D:/项目%20a%23b/", "pc")).?;
    try std.testing.expectEqualStrings("D:\\项目 a#b\\", dir);
    for ([_][]const u8{ "file://remote/C:/dir", "file:////host/share", "file:///relative", "file:///D:/%00", "file:///D:/%22", "file:///D:/bad%", "file:///D:/%ff", "https://localhost/C:/dir" }) |uri|
        try std.testing.expect(try localDirectory(a, uri, "pc") == null);
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(a, "termole.exe");
    try appendPath(a, &line, "-D", dir);
    try appendPath(a, &line, "--config", "my settings.toml");
    var args = try std.process.Args.Iterator.Windows.init(a, try std.unicode.utf8ToUtf16LeAlloc(a, line.items));
    defer args.deinit();
    _ = args.next();
    try std.testing.expectEqualStrings("-D", args.next().?);
    try std.testing.expectEqualStrings(dir, args.next().?);
    try std.testing.expectEqualStrings("--config", args.next().?);
    try std.testing.expectEqualStrings("my settings.toml", args.next().?);
}

const WheelDelta = struct {
    const Target = enum { primary, alternate, tracking, binding };
    target: Target = .binding,
    mods: u4 = 0,
    remainder: f64 = 0,

    fn accumulate(self: *WheelDelta, target: Target, mods: u4, delta: i16, multiplier: f32) i32 {
        if (self.target != target or self.mods != mods) self.* = .{ .target = target, .mods = mods };
        // Accumulate in scaled WHEEL_DELTA units. A 40-unit movement at
        // multiplier 3 is already a whole line on a high-resolution wheel.
        self.remainder += @as(f64, @floatFromInt(delta)) * multiplier;
        const lines: i32 = @intFromFloat(self.remainder / 120);
        self.remainder -= @as(f64, @floatFromInt(lines)) * 120;
        return lines;
    }
};

test "high resolution wheel retains fractions only for the same target" {
    var wheel = WheelDelta{};
    try std.testing.expectEqual(0, wheel.accumulate(.primary, 0, 39, 3));
    try std.testing.expectEqual(1, wheel.accumulate(.primary, 0, 1, 3));
    try std.testing.expectEqual(-2, wheel.accumulate(.primary, 0, -95, 3));
    try std.testing.expectEqual(0, wheel.accumulate(.primary, 0, 15, 3));
    try std.testing.expectEqual(1, wheel.accumulate(.primary, 0, 120, 1.5));
    try std.testing.expectEqual(2, wheel.accumulate(.primary, 0, 120, 1.5));
    try std.testing.expectEqual(0, wheel.accumulate(.alternate, 0, 39, 3));
    try std.testing.expectEqual(0, wheel.accumulate(.tracking, 0, 119, 1));
    try std.testing.expectEqual(0, wheel.accumulate(.binding, MouseBindings.ctrl, 119, 1));
    try std.testing.expectEqual(0, wheel.accumulate(.binding, 0, 1, 1));
    try std.testing.expectEqual(0, wheel.accumulate(.primary, 0, 120, 0));
    try std.testing.expectEqual(-273066, wheel.accumulate(.primary, 0, -32768, 1000));
}

const Window = struct {
    links: ?Links = null,
    source: Config.Source,
    pipes: @import("session").Pipes = .{},
    session_directory: ?[]const u8 = null,
    runtime: Config.Runtime = .{},
    peer: ?Peer = null,
    batch: RenderBatch = .{},
    pending: std.ArrayList(script.Command) = .empty,
    pending_bytes: usize = 0,

    settings: Config,
    builtin_palette: [256]grid.Rgb = undefined,
    storage: std.heap.ArenaAllocator,
    scroll_fraction: f32 = 0,
    terminal: Terminal,
    keyboard: Keyboard = undefined,
    mouse: Mouse = undefined,
    captured: Mouse.Capture = .{},
    last_pointer: Mouse.Event = undefined,
    touch: ?Touch = null,
    last_touch: c.POINT = .{ .x = 0, .y = 0 },
    renderer: Renderer,
    view: grid.Grid = .{},
    hwnd: c.HWND = null,
    parent: ?*Window = null,
    task: ?*Session = null,
    owners: Session.Owners = .{},
    prompt: ?*Confirmation.Prompt = null,
    confirmation: enum { idle, pending, cancelled } = .idle,
    clipboard_prompt: bool = false,
    clipboard_reset: u64 = 0,
    in_menu: bool = false,
    lock: c.SRWLOCK = .{},
    consumed: [512]bool = @splat(false),
    blink_interval: u32 = 0,
    blink_due: u64 = 0,
    blink_activity: bool = false, // Protected by lock until the next frame snapshot.
    blink_hidden: bool = false,
    text_blink_active: bool = false,
    closing: std.atomic.Value(bool) = .init(false),
    high: ?u16 = null,
    composing: bool = false,
    ime_enabled: bool = true,
    detached_ime: c.HIMC = null,
    anchor: ?Terminal.Cell = null,
    drag_generation: u64 = 0,
    drag_unit: Terminal.Unit = .cell,
    quote_drag: bool = false,
    right_drag: bool = false,
    drag_tip: ?Terminal.Cell = null,
    edge_position: ?c.LPARAM = null,
    clicks: Clicks = .{},
    click_button: ?MouseBindings.Button = null,
    drag_button: MouseBindings.Button = .BTN_LEFT,
    dragged: bool = false,
    vertical_wheel: WheelDelta = .{},
    horizontal_wheel: WheelDelta = .{},
    search: ?Terminal.Search = null,
    search_pending: bool = false,
    unicode_input: ?UnicodeInput = null,
    query: Query = .{},
    last_query: std.ArrayList(u8) = .empty,
    fallback_title: [*:0]const u16 = wide("Termole"),
    title_pending: bool = false,
    alert_pending: bool = false,
    notice_reset_pending: std.atomic.Value(bool) = .init(false),
    hidden_pointer: ?c.POINT = null,
    flashing: bool = false,
    pointer_shape: Terminal.Pointer = .text,
    app_override: ?Terminal.AppId = null,
    retry_paint: bool = false,
    tray_icon: bool = false,
    helper: ?@import("session").External = null,
    helper_reply: Notice.Reply = .{},
    helper_icon: ?Notice.IconFile = null,
    notification_id: u32 = 0,
    notification_menu: bool = false,
    notification_content: Terminal.Notification = .{},
    notification_script: ?u64 = null,
    custom_icon: c.HICON = null,
    notification_deadline: u64 = 0,
    next_bell: u64 = 0,
    next_notification: u64 = 0,
    next_command: u64 = 0,
    clipboard: Clipboard = .{ .owner = null },
    primary_text: ?[]u8 = null,
    script_busy: bool = false,
    script_generation: u64 = 0,
    pressed_caption: ?i32 = null,
    staged: ?StagedReload = null,
    grid_cols: u16 = 0,
    grid_rows: u16 = 0,
    sizing: bool = false,
    resize_due: ?u64 = null,
    saved_placement: ?c.WINDOWPLACEMENT = null,
    const title_message = c.WM_APP + 1;
    const StagedReload = struct {
        owner: u32,
        process: c.HANDLE,
        storage: std.heap.ArenaAllocator,
        cfg: Config,
        renderer: ?*Renderer = null,
    };

    fn scriptRuntime(self: *Window) *Config.Runtime {
        return if (self.peer != null) &server_runtime else &self.runtime;
    }

    fn setWindowMode(self: *Window, mode: script.WindowMode) !void {
        const minimized = c.IsIconic(self.hwnd) != 0;
        if (mode == .minimized) {
            if (!minimized) _ = c.ShowWindow(self.hwnd, c.SW_MINIMIZE);
            return;
        }
        // Restore first so fullscreen saves the actual non-minimized placement.
        if (minimized) _ = c.ShowWindow(self.hwnd, c.SW_RESTORE);
        if ((self.saved_placement != null) != (mode == .fullscreen)) try self.toggleFullscreen();
        if (mode == .fullscreen) return;
        const maximized = c.IsZoomed(self.hwnd) != 0;
        if (maximized != (mode == .maximized))
            _ = c.ShowWindow(self.hwnd, if (maximized) c.SW_RESTORE else c.SW_MAXIMIZE);
    }

    fn toggleFullscreen(self: *Window) !void {
        const flags = c.SWP_NOZORDER | c.SWP_NOACTIVATE | c.SWP_FRAMECHANGED;
        const style: u32 = @bitCast(c.GetWindowLongW(self.hwnd, c.GWL_STYLE));
        const frame: u32 = c.WS_OVERLAPPEDWINDOW;
        const popup: u32 = 0x80000000;
        if (self.saved_placement) |saved| {
            if (c.SetWindowLongW(self.hwnd, c.GWL_STYLE, @bitCast((style & ~popup) | frameStyle(&self.settings, saved.showCmd == c.SW_SHOWMAXIMIZED))) == 0)
                return error.WindowStyle;
            self.saved_placement = null;
            if (c.SetWindowPlacement(self.hwnd, &saved) == 0) {
                self.saved_placement = saved;
                _ = c.SetWindowLongW(self.hwnd, c.GWL_STYLE, @bitCast(style));
                return error.WindowPlacement;
            }
            if (c.SetWindowPos(self.hwnd, null, 0, 0, 0, 0, flags | c.SWP_NOMOVE | c.SWP_NOSIZE) == 0)
                return error.WindowGeometry;
            return;
        }
        var saved = c.WINDOWPLACEMENT{ .length = @sizeOf(c.WINDOWPLACEMENT) };
        if (c.GetWindowPlacement(self.hwnd, &saved) == 0) return error.WindowPlacement;
        if (saved.showCmd == c.SW_HIDE) saved.showCmd = c.SW_SHOWNORMAL;
        var monitor = c.MONITORINFO{ .cbSize = @sizeOf(c.MONITORINFO) };
        if (c.GetMonitorInfoW(c.MonitorFromWindow(self.hwnd, c.MONITOR_DEFAULTTONEAREST), &monitor) == 0)
            return error.WindowGeometry;
        const rect = monitor.rcMonitor;
        if (c.IsZoomed(self.hwnd) != 0) _ = c.ShowWindow(self.hwnd, c.SW_RESTORE);
        errdefer _ = c.SetWindowPlacement(self.hwnd, &saved);
        const borderless = (style & ~(frame | @as(u32, c.WS_MAXIMIZE))) | popup;
        // Changing the style can dispatch WM_SIZE before SetWindowPos.
        // Keep syncFrame from reinstating the windowed frame mid-transition.
        self.saved_placement = saved;
        errdefer self.saved_placement = null;
        if (c.SetWindowLongW(self.hwnd, c.GWL_STYLE, @bitCast(borderless)) == 0) return error.WindowStyle;
        errdefer _ = c.SetWindowLongW(self.hwnd, c.GWL_STYLE, @bitCast(style));
        if (c.SetWindowPos(self.hwnd, null, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, flags) == 0)
            return error.WindowGeometry;
    }

    fn monitorPixels(self: *Window) ?Terminal.Pixels {
        var info = c.MONITORINFO{ .cbSize = @sizeOf(c.MONITORINFO) };
        if (c.GetMonitorInfoW(c.MonitorFromWindow(self.hwnd, c.MONITOR_DEFAULTTONEAREST), &info) == 0) return null;
        const rect = info.rcMonitor;
        return .{ .width = @intCast(rect.right - rect.left), .height = @intCast(rect.bottom - rect.top) };
    }

    fn syncGrid(self: *Window) !struct { cols: u16, rows: u16 } {
        var rect: c.RECT = undefined;
        if (c.GetClientRect(self.hwnd, &rect) == 0) return error.WindowGeometry;
        const m = &self.renderer.metrics;
        const w = std.math.cast(u16, rect.right) orelse return error.WindowGeometry;
        const h = std.math.cast(u16, rect.bottom) orelse return error.WindowGeometry;
        m.alignGrid(w, h, self.saved_placement != null, c.IsZoomed(self.hwnd) != 0);
        const cols = m.cols(w);
        const rows = m.rows(h);
        self.renderer.discardSurface();
        try self.mouse.resize(cols, rows, m.width, m.height);
        const monitor = self.monitorPixels();
        {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            try self.terminal.resize(cols, rows, m.width, m.height);
            self.terminal.setWindowPixels(.{ .width = w, .height = h }, monitor);
            self.scheduleAlerts();
        }
        return .{ .cols = cols, .rows = rows };
    }

    fn emit(self: *Window, kind: @import("script.zig").Event.Kind) void {
        self.emitWithMessage(kind, null);
    }

    fn emitWithMessage(self: *Window, kind: script.Event.Kind, message: ?*const Terminal.Notification) void {
        self.emitEvent(.{ .kind = kind }, message);
    }

    fn emitEvent(self: *Window, event: script.Event, message: ?*const Terminal.Notification) void {
        const context = self.settings.context;
        if (context.ptr == null) return;
        var sized = event;
        sized.cols = self.grid_cols;
        sized.rows = self.grid_rows;
        context.emitWithMessage(sized, message) catch |err| {
            self.logError("event failed ({s})", .{@errorName(err)});
            return;
        };
        if (context.waitMillis() == 0) _ = c.PostMessageW(self.hwnd, c.WM_NULL, 0, 0);
    }

    fn floating(self: *Window) bool {
        return self.saved_placement == null and c.IsZoomed(self.hwnd) == 0 and c.IsIconic(self.hwnd) == 0 and IsWindowArranged(self.hwnd) == 0;
    }

    fn cancelResize(self: *Window) void {
        if (self.resize_due != null) _ = c.KillTimer(self.hwnd, 7);
        self.resize_due = null;
    }

    fn requestResize(self: *Window) void {
        const delay = self.settings.resize_delay_ms;
        if (self.sizing and delay != 0 and self.floating()) {
            if (c.SetTimer(self.hwnd, 7, delay, null) != 0) {
                self.resize_due = c.GetTickCount64() + delay;
                // Clip the previous grid to the new surface until reflow.
                self.renderer.discardSurface();
                _ = c.InvalidateRect(self.hwnd, null, 0);
                return;
            }
        }
        self.updateSize() catch |err| self.logError("{s}", .{@errorName(err)});
    }

    fn updateSize(self: *Window) !void {
        self.cancelResize();
        const size = try self.syncGrid();
        if (size.cols != self.grid_cols or size.rows != self.grid_rows) {
            if (self.task) |task| try task.resize(size.cols, size.rows);
            self.grid_cols = size.cols;
            self.grid_rows = size.rows;
            self.emit(.resize);
        }
        _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn changeScale(self: *Window, dpi: u32, zoom: Zoom, suggested: ?*const c.RECT) !void {
        const m = Metrics.forWindow(self.hwnd, suggested, dpi, zoom, &self.settings);
        var previous: ?Renderer = null;
        if (m.dpi != self.renderer.metrics.dpi or m.font_dpi != self.renderer.metrics.font_dpi or !std.meta.eql(m.zoom, self.renderer.metrics.zoom)) {
            const replacement = try Renderer.initConfigured(m, &self.settings);
            previous = self.renderer;
            self.renderer = replacement;
        }
        errdefer if (previous) |old| {
            self.renderer.deinit();
            self.renderer = old;
            self.updateSize() catch {};
        };
        if (suggested) |r| {
            if (c.SetWindowPos(self.hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, c.SWP_NOZORDER | c.SWP_NOACTIVATE) == 0)
                return error.WindowGeometry;
        } else if (previous != null and self.settings.resize_keep_grid and self.floating()) {
            try self.fitGrid(try self.gridRect());
        }
        try self.updateSize();
        if (previous) |*old| old.deinit();
    }

    fn gridRect(self: *Window) !c.RECT {
        return self.renderer.metrics.framedRect(.{ .unit = .chars, .width = self.grid_cols, .height = self.grid_rows }, frameStyle(&self.settings, false));
    }

    fn fitGrid(self: *Window, rect: c.RECT) !void {
        if (c.SetWindowPos(self.hwnd, null, 0, 0, rect.right - rect.left, rect.bottom - rect.top, c.SWP_NOMOVE | c.SWP_NOZORDER | c.SWP_NOACTIVATE) == 0) return error.WindowGeometry;
    }

    fn applyColors(self: *Window, cfg: *const Config) !void {
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        try self.terminal.setCursorDefaults(cfg.cursor_style, cfg.cursor_blink);
        try self.applyPaletteLocked(cfg.sixel, cfg.activeColors());
        self.view.intensity.bold = cfg.bold_bright;
        self.view.intensity.bold_amount = cfg.bold_amount;
        self.view.intensity.dim_amount = cfg.dim_amount;
    }

    fn switchTheme(self: *Window, theme: Config.Theme) !void {
        const cfg = &self.settings;
        if (theme == cfg.theme) return;
        {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            self.applyPaletteLocked(cfg.sixel, if (theme == .dark) &cfg.dark else &cfg.light) catch |err| {
                try self.applyPaletteLocked(cfg.sixel, cfg.activeColors());
                return err;
            };
            cfg.theme = theme;
            self.terminal.setLightTheme(theme == .light);
            self.scheduleAlerts();
        }
        _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn applyPaletteLocked(self: *Window, enabled: bool, cfg: *const Config.Colors) !void {
        var palette = self.builtin_palette;
        for (cfg.palette, 0..) |entry, i| {
            if (entry) |rgb| palette[i] = rgb;
        }
        try self.terminal.setColors(&palette, cfg.foreground, cfg.background);
        try self.terminal.setCursorColor(if (cfg.cursor_colors) |pair| pair[1] else null);
        self.terminal.configureSixel(enabled, cfg.sixel, cfg.background);
        self.view.configured_fg = cfg.foreground;
        self.view.intensity.dim = cfg.dim;
        self.view.intensity.dim_target = cfg.dim_target;
        self.view.configured_bg = cfg.background;
        self.terminal.setSelectionDefaults(cfg.selection_fg, cfg.selection_bg);
        self.terminal.setDefaultAlpha(cfg.alpha);
    }

    fn reload(self: *Window) !void {
        if (self.script_busy or self.staged != null) return error.ReloadBusy;
        if (!self.source.reloadable()) return error.NoConfigSource;
        self.script_busy = true;
        defer self.script_busy = false;
        try self.loadReplacement();
    }

    fn loadReplacement(self: *Window) !void {
        if (self.staged != null) return error.ReloadBusy;
        var next = std.heap.ArenaAllocator.init(allocator);
        errdefer next.deinit();
        const cfg = try self.source.load(next.allocator(), self.scriptRuntime());
        errdefer cfg.context.deinit();
        try cfg.context.emit(.{ .kind = .reload });
        try self.installReplacement(cfg, next, true, null);
    }

    fn installReplacement(self: *Window, cfg: Config, next: std.heap.ArenaAllocator, reset_shared: bool, prepared: ?*Renderer) !void {
        try self.applySettings(cfg, next, prepared);
        if (self.confirmation == .pending) self.cancelModal();
        if (reset_shared and self.source.js_path != null) self.scriptRuntime().clearShared();
        cfg.context.updateReloadSize(self.grid_cols, self.grid_rows);
        if (cfg.context.waitMillis() == 0) _ = c.PostMessageW(self.hwnd, c.WM_NULL, 0, 0);
    }

    fn syncFrame(self: *Window, keep_client: bool) !void {
        if (self.saved_placement != null or c.IsIconic(self.hwnd) != 0) return;
        const style: u32 = @bitCast(c.GetWindowLongW(self.hwnd, c.GWL_STYLE));
        const mask = @as(u32, c.WS_OVERLAPPEDWINDOW) | 0x80000000;
        const next = (style & ~mask) | frameStyle(&self.settings, c.IsZoomed(self.hwnd) != 0);
        if (style == next) return;
        var flags: u32 = c.SWP_FRAMECHANGED | c.SWP_NOACTIVATE | c.SWP_NOZORDER | c.SWP_NOMOVE;
        var rect = std.mem.zeroes(c.RECT);
        if (keep_client and self.floating()) {
            if (c.GetClientRect(self.hwnd, &rect) == 0 or c.AdjustWindowRectExForDpi(&rect, next, 0, 0, self.renderer.metrics.dpi) == 0) return error.WindowGeometry;
        } else flags |= c.SWP_NOSIZE;
        if (c.SetWindowLongW(self.hwnd, c.GWL_STYLE, @bitCast(next)) == 0) return error.WindowStyle;
        // A synchronous WM_SIZE sees the new style and stops here.
        if (c.SetWindowPos(self.hwnd, null, 0, 0, rect.right - rect.left, rect.bottom - rect.top, flags) == 0) {
            _ = c.SetWindowLongW(self.hwnd, c.GWL_STYLE, @bitCast(style));
            return error.WindowGeometry;
        }
    }

    fn applyFrameColors(self: *Window, previous: [3]u32) void {
        inline for (.{ c.DWMWA_CAPTION_COLOR, c.DWMWA_TEXT_COLOR, c.DWMWA_BORDER_COLOR }, self.settings.frameColors(), previous) |attr, ref, old| {
            if (ref != old and c.DwmSetWindowAttribute(self.hwnd, attr, &ref, @sizeOf(u32)) < 0)
                self.logError("window frame color failed (attribute {d})", .{attr});
        }
    }

    fn takeStaged(self: *Window) StagedReload {
        const candidate = self.staged.?;
        self.staged = null;
        // A sent reload message can run inside MsgWait with the previous wait set.
        _ = c.PostMessageW(self.hwnd, c.WM_NULL, 0, 0);
        _ = c.CloseHandle(candidate.process);
        return candidate;
    }

    fn discardStaged(self: *Window) void {
        if (self.staged == null) return;
        var candidate = self.takeStaged();
        if (candidate.renderer) |r| {
            r.deinit();
            allocator.destroy(r);
        }
        candidate.cfg.context.deinit();
        candidate.storage.deinit();
    }

    fn discardAbandonedReload(self: *Window) void {
        const pending = self.staged orelse return;
        if (self.script_busy or c.WaitForSingleObject(pending.process, 0) == c.WAIT_TIMEOUT) return;
        self.script_busy = true;
        defer self.script_busy = false;
        self.discardStaged();
    }

    fn cliReload(self: *Window, owner: u32, phase: ReloadPhase) !void {
        if (self.script_busy) return error.ReloadBusy;
        if (!self.source.reloadable()) return error.NoConfigSource;
        self.discardAbandonedReload();
        self.script_busy = true;
        defer self.script_busy = false;
        if (phase == .prepare) {
            if (self.staged != null) return error.ReloadBusy;
            const process = c.OpenProcess(c.SYNCHRONIZE, 0, owner) orelse return error.ReloadUnavailable;
            errdefer _ = c.CloseHandle(process);
            var storage = std.heap.ArenaAllocator.init(allocator);
            errdefer storage.deinit();
            const cfg = try self.source.load(storage.allocator(), self.scriptRuntime());
            errdefer cfg.context.deinit();
            try cfg.context.emit(.{ .kind = .reload });
            // Font metrics can fail after TOML validation. Resolve them before
            // any other window commits its replacement script context.
            const renderer = if (!cfg.sameFonts(&self.settings)) blk: {
                const r = try allocator.create(Renderer);
                errdefer allocator.destroy(r);
                const old = self.renderer.metrics;
                r.* = try Renderer.initConfigured(Metrics.forWindow(self.hwnd, null, old.dpi, old.zoom, &cfg), &cfg);
                break :blk r;
            } else null;
            errdefer if (renderer) |r| {
                r.deinit();
                allocator.destroy(r);
            };
            try self.settings.context.preparePipeTransfer(cfg.context);
            // A sent message can run inside MsgWait. Wake it to watch the owner.
            if (c.WaitForSingleObject(process, 0) != c.WAIT_TIMEOUT or c.PostMessageW(self.hwnd, c.WM_NULL, 0, 0) == 0) return error.ReloadUnavailable;
            self.staged = .{ .owner = owner, .process = process, .storage = storage, .cfg = cfg, .renderer = renderer };
            return;
        }
        if (self.staged == null or self.staged.?.owner != owner) return error.ReloadUnavailable;
        if (phase == .cancel) return self.discardStaged();
        var candidate = self.takeStaged();
        errdefer candidate.storage.deinit();
        errdefer candidate.cfg.context.deinit();
        try self.installReplacement(candidate.cfg, candidate.storage, phase == .commit_reset, candidate.renderer);
    }

    fn tick(self: *Window) !void {
        self.script_busy = true;
        defer self.script_busy = false;
        self.settings.context.session = .{ .hosted = self.peer != null, .data = self, .clipboard = self.clipboard, .text = snapshotText, .send = scriptSend, .select = scriptSelect };
        defer self.settings.context.session = null;
        var next = std.heap.ArenaAllocator.init(allocator);
        var transferred = false;
        defer if (!transferred) next.deinit();
        switch (try self.settings.callbackUpdate(self.source.io, next.allocator())) {
            .none => {},
            .reload => try self.loadReplacement(),
            .settings => |cfg| {
                try self.replaceSettings(cfg, next);
                transferred = true;
            },
        }
    }

    fn setGraphemeDefault(self: *Window, enabled: bool) !void {
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        try self.terminal.graphemeDefault(enabled);
    }

    fn replaceSettings(self: *Window, candidate: Config, next: std.heap.ArenaAllocator) !void {
        try self.applySettings(candidate, next, null);
    }

    // Takes ownership of the prepared renderer, including on rollback.
    fn applySettings(self: *Window, candidate: Config, next: std.heap.ArenaAllocator, prepared: ?*Renderer) !void {
        defer if (prepared) |r| allocator.destroy(r);
        var cfg = candidate;
        const replacing_script = self.settings.context.ptr != cfg.context.ptr;
        // Reserve before resizing or disabling Sixel: neither lost scrollback
        // nor released images can be recovered by restoring the old settings.
        if (replacing_script) self.settings.context.preparePipeTransfer(cfg.context) catch |err| {
            if (prepared) |r| r.deinit();
            return err;
        };
        const check_width = !self.settings.font_monospace_warn or !std.mem.eql(u16, cfg.family, self.settings.family);
        if (cfg.initial_theme == self.settings.initial_theme) cfg.theme = self.settings.theme;
        const old = self.renderer.metrics;
        const m = Metrics.forWindow(self.hwnd, null, old.dpi, old.zoom, &cfg);
        var previous: ?Renderer = null;
        const changed = !cfg.sameFonts(&self.settings);
        // The user may zoom or move to a different display between phases.
        const reuse = if (prepared) |r| changed and r.metrics.dpi == m.dpi and r.metrics.font_dpi == m.font_dpi and std.meta.eql(r.metrics.zoom, m.zoom) else false;
        if (!reuse) {
            if (prepared) |r| r.deinit();
        }
        if (changed) {
            const replacement = if (reuse) prepared.?.* else try Renderer.initConfigured(m, &cfg);
            previous = self.renderer;
            self.renderer = replacement;
        }
        errdefer if (previous) |renderer| {
            self.renderer.deinit();
            self.renderer = renderer;
            self.updateSize() catch {};
        };
        const preserve = cfg.resize_keep_grid and (old.width != self.renderer.metrics.width or old.height != self.renderer.metrics.height or old.border_width != self.renderer.metrics.border_width or old.caption_height != self.renderer.metrics.caption_height) and self.floating();
        const next_rect = if (preserve) try self.renderer.metrics.framedRect(.{ .unit = .chars, .width = self.grid_cols, .height = self.grid_rows }, frameStyle(&cfg, false)) else null;
        if (!preserve and !std.meta.eql(old, self.renderer.metrics)) try self.updateSize();
        const change_clusters = cfg.grapheme_shaping != self.settings.grapheme_shaping;
        if (change_clusters) try self.setGraphemeDefault(cfg.grapheme_shaping);
        errdefer if (change_clusters) self.setGraphemeDefault(self.settings.grapheme_shaping) catch {};
        const change_id = self.app_override == null and !std.mem.eql(u16, cfg.app_id orelse &.{}, self.settings.app_id orelse &.{});
        if (change_id) try setAppId(self.hwnd, cfg.app_id);
        errdefer if (change_id) setAppId(self.hwnd, self.settings.app_id) catch {};
        self.applyColors(&cfg) catch |err| {
            try self.applyColors(&self.settings);
            return err;
        };
        if (replacing_script) self.settings.context.transferPreparedPipes(cfg.context);
        if (previous) |*renderer| {
            renderer.deinit();
        } else if (Renderer.requestedFormat(&self.settings) != Renderer.requestedFormat(&cfg)) {
            // Only discard after the candidate has passed all fallible steps.
            // Keep a driver fallback across unrelated script updates.
            self.renderer.discard();
            self.renderer.software = false;
            self.renderer.surface_format = Renderer.requestedFormat(&cfg);
        }
        self.retireNotification(&cfg, replacing_script);
        if (replacing_script) {
            self.settings.context.deinit();
        }
        self.storage.deinit();
        self.storage = next;
        c.AcquireSRWLockExclusive(&self.lock);
        self.batch.configure(&cfg);
        self.terminal.widthMethod(cfg.grapheme_width_method);
        if (replacing_script) {
            self.script_generation +%= 1;
            self.terminal.resetScriptEvents(cfg.context.ptr != null);
        }
        self.terminal.notificationPolicy(cfg.inhibit_focused);
        self.terminal.setLightTheme(cfg.theme == .light);
        self.scheduleAlerts();
        c.ReleaseSRWLockExclusive(&self.lock);
        const previous_colors = self.settings.frameColors();
        self.settings = cfg;
        self.syncFrame(true) catch |err| self.logError("frame update failed ({s})", .{@errorName(err)});
        self.applyFrameColors(previous_colors);
        if (check_width) self.warnVariableFont();
        if (next_rect) |rect| {
            self.fitGrid(rect) catch |err| self.logError("grid fit failed ({s})", .{@errorName(err)});
            self.requestResize();
        } else if (self.resize_due != null) self.requestResize();
        if (!cfg.hide_when_typing) self.restorePointer();
        self.syncFocus(c.GetFocus() == self.hwnd);
        self.scroll_fraction = 0;
        self.vertical_wheel = .{};
        self.horizontal_wheel = .{};
        self.refreshTitle() catch |err| self.logError("title update failed ({s})", .{@errorName(err)});
        _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn zoomBy(self: *Window, delta: i32) void {
        const m = self.renderer.metrics;
        const next = m.zoom.adjust(self.settings.font_adjustment, delta);
        if (delta != 0 and m.sizeAt(next) == m.font) return;
        self.changeScale(m.dpi, next, null) catch |err|
            self.logError("{s}", .{@errorName(err)});
    }

    fn initialTitle(self: *const Window) [*:0]const u16 {
        return if (self.settings.title) |value| value.ptr else self.fallback_title;
    }

    fn refreshTitle(self: *Window) !void {
        defer if (self.renderer.metrics.caption != 0) {
            _ = c.InvalidateRect(self.hwnd, null, 0);
        };
        const search = self.search orelse {
            const dynamic = if (self.settings.locked_title) null else blk: {
                c.AcquireSRWLockExclusive(&self.lock);
                defer c.ReleaseSRWLockExclusive(&self.lock);
                break :blk try self.terminal.title(allocator);
            };
            defer if (dynamic) |value| allocator.free(value);
            _ = c.SetWindowTextW(self.hwnd, if (dynamic) |value| value.ptr else self.initialTitle());
            return;
        };
        const text = self.query.text.items;
        const pos = self.query.cursor;
        const label = try std.fmt.allocPrint(allocator, "Find [{d}/{d}]  {s}{s}{s}  —  Termole", .{ search.position, search.total, text[0..pos], if (pos == text.len) "" else "│", text[pos..] });
        defer allocator.free(label);
        const chars = try std.unicode.utf8ToUtf16LeAllocZ(allocator, label);
        defer allocator.free(chars);
        for (chars) |*unit| if (unit.* == '\n') {
            unit.* = '↵';
        };
        _ = c.SetWindowTextW(self.hwnd, chars.ptr);
    }

    fn find(self: *Window, action: enum { start, older, newer, cancel, commit, edit, refresh }) !void {
        {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            if (self.search) |*search| {
                switch (action) {
                    .cancel, .commit => {
                        if (action == .cancel) try search.restore();
                        if (action == .commit and self.query.text.items.len != 0) {
                            try search.refresh();
                            if (search.position != 0) {
                                const value = self.terminal.text(allocator, .active_selection) catch |err| switch (err) {
                                    error.NoSelection => null,
                                    else => return err,
                                };
                                if (value) |text| {
                                    if (self.primary_text) |previous| allocator.free(previous);
                                    self.primary_text = text;
                                }
                            }
                        }
                        if (self.search_pending) {
                            _ = c.KillTimer(self.hwnd, 10);
                            self.search_pending = false;
                        }
                        search.deinit();
                        self.search = null;
                        if (self.query.text.items.len != 0)
                            std.mem.swap(std.ArrayList(u8), &self.last_query, &self.query.text);
                        self.query.text.clearRetainingCapacity();
                        self.query.cursor = 0;
                    },
                    .edit => try search.update(self.query.text.items),
                    .refresh => if (self.query.text.items.len != 0) try search.refresh(),
                    .start, .older, .newer => {
                        if (self.query.text.items.len != 0) {
                            try search.move(action != .newer);
                        } else if (action != .start and self.last_query.items.len != 0) {
                            if (try self.query.insert(self.last_query.items))
                                try search.begin(self.query.text.items, action == .older, null);
                        }
                    },
                }
            } else if (action == .start) {
                self.search = try Terminal.Search.init(self.terminal);
                self.terminal.clearSelection();
                self.drag_unit = .cell;
            }
        }
        self.syncIme();
        _ = c.InvalidateRect(self.hwnd, null, 0);
        try self.refreshTitle();
    }

    fn refreshSearch(self: *Window) !void {
        _ = c.KillTimer(self.hwnd, 10);
        self.search_pending = false;
        try self.find(.refresh);
    }

    fn searchInput(self: *Window, bytes: []const u8) !void {
        if (bytes.len == 0 or bytes[0] < 32 or bytes[0] == 127 or !try self.query.insert(bytes)) return;
        try self.find(.edit);
    }

    fn extendSearch(self: *Window, back: bool, extent: Terminal.Search.Extent) !void {
        if (self.query.text.items.len == 0) return;
        {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            try self.search.?.refresh();
            const old = self.query.text.items;
            if (try self.search.?.extendQuery(allocator, back, extent, self.settings.word_breaks, Query.limit, old)) |text| {
                if (back and std.mem.endsWith(u8, text, old)) {
                    if (self.query.cursor != 0) self.query.cursor += text.len - old.len;
                } else if (self.query.cursor == old.len or !std.mem.startsWith(u8, text, old)) self.query.cursor = text.len;
                self.query.text.deinit(allocator);
                self.query.text = .fromOwnedSlice(text);
                self.query.resegment();
            }
        }
        _ = c.InvalidateRect(self.hwnd, null, 0);
        try self.refreshTitle();
    }

    fn searchKey(self: *Window, op: SearchOp) !void {
        switch (op) {
            .cancel => try self.find(.cancel),
            .commit => try self.find(.commit),
            .@"find-prev" => try self.find(.older),
            .@"find-next" => try self.find(.newer),
            .@"extend-char" => try self.extendSearch(false, .character),
            .@"extend-backward-char" => try self.extendSearch(true, .character),
            .@"extend-to-word-boundary" => try self.extendSearch(false, .word),
            .@"extend-backward-to-word-boundary" => try self.extendSearch(true, .word),
            .@"extend-to-next-whitespace" => try self.extendSearch(false, .token),
            .@"extend-backward-to-next-whitespace" => try self.extendSearch(true, .token),
            .@"extend-line-up" => try self.extendSearch(true, .line),
            .@"extend-line-down" => try self.extendSearch(false, .line),
            .@"clipboard-paste" => try self.perform(.@"clipboard-paste", false),
            .@"primary-paste" => try self.perform(.@"primary-paste", false),
            .@"unicode-input" => try self.perform(.@"unicode-input", false),
            .@"scrollback-up-page" => try self.perform(.@"scrollback-up-page", false),
            .@"scrollback-down-page" => try self.perform(.@"scrollback-down-page", false),
            .@"scrollback-up-half-page" => try self.perform(.@"scrollback-up-half-page", false),
            .@"scrollback-down-half-page" => try self.perform(.@"scrollback-down-half-page", false),
            .@"scrollback-up-line" => try self.perform(.@"scrollback-up-line", false),
            .@"scrollback-down-line" => try self.perform(.@"scrollback-down-line", false),
            .@"scrollback-home" => try self.perform(.@"scrollback-home", false),
            .@"scrollback-end" => try self.perform(.@"scrollback-end", false),
            else => if (self.query.edit(op)) try self.find(.edit) else {
                _ = c.InvalidateRect(self.hwnd, null, 0);
                try self.refreshTitle();
            },
        }
    }

    fn scroll(self: *Window, action: Terminal.Scroll) void {
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        self.terminal.scroll(action) catch |err| {
            self.logError("{s}", .{@errorName(err)});
            return;
        };
        _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn warnVariableFont(self: *Window) void {
        if (!self.settings.font_monospace_warn) return;
        const font = self.renderer.styles[0].faces[0];
        if (!font.variableAdvance()) return;
        const api = font.format.*.lpVtbl.*;
        var family: [128]u16 = undefined;
        var utf8: [384]u8 = undefined;
        var buffer: [512]u8 = undefined;
        const fallback = "primary font appears proportional (disable with tweak.font-monospace-warn=false)";
        if (api.GetFontFamilyName.?(font.format, &family, family.len) < 0) return reportLog(self.peer, .warning, fallback);
        const len = std.unicode.utf16LeToUtf8(&utf8, std.mem.sliceTo(&family, 0)) catch return reportLog(self.peer, .warning, fallback);
        reportLog(self.peer, .warning, std.fmt.bufPrint(&buffer, "{s}: {s}", .{ utf8[0..len], fallback }) catch fallback);
    }

    fn reportFailure(self: *Window, label: []const u8, err: anyerror) void {
        var buffer: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buffer, "{s} ({s})", .{ label, script.diagnostic(err) }) catch @errorName(err);
        self.diagnostic(msg);
    }

    fn diagnostic(self: *Window, msg: []const u8) void {
        reportLog(self.peer, .err, msg);
    }

    fn logError(self: *Window, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        self.diagnostic(std.fmt.bufPrint(&buf, fmt, args) catch "window error");
    }

    // Serialize diagnostic frames on the window thread with other IPC writes.
    fn pipeFailure(data: *anyopaque, code: ?u32) void {
        const self: *Window = @ptrCast(@alignCast(data));
        _ = c.PostMessageW(self.hwnd, pipe_message, code orelse 0, 0);
    }

    fn postCommand(data: *anyopaque, command: script.Command) !void {
        const self: *Window = @ptrCast(@alignCast(data));
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        if (self.closing.load(.acquire)) return error.WindowUnavailable;
        if (self.pending.items.len >= 256) return error.CommandQueueFull;
        try self.pending.ensureUnusedCapacity(allocator, 1);
        const bytes = command.payload();
        if (command == .send and bytes.len == 0) return;
        if (bytes.len > 1024 * 1024 - self.pending_bytes) return error.CommandQueueFull;
        const owned: script.Command = switch (command) {
            .send => .{ .send = try allocator.dupe(u8, bytes) },
            .open_terminal => .{ .open_terminal = try allocator.dupe(u8, bytes) },
            else => command,
        };
        errdefer if (bytes.len != 0) allocator.free(owned.payload());
        // Post only a wake-up. No external message can supply a command pointer.
        if (c.PostMessageW(self.hwnd, command_message, 0, 0) == 0) return error.WindowUnavailable;
        self.pending_bytes += bytes.len;
        self.pending.appendAssumeCapacity(owned);
    }

    fn dispatchCommand(self: *Window) !void {
        // Nested message loops can dispatch commands before the main wait
        // sees a signaled handle. Leave exit status collection to that wait.
        if (self.sessionExpired()) {
            self.cancelModal();
            return;
        }
        const command = blk: {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            if (self.pending.items.len == 0) return;
            const item = self.pending.orderedRemove(0);
            self.pending_bytes -= item.payload().len;
            break :blk item;
        };
        defer if (command.payload().len != 0) allocator.free(command.payload());
        switch (command) {
            .send => |bytes| try scriptSend(self, bytes),
            .open_terminal => |line| try self.spawnTerminal(line),
            .select => |range| try scriptSelect(self, range),
            .window_mode => |mode| try self.setWindowMode(mode),
            .close => self.beginClose(),
        }
    }

    fn disconnect(self: *Window, entry: *script.Entry) void {
        self.scriptRuntime().detach(entry);
        self.discardCommands();
    }

    fn discardCommands(self: *Window) void {
        for (self.pending.items) |command| {
            if (command.payload().len != 0) allocator.free(command.payload());
        }
        self.pending.clearAndFree(allocator);
        self.pending_bytes = 0;
    }

    fn snapshotInfo(data: *anyopaque, a: std.mem.Allocator) !Terminal.SessionInfo {
        const self: *Window = @ptrCast(@alignCast(data));
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        return self.terminal.sessionInfo(a);
    }

    fn snapshotText(data: *anyopaque, a: std.mem.Allocator, source: Terminal.Source) ![]u8 {
        const self: *Window = @ptrCast(@alignCast(data));
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        return self.terminal.text(a, source);
    }

    fn scriptSelect(data: *anyopaque, range: ?Terminal.Range) !void {
        const self: *Window = @ptrCast(@alignCast(data));
        // ReleaseCapture may synchronously dispatch WM_CAPTURECHANGED.
        var release_drag = false;
        defer if (release_drag) {
            _ = c.ReleaseCapture();
        };
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        if (range) |cells| {
            try self.terminal.selectRange(cells);
        } else self.terminal.clearSelection();
        self.drag_unit = if (range != null and range.?.rectangle) .block else .cell;
        release_drag = self.anchor != null;
        self.terminal.endExtension();
        self.right_drag = false;
        self.anchor = null;
        _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn scriptSend(data: *anyopaque, bytes: []const u8) !void {
        const self: *Window = @ptrCast(@alignCast(data));
        self.scroll(.bottom);
        try (self.task orelse return).send(bytes);
    }

    fn send(self: *Window, bytes: []const u8) void {
        scriptSend(self, bytes) catch |err| {
            if (err == error.InputQueueFull) {
                self.diagnostic("terminal input queue full");
                return;
            }
            self.beginClose();
        };
    }

    fn followLink(self: *Window, l: c.LPARAM, copy_only: bool) !bool {
        const bits: usize = @bitCast(l);
        const px: i16 = @bitCast(@as(u16, @truncate(bits)));
        const py: i16 = @bitCast(@as(u16, @truncate(bits >> 16)));
        const m = self.renderer.metrics;
        if (px < m.left or py < m.top) return false;
        const x = (@as(u16, @intCast(px)) - m.left) / m.width;
        const y = (@as(u16, @intCast(py)) - m.top) / m.height;
        if (x >= self.grid_cols or y >= self.grid_rows) return false;
        const uri = blk: {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            if (self.settings.url_regex) |pattern| {
                if (try self.terminal.explicitLinkAt(allocator, .{ .x = x, .y = y })) |uri| break :blk uri;
                var mode = Links{ .action = if (copy_only) .copy else .launch };
                defer mode.arena.deinit();
                try self.terminal.beginFrame(&self.view);
                const cells = try self.view.finish(mode.arena.allocator());
                try mode.matches(self.terminal, cells, pattern, true);
                for (mode.items.items) |item| {
                    const end = item.end.?;
                    if (y < item.y or y > end.y or (y == item.y and x < item.x) or (y == end.y and x > end.x)) continue;
                    break :blk try allocator.dupe(u8, item.uri);
                }
                return false;
            }
            break :blk try self.terminal.linkAt(allocator, .{ .x = x, .y = y }) orelse return false;
        };
        defer allocator.free(uri);
        return self.useLink(uri, copy_only);
    }

    // USER32 runs its own message loop during prompts, menus and move/size.
    // Wake only inside those loops. The outer wait still owns exit status.
    fn beginClose(self: *Window) void {
        self.closing.store(true, .release);
        self.cancelModal();
    }

    fn sessionExpired(self: *Window) bool {
        if (self.closing.load(.acquire)) return true;
        self.owners.check() catch return true;
        if (!self.source.hold) {
            if (self.task) |task| return c.WaitForSingleObject(task.process, 0) != c.WAIT_TIMEOUT;
        }
        return false;
    }

    fn watchModal(self: *Window) bool {
        if (self.confirmation != .idle or self.in_menu or self.sizing)
            return c.SetTimer(self.hwnd, 11, 100, null) != 0;
        _ = c.KillTimer(self.hwnd, 11);
        return true;
    }

    fn cancelModal(self: *Window) void {
        if (self.in_menu or self.notification_menu) _ = c.EndMenu();
        if (self.sizing) _ = c.PostMessageW(self.hwnd, c.WM_CANCELMODE, 0, 0);
        if (self.confirmation == .idle) return;
        self.confirmation = .cancelled;
    }

    // Null means the program never started. Only then may the native UI take over.
    fn scriptedConfirmation(self: *Window, a: std.mem.Allocator, path: []const u8, kind: Confirmation.Kind, detail: []const u16) !?bool {
        if (self.script_busy or self.staged != null or self.parent != null) return false;
        const text = try std.unicode.utf16LeToUtf8Alloc(a, detail);
        const payload = try std.json.Stringify.valueAlloc(a, .{
            .type = if (kind == .link) @as([]const u8, "url") else @tagName(kind),
            .title = try std.unicode.utf16LeToUtf8Alloc(a, kind.title()),
            .preview = text,
            .lines = if (text.len == 0) @as(usize, 0) else 1 + std.mem.count(u8, text, "\n"),
            .bytes = text.len,
        }, .{});
        var dialog = Dialog{ .owner = self, .payload = payload };
        const source = Config.Source{ .io = self.source.io, .path = null, .tui_path = path, .borderless = true, .client_environment = self.source.client_environment };
        self.confirmation = .pending;
        defer self.confirmation = .idle;
        // The owned window borrows the theme and font configuration. Prevent
        // replacing its arena until the nested message loop has unwound.
        self.script_busy = true;
        defer self.script_busy = false;
        self.restorePointer();
        const code = runWindow(source, null, null, null, &dialog) catch |err| {
            self.reportFailure("TUI confirmation", err);
            if (dialog.started or self.confirmation != .pending or self.sessionExpired()) return false;
            return null;
        };
        return code == 0 and self.confirmation == .pending and !self.sessionExpired();
    }

    fn confirm(self: *Window, kind: Confirmation.Kind, detail: []const u16) bool {
        if (self.confirmation != .idle or self.sessionExpired()) return false;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var prompt = Confirmation.Prompt{ .kind = kind, .detail = Confirmation.preview(arena.allocator(), detail) catch return false };
        defer prompt.deinit();
        const configured = switch (kind) {
            .link => self.settings.tui.url,
            inline else => |k| @field(self.settings.tui, @tagName(k)),
        };
        if (configured) |path| {
            if (self.scriptedConfirmation(arena.allocator(), path, kind, prompt.detail) catch return false) |approved| return approved;
        }
        self.prompt = &prompt;
        self.confirmation = .pending;
        defer {
            _ = c.RemovePropW(self.hwnd, wide("Termole.Confirmation"));
            self.prompt = null;
            self.confirmation = .idle;
            _ = self.watchModal();
            _ = c.InvalidateRect(self.hwnd, null, 0);
        }
        if (!self.watchModal()) return false;
        self.restorePointer();
        _ = c.InvalidateRect(self.hwnd, null, 0);
        _ = c.UpdateWindow(self.hwnd);
        // Expose only the action kind, never clipboard data or command text.
        _ = c.SetPropW(self.hwnd, wide("Termole.Confirmation"), @ptrFromInt(@backingInt(kind)));
        // Keep the caller's snapshot alive. Pump paint, session teardown and
        // reload requests without translating prompt keys into WM_CHAR.
        while (self.confirmation == .pending and prompt.result == null and !self.sessionExpired()) {
            var msg: c.MSG = undefined;
            const status = c.GetMessageW(&msg, null, 0, 0);
            if (status <= 0) {
                if (status == 0) c.PostQuitMessage(@truncate(@as(isize, @bitCast(msg.wParam))));
                return false;
            }
            _ = c.DispatchMessageW(&msg);
        }
        return self.confirmation == .pending and prompt.result == true and !self.sessionExpired();
    }

    fn promptInput(self: *Window, msg: c.UINT, w: c.WPARAM, l: c.LPARAM) bool {
        const prompt = self.prompt orelse return false;
        switch (msg) {
            c.WM_KEYDOWN, c.WM_SYSKEYDOWN, c.WM_KEYUP, c.WM_SYSKEYUP => {
                const up = msg == c.WM_KEYUP or msg == c.WM_SYSKEYUP;
                if (w < 256) {
                    self.consumed[w] = !up;
                    if (w == c.VK_RETURN and l & (1 << 24) != 0) self.consumed[w + 256] = !up;
                }
                if (up) return true;
                if (msg == c.WM_SYSKEYDOWN and w == c.VK_F4) return false;
                if (l & (1 << 30) != 0 and w != c.VK_PRIOR and w != c.VK_NEXT) return true;
                switch (w) {
                    c.VK_TAB, c.VK_LEFT, c.VK_RIGHT, c.VK_UP, c.VK_DOWN => prompt.selected = !prompt.selected,
                    c.VK_RETURN => prompt.result = prompt.selected,
                    c.VK_ESCAPE => prompt.result = false,
                    c.VK_PRIOR, c.VK_NEXT => prompt.scroll(w == c.VK_NEXT),
                    else => {},
                }
            },
            c.WM_LBUTTONDOWN, c.WM_LBUTTONUP => {
                const m = self.renderer.metrics;
                const bits: usize = @bitCast(l);
                const x: i32 = @as(i16, @bitCast(@as(u16, @truncate(bits))));
                const y: i32 = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16))));
                const hit = if (x >= m.left and y >= m.top and m.width > 0 and m.height > 0)
                    prompt.hit((@as(usize, @intCast(x)) - m.left) / m.width, (@as(usize, @intCast(y)) - m.top) / m.height)
                else
                    null;
                if (msg == c.WM_LBUTTONDOWN) {
                    prompt.pressed = hit;
                    if (hit) |choice| prompt.selected = choice;
                } else {
                    if (hit != null and hit == prompt.pressed) prompt.result = hit;
                    prompt.pressed = null;
                }
            },
            c.WM_MOUSEWHEEL => prompt.scroll(@as(i16, @bitCast(@as(u16, @truncate(w >> 16)))) < 0),
            c.WM_POINTERDOWN, c.WM_POINTERUPDATE, c.WM_POINTERUP, c.WM_CONTEXTMENU, c.WM_CHAR, c.WM_SYSCHAR, c.WM_DEADCHAR, c.WM_SYSDEADCHAR, c.WM_UNICHAR, c.WM_PASTE, c.WM_APPCOMMAND, c.WM_IME_CHAR, c.WM_IME_STARTCOMPOSITION, c.WM_IME_COMPOSITION, c.WM_IME_ENDCOMPOSITION, c.WM_MOUSEMOVE, c.WM_LBUTTONDBLCLK, c.WM_RBUTTONDOWN, c.WM_RBUTTONUP, c.WM_RBUTTONDBLCLK, c.WM_MBUTTONDOWN, c.WM_MBUTTONUP, c.WM_MBUTTONDBLCLK, c.WM_XBUTTONDOWN, c.WM_XBUTTONUP, c.WM_XBUTTONDBLCLK, c.WM_MOUSEHWHEEL => return true,
            else => return false,
        }
        if (self.hwnd != null) _ = c.InvalidateRect(self.hwnd, null, 0);
        return true;
    }

    fn useLink(self: *Window, uri: []const u8, copy_only: bool) !bool {
        if (copy_only) {
            try self.clipboard.write(allocator, uri);
            return true;
        }
        if (!Terminal.isWebLink(uri)) return error.UnsupportedLink;
        if (self.settings.url_launch) |template| {
            var temp = std.heap.ArenaAllocator.init(allocator);
            defer temp.deinit();
            const a = temp.allocator();
            const line = try Regex.urlCommand(a, template, uri);
            const prompt = try std.unicode.utf8ToUtf16LeAllocZ(a, line);
            if (self.confirm(.launcher, prompt))
                try self.pipes.start(line, &.{}, null, self.settings.environment);
            return true;
        }
        const target = try std.unicode.utf8ToUtf16LeAllocZ(allocator, uri);
        defer allocator.free(target);
        if (self.confirm(.link, target)) {
            if (@intFromPtr(c.ShellExecuteW(self.hwnd, wide("open"), target.ptr, null, null, c.SW_SHOWNORMAL)) <= 32)
                return error.OpenLinkFailed;
        }
        return true;
    }

    const Clicks = struct {
        count: u8 = 0,
        time: u32 = 0,
        x: i32 = 0,
        y: i32 = 0,

        fn press(self: *Clicks, l: c.LPARAM, double: bool, now: u32) u8 {
            const bits: usize = @bitCast(l);
            const x: i32 = @as(i16, @bitCast(@as(u16, @truncate(bits))));
            const y: i32 = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16))));
            const nearby = now -% self.time <= c.GetDoubleClickTime() and
                @abs(x - self.x) * 2 <= c.GetSystemMetrics(c.SM_CXDOUBLECLK) and
                @abs(y - self.y) * 2 <= c.GetSystemMetrics(c.SM_CYDOUBLECLK);
            const count: u8 = if (nearby and self.count >= 2) self.count +| 1 else if (double) 2 else 1;
            self.* = .{ .count = count, .time = now, .x = x, .y = y };
            return count;
        }
    };

    const DragAction = enum { start, block, extend, tick, word, token, quote, row, adjust, adjust_cell };

    fn stopEdgeScroll(self: *Window) void {
        if (self.edge_position != null) _ = c.KillTimer(self.hwnd, 5);
        self.edge_position = null;
    }

    fn drag(self: *Window, l: c.LPARAM, action: DragAction) !void {
        // ReleaseCapture can synchronously re-enter the window procedure.
        var cancelled = false;
        defer if (cancelled) {
            self.finishDrag();
            if (self.hwnd != null and c.GetCapture() == self.hwnd) _ = c.ReleaseCapture();
        };
        const bits: usize = @bitCast(l);
        const px: i16 = @bitCast(@as(u16, @truncate(bits)));
        const py: i16 = @bitCast(@as(u16, @truncate(bits >> 16)));
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        const m = self.renderer.metrics;
        if (action == .extend or action == .tick) {
            if (self.anchor != null and self.drag_generation != self.terminal.screenGeneration()) {
                cancelled = true;
                self.clicks.count = 0;
                return;
            }
            const y = @as(i32, py) - m.top;
            const bottom = @as(i32, self.grid_rows) * m.height;
            const distance = if (y < 0) -y else y - bottom + 1;
            if (self.anchor == null or distance <= 0 or !self.terminal.canScroll(y < 0)) {
                self.stopEdgeScroll();
                if (action == .tick) return;
            } else if (action == .tick) {
                if (!self.right_drag) {
                    if (self.quote_drag) {
                        self.drag_unit = try self.terminal.beginExtension(self.drag_tip orelse return error.SelectionFailed, self.drag_unit, false) orelse return error.SelectionFailed;
                    } else try self.terminal.trackAnchor(self.anchor.?);
                    self.right_drag = true;
                }
                const speed = @min(8, 1 + @divTrunc(distance - 1, m.height));
                try self.terminal.scroll(.{ .lines = if (y < 0) -speed else speed });
                self.drag_tip = null;
                _ = c.InvalidateRect(self.hwnd, null, 0);
            } else if (self.edge_position != null or c.SetTimer(self.hwnd, 5, 50, null) != 0) {
                self.edge_position = l;
            }
        }
        const cell = try self.terminal.hitTest((@as(u16, @intCast(@max(px, 0))) -| m.left) / m.width, (@as(u16, @intCast(@max(py, 0))) -| m.top) / m.height);
        errdefer if (action == .adjust or action == .adjust_cell) {
            self.terminal.endExtension();
            self.anchor = null;
            self.right_drag = false;
        };
        if (action != .extend and action != .tick) {
            self.right_drag = action == .adjust or action == .adjust_cell;
            self.quote_drag = action == .quote;
            if (self.right_drag) {
                self.drag_unit = try self.terminal.beginExtension(cell, self.drag_unit, action == .adjust_cell) orelse {
                    self.right_drag = false;
                    return;
                };
            }
            self.anchor = cell;
            self.drag_generation = self.terminal.screenGeneration();
            self.drag_tip = null;
            self.dragged = false;
            self.drag_unit = switch (action) {
                .block => .block,
                .word => .word,
                .token => .token,
                .adjust, .adjust_cell => self.drag_unit,
                .row => .row,
                else => .cell,
            };
            if (action == .start or action == .block) self.terminal.clearSelection();
        }
        if (self.anchor) |anchor| {
            if (self.drag_tip) |previous| {
                if (std.meta.eql(previous, cell)) return;
            }
            if (!std.meta.eql(anchor, cell)) self.clicks.count = 0;
            if (self.right_drag) {
                try self.terminal.extendSelection(cell, self.drag_unit, self.settings.word_breaks);
            } else if (self.quote_drag or self.drag_unit == .row) {
                const quoted = try self.terminal.selectRows(anchor, cell, self.quote_drag, self.settings.word_breaks);
                self.drag_unit = if (quoted) .word else .row;
            } else if (self.drag_unit == .word or self.drag_unit == .token) {
                const breaks = if (self.drag_unit == .token) &Terminal.whitespace else self.settings.word_breaks;
                try self.terminal.selectWords(anchor, cell, breaks);
            } else if (action == .extend) {
                if (!self.dragged and std.meta.eql(cell, anchor)) return;
                self.dragged = true;
                try self.terminal.selectRange(.{ .start = anchor, .end = cell, .rectangle = self.drag_unit == .block });
            }
            self.drag_tip = cell;
        }
        _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn encodePaste(self: *Window, text: []u8, output: []u8, confirmed: bool) ![]const u8 {
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        return self.terminal.paste(text, output, confirmed);
    }

    fn paste(self: *Window, primary: bool) !void {
        // Encoding normalizes line endings in place. Keep the snapshot intact
        // even if a new selection is dispatched during confirmation.
        const text = if (primary)
            try allocator.dupe(u8, self.primary_text orelse return)
        else
            try self.clipboard.read(allocator);
        defer allocator.free(text);
        if (text.len == 0) return;
        if (self.search != null) return self.searchInput(Query.singleLine(text));
        return self.pasteText(text);
    }

    fn pasteText(self: *Window, text: []u8) !void {
        const output = try allocator.alloc(u8, try std.math.add(usize, text.len, 12));
        defer allocator.free(output);
        const bytes = self.encodePaste(text, output, false) catch |err| switch (err) {
            error.ConfirmPaste => blk: {
                const preview = try std.unicode.utf8ToUtf16LeAlloc(allocator, text);
                defer allocator.free(preview);
                if (!self.confirm(.paste, preview)) return;
                break :blk try self.encodePaste(text, output, true);
            },
            else => return err,
        };
        self.send(bytes);
    }

    fn copy(self: *Window) !void {
        try self.copySelection(.clipboard);
    }

    fn copySelection(self: *Window, target: Config.SelectionTarget) !void {
        if (target == .none) return;
        const text = snapshotText(self, allocator, .active_selection) catch |err| switch (err) {
            error.NoSelection => return,
            else => return err,
        };
        errdefer allocator.free(text);
        if (target == .clipboard or target == .both) try self.clipboard.write(allocator, text);
        if (target == .primary or target == .both) {
            if (self.primary_text) |previous| allocator.free(previous);
            self.primary_text = text;
        } else allocator.free(text);
    }

    fn sameArguments(a: Notice.Template, b: Notice.Template) bool {
        if (a.len != b.len) return false;
        for (a, b) |left, right| if (!std.mem.eql(u8, left, right)) return false;
        return true;
    }

    fn sameNotificationBackend(old: *const Config, next: *const Config) bool {
        const command = old.notification_command orelse return next.notification_command == null;
        if (!sameArguments(command, next.notification_command orelse return false) or
            !sameArguments(old.notification_close, next.notification_close) or
            !sameArguments(old.notification_action, next.notification_action) or
            !std.mem.eql(u8, old.working_directory orelse "", next.working_directory orelse "")) return false;
        const previous = old.environment orelse return next.environment == null;
        const current = next.environment orelse return false;
        if (previous.array_hash_map.count() != current.array_hash_map.count()) return false;
        for (previous.array_hash_map.keys(), previous.array_hash_map.values()) |key, value| {
            if (!std.mem.eql(u8, value, current.get(key) orelse return false)) return false;
        }
        return true;
    }

    fn retireNotification(self: *Window, next: *const Config, replacing_script: bool) void {
        if (!self.tray_icon and self.helper == null and self.helper_reply.id == null) return;
        // Helper IDs belong to the command and environment that issued them.
        // Close before replacing the config arena, even with a pending RIS.
        if (self.notice_reset_pending.load(.acquire)) return self.resetNotification();
        if (replacing_script or !next.notifications or
            (next.inhibit_focused and c.GetFocus() == self.hwnd) or
            !sameNotificationBackend(&self.settings, next)) self.dismissNotification(false, true);
    }

    fn removeNotification(self: *Window) void {
        if (self.notice_reset_pending.load(.acquire)) return;
        self.dismissNotification(false, true);
    }

    fn resetNotification(self: *Window) void {
        if (self.helper_reply.id) |id| self.closeExternalNotice(id) catch |err| self.reportFailure("notification close failed", err);
        self.dismissNotification(false, false);
    }

    fn notificationReply(self: *Window, message: *const Terminal.Notification, clicked: bool) void {
        const task = self.task orelse return;
        var buf: [320]u8 = undefined;
        const bytes = message.response(&buf, clicked, if (self.tray_icon or self.helper != null or self.helper_reply.id != null) &self.notification_content else null);
        if (bytes.len > 0) task.send(bytes) catch |err| self.reportFailure("notification reply failed", err);
    }

    fn dismissNotification(self: *Window, clicked: bool, report: bool) void {
        if (self.helper != null or self.helper_reply.id != null) {
            if (self.helper) |*task| task.close();
            self.helper = null;
            self.clearHelperIcon();
            if (!clicked and report) {
                if (self.helper_reply.id) |id| self.closeExternalNotice(id) catch |err| self.reportFailure("notification close failed", err);
            }
            self.helper_reply = .{};
            if (report) self.notificationReply(&self.notification_content, clicked);
            self.notification_content = .{};
            self.notification_deadline = 0;
            _ = c.KillTimer(self.hwnd, 3);
            return;
        }
        if (!self.tray_icon) return;
        var icon = c.NOTIFYICONDATAW{ .cbSize = @sizeOf(c.NOTIFYICONDATAW), .hWnd = self.hwnd, .uID = self.notification_id };
        self.tray_icon = false;
        self.notification_deadline = 0;
        if (self.notification_menu) _ = c.EndMenu();
        if (report) self.notificationReply(&self.notification_content, clicked);
        self.notification_content = .{};
        _ = c.KillTimer(self.hwnd, 3);
        // Deleting the tray icon alone can leave its banner on screen.
        // Withdraw it with an empty szInfo while the icon ID is still valid.
        if (!clicked) {
            icon.uFlags = c.NIF_INFO;
            _ = c.Shell_NotifyIconW(c.NIM_MODIFY, &icon);
        }
        _ = c.Shell_NotifyIconW(c.NIM_DELETE, &icon);
        self.releaseCustomIcon();
    }

    fn releaseCustomIcon(self: *Window) void {
        if (self.custom_icon) |handle| _ = c.DestroyIcon(handle);
        self.custom_icon = null;
    }

    fn loadCustomIcon(self: *Window, serial: u64) c.HICON {
        if (serial == 0) return null;
        c.AcquireSRWLockExclusive(&self.lock);
        if (self.terminal.notificationSymbol(serial)) |symbol| {
            c.ReleaseSRWLockExclusive(&self.lock);
            const resource: usize = switch (symbol) {
                .@"error" => 32513,
                .question, .help => 32514,
                .warn, .warning => 32515,
                .info => 32516,
            };
            // MAKEINTRESOURCE IDs may be odd, so use the byte-aligned API.
            const shared = c.LoadIconA(null, @ptrFromInt(resource)) orelse return null;
            return c.CopyIcon(shared);
        }
        const png = blk: {
            defer c.ReleaseSRWLockExclusive(&self.lock);
            break :blk (self.terminal.notificationPng(allocator, serial) catch null) orelse return null;
        };
        defer allocator.free(png);
        return c.CreateIconFromResourceEx(png.ptr, @intCast(png.len), 1, 0x00030000, 32, 32, 0);
    }

    const NotificationAction = enum { ignore, dismiss, activate, menu };

    fn notificationAction(self: *const Window, id: usize, event: isize) NotificationAction {
        if (!self.tray_icon or self.closing.load(.acquire) or self.notification_id != id) return .ignore;
        return switch (event) {
            c.NIN_BALLOONUSERCLICK, c.WM_LBUTTONUP, c.NIN_SELECT, c.NIN_KEYSELECT => .activate,
            c.NIN_BALLOONTIMEOUT, c.NIN_BALLOONHIDE => .dismiss,
            c.WM_RBUTTONUP, c.WM_CONTEXTMENU => if (!self.notification_menu and self.notification_content.buttons.count != 0) .menu else .ignore,
            else => .ignore,
        };
    }

    fn buttonMenu(buttons: *const Terminal.Notification.Buttons) !c.HMENU {
        const menu = c.CreatePopupMenu() orelse return error.NotificationMenu;
        errdefer _ = c.DestroyMenu(menu);
        for (0..buttons.count) |i| {
            // Menu strings use && for a literal ampersand.
            var text: [512]u16 = undefined;
            var n: usize = 0;
            for (buttons.label(i)) |ch| {
                if (ch == '&') {
                    text[n] = '&';
                    n += 1;
                }
                text[n] = ch;
                n += 1;
            }
            text[n] = 0;
            if (c.AppendMenuW(menu, c.MF_STRING, i + 1, &text) == 0) return error.NotificationMenu;
        }
        return menu;
    }

    fn chooseNotificationButton(self: *Window, id: usize) void {
        const menu = buttonMenu(&self.notification_content.buttons) catch |err| return self.reportFailure("notification menu failed", err);
        defer _ = c.DestroyMenu(menu);
        var point: c.POINT = undefined;
        if (c.GetCursorPos(&point) == 0) return;
        self.notification_menu = true;
        const chosen = c.TrackPopupMenu(menu, c.TPM_RETURNCMD | c.TPM_NONOTIFY | c.TPM_RIGHTBUTTON, point.x, point.y, 0, self.hwnd, null);
        self.notification_menu = false;
        // TrackPopupMenu pumps messages: the original notification can expire
        // or be replaced while the user is choosing an action.
        if (chosen <= 0 or chosen > self.notification_content.buttons.count or
            self.notificationAction(id, c.NIN_BALLOONUSERCLICK) != .activate) return;
        self.notification_content.button = @intCast(chosen);
        self.notificationCallback(id, c.NIN_BALLOONUSERCLICK);
    }

    fn notificationCallback(self: *Window, id: usize, event: isize) void {
        if (self.notice_reset_pending.load(.acquire)) return;
        switch (self.notificationAction(id, event)) {
            .ignore => {},
            .dismiss => self.removeNotification(),
            .menu => self.chooseNotificationButton(id),
            .activate => self.activateNotification(),
        }
    }

    fn activateNotification(self: *Window) void {
        if (self.notice_reset_pending.load(.acquire)) return;
        const message = self.notification_content;
        const owner = self.notification_script;
        self.dismissNotification(true, true);
        if (message.focus) {
            if (c.IsIconic(self.hwnd) != 0) _ = c.ShowWindow(self.hwnd, c.SW_RESTORE);
            _ = c.SetForegroundWindow(self.hwnd);
        }
        // Restoring focus can dispatch a reload before control returns.
        if (owner == self.script_generation) self.emitWithMessage(.notificationClick, &message);
    }

    fn notificationBeep(message: *const Terminal.Notification) ?u32 {
        const sound = message.sound();
        if (std.mem.eql(u8, sound, "dialog-error")) return c.MB_ICONERROR;
        if (std.mem.eql(u8, sound, "dialog-warning")) return c.MB_ICONWARNING;
        if (std.mem.eql(u8, sound, "dialog-information")) return c.MB_ICONINFORMATION;
        if (std.mem.eql(u8, sound, "dialog-question")) return c.MB_ICONQUESTION;
        return null;
    }

    fn applicationIcon() c.HICON {
        return c.LoadIconW(c.GetModuleHandleW(null), @ptrFromInt(100));
    }

    fn notificationIcon(self: *const Window, message: Terminal.Notification) c.NOTIFYICONDATAW {
        const urgency: u32 = switch (message.urgency) {
            .low => c.NIIF_NONE,
            .normal => c.NIIF_INFO,
            .critical => c.NIIF_ERROR,
        };
        var icon = c.NOTIFYICONDATAW{
            .cbSize = @sizeOf(c.NOTIFYICONDATAW),
            .hWnd = self.hwnd,
            .uID = self.notification_id,
            .hIcon = applicationIcon(),
            .uFlags = c.NIF_ICON | c.NIF_TIP | c.NIF_INFO | c.NIF_MESSAGE,
            .uCallbackMessage = notification_message,
            .dwInfoFlags = urgency | c.NIIF_RESPECT_QUIET_TIME,
            .szInfo = message.body,
            .szInfoTitle = message.title,
        };
        const name = wide("Termole");
        if (message.silent or notificationBeep(&message) != null) icon.dwInfoFlags |= c.NIIF_NOSOUND;
        if (self.custom_icon) |handle| {
            icon.hIcon = handle;
            icon.hBalloonIcon = handle;
            icon.dwInfoFlags = (icon.dwInfoFlags & ~@as(u32, c.NIIF_ICON_MASK)) | c.NIIF_USER | c.NIIF_LARGE_ICON;
        }
        // Shell_NotifyIcon treats empty szInfo as a request to hide the balloon.
        if (icon.szInfo[0] == 0) {
            @memcpy(icon.szInfo[0..message.title.len], &message.title);
            icon.szInfoTitle[0] = 0;
        }
        @memcpy(icon.szTip[0..name.len], name);
        if (icon.szInfoTitle[0] == 0) @memcpy(icon.szInfoTitle[0 .. name.len + 1], name[0 .. name.len + 1]);
        return icon;
    }

    fn closeExternalNotice(self: *Window, id: u32) !void {
        if (self.settings.notification_close.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const values = Notice.Values{ .message = &self.notification_content, .id = id };
        const line = try values.command(arena.allocator(), self.settings.notification_close, &.{});
        try self.pipes.start(line, &.{}, null, self.settings.environment);
    }

    fn clearHelperIcon(self: *Window) void {
        if (self.helper_icon) |file| file.remove() catch |err| self.reportFailure("notification icon cleanup failed", err);
        self.helper_icon = null;
    }

    fn helperIcon(self: *Window, a: std.mem.Allocator, serial: u64) ![]const u8 {
        const png = blk: {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            if (self.terminal.notificationSymbol(serial)) |symbol| return @tagName(symbol);
            break :blk (try self.terminal.notificationPng(a, serial)) orelse return "";
        };
        const file = try Notice.IconFile.create(self.source.io, png);
        self.helper_icon = file;
        errdefer self.clearHelperIcon();
        return std.unicode.utf16LeToUtf8Alloc(a, file.path);
    }

    fn startExternalNotice(self: *Window, message: Terminal.Notification, command: Notice.Template, replaces: u32) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var title: [1024]u16 = undefined;
        const len = c.GetWindowTextW(self.hwnd, &title, title.len);
        errdefer self.clearHelperIcon();
        const icon = if (message.icon_serial != 0 and Notice.needsIcon(command)) self.helperIcon(a, message.icon_serial) catch |err| blk: {
            self.reportFailure("notification icon unavailable", err);
            break :blk "";
        } else "";
        const values = Notice.Values{
            .message = &message,
            .id = replaces,
            .app = if (self.effectiveAppId()) |app| try std.unicode.utf16LeToUtf8Alloc(a, app) else "Termole",
            .window = try std.unicode.utf16LeToUtf8Alloc(a, title[0..@intCast(len)]),
            .icon = icon,
        };
        const line = try values.command(a, command, self.settings.notification_action);
        self.helper = try @import("session").External.spawn(line, self.settings.working_directory, null, false, .{ .base = self.settings.client_environment, .overrides = self.settings.environment });
        self.notification_content = message;
        const delay = message.timeout_ms orelse 30000;
        self.notification_deadline = if (delay == 0) 0 else c.GetTickCount64() + delay;
        if (delay != 0 and c.SetTimer(self.hwnd, 3, delay, null) == 0) self.removeNotification();
    }

    fn pollNotice(self: *Window) void {
        const task = if (self.helper) |*t| t else return;
        if (self.notice_reset_pending.load(.acquire)) return;
        if (!task.ready()) return;
        const done = task.poll() catch |err| {
            self.reportFailure("notification helper failed", err);
            self.removeNotification();
            return;
        };
        const action = self.helper_reply.feed(task.stdout.bytes.items, done, self.notification_content.buttons.count);
        task.stdout.bytes.clearRetainingCapacity();
        task.stderr.bytes.clearRetainingCapacity();
        if (action) |button| {
            self.notification_content.button = button;
            self.activateNotification();
            return;
        }
        if (done) {
            if (task.code != 0 or self.helper_reply.id == null) {
                if (task.code != 0) {
                    var buf: [80]u8 = undefined;
                    self.diagnostic(std.fmt.bufPrint(&buf, "notification helper exited ({d})", .{task.code orelse 1}) catch unreachable);
                }
                self.removeNotification();
            } else {
                task.close();
                self.helper = null;
            }
        }
    }

    fn notify(self: *Window, message: Terminal.Notification, owner: ?u64) void {
        const replaces = self.helper_reply.id orelse 0;
        const same = message.matches(&self.notification_content);
        self.dismissNotification(false, !same);
        self.notification_script = owner;
        if (self.settings.notification_command) |command| {
            if (command.len == 0) return self.notificationReply(&message, false);
            self.startExternalNotice(message, command, if (same) replaces else 0) catch |err| {
                self.reportFailure("notification launch failed", err);
                self.notificationReply(&message, false);
            };
            return;
        }
        self.notification_id +%= 1;
        if (self.notification_id == 0) self.notification_id = 1;
        self.custom_icon = self.loadCustomIcon(message.icon_serial);
        var icon = self.notificationIcon(message);
        self.tray_icon = c.Shell_NotifyIconW(c.NIM_ADD, &icon) != 0;
        if (self.tray_icon) {
            self.notification_content = message;
            if (notificationBeep(&message)) |kind| {
                var state: c.QUERY_USER_NOTIFICATION_STATE = undefined;
                if (c.SHQueryUserNotificationState(&state) == 0 and state == c.QUNS_ACCEPTS_NOTIFICATIONS) _ = c.MessageBeep(kind);
            }
        } else {
            self.releaseCustomIcon();
            self.notificationReply(&message, false);
        }
        const delay = message.timeout_ms orelse 30000;
        self.notification_deadline = if (delay == 0) 0 else c.GetTickCount64() + delay;
        if (self.tray_icon and delay != 0 and c.SetTimer(self.hwnd, 3, delay, null) == 0) self.removeNotification();
    }

    fn syncFocus(self: *Window, focused: bool) void {
        self.clipboard_reset +%= 1;
        if (self.clipboard_prompt) self.cancelModal();
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        self.terminal.setFocused(focused);
        self.terminal.clipboardPolicy(if (focused) self.settings.osc52 else .disabled);
    }

    fn clipboardSource(self: *Window, request: Terminal.ClipboardRequest) ?u8 {
        const alternate = request.alternate orelse return request.target;
        for ([_]u8{ request.target, alternate }) |target| {
            if (if (target == 'c') self.clipboard.hasText() else self.primary_text != null) return target;
        }
        return null;
    }

    fn exchangeClipboard(self: *Window, request: Terminal.ClipboardRequest) !?[]u8 {
        const system = request.target == 'c';
        if (request.text) |value| {
            const pending = if (!system or request.alternate != null) try allocator.dupe(u8, value) else null;
            errdefer if (pending) |next| allocator.free(next);
            if (system or request.alternate != null) try self.clipboard.write(allocator, value);
            if (pending) |next| {
                if (self.primary_text) |old| allocator.free(old);
                self.primary_text = next;
            }
            return null;
        }
        const limit = 65536;
        const value = if (system) try self.clipboard.readLimited(allocator, limit) else self.primary_text orelse "";
        defer if (system) allocator.free(value);
        if (value.len > limit) return error.ClipboardReplyTooLarge;
        const encoder = std.base64.standard.Encoder;
        const end: []const u8 = if (request.bel) "\x07" else "\x1b\\";
        const payload_end = 7 + encoder.calcSize(value.len);
        const reply = try allocator.alloc(u8, payload_end + end.len);
        @memcpy(reply[0..7], "\x1b]52;c;");
        reply[5] = request.target;
        _ = encoder.encode(reply[7..payload_end], value);
        @memcpy(reply[payload_end..], end);
        return reply;
    }

    fn confirmClipboard(self: *Window, kind: Confirmation.Kind) bool {
        if (self.confirmation != .idle) return false;
        self.clipboard_prompt = true;
        defer self.clipboard_prompt = false;
        return self.confirm(kind, &.{});
    }

    fn clipboardCurrent(self: *const Window, reset: u64) bool {
        return reset == self.clipboard_reset and !self.notice_reset_pending.load(.acquire) and !self.closing.load(.acquire);
    }

    fn processClipboard(self: *Window, requests: []const Terminal.ClipboardRequest, reset: u64) !void {
        for (requests) |queued| {
            var request = queued;
            if (!self.clipboardCurrent(reset) or c.GetFocus() != self.hwnd) return;
            if (request.text == null) {
                // Pin the source before prompting. Never fall back to another
                // source after the user grants access.
                request.target = self.clipboardSource(request) orelse continue;
                request.alternate = null;
                if (!self.confirmClipboard(if (request.target == 'c') .clipboard else .primary)) return;
                if (!self.clipboardCurrent(reset) or c.GetFocus() != self.hwnd or (self.settings.osc52 != .enabled and self.settings.osc52 != .@"paste-enabled")) return;
            }
            if (try self.exchangeClipboard(request)) |reply| {
                defer allocator.free(reply);
                // Windows delayed clipboard rendering can dispatch messages.
                // Serialize the final check and enqueue with the VT reader.
                c.AcquireSRWLockShared(&self.lock);
                defer c.ReleaseSRWLockShared(&self.lock);
                if (!self.clipboardCurrent(reset)) return;
                try (self.task orelse return).send(reply);
                // The modal prompt changes focus, invalidating the rest of this batch.
                return;
            }
        }
    }

    fn flashScreen(self: *Window, duration: u32) void {
        if (c.SetTimer(self.hwnd, 2, duration, null) == 0) return;
        self.flashing = true;
        _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn effectiveAppId(self: *const Window) ?[:0]const u16 {
        if (self.app_override) |*id| return std.mem.sliceTo(id, 0);
        return self.settings.app_id;
    }

    fn applyAppId(self: *Window, id: Terminal.AppId) !void {
        const next: ?[:0]const u16 = if (id[0] == 0) self.settings.app_id else std.mem.sliceTo(&id, 0);
        if (!std.mem.eql(u16, self.effectiveAppId() orelse &.{}, next orelse &.{}))
            try setAppId(self.hwnd, next);
        self.app_override = if (id[0] == 0) null else id;
    }

    fn sendReplies(self: *Window, bytes: []const u8) void {
        if (bytes.len != 0) (self.task orelse return).send(bytes) catch |err| self.logError("terminal reply failed ({s})", .{@errorName(err)});
    }

    fn handleAlerts(self: *Window) void {
        // A modal clipboard prompt can dispatch a reload after takeAlerts.
        const generation = self.script_generation;
        c.AcquireSRWLockExclusive(&self.lock);
        const alerts = self.terminal.takeAlerts();
        var requests = self.terminal.takeClipboard();
        defer requests.clear();
        self.alert_pending = false;
        self.notice_reset_pending.store(false, .release);
        c.ReleaseSRWLockExclusive(&self.lock);
        if (alerts.reset_before.count() != 0) {
            self.clipboard_reset +%= 1;
            if (self.clipboard_prompt) self.cancelModal();
        }
        const reset = self.clipboard_reset;
        if (alerts.app_id) |id| self.applyAppId(id) catch |err| self.logError("OSC 176 failed ({s})", .{@errorName(err)});
        if (alerts.ime) |enabled| {
            self.ime_enabled = enabled;
            self.syncIme();
        }
        self.sendReplies(alerts.replySegment(0));
        self.processClipboard(requests.items[0..requests.count], reset) catch |err| self.logError("OSC 52 failed ({s})", .{@errorName(err)});
        for (alerts.shell.items[0..alerts.shell.count]) |item| {
            if (generation != self.script_generation) break;
            const kind: script.Event.Kind = switch (item.kind) {
                inline else => |tag| @field(script.Event.Kind, @tagName(tag)),
            };
            self.emitEvent(.{ .kind = kind, .exit_code = item.exit_code, .detail = alerts.shell.detail(item) }, null);
        }
        const now = c.GetTickCount64();
        const focused = c.GetFocus() == self.hwnd;
        const cfg = &self.settings;
        var bell_message: ?Terminal.Notification = null;
        if (alerts.flash) self.flashScreen(50);
        if (alerts.ring and now >= self.next_bell) {
            self.next_bell = now + 200;
            if (alerts.script_ring and generation == self.script_generation) self.emit(.bell);
            if (cfg.bell_system) _ = c.MessageBeep(c.MB_OK);
            if (cfg.bell_visual) self.flashScreen(150);
            if (cfg.bell_urgent and !focused) {
                var info = c.FLASHWINFO{ .cbSize = @sizeOf(c.FLASHWINFO), .hwnd = self.hwnd, .dwFlags = c.FLASHW_TRAY, .uCount = 3 };
                _ = c.FlashWindowEx(&info);
            }
            if (cfg.bell_notify) {
                bell_message = .{};
                const body = wide("Terminal bell");
                @memcpy(bell_message.?.body[0..body.len], body);
            }
            if (cfg.bell_command) |command| {
                if ((!focused or cfg.bell_command_focused) and now >= self.next_command) {
                    self.next_command = now + 1000;
                    self.pipes.start(command, &.{}, null, self.settings.environment) catch |err| self.logError("bell command failed ({s})", .{@errorName(err)});
                }
            }
        }
        for (0..alerts.count) |index| {
            if (alerts.reset_before.isSet(index)) self.resetNotification();
            const request = &alerts.notification(index);
            switch (request.action) {
                .alive => self.notificationReply(request, false),
                .close => if (request.matches(&self.notification_content)) self.dismissNotification(false, true),
                .show => {
                    bell_message = null;
                    self.showNotification(request, focused, now, index >= alerts.script_start and generation == self.script_generation);
                },
            }
            self.sendReplies(alerts.replySegment(index + 1));
        }
        if (alerts.reset_before.isSet(alerts.count)) self.resetNotification();
        if (bell_message) |*message| self.showNotification(message, focused, now, alerts.script_ring and generation == self.script_generation);
    }

    fn showNotification(self: *Window, request: *const Terminal.Notification, focused: bool, now: u64, emit_script: bool) void {
        const visible = c.IsWindowVisible(self.hwnd) != 0 and c.IsIconic(self.hwnd) == 0;
        if (self.settings.notifications and request.allowed(self.settings.inhibit_focused, focused, visible) and now >= self.next_notification) {
            self.next_notification = now + 1000;
            if (emit_script) self.emitWithMessage(.notification, request);
            self.notify(request.*, if (emit_script) self.script_generation else null);
        }
    }

    fn scheduleAlerts(self: *Window) void {
        if (self.terminal.notificationResetPending()) self.notice_reset_pending.store(true, .release);
        if (self.terminal.hasAlerts() and !self.alert_pending)
            self.alert_pending = c.PostMessageW(self.hwnd, alert_message, 0, 0) != 0;
    }

    pub fn write(self: *Window, data: []const u8) void {
        c.AcquireSRWLockExclusive(&self.lock);
        self.terminal.write(data);
        if (data.len != 0) self.blink_activity = true;
        self.scheduleAlerts();
        if (self.terminal.takeTitleChange() and !self.title_pending)
            self.title_pending = c.PostMessageW(self.hwnd, title_message, 0, 0) != 0;
        const delayed = self.batch.schedule();
        c.ReleaseSRWLockExclusive(&self.lock);
        if (!delayed) _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn flushOutput(self: *Window) void {
        c.AcquireSRWLockExclusive(&self.lock);
        const ready = self.batch.due != 0 and !self.batch.arm(RenderBatch.now());
        c.ReleaseSRWLockExclusive(&self.lock);
        if (ready) {
            _ = c.InvalidateRect(self.hwnd, null, 0);
            _ = c.UpdateWindow(self.hwnd);
        }
    }

    pub fn failed(self: *Window, code: u32) void {
        _ = c.PostMessageW(self.hwnd, read_failure_message, code, 0);
        _ = c.PostMessageW(self.hwnd, c.WM_CLOSE, 0, 0);
    }

    fn endLinks(self: *Window) void {
        if (self.links) |*mode| {
            mode.arena.deinit();
            self.links = null;
            self.syncIme();
            if (self.hwnd != null) _ = c.InvalidateRect(self.hwnd, null, 0);
        }
    }

    fn startLinks(self: *Window, action: Links.Action) !void {
        return self.startHints(action, null);
    }

    fn startHints(self: *Window, action: Links.Action, rule: ?Regex.Rule) !void {
        if (self.search != null or self.links != null) return;
        var mode = Links{ .action = action };
        errdefer mode.arena.deinit();
        {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            try mode.collect(self.terminal, &self.view, &self.settings, rule);
        }
        if (mode.items.items.len == 0) return mode.arena.deinit();
        self.links = mode;
        self.syncIme();
        if (self.hwnd != null) _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn linkKey(self: *Window, chord: @import("bindings.zig").Chord) !void {
        return self.linkInput(chord, null, false);
    }

    fn linkInput(self: *Window, chord: @import("bindings.zig").Chord, scalar: ?u21, altgr: bool) !void {
        const key = chord.vk;
        const mode = &self.links.?;
        defer if (self.hwnd != null) {
            _ = c.InvalidateRect(self.hwnd, null, 0);
        };
        const op_override = if (chord.keypad) self.settings.url_bindings.lookup(chord) else null;
        var fallback = chord;
        fallback.keypad = false;
        if (op_override orelse self.settings.url_bindings.lookup(fallback)) |op| {
            switch (op) {
                .cancel => self.endLinks(),
                .@"toggle-url-visible" => try mode.toggleUri(),
            }
            return;
        }
        if (chord.super or (!altgr and (chord.ctrl or chord.alt))) return;
        if (key == c.VK_BACK) {
            mode.used -|= 1;
            return;
        }
        const letter: u16 = blk: {
            if (scalar) |cp| {
                if (Config.labelUnit(cp)) |unit| {
                    if (std.mem.indexOfScalar(u16, mode.alphabet, unit) != null) break :blk unit;
                }
            }
            // Keep the original A-Z and digit shortcuts on other layouts.
            // Never interpret an arbitrary virtual key number as punctuation.
            if (altgr) return;
            const ascii = if (key >= c.VK_NUMPAD0 and key <= c.VK_NUMPAD9)
                key - @as(u8, c.VK_NUMPAD0) + '0'
            else if ((key >= 'A' and key <= 'Z') or (key >= '0' and key <= '9')) key else return;
            if (std.mem.indexOfScalar(u16, mode.alphabet, ascii) == null) return;
            break :blk ascii;
        };
        mode.prefix[mode.used] = letter;
        for (mode.items.items) |item| {
            if (!std.mem.startsWith(u16, item.label, mode.prefix[0 .. mode.used + 1])) continue;
            mode.used += 1;
            if (mode.used < item.label.len) return;
            mode.used = 0;
            if (mode.launcher) |template| {
                var temp = std.heap.ArenaAllocator.init(allocator);
                defer temp.deinit();
                const line = try Regex.command(temp.allocator(), template, item.uri);
                self.endLinks();
                const prompt = try std.unicode.utf8ToUtf16LeAllocZ(temp.allocator(), line);
                if (self.confirm(.command, prompt))
                    try self.pipes.start(line, &.{}, null, self.settings.environment);
                return;
            }
            const copy_only = mode.action == .copy;
            // A modal dialog can dispatch resize messages that release the snapshot.
            const uri = try allocator.dupe(u8, item.uri);
            defer allocator.free(uri);
            if (mode.action != .persistent) self.endLinks();
            _ = try self.useLink(uri, copy_only);
            if (copy_only and chord.shift and self.settings.uppercase_insert) try self.pasteText(uri);
            return;
        }
    }

    fn updateBlink(self: *Window, interval: u32, text: bool, restart: bool) void {
        if (interval != self.blink_interval or (restart and interval != 0)) {
            if (self.blink_interval != 0) _ = c.KillTimer(self.hwnd, 1);
            self.blink_interval = 0;
            self.blink_hidden = false;
            if (interval != 0) {
                self.blink_due = c.GetTickCount64() + interval;
                if (c.SetTimer(self.hwnd, 1, interval, null) != 0) self.blink_interval = interval;
            }
        }
        if (text != self.text_blink_active) {
            if (!text) _ = c.KillTimer(self.hwnd, 6);
            self.text_blink_active = text and c.SetTimer(self.hwnd, 6, 500, null) != 0;
            self.view.blink_dim = false;
        }
    }

    fn paint(self: *Window) !void {
        var measurement = FrameTimer.begin(&self.settings);
        const timer = if (measurement) |*value| value else null;
        var title: [1024]u16 = undefined;
        var overlay = Overlay{ .timer = timer, .prompt = self.prompt };
        if (self.renderer.metrics.caption != 0) {
            overlay.title = title[0..@intCast(c.GetWindowTextW(self.hwnd, &title, title.len))];
            overlay.maximized = c.IsZoomed(self.hwnd) != 0;
            for ([_]usize{ 4, 2, 1 }, 0..) |idx, i| overlay.buttons[i] = self.settings.activeColors().palette[idx] orelse self.builtin_palette[idx];
        }
        var rendered = false;
        defer if (rendered and (self.settings.render_timer == .log or self.settings.render_timer == .both)) {
            if (timer) |value| value.report(self.peer);
        };
        if (self.links) |*mode| {
            if (self.prompt) |p| p.layout(self.view.columns, self.view.state.rows) catch {
                self.cancelModal();
                return;
            };
            self.updateBlink(0, false, false);
            overlay.links = mode;
            try self.renderer.paint(self.hwnd, mode.cells, &self.view, null, &self.settings, overlay, self.flashing);
            rendered = true;
            return;
        }
        // Detach the arena so a nested paint cannot reset the outer frame.
        var arena = self.view.frame;
        self.view.frame = std.heap.ArenaAllocator.init(allocator);
        defer {
            _ = arena.reset(.{ .retain_with_limit = 1024 * 1024 });
            self.view.frame.deinit();
            self.view.frame = arena;
        }
        var images: []const Terminal.Bitmap = &.{};
        defer Terminal.releaseBitmaps(images);
        var shape: Terminal.Pointer = undefined;
        var restart_blink: bool = undefined;
        const cursor = blk: {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            self.batch.cancel();
            const delay = try self.terminal.renderDelay(c.GetTickCount64());
            if (delay != 0 and self.prompt == null and self.search == null and c.SetTimer(self.hwnd, 8, delay, null) != 0) return;
            if (self.search) |*search| {
                if (!self.search_pending and self.query.text.items.len != 0 and search.stale())
                    self.search_pending = c.SetTimer(self.hwnd, 10, 150, null) != 0;
            }
            images = try self.terminal.acquireBitmaps(arena.allocator(), self.renderer.metrics.height);
            const cursor = try self.terminal.cursor();
            try self.terminal.beginFrame(&self.view);
            restart_blink = self.blink_activity;
            self.blink_activity = false;
            shape = self.terminal.pointerShape();
            break :blk cursor;
        };
        if (shape != self.pointer_shape) {
            self.pointer_shape = shape;
            if (self.hidden_pointer == null and self.clientPointer() != null) self.applyPointer();
        }
        const cells = try self.view.finish(arena.allocator());
        const focused = c.GetFocus() == self.hwnd;
        const interval = if (cursor != null and self.view.cursor_blink and focused and self.search == null) self.settings.blink_rate else 0;
        self.updateBlink(interval, self.view.has_blink and self.view.intensity.dim_amount > 1, restart_blink);
        if (!focused and self.settings.unfocused_style == .hollow) self.view.cursor_style = .hollow;
        const hide = self.blink_hidden or (!focused and self.settings.unfocused_style == .none);
        var codepoint: [9]u16 = undefined;
        const box = if (self.unicode_input) |entry| entry.box(&codepoint) else if (self.search) |search| try SearchBox.init(arena.allocator(), &self.query, search.position, search.total) else null;
        overlay.images = images;
        overlay.search = box;
        if (self.prompt) |p| p.layout(self.view.columns, self.view.state.rows) catch {
            self.cancelModal();
            return;
        };
        try self.renderer.paint(self.hwnd, cells, &self.view, if (hide or box != null) null else cursor, &self.settings, overlay, self.flashing);
        rendered = true;
    }

    fn mouseMods(w: c.WPARAM) u4 {
        var mods: u4 = 0;
        if (w & c.MK_SHIFT != 0) mods |= MouseBindings.shift;
        if (w & c.MK_CONTROL != 0) mods |= MouseBindings.ctrl;
        if (c.GetKeyState(c.VK_MENU) < 0) mods |= MouseBindings.alt;
        if (c.GetKeyState(c.VK_LWIN) < 0 or c.GetKeyState(c.VK_RWIN) < 0) mods |= MouseBindings.super;
        return mods;
    }

    fn pointer(self: *Window, msg: c.UINT, w: c.WPARAM, l: c.LPARAM, wheel: ?Mouse.Button) !bool {
        const shift = w & c.MK_SHIFT != 0;
        if (self.anchor != null or (self.captured.first() == null and (self.search != null or self.settings.mouse_bindings.bypass(mouseMods(w))))) return false;
        const bits: usize = @bitCast(l);
        var point = c.POINT{
            .x = @as(i16, @bitCast(@as(u16, @truncate(bits)))),
            .y = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))),
        };
        if (wheel != null and c.ScreenToClient(self.hwnd, &point) == 0) return error.InvalidPosition;
        const ev = (Mouse.Event{
            .action = switch (msg) {
                c.WM_MOUSEMOVE => .motion,
                c.WM_LBUTTONUP, c.WM_RBUTTONUP, c.WM_MBUTTONUP, c.WM_XBUTTONUP => .release,
                else => .press,
            },
            .button = switch (msg) {
                c.WM_MOUSEWHEEL, c.WM_MOUSEHWHEEL => wheel,
                c.WM_MOUSEMOVE => self.captured.first(),
                c.WM_RBUTTONDOWN, c.WM_RBUTTONUP, c.WM_RBUTTONDBLCLK => .right,
                c.WM_MBUTTONDOWN, c.WM_MBUTTONUP, c.WM_MBUTTONDBLCLK => .middle,
                c.WM_XBUTTONDOWN, c.WM_XBUTTONUP, c.WM_XBUTTONDBLCLK => if (buttonFor(msg, w) == .BTN_EXTRA) .extra else .side,
                else => .left,
            },
            .x = point.x - self.renderer.metrics.left,
            .y = point.y - self.renderer.metrics.top,
            .ctrl = w & c.MK_CONTROL != 0,
            .alt = c.GetKeyState(c.VK_MENU) < 0,
            .shift = shift,
        }).withFocus(c.GetFocus() == self.hwnd);
        if (ev.action == .release) {
            if (!self.captured.contains(ev.button.?)) return false;
            self.captured.release(ev.button.?);
            if (self.captured.first() == null and c.GetCapture() == self.hwnd) _ = c.ReleaseCapture();
        }
        var buf: [128]u8 = undefined;
        const report = blk: {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            break :blk try self.mouse.encode(self.terminal.handle, ev, &buf);
        };
        const bytes = report orelse return false;
        if (wheel == null) self.last_pointer = ev;
        if (ev.action == .press and wheel == null) {
            self.captured.press(ev.button.?);
            if (c.GetCapture() != self.hwnd) _ = c.SetCapture(self.hwnd);
        }
        if (bytes.len != 0) try (self.task orelse return true).send(bytes);
        return true;
    }

    fn cancelMouseCapture(self: *Window) !void {
        const held = self.captured;
        self.captured = .{};
        if (held.count == 0) return;
        const task = self.task orelse return;
        // WM_CAPTURECHANGED carries the new HWND, not a pointer position.
        // Queue all releases together before a later physical up can arrive.
        var event = self.last_pointer.withFocus(c.GetFocus() == self.hwnd);
        event.action = .release;
        var reports: [5 * 128]u8 = undefined;
        var used: usize = 0;
        {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            for (held.buttons[0..held.count]) |button| {
                event.button = button;
                const bytes = try self.mouse.encode(self.terminal.handle, event, reports[used..][0..128]) orelse break;
                used += bytes.len;
            }
        }
        if (used != 0) try task.send(reports[0..used]);
    }

    fn focus(self: *Window, gained: bool) !void {
        // An owned prompt takes focus within the same modal operation. The
        // owner still disables OSC 52 until it actually regains focus.
        const internal = if (active) |child| child.parent == self else false;
        if (!gained and !internal) {
            self.clipboard_reset +%= 1;
            if (self.clipboard_prompt) self.cancelModal();
        }
        if (gained and !self.notification_content.allowed(self.settings.inhibit_focused, true, true)) self.removeNotification();
        var buf: [8]u8 = undefined;
        const bytes = blk: {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            self.terminal.clipboardPolicy(if (gained) self.settings.osc52 else .disabled);
            break :blk try self.terminal.focus(gained, &buf);
        };
        self.emit(if (gained) .focus else .blur);
        if (bytes.len != 0) try (self.task orelse return).send(bytes);
    }

    fn buttonFor(msg: c.UINT, w: c.WPARAM) MouseBindings.Button {
        return switch (msg) {
            c.WM_XBUTTONDOWN, c.WM_XBUTTONUP, c.WM_XBUTTONDBLCLK => if (w >> 16 == c.XBUTTON2) .BTN_EXTRA else .BTN_SIDE,
            c.WM_RBUTTONDOWN, c.WM_RBUTTONUP, c.WM_RBUTTONDBLCLK => .BTN_RIGHT,
            c.WM_MBUTTONDOWN, c.WM_MBUTTONUP, c.WM_MBUTTONDBLCLK => .BTN_MIDDLE,
            else => .BTN_LEFT,
        };
    }

    fn wheelTarget(self: *Window, mods: u4, scroll_lines: bool) !WheelDelta.Target {
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        if (self.anchor == null and self.search == null and
            (!self.settings.mouse_bindings.bypass(mods) or self.captured.first() != null) and
            try Mouse.trackingEnabled(self.terminal.handle)) return .tracking;
        if (!scroll_lines) return .binding;
        return if (try self.terminal.isAlternate()) .alternate else .primary;
    }

    fn scrollMouseLines(self: *Window, lines: i32) !void {
        if (lines == 0) return;
        const sequence = blk: {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            break :blk try self.keyboard.alternateScroll(self.terminal, allocator, lines);
        };
        if (sequence) |bytes| {
            defer allocator.free(bytes);
            if (bytes.len > 0 and self.search == null) self.send(bytes);
        } else self.scroll(.{ .lines = lines });
    }

    fn localMouse(self: *Window, button: MouseBindings.Button, binding: MouseBindings.Match, l: c.LPARAM) !void {
        const action = binding.action;
        const gesture: DragAction = switch (action) {
            .@"select-begin" => .start,
            .@"select-begin-block" => .block,
            .@"select-word" => .word,
            .@"select-word-whitespace" => .token,
            .@"select-quote" => .quote,
            .@"select-row" => .row,
            .@"select-extend" => .adjust,
            .@"select-extend-character-wise" => .adjust_cell,
            .@"scrollback-up-mouse", .@"scrollback-down-mouse" => {
                self.scroll_fraction += if (action == .@"scrollback-up-mouse") -self.settings.multiplier else self.settings.multiplier;
                const lines: i32 = @intFromFloat(self.scroll_fraction);
                self.scroll_fraction -= @floatFromInt(lines);
                return self.scrollMouseLines(lines);
            },
            else => return self.performTarget(action, binding.command),
        };
        if (self.anchor != null or self.search != null) return;
        var position = l;
        const wheel = MouseBindings.isWheel(button);
        if (wheel) {
            const bits: usize = @bitCast(l);
            var point = c.POINT{ .x = @as(i16, @bitCast(@as(u16, @truncate(bits)))), .y = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))) };
            if (c.ScreenToClient(self.hwnd, &point) == 0) return error.InvalidPosition;
            position = (@as(isize, point.y) << 16) | @as(u16, @truncate(@as(u32, @bitCast(point.x))));
        }
        self.drag_button = button;
        try self.drag(position, gesture);
        if (self.anchor == null) return;
        if (wheel) {
            self.finishDrag();
            try self.copySelection(self.settings.selection_target);
        } else _ = c.SetCapture(self.hwnd);
    }

    fn finishDrag(self: *Window) void {
        self.stopEdgeScroll();
        if (self.right_drag) {
            c.AcquireSRWLockExclusive(&self.lock);
            self.terminal.endExtension();
            c.ReleaseSRWLockExclusive(&self.lock);
            self.right_drag = false;
        }
        self.anchor = null;
    }

    fn shellDirectory(self: *Window, a: std.mem.Allocator) !?[]const u8 {
        const report = blk: {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            break :blk try self.terminal.reportedDirectory(a);
        };
        if (report) |uri| {
            var name: [256]u16 = undefined;
            var len: u32 = name.len;
            const host = if (c.GetComputerNameW(&name, &len) != 0) try std.unicode.utf16LeToUtf8Alloc(a, name[0..len]) else "";
            if (try localDirectory(a, uri, host)) |path| {
                if (std.Io.Dir.cwd().openDir(self.source.io, path, .{})) |dir| {
                    dir.close(self.source.io);
                    return path;
                } else |_| {}
            }
        }
        return null;
    }

    fn spawnTerminal(self: *Window, child: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const directory = try self.shellDirectory(a) orelse self.source.working_directory;
        const exe = try a.alloc(u16, 32768);
        const size = c.GetModuleFileNameW(null, exe.ptr, @intCast(exe.len));
        if (size == 0 or size >= exe.len) return error.ExecutableUnavailable;
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(a, "termole.exe");
        if (self.peer != null) try line.print(a, " --client {d}", .{c.GetCurrentProcessId()});
        if (self.source.path) |path| try appendPath(a, &line, "--config", path);
        if (self.source.js_path) |path| try appendPath(a, &line, "--script", path);
        for (self.source.overrides) |item| {
            try line.appendSlice(a, " -o ");
            try Regex.quoted(a, &line, item);
        }
        if (directory) |path| try appendPath(a, &line, "-D", path);
        if (self.source.initial_size) |s| try line.print(a, " {s} {d}x{d}", .{ if (s.unit == .chars) "-W" else "-w", s.width, s.height });
        if (self.source.initial_mode) |mode| switch (mode) {
            .maximized => try line.appendSlice(a, " -m"),
            .fullscreen => try line.appendSlice(a, " -F"),
            .windowed => {},
        };
        if (child.len != 0) {
            try line.appendSlice(a, " -- ");
            try line.appendSlice(a, child);
        }
        const command = try std.unicode.wtf8ToWtf16LeAllocZ(a, line.items);
        if (command.len >= 32767) return error.CommandLineTooLong;
        const cwd = if (self.source.client_directory) |path| try std.unicode.wtf8ToWtf16LeAllocZ(a, path) else null;
        var startup = std.mem.zeroes(c.STARTUPINFOW);
        startup.cb = @sizeOf(c.STARTUPINFOW);
        var info: c.PROCESS_INFORMATION = undefined;
        if (self.sessionExpired()) return;
        if (c.CreateProcessW(exe.ptr, command.ptr, null, null, 0, c.CREATE_NO_WINDOW | c.CREATE_SUSPENDED, null, if (cwd) |p| p.ptr else null, &startup, &info) == 0) return error.SpawnFailed;
        defer _ = c.CloseHandle(info.hThread);
        defer _ = c.CloseHandle(info.hProcess);
        try self.resumeTerminal(info);
    }

    fn resumeTerminal(self: *Window, info: c.PROCESS_INFORMATION) !void {
        // Creating a process may outlast its source. A new terminal is
        // independent only once its initial thread has been released.
        const expired = self.sessionExpired();
        if (!expired and c.ResumeThread(info.hThread) != 0xffffffff) return;
        if (c.TerminateProcess(info.hProcess, 1) == 0) return error.CancelSpawnFailed;
        if (!expired) return error.ResumeFailed;
    }

    fn perform(self: *Window, action: BindingAction, mouse: bool) !void {
        return self.performTarget(action, if (mouse) self.settings.mouse_bindings.commands.get(action) else self.settings.bindings.commands.get(action));
    }

    fn performTarget(self: *Window, action: BindingAction, target_command: ?[]const u8) !void {
        switch (action) {
            .@"pipe-selected", .@"pipe-scrollback", .@"pipe-visible", .@"pipe-command-output" => {
                const source: Terminal.Source = switch (action) {
                    .@"pipe-selected" => .active_selection,
                    .@"pipe-scrollback" => .scrollback,
                    .@"pipe-visible" => .visible,
                    .@"pipe-command-output" => .command_output,
                    else => unreachable,
                };
                const command = target_command orelse return error.InvalidCommand;
                const snapshot = blk: {
                    c.AcquireSRWLockExclusive(&self.lock);
                    defer c.ReleaseSRWLockExclusive(&self.lock);
                    if (source == .scrollback and try self.terminal.isAlternate()) return;
                    break :blk self.terminal.text(allocator, source) catch |err| switch (err) {
                        error.NoSelection, error.NoCommandOutput => return,
                        else => return err,
                    };
                };
                errdefer allocator.free(snapshot);
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const directory = try self.shellDirectory(arena.allocator()) orelse self.session_directory;
                self.pipes.start(command, snapshot, directory, self.settings.environment) catch |err| {
                    allocator.free(snapshot);
                    self.reportFailure("pipe launch failed", err);
                };
            },
            .@"clipboard-copy" => try self.copy(),
            .@"clipboard-paste" => try self.paste(false),
            .@"primary-paste" => try self.paste(true),
            .@"search-start" => try self.find(.start),
            .@"spawn-terminal" => try self.spawnTerminal(""),
            .@"unicode-input" => {
                self.high = null;
                self.unicode_input = .{};
                self.syncIme();
                _ = c.InvalidateRect(self.hwnd, null, 0);
            },
            .@"show-urls-launch" => try self.startLinks(.launch),
            .@"regex-launch", .@"regex-copy" => {
                const name = target_command orelse return error.InvalidCommand;
                const rule = self.settings.rules.find(name) orelse return error.UnknownRegex;
                try self.startHints(if (action == .@"regex-copy") .copy else .launch, rule.*);
            },
            .@"show-urls-copy" => try self.startLinks(.copy),
            .@"show-urls-persistent" => try self.startLinks(.persistent),
            .@"prompt-prev" => self.scroll(.{ .prompts = -1 }),
            .@"prompt-next" => self.scroll(.{ .prompts = 1 }),
            .@"reload-config" => try self.reload(),
            .@"font-increase" => self.zoomBy(1),
            .@"font-decrease" => self.zoomBy(-1),
            .@"font-reset" => self.zoomBy(0),
            .@"scrollback-up-page" => self.scroll(.page_up),
            .@"scrollback-down-page" => self.scroll(.page_down),
            .@"scrollback-up-half-page" => self.scroll(.{ .lines = -@as(i32, @max(1, self.grid_rows / 2)) }),
            .@"scrollback-down-half-page" => self.scroll(.{ .lines = @max(1, self.grid_rows / 2) }),
            .@"scrollback-up-line" => self.scroll(.{ .lines = -1 }),
            .@"scrollback-down-line" => self.scroll(.{ .lines = 1 }),
            .@"scrollback-home" => self.scroll(.top),
            .@"scrollback-end" => self.scroll(.bottom),
            .minimize => _ = c.ShowWindow(self.hwnd, c.SW_MINIMIZE),
            .fullscreen => try self.toggleFullscreen(),
            .noop => {},
            .quit => self.beginClose(),
            .@"color-theme-switch-dark" => try self.switchTheme(.dark),
            .@"color-theme-switch-light" => try self.switchTheme(.light),
            .@"color-theme-toggle" => try self.switchTheme(if (self.settings.theme == .dark) .light else .dark),
            .maximize => {
                if (self.saved_placement != null) try self.toggleFullscreen();
                _ = c.ShowWindow(self.hwnd, if (c.IsZoomed(self.hwnd) != 0) c.SW_RESTORE else c.SW_MAXIMIZE);
            },
            else => return error.UnknownAction,
        }
    }

    fn imePoint(self: *Window) ?c.POINT {
        if (self.search != null) return self.renderer.search_caret;
        const m = self.renderer.metrics;
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        const cell = self.terminal.insertionCell() catch return null;
        return .{
            .x = std.math.lossyCast(i32, @as(u32, cell.x) * m.width + m.left),
            .y = std.math.lossyCast(i32, @as(u32, cell.y) * m.height + m.top),
        };
    }

    fn syncIme(self: *Window) void {
        if (self.hwnd == null) return;
        // Local search accepts composition independently of the child program.
        // Labels and hexadecimal input consume physical keys, even inside search.
        if (self.links == null and self.unicode_input == null and (self.ime_enabled or self.search != null)) {
            if (self.detached_ime != null) {
                const saved = self.detached_ime;
                self.detached_ime = null;
                _ = c.ImmAssociateContext(self.hwnd, saved);
            }
        } else if (self.detached_ime == null) {
            self.composing = false;
            self.detached_ime = c.ImmAssociateContext(self.hwnd, null);
        }
    }

    fn positionIme(self: *Window) void {
        const point = self.imePoint() orelse return;
        const context = c.ImmGetContext(self.hwnd) orelse return;
        defer _ = c.ImmReleaseContext(self.hwnd, context);
        var composition = c.COMPOSITIONFORM{ .dwStyle = c.CFS_POINT, .ptCurrentPos = point };
        _ = c.ImmSetCompositionWindow(context, &composition);
        var candidate = c.CANDIDATEFORM{
            .dwStyle = c.CFS_EXCLUDE,
            .ptCurrentPos = point,
            .rcArea = .{ .left = point.x, .top = point.y, .right = point.x +| self.renderer.metrics.width, .bottom = point.y +| self.renderer.metrics.height },
        };
        _ = c.ImmSetCandidateWindow(context, &candidate);
    }

    fn appChord(l: c.LPARAM) ?@import("bindings.zig").Chord {
        const command = (l >> 16) & 0xfff;
        var chord = @import("bindings.zig").Chord{
            .vk = 0,
            .ctrl = l & c.MK_CONTROL != 0,
            .shift = l & c.MK_SHIFT != 0,
            .alt = c.GetKeyState(c.VK_MENU) < 0,
            .super = c.GetKeyState(c.VK_LWIN) < 0 or c.GetKeyState(c.VK_RWIN) < 0,
        };
        // Browser and media commands follow the same order as their VKs.
        if (command >= c.APPCOMMAND_BROWSER_BACKWARD and command <= c.APPCOMMAND_LAUNCH_APP2) {
            chord.vk = @intCast(c.VK_BROWSER_BACK + command - c.APPCOMMAND_BROWSER_BACKWARD);
        } else if (command == c.APPCOMMAND_MEDIA_PLAY) {
            chord.vk = c.VK_MEDIA_PLAY_PAUSE;
        } else {
            chord.command = switch (command) {
                c.APPCOMMAND_MEDIA_PAUSE => .pause,
                c.APPCOMMAND_MEDIA_RECORD => .record,
                c.APPCOMMAND_MEDIA_FAST_FORWARD => .fast_forward,
                c.APPCOMMAND_MEDIA_REWIND => .rewind,
                c.APPCOMMAND_MICROPHONE_VOLUME_MUTE => .mic_mute,
                c.APPCOMMAND_MEDIA_CHANNEL_UP => .channel_up,
                c.APPCOMMAND_MEDIA_CHANNEL_DOWN => .channel_down,
                c.APPCOMMAND_COPY => .copy,
                c.APPCOMMAND_PASTE => .paste,
                c.APPCOMMAND_CUT => .cut,
                c.APPCOMMAND_UNDO => .undo,
                c.APPCOMMAND_REDO => .redo,
                c.APPCOMMAND_FIND => .find,
                c.APPCOMMAND_OPEN => .open,
                c.APPCOMMAND_CLOSE => .close,
                c.APPCOMMAND_SAVE => .save,
                c.APPCOMMAND_PRINT => .print,
                c.APPCOMMAND_NEW => .new,
                c.APPCOMMAND_HELP => .help,
                c.APPCOMMAND_REPLY_TO_MAIL => .mail_reply,
                c.APPCOMMAND_SEND_MAIL => .mail_send,
                c.APPCOMMAND_FORWARD_MAIL => .mail_forward,
                else => return null,
            };
        }
        return chord;
    }

    // null lets keypad keys retry with their ordinary navigation binding.
    fn onAlternateScreen(self: *Window) !bool {
        c.AcquireSRWLockExclusive(&self.lock);
        defer c.ReleaseSRWLockExclusive(&self.lock);
        return self.terminal.isAlternate();
    }

    fn dispatchChord(self: *Window, chord: @import("bindings.zig").Chord) !?bool {
        if (self.search != null) {
            if (self.settings.search_bindings.lookup(chord)) |op| {
                self.searchKey(op) catch |err| self.logError("search failed ({s})", .{@errorName(err)});
                return true;
            }
        }
        if (try self.settings.context.shortcut(chord)) return true;
        if (self.search == null) {
            if (self.settings.bindings.textFor(chord)) |bytes| {
                self.send(bytes);
                return true;
            }
        }
        const mapped = if (chord.keypad or chord.super or chord.command != .none) self.settings.bindings.assigned(chord) else self.settings.bindings.lookup(chord.vk, chord.ctrl, chord.shift, chord.alt);
        const binding = mapped orelse return null;
        if (self.search != null and self.settings.search_bindings.replaces(binding)) return false;
        // Fall through to the terminal key encoder for alternate-screen TUIs.
        if (self.search == null) {
            switch (binding) {
                .@"scrollback-up-page",
                .@"scrollback-down-page",
                .@"scrollback-up-half-page",
                .@"scrollback-down-half-page",
                .@"scrollback-up-line",
                .@"scrollback-down-line",
                .@"scrollback-home",
                .@"scrollback-end",
                .@"prompt-prev",
                .@"prompt-next",
                .@"pipe-scrollback",
                => if (try self.onAlternateScreen()) return null,
                else => {},
            }
        }
        if (binding == .@"reload-config" and !self.source.reloadable()) return false;
        self.performTarget(binding, self.settings.bindings.commandFor(binding, chord)) catch |err| self.logError("{s} failed ({s})", .{ @tagName(binding), @errorName(err) });
        return true;
    }

    // ToUnicode reports UTF-16 units. Leave dead keys and multi-scalar
    // translations to TranslateMessage without changing its composition state.
    fn layoutScalar(units: *const [4]u16, count: c_int) ?u21 {
        return switch (count) {
            1 => if (units[0] >= 0xd800 and units[0] <= 0xdfff) null else units[0],
            2 => if (std.unicode.utf16IsHighSurrogate(units[0]))
                std.unicode.utf16DecodeSurrogatePair(units) catch null
            else
                null,
            else => null,
        };
    }

    fn translateScalar(vk: u32, scan: u8, keys: *const [256]u8) ?u21 {
        var units: [4]u16 = undefined;
        const count = c.ToUnicode(vk, scan, keys, &units, units.len, 4);
        return layoutScalar(&units, count);
    }

    const KeyState = struct {
        num_lock: bool = false,
        caps_lock: bool = false,
        super: bool = false,
        shift: bool = false,
        ctrl: bool = false,
        alt: bool = false,
        right_alt: bool = false,
    };

    fn specialKey(self: *Window, msg: c.MSG) !bool {
        return self.specialKeyWithState(msg, .{
            .num_lock = c.GetKeyState(c.VK_NUMLOCK) & 1 != 0,
            .caps_lock = c.GetKeyState(c.VK_CAPITAL) & 1 != 0,
            .super = c.GetKeyState(c.VK_LWIN) < 0 or c.GetKeyState(c.VK_RWIN) < 0,
            .shift = c.GetKeyState(c.VK_SHIFT) < 0,
            .ctrl = c.GetKeyState(c.VK_CONTROL) < 0,
            .alt = c.GetKeyState(c.VK_MENU) < 0,
            .right_alt = c.GetKeyState(c.VK_RMENU) < 0,
        });
    }

    fn specialKeyWithState(self: *Window, msg: c.MSG, input_state: KeyState) !bool {
        const vk: u32 = @truncate(msg.wParam);
        const bits: usize = @bitCast(msg.lParam);
        const extended = bits & (1 << 24) != 0;
        const scan: u8 = @truncate(bits >> 16);
        const sided = Keyboard.sidedKey(vk, scan, extended);
        const modifier = Keyboard.modifierKey(sided) != null;
        // Observe modifier transitions without stealing composition from the IME.
        if (self.composing and (!modifier or self.links != null or self.unicode_input != null)) return false;
        const keypad = switch (vk) {
            c.VK_RETURN => extended,
            c.VK_CLEAR, c.VK_PRIOR...c.VK_DOWN, c.VK_INSERT, c.VK_DELETE => !extended and bits & 0xff0000 != 0,
            else => false,
        };
        const up = msg.message == c.WM_KEYUP or msg.message == c.WM_SYSKEYUP;
        const mods = Keyboard.Mods{
            .keypad = keypad,
            .num_lock = input_state.num_lock,
            .caps_lock = input_state.caps_lock,
            .super = input_state.super,
            .shift = input_state.shift,
            .ctrl = input_state.ctrl,
            .alt = input_state.alt,
        };
        if (mods.alt and (vk == c.VK_F4 or vk == c.VK_TAB or vk == c.VK_ESCAPE)) return false;
        if (vk <= 255) {
            const key: u8 = @intCast(vk);
            var chord = @import("bindings.zig").Chord{ .vk = key, .ctrl = mods.ctrl, .shift = mods.shift, .alt = mods.alt, .super = mods.super, .keypad = keypad };
            const index: usize = if (keypad) @as(usize, key) + 256 else key;
            if (up and self.consumed[index]) {
                self.consumed[index] = false;
                return true;
            }
            // Windows represents AltGr as Ctrl + right Alt. Let TranslateMessage
            // handle printable combinations before Ctrl+Alt shortcuts see them.
            const altgr = mods.ctrl and input_state.right_alt;
            if (self.links == null and altgr and Keyboard.printable(vk) != null) return false;
            if (!up and !self.composing) {
                if (self.unicode_input) |*mode| {
                    defer _ = c.InvalidateRect(self.hwnd, null, 0);
                    self.consumed[index] = true;
                    var buf: [4]u8 = undefined;
                    if (mode.press(key, mods.ctrl, &buf)) |bytes| {
                        self.unicode_input = null;
                        self.syncIme();
                        if (bytes.len != 0) {
                            if (self.search != null) {
                                if (bytes[0] >= 32) try self.searchInput(bytes);
                            } else self.send(bytes);
                        }
                    }
                    return true;
                }
                if (self.links != null) {
                    self.consumed[index] = true;
                    if (msg.lParam & (1 << 30) != 0) return true;
                    var keys: [256]u8 = @splat(0);
                    keys[c.VK_SHIFT] = if (mods.shift) 0x80 else 0;
                    keys[c.VK_CAPITAL] = @intFromBool(mods.caps_lock);
                    keys[c.VK_NUMLOCK] = @intFromBool(mods.num_lock);
                    if (altgr) {
                        keys[c.VK_CONTROL] = 0x80;
                        keys[c.VK_MENU] = 0x80;
                        keys[c.VK_RMENU] = 0x80;
                    }
                    const scalar = if (modifier) null else translateScalar(vk, scan, &keys);
                    self.linkInput(chord, scalar, altgr) catch |err|
                        self.logError("hint action failed ({s})", .{@errorName(err)});
                    return true;
                }
                self.consumed[index] = false;
                for ([_]bool{ true, false }) |specific| {
                    if (specific and !keypad) continue;
                    chord.keypad = specific;
                    if (try self.dispatchChord(chord)) |handled| {
                        self.consumed[index] = handled;
                        return handled;
                    }
                }
            }
        }
        if (self.search != null) return false;
        const action: Keyboard.Action = if (up) .release else if (bits & (1 << 30) != 0) .repeat else .press;
        var buf: [128]u8 = undefined;
        const sequence = blk: {
            c.AcquireSRWLockExclusive(&self.lock);
            defer c.ReleaseSRWLockExclusive(&self.lock);
            if (Keyboard.keypadAssociatedText(self.terminal, vk, mods, action)) {
                var keys: [256]u8 = @splat(0);
                keys[c.VK_NUMLOCK] = @intFromBool(mods.num_lock);
                var units: [4]u16 = undefined;
                const count = c.ToUnicode(vk, scan, &keys, &units, units.len, 4);
                if (count > 0 and count <= units.len and units[0] >= 32) {
                    var text: [16]u8 = undefined;
                    const n = std.unicode.utf16LeToUtf8(&text, units[0..@intCast(count)]) catch 0;
                    if (n != 0) if (try self.keyboard.encodeKeypadText(self.terminal, vk, mods, action, text[0..n], &buf)) |sequence|
                        break :blk sequence;
                }
            }
            if (try self.keyboard.encode(self.terminal, sided, mods, action, &buf)) |sequence| break :blk sequence;
            const code = Keyboard.printable(vk) orelse return false;
            if (!Keyboard.encodePrintable(self.terminal, mods) or (mods.alt and vk == c.VK_SPACE)) return false;
            // Win11 flag 4 leaves dead keys untouched for TranslateMessage.
            var keys: [256]u8 = @splat(0);
            const base = translateScalar(vk, scan, &keys) orelse return false;
            if (mods.shift) keys[c.VK_SHIFT] = 0x80;
            if (mods.caps_lock) keys[c.VK_CAPITAL] = 1;
            const scalar = translateScalar(vk, scan, &keys) orelse return false;
            var text: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(scalar, &text) catch return false;
            break :blk try self.keyboard.encodeText(self.terminal, code, mods, action, base, text[0..n], &buf);
        };
        if (sequence.len != 0) {
            if (!up and !modifier) self.hidePointer();
            self.send(sequence);
        }
        return !self.composing;
    }

    fn clientPointer(self: *Window) ?c.POINT {
        var point: c.POINT = undefined;
        var rect: c.RECT = undefined;
        if (c.GetCursorPos(&point) == 0 or c.WindowFromPoint(point) != self.hwnd) return null;
        var local = point;
        if (c.ScreenToClient(self.hwnd, &local) == 0 or c.GetClientRect(self.hwnd, &rect) == 0 or c.PtInRect(&rect, local) == 0) return null;
        return point;
    }

    fn hidePointer(self: *Window) void {
        if (!self.settings.hide_when_typing or self.hidden_pointer != null or c.GetFocus() != self.hwnd) return;
        self.hidden_pointer = self.clientPointer() orelse return;
        _ = c.SetCursor(null);
    }

    fn applyPointer(self: *Window) void {
        if (pointerResource(self.pointer_shape)) |handle| _ = c.SetCursor(handle);
    }

    fn pointerResource(shape: Terminal.Pointer) c.HCURSOR {
        // MAKEINTRESOURCE encodes an integer, not a UTF-16 address. The A
        // entry point accepts odd resource IDs without a u16 alignment check.
        const id: usize = switch (shape) {
            .arrow => 32512,
            .text => 32513,
            .wait => 32514,
            .cross => 32515,
            .nwse => 32642,
            .nesw => 32643,
            .horizontal => 32644,
            .vertical => 32645,
            .move => 32646,
            .forbidden => 32648,
            .hand => 32649,
            .progress => 32650,
            .help => 32651,
        };
        return c.LoadCursorA(null, @ptrFromInt(id));
    }

    fn restorePointer(self: *Window) void {
        if (self.hidden_pointer == null) return;
        self.hidden_pointer = null;
        if (self.clientPointer() != null) self.applyPointer();
    }

    fn input(self: *Window, key: u16, alt: bool) void {
        if (self.unicode_input != null) return;
        self.hidePointer();
        if (key >= 0xd800 and key <= 0xdbff) {
            self.high = key;
            return;
        }
        const units = [_]u16{ self.high orelse 0, key };
        self.high = null;
        var buf: [5]u8 = undefined;
        buf[0] = 0x1b;
        const len = std.unicode.utf16LeToUtf8(buf[1..], if (units[0] == 0) units[1..] else &units) catch return;
        if (self.search != null) {
            self.searchInput(buf[1..][0..len]) catch |err| self.logError("{s}", .{@errorName(err)});
            return;
        }
        const meta: Terminal.MetaMode = if (alt) blk: {
            c.AcquireSRWLockShared(&self.lock);
            defer c.ReleaseSRWLockShared(&self.lock);
            break :blk self.terminal.metaMode();
        } else .plain;
        if (meta == .high_bit and len == 1) {
            const scalar = buf[1] | 0x80;
            const n = std.unicode.utf8Encode(scalar, &buf) catch unreachable;
            self.send(buf[0..n]);
        } else self.send(buf[@intFromBool(meta != .escape) .. len + 1]);
    }
};

test "multi-click uses the system timeout and locality across message clock wrap" {
    var clicks = Window.Clicks{};
    try std.testing.expectEqual(1, clicks.press(0, false, 0xfffffff0));
    try std.testing.expectEqual(2, clicks.press(0, true, 0xffffffff));
    try std.testing.expectEqual(3, clicks.press(0, false, 0));
    try std.testing.expectEqual(4, clicks.press(0, true, 1));
    try std.testing.expectEqual(5, clicks.press(0, false, 2));
    clicks.count = 0;
    try std.testing.expectEqual(2, clicks.press(0, true, 3));
    try std.testing.expectEqual(1, clicks.press(30000, false, 4));
    try std.testing.expectEqual(2, clicks.press(30000, true, 5));
    try std.testing.expectEqual(1, clicks.press(30000, false, 6 + c.GetDoubleClickTime()));
}

test "notification helper IDs cannot cross backend changes during TOML reload" {
    var state = Window{
        .source = .{ .io = std.testing.io, .path = null },
        .terminal = undefined,
        .renderer = undefined,
        .settings = .{ .notification_command = &.{ "helper", "show" }, .inhibit_focused = false },
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
    };
    defer state.storage.deinit();
    const a = state.storage.allocator();
    state.settings.environment = std.process.Environ.Map.init(a);
    try state.settings.environment.?.put("CHANNEL", "first");
    var next = state.settings;
    next.notification_command = try Notice.cloneTemplate(a, state.settings.notification_command.?);
    next.environment = try state.settings.environment.?.clone(a);
    state.helper_reply.id = 42;
    state.retireNotification(&next, false);
    try std.testing.expectEqual(42, state.helper_reply.id.?);
    next.notification_close = &.{ "new-helper", "close" };
    state.retireNotification(&next, false);
    try std.testing.expect(state.helper_reply.id == null);
    next.notification_close = &.{};
    state.helper_reply.id = 43;
    try next.environment.?.put("CHANNEL", "second");
    state.retireNotification(&next, false);
    try std.testing.expect(state.helper_reply.id == null);
    state.helper_reply.id = 44;
    state.notice_reset_pending.store(true, .release);
    state.retireNotification(&next, true);
    try std.testing.expect(state.helper_reply.id == null);
    try std.testing.expect(state.notice_reset_pending.load(.acquire));
}

test "OSC 99 split PNG upload produces a red Windows icon and session-local cache" {
    var state = Window{
        .source = .{ .io = std.testing.io, .path = null },
        .terminal = try Terminal.init(40, 4),
        .renderer = undefined,
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    // 2x2 opaque red RGBA PNG, split on a Base64 quantum.
    const upload = "\x1b]99;g=red:p=icon:e=1:d=0;iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAA\x07" ++
        "\x1b]99;p=icon:e=1;HUlEQVR4AQESAO3/AP8AAP//AAD/AP8AAP//AAD/R8oH+YOsvdsAAAAASUVORK5CYII=\x07";
    state.terminal.write(upload);
    try std.testing.expect(!state.terminal.hasAlerts());
    state.terminal.write("\x1b]99;g=red;title\x07");
    const message = state.terminal.takeAlerts().lastNotification().?;
    try std.testing.expect(message.icon_serial != 0);
    state.custom_icon = state.loadCustomIcon(message.icon_serial) orelse return error.DecodePng;
    defer state.releaseCustomIcon();
    const icon = state.notificationIcon(message);
    try std.testing.expect(icon.hBalloonIcon == state.custom_icon and icon.hIcon == state.custom_icon);
    try std.testing.expect(icon.dwInfoFlags & c.NIIF_ICON_MASK == c.NIIF_USER);
    const screen = c.GetDC(null) orelse return error.NoCaptureDC;
    defer _ = c.ReleaseDC(null, screen);
    const dc = c.CreateCompatibleDC(screen) orelse return error.NoCaptureDC;
    defer _ = c.DeleteDC(dc);
    const bitmap = c.CreateCompatibleBitmap(screen, 32, 32) orelse return error.NoBitmap;
    defer _ = c.DeleteObject(bitmap);
    const old = c.SelectObject(dc, bitmap) orelse return error.SelectBitmap;
    defer _ = c.SelectObject(dc, old);
    try std.testing.expect(c.PatBlt(dc, 0, 0, 32, 32, c.BLACKNESS) != 0);
    try std.testing.expect(c.DrawIconEx(dc, 0, 0, icon.hIcon, 32, 32, 0, null, c.DI_NORMAL) != 0);
    // Windows scales the 2px resource to 32px with minor rounding.
    const center = c.GetPixel(dc, 16, 16);
    try std.testing.expect(center >= 0xfd and center <= 0xff);
    var other = try Terminal.init(40, 4);
    defer other.deinit();
    other.write("\x1b]99;g=red;other\x07");
    try std.testing.expectEqual(0, other.takeAlerts().lastNotification().?.icon_serial);
    const a = state.storage.allocator();
    const missing = try Notice.parse(a, "termole-nonexistent-icon-9853.exe --icon=${icon}", .command);
    try std.testing.expectError(error.SpawnFailed, state.startExternalNotice(message, missing, 0));
    try std.testing.expect(state.helper_icon == null and state.helper == null);
    defer state.clearHelperIcon();
    const temp_path = try state.helperIcon(a, message.icon_serial);
    try std.testing.expect(std.fs.path.isAbsolute(temp_path));
    const original = (try state.terminal.notificationPng(a, message.icon_serial)).?;
    state.terminal.write(upload);
    try std.testing.expect(state.loadCustomIcon(message.icon_serial) == null);
    const cwd = std.Io.Dir.cwd();
    try std.testing.expectEqualSlices(u8, original, try cwd.readFileAlloc(std.testing.io, temp_path, a, .limited(1024)));
    state.helper_reply.id = 42;
    state.removeNotification();
    try std.testing.expectError(error.FileNotFound, cwd.readFileAlloc(std.testing.io, temp_path, a, .limited(1024)));
    try std.testing.expectEqualStrings("", try state.helperIcon(a, message.icon_serial));
    state.terminal.write("\x1b]99;g=red;updated\x07");
    const updated = state.terminal.takeAlerts().lastNotification().?.icon_serial;
    try std.testing.expect(updated != 0 and updated != message.icon_serial);
    for (0..8) |_| state.terminal.write("\x1b]99;p=icon:e=1;iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAHUlEQVR4AQESAO3/AP8AAP//AAD/AP8AAP//AAD/R8oH+YOsvdsAAAAASUVORK5CYII=\x07");
    state.terminal.write("\x1b]99;g=red;evicted\x07");
    try std.testing.expectEqual(0, state.terminal.takeAlerts().lastNotification().?.icon_serial);
    state.terminal.write("\x1b]99;p=icon:d=0;invalid\x07\x1b]99;;fallback\x07");
    try std.testing.expectEqual(0, state.terminal.takeAlerts().lastNotification().?.icon_serial);
    state.terminal.write("\x1bc" ++ upload);
    try std.testing.expect(state.loadCustomIcon(message.icon_serial) == null);
    state.terminal.write("\x1b]99;g=alert:n=!!!:n=d2FybmluZw==:n=aW5mbw==;warning\x07");
    const warning = state.terminal.takeAlerts().lastNotification().?.icon_serial;
    try std.testing.expect(state.terminal.notificationSymbol(warning).? == .warning);
    try std.testing.expectEqualStrings("warning", try state.helperIcon(a, warning));
    try std.testing.expect(state.helper_icon == null);
    const native = state.loadCustomIcon(warning) orelse return error.MissingIcon;
    try std.testing.expect(c.DestroyIcon(native) != 0);
    state.terminal.write("\x1b]99;g=alert;repeat\x07");
    try std.testing.expectEqual(warning, state.terminal.takeAlerts().lastNotification().?.icon_serial);
    for ([_][]const u8{ "\x1b[!p", "\x1bc" }) |reset| {
        state.helper_reply.id = 42;
        state.notification_deadline = 123;
        state.terminal.write(reset);
        state.alert_pending = true;
        state.scheduleAlerts();
        state.activateNotification();
        try std.testing.expectEqual(42, state.helper_reply.id.?);
        state.handleAlerts();
        try std.testing.expect(state.helper_reply.id == null and state.notification_deadline == 0);
        try std.testing.expect(!state.notice_reset_pending.load(.acquire));
    }
}

test "OSC 99 sound fields select one Windows cue or delegate to the helper" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    const Case = struct { name: []const u8, helper: []const u8, beep: ?u32 = null };
    for ([_]Case{
        .{ .name = "error", .helper = "dialog-error", .beep = c.MB_ICONERROR },
        .{ .name = "warn", .helper = "dialog-warning", .beep = c.MB_ICONWARNING },
        .{ .name = "warning", .helper = "dialog-warning", .beep = c.MB_ICONWARNING },
        .{ .name = "info", .helper = "dialog-information", .beep = c.MB_ICONINFORMATION },
        .{ .name = "question", .helper = "dialog-question", .beep = c.MB_ICONQUESTION },
        .{ .name = "system", .helper = "" },
        .{ .name = "silent", .helper = "" },
        .{ .name = "custom-chime", .helper = "custom-chime" },
    }) |case| {
        var encoded: [64]u8 = undefined;
        var packet: [256]u8 = undefined;
        term.write(try std.fmt.bufPrint(&packet, "\x1b]99;s=c2lsZW50:s={s}:d=0;title\x07\x1b]99;s=AA==:s=!!!:s=Cg==:p=body;text\x07", .{std.base64.standard_no_pad.Encoder.encode(&encoded, case.name)}));
        const message = term.takeAlerts().lastNotification().?;
        try std.testing.expectEqualStrings(case.name, std.mem.sliceTo(&message.metadata.soundName, 0));
        try std.testing.expectEqualStrings(case.helper, message.sound());
        try std.testing.expectEqual(case.beep, Window.notificationBeep(&message));
        try std.testing.expectEqual(std.mem.eql(u8, case.name, "silent"), message.silent);
    }
}

test "system cursor resources load for every terminal pointer shape" {
    for (std.enums.values(Terminal.Pointer)) |shape|
        try std.testing.expect(Window.pointerResource(shape) != null);
}

test "only active notification clicks request activation" {
    var state = Window{
        .source = .{ .io = std.testing.io, .path = null },
        .terminal = undefined,
        .renderer = undefined,
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .notification_id = 7,
    };
    defer state.storage.deinit();
    try std.testing.expect(state.notificationAction(7, c.NIN_BALLOONUSERCLICK) == .ignore);
    state.tray_icon = true;
    try std.testing.expect(state.notificationAction(6, c.NIN_BALLOONUSERCLICK) == .ignore);
    try std.testing.expect(state.notificationAction(6, c.NIN_BALLOONTIMEOUT) == .ignore);
    try std.testing.expect(state.notificationAction(7, c.NIN_BALLOONSHOW) == .ignore);
    try std.testing.expect(state.notificationAction(7, c.NIN_BALLOONUSERCLICK) == .activate);
    try std.testing.expect(state.notificationAction(7, c.WM_LBUTTONUP) == .activate);
    try std.testing.expect(state.notificationAction(7, c.NIN_KEYSELECT) == .activate);
    try std.testing.expect(state.notificationAction(7, c.WM_RBUTTONUP) == .ignore);
    try state.notification_content.buttons.append("A&B\u{2028}打开");
    try std.testing.expect(state.notificationAction(7, c.WM_RBUTTONUP) == .menu);
    try std.testing.expect(state.notificationAction(6, c.WM_RBUTTONUP) == .ignore);
    state.notification_menu = true;
    try std.testing.expect(state.notificationAction(7, c.WM_CONTEXTMENU) == .ignore);
    state.notification_menu = false;
    const menu = try Window.buttonMenu(&state.notification_content.buttons);
    defer _ = c.DestroyMenu(menu);
    try std.testing.expectEqual(2, c.GetMenuItemCount(menu));
    try std.testing.expectEqual(2, c.GetMenuItemID(menu, 1));
    var label: [32]u16 = undefined;
    try std.testing.expectEqual(4, c.GetMenuStringW(menu, 1, &label, label.len, c.MF_BYCOMMAND));
    try std.testing.expectEqualSlices(u16, wide("A&&B"), label[0..4]);
    try std.testing.expect(state.notificationAction(7, c.NIN_BALLOONTIMEOUT) == .dismiss);
    var message = Terminal.Notification{ .urgency = .critical, .silent = false };
    const title = wide("long title 标题");
    @memcpy(message.title[0..title.len], title);
    const icon = state.notificationIcon(message);
    try std.testing.expect(icon.hIcon != null and icon.hIcon == Window.applicationIcon());
    try std.testing.expectEqualSlices(u16, title, std.mem.sliceTo(&icon.szInfo, 0));
    try std.testing.expectEqualSlices(u16, wide("Termole"), std.mem.sliceTo(&icon.szInfoTitle, 0));
    try std.testing.expect(icon.dwInfoFlags & c.NIIF_ICON_MASK == c.NIIF_ERROR and icon.dwInfoFlags & c.NIIF_NOSOUND == 0);
    message.silent = true;
    message.body[0] = 'X';
    const with_body = state.notificationIcon(message);
    try std.testing.expectEqualSlices(u16, title, std.mem.sliceTo(&with_body.szInfoTitle, 0));
    try std.testing.expectEqualSlices(u16, wide("X"), std.mem.sliceTo(&with_body.szInfo, 0));
    try std.testing.expect(with_body.dwInfoFlags & c.NIIF_NOSOUND != 0);
    try std.testing.expect(state.notificationAction(7, c.NIN_BALLOONHIDE) == .dismiss);
    state.beginClose();
    try std.testing.expect(state.notificationAction(7, c.NIN_BALLOONUSERCLICK) == .ignore);
}

test "URL labels filter without ambiguous prefixes at alphabet boundaries" {
    for ([_][]const u16{ wide("ZX"), wide("ABC"), wide("ASDFJKL"), wide("09A"), wide("äé!"), wide("中Ä") }) |letters| {
        const square = letters.len * letters.len;
        for ([_]usize{ 0, 1, letters.len, letters.len + 1, square - 1, square, square + 1, 129 }) |count| {
            var mode = Links{ .action = .copy, .alphabet = letters, .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
            defer mode.arena.deinit();
            const a = mode.arena.allocator();
            for (0..count) |i| try mode.items.append(a, .{
                .x = 0,
                .y = @intCast(i),
                .uri = try std.fmt.allocPrint(a, "https://example.org/{d}", .{i}),
            });
            try mode.assignLabels();
            for (mode.items.items, 0..) |item, i| {
                try std.testing.expect(item.label.len > 0);
                if (count <= letters.len) try std.testing.expectEqual(1, item.label.len);
                for (mode.items.items, 0..) |other, j| {
                    if (i != j) try std.testing.expect(!std.mem.startsWith(u16, other.label, item.label));
                }
            }
        }
    }
}

test "URL labels and named regex copy only paste with Shift on the final key" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole hint input"), c.WS_POPUP, 0, 0, 480, 240, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    const a = std.testing.allocator;
    var block: c.HGLOBAL = null;
    defer if (block) |handle| {
        _ = c.GlobalFree(handle);
    };
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .terminal = try Terminal.init(40, 4),
        .clipboard = .{ .owner = null, .test_block = &block },
        .renderer = undefined,
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(a),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    state.view = try grid.Grid.init();
    defer state.view.deinit();
    defer state.endLinks();
    var task = try Session.start(a, ".\\hosted-test.exe --hint-paste-probe", 40, 4, &state);
    defer task.close();
    state.task = &task;
    for (0..500) |_| {
        c.AcquireSRWLockExclusive(&state.lock);
        const ready = state.terminal.pointerShape() == .hand;
        c.ReleaseSRWLockExclusive(&state.lock);
        if (ready) break;
        c.Sleep(10);
    } else return error.HintProbeTimeout;
    state.write("\x1b[?2004hhttps://a.org\r\nhttps://b.org\r\nhttps://c.org");
    for ([_]bool{ false, true }) |named| {
        for ([_]struct { letters: []const u16, shift: bool, enabled: bool }{
            .{ .letters = wide("AB"), .shift = true, .enabled = true },
            .{ .letters = wide("AB"), .shift = true, .enabled = false },
            .{ .letters = wide("AB"), .shift = false, .enabled = true },
            .{ .letters = wide("09"), .shift = false, .enabled = true },
            .{ .letters = wide("A;"), .shift = false, .enabled = true },
        }) |case| {
            try state.clipboard.write(a, "old");
            state.settings.url_letters = case.letters;
            state.settings.uppercase_insert = case.enabled;
            if (named) try state.startHints(.copy, .{ .name = "link", .pattern = "(https://[abc][.]org)" }) else try state.startLinks(.copy);
            try std.testing.expect(state.links != null);
            try std.testing.expectEqualSlices(u16, case.letters, state.links.?.items.items[0].label);
            // Shift on the prefix must neither enable nor suppress insertion.
            try state.linkInput(.{ .vk = @intCast(case.letters[0]), .shift = !case.shift }, case.letters[0], false);
            try std.testing.expectEqual(1, state.links.?.used);
            const letter = case.letters[1];
            try state.linkInput(.{ .vk = if (letter == ';') c.VK_OEM_1 else @intCast(letter), .shift = case.shift }, letter, false);
            try std.testing.expect(state.links == null);
            const copied = try state.clipboard.read(a);
            defer a.free(copied);
            try std.testing.expectEqualStrings("https://a.org", copied);
            try task.send("!");
        }
    }
    try checkClipboardKeys(&state);
    try std.testing.expectEqual(@as(u32, 42), try task.wait(5000));
}

fn checkClipboardKeys(state: *Window) !void {
    const a = state.storage.allocator();
    state.primary_text = try allocator.dupe(u8, "primary");
    defer if (state.primary_text) |text| allocator.free(text);
    try state.clipboard.write(a, "original");
    try pressWindowBinding(state, "Control+Shift+c");
    try std.testing.expectEqualStrings("original", try state.clipboard.read(a));
    {
        c.AcquireSRWLockExclusive(&state.lock);
        defer c.ReleaseSRWLockExclusive(&state.lock);
        try state.terminal.select(.{ .x = 8, .y = 0 }, .{ .x = 12, .y = 0 });
    }
    try pressWindowBinding(state, "Control+Shift+c");
    try std.testing.expectEqualStrings("a.org", try state.clipboard.read(a));
    try std.testing.expectEqualStrings("primary", state.primary_text.?);
    try pressWindowBinding(state, "Control+Shift+v");
    try pressWindowBinding(state, "Shift+Insert");
    try state.settings.bindings.set(a, "primary-paste", "F9");
    try state.settings.bindings.set(a, "clipboard-paste", "Shift+Insert");
    try state.settings.bindings.validate();
    state.write("\x1b[?2004l");
    try pressWindowBinding(state, "Shift+Insert");
    try pressWindowBinding(state, "F9");
}

test "URL labels route named regex copy bindings to distinct captures" {
    try isolatedInputTest(exerciseWindowInput, .{.regex_keys});
}

fn exerciseRegexKeys(state: *Window) !void {
    const a = state.storage.allocator();
    state.view = try grid.Grid.init();
    defer state.view.deinit();
    defer state.endLinks();
    state.settings.url_letters = wide("12");
    try state.settings.rules.set(a, "issue", "regex", "id:([A-Z]+-[0-9]+)");
    try state.settings.rules.set(a, "hash", "regex", "rev:([0-9a-f]+)");
    try state.settings.bindings.setMany(a, "regex-copy", &.{ "[issue] F6 F7", "[hash] F8" });
    try state.settings.bindings.validate();
    state.terminal.write("id:AB-42 rev:dead\r\nid:XY-7 rev:cafe");
    for ([_]struct { []const u8, u8, []const u8 }{
        .{ "F6", '1', "XY-7" },
        .{ "F8", '2', "dead" },
        .{ "F7", '2', "AB-42" },
        .{ "F8", '1', "cafe" },
    }) |case| {
        try pressWindowBinding(state, case[0]);
        try std.testing.expect(state.links != null);
        try std.testing.expectEqual(2, state.links.?.items.items.len);
        try state.linkKey(.{ .vk = case[1] });
        try std.testing.expect(state.links == null);
        try std.testing.expectEqualStrings(case[2], try state.clipboard.read(a));
    }
}

test "URL labels filter and copy from the frozen viewport" {
    const a = std.testing.allocator;
    var block: c.HGLOBAL = null;
    defer if (block) |handle| {
        _ = c.GlobalFree(handle);
    };
    var state = Window{
        .source = .{ .io = std.testing.io, .path = null },
        .terminal = try Terminal.init(40, 20),
        .clipboard = .{ .owner = null, .test_block = &block },
        .renderer = undefined,
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(a),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    state.view = try grid.Grid.init();
    defer state.view.deinit();
    defer state.endLinks();
    try state.startLinks(.copy);
    try std.testing.expect(state.links == null);
    state.terminal.write("https://prefix\x1b]8;;https://real\x07中xy\x1b]8;;\x07suffix");
    try state.startLinks(.copy);
    try std.testing.expectEqual(1, state.links.?.items.items.len);
    try std.testing.expectEqualStrings("https://real", state.links.?.items.items[0].uri);
    state.endLinks();
    state.terminal.write("\x1bc\x1b[1;38H\x1b]8;;https://real\x07abcdefgh\r\nij\x1b]8;;\x07");
    try state.startLinks(.copy);
    try std.testing.expectEqual(2, state.links.?.items.items.len);
    try std.testing.expectEqual(2, state.links.?.items.items[1].y);
    state.endLinks();
    state.terminal.write("\x1bc\x1b]8;id=a;https://one\x07ab\x1b]8;;\x07 gap\r\n" ++
        "\x1b]8;id=a;https://one\x07中\x1b]8;id=b;https://one\x07cd" ++
        "\x1b]8;id=a;https://two\x07ef\x1b]8;;\x07");
    try state.startLinks(.copy);
    const grouped = state.links.?.items.items;
    try std.testing.expectEqual(3, grouped.len);
    try std.testing.expectEqual(0, grouped[0].y);
    try std.testing.expectEqual(2, grouped[1].x);
    try std.testing.expectEqualSlices(u16, grouped[0].label, grouped[1].label);
    try std.testing.expectEqualStrings("https://two", grouped[2].uri);
    state.endLinks();
    state.terminal.write("\x1bcmailto:user@example.org www.example.org");
    try state.startLinks(.launch);
    try std.testing.expect(state.links == null);
    try state.startLinks(.copy);
    try std.testing.expectEqual(2, state.links.?.items.items.len);
    try std.testing.expectEqualStrings("mailto:user@example.org", state.links.?.items.items[0].uri);
    try std.testing.expectEqualStrings("www.example.org", state.links.?.items.items[1].uri);
    state.endLinks();
    state.terminal.write("\x1bc");
    state.terminal.write("\x1b]66;w=2;https://\x07a\x1b]66;w=6;.org\x07");
    try state.startLinks(.copy);
    try std.testing.expectEqual(1, state.links.?.items.items.len);
    try std.testing.expectEqualStrings("https://a.org", state.links.?.items.items[0].uri);
    state.endLinks();
    try state.startHints(.copy, .{ .name = "link", .pattern = "(https://a[.]org)" });
    try std.testing.expectEqual(1, state.links.?.items.items.len);
    try std.testing.expectEqual(8, state.links.?.items.items[0].end.?.x);
    state.endLinks();
    state.terminal.write("\x1bc");
    state.settings.url_letters = wide("09");
    state.terminal.write("https://a.org\r\nhttps://b.org\r\nhttps://c.org");
    try state.startLinks(.copy);
    try state.linkKey(.{ .vk = '0' });
    try std.testing.expectEqual(1, state.links.?.used);
    try state.linkKey(.{ .vk = c.VK_BACK });
    try std.testing.expectEqual(0, state.links.?.used);
    state.endLinks();
    state.settings.url_letters = wide("äé");
    try state.startLinks(.copy);
    state.settings.url_letters = wide("09");
    try state.linkInput(.{ .vk = 'A' }, 'ä', false);
    try std.testing.expectEqual(1, state.links.?.used);
    try state.linkInput(.{ .vk = 'E', .ctrl = true }, 'é', false);
    try state.linkInput(.{ .vk = c.VK_F6 }, null, false);
    try std.testing.expectEqual(1, state.links.?.used);
    try state.linkInput(.{ .vk = 'E', .ctrl = true, .alt = true }, 'é', true);
    try std.testing.expect(state.links == null);
    const chosen = try state.clipboard.read(a);
    defer a.free(chosen);
    try std.testing.expectEqualStrings("https://a.org", chosen);
    try state.startLinks(.copy);
    try std.testing.expectEqualSlices(u16, wide("09"), state.links.?.alphabet);
    state.endLinks();
    state.terminal.write("\x1bc");
    for (state.settings.url_letters) |_| state.terminal.write("https://example.org/?to=https://a\r\n");
    state.terminal.write("\x1b]8;;https://example.org/real\x07label\x1b]8;;\x07");
    try state.startLinks(.copy);
    try std.testing.expectEqual(3, state.links.?.items.items.len);
    try std.testing.expect(state.links.?.cells[0].detected_url);
    state.settings.url_letters = wide("AB");
    try state.linkKey(.{ .vk = '0', .ctrl = true });
    try state.linkKey(.{ .vk = 'T' });
    try std.testing.expect(state.links.?.show_uri);
    try std.testing.expectEqualSlices(u16, wide("0 https://example.org/real"), state.links.?.items.items[2].detail);
    for (state.links.?.items.items[0..2]) |item| try std.testing.expectEqualSlices(u16, wide("9"), item.label);
    try std.testing.expectEqual(0, state.links.?.used);
    state.terminal.write("\x1b[2J");
    try state.linkKey(.{ .vk = c.VK_NUMPAD0 });
    try std.testing.expect(state.links == null);
    const target = try state.clipboard.read(a);
    defer a.free(target);
    try std.testing.expectEqualStrings("https://example.org/real", target);
    state.terminal.write("\x1b[2J\x1b[H:a:bc");
    const anchored = "^:([[.a.]-[.c.]]+)";
    for ([_]bool{ false, true }) |url| {
        if (url) {
            state.settings.url_regex = anchored;
            try state.startLinks(.copy);
        } else try state.startHints(.copy, .{ .name = "letters", .pattern = anchored });
        const hits = state.links.?.items.items;
        try std.testing.expectEqual(2, hits.len);
        try std.testing.expectEqual(1, hits[0].x);
        try std.testing.expectEqual(3, hits[1].x);
        try std.testing.expectEqualStrings("a", hits[0].uri);
        try std.testing.expectEqualStrings("bc", hits[1].uri);
        state.endLinks();
        state.settings.url_regex = null;
    }
    state.terminal.write("\x1b[2J\x1b[Hb:aa:b:cc");
    for ([_]bool{ false, true }) |url| {
        const paired = "(([a-c])|b)\\2";
        if (url) {
            state.settings.url_regex = paired;
            try state.startLinks(.copy);
        } else try state.startHints(.copy, .{ .name = "paired", .pattern = paired });
        const hits = state.links.?.items.items;
        try std.testing.expectEqual(2, hits.len);
        try std.testing.expectEqual(2, hits[0].x);
        try std.testing.expectEqual(7, hits[1].x);
        try std.testing.expectEqualStrings("a", hits[0].uri);
        try std.testing.expectEqualStrings("c", hits[1].uri);
        state.endLinks();
        state.settings.url_regex = null;
    }
    // A final empty capture consumes the first match but creates no label.
    state.terminal.write("\x1b[2J\x1b[Ha:aa");
    for ([_]bool{ false, true }) |url| {
        const nested = "((a?)?){0,2}";
        if (url) {
            state.settings.url_regex = nested;
            try state.startLinks(.copy);
        } else try state.startHints(.copy, .{ .name = "nested", .pattern = nested });
        const hits = state.links.?.items.items;
        try std.testing.expectEqual(1, hits.len);
        try std.testing.expectEqual(3, hits[0].x);
        try std.testing.expectEqualStrings("a", hits[0].uri);
        state.endLinks();
        state.settings.url_regex = null;
    }
    state.terminal.write("\x1b[2J\x1b[Haa:aa");
    for ([_]bool{ false, true }) |url| {
        for ([_]struct { [:0]const u8, []const u8 }{
            .{ "(a|aa)(a?)", "a" },
            .{ "(a+?)(a*)", "aa" },
            .{ "(|a)a*", "a" },
        }) |case| {
            if (url) {
                state.settings.url_regex = case[0];
                try state.startLinks(.copy);
            } else try state.startHints(.copy, .{ .name = "tie", .pattern = case[0] });
            const hits = state.links.?.items.items;
            try std.testing.expectEqual(2, hits.len);
            for (hits, [_]u16{ 0, 3 }) |hit, x| {
                try std.testing.expectEqual(x, hit.x);
                try std.testing.expectEqualStrings(case[1], hit.uri);
            }
            state.endLinks();
            state.settings.url_regex = null;
        }
    }
    state.terminal.write("\x1b[2J\x1b[Haaab:aaab");
    for ([_]bool{ false, true }) |url| {
        const repeated = "(a{1,3})(ab){,1}";
        if (url) {
            state.settings.url_regex = repeated;
            try state.startLinks(.copy);
        } else try state.startHints(.copy, .{ .name = "repeated", .pattern = repeated });
        const hits = state.links.?.items.items;
        try std.testing.expectEqual(2, hits.len);
        for (hits, [_]u16{ 0, 5 }) |hit, x| {
            try std.testing.expectEqual(x, hit.x);
            try std.testing.expectEqualStrings("aa", hit.uri);
        }
        state.endLinks();
        state.settings.url_regex = null;
    }
    state.terminal.write("\x1b[2J\x1b[H中id:一二\x1b[2;37Hid:abcdef\r\nid:\r\nabc");
    try state.startHints(.copy, .{ .name = "id", .pattern = "id:([一二a-f]+)" });
    try std.testing.expectEqual(2, state.links.?.items.items.len);
    try std.testing.expectEqual(5, state.links.?.items.items[0].x);
    try std.testing.expectEqual(39, state.links.?.items.items[1].x);
    try std.testing.expectEqualStrings("abcdef", state.links.?.items.items[1].uri);
    try state.linkKey(.{ .vk = 'B' });
    const actual = try state.clipboard.read(a);
    defer a.free(actual);
    try std.testing.expectEqualStrings("一二", actual);
    state.terminal.write("\x1b[2J\x1b[H\x1b]8;;https://real.test\x07id:123\x1b]8;;\x07 id:456\r\nhttps://example.org");
    state.settings.url_regex = "(id:[[:digit:]]+)";
    try state.startLinks(.copy);
    try std.testing.expectEqual(2, state.links.?.items.items.len);
    try std.testing.expectEqualStrings("https://real.test", state.links.?.items.items[0].uri);
    try std.testing.expectEqualStrings("id:456", state.links.?.items.items[1].uri);
    state.endLinks();
    try state.startLinks(.launch);
    try std.testing.expectEqual(1, state.links.?.items.items.len);
    try std.testing.expectEqualStrings("https://real.test", state.links.?.items.items[0].uri);
    state.endLinks();
    state.renderer = try Renderer.init(Metrics.scaled(96, .{}, state.settings.font_px), state.settings.family);
    defer state.renderer.deinit();
    state.grid_cols = 40;
    state.grid_rows = 20;
    const m = state.renderer.metrics;
    const pos = @as(isize, m.top) * 65536 + m.left + 9 * m.width;
    try std.testing.expect(try state.followLink(pos, true));
    const custom = try state.clipboard.read(a);
    defer a.free(custom);
    try std.testing.expectEqualStrings("id:456", custom);
    try std.testing.expect(!try state.followLink(pos, false));

    const path: [65537]u8 = @splat('a');
    const long_target = "https://example.org/" ++ path ++ "/中文";
    const open = "\x1b]8;id=group;" ++ long_target ++ "\x07";
    state.settings.url_letters = wide("AB");
    state.terminal.write("\x1bc" ++ open ++ "first\x1b]8;;\x07 gap\r\n" ++ open ++ "second\x1b]8;;\x07");
    try state.startLinks(.launch);
    try std.testing.expectEqual(1, state.links.?.items.items.len);
    try std.testing.expectEqualStrings(long_target, state.links.?.items.items[0].uri);
    state.endLinks();
    try state.startLinks(.copy);
    try state.linkKey(.{ .vk = 'A' });
    const copied = try state.clipboard.read(a);
    defer a.free(copied);
    try std.testing.expectEqualStrings(long_target, copied);
}

test "OSC 52 keeps primary and isolated clipboard replies separate" {
    var block: c.HGLOBAL = null;
    defer if (block) |handle| {
        _ = c.GlobalFree(handle);
    };
    var state = Window{
        .source = .{ .io = std.testing.io, .path = null },
        .terminal = try Terminal.init(40, 3),
        .clipboard = .{ .owner = null, .test_block = &block },
        .renderer = undefined,
        .settings = .{ .osc52 = .enabled },
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer if (state.primary_text) |value| allocator.free(value);
    state.syncFocus(true);
    try std.testing.expect(state.clipboardSource(.{ .target = 'p', .alternate = 'c' }) == null);
    state.terminal.write("\x1b]52;c;YQ==\x07\x1b]52;pc;?\x07\x1b]52;cs;Yg==\x07\x1b]52;spc;?\x07");
    var multi = state.terminal.takeClipboard();
    defer multi.clear();
    try std.testing.expectEqual(4, multi.count);
    _ = try state.exchangeClipboard(multi.items[0]);
    try std.testing.expectEqual(@as(?u8, 'c'), state.clipboardSource(multi.items[1]));
    _ = try state.exchangeClipboard(multi.items[2]);
    try std.testing.expectEqual(@as(?u8, 's'), state.clipboardSource(multi.items[3]));
    try std.testing.expectEqualStrings("b", state.primary_text.?);
    const copied = try state.clipboard.read(allocator);
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("b", copied);
    const stream = "\x1b]52;c;5Lit5paH\x07\x1b]52;p;YQ==\x07\x1b]52;c;?\x07\x1b]52;p;?\x1b\\";
    state.terminal.write(stream);
    const original = state.clipboard_reset;
    try std.testing.expect(state.clipboardCurrent(original));
    state.syncFocus(false);
    state.terminal.write(stream);
    try std.testing.expect(!state.terminal.hasAlerts());
    state.syncFocus(true);
    try std.testing.expect(!state.clipboardCurrent(original));
    const renewed = state.clipboard_reset;
    state.notice_reset_pending.store(true, .release);
    try std.testing.expect(!state.clipboardCurrent(renewed));
    state.notice_reset_pending.store(false, .release);
    try state.focus(false);
    try state.focus(true);
    try std.testing.expect(!state.clipboardCurrent(renewed));
    state.terminal.write(stream);
    var requests = state.terminal.takeClipboard();
    defer requests.clear();
    try std.testing.expectEqual(4, requests.count);
    for (requests.items[0..4], 0..) |req, i| {
        const response = try state.exchangeClipboard(req);
        if (i < 2) try std.testing.expect(response == null) else {
            defer allocator.free(response.?);
            try std.testing.expectEqualStrings(if (i == 2) "\x1b]52;c;5Lit5paH\x07" else "\x1b]52;p;YQ==\x1b\\", response.?);
        }
    }
}

pub fn testIsolatedClipboard() !void {
    if (!@import("builtin").is_test) @compileError("test only");
    const original = c.GetProcessWindowStation() orelse return error.NoStation;
    var buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "TermoleTest-{d}-{d}\x00", .{ c.GetCurrentProcessId(), c.GetTickCount64() });
    const rights = c.WINSTA_CREATEDESKTOP | c.WINSTA_ACCESSCLIPBOARD | c.WINSTA_READATTRIBUTES | c.WINSTA_ACCESSGLOBALATOMS;
    const station = c.CreateWindowStationA(name.ptr, c.CWF_CREATE_ONLY, rights, null) orelse {
        std.debug.print("CreateWindowStation failed ({d})\n", .{c.GetLastError()});
        return error.CreateStation;
    };
    defer _ = c.CloseWindowStation(station);
    var flags: c.USEROBJECTFLAGS = .{};
    if (station == original or c.GetUserObjectInformationW(station, c.UOI_FLAGS, &flags, @sizeOf(c.USEROBJECTFLAGS), null) == 0 or
        flags.dwFlags & c.WSF_VISIBLE != 0) return error.NotIsolated;
    if (c.SetProcessWindowStation(station) == 0) return error.SetStation;
    defer _ = c.SetProcessWindowStation(original);
    const desktop = c.CreateDesktopW(wide("Test"), null, null, 0, c.GENERIC_ALL, null) orelse return error.CreateDesktop;
    defer _ = c.CloseDesktop(desktop);
    // The test runner thread may already own USER objects. Attach a fresh
    // thread before creating any windows and let thread exit detach it.
    const Probe = struct {
        fn run(target: c.HDESK, result: *anyerror!void) void {
            if (c.SetThreadDesktop(target) == 0) {
                result.* = error.SetDesktop;
                return;
            }
            if (c.GetThreadDesktop(c.GetCurrentThreadId()) != target) {
                result.* = error.NotIsolated;
                return;
            }
            result.* = checkDelayedClipboard(true);
        }
    };
    if (c.GetProcessWindowStation() != station) return error.NotIsolated;
    var result: anyerror!void = error.NotIsolated;
    const worker = try std.Thread.spawn(.{}, Probe.run, .{ desktop, &result });
    worker.join();
    return result;
}

test "OSC 52 delayed owner message invalidates a pending grant without publishing clipboard data" {
    try checkDelayedClipboard(false);
}

fn checkDelayedClipboard(comptime native: bool) !void {
    const Owner = struct {
        threadlocal var revoke: bool = false;
        threadlocal var rendered: bool = false;
        fn proc(hwnd: c.HWND, msg: c.UINT, w: c.WPARAM, l: c.LPARAM) callconv(.c) c.LRESULT {
            if (msg != c.WM_RENDERFORMAT or w != c.CF_UNICODETEXT) return c.DefWindowProcW(hwnd, msg, w, l);
            if (revoke) active.?.syncFocus(false);
            const data = std.unicode.utf8ToUtf16LeStringLiteral("延迟🦀");
            const bytes = std.mem.sliceAsBytes(data[0 .. data.len + 1]);
            const block = c.GlobalAlloc(c.GMEM_MOVEABLE, bytes.len) orelse return 0;
            defer if (!rendered) {
                _ = c.GlobalFree(block);
            };
            const dest: [*]u8 = @ptrCast(c.GlobalLock(block) orelse return 0);
            @memcpy(dest[0..bytes.len], bytes);
            _ = c.GlobalUnlock(block);
            if (native) {
                rendered = c.SetClipboardData(c.CF_UNICODETEXT, block) != null;
            } else {
                active.?.clipboard.test_block.?.* = block;
                rendered = true;
            }
            return 0;
        }
    };
    const instance = c.GetModuleHandleW(null);
    const class = c.WNDCLASSW{ .lpfnWndProc = Owner.proc, .hInstance = instance, .lpszClassName = wide("DelayedOwner") };
    if (c.RegisterClassW(&class) == 0) return error.RegisterClass;
    defer _ = c.UnregisterClassW(class.lpszClassName, instance);
    const hwnd = c.CreateWindowExW(0, class.lpszClassName, null, c.WS_POPUP, 0, 0, 1, 1, null, null, instance, null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .terminal = try Terminal.init(10, 4),
        .clipboard = .{ .owner = hwnd },
        .renderer = undefined,
        .settings = .{ .osc52 = .enabled },
        .storage = std.heap.ArenaAllocator.init(allocator),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    active = &state;
    defer active = null;
    for ([_]bool{ true, false }) |revoke| {
        state.syncFocus(true);
        const reset = state.clipboard_reset;
        Owner.revoke = revoke;
        Owner.rendered = false;
        var slot: c.HGLOBAL = null;
        defer if (slot) |block| {
            _ = c.GlobalFree(block);
        };
        if (native) {
            if (c.OpenClipboard(hwnd) == 0) return error.ClipboardBusy;
            defer _ = c.CloseClipboard();
            if (c.EmptyClipboard() == 0) return error.ClipboardWrite;
            _ = c.SetClipboardData(c.CF_UNICODETEXT, null);
        } else {
            state.clipboard.test_block = &slot;
            state.clipboard.test_renderer = hwnd;
        }
        try std.testing.expect(!Owner.rendered);
        const text = if (native) try state.clipboard.readNative(std.testing.allocator, 65536) else try state.clipboard.readLimited(std.testing.allocator, 65536);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings("延迟🦀", text);
        try std.testing.expect(Owner.rendered);
        try std.testing.expectEqual(!revoke, state.clipboardCurrent(reset));
    }
}

test "OSC 52 clipboard limits precede allocation and failed writes preserve primary selection" {
    var block: c.HGLOBAL = null;
    defer if (block) |handle| {
        _ = c.GlobalFree(handle);
    };
    var state = Window{
        .source = .{ .io = std.testing.io, .path = null },
        .terminal = try Terminal.init(10, 4),
        .clipboard = .{ .owner = null, .test_block = &block },
        .renderer = undefined,
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(allocator),
        .primary_text = try allocator.dupe(u8, "old"),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer allocator.free(state.primary_text.?);
    const a = std.testing.allocator;
    var sample: [65537]u8 = @splat('a');
    @memcpy(sample[65532..65536], "🦀");
    try state.clipboard.write(a, sample[0..65536]);
    const reply = (try state.exchangeClipboard(.{ .target = 'c' })).?;
    defer allocator.free(reply);
    try std.testing.expectEqual(9 + std.base64.standard.Encoder.calcSize(65536), reply.len);
    var fail = std.heap.FixedBufferAllocator.init(&.{});
    for (0..2) |i| {
        if (i == 1) @memset(&sample, 'x');
        try state.clipboard.write(a, &sample);
        try std.testing.expectError(error.ClipboardReplyTooLarge, state.clipboard.readLimited(fail.allocator(), 65536));
        try std.testing.expectError(error.ClipboardReplyTooLarge, state.exchangeClipboard(.{ .target = 'c' }));
    }
    state.clipboard.test_block = null;
    var text = "new".*;
    try std.testing.expectError(error.MissingTestClipboard, state.exchangeClipboard(.{ .target = 'p', .alternate = 'c', .text = &text }));
    try std.testing.expectEqualStrings("old", state.primary_text.?);
    state.terminal.write("test");
    try state.terminal.select(.{ .x = 0, .y = 0 }, .{ .x = 3, .y = 0 });
    try std.testing.expectError(error.MissingTestClipboard, state.copySelection(.both));
    try std.testing.expectEqualStrings("old", state.primary_text.?);
}

test "script and selection copy share Unicode clipboard blocks without publishing" {
    const a = std.testing.allocator;
    var block: c.HGLOBAL = null;
    defer if (block) |handle| {
        _ = c.GlobalFree(handle);
    };
    const clipboard = Clipboard{ .owner = null, .test_block = &block };
    try std.testing.expectError(error.NoClipboardText, clipboard.read(a));
    const sample = "中文 🦀\r\nsecond";
    try clipboard.write(a, sample);
    try std.testing.expectError(error.EmbeddedNul, clipboard.write(a, "bad\x00data"));
    var state = Window{
        .source = .{ .io = std.testing.io, .path = null },
        .terminal = try Terminal.init(40, 3),
        .clipboard = clipboard,
        .renderer = undefined,
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(a),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer state.runtime.deinit();
    state.settings.context = try state.runtime.evaluate(std.testing.io, state.storage.allocator(), &state.settings,
        \\termole.on('ready', () => {
        \\  if (termole.clipboardRead() !== '中文 🦀\r\nsecond') throw Error();
        \\  let errors = 0;
        \\  try { termole.clipboardWrite('a\0b'); } catch { errors++; }
        \\  try { termole.clipboardWrite(42); } catch { errors++; }
        \\  try { termole.clipboardRead(1); } catch { errors++; }
        \\  if (errors !== 3) throw Error();
        \\  termole.clipboardWrite('');
        \\  if (termole.clipboardRead() !== '') throw Error();
        \\  termole.clipboardWrite('脚本 🦀');
        \\});
    , "clipboard.js");
    defer state.settings.context.deinit();
    try state.settings.context.emit(.{ .kind = .ready });
    try state.tick();
    const result = try clipboard.read(a);
    defer a.free(result);
    try std.testing.expectEqualStrings("脚本 🦀", result);
    state.terminal.write("hello world");
    defer if (state.primary_text) |text| allocator.free(text);
    try state.terminal.select(.{ .x = 0, .y = 0 }, .{ .x = 4, .y = 0 });
    try state.copySelection(.primary);
    try std.testing.expectEqualStrings("hello", state.primary_text.?);
    const unchanged = try clipboard.read(a);
    defer a.free(unchanged);
    try std.testing.expectEqualStrings("脚本 🦀", unchanged);
    try state.terminal.select(.{ .x = 6, .y = 0 }, .{ .x = 10, .y = 0 });
    try state.copySelection(.none);
    try std.testing.expectEqualStrings("hello", state.primary_text.?);
    try state.copySelection(.both);
    state.terminal.clearSelection();
    try state.copySelection(.primary);
    try std.testing.expectEqualStrings("world", state.primary_text.?);
    const both = try clipboard.read(a);
    defer a.free(both);
    try std.testing.expectEqualStrings("world", both);
    try state.terminal.select(.{ .x = 0, .y = 0 }, .{ .x = 4, .y = 0 });
    try state.copy();
    try std.testing.expectEqualStrings("world", state.primary_text.?);
    const copied = try clipboard.read(a);
    defer a.free(copied);
    try std.testing.expectEqualStrings("hello", copied);
    state.renderer = try Renderer.init(Metrics.scaled(96, .{}, state.settings.font_px), state.settings.family);
    defer state.renderer.deinit();
    state.grid_cols = 40;
    state.grid_rows = 3;
    state.terminal.write("\r\x1b]8;;https://example.org/target\x07label\x1b]8;;\x07");
    try std.testing.expect(try state.followLink(16 * 65536 + 20, true));
    const target = try clipboard.read(a);
    defer a.free(target);
    try std.testing.expectEqualStrings("https://example.org/target", target);
    try std.testing.expect(!try state.followLink(0, true));
}

// Each hosted window owns its UI thread and message loop.
threadlocal var active: ?*Window = null;
const window_class = wide("Termole.Zig");
const reload_message = c.WM_APP + 2;
const command_message = c.WM_APP + 3;
const alert_message = c.WM_APP + 4;
const pipe_message = c.WM_APP + 5;
const notification_message = c.WM_APP + 6;
const read_failure_message = c.WM_APP + 7;

const ReloadPhase = enum(u2) { prepare, commit_reset, commit, cancel };

fn reloadRequest(hwnd: c.HWND, pid: u32, phase: ReloadPhase) !usize {
    const request: isize = (@as(isize, c.GetCurrentProcessId()) << 2) | @backingInt(phase);
    var result: usize = 0;
    if (c.SendMessageTimeoutW(hwnd, reload_message, pid, request, c.SMTO_ABORTIFHUNG | c.SMTO_ERRORONEXIT, 5000, &result) == 0) return error.ReloadUnavailable;
    return switch (result) {
        1, 2, 4 => result,
        3 => error.ReloadBusy,
        else => error.ReloadFailed,
    };
}

pub fn reloadProcess(pid: u32) !void {
    var previous: c.HWND = null;
    var targets: std.ArrayList(c.HWND) = .empty;
    defer targets.deinit(allocator);
    // FindWindowEx traverses Z order, which can change during script loading.
    while (c.FindWindowExW(null, previous, window_class, null)) |hwnd| {
        previous = hwnd;
        var owner: u32 = 0;
        if (c.GetWindowThreadProcessId(hwnd, &owner) != 0 and owner == pid)
            try targets.append(allocator, hwnd);
    }
    if (targets.items.len == 0) return error.WindowNotFound;
    var prepared: usize = 0;
    var committed: usize = 0;
    errdefer for (targets.items[committed..prepared]) |target| {
        _ = reloadRequest(target, pid, .cancel) catch {};
    };
    // Parse and evaluate every source before replacing any live context.
    for (targets.items) |target| {
        if (try reloadRequest(target, pid, .prepare) == 2) continue;
        targets.items[prepared] = target;
        prepared += 1;
    }
    if (prepared == 0) return error.NoConfigSource;
    var scripts_reset = false;
    for (targets.items[0..prepared]) |target| {
        const result = try reloadRequest(target, pid, if (scripts_reset) .commit else .commit_reset);
        if (result == 4) scripts_reset = true;
        committed += 1;
    }
}

const Touch = struct {
    id: u32,
    start: u32,
    delay: u32,
    origin: c.POINT,
    mode: enum { held, scroll, drag } = .held,

    const Motion = union(enum) {
        none,
        begin,
        drag,
        scroll: struct { rows: i32, cols: i32 },
    };

    fn move(self: *Touch, now: u32, point: c.POINT, width: i32, height: i32) Motion {
        if (self.mode == .drag) return .drag;
        if (self.mode == .held and now -% self.start > self.delay) {
            self.mode = .drag;
            return .begin;
        }
        const rows = @divTrunc(point.y - self.origin.y, @max(height, 1));
        const cols = @divTrunc(point.x - self.origin.x, @max(width, 1));
        if (rows == 0 and cols == 0) return .none;
        self.mode = .scroll;
        self.origin.x += cols * @max(width, 1);
        self.origin.y += rows * @max(height, 1);
        return .{ .scroll = .{ .rows = rows, .cols = cols } };
    }

    fn packedPoint(point: c.POINT) c.LPARAM {
        const x: u16 = @bitCast(std.math.cast(i16, point.x) orelse 0);
        const y: u16 = @bitCast(std.math.cast(i16, point.y) orelse 0);
        return @intCast(@as(usize, y) << 16 | x);
    }

    fn wheel(hwnd: c.HWND, msg: c.UINT, ticks: i32, screen: c.POINT) void {
        if (ticks == 0) return;
        const delta: u16 = @bitCast(@as(i16, @intCast(std.math.clamp(ticks, -120, 120) * 120)));
        _ = procedure(hwnd, msg, @as(usize, delta) << 16, packedPoint(screen));
    }

    fn cancel(state: *Window, hwnd: c.HWND) void {
        const current = state.touch orelse return;
        state.touch = null;
        if (current.mode != .drag) return;
        if (state.captured.first() != null) _ = procedure(hwnd, c.WM_LBUTTONUP, 0, packedPoint(state.last_touch));
        state.finishDrag();
        if (state.captured.first() == null and c.GetCapture() == hwnd) _ = c.ReleaseCapture();
    }

    fn handle(state: *Window, hwnd: c.HWND, msg: c.UINT, w: c.WPARAM) bool {
        const id: u32 = @truncate(w & 0xffff);
        const ours = if (state.touch) |t| t.id == id else false;
        var info: c.POINTER_INFO = undefined;
        if (msg == c.WM_POINTERCAPTURECHANGED or w & (@as(usize, c.POINTER_MESSAGE_FLAG_CANCELED) << 16) != 0 or c.GetPointerInfo(id, &info) == 0) {
            if (ours) cancel(state, hwnd);
            return ours;
        }
        return contact(state, hwnd, msg, info);
    }

    fn contact(state: *Window, hwnd: c.HWND, msg: c.UINT, info: c.POINTER_INFO) bool {
        if (info.pointerType != c.PT_TOUCH) return false;
        const id = info.pointerId;
        var point = info.ptPixelLocation;
        if (c.ScreenToClient(hwnd, &point) == 0) return true;
        if (msg == c.WM_POINTERDOWN) {
            if (state.touch == null and state.captured.first() == null and state.anchor == null and info.pointerFlags & c.POINTER_FLAG_PRIMARY != 0) {
                state.touch = .{ .id = id, .origin = point, .start = info.dwTime, .delay = state.settings.long_press_delay };
            }
            return true;
        }
        if (state.touch == null or state.touch.?.id != id) return true;
        const t = &state.touch.?;
        if (msg == c.WM_POINTERUP) {
            const ending = t.*;
            state.touch = null;
            if (ending.mode == .scroll) return true;
            if (ending.mode == .held) _ = procedure(hwnd, c.WM_LBUTTONDOWN, c.MK_LBUTTON, packedPoint(ending.origin));
            _ = procedure(hwnd, c.WM_LBUTTONUP, 0, packedPoint(if (ending.mode == .held) ending.origin else point));
            return true;
        }
        state.last_touch = point;
        const metrics = state.renderer.metrics;
        const motion = t.move(info.dwTime, point, metrics.width, metrics.height);
        switch (motion) {
            .none => {},
            .begin, .drag => {
                if (motion == .begin) _ = procedure(hwnd, c.WM_LBUTTONDOWN, c.MK_LBUTTON, packedPoint(t.origin));
                if (state.touch != null) _ = procedure(hwnd, c.WM_MOUSEMOVE, c.MK_LBUTTON, packedPoint(point));
            },
            .scroll => |delta| {
                wheel(hwnd, c.WM_MOUSEWHEEL, delta.rows, info.ptPixelLocation);
                if (!state.closing.load(.acquire)) wheel(hwnd, c.WM_MOUSEHWHEEL, -delta.cols, info.ptPixelLocation);
            },
        }
        return true;
    }
};

test "multi-button mouse capture copies to the configured targets on release in either direction" {
    try isolatedInputTest(exerciseWindowInput, .{.targets});
}

test "multi-button mouse capture and search share configured word boundaries" {
    try isolatedInputTest(exerciseWindowInput, .{.words});
}

test "multi-button mouse capture preserves quote, row and rectangle extension modes" {
    try isolatedInputTest(exerciseWindowInput, .{.extend});
}

fn exerciseMouseExtension(state: *Window) !void {
    const first = "pre 'aa bb' last";
    const second = "next 'open";
    state.terminal.write(first ++ "\r\n" ++ second);
    const m = state.renderer.metrics;
    const hwnd = state.hwnd;
    const Gesture = struct {
        button: enum { left, right } = .left,
        count: u8 = 1,
        ctrl: bool = false,
        x: u16,
        y: u16 = 0,
        tip: ?Terminal.Cell = null,
        expected: []const u8,
    };
    for ([_]Gesture{
        .{ .count = 3, .x = 6, .expected = "aa bb" },
        .{ .button = .right, .x = 13, .expected = "aa bb' last" },
        .{ .button = .right, .ctrl = true, .x = 13, .expected = "aa bb' la" },
        .{ .button = .right, .x = 12, .expected = "aa bb' l" },
        .{ .count = 3, .x = 6, .tip = .{ .x = 1, .y = 0 }, .expected = "pre 'aa bb" },
        .{ .count = 4, .x = 6, .expected = first },
        .{ .button = .right, .x = 3, .y = 1, .expected = first ++ "\n" ++ second },
        .{ .count = 3, .x = 7, .y = 1, .expected = second },
        .{ .count = 4, .x = 7, .y = 1, .tip = .{ .x = 2, .y = 0 }, .expected = first ++ "\n" ++ second },
        .{ .ctrl = true, .x = 0, .tip = .{ .x = 2, .y = 1 }, .expected = "pre\nnex" },
        .{ .button = .right, .ctrl = true, .x = 6, .y = 1, .expected = "pre\nnex" },
        .{ .button = .right, .x = 1, .y = 1, .expected = "pr\nne" },
    }, 0..) |g, index| {
        errdefer std.debug.print("mouse extension gesture {d}\n", .{index});
        const start = Touch.packedPoint(.{ .x = m.left + g.x * m.width, .y = m.top + g.y * m.height });
        const mods: c.WPARAM = if (g.ctrl) c.MK_CONTROL else 0;
        const held = mods | @as(c.WPARAM, if (g.button == .left) c.MK_LBUTTON else c.MK_RBUTTON);
        state.clicks.count = 0;
        for (0..g.count) |i| {
            const down: c.UINT = if (g.button == .right) c.WM_RBUTTONDOWN else if (i % 2 == 0) c.WM_LBUTTONDOWN else c.WM_LBUTTONDBLCLK;
            _ = c.SendMessageW(hwnd, down, held, start);
            var end = start;
            if (i + 1 == g.count) {
                if (g.tip) |tip| {
                    end = Touch.packedPoint(.{ .x = m.left + tip.x * m.width, .y = m.top + tip.y * m.height });
                    _ = c.SendMessageW(hwnd, c.WM_MOUSEMOVE, held, end);
                }
            }
            _ = c.SendMessageW(hwnd, if (g.button == .left) c.WM_LBUTTONUP else c.WM_RBUTTONUP, mods, end);
            try std.testing.expect(state.anchor == null and c.GetCapture() != hwnd);
        }
        const text = try state.terminal.text(std.testing.allocator, .active_selection);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(g.expected, text);
        try std.testing.expectEqualStrings(g.expected, state.primary_text orelse return error.NoPrimarySelection);
    }
}

test "high resolution wheel scrolls the viewport and respects mouse tracking" {
    try isolatedInputTest(exerciseWindowInput, .{.wheel});
}

fn wheelInput(delta: i16, mods: c.WPARAM) c.WPARAM {
    const units: u16 = @bitCast(delta);
    return (@as(c.WPARAM, units) << 16) | mods;
}

fn exerciseWheelScroll(state: *Window) !void {
    state.keyboard = try Keyboard.init();
    defer state.keyboard.deinit();
    state.terminal.write("a\r\nb\r\nc\r\nd\r\ne\r\nf\r\ng\r\nh\r\ni\r\nj\r\nk\r\nl");
    var point = c.POINT{ .x = state.renderer.metrics.left, .y = state.renderer.metrics.top };
    try std.testing.expect(c.ClientToScreen(state.hwnd, &point) != 0);
    const pos = Touch.packedPoint(point);
    const check = struct {
        fn send(w: *Window, at: c.LPARAM, message: c.UINT, delta: i16, mods: c.WPARAM, top: u8) !void {
            _ = c.SendMessageW(w.hwnd, message, wheelInput(delta, mods), at);
            const visible = try w.terminal.text(std.testing.allocator, .visible);
            defer std.testing.allocator.free(visible);
            errdefer std.debug.print("wheel message={d} delta={d} mods={d} viewport={s}\n", .{ message, delta, mods, visible });
            try std.testing.expect(visible.len > 0 and visible[0] == top);
        }
    }.send;
    const a = state.storage.allocator();
    try check(state, pos, c.WM_MOUSEWHEEL, 39, 0, 'i');
    try check(state, pos, c.WM_MOUSEWHEEL, 1, 0, 'h');
    try check(state, pos, c.WM_MOUSEWHEEL, -40, 0, 'i');
    try state.settings.set(a, "scrollback", "multiplier", .{ .number = 1.5 });
    try check(state, pos, c.WM_MOUSEWHEEL, 120, 0, 'h');
    try check(state, pos, c.WM_MOUSEWHEEL, 120, 0, 'f');
    try check(state, pos, c.WM_MOUSEWHEEL, -120, 0, 'g');
    try check(state, pos, c.WM_MOUSEWHEEL, -120, 0, 'i');
    try state.settings.set(a, "scrollback", "multiplier", .{ .number = 1 });
    const bindings = &state.settings.mouse_bindings;
    try bindings.set(a, "scrollback-up-mouse", "BTN_WHEEL_BACK BTN_WHEEL_LEFT");
    try bindings.set(a, "scrollback-down-mouse", "BTN_WHEEL_FORWARD BTN_WHEEL_RIGHT");
    try bindings.validate();
    try check(state, pos, c.WM_MOUSEHWHEEL, -60, 0, 'i');
    try check(state, pos, c.WM_MOUSEWHEEL, 60, 0, 'i');
    try check(state, pos, c.WM_MOUSEHWHEEL, -60, 0, 'h');
    try check(state, pos, c.WM_MOUSEWHEEL, 60, 0, 'g');
    try check(state, pos, c.WM_MOUSEHWHEEL, 120, 0, 'h');
    state.terminal.write("\x1b[?1000h\x1b[?1006h");
    try check(state, pos, c.WM_MOUSEWHEEL, 120, 0, 'h');
    try check(state, pos, c.WM_MOUSEWHEEL, 120, c.MK_SHIFT, 'g');
    try bindings.set(a, "selection-override-modifiers", "none");
    // The same chord must be locally bound, but only work after tracking ends.
    try bindings.set(a, "scrollback-up-mouse", "BTN_WHEEL_BACK Shift+BTN_WHEEL_BACK");
    try bindings.validate();
    try check(state, pos, c.WM_MOUSEWHEEL, 120, c.MK_SHIFT, 'g');
    state.terminal.write("\x1b[?1000l");
    try check(state, pos, c.WM_MOUSEWHEEL, 120, c.MK_SHIFT, 'f');
}

test "multi-button mouse capture routes middle paste and remapped zoom" {
    try isolatedInputTest(exerciseWindowInput, .{.actions});
}

fn exerciseMouseActions(state: *Window) !void {
    const hwnd = state.hwnd;
    const a = state.storage.allocator();
    const bindings = &state.settings.mouse_bindings;
    defer state.query.text.deinit(allocator);
    defer state.last_query.deinit(allocator);
    defer if (state.search) |*search| search.deinit();
    state.primary_text = try allocator.dupe(u8, "选区");
    try state.clipboard.write(a, "clipboard");
    try state.find(.start);
    _ = c.SendMessageW(hwnd, c.WM_MBUTTONDOWN, c.MK_MBUTTON, 0);
    _ = c.SendMessageW(hwnd, c.WM_MBUTTONUP, 0, 0);
    try std.testing.expectEqualStrings("选区", state.query.text.items);
    try state.find(.cancel);

    state.settings.resize_keep_grid = false;
    try state.updateSize();
    const initial = state.renderer.metrics.zoom;
    const up = wheelInput(120, c.MK_CONTROL);
    const down = wheelInput(-120, c.MK_CONTROL);
    _ = c.SendMessageW(hwnd, c.WM_MOUSEWHEEL, up, 0);
    const larger = initial.adjust(state.settings.font_adjustment, 1);
    try std.testing.expectEqual(larger, state.renderer.metrics.zoom);
    _ = c.SendMessageW(hwnd, c.WM_MOUSEWHEEL, down, 0);
    try std.testing.expectEqual(initial, state.renderer.metrics.zoom);

    try bindings.set(a, "font-increase", "BTN_MIDDLE");
    try std.testing.expectError(error.DuplicateMouseBinding, bindings.validate());
    try bindings.set(a, "primary-paste", "Control+BTN_MIDDLE");
    try bindings.validate();
    _ = c.SendMessageW(hwnd, c.WM_MBUTTONDOWN, c.MK_MBUTTON, 0);
    _ = c.SendMessageW(hwnd, c.WM_MBUTTONUP, 0, 0);
    try std.testing.expectEqual(larger, state.renderer.metrics.zoom);
    try state.find(.start);
    _ = c.SendMessageW(hwnd, c.WM_MBUTTONDOWN, c.MK_MBUTTON | c.MK_CONTROL, 0);
    _ = c.SendMessageW(hwnd, c.WM_MBUTTONUP, c.MK_CONTROL, 0);
    try std.testing.expectEqualStrings("选区", state.query.text.items);
    try state.find(.cancel);
}

test "search editing and scrollback bindings preserve query and viewport boundaries" {
    try isolatedInputTest(exerciseWindowInput, .{.bindings});
}

fn exerciseSearchBindings(state: *Window) !void {
    const arena = state.storage.allocator();
    defer state.query.text.deinit(allocator);
    defer state.last_query.deinit(allocator);
    defer if (state.search) |*search| search.deinit();
    state.grid_rows = 4;
    state.grid_cols = 20;
    state.terminal.write("a\r\nb\r\nc\r\nd\r\ne\r\nf\r\ng\r\nh\r\ni\r\nj\r\nk\r\nl");
    const keys = [_][]const u8{ "F1", "F2", "F3", "F4", "F5", "F6", "Shift+Page_Up", "Shift+Page_Down" };
    for ([_][]const u8{ "scrollback-up-line", "scrollback-down-line", "scrollback-up-half-page", "scrollback-down-half-page", "scrollback-home", "scrollback-end" }, keys[0..6]) |action, key| {
        try state.settings.bindings.set(arena, action, key);
        try state.settings.search_bindings.set(arena, action, key);
    }
    for ([_]bool{ false, true }) |searching| {
        if (searching) {
            try state.find(.start);
            try state.searchInput("kl");
            try pressWindowBinding(state, "Left");
        }
        for ([_]struct { []const u8, u8 }{
            .{ "F6", 'i' },              .{ "F2", 'i' }, .{ "Shift+Page_Up", 'e' },
            .{ "F1", 'd' },              .{ "F2", 'e' }, .{ "F3", 'c' },
            .{ "F4", 'e' },              .{ "F5", 'a' }, .{ "F1", 'a' },
            .{ "Shift+Page_Down", 'e' }, .{ "F6", 'i' },
        }) |step| {
            errdefer std.debug.print("key={s} search={}\n", .{ step[0], searching });
            try pressWindowBinding(state, step[0]);
            const visible = try state.terminal.text(std.testing.allocator, .visible);
            defer std.testing.allocator.free(visible);
            try std.testing.expectEqual(step[1], visible[0]);
            if (searching) {
                try std.testing.expect(state.search != null);
                try std.testing.expectEqualStrings("kl", state.query.text.items);
                try std.testing.expectEqual(@as(usize, 1), state.query.cursor);
            }
        }
    }
    try state.find(.cancel);
    state.terminal.write("\x1b[?1049h");
    for (keys) |key| {
        const chord = try @import("bindings.zig").Chord.parse(key);
        try std.testing.expect(try state.dispatchChord(chord) == null);
    }
    try state.find(.start);
    try state.searchInput("alt");
    for (keys) |key| try pressWindowBinding(state, key);
    try std.testing.expectEqualStrings("alt", state.query.text.items);
    try state.find(.cancel);
    state.terminal.write("\x1b[?1049l");
    try state.find(.start);
    const phrase = "中e\u{301} 🦀z";
    try state.searchInput(phrase);
    for ([_]struct { []const u8, usize, []const u8 }{
        .{ "End", 12, phrase },           .{ "Delete", 12, phrase },
        .{ "Control+Left", 7, phrase },   .{ "Alt+b", 0, phrase },
        .{ "BackSpace", 0, phrase },      .{ "Right", 3, phrase },
        .{ "Control+f", 6, phrase },      .{ "Control+b", 3, phrase },
        .{ "Left", 0, phrase },           .{ "Control+Right", 7, phrase },
        .{ "Alt+f", 12, phrase },         .{ "Control+a", 0, phrase },
        .{ "Delete", 0, "e\u{301} 🦀z" },
        .{ "Right", 3, "e\u{301} 🦀z" },
        .{ "BackSpace", 0, " 🦀z" },
        .{ "Control+e", 6, " 🦀z" },
        .{ "Control+BackSpace", 1, " " }, .{ "Control+u", 0, "" },
        .{ "Delete", 0, "" },             .{ "BackSpace", 0, "" },
    }) |case| {
        errdefer std.debug.print("query key={s}\n", .{case[0]});
        try pressWindowBinding(state, case[0]);
        try std.testing.expectEqualStrings(case[2], state.query.text.items);
        try std.testing.expectEqual(case[1], state.query.cursor);
    }
    for ([_][]const u8{ "Control+Delete", "Alt+d" }) |key| {
        try state.searchInput(phrase);
        for ([_][]const u8{ "Home", key }) |name|
            try pressWindowBinding(state, name);
        try std.testing.expectEqualStrings("🦀z", state.query.text.items);
        try pressWindowBinding(state, "Control+k");
        try std.testing.expectEqualStrings("", state.query.text.items);
    }
}

test "search editing extends matches, pastes, enters codepoints and recalls the last query" {
    try isolatedInputTest(exerciseWindowInput, .{.search});
}

fn pressWindowBinding(state: *Window, key: []const u8) !void {
    errdefer std.debug.print("window binding {s}\n", .{key});
    try std.testing.expect((try state.dispatchChord(try @import("bindings.zig").Chord.parse(key))) orelse false);
}

fn exerciseSearchMatches(state: *Window) !void {
    const arena = state.storage.allocator();
    defer state.query.text.deinit(allocator);
    defer state.last_query.deinit(allocator);
    defer if (state.search) |*search| search.deinit();
    state.keyboard = try Keyboard.init();
    defer state.keyboard.deinit();
    try state.settings.search_bindings.set(arena, "extend-backward-to-next-whitespace", "F7");
    try state.settings.search_bindings.set(arena, "unicode-input", "F8");
    state.terminal.write("one\r\ntwo\r\nend\r\nOne ab:mid:cd end");
    try pressWindowBinding(state, "Control+Shift+r");
    try std.testing.expect(state.search != null);
    try state.searchInput("mid");
    for ([_]struct { []const u8, []const u8 }{
        .{ "Shift+Left", ":mid" },
        .{ "Shift+Right", ":mid:" },
        .{ "Control+Shift+Left", "ab:mid:" },
        .{ "Control+Shift+Right", "ab:mid:cd" },
        .{ "Control+u", "" },
    }) |case| {
        try pressWindowBinding(state, case[0]);
        try std.testing.expectEqualStrings(case[1], state.query.text.items);
    }
    try state.searchInput("mid");
    try pressWindowBinding(state, "F7");
    try pressWindowBinding(state, "Control+Shift+w");
    try std.testing.expectEqualStrings("ab:mid:cd", state.query.text.items);
    try pressWindowBinding(state, "Control+u");
    try state.searchInput("two");
    try pressWindowBinding(state, "Shift+Down");
    try pressWindowBinding(state, "Shift+Up");
    try std.testing.expectEqualStrings("one\ntwo\nend", state.query.text.items);
    try pressWindowBinding(state, "Control+u");
    state.primary_text = try allocator.dupe(u8, "选区");
    try state.clipboard.write(std.testing.allocator, "clip\nboard");
    try pressWindowBinding(state, "Control+v");
    try pressWindowBinding(state, "Home");
    try pressWindowBinding(state, "Shift+Insert");
    try pressWindowBinding(state, "F8");
    for ("1F980\r") |key| {
        try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYDOWN, .wParam = key }, .{}));
        _ = try state.specialKeyWithState(.{ .message = c.WM_KEYUP, .wParam = key }, .{});
    }
    try std.testing.expect(state.unicode_input == null);
    try std.testing.expectEqualStrings("选区🦀clip board", state.query.text.items);
    try pressWindowBinding(state, "Escape");
    try std.testing.expect(state.search == null);
    try std.testing.expectEqualStrings("选区", state.primary_text.?);
    try state.find(.start);
    try pressWindowBinding(state, "Control+r");
    try std.testing.expectEqualStrings("选区🦀clip board", state.query.text.items);
    try pressWindowBinding(state, "Control+u");
    try state.searchInput("One");
    try state.refreshSearch();
    try std.testing.expectEqual(1, state.search.?.total);
    try pressWindowBinding(state, "Control+u");
    try state.searchInput("one");
    try state.refreshSearch();
    try std.testing.expectEqual(2, state.search.?.total);
    const initial = state.search.?.position;
    try pressWindowBinding(state, "Control+r");
    try std.testing.expect(initial != state.search.?.position);
    try pressWindowBinding(state, "Control+r");
    try std.testing.expectEqual(initial, state.search.?.position);
    try pressWindowBinding(state, "Control+s");
    try std.testing.expect(initial != state.search.?.position);
    try pressWindowBinding(state, "Control+s");
    try std.testing.expectEqual(initial, state.search.?.position);
    try pressWindowBinding(state, "Return");
    try std.testing.expect(state.search == null);
    try std.testing.expectEqualStrings("One", state.primary_text.?);
    try state.find(.start);
    try pressWindowBinding(state, "Control+r");
    try std.testing.expectEqualStrings("one", state.query.text.items);
    try pressWindowBinding(state, "Control+g");
}

test "URL labels yield to cancel and toggle bindings until rebound" {
    try isolatedInputTest(exerciseWindowInput, .{.url_keys});
}

fn exerciseUrlKeys(state: *Window) !void {
    const arena = state.storage.allocator();
    state.view = try grid.Grid.init();
    defer state.view.deinit();
    defer state.endLinks();
    state.settings.url_letters = wide("T1");
    state.terminal.write("\x1b]8;;https://a.org\x07alias\x1b]8;;\x07");
    try state.clipboard.write(std.testing.allocator, "unchanged");
    for ([_]u8{ c.VK_ESCAPE, 'C', 'G', 'D' }) |cancel| {
        try state.startLinks(.copy);
        try std.testing.expectEqualSlices(u16, wide("T"), state.links.?.items.items[0].label);
        try state.linkInput(.{ .vk = 'T' }, 't', false);
        try std.testing.expect(state.links.?.show_uri);
        try std.testing.expectEqualSlices(u16, wide("T https://a.org"), state.links.?.items.items[0].detail);
        try state.linkInput(.{ .vk = 'T' }, 't', false);
        try std.testing.expect(!state.links.?.show_uri);
        const mods = Window.KeyState{ .ctrl = cancel != c.VK_ESCAPE };
        try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYDOWN, .wParam = cancel }, mods));
        try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYUP, .wParam = cancel }, mods));
        try std.testing.expect(state.links == null);
    }
    try state.settings.url_bindings.set(arena, "toggle-url-visible", "F9");
    try state.settings.url_bindings.set(arena, "cancel", "t");
    try state.settings.url_bindings.validate();
    try state.startLinks(.copy);
    try state.linkKey(.{ .vk = c.VK_ESCAPE });
    try std.testing.expect(state.links != null);
    try state.linkKey(.{ .vk = c.VK_F9 });
    try std.testing.expect(state.links.?.show_uri);
    try state.linkInput(.{ .vk = 'T' }, 't', false);
    try std.testing.expect(state.links == null);
    const before = try state.clipboard.read(std.testing.allocator);
    defer std.testing.allocator.free(before);
    try std.testing.expectEqualStrings("unchanged", before);
    try state.settings.url_bindings.set(arena, "cancel", "Escape");
    try state.startLinks(.copy);
    try state.linkInput(.{ .vk = 'T' }, 't', false);
    try std.testing.expect(state.links == null);
    const after = try state.clipboard.read(std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("https://a.org", after);
}

test "prompt navigation keys respect scrollback boundaries" {
    try isolatedInputTest(exerciseWindowInput, .{.prompts});
}

fn exercisePromptKeys(state: *Window) !void {
    const prev = "Control+Shift+z";
    const next = "Control+Shift+x";
    state.terminal.write("\x1b]133;A\x07a\r\nb\r\n\x1b]133;A\x07c\r\n\x1b]133;P;k=c\x07d\r\n\x1b]133;B\x07e\r\n\x1b]133;C\x07f\r\ng\r\n\x1b]133;D\x07\x1b]133;A\x07h");
    for ([_][]const u8{ next, prev, prev, prev, next, next, next }, "ecaacee") |key, top| {
        try pressWindowBinding(state, key);
        const visible = try state.terminal.text(std.testing.allocator, .visible);
        defer std.testing.allocator.free(visible);
        try std.testing.expectEqual(top, visible[0]);
    }
    state.terminal.write("\x1b[?1049h");
    for ([_][]const u8{ prev, next }) |key| {
        const chord = try @import("bindings.zig").Chord.parse(key);
        try std.testing.expect(try state.dispatchChord(chord) == null);
    }
    state.terminal.write("\x1b[?1049l");
    try pressWindowBinding(state, prev);
    const restored = try state.terminal.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings("c\nd\ne\nf", restored);
}

test "font zoom keys increase decrease and reset with main and keypad keys" {
    try isolatedInputTest(exerciseWindowInput, .{.zoom});
}

fn exerciseZoomKeys(state: *Window) !void {
    state.settings.resize_keep_grid = false;
    try state.updateSize();
    const initial = state.renderer.metrics.zoom;
    const step = state.settings.font_adjustment;
    const larger = initial.adjust(step, 1);
    const smaller = initial.adjust(step, -1);
    for ([_][]const u8{ "Control+equal", "Control+plus" }) |key| {
        try pressWindowBinding(state, key);
        try std.testing.expectEqual(larger, state.renderer.metrics.zoom);
        try pressWindowBinding(state, "Control+minus");
        try std.testing.expectEqual(initial, state.renderer.metrics.zoom);
    }
    try pressWindowBinding(state, "Control+minus");
    try std.testing.expectEqual(smaller, state.renderer.metrics.zoom);
    try pressWindowBinding(state, "Control+0");
    try std.testing.expectEqual(initial, state.renderer.metrics.zoom);
    for ([_]u32{ c.VK_ADD, c.VK_NUMPAD0, c.VK_SUBTRACT, c.VK_NUMPAD0 }, [_]@TypeOf(initial){ larger, initial, smaller, initial }) |vk, expected| {
        const mods = Window.KeyState{ .ctrl = true, .num_lock = true };
        try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYDOWN, .wParam = vk }, mods));
        try std.testing.expect(try state.specialKeyWithState(.{ .message = c.WM_KEYUP, .wParam = vk }, mods));
        try std.testing.expectEqual(expected, state.renderer.metrics.zoom);
    }
}

test "bell actions respect focus and independent command and notification limits" {
    try isolatedInputTest(exerciseWindowInput, .{.bell});
}

fn exerciseBell(state: *Window) !void {
    defer state.pipes.deinit();
    defer _ = c.KillTimer(state.hwnd, 2);
    const cfg = &state.settings;
    try std.testing.expect(cfg.bell_system and !cfg.bell_visual and !cfg.bell_urgent and !cfg.bell_notify and cfg.bell_command == null and !cfg.bell_command_focused);
    cfg.bell_system = false;
    cfg.bell_visual = true;
    cfg.bell_notify = true;
    cfg.notification_command = &.{}; // Exercise dispatch without a system banner.
    cfg.inhibit_focused = true;
    cfg.bell_command = "cmd.exe /d /q /c exit 0";
    _ = c.SetFocus(state.hwnd);
    try std.testing.expectEqual(state.hwnd, c.GetFocus());
    state.terminal.write("\x07");
    const before = c.GetTickCount64();
    state.handleAlerts();
    try std.testing.expect(state.flashing and state.next_bell >= before + 200 and state.next_bell <= c.GetTickCount64() + 200);
    try std.testing.expect(state.next_notification == 0 and state.next_command == 0 and state.pipes.stop == null);

    // Move the deadlines instead of depending on scheduler timing.
    _ = c.SetFocus(null);
    try std.testing.expect(c.GetFocus() != state.hwnd);
    state.flashing = false;
    state.next_bell = std.math.maxInt(u64);
    state.terminal.write("\x07");
    state.handleAlerts();
    try std.testing.expect(!state.flashing and state.next_command == 0 and state.next_notification == 0);
    state.next_bell = 0;
    state.terminal.write("\x07");
    state.handleAlerts();
    try std.testing.expect(state.flashing and state.pipes.workers.items.len == 1);
    try std.testing.expectEqual(state.next_bell + 800, state.next_command);
    try std.testing.expectEqual(state.next_command, state.next_notification);
    state.next_command = std.math.maxInt(u64);
    state.next_notification = std.math.maxInt(u64);
    state.next_bell = 0;
    state.terminal.write("\x07");
    state.handleAlerts();
    try std.testing.expectEqual(std.math.maxInt(u64), state.next_command);
    try std.testing.expectEqual(std.math.maxInt(u64), state.next_notification);

    _ = c.SetFocus(state.hwnd);
    try std.testing.expectEqual(state.hwnd, c.GetFocus());
    cfg.bell_command_focused = true;
    state.next_bell = 0;
    state.next_command = 0;
    state.terminal.write("\x07");
    state.handleAlerts();
    try std.testing.expectEqual(state.next_bell + 800, state.next_command);
}

fn exerciseWindowInput(which: enum { targets, words, extend, wheel, actions, bindings, search, url_keys, regex_keys, prompts, zoom, bell }) !void {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole drag selection"), c.WS_POPUP, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    const a = std.testing.allocator;
    var block: c.HGLOBAL = null;
    defer if (block) |handle| {
        _ = c.GlobalFree(handle);
    };
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(a),
        .renderer = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas")),
        .terminal = try Terminal.init(20, 4),
        .clipboard = .{ .owner = null, .test_block = &block },
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer state.renderer.deinit();
    defer if (state.primary_text) |text| allocator.free(text);
    state.mouse = try Mouse.init();
    defer state.mouse.deinit();
    active = &state;
    defer active = null;
    defer if (c.GetCapture() == hwnd) {
        _ = c.ReleaseCapture();
    };
    const m = state.renderer.metrics;
    try state.mouse.resize(20, 4, m.width, m.height);
    if (which == .bindings) return exerciseSearchBindings(&state);
    if (which == .search) return exerciseSearchMatches(&state);
    if (which == .url_keys) return exerciseUrlKeys(&state);
    if (which == .regex_keys) return exerciseRegexKeys(&state);
    if (which == .prompts) return exercisePromptKeys(&state);
    if (which == .zoom) return exerciseZoomKeys(&state);
    if (which == .bell) return exerciseBell(&state);
    if (which == .extend) return exerciseMouseExtension(&state);
    if (which == .wheel) return exerciseWheelScroll(&state);
    if (which == .actions) return exerciseMouseActions(&state);
    if (which == .words) {
        defer state.query.text.deinit(allocator);
        defer state.last_query.deinit(allocator);
        defer if (state.search) |*search| search.deinit();
        state.settings.selection_target = .none;
        state.terminal.write("x\u{2003}[dir/name.txt]\u{2003}y");
        const pos = (@as(c.LPARAM, m.top) << 16) + m.left + 8 * m.width;
        for ([_]struct { ?[]const u8, []const u8 }{
            .{ null, "dir/name.txt" },
            .{ "[]/。", "name.txt" },
            .{ "[]/.", "name" },
            .{ "", "[dir/name.txt]" },
        }) |case| {
            if (case[0]) |delimiters| try state.settings.set(state.storage.allocator(), "main", "word-delimiters", .{ .str = delimiters });
            for ([_]bool{ false, true }) |token| {
                const expected = if (token) "[dir/name.txt]" else case[1];
                const mods: c.WPARAM = if (token) c.MK_CONTROL else 0;
                state.clicks.count = 0;
                _ = c.SendMessageW(hwnd, c.WM_LBUTTONDBLCLK, c.MK_LBUTTON | mods, pos);
                _ = c.SendMessageW(hwnd, c.WM_LBUTTONUP, mods, pos);
                const selected = try state.terminal.text(a, .active_selection);
                defer a.free(selected);
                try std.testing.expectEqualStrings(expected, selected);
                try state.find(.start);
                try state.searchInput("am");
                try state.searchKey(if (token) .@"extend-backward-to-next-whitespace" else .@"extend-backward-to-word-boundary");
                try state.searchKey(if (token) .@"extend-to-next-whitespace" else .@"extend-to-word-boundary");
                try std.testing.expectEqualStrings(expected, state.query.text.items);
                try state.find(.cancel);
            }
        }
        return;
    }
    state.terminal.write("xhello world");
    const start = (@as(c.LPARAM, m.top) << 16) + m.left + m.width;
    const end = start + 4 * m.width;
    for ([_]Config.SelectionTarget{ .primary, .clipboard, .both, .none }) |target| {
        try state.settings.set(state.storage.allocator(), "main", "selection-target", .{ .str = @tagName(target) });
        for ([_]bool{ false, true }) |reverse| {
            if (state.primary_text) |text| allocator.free(text);
            state.primary_text = null;
            state.primary_text = try allocator.dupe(u8, "primary");
            try state.clipboard.write(a, "clipboard");
            state.clicks.count = 0;
            const tip = if (reverse) start else end;
            _ = c.SendMessageW(hwnd, c.WM_LBUTTONDOWN, c.MK_LBUTTON, if (reverse) end else start);
            _ = c.SendMessageW(hwnd, c.WM_MOUSEMOVE, c.MK_LBUTTON, tip);
            try std.testing.expect(state.anchor != null and c.GetCapture() == hwnd);
            try std.testing.expectEqualStrings("primary", state.primary_text.?);
            const before = try state.clipboard.read(a);
            defer a.free(before);
            try std.testing.expectEqualStrings("clipboard", before);
            _ = c.SendMessageW(hwnd, c.WM_LBUTTONUP, 0, tip);
            try std.testing.expect(state.anchor == null and c.GetCapture() != hwnd);
            const selected = try state.terminal.text(a, .active_selection);
            defer a.free(selected);
            try std.testing.expectEqualStrings("hello", selected);
            const after = try state.clipboard.read(a);
            defer a.free(after);
            try std.testing.expectEqualStrings(if (target == .clipboard or target == .both) "hello" else "clipboard", after);
            try std.testing.expectEqualStrings(if (target == .primary or target == .both) "hello" else "primary", state.primary_text.?);
        }
    }
}

test "multi-button mouse capture loss releases a long-press touch for the next contact" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole touch test"), c.WS_POPUP, 0, 0, 240, 126, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{ .selection_target = .none },
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas")),
        .terminal = try Terminal.init(20, 4),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer state.renderer.deinit();
    state.mouse = try Mouse.init();
    defer state.mouse.deinit();
    active = &state;
    defer active = null;
    defer if (c.GetCapture() == hwnd) {
        _ = c.ReleaseCapture();
    };
    const m = state.renderer.metrics;
    try state.mouse.resize(20, 4, m.width, m.height);
    state.terminal.write("touch");
    var point = c.POINT{ .x = m.left, .y = m.top };
    try std.testing.expect(c.ClientToScreen(hwnd, &point) != 0);
    var info = c.POINTER_INFO{ .pointerType = c.PT_TOUCH, .pointerId = 1, .pointerFlags = c.POINTER_FLAG_PRIMARY, .dwTime = 10, .ptPixelLocation = point };
    try std.testing.expect(Touch.contact(&state, hwnd, c.WM_POINTERDOWN, info));
    info.dwTime += state.settings.long_press_delay;
    try std.testing.expect(Touch.contact(&state, hwnd, c.WM_POINTERUPDATE, info));
    try std.testing.expect(state.anchor == null);
    info.dwTime += 1;
    info.ptPixelLocation.x += 4 * m.width;
    try std.testing.expect(Touch.contact(&state, hwnd, c.WM_POINTERUPDATE, info));
    try std.testing.expect(state.anchor != null and c.GetCapture() == hwnd);
    const selected = try state.terminal.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualStrings("touch", selected);
    try std.testing.expect(c.ReleaseCapture() != 0);
    try std.testing.expect(state.anchor == null and state.touch == null);
    info.pointerId = 2;
    try std.testing.expect(Touch.contact(&state, hwnd, c.WM_POINTERDOWN, info));
    try std.testing.expect(state.touch != null and state.touch.?.id == 2);
    info.pointerId = 1;
    try std.testing.expect(Touch.contact(&state, hwnd, c.WM_POINTERUP, info));
    try std.testing.expect(state.touch != null and state.touch.?.id == 2);
    _ = c.SendMessageW(hwnd, c.WM_POINTERCAPTURECHANGED, 1, 0);
    try std.testing.expect(state.touch != null);
    _ = c.SendMessageW(hwnd, c.WM_POINTERCAPTURECHANGED, 2, 0);
    try std.testing.expect(state.touch == null);
}

test "touch retains fractional cells and locks scrolling or dragging across timer wrap" {
    var t = Touch{ .id = 2, .start = 200, .delay = 400, .origin = .{ .x = 100, .y = 100 } };
    try std.testing.expect(t.move(210, .{ .x = 109, .y = 81 }, 10, 20) == .none);
    const first = t.move(600, .{ .x = 115, .y = 79 }, 10, 20).scroll;
    try std.testing.expect(first.cols == 1 and first.rows == -1);
    try std.testing.expectEqual(1, t.move(701, .{ .x = 120, .y = 79 }, 10, 20).scroll.cols);
    t.mode = .held;
    t.start = 0xffffffff;
    try std.testing.expect(t.move(400, t.origin, 10, 20) == .begin);
    try std.testing.expect(t.move(401, .{ .x = 0, .y = 0 }, 10, 20) == .drag);
}

fn procedure(hwnd: c.HWND, msg: c.UINT, w: c.WPARAM, l: c.LPARAM) callconv(.c) c.LRESULT {
    const current = active orelse return c.DefWindowProcW(hwnd, msg, w, l);
    const state = if (current.hwnd == hwnd) current else if (current.parent) |parent| blk: {
        if (parent.hwnd != hwnd) return c.DefWindowProcW(hwnd, msg, w, l);
        break :blk parent;
    } else return c.DefWindowProcW(hwnd, msg, w, l);
    if (current.parent == state) switch (msg) {
        c.WM_KEYDOWN, c.WM_KEYUP, c.WM_CHAR, c.WM_SYSCHAR, c.WM_SYSKEYDOWN, c.WM_SYSKEYUP, c.WM_PASTE, c.WM_APPCOMMAND, c.WM_IME_CHAR, c.WM_UNICHAR, c.WM_MOUSEWHEEL, c.WM_MOUSEHWHEEL, c.WM_LBUTTONDOWN, c.WM_LBUTTONUP, c.WM_RBUTTONDOWN, c.WM_RBUTTONUP, c.WM_MBUTTONDOWN, c.WM_MBUTTONUP, c.WM_MOUSEMOVE => return 0,
        reload_message => {
            state.cancelModal();
            return 0;
        },
        else => {},
    };
    if (state.promptInput(msg, w, l)) return 0;
    if (state.pressed_caption) |pressed| switch (msg) {
        c.WM_CANCELMODE, c.WM_CAPTURECHANGED => state.pressed_caption = null,
        c.WM_MOUSEMOVE => return 0,
        c.WM_LBUTTONUP => {
            state.pressed_caption = null;
            _ = c.ReleaseCapture();
            const bits: usize = @bitCast(l);
            const point = c.POINT{ .x = @as(i16, @bitCast(@as(u16, @truncate(bits)))), .y = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))) };
            var rect: c.RECT = undefined;
            if (c.GetClientRect(hwnd, &rect) != 0 and Caption.init(state.renderer.metrics, rect.right).hit(point) == pressed) {
                const command: usize = switch (pressed) {
                    c.HTCLOSE => c.SC_CLOSE,
                    c.HTMINBUTTON => c.SC_MINIMIZE,
                    else => if (c.IsZoomed(hwnd) != 0) c.SC_RESTORE else c.SC_MAXIMIZE,
                };
                _ = c.PostMessageW(hwnd, c.WM_SYSCOMMAND, command, 0);
            }
            return 0;
        },
        else => {},
    };
    if (state.renderer.metrics.caption != 0) switch (msg) {
        c.WM_NCHITTEST => {
            const bits: usize = @bitCast(l);
            var point = c.POINT{ .x = @as(i16, @bitCast(@as(u16, @truncate(bits)))), .y = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))) };
            var rect: c.RECT = undefined;
            if (c.ScreenToClient(hwnd, &point) != 0 and c.GetClientRect(hwnd, &rect) != 0) {
                if (Caption.init(state.renderer.metrics, rect.right).hit(point)) |hit| return hit;
            }
        },
        c.WM_NCLBUTTONDOWN, c.WM_NCLBUTTONDBLCLK => if (w == c.HTCLOSE or w == c.HTMINBUTTON or w == c.HTMAXBUTTON) {
            _ = c.SetCapture(hwnd);
            if (c.GetCapture() == hwnd) state.pressed_caption = @intCast(w);
            return 0;
        },
        else => {},
    };
    if (msg == c.WM_NCLBUTTONDBLCLK and w == c.HTCAPTION and !state.settings.double_click_maximize) return 0;
    switch (msg) {
        c.WM_POINTERDOWN, c.WM_POINTERUPDATE, c.WM_POINTERUP, c.WM_POINTERCAPTURECHANGED => if (Touch.handle(state, hwnd, msg, w)) return 0,
        c.WM_CANCELMODE, c.WM_KILLFOCUS => Touch.cancel(state, hwnd),
        else => {},
    }
    if (state.hidden_pointer) |origin| switch (msg) {
        c.WM_SETCURSOR, c.WM_MOUSEMOVE => {
            // Windows can synthesize mouse movement after a repaint.
            if (state.clientPointer()) |point| {
                if (point.x == origin.x and point.y == origin.y) {
                    if (msg == c.WM_SETCURSOR) return 1;
                } else state.restorePointer();
            } else state.restorePointer();
        },
        c.WM_KILLFOCUS, c.WM_MOUSEWHEEL, c.WM_MOUSEHWHEEL, c.WM_LBUTTONDOWN, c.WM_RBUTTONDOWN, c.WM_MBUTTONDOWN, c.WM_XBUTTONDOWN, c.WM_DESTROY => state.restorePointer(),
        else => {},
    };
    if (msg == c.WM_SETCURSOR and l & 0xffff == c.HTCLIENT) {
        state.applyPointer();
        return 1;
    }
    switch (msg) {
        c.WM_MOUSEWHEEL, c.WM_MOUSEHWHEEL, c.WM_KILLFOCUS => state.clicks.count = 0,
        else => {},
    }
    switch (msg) {
        c.WM_LBUTTONDOWN, c.WM_LBUTTONUP, c.WM_LBUTTONDBLCLK, c.WM_RBUTTONDOWN, c.WM_RBUTTONUP, c.WM_RBUTTONDBLCLK, c.WM_MBUTTONDOWN, c.WM_MBUTTONUP, c.WM_MBUTTONDBLCLK, c.WM_XBUTTONDOWN, c.WM_XBUTTONUP, c.WM_XBUTTONDBLCLK, c.WM_MOUSEMOVE => {
            if (state.links != null and state.captured.first() == null) return 0;
            if (state.captured.first() == null and (msg == c.WM_LBUTTONDOWN or msg == c.WM_RBUTTONDOWN) and Window.mouseMods(w) == (MouseBindings.shift | MouseBindings.ctrl)) {
                if (state.followLink(l, msg == c.WM_RBUTTONDOWN) catch |err| {
                    state.logError("{s}", .{@errorName(err)});
                    return 0;
                }) return 0;
            }
            if (state.pointer(msg, w, l, null) catch |err| {
                state.logError("{s}", .{@errorName(err)});
                return 0;
            }) return @intFromBool(msg == c.WM_XBUTTONDOWN or msg == c.WM_XBUTTONUP or msg == c.WM_XBUTTONDBLCLK);
        },
        else => {},
    }
    switch (msg) {
        notification_message => state.notificationCallback(w, l),
        read_failure_message => state.logError("ConPTY read failed ({d})", .{w}),
        pipe_message => {
            var buf: [64]u8 = undefined;
            state.diagnostic(if (w == 0) "pipe write failed" else std.fmt.bufPrint(&buf, "pipe process exited ({d})", .{w}) catch unreachable);
            return 0;
        },
        alert_message => {
            state.handleAlerts();
            return 0;
        },
        command_message => {
            state.dispatchCommand() catch |err| state.reportFailure("session command failed", err);
            return 0;
        },
        reload_message => {
            if (w != c.GetCurrentProcessId() or state.closing.load(.acquire)) return 0;
            if (l < 4 or l >> 2 > std.math.maxInt(u32)) return 0;
            state.cliReload(@intCast(l >> 2), @fromBackingInt(@intCast(@as(u2, @intCast(l & 3))))) catch |err| {
                state.reportFailure("reload failed", err);
                return switch (err) {
                    error.NoConfigSource => 2,
                    error.ReloadBusy => 3,
                    else => 0,
                };
            };
            return if (state.source.js_path != null) 4 else 1;
        },
        Window.title_message => {
            c.AcquireSRWLockExclusive(&state.lock);
            state.title_pending = false;
            c.ReleaseSRWLockExclusive(&state.lock);
            if (state.search == null and !state.settings.locked_title)
                state.refreshTitle() catch |err| state.logError("title update failed ({s})", .{@errorName(err)});
            return 0;
        },
        c.WM_CLOSE => state.beginClose(),
        c.WM_TIMER => if (w == 11) {
            state.discardAbandonedReload();
            if (state.confirmation == .cancelled or state.sessionExpired()) state.cancelModal();
            return 0;
        } else if (w == 1 and state.blink_interval != 0) {
            // KillTimer leaves already queued WM_TIMER messages in place.
            if (c.GetTickCount64() < state.blink_due) return 0;
            state.blink_due = 0;
            state.blink_hidden = !state.blink_hidden;
            _ = c.InvalidateRect(hwnd, null, 0);
            return 0;
        } else if (w == 10 and state.search_pending) {
            state.refreshSearch() catch |err| state.reportFailure("search refresh failed", err);
            return 0;
        } else if (w == 8) {
            _ = c.KillTimer(hwnd, 8);
            _ = c.InvalidateRect(hwnd, null, 0);
            return 0;
        } else if (w == 7) {
            if (state.resize_due) |due| {
                if (c.GetTickCount64() >= due) state.updateSize() catch |err| state.logError("{s}", .{@errorName(err)});
            }
        } else if (w == 6 and state.text_blink_active) {
            state.view.blink_dim = !state.view.blink_dim;
            _ = c.InvalidateRect(hwnd, null, 0);
        } else if (w == 2) {
            state.flashing = false;
            _ = c.KillTimer(hwnd, 2);
            _ = c.InvalidateRect(hwnd, null, 0);
        } else if (w == 3) {
            if (state.notification_deadline != 0 and c.GetTickCount64() >= state.notification_deadline) state.removeNotification();
        } else if (w == 4) {
            _ = c.KillTimer(hwnd, 4);
            state.retry_paint = false;
            _ = c.InvalidateRect(hwnd, null, 0);
        } else if (w == 5) {
            if (state.edge_position) |pos| state.drag(pos, .tick) catch state.stopEdgeScroll();
        },
        c.WM_SETTINGCHANGE, c.WM_THEMECHANGED, c.WM_DWMCOMPOSITIONCHANGED => {
            state.renderer.blur_requested = null;
            if (msg == c.WM_DWMCOMPOSITIONCHANGED) state.renderer.transparent = null;
            _ = c.InvalidateRect(hwnd, null, 0);
            return c.DefWindowProcW(hwnd, msg, w, l);
        },
        c.WM_ACTIVATEAPP => if (w == 0 and state.clipboard_prompt) {
            state.cancelModal();
        },
        c.WM_SETFOCUS, c.WM_KILLFOCUS => {
            if (msg == c.WM_KILLFOCUS) {
                state.composing = false;
                if (state.parent) |owner| {
                    if (owner.clipboard_prompt and w != @intFromPtr(owner.hwnd)) owner.cancelModal();
                }
            }
            _ = c.InvalidateRect(hwnd, null, 0);
            state.high = null;
            state.focus(msg == c.WM_SETFOCUS) catch |err| state.logError("{s}", .{@errorName(err)});
        },
        c.WM_SYSCOMMAND => {
            if (w == 0x130) {
                state.toggleFullscreen() catch |err| state.logError("{s}", .{@errorName(err)});
                return 0;
            }
            if (w == 0x120) {
                state.reload() catch |err| state.reportFailure("reload failed", err);
                return 0;
            }
            if (w != 0x110) return c.DefWindowProcW(hwnd, msg, w, l);
            state.find(.start) catch |err| state.logError("{s}", .{@errorName(err)});
        },
        c.WM_MOUSEWHEEL, c.WM_MOUSEHWHEEL => {
            if (state.links != null) return 0;
            const horizontal = msg == c.WM_MOUSEHWHEEL;
            const accumulator = if (horizontal) &state.horizontal_wheel else &state.vertical_wheel;
            const delta: i16 = @bitCast(@as(u16, @truncate(w >> 16)));
            if (delta == 0) return 0;
            const button: MouseBindings.Button = if (horizontal)
                (if (delta > 0) .BTN_WHEEL_RIGHT else .BTN_WHEEL_LEFT)
            else if (delta > 0) .BTN_WHEEL_BACK else .BTN_WHEEL_FORWARD;
            const mods = Window.mouseMods(w);
            const matched = state.settings.mouse_bindings.resolve(.{ .button = button, .mods = mods });
            const action = if (matched) |binding| binding.action else null;
            const zoom = action == .@"font-increase" or action == .@"font-decrease" or action == .@"font-reset";
            const scroll_lines = !horizontal and (action == .@"scrollback-up-mouse" or action == .@"scrollback-down-mouse");
            const target: WheelDelta.Target = if (zoom) .binding else state.wheelTarget(mods, scroll_lines) catch return 0;
            const local = target == .primary or target == .alternate;
            const ticks = accumulator.accumulate(target, mods, delta, if (local) state.settings.multiplier else 1);
            if (local) {
                const lines: i32 = @intCast(@abs(ticks));
                state.scrollMouseLines(if (action == .@"scrollback-up-mouse") -lines else lines) catch |err| state.reportFailure("wheel action failed", err);
                return 0;
            }
            const wheel: Mouse.Button = if (horizontal)
                (if (ticks > 0) .wheel_right else .wheel_left)
            else if (ticks > 0) .wheel_up else .wheel_down;
            for (0..@abs(ticks)) |_| {
                if (!zoom and (state.pointer(msg, w, l, wheel) catch return 0)) continue;
                state.localMouse(button, matched orelse break, l) catch |err| {
                    state.logError("wheel action failed ({s})", .{@errorName(err)});
                    break;
                };
                if (state.closing.load(.acquire) or state.links != null) break;
            }
        },
        c.WM_LBUTTONDOWN, c.WM_LBUTTONDBLCLK, c.WM_RBUTTONDOWN, c.WM_RBUTTONDBLCLK, c.WM_MBUTTONDOWN, c.WM_MBUTTONDBLCLK, c.WM_XBUTTONDOWN, c.WM_XBUTTONDBLCLK => {
            if (state.anchor != null or state.links != null) return 0;
            const button = Window.buttonFor(msg, w);
            if (state.click_button != button) state.clicks.count = 0;
            state.click_button = button;
            const double = msg == c.WM_LBUTTONDBLCLK or msg == c.WM_RBUTTONDBLCLK or msg == c.WM_MBUTTONDBLCLK or msg == c.WM_XBUTTONDBLCLK;
            const count = state.clicks.press(l, double, @bitCast(c.GetMessageTime()));
            const action = state.settings.mouse_bindings.resolve(.{ .button = button, .mods = Window.mouseMods(w), .count = count }) orelse return 0;
            state.localMouse(button, action, l) catch |err| state.logError("mouse action failed ({s})", .{@errorName(err)});
            if (msg == c.WM_XBUTTONDOWN or msg == c.WM_XBUTTONDBLCLK) return 1;
        },
        c.WM_MOUSEMOVE => if (state.anchor != null) {
            state.drag(l, .extend) catch return 0;
        },
        c.WM_LBUTTONUP, c.WM_RBUTTONUP, c.WM_MBUTTONUP, c.WM_XBUTTONUP => {
            if (state.anchor != null and state.drag_button == Window.buttonFor(msg, w)) {
                {
                    defer if (c.GetCapture() == hwnd) {
                        _ = c.ReleaseCapture();
                    };
                    state.drag(l, .extend) catch return 0;
                    if (state.anchor == null) return 0;
                }
                state.copySelection(state.settings.selection_target) catch |err|
                    state.logError("selection copy failed ({s})", .{@errorName(err)});
            }
            if (msg == c.WM_XBUTTONUP) return 1;
        },
        c.WM_CAPTURECHANGED => {
            // Long press borrows mouse capture. Losing it ends that drag
            // even if the pointer-up message goes to the new owner.
            if (state.touch) |touch| {
                if (touch.mode == .drag) state.touch = null;
            }
            state.finishDrag();
            state.cancelMouseCapture() catch |err| state.logError("mouse release failed ({s})", .{@errorName(err)});
        },
        c.WM_PAINT => {
            var paint: c.PAINTSTRUCT = undefined;
            _ = c.BeginPaint(hwnd, &paint);
            defer _ = c.EndPaint(hwnd, &paint);
            if (state.retry_paint or c.IsIconic(hwnd) != 0) return 0;
            state.paint() catch |err| {
                state.logError("{s}", .{@errorName(err)});
                state.renderer.software = false;
                state.retry_paint = c.SetTimer(hwnd, 4, 500, null) != 0;
            };
        },
        c.WM_IME_STARTCOMPOSITION, c.WM_IME_COMPOSITION, c.WM_IME_ENDCOMPOSITION => {
            state.composing = msg != c.WM_IME_ENDCOMPOSITION;
            if (state.composing) state.positionIme();
            return c.DefWindowProcW(hwnd, msg, w, l);
        },
        c.WM_APPCOMMAND => {
            if (hwnd == state.hwnd and c.GetFocus() == hwnd and !state.script_busy and state.staged == null and state.unicode_input == null) {
                if (Window.appChord(l)) |chord| {
                    if (state.links != null) {
                        if (state.settings.url_bindings.lookup(chord) == null) return c.DefWindowProcW(hwnd, msg, w, l);
                        state.linkKey(chord) catch |err| state.logError("hint action failed ({s})", .{@errorName(err)});
                        return 1;
                    }
                    const handled = state.dispatchChord(chord) catch |err| {
                        state.logError("application command failed ({s})", .{@errorName(err)});
                        return 1;
                    };
                    if (handled orelse false) return 1;
                }
            }
            return c.DefWindowProcW(hwnd, msg, w, l);
        },
        c.WM_CHAR => state.input(@truncate(w), false),
        c.WM_SYSCHAR => {
            if (w == c.VK_SPACE or l & (1 << 29) == 0) return c.DefWindowProcW(hwnd, msg, w, l);
            state.input(@truncate(w), true);
        },
        c.WM_ENTERMENULOOP, c.WM_EXITMENULOOP => {
            state.in_menu = msg == c.WM_ENTERMENULOOP;
            if (!state.watchModal()) state.cancelModal();
        },
        c.WM_ENTERSIZEMOVE => {
            state.sizing = true;
            if (!state.watchModal()) state.cancelModal();
        },
        c.WM_EXITSIZEMOVE => {
            state.sizing = false;
            _ = state.watchModal();
            if (state.resize_due != null) state.requestResize();
        },
        c.WM_SIZING => {
            if (l != 0 and state.settings.resize_by_cells and state.floating()) {
                const rect: *c.RECT = @ptrFromInt(@as(usize, @bitCast(l)));
                state.renderer.metrics.snapRect(w, rect, frameStyle(&state.settings, false)) catch return 0;
                return 1;
            }
        },
        c.WM_WINDOWPOSCHANGED => {
            const visible = c.IsWindowVisible(hwnd) != 0 and c.IsIconic(hwnd) == 0;
            {
                c.AcquireSRWLockExclusive(&state.lock);
                defer c.ReleaseSRWLockExclusive(&state.lock);
                state.terminal.visibility(visible);
                state.scheduleAlerts();
            }
            return c.DefWindowProcW(hwnd, msg, w, l);
        },
        c.WM_SIZE => if (w == c.SIZE_MINIMIZED) {
            state.cancelResize();
            state.updateBlink(0, false, false);
        } else {
            state.syncFrame(false) catch |err| state.logError("frame update failed ({s})", .{@errorName(err)});
            state.endLinks();
            state.requestResize();
        },
        c.WM_MOVE, c.WM_DISPLAYCHANGE => {
            if (c.IsIconic(hwnd) == 0) {
                const monitor = state.monitorPixels();
                c.AcquireSRWLockExclusive(&state.lock);
                state.terminal.setMonitorPixels(monitor);
                c.ReleaseSRWLockExclusive(&state.lock);
            }
            if (state.settings.dpi_aware and c.IsIconic(hwnd) == 0) {
                const m = state.renderer.metrics;
                const dpi = c.GetDpiForWindow(hwnd);
                if (Metrics.forWindow(hwnd, null, dpi, m.zoom, &state.settings).font_dpi != m.font_dpi)
                    state.changeScale(dpi, m.zoom, null) catch |err| state.reportFailure("monitor change failed", err);
            }
            return c.DefWindowProcW(hwnd, msg, w, l);
        },
        c.WM_DPICHANGED => {
            const suggested: ?*const c.RECT = @ptrFromInt(@as(usize, @bitCast(l)));
            state.changeScale(@as(u16, @truncate(w)), state.renderer.metrics.zoom, suggested) catch |err|
                state.logError("{s}", .{@errorName(err)});
        },
        else => return c.DefWindowProcW(hwnd, msg, w, l),
    }
    return 0;
}

pub fn register() !void {
    const class = c.WNDCLASSW{ .style = c.CS_DBLCLKS, .lpfnWndProc = procedure, .hInstance = c.GetModuleHandleW(null), .lpszClassName = window_class, .hIcon = Window.applicationIcon(), .hCursor = Window.pointerResource(.arrow) };
    if (c.RegisterClassW(&class) == 0) return error.RegisterClass;
}

const Tui = @import("tui.zig");
const Dialog = struct { owner: *Window, payload: []const u8, started: bool = false };

fn tuiDraw(data: *anyopaque, bytes: []const u8) void {
    const state: *Window = @ptrCast(@alignCast(data));
    state.write(bytes);
}

fn tuiMouse(program: *Tui, state: *Window, msg: c.MSG) !void {
    const m = state.renderer.metrics;
    const bits: usize = @bitCast(msg.lParam);
    var p = c.POINT{ .x = @as(i16, @bitCast(@as(u16, @truncate(bits)))), .y = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))) };
    const kind: []const u8 = switch (msg.message) {
        c.WM_LBUTTONDOWN, c.WM_LBUTTONDBLCLK => "down",
        c.WM_LBUTTONUP => "up",
        c.WM_RBUTTONDOWN => "rightDown",
        c.WM_RBUTTONUP => "rightUp",
        c.WM_MOUSEWHEEL => blk: {
            _ = c.ScreenToClient(state.hwnd, &p);
            break :blk if (@as(i16, @bitCast(@as(u16, @truncate(msg.wParam >> 16)))) > 0) "wheelUp" else "wheelDown";
        },
        else => "move",
    };
    const x = @divFloor(p.x - @as(i32, @intCast(m.left)), @as(i32, @intCast(m.width)));
    const y = @divFloor(p.y - @as(i32, @intCast(m.top)), @as(i32, @intCast(m.height)));
    var buf: [128]u8 = undefined;
    const data = try std.fmt.bufPrint(buf[0..127], "{{\"type\":\"{s}\",\"x\":{d},\"y\":{d}}}", .{ kind, x, y });
    buf[data.len] = 0;
    try program.emit(.mouse, data);
}

fn runTui(state: *Window, path: []const u8, streams: ?@import("session").PipeStreams, dialog: ?*Dialog) !u32 {
    const owner = if (dialog) |d| d.owner else null;
    var program = Tui{ .runtime = if (owner) |o| o.scriptRuntime() else state.scriptRuntime(), .host = state, .draw = tuiDraw, .cols = state.grid_cols, .rows = state.grid_rows, .streams = streams, .request = if (dialog) |d| d.payload else null };
    defer program.deinit();
    if (dialog) |d| program.started = &d.started;
    try program.start(state.source, &state.settings, path);
    if (dialog != null) _ = try program.step();

    if (program.code) |code| {
        if (try program.drained()) return code;
    }
    // Only public programs participate in the host's session registry.
    var entry = script.Entry{ .data = state, .pipe = streams != null, .info = Window.snapshotInfo, .text = Window.snapshotText, .post = Window.postCommand };
    if (owner == null) try state.scriptRuntime().attach(&entry);
    defer if (owner == null) state.disconnect(&entry);
    const previous = active;
    active = state;
    defer active = previous;
    if (owner) |o| {
        _ = c.EnableWindow(o.hwnd, 0);
    }
    defer if (owner) |o| {
        _ = c.EnableWindow(o.hwnd, 1);
        if (!o.sessionExpired() and c.GetForegroundWindow() == state.hwnd) {
            _ = c.SetForegroundWindow(o.hwnd);
            _ = c.SetFocus(o.hwnd);
        }
    };
    _ = c.ShowWindow(state.hwnd, c.SW_SHOW);
    if (owner != null) {
        _ = c.SetForegroundWindow(state.hwnd);
        _ = c.SetFocus(state.hwnd);
    }
    while (!state.sessionExpired()) {
        if (owner) |o| if (o.sessionExpired() or o.confirmation != .pending) return 130;
        if (program.code) |code| {
            if (try program.drained()) return code;
        }
        if (program.cols != state.grid_cols or program.rows != state.grid_rows) {
            program.cols = state.grid_cols;
            program.rows = state.grid_rows;
            try program.emit(.resize, "");
        }
        state.discardAbandonedReload();
        state.pollNotice();
        if (state.staged == null and state.settings.context.waitMillis() == 0) try state.tick();
        const wait = @min(try program.step(), if (state.staged == null) state.settings.context.waitMillis() else c.INFINITE);
        if (program.code != null and try program.drained()) return program.code.?;
        var handles = [_]c.HANDLE{ state.batch.timer, if (owner) |o| o.batch.timer else null };
        const n: u32 = if (owner == null) 1 else 2;
        const result = c.MsgWaitForMultipleObjectsEx(n, &handles, wait, c.QS_ALLINPUT, c.MWMO_INPUTAVAILABLE);
        if (result == c.WAIT_FAILED) return error.WaitFailed;
        if (result == 0) state.flushOutput();
        if (result == 1 and owner != null) owner.?.flushOutput();
        var msg: c.MSG = undefined;
        if (c.PeekMessageW(&msg, null, 0, 0, c.PM_REMOVE) == 0) continue;
        if (msg.message == c.WM_QUIT) {
            if (owner != null) c.PostQuitMessage(@truncate(@as(isize, @bitCast(msg.wParam))));
            return 130;
        }
        if (msg.hwnd == state.hwnd) switch (msg.message) {
            c.WM_KEYDOWN => {
                if (!try program.key(msg.wParam)) _ = c.TranslateMessage(&msg);
                continue;
            },
            c.WM_CHAR => {
                try program.character(@truncate(msg.wParam));
                continue;
            },
            c.WM_KEYUP => continue,
            c.WM_MOUSEMOVE, c.WM_LBUTTONDOWN, c.WM_LBUTTONDBLCLK, c.WM_LBUTTONUP, c.WM_RBUTTONDOWN, c.WM_RBUTTONUP, c.WM_MOUSEWHEEL => {
                try tuiMouse(&program, state, msg);
                continue;
            },
            else => {},
        };
        _ = c.TranslateMessage(&msg);
        _ = c.DispatchMessageW(&msg);
    }
    return 130;
}

pub fn run(source: Config.Source, command: ?[]const u8, connection: ?@import("session").PipeConnection, peer: ?Peer) !u32 {
    return runWindow(source, command, connection, peer, null);
}
fn runWindow(source: Config.Source, command: ?[]const u8, connection: ?@import("session").PipeConnection, peer: ?Peer, dialog: ?*Dialog) !u32 {
    const caller = if (connection) |p| p.caller else null;
    const streams = if (connection) |p| p.streams else null;
    var client = if (peer) |p| p.process else null;
    const owners = Session.Owners{ .caller = caller, .client = client };
    try owners.check();
    const previous = c.SetThreadDpiAwarenessContext(c.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    if (previous == null) return error.DpiAwareness;
    defer _ = c.SetThreadDpiAwarenessContext(previous);
    const instance = c.GetModuleHandleW(null);
    const name = window_class;
    var state = Window{ .terminal = try Terminal.init(80, 24), .renderer = undefined, .source = source, .settings = .{}, .storage = std.heap.ArenaAllocator.init(allocator) };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    state.peer = peer;
    state.pipes.client_environment = source.client_environment;
    state.owners = owners;
    defer if (state.peer == null) state.runtime.deinit();
    if (dialog) |d| {
        state.parent = d.owner;
        state.settings = d.owner.settings;
        state.settings.context = .{};
        state.settings.decorations = .none;
        state.settings.border_width = 0;
        state.settings.initial_mode = .windowed;
        state.settings.initial_size = .{ .unit = .chars, .width = @min(72, @max(20, d.owner.grid_cols)), .height = @min(14, @max(5, d.owner.grid_rows)) };
        state.settings.osc52 = .disabled;
        state.settings.tui = .{};
    } else state.settings = try source.load(state.storage.allocator(), state.scriptRuntime());
    defer state.settings.context.deinit();
    try owners.check();
    try state.terminal.configureHistory(state.settings.scrollback_lines);
    state.terminal.notificationPolicy(state.settings.inhibit_focused);
    state.terminal.resetScriptEvents(state.settings.context.ptr != null);
    state.keyboard = try Keyboard.init();
    defer state.keyboard.deinit();
    state.mouse = try Mouse.init();
    defer state.mouse.deinit();
    state.view = try grid.Grid.init();
    defer state.view.deinit();
    state.fallback_title = wide("Termole");
    const title = state.initialTitle();
    defer state.query.text.deinit(allocator);
    defer state.last_query.deinit(allocator);
    defer if (state.primary_text) |text| allocator.free(text);
    defer if (state.search) |*search| search.deinit();
    defer if (state.links) |*mode| mode.arena.deinit();
    state.builtin_palette = try state.terminal.defaultPalette();
    try state.terminal.alternateScrollDefault(state.settings.alternate_scroll_mode);
    try state.terminal.graphemeDefault(state.settings.grapheme_shaping);
    state.terminal.widthMethod(state.settings.grapheme_width_method);
    try state.applyColors(&state.settings);
    // Match the child's TERM at launch. Reloading does not replace its environment.
    var wide_term: [129]u16 = undefined;
    var utf8_term: [384]u8 = undefined;
    const configured_term = if (state.settings.environment) |env| env.get("TERM") else null;
    const term_name = configured_term orelse blk: {
        if (source.client_environment) |env| break :blk env.get("TERM") orelse "";
        const n = c.GetEnvironmentVariableW(wide("TERM"), &wide_term, wide_term.len);
        if (n == 0 or n >= wide_term.len) break :blk "";
        const size = std.unicode.utf16LeToUtf8(&utf8_term, wide_term[0..n]) catch break :blk "";
        break :blk utf8_term[0..size];
    };
    if (term_name.len != 0 and term_name.len <= 128) try state.terminal.setTerminfoName(term_name);
    state.terminal.setLightTheme(state.settings.theme == .light);
    state.renderer = try Renderer.initConfigured(Metrics.forWindow(null, null, c.GetDpiForSystem(), .{}, &state.settings), &state.settings);
    defer state.renderer.deinit();
    const initial = state.renderer.metrics;
    const launch_size = state.settings.initial_size;
    const maximized = state.settings.initial_mode == .maximized;
    const style = frameStyle(&state.settings, maximized) | (if (maximized) @as(u32, c.WS_MAXIMIZE) else 0);
    const rect = try initial.framedRect(launch_size, frameStyle(&state.settings, false));
    var xpos: i32 = c.CW_USEDEFAULT;
    var ypos: i32 = c.CW_USEDEFAULT;
    if (state.settings.decorations == .none) {
        var area: c.RECT = undefined;
        if (state.parent) |o| {
            if (c.GetWindowRect(o.hwnd, &area) == 0) return error.WindowGeometry;
        } else if (c.SystemParametersInfoW(c.SPI_GETWORKAREA, 0, &area, 0) == 0) return error.WindowGeometry;
        xpos = area.left + @divTrunc(area.right - area.left - (rect.right - rect.left), 2);
        ypos = area.top + @divTrunc(area.bottom - area.top - (rect.bottom - rect.top), 2);
    }
    state.hwnd = c.CreateWindowExW(if (dialog != null) c.WS_EX_TOOLWINDOW else 0, name, title, style, xpos, ypos, rect.right - rect.left, rect.bottom - rect.top, if (state.parent) |o| o.hwnd else null, null, instance, null);
    if (state.hwnd == null) return error.CreateWindow;
    defer _ = c.DestroyWindow(state.hwnd);
    defer if (state.detached_ime != null) {
        _ = c.ImmAssociateContext(state.hwnd, state.detached_ime);
    };
    state.applyFrameColors(@splat(0xffffffff));
    if (state.settings.app_id != null) try setAppId(state.hwnd, state.settings.app_id);
    defer if (state.effectiveAppId() != null) setAppId(state.hwnd, null) catch {};
    defer state.discardStaged();
    defer state.renderer.discard();
    defer state.dismissNotification(false, false);
    state.clipboard.owner = state.hwnd;
    const dpi = c.GetDpiForWindow(state.hwnd);
    const actual = Metrics.forWindow(state.hwnd, null, dpi, .{}, &state.settings);
    if (initial.dpi != dpi or initial.font_dpi != actual.font_dpi) {
        const replacement = try Renderer.initConfigured(actual, &state.settings);
        state.renderer.deinit();
        state.renderer = replacement;
        const outer = try state.renderer.metrics.framedRect(launch_size, frameStyle(&state.settings, false));
        if (c.SetWindowPos(state.hwnd, null, 0, 0, outer.right - outer.left, outer.bottom - outer.top, c.SWP_NOMOVE | c.SWP_NOZORDER | c.SWP_NOACTIVATE) == 0)
            return error.WindowGeometry;
    }
    state.warnVariableFont();
    if (state.settings.initial_mode == .fullscreen) try state.toggleFullscreen();
    const size = try state.syncGrid();
    const menu = c.GetSystemMenu(state.hwnd, 0);
    if (menu != null) _ = c.AppendMenuW(menu, c.MF_STRING, 0x130, wide("Fullscreen"));
    if (menu != null) _ = c.AppendMenuW(menu, c.MF_STRING, 0x110, wide("Find...\tCtrl+Shift+R"));
    if (menu != null and source.reloadable()) _ = c.AppendMenuW(menu, c.MF_STRING, 0x120, wide("Reload config\tCtrl+Shift+F5"));
    state.batch.timer = c.CreateWaitableTimerExW(null, null, c.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, c.TIMER_ALL_ACCESS) orelse return error.CreateRenderTimer;
    defer _ = c.CloseHandle(state.batch.timer);
    state.batch.configure(&state.settings);
    // Startup settings can be replaced while the session is still running.
    if (state.settings.working_directory) |path| state.session_directory = try allocator.dupe(u8, path);
    defer if (state.session_directory) |path| allocator.free(path);
    state.pipes.reporter = .{ .data = &state, .notify = Window.pipeFailure };
    defer state.pipes.deinit();
    defer if (state.helper != null or state.helper_reply.id != null) {
        state.task = null;
        state.resetNotification();
    };
    try owners.check();
    try state.settings.context.emit(.{ .kind = .ready, .cols = size.cols, .rows = size.rows });
    if (source.tui_path) |path| {
        state.grid_cols = size.cols;
        state.grid_rows = size.rows;
        return runTui(&state, path, streams, dialog);
    }
    var task = try Session.launchWithLogin(allocator, command orelse state.settings.shell, size.cols, size.rows, &state, streams, state.settings.working_directory, .{ .base = source.client_environment, .overrides = state.settings.environment }, state.settings.login_shell, owners);
    defer if (state.task != null) task.close();
    state.task = &task;
    try owners.check();
    reportLog(peer, .info, if (streams == null) "terminal started" else "pipe started");
    state.grid_cols = size.cols;
    state.grid_rows = size.rows;
    active = &state;
    defer active = null;
    var entry = script.Entry{ .data = &state, .pipe = streams != null, .info = Window.snapshotInfo, .text = Window.snapshotText, .post = Window.postCommand };
    try state.scriptRuntime().attach(&entry);
    defer state.disconnect(&entry);
    try owners.check();
    _ = c.ShowWindow(state.hwnd, c.SW_SHOW);
    if (source.no_wait) {
        try peer.?.started();
        state.owners.client = null;
        client = null;
    }
    var handles: [6 + script.wait_capacity]c.HANDLE = undefined;
    handles[0..3].* = .{ task.process, caller orelse client, client };
    const timer_index: u32 = 1 + @as(u32, @intFromBool(caller != null)) + @as(u32, @intFromBool(client != null));
    handles[timer_index] = state.batch.timer;
    var status: ?u32 = null;
    while (!state.closing.load(.acquire)) {
        const skip: u32 = @intFromBool(status != null);
        // Freeze old callbacks after transfer preflight. Leave I/O and window messages live.
        var end = timer_index + 1;
        if (state.staged) |pending| {
            handles[end] = pending.process;
            end += 1;
        } else {
            end += state.settings.context.taskHandles(handles[timer_index + 1 ..][0..script.wait_capacity]);
        }
        if (state.helper) |*helper| {
            handles[end] = helper.wake;
            end += 1;
            if (helper.code == null) {
                handles[end] = helper.process;
                end += 1;
            }
        }
        const count = end - skip;
        const timeout = if (state.staged == null) state.settings.context.waitMillis() else c.INFINITE;
        const result = c.MsgWaitForMultipleObjectsEx(count, handles[skip..].ptr, timeout, c.QS_ALLINPUT, c.MWMO_INPUTAVAILABLE);
        if (result == 0 and status == null) {
            status = try task.wait(0);
            if (!source.hold) return status.?;
            // Drain the final ConPTY output before detaching the read-only grid.
            task.close();
            state.task = null;
            state.flushOutput();
            continue;
        }
        if (result < timer_index - skip) return error.CallerExited;
        if (result == timer_index - skip) state.flushOutput() else if (result > count and result != c.WAIT_TIMEOUT) return error.WaitFailed;
        state.discardAbandonedReload();
        state.pollNotice();
        if (state.staged == null and state.settings.context.waitMillis() == 0)
            state.tick() catch |err| state.reportFailure("script callback failed", err);
        var msg: c.MSG = undefined;
        if (c.PeekMessageW(&msg, null, 0, 0, c.PM_REMOVE) != 0) {
            // Consume shortcuts before TranslateMessage generates control characters.
            switch (msg.message) {
                c.WM_KEYDOWN, c.WM_SYSKEYDOWN, c.WM_KEYUP, c.WM_SYSKEYUP => if (try state.specialKey(msg)) continue,
                else => {},
            }
            _ = c.TranslateMessage(&msg);
            _ = c.DispatchMessageW(&msg);
            // Process translated search edits before a queued shortcut changes
            // the input destination (e.g. Escape followed by Unicode entry).
            if (msg.message == c.WM_KEYDOWN and state.search != null) {
                var character: c.MSG = undefined;
                while (c.PeekMessageW(&character, msg.hwnd, c.WM_CHAR, c.WM_CHAR, c.PM_REMOVE) != 0) {
                    if (character.message == c.WM_QUIT) {
                        c.PostQuitMessage(@truncate(@as(isize, @bitCast(character.wParam))));
                        break;
                    }
                    _ = c.DispatchMessageW(&character);
                }
            }
        }
    }
    return status orelse 1;
}

test "offscreen Direct2D confirmation prompts use the grid without changing terminal history" {
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("Termole prompts"), c.WS_POPUP, 0, 0, 880, 460, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var cfg = Config{ .surface_bit_depth = .@"8-bit" };
    var r = try Renderer.initConfigured(Metrics.fromDpi(96, 96, .{}, &cfg), &cfg);
    defer r.deinit();
    try r.createTarget(hwnd, 880, 460, c.D3D_DRIVER_TYPE_WARP);
    const m = r.metrics;
    var term = try Terminal.init(56, 12);
    defer term.deinit();
    term.write("history\r\n" ++ "first\r\nsecond\r\nthird\r\nfourth\r\nfifth\r\nsixth\r\nseventh\r\neighth\r\nninth\r\ntenth\r\nlast\r\n");
    const before = try term.text(std.testing.allocator, .scrollback);
    defer std.testing.allocator.free(before);
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try term.beginFrame(&view);
    const cells = try view.finish(arena.allocator());
    view.indicator_fg = .{ .r = 255, .g = 255, .b = 255 };
    view.indicator_bg = .{ .r = 10, .g = 130, .b = 30 };
    view.search_match = .{ view.indicator_fg, .{ .r = 220, .g = 20, .b = 40 } };
    for ([_]bool{ false, true }) |preview| {
        var p = Confirmation.Prompt{ .kind = if (preview) .paste else .clipboard, .detail = if (preview) wide("first line\nsecond line") else &.{} };
        defer p.deinit();
        try p.layout(56, 12);
        try std.testing.expectEqual(!preview, p.bar);
        try std.testing.expectEqual(@as(usize, if (preview) 2 else 11), p.box.y);
        try r.draw(hwnd, cells, &view, null, &cfg, .{ .prompt = &p }, false);
        const frame = try readWarpFrame(&r);
        defer std.testing.allocator.free(frame.pixels);
        const top = m.top + p.box.y * m.height;
        const left = m.left + p.box.x * m.width;
        const header = readFrameRgb(frame.pixels.ptr, frame.pitch, r.surface_format, left, top);
        try std.testing.expect(header.g > header.r and header.g > header.b);
        if (preview) {
            try std.testing.expectEqual(p.kind.title().len + 4, p.box.w);
            const right = left + p.box.w * m.width - 1;
            const bottom = top + p.box.h * m.height - 1;
            for ([_]usize{ top, (top + bottom) / 2, bottom }) |y| {
                for ([_]usize{ left, right }) |x| {
                    try std.testing.expectEqual(header, readFrameRgb(frame.pixels.ptr, frame.pitch, r.surface_format, x, y));
                }
            }
        }
        const no = p.buttons[0];
        const choice = readFrameRgb(frame.pixels.ptr, frame.pitch, r.surface_format, m.left + no.x * m.width, m.top + no.y * m.height);
        try std.testing.expect(choice.r > choice.g and choice.r > choice.b);
        var ink: usize = 0;
        const title_top = top + p.padding * m.height;
        for (title_top..title_top + m.height) |y| for (left + m.width..left + 10 * m.width) |x| {
            const px = readFrameRgb(frame.pixels.ptr, frame.pitch, r.surface_format, x, y);
            if (px.r > 80 and px.b > 80) ink += 1;
        };
        try std.testing.expect(ink > 0);
    }
    const after = try term.text(std.testing.allocator, .scrollback);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "clipboard application commands and preview confirmations capture keyboard and mouse" {
    var state = Window{
        .hwnd = null,
        .source = .{ .io = std.testing.io, .path = null },
        .settings = .{},
        .storage = std.heap.ArenaAllocator.init(std.testing.allocator),
        .renderer = try Renderer.init(Metrics.scaled(96, .{}, 16), wide("Consolas")),
        .terminal = try Terminal.init(60, 12),
    };
    defer state.terminal.deinit();
    defer state.storage.deinit();
    defer state.renderer.deinit();
    const m = state.renderer.metrics;
    for ([_]bool{ false, true }) |preview| {
        var p = Confirmation.Prompt{ .kind = if (preview) .paste else .primary, .detail = if (preview) wide("中文🙂\nline two\nline three\nline four\nline five\nline six") else &.{} };
        defer p.deinit();
        try p.layout(60, 6);
        state.prompt = &p;
        defer state.prompt = null;
        try std.testing.expect(state.promptInput(c.WM_KEYDOWN, c.VK_RETURN, 1));
        try std.testing.expect(p.result == false);
        p.result = null;
        try std.testing.expect(state.promptInput(c.WM_KEYDOWN, c.VK_RIGHT, 1));
        try std.testing.expect(state.promptInput(c.WM_KEYDOWN, c.VK_ESCAPE, 1));
        try std.testing.expect(p.result == false);
        p.result = null;
        p.selected = false;
        try std.testing.expect(state.promptInput(c.WM_KEYDOWN, c.VK_TAB, 1));
        try std.testing.expect(state.promptInput(c.WM_KEYDOWN, c.VK_RETURN, 1));
        try std.testing.expect(p.result == true);
        if (preview) {
            try std.testing.expect(state.promptInput(c.WM_KEYDOWN, c.VK_NEXT, 1));
            try std.testing.expect(p.offset > 0);
            try std.testing.expect(state.promptInput(c.WM_KEYDOWN, c.VK_PRIOR, 1));
            try std.testing.expectEqual(0, p.offset);
        }
        for (p.buttons, 0..) |b, i| {
            p.result = null;
            const pos: c.LPARAM = @intCast(((m.top + b.y * m.height + 1) << 16) | (m.left + b.x * m.width + 1));
            try std.testing.expect(state.promptInput(c.WM_LBUTTONDOWN, c.MK_LBUTTON, pos));
            try std.testing.expect(p.result == null);
            try std.testing.expect(state.promptInput(c.WM_LBUTTONUP, 0, pos));
            try std.testing.expectEqual(i == 1, p.result.?);
        }
    }
}

test "clipboard application commands delegate sanitized confirmations to independent TUI contexts" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    const a = store.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "test.toml", .data =
        \\[tui]
        \\paste='decision.js'
        \\url='decision.js'
        \\launcher='decision.js'
        \\command='decision.js'
        \\clipboard='decision.js'
        \\primary='decision.js'
    });
    const path = try tmp.dir.realPathFileAlloc(io, "test.toml", a);
    try register();
    defer _ = c.UnregisterClassW(window_class, c.GetModuleHandleW(null));
    const hwnd = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, window_class, wide("TUI owner"), c.WS_POPUP, 0, 0, 640, 360, null, null, c.GetModuleHandleW(null), null) orelse return error.CreateWindow;
    defer _ = c.DestroyWindow(hwnd);
    var state = Window{
        .hwnd = hwnd,
        .source = .{ .io = io, .path = path },
        .storage = std.heap.ArenaAllocator.init(allocator),
        .terminal = try Terminal.init(40, 10),
        .renderer = undefined,
        .settings = .{},
    };
    defer state.storage.deinit();
    defer state.terminal.deinit();
    defer state.runtime.deinit();
    state.settings = try state.source.load(a, &state.runtime);
    defer state.settings.context.deinit();
    for ([_]Confirmation.Kind{ .paste, .link, .launcher, .command, .clipboard, .primary }) |kind| {
        const name = if (kind == .link) "url" else @tagName(kind);
        const empty = kind == .clipboard or kind == .primary;
        const code = try std.fmt.allocPrint(a,
            \\let data="";
            \\stdin.onData(s=>data+=s);
            \\stdin.onEnd(()=>{{
            \\ const r=JSON.parse(data);
            \\ const text={s};
            \\ if (r.type!=="{s}" || r.preview!==text || typeof termole!=="undefined") exit(1);
            \\ exit(0);
            \\}});
        , .{ if (empty) "\"\"" else "\"␛[31m中\\nB␇\"", name });
        try tmp.dir.writeFile(io, .{ .sub_path = "decision.js", .data = code });
        try std.testing.expect(state.confirm(kind, if (empty) &.{} else wide("\x1b[31m中\r\nB\x07")));
        try std.testing.expect(state.confirmation == .idle and !state.script_busy);
    }
    for ([_][]const u8{ "exit(1)", "exit(130)", "exit(2)", "stdout.write('yes')", "exit(0);throw Error('reject')" }) |code| {
        try tmp.dir.writeFile(io, .{ .sub_path = "decision.js", .data = code });
        try std.testing.expect(!state.confirm(.paste, wide("x\ny")));
    }
}

test "clipboard application commands size prompts by the widest display line" {
    var p = Confirmation.Prompt{ .kind = .link, .detail = wide("short\n中文中文中文中文中文") };
    defer p.deinit();
    try p.layout(120, 30);
    try std.testing.expectEqual(24, p.box.w);
    try std.testing.expectEqual(2, p.visible);
    try p.layout(16, 5);
    try std.testing.expectEqual(16, p.box.w);
    try std.testing.expectEqual(3, p.visible);
    try std.testing.expectEqual(0, p.padding);
    try p.layout(120, 30);
    try std.testing.expectEqual(24, p.box.w);
    try std.testing.expectEqual(2, p.visible);
}

test "clipboard application commands show safe preview controls and wrap narrow grids" {
    const original = wide("第1行\r\n第2行\rabc\x1b\u{202e}🙂");
    const safe = try Confirmation.preview(std.testing.allocator, original);
    defer std.testing.allocator.free(safe);
    try std.testing.expectEqualSlices(u16, wide("第1行\n第2行\nabc\u{241b}\u{fffd}🙂"), safe);
    var prompt = Confirmation.Prompt{ .kind = .paste, .detail = safe };
    defer prompt.deinit();
    try std.testing.expectError(error.PromptTooSmall, prompt.layout(10, 2));
    for (7..90) |cols| {
        try prompt.layout(cols, 12);
        try std.testing.expect(prompt.box.x + prompt.box.w <= cols);
        try std.testing.expect(prompt.visible > 0 and prompt.header_rows > 0);
        for (prompt.lines.items) |line| _ = try std.unicode.utf16CountCodepoints(line);
        for (prompt.buttons, 0..) |b, i| {
            try std.testing.expect(b.x + b.w <= cols);
            try std.testing.expectEqual(i == 1, prompt.hit(b.x, b.y).?);
        }
    }
}
