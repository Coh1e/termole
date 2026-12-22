const std = @import("std");
const c = @import("ghostty");
pub const grid = @import("grid.zig");
pub const Mouse = @import("mouse.zig");

test "growing a scrolled ConPTY grid keeps the prompt at its active row" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    for (0..26) |_| term.write("history\r\n");
    for (0..23) |_| term.write("listing\r\n");
    term.write("cmd>");
    try term.resize(210, 50, 8, 18);
    term.write("\x1b[24;5Hls");
    const visible = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(visible);
    try std.testing.expect(std.mem.indexOf(u8, visible, "cmd>ls") != null);
    try std.testing.expect(std.mem.indexOf(u8, visible, "history") == null);
    const all = try term.text(std.testing.allocator, .scrollback);
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.startsWith(u8, all, "history"));
}

test "XTSMGRAPHICS reports and enforces per-terminal limits across read boundaries" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    try term.resize(80, 24, 9, 17);
    for ("\x1b[?1;1S\x1b[?1;3;1S\x1b[?1;4S\x1b[?2;1S\x1b[?2;3;3;6S\x1b[?2;4S") |byte| term.write(&.{byte});
    const replies = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[?1;0;1024S\x1b[?1;0;2S\x1b[?1;0;1024S\x1b[?2;0;720;408S\x1b[?2;0;3;6S\x1b[?2;0;3;6S", replies.replies());
    term.write("\x1bP7q#3!4~\x1b\\\x1bP7q#3!3~\x1b\\");
    try std.testing.expectEqual(1, term.output.images.items.len);
    try std.testing.expectEqual(0xff3333cc, term.output.images.items[0].image.pixels[0]);
    term.write("\x1b[?1;2S\x1b[?2;2S\x1b[?2;4S\x1b[?1;3;0;0;0S");
    const reset = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[?1;0;1024S\x1b[?2;0;720;408S\x1b[?2;0;10000;10000S", reset.replies());
    term.configureSixel(false, Terminal.Sixel.defaults, null);
    term.write("\x1bc\x1b[?1;1S\x1b[?2;1S");
    const disabled = term.takeAlerts();
    try std.testing.expect(disabled.reset_before.isSet(0));
    try std.testing.expectEqualStrings("", disabled.replies());
}

test "disabling Sixel at every DCS split preserves queries and synchronized output" {
    var term = try Terminal.init(10, 4);
    defer term.deinit();
    try term.setTerminfoName("xterm");
    const queries = [_][]const u8{ "\x1bP$qm\x1b\\", "\x1bP+q544e\x1b\\", "\x1bP=1s\x1b\\" };
    const replies = [_][]const u8{ "\x1bP1$r0m\x1b\\", "\x1bP1+r544e=787465726D\x1b\\", "" };
    for (queries, replies) |query, reply| {
        for (1..query.len) |split| {
            term.configureSixel(true, Terminal.Sixel.defaults, null);
            term.write(query[0..split]);
            term.configureSixel(false, Terminal.Sixel.defaults, null);
            term.write(query[split..]);
            try std.testing.expectEqualStrings(reply, term.takeAlerts().replies());
            try std.testing.expectEqual(reply.len == 0, try term.privateMode(2026));
            term.write("\x1bP=2s\x1b\\");
        }
    }
    term.configureSixel(true, Terminal.Sixel.defaults, null);
    term.write("\x1bP7q#2");
    term.configureSixel(false, Terminal.Sixel.defaults, null);
    try std.testing.expectEqual(0, term.output.dcs.capacity);
    term.configureSixel(true, Terminal.Sixel.defaults, null);
    term.write("@\x1b\\");
    try std.testing.expectEqual(0, term.output.images.items.len);
    term.write("\x1bP7q#2@\x1b\\");
    try std.testing.expectEqual(1, term.output.images.items.len);
}

test "RIS releases Sixel storage and preserves configured colors and background" {
    var term = try Terminal.init(10, 4);
    defer term.deinit();
    var colors = Terminal.Sixel.defaults;
    colors[2] = 0xabcdef;
    term.configureSixel(true, colors, .{ .r = 1, .g = 2, .b = 3 });
    term.write("\x1b[?1070l\x1bP7q#2;2;100;0;0@\x1b\\\x1bc");
    try std.testing.expectEqual(0, term.output.images.capacity);
    try std.testing.expect(term.output.graphics.shared == null);
    term.write("\x1bP7q#2?@\x1b\\");
    try std.testing.expectEqualSlices(u32, &.{ 0xff010203, 0xffabcdef }, term.output.images.items[0].image.pixels);
}

test "DEC 1070 defaults private and shared Sixel colors survive temporary private mode" {
    var term = try Terminal.init(10, 4);
    defer term.deinit();
    const red = "\x1bP7q#1;2;100;0;0@\x1b\\";
    const use = "\x1bP7q#1@\x1b\\";
    term.write(red ++ use ++ "\x1b[?1042;1070l\x1b[?1070$p" ++ red);
    term.write("\x1bP7q#1;2;0;100;0!99999~\x1b\\" ++ use ++ "\x1b[?1070s\x1b[?1070h" ++ use ++ "\x1b[?1070r" ++ use);
    term.write("\x1b[?1070$p\x1b[?1042$p");
    const reports = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[?1070;2$y\x1b[?1070;2$y\x1b[?1042;2$y", reports.replies());
    const r = 0xffff0000;
    const b = 0xff3333cc;
    try std.testing.expectEqual(6, term.output.images.items.len);
    for (term.output.images.items, [_]u32{ r, b, r, r, b, r }) |item, color| try std.testing.expectEqual(color, item.image.pixels[0]);
    term.write("\x1bc\x1b[?1070$p" ++ use);
    const reset = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[?1070;1$y", reset.replies());
    try std.testing.expectEqual(b, term.output.images.items[0].image.pixels[0]);
}

test "Sixel cursor accounts for scaled repeats and trailing graphical newlines" {
    var term = try Terminal.init(12, 10);
    defer term.deinit();
    try term.resize(12, 10, 3, 6);
    term.write("\x1b[?8452h\x1bP7;1q\"3;2;0;0#1!4@--\x1b\\");
    try std.testing.expectEqual(Terminal.Cell{ .x = 3, .y = 5 }, (try term.cursor()).?);
    term.write("\x1bP7;1q\"1;1;0;0#1@$\x1b\\");
    try std.testing.expectEqual(Terminal.Cell{ .x = 4, .y = 5 }, (try term.cursor()).?);
}

test "Sixel scrolling, display mode and cursor-right work across split ST" {
    var term = try Terminal.init(10, 4);
    defer term.deinit();
    try term.resize(10, 4, 3, 3);
    const img = "\x1bP7q#2!7~\x1b\\";
    term.write("\x1b[2;3H" ++ img);
    try std.testing.expectEqual(Terminal.Cell{ .x = 2, .y = 2 }, (try term.cursor()).?);
    term.write("\x1b[?8452h\x1b[?80;8452s\x1b[?80h" ++ img);
    try std.testing.expectEqual(Terminal.Cell{ .x = 2, .y = 2 }, (try term.cursor()).?);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const images = try term.bitmaps(arena.allocator(), 3);
    try std.testing.expect(images[1].x == 0 and images[1].y == 0);
    term.write("\x1b[?8452l\x1b[?80;8452r\x1b[?80$p\x1b[?8452$p\x1b[4;2H");
    const modes = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[?80;2$y\x1b[?8452;1$y", modes.replies());
    for (img) |ch| term.write(&.{ch});
    try std.testing.expectEqual(Terminal.Cell{ .x = 4, .y = 3 }, (try term.cursor()).?);
    term.write("Z");
    try std.testing.expectEqual(Terminal.Cell{ .x = 5, .y = 3 }, (try term.cursor()).?);
    try std.testing.expect(term.canScroll(true));
    term.write("\x1b[1;9H" ++ img);
    try std.testing.expectEqual(Terminal.Cell{ .x = 9, .y = 1 }, (try term.cursor()).?);
}

test "transparent Sixel trims the final band before scrolling at the bottom margin" {
    var term = try Terminal.init(10, 4);
    defer term.deinit();
    try term.resize(10, 4, 3, 3);
    term.write("HEADER\x1b[4;1H\x1bP7;1q\"1;1;2;6#1@\x1b\\");
    try std.testing.expect(!term.canScroll(true));
    try std.testing.expectEqual(Terminal.Cell{ .x = 0, .y = 3 }, (try term.cursor()).?);
    try std.testing.expectEqual(1, term.output.images.items[0].image.height);
    term.write("\x1bP7;2q\"1;1;2;6#1@\x1b\\");
    try std.testing.expect(term.canScroll(true));
    try std.testing.expectEqual(Terminal.Cell{ .x = 0, .y = 2 }, (try term.cursor()).?);
}

test "Sixel stays inside scrolling margins and returns to the last drawn row" {
    var term = try Terminal.init(12, 6);
    defer term.deinit();
    try term.resize(12, 6, 3, 3);
    term.write("HEADER\x1b[6;1HFOOTER\x1b[2;5r\x1b[5;3H\x1b[20h\x1bP7q#1!7~\x1b\\");
    try std.testing.expectEqual(Terminal.Cell{ .x = 2, .y = 4 }, (try term.cursor()).?);
    try std.testing.expect(!term.canScroll(true));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const images = try term.bitmaps(arena.allocator(), 3);
    try std.testing.expectEqual(1, images.len);
    try std.testing.expectEqual(3, images[0].y);
    const text = try term.text(arena.allocator(), .visible);
    try std.testing.expect(std.mem.startsWith(u8, text, "HEADER") and std.mem.endsWith(u8, text, "FOOTER"));
    term.write("\x1b[r\x1b[2;2H\x1bP7q\"1;1;3;9#1!3@\x1b\\");
    try std.testing.expectEqual(Terminal.Cell{ .x = 1, .y = 1 }, (try term.cursor()).?);
    term.write("\x1bP7q\"33;1;1;6#1~\x1b\\");
    try std.testing.expectEqual(Terminal.Cell{ .x = 1, .y = 5 }, (try term.cursor()).?);
    try std.testing.expect(term.canScroll(true));
}

test "Sixel snapshots across repeated cursor frames" {
    var term = try Terminal.init(128, 64);
    defer term.deinit();
    try term.resize(128, 64, 8, 16);
    term.write("\x1b[?80h\x1bP7q\"1;1;1024;1024#2!1024~\x1b\\");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (0..128) |_| {
        _ = arena.reset(.retain_capacity);
        const images = try term.acquireBitmaps(arena.allocator(), 16);
        defer Terminal.releaseBitmaps(images);
        try std.testing.expect(images[0].image.pixels.ptr == term.output.images.items[0].image.pixels.ptr);
        try std.testing.expectEqual(1024 * 1024, images[0].image.pixels.len);
    }
    try std.testing.expectEqual(1, term.output.images.items[0].storage.refs.load(.acquire));
}

test "Sixel frame stays readable across writer erase, reset and terminal teardown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const frame = blk: {
        var term = try Terminal.init(8, 4);
        defer term.deinit();
        try term.resize(8, 4, 2, 3);
        term.write("\x1b[1;8H\x1bP7q#1;2;100;0;0!6~\x1b\\");
        const held = try term.acquireBitmaps(arena.allocator(), 3);
        errdefer Terminal.releaseBitmaps(held);
        try std.testing.expectEqual(2, held[0].image.width);
        try std.testing.expectEqual(6, held[0].stride());
        const writer = try std.Thread.spawn(.{}, Terminal.write, .{ term, "\x1b[1;8H\x1b[X\x1bc" });
        {
            defer writer.join();
            for (0..6) |y| try std.testing.expectEqual(0xffff0000, held[0].image.pixels[y * held[0].stride()]);
        }
        try std.testing.expectEqual(0, term.output.pixel_count);
        break :blk held;
    };
    defer Terminal.releaseBitmaps(frame);
    try std.testing.expectEqual(1, frame[0].storage.?.refs.load(.acquire));
    try std.testing.expectEqual(0xffff0000, frame[0].image.pixels[0]);
}

test "sixel follows erase cells, screen switches, scrollback and reset" {
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    try term.resize(8, 3, 2, 3);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paint = "\x1bP7q#2!6~\x1b\\";
    term.write(paint ++ "\x1b[1;2H\x1b[1X");
    const held = try term.acquireBitmaps(a, 3);
    defer Terminal.releaseBitmaps(held);
    const snapshot = held[0];
    const pixels = snapshot.image.pixels;
    try std.testing.expectEqual(snapshot.serial, (try term.bitmaps(a, 3))[0].serial);
    try std.testing.expectEqual(0, pixels[2]);
    try std.testing.expect(pixels[0] != 0 and pixels[4] != 0 and pixels[20] != 0);
    for ("\x1b[2K") |ch| term.write(&.{ch});
    const after = (try term.bitmaps(a, 3))[0];
    try std.testing.expect(after.serial != snapshot.serial);
    const erased = after.image.pixels;
    try std.testing.expect(pixels[0] != 0 and erased.ptr != pixels.ptr);
    try std.testing.expect(erased[0] == 0 and erased[18] != 0);
    term.write("\x1b[?1049h");
    try std.testing.expectEqual(0, (try term.bitmaps(a, 3)).len);
    term.write(paint ++ "\x1b[2J");
    try std.testing.expectEqual(0, (try term.bitmaps(a, 3)).len);
    term.write(paint ++ "\x1b[?1049;25l");
    try std.testing.expectEqual(1, (try term.bitmaps(a, 3)).len);
    term.write("\x1b[?1049h");
    try std.testing.expectEqual(0, (try term.bitmaps(a, 3)).len);
    term.write("\x1b[?1049l\x1b[2J");
    try std.testing.expectEqual(0, term.output.pixel_count);
    term.write("\x1b[H" ++ paint ++ "\r\n\r\n");
    const clipped = (try term.bitmaps(a, 3))[0];
    try std.testing.expectEqual(0, clipped.y);
    try std.testing.expectEqual(3, clipped.image.height);
    term.write("\x1b[2J");
    try std.testing.expectEqual(0, (try term.bitmaps(a, 3)).len);
    try term.scroll(.top);
    const history = try term.bitmaps(a, 3);
    try std.testing.expectEqual(1, history.len);
    try std.testing.expect(history[0].image.pixels[0] != 0);
    try term.scroll(.bottom);
    term.write("\x1b[3J");
    try std.testing.expectEqual(0, term.output.pixel_count);
    term.write("\x1b[3;8H" ++ paint);
    const edge = (try term.bitmaps(a, 3))[0];
    try std.testing.expectEqual(2, edge.image.width);
    try std.testing.expectEqual(6, edge.image.height);
    try std.testing.expectEqual(1, edge.y);
    term.write("\x1b[2J");
    try std.testing.expectEqual(0, term.output.pixel_count);
    term.write(paint ++ "\x1bc");
    try std.testing.expectEqual(0, term.output.pixel_count);
}

test "resize inside a Sixel string resets tabs only after the terminator" {
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    const payload = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, '$');
    term.write("\x1b[3g\x1bP7q#2");
    try term.resize(20, 6, 9, 18);
    term.write(payload);
    try std.testing.expect(term.output.tabs.pending_reset);
    term.write("!4~\x1b\\\x1b[H\t\x1b[6n");
    try std.testing.expect(!term.output.tabs.pending_reset);
    try std.testing.expectEqual(24, term.output.pixel_count);
    try std.testing.expectEqualStrings("\x1b[1;9R", term.takeAlerts().replies());
}

test "resize during OSC, cancellation and UTF-8 preserves subsequent control dispatch" {
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    term.write("\x1b[3g\x1b]99;i=split;hel");
    try term.resize(20, 5, 9, 18);
    term.write("lo\x07\t\x1b[6n\x1b[?737769$p");
    const batch = term.takeAlerts();
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("hello"), std.mem.sliceTo(&batch.lastNotification().?.title, 0));
    try std.testing.expectEqualStrings("\x1b[1;9R\x1b[?737769;1$y", batch.replies());
    term.write("\x1b[3g\x1bP7q#2");
    try term.resize(20, 6, 9, 18);
    term.write("\x18\r\x1b[I\x1b[6n");
    try std.testing.expectEqual(0, term.output.pixel_count);
    try std.testing.expectEqualStrings("\x1b[1;9R", term.takeAlerts().replies());
    term.write("\r\x1b[3g\xe4");
    try term.resize(20, 7, 9, 18);
    term.write("\xb8\xad\x1b[6n\t\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;3R\x1b[1;9R", term.takeAlerts().replies());
}

test "sixel DCS split across reads, cancellation and disabled capture" {
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    for ("A\x1bP7q#2!4~\x1b\\B") |byte| term.write(&.{byte});
    try std.testing.expectEqual(1, term.output.images.items.len);
    try std.testing.expectEqual(24, term.output.pixel_count);
    term.write("\x1bP7q#2~\x18\x1bP$qm\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r0m\x1b\\", term.takeAlerts().replies());
    try std.testing.expectEqual(1, term.output.images.items.len);
    term.configureSixel(false, Terminal.Sixel.defaults, null);
    term.write("\x1bP7q~\x1b\\\x1b[c");
    try std.testing.expectEqual(0, term.output.images.items.len);
    const response = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[?62;22;28c", response.replies());
}

test "SGR drag switches to the next held button including side keys" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    term.write("\x1b[?1002h\x1b[?1006h");
    var mouse = try Mouse.init();
    defer mouse.deinit();
    try mouse.resize(80, 24, 9, 21);
    var held = Mouse.Capture{};
    for ([_]Mouse.Button{ .left, .right, .side, .middle, .extra, .right, .wheel_up }) |button| held.press(button);
    try std.testing.expectEqual(5, held.count);
    held.release(.middle);
    var buf: [128]u8 = undefined;
    var event = Mouse.Event{ .action = .motion, .button = null, .x = 18, .y = 21 };
    for ([_][]const u8{ "\x1b[<32;3;2M", "\x1b[<34;4;2M", "\x1b[<160;5;2M", "\x1b[<161;6;2M", "" }) |expected| {
        event.button = held.first();
        try std.testing.expectEqualStrings(expected, (try mouse.encode(term.handle, event, &buf)).?);
        if (event.button) |button| held.release(button);
        event.x += 9;
    }
}

test "legacy mouse limits and modified releases follow the active wire format" {
    var term = try Terminal.init(300, 250);
    defer term.deinit();
    var mouse = try Mouse.init();
    defer mouse.deinit();
    try mouse.resize(300, 250, 8, 16);
    var buf: [128]u8 = undefined;
    var ev = Mouse.Event{ .action = .press, .button = .right, .x = 223 * 8 - 1, .y = 223 * 16 - 1, .ctrl = true, .alt = true, .shift = true };
    term.write("\x1b[?1000h");
    try std.testing.expectEqualStrings("\x1b[M>\xff\xff", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.action = .release;
    try std.testing.expectEqualStrings("\x1b[M#\xff\xff", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.action = .press;
    ev.x += 1;
    try std.testing.expectEqualStrings("", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.x -= 1;
    ev.y += 1;
    try std.testing.expectEqualStrings("", (try mouse.encode(term.handle, ev, &buf)).?);
    term.write("\x1b[?1015h");
    try std.testing.expectEqualStrings("\x1b[62;223;224M", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.action = .release;
    try std.testing.expectEqualStrings("\x1b[35;223;224M", (try mouse.encode(term.handle, ev, &buf)).?);
    term.write("\x1b[?1006h");
    try std.testing.expectEqualStrings("\x1b[<30;223;224m", (try mouse.encode(term.handle, ev, &buf)).?);
    term.write("\x1b[?1016h");
    try std.testing.expectEqualStrings("\x1b[<30;1784;3569m", (try mouse.encode(term.handle, ev.withFocus(true), &buf)).?);
    try std.testing.expectEqualStrings("\x1b[<2;1784;3569m", (try mouse.encode(term.handle, ev.withFocus(false), &buf)).?);
}

test "mouse mode queries and events agree after switching tracking and encoding" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    var mouse = try Mouse.init();
    defer mouse.deinit();
    try mouse.resize(80, 24, 9, 21);
    var buf: [128]u8 = undefined;
    const motion = Mouse.Event{ .action = .motion, .button = null, .x = 18, .y = 21 };
    term.write("\x1b[?1000;1006h\x1b[?1002h\x1b[?1003;1016h");
    term.write("\x1b[?1000$p\x1b[?1002$p\x1b[?1003$p\x1b[?1006$p\x1b[?1016$p");
    try std.testing.expectEqualStrings("\x1b[?1000;2$y\x1b[?1002;2$y\x1b[?1003;1$y\x1b[?1006;2$y\x1b[?1016;1$y", term.takeAlerts().replies());
    term.write("\x1b[?1002;1006l");
    try std.testing.expectEqualStrings("\x1b[<35;19;22M", (try mouse.encode(term.handle, motion, &buf)).?);
    const press = Mouse.Event{ .action = .press, .button = .left, .x = -1, .y = 0 };
    try std.testing.expectEqualStrings("\x1b[<0;1;1M", (try mouse.encode(term.handle, press, &buf)).?);
    const release = Mouse.Event{ .action = .release, .button = .left, .x = 719, .y = 503 };
    try std.testing.expectEqualStrings("\x1b[<0;720;504m", (try mouse.encode(term.handle, release, &buf)).?);
    for ("\x1b[?1003;1016s\x1b[?1002;1000;1002;1006h") |byte| term.write(&.{byte});
    try std.testing.expectEqualStrings("", (try mouse.encode(term.handle, motion, &buf)).?);
    var drag = motion;
    drag.button = .left;
    try std.testing.expectEqualStrings("\x1b[<32;3;2M", (try mouse.encode(term.handle, drag, &buf)).?);
    term.write("\x1b[?1003;1016r");
    try std.testing.expectEqualStrings("\x1b[<35;19;22M", (try mouse.encode(term.handle, motion, &buf)).?);
    term.write("\x1b[?1003;1016l");
    try std.testing.expect(try mouse.encode(term.handle, motion, &buf) == null);
}

test "mouse tracking switches between selection, SGR drag, wheel and motion" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    var mouse = try Mouse.init();
    defer mouse.deinit();
    try mouse.resize(80, 24, 9, 21);
    var buf: [128]u8 = undefined;
    var ev = Mouse.Event{ .action = .press, .button = .left, .x = 18, .y = 21 };
    try std.testing.expect(try mouse.encode(term.handle, ev, &buf) == null);
    term.write("\x1b[?1002h\x1b[?1006h");
    try std.testing.expectEqualStrings("\x1b[<0;3;2M", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.action = .motion;
    ev.x = 27;
    try std.testing.expectEqualStrings("\x1b[<32;4;2M", (try mouse.encode(term.handle, ev, &buf)).?);
    try std.testing.expectEqualStrings("", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.action = .release;
    try std.testing.expectEqualStrings("\x1b[<0;4;2m", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.button = .side;
    ev.action = .press;
    try std.testing.expectEqualStrings("\x1b[<128;4;2M", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.action = .motion;
    ev.x = 36;
    try std.testing.expectEqualStrings("\x1b[<160;5;2M", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.action = .release;
    try std.testing.expectEqualStrings("\x1b[<128;5;2m", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.button = .extra;
    ev.ctrl = true;
    ev.x = 27;
    ev.action = .press;
    try std.testing.expectEqualStrings("\x1b[<145;4;2M", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.action = .release;
    try std.testing.expectEqualStrings("\x1b[<145;4;2m", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.ctrl = false;
    ev.button = .wheel_up;
    ev.action = .press;
    try std.testing.expectEqualStrings("\x1b[<64;4;2M", (try mouse.encode(term.handle, ev, &buf)).?);
    ev.action = .motion;
    ev.button = null;
    ev.x = 36;
    try std.testing.expectEqualStrings("", (try mouse.encode(term.handle, ev, &buf)).?);
    term.write("\x1b[?1003h");
    ev.x = 45;
    try std.testing.expectEqualStrings("\x1b[<35;6;2M", (try mouse.encode(term.handle, ev, &buf)).?);
    term.write("\x1b[?1003l\x1b[?1002l");
    try std.testing.expect(try mouse.encode(term.handle, ev, &buf) == null);
}

pub const Keyboard = struct {
    encoder: c.GhosttyKeyEncoder,
    event: c.GhosttyKeyEvent,

    pub const Mods = struct { shift: bool = false, ctrl: bool = false, alt: bool = false, super: bool = false, keypad: bool = false, num_lock: bool = false, caps_lock: bool = false };
    pub const Action = enum { press, repeat, release };

    pub fn init() !Keyboard {
        var encoder: c.GhosttyKeyEncoder = null;
        if (c.ghostty_key_encoder_new(null, &encoder) != c.GHOSTTY_SUCCESS) return error.KeyboardInit;
        errdefer c.ghostty_key_encoder_free(encoder);
        var event: c.GhosttyKeyEvent = null;
        if (c.ghostty_key_event_new(null, &event) != c.GHOSTTY_SUCCESS) return error.KeyboardInit;
        return .{ .encoder = encoder, .event = event };
    }

    pub fn deinit(self: *Keyboard) void {
        c.ghostty_key_event_free(self.event);
        c.ghostty_key_encoder_free(self.encoder);
        self.* = undefined;
    }

    // Only non-text virtual keys are consumed here. Windows translates printable
    // keys according to the current keyboard layout and IME.
    fn key(vk: u32) ?c.GhosttyKey {
        return switch (vk) {
            0x08 => c.GHOSTTY_KEY_BACKSPACE,
            0x09 => c.GHOSTTY_KEY_TAB,
            0x0d => c.GHOSTTY_KEY_ENTER,
            0x1b => c.GHOSTTY_KEY_ESCAPE,
            0x21 => c.GHOSTTY_KEY_PAGE_UP,
            0x22 => c.GHOSTTY_KEY_PAGE_DOWN,
            0x23 => c.GHOSTTY_KEY_END,
            0x24 => c.GHOSTTY_KEY_HOME,
            0x25 => c.GHOSTTY_KEY_ARROW_LEFT,
            0x26 => c.GHOSTTY_KEY_ARROW_UP,
            0x27 => c.GHOSTTY_KEY_ARROW_RIGHT,
            0x28 => c.GHOSTTY_KEY_ARROW_DOWN,
            0x2d => c.GHOSTTY_KEY_INSERT,
            0x2e => c.GHOSTTY_KEY_DELETE,
            0x70...0x87 => @as(u32, c.GHOSTTY_KEY_F1) + (vk - 0x70),
            else => null,
        };
    }

    // null means normal-screen history scrolling. In the alternate screen
    // mode 1007 controls whether a wheel tick produces cursor keys.
    pub fn alternateScroll(self: Keyboard, terminal: Terminal, a: std.mem.Allocator, lines: i32) !?[]u8 {
        var screen: c.GhosttyTerminalScreen = undefined;
        if (c.ghostty_terminal_get(terminal.handle, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) != c.GHOSTTY_SUCCESS)
            return error.ModeUnavailable;
        if (screen != c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE) return null;
        if (lines == 0 or !try terminal.privateMode(1007)) return &.{};
        const vk: u32 = if (lines < 0) 0x26 else 0x28;
        var press_buf: [128]u8 = undefined;
        var release_buf: [128]u8 = undefined;
        const press = (try self.encode(terminal, vk, .{}, .press, &press_buf)).?;
        const release = (try self.encode(terminal, vk, .{}, .release, &release_buf)).?;
        const size = try std.math.mul(usize, press.len, @abs(lines));
        const bytes = try a.alloc(u8, try std.math.add(usize, size, release.len));
        for (0..@abs(lines)) |i| @memcpy(bytes[i * press.len ..][0..press.len], press);
        @memcpy(bytes[size..], release);
        return bytes;
    }

    pub fn sidedKey(vk: u32, scan: u8, extended: bool) u32 {
        return switch (vk) {
            0x10 => if (scan == 0x36) 0xa1 else 0xa0,
            0x11 => if (extended) 0xa3 else 0xa2,
            0x12 => if (extended) 0xa5 else 0xa4,
            else => vk,
        };
    }

    pub fn modifierKey(vk: u32) ?c.GhosttyKey {
        return switch (vk) {
            0xa0 => c.GHOSTTY_KEY_SHIFT_LEFT,
            0xa1 => c.GHOSTTY_KEY_SHIFT_RIGHT,
            0xa2 => c.GHOSTTY_KEY_CONTROL_LEFT,
            0xa3 => c.GHOSTTY_KEY_CONTROL_RIGHT,
            0xa4 => c.GHOSTTY_KEY_ALT_LEFT,
            0xa5 => c.GHOSTTY_KEY_ALT_RIGHT,
            0x5b => c.GHOSTTY_KEY_META_LEFT,
            0x5c => c.GHOSTTY_KEY_META_RIGHT,
            0x14 => c.GHOSTTY_KEY_CAPS_LOCK,
            0x90 => c.GHOSTTY_KEY_NUM_LOCK,
            else => null,
        };
    }

    fn modifierParameter(mods: Mods) u8 {
        var value: u8 = 1;
        if (mods.shift) value += 1;
        if (mods.alt) value += 2;
        if (mods.ctrl) value += 4;
        if (mods.super) value += 8;
        return value;
    }

    pub fn encode(self: Keyboard, terminal: Terminal, vk: u32, mods: Mods, action: Action, buf: []u8) !?[]const u8 {
        // Legacy kf13..kf24 alias Shift+F1..F12. Kitty distinguishes them
        // and uses a different form for F3 to avoid cursor report ambiguity.
        const param = modifierParameter(mods);
        const alias = vk >= 0x7c and vk <= 0x87 and param == 1;
        const modified_function = vk >= 0x70 and vk <= 0x7b and param != 1;
        // libghostty drops Super on legacy navigation keys.
        const super_nav = mods.super and ((vk >= 0x21 and vk <= 0x28) or vk == 0x2d or vk == 0x2e);
        if ((alias or modified_function or super_nav) and !kittyEnabled(terminal)) {
            if (action == .release) return "";
            const k = if (alias) vk - 12 else vk;
            const modifier = if (alias) 2 else param;
            const suffix: u8 = switch (k) {
                0x23...0x28 => "FHDACB"[k - 0x23],
                0x70...0x73 => "PQRS"[k - 0x70],
                else => '~',
            };
            const numbers = [_]u8{ 15, 17, 18, 19, 20, 21, 23, 24 };
            const number: u8 = switch (k) {
                0x21, 0x22 => @intCast(k - 0x21 + 5),
                0x2d, 0x2e => @intCast(k - 0x2d + 2),
                0x74...0x7b => numbers[k - 0x74],
                else => 1,
            };
            return std.fmt.bufPrint(buf, "\x1b[{d};{d}{c}", .{ number, modifier, suffix }) catch return error.KeyEncodingFailed;
        }
        if (modifierKey(vk)) |code| {
            if (kittyFlags(terminal) & c.GHOSTTY_KITTY_KEY_REPORT_ALL == 0) return null;
            return try self.encodeEvent(terminal, code, mods, action, buf);
        }
        // Leave system keys to DefWindowProc outside the Kitty protocol.
        // libghostty-vt 1.0.1 omits some functional keys (e.g. ContextMenu).
        const system_key: ?u16 = switch (vk) {
            0x13 => 57362,
            0x2c => 57361,
            0x5d => 57363,
            0x91 => 57359,
            0xad => 57440,
            0xae => 57438,
            0xaf => 57439,
            0xb0 => 57435,
            0xb1 => 57436,
            0xb2 => 57432,
            0xb3 => 57430,
            else => null,
        };
        if (system_key) |code| {
            const flags = kittyFlags(terminal);
            if (flags == 0) return null;
            const events = flags & c.GHOSTTY_KITTY_KEY_REPORT_EVENTS != 0;
            if (action != .release and flags & (c.GHOSTTY_KITTY_KEY_DISAMBIGUATE | c.GHOSTTY_KITTY_KEY_REPORT_ALL) == 0) return null;
            if (!events and action == .release) return "";
            const suffix: []const u8 = if (!events) "" else switch (action) {
                .press => "",
                .repeat => ":2",
                .release => ":3",
            };
            var modifier = modifierParameter(mods);
            if (mods.caps_lock) modifier += 64;
            if (mods.num_lock) modifier += 128;
            if (modifier == 1 and suffix.len == 0)
                return std.fmt.bufPrint(buf, "\x1b[{d}u", .{code}) catch return error.KeyEncodingFailed;
            return std.fmt.bufPrint(buf, "\x1b[{d};{d}{s}u", .{ code, modifier, suffix }) catch return error.KeyEncodingFailed;
        }
        const numeric = vk >= 0x60 and vk <= 0x6f;
        var kitty: u8 = 0;
        if (numeric or mods.keypad) {
            if (c.ghostty_terminal_get(terminal.handle, c.GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &kitty) != c.GHOSTTY_SUCCESS) return error.ModeUnavailable;
            // TranslateMessage owns printable keypad keys, including the
            // locale-specific decimal separator. Lock bits are not modifiers.
            if (numeric and kitty != 0 and kitty & c.GHOSTTY_KITTY_KEY_REPORT_ALL == 0 and param == 1 and action != .release)
                return null;
            const modifier = modifierParameter(mods);
            if (kitty == 0 and vk == 0x0c) {
                if (action == .release) return buf[0..0];
                if (modifier != 1) return std.fmt.bufPrint(buf, "\x1b[1;{d}E", .{modifier}) catch return error.KeyEncodingFailed;
                return if (try terminal.privateMode(1)) "\x1bOE" else "\x1b[E";
            }
            // libghostty-vt 1.0.1 emits ordinary digits in DECKPAM. Use
            // SS3 only for legacy keypad input, leaving navigation alone.
            if (kitty == 0 and (numeric or vk == 13) and try terminal.privateMode(66) and !(mods.num_lock and try terminal.privateMode(1035))) {
                if (action == .release) return buf[0..0];
                const suffix: u8 = if (numeric) "pqrstuvwxyjklmno"[vk - 0x60] else 'M';
                if (modifier == 1) return std.fmt.bufPrint(buf, "\x1bO{c}", .{suffix}) catch return error.KeyEncodingFailed;
                return std.fmt.bufPrint(buf, "\x1bO{d}{c}", .{ modifier, suffix }) catch return error.KeyEncodingFailed;
            }
        }
        // Keep legacy control keys distinct even when the encoder drops
        // Super. Application keypad Enter and Kitty have their own formats.
        if (param != 1 and (vk == 8 or vk == 9 or vk == 13 or vk == 27) and !kittyEnabled(terminal)) {
            if (action == .release) return "";
            const level_two = terminal.output.observer.modify_other_keys;
            if (vk == 8 and (!level_two or param == 5)) {
                if (mods.ctrl) return if (mods.alt) "\x1b\x08" else "\x08";
                return if (mods.alt) "\x1b\x7f" else "\x7f";
            }
            if (vk == 9 and param == 2 and !level_two) return "\x1b[Z";
            if (param == 3 and (!level_two or vk == 27)) return switch (vk) {
                9 => "\x1b\t",
                13 => "\x1b\r",
                else => "\x1b\x1b",
            };
            const symbol = if (vk == 8 and !mods.ctrl) 127 else vk;
            return std.fmt.bufPrint(buf, "\x1b[27;{d};{d}~", .{ param, symbol }) catch return error.KeyEncodingFailed;
        }
        const code: c.GhosttyKey = if (kitty != 0) switch (vk) {
            0x60...0x69 => @as(u32, c.GHOSTTY_KEY_NUMPAD_0) + (vk - 0x60),
            0x6a => c.GHOSTTY_KEY_NUMPAD_MULTIPLY,
            0x6b => c.GHOSTTY_KEY_NUMPAD_ADD,
            0x6c => c.GHOSTTY_KEY_NUMPAD_SEPARATOR,
            0x6d => c.GHOSTTY_KEY_NUMPAD_SUBTRACT,
            0x6e => c.GHOSTTY_KEY_NUMPAD_DECIMAL,
            0x6f => c.GHOSTTY_KEY_NUMPAD_DIVIDE,
            0x0d => c.GHOSTTY_KEY_NUMPAD_ENTER,
            0x0c => c.GHOSTTY_KEY_NUMPAD_BEGIN,
            0x21 => c.GHOSTTY_KEY_NUMPAD_PAGE_UP,
            0x22 => c.GHOSTTY_KEY_NUMPAD_PAGE_DOWN,
            0x23 => c.GHOSTTY_KEY_NUMPAD_END,
            0x24 => c.GHOSTTY_KEY_NUMPAD_HOME,
            0x25 => c.GHOSTTY_KEY_NUMPAD_LEFT,
            0x26 => c.GHOSTTY_KEY_NUMPAD_UP,
            0x27 => c.GHOSTTY_KEY_NUMPAD_RIGHT,
            0x28 => c.GHOSTTY_KEY_NUMPAD_DOWN,
            0x2d => c.GHOSTTY_KEY_NUMPAD_INSERT,
            0x2e => c.GHOSTTY_KEY_NUMPAD_DELETE,
            else => return null,
        } else key(vk) orelse return null;
        return try self.encodeEvent(terminal, code, mods, action, buf);
    }

    pub fn keypadAssociatedText(terminal: Terminal, vk: u32, mods: Mods, action: Action) bool {
        if (vk < 0x60 or vk > 0x6f or action == .release or modifierParameter(mods) != 1) return false;
        const required = c.GHOSTTY_KITTY_KEY_REPORT_ALL | c.GHOSTTY_KITTY_KEY_REPORT_ASSOCIATED;
        return kittyFlags(terminal) & required == required;
    }

    pub fn encodeKeypadText(self: Keyboard, terminal: Terminal, vk: u32, mods: Mods, action: Action, text: []const u8, buf: []u8) !?[]const u8 {
        if (c.ghostty_key_event_set_utf8(self.event, .{ .ptr = text.ptr, .len = text.len }) != c.GHOSTTY_SUCCESS)
            return error.KeyEncodingFailed;
        defer _ = c.ghostty_key_event_set_utf8(self.event, .{ .ptr = null, .len = 0 });
        return self.encode(terminal, vk, mods, action, buf);
    }

    pub fn printable(vk: u32) ?c.GhosttyKey {
        return switch (vk) {
            'A'...'Z' => @as(u32, c.GHOSTTY_KEY_A) + (vk - 'A'),
            '0'...'9' => @as(u32, c.GHOSTTY_KEY_DIGIT_0) + (vk - '0'),
            ' ' => c.GHOSTTY_KEY_SPACE,
            0xba => c.GHOSTTY_KEY_SEMICOLON,
            0xbb => c.GHOSTTY_KEY_EQUAL,
            0xbc => c.GHOSTTY_KEY_COMMA,
            0xbd => c.GHOSTTY_KEY_MINUS,
            0xbe => c.GHOSTTY_KEY_PERIOD,
            0xbf => c.GHOSTTY_KEY_SLASH,
            0xc0 => c.GHOSTTY_KEY_BACKQUOTE,
            0xdb => c.GHOSTTY_KEY_BRACKET_LEFT,
            0xdc => c.GHOSTTY_KEY_BACKSLASH,
            0xdd => c.GHOSTTY_KEY_BRACKET_RIGHT,
            0xde => c.GHOSTTY_KEY_QUOTE,
            0xe2 => c.GHOSTTY_KEY_INTL_BACKSLASH,
            else => null,
        };
    }

    fn kittyFlags(terminal: Terminal) u8 {
        var flags: u8 = 0;
        if (c.ghostty_terminal_get(terminal.handle, c.GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &flags) != c.GHOSTTY_SUCCESS) return 0;
        return flags;
    }

    pub fn kittyEnabled(terminal: Terminal) bool {
        return kittyFlags(terminal) != 0;
    }

    pub fn encodePrintable(terminal: Terminal, mods: Mods) bool {
        return kittyEnabled(terminal) or (terminal.output.observer.modify_other_keys and (mods.ctrl or mods.alt or mods.shift or mods.super));
    }

    pub fn encodeText(self: Keyboard, terminal: Terminal, code: c.GhosttyKey, mods: Mods, action: Action, base: u21, text: []const u8, buf: []u8) ![]const u8 {
        if (terminal.output.observer.modify_other_keys and !kittyEnabled(terminal)) {
            if (action == .release) return "";
            if (text.len == 0 or text.len > 4) return error.KeyEncodingFailed;
            const length = std.unicode.utf8ByteSequenceLength(text[0]) catch return error.KeyEncodingFailed;
            if (length != text.len) return error.KeyEncodingFailed;
            const symbol = std.unicode.utf8Decode(text) catch return error.KeyEncodingFailed;
            // Shift alone encodes Latin letters, while shifted punctuation
            // and non-Latin text retain their layout translation.
            const letter = base >= 'a' and base <= 'z' and (symbol == base or symbol == base - 32);
            if (mods.ctrl or mods.alt or mods.super or (mods.shift and letter)) {
                const modifier: u8 = 1 + @as(u8, @intFromBool(mods.shift)) + 2 * @as(u8, @intFromBool(mods.alt)) +
                    4 * @as(u8, @intFromBool(mods.ctrl)) + 8 * @as(u8, @intFromBool(mods.super));
                return std.fmt.bufPrint(buf, "\x1b[27;{d};{d}~", .{ modifier, symbol }) catch error.KeyEncodingFailed;
            }
            if (text.len > buf.len) return error.KeyEncodingFailed;
            @memcpy(buf[0..text.len], text);
            return buf[0..text.len];
        }
        // The event borrows the layout translation until explicitly cleared.
        defer {
            _ = c.ghostty_key_event_set_utf8(self.event, .{ .ptr = null, .len = 0 });
            _ = c.ghostty_key_event_set_unshifted_codepoint(self.event, 0);
            _ = c.ghostty_key_event_set_consumed_mods(self.event, 0);
        }
        if (c.ghostty_key_event_set_utf8(self.event, .{ .ptr = text.ptr, .len = text.len }) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_event_set_unshifted_codepoint(self.event, base) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_event_set_consumed_mods(self.event, if (mods.shift) c.GHOSTTY_MODS_SHIFT else 0) != c.GHOSTTY_SUCCESS)
            return error.KeyEncodingFailed;
        return self.encodeEvent(terminal, code, mods, action, buf);
    }

    fn encodeEvent(self: Keyboard, terminal: Terminal, code: c.GhosttyKey, mods: Mods, action: Action, buf: []u8) ![]const u8 {
        var flags: c.GhosttyMods = 0;
        if (mods.shift) flags |= c.GHOSTTY_MODS_SHIFT;
        if (mods.ctrl) flags |= c.GHOSTTY_MODS_CTRL;
        if (mods.alt) flags |= c.GHOSTTY_MODS_ALT;
        if ((mods.super or mods.caps_lock or mods.num_lock) and kittyEnabled(terminal)) {
            if (mods.super) flags |= c.GHOSTTY_MODS_SUPER;
            if (mods.caps_lock) flags |= c.GHOSTTY_MODS_CAPS_LOCK;
            if (mods.num_lock) flags |= c.GHOSTTY_MODS_NUM_LOCK;
        }
        const kind: c.GhosttyKeyAction = switch (action) {
            .press => c.GHOSTTY_KEY_ACTION_PRESS,
            .repeat => c.GHOSTTY_KEY_ACTION_REPEAT,
            .release => c.GHOSTTY_KEY_ACTION_RELEASE,
        };
        var len: usize = 0;
        if (c.ghostty_key_encoder_set_from_terminal(self.encoder, terminal.handle) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_encoder_set(self.encoder, c.GHOSTTY_KEY_ENCODER_OPT_MODIFY_OTHER_KEYS_STATE_2, &terminal.output.observer.modify_other_keys) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_event_set_action(self.event, kind) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_event_set_key(self.event, code) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_event_set_mods(self.event, flags) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_encoder_encode(self.encoder, self.event, buf.ptr, buf.len, &len) != c.GHOSTTY_SUCCESS)
            return error.KeyEncodingFailed;
        return buf[0..len];
    }
};

test "Kitty disambiguation leaves unmodified keypad text to Windows" {
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [64]u8 = undefined;
    term.write("\x1b[>1u");
    for (0x60..0x70) |vk| {
        try std.testing.expect(try keyboard.encode(term, @intCast(vk), .{ .num_lock = true }, .press, &buf) == null);
    }
    term.write("\x1b[>27u");
    const mods = Keyboard.Mods{ .num_lock = true };
    try std.testing.expect(Keyboard.keypadAssociatedText(term, 0x6e, mods, .repeat));
    try std.testing.expect(!Keyboard.keypadAssociatedText(term, 0x6e, mods, .release));
    try std.testing.expect(!Keyboard.keypadAssociatedText(term, 0x6e, .{ .ctrl = true }, .press));
    try std.testing.expectEqualStrings("\x1b[57409;129;44u", (try keyboard.encodeKeypadText(term, 0x6e, mods, .press, ",", &buf)).?);
    try std.testing.expectEqualStrings("\x1b[57409;129:2;46u", (try keyboard.encodeKeypadText(term, 0x6e, mods, .repeat, ".", &buf)).?);
    try std.testing.expectEqualStrings("\x1b[57409;129:3u", (try keyboard.encode(term, 0x6e, mods, .release, &buf)).?);
}

test "Kitty report-all keypad identities, locks and release events" {
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [64]u8 = undefined;
    term.write("\x1b=\x1b[?1035h\x1b[>11u");
    const keys = [_]u8{ 0x60, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x6b, 0x6c, 0x6d, 0x6e, 0x6f, 13, 37, 39, 38, 40, 33, 34, 36, 35, 45, 46 };
    const ids = [_]u16{ 57399, 57400, 57401, 57402, 57403, 57404, 57405, 57406, 57407, 57408, 57411, 57413, 57416, 57412, 57409, 57410, 57414, 57417, 57418, 57419, 57420, 57421, 57422, 57423, 57424, 57425, 57426 };
    for (keys, ids) |vk, id| {
        var expected: [32]u8 = undefined;
        const mods = Keyboard.Mods{ .keypad = vk < 0x60, .num_lock = true };
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "\x1b[{d};129u", .{id}), (try keyboard.encode(term, vk, mods, .press, &buf)).?);
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "\x1b[{d};129:3u", .{id}), (try keyboard.encode(term, vk, mods, .release, &buf)).?);
    }
}

test "Super survives legacy navigation in normal and application cursor modes" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [128]u8 = undefined;
    for ([_][]const u8{ "\x1b[?1l", "\x1b[?1h" }) |mode| {
        term.write(mode);
        const expected = [_][]const u8{ "5;9~", "6;9~", "1;9F", "1;9H", "1;9D", "1;9A", "1;9C", "1;9B", "2;9~", "3;9~" };
        for ([_]u32{ 33, 34, 35, 36, 37, 38, 39, 40, 45, 46 }, expected) |vk, suffix| {
            const seq = (try keyboard.encode(term, vk, .{ .super = true }, .press, &buf)).?;
            try std.testing.expect(std.mem.startsWith(u8, seq, "\x1b["));
            try std.testing.expectEqualStrings(suffix, seq[2..]);
        }
    }
}

test "F13 through F24 use shifted legacy functions and distinct Kitty codes" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [128]u8 = undefined;
    const legacy = [_][]const u8{
        "\x1b[1;2P",  "\x1b[1;2Q",  "\x1b[1;2R",  "\x1b[1;2S",
        "\x1b[15;2~", "\x1b[17;2~", "\x1b[18;2~", "\x1b[19;2~",
        "\x1b[20;2~", "\x1b[21;2~", "\x1b[23;2~", "\x1b[24;2~",
    };
    for (legacy, 0x7c..) |expected, i| {
        const vk: u32 = @intCast(i);
        try std.testing.expectEqualStrings(expected, (try keyboard.encode(term, vk - 12, .{ .shift = true }, .press, &buf)).?);
        try std.testing.expectEqualStrings(expected, (try keyboard.encode(term, vk, .{}, .press, &buf)).?);
        try std.testing.expectEqualStrings(expected, (try keyboard.encode(term, vk, .{}, .repeat, &buf)).?);
        try std.testing.expectEqualStrings("", (try keyboard.encode(term, vk, .{}, .release, &buf)).?);
    }
    try std.testing.expectEqualStrings("\x1b[1;16R", (try keyboard.encode(term, 0x72, .{ .ctrl = true, .alt = true, .shift = true, .super = true }, .press, &buf)).?);
    term.write("\x1b[>3u");
    for (0..12) |n| {
        const vk: u32 = @intCast(0x7c + n);
        var expect: [64]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expect, "\x1b[{d}u", .{57376 + n}), (try keyboard.encode(term, vk, .{}, .press, &buf)).?);
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expect, "\x1b[{d};5:3u", .{57376 + n}), (try keyboard.encode(term, vk, .{ .ctrl = true }, .release, &buf)).?);
    }
}

test "Kitty report-all distinguishes modifier sides and tracks locks" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [128]u8 = undefined;
    const left = Keyboard.sidedKey(0x10, 0x2a, false);
    const right = Keyboard.sidedKey(0x10, 0x36, false);
    try std.testing.expect(try keyboard.encode(term, left, .{ .shift = true }, .press, &buf) == null);
    term.write("\x1b[>3u");
    try std.testing.expect(try keyboard.encode(term, right, .{}, .release, &buf) == null);
    term.write("\x1b[>11u");
    try std.testing.expectEqualStrings("\x1b[57441;2u", (try keyboard.encode(term, left, .{ .shift = true }, .press, &buf)).?);
    try std.testing.expectEqualStrings("\x1b[57447;1:3u", (try keyboard.encode(term, right, .{}, .release, &buf)).?);
    try std.testing.expectEqualStrings("\x1b[57448;5u", (try keyboard.encode(term, Keyboard.sidedKey(0x11, 0x1d, true), .{ .ctrl = true }, .press, &buf)).?);
    try std.testing.expectEqualStrings("\x1b[97;193u", try keyboard.encodeText(term, Keyboard.printable('A').?, .{ .caps_lock = true, .num_lock = true }, .press, 'a', "A", &buf));
}

test "Kitty system keys report press repeat release and restore Windows handling" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [128]u8 = undefined;
    for ([_]u8{ 0x13, 0x2c, 0x5d, 0xad, 0xae, 0xaf, 0xb0, 0xb1, 0xb2, 0xb3 }, [_]u16{ 57362, 57361, 57363, 57440, 57438, 57439, 57435, 57436, 57432, 57430 }) |vk, id| {
        try std.testing.expect(try keyboard.encode(term, vk, .{}, .press, &buf) == null);
        term.write("\x1b[>11u");
        inline for (.{ Keyboard.Action.press, Keyboard.Action.repeat, Keyboard.Action.release }, .{ "", ":2", ":3" }) |action, suffix| {
            var expected: [32]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "\x1b[{d};5" ++ suffix ++ "u", .{id}), (try keyboard.encode(term, vk, .{ .ctrl = true }, action, &buf)).?);
        }
        term.write("\x1b[<u");
        try std.testing.expect(try keyboard.encode(term, vk, .{}, .release, &buf) == null);
    }
    term.write("\x1b[>1u");
    try std.testing.expectEqualStrings("\x1b[57359u", (try keyboard.encode(term, 0x91, .{}, .press, &buf)).?);
    try std.testing.expect(try keyboard.encode(term, 0x90, .{}, .press, &buf) == null);
    try std.testing.expect(try keyboard.encode(term, 0x14, .{}, .press, &buf) == null);
    try std.testing.expectEqualStrings("\x1b[57363u", (try keyboard.encode(term, 0x5d, .{}, .repeat, &buf)).?);
    try std.testing.expectEqualStrings("", (try keyboard.encode(term, 0x5d, .{}, .release, &buf)).?);
    try std.testing.expectError(error.KeyEncodingFailed, keyboard.encode(term, 0x5d, .{}, .press, buf[0..2]));
    try std.testing.expectEqualStrings("\x1b[57430;204u", (try keyboard.encode(term, 0xb3, .{ .alt = true, .shift = true, .super = true, .caps_lock = true, .num_lock = true }, .press, &buf)).?);
    term.write("\x1b[>2u");
    try std.testing.expect(try keyboard.encode(term, 0x91, .{}, .press, &buf) == null);
    try std.testing.expectEqualStrings("\x1b[57359;1:3u", (try keyboard.encode(term, 0x91, .{}, .release, &buf)).?);
}

test "Kitty associated text excludes shortcuts and releases but preserves shifted alternates" {
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [128]u8 = undefined;
    const a = Keyboard.printable('A').?;
    term.write("\x1b[>31u");
    try std.testing.expectEqualStrings("\x1b[97;5u", try keyboard.encodeText(term, a, .{ .ctrl = true }, .press, 'a', "a", &buf));
    try std.testing.expectEqualStrings("\x1b[97:65;6:2u", try keyboard.encodeText(term, a, .{ .ctrl = true, .shift = true }, .repeat, 'a', "A", &buf));
    try std.testing.expectEqualStrings("\x1b[97:65;2;65u", try keyboard.encodeText(term, a, .{ .shift = true }, .press, 'a', "A", &buf));
    try std.testing.expectEqualStrings("\x1b[97:65;2:3u", try keyboard.encodeText(term, a, .{ .shift = true }, .release, 'a', "A", &buf));
    try std.testing.expectEqualStrings("\x1b[97;;97u", try keyboard.encodeText(term, a, .{}, .press, 'a', "a", &buf));
}

test "Kitty alternate keys distinguish active and base layouts" {
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [128]u8 = undefined;
    const a = Keyboard.printable('A').?;
    term.write("\x1b[>31u");
    try std.testing.expectEqualStrings("\x1b[1092::97;;1092u", try keyboard.encodeText(term, a, .{}, .press, 'ф', "ф", &buf));
    try std.testing.expectEqualStrings("\x1b[1092:1060:97;2;1060u", try keyboard.encodeText(term, a, .{ .shift = true }, .press, 'ф', "Ф", &buf));
    try std.testing.expectEqualStrings("\x1b[128578::97;;128578u", try keyboard.encodeText(term, a, .{}, .press, '🙂', "🙂", &buf));
}

test "Kitty printable events and reset before navigation" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [128]u8 = undefined;
    const a = Keyboard.printable('A').?;
    try std.testing.expect(!Keyboard.kittyEnabled(term));
    term.write("\x1b[>3u");
    try std.testing.expect(Keyboard.kittyEnabled(term));
    inline for (.{ Keyboard.Action.press, Keyboard.Action.repeat, Keyboard.Action.release }, .{ "\x1b[97;5u", "\x1b[97;5:2u", "\x1b[97;5:3u" }) |action, expected|
        try std.testing.expectEqualStrings(expected, try keyboard.encodeText(term, a, .{ .ctrl = true }, action, 'a', "a", &buf));
    term.write("\x1b[>11u");
    try std.testing.expectEqualStrings("\x1b[97u", try keyboard.encodeText(term, a, .{}, .press, 'a', "a", &buf));
    term.write("\x1b[<2u");
    try std.testing.expectEqualStrings("\x1b[A", (try keyboard.encode(term, 0x26, .{}, .press, &buf)).?);
}

test "keyboard follows cursor mode and modifiers without intercepting text" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [128]u8 = undefined;
    try std.testing.expect(try keyboard.encode(term, 'A', .{}, .press, &buf) == null);
    try std.testing.expect(try keyboard.encode(term, 0x62, .{}, .press, &buf) == null);
    term.write("\x1b=");
    try std.testing.expectEqualStrings("\x1bOr", (try keyboard.encode(term, 0x62, .{}, .press, &buf)).?);
    try std.testing.expectEqualStrings("\x1bO8o", (try keyboard.encode(term, 0x6f, .{ .ctrl = true, .alt = true, .shift = true }, .repeat, &buf)).?);
    try std.testing.expectEqualStrings("", (try keyboard.encode(term, 0x6f, .{}, .release, &buf)).?);
    try std.testing.expectEqualStrings("\x1b[B", (try keyboard.encode(term, 0x28, .{ .keypad = true }, .press, &buf)).?);
    term.write("\x1b[?1035h");
    try std.testing.expect(try keyboard.encode(term, 0x62, .{ .num_lock = true }, .press, &buf) == null);
    term.write("\x1b[?1035l");
    try std.testing.expectEqualStrings("\x1bOM", (try keyboard.encode(term, 13, .{ .keypad = true }, .press, &buf)).?);
    try std.testing.expectEqualStrings("\r", (try keyboard.encode(term, 13, .{}, .press, &buf)).?);
    term.write("\x1b>");
    try std.testing.expectEqualStrings("\x1b[A", (try keyboard.encode(term, 0x26, .{}, .press, &buf)).?);
    try std.testing.expectEqualStrings("\x1b[E", (try keyboard.encode(term, 12, .{ .keypad = true }, .press, &buf)).?);
    try std.testing.expectEqualStrings("\x1b[1;5E", (try keyboard.encode(term, 12, .{ .keypad = true, .ctrl = true }, .press, &buf)).?);
    term.write("\x1b[?1h");
    try std.testing.expectEqualStrings("\x1bOE", (try keyboard.encode(term, 12, .{ .keypad = true }, .press, &buf)).?);
    try std.testing.expectEqualStrings("\x1bOA", (try keyboard.encode(term, 0x26, .{}, .repeat, &buf)).?);
    try std.testing.expectEqualStrings("\x1b[1;5D", (try keyboard.encode(term, 0x25, .{ .ctrl = true }, .press, &buf)).?);
    try std.testing.expectEqualStrings("\x1b[Z", (try keyboard.encode(term, 9, .{ .shift = true }, .press, &buf)).?);
    try std.testing.expectEqualStrings("\x1bOP", (try keyboard.encode(term, 0x70, .{}, .press, &buf)).?);
    try std.testing.expectEqualStrings("\x1b[24~", (try keyboard.encode(term, 0x7b, .{}, .press, &buf)).?);
    try std.testing.expectEqualStrings("", (try keyboard.encode(term, 0x7b, .{}, .release, &buf)).?);
    try std.testing.expectError(error.KeyEncodingFailed, keyboard.encode(term, 0x7b, .{}, .press, buf[0..1]));
}

pub const Terminal = struct {
    pub const Sixel = @import("sixel.zig");
    test {
        _ = Sixel;
    }
    output: *Output,
    handle: c.GhosttyTerminal,

    pub fn init(cols: u16, rows: u16) !Terminal {
        if (cols == 0 or rows == 0) return error.InvalidGeometry;
        var handle: c.GhosttyTerminal = null;
        if (c.ghostty_terminal_new(null, &handle, cols, rows) != c.GHOSTTY_SUCCESS)
            return error.TerminalInitFailed;
        errdefer c.ghostty_terminal_free(handle);
        const output = try Output.alloc.create(Output);
        errdefer Output.alloc.destroy(output);
        output.* = .{ .geometry = .{ .rows = rows, .columns = cols } };
        const clusters = c.GhosttyTerminalModeConfig{ .mode = c.GHOSTTY_MODE_GRAPHEME_CLUSTER, .value = true };
        const reverse_wrap = c.GhosttyTerminalModeConfig{ .mode = c.GHOSTTY_MODE_REVERSE_WRAP, .value = true };
        // ConPTY addresses rows from the old screen top when the grid grows.
        const pull_scrollback = false;
        if (c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_USERDATA, output) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_RESIZE_PULL_SCROLLBACK, &pull_scrollback) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &clusters) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &reverse_wrap) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, @ptrCast(&Output.titleChanged)) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_RENDER_HOLD, @ptrCast(&Output.renderHold)) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_BELL, @ptrCast(&Output.bell)) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_SIZE, @ptrCast(&Output.size)) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(&Output.reply)) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_XTVERSION, @ptrCast(&Output.version)) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, @ptrCast(&Output.clipWrite)) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ, @ptrCast(&Output.clipRead)) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_RESET, @ptrCast(&Output.reset)) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, @ptrCast(&Output.event)) != c.GHOSTTY_SUCCESS)
            return error.TerminalInitFailed;
        return .{ .handle = handle, .output = output };
    }

    // Apply only at startup. Reducing either limit can discard existing pages.
    pub fn configureHistory(self: Terminal, lines: u32) !void {
        self.output.revision +%= 1;
        const limit: usize = lines;
        const bytes: usize = if (lines == 0) 0 else std.math.maxInt(usize);
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &limit) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes) != c.GHOSTTY_SUCCESS)
            return error.TerminalInitFailed;
    }

    pub fn deinit(self: *Terminal) void {
        self.output.clear();
        Output.alloc.destroy(self.output);
        c.ghostty_terminal_free(self.handle);
        self.* = undefined;
    }

    pub fn setCursorDefaults(self: Terminal, style: grid.CursorStyle, blink: bool) !void {
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &style) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &blink) != c.GHOSTTY_SUCCESS)
            return error.CursorUpdateFailed;
        self.output.hollow_block = style == .hollow;
    }

    pub fn defaultPalette(self: Terminal) ![256]grid.Rgb {
        var palette: [256]grid.Rgb = undefined;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, &palette) != c.GHOSTTY_SUCCESS)
            return error.PaletteUnavailable;
        return palette;
    }

    pub fn setSelectionDefaults(self: Terminal, fg: grid.Rgb, bg: grid.Rgb) void {
        self.output.osc_colors.defaults = .{ bg, fg };
    }

    pub fn beginFrame(self: Terminal, view: *grid.Grid) !void {
        view.snapshot(self.output.compositions);
        view.marker = if (self.output.padding) |p| p.bytes else null;
        const colors = &self.output.osc_colors;
        view.background_alpha = colors.background_alpha;
        view.selection_bg = colors.current(0);
        view.selection_fg = colors.current(1);
        try view.begin(self.handle);
        view.dec_cursor_blink = self.output.observer.cursor_blink;
        view.hollow_block = self.output.hollow_block;
    }

    pub fn setTerminfoName(self: Terminal, name: []const u8) !void {
        if (name.len > 128) return error.InvalidTerminfoName;
        const value = c.GhosttyString{ .ptr = name.ptr, .len = name.len };
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_TERMINFO_NAME, &value) != c.GHOSTTY_SUCCESS)
            return error.InvalidTerminfoName;
        const caps = &self.output.capabilities;
        caps.name_len = name.len;
        @memcpy(caps.name[0..name.len], name);
    }

    pub fn setCursorColor(self: Terminal, color: ?grid.Rgb) !void {
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, if (color) |*rgb| rgb else null) != c.GHOSTTY_SUCCESS)
            return error.ColorUpdateFailed;
    }

    pub fn setColors(self: Terminal, palette: *const [256]grid.Rgb, fg: ?grid.Rgb, bg: ?grid.Rgb) !void {
        // Clearing a default leaves the previous RGB in an existing render
        // state. Restore the fresh grid's colors explicitly on theme changes.
        const foreground = fg orelse grid.Rgb{ .r = 255, .g = 255, .b = 255 };
        const background = bg orelse grid.Rgb{};
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, palette) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background) != c.GHOSTTY_SUCCESS)
            return error.ColorUpdateFailed;
    }

    // Observe bell and bitmap side effects. Ghostty owns VT parsing, including
    // the ground-state check that prevents commands inside strings firing here.
    const Observer = struct {
        enabled: bool = true,
        saved: bool = false,
        phase: enum { idle, escape, escape_tail, csi_tail, csi, params, query, erase, palette, rectangle, protection, soft_reset } = .idle,
        protected: bool = false,
        rect: [16]u16 = @splat(0),
        rect_len: usize = 0,
        window_code: u16 = 0,
        number: u32 = 0,
        matched: bool = false,
        visibility: bool = false,
        focus_report: bool = false,
        mouse_modes: MouseModes = .{},
        modify_other_keys: bool = false,
        meta_high_bit: bool = true,
        meta_escape: bool = true,
        saved_meta_high_bit: bool = false,
        saved_meta_escape: bool = false,
        ime: bool = true,
        saved_ime: bool = false,
        cursor_blink: bool = false,
        saved_cursor_blink: bool = false,
        greater: bool = false,
        has_digits: bool = false,
        screen_mode: bool = false,
        saved_alternate: bool = false,
        params: [32]u32 = undefined,
        param_count: usize = 0,
        cursor_slot: bool = false,
        seen_modes: [mode_codes.len]bool = @splat(false),
        graphics: [4]u16 = @splat(0),
        index: usize = 0,
        const mode_codes = [_]u32{ 80, 1070, 8452, 1034, 1036, 737769, 12 };

        fn hasPrivateParam(self: *const Observer, id: u32) bool {
            return self.number == id or std.mem.indexOfScalar(u32, self.params[0..self.param_count], id) != null;
        }

        fn step(self: *Observer, byte: u8) bool {
            if (byte == 0x1b) {
                self.phase = .escape;
                return false;
            }
            if (std.ascii.isControl(byte) and byte != 0x18 and byte != 0x1a) return false;
            const phase = self.phase;
            self.phase = .idle;
            // Even unobserved sequences can be interrupted by ESC. Keep
            // tracking until a final byte, without interpreting their tails.
            defer if (self.phase == .idle and byte >= 0x20) {
                switch (phase) {
                    .idle => {},
                    .escape, .escape_tail => if (byte < 0x30) {
                        self.phase = .escape_tail;
                    },
                    else => if (byte < 0x40) {
                        self.phase = .csi_tail;
                    },
                }
            };
            switch (phase) {
                .idle, .escape_tail, .csi_tail => {},
                .escape => if (byte == '[') {
                    self.phase = .csi;
                    self.number = 0;
                    self.rect_len = 0;
                } else if (byte == 'c' or byte == 'H') return true,
                .soft_reset => return byte == 'p',
                .csi => if (byte == '!') {
                    self.phase = .soft_reset;
                } else if (byte == '?' or byte == '>') {
                    self.greater = byte == '>';
                    self.has_digits = false;
                    self.phase = .params;
                    self.number = 0;
                    self.matched = false;
                    self.visibility = false;
                    self.focus_report = false;
                    self.mouse_modes = .{};
                    self.screen_mode = false;
                    self.param_count = 0;
                    self.cursor_slot = false;
                    self.seen_modes = @splat(false);
                    self.graphics = @splat(0);
                    self.index = 0;
                } else return self.eraseParam(byte),
                .erase => return self.eraseParam(byte),
                .protection => if (byte == 'q' and self.number <= 2) {
                    self.protected = self.number == 1;
                },
                .rectangle => return switch (byte) {
                    'v' => self.rect_len <= 8,
                    'x' => self.rect_len <= 5,
                    'z' => self.rect_len <= 4,
                    'r', 't' => self.rect_len > 4,
                    else => false,
                },
                .palette => return byte == 'P' or byte == 'Q' or byte == 'R',
                .params => switch (byte) {
                    'W' => return !self.greater and self.index == 0 and self.number == 5,
                    'm' => return if (self.greater) self.index <= 1 else self.index == 0,
                    '0'...'9' => {
                        self.has_digits = true;
                        self.number = self.number *| 10 +| (byte - '0');
                        self.phase = .params;
                    },
                    ';' => {
                        if (self.param_count < self.params.len) {
                            self.params[self.param_count] = self.number;
                            self.param_count += 1;
                        }
                        if (self.index < self.graphics.len) {
                            self.graphics[self.index] = std.math.lossyCast(u16, self.number);
                            self.index += 1;
                        }
                        if (std.mem.indexOfScalar(u32, &mode_codes, self.number)) |idx| self.seen_modes[idx] = true;
                        self.matched = self.matched or self.number == 1042;
                        self.visibility = self.visibility or self.number == 2033;
                        self.focus_report = self.focus_report or self.number == 1004;
                        self.mouse_modes.note(self.number);
                        self.screen_mode = self.screen_mode or screenAlias(self.number);
                        self.cursor_slot = self.cursor_slot or self.number == 1048;
                        self.number = 0;
                        self.phase = .params;
                    },
                    'n' => return self.index == 0 and (if (self.greater) self.number == 4 else self.number == 996 or self.number == 998),
                    'S' => if (!self.greater and self.index < self.graphics.len) {
                        self.graphics[self.index] = std.math.lossyCast(u16, self.number);
                        return true;
                    },
                    '$' => if (!self.greater and (screenAlias(self.number) or self.number == 1001 or self.number == 1042 or self.number == 2027 or std.mem.indexOfScalar(u32, &mode_codes, self.number) != null)) {
                        self.phase = .query;
                    },
                    'h', 'l', 's', 'r' => {
                        if (self.greater) return false;
                        self.mouse_modes.note(self.number);
                        self.screen_mode = self.screen_mode or screenAlias(self.number);
                        if (self.hasPrivateParam(7)) return true;
                        if ((byte == 's' or byte == 'r') and (self.cursor_slot or self.number == 1048)) return true;
                        return self.mouse_modes.len != 0 or self.focus_report or self.number == 1004 or self.visibility or self.number == 2033 or std.mem.indexOfScalar(bool, &self.seen_modes, true) != null or std.mem.indexOfScalar(u32, &mode_codes, self.number) != null or self.matched or self.number == 1042 or self.screen_mode;
                    },
                    else => {},
                },
                .query => return byte == 'p',
            }
            return false;
        }

        fn eraseParam(self: *Observer, byte: u8) bool {
            if (byte == '"' and self.rect_len == 0) {
                self.phase = .protection;
                return false;
            }
            if (byte == ';' or byte == '$') {
                if (self.rect_len == self.rect.len) return false;
                self.rect[self.rect_len] = std.math.lossyCast(u16, self.number);
                self.rect_len += 1;
                self.number = 0;
                self.phase = if (byte == '$') .rectangle else .erase;
                return false;
            }
            if (byte == 't' and self.rect_len <= 1) {
                const code = if (self.rect_len == 0) self.number else self.rect[0];
                switch (code) {
                    11, 13, 14, 15, 19, 22, 23 => self.window_code = @intCast(code),
                    else => return false,
                }
                if (self.rect_len == 0) self.number = 0;
                return true;
            }
            if (std.ascii.isDigit(byte)) {
                self.number = self.number *| 10 +| (byte - '0');
                self.phase = .erase;
            } else if (self.rect_len != 0) return false else if (byte == '#') self.phase = .palette;
            return byte == 'J' or byte == 'K' or byte == 'X' or byte == 'g' or byte == 'I' or byte == 'Z' or byte == 'W' or byte == 'b';
        }
    };

    pub const Bitmap = struct {
        x: u32,
        y: i64,
        image: struct { width: usize, height: usize, drawn_height: usize, pixels: []const u32 },
        serial: u64 = 0,
        skipped: usize = 0,
        pitch: usize = 0,
        storage: ?*ImageStorage = null,

        pub fn stride(self: Bitmap) usize {
            return if (self.pitch != 0) self.pitch else self.image.width;
        }
    };

    // Snapshot storage is temporary. Content IDs survive address reuse and RIS.
    var image_serial = std.atomic.Value(u64).init(1);

    pub fn configureSixel(self: Terminal, enabled: bool, colors: [16]u32, bg: ?grid.Rgb) void {
        if (!enabled) self.output.graphics = .{} else if (!std.mem.eql(u32, &colors, &self.output.sixel_colors)) self.output.graphics.shared = null;
        self.output.sixel_enabled = enabled;
        self.output.sixel_colors = colors;
        self.output.sixel_bg = if (bg) |v| (@as(u32, v.r) << 16) | (@as(u32, v.g) << 8) | v.b else null;
        if (!enabled) {
            const packet = self.output.dcs.items;
            if (packet.len != 0 and packet[0] != '+' and packet[0] != '=') {
                self.output.collecting = false;
                self.output.dcs.clearAndFree(Output.alloc);
            }
            for (self.output.images.items) |item| item.deinit();
            self.output.images.clearAndFree(Output.alloc);
            self.output.pixel_count = 0;
        }
    }

    const ImageStorage = struct {
        refs: std.atomic.Value(usize) = .init(1),
        pixels: []u32,

        fn release(self: *ImageStorage) void {
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            Output.alloc.free(self.pixels);
            Output.alloc.destroy(self);
        }
    };

    // Acquire under the terminal lock. Release before resetting the frame
    // arena, even if the window or VT has already discarded its placements.
    pub fn acquireBitmaps(self: Terminal, arena: std.mem.Allocator, line_height: u16) ![]const Bitmap {
        const items = try self.bitmaps(arena, line_height);
        for (items) |item| _ = item.storage.?.refs.fetchAdd(1, .monotonic);
        return items;
    }

    pub fn releaseBitmaps(items: []const Bitmap) void {
        for (items) |item| item.storage.?.release();
    }

    fn bitmaps(self: Terminal, arena: std.mem.Allocator, line_height: u16) ![]const Bitmap {
        if (self.output.images.items.len == 0) return &.{};
        var bar: c.GhosttyTerminalScrollbar = undefined;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &bar) != c.GHOSTTY_SUCCESS) return &.{};
        var result: std.ArrayList(Bitmap) = .empty;
        const screen = try self.activeScreen();
        for (self.output.images.items) |item| {
            if (item.screen != screen) continue;
            var pos: c.GhosttyPointCoordinate = undefined;
            if (c.ghostty_tracked_grid_ref_point(item.anchor, c.GHOSTTY_POINT_TAG_SCREEN, &pos) != c.GHOSTTY_SUCCESS) continue;
            const row = @as(i64, pos.y) - @as(i64, @intCast(bar.offset));
            var image = item.image;
            if (row >= bar.len or row * line_height + @as(i64, @intCast(image.height)) <= 0) continue;
            const skip: usize = @intCast(@max(0, -row) * line_height);
            const visible_row = @max(0, row);
            const available = (bar.len - visible_row) * line_height;
            image.height = @min(image.height - skip, available);
            const geom = self.output.geometry;
            const stride = image.width;
            if (geom.cell_width != 0) image.width = @min(stride, @as(usize, geom.columns -| pos.x) * geom.cell_width);
            if (image.width == 0 or image.height == 0) continue;
            const visible = image.pixels[skip * stride ..][0 .. image.height * stride];
            if (item.painted == 0) continue;
            if (item.painted != item.image.pixels.len and (image.width != stride or visible.len != item.image.pixels.len)) {
                for (0..image.height) |y| {
                    if (!std.mem.allEqual(u32, visible[y * stride ..][0..image.width], 0)) break;
                } else continue;
            }
            try result.append(arena, .{
                .x = pos.x,
                .y = visible_row,
                .serial = item.serial,
                .skipped = skip,
                .pitch = stride,
                .storage = item.storage,
                .image = .{ .width = image.width, .height = image.height, .drawn_height = image.drawn_height, .pixels = visible },
            });
        }
        return result.items;
    }

    const Placement = struct {
        anchor: c.GhosttyTrackedGridRef,
        image: Sixel.Image,
        screen: c.GhosttyTerminalScreen,
        painted: usize,
        serial: u64,
        storage: *ImageStorage,

        fn writable(self: *Placement) !void {
            if (self.storage.refs.load(.acquire) == 1) return;
            const copy = try Output.alloc.create(ImageStorage);
            errdefer Output.alloc.destroy(copy);
            copy.* = .{ .pixels = try Output.alloc.dupe(u32, self.image.pixels) };
            self.storage.release();
            self.storage = copy;
            self.image.pixels = copy.pixels;
        }

        fn deinit(self: Placement) void {
            c.ghostty_tracked_grid_ref_free(self.anchor);
            self.storage.release();
        }
    };

    pub fn isAlternate(self: Terminal) !bool {
        return try self.activeScreen() == c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
    }

    fn activeScreen(self: Terminal) !c.GhosttyTerminalScreen {
        var screen: c.GhosttyTerminalScreen = undefined;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) != c.GHOSTTY_SUCCESS) return error.ModeUnavailable;
        return screen;
    }

    fn retire(self: Terminal, index: usize) void {
        const item = self.output.images.orderedRemove(index);
        self.output.pixel_count -= item.image.pixels.len;
        item.deinit();
    }

    fn moveRectCursor(self: Terminal, row: u16, col: u16) void {
        var buf: [24]u8 = undefined;
        const cup = std.fmt.bufPrint(&buf, "\x1b[{d};{d}H", .{ row, col }) catch unreachable;
        c.ghostty_terminal_vt_write(self.handle, cup.ptr, cup.len);
    }

    // CUP clears pending wrap. Reprint the post-edit edge grapheme to arm
    // autowrap again, without borrowing the application's saved cursor.
    fn restoreRectWrap(self: Terminal, caret: Cell, origin: Cell) !void {
        const pos = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = .{ .x = caret.x, .y = caret.y } } };
        var ref: c.GhosttyGridRef = undefined;
        var cell: c.GhosttyCell = undefined;
        var width: c.GhosttyCellWide = undefined;
        var saved: c.GhosttyStyle = undefined;
        if (c.ghostty_terminal_grid_ref(self.handle, pos, &ref) != c.GHOSTTY_SUCCESS or
            c.ghostty_grid_ref_cell(&ref, &cell) != c.GHOSTTY_SUCCESS or
            c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_WIDE, &width) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_SGR_STYLE, &saved) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
        const back: u16 = @intFromBool(width == c.GHOSTTY_CELL_WIDE_SPACER_TAIL);
        if (caret.x < origin.x + back or caret.y < origin.y) return;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(Output.alloc);
        try self.copyRow(&line, caret.y, caret.x - back, back + 1, 'w', &.{});
        var sgr: [128]u8 = undefined;
        const restore = styleSequence(saved, &sgr);
        self.moveRectCursor(caret.y - origin.y + 1, caret.x - back - origin.x + 1);
        c.ghostty_terminal_vt_write(self.handle, line.items.ptr, line.items.len);
        c.ghostty_terminal_vt_write(self.handle, restore.ptr, restore.len);
    }

    // libghostty-vt 1.0.1 has no rectangular editing API. Use ordinary
    // operations on its active grid without touching the application's DECSC slot.
    fn editRectangle(self: Terminal, op: u8, params: []const u16) !void {
        const fill = op == 'x';
        const copy = op == 'v';
        const attributes = op == 'r' or op == 't';
        if (attributes and !hasRectAttribute(op, params[4..])) return;
        var dst: [4]u16 = @splat(0);
        if (copy and params.len > 4) {
            @memcpy(dst[0 .. params.len - 4], params[4..]);
            if (dst[0] > 1 or dst[3] > 1) return;
        }
        const ch = params[0];
        if (fill and !((ch >= 32 and ch < 126) or (ch >= 160 and ch <= 255))) return;
        var bounds: [4]u16 = @splat(0);
        const raw_coords = params[@intFromBool(fill)..];
        const coords = raw_coords[0..@min(raw_coords.len, bounds.len)];
        @memcpy(bounds[0..coords.len], coords);
        const geom = self.output.geometry;
        const top = @max(bounds[0], 1);
        const left = @max(bounds[1], 1);
        const bottom = if (bounds[2] == 0) geom.rows else @min(bounds[2], geom.rows);
        const right = if (bounds[3] == 0) geom.columns else @min(bounds[3], geom.columns);
        if (top > bottom or left > right) return;
        const caret = try self.insertionCell();
        var origin = Cell{ .x = 0, .y = 0 };
        var pending = false;
        _ = c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &pending);
        var insert = c.GhosttyTerminalModeConfig{ .mode = c.ghostty_mode_new(4, true) };
        const pause_insert = (pending or op != 'z') and c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_MODE, &insert) == c.GHOSTTY_SUCCESS and insert.value;
        if (pause_insert) c.ghostty_terminal_vt_write(self.handle, "\x1b[4l", 4);
        defer if (pause_insert) c.ghostty_terminal_vt_write(self.handle, "\x1b[4h", 4);
        defer {
            self.moveRectCursor((caret.y -| origin.y) + 1, (caret.x -| origin.x) + 1);
            if (pending) self.restoreRectWrap(caret, origin) catch {};
        }
        var rows = geom.rows;
        var cols = geom.columns;
        if (try self.privateMode(6)) {
            self.moveRectCursor(1, 1);
            origin = try self.insertionCell();
            self.moveRectCursor(geom.rows, geom.columns);
            const last = try self.insertionCell();
            rows = @min(rows, (last.y -| origin.y) + 1);
            cols = @min(cols, (last.x -| origin.x) + 1);
            if (top > rows or left > cols) return;
        }
        const width = @min(cols, right) - left + 1;
        const last_row = @min(rows, bottom);
        if (copy or attributes) {
            const y = if (attributes) top else @max(1, dst[1]);
            const x = if (attributes) left else @max(1, dst[2]);
            if (y > rows or x > cols or (copy and y == top and x == left)) return;
            const height = @min(last_row - top, rows - y) + 1;
            const span = @min(width, cols - x + 1);
            var saved: c.GhosttyStyle = undefined;
            if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_SGR_STYLE, &saved) != c.GHOSTTY_SUCCESS) return error.CursorUnavailable;
            var sgr: [128]u8 = undefined;
            const restore = styleSequence(saved, &sgr);
            defer c.ghostty_terminal_vt_write(self.handle, restore.ptr, restore.len);
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(Output.alloc);
            for (0..height) |i| {
                const delta: u16 = @intCast(if (y > top) height - 1 - i else i);
                line.clearRetainingCapacity();
                try self.copyRow(&line, origin.y + (top - 1) + delta, origin.x + (left - 1), span, op, if (attributes) params[4..] else &.{});
                self.moveRectCursor(y + delta, x);
                if (copy) try self.eraseImages('X', span);
                c.ghostty_terminal_vt_write(self.handle, line.items.ptr, line.items.len);
            }
            return;
        }
        var buf: [24]u8 = undefined;
        const edit = if (!fill) try std.fmt.bufPrint(&buf, "\x1b[{d}X", .{width}) else blk: {
            const n = try std.unicode.utf8Encode(ch, &buf);
            const rep = if (width > 1) try std.fmt.bufPrint(buf[n..], "\x1b[{d}b", .{width - 1}) else "";
            break :blk buf[0 .. n + rep.len];
        };
        for (top..@as(usize, last_row) + 1) |row| {
            self.moveRectCursor(@intCast(row), left);
            try self.eraseImages('X', width);
            c.ghostty_terminal_vt_write(self.handle, edit.ptr, edit.len);
        }
    }

    fn styleSequence(style: c.GhosttyStyle, buf: *[128]u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        w.writeAll("\x1b[0") catch unreachable;
        for ([_]u8{ 1, 3, 2, 5, 7, 8, 9, 53 }, 0..) |code, bit| {
            if (style.flags & (@as(u16, 1) << @intCast(bit)) != 0) w.print(";{d}", .{code}) catch unreachable;
        }
        const underline = (style.flags & c.GHOSTTY_STYLE_UNDERLINE_MASK) >> c.GHOSTTY_STYLE_UNDERLINE_SHIFT;
        if (underline != 0) w.print(";4:{d}", .{underline}) catch unreachable;
        w.writeByte('m') catch unreachable;
        for ([_]u8{ 38, 48, 58 }, [_]c.GhosttyStyleColor{ style.fg_color, style.bg_color, style.underline_color }) |code, color| {
            switch (color.tag) {
                c.GHOSTTY_STYLE_COLOR_PALETTE => w.print("\x1b[{d};5;{d}m", .{ code, color.value.palette }) catch unreachable,
                c.GHOSTTY_STYLE_COLOR_RGB => {
                    const rgb = color.value.rgb;
                    w.print("\x1b[{d};2;{d};{d};{d}m", .{ code, rgb.r, rgb.g, rgb.b }) catch unreachable;
                },
                else => {},
            }
        }
        return w.buffered();
    }

    fn hasRectAttribute(op: u8, params: []const u16) bool {
        for (params) |param| switch (param) {
            0, 1, 4, 5, 7 => return true,
            22, 24, 25, 27 => if (op == 'r') return true,
            else => {},
        };
        return false;
    }

    fn rectAttributes(style: *c.GhosttyStyle, op: u8, params: []const u16) void {
        for (params) |param| {
            inline for (.{ 1, 4, 5, 7 }, .{ 22, 24, 25, 27 }, .{ c.GHOSTTY_STYLE_FLAG_BOLD, c.GHOSTTY_STYLE_UNDERLINE_MASK, c.GHOSTTY_STYLE_FLAG_BLINK, c.GHOSTTY_STYLE_FLAG_INVERSE }) |on, off, mask| {
                const bit: u16 = if (on == 4) 1 << c.GHOSTTY_STYLE_UNDERLINE_SHIFT else mask;
                if (op == 't') {
                    if (param == 0 or param == on) {
                        if (style.flags & mask != 0) style.flags &= ~@as(u16, mask) else style.flags |= bit;
                    }
                } else if (param == 0 or param == off) {
                    style.flags &= ~@as(u16, mask);
                } else if (param == on and style.flags & mask == 0) style.flags |= bit;
            }
        }
    }

    fn safeOscText(bytes: []const u8) bool {
        const view = std.unicode.Utf8View.init(bytes) catch return false;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| if (cp < 32 or (cp >= 127 and cp < 160)) return false;
        return true;
    }

    fn copyRow(self: Terminal, line: *std.ArrayList(u8), y: u16, left: u16, span: u16, op: u8, attrs: []const u16) !void {
        const osc = &self.output.osc_colors;
        const close = "\x1b]8;;\x07";
        if (osc.link_len > osc.link.len) return error.InvalidLink;
        if (osc.link_len != 0) try line.appendSlice(Output.alloc, close);
        var protected = self.output.observer.protected;
        var ids = LinkIds{};
        defer ids.deinit();
        var last_uri: [4096]u8 = undefined;
        var last_id_len: usize = 0;
        var last_len: usize = 0;
        var previous: ?c.GhosttyStyle = null;
        var x = left;
        const end = left + span;
        while (x < end) : (x += 1) {
            var ref: c.GhosttyGridRef = undefined;
            const pos = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = .{ .x = x, .y = y } } };
            var style: c.GhosttyStyle = undefined;
            var cell: c.GhosttyCell = undefined;
            var width: c.GhosttyCellWide = undefined;
            if (c.ghostty_terminal_grid_ref(self.handle, pos, &ref) != c.GHOSTTY_SUCCESS or
                c.ghostty_grid_ref_style(&ref, &style) != c.GHOSTTY_SUCCESS or
                c.ghostty_grid_ref_cell(&ref, &cell) != c.GHOSTTY_SUCCESS or
                c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_WIDE, &width) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
            const old_flags = style.flags;
            rectAttributes(&style, op, attrs);
            if (previous == null or !std.mem.eql(u8, std.mem.asBytes(&previous.?), std.mem.asBytes(&style))) {
                var sgr: [128]u8 = undefined;
                try line.appendSlice(Output.alloc, styleSequence(style, &sgr));
                previous = style;
            }
            var local: [64]u32 = undefined;
            var n: usize = 0;
            const status = c.ghostty_grid_ref_graphemes(&ref, &local, local.len, &n);
            if (status != c.GHOSTTY_SUCCESS and status != c.GHOSTTY_OUT_OF_SPACE) return error.InvalidCell;
            const wide = width == c.GHOSTTY_CELL_WIDE_WIDE;
            // An erased cell has no grapheme. Materialize a styled space only
            // when the edit changes it, never in place of half a wide glyph.
            if (n == 0 and width == c.GHOSTTY_CELL_WIDE_NARROW and (op == 'w' or old_flags != style.flags)) {
                local[0] = ' ';
                n = 1;
            }
            if (n == 0 or (wide and x + 1 == end)) {
                if (op == 'v') try line.appendSlice(Output.alloc, "\x1b[X");
                if (x + 1 < end) try line.appendSlice(Output.alloc, "\x1b[C");
                continue;
            }
            var target: bool = false;
            if (c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_PROTECTED, &target) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
            if (target != protected) {
                try line.appendSlice(Output.alloc, if (target) "\x1b[1\"q" else "\x1b[0\"q");
                protected = target;
            }
            var uri: [4096]u8 = undefined;
            var len: usize = 0;
            if (op != 'v' and c.ghostty_grid_ref_hyperlink_uri(&ref, &uri, uri.len, &len) != c.GHOSTTY_SUCCESS) return error.InvalidLink;
            const id = if (len != 0) (try ids.readRef(self, ref)) orelse "" else "";
            if (id.len > last_uri.len - len) return error.InvalidLink;
            if (!std.mem.eql(u8, last_uri[0..last_len], uri[0..len]) or
                !std.mem.eql(u8, last_uri[last_len..][0..last_id_len], id))
            {
                if (last_len != 0) try line.appendSlice(Output.alloc, close);
                if (len != 0) {
                    if (!safeOscText(uri[0..len]) or line.items.len > 4 * 1024 * 1024) return error.InvalidLink;
                    if (!safeOscText(id) or std.mem.indexOfAny(u8, id, ":;") != null) return error.InvalidLink;
                    try line.print(Output.alloc, "\x1b]8;{s}{s};{s}\x07", .{ if (id.len == 0) "" else "id=", id, uri[0..len] });
                    @memcpy(last_uri[0..len], uri[0..len]);
                    @memcpy(last_uri[len..][0..id.len], id);
                }
                last_len = len;
                last_id_len = id.len;
            }
            const points = if (n <= local.len) local[0..n] else try Output.alloc.alloc(u32, n);
            defer if (points.len > local.len) Output.alloc.free(points);
            if (status == c.GHOSTTY_OUT_OF_SPACE and c.ghostty_grid_ref_graphemes(&ref, points.ptr, points.len, &n) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
            for (points) |cp| {
                if (cp < 32 or (cp >= 127 and cp < 160) or cp > 0x10ffff) return error.InvalidCell;
                var encoded: [4]u8 = undefined;
                const size = try std.unicode.utf8Encode(@intCast(cp), &encoded);
                try line.appendSlice(Output.alloc, encoded[0..size]);
            }
            if (wide) x += 1;
        }
        if (last_len != 0) try line.appendSlice(Output.alloc, close);
        if (protected != self.output.observer.protected) try line.appendSlice(Output.alloc, if (protected) "\x1b[0\"q" else "\x1b[1\"q");
        if (osc.link_len != 0) try line.print(Output.alloc, "\x1b]{s}\x07", .{osc.link[0..osc.link_len]});
    }

    fn eraseImages(self: Terminal, op: u8, n: u16) !void {
        if (self.output.images.items.len == 0) return;
        const screen = try self.activeScreen();
        const caret = (try self.screenCursor()).value.coordinate;
        var active_y: u16 = 0;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &active_y) != c.GHOSTTY_SUCCESS) return error.CursorUnavailable;
        const top = caret.y -| active_y;
        const geom = self.output.geometry;
        const cw: usize = @max(1, geom.cell_width);
        const ch: usize = @max(1, geom.cell_height);
        var i = self.output.images.items.len;
        while (i != 0) {
            i -= 1;
            const item = &self.output.images.items[i];
            if (op == 'c' or ((op == 'h' or op == 'l') and item.screen == c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE)) {
                self.retire(i);
                continue;
            }
            if (item.screen != screen or op == 'h' or op == 'l') continue;
            var pos: c.GhosttyPointCoordinate = undefined;
            if (c.ghostty_tracked_grid_ref_point(item.anchor, c.GHOSTTY_POINT_TAG_SCREEN, &pos) != c.GHOSTTY_SUCCESS) {
                self.retire(i);
                continue;
            }
            const img = item.image;
            // ED 2 discards even the off-grid tail of a bitmap anchored on
            // the active screen. Keep the history portion of straddling images.
            if (op == 'J' and n == 2 and pos.y >= top) {
                self.retire(i);
                continue;
            }
            const first: usize = if (op != 'J') caret.y else if (n == 3) 0 else if (n == 0) caret.y else top;
            const end: usize = if (op != 'J' or n == 1) @as(usize, caret.y) + 1 else if (n == 3) top else @as(usize, top) + geom.rows;
            const y0 = (first -| pos.y) * ch;
            const y1 = @min(img.height, (end -| pos.y) * ch);
            if (y0 >= y1) continue;
            const before = item.painted;
            var writable = false;
            for (y0..y1) |y| {
                const current = pos.y + y / ch == caret.y;
                const left: usize = if (op == 'X' or (current and n == 0)) caret.x else 0;
                const right: usize = if (op == 'X') @as(usize, caret.x) + @max(1, n) else if (current and n == 1) @as(usize, caret.x) + 1 else geom.columns;
                const x0 = (left -| pos.x) * cw;
                const x1 = @min(img.width, (right -| pos.x) * cw);
                if (x0 >= x1) continue;
                if (!writable) {
                    item.writable() catch {
                        self.retire(i);
                        break;
                    };
                    writable = true;
                }
                for (item.image.pixels[y * img.width + x0 .. y * img.width + x1]) |*pixel| {
                    item.painted -= @intFromBool(pixel.* != 0);
                    pixel.* = 0;
                }
            }
            if (!writable) continue;
            if (item.painted == 0) {
                self.retire(i);
            } else if (before != item.painted) {
                item.serial = image_serial.fetchAdd(1, .monotonic);
            }
        }
    }

    fn placeImage(self: Terminal, pending_escape: bool) !void {
        const out = self.output;
        const image = try Sixel.decodeWithState(&out.graphics, Output.alloc, out.dcs.items, out.sixel_colors, out.sixel_bg);
        errdefer image.deinit(Output.alloc);
        var pos: c.GhosttyPointCoordinate = .{};
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &pos.x) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &pos.y) != c.GHOSTTY_SUCCESS) return error.CursorUnavailable;
        if (out.graphics.display) pos = .{};
        const point = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = pos } };
        var anchor: c.GhosttyTrackedGridRef = null;
        if (c.ghostty_terminal_grid_ref_track(self.handle, point, &anchor) != c.GHOSTTY_SUCCESS) return error.CursorUnavailable;
        errdefer c.ghostty_tracked_grid_ref_free(anchor);
        while (out.images.items.len >= 256 or out.pixel_count + image.pixels.len > 16 * 1024 * 1024) {
            self.retire(0);
        }
        const painted = image.pixels.len - std.mem.countScalar(u32, image.pixels, 0);
        const storage = try Output.alloc.create(ImageStorage);
        errdefer Output.alloc.destroy(storage);
        storage.* = .{ .pixels = image.pixels };
        try out.images.append(Output.alloc, .{ .anchor = anchor, .image = image, .screen = try self.activeScreen(), .painted = painted, .serial = image_serial.fetchAdd(1, .monotonic), .storage = storage });
        out.pixel_count += image.pixels.len;
        const g = out.geometry;
        if (out.graphics.display or g.cell_height == 0 or g.cell_width == 0) return;
        const down = (image.height - 1) / g.cell_height;
        const up = down - ((image.drawn_height -| 1) / g.cell_height);
        const right = if (out.graphics.right) @min((image.width - 1) / g.cell_width + 1, g.columns - 1 - pos.x) else 0;
        if (down == 0 and right == 0) return;
        // IND respects scroll margins and preserves the starting column even
        // in newline mode. Restore the ESC consumed at the DCS boundary so
        // the next byte still completes ST (possibly in a later write).
        const indices: [64][2]u8 = @splat(.{ 0x1b, 'D' });
        var left = down;
        while (left != 0) {
            const count: usize = @min(left, indices.len);
            const bytes = std.mem.sliceAsBytes(indices[0..count]);
            c.ghostty_terminal_vt_write(self.handle, bytes.ptr, bytes.len);
            left -= count;
        }
        var buf: [32]u8 = undefined;
        if (up != 0) {
            const move = std.fmt.bufPrint(&buf, "\x1b[{d}A", .{up}) catch unreachable;
            c.ghostty_terminal_vt_write(self.handle, move.ptr, move.len);
        }
        if (right != 0) {
            const move = std.fmt.bufPrint(&buf, "\x1b[{d}C", .{right}) catch unreachable;
            c.ghostty_terminal_vt_write(self.handle, move.ptr, move.len);
        }
        if (pending_escape) c.ghostty_terminal_vt_write(self.handle, "\x1b", 1);
    }

    fn feed(self: Terminal, bytes: []const u8) void {
        _ = self.feedUntil(bytes, false);
    }

    fn feedUntil(self: Terminal, bytes: []const u8, stop_at_ground: bool) usize {
        const out = self.output;
        var remaining = bytes;
        while (remaining.len != 0) {
            var stop: c.GhosttyTerminalWriteStop = undefined;
            var boundaries: u32 = c.GHOSTTY_TERMINAL_BOUNDARY_DCS_START | c.GHOSTTY_TERMINAL_BOUNDARY_DCS_END |
                c.GHOSTTY_TERMINAL_BOUNDARY_OSC_START | c.GHOSTTY_TERMINAL_BOUNDARY_OSC_END;
            if (stop_at_ground) boundaries |= c.GHOSTTY_TERMINAL_BOUNDARY_GROUND;
            const before = out.clipboard.count;
            const result = c.ghostty_terminal_vt_write_until(self.handle, remaining.ptr, remaining.len, boundaries, &stop);
            if ((result != c.GHOSTTY_SUCCESS and result != c.GHOSTTY_NO_VALUE) or stop.consumed == 0) break;
            // Clipboard callbacks run inside vt_write_until, before it reports
            // the OSC terminator. Tag only requests from this sequence.
            if (stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_OSC_END != 0 and stop.end == c.GHOSTTY_TERMINAL_STRING_END_BEL and out.clipboard.count > before) {
                for (out.clipboard.items[before..out.clipboard.count]) |*request| request.bel = true;
            }
            if (out.osc_colors.collecting) {
                const done = stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_OSC_END != 0;
                out.osc_colors.consume(remaining[0 .. stop.consumed - @as(usize, @intFromBool(done))], if (done) stop.end else null, self);
            }
            if (out.multi.active) {
                const done = stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_OSC_END != 0;
                out.multi.consume(remaining[0 .. stop.consumed - @as(usize, @intFromBool(done))], if (done) stop.end else null, out);
            }
            if (stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_OSC_END != 0) out.clipboard_started = false;
            if (stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_OSC_START != 0) {
                out.osc_colors.collecting = true;
                out.osc_colors.used = 0;
                out.osc_colors.overflow = false;
                out.clipboard_started = out.policy != .disabled;
                out.multi.active = out.clipboard_started;
            }
            if (out.kitty.collecting) {
                const done = stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_OSC_END != 0;
                out.kitty.consume(remaining[0 .. stop.consumed - @as(usize, @intFromBool(done))], if (done) stop.end else null, &out.alerts) catch {
                    if (out.kitty.protocol == .kitty) out.kitty.clear();
                    out.kitty.endPacket();
                };
            }
            if (stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_OSC_START != 0) out.kitty.collecting = true;
            const end = stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_DCS_END != 0;
            if (out.collecting) {
                const chunk = remaining[0 .. stop.consumed - @as(usize, @intFromBool(end))];
                const first = if (out.dcs.items.len != 0) out.dcs.items[0] else if (chunk.len != 0) chunk[0] else 0;
                const limit: usize = if (first == '+') 4096 else if (first == '=') 3 else if (out.sixel_enabled) 8 * 1024 * 1024 else 0;
                if (chunk.len > limit -| out.dcs.items.len) {
                    out.collecting = false;
                } else {
                    out.dcs.appendSlice(Output.alloc, chunk) catch {
                        out.collecting = false;
                    };
                }
                if (out.collecting and end and (stop.end == c.GHOSTTY_TERMINAL_STRING_END_ST_ESC or stop.end == c.GHOSTTY_TERMINAL_STRING_END_ST_C1)) {
                    const data = out.dcs.items;
                    if (std.mem.startsWith(u8, data, "+q")) {
                        out.capabilities.finish(data[2..], &out.alerts);
                    } else if (std.mem.eql(u8, data, "=1s") or std.mem.eql(u8, data, "=2s")) {
                        self.setRenderHold(data[1] == '1') catch {};
                    } else if (out.sixel_enabled) self.placeImage(stop.end == c.GHOSTTY_TERMINAL_STRING_END_ST_ESC) catch {};
                }
                if (end or !out.collecting) {
                    out.collecting = false;
                    out.dcs.clearAndFree(Output.alloc);
                }
            }
            if (stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_DCS_START != 0) {
                out.collecting = true;
                out.capabilities.used = 0;
            }
            remaining = remaining[stop.consumed..];
            if (stop.reached & c.GHOSTTY_TERMINAL_BOUNDARY_GROUND != 0) break;
        }
        return bytes.len - remaining.len;
    }

    pub const WidthMethod = enum { @"double-width", max, wcswidth };

    pub fn widthMethod(self: Terminal, method: WidthMethod) void {
        const state = &self.output.width_state;
        if (state.method == method) return;
        if (state.used != 0) self.writeRaw(state.partial[0..state.used]);
        state.* = .{ .method = method };
    }

    const WidthState = struct {
        method: WidthMethod = .@"double-width",
        partial: [4]u8 = undefined,
        used: usize = 0,
        points: [64]u32 = undefined,
        count: usize = 0,
        columns: u16 = 0,
        composed: bool = false,

        fn emitScalar(term: Terminal, bytes: []const u8, comptime in_osc: bool) void {
            // An OSC payload has already passed the outer stream observer.
            // Feeding it back through that observer would corrupt packet state.
            if (in_osc) c.ghostty_terminal_vt_write(term.handle, bytes.ptr, bytes.len) else term.writeRaw(bytes);
        }

        fn scalar(s: *WidthState, term: Terminal, bytes: []const u8, cp: u21, comptime in_osc: bool) void {
            var ground = false;
            if (cp < 0xa0 and cp >= 127 or
                c.ghostty_terminal_get(term.handle, c.GHOSTTY_TERMINAL_DATA_VT_GROUND, &ground) != c.GHOSTTY_SUCCESS or !ground or
                !(term.privateMode(2027) catch false))
            {
                s.count = 0;
                return emitScalar(term, bytes, in_osc);
            }
            const width = c.ghostty_unicode_codepoint_width(cp);
            if (s.count == s.points.len) s.count = 0;
            s.points[s.count] = cp;
            var natural: u8 = 0;
            if (s.count == 0 or c.ghostty_unicode_grapheme_width(&s.points, s.count + 1, &natural) != s.count + 1) {
                s.count = @intFromBool(width != 0);
                s.points[0] = cp;
                s.columns = width;
                s.composed = false;
                return emitScalar(term, bytes, in_osc);
            }
            s.count += 1;
            const desired = if (s.method == .max) @max(s.columns, width) else s.columns + width;
            if (!s.composed and desired == natural) {
                s.columns = desired;
                return emitScalar(term, bytes, in_osc);
            }
            // Replace the cluster printed so far, including when its base
            // arrived in a previous ConPTY read. Do not move out of this row.
            const pos = term.insertionCell() catch return;
            var wrap = false;
            if (c.ghostty_terminal_get(term.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &wrap) != c.GHOSTTY_SUCCESS) return;
            const back = s.columns -| @as(u16, @intFromBool(wrap));
            if (pos.x < back) {
                s.count = 0;
                return emitScalar(term, bytes, in_osc);
            }
            var raw: [256]u8 = undefined;
            var len: usize = 0;
            for (s.points[0..s.count]) |point| len += std.unicode.utf8Encode(@intCast(point), raw[len..]) catch unreachable;
            var motion: [16]u8 = undefined;
            const move = std.fmt.bufPrint(&motion, "\x1b[{d}G", .{pos.x - back + 1}) catch unreachable;
            c.ghostty_terminal_vt_write(term.handle, move.ptr, move.len);
            var insert = c.GhosttyTerminalModeConfig{ .mode = c.ghostty_mode_new(4, true) };
            if (c.ghostty_terminal_get(term.handle, c.GHOSTTY_TERMINAL_DATA_MODE, &insert) == c.GHOSTTY_SUCCESS and insert.value) {
                // Undo only the provisional cells before inserting the full span.
                const remove = std.fmt.bufPrint(&motion, "\x1b[{d}P", .{s.columns}) catch unreachable;
                c.ghostty_terminal_vt_write(term.handle, remove.ptr, remove.len);
            }
            OscColors.printSized(term, raw[0..len], desired);
            s.columns = desired;
            s.composed = true;
        }

        fn consume(s: *WidthState, term: Terminal, input: []const u8) void {
            var i: usize = 0;
            while (i < input.len) {
                if (input[i] < 128) {
                    if (s.used != 0) term.writeRaw(s.partial[0..s.used]);
                    s.used = 0;
                    s.count = 0;
                    const start = i;
                    while (i < input.len and input[i] < 128) i += 1;
                    const last = input[i - 1];
                    if (std.ascii.isDigit(last) or last == '#' or last == '*') {
                        term.writeRaw(input[start .. i - 1]);
                        s.scalar(term, input[i - 1 .. i], last, false);
                    } else term.writeRaw(input[start..i]);
                    continue;
                }
                if (s.used != 0 and input[i] & 0xc0 != 0x80) {
                    term.writeRaw(s.partial[0..s.used]);
                    s.used = 0;
                    s.count = 0;
                }
                s.partial[s.used] = input[i];
                s.used += 1;
                i += 1;
                const need = std.unicode.utf8ByteSequenceLength(s.partial[0]) catch {
                    s.used = 0;
                    s.count = 0;
                    term.writeRaw(input[i - 1 .. i]);
                    continue;
                };
                if (s.used < need) continue;
                const bytes = s.partial[0..s.used];
                s.used = 0;
                const cp = std.unicode.utf8Decode(bytes) catch {
                    s.count = 0;
                    term.writeRaw(bytes);
                    continue;
                };
                s.scalar(term, bytes, cp, false);
            }
        }
    };

    pub fn write(self: Terminal, bytes: []const u8) void {
        if (bytes.len != 0) self.output.revision +%= 1;
        if (self.output.width_state.method != .@"double-width") return self.output.width_state.consume(self, bytes);
        self.writeRaw(bytes);
    }

    fn softReset(self: Terminal) void {
        const out = self.output;
        self.clipboardPolicy(out.policy);
        // DECSTR in libghostty also resets the palette. Apply the individual
        // input and screen modes instead, leaving scrollback and colors intact.
        const keys = "\x1b[<32u\x1b[=0u\x1b]8;;\x07";
        if (self.isAlternate() catch false) {
            self.feed(keys ++ "\x1b[?1049l");
            out.screen_generation +%= 1;
        }
        const caret = self.insertionCell() catch Cell{ .x = 0, .y = 0 };
        var pending = false;
        _ = c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &pending);
        self.feed(keys ++ "\x1b[>4n\x1b>\x1b[4l\x1b[?1;5;6;9;1000;1001;1002;1003;1004;1005;1006;1015;1016;2004;2033l" ++
            "\x1b[?7;25;45;1035h\x1b[0\"q\x0f\x1b(B\x1b)B\x1b*B\x1b+B\x1b[r\x1b]22;\x07");
        self.moveRectCursor(caret.y + 1, caret.x + 1);
        self.feed(if (out.grapheme_default) "\x1b[?2027h" else "\x1b[?2027l");
        if (!out.observer.ime or out.alerts.ime != null) out.alerts.ime = true;
        out.observer = .{ .cursor_blink = out.observer.cursor_blink, .saved_cursor_blink = out.observer.saved_cursor_blink };
        out.osc_colors.link_len = 0;
        if (pending) self.restoreRectWrap(caret, .{ .x = 0, .y = 0 }) catch {};
        if (out.app_id_dirty or out.alerts.app_id != null) out.alerts.app_id = @splat(0);
        out.app_id_dirty = false;
        for (out.titles[0..out.title_depth]) |saved| Output.alloc.free(saved);
        out.title_depth = 0;
        _ = c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_TITLE, null);
        out.title_dirty = true;
        while (out.images.items.len != 0) self.retire(out.images.items.len - 1);
        out.kitty.clear();
        out.alerts.reset_before.set(out.alerts.count);
        for (&out.kitty.icons) |*icon| {
            icon.png.deinit(Output.alloc);
            icon.* = .{};
        }
    }

    // Ghostty exposes independent DEC mode bits, while mouse events have one
    // tracking policy and one wire format. Keep the last enabled member of
    // each group, including when restoring individually saved modes.
    const MouseModes = struct {
        const groups = [_][4]u16{ .{ 9, 1000, 1002, 1003 }, .{ 1005, 1006, 1015, 1016 } };
        order: [8]u16 = undefined,
        len: usize = 0,

        fn note(self: *MouseModes, number: u32) void {
            if (number > 1016) return;
            const id: u16 = @intCast(number);
            for (groups) |group| {
                if (std.mem.indexOfScalar(u16, &group, id) == null) continue;
                if (std.mem.indexOfScalar(u16, self.order[0..self.len], id)) |i| {
                    self.len -= 1;
                    std.mem.copyForwards(u16, self.order[i..self.len], self.order[i + 1 .. self.len + 1]);
                }
                self.order[self.len] = id;
                self.len += 1;
                return;
            }
        }

        fn reconcile(self: *const MouseModes, term: Terminal) void {
            for (groups) |group| {
                var active: u16 = 0;
                var touched = false;
                for (self.order[0..self.len]) |id| {
                    if (std.mem.indexOfScalar(u16, &group, id) == null) continue;
                    touched = true;
                    if (term.privateMode(id) catch false) active = id;
                }
                if (!touched) continue;
                // Resetting even an inactive mode can clear the encoder.
                var buf: [16]u8 = undefined;
                for (group) |id| {
                    if (id == active or !(term.privateMode(id) catch false)) continue;
                    if (active == 0) {
                        active = id;
                        continue;
                    }
                    term.feed(std.fmt.bufPrint(&buf, "\x1b[?{d}l", .{id}) catch unreachable);
                }
                if (active != 0) term.feed(std.fmt.bufPrint(&buf, "\x1b[?{d}h", .{active}) catch unreachable);
            }
        }
    };

    // Unlike HT, CHT and CBT stop at the last actual tab, not the grid edge.
    // libghostty has no tab stop getter, so mirror HTS and TBC here.
    const Tabs = struct {
        bits: [8192]u8 = @splat(1),
        pending_reset: bool = false,

        fn syncReset(self: *Tabs, term: Terminal) void {
            var ground = false;
            if (c.ghostty_terminal_get(term.handle, c.GHOSTTY_TERMINAL_DATA_VT_GROUND, &ground) != c.GHOSTTY_SUCCESS or !ground) return;
            self.pending_reset = false;
            term.feed("\x1b[?5W");
        }

        fn mask(col: u16) u8 {
            return @as(u8, 1) << @truncate(col);
        }

        fn move(self: *const Tabs, term: Terminal, forward: bool, count: u32) void {
            const caret = term.insertionCell() catch return;
            var col = caret.x;
            var target = col;
            var left = @max(count, 1);
            while (if (forward) col + 1 < term.output.geometry.columns else col > 0) {
                col = if (forward) col + 1 else col - 1;
                if (self.bits[col / 8] & mask(col) == 0) continue;
                target = col;
                left -= 1;
                if (left == 0) break;
            }
            if (target == caret.x) return;
            const distance = if (forward) target - caret.x else caret.x - target;
            var buf: [16]u8 = undefined;
            term.feed(std.fmt.bufPrint(&buf, "\x1b[{d}{c}", .{ distance, @as(u8, if (forward) 'C' else 'D') }) catch unreachable);
        }
    };

    fn writeRaw(self: Terminal, bytes: []const u8) void {
        // A resize may land between two bytes of an escape sequence. Finish
        // that sequence before sending DECST8C to the underlying parser.
        var offset: usize = 0;
        while (self.output.tabs.pending_reset and offset < bytes.len) {
            // Only the observer's partial CSI/ESC needs byte-wise dispatch.
            // Let the parser consume entire string payloads in a single pass.
            if (self.output.observer.phase == .idle) {
                const consumed = self.feedUntil(bytes[offset..], true);
                offset += consumed;
                self.output.tabs.syncReset(self);
                if (consumed != 0 or !self.output.tabs.pending_reset) continue;
            }
            self.writeChunk(bytes[offset..][0..1]);
            offset += 1;
            if (self.output.tabs.pending_reset) self.output.tabs.syncReset(self);
        }
        if (offset < bytes.len) self.writeChunk(bytes[offset..]);
    }

    fn screenAlias(id: u32) bool {
        return id == 47 or id == 1047 or id == 1049;
    }

    fn reportPrivateMode(self: Terminal, id: u32, enabled: bool) void {
        var reply: [24]u8 = undefined;
        self.output.alerts.enqueue(std.fmt.bufPrint(&reply, "\x1b[?{d};{d}$y", .{ id, @as(u8, if (enabled) 1 else 2) }) catch unreachable);
    }

    // Replay screen switches in parameter order. Re-entering 1049 in
    // libghostty clears the grid even when it is already active.
    fn replayPrivateModes(self: Terminal, op: u8) void {
        const mode = &self.output.observer;
        mode.params[mode.param_count] = mode.number;
        for (mode.params[0 .. mode.param_count + 1]) |id| {
            // Keep DECSCUSR and its DECRQSS response independent of DEC 12.
            if (id == 12) continue;
            // foot treats XTRESTORE 1048 as DECSET 1048. Both save
            // into the DECSC slot of the screen active at this parameter.
            if (id == 1048 and (op == 's' or op == 'r')) {
                self.feed("\x1b7");
                continue;
            }
            var action = op;
            const active = if (screenAlias(id)) self.isAlternate() catch return else false;
            if (screenAlias(id)) {
                if (op == 's') {
                    mode.saved_alternate = active;
                    continue;
                }
                if (op == 'r') action = if (mode.saved_alternate) 'h' else 'l';
                if (active == (action == 'h')) continue;
                self.eraseImages(action, 0) catch {};
                self.output.commands[1].clear();
            }
            var buf: [24]u8 = undefined;
            self.feed(std.fmt.bufPrint(&buf, "\x1b[?{d}{c}", .{ id, action }) catch unreachable);
            // DECAWM cancels a deferred wrap even when the value is unchanged.
            // Reposition at the same column without touching the saved cursor.
            if (id == 7 and action != 's' and (self.pendingWrap() catch false)) {
                const pos = self.insertionCell() catch continue;
                self.feed(std.fmt.bufPrint(&buf, "\x1b[{d}G", .{pos.x + 1}) catch unreachable);
            }
            if (!screenAlias(id)) continue;
            const now = self.isAlternate() catch return;
            if (active != now) self.output.screen_generation +%= 1;
            // foot clears on entry for all aliases. Only 1049 already
            // clears in libghostty and replaces the DECSC slot.
            if (id != 1049 and action == 'h' and now) self.feed("\x1b[2J");
        }
    }

    fn repeatCharacter(self: Terminal, requested: u32) void {
        const cols = self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS) catch return self.feed("\x18");
        const rows = self.dimension(c.GHOSTTY_TERMINAL_DATA_ROWS) catch return self.feed("\x18");
        const count = @min(@max(1, requested), @as(u32, cols) * rows, 65535);
        if (self.repeatCluster(count) catch false) return;
        // Keep the native REP path for single scalars and character sets.
        // The CSI prefix may already have been delivered in a previous read.
        if (requested <= count) return self.feed("b");
        var buf: [12]u8 = undefined;
        self.feed(std.fmt.bufPrint(&buf, "\x18\x1b[{d}b", .{count}) catch unreachable);
    }

    // Ghostty's REP retains a single scalar. Recover the preceding cluster
    // from the active grid before any repeated output can scroll it away.
    fn repeatCluster(self: Terminal, count: u32) !bool {
        var at = try self.insertionCell();
        var wrap = false;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &wrap) != c.GHOSTTY_SUCCESS) return false;
        if (!wrap) {
            if (at.x == 0) return false;
            at.x -= 1;
        }
        const pos = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = .{ .x = at.x, .y = at.y } } };
        var ref: c.GhosttyGridRef = undefined;
        if (c.ghostty_terminal_grid_ref(self.handle, pos, &ref) != c.GHOSTTY_SUCCESS) return false;
        const head = try self.refBoundary(ref, true);
        var points: [64]u32 = undefined;
        var n: usize = 0;
        if (c.ghostty_grid_ref_graphemes(&head, &points, points.len, &n) != c.GHOSTTY_SUCCESS or n <= 1) return false;
        if (self.composition(points[0..n])) |sized| {
            if (sized.columns == 0) return false;
            self.feed("\x18");
            for (0..count) |_| OscColors.printSized(self, sized.payload(), sized.columns);
        } else {
            var bytes: [256]u8 = undefined;
            var len: usize = 0;
            for (points[0..n]) |cp| {
                if (cp < 32 or cp > 0x10ffff) return false;
                len += try std.unicode.utf8Encode(@intCast(cp), bytes[len..]);
            }
            self.feed("\x18");
            for (0..count) |_| self.feed(bytes[0..len]);
        }
        return true;
    }

    fn writeChunk(self: Terminal, bytes: []const u8) void {
        var start: usize = 0;
        var i: usize = 0;
        const mode = &self.output.observer;
        while (i < bytes.len) : (i += 1) {
            if (mode.phase == .idle) {
                i = std.mem.indexOfScalarPos(u8, bytes, i, 0x1b) orelse break;
                if (bytes.len - i >= 3 and bytes[i + 1] == '[' and bytes[i + 2] != '?' and bytes[i + 2] != '>' and !std.ascii.isControl(bytes[i + 2])) {
                    var j = i + 2;
                    while (j < bytes.len and std.ascii.isDigit(bytes[j])) j += 1;
                    while (j < bytes.len and bytes[j] == ';') {
                        j += 1;
                        while (j < bytes.len and std.ascii.isDigit(bytes[j])) j += 1;
                    }
                    // DEL is ignored inside ESC and CSI, so it cannot rule
                    // out an observer-owned final byte later in the sequence.
                    if (j < bytes.len and bytes[j] >= 0x40 and bytes[j] <= 0x7e and std.mem.indexOfScalar(u8, "JKXtgIZWb", bytes[j]) == null) continue;
                }
                if (bytes.len - i >= 2 and bytes[i + 1] != '[' and bytes[i + 1] != 'c' and bytes[i + 1] != 'H' and bytes[i + 1] >= 0x30 and bytes[i + 1] <= 0x7e) continue;
                if (i > start) self.feed(bytes[start..i]);
                start = i;
                var ground = false;
                if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_VT_GROUND, &ground) != c.GHOSTTY_SUCCESS or !ground) continue;
            }
            const rectangle = mode.phase == .rectangle;
            const private_params = mode.phase == .params;
            const soft_reset = mode.phase == .soft_reset;
            if (!mode.step(bytes[i])) continue;
            const op = bytes[i];
            if (op == 'b') {
                self.feed(bytes[start..i]);
                self.repeatCharacter(mode.number);
                start = i + 1;
                continue;
            }
            if (op == 'W' and private_params) {
                self.feed(bytes[start .. i + 1]);
                start = i + 1;
                self.output.tabs = .{};
                continue;
            }
            if (op == 'I' or op == 'Z') {
                self.feed(bytes[start..i]);
                self.feed("\x18");
                start = i + 1;
                self.output.tabs.move(self, op == 'I', mode.number);
                continue;
            }
            if (op == 'H' or op == 'g' or op == 'W') {
                const tabs = &self.output.tabs;
                const set = op == 'H' or (op == 'W' and mode.number == 0);
                const clear = mode.number == @as(u32, if (op == 'W') 2 else 0);
                const all = mode.number == @as(u32, if (op == 'W') 5 else 3);
                if (!tabs.pending_reset) {
                    self.feed(bytes[start .. i + 1]);
                } else {
                    self.feed(bytes[start..i]);
                    self.feed("\x18");
                    tabs.syncReset(self);
                    if (set) self.feed("\x1bH") else if (all) self.feed("\x1b[3g") else if (clear) self.feed("\x1b[g");
                }
                start = i + 1;
                if (!set and all) {
                    @memset(&tabs.bits, 0);
                } else if (set or clear) {
                    const col = (self.insertionCell() catch continue).x;
                    if (set) tabs.bits[col / 8] |= Tabs.mask(col) else tabs.bits[col / 8] &= ~Tabs.mask(col);
                }
                continue;
            }
            if (soft_reset) {
                self.feed(bytes[start..i]);
                self.feed("\x18");
                start = i + 1;
                self.softReset();
                continue;
            }
            if (rectangle) {
                self.feed(bytes[start .. i + 1]);
                start = i + 1;
                self.editRectangle(op, mode.rect[0..mode.rect_len]) catch {};
                continue;
            }
            if (op == 't') {
                // Feed the parser to completion, replacing only its generic
                // grid-based reply for this specific window query.
                self.output.window_query = true;
                self.feed(bytes[start .. i + 1]);
                self.output.window_query = false;
                start = i + 1;
                self.reportWindow(mode.window_code, std.math.lossyCast(u16, mode.number));
                continue;
            }
            const replay = private_params and (mode.screen_mode or mode.cursor_slot or mode.number == 1048 or
                mode.hasPrivateParam(7) or mode.hasPrivateParam(12)) and
                (op == 'h' or op == 'l' or op == 's' or op == 'r');
            if (op == 'c' or op == 'X' or (op == 'J' and mode.number <= 3) or (op == 'K' and mode.number <= 2))
                self.eraseImages(op, std.math.lossyCast(u16, mode.number)) catch {};
            // Flush earlier BEL callbacks before changing the mode.
            if (replay) {
                self.feed(bytes[start..i]);
                self.feed("\x18");
                if (mode.param_count == mode.params.len) {
                    start = i + 1;
                    continue;
                }
                self.replayPrivateModes(op);
            } else if (op == 'p') {
                // Observer-owned DECRQM. Cancel the library response before
                // it can clamp large mode numbers such as 737769 to 65535.
                self.feed(bytes[start..i]);
                self.feed("\x18");
            } else self.feed(bytes[start .. i + 1]);
            start = i + 1;
            if (op == 'p' and mode.number == 1001) {
                self.output.alerts.enqueue("\x1b[?1001;4$y");
                continue;
            }
            if (op == 'p' and mode.number == 2027) {
                // foot only advertises grapheme shaping for double-width.
                // Other policies still honor DECSET and saved shaping state.
                if (self.output.width_state.method == .@"double-width") {
                    self.reportPrivateMode(2027, self.privateMode(2027) catch continue);
                } else self.output.alerts.enqueue("\x1b[?2027;4$y");
                continue;
            }
            if (op == 'p' and screenAlias(mode.number)) {
                self.reportPrivateMode(mode.number, self.isAlternate() catch continue);
                continue;
            }
            if (op == 'P' or op == 'Q' or op == 'R') {
                self.output.color_stack.command(self, op, std.math.lossyCast(u16, mode.number));
                continue;
            }
            const graphics = &self.output.graphics;
            if (op == 'm' or (op == 'n' and mode.greater)) {
                if (mode.greater) {
                    // An explicit zero selects modifyKeyboard. Only an empty
                    // resource list resets all modifiers. Keep the full u32 ID.
                    if (mode.index == 1 and mode.params[0] == 4) mode.modify_other_keys = mode.number == 2;
                    if (mode.index == 0 and (mode.number == 4 or !mode.has_digits)) mode.modify_other_keys = false;
                } else switch (mode.number) {
                    0 => self.output.alerts.enqueue("\x1b[>0;0m"),
                    1 => self.output.alerts.enqueue("\x1b[>1;1m"),
                    2 => self.output.alerts.enqueue("\x1b[>2;1m"),
                    4 => self.output.alerts.enqueue(if (mode.modify_other_keys) "\x1b[>4;2m" else "\x1b[>4;1m"),
                    else => {},
                }
                continue;
            }
            if (op == 'n') {
                self.output.alerts.enqueue(if (mode.number == 996) self.themeReport() else self.visibilityReport());
                continue;
            }
            if ((op == 'h' or op == 'l' or op == 'r') and mode.mouse_modes.len != 0) mode.mouse_modes.reconcile(self);
            if ((op == 'h' or op == 'r') and (mode.focus_report or mode.number == 1004) and (self.privateMode(1004) catch false))
                self.output.alerts.enqueue(if (self.output.focused) "\x1b[I" else "\x1b[O");
            if ((op == 'h' or op == 'r') and (mode.visibility or mode.number == 2033) and (self.privateMode(2033) catch false))
                self.output.alerts.enqueue(self.visibilityReport());
            if (op == 'c' or op == 'J' or op == 'K' or op == 'X') continue;
            if (op == 'S') {
                const g = self.output.geometry;
                var buf: [48]u8 = undefined;
                if (self.output.sixel_enabled) {
                    if (graphics.control(mode.graphics, g.columns * g.cell_width, g.rows * g.cell_height, &buf)) |reply| self.output.alerts.enqueue(reply);
                }
                continue;
            }
            const current = [_]*bool{ &graphics.display, &graphics.private, &graphics.right, &mode.meta_high_bit, &mode.meta_escape, &mode.ime, &mode.cursor_blink };
            const saved = [_]*bool{ &graphics.saved_display, &graphics.saved_private, &graphics.saved_right, &mode.saved_meta_high_bit, &mode.saved_meta_escape, &mode.saved_ime, &mode.saved_cursor_blink };
            for (Observer.mode_codes, mode.seen_modes, current, saved) |code, seen, value, slot| {
                if (!seen and mode.number != code) continue;
                const before = value.*;
                switch (op) {
                    'h' => value.* = true,
                    'l' => value.* = false,
                    's' => slot.* = value.*,
                    'r' => value.* = slot.*,
                    'p' => if (mode.number == code) self.reportPrivateMode(code, value.*),
                    else => unreachable,
                }
                if (code == 737769 and before != value.*) self.output.alerts.ime = value.*;
            }
            if (!mode.matched and mode.number != 1042) continue;
            switch (bytes[i]) {
                'h' => mode.enabled = true,
                'l' => mode.enabled = false,
                's' => mode.saved = mode.enabled,
                'r' => mode.enabled = mode.saved,
                'p' => self.reportPrivateMode(1042, mode.enabled),
                else => unreachable,
            }
        }
        if (start < bytes.len) self.feed(bytes[start..]);
    }

    pub const Pixels = struct { width: u32, height: u32 };

    pub fn setWindowPixels(self: Terminal, client: Pixels, monitor: ?Pixels) void {
        self.output.client = client;
        self.output.monitor = monitor;
    }

    pub fn setMonitorPixels(self: Terminal, monitor: ?Pixels) void {
        self.output.monitor = monitor;
    }

    fn reportWindow(self: Terminal, code: u16, param: u16) void {
        const out = self.output;
        if (code == 22 or code == 23) {
            if (param != 0 and param != 2) return;
            if (code == 22) {
                if (out.title_depth == out.titles.len) return;
                const current = (self.titleBytes() catch return) orelse "";
                out.titles[out.title_depth] = Output.alloc.dupe(u8, current) catch return;
                out.title_depth += 1;
            } else if (out.title_depth > 0) {
                const saved = out.titles[out.title_depth - 1];
                const value: c.GhosttyString = .{ .ptr = saved.ptr, .len = saved.len };
                if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_TITLE, if (saved.len == 0) null else &value) != c.GHOSTTY_SUCCESS) return;
                out.title_depth -= 1;
                Output.alloc.free(saved);
                out.title_dirty = true;
            }
            return;
        }
        const g = out.geometry;
        if (param != 0 and !(param == 2 and (code == 13 or code == 14))) return;
        var buf: [48]u8 = undefined;
        const pixels: Pixels = switch (code) {
            11 => return out.alerts.enqueue(if (out.visible) "\x1b[1t" else "\x1b[2t"),
            // Match foot without disclosing desktop coordinates.
            13 => return out.alerts.enqueue("\x1b[3;0;0t"),
            14 => if (param == 2 and out.client != null) out.client.? else .{ .width = g.columns * g.cell_width, .height = g.rows * g.cell_height },
            15 => out.monitor orelse .{ .width = 0, .height = 0 },
            19 => if (out.monitor) |screen| .{
                .width = screen.width / @max(1, g.cell_width),
                .height = screen.height / @max(1, g.cell_height),
            } else .{ .width = 0, .height = 0 },
            else => return,
        };
        out.alerts.enqueue(std.fmt.bufPrint(&buf, "\x1b[{d};{d};{d}t", .{ code - 10, pixels.height, pixels.width }) catch unreachable);
    }

    pub fn resize(self: Terminal, cols: u16, rows: u16, width: u32, height: u32) !void {
        self.output.width_state.count = 0;
        if (cols == 0 or rows == 0 or width == 0 or height == 0 or
            @as(u64, width) * cols > std.math.maxInt(u32) or
            @as(u64, height) * rows > std.math.maxInt(u32))
            return error.InvalidGeometry;
        const geometry = c.GhosttySizeReportSize{ .columns = cols, .rows = rows, .cell_width = width, .cell_height = height };
        if (std.meta.eql(self.output.geometry, geometry)) return;
        self.output.revision +%= 1;
        if (c.ghostty_terminal_resize(self.handle, cols, rows, width, height) != c.GHOSTTY_SUCCESS)
            return error.ResizeFailed;
        if (cols != self.output.geometry.columns or rows != self.output.geometry.rows) {
            self.output.tabs = .{ .pending_reset = true };
            self.output.tabs.syncReset(self);
        }
        self.output.geometry = geometry;
    }

    pub const Cell = struct { x: u16, y: u16 };

    pub fn graphemeDefault(self: Terminal, enabled: bool) !void {
        const mode = c.GhosttyTerminalModeConfig{ .mode = c.GHOSTTY_MODE_GRAPHEME_CLUSTER, .value = enabled };
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &mode) != c.GHOSTTY_SUCCESS) return error.ModeUnavailable;
        self.output.grapheme_default = enabled;
    }

    pub fn alternateScrollDefault(self: Terminal, enabled: bool) !void {
        var mode = c.GhosttyTerminalModeConfig{ .mode = c.ghostty_mode_new(1007, false), .value = enabled };
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &mode) != c.GHOSTTY_SUCCESS) return error.ModeUnavailable;
    }

    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

    pub fn renderDelay(self: Terminal, now: u64) !u32 {
        const deadline = self.output.render_deadline orelse return 0;
        if (deadline > now) return @intCast(@min(deadline - now, 1000));
        try self.setRenderHold(false);
        return 0;
    }

    fn setRenderHold(self: Terminal, held: bool) !void {
        // The mode setter bypasses the render-hold callback.
        const mode = c.GhosttyTerminalModeConfig{ .mode = c.ghostty_mode_new(2026, false), .value = held };
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_MODE, &mode) != c.GHOSTTY_SUCCESS)
            return error.ModeUnavailable;
        Output.renderHold(self.handle, self.output, held);
    }

    fn themeReport(self: Terminal) []const u8 {
        return if (self.output.light_theme) "\x1b[?997;2n" else "\x1b[?997;1n";
    }

    pub fn setLightTheme(self: Terminal, light: bool) void {
        if (self.output.light_theme == light) return;
        self.output.light_theme = light;
        if (self.privateMode(2031) catch false) self.output.alerts.enqueue(self.themeReport());
    }

    fn visibilityReport(self: Terminal) []const u8 {
        return if (self.output.visible) "\x1b[?999;1n" else "\x1b[?999;2n";
    }

    pub fn visibility(self: Terminal, visible: bool) void {
        if (self.output.visible == visible) return;
        self.output.visible = visible;
        if (self.privateMode(2033) catch false) self.output.alerts.enqueue(self.visibilityReport());
    }

    pub const MetaMode = enum { escape, high_bit, plain };

    pub fn metaMode(self: Terminal) MetaMode {
        const state = &self.output.observer;
        return if (state.meta_escape) .escape else if (state.meta_high_bit) .high_bit else .plain;
    }

    fn privateMode(self: Terminal, number: u16) !bool {
        if (number == 12) return self.output.observer.cursor_blink;
        var mode = c.GhosttyTerminalModeConfig{ .mode = c.ghostty_mode_new(number, false) };
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_MODE, &mode) != c.GHOSTTY_SUCCESS)
            return error.ModeUnavailable;
        return mode.value;
    }

    pub fn paste(self: Terminal, payload: []u8, output: []u8, confirmed: bool) ![]const u8 {
        if (payload.len == 0) return &.{};
        const bracketed = try self.privateMode(2004);
        if (!confirmed and !bracketed and (std.mem.indexOfScalar(u8, payload, '\r') != null or !c.ghostty_paste_is_safe(payload.ptr, payload.len)))
            return error.ConfirmPaste;
        var len: usize = 0;
        var i: usize = 0;
        while (i < payload.len) : (i += 1) {
            const byte = payload[i];
            // C1 includes the single-codepoint CSI (U+009B). Only match
            // complete UTF-8 pairs, never a continuation byte by itself.
            if (byte == 0xc2 and i + 1 < payload.len and payload[i + 1] >= 0x80 and payload[i + 1] <= 0x9f) {
                i += 1;
                continue;
            }
            // Remove terminal controls before encoding so they don't turn into
            // extra argument separators. Preserve UTF-8 continuation bytes.
            switch (byte) {
                1...7, 14...31 => continue,
                0, 8, 127 => if (!bracketed) continue,
                else => {},
            }
            if (byte == '\r' and i + 1 < payload.len and payload[i + 1] == '\n') continue;
            payload[len] = if (byte == '\r') '\n' else byte;
            len += 1;
        }
        var written: usize = 0;
        if (c.ghostty_paste_encode(payload.ptr, len, bracketed, output.ptr, output.len, &written) != c.GHOSTTY_SUCCESS)
            return error.PasteEncodingFailed;
        return output[0..written];
    }

    pub fn setFocused(self: Terminal, gained: bool) void {
        self.output.focused = gained;
    }

    pub fn focus(self: Terminal, gained: bool, buf: []u8) ![]const u8 {
        self.setFocused(gained);
        if (!try self.privateMode(1004)) return &.{};
        var n: usize = 0;
        const event: c.GhosttyFocusEvent = if (gained) c.GHOSTTY_FOCUS_GAINED else c.GHOSTTY_FOCUS_LOST;
        if (c.ghostty_focus_encode(event, buf.ptr, buf.len, &n) != c.GHOSTTY_SUCCESS) return error.FocusEncodingFailed;
        return buf[0..n];
    }

    pub const Search = struct {
        // libghostty-vt matches ASCII case-insensitively and other bytes
        // literally. For smart case, stream scalar values with their grid
        // offsets so folding never changes selection coordinates.
        const Smart = struct {
            extern fn u_isupper(cp: i32) i8;
            extern fn u_islower(cp: i32) i8;
            extern fn u_foldCase(cp: i32, options: u32) i32;
            extern fn u_toupper(cp: i32) i32;
            const Entry = struct { cp: u32, prefix: usize, offset: u64 = 0 };
            const Match = struct { first: u64, last: u64, ordinal: usize };
            const capacity = 65536;
            pattern: []Entry,
            // Store screen offsets, never borrowed grid refs. Very dense
            // searches can still navigate without retaining every match.
            hits: std.ArrayList(Span) = .empty,
            cached_end: usize = 0,
            revision: ?u64 = null,
            exact: bool,
            used: usize = 0,
            head: usize = 0,
            count: usize = 0,
            first: ?Match = null,
            last: ?Match = null,
            chosen: ?Match = null,
            anchor: ?u64 = null,
            older: bool = true,

            fn fold(cp: u32) u32 {
                if (cp < 128) return std.ascii.toLower(@intCast(cp));
                return @intCast(u_foldCase(@intCast(cp), 0));
            }

            fn init(query: []const u8, has_padding: bool) !?Smart {
                const view = try std.unicode.Utf8View.init(query);
                var it = view.iterator();
                var exact = false;
                var unicode_case = false;
                var size: usize = 0;
                while (it.nextCodepoint()) |cp| {
                    size += 1;
                    if (cp < 128) {
                        exact = exact or std.ascii.isUpper(@intCast(cp));
                    } else {
                        exact = exact or u_isupper(cp) != 0;
                        // Some lowercase letters (ß) have no simple uppercase
                        // mapping even though another scalar (ẞ) folds to them.
                        unicode_case = unicode_case or u_islower(cp) != 0 or u_toupper(cp) != cp or fold(cp) != cp;
                    }
                }
                if (size == 0 or (!exact and !unicode_case and !has_padding)) return null;
                const pattern = try Output.alloc.alloc(Entry, size);
                it = view.iterator();
                for (pattern, 0..) |*entry, i| {
                    const raw = it.nextCodepoint().?;
                    const cp = if (exact) raw else fold(raw);
                    var k = if (i == 0) 0 else pattern[i - 1].prefix;
                    while (k > 0 and pattern[k].cp != cp) k = pattern[k - 1].prefix;
                    if (i != 0 and pattern[k].cp == cp) k += 1;
                    entry.* = .{ .cp = cp, .prefix = k };
                }
                return .{ .pattern = pattern, .exact = exact };
            }

            fn deinit(self: Smart) void {
                Output.alloc.free(self.pattern);
                var hits = self.hits;
                hits.deinit(Output.alloc);
            }

            fn feed(self: *Smart, raw: u32, pos: u64) void {
                const cp = if (self.exact) raw else fold(raw);
                const p = self.pattern;
                p[self.head].offset = pos;
                self.head += 1;
                if (self.head == p.len) self.head = 0;
                while (self.used > 0 and p[self.used].cp != cp) self.used = p[self.used - 1].prefix;
                if (p[self.used].cp == cp) self.used += 1;
                if (self.used != p.len) return;
                self.used = p[p.len - 1].prefix;
                self.count += 1;
                const hit = Match{ .first = p[self.head].offset, .last = pos, .ordinal = self.count };
                if (self.first == null) self.first = hit;
                self.last = hit;
                if (self.anchor) |anchor| {
                    if (self.older and hit.first < anchor) self.chosen = hit;
                    if (!self.older and hit.first > anchor and self.chosen == null) self.chosen = hit;
                }
                // Before choosing a match, retain the latest results. After
                // choosing one, leave room for navigation in either direction.
                if (self.cached_end != self.count - 1) return;
                if (self.chosen) |chosen| {
                    if (self.count > capacity and self.count - chosen.ordinal > capacity / 2) return;
                }
                const span = Span{ .first = hit.first, .last = hit.last };
                if (self.count <= capacity) {
                    self.hits.append(Output.alloc, span) catch return;
                } else {
                    self.hits.items[(self.count - 1) % capacity] = span;
                }
                self.cached_end = self.count;
            }

            fn cachedHit(self: *const Smart, index: usize) ?Match {
                if (index == 0) return self.first;
                if (index == self.count - 1) return self.last;
                if (index >= self.cached_end or index < self.cached_end - self.hits.items.len) return null;
                const span = self.hits.items[index % capacity];
                return .{ .first = span.first, .last = span.last, .ordinal = index + 1 };
            }

            fn run(self: *Smart, search: *Search, older: bool, preferred: ?u64) !void {
                const t = search.terminal;
                const cols = try t.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
                var bar: c.GhosttyTerminalScrollbar = undefined;
                if (c.ghostty_terminal_get(t.handle, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &bar) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
                var selection: c.GhosttySelection = undefined;
                var anchor: ?u64 = if (preferred) |start| start + 1 else null;
                if (preferred == null and search.position != 0 and c.ghostty_terminal_get(t.handle, c.GHOSTTY_TERMINAL_DATA_SELECTION, &selection) == c.GHOSTTY_SUCCESS)
                    anchor = try t.screenOffset(selection.start, cols);
                if (self.revision == t.output.revision) {
                    if (self.count == 0) return search.restore();
                    if (anchor != null and search.position > 0 and search.position <= self.count) {
                        const current = self.count - search.position;
                        if (self.cachedHit(current)) |active| {
                            const index = if (older) (current + self.count - 1) % self.count else (current + 1) % self.count;
                            if (active.first == anchor.?) {
                                if (self.cachedHit(index)) |cached| return selectHit(search, cols, bar, cached);
                            }
                        }
                    }
                }
                self.hits.clearRetainingCapacity();
                self.* = .{ .pattern = self.pattern, .exact = self.exact, .older = older, .anchor = anchor, .hits = self.hits };
                for (0..bar.total) |y| {
                    var wrapped = false;
                    var pending: usize = 0;
                    for (0..cols) |x| {
                        const pos = y * cols + x;
                        const ref = try t.screenRef(pos, cols);
                        if (x == 0) {
                            var row: c.GhosttyRow = undefined;
                            if (c.ghostty_grid_ref_row(&ref, &row) != c.GHOSTTY_SUCCESS or c.ghostty_row_get(row, c.GHOSTTY_ROW_DATA_WRAP, &wrapped) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
                        }
                        var buf: [16]u32 = undefined;
                        var n: usize = 0;
                        const status = c.ghostty_grid_ref_graphemes(&ref, &buf, buf.len, &n);
                        if (status != c.GHOSTTY_SUCCESS and status != c.GHOSTTY_OUT_OF_SPACE) return error.SearchFailed;
                        if (n == 0) {
                            var cell: c.GhosttyCell = undefined;
                            var width: c.GhosttyCellWide = undefined;
                            if (c.ghostty_grid_ref_cell(&ref, &cell) != c.GHOSTTY_SUCCESS or c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_WIDE, &width) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
                            if (width != c.GHOSTTY_CELL_WIDE_SPACER_HEAD and width != c.GHOSTTY_CELL_WIDE_SPACER_TAIL) pending += 1;
                            continue;
                        }
                        while (pending > 0) : (pending -= 1) self.feed(' ', pos - pending);
                        const points = if (n <= buf.len) buf[0..n] else try Output.alloc.alloc(u32, n);
                        defer if (points.len > buf.len) Output.alloc.free(points);
                        if (status == c.GHOSTTY_OUT_OF_SPACE and c.ghostty_grid_ref_graphemes(&ref, points.ptr, points.len, &n) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
                        if (t.composition(points)) |sized| {
                            const view = std.unicode.Utf8View.init(sized.payload()) catch unreachable;
                            var it = view.iterator();
                            while (it.nextCodepoint()) |cp| self.feed(cp, pos);
                            continue;
                        }
                        for (points) |cp| self.feed(cp, pos);
                    }
                    if (!wrapped and y + 1 < bar.total) self.feed('\n', (y + 1) * cols - 1);
                }
                self.revision = t.output.revision;
                search.total = self.count;
                search.position = 0;
                if (self.count == 0) return search.restore();
                const hit = self.chosen orelse if (older) self.last.? else self.first.?;
                return selectHit(search, cols, bar, hit);
            }

            fn selectHit(search: *Search, cols: u16, bar: c.GhosttyTerminalScrollbar, hit: Match) !void {
                const t = search.terminal;
                const row = if (hit.first / cols < bar.offset) hit.first / cols else if (hit.last / cols >= bar.offset + bar.len) hit.last / cols + 1 - bar.len else bar.offset;
                if (row != bar.offset and c.ghostty_terminal_scroll_viewport(t.handle, .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, .value = .{ .row = row } }) != c.GHOSTTY_SUCCESS) return error.ScrollFailed;
                const selection = c.GhosttySelection{ .start = try t.refBoundary(try t.screenRef(hit.first, cols), true), .end = try t.refBoundary(try t.screenRef(hit.last, cols), false), .rectangle = false };
                if (c.ghostty_terminal_set(t.handle, c.GHOSTTY_TERMINAL_OPT_SELECTION, &selection) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
                search.position = search.total - hit.ordinal + 1;
            }
        };
        handle: c.GhosttySearch,
        terminal: Terminal,
        origin: c.GhosttyTrackedGridRef = null,
        origin_generation: u64,
        smart: ?Smart = null,
        searched_revision: ?u64 = null,
        total: usize = 0,
        position: usize = 0,

        pub fn init(terminal: Terminal) !Search {
            var handle: c.GhosttySearch = null;
            if (c.ghostty_search_new(null, &handle, terminal.handle) != c.GHOSTTY_SUCCESS)
                return error.SearchFailed;
            errdefer c.ghostty_search_free(handle);
            return .{ .handle = handle, .terminal = terminal, .origin_generation = terminal.screenGeneration(), .origin = try trackOrigin(terminal) };
        }

        fn trackOrigin(terminal: Terminal) !c.GhosttyTrackedGridRef {
            var origin: c.GhosttyTerminalScrollbar = undefined;
            if (c.ghostty_terminal_get(terminal.handle, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &origin) != c.GHOSTTY_SUCCESS)
                return error.SearchFailed;
            var ref: c.GhosttyTrackedGridRef = null;
            // A null anchor follows live output. Otherwise track the first
            // visible cell, since reflow and pruning change absolute row numbers.
            if (origin.total - origin.len != origin.offset) {
                const point = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_VIEWPORT, .value = .{ .coordinate = .{ .x = 0, .y = 0 } } };
                if (c.ghostty_terminal_grid_ref_track(terminal.handle, point, &ref) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
            }
            return ref;
        }

        // Only take ownership of the new viewport when searching it. Escape
        // before the first refresh must leave the new screen untouched.
        fn syncOrigin(self: *Search) !void {
            const generation = self.terminal.screenGeneration();
            if (generation == self.origin_generation) return;
            const next = try trackOrigin(self.terminal);
            if (self.origin != null) c.ghostty_tracked_grid_ref_free(self.origin);
            self.origin = next;
            self.origin_generation = generation;
            self.position = 0;
            self.total = 0;
            self.searched_revision = null;
        }

        pub fn deinit(self: *Search) void {
            if (self.origin != null) c.ghostty_tracked_grid_ref_free(self.origin);
            if (self.smart) |s| s.deinit();
            c.ghostty_search_free(self.handle);
            self.* = undefined;
        }

        pub fn restore(self: *Search) !void {
            if (self.terminal.screenGeneration() != self.origin_generation) return;
            self.terminal.clearSelection();
            if (self.origin == null) return self.terminal.scroll(.bottom);
            var point: c.GhosttyPointCoordinate = undefined;
            switch (c.ghostty_tracked_grid_ref_point(self.origin, c.GHOSTTY_POINT_TAG_SCREEN, &point)) {
                c.GHOSTTY_SUCCESS => {},
                c.GHOSTTY_NO_VALUE => return self.terminal.scroll(.top),
                else => return error.ScrollFailed,
            }
            const row = c.GhosttyTerminalScrollViewport{
                .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW,
                .value = .{ .row = point.y },
            };
            if (c.ghostty_terminal_scroll_viewport(self.terminal.handle, row) != c.GHOSTTY_SUCCESS)
                return error.ScrollFailed;
        }

        pub fn update(self: *Search, query: []const u8) !void {
            return self.updateAt(query, null);
        }

        fn updateAt(self: *Search, query: []const u8, preferred: ?u64) !void {
            return self.begin(query, true, preferred);
        }

        pub fn begin(self: *Search, query: []const u8, older: bool, preferred: ?u64) !void {
            if (query.len != 0) try self.syncOrigin();
            const smart = try Smart.init(query, self.terminal.output.padding != null);
            const needle = c.GhosttyString{ .ptr = query.ptr, .len = query.len };
            if (c.ghostty_search_set(self.handle, c.GHOSTTY_SEARCH_OPT_NEEDLE, if (smart == null) &needle else null) != c.GHOSTTY_SUCCESS) {
                if (smart) |s| s.deinit();
                return error.SearchFailed;
            }
            if (self.smart) |s| s.deinit();
            self.smart = smart;
            self.total = 0;
            self.position = 0;
            if (query.len == 0) return self.restore();
            if (self.smart) |*s| {
                try s.run(self, older, preferred);
                self.searched_revision = self.terminal.output.revision;
                return;
            }
            try self.move(older);
        }

        pub fn stale(self: *const Search) bool {
            return self.searched_revision != self.terminal.output.revision;
        }

        // Keep the current result when new output arrives, without advancing
        // the match as a keyboard navigation command would.
        pub fn refresh(self: *Search) !void {
            if (!self.stale()) return;
            try self.syncOrigin();
            const t = self.terminal;
            if (self.smart) |*s| {
                var selection: c.GhosttySelection = undefined;
                var start: ?u64 = null;
                if (self.position != 0 and c.ghostty_terminal_get(t.handle, c.GHOSTTY_TERMINAL_DATA_SELECTION, &selection) == c.GHOSTTY_SUCCESS)
                    start = try t.screenOffset(selection.start, try t.dimension(c.GHOSTTY_TERMINAL_DATA_COLS));
                try s.run(self, true, start);
            } else {
                if (c.ghostty_search_run(self.handle) != c.GHOSTTY_SUCCESS or
                    c.ghostty_search_get(self.handle, c.GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, &self.total) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
                var current: c.GhosttySelection = undefined;
                var index: usize = 0;
                if (self.total == 0) {
                    self.position = 0;
                    try self.restore();
                } else if (c.ghostty_search_get(self.handle, c.GHOSTTY_SEARCH_DATA_SELECTED_MATCH, &current) == c.GHOSTTY_SUCCESS and
                    c.ghostty_search_get(self.handle, c.GHOSTTY_SEARCH_DATA_SELECTED_INDEX, &index) == c.GHOSTTY_SUCCESS)
                {
                    if (c.ghostty_terminal_set(t.handle, c.GHOSTTY_TERMINAL_OPT_SELECTION, &current) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
                    self.position = index + 1;
                } else return self.move(true);
            }
            self.searched_revision = t.output.revision;
        }

        pub fn move(self: *Search, older: bool) !void {
            try self.syncOrigin();
            if (self.smart) |*s| {
                try s.run(self, older, null);
                self.searched_revision = self.terminal.output.revision;
                return;
            }
            if (c.ghostty_search_run(self.handle) != c.GHOSTTY_SUCCESS or
                c.ghostty_search_get(self.handle, c.GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, &self.total) != c.GHOSTTY_SUCCESS)
                return error.SearchFailed;
            self.searched_revision = self.terminal.output.revision;
            if (self.total == 0) {
                self.position = 0;
                return self.restore();
            }
            const result = if (older) c.ghostty_search_select_next(self.handle) else c.ghostty_search_select_prev(self.handle);
            var selection: c.GhosttySelection = undefined;
            var index: usize = 0;
            if (result != c.GHOSTTY_SUCCESS or
                c.ghostty_search_get(self.handle, c.GHOSTTY_SEARCH_DATA_SELECTED_MATCH, &selection) != c.GHOSTTY_SUCCESS or
                c.ghostty_search_get(self.handle, c.GHOSTTY_SEARCH_DATA_SELECTED_INDEX, &index) != c.GHOSTTY_SUCCESS or
                c.ghostty_terminal_set(self.terminal.handle, c.GHOSTTY_TERMINAL_OPT_SELECTION, &selection) != c.GHOSTTY_SUCCESS)
                return error.SearchFailed;
            self.position = index + 1;
        }

        pub const Extent = enum { character, word, token, line };

        fn target(self: *Search, edge: u64, cols: u16, back: bool, extent: Extent, breaks: []const u32, limit: usize) !?u64 {
            const t = self.terminal;
            const delta: u64 = if (extent == .line) cols else 1;
            if (back and edge < delta) return null;
            var pos = if (back) edge - delta else edge + delta;
            if (extent == .character) {
                // Unwritten padding and wide wrap spacers aren't characters.
                // Leave intervening newlines and positional spaces to formatRange.
                var remaining = limit;
                while (true) {
                    const ref = t.screenRef(pos, cols) catch return null;
                    if (pos % cols == (if (back) cols - 1 else @as(u16, 0))) {
                        const previous = if (back) ref else try t.screenRef(pos - 1, cols);
                        var row: c.GhosttyRow = undefined;
                        var wrapped = false;
                        if (c.ghostty_grid_ref_row(&previous, &row) != c.GHOSTTY_SUCCESS or
                            c.ghostty_row_get(row, c.GHOSTTY_ROW_DATA_WRAP, &wrapped) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
                        if (!wrapped) {
                            if (remaining <= 1) return null;
                            remaining -= 1;
                        }
                    }
                    var cell: c.GhosttyCell = undefined;
                    var cp: u32 = 0;
                    if (c.ghostty_grid_ref_cell(&ref, &cell) != c.GHOSTTY_SUCCESS or
                        c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_CODEPOINT, &cp) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
                    if (cp != 0 and t.composedWidth(ref) != 0)
                        return try t.screenOffset(try t.refBoundary(ref, back), cols);
                    if (back and pos == 0) return null;
                    pos = if (back) pos - 1 else pos + 1;
                }
            }
            const first = t.screenRef(pos, cols) catch return null;
            if (extent == .line) return try t.screenOffset(try t.refBoundary(first, back), cols);
            const row = try t.rowAt(first, cols);
            return t.wordEdge(pos, cols, row, back, if (extent == .token) &whitespace else breaks, limit);
        }

        fn sameFolded(a: []const u8, b: []const u8) bool {
            var left = (std.unicode.Utf8View.init(a) catch return false).iterator();
            var right = (std.unicode.Utf8View.init(b) catch return false).iterator();
            while (left.nextCodepoint()) |cp| {
                if (Smart.fold(cp) != Smart.fold(right.nextCodepoint() orelse return false)) return false;
            }
            return right.nextCodepoint() == null;
        }

        pub fn extendQuery(self: *Search, a: std.mem.Allocator, back: bool, extent: Extent, breaks: []const u32, limit: usize, query: []const u8) !?[]u8 {
            if (self.position == 0) return null;
            const t = self.terminal;
            var range: c.GhosttySelection = undefined;
            if (c.ghostty_terminal_get(t.handle, c.GHOSTTY_TERMINAL_DATA_SELECTION, &range) != c.GHOSTTY_SUCCESS or range.rectangle) return null;
            const cols = try t.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
            const edge = try t.screenOffset(try t.refBoundary(if (back) range.start else range.end, back), cols);
            const end = try self.target(edge, cols, back, extent, breaks, limit) orelse return null;
            const original = range;
            if (back) range.start = try t.screenRef(end, cols) else range.end = try t.screenRef(end, cols);
            const start = try t.screenOffset(range.start, cols);
            var expanded = try t.formatCells(a, range, false);
            errdefer a.free(expanded);
            // Preserve typed case without dropping the rest of a partially
            // matched grapheme or OSC 66 composition. Folded UTF-8 can shrink.
            if (query.len != 0 and !(if (back) std.mem.endsWith(u8, expanded, query) else std.mem.startsWith(u8, expanded, query))) {
                const matched = try t.formatCells(a, original, false);
                defer a.free(matched);
                const intact = if (back) std.mem.endsWith(u8, expanded, matched) else std.mem.startsWith(u8, expanded, matched);
                if (intact and sameFolded(matched, query)) {
                    const extra = expanded.len - matched.len;
                    const adjusted = if (back)
                        try std.mem.concat(a, u8, &.{ expanded[0..extra], query })
                    else
                        try std.mem.concat(a, u8, &.{ query, expanded[matched.len..] });
                    a.free(expanded);
                    expanded = adjusted;
                }
            }
            if (expanded.len == 0 or expanded.len > limit) {
                a.free(expanded);
                return null;
            }
            {
                const previous = self.position;
                try self.updateAt(expanded, start);
                if (self.smart != null) return expanded;
                while (self.position < @min(previous, self.total)) {
                    var selected: c.GhosttySelection = undefined;
                    if (c.ghostty_terminal_get(t.handle, c.GHOSTTY_TERMINAL_DATA_SELECTION, &selected) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
                    if (try t.screenOffset(selected.start, cols) <= start) break;
                    try self.move(true);
                }
            }
            return expanded;
        }
    };

    pub const Scroll = union(enum) {
        lines: i32,
        page_up,
        page_down,
        prompts: i32,
        top,
        bottom,
    };

    pub fn scroll(self: Terminal, action: Scroll) !void {
        if (action == .bottom) {
            var active = false;
            if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_VIEWPORT_ACTIVE, &active) == c.GHOSTTY_SUCCESS and active)
                return;
        }
        const request: c.GhosttyTerminalScrollViewport = switch (action) {
            .top => .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP },
            .bottom => .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM },
            .prompts => |n| .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA_PROMPT, .value = .{ .delta_prompt = n } },
            .lines => |n| .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, .value = .{ .delta = n } },
            .page_up, .page_down => blk: {
                const rows: i32 = try self.dimension(c.GHOSTTY_TERMINAL_DATA_ROWS);
                break :blk .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, .value = .{ .delta = if (action == .page_up) -rows else rows } };
            },
        };
        if (c.ghostty_terminal_scroll_viewport(self.handle, request) != c.GHOSTTY_SUCCESS)
            return error.ScrollFailed;
    }

    pub fn insertionCell(self: Terminal) !Cell {
        var cell: Cell = undefined;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &cell.x) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cell.y) != c.GHOSTTY_SUCCESS)
            return error.CursorUnavailable;
        return cell;
    }

    pub fn cursor(self: Terminal) !?Cell {
        var visible = false;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &visible) != c.GHOSTTY_SUCCESS)
            return error.CursorUnavailable;
        if (!visible) return null;
        const cell = try self.insertionCell();
        var ref: c.GhosttyGridRef = undefined;
        const active = c.GhosttyPoint{
            .tag = c.GHOSTTY_POINT_TAG_ACTIVE,
            .value = .{ .coordinate = .{ .x = cell.x, .y = cell.y } },
        };
        if (c.ghostty_terminal_grid_ref(self.handle, active, &ref) != c.GHOSTTY_SUCCESS)
            return error.CursorUnavailable;
        var pos: c.GhosttyPointCoordinate = undefined;
        const status = c.ghostty_terminal_point_from_grid_ref(self.handle, &ref, c.GHOSTTY_POINT_TAG_VIEWPORT, &pos);
        if (status == c.GHOSTTY_NO_VALUE) return null;
        if (status != c.GHOSTTY_SUCCESS) return error.CursorUnavailable;
        if (pos.y >= try self.dimension(c.GHOSTTY_TERMINAL_DATA_ROWS)) return null;
        return .{ .x = pos.x, .y = @intCast(pos.y) };
    }
    pub const Range = struct { start: Cell, end: Cell, rectangle: bool = false };
    pub const Source = union(enum) {
        scrollback,
        visible,
        active_selection,
        command_output,
        selected: Range,
    };

    fn dimension(self: Terminal, key: c.GhosttyTerminalData) !u16 {
        var size: u16 = 0;
        if (c.ghostty_terminal_get(self.handle, key, &size) != c.GHOSTTY_SUCCESS or size == 0)
            return error.InvalidGeometry;
        return size;
    }

    fn viewportRef(self: Terminal, cell: Cell) !c.GhosttyGridRef {
        if (cell.x >= try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS) or
            cell.y >= try self.dimension(c.GHOSTTY_TERMINAL_DATA_ROWS)) return error.InvalidCell;
        var ref: c.GhosttyGridRef = undefined;
        const point = c.GhosttyPoint{
            .tag = c.GHOSTTY_POINT_TAG_VIEWPORT,
            .value = .{ .coordinate = .{ .x = cell.x, .y = cell.y } },
        };
        if (c.ghostty_terminal_grid_ref(self.handle, point, &ref) != c.GHOSTTY_SUCCESS)
            return error.InvalidCell;
        return ref;
    }

    pub fn wraps(self: Terminal, y: u16) !bool {
        return rowWraps(try self.viewportRef(.{ .x = 0, .y = y }));
    }

    pub fn followsGlyph(self: Terminal, prev: grid.Glyph, next: grid.Glyph) !bool {
        const end = @as(u32, prev.x) + prev.columns;
        // The grid can emit a linked spacer for the tail of a wide glyph.
        if (next.y == prev.y) return next.x > prev.x and next.x <= end;
        return next.x == 0 and next.y == @as(u32, prev.y) + 1 and
            end == try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS) and try self.wraps(prev.y);
    }

    fn rowWraps(ref: c.GhosttyGridRef) !bool {
        var row: c.GhosttyRow = undefined;
        var wrapped = false;
        if (c.ghostty_grid_ref_row(&ref, &row) != c.GHOSTTY_SUCCESS or c.ghostty_row_get(row, c.GHOSTTY_ROW_DATA_WRAP, &wrapped) != c.GHOSTTY_SUCCESS)
            return error.InvalidCell;
        return wrapped;
    }

    pub fn isWebLink(uri: []const u8) bool {
        const prefix: usize = if (std.ascii.startsWithIgnoreCase(uri, "https://")) 8 else if (std.ascii.startsWithIgnoreCase(uri, "http://")) 7 else return false;
        if (uri.len <= prefix or std.mem.indexOfScalar(u8, "/?#:", uri[prefix]) != null) return false;
        for (uri) |ch| if (ch <= 32 or ch == 127 or ch == '\\' or ch == '"') return false;
        return true;
    }

    // The URI getter omits the OSC 8 id. VT export of a single cell retains
    // it even after scrolling. Reuse the formatter for one frozen viewport.
    pub const LinkIds = struct {
        fmt: c.GhosttyFormatter = null,
        small: [512]u8 = undefined,
        overflow: std.ArrayList(u8) = .empty,

        pub fn deinit(self: *LinkIds) void {
            if (self.fmt != null) c.ghostty_formatter_free(self.fmt);
            self.overflow.deinit(Output.alloc);
        }

        // Borrowed until the next read.
        pub fn read(self: *LinkIds, term: Terminal, cell: Cell) !?[]const u8 {
            const id = try self.readRef(term, try term.boundary(cell, true)) orelse return null;
            return term.output.osc_colors.long.values.get(id) orelse id;
        }

        fn readRef(self: *LinkIds, term: Terminal, pos: c.GhosttyGridRef) !?[]const u8 {
            if (self.fmt == null) {
                const emit: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_VT;
                const extras: u32 = 0;
                const trim = false;
                if (c.ghostty_formatter_terminal_new(null, &self.fmt, term.handle) != c.GHOSTTY_SUCCESS or
                    c.ghostty_formatter_set(self.fmt, c.GHOSTTY_FORMATTER_OPT_EMIT, &emit) != c.GHOSTTY_SUCCESS or
                    c.ghostty_formatter_set(self.fmt, c.GHOSTTY_FORMATTER_OPT_TRIM, &trim) != c.GHOSTTY_SUCCESS or
                    c.ghostty_formatter_set(self.fmt, c.GHOSTTY_FORMATTER_OPT_EXTRAS, &extras) != c.GHOSTTY_SUCCESS)
                    return error.FormatFailed;
            }
            const selection = c.GhosttySelection{ .start = pos, .end = pos, .rectangle = false };
            if (c.ghostty_formatter_set(self.fmt, c.GHOSTTY_FORMATTER_OPT_SELECTION, &selection) != c.GHOSTTY_SUCCESS)
                return error.FormatFailed;
            var len: usize = 0;
            var buf: []u8 = if (self.overflow.items.len != 0) self.overflow.items else &self.small;
            var status = c.ghostty_formatter_format_buf(self.fmt, buf.ptr, buf.len, &len);
            if (status == c.GHOSTTY_OUT_OF_SPACE) {
                try self.overflow.resize(Output.alloc, len);
                buf = self.overflow.items;
                status = c.ghostty_formatter_format_buf(self.fmt, buf.ptr, buf.len, &len);
            }
            if (status != c.GHOSTTY_SUCCESS) return error.FormatFailed;
            const marker = "\x1b]8;id=";
            const start = std.mem.indexOf(u8, buf[0..len], marker) orelse return null;
            const rest = buf[start + marker.len .. len];
            const end = std.mem.indexOfScalar(u8, rest, ';') orelse return null;
            return if (end == 0) null else rest[0..end];
        }
    };

    pub fn explicitLinkAt(self: Terminal, a: std.mem.Allocator, cell: Cell) !?[]u8 {
        const ref = try self.boundary(cell, true);
        var len: usize = 0;
        const status = c.ghostty_grid_ref_hyperlink_uri(&ref, null, 0, &len);
        if (status == c.GHOSTTY_OUT_OF_SPACE) {
            const uri = try a.alloc(u8, len);
            errdefer a.free(uri);
            if (c.ghostty_grid_ref_hyperlink_uri(&ref, uri.ptr, uri.len, &len) != c.GHOSTTY_SUCCESS or len != uri.len or
                !std.unicode.utf8ValidateSlice(uri) or std.mem.indexOfScalar(u8, uri, 0) != null) return error.InvalidLink;
            if (self.output.osc_colors.long.values.get(uri)) |full| {
                const result = try a.dupe(u8, full);
                a.free(uri);
                return result;
            }
            return uri;
        }
        if (status != c.GHOSTTY_SUCCESS) return error.InvalidCell;
        return null;
    }

    pub fn linkAt(self: Terminal, a: std.mem.Allocator, cell: Cell) !?[]u8 {
        if (try self.explicitLinkAt(a, cell)) |uri| return uri;
        const logical = try self.linkLine(a, cell.y);
        defer a.free(logical.bytes);
        defer if (logical.offsets) |map| a.free(map);
        if (cell.x >= logical.cols) return null;
        const index = logical.offset(cell);
        const line = logical.bytes;
        var left = index;
        while (left > 0 and std.mem.indexOfScalar(u8, separators, line[left - 1]) == null) left -= 1;
        while (left <= index and left < line.len) {
            if (logical.startingAt(left)) |uri| {
                if (index < left + uri.len) return try a.dupe(u8, uri);
                left += uri.len;
            } else left += 1;
        }
        return null;
    }

    const separators = " <>\x60{}";
    const link_prefixes = [_][]const u8{ "https://", "http://", "www.", "mailto:", "ftp://", "file:", "ssh:", "git://", "tel:", "magnet:", "ipfs://", "ipns://", "gemini://", "gopher://", "news:" };
    pub fn linkInitial(ch: u16) bool {
        if (ch >= 128) return false;
        const initial = std.ascii.toLower(@intCast(ch));
        inline for (link_prefixes) |prefix| if (initial == prefix[0]) return true;
        return false;
    }
    pub const LinkLine = struct {
        bytes: []u8,
        offsets: ?[]usize,
        first: u16,
        last: u16,
        cols: u16,

        pub fn offset(self: LinkLine, cell: Cell) usize {
            const i = @as(usize, cell.y - self.first) * self.cols + cell.x;
            return if (self.offsets) |map| map[i] else i;
        }

        pub fn startingAt(self: LinkLine, left: usize) ?[]const u8 {
            const line = self.bytes;
            if (left >= line.len or !linkInitial(line[left])) return null;
            if (left > 0 and std.ascii.isAlphanumeric(line[left - 1])) return null;
            const prefix = for (link_prefixes) |p| {
                if (std.ascii.startsWithIgnoreCase(line[left..], p)) break p;
            } else return null;
            const start = left + prefix.len;
            var right = start;
            var groups: [32]u8 = undefined;
            var depth: usize = 0;
            var group_start = start;
            while (right < line.len) : (right += 1) {
                const ch = line[right];
                if (std.mem.indexOfScalar(u8, separators, ch) != null) break;
                if (ch == 127 or ch == '\\' or ch <= 32) return null;
                if (depth > 0 and groups[depth - 1] == '"' and ch != '"') continue;
                if (ch == '(' or ch == '[' or (ch == '"' and (depth == 0 or groups[depth - 1] != '"'))) {
                    if (depth == 0) group_start = right;
                    if (depth == groups.len) return null;
                    groups[depth] = if (ch == '(') ')' else if (ch == '[') ']' else '"';
                    depth += 1;
                } else if (ch == ')' or ch == ']' or ch == '"') {
                    if (depth == 0 or groups[depth - 1] != ch or right == group_start + 1) break;
                    depth -= 1;
                }
            }
            if (depth != 0) right = group_start;
            const body = std.mem.trimEnd(u8, line[start..right], ".,;:!?");
            const unquoted = std.mem.trimEnd(u8, body, "'");
            right = start + unquoted.len;
            if (body.len != unquoted.len and std.mem.countScalar(u8, unquoted, '\'') % 2 == 1) {
                right += 1;
            } else {
                right = start + std.mem.trimEnd(u8, unquoted, ".,;:!?").len;
            }
            if (right <= start) return null;
            if (prefix[0] == 'h' and std.mem.indexOfScalar(u8, "/?#:", line[start]) != null) return null;
            return line[left..right];
        }
    };

    pub fn linkLine(self: Terminal, a: std.mem.Allocator, y: u16) !LinkLine {
        const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
        const rows = try self.dimension(c.GHOSTTY_TERMINAL_DATA_ROWS);
        if (y >= rows) return error.InvalidCell;
        var first = y;
        var last = y;
        while (first > 0 and try self.wraps(first - 1)) first -= 1;
        while (last + 1 < rows and try self.wraps(last)) last += 1;
        const count_cells = @as(usize, last - first + 1) * cols;
        const offsets = if (self.output.padding != null) try a.alloc(usize, count_cells) else null;
        errdefer if (offsets) |map| a.free(map);
        var line = try std.ArrayList(u8).initCapacity(a, count_cells);
        errdefer line.deinit(a);
        var tail: u16 = 0;
        var head: usize = 0;
        var has_links = false;
        for (0..count_cells) |i| {
            const pos = try self.viewportRef(.{ .x = @intCast(i % cols), .y = @intCast(first + i / cols) });
            if (i % cols == 0) {
                var row: c.GhosttyRow = undefined;
                if (c.ghostty_grid_ref_row(&pos, &row) != c.GHOSTTY_SUCCESS or
                    c.ghostty_row_get(row, c.GHOSTTY_ROW_DATA_HYPERLINK, &has_links) != c.GHOSTTY_SUCCESS)
                    return error.InvalidCell;
            }
            if (has_links) {
                var raw: c.GhosttyCell = undefined;
                var linked = false;
                if (c.ghostty_grid_ref_cell(&pos, &raw) != c.GHOSTTY_SUCCESS or
                    c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_HAS_HYPERLINK, &linked) != c.GHOSTTY_SUCCESS)
                    return error.InvalidCell;
                if (linked) {
                    // Reject a plain URL crossing an explicit link, just as
                    // for a non-ASCII cell. Never launch a truncated prefix.
                    if (offsets) |map| map[i] = line.items.len;
                    try line.append(a, 127);
                    tail = 0;
                    continue;
                }
            }
            var cp: [64]u32 = undefined;
            var count: usize = 0;
            const result = c.ghostty_grid_ref_graphemes(&pos, &cp, if (offsets == null) 1 else cp.len, &count);
            if (offsets) |map| {
                map[i] = line.items.len;
                if (result == c.GHOSTTY_SUCCESS) if (self.composition(cp[0..count])) |sized| {
                    if (sized.columns == 0 and tail > 0) {
                        map[i] = head;
                        tail -= 1;
                        continue;
                    }
                    // Spacers before an automatic wrap carry no URL text.
                    if (sized.columns == 0) continue;
                    {
                        head = line.items.len;
                        tail = sized.columns - 1;
                        const payload = sized.payload();
                        if (line.items.len > 64 * 1024 * 1024) return error.TextTooLarge;
                        for (payload) |byte| {
                            if (byte >= 127) {
                                try line.append(a, 127);
                                break;
                            }
                        } else try line.appendSlice(a, payload);
                        continue;
                    }
                };
                tail = 0;
            }
            // Reject mixed tokens instead of opening a truncated ASCII prefix.
            try line.append(a, if (result != c.GHOSTTY_SUCCESS or count > 1 or (count == 1 and cp[0] >= 127))
                127
            else if (count == 0 or cp[0] <= 32)
                ' '
            else
                @intCast(cp[0]));
        }
        return .{ .bytes = try line.toOwnedSlice(a), .offsets = offsets, .first = first, .last = last, .cols = cols };
    }

    fn composition(self: Terminal, points: []const u32) ?grid.Sized {
        const p = self.output.padding orelse return null;
        if (!std.mem.startsWith(u32, points, &p.points)) return null;
        var raw: [grid.Sized.max_len]u8 = undefined;
        var len: usize = 0;
        for (points) |cp| {
            if (raw.len - len < 4) break;
            len += std.unicode.utf8Encode(@intCast(cp), raw[len..]) catch return null;
        }
        return grid.Sized.decode(raw[0..len], grid.Compositions.prefix(self.output.compositions));
    }

    pub fn hitTest(self: Terminal, x: u16, y: u16) !Cell {
        return .{
            .x = @min(x, try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS) - 1),
            .y = @min(y, try self.dimension(c.GHOSTTY_TERMINAL_DATA_ROWS) - 1),
        };
    }

    fn boundary(self: Terminal, cell: Cell, first: bool) !c.GhosttyGridRef {
        const ref = try self.viewportRef(cell);
        return self.refBoundary(ref, first);
    }

    // null is ordinary text, zero is a spacer, positive widths are heads.
    fn composedWidth(self: Terminal, ref: c.GhosttyGridRef) ?u16 {
        const marker = &(self.output.padding orelse return null).points;
        var points: [64]u32 = undefined;
        var n: usize = 0;
        if (c.ghostty_grid_ref_graphemes(&ref, &points, points.len, &n) != c.GHOSTTY_SUCCESS or
            !std.mem.startsWith(u32, points[0..n], marker)) return null;
        if (n == marker.len) return 0;
        const flags = points[marker.len];
        if (flags == 0xe0108) return (self.composition(points[0..n]) orelse return null).columns;
        if (flags < 0xe0101 or flags > 0xe010f) return null;
        return @intCast(flags & 7);
    }

    fn compositionEdge(self: Terminal, ref: c.GhosttyGridRef, first: bool, initial: u16) !c.GhosttyGridRef {
        const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
        const at = try self.screenOffset(ref, cols);
        const row = try self.rowAt(ref, cols);
        var head = at;
        var span = initial;
        // Only contiguous spacers in the same logical line belong to the
        // head. An overwrite can detach the remainder of a composition.
        while (span == 0) {
            if (head <= row.first or at - head >= 127) return ref;
            head -= 1;
            span = self.composedWidth(try self.screenRef(head, cols)) orelse return ref;
        }
        if (at - head >= span) return ref;
        if (first) return self.screenRef(head, cols);
        var end = at;
        while (end < row.last and end + 1 - head < span) {
            if (self.composedWidth(try self.screenRef(end + 1, cols)) != 0) break;
            end += 1;
        }
        return self.screenRef(end, cols);
    }

    fn refBoundary(self: Terminal, ref: c.GhosttyGridRef, first: bool) !c.GhosttyGridRef {
        if (self.composedWidth(ref)) |span| return self.compositionEdge(ref, first, span);
        var raw: c.GhosttyCell = undefined;
        var width: c.GhosttyCellWide = undefined;
        if (c.ghostty_grid_ref_cell(&ref, &raw) != c.GHOSTTY_SUCCESS or
            c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &width) != c.GHOSTTY_SUCCESS)
            return error.InvalidCell;
        if ((first and width == c.GHOSTTY_CELL_WIDE_SPACER_TAIL) or (!first and width == c.GHOSTTY_CELL_WIDE_WIDE)) {
            const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
            const offset = try self.screenOffset(ref, cols);
            return self.screenRef(if (first) offset -| 1 else offset + 1, cols);
        }
        return ref;
    }

    pub fn select(self: Terminal, anchor: Cell, tip: Cell) !void {
        try self.selectRange(.{ .start = anchor, .end = tip });
    }

    fn selectionFor(self: Terminal, range: Range) !c.GhosttySelection {
        const anchor = range.start;
        const tip = range.end;
        // Preserve column boundaries. Wide cells are resolved per row.
        if (range.rectangle) return .{
            .start = try self.viewportRef(.{ .x = @min(anchor.x, tip.x), .y = @min(anchor.y, tip.y) }),
            .end = try self.viewportRef(.{ .x = @max(anchor.x, tip.x), .y = @max(anchor.y, tip.y) }),
            .rectangle = true,
        };
        const reverse = anchor.y > tip.y or (anchor.y == tip.y and anchor.x > tip.x);
        return .{
            .start = try self.boundary(if (reverse) tip else anchor, true),
            .end = try self.boundary(if (reverse) anchor else tip, false),
            .rectangle = false,
        };
    }

    pub fn selectRange(self: Terminal, range: Range) !void {
        const selection = try self.selectionFor(range);
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_SELECTION, &selection) != c.GHOSTTY_SUCCESS)
            return error.SelectionFailed;
    }

    pub const whitespace = [_]u32{ ' ', 9, 10, 11, 12, 13, 0x85, 0xa0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 };
    pub const word_breaks = whitespace ++ [_]u32{ ',', '│', '`', '|', ':', '"', '\'', '(', ')', '[', ']', '{', '}', '<', '>' };

    fn nearestWord(self: Terminal, start: Cell, end: Cell, breaks: []const u32) !?c.GhosttySelection {
        return self.wordBetween(try self.boundary(start, true), try self.boundary(end, true), breaks);
    }

    fn compositionAt(self: Terminal, ref: c.GhosttyGridRef, cp: u32) ?grid.Sized {
        if (cp != 0xa0 or self.output.padding == null) return null;
        var points: [64]u32 = undefined;
        var n: usize = 0;
        if (c.ghostty_grid_ref_graphemes(&ref, &points, points.len, &n) != c.GHOSTTY_SUCCESS) return null;
        return self.composition(points[0..n]);
    }

    // Double-click stops at either boundary. Forward search extension can
    // consume a leading run of delimiters or spaces and the following word.
    fn wordEdge(t: Terminal, start: u64, cols: u16, row: Span, back: bool, breaks: []const u32, search_limit: ?usize) !?u64 {
        var pos = start;
        var remaining = search_limit orelse std.math.maxInt(usize);
        const include_next = search_limit != null and !back;
        const Class = enum { space, delimiter, text };
        var current: ?Class = null;
        var last: ?u64 = null;
        while (true) {
            const ref = try t.screenRef(pos, cols);
            var raw: c.GhosttyCell = undefined;
            var cp: u32 = 0;
            if (c.ghostty_grid_ref_cell(&ref, &raw) != c.GHOSTTY_SUCCESS or
                c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_CODEPOINT, &cp) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
            var width: c.GhosttyCellWide = undefined;
            if (c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &width) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
            var skip = width == c.GHOSTTY_CELL_WIDE_SPACER_HEAD or width == c.GHOSTTY_CELL_WIDE_SPACER_TAIL;
            if (t.compositionAt(ref, cp)) |sized| {
                var it = (std.unicode.Utf8View.init(sized.payload()) catch return error.InvalidCell).iterator();
                if (it.nextCodepoint()) |first_cp| cp = first_cp else skip = true;
            }
            if (!skip) {
                if (cp == 0) break;
                const class: Class = if (std.mem.indexOfScalar(u32, &whitespace, cp) != null) .space else if (std.mem.indexOfScalar(u32, breaks, cp) != null) .delimiter else .text;
                if (current != null and class != current and !(include_next and class == .text)) break;
                // Each displayed head contributes at least one UTF-8 byte.
                if (remaining == 0) return null;
                remaining -= 1;
                current = class;
                last = pos;
            }
            if ((back and pos <= row.first) or (!back and pos >= row.last)) break;
            pos = if (back) pos - 1 else pos + 1;
        }
        const head = last orelse return null;
        if (back) return head;
        return try t.screenOffset(try t.refBoundary(try t.screenRef(head, cols), false), cols);
    }

    fn wordBetween(self: Terminal, start: c.GhosttyGridRef, end: c.GhosttyGridRef, breaks: []const u32) !?c.GhosttySelection {
        const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
        const pos = try self.screenOffset(start, cols);
        const row = try self.rowAt(start, cols);
        if (try self.wordEdge(pos, cols, row, true, breaks, null)) |left| {
            if (try self.wordEdge(pos, cols, row, false, breaks, null)) |right| {
                return .{ .start = try self.screenRef(left, cols), .end = try self.screenRef(right, cols), .rectangle = false };
            }
        }
        // A drag can land in unused cells. Keep Ghostty's nearest-word
        // fallback for that case.
        const options = c.GhosttyTerminalSelectWordBetweenOptions{
            .size = @sizeOf(c.GhosttyTerminalSelectWordBetweenOptions),
            .start = start,
            .end = end,
            .boundary_codepoints = breaks.ptr,
            .boundary_codepoints_len = breaks.len,
        };
        var selection: c.GhosttySelection = undefined;
        const result = c.ghostty_terminal_select_word_between(self.handle, &options, &selection);
        if (result == c.GHOSTTY_NO_VALUE) return null;
        if (result != c.GHOSTTY_SUCCESS) return error.SelectionFailed;
        return selection;
    }

    pub fn selectWords(self: Terminal, anchor: Cell, tip: Cell, breaks: []const u32) !void {
        const reverse = anchor.y > tip.y or (anchor.y == tip.y and anchor.x > tip.x);
        const first = if (reverse) tip else anchor;
        const last = if (reverse) anchor else tip;
        var selection = try self.nearestWord(first, last, breaks) orelse return self.clearSelection();
        if (!std.meta.eql(first, last)) {
            const tail = try self.nearestWord(last, first, breaks) orelse return self.clearSelection();
            selection.end = tail.end;
        }
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_SELECTION, &selection) != c.GHOSTTY_SUCCESS)
            return error.SelectionFailed;
    }

    // Screen offsets include history. Recompute references on every gesture
    // update because a write or resize can invalidate a GhosttyGridRef.
    fn screenOffset(self: Terminal, ref: c.GhosttyGridRef, cols: u16) !u64 {
        var point: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_terminal_point_from_grid_ref(self.handle, &ref, c.GHOSTTY_POINT_TAG_SCREEN, &point) != c.GHOSTTY_SUCCESS)
            return error.InvalidCell;
        return @as(u64, point.y) * cols + point.x;
    }

    fn screenRef(self: Terminal, offset: u64, cols: u16) !c.GhosttyGridRef {
        const point = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{
            .x = @intCast(offset % cols),
            .y = std.math.cast(u32, offset / cols) orelse return error.InvalidCell,
        } } };
        var ref: c.GhosttyGridRef = undefined;
        if (c.ghostty_terminal_grid_ref(self.handle, point, &ref) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
        return ref;
    }

    const Span = struct { first: u64, last: u64 };

    fn logicalRow(self: Terminal, cell: Cell, cols: u16) !Span {
        return self.rowAt(try self.viewportRef(cell), cols);
    }

    fn rowAt(self: Terminal, ref: c.GhosttyGridRef, cols: u16) !Span {
        const options = c.GhosttyTerminalSelectLineOptions{
            .size = @sizeOf(c.GhosttyTerminalSelectLineOptions),
            .ref = ref,
            .whitespace = &whitespace,
            .whitespace_len = 0,
            .semantic_prompt_boundary = false,
        };
        var selection: c.GhosttySelection = undefined;
        const status = c.ghostty_terminal_select_line(self.handle, &options, &selection);
        if (status != c.GHOSTTY_SUCCESS and status != c.GHOSTTY_NO_VALUE) return error.SelectionFailed;
        const start = try self.screenOffset(if (status == c.GHOSTTY_SUCCESS) selection.start else ref, cols);
        const end = try self.screenOffset(if (status == c.GHOSTTY_SUCCESS) selection.end else ref, cols);
        return .{ .first = start - start % cols, .last = end - end % cols + cols - 1 };
    }

    fn quotedSpan(self: Terminal, row: Span, at: u64, cols: u16) !?Span {
        var open = [_]?u64{ null, null };
        var best: ?Span = null;
        var pos = row.first;
        while (pos <= row.last) : (pos += 1) {
            if (pos > at and open[0] == null and open[1] == null) break;
            const ref = try self.screenRef(pos, cols);
            var raw: c.GhosttyCell = undefined;
            var cp: u32 = 0;
            if (c.ghostty_grid_ref_cell(&ref, &raw) != c.GHOSTTY_SUCCESS or
                c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_CODEPOINT, &cp) != c.GHOSTTY_SUCCESS)
                return error.InvalidCell;
            if (self.compositionAt(ref, cp)) |sized| {
                // A multi-character composition is indivisible. Treat it as
                // a delimiter only when the entire payload is one quote.
                const payload = sized.payload();
                if (payload.len != 1) continue;
                cp = payload[0];
            }
            const i: usize = switch (cp) {
                '\'' => 0,
                '"' => 1,
                else => continue,
            };
            if (open[i]) |left| {
                open[i] = null;
                if (left < at and at < pos and (best == null or left >= best.?.first)) {
                    const opening = try self.screenRef(left, cols);
                    const tail = try self.screenOffset(try self.refBoundary(opening, false), cols);
                    if (tail < at) best = .{ .first = tail + 1, .last = pos - 1 };
                }
            } else if (pos < at) open[i] = pos;
        }
        return best;
    }

    pub fn selectRows(self: Terminal, anchor: Cell, tip: Cell, quote: bool, breaks: []const u32) !bool {
        const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
        var span = try self.logicalRow(anchor, cols);
        const at = try self.screenOffset(try self.boundary(anchor, true), cols);
        const target = try self.screenOffset(try self.boundary(tip, true), cols);
        const inner = if (quote) try self.quotedSpan(span, at, cols) else null;
        if (inner) |content| span = content;
        if (target < span.first or target > span.last) {
            if (inner != null) {
                if (try self.nearestWord(tip, anchor, breaks)) |word| {
                    if (target < span.first) {
                        span.first = @min(span.first, try self.screenOffset(word.start, cols));
                    } else {
                        span.last = @max(span.last, try self.screenOffset(word.end, cols));
                    }
                }
            } else {
                const tail = try self.logicalRow(tip, cols);
                span.first = @min(span.first, tail.first);
                span.last = @max(span.last, tail.last);
            }
        }
        const selection = c.GhosttySelection{
            .start = try self.screenRef(span.first, cols),
            .end = try self.screenRef(span.last, cols),
            .rectangle = false,
        };
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_SELECTION, &selection) != c.GHOSTTY_SUCCESS)
            return error.SelectionFailed;
        return inner != null;
    }

    pub const Unit = enum { cell, block, word, token, row };

    fn farther(a: u64, b: u64, target: u64) u64 {
        const low = @min(a, b);
        const high = @max(a, b);
        return if (target -| low < high -| target) high else low;
    }

    pub fn endExtension(self: Terminal) void {
        if (self.output.pivot != null) c.ghostty_tracked_grid_ref_free(self.output.pivot);
        self.output.pivot = null;
    }

    pub fn beginExtension(self: Terminal, tip: Cell, unit: Unit, force_cell: bool) !?Unit {
        self.endExtension();
        var current: c.GhosttySelection = undefined;
        const status = c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_SELECTION, &current);
        if (status == c.GHOSTTY_NO_VALUE or (status == c.GHOSTTY_SUCCESS and current.rectangle and force_cell)) return null;
        if (status != c.GHOSTTY_SUCCESS) return error.SelectionFailed;
        const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
        const a = try self.screenOffset(current.start, cols);
        const b = try self.screenOffset(current.end, cols);
        const target = try self.screenOffset(try self.viewportRef(tip), cols);
        const pivot = if (current.rectangle)
            farther(a / cols, b / cols, target / cols) * cols + farther(a % cols, b % cols, target % cols)
        else
            farther(a, b, target);
        try self.trackPivot(pivot, cols);
        return if (current.rectangle) .block else if (force_cell or unit == .block) .cell else unit;
    }

    pub fn trackAnchor(self: Terminal, anchor: Cell) !void {
        self.endExtension();
        const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
        try self.trackPivot(try self.screenOffset(try self.viewportRef(anchor), cols), cols);
    }

    pub fn canScroll(self: Terminal, up: bool) bool {
        var bar: c.GhosttyTerminalScrollbar = undefined;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &bar) != c.GHOSTTY_SUCCESS) return false;
        return if (up) bar.offset > 0 else bar.offset < bar.total -| bar.len;
    }

    fn trackPivot(self: Terminal, pivot: u64, cols: u16) !void {
        const point = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{
            .x = @intCast(pivot % cols),
            .y = @intCast(pivot / cols),
        } } };
        if (c.ghostty_terminal_grid_ref_track(self.handle, point, &self.output.pivot) != c.GHOSTTY_SUCCESS)
            return error.SelectionFailed;
    }

    pub fn extendSelection(self: Terminal, tip: Cell, unit: Unit, breaks: []const u32) !void {
        var pivot: c.GhosttyGridRef = undefined;
        if (self.output.pivot == null or c.ghostty_tracked_grid_ref_snapshot(self.output.pivot, &pivot) != c.GHOSTTY_SUCCESS)
            return error.SelectionFailed;
        const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
        const a = try self.screenOffset(pivot, cols);
        const b = try self.screenOffset(try self.viewportRef(tip), cols);
        var selection = c.GhosttySelection{ .rectangle = unit == .block };
        switch (unit) {
            .block => {
                selection.start = try self.screenRef(@min(a / cols, b / cols) * cols + @min(a % cols, b % cols), cols);
                selection.end = try self.screenRef(@max(a / cols, b / cols) * cols + @max(a % cols, b % cols), cols);
            },
            .row => {
                const from = try self.rowAt(pivot, cols);
                const to = try self.logicalRow(tip, cols);
                selection.start = try self.screenRef(@min(from.first, to.first), cols);
                selection.end = try self.screenRef(@max(from.last, to.last), cols);
            },
            .word, .token => {
                const delimiters = if (unit == .token) &whitespace else breaks;
                const point = try self.boundary(tip, true);
                const base = try self.refBoundary(pivot, true);
                const first = if (a < b) base else point;
                const last = if (a < b) point else base;
                const left = try self.wordBetween(first, last, delimiters) orelse return;
                const right = try self.wordBetween(last, first, delimiters) orelse return;
                selection.start = left.start;
                selection.end = right.end;
            },
            .cell => {
                selection.start = if (a < b) try self.refBoundary(pivot, true) else try self.boundary(tip, true);
                selection.end = if (a > b) try self.refBoundary(pivot, false) else try self.boundary(tip, false);
            },
        }
        if (c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_SELECTION, &selection) != c.GHOSTTY_SUCCESS)
            return error.SelectionFailed;
    }

    pub fn screenGeneration(self: Terminal) u64 {
        return self.output.screen_generation;
    }

    pub fn clearSelection(self: Terminal) void {
        _ = c.ghostty_terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_SELECTION, null);
    }

    pub fn takeTitleChange(self: Terminal) bool {
        const dirty = self.output.title_dirty;
        self.output.title_dirty = false;
        return dirty;
    }

    // Copy before the next VT write invalidates the borrowed string.
    pub fn reportedDirectory(self: Terminal, a: std.mem.Allocator) !?[]u8 {
        var value: c.GhosttyString = undefined;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_PWD, &value) != c.GHOSTTY_SUCCESS) return error.DirectoryUnavailable;
        if (value.len == 0) return null;
        return try a.dupe(u8, value.ptr[0..value.len]);
    }

    pub const Pointer = enum { arrow, text, hand, help, progress, wait, cross, move, forbidden, horizontal, vertical, nwse, nesw };

    pub fn pointerShape(self: Terminal) Pointer {
        var shape: c.GhosttyMouseShape = undefined;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_MOUSE_SHAPE, &shape) != c.GHOSTTY_SUCCESS) return .text;
        return switch (shape) {
            c.GHOSTTY_MOUSE_SHAPE_TEXT, c.GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT => .text,
            c.GHOSTTY_MOUSE_SHAPE_POINTER, c.GHOSTTY_MOUSE_SHAPE_GRAB, c.GHOSTTY_MOUSE_SHAPE_GRABBING => .hand,
            c.GHOSTTY_MOUSE_SHAPE_HELP => .help,
            c.GHOSTTY_MOUSE_SHAPE_PROGRESS => .progress,
            c.GHOSTTY_MOUSE_SHAPE_WAIT => .wait,
            c.GHOSTTY_MOUSE_SHAPE_CELL, c.GHOSTTY_MOUSE_SHAPE_CROSSHAIR => .cross,
            c.GHOSTTY_MOUSE_SHAPE_MOVE, c.GHOSTTY_MOUSE_SHAPE_ALL_SCROLL => .move,
            c.GHOSTTY_MOUSE_SHAPE_NO_DROP, c.GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED => .forbidden,
            c.GHOSTTY_MOUSE_SHAPE_COL_RESIZE, c.GHOSTTY_MOUSE_SHAPE_EW_RESIZE, c.GHOSTTY_MOUSE_SHAPE_E_RESIZE, c.GHOSTTY_MOUSE_SHAPE_W_RESIZE => .horizontal,
            c.GHOSTTY_MOUSE_SHAPE_ROW_RESIZE, c.GHOSTTY_MOUSE_SHAPE_NS_RESIZE, c.GHOSTTY_MOUSE_SHAPE_N_RESIZE, c.GHOSTTY_MOUSE_SHAPE_S_RESIZE => .vertical,
            c.GHOSTTY_MOUSE_SHAPE_NWSE_RESIZE, c.GHOSTTY_MOUSE_SHAPE_NW_RESIZE, c.GHOSTTY_MOUSE_SHAPE_SE_RESIZE => .nwse,
            c.GHOSTTY_MOUSE_SHAPE_NESW_RESIZE, c.GHOSTTY_MOUSE_SHAPE_NE_RESIZE, c.GHOSTTY_MOUSE_SHAPE_SW_RESIZE => .nesw,
            else => .arrow,
        };
    }

    pub const SessionInfo = struct {
        cols: u16,
        rows: u16,
        alternate: bool,
        visible: bool,
        title: ?[]const u8,
        directory: ?[]const u8,
    };

    // Copy borrowed VT strings while the caller holds the terminal lock.
    pub fn sessionInfo(self: Terminal, arena: std.mem.Allocator) !SessionInfo {
        return .{
            .cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS),
            .rows = try self.dimension(c.GHOSTTY_TERMINAL_DATA_ROWS),
            .alternate = try self.isAlternate(),
            .visible = self.output.visible,
            .title = if (try self.titleBytes()) |bytes| try arena.dupe(u8, bytes) else null,
            .directory = try self.reportedDirectory(arena),
        };
    }

    fn titleBytes(self: Terminal) !?[]const u8 {
        var value: c.GhosttyString = undefined;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_TITLE, &value) != c.GHOSTTY_SUCCESS)
            return error.TitleUnavailable;
        if (value.len == 0) return null;
        const bytes = value.ptr[0..value.len];
        if (!std.unicode.utf8ValidateSlice(bytes)) return null;
        for (bytes) |byte| if (byte < 32 or byte == 127) return null;
        return bytes;
    }

    pub fn title(self: Terminal, allocator: std.mem.Allocator) !?[:0]u16 {
        return try std.unicode.utf8ToUtf16LeAllocZ(allocator, try self.titleBytes() orelse return null);
    }

    pub const Notification = struct {
        const Action = enum { show, close, alive };
        pub const Buttons = struct {
            labels: [256]u16 = @splat(0),
            offsets: [8]u8 = @splat(0),
            count: u8 = 0,
            used: usize = 0,

            pub fn label(self: *const Buttons, index: usize) []const u16 {
                return std.mem.sliceTo(self.labels[self.offsets[index]..], 0);
            }

            pub fn append(self: *Buttons, bytes: []const u8) !void {
                var names = std.mem.tokenizeSequence(u8, bytes, "\u{2028}");
                while (names.next()) |name| {
                    if (self.count == self.offsets.len) return error.InvalidPacket;
                    for (name) |ch| if (ch < 32 or ch == 127) return error.InvalidPacket;
                    const len = try std.unicode.calcUtf16LeLen(name);
                    if (len >= self.labels.len - self.used) return error.InvalidPacket;
                    self.offsets[self.count] = @intCast(self.used);
                    _ = try std.unicode.utf8ToUtf16Le(self.labels[self.used..][0..len], name);
                    self.used += len + 1;
                    self.count += 1;
                }
            }
        };
        pub const When = enum { always, unfocused, invisible };
        pub const Urgency = enum { low, normal, critical };
        const Metadata = struct {
            appName: [256]u8 = @splat(0),
            category: [256]u8 = @splat(0),
            soundName: [256]u8 = @splat(0),

            fn add(self: *Metadata, field: []const u8) void {
                if (field.len < 3 or field[1] != '=' or (field[0] != 'f' and field[0] != 't' and field[0] != 's')) return;
                const raw = field[2..];
                const decoder = if (std.mem.endsWith(u8, raw, "=")) &std.base64.standard.Decoder else &std.base64.standard_no_pad.Decoder;
                var decoded: [255]u8 = undefined;
                const len = decoder.calcSizeForSlice(raw) catch return;
                if (len == 0 or len > decoded.len) return;
                const value = decoded[0..len];
                decoder.decode(value, raw) catch return;
                if (!std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null) return;
                if (field[0] == 's') {
                    for (value) |byte| if (byte < 32 or byte == 127) return;
                    self.soundName = @splat(0);
                    @memcpy(self.soundName[0..len], value);
                } else if (field[0] == 'f') {
                    self.appName = @splat(0);
                    @memcpy(self.appName[0..len], value);
                } else {
                    const used = std.mem.sliceTo(&self.category, 0).len;
                    const start = used + @as(usize, @intFromBool(used != 0));
                    if (start + len >= self.category.len) return;
                    if (used != 0) self.category[used] = ',';
                    @memcpy(self.category[start..][0..len], value);
                }
            }
        };
        buttons: Buttons = .{},
        button: u8 = 0,
        icon_serial: u64 = 0,
        metadata: Metadata = .{},
        when: When = .always,
        urgency: Urgency = .normal,
        timeout_ms: ?u31 = null,
        silent: bool = true,

        title: [64]u16 = @splat(0),
        body: [256]u16 = @splat(0),
        id: [129]u8 = @splat(0),
        action: Action = .show,
        focus: bool = true,
        report_click: bool = false,
        report_close: bool = false,

        pub fn allowed(self: *const Notification, inhibit_focused: bool, focused: bool, visible: bool) bool {
            if (focused and (inhibit_focused or self.when != .always)) return false;
            return self.when != .invisible or !visible;
        }

        pub fn identifier(self: *const Notification) []const u8 {
            return if (self.id[0] == 0) "0" else std.mem.sliceTo(&self.id, 0);
        }

        pub fn sound(self: *const Notification) []const u8 {
            if (self.silent) return "";
            const name = std.mem.sliceTo(&self.metadata.soundName, 0);
            if (std.mem.eql(u8, name, "system")) return "";
            if (std.mem.eql(u8, name, "error")) return "dialog-error";
            if (std.mem.eql(u8, name, "warn") or std.mem.eql(u8, name, "warning")) return "dialog-warning";
            if (std.mem.eql(u8, name, "info")) return "dialog-information";
            if (std.mem.eql(u8, name, "question")) return "dialog-question";
            return name;
        }

        pub fn matches(self: *const Notification, other: *const Notification) bool {
            return self.id[0] != 0 and std.mem.eql(u8, self.identifier(), std.mem.sliceTo(&other.id, 0));
        }

        pub fn response(self: *const Notification, buf: *[320]u8, clicked: bool, active: ?*const Notification) []const u8 {
            var stream = std.Io.Writer.fixed(buf);
            const id = self.identifier();
            if (self.action == .alive) {
                stream.print("\x1b]99;i={s}:p=alive;{s}\x1b\\", .{ id, if (active) |current| current.identifier() else "" }) catch unreachable;
            } else {
                if (clicked and self.report_click) {
                    stream.print("\x1b]99;i={s};", .{id}) catch unreachable;
                    if (self.button != 0) stream.print("{d}", .{self.button}) catch unreachable;
                    stream.writeAll("\x1b\\") catch unreachable;
                }
                if (self.report_close) stream.print("\x1b]99;i={s}:p=close;\x1b\\", .{id}) catch unreachable;
            }
            return stream.buffered();
        }

        fn copy(dest: []u16, value: c.GhosttyString) bool {
            if (value.len == 0) return true;
            const bytes = value.ptr[0..value.len];
            var it = (std.unicode.Utf8View.init(bytes) catch return false).iterator();
            var n: usize = 0;
            while (it.nextCodepointSlice()) |slice| {
                if (slice.len == 1 and (slice[0] < 32 or slice[0] == 127)) {
                    if (slice[0] != '\n' and slice[0] != '\r' and slice[0] != '\t') return false;
                }
                if (n + @as(usize, if (slice.len == 4) 2 else 1) >= dest.len) break;
                n += std.unicode.utf8ToUtf16Le(dest[n..], slice) catch return false;
            }
            return true;
        }
    };

    // Use libghostty's OSC boundaries for all three protocols so we can
    // distinguish Windows OSC 9 subcommands from notification titles.
    const KittyNotification = struct {
        const Symbol = enum { @"error", warn, warning, info, question, help };

        fn symbolicIcon(raw: []const u8) ?Symbol {
            var name: [16]u8 = undefined;
            const decoder = if (std.mem.endsWith(u8, raw, "=")) &std.base64.standard.Decoder else &std.base64.standard_no_pad.Decoder;
            const len = decoder.calcSizeForSlice(raw) catch return null;
            if (len > name.len) return null;
            decoder.decode(name[0..len], raw) catch return null;
            const value = name[0..len];
            if (std.mem.eql(u8, value, "dialog-information")) return .info;
            if (std.mem.eql(u8, value, "system-help")) return .help;
            return std.meta.stringToEnum(Symbol, if (std.mem.startsWith(u8, value, "dialog-")) value[7..] else value);
        }

        const Icon = struct {
            symbol: ?Symbol = null,
            key: [129]u8 = @splat(0),
            serial: u64 = 0,
            png: std.ArrayList(u8) = .empty,
        };
        const icon_limit = 256 * 1024;
        const limit = 8192;
        const Protocol = enum { unknown, growl, urxvt, kitty };
        protocol: Protocol = .unknown,
        icons: [8]Icon = @splat(.{}),
        next_icon: usize = 0,
        serial: u64 = 0,
        upload: Icon = .{},
        collecting: bool = false,
        matched: usize = 0,
        packet: std.ArrayList(u8) = .empty,
        id: [128]u8 = undefined,
        id_len: usize = 0,
        buttons: Notification.Buttons = .{},
        metadata: Notification.Metadata = .{},
        inhibit_focused: bool = true,
        when: Notification.When = .always,
        urgency: Notification.Urgency = .normal,
        timeout_ms: ?u31 = null,
        focus: bool = true,
        report_click: bool = false,
        report_close: bool = false,
        title: std.ArrayList(u8) = .empty,
        body: std.ArrayList(u8) = .empty,

        fn clear(self: *KittyNotification) void {
            self.upload.png.deinit(Output.alloc);
            self.upload = .{};
            self.title.clearAndFree(Output.alloc);
            self.body.clearAndFree(Output.alloc);
            self.id_len = 0;
            self.metadata = .{};
            self.buttons = .{};
            self.when = .always;
            self.urgency = .normal;
            self.timeout_ms = null;
            self.focus = true;
            self.report_click = false;
            self.report_close = false;
        }

        fn resolveIcon(self: *KittyNotification) u64 {
            const data = self.upload.png.items;
            const named = self.upload.key[0] != 0;
            var slot = &self.icons[self.next_icon];
            if (named) for (&self.icons) |*item| {
                if (std.mem.eql(u8, &item.key, &self.upload.key)) {
                    if (data.len == 0 and self.upload.symbol == null) return item.serial;
                    slot = item;
                    break;
                }
            };
            if (data.len == 0) {
                if (self.upload.symbol == null) return 0;
            } else {
                // Only hand bounded PNG resources to the Windows icon decoder.
                if (data.len < 45 or !std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR") or
                    !std.mem.endsWith(u8, data, "\x00\x00\x00\x00IEND\xaeB\x60\x82")) return 0;
                for ([_]usize{ 16, 20 }) |offset| {
                    const dim = std.mem.readInt(u32, data[offset..][0..4], .big);
                    if (dim == 0 or dim > 512) return 0;
                }
            }
            if (slot == &self.icons[self.next_icon]) self.next_icon = (self.next_icon + 1) % self.icons.len;
            slot.png.deinit(Output.alloc);
            self.serial +%= 1;
            if (self.serial == 0) self.serial = 1;
            slot.* = self.upload;
            slot.serial = self.serial;
            self.upload = .{};
            return self.serial;
        }

        fn endPacket(self: *KittyNotification) void {
            self.packet.clearAndFree(Output.alloc);
            self.protocol = .unknown;
            self.matched = 0;
            self.collecting = false;
        }

        fn consume(self: *KittyNotification, chunk: []const u8, end: ?c.GhosttyTerminalStringEnd, alerts: *Alerts) !void {
            var n: usize = 0;
            while (n < chunk.len) : (n += 1) {
                const byte = chunk[n];
                if (self.matched == 0) self.protocol = switch (byte) {
                    '9' => .growl,
                    '7' => .urxvt,
                    else => return self.endPacket(),
                };
                if (self.protocol == .growl and self.matched == 1 and byte == '9') self.protocol = .kitty;
                const prefix: []const u8 = switch (self.protocol) {
                    .unknown => unreachable,
                    .growl => "9;",
                    .kitty => "99;",
                    .urxvt => "777;notify;",
                };
                if (self.matched == prefix.len) break;
                if (byte != prefix[self.matched]) return self.endPacket();
                self.matched += 1;
            }
            if (chunk.len - n > limit - self.packet.items.len) return error.InvalidPacket;
            try self.packet.appendSlice(Output.alloc, chunk[n..]);
            const terminator = end orelse return;
            const kitty = self.protocol == .kitty and self.matched == "99;".len;
            switch (terminator) {
                c.GHOSTTY_TERMINAL_STRING_END_BEL, c.GHOSTTY_TERMINAL_STRING_END_ST_ESC, c.GHOSTTY_TERMINAL_STRING_END_ST_C1 => {
                    if (kitty) try self.finish(alerts, terminator == c.GHOSTTY_TERMINAL_STRING_END_BEL) else self.simpleNotification(alerts);
                },
                else => if (kitty) self.clear(),
            }
            self.endPacket();
        }

        fn simpleNotification(self: *KittyNotification, alerts: *Alerts) void {
            var fields = std.mem.splitScalar(u8, self.packet.items, ';');
            const heading = fields.first();
            if (heading.len == 0) return;
            if (self.protocol == .growl and fields.index != null and std.mem.trim(u8, heading, "0123456789").len == 0) return;
            const body = fields.rest();
            var message = Notification{};
            if (!Notification.copy(&message.title, .{ .ptr = heading.ptr, .len = heading.len }) or
                !Notification.copy(&message.body, .{ .ptr = body.ptr, .len = body.len })) return;
            alerts.pushNotification(message);
        }

        fn finish(self: *KittyNotification, alerts: *Alerts, bel: bool) !void {
            const data = self.packet.items;
            const sep = std.mem.indexOfScalar(u8, data, ';') orelse return error.InvalidPacket;
            var fields = std.mem.tokenizeScalar(u8, data[0..sep], ':');
            var id: []const u8 = "";
            var part: []const u8 = "title";
            var done = true;
            var encoded = false;
            var metadata_fields = fields;
            var actions: ?[]const u8 = null;
            var icon_key: ?[]const u8 = null;
            var symbol: ?Symbol = null;
            var report_close: ?bool = null;
            var when: ?Notification.When = null;
            var urgency: ?Notification.Urgency = null;
            var timeout_ms: ?i32 = null;
            while (fields.next()) |field| {
                if (field.len < 2 or field[1] != '=') continue;
                const value = field[2..];
                switch (field[0]) {
                    'i' => id = value,
                    'p' => part = value,
                    'a' => actions = value,
                    'g' => icon_key = value,
                    'n' => if (symbol == null) {
                        symbol = symbolicIcon(value);
                    },
                    'c' => report_close = std.mem.eql(u8, value, "1"),
                    'o' => when = std.meta.stringToEnum(Notification.When, value) orelse return error.InvalidPacket,
                    'u' => {
                        if (value.len != 1) return error.InvalidPacket;
                        urgency = switch (value[0]) {
                            '0' => .low,
                            '1' => .normal,
                            '2' => .critical,
                            else => return error.InvalidPacket,
                        };
                    },
                    'w' => {
                        if (std.mem.eql(u8, value, "-1")) {
                            timeout_ms = -1;
                        } else {
                            for (value) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidPacket;
                            timeout_ms = try std.fmt.parseInt(u31, value, 10);
                        }
                    },
                    'd', 'e' => {
                        if (value.len != 1 or (value[0] != '0' and value[0] != '1')) return error.InvalidPacket;
                        if (field[0] == 'd') done = value[0] == '1' else encoded = value[0] == '1';
                    },
                    else => {},
                }
            }
            if (id.len > self.id.len) return error.InvalidPacket;
            for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_-+.", ch) == null) return error.InvalidPacket;
            if (std.mem.eql(u8, part, "?")) {
                var buf: [320]u8 = undefined;
                alerts.enqueue(try std.fmt.bufPrint(&buf, "\x1b]99;i={s}:p=?;p=title,body,?,close,alive,icon,buttons:a=focus,report:c=1:o=unfocused,invisible{s}:u=0,1,2:w=1:s=system,silent,error,warn,warning,info,question{s}", .{
                    if (id.len == 0) "0" else id,
                    if (self.inhibit_focused) "" else ",always",
                    if (bel) "\x07" else "\x1b\\",
                }));
                return;
            }
            const same = std.mem.eql(u8, id, self.id[0..self.id_len]);
            if (std.mem.eql(u8, part, "alive") or std.mem.eql(u8, part, "close")) {
                const closing = std.mem.eql(u8, part, "close");
                if (!done or (closing and id.len == 0)) return;
                if (closing and same) self.clear();
                alerts.pushControl(if (closing) .close else .alive, id);
                return;
            }
            if (!same) {
                self.clear();
                @memcpy(self.id[0..id.len], id);
                self.id_len = id.len;
            }
            if (report_close) |flag| self.report_close = flag;
            while (metadata_fields.next()) |field| self.metadata.add(field);
            if (self.upload.symbol == null) self.upload.symbol = symbol;
            if (icon_key) |key| {
                if (key.len > 128 or std.mem.indexOfScalar(u8, key, 0) != null) return error.InvalidPacket;
                self.upload.key = @splat(0);
                @memcpy(self.upload.key[0..key.len], key);
            }
            if (when) |v| self.when = v;
            if (urgency) |v| self.urgency = v;
            if (timeout_ms) |v| self.timeout_ms = if (v < 0) null else @intCast(v);
            if (actions) |list| {
                self.focus = true;
                self.report_click = false;
                var it = std.mem.tokenizeScalar(u8, list, ',');
                while (it.next()) |token| {
                    const enabled = token[0] != '-';
                    const name = if (enabled) token else token[1..];
                    if (std.mem.eql(u8, name, "focus")) self.focus = enabled;
                    if (std.mem.eql(u8, name, "report")) self.report_click = enabled;
                }
            }
            const is_buttons = std.mem.eql(u8, part, "buttons");
            var labels: std.ArrayList(u8) = .empty;
            defer labels.deinit(Output.alloc);
            const is_icon = std.mem.eql(u8, part, "icon");
            const target = if (is_icon) &self.upload.png else if (is_buttons) &labels else if (std.mem.eql(u8, part, "title")) &self.title else if (std.mem.eql(u8, part, "body")) &self.body else return error.InvalidPacket;
            const raw = data[sep + 1 ..];
            const decoder = if (std.mem.endsWith(u8, raw, "=")) &std.base64.standard.Decoder else &std.base64.standard_no_pad.Decoder;
            const len = if (encoded) try decoder.calcSizeForSlice(raw) else raw.len;
            const capacity: usize = if (is_icon) icon_limit else limit;
            if (len > capacity - target.items.len) return error.InvalidPacket;
            const dest = try target.addManyAsSlice(Output.alloc, len);
            if (encoded) try decoder.decode(dest, raw) else @memcpy(dest, raw);
            if (is_buttons) try self.buttons.append(dest);
            if (!done) return;
            defer self.clear();
            var message = Notification{ .focus = self.focus, .report_click = self.report_click, .report_close = self.report_close };
            message.when = self.when;
            message.buttons = self.buttons;
            message.metadata = self.metadata;
            message.icon_serial = self.resolveIcon();
            message.urgency = self.urgency;
            message.timeout_ms = self.timeout_ms;
            const sound_name = std.mem.sliceTo(&message.metadata.soundName, 0);
            message.silent = sound_name.len == 0 or std.mem.eql(u8, sound_name, "silent");
            @memcpy(message.id[0..id.len], id);
            if (!Notification.copy(&message.title, .{ .ptr = self.title.items.ptr, .len = self.title.items.len }) or
                !Notification.copy(&message.body, .{ .ptr = self.body.items.ptr, .len = self.body.items.len })) return;
            if (message.title[0] != 0 or message.body[0] != 0) alerts.pushNotification(message);
        }
    };

    const ColorStack = struct {
        slots: std.ArrayList(Snapshot) = .empty,
        index: usize = 0,

        const Snapshot = struct {
            palette: [256]grid.Rgb,
            dynamic: [3]?grid.Rgb,
            selection: [2]grid.Rgb,
            alpha: f32,

            fn capture(term: Terminal) ?Snapshot {
                const colors = &term.output.osc_colors;
                var saved = Snapshot{
                    .palette = undefined,
                    .dynamic = @splat(null),
                    .selection = .{ colors.current(0), colors.current(1) },
                    .alpha = colors.background_alpha orelse colors.default_alpha,
                };
                if (c.ghostty_terminal_get(term.handle, c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE, &saved.palette) != c.GHOSTTY_SUCCESS) return null;
                const keys = [_]c.GhosttyTerminalData{ c.GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND, c.GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND, c.GHOSTTY_TERMINAL_DATA_COLOR_CURSOR };
                for (keys, &saved.dynamic) |key, *slot| {
                    var rgb: grid.Rgb = undefined;
                    switch (c.ghostty_terminal_get(term.handle, key, &rgb)) {
                        c.GHOSTTY_SUCCESS => slot.* = rgb,
                        c.GHOSTTY_NO_VALUE => {},
                        else => return null,
                    }
                }
                return saved;
            }

            fn restore(saved: *const Snapshot, term: Terminal) void {
                const defaults = term.defaultPalette() catch return;
                // Restore through OSC overrides so later resets still pick up
                // the active configuration, including changes made after push.
                const reset = "\x1b]104\x07\x1b]110\x07\x1b]111\x07\x1b]112\x07";
                c.ghostty_terminal_vt_write(term.handle, reset.ptr, reset.len);
                var buf: [32]u8 = undefined;
                for (saved.palette, defaults, 0..) |rgb, base, i| {
                    if (std.meta.eql(rgb, base)) continue;
                    const bytes = std.fmt.bufPrint(&buf, "\x1b]4;{d};#{x:0>2}{x:0>2}{x:0>2}\x07", .{ i, rgb.r, rgb.g, rgb.b }) catch unreachable;
                    c.ghostty_terminal_vt_write(term.handle, bytes.ptr, bytes.len);
                }
                const base = capture(term) orelse return;
                for (saved.dynamic, base.dynamic, 10..) |value, original, code| {
                    const rgb = value orelse continue;
                    if (std.meta.eql(value, original)) continue;
                    const bytes = std.fmt.bufPrint(&buf, "\x1b]{d};#{x:0>2}{x:0>2}{x:0>2}\x07", .{ code, rgb.r, rgb.g, rgb.b }) catch unreachable;
                    c.ghostty_terminal_vt_write(term.handle, bytes.ptr, bytes.len);
                }
                const colors = &term.output.osc_colors;
                for (saved.selection, colors.defaults, &colors.overrides) |rgb, original, *slot|
                    slot.* = if (std.meta.eql(rgb, original)) null else rgb;
                colors.background_alpha = if (saved.alpha == colors.default_alpha) null else saved.alpha;
            }
        };

        fn command(self: *ColorStack, term: Terminal, op: u8, param: u16) void {
            switch (op) {
                'P' => {
                    const slot = @min(128, if (param == 0) self.index + 1 else @as(usize, param));
                    const saved = Snapshot.capture(term) orelse return;
                    const old = self.slots.items.len;
                    if (slot > old) {
                        self.slots.resize(Output.alloc, slot) catch return;
                        @memset(self.slots.items[old..slot], saved);
                    } else self.slots.items[slot - 1] = saved;
                    self.index = slot;
                },
                'Q' => {
                    const slot = if (param == 0) self.index else @as(usize, param);
                    if (slot == 0 or slot > self.slots.items.len) return;
                    self.slots.items[slot - 1].restore(term);
                    self.index = slot - 1;
                },
                'R' => {
                    var buf: [24]u8 = undefined;
                    term.output.alerts.enqueue(std.fmt.bufPrint(&buf, "\x1b[?{d};{d}#Q", .{ self.index, self.slots.items.len }) catch unreachable);
                },
                else => unreachable,
            }
        }
    };

    pub fn setDefaultAlpha(self: Terminal, alpha: f32) void {
        self.output.osc_colors.default_alpha = alpha;
    }

    pub const AppId = [128:0]u16;

    pub fn parseAppId(id: []const u8) !AppId {
        if (id.len == 0 or id.len > 384 or (std.unicode.calcUtf16LeLen(id) catch return error.InvalidAppId) > 128) return error.InvalidAppId;
        var result: AppId = @splat(0);
        const n = std.unicode.utf8ToUtf16Le(&result, id) catch return error.InvalidAppId;
        for (result[0..n]) |unit| {
            if (unit <= ' ' or (unit >= 127 and unit <= 159)) return error.InvalidAppId;
        }
        return result;
    }

    // A blank grapheme with session-specific variation selectors survives
    // reflow, scrolling and overwrites without a parallel coordinate map.
    const Padding = struct {
        points: [11]u32,
        bytes: [42]u8,

        extern "advapi32" fn SystemFunction036(*[10]u8, u32) callconv(.winapi) u8;

        fn compose(term: Terminal, payload: []const u8, width: u16) void {
            var raw: [grid.Sized.max_len]u8 = undefined;
            const external = payload.len > grid.Sized.limit or width > 7;
            var key: [3]u8 = undefined;
            if (external) {
                const id = grid.Compositions.intern(&term.output.compositions, payload) catch
                    return c.ghostty_terminal_vt_write(term.handle, payload.ptr, payload.len);
                std.mem.writeInt(u16, key[0..2], id, .little);
                key[2] = @intCast(width);
            }
            const flags = if (width > 7) 8 else width | (@as(u16, @intFromBool(external)) << 3);
            const len = std.unicode.utf8Encode(0xe0100 + @as(u21, flags), &raw) catch unreachable;
            var used: usize = len;
            for (if (external) key[0..if (width > 7) @as(usize, 3) else 2] else payload) |b| {
                used += std.unicode.utf8Encode(0xe0100 + @as(u21, b >> 4), raw[used..]) catch unreachable;
                used += std.unicode.utf8Encode(0xe0100 + @as(u21, b & 15), raw[used..]) catch unreachable;
            }
            used += std.unicode.utf8Encode(0xe0110, raw[used..]) catch unreachable;
            if (!ensure(term)) return c.ghostty_terminal_vt_write(term.handle, payload.ptr, payload.len);
            Padding.write(term, 1);
            c.ghostty_terminal_vt_write(term.handle, &raw, used);
            Padding.write(term, width - 1);
        }

        fn ensure(term: Terminal) bool {
            if (term.output.padding == null) {
                var seed: [10]u8 = undefined;
                if (SystemFunction036(&seed, seed.len) == 0) return false;
                var p: Padding = undefined;
                p.points[0] = 0xa0;
                @memcpy(p.bytes[0..2], "\xc2\xa0");
                for (seed, 0..) |b, i| {
                    const cp = 0xe0100 + @as(u21, b % 240);
                    p.points[i + 1] = cp;
                    _ = std.unicode.utf8Encode(cp, p.bytes[2 + i * 4 ..]) catch unreachable;
                }
                term.output.padding = p;
            }
            return true;
        }

        fn write(term: Terminal, count: usize) void {
            if (count == 0) return;
            if (!ensure(term)) return;
            const bytes = &term.output.padding.?.bytes;
            for (0..count) |_| c.ghostty_terminal_vt_write(term.handle, bytes, bytes.len);
        }
    };

    // Grid cells and rectangle replays retain opaque, per-terminal names.
    // Never recycle a name while scrollback or the alternate screen may refer to it.
    const LongLinks = struct {
        const Map = std.StringHashMapUnmanaged([]const u8);
        names: Map = .empty,
        values: Map = .empty,
        extern "bcrypt" fn BCryptGenRandom(?*anyopaque, [*]u8, u32, u32) callconv(.winapi) i32;

        fn deinit(self: *LongLinks) void {
            var entries = self.values.iterator();
            while (entries.next()) |entry| {
                const name = entry.key_ptr.*;
                Output.alloc.free(name.ptr[0 .. name.len + entry.value_ptr.*.len]);
            }
            self.values.deinit(Output.alloc);
            self.names.deinit(Output.alloc);
        }

        fn intern(self: *LongLinks, value: []const u8) ![]const u8 {
            if (value.len <= 1020) return value;
            if (self.names.get(value)) |name| return name;
            var nonce: [16]u8 = undefined;
            if (BCryptGenRandom(null, &nonce, nonce.len, 2) != 0) return error.RandomFailed;
            const token = "termole-" ++ std.fmt.hex(@as(u128, @bitCast(nonce)));
            if (self.values.contains(token)) return error.NameCollision;
            try self.names.ensureUnusedCapacity(Output.alloc, 1);
            try self.values.ensureUnusedCapacity(Output.alloc, 1);
            const pair = try std.mem.concat(Output.alloc, u8, &.{ token, value });
            const name = pair[0..token.len];
            const saved = pair[token.len..];
            self.names.putAssumeCapacity(saved, name);
            self.values.putAssumeCapacity(name, saved);
            return name;
        }
    };

    const OscColors = struct {
        long: LongLinks = .{},
        overflow: bool = false,
        link: [4096]u8 = undefined,
        link_len: usize = 0,
        default_alpha: f32 = 1,
        background_alpha: ?f32 = null,
        defaults: [2]grid.Rgb = .{ (grid.Grid{}).selection_bg, (grid.Grid{}).selection_fg },
        overrides: [2]?grid.Rgb = .{ null, null },
        collecting: bool = false,
        packet: [4096]u8 = undefined,
        extended: std.ArrayList(u8) = .empty,
        used: usize = 0,

        fn current(self: *const OscColors, index: usize) grid.Rgb {
            return self.overrides[index] orelse self.defaults[index];
        }

        fn channel(s: []const u8) ?u8 {
            if (s.len == 0 or s.len > 4) return null;
            for (s) |ch| if (!std.ascii.isHex(ch)) return null;
            // XParseColor's most significant bits, as in foot.
            const v = std.fmt.parseInt(u8, s[0..@min(2, s.len)], 16) catch return null;
            return if (s.len == 1) v << 4 else v;
        }

        const Color = struct { rgb: grid.Rgb, alpha: ?f32 = null };

        fn parse(spec: []const u8) ?Color {
            var s = spec;
            var alpha: ?f32 = null;
            if (std.mem.startsWith(u8, s, "[")) {
                const stop = std.mem.indexOfScalar(u8, s, ']') orelse return null;
                if (stop == 1 or !std.mem.startsWith(u8, s[stop + 1 ..], "#")) return null;
                for (s[1..stop]) |digit| if (!std.ascii.isDigit(digit)) return null;
                const percent = std.fmt.parseInt(u64, s[1..stop], 10) catch return null;
                alpha = @as(f32, @floatFromInt(@min(100, percent))) / 100;
                s = s[stop + 1 ..];
            }
            if (std.mem.startsWith(u8, s, "#")) {
                const hex = s[1..];
                if (hex.len % 3 != 0) return null;
                const n = hex.len / 3;
                return .{ .rgb = .{ .r = channel(hex[0..n]) orelse return null, .g = channel(hex[n .. 2 * n]) orelse return null, .b = channel(hex[2 * n ..]) orelse return null }, .alpha = alpha };
            }
            const rgba = std.mem.startsWith(u8, s, "rgba:");
            if (!rgba and !std.mem.startsWith(u8, s, "rgb:")) return null;
            var parts = std.mem.splitScalar(u8, s[if (rgba) @as(usize, 5) else 4..], '/');
            const r = channel(parts.first()) orelse return null;
            const g = channel(parts.next() orelse return null) orelse return null;
            const b = channel(parts.next() orelse return null) orelse return null;
            if (rgba) {
                const digits = parts.next() orelse return null;
                _ = channel(digits) orelse return null;
                const value = std.fmt.parseInt(u16, digits, 16) catch return null;
                const scaled = value << @intCast((4 - digits.len) * 4);
                alpha = @as(f32, @floatFromInt(scaled)) / 65535;
            }
            if (parts.next() != null) return null;
            return .{ .rgb = .{ .r = r, .g = g, .b = b }, .alpha = alpha };
        }

        fn sizedText(term: Terminal, params: []const u8, payload: []const u8, pending_escape: bool) void {
            if (payload.len == 0) return;
            const view = std.unicode.Utf8View.init(payload) catch return;
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| {
                if (cp < 32 or (cp >= 127 and cp <= 159)) return;
            }
            var width: u16 = 0;
            var fields = std.mem.tokenizeScalar(u8, params, ':');
            while (fields.next()) |field| {
                if (!std.mem.startsWith(u8, field, "w=")) continue;
                const n = std.fmt.parseInt(u16, field[2..], 10) catch continue;
                if (n <= 7) width = n;
            }
            // Finish ST while printing, then restore the parser's pending ESC.
            if (pending_escape) c.ghostty_terminal_vt_write(term.handle, "\\", 1);
            defer if (pending_escape) c.ghostty_terminal_vt_write(term.handle, "\x1b", 1);
            if (width != 0) return printSized(term, payload, width);
            const method = term.output.width_state.method;
            if (method == .@"double-width") return c.ghostty_terminal_vt_write(term.handle, payload.ptr, payload.len);
            var local = WidthState{ .method = method };
            it = view.iterator();
            while (it.nextCodepointSlice()) |bytes| {
                const cp = std.unicode.utf8Decode(bytes) catch unreachable;
                local.scalar(term, bytes, cp, true);
            }
        }

        fn printSized(term: Terminal, payload: []const u8, requested: u16) void {
            const cols = term.dimension(c.GHOSTTY_TERMINAL_DATA_COLS) catch return;
            const start = term.insertionCell() catch return;
            const auto = term.privateMode(7) catch return;
            var wrap = false;
            if (c.ghostty_terminal_get(term.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &wrap) != c.GHOSTTY_SUCCESS) return;
            const width = @min(requested, cols);
            const available = cols -| start.x;
            // Let the VT perform the soft wrap so scroll regions and history
            // retain the same semantics as ordinary output at the right edge.
            const next_row = auto and (wrap or width > available);
            if (next_row and !wrap) Padding.write(term, available);
            const base = if (next_row) 0 else start.x;
            if (cols > base) Padding.compose(term, payload, @min(width, cols - base));
        }

        // Keep the inline prefix for dispatch. Only OSC 8 needs a larger
        // buffer. Like foot's osc_ensure_size, double until the chunk fits.
        fn extendLink(self: *OscColors, a: std.mem.Allocator, tail: []const u8) !void {
            const prefix = if (self.extended.items.len == 0) self.packet.len else self.extended.items.len;
            const required = try std.math.add(usize, prefix, tail.len);
            const capacity = try std.math.ceilPowerOfTwo(usize, required);
            try self.extended.ensureTotalCapacityPrecise(a, capacity);
            if (self.extended.items.len == 0) self.extended.appendSliceAssumeCapacity(&self.packet);
            self.extended.appendSliceAssumeCapacity(tail);
        }

        fn compactLink(self: *OscColors) !void {
            if (self.overflow) return error.OutOfMemory;
            const packet = if (self.extended.items.len != 0) self.extended.items else self.packet[0..self.used];
            const payload = packet[2..];
            const split = std.mem.indexOfScalar(u8, payload, ';') orelse return error.InvalidLink;
            const target = payload[split + 1 ..];
            if (target.len == 0 or !safeOscText(payload)) return error.InvalidLink;
            var params = std.mem.splitScalar(u8, payload[0..split], ':');
            var id: []const u8 = "";
            while (params.next()) |field| {
                if (std.mem.startsWith(u8, field, "id=")) id = field[3..];
            }
            const uri = try self.long.intern(target);
            const key = try self.long.intern(id);
            self.link_len = (try std.fmt.bufPrint(&self.link, "8;{s}{s};{s}", .{ if (key.len == 0) "" else "id=", key, uri })).len;
        }

        fn consume(self: *OscColors, chunk: []const u8, end: ?c.GhosttyTerminalStringEnd, term: Terminal) void {
            // OSC 555 ignores its payload. Keep only the dispatch prefix,
            // even for long split packets or unrelated OSC 52 data.
            const first = if (self.used != 0) self.packet[0] else if (chunk.len != 0) chunk[0] else 0;
            const bytes = if (first == '5') chunk[0..@min(chunk.len, 4 - self.used)] else chunk;
            if (first != 0 and first != '1' and first != '5' and first != '6' and first != '8') {
                self.collecting = false;
                return;
            }
            const take = @min(bytes.len, self.packet.len - self.used);
            @memcpy(self.packet[self.used..][0..take], bytes[0..take]);
            self.used += take;
            if (!self.overflow and take != bytes.len) {
                if (std.mem.startsWith(u8, &self.packet, "8;")) {
                    self.extendLink(Output.alloc, bytes[take..]) catch {
                        self.overflow = true;
                    };
                } else self.overflow = true;
            }
            const stop = end orelse return;
            defer self.extended.clearAndFree(Output.alloc);
            self.collecting = false;
            const suffix: []const u8 = switch (stop) {
                c.GHOSTTY_TERMINAL_STRING_END_BEL => "\x07",
                c.GHOSTTY_TERMINAL_STRING_END_ST_ESC, c.GHOSTTY_TERMINAL_STRING_END_ST_C1 => "\x1b\\",
                else => return,
            };
            // Only a completed OSC 8 can invalidate the saved hyperlink pen.
            // Unrelated commands such as OSC 88 may share its first byte.
            // libghostty-vt 1.0.1 accepts 2046 bytes of parameters + URI.
            // A longer command is ignored, leaving the previous link active.
            // Replace only after completion. Preserve ESC for a split ST.
            if (self.used > 2046 + "8;;".len and std.mem.startsWith(u8, &self.packet, "8;")) {
                self.compactLink() catch {
                    self.link_len = 0;
                };
                const body = if (self.link_len == 0) "8;;" else self.link[0..self.link_len];
                var buf: [4100]u8 = undefined;
                const command = std.fmt.bufPrint(&buf, "\x1b]{s}\x07{s}", .{ body, if (stop == c.GHOSTTY_TERMINAL_STRING_END_ST_ESC) "\x1b" else "" }) catch unreachable;
                c.ghostty_terminal_vt_write(term.handle, command.ptr, command.len);
                return;
            }
            if (self.overflow) return;
            var fields = std.mem.splitScalar(u8, self.packet[0..self.used], ';');
            const code = fields.first();
            if (std.mem.eql(u8, code, "8")) {
                _ = fields.next() orelse return;
                if (fields.index == null) return;
                self.link_len = if (fields.rest().len == 0) 0 else if (safeOscText(self.packet[0..self.used])) self.used else self.link.len + 1;
                if (self.link_len == self.used) @memcpy(self.link[0..self.used], self.packet[0..self.used]);
                return;
            }
            if (std.mem.eql(u8, code, "66")) {
                const params = fields.next() orelse return;
                return sizedText(term, params, fields.rest(), stop == c.GHOSTTY_TERMINAL_STRING_END_ST_ESC);
            }
            if (std.mem.eql(u8, code, "176")) {
                const id = fields.rest();
                if (self.used < 4 or std.mem.eql(u8, id, "?")) return;
                term.output.alerts.app_id = if (id.len == 0) @splat(0) else parseAppId(id) catch return;
                term.output.app_id_dirty = id.len != 0;
                return;
            }
            if (self.used > 32) return;
            if (std.mem.eql(u8, code, "555")) {
                term.output.alerts.flash = true;
                return;
            }
            if (std.mem.eql(u8, code, "111") and fields.rest().len == 0) {
                self.background_alpha = null;
                return;
            }
            if (std.mem.eql(u8, code, "11")) {
                const color = parse(fields.rest()) orelse return;
                self.background_alpha = color.alpha;
                if (color.alpha != null) {
                    // Give libghostty only normalized RGB. Preserve the pending
                    // ESC of a split ST just as for the Sixel cursor adjustment.
                    var buf: [24]u8 = undefined;
                    const rgb = color.rgb;
                    const command = std.fmt.bufPrint(&buf, "\x1b]11;#{x:0>2}{x:0>2}{x:0>2}\x07{s}", .{ rgb.r, rgb.g, rgb.b, if (stop == c.GHOSTTY_TERMINAL_STRING_END_ST_ESC) @as([]const u8, "\x1b") else "" }) catch unreachable;
                    c.ghostty_terminal_vt_write(term.handle, command.ptr, command.len);
                }
                return;
            }
            const alerts = &term.output.alerts;
            if (std.mem.eql(u8, code, "117") or std.mem.eql(u8, code, "119")) {
                if (fields.rest().len == 0) self.overrides[@intFromBool(code[2] == '9')] = null;
                return;
            }
            const idx: usize = if (std.mem.eql(u8, code, "17")) 0 else if (std.mem.eql(u8, code, "19")) 1 else return;
            const spec = fields.rest();
            if (std.mem.eql(u8, spec, "?")) {
                const rgb = self.current(idx);
                var buf: [32]u8 = undefined;
                alerts.enqueue(std.fmt.bufPrint(&buf, "\x1b]{s};rgb:{x:0>4}/{x:0>4}/{x:0>4}{s}", .{ code, @as(u16, rgb.r) * 257, @as(u16, rgb.g) * 257, @as(u16, rgb.b) * 257, suffix }) catch unreachable);
            } else if (parse(spec)) |color| self.overrides[idx] = color.rgb;
        }
    };

    // libghostty answers known capabilities only. Match its hex-encoded
    // responses to the request so missing names get a negative reply in order.
    const Capabilities = struct {
        buffer: [8192]u8 = undefined,
        used: usize = 0,
        name: [128]u8 = undefined,
        name_len: usize = 0,

        // Additional foot 1.28.0 terminfo entries for features supported here.
        fn local(self: *const Capabilities, encoded: []const u8) ?[]const u8 {
            var decoded: [16]u8 = undefined;
            const key = std.fmt.hexToBytes(&decoded, encoded) catch return null;
            if (std.mem.eql(u8, key, "name") and self.name_len != 0) return self.name[0..self.name_len];
            const table = std.StaticStringMap([]const u8).initComptime(.{
                .{ "XF", "" }, // focus events
                .{ "bw", "" }, // reverse wrap
                .{ "pairs", "65536" },
                .{ "query-os-name", "Windows" },
                .{ "setab", "\x1b[%?%p1%{8}%<%t4%p1%d%e%p1%{16}%<%t10%p1%{8}%-%d%e48:5:%p1%d%;m" },
                .{ "setaf", "\x1b[%?%p1%{8}%<%t3%p1%d%e%p1%{16}%<%t9%p1%{8}%-%d%e38:5:%p1%d%;m" },
                .{ "Ms", "\x1b]52;%p1%s;%p2%s\x1b\\" },
                .{ "Se", "\x1b[ q" },
                .{ "Setulc", "\x1b[58:2::%p1%{65536}%/%d:%p1%{256}%/%{255}%&%d:%p1%{255}%&%d%;m" },
                .{ "Smulx", "\x1b[4:%p1%dm" },
                .{ "Ss", "\x1b[%p1%d q" },
                .{ "Sync", "\x1b[?2026%?%p1%{1}%-%tl%eh%;" },
                .{ "XM", "\x1b[?1006;1000%?%p1%{1}%=%th%el%;" },
                .{ "acsc", "``aaffggiijjkkllmmnnooppqqrrssttuuvvwwxxyyzz{{||}}~~" },
                .{ "cr", "\r" },
                .{ "csr", "\x1b[%i%p1%d;%p2%dr" },
                .{ "cub", "\x1b[%p1%dD" },
                .{ "cud", "\x1b[%p1%dB" },
                .{ "cuf", "\x1b[%p1%dC" },
                .{ "cup", "\x1b[%i%p1%d;%p2%dH" },
                .{ "cuu", "\x1b[%p1%dA" },
                .{ "dch", "\x1b[%p1%dP" },
                .{ "dl", "\x1b[%p1%dM" },
                .{ "dsl", "\x1b]2;\x1b\\" },
                .{ "ech", "\x1b[%p1%dX" },
                .{ "flash", "\x1b]555\x1b\\" },
                .{ "fsl", "\x1b\\" },
                .{ "hpa", "\x1b[%i%p1%dG" },
                .{ "ich", "\x1b[%p1%d@" },
                .{ "il", "\x1b[%p1%dL" },
                .{ "ind", "\n" },
                .{ "indn", "\x1b[%p1%dS" },
                .{ "initc", "\x1b]4;%p1%d;rgb:%p2%{255}%*%{1000}%/%2.2X/%p3%{255}%*%{1000}%/%2.2X/%p4%{255}%*%{1000}%/%2.2X\x1b\\" },
                .{ "oc", "\x1b]104\x1b\\" },
                .{ "rep", "%p1%c\x1b[%p2%{1}%-%db" },
                .{ "rin", "\x1b[%p1%dT" },
                .{ "rmcup", "\x1b[?1049l\x1b[23;0;0t" },
                .{ "rs1", "\x1bc" },
                .{ "rv", "\x1b\\[>1;[0-9][0-9][0-9][0-9][0-9][0-9];0c" },
                .{ "setrgbb", "\x1b[48:2::%p1%d:%p2%d:%p3%dm" },
                .{ "setrgbf", "\x1b[38:2::%p1%d:%p2%d:%p3%dm" },
                .{ "sgr", "%?%p9%t\x1b(0%e\x1b(B%;\x1b[0%?%p6%t;1%;%?%p5%t;2%;%?%p2%t;4%;%?%p1%p3%|%t;7%;%?%p4%t;5%;%?%p7%t;8%;m" },
                .{ "smcup", "\x1b[?1049h\x1b[22;0;0t" },
                .{ "u6", "\x1b[%i%d;%dR" },
                .{ "u8", "\x1b[?%[;0123456789]c" },
                .{ "vpa", "\x1b[%i%p1%dd" },
                .{ "xm", "\x1b[<%i%p3%d;%p1%d;%p2%d;%?%p4%tM%em%;" },
                .{ "xr", "\x1bP>\\|Termole\\([0-9]+\\.[0-9]+\\.[0-9]+\\)\x1b\\\\" },
                .{ "Cr", "\x1b]112\x1b\\" },
                .{ "Cs", "\x1b]12;%p1%s\x1b\\" },
                .{ "Rect", "\x1b[%p1%d;%p2%d;%p3%d;%p4%d;%p5%d$x" },
                .{ "TS", "\x1b]2;" },
                .{ "is2", "\x1b[!p\x1b[4l\x1b>" },
                .{ "nel", "\x1bE" },
                .{ "rmm", "\x1b[?1036h\x1b[?1034l" },
                .{ "rs2", "\x1b[!p\x1b[4l\x1b>" },
                .{ "setal", "\x1b[58:2::%p1%{65536}%/%d:%p1%{256}%/%{255}%&%d:%p1%{255}%&%d%;m" },
                .{ "smm", "\x1b[?1036l\x1b[?1034h" },
            });
            return table.get(key);
        }

        fn record(self: *Capabilities, bytes: []const u8) void {
            if (bytes.len > self.buffer.len - self.used) return;
            @memcpy(self.buffer[self.used..][0..bytes.len], bytes);
            self.used += bytes.len;
        }

        fn hex(bytes: []const u8) bool {
            if (bytes.len % 2 != 0) return false;
            for (bytes) |ch| if (!std.ascii.isHex(ch)) return false;
            return true;
        }

        fn finish(self: *Capabilities, request: []const u8, alerts: *Alerts) void {
            var remaining = self.buffer[0..self.used];
            var names = std.mem.splitScalar(u8, request, ';');
            while (names.next()) |name| {
                if (!hex(name)) continue;
                var suffix: ?[]const u8 = null;
                if (std.mem.startsWith(u8, remaining, "\x1bP1+r")) {
                    const end = std.mem.indexOf(u8, remaining, "\x1b\\") orelse return;
                    var pair = std.mem.splitScalar(u8, remaining[5..end], '=');
                    if (std.ascii.eqlIgnoreCase(pair.first(), name) and hex(pair.rest())) {
                        suffix = remaining[5 + name.len .. end];
                        remaining = remaining[end + 2 ..];
                    }
                }
                // Consume any matching library reply before overriding it so
                // subsequent names (including duplicates) stay synchronized.
                var encoded: [257]u8 = undefined;
                if (self.local(name)) |raw| {
                    suffix = if (raw.len == 0) "" else std.fmt.bufPrint(&encoded, "={X}", .{raw}) catch return;
                }
                const value = suffix orelse "";
                if (name.len + 7 + value.len > alerts.buffer.len - alerts.used) return;
                alerts.enqueue(if (suffix != null) "\x1bP1+r" else "\x1bP0+r");
                alerts.enqueue(name);
                alerts.enqueue(value);
                alerts.enqueue("\x1b\\");
            }
        }
    };

    pub const ShellEvents = struct {
        pub const Kind = enum { promptStart, inputStart, commandStart, commandEnd };
        pub const Item = struct {
            kind: Kind,
            exit_code: ?i32 = null,
            start: usize = 0,
            len: usize = 0,
        };
        items: [32]Item = undefined,
        count: usize = 0,
        bytes: [4096]u8 = undefined,
        used: usize = 0,

        pub fn detail(self: *const ShellEvents, item: Item) []const u8 {
            return self.bytes[item.start..][0..item.len];
        }

        fn push(self: *ShellEvents, info: *const c.GhosttyTerminalSemanticPrompt) void {
            if (self.count == self.items.len) return;
            const kind: Kind = switch (info.kind) {
                c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START => .promptStart,
                c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START => .inputStart,
                c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START => .commandStart,
                c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END => .commandEnd,
                else => return,
            };
            const item = &self.items[self.count];
            self.count += 1;
            item.* = .{ .kind = kind };
            if (kind == .commandEnd and info.has_exit_code) item.exit_code = info.exit_code;
            const payload = switch (kind) {
                .commandStart => info.command,
                .commandEnd => info.@"error",
                else => return,
            };
            if (payload.len == 0 or payload.len > self.bytes.len - self.used) return;
            const source = payload.ptr[0..payload.len];
            if (!std.unicode.utf8ValidateSlice(source)) return;
            item.start = self.used;
            item.len = source.len;
            @memcpy(self.bytes[self.used..][0..source.len], source);
            self.used += source.len;
        }
    };

    pub const Alerts = struct {
        const display_limit = 8;
        const control_limit = 128;
        const Entry = struct {
            action: Notification.Action,
            reply_offset: u16,
            index: u16,
            id_len: u8 = 0,
        };
        shell: ShellEvents = .{},
        // Allow a full palette query burst (256 replies of up to 28 bytes)
        // before the UI thread has a chance to drain the queue.
        buffer: [8192]u8 = undefined,
        used: usize = 0,
        ring: bool = false,
        script_ring: bool = false,
        script_start: usize = 0,
        flash: bool = false,
        app_id: ?AppId = null,
        ime: ?bool = null,
        displays: [display_limit]Notification = undefined,
        display_count: usize = 0,
        control_ids: [8192]u8 = undefined,
        ids_used: usize = 0,
        // Replies are generated during parsing, but notification controls
        // need live window state. Remember where each control belongs.
        entries: [display_limit + control_limit]Entry = undefined,
        // Resets apply between requests, even when both queues are full.
        reset_before: std.StaticBitSet(display_limit + control_limit + 1) = .empty,
        count: usize = 0,

        fn pushNotification(self: *Alerts, message: Notification) void {
            if (self.display_count == self.displays.len) return;
            self.displays[self.display_count] = message;
            self.entries[self.count] = .{ .action = .show, .reply_offset = @intCast(self.used), .index = @intCast(self.display_count) };
            self.display_count += 1;
            self.count += 1;
        }

        fn pushControl(self: *Alerts, action: Notification.Action, id: []const u8) void {
            if (self.count - self.display_count == control_limit or id.len > self.control_ids.len - self.ids_used) return;
            @memcpy(self.control_ids[self.ids_used..][0..id.len], id);
            self.entries[self.count] = .{ .action = action, .reply_offset = @intCast(self.used), .index = @intCast(self.ids_used), .id_len = @intCast(id.len) };
            self.ids_used += id.len;
            self.count += 1;
        }

        pub fn notification(self: *const Alerts, index: usize) Notification {
            const entry = self.entries[0..self.count][index];
            if (entry.action == .show) return self.displays[entry.index];
            var message = Notification{ .action = entry.action };
            @memcpy(message.id[0..entry.id_len], self.control_ids[entry.index..][0..entry.id_len]);
            return message;
        }

        pub fn lastNotification(self: *const Alerts) ?Notification {
            return if (self.count == 0) null else self.notification(self.count - 1);
        }

        pub fn replySegment(self: *const Alerts, index: usize) []const u8 {
            std.debug.assert(index <= self.count);
            const start = if (index == 0) 0 else self.entries[index - 1].reply_offset;
            const end = if (index == self.count) self.used else self.entries[index].reply_offset;
            return self.buffer[start..end];
        }

        pub fn replies(self: *const Alerts) []const u8 {
            return self.buffer[0..self.used];
        }
        fn enqueue(self: *Alerts, bytes: []const u8) void {
            if (bytes.len > self.buffer.len - self.used) return;
            @memcpy(self.buffer[self.used..][0..bytes.len], bytes);
            self.used += bytes.len;
        }
    };

    pub const ClipboardPolicy = enum { disabled, @"copy-enabled", @"paste-enabled", enabled };
    pub const ClipboardRequest = struct {
        target: u8,
        alternate: ?u8 = null,
        bel: bool = false,
        // null is a query, an empty slice is a clear operation.
        text: ?[]u8 = null,
        pub fn deinit(self: ClipboardRequest) void {
            if (self.text) |bytes| Output.alloc.free(bytes);
        }
    };
    // libghostty-vt 1.0.1 dispatches only single-location OSC 52.
    // Keep just the two distinct destinations, in the requested order.
    const MultiClipboard = struct {
        active: bool = false,
        matched: usize = 0,
        targets: usize = 0,
        first: ?u8 = null,
        second: ?u8 = null,
        payload: bool = false,
        data: std.ArrayList(u8) = .empty,

        fn reset(self: *MultiClipboard) void {
            self.data.deinit(Output.alloc);
            self.* = .{};
        }

        fn consume(self: *MultiClipboard, chunk: []const u8, end: ?c.GhosttyTerminalStringEnd, out: *Output) void {
            const prefix = "52;";
            var i: usize = 0;
            while (!self.payload and i < chunk.len) : (i += 1) {
                const ch = chunk[i];
                if (self.matched < prefix.len) {
                    if (ch != prefix[self.matched]) return self.reset();
                    self.matched += 1;
                } else if (ch == ';') {
                    if (self.targets < 2 or self.first == null) return self.reset();
                    self.payload = true;
                } else {
                    self.targets +|= 1;
                    if (ch != 'c' and ch != 's' and ch != 'p') continue;
                    if (self.first) |first| {
                        if ((first == 'c') != (ch == 'c') and self.second == null) self.second = ch;
                    } else self.first = ch;
                }
            }
            const queue = &out.clipboard;
            const max_encoded = std.base64.standard.Encoder.calcSize(1024 * 1024);
            if (chunk.len - i > max_encoded - self.data.items.len or queue.count == queue.items.len) return self.reset();
            self.data.appendSlice(Output.alloc, chunk[i..]) catch return self.reset();
            const terminator = end orelse return;
            defer self.reset();
            if (!self.payload or (terminator != c.GHOSTTY_TERMINAL_STRING_END_BEL and terminator != c.GHOSTTY_TERMINAL_STRING_END_ST_ESC and terminator != c.GHOSTTY_TERMINAL_STRING_END_ST_C1)) return;
            var request = ClipboardRequest{ .target = self.first.?, .alternate = self.second, .bel = terminator == c.GHOSTTY_TERMINAL_STRING_END_BEL };
            const raw = self.data.items;
            if (std.mem.eql(u8, raw, "?")) {
                if (out.policy != .enabled and out.policy != .@"paste-enabled") return;
            } else {
                if (out.policy != .enabled and out.policy != .@"copy-enabled") return;
                const decoder = if (std.mem.endsWith(u8, raw, "=")) &std.base64.standard.Decoder else &std.base64.standard_no_pad.Decoder;
                const len = decoder.calcSizeForSlice(raw) catch return;
                if (len > 1024 * 1024 - queue.bytes) return;
                const decoded = Output.alloc.alloc(u8, len) catch return;
                decoder.decode(decoded, raw) catch return Output.alloc.free(decoded);
                if (std.mem.indexOfScalar(u8, decoded, 0) != null or !std.unicode.utf8ValidateSlice(decoded)) return Output.alloc.free(decoded);
                request.text = decoded;
                queue.bytes += len;
            }
            queue.items[queue.count] = request;
            queue.count += 1;
        }
    };

    pub const ClipboardQueue = struct {
        items: [16]ClipboardRequest = undefined,
        count: usize = 0,
        bytes: usize = 0,
        pub fn clear(self: *ClipboardQueue) void {
            for (self.items[0..self.count]) |request| request.deinit();
            self.* = .{};
        }
        fn push(self: *ClipboardQueue, location: c.GhosttyClipboardLocation, content: ?[]const u8) void {
            if (self.count == self.items.len) return;
            var request = ClipboardRequest{ .target = switch (location) {
                c.GHOSTTY_CLIPBOARD_LOCATION_STANDARD => 'c',
                c.GHOSTTY_CLIPBOARD_LOCATION_PRIMARY => 'p',
                c.GHOSTTY_CLIPBOARD_LOCATION_SELECTION => 's',
                else => return,
            } };
            if (content) |bytes_in| {
                if (bytes_in.len > 1024 * 1024 - self.bytes or std.mem.indexOfScalar(u8, bytes_in, 0) != null or !std.unicode.utf8ValidateSlice(bytes_in)) return;
                request.text = Output.alloc.dupe(u8, bytes_in) catch return;
                self.bytes += bytes_in.len;
            }
            self.items[self.count] = request;
            self.count += 1;
        }
    };

    pub fn notificationSymbol(self: Terminal, serial: u64) ?KittyNotification.Symbol {
        if (serial != 0) for (&self.output.kitty.icons) |*icon| {
            if (icon.serial == serial and icon.png.items.len == 0) return icon.symbol;
        };
        return null;
    }

    pub fn notificationPng(self: Terminal, a: std.mem.Allocator, serial: u64) !?[]u8 {
        if (serial != 0) for (&self.output.kitty.icons) |*icon| {
            if (icon.serial == serial) return try a.dupe(u8, icon.png.items);
        };
        return null;
    }

    pub fn notificationPolicy(self: Terminal, inhibit_focused: bool) void {
        self.output.kitty.inhibit_focused = inhibit_focused;
    }

    pub fn clipboardPolicy(self: Terminal, policy: ClipboardPolicy) void {
        // libghostty retains partial single-target sequences across writes.
        // Re-enabling access must not authorize the tail of an old request.
        self.output.clipboard_started = false;
        self.output.multi.reset();
        self.output.clipboard.clear();
        self.output.policy = policy;
    }

    pub fn takeClipboard(self: Terminal) ClipboardQueue {
        const queue = self.output.clipboard;
        self.output.clipboard = .{};
        return queue;
    }

    pub fn resetScriptEvents(self: Terminal, enabled: bool) void {
        self.output.script_events = enabled;
        self.output.alerts.shell = .{};
        // Keep native alerts and protocol replies in order across reload,
        // but only dispatch subsequent events to the new script.
        self.output.alerts.script_start = self.output.alerts.count;
        self.output.alerts.script_ring = false;
    }

    pub fn notificationResetPending(self: Terminal) bool {
        return self.output.alerts.reset_before.count() != 0;
    }

    pub fn hasAlerts(self: Terminal) bool {
        if (self.notificationResetPending()) return true;
        if (self.output.alerts.ime != null) return true;
        if (self.output.alerts.shell.count != 0 or self.output.alerts.flash or self.output.alerts.app_id != null) return true;
        return self.output.alerts.used != 0 or self.output.clipboard.count != 0 or self.output.alerts.ring or self.output.alerts.count != 0;
    }

    pub fn takeAlerts(self: Terminal) Alerts {
        const alerts = self.output.alerts;
        self.output.alerts = .{};
        return alerts;
    }

    const Output = struct {
        client: ?Pixels = null,
        monitor: ?Pixels = null,
        window_query: bool = false,
        revision: u64 = 0,
        screen_generation: u64 = 0,
        geometry: c.GhosttySizeReportSize,
        tabs: Tabs = .{},
        render_deadline: ?u64 = null,
        observer: Observer = .{},
        script_events: bool = false,
        grapheme_default: bool = true,
        hollow_block: bool = false,
        osc_colors: OscColors = .{},
        padding: ?Padding = null,
        width_state: WidthState = .{},
        compositions: ?*grid.Compositions = null,
        app_id_dirty: bool = false,
        color_stack: ColorStack = .{},
        visible: bool = false,
        focused: bool = false,
        light_theme: bool = false,
        sixel_enabled: bool = true,
        graphics: Sixel.State = .{},
        sixel_colors: [16]u32 = Sixel.defaults,
        sixel_bg: ?u32 = null,
        collecting: bool = false,
        dcs: std.ArrayList(u8) = .empty,
        capabilities: Capabilities = .{},
        images: std.ArrayList(Placement) = .empty,
        pixel_count: usize = 0,
        policy: ClipboardPolicy = .disabled,
        clipboard: ClipboardQueue = .{},
        clipboard_started: bool = false,
        multi: MultiClipboard = .{},
        alerts: Alerts = .{},
        kitty: KittyNotification = .{},
        title_dirty: bool = false,
        titles: [128][]u8 = undefined,
        title_depth: usize = 0,
        commands: [2]CommandOutput = .{ .{}, .{} },
        pivot: c.GhosttyTrackedGridRef = null,

        const CommandOutput = struct {
            start: c.GhosttyTrackedGridRef = null,
            after_cell: bool = false,
            last: ?[]u8 = null,

            fn clear(self: *CommandOutput) void {
                if (self.start != null) c.ghostty_tracked_grid_ref_free(self.start);
                if (self.last) |bytes| Output.alloc.free(bytes);
                self.* = .{};
            }
        };

        const alloc = std.heap.page_allocator;

        fn size(_: c.GhosttyTerminal, data: ?*anyopaque, out: *c.GhosttySizeReportSize) callconv(.c) bool {
            const self: *Output = @ptrCast(@alignCast(data.?));
            out.* = self.geometry;
            return true;
        }

        // Keep clipboard responses and other OSC traffic out of this channel.
        fn colorReplies(bytes: []const u8) bool {
            if (!std.mem.startsWith(u8, bytes, "\x1b]")) return false;
            var rest = bytes;
            while (rest.len != 0) {
                if (rest.len < 24) return false;
                const stop = std.mem.indexOfAnyPos(u8, rest, 2, "\x07\x1b") orelse return false;
                const end = stop + @as(usize, if (rest[stop] == 7) 1 else 2);
                if (end > rest.len or !colorReply(rest[0..end])) return false;
                rest = rest[end..];
            }
            return true;
        }

        fn colorReply(bytes: []const u8) bool {
            if (bytes.len < 24 or bytes.len > 28 or !std.mem.startsWith(u8, bytes, "\x1b]")) return false;
            const end = if (bytes[bytes.len - 1] == 7) bytes.len - 1 else if (std.mem.endsWith(u8, bytes, "\x1b\\")) bytes.len - 2 else return false;
            var fields = std.mem.splitScalar(u8, bytes[2..end], ';');
            const code = fields.first();
            if (std.mem.eql(u8, code, "4")) {
                const slot = fields.next() orelse return false;
                if (slot.len == 0 or slot.len > 3) return false;
                for (slot) |digit| if (!std.ascii.isDigit(digit)) return false;
                _ = std.fmt.parseInt(u8, slot, 10) catch return false;
            } else if (code.len != 2 or code[0] != '1' or code[1] < '0' or code[1] > '2') return false;
            const rgb = fields.next() orelse return false;
            if (fields.next() != null or rgb.len != 18 or !std.mem.startsWith(u8, rgb, "rgb:")) return false;
            for (rgb[4..], 0..) |ch, i| {
                if (i == 4 or i == 9) {
                    if (ch != '/') return false;
                } else if (!std.ascii.isHex(ch)) return false;
            }
            return true;
        }

        const identity = "Termole(" ++ @import("metadata").version ++ ")";

        fn version(_: c.GhosttyTerminal, _: ?*anyopaque) callconv(.c) c.GhosttyString {
            return .{ .ptr = identity.ptr, .len = identity.len };
        }

        fn settingReply(bytes: []const u8) bool {
            if (std.mem.eql(u8, bytes, "\x1bP0$r\x1b\\")) return true;
            if (bytes.len < 9 or bytes.len > 256 or !std.mem.startsWith(u8, bytes, "\x1bP1$r") or !std.mem.endsWith(u8, bytes, "\x1b\\")) return false;
            const params = bytes[5 .. bytes.len - 3];
            switch (bytes[bytes.len - 3]) {
                'm' => for (params) |ch| {
                    if (!std.ascii.isDigit(ch) and ch != ';' and ch != ':') return false;
                },
                'r' => {
                    const sep = std.mem.indexOfScalar(u8, params, ';') orelse return false;
                    if (sep == 0 or sep + 1 == params.len) return false;
                    for (params, 0..) |ch, i| if (i != sep and !std.ascii.isDigit(ch)) return false;
                },
                'q' => return params.len == 2 and params[0] >= '0' and params[0] <= '6' and params[1] == ' ',
                else => return false,
            }
            return true;
        }

        // ConPTY handles many other queries itself. Forward only recognized reports.
        fn reply(_: c.GhosttyTerminal, data: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
            const self: *Output = @ptrCast(@alignCast(data.?));
            const bytes = ptr[0..len];
            if (self.window_query and std.mem.endsWith(u8, bytes, "t")) return;
            if (std.mem.eql(u8, bytes, "\x1b[0n")) return self.alerts.enqueue(bytes);
            if (len >= 6 and len <= 14 and std.mem.startsWith(u8, bytes, "\x1b[") and bytes[len - 1] == 'R') {
                var coords = std.mem.splitScalar(u8, bytes[2 .. len - 1], ';');
                for (0..2) |_| {
                    const field = coords.next() orelse return;
                    if (field.len == 0 or field.len > 5) return;
                    for (field) |ch| if (!std.ascii.isDigit(ch)) return;
                }
                if (coords.next() == null) self.alerts.enqueue(bytes);
                return;
            }
            if (std.mem.eql(u8, bytes, "\x1b[>1;0;0c"))
                return self.alerts.enqueue("\x1b[>1;" ++ @import("metadata").firmware ++ ";0c");
            if (std.mem.eql(u8, bytes, "\x1bP!|00000000\x1b\\"))
                return self.alerts.enqueue("\x1bP!|5445524d\x1b\\"); // TERM
            if (len >= 7 and len <= 18 and std.mem.startsWith(u8, bytes, "\x1b[") and std.mem.endsWith(u8, bytes, "$y")) {
                const start: usize = if (bytes[2] == '?') 3 else 2;
                if (bytes[len - 4] != ';' or bytes[len - 3] < '0' or bytes[len - 3] > '4') return;
                if (start >= len - 4) return;
                for (bytes[start .. len - 4]) |ch| if (!std.ascii.isDigit(ch)) return;
                return self.alerts.enqueue(bytes);
            }
            if (colorReplies(bytes)) return self.alerts.enqueue(bytes);
            if (std.mem.eql(u8, bytes, "\x1bP>|" ++ identity ++ "\x1b\\")) return self.alerts.enqueue(bytes);
            if (len >= 5 and len <= 7 and std.mem.startsWith(u8, bytes, "\x1b[?") and bytes[len - 1] == 'u') {
                for (bytes[3 .. len - 1]) |ch| if (!std.ascii.isDigit(ch)) return;
                return self.alerts.enqueue(bytes);
            }
            if (settingReply(bytes)) return self.alerts.enqueue(bytes);
            if (self.collecting and std.mem.startsWith(u8, bytes, "\x1bP1+r")) return self.capabilities.record(bytes);
            if (std.mem.eql(u8, bytes, "\x1b[?62;22c")) {
                // Rectangular editing is provided by Termole. OSC 52 copy
                // permission is independent of clipboard query permission.
                const copy = self.policy == .enabled or self.policy == .@"copy-enabled";
                return self.alerts.enqueue(if (self.sixel_enabled)
                    (if (copy) "\x1b[?62;4;22;28;52c" else "\x1b[?62;4;22;28c")
                else
                    (if (copy) "\x1b[?62;22;28;52c" else "\x1b[?62;22;28c"));
            }
            if (len < 8 or len > 64 or !std.mem.startsWith(u8, bytes, "\x1b[") or bytes[len - 1] != 't') return;
            var fields = std.mem.splitScalar(u8, bytes[2 .. len - 1], ';');
            const code = fields.first();
            const count: usize = if (std.mem.eql(u8, code, "48")) 4 else if (code.len == 1 and std.mem.indexOfScalar(u8, "4689", code[0]) != null) 2 else return;
            for (0..count) |_| {
                const field = fields.next() orelse return;
                if (field.len == 0) return;
                for (field) |ch| if (!std.ascii.isDigit(ch)) return;
            }
            if (fields.next() == null) self.alerts.enqueue(bytes);
        }

        fn isText(mime: c.GhosttyString) bool {
            return mime.len != 0 and std.mem.eql(u8, mime.ptr[0..mime.len], "text/plain");
        }

        // The parser owns the callback arguments. Only retain owned UTF-8.
        fn clipWrite(_: c.GhosttyTerminal, data: ?*anyopaque, req: *const c.GhosttyClipboardWrite) callconv(.c) void {
            const self: *Output = @ptrCast(@alignCast(data.?));
            if (!self.clipboard_started) return;
            if (self.policy != .enabled and self.policy != .@"copy-enabled") return;
            if (req.contents_len == 0) return self.clipboard.push(req.location, "");
            if (req.contents_len != 1 or !isText(req.contents[0].mime)) return;
            const value = req.contents[0].data;
            self.clipboard.push(req.location, if (value.len == 0) "" else value.ptr[0..value.len]);
        }

        fn clipRead(_: c.GhosttyTerminal, data: ?*anyopaque, req: *const c.GhosttyClipboardRead) callconv(.c) void {
            const self: *Output = @ptrCast(@alignCast(data.?));
            if (!self.clipboard_started) return;
            if (self.policy != .enabled and self.policy != .@"paste-enabled") return;
            if (req.list or req.mimes_len != 1 or !isText(req.mimes[0])) return;
            self.clipboard.push(req.location, null);
        }

        fn renderHold(_: c.GhosttyTerminal, data: ?*anyopaque, held: bool) callconv(.c) void {
            const self: *Output = @ptrCast(@alignCast(data.?));
            self.render_deadline = if (held) GetTickCount64() + 1000 else null;
        }

        fn bell(_: c.GhosttyTerminal, data: ?*anyopaque) callconv(.c) void {
            const self: *Output = @ptrCast(@alignCast(data.?));
            if (self.observer.enabled) {
                self.alerts.ring = true;
                self.alerts.script_ring = self.script_events;
            }
        }

        fn titleChanged(_: c.GhosttyTerminal, data: ?*anyopaque) callconv(.c) void {
            const self: *Output = @ptrCast(@alignCast(data.?));
            self.title_dirty = true;
        }

        fn reset(_: c.GhosttyTerminal, data: ?*anyopaque) callconv(.c) void {
            const self: *Output = @ptrCast(@alignCast(data.?));
            const revision = self.revision +% 1;
            const generation = self.screen_generation +% 1;
            const script_events = self.script_events;
            const grapheme_default = self.grapheme_default;
            const hollow_block = self.hollow_block;
            const restore_id = self.app_id_dirty or self.alerts.app_id != null;
            const restore_ime = !self.observer.ime or self.alerts.ime != null;
            const client = self.client;
            const monitor = self.monitor;
            const method = self.width_state.method;
            self.clear();
            self.width_state.method = method;
            self.client = client;
            self.monitor = monitor;
            self.script_events = script_events;
            self.grapheme_default = grapheme_default;
            self.hollow_block = hollow_block;
            self.revision = revision;
            self.screen_generation = generation;
            self.alerts = .{};
            self.alerts.reset_before.set(0);
            if (restore_id) self.alerts.app_id = @splat(0);
            if (restore_ime) self.alerts.ime = true;
            self.title_dirty = true;
        }

        fn clear(self: *Output) void {
            self.osc_colors.long.deinit();
            self.osc_colors.extended.deinit(alloc);
            if (self.compositions) |table| table.release();
            for (self.titles[0..self.title_depth]) |saved| alloc.free(saved);
            self.color_stack.slots.deinit(alloc);
            self.dcs.deinit(alloc);
            self.multi.reset();
            self.kitty.packet.deinit(alloc);
            for (&self.kitty.icons) |*icon| icon.png.deinit(alloc);
            self.kitty.clear();
            for (self.images.items) |image| image.deinit();
            self.images.deinit(alloc);
            self.clipboard.clear();
            if (self.pivot != null) c.ghostty_tracked_grid_ref_free(self.pivot);
            for (&self.commands) |*command| command.clear();
            self.* = .{ .osc_colors = .{ .defaults = self.osc_colors.defaults, .default_alpha = self.osc_colors.default_alpha }, .light_theme = self.light_theme, .visible = self.visible, .focused = self.focused, .kitty = .{ .serial = self.kitty.serial, .inhibit_focused = self.kitty.inhibit_focused }, .policy = self.policy, .geometry = self.geometry, .sixel_enabled = self.sixel_enabled, .sixel_colors = self.sixel_colors, .sixel_bg = self.sixel_bg };
        }

        fn event(handle: c.GhosttyTerminal, data: ?*anyopaque, info: [*c]const c.GhosttyTerminalSemanticPrompt) callconv(.c) void {
            const self: *Output = @ptrCast(@alignCast(data.?));
            if (self.script_events) self.alerts.shell.push(info);
            const term = Terminal{ .handle = handle, .output = self };
            const command = &self.commands[@intFromBool(term.isAlternate() catch return)];
            switch (info.*.kind) {
                c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START => {
                    if (command.start != null) c.ghostty_tracked_grid_ref_free(command.start);
                    command.start = null;
                    const point = term.screenCursor() catch return;
                    command.after_cell = term.pendingWrap() catch return;
                    var ref: c.GhosttyTrackedGridRef = null;
                    if (c.ghostty_terminal_grid_ref_track(handle, point, &ref) == c.GHOSTTY_SUCCESS) command.start = ref;
                },
                c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START => {
                    if (command.start == null) return;
                    // Only a primary prompt can substitute for a missing D.
                    if (info.*.kind == c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START and
                        info.*.prompt_kind != c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_PRIMARY) return;
                    defer {
                        c.ghostty_tracked_grid_ref_free(command.start);
                        command.start = null;
                    }
                    if (command.last) |bytes| alloc.free(bytes);
                    command.last = term.captureOutput(command, info.*.kind == c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END) catch null;
                },
                else => {},
            }
        }
    };

    fn screenCursor(self: Terminal) !c.GhosttyPoint {
        var total: usize = 0;
        var y: u16 = 0;
        var x: u16 = 0;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &x) != c.GHOSTTY_SUCCESS)
            return error.InvalidGeometry;
        const row = (total -| try self.dimension(c.GHOSTTY_TERMINAL_DATA_ROWS)) + y;
        return .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{ .x = x, .y = std.math.cast(u32, row) orelse return error.InvalidGeometry } } };
    }

    fn pendingWrap(self: Terminal) !bool {
        var wrap = false;
        if (c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &wrap) != c.GHOSTTY_SUCCESS)
            return error.InvalidGeometry;
        return wrap;
    }

    // Freeze the completed range before a prompt can overwrite the same line.
    fn captureOutput(self: Terminal, command: *const Output.CommandOutput, explicit_end: bool) ![]u8 {
        var start: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_tracked_grid_ref_point(command.start, c.GHOSTTY_POINT_TAG_SCREEN, &start) != c.GHOSTTY_SUCCESS)
            return error.NoCommandOutput;
        var end = try self.screenCursor();
        const pos = &end.value.coordinate;
        const wrap = try self.pendingWrap();
        const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
        // A pending wrap places the logical boundary after the tracked cell.
        // Resolve it after reflow, when that cell may no longer end a row.
        var leading_break = false;
        if (command.after_cell) {
            if (start.x < cols - 1) {
                start.x += 1;
            } else {
                if (pos.y <= start.y) return error.NoCommandOutput;
                leading_break = !try rowWraps(try self.screenRef(@as(u64, start.y) * cols, cols));
                start.y += 1;
                start.x = 0;
            }
        }
        const at_line_start = !wrap and pos.x == 0;
        if (leading_break and at_line_start and pos.y == start.y and explicit_end)
            return Output.alloc.dupe(u8, "\n");
        if (!wrap) {
            if (pos.x > 0) {
                pos.x -= 1;
            } else {
                if (pos.y == 0) return error.NoCommandOutput;
                pos.y -= 1;
                pos.x = cols - 1;
            }
        }
        if (pos.y < start.y or (pos.y == start.y and pos.x < start.x)) return error.NoCommandOutput;
        var selection = c.GhosttySelection{ .rectangle = false };
        const first = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = start } };
        if (c.ghostty_terminal_grid_ref(self.handle, first, &selection.start) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_grid_ref(self.handle, end, &selection.end) != c.GHOSTTY_SUCCESS)
            return error.NoCommandOutput;
        // The formatter drops trailing blank rows. Count hard boundaries
        // through the row before D, excluding soft wraps and the synthetic
        // line advance that a new prompt (A) can introduce.
        const raw = try self.formatRange(Output.alloc, selection);
        const bytes = if (leading_break) blk: {
            defer Output.alloc.free(raw);
            break :blk try std.mem.concat(Output.alloc, u8, &.{ "\n", raw });
        } else raw;
        if (!explicit_end or !at_line_start) return bytes;
        errdefer Output.alloc.free(bytes);
        var missing: usize = @as(usize, pos.y) - start.y + 1 + @as(usize, @intFromBool(leading_break));
        missing -|= std.mem.countScalar(u8, bytes, '\n');
        for (start.y..@as(usize, pos.y) + 1) |y| {
            if (missing == 0) break;
            if (try rowWraps(try self.screenRef(y * cols, cols))) missing -= 1;
        }
        if (missing == 0) return bytes;
        const result = try Output.alloc.realloc(bytes, try std.math.add(usize, bytes.len, missing));
        @memset(result[bytes.len..], '\n');
        return result;
    }
    // Caller owns the UTF-8 snapshot. Grid references never leave the session thread.
    pub fn text(self: Terminal, allocator: std.mem.Allocator, source: Source) ![]u8 {
        const selection: ?c.GhosttySelection = switch (source) {
            .active_selection => blk: {
                var current: c.GhosttySelection = undefined;
                const status = c.ghostty_terminal_get(self.handle, c.GHOSTTY_TERMINAL_DATA_SELECTION, &current);
                if (status == c.GHOSTTY_NO_VALUE) return error.NoSelection;
                if (status != c.GHOSTTY_SUCCESS) return error.SelectionFailed;
                break :blk current;
            },
            .scrollback => null,
            .command_output => return allocator.dupe(u8, self.output.commands[@intFromBool(try self.isAlternate())].last orelse return error.NoCommandOutput),
            .visible => .{
                .start = try self.viewportRef(.{ .x = 0, .y = 0 }),
                .end = try self.viewportRef(.{
                    .x = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS) - 1,
                    .y = try self.dimension(c.GHOSTTY_TERMINAL_DATA_ROWS) - 1,
                }),
                .rectangle = false,
            },
            .selected => |range| try self.selectionFor(range),
        };
        return self.formatRange(allocator, selection);
    }

    fn formatRange(self: Terminal, allocator: std.mem.Allocator, selection: ?c.GhosttySelection) ![]u8 {
        if (selection) |range| if (range.rectangle and self.output.padding != null) {
            const cols = try self.dimension(c.GHOSTTY_TERMINAL_DATA_COLS);
            const a = try self.screenOffset(range.start, cols);
            const b = try self.screenOffset(range.end, cols);
            var result: std.ArrayList(u8) = .empty;
            errdefer result.deinit(allocator);
            var row = @min(a / cols, b / cols);
            while (row <= @max(a / cols, b / cols)) : (row += 1) {
                const start = try self.screenRef(row * cols + @min(a % cols, b % cols), cols);
                const head = try self.refBoundary(start, true);
                const line = try self.formatCells(allocator, .{
                    .start = if ((try self.screenOffset(head, cols)) / cols == row) head else start,
                    .end = try self.screenRef(row * cols + @max(a % cols, b % cols), cols),
                    .rectangle = true,
                }, true);
                defer allocator.free(line);
                if (row != @min(a / cols, b / cols)) try result.append(allocator, '\n');
                try result.appendSlice(allocator, line);
            }
            return result.toOwnedSlice(allocator);
        };
        return self.formatCells(allocator, selection, true);
    }

    fn formatCells(self: Terminal, allocator: std.mem.Allocator, selection: ?c.GhosttySelection, trim: bool) ![]u8 {
        const unwrap = if (selection) |range| !range.rectangle else true;
        var fmt: c.GhosttyFormatter = null;
        if (c.ghostty_formatter_terminal_new(null, &fmt, self.handle) != c.GHOSTTY_SUCCESS)
            return error.FormatFailed;
        defer c.ghostty_formatter_free(fmt);
        if (!trim and c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_TRIM, &trim) != c.GHOSTTY_SUCCESS)
            return error.FormatFailed;
        if (c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap) != c.GHOSTTY_SUCCESS)
            return error.FormatFailed;
        if (selection) |*range| {
            if (c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_SELECTION, range) != c.GHOSTTY_SUCCESS)
                return error.FormatFailed;
        }
        var len: usize = 0;
        const result = c.ghostty_formatter_format_buf(fmt, null, 0, &len);
        if (result != c.GHOSTTY_OUT_OF_SPACE and result != c.GHOSTTY_SUCCESS)
            return error.FormatFailed;
        const buf = try allocator.alloc(u8, len);
        errdefer allocator.free(buf);
        if (len != 0 and (c.ghostty_formatter_format_buf(fmt, buf.ptr, len, &len) != c.GHOSTTY_SUCCESS or len != buf.len))
            return error.FormatFailed;
        if (self.output.padding) |p| {
            if (std.mem.indexOf(u8, buf, &p.bytes) != null) {
                var from: usize = 0;
                var clean: std.ArrayList(u8) = .empty;
                errdefer clean.deinit(allocator);
                const items = grid.Compositions.prefix(self.output.compositions);
                // Repetition can expand a compact cell reference thousands
                // of times. Bound extra snapshot memory without truncating.
                var extra: usize = 0;
                while (std.mem.indexOfPos(u8, buf, from, &p.bytes)) |at| {
                    try clean.appendSlice(allocator, buf[from..at]);
                    const sized = grid.Sized.decode(buf[at..], items);
                    extra += sized.payload().len -| sized.consumed;
                    if (extra > 64 * 1024 * 1024) return error.TextTooLarge;
                    try clean.appendSlice(allocator, sized.payload());
                    from = at + sized.consumed;
                }
                try clean.appendSlice(allocator, buf[from..]);
                const result_bytes = try clean.toOwnedSlice(allocator);
                allocator.free(buf);
                return result_bytes;
            }
        }
        return buf;
    }
};

test "long OSC 8 preserves groups across wrapping and rectangle edits without sharing terminals" {
    var term = try Terminal.init(8, 4);
    defer term.deinit();
    var other = try Terminal.init(8, 4);
    defer other.deinit();
    const pad: [3000]u8 = @splat('q');
    const uri = "https://example.org/" ++ pad;
    const command = "\x1b]8;id=" ++ pad ++ ";" ++ uri ++ "\x07";
    term.write(command ++ "123456789" ++ command ++ "X\x1b[2;1;2;2;1$rY");
    try std.testing.expectEqual(@as(usize, 2), term.output.osc_colors.long.names.count());
    var ids = Terminal.LinkIds{};
    defer ids.deinit();
    const a = std.testing.allocator;
    for ([_]Terminal.Cell{ .{ .x = 7, .y = 0 }, .{ .x = 0, .y = 1 }, .{ .x = 1, .y = 1 }, .{ .x = 2, .y = 1 } }) |cell| {
        const hit = try term.linkAt(a, cell) orelse return error.MissingLink;
        defer a.free(hit);
        try std.testing.expectEqualStrings(uri, hit);
        try std.testing.expectEqualStrings(&pad, try ids.read(term, cell) orelse return error.MissingId);
    }
    const name = term.output.osc_colors.long.names.get(uri).?;
    other.write("\x1b]8;;");
    other.write(name);
    other.write("\x07A");
    const literal = try other.explicitLinkAt(a, .{ .x = 0, .y = 0 }) orelse return error.MissingLink;
    defer a.free(literal);
    try std.testing.expectEqualStrings(name, literal);
    try std.testing.expect(!Terminal.isWebLink(literal));
    term.write("\x1b]8;;https://other/" ++ pad);
    term.output.osc_colors.overflow = true;
    term.write("\x07Z");
    try std.testing.expect(try term.explicitLinkAt(a, .{ .x = 3, .y = 1 }) == null);
}

test "OSC 8 growth failure preserves the buffered prefix and allows retry" {
    var osc = Terminal.OscColors{};
    const a = std.testing.allocator;
    defer osc.extended.deinit(a);
    @memset(&osc.packet, 'x');
    try osc.extendLink(a, "a");
    try std.testing.expectEqual(8192, osc.extended.capacity);
    const tail: [4096]u8 = @splat('y');
    var failed = std.testing.FailingAllocator.init(a, .{ .fail_index = 0, .resize_fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, osc.extendLink(failed.allocator(), &tail));
    try std.testing.expectEqual(4097, osc.extended.items.len);
    try osc.extendLink(a, &tail);
    try std.testing.expectEqual(16384, osc.extended.capacity);
    try std.testing.expectEqual('a', osc.extended.items[4096]);
    try std.testing.expectEqualStrings(&tail, osc.extended.items[4097..]);
}

test "OSC 8 accepts over 2048 unique fields totaling over 8 MiB and clears on RIS" {
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    const path: [4096]u8 = @splat('x');
    var buf: [64]u8 = undefined;
    for (0..2049) |i| {
        term.write(try std.fmt.bufPrint(&buf, "\x1b]8;;https://example.org/{d}/", .{i}));
        term.write(&path);
        term.write("\x07");
    }
    term.write("A");
    try std.testing.expectEqual(2049, term.output.osc_colors.long.names.count());
    const a = std.testing.allocator;
    const hit = try term.explicitLinkAt(a, .{ .x = 0, .y = 0 }) orelse return error.MissingLink;
    defer a.free(hit);
    try std.testing.expectEqualStrings("https://example.org/2048/" ++ path, hit);
    term.write("\x1bc");
    try std.testing.expectEqual(0, term.output.osc_colors.long.names.count());
}

test "OSC 8 grows beyond the inline and former 16 KiB limits and frees cancelled packets" {
    const a = std.testing.allocator;
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    const data: [65537]u8 = @splat('x');
    for ([_][]const u8{ "", "id=abc" }) |params| {
        const max = 2046 - params.len;
        for ([_]usize{ max, max + 1, 4093 - params.len, 5000, 16385, data.len }) |n| {
            for ([_][]const u8{ "\x07", "\x1b\\", "\x18" }) |end| {
                term.write("\x1b[H\x1b]8;;https://old\x07A\x1b]8;");
                term.write(params);
                term.write(";");
                var offset: usize = 0;
                while (offset < n) {
                    const next = @min(offset + 997, n);
                    term.write(data[offset..next]);
                    offset = next;
                }
                for (end) |b| term.write(&.{b});
                try std.testing.expectEqual(0, term.output.osc_colors.extended.capacity);
                term.write("B\x1b]8;;https://new\x07C\x1b]8;;\x07");
                const hit = try term.explicitLinkAt(a, .{ .x = 1, .y = 0 });
                defer if (hit) |uri| a.free(uri);
                if (end[0] == 0x18) {
                    try std.testing.expectEqualStrings("https://old", hit orelse return error.MissingLink);
                } else {
                    try std.testing.expectEqualStrings(data[0..n], hit orelse return error.MissingLink);
                }
                const after = try term.explicitLinkAt(a, .{ .x = 2, .y = 0 }) orelse return error.MissingLink;
                defer a.free(after);
                try std.testing.expectEqualStrings("https://new", after);
            }
        }
    }
}

test "OSC 8 counts UTF-8 bytes across split writes and resumes within the same write" {
    const a = std.testing.allocator;
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    const params = "id=分组";
    const base = "https://example.org/";
    const padding: [2046 - params.len - base.len - "界".len]u8 = @splat('x');
    const uri = base ++ padding ++ "界";
    term.write("\x1b]8;" ++ params ++ ";" ++ uri[0 .. uri.len - 1]);
    term.write(uri[uri.len - 1 ..] ++ "\x1b\\A\x1b]8;" ++ params ++ ";" ++ uri ++ "y\x1b\\B\x1b]8;;https://next\x07C");
    const first = try term.explicitLinkAt(a, .{ .x = 0, .y = 0 }) orelse return error.MissingLink;
    defer a.free(first);
    try std.testing.expectEqualStrings(uri, first);
    const middle = try term.explicitLinkAt(a, .{ .x = 1, .y = 0 });
    defer if (middle) |hit| a.free(hit);
    try std.testing.expectEqualStrings(uri ++ "y", middle orelse return error.MissingLink);
    const last = try term.explicitLinkAt(a, .{ .x = 2, .y = 0 }) orelse return error.MissingLink;
    defer a.free(last);
    try std.testing.expectEqualStrings("https://next", last);
}

test "OSC 8 ID in a VT selection" {
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    term.write("\x1b]8;id=first;https://example.org\x07label\x1b]8;;\x07 plain");
    var reader = Terminal.LinkIds{};
    defer reader.deinit();
    try std.testing.expectEqualStrings("first", (try reader.read(term, .{ .x = 2, .y = 0 })).?);
    term.write("\x1b]8;;https://example.org\x07other\x1b]8;;\x07");
    try std.testing.expect(try reader.read(term, .{ .x = 12, .y = 0 }) == null);
    term.write("\r\n\x1b[1;34m\x1b]8;id=styled;https://example.org\x07a b\x1b]8;;\x07");
    try std.testing.expectEqualStrings("styled", (try reader.read(term, .{ .x = 1, .y = 1 })).?);
    const long_uri = "https://example.org/".* ++ @as([1980]u8, @splat('x'));
    const cell = Terminal.Cell{ .x = 0, .y = 2 };
    term.write("\x1b[3;1H\x1b]8;id=long;");
    term.write(&long_uri);
    term.write("\x07abc\x1b]8;;\x07");
    const uri = try term.explicitLinkAt(std.testing.allocator, cell) orelse return error.MissingLink;
    defer std.testing.allocator.free(uri);
    try std.testing.expectEqual(long_uri.len, uri.len);
    try std.testing.expectEqualStrings("long", try reader.read(term, cell) orelse return error.MissingId);
    try std.testing.expect(reader.overflow.items.len > long_uri.len);
    try std.testing.expectEqualStrings("first", (try reader.read(term, .{ .x = 2, .y = 0 })).?);
}

test "links use OSC 8 targets, include wide tails and end with the closing marker" {
    const a = std.testing.allocator;
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    term.write("\x1b]8;;https://example.org/target\x1b\\中label\x1b]8;;\x1b\\ plain");
    const uri = (try term.linkAt(a, .{ .x = 1, .y = 0 })).?;
    defer a.free(uri);
    try std.testing.expectEqualStrings("https://example.org/target", uri);
    try std.testing.expect(try term.linkAt(a, .{ .x = 9, .y = 0 }) == null);
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try view.begin(term.handle);
    const cells = try view.finish(arena.allocator());
    try std.testing.expect(cells[0].linked and cells[0].underline == .none and !cells[cells.len - 1].linked);
}

test "plain link hit testing follows compressed and expanded OSC 66 spans" {
    const a = std.testing.allocator;
    var term = try Terminal.init(12, 4);
    defer term.deinit();
    term.write("\x1b]66;w=2;https://\x07a\x1b]66;w=5;.org\x07/path!");
    for (0..13) |index| {
        const hit = try term.linkAt(a, .{ .x = @intCast(index % 12), .y = @intCast(index / 12) });
        defer if (hit) |uri| a.free(uri);
        try std.testing.expectEqualStrings("https://a.org/path", hit orelse return error.MissingLink);
    }
    try std.testing.expect(try term.linkAt(a, .{ .x = 1, .y = 1 }) == null);
    term.write("\r\nhttps://a\x1b]66;w=1;中\x07");
    try std.testing.expect(try term.linkAt(a, .{ .x = 2, .y = 2 }) == null);
    term.write("\x1bc https://ab\x1b]66;w=4;.org\x07");
    const across = (try term.linkAt(a, .{ .x = 2, .y = 1 })).?;
    defer a.free(across);
    try std.testing.expectEqualStrings("https://ab.org", across);
}

test "plain link copy recognizes schemes and balanced delimiters across soft wraps" {
    var term = try Terminal.init(11, 6);
    defer term.deinit();
    const a = std.testing.allocator;
    for (Terminal.link_prefixes) |prefix| {
        var buf: [64]u8 = undefined;
        const target = try std.fmt.bufPrint(&buf, "{s}example.org/part", .{prefix});
        term.write("\x1bc");
        term.write(target);
        const uri = (try term.linkAt(a, .{ .x = 0, .y = 1 })).?;
        defer a.free(uri);
        try std.testing.expectEqualStrings(target, uri);
        try std.testing.expectEqual(prefix[0] == 'h', Terminal.isWebLink(uri));
    }
    for ([_][2][]const u8{
        .{ "https://a[abc]d", "https://a[abc]d" },
        .{ "https://a[abc", "https://a" },
        .{ "https://a()b", "https://a" },
        .{ "https://a{abc}", "https://a" },
        .{ "https://a'bc", "https://a'bc" },
        .{ "https://a'bc'", "https://a'bc'" },
        .{ "https://a\"bc\"", "https://a\"bc\"" },
        .{ "https://a\"bc", "https://a" },
        .{ "https://a''", "https://a" },
    }) |pair| {
        term.write("\x1bc");
        term.write(pair[0]);
        const uri = (try term.linkAt(a, .{ .x = 8, .y = 0 })).?;
        defer a.free(uri);
        try std.testing.expectEqualStrings(pair[1], uri);
    }
}

test "plain links cannot borrow visible text from an OSC 8 target" {
    var term = try Terminal.init(16, 4);
    defer term.deinit();
    term.write("https://fake.\x1b]8;;https://real\x07org/path\x1b]8;;\x07 https://ok");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try term.linkAt(a, .{ .x = 0, .y = 0 }) == null);
    try std.testing.expectEqualStrings("https://real", (try term.linkAt(a, .{ .x = 1, .y = 1 })).?);
    try std.testing.expectEqualStrings("https://ok", (try term.linkAt(a, .{ .x = 7, .y = 1 })).?);
}

test "plain links join soft wraps only and trim unbalanced punctuation" {
    const a = std.testing.allocator;
    var term = try Terminal.init(16, 4);
    defer term.deinit();
    term.write("中 (https://example.org/a(b)).\r\nnext");
    const uri = (try term.linkAt(a, .{ .x = 2, .y = 1 })).?;
    defer a.free(uri);
    try std.testing.expectEqualStrings("https://example.org/a(b)", uri);
    try std.testing.expect(try term.linkAt(a, .{ .x = 0, .y = 2 }) == null);
    try std.testing.expect(try term.linkAt(a, .{ .x = 3, .y = 0 }) == null);
    term.write("\r\nhttps://a中");
    try std.testing.expect(try term.linkAt(a, .{ .x = 2, .y = 3 }) == null);
    for ([_][]const u8{ "file:///C:/test", "javascript:bad", "http://", "https:///path", "https://a\r\nb", "https://a\\b" }) |bad|
        try std.testing.expect(!Terminal.isWebLink(bad));
}

test "grid applies foot and foot-direct terminfo setaf and setab sequences" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const palette = try term.defaultPalette();
    // ncurses tput, color index 123 and direct RGB 0x123456 (1193046).
    term.write("\x1b[38:5:123m\x1b[48:2::18:52:86mA\x1b[38:2::18:52:86m\x1b[48:5:123mB");
    try view.begin(term.handle);
    const cells = try view.finish(arena.allocator());
    const rgb = grid.Rgb{ .r = 18, .g = 52, .b = 86 };
    try std.testing.expectEqual(palette[123], cells[0].fg);
    try std.testing.expectEqual(rgb, cells[0].bg);
    try std.testing.expectEqual(rgb, cells[1].fg);
    try std.testing.expectEqual(palette[123], cells[1].bg);
}

test "grid preserves truecolor, inverse, wide cells and combining marks" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    term.write("\x1b[1;3;4;9;38;2;255;64;32;48;2;10;20;30mA\x1b[7mB\x1b[0m中e\u{301}!");
    try view.begin(term.handle);
    const cells = try view.finish(arena.allocator());
    try std.testing.expect(cells[0].bold and cells[0].italic and cells[0].underline == .single and cells[0].strike);
    try std.testing.expectEqual(grid.Rgb{ .r = 255, .g = 64, .b = 32 }, cells[0].fg);
    try std.testing.expectEqual(grid.Rgb{ .r = 10, .g = 20, .b = 30 }, cells[0].bg);
    try std.testing.expectEqual(cells[0].bg, cells[1].fg);
    try std.testing.expectEqual(cells[0].fg, cells[1].bg);
    try std.testing.expectEqual(@as(u16, 4), cells[3].x);
    try std.testing.expectEqualSlices(u16, &.{ 'e', 0x301 }, cells[3].text);
    try std.testing.expectEqual(@as(u16, 5), cells[4].x);
}

test "SGR blink follows viewport, reset and concealment" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    term.write("\x1b[5;38;2;120;160;200mA\x1b[25mB");
    try view.begin(term.handle);
    const cells = try view.finish(arena.allocator());
    try std.testing.expect(view.has_blink and cells[0].blink and !cells[1].blink);
    view.blink_dim = true;
    view.intensity.dim_amount = 2;
    try std.testing.expectEqual(grid.Rgb{ .r = 60, .g = 80, .b = 100 }, view.foregroundFor(&cells[0]));
    try std.testing.expectEqual(cells[0].fg, view.foregroundFor(&cells[1]));
    term.write("\r\nplain\r\n\x1b[5;8;44mhidden\x1b[0m");
    try view.begin(term.handle);
    _ = try view.finish(arena.allocator());
    try std.testing.expect(!view.has_blink);
    try term.scroll(.top);
    try view.begin(term.handle);
    _ = try view.finish(arena.allocator());
    try std.testing.expect(view.has_blink);
    term.write("\x1bc");
    try view.begin(term.handle);
    _ = try view.finish(arena.allocator());
    try std.testing.expect(!view.has_blink);
}

test "faint and bold use live RGB matches and re-render existing cells" {
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var palette = try term.defaultPalette();
    palette[1] = .{ .r = 100, .g = 40, .b = 20 };
    palette[9] = .{ .r = 240, .g = 60, .b = 30 };
    try term.setColors(&palette, null, null);
    term.write("\x1b[2;31mA\x1b[91mB\x1b[38;2;100;40;20mC\x1b[38;2;80;120;160mD\x1b[22;1;31mE\x1b[38;2;80;120;160mF\x1b[22mG\x1b[7;2;41mH");
    view.intensity.dim[1] = .{ .r = 42, .g = 30, .b = 11 };
    view.intensity.dim_amount = 2;
    view.intensity.bold = .palette;
    try view.begin(term.handle);
    const first = try view.finish(arena.allocator());
    try std.testing.expectEqual(8, first.len);
    for ([_]usize{ 0, 2, 7 }) |i| try std.testing.expectEqual(view.intensity.dim[1].?, first[i].fg);
    try std.testing.expectEqual(palette[1], first[1].fg);
    try std.testing.expectEqual(grid.Rgb{ .r = 40, .g = 60, .b = 80 }, first[3].fg);
    try std.testing.expectEqual(palette[9], first[4].fg);
    try std.testing.expectEqual(first[6].fg, first[5].fg);
    try std.testing.expect(first[5].bold and !first[6].bold);
    view.intensity = .{ .dim_target = .white, .dim_amount = 2, .bold = .blend, .bold_amount = 2 };
    try view.begin(term.handle);
    const light = try view.finish(arena.allocator());
    try std.testing.expectEqual(grid.Rgb{ .r = 167, .g = 187, .b = 207 }, light[3].fg);
    try std.testing.expectEqual(light[3].fg, light[5].fg);
    try std.testing.expectEqual(first[6].fg, light[6].fg);
}

test "selection reveals only the concealed glyphs it copies" {
    var term = try Terminal.init(12, 3);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    term.write("\x1b[8;4;53mA中\x1b]66;w=5;组合\x07Z\x1b[0m!");
    try term.beginFrame(&view);
    try std.testing.expectEqual(1, (try view.finish(a)).len);
    for ([_]u16{ 2, 5 }) |start| {
        try term.selectRange(.{ .start = .{ .x = start, .y = 0 }, .end = .{ .x = 5, .y = 0 }, .rectangle = true });
        try std.testing.expectEqualStrings(if (start == 2) "中组合" else "组合", try term.text(a, .active_selection));
        try term.beginFrame(&view);
        const cells = try view.finish(a);
        const first: usize = if (start == 2) 1 else 3;
        try std.testing.expectEqual(9 - first, cells.len);
        for (cells[0 .. cells.len - 1], first..) |cell, x| {
            try std.testing.expectEqual(x, cell.x);
            try std.testing.expectEqual(view.selection_bg, cell.bg);
            try std.testing.expect(cell.overline and cell.underline != .none);
            if (x == 1) try std.testing.expectEqualSlices(u16, &.{'中'}, cell.text);
            if (x == 3) try std.testing.expectEqualSlices(u16, &.{ '组', '合' }, cell.text);
        }
        term.clearSelection();
        try term.beginFrame(&view);
        try std.testing.expectEqual(1, (try view.finish(a)).len);
    }
}

test "rectangular selection preserves intensity across all columns of an OSC 66 glyph" {
    var term = try Terminal.init(12, 3);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    term.write("\x1b[2;4;9m\x1b]66;w=5;组合\x07\x1b[0m!\r\n\x1b[1;53m\x1b]66;w=5;组合\x07\x1b[0m!");
    for (0..5) |col| {
        try term.selectRange(.{ .start = .{ .x = @intCast(col), .y = 0 }, .end = .{ .x = @intCast(col), .y = 1 }, .rectangle = true });
        try term.beginFrame(&view);
        view.selection_fg = .{ .r = 120, .g = 120, .b = 120 };
        view.intensity = .{ .bold = .blend, .bold_amount = 2, .dim_amount = 2 };
        const cells = try view.finish(arena.allocator());
        try std.testing.expectEqual(12, cells.len);
        for ([_]u8{ 60, 187 }, 0..) |level, row| {
            for (cells[row * 6 ..][0..5]) |cell| {
                try std.testing.expectEqual(view.selection_bg, cell.bg);
                try std.testing.expectEqual(grid.Rgb{ .r = level, .g = level, .b = level }, cell.fg);
            }
            try std.testing.expect(!cells[row * 6 + 5].explicit_bg);
        }
    }
}

test "decorations span wide and explicitly sized glyphs before and after selection" {
    var term = try Terminal.init(16, 3);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    term.write("\x1b[4:3;53;9;58:2::17:34:51m中😀\x1b]66;w=4;组合\x07\x1b[0m!");
    for ([_]bool{ false, true }) |selected| {
        if (selected) try term.selectRange(.{ .start = .{ .x = 1, .y = 0 }, .end = .{ .x = 5, .y = 0 }, .rectangle = true });
        try term.beginFrame(&view);
        const cells = try view.finish(arena.allocator());
        try std.testing.expectEqual(9, cells.len);
        for (cells[0..8], 0..) |cell, x| {
            try std.testing.expectEqual(x, cell.x);
            try std.testing.expectEqual(grid.Underline.curly, cell.underline);
            try std.testing.expect(cell.overline and cell.strike);
            try std.testing.expectEqual(grid.Rgb{ .r = 17, .g = 34, .b = 51 }, cell.underline_color.?);
            if (selected) try std.testing.expectEqual(view.selection_bg, cell.bg);
        }
        try std.testing.expect(cells[8].underline == .none and !cells[8].strike and !cells[8].overline);
    }
}

test "SGR decoration styles, palette references, resets and concealment" {
    var term = try Terminal.init(24, 3);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    term.write("\x1b[4;53;58:2::17:34:51mA\x1b[4:2;55mB\x1b[4:3;58:5:2mC\x1b[4:4mD\x1b[4:5;59mE\x1b[24mF\x1b[8;4;53mG\x1b[0mH");
    try view.begin(term.handle);
    const cells = try view.finish(arena.allocator());
    try std.testing.expectEqual(7, cells.len);
    for ([_]grid.Underline{ .single, .double, .curly, .dotted, .dashed, .none, .none }, cells) |kind, cell| try std.testing.expectEqual(kind, cell.underline);
    try std.testing.expect(cells[0].overline and !cells[1].overline);
    try std.testing.expectEqual(grid.Rgb{ .r = 17, .g = 34, .b = 51 }, cells[1].underline_color.?);
    try std.testing.expectEqual((try term.defaultPalette())[2], cells[2].underline_color.?);
    try std.testing.expect(cells[4].underline_color == null and cells[6].x == 7);
    term.write("\x1b]4;2;rgb:ff/cc/11\x07");
    try view.begin(term.handle);
    const updated = try view.finish(arena.allocator());
    try std.testing.expectEqual(grid.Rgb{ .r = 255, .g = 204, .b = 17 }, updated[2].underline_color.?);
}

test "OSC 11 alpha is local, preserves RGB queries and resets on plain colors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    const palette = try term.defaultPalette();
    try term.setColors(&palette, null, .{ .r = 0x42 });
    for ("\x1b]11;[50]#123456\x1b\\X\x1b]11;?\x07") |ch| term.write(&.{ch});
    try std.testing.expectEqualStrings("\x1b]11;rgb:1212/3434/5656\x07", term.takeAlerts().replies());
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expectEqual(@as(f32, 0.5), view.background_alpha.?);
    try std.testing.expectEqual(grid.Rgb{ .r = 0x12, .g = 0x34, .b = 0x56 }, view.background);
    try term.setColors(&palette, null, .{ .r = 0x75 });
    term.write("\x1b]11;?\x07");
    try std.testing.expectEqualStrings("\x1b]11;rgb:1212/3434/5656\x07", term.takeAlerts().replies());
    term.write("\x1b]11;[0]#ffffff\x18\x1b]11;[bad]#ffffff\x07\x1b]11;rgba:ff/ff/ff/fffgg\x07");
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expectEqual(@as(f32, 0.5), view.background_alpha.?);
    term.write("\x1b]11;rgba:ab/cd/ef/8000\x07\x1b]11;?\x1b\\");
    try std.testing.expectEqualStrings("\x1b]11;rgb:abab/cdcd/efef\x1b\\", term.takeAlerts().replies());
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expectEqual(@as(f32, 32768.0 / 65535.0), view.background_alpha.?);
    term.write("\x1b]11;#334455\x07");
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expect(view.background_alpha == null);
    term.write("\x1b]11;[105]#ffffff\x07");
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expectEqual(@as(f32, 1), view.background_alpha.?);
    term.write("\x1b]111\x07");
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expect(view.background_alpha == null);
    try std.testing.expectEqual(grid.Rgb{ .r = 0x75 }, view.background);
    term.write("\x1b]11;[0]#ffffff\x07\x1bc");
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expect(view.background_alpha == null);
}

test "palette stack restores indexed and dynamic colors" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    term.write("\x1b]4;5;#112233\x07\x1b]11;#abcdef\x07\x1b[#P");
    term.write("\x1b]4;5;#ffffff\x07\x1b]11;#000000\x07\x1b[#Q");
    term.write("\x1b]4;5;?\x07\x1b]11;?\x07\x1b[#R");
    try std.testing.expectEqualStrings("\x1b]4;5;rgb:1111/2222/3333\x07\x1b]11;rgb:abab/cdcd/efef\x07\x1b[?0;1#Q", term.takeAlerts().replies());
}

test "palette pop after reload restores the snapshot without replacing new theme defaults" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    var palette = try term.defaultPalette();
    const red = grid.Rgb{ .r = 255 };
    const blue = grid.Rgb{ .b = 255 };
    palette[255] = red;
    try term.setColors(&palette, red, blue);
    try term.setCursorColor(red);
    term.setDefaultAlpha(0.75);
    term.write("\x1b[#P");
    palette[255] = blue;
    try term.setColors(&palette, blue, red);
    try term.setCursorColor(blue);
    term.setDefaultAlpha(1);
    const query = "\x1b]4;255;?\x07\x1b]10;?\x07\x1b]11;?\x07\x1b]12;?\x07";
    term.write("\x1b[#Q" ++ query);
    try std.testing.expectEqualStrings("\x1b]4;255;rgb:ffff/0000/0000\x07\x1b]10;rgb:ffff/0000/0000\x07\x1b]11;rgb:0000/0000/ffff\x07\x1b]12;rgb:ffff/0000/0000\x07", term.takeAlerts().replies());
    try std.testing.expectEqual(@as(f32, 0.75), term.output.osc_colors.background_alpha.?);
    term.write("\x1b]104\x07\x1b]110\x07\x1b]111\x07\x1b]112\x07" ++ query);
    try std.testing.expectEqualStrings("\x1b]4;255;rgb:0000/0000/ffff\x07\x1b]10;rgb:0000/0000/ffff\x07\x1b]11;rgb:ffff/0000/0000\x07\x1b]12;rgb:0000/0000/ffff\x07", term.takeAlerts().replies());
    try std.testing.expect(term.output.osc_colors.background_alpha == null);
}

test "indexed palette stack fills gaps, overwrites in place, bounds slots and isolates sessions" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    var other = try Terminal.init(20, 2);
    defer other.deinit();
    const report = "\x1b[#R";
    const query = "\x1b]17;?\x07";
    const red = "\x1b]17;rgb:ffff/0000/0000\x07";
    const blue = "\x1b]17;rgb:0000/0000/ffff\x07";
    const push = "\x1b]17;#ff0000\x07\x1b]11;[25]#808080\x07\x1b[3#P";
    for (push) |ch| term.write(&.{ch});
    term.write(report ++ "\x1b[2#Q" ++ report ++ query);
    try std.testing.expectEqualStrings("\x1b[?3;3#Q\x1b[?1;3#Q" ++ red, term.takeAlerts().replies());
    term.write("\x1b]17;#0000ff\x07\x1b]111\x07\x1b[#P\x1b[9#Q" ++ report);
    try std.testing.expectEqualStrings("\x1b[?2;3#Q", term.takeAlerts().replies());
    term.write("\x1b[3#Q" ++ query);
    try std.testing.expectEqualStrings(red, term.takeAlerts().replies());
    try std.testing.expectEqual(@as(f32, 0.25), term.output.osc_colors.background_alpha.?);
    term.write("\x1b[#Q" ++ query ++ report);
    try std.testing.expectEqualStrings(blue ++ "\x1b[?1;3#Q", term.takeAlerts().replies());
    try std.testing.expect(term.output.osc_colors.background_alpha == null);
    term.write("\x1b[99999#P\x1b[#P\x1b[1#\x18Q" ++ report);
    try std.testing.expectEqualStrings("\x1b[?128;128#Q", term.takeAlerts().replies());
    other.write("\x1b[#Q" ++ report);
    try std.testing.expectEqualStrings("\x1b[?0;0#Q", other.takeAlerts().replies());
    term.write("\x1bc" ++ report);
    try std.testing.expectEqualStrings("\x1b[?0;0#Q", term.takeAlerts().replies());
}

test "selection OSC overrides survive default changes and reset independently" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    var other = try Terminal.init(20, 2);
    defer other.deinit();
    const query = "\x1b]17;?\x07\x1b]19;?\x1b\\";
    const setup = "\x1b]17;#abc\x07\x1b]19;rgb:12/345/5678\x1b\\";
    for (setup) |ch| term.write(&.{ch});
    term.setSelectionDefaults(.{ .r = 255 }, .{ .b = 255 });
    term.write("\x1b]17;#fed\x18\x1b]19;rgb:ab//cd\x07\x1b]17;#123456789012345678901234567890\x07" ++ query);
    try std.testing.expectEqualStrings("\x1b]17;rgb:a0a0/b0b0/c0c0\x07\x1b]19;rgb:1212/3434/5656\x1b\\", term.takeAlerts().replies());
    other.write(query);
    try std.testing.expectEqualStrings("\x1b]17;rgb:2626/5b5b/9898\x07\x1b]19;rgb:ffff/ffff/ffff\x1b\\", other.takeAlerts().replies());
    term.write("\x1b]117\x07" ++ query);
    try std.testing.expectEqualStrings("\x1b]17;rgb:0000/0000/ffff\x07\x1b]19;rgb:1212/3434/5656\x1b\\", term.takeAlerts().replies());
    const defaults = "\x1b]17;rgb:0000/0000/ffff\x07\x1b]19;rgb:ffff/0000/0000\x1b\\";
    term.write("\x1b]119;\x1b\\" ++ query);
    try std.testing.expectEqualStrings(defaults, term.takeAlerts().replies());
    term.write("\x1b]17;[50]#abcdef\x07\x1b]19;rgba:1234/4567/89ab/ffff\x07" ++ query);
    try std.testing.expectEqualStrings("\x1b]17;rgb:abab/cdcd/efef\x07\x1b]19;rgb:1212/4545/8989\x1b\\", term.takeAlerts().replies());
    term.write(setup ++ "\x1bc" ++ query);
    try std.testing.expectEqualStrings(defaults, term.takeAlerts().replies());
}

test "all 256 palette queries fit before the next window dispatch" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    const palette = try term.defaultPalette();
    var request: [4096]u8 = undefined;
    var expected: [8192]u8 = undefined;
    var input: std.Io.Writer = .fixed(&request);
    var output: std.Io.Writer = .fixed(&expected);
    for (palette, 0..) |rgb, slot| {
        try input.print("\x1b]4;{d};?\x1b\\", .{slot});
        try output.print("\x1b]4;{d};rgb:{x:0>4}/{x:0>4}/{x:0>4}\x1b\\", .{ slot, @as(u16, rgb.r) * 257, @as(u16, rgb.g) * 257, @as(u16, rgb.b) * 257 });
    }
    term.write(input.buffered());
    try std.testing.expectEqualStrings(output.buffered(), term.takeAlerts().replies());
    term.write("\x1b]4;0;?;1;?\x1b\\");
    try std.testing.expectEqualStrings(output.buffered()[0 .. 2 * 26], term.takeAlerts().replies());
}

test "OSC color queries return current RGB values" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    var palette = try term.defaultPalette();
    palette[5] = .{ .r = 0xab, .g = 0x12, .b = 0x34 };
    try term.setColors(&palette, palette[5], .{});
    try term.setCursorColor(.{ .r = 0xff });
    term.write("\x1b]4;5;?\x07\x1b]10;?\x1b\\\x1b]11;?\x07\x1b]12;?\x07");
    try std.testing.expectEqualStrings("\x1b]4;5;rgb:abab/1212/3434\x07\x1b]10;rgb:abab/1212/3434\x1b\\\x1b]11;rgb:0000/0000/0000\x07\x1b]12;rgb:ffff/0000/0000\x07", term.takeAlerts().replies());
    term.write("\x1b]12;#112233\x07\x1b]12;?\x07\x1b]112\x07\x1b]12;?\x07");
    try std.testing.expectEqualStrings("\x1b]12;rgb:1111/2222/3333\x07\x1b]12;rgb:ffff/0000/0000\x07", term.takeAlerts().replies());
    try term.setCursorColor(null);
    term.write("\x1b]4;255;#224466\x07\x1b]4;255;?\x1b\\\x1b]12;?\x07");
    try std.testing.expectEqualStrings("\x1b]4;255;rgb:2222/4444/6666\x1b\\\x1b]12;rgb:abab/1212/3434\x07", term.takeAlerts().replies());
    for ([_][]const u8{ "\x1b]52;rgb:0000/0000/0000\x07", "\x1b]4;256;rgb:0000/0000/0000\x07", "\x1b]10;rgb:0000/00\x1b0/0000\x07", "\x1b]10;rgb:0000/0000/0000x" }) |bad|
        Terminal.Output.reply(term.handle, term.output, bad.ptr, bad.len);
    try std.testing.expectEqualStrings("", term.takeAlerts().replies());
}

test "palette reload recolors existing cells and preserves OSC overrides until reset" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const defaults = try term.defaultPalette();
    var palette = defaults;
    const red = grid.Rgb{ .r = 234, .g = 12, .b = 34 };
    const green = grid.Rgb{ .r = 17, .g = 255, .b = 51 };
    term.write("\x1b[31;48;5;255mA\x1b[0mB");
    palette[1] = red;
    palette[255] = green;
    try term.setColors(&palette, green, red);
    try view.begin(term.handle);
    const first = try view.finish(arena.allocator());
    try std.testing.expectEqual(red, first[0].fg);
    try std.testing.expectEqual(green, first[0].bg);
    try std.testing.expectEqual(green, first[1].fg);
    try std.testing.expectEqual(red, first[1].bg);
    term.write("\x1b]4;1;rgb:11/ff/33\x07\x1b]12;rgb:11/ff/33\x07");
    try term.setColors(&defaults, null, null);
    try view.begin(term.handle);
    const second = try view.finish(arena.allocator());
    try std.testing.expectEqual(green, view.cursor_color.?);
    try std.testing.expectEqual(green, second[0].fg);
    try std.testing.expectEqual(defaults[255], second[0].bg);
    term.write("\x1b]104;1\x07\x1b]112\x07");
    try view.begin(term.handle);
    const reset = try view.finish(arena.allocator());
    try std.testing.expect(view.cursor_color == null);
    try std.testing.expectEqual(defaults[1], reset[0].fg);
}

test "clearing theme colors restores the original default foreground and background" {
    var term = try Terminal.init(10, 2);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const palette = try term.defaultPalette();
    term.write("A");
    try view.begin(term.handle);
    const original = (try view.finish(arena.allocator()))[0];
    try term.setColors(&palette, .{}, .{ .r = 255, .g = 255, .b = 255 });
    try view.begin(term.handle);
    _ = try view.finish(arena.allocator());
    try term.setColors(&palette, null, null);
    try view.begin(term.handle);
    const current = (try view.finish(arena.allocator()))[0];
    try std.testing.expectEqual(original.fg, current.fg);
    try std.testing.expectEqual(original.bg, current.bg);
}

test "grid preserves explicit matching background even on erased cells" {
    var term = try Terminal.init(10, 2);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    view.configured_bg = .{ .r = 22, .g = 66, .b = 88 };
    term.write("A\x1b[48;2;22;66;88mB\x1b[K");
    try view.begin(term.handle);
    const cells = try view.finish(arena.allocator());
    try std.testing.expect(!cells[0].explicit_bg);
    try std.testing.expectEqual(view.background, cells[1].bg);
    try std.testing.expect(cells[1].explicit_bg and cells[2].explicit_bg);
}

test "fragmented emoji selectors and skin tone ZWJ sequences retain their cell boundaries" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ("©︎©️👩🏽‍💻!") |byte| term.write(&.{byte});
    try view.begin(term.handle);
    const cells = try view.finish(arena.allocator());
    inline for (.{ "©︎", "©️", "👩🏽‍💻", "!" }, .{ 0, 1, 3, 5 }, .{ 1, 2, 2, 1 }, 0..) |cluster, x, columns, i| {
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(cluster), cells[i].text);
        try std.testing.expectEqual(x, cells[i].x);
        try std.testing.expectEqual(columns, cells[i].columns);
    }
}

test "grid retains a split joined emoji in one wide glyph" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    term.write("👩");
    term.write("\u{200d}💻!");
    try view.begin(term.handle);
    const cells = try view.finish(arena.allocator());
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("👩‍💻"), cells[0].text);
    try std.testing.expectEqual(20, view.columns);
    try std.testing.expectEqual(2, cells[0].columns);
    try std.testing.expectEqual(1, cells[1].columns);
    try std.testing.expectEqual(2, cells[1].x);
    term.write("\x1b[?2027l\r\n👩‍💻!");
    try std.testing.expectEqual(5, (try term.cursor()).?.x);
    term.write("\x1bc👩‍💻!");
    try std.testing.expectEqual(3, (try term.cursor()).?.x);
    try term.graphemeDefault(false);
    term.write("\r\n👩‍💻!");
    try std.testing.expectEqual(5, (try term.cursor()).?.x);
    term.write("\x1b[?2027h\r\n👩‍💻!");
    try std.testing.expectEqual(3, (try term.cursor()).?.x);
    term.write("\x1bc👩‍💻!");
    try std.testing.expectEqual(5, (try term.cursor()).?.x);
}

test "tab movement stops at the last configured stop in either direction" {
    var term = try Terminal.init(30, 4);
    defer term.deinit();
    term.write("\x1b[10I\x1b[6n\x1b[10Z\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;25R\x1b[1;1R", term.takeAlerts().replies());
    for ("\x1b[3g\x1b[6G\x1bH\x1b[12G\x1bH\x1bH\r\x1b[5I\x1b[6n\x1b[9Z\x1b[6n") |byte| term.write(&.{byte});
    try std.testing.expectEqualStrings("\x1b[1;12R\x1b[1;6R", term.takeAlerts().replies());
    term.write("\x1b[g\r\t\x1b[6n\x1b[3g\x1b[Z\x1b[6n\t\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;12R\x1b[1;12R\x1b[1;30R", term.takeAlerts().replies());
    try term.resize(32, 4, 9, 18);
    term.write("\r\t\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;9R", term.takeAlerts().replies());
    term.write("\x1b[3g\x1b[7G\x1bH\x1b[!p\r\x1b[I\x1b[6n\r\t\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;7R\x1b[1;7R", term.takeAlerts().replies());
    try term.resize(32, 6, 9, 18);
    term.write("\r\x1b[I\x1b[6n\r\t\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;9R\x1b[1;9R", term.takeAlerts().replies());
    term.write("\x1b[3g\x1b[2;");
    try term.resize(32, 7, 9, 18);
    term.write("1H\t\x1b[6n\x1b[3g\x1b[?5W\x1b[I\x1b[6n\x1b[H");
    try std.testing.expectEqualStrings("\x1b[2;9R\x1b[2;17R", term.takeAlerts().replies());
    term.write("\x1b[5G\x1b");
    try term.resize(32, 8, 9, 18);
    term.write("H\r\x1b[I\x1b[6n\r\t\x1b[6n\x1b[2W\r\x1b[I\x1b[6n\x1b[5W\x1b[4G\x1b[W\r\x1b[2I\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;5R\x1b[1;5R\x1b[1;9R\x1b[1;4R", term.takeAlerts().replies());
    term.write("\x1b[3g\x1bc\x1b[999999999999I\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;25R", term.takeAlerts().replies());
}

test "foot 1.28 control characters, charsets, cursor motion and editing across input boundaries" {
    const rows = "A\r\nB\r\nC\r\nD\x1b[2;3r";
    const line = "abcdef\x1b[3G";
    const Case = struct {
        input: []const u8,
        text: []const u8,
        x: u16,
        y: u16,
    };
    const cases = [_]Case{
        .{ .input = "AB\x08C", .text = "AC", .x = 2, .y = 0 },
        .{ .input = "12345678A\x08\x08X", .text = "1234567XA", .x = 7, .y = 0 },
        .{ .input = "\x1b[3g\x1b[5G\x1bH\r\tT", .text = "    T", .x = 5, .y = 0 },
        .{ .input = "a\nb\x0bc\x0cd", .text = "a\n b\n  c\n   d", .x = 4, .y = 3 },
        .{ .input = rows ++ "\x1b[3;2H\nX", .text = "A\nC\n X\nD", .x = 2, .y = 2 },
        .{ .input = rows ++ "\x1b[3;2H\x1bDX", .text = "A\nC\n X\nD", .x = 2, .y = 2 },
        .{ .input = rows ++ "\x1b[3;2H\x1bEX", .text = "A\nC\nX\nD", .x = 1, .y = 2 },
        .{ .input = rows ++ "\x1b[2;2H\x1bMX", .text = "A\n X\nB\nD", .x = 2, .y = 1 },
        .{ .input = "\x1b(0q\x1b(Bq\x1b)0\x0eq\x0fq", .text = "─q─q", .x = 4, .y = 0 },
        .{ .input = "\x1b*0\x1bNqq\x1b+0\x1bOxx", .text = "─q│x", .x = 4, .y = 0 },
        .{ .input = "\x1b[2;3r\x1b[?6h\x1b[99B\x1b[99CX\x1b[99A\x1b[99DY", .text = "\nY\n       X", .x = 1, .y = 1 },
        .{ .input = "\x1b[2;3r\x1b[?6h\x1b[2dX\x1b[?6lY", .text = "Y\n\nX", .x = 1, .y = 0 },
        .{ .input = "\x1b[?7l123456789\x1b[?7hXY", .text = "1234567XY", .x = 1, .y = 1 },
        .{ .input = "12345678\x1b[?7;25hX", .text = "1234567X", .x = 7, .y = 0 },
        .{ .input = "12345678\x1b[?7sX", .text = "12345678X", .x = 1, .y = 1 },
        .{ .input = "\x1b[?7s12345678\x1b[?7rX", .text = "1234567X", .x = 7, .y = 0 },
        .{ .input = "\x1b[?7l12345678XY", .text = "1234567Y", .x = 7, .y = 0 },
        .{ .input = "\x1b)0\x0eqq\x1bcq", .text = "q", .x = 1, .y = 0 },
        .{ .input = "\x1b[B\x1b[CX\x1b[A\x1b[DY", .text = " Y\n X", .x = 2, .y = 0 },
        .{ .input = "\x1b[2d\x1b[3GX\x1b[e\x1b[2aY\x1b[2EJ\x1b[99FK", .text = "K\n  X\n     Y\nJ", .x = 1, .y = 0 },
        .{ .input = "\x1b[99d\x1b[99\x60X\x1b[GZ", .text = "\n\n\nZ      X", .x = 1, .y = 3 },
        .{ .input = rows ++ "\x1b[S", .text = "A\nC\n\nD", .x = 0, .y = 0 },
        .{ .input = rows ++ "\x1b[T", .text = "A\n\nB\nD", .x = 0, .y = 0 },
        .{ .input = line ++ "\x1b[s\x1b[4;7H\x1b[uZ", .text = "abZdef", .x = 3, .y = 0 },
        .{ .input = line ++ "\x1b[K", .text = "ab", .x = 2, .y = 0 },
        .{ .input = line ++ "\x1b[1K", .text = "   def", .x = 2, .y = 0 },
        .{ .input = line ++ "\x1b[2K", .text = "", .x = 2, .y = 0 },
        .{ .input = rows ++ "\x1b[2;1H\x1b[J", .text = "A", .x = 0, .y = 1 },
        .{ .input = rows ++ "\x1b[2;1H\x1b[1J", .text = "\n\nC\nD", .x = 0, .y = 1 },
        .{ .input = rows ++ "\x1b[2J", .text = "", .x = 0, .y = 0 },
        .{ .input = rows ++ "\x1b[2;2H\x1b[L", .text = "A\n\nB\nD", .x = 0, .y = 1 },
        .{ .input = rows ++ "\x1b[2;2H\x1b[M", .text = "A\nC\n\nD", .x = 0, .y = 1 },
        .{ .input = line ++ "\x1b[2P", .text = "abef", .x = 2, .y = 0 },
        .{ .input = line ++ "\x1b[2@", .text = "ab  cdef", .x = 2, .y = 0 },
        .{ .input = line ++ "\x1b[2X", .text = "ab  ef", .x = 2, .y = 0 },
        .{ .input = "a中b\x1b[2G\x1b[2P", .text = "ab", .x = 1, .y = 0 },
        .{ .input = "a中b\x1b[2G\x1b[@", .text = "a 中b", .x = 1, .y = 0 },
        .{ .input = "a中b\x1b[2G\x1b[2X", .text = "a  b", .x = 1, .y = 0 },
        .{ .input = "a\x1b[2b中\x1b[b", .text = "aaa中中", .x = 7, .y = 0 },
    };
    var failed = false;
    for (cases, 0..) |case, i| {
        for ([_]bool{ false, true }) |split| {
            var term = try Terminal.init(8, 4);
            defer term.deinit();
            if (split) {
                for (case.input) |byte| term.write(&.{byte});
            } else term.write(case.input);
            const result = try term.text(std.testing.allocator, .visible);
            defer std.testing.allocator.free(result);
            const pos = try term.insertionCell();
            if (!std.mem.eql(u8, case.text, std.mem.trimEnd(u8, result, "\n")) or pos.x != case.x or pos.y != case.y) {
                std.debug.print("case {d} split={} got ({d},{d}) [{s}] expected ({d},{d}) [{s}]\n", .{ i, split, pos.x, pos.y, result, case.x, case.y, case.text });
                failed = true;
            }
        }
    }
    try std.testing.expect(!failed);
}

test "ED 3 clears history without erasing visible rows or moving the cursor" {
    for ([_]bool{ false, true }) |split| {
        var term = try Terminal.init(8, 2);
        defer term.deinit();
        const a = std.testing.allocator;
        term.write("past\r\nfirst\r\nlast");
        const before = try term.text(a, .scrollback);
        defer a.free(before);
        try std.testing.expectEqualStrings("past\nfirst\nlast", before);
        const pos = try term.insertionCell();
        if (split) {
            for ("\x1b[3J") |byte| term.write(&.{byte});
        } else term.write("\x1b[3J");
        const after = try term.text(a, .scrollback);
        defer a.free(after);
        try std.testing.expectEqualStrings("first\nlast", after);
        try std.testing.expectEqual(pos, try term.insertionCell());
    }
}

test "primary DA reflects rectangular editing, graphics and clipboard copy permissions" {
    var term = try Terminal.init(8, 4);
    defer term.deinit();
    for ([_]bool{ true, false }) |graphics| {
        term.configureSixel(graphics, Terminal.Sixel.defaults, null);
        for (std.enums.values(Terminal.ClipboardPolicy)) |policy| {
            term.clipboardPolicy(policy);
            const copy = policy == .enabled or policy == .@"copy-enabled";
            var buf: [32]u8 = undefined;
            const expected = try std.fmt.bufPrint(&buf, "\x1b[?62{s};22;28{s}c", .{
                if (graphics) ";4" else "",
                if (copy) ";52" else "",
            });
            for ([_][]const u8{ "\x1b[c", "\x1b[0c" }) |query| {
                term.write(query);
                try std.testing.expectEqualStrings(expected, term.takeAlerts().replies());
                for (query) |byte| term.write(&.{byte});
                try std.testing.expectEqualStrings(expected, term.takeAlerts().replies());
            }
        }
    }
}

test "device status and cursor position follow origin and margins" {
    var term = try Terminal.init(40, 10);
    defer term.deinit();
    term.write("\x1b[5n\x1b[4;9r\x1b[5;7H\x1b[6n\x1b[?6h\x1b[2;7H\x1b[6n\x1b[>c\x1b[=c");
    try std.testing.expectEqualStrings("\x1b[0n\x1b[5;7R\x1b[2;7R\x1b[>1;" ++ @import("metadata").firmware ++ ";0c\x1bP!|5445524d\x1b\\", term.takeAlerts().replies());
    for ("\x1b[?6l\x1b[10;40H\x1b[6\x18\x1b[9n\x1b[6n\x1b[5n") |byte| term.write(&.{byte});
    try std.testing.expectEqualStrings("\x1b[10;40R\x1b[0n", term.takeAlerts().replies());
}

test "size replies are ordered, bounded and follow the committed grid" {
    var term = try Terminal.init(40, 10);
    defer term.deinit();
    try term.resize(40, 10, 9, 17);
    term.write("\x1b[6n\x1b[c\x1b[?204");
    const primary = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[1;1R\x1b[?62;4;22;28c", primary.replies());
    term.write("8h\x1b[?1042$p\x1b[14t\x1b[16t\x1b[18t\x1b[19t");
    const initial = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[48;10;40;170;360t\x1b[?1042;1$y\x1b[4;170;360t\x1b[6;17;9t\x1b[8;10;40t\x1b[9;0;0t", initial.replies());
    try term.resize(60, 20, 10, 18);
    const resized = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[48;20;60;360;600t", resized.replies());
    try term.resize(60, 20, 10, 18);
    try std.testing.expect(!term.hasAlerts());
    term.write("\x1b[?2048l");
    try term.resize(1, 1, 1, 1);
    try std.testing.expect(!term.hasAlerts());
    term.write("\x1bc\x1b[18t");
    const reset = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[8;1;1t", reset.replies());
    for (0..1100) |_| term.write("\x1b[16t");
    const full = term.takeAlerts();
    try std.testing.expectEqual(full.buffer.len, full.replies().len);
    try std.testing.expect(std.mem.endsWith(u8, full.replies(), "\x1b[6;1;1t"));
}

fn expectRectStyle(expected: c.GhosttyStyle, actual: c.GhosttyStyle) !void {
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
}

fn rectTestStyle(term: Terminal, x: u16, y: u16) !c.GhosttyStyle {
    const ref = try term.viewportRef(.{ .x = x, .y = y });
    var style: c.GhosttyStyle = undefined;
    if (c.ghostty_grid_ref_style(&ref, &style) != c.GHOSTTY_SUCCESS) return error.InvalidCell;
    return style;
}

test "rectangle edits preserve pending wrap, edited edge style and saved cursor" {
    for ([_][]const u8{ "abcd", "ab界", "abcé", "abce\u{301}" }) |edge| {
        var term = try Terminal.init(4, 4);
        defer term.deinit();
        term.write("\x1b[4;2H\x1b7\x1b[H\x1b[31m");
        term.write(edge);
        const style = try rectTestStyle(term, 3, 0);
        term.write("\x1b[32m\x1b[88;3;1;3;2$x");
        var pending = false;
        try std.testing.expect(c.ghostty_terminal_get(term.handle, c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &pending) == c.GHOSTTY_SUCCESS and pending);
        try expectRectStyle(style, try rectTestStyle(term, 3, 0));
        term.write("!");
        try std.testing.expectEqual(Terminal.Cell{ .x = 1, .y = 1 }, try term.insertionCell());
        try std.testing.expectEqual(2, (try rectTestStyle(term, 0, 1)).fg_color.value.palette);
        term.write("\x1b8");
        try std.testing.expectEqual(Terminal.Cell{ .x = 1, .y = 3 }, try term.insertionCell());
        const text = try term.text(std.testing.allocator, .visible);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.startsWith(u8, text, edge));
    }
}

test "pending wrap uses the edited edge across all rectangle operations" {
    for ([_][]const u8{ "88;1;4;1;4$x", "1;4;1;4$z", "1;1;1;1;1;1;4;1$v", "1;4;1;4;1$r", "1;4;1;4;7$t" }, "X add") |op, last| {
        var term = try Terminal.init(4, 3);
        defer term.deinit();
        term.write("\x1b[4habcd\x1b[");
        term.write(op);
        term.write("!");
        try std.testing.expectEqual(Terminal.Cell{ .x = 1, .y = 1 }, try term.insertionCell());
        const text = try term.text(std.testing.allocator, .visible);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(&.{ 'a', 'b', 'c', last, '!' }, std.mem.trimEnd(u8, text, "\n"));
        const style = try rectTestStyle(term, 3, 0);
        if (op[op.len - 1] == 'r') try std.testing.expect(style.flags & c.GHOSTTY_STYLE_FLAG_BOLD != 0);
        if (op[op.len - 1] == 't') try std.testing.expect(style.flags & c.GHOSTTY_STYLE_FLAG_INVERSE != 0);
    }
}

test "rectangle outside a linked edge preserves the original OSC 8 target" {
    var term = try Terminal.init(4, 3);
    defer term.deinit();
    term.write("\x1b]8;;https://example.org\x07abcd\x1b]8;;\x07\x1b[2;1;2;4$z");
    const uri = (try term.explicitLinkAt(std.testing.allocator, .{ .x = 3, .y = 0 })).?;
    defer std.testing.allocator.free(uri);
    try std.testing.expectEqualStrings("https://example.org", uri);
}

test "rectangle attribute edits preserve adjacent OSC 8 ids with the same URI" {
    var term = try Terminal.init(12, 3);
    defer term.deinit();
    term.write("\x1b]8;id=a;https://x\x07ab\x1b]8;id=b;https://x\x07cd\x1b]8;;https://x\x07ef\x1b]8;;\x07");
    var reader = Terminal.LinkIds{};
    defer reader.deinit();
    for ([_][]const u8{ "\x1b[1;1;1;6;1$r", "\x1b[1;1;1;6;7$t" }) |op| {
        term.write(op);
        try std.testing.expectEqualStrings("a", try reader.read(term, .{ .x = 1, .y = 0 }) orelse return error.MissingId);
        try std.testing.expectEqualStrings("b", try reader.read(term, .{ .x = 2, .y = 0 }) orelse return error.MissingId);
        try std.testing.expect(try reader.read(term, .{ .x = 4, .y = 0 }) == null);
    }
}

test "rectangle attributes preserve links, protection and wrap across pen changes" {
    var term = try Terminal.init(4, 3);
    defer term.deinit();
    term.write("\x1b]8;;https://example.org\x07\x1b[1\"qabcd\x1b[0\"q\x1b]8;;\x07");
    term.write("\x1b[1;1;1;4;1$r!");
    try std.testing.expectEqual(1, (try term.insertionCell()).y);
    for (0..4) |x| {
        const uri = (try term.explicitLinkAt(std.testing.allocator, .{ .x = @intCast(x), .y = 0 })) orelse return error.LostLink;
        defer std.testing.allocator.free(uri);
        try std.testing.expectEqualStrings("https://example.org", uri);
    }
    term.write("\x1b[H\x1b[?2K");
    const result = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.startsWith(u8, result, "abcd"));
}

test "oversized unrelated OSC cannot disable rectangle editing" {
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    term.write("AB\x1b]8");
    term.write("8;");
    term.write(&@as([5000]u8, @splat('x')));
    term.write("\x07\x1b[1;1;1;2;1$r");
    try std.testing.expect((try rectTestStyle(term, 0, 0)).flags & c.GHOSTTY_STYLE_FLAG_BOLD != 0);
}

test "DECCRA isolates copied text from active OSC 8 and DECSCA pens" {
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    term.write("AB\x1b]8;id=42;https://example.");
    term.write("org\x1b\\\x1b[1\"");
    term.write("q\x1b[1;1;1;2;1;2;1;1$v!");
    if (try term.explicitLinkAt(std.testing.allocator, .{ .x = 0, .y = 1 })) |bad| {
        defer std.testing.allocator.free(bad);
        return error.UnexpectedLink;
    }
    const uri = (try term.explicitLinkAt(std.testing.allocator, .{ .x = 2, .y = 0 })) orelse return error.LostLink;
    defer std.testing.allocator.free(uri);
    try std.testing.expectEqualStrings("https://example.org", uri);
    term.write("\x1b[?2J");
    const result = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("!", std.mem.trim(u8, result, " \r\n"));
}

test "DECCRA copies overlapping rows and clips wide glyphs without changing cursor style" {
    var term = try Terminal.init(10, 4);
    defer term.deinit();
    term.write("\x1b[1;31mabcd\x1b[0m\r\nefg瓦\r\nhijk\x1b[3;38;2;2;4;8m");
    for ("\x1b[1;1;3;5;1;2;2;1$v") |byte| term.write(&.{byte});
    try expectRectStyle(try rectTestStyle(term, 0, 0), try rectTestStyle(term, 1, 1));
    const before = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(before);
    try std.testing.expectEqualStrings("abcd\neabcd\nhefg瓦\n hijk", std.mem.trimEnd(u8, before, "\n"));
    term.write("!");
    const current = try rectTestStyle(term, 4, 2);
    try std.testing.expect(current.flags & c.GHOSTTY_STYLE_FLAG_ITALIC != 0 and current.fg_color.value.rgb.b == 8);
    const text = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("abcd\neabcd\nhefg!\n hijk", std.mem.trimEnd(u8, text, "\n"));
}

test "DECCRA horizontal overlap, clipped target and unsupported page" {
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    term.write("abcdef\r\n12345678\r\n瓦xy\x1b[1;1;1;5;1;1;2;1$v\x1b[1;1;1;5;2;2;1;1$v\x1b[3;1;3;4;1;2;8;1$v");
    const text = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("aabcde\n1234567\n瓦xy", std.mem.trimEnd(u8, text, "\n"));
}

test "DECCARA and DECRARA style unwritten cells without overwriting wide halves" {
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    term.write("瓦\x1b[1;6H瓦\x1b[1;2;2;6;7$r");
    for (2..5) |x| try std.testing.expect((try rectTestStyle(term, @intCast(x), 0)).flags & c.GHOSTTY_STYLE_FLAG_INVERSE != 0);
    term.write("\x1b[2;3;2;4;7$t");
    for (0..8) |x| {
        const style = try rectTestStyle(term, @intCast(x), 1);
        try std.testing.expectEqual(x == 1 or x == 4 or x == 5, style.flags & c.GHOSTTY_STYLE_FLAG_INVERSE != 0);
    }
    const result = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.startsWith(u8, result, "瓦   瓦"));
}

test "DECCARA and DECRARA change only requested attributes within bounds" {
    var term = try Terminal.init(10, 3);
    defer term.deinit();
    term.write("\x1b[3;38;5;124;48;2;5;6;7;58;5;4mabcde\x1b[1;2;1;4;1;4;5;7$r");
    const original = try rectTestStyle(term, 0, 0);
    var expected = original;
    expected.flags |= c.GHOSTTY_STYLE_FLAG_BOLD | c.GHOSTTY_STYLE_FLAG_BLINK | c.GHOSTTY_STYLE_FLAG_INVERSE | (1 << c.GHOSTTY_STYLE_UNDERLINE_SHIFT);
    try expectRectStyle(expected, try rectTestStyle(term, 1, 0));
    term.write("\x1b[1;2;1;2;0$t\x1b[1;3;1;3;22;24;25;27$r!");
    for ([_]u16{ 1, 2, 4, 5 }) |x| try expectRectStyle(original, try rectTestStyle(term, x, 0));
    try expectRectStyle(expected, try rectTestStyle(term, 3, 0));
}

test "DECFRA and DECERA cross read boundaries and preserve cursor and saved position" {
    var term = try Terminal.init(10, 4);
    defer term.deinit();
    term.write("abcdef\r\nghijkl\r\nmnopqr\x1b7\x1b[4;1H");
    for ("\x1b[88;1;2;2;4$x\x1b[2;3;3;4$z") |byte| term.write(&.{byte});
    try std.testing.expectEqual(Terminal.Cell{ .x = 0, .y = 3 }, try term.insertionCell());
    term.write("\x1b8!");
    const text = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("aXXXef\ngX  kl\nmn  qr!", std.mem.trimEnd(u8, text, "\n"));
}

test "rectangles respect origin margins, insertion, invalid requests and Sixel clipping" {
    var term = try Terminal.init(8, 4);
    defer term.deinit();
    try term.resize(8, 4, 2, 3);
    term.write("first\r\nabcdef\r\nghijkl\r\nlast\x1b[2;3r\x1b[?6h\x1b[4h");
    term.write("\x1b[233;1;2;99;3$x\x1b[1;5;1;4$z\x1b[0$x\x1b[65;1;1;1;1;1$x!");
    const text = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("first\n!aéédef\ngééjkl\nlast", std.mem.trimEnd(u8, text, "\n"));
    term.write("\x1bc\x1bP7q#2!6~\x1b\\\x1b[1;2;1;2$z\x1b[88;2;3;2;3$x");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pixels = (try term.bitmaps(arena.allocator(), 3))[0].image.pixels;
    try std.testing.expect(pixels[0] != 0 and pixels[2] == 0 and pixels[4] != 0);
    try std.testing.expect(pixels[18] != 0 and pixels[20] != 0 and pixels[22] == 0);
    term.write("\x1b[$z");
    try std.testing.expectEqual(0, (try term.bitmaps(arena.allocator(), 3)).len);
}

test "DEC 737769 IME mode survives split parameters, save and restore and resets on RIS" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    const query = "\x1b[?737769$p";
    term.write(query ++ "\x1b[?737769s\x1b[?1034;737");
    term.write("769l" ++ query);
    const disabled = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[?737769;1$y\x1b[?737769;2$y", disabled.replies());
    try std.testing.expectEqual(false, disabled.ime.?);
    term.write("\x1b[?737769;1034r" ++ query);
    const restored = term.takeAlerts();
    try std.testing.expect(restored.ime.?);
    try std.testing.expectEqualStrings("\x1b[?737769;1$y", restored.replies());
    term.write("\x1b[?7377690l\x1b[?99999999999999999999l\x1b[?737769:0l");
    try std.testing.expect(term.takeAlerts().ime == null);
    term.write("\x1b[?737769l");
    try std.testing.expect(term.hasAlerts() and !term.takeAlerts().ime.?);
    term.write("\x1bc" ++ query);
    const reset = term.takeAlerts();
    try std.testing.expect(reset.ime.?);
    try std.testing.expectEqualStrings("\x1b[?737769;1$y", reset.replies());
}

test "XTSAVE 1048 saves the cursor in the DECSC slot alongside other modes" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    for ("\x1b[2;7H\x1b[?2004h\x1b[?1048;2004s\x1b[3;8H\x1b[?2004l\x1b[?2004r\x1b8") |byte| term.write(&.{byte});
    try std.testing.expectEqual(Terminal.Cell{ .x = 6, .y = 1 }, try term.insertionCell());
    try std.testing.expect(try term.privateMode(2004));
    term.write("\x1b[3;9H\x1b[?2004;1048s\x1b[H\x1b[?1048l");
    try std.testing.expectEqual(Terminal.Cell{ .x = 8, .y = 2 }, try term.insertionCell());
    term.write("\x1b[4;11H\x1b[?1048s\x1b[H\x1b8");
    try std.testing.expectEqual(Terminal.Cell{ .x = 10, .y = 3 }, try term.insertionCell());
    term.write("\x1b[H\x1b[?1048;\x18\x1b[?2004s\x1b8");
    try std.testing.expectEqual(Terminal.Cell{ .x = 10, .y = 3 }, try term.insertionCell());
    term.write("\x1b[?1049h\x1b[2;5H\x1b[?1048s\x1b[H\x1b8");
    try std.testing.expectEqual(Terminal.Cell{ .x = 4, .y = 1 }, try term.insertionCell());
    term.write("\x1b[?1049l");
    try std.testing.expectEqual(Terminal.Cell{ .x = 10, .y = 3 }, try term.insertionCell());
}

test "DECRQM tracks additional X10, DECBKM and UTF-8 mouse modes" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    inline for (.{ "9", "67", "1005" }) |id| {
        const mode = "\x1b[?" ++ id;
        term.write(mode ++ "$p" ++ mode ++ "h" ++ mode ++ "$p" ++ mode ++ "l" ++ mode ++ "$p");
        try std.testing.expectEqualStrings(mode ++ ";2$y" ++ mode ++ ";1$y" ++ mode ++ ";2$y", term.takeAlerts().replies());
    }
}

test "highlight tracking stays permanently reset without disturbing normal mouse tracking" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.write("\x1b[?1000h");
    for ([_][]const u8{ "", "\x1b[?1001h", "\x1b[?1001l", "\x1b[?1001s\x1b[?1001r" }) |change| {
        term.write(change);
        for ("\x1b[?1001$p\x1b[?1000$p") |byte| term.write(&.{byte});
        try std.testing.expectEqualStrings("\x1b[?1001;4$y\x1b[?1000;1$y", term.takeAlerts().replies());
    }
}

test "DECRQM keeps ANSI, private, unknown and host mode reports ordered across splits" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    for ("\x1b[4h\x1b[4$p\x1b[?737769$p\x1b[?65535$p\x1b[4l\x1b[4$p\x1b[?2004h\x1b[?2004$p") |byte| term.write(&.{byte});
    try std.testing.expectEqualStrings("\x1b[4;1$y\x1b[?737769;1$y\x1b[?65535;0$y\x1b[4;2$y\x1b[?2004;1$y", term.takeAlerts().replies());
}

test "reverse wrap and NumLock are enabled at startup and after both resets" {
    var term = try Terminal.init(5, 4);
    defer term.deinit();
    for ([_][]const u8{ "", "\x1b[!p", "\x1bc" }) |reset| {
        term.write(reset);
        term.write("\x1b[?45$p\x1b[?1035$p");
        try std.testing.expectEqualStrings("\x1b[?45;1$y\x1b[?1035;1$y", term.takeAlerts().replies());
        term.write("\x1b[Habcdef\r\x08");
        try std.testing.expectEqual(Terminal.Cell{ .x = 4, .y = 0 }, try term.insertionCell());
        term.write("\x1b[?45;1035l\x1b[2;1H\x08");
        try std.testing.expectEqual(Terminal.Cell{ .x = 0, .y = 1 }, try term.insertionCell());
    }
}

test "DEC 1042 gates BEL in stream order across input boundaries" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    const disable = "\x1b[?1004;1042;2004l";
    for (0..disable.len + 1) |split| {
        term.write("\x1b[?1042h");
        term.write(disable[0..split]);
        term.write(disable[split..]);
        term.write("\x07");
        try std.testing.expect(!term.hasAlerts());
    }
    term.write("\x1b[?1042s\x1b[?1042h\x07\x1b[?1042r");
    try std.testing.expect(term.takeAlerts().ring);
    term.write("\x07\x1b]777;notify;title;body\x07");
    const muted = term.takeAlerts();
    try std.testing.expect(!muted.ring and muted.lastNotification() != null);
    term.write("\x1b[?1042$p\x1b[?1042h\x1b[?1042$");
    term.write("p\x1b[?1042l");
    const reports = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[?1042;2$y\x1b[?1042;1$y", reports.replies());
    term.write("\x1b[?10420h\x1b[1042h\x1b[?1042:1h\x07");
    try std.testing.expect(!term.hasAlerts());
    term.write("\x1bc\x07");
    try std.testing.expect(term.takeAlerts().ring);
}

test "OSC 9 and 777 split only the first semicolon and ignore Windows commands" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.write("\x1b]9;4;1;75\x07\x1b]9;12;abc\x07\x1b]777;other;ignored\x07\x1b]9;unfinished\x18");
    try std.testing.expect(!term.hasAlerts());
    for ([_][]const u8{ "9;", "777;notify;" }) |prefix| {
        for ("\x1b]") |b| term.write(&.{b});
        for (prefix) |b| term.write(&.{b});
        for ("标题;one;two\x1b\\") |b| term.write(&.{b});
        const message = term.takeAlerts().lastNotification() orelse return error.MissingNotification;
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("标题"), std.mem.sliceTo(&message.title, 0));
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("one;two"), std.mem.sliceTo(&message.body, 0));
    }
    term.write("\x1b]9;123\x07");
    const number = term.takeAlerts().lastNotification() orelse return error.MissingNotification;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("123"), std.mem.sliceTo(&number.title, 0));
    try std.testing.expectEqual(0, number.body[0]);
}

test "BEL and OSC notifications are owned, coalesced and scoped to one terminal" {
    var one = try Terminal.init(40, 4);
    defer one.deinit();
    var two = try Terminal.init(40, 4);
    defer two.deinit();
    one.write("\x07\x07\x1b]777;notify;标题;mess");
    try std.testing.expect(one.takeAlerts().ring);
    one.write("age 🦀\x07");
    const alert = one.takeAlerts();
    try std.testing.expect(!alert.ring and !one.hasAlerts() and !two.hasAlerts());
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("标题"), std.mem.sliceTo(&alert.lastNotification().?.title, 0));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("message 🦀"), std.mem.sliceTo(&alert.lastNotification().?.body, 0));
    const prefix: [254]u8 = @splat('a');
    one.write("\x1b]9;title;" ++ prefix ++ "🦀\x1b\\");
    const limited = one.takeAlerts().lastNotification().?;
    try std.testing.expectEqual(254, std.mem.sliceTo(&limited.body, 0).len);
    one.write("\x07\x1bc");
    const reset = one.takeAlerts();
    try std.testing.expect(reset.reset_before.isSet(0) and !reset.ring);
}

test "OSC 99 metadata follows the message across packets and ignores malformed fields" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.write("\x1b]99;i=x:d=0:f=b2xk:t=am9i;title\x07");
    term.write("\x1b]99;i=x:p=body:f=5bel5YW3:f=/w==:t=AA==:t=!:t=ZG9uZQ;body\x07");
    const message = term.takeAlerts().lastNotification().?;
    try std.testing.expectEqualStrings("工具", std.mem.sliceTo(&message.metadata.appName, 0));
    try std.testing.expectEqualStrings("job,done", std.mem.sliceTo(&message.metadata.category, 0));
    term.write("\x1b]99;i=x;new\x07");
    const fresh = term.takeAlerts().lastNotification().?;
    try std.testing.expect(fresh.metadata.appName[0] == 0 and fresh.metadata.category[0] == 0);
    const expected: [255]u8 = @splat('A');
    var buf: [340]u8 = undefined;
    const full = std.base64.standard.Encoder.encode(&buf, &expected)[0..340].*;
    term.write("\x1b]99;f=" ++ full ++ ":f=" ++ full ++ "QQ==:t=" ++ full ++ ":t=Qg==;limit\x07");
    const limit = term.takeAlerts().lastNotification().?;
    try std.testing.expectEqualStrings(&expected, std.mem.sliceTo(&limit.metadata.appName, 0));
    try std.testing.expectEqualStrings(&expected, std.mem.sliceTo(&limit.metadata.category, 0));
}

test "OSC 99 joins split title and base64 body only on the final packet" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    const packets = "\x1b]99;i=n1:d=0;标\x07\x1b]99;i=n1:p=title:d=0;题\x1b\\";
    for (packets) |byte| term.write(&.{byte});
    const oversized: [8193]u8 = @splat('x');
    term.write("\x1b]9;" ++ oversized ++ "\x07\x1b]777;notify;aborted\x18");
    try std.testing.expect(!term.hasAlerts());
    term.write("\x1b]99;i=n1:p=body:e=1;5Lit5paH\x1b\\");
    const message = term.takeAlerts().lastNotification() orelse return error.MissingNotification;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("标题"), std.mem.sliceTo(&message.title, 0));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("中文"), std.mem.sliceTo(&message.body, 0));
}

test "OSC 99 queries preserve pending content and isolate identifiers and terminals" {
    var one = try Terminal.init(40, 4);
    defer one.deinit();
    var two = try Terminal.init(40, 4);
    defer two.deinit();
    one.write("\x1b]99;i=job:d=0;build\x07\x1b]2;window\x07\x1b]99;i=q.1:p=?;\x07");
    const answer = one.takeAlerts();
    try std.testing.expectEqualStrings("\x1b]99;i=q.1:p=?;p=title,body,?,close,alive,icon,buttons:a=focus,report:c=1:o=unfocused,invisible:u=0,1,2:w=1:s=system,silent,error,warn,warning,info,question\x07", answer.replies());
    try std.testing.expect(answer.lastNotification() == null and !two.hasAlerts());
    two.write("\x1b]99;i=job:p=body;other\x07");
    try std.testing.expectEqual(0, two.takeAlerts().lastNotification().?.title[0]);
    one.write("\x1b]99;i=job:p=body;ok;done\x07");
    const msg = one.takeAlerts().lastNotification().?;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("build"), std.mem.sliceTo(&msg.title, 0));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("ok;done"), std.mem.sliceTo(&msg.body, 0));
    one.write("\x1b]99;i=a:d=0;stale\x07\x1b]99;i=b:p=body;new\x07");
    try std.testing.expectEqual(0, one.takeAlerts().lastNotification().?.title[0]);
    one.write("\x1b]99;p=?;\x1b\\");
    const st = one.takeAlerts();
    try std.testing.expectEqualStrings("\x1b]99;i=0:p=?;p=title,body,?,close,alive,icon,buttons:a=focus,report:c=1:o=unfocused,invisible:u=0,1,2:w=1:s=system,silent,error,warn,warning,info,question\x1b\\", st.replies());
}

test "OSC 99 full display queue leaves room for close and alive controls" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    for (0..9) |_| term.write("\x1b]99;i=job;hello\x07");
    term.write("\x1b]99;i=job:p=close;\x07");
    for (0..64) |_| term.write("\x1b]99;i=q:p=alive;\x07");
    const batch = term.takeAlerts();
    try std.testing.expectEqual(8 + 1 + 64, batch.count);
    try std.testing.expect(batch.notification(8).action == .close);
    try std.testing.expectEqualStrings("job", batch.notification(8).identifier());
    try std.testing.expectEqualStrings("q", batch.lastNotification().?.identifier());
    for (0..130) |_| term.write("\x1b]99;p=alive;\x07");
    term.write("\x1b]99;i=next;visible\x07");
    const full = term.takeAlerts();
    try std.testing.expectEqual(129, full.count);
    try std.testing.expectEqualStrings("next", full.lastNotification().?.identifier());
    const id: [128]u8 = @splat('a');
    for (0..65) |_| term.write("\x1b]99;i=" ++ id ++ ":p=alive;\x07");
    term.write("\x1b]99;p=alive;\x07");
    const capped = term.takeAlerts();
    try std.testing.expectEqual(65, capped.count);
    try std.testing.expectEqualStrings(&id, capped.notification(63).identifier());
    try std.testing.expectEqualStrings("0", capped.notification(64).identifier());
}

test "OSC 99 control replies interleave with immediate query replies across input chunks" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.write("\x1b]99;i=a:p=?;\x07\x1b]99;i=one:p=alive;\x1b");
    term.write("\\\x1b]99;i=b:p=?;\x07\x1b]99;i=two:p=close;\x07\x1b]99;i=three:p=alive;\x07\x1b]99;i=c:p=?;\x07");
    const batch = term.takeAlerts();
    try std.testing.expectEqual(3, batch.count);
    try std.testing.expect(std.mem.startsWith(u8, batch.replySegment(0), "\x1b]99;i=a:p=?;"));
    try std.testing.expect(std.mem.startsWith(u8, batch.replySegment(1), "\x1b]99;i=b:p=?;"));
    try std.testing.expectEqual(0, batch.replySegment(2).len);
    try std.testing.expect(std.mem.startsWith(u8, batch.replySegment(3), "\x1b]99;i=c:p=?;"));
    term.write("\x1b]99;i=d:p=?;\x07");
    const next = term.takeAlerts();
    try std.testing.expectEqualStrings(next.replies(), next.replySegment(0));
}

test "OSC 99 orders controls, carries actions across parts and reports activation before closure" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.write("\x1b]99;i=job:d=0:a=-focus,report:c=1;build\x07" ++
        "\x1b]99;i=job:p=body;complete\x07\x1b]99;i=q:p=alive;\x07" ++
        "\x1b]99;i=other:p=close;\x07\x1b]99;i=job:p=close;\x07\x1b]99;p=alive;\x07");
    const batch = term.takeAlerts();
    try std.testing.expectEqual(5, batch.count);
    const job = &batch.notification(0);
    try std.testing.expect(job.action == .show and !job.focus);
    var buf: [320]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b]99;i=q:p=alive;job\x1b\\", batch.notification(1).response(&buf, false, job));
    try std.testing.expect(batch.notification(2).action == .close and !batch.notification(2).matches(job));
    try std.testing.expect(batch.notification(3).action == .close and batch.notification(3).matches(job));
    try std.testing.expectEqualStrings("\x1b]99;i=job:p=close;\x1b\\", job.response(&buf, false, null));
    try std.testing.expectEqualStrings("\x1b]99;i=job;\x1b\\\x1b]99;i=job:p=close;\x1b\\", job.response(&buf, true, null));
    try std.testing.expectEqualStrings("\x1b]99;i=0:p=alive;\x1b\\", batch.notification(4).response(&buf, false, null));
    term.write("\x1b]99;i=job:d=0;old\x07\x1b]99;i=job:p=close;\x07\x1b]99;i=job;p\x07");
    const fresh = term.takeAlerts().lastNotification().?;
    try std.testing.expect(fresh.focus and !fresh.report_click and !fresh.report_close);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("p"), std.mem.sliceTo(&fresh.title, 0));
    try std.testing.expectEqualStrings("", fresh.response(&buf, true, null));
}

test "OSC 99 button chunks preserve Unicode labels and one-based replies" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.write("\x1b]99;i=x:a=report:c=1:d=0;choice\x07");
    const part = "\x1b]99;i=x:p=buttons:d=0;A&B\u{2028}打开🦀\x1b\\";
    for (part) |byte| term.write(&.{byte});
    try std.testing.expect(!term.hasAlerts());
    term.write("\x1b]99;i=x:p=buttons:e=1;5Lit5paH\x07");
    var message = term.takeAlerts().lastNotification().?;
    try std.testing.expectEqual(3, message.buttons.count);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("A&B"), message.buttons.label(0));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("打开🦀"), message.buttons.label(1));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("中文"), message.buttons.label(2));
    var buf: [320]u8 = undefined;
    message.button = 2;
    try std.testing.expectEqualStrings("\x1b]99;i=x;2\x1b\\\x1b]99;i=x:p=close;\x1b\\", message.response(&buf, true, null));
    term.write("\x1b]99;;next\x07");
    try std.testing.expectEqual(0, term.takeAlerts().lastNotification().?.buttons.count);
    var buttons = Terminal.Notification.Buttons{};
    try std.testing.expectError(error.InvalidPacket, buttons.append("bad\tlabel"));
    const too_long: [256]u8 = @splat('x');
    try std.testing.expectError(error.InvalidPacket, buttons.append(&too_long));
    for (0..8) |_| try buttons.append("x");
    try std.testing.expectError(error.InvalidPacket, buttons.append("extra"));
}

test "OSC 99 display options survive chunks but not a completed message" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.notificationPolicy(false);
    term.write("\x1bc\x1b]99;p=?;\x07");
    const caps = term.takeAlerts();
    try std.testing.expect(std.mem.indexOf(u8, caps.replies(), "o=unfocused,invisible,always:") != null);
    term.write("\x1b]99;i=a:d=0:u=2:o=invisible:w=125:s=c3lzdGVt;urgent\x07\x1b]99;i=a:p=body;text\x07");
    const urgent = term.takeAlerts().lastNotification().?;
    try std.testing.expect(urgent.urgency == .critical and !urgent.silent and urgent.timeout_ms == 125);
    try std.testing.expect(!urgent.allowed(false, false, true));
    try std.testing.expect(urgent.allowed(true, false, false));
    term.write("\x1b]99;i=a;normal\x07");
    const normal = term.takeAlerts().lastNotification().?;
    try std.testing.expect(normal.urgency == .normal and normal.silent and normal.timeout_ms == null);
    try std.testing.expect(normal.allowed(false, true, true));
    try std.testing.expect(!normal.allowed(true, true, true));
    term.write("\x1b]99;u=0:o=unfocused:w=0;low\x07");
    const low = term.takeAlerts().lastNotification().?;
    try std.testing.expect(low.urgency == .low and low.timeout_ms == 0);
    try std.testing.expect(!low.allowed(false, true, true) and low.allowed(false, false, true));
    term.write("\x1b]99;w=2147483648;overflow\x07\x1b]99;w=-2;negative\x07\x1b]99;u=3;bad\x07");
    try std.testing.expect(!term.hasAlerts());
    term.write("\x1b]99;w=2147483647;max\x07\x1b]99;w=-1;default\x07");
    const batch = term.takeAlerts();
    try std.testing.expectEqual(2, batch.count);
    try std.testing.expect(batch.notification(0).timeout_ms == 2147483647 and batch.notification(1).timeout_ms == null);
}

test "OSC 99 preserves reset boundaries between queued requests" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.write("\x1b]99;i=before:p=alive;\x07\x1b[!p\x1b]99;i=after:p=alive;\x07\x1b[!p");
    try std.testing.expect(term.notificationResetPending());
    const batch = term.takeAlerts();
    try std.testing.expectEqual(2, batch.count);
    try std.testing.expect(!batch.reset_before.isSet(0));
    try std.testing.expect(batch.reset_before.isSet(1) and batch.reset_before.isSet(2));
    try std.testing.expect(!term.notificationResetPending());
}

test "OSC 99 rejects corrupt requests, resets and recovers after overflow" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    for ([_][]const u8{ "\x1b]99;;abort\x18", "\x1b]99;e=1;!!!\x07", "\x1b]99;i=bad id:p=?;\x07", "\x1b]99;e=1;AA==\x07", "\x1bc" }) |bad| {
        term.write("\x1b]99;d=0;stale\x07");
        term.write(bad);
        if (std.mem.eql(u8, bad, "\x1bc")) {
            try std.testing.expect(term.takeAlerts().reset_before.isSet(0));
        } else try std.testing.expect(!term.hasAlerts());
        term.write("\x1b]99;p=body;ok\x07");
        try std.testing.expectEqual(0, term.takeAlerts().lastNotification().?.title[0]);
    }
    const large: [8193]u8 = @splat('x');
    term.write("\x1b]99;;");
    term.write(&large);
    term.write("\x07");
    try std.testing.expect(!term.hasAlerts());
    term.write("\x1b]99;;ok\x07");
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("ok"), std.mem.sliceTo(&term.takeAlerts().lastNotification().?.title, 0));
}

test "OSC 66 accepts a full split packet and rejects overflow without losing following text" {
    var term = try Terminal.init(12, 3);
    defer term.deinit();
    const payload: [4096 - "66;w=2;".len]u8 = @splat('x');
    term.write("\x1b]66;w=2;");
    term.write(&payload);
    term.write("\x07\x1b]66;w=2;" ++ payload ++ "z\x07!");
    try std.testing.expectEqual(3, (try term.insertionCell()).x);
    const snapshot = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(snapshot);
    try std.testing.expectEqualStrings(payload ++ "!", std.mem.trimEnd(u8, snapshot, "\n"));
}

test "OSC 66 full composition storage still resolves old entries and prints new text" {
    var term = try Terminal.init(80, 3);
    defer term.deinit();
    const first = "abcdefghijklmnopqrstuvwxyz";
    const other = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    term.write("\x1b]66;w=1;" ++ first ++ "\x07");
    const table = term.output.compositions.?;
    var buf: [16]u8 = undefined;
    for (1..table.items.len) |i| _ = try grid.Compositions.intern(&term.output.compositions, try std.fmt.bufPrint(&buf, "{d}", .{i}));
    term.write("\x1b]66;w=1;" ++ first ++ "\x07\x1b]66;w=1;" ++ other ++ "\x07");
    try std.testing.expectEqual(2 + other.len, (try term.insertionCell()).x);
    const snapshot = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(snapshot);
    try std.testing.expectEqualStrings(first ++ first ++ other, std.mem.trimEnd(u8, snapshot, "\n"));
}

test "long OSC 66 compositions survive reflow and a reset between frame phases" {
    var term = try Terminal.init(12, 3);
    defer term.deinit();
    const value = "跨列组合文本-abcdefghijklmnopqrstuvwxyz";
    term.write("\x1b]66;w=3;" ++ value ++ "\x07\x1b]66;w=1;" ++ value ++ "\x1b\\!");
    try std.testing.expectEqual(5, (try term.insertionCell()).x);
    try std.testing.expectEqual(1, term.output.compositions.?.count);
    try term.resize(9, 3, 8, 16);
    {
        var search = try Terminal.Search.init(term);
        defer search.deinit();
        try search.update("xyz!");
        try std.testing.expectEqual(1, search.total);
        const hit = try term.text(std.testing.allocator, .active_selection);
        defer std.testing.allocator.free(hit);
        try std.testing.expectEqualStrings(value ++ "!", hit);
    }
    var frame = try grid.Grid.init();
    defer frame.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try term.beginFrame(&frame);
    term.write("\x1bc");
    try std.testing.expect(term.output.compositions == null);
    const cells = try frame.finish(arena.allocator());
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(value), cells[0].text);
    try std.testing.expectEqual(3, cells[0].columns);
    try term.beginFrame(&frame);
    _ = try frame.finish(arena.allocator());
    try std.testing.expect(frame.table == null);
}

test "natural OSC 66 text follows the width method while explicit spans override it" {
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    term.widthMethod(.wcswidth);
    for ("\x1b]66;w=0;👩‍💻\x1b\\") |byte| term.write(&.{byte});
    try std.testing.expectEqual(4, (try term.insertionCell()).x);
    term.write("\x1b]66;;X👩‍💻\x07\x1b]66;w=1;👩‍💻\x07!");
    try std.testing.expectEqual(11, (try term.insertionCell()).x);
    term.widthMethod(.max);
    term.write("\x1b]66;w=0;❤️\x07\x1b]2;after\x07");
    try std.testing.expectEqual(12, (try term.insertionCell()).x);
    try std.testing.expectEqualStrings("after", (try term.titleBytes()).?);
    const visible = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(visible);
    try std.testing.expectEqualStrings("👩‍💻X👩‍💻👩‍💻!❤️", std.mem.trimEnd(u8, visible, "\n"));
}

test "summed width in insert mode shifts the suffix only once" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    term.widthMethod(.wcswidth);
    term.write("leftRight\x1b[5G\x1b[4h👩‍💻\x1b[4l");
    const visible = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(visible);
    try std.testing.expectEqualStrings("left👩‍💻Right", std.mem.trimEnd(u8, visible, "\n"));
}

test "summed width spans more than seven cells and wraps as a unit" {
    var term = try Terminal.init(12, 4);
    defer term.deinit();
    term.widthMethod(.wcswidth);
    const family = "👨‍👩‍👧‍👦";
    term.write("123456" ++ family ++ "!");
    try std.testing.expectEqual(Terminal.Cell{ .x = 9, .y = 1 }, try term.insertionCell());
    const tail = Terminal.Cell{ .x = 7, .y = 1 };
    try term.select(tail, tail);
    const copy = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualStrings(family, copy);
    term.widthMethod(.max);
    term.write("👩‍💻");
    try std.testing.expectEqual(11, (try term.insertionCell()).x);
    const all = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualStrings("123456" ++ family ++ "!👩‍💻", std.mem.trimEnd(u8, all, "\n"));
}

test "DECRQM 2027 reflects width policy without changing saved grapheme shaping" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    for ([_]Terminal.WidthMethod{ .max, .wcswidth }) |method| {
        term.widthMethod(method);
        for ("\x1b[?2027h\x1b[?2027s\x1b[?2027$p\x1b[?2027l\x1b[?2027$p") |byte| term.write(&.{byte});
        try std.testing.expectEqualStrings("\x1b[?2027;4$y\x1b[?2027;4$y", term.takeAlerts().replies());
        term.widthMethod(.@"double-width");
        term.write("\x1b[?2027$p\x1b[?2027r\x1b[?2027$p");
        try std.testing.expectEqualStrings("\x1b[?2027;2$y\x1b[?2027;1$y", term.takeAlerts().replies());
    }
}

test "width methods use codepoint widths across split emoji and respect VT state" {
    for ([_]Terminal.WidthMethod{ .@"double-width", .max, .wcswidth }, [_]u16{ 2, 2, 4 }, [_]u16{ 2, 1, 1 }) |method, joined, heart| {
        var term = try Terminal.init(40, 4);
        defer term.deinit();
        term.widthMethod(method);
        for ("👩‍💻") |b| term.write(&.{b});
        try std.testing.expectEqual(joined, (try term.insertionCell()).x);
        term.write("\x1b]2;👩‍💻\x07❤️");
        try std.testing.expectEqualStrings("👩‍💻", (try term.titleBytes()).?);
        try std.testing.expectEqual(joined + heart, (try term.insertionCell()).x);
        const visible = try term.text(std.testing.allocator, .visible);
        defer std.testing.allocator.free(visible);
        try std.testing.expectEqualStrings("👩‍💻❤️", std.mem.trimEnd(u8, visible, "\n"));
        term.write("\x1bc👩‍💻");
        try std.testing.expectEqual(joined, (try term.insertionCell()).x);
        term.write("\x1b[?2027l\r👩‍💻");
        try std.testing.expectEqual(4, (try term.insertionCell()).x);
    }
}

test "REP repeats the last composed character with its entire cell width" {
    for ([_][]const u8{ "A", "中", "e\u{301}", "\x1b]66;w=3;AB\x07" }, [_][]const u8{ "AAA", "中中中", "e\u{301}e\u{301}e\u{301}", "ABABAB" }, [_]u16{ 3, 6, 3, 9 }) |input, expected, columns| {
        var term = try Terminal.init(20, 4);
        defer term.deinit();
        term.write(input);
        for ("\x1b[2b") |ch| term.write(&.{ch});
        const text = try term.text(std.testing.allocator, .visible);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, text, "\r\n "));
        try std.testing.expectEqual(columns, (try term.cursor()).?.x);
    }
}

test "REP caps ordinary and wide characters to the current grid across split parameters" {
    for ([_][]const u8{ "x", "中", "e\u{301}" }) |glyph| {
        var term = try Terminal.init(20, 8);
        defer term.deinit();
        try term.resize(6, 3, 8, 16);
        term.write(glyph);
        term.write("\x1b[999");
        term.write("99b!");
        const all = try term.text(std.testing.allocator, .scrollback);
        defer std.testing.allocator.free(all);
        try std.testing.expectEqual(19, std.mem.count(u8, all, glyph));
        try std.testing.expectEqual(1, std.mem.count(u8, all, "!"));
    }
}

test "REP keeps a full-width composition at pending wrap and limits excessive repeats" {
    var term = try Terminal.init(6, 3);
    defer term.deinit();
    const payload = "abcdefghijklmnopqrstuvwxyz";
    term.write("\x1b]66;w=3;" ++ payload ++ "\x1b\\\x1b[b\x1b[0b!");
    try std.testing.expectEqual(Terminal.Cell{ .x = 4, .y = 1 }, (try term.cursor()).?);
    const text = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(payload ++ payload ++ payload ++ "!", std.mem.trimEnd(u8, text, "\r\n "));
    term.write("\x1bce\u{301}\x1b[99999999b");
    try std.testing.expectEqual(Terminal.Cell{ .x = 1, .y = 2 }, (try term.cursor()).?);
    const all = try term.text(std.testing.allocator, .scrollback);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqual(19, std.mem.count(u8, all, "e\u{301}"));
}

test "OSC 66 compresses Unicode into one grid cell and preserves text" {
    var term = try Terminal.init(12, 3);
    defer term.deinit();
    const long: [grid.Sized.limit]u8 = @splat('z');
    term.write("\x1b]66;w=1;多字abc\x07!\x1b]66;w=2;" ++ long ++ "\x07");
    try std.testing.expectEqual(4, (try term.insertionCell()).x);
    const visible = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(visible);
    try std.testing.expectEqualStrings("多字abc!" ++ long, std.mem.trimEnd(u8, visible, "\n"));
    var frame = try grid.Grid.init();
    defer frame.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try term.beginFrame(&frame);
    const cells = try frame.finish(arena.allocator());
    try std.testing.expect(cells[0].forced and cells[0].columns == 1);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("多字abc"), cells[0].text);
    try std.testing.expectEqual(long.len, cells[2].text.len);
    term.write("\x1b]66;w=1;" ++ long ++ "q\x07");
    const full = try term.text(std.testing.allocator, .scrollback);
    defer std.testing.allocator.free(full);
    try std.testing.expectEqualStrings("多字abc!" ++ long ++ long ++ "q", std.mem.trimEnd(u8, full, "\n"));
}

test "rectangular copy includes only the intersecting composition on each row" {
    var term = try Terminal.init(12, 4);
    defer term.deinit();
    term.write("a\x1b]66;w=5;组合\x07z\r\n0123456\r\n中a文z");
    try term.selectRange(.{ .start = .{ .x = 3, .y = 2 }, .end = .{ .x = 2, .y = 0 }, .rectangle = true });
    const copy = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualStrings("组合\n23\na文", copy);
    var frame = try grid.Grid.init();
    defer frame.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try term.beginFrame(&frame);
    const cells = try frame.finish(arena.allocator());
    try std.testing.expectEqual(5, cells[1].columns);
    for (cells[1..6]) |cell| try std.testing.expectEqual(frame.selection_bg, cell.bg);
    try std.testing.expect(!cells[0].explicit_bg and !cells[6].explicit_bg);
}

test "OSC 66 selection resolves a spacer to its intact span even across reflow" {
    var term = try Terminal.init(14, 4);
    defer term.deinit();
    term.write("123\x1b]66;w=5;组合\x07!");
    const a = std.testing.allocator;
    for (3..8) |x| {
        const point = Terminal.Cell{ .x = @intCast(x), .y = 0 };
        try term.select(point, point);
        const copy = try term.text(a, .active_selection);
        defer a.free(copy);
        try std.testing.expectEqualStrings("组合", copy);
        try std.testing.expectEqual(7, try term.screenOffset(try term.boundary(point, false), 14));
    }
    try term.resize(6, 4, 8, 16);
    try term.select(.{ .x = 2, .y = 1 }, .{ .x = 1, .y = 1 });
    const copy = try term.text(a, .active_selection);
    defer a.free(copy);
    try std.testing.expectEqualStrings("组合!", copy);
    term.write("\x1b[1;6HX");
    const tail = Terminal.Cell{ .x = 1, .y = 1 };
    try std.testing.expectEqual(7, try term.screenOffset(try term.boundary(tail, true), 6));
    try std.testing.expectEqual(4, try term.screenOffset(try term.boundary(.{ .x = 3, .y = 0 }, false), 6));
}

test "OSC 66 padding is transparent to selection and search across reflow" {
    for ([_]bool{ true, false }) |clusters| {
        var term = try Terminal.init(20, 3);
        defer term.deinit();
        if (!clusters) term.write("\x1b[?2027l");
        term.write("a  \xc2\xa0\x1b]66;w=5;X\x07yz");
        try term.select(.{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 });
        const copy = try term.text(std.testing.allocator, .active_selection);
        defer std.testing.allocator.free(copy);
        try std.testing.expectEqualStrings("a  \xc2\xa0Xyz", copy);
        try term.resize(7, 3, 9, 17);
        var search = try Terminal.Search.init(term);
        defer search.deinit();
        try search.update("xyz");
        try std.testing.expectEqual(1, search.total);
        const hit = try term.text(std.testing.allocator, .active_selection);
        defer std.testing.allocator.free(hit);
        try std.testing.expectEqualStrings("Xyz", hit);
        try search.update("");
    }
}

test "OSC 66 soft wrap respects scroll margins and exact fits" {
    var term = try Terminal.init(6, 4);
    defer term.deinit();
    term.write("header\x1b[4;1Hfooter\x1b[2;3r\x1b[3;1H12345");
    term.write("\x1b]66;w=3;A\x07\x1b]66;w=3;B\x07");
    try std.testing.expectEqual(Terminal.Cell{ .x = 5, .y = 2 }, try term.insertionCell());
    term.write("!");
    try std.testing.expectEqual(Terminal.Cell{ .x = 1, .y = 2 }, try term.insertionCell());
    const visible = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(visible);
    for ([_][]const u8{ "header", "AB", "!", "footer" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, visible, part) != null);
}

test "OSC 66 reserves a whole span across soft wraps and bottom scroll" {
    var term = try Terminal.init(6, 2);
    defer term.deinit();
    term.write("1234\x1b]66;w=3;X\x07");
    try std.testing.expectEqual(Terminal.Cell{ .x = 3, .y = 1 }, try term.insertionCell());
    term.write("abc\x1b]66;w=4;界\x1b\\!");
    try std.testing.expectEqual(Terminal.Cell{ .x = 5, .y = 1 }, try term.insertionCell());
    const visible = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(visible);
    try std.testing.expect(std.mem.indexOf(u8, visible, "Xabc") != null);
    try std.testing.expect(std.mem.indexOf(u8, visible, "界!") != null);
    term.write("\x1b[?7l\x1b]66;w=4;Z\x07");
    const clipped = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(clipped);
    try std.testing.expect(std.mem.indexOf(u8, clipped, "界!Z") != null);
}

test "OSC 66 natural and explicit widths advance the cursor" {
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    term.write("\x1b]66;w=0;abc\x07");
    try std.testing.expectEqual(3, (try term.cursor()).?.x);
    term.write("\x1b]66;w=7;X\x1b\\");
    try std.testing.expectEqual(10, (try term.cursor()).?.x);
    term.write("\x1b]66;s=2:w=3;");
    term.write("界\x1b");
    term.write("\\!\x1b]66;w=8;a;b\x07");
    try std.testing.expectEqual(17, (try term.cursor()).?.x);
    term.write("\x1b]66;;bad\rtext\x07\x1b]66;;\xff\x07");
    try std.testing.expectEqual(17, (try term.cursor()).?.x);
    const text = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("abcX界!a;b", std.mem.trimEnd(u8, text, "\n"));
}

test "ESC interrupts unfinished CSI parameters and intermediates across every split" {
    const next = "\x1b[?1036l\x1b[?1036$p";
    inline for (.{ "\x1b[38:2:1:2", "\x1b[5 ", "\x1b[?1:2", "\x1b[=", "\x1b(", "\x1b[?9999$" }) |prefix| {
        const input = prefix ++ next;
        for (0..input.len + 1) |split| {
            var term = try Terminal.init(20, 3);
            defer term.deinit();
            term.write(input[0..split]);
            term.write(input[split..]);
            try std.testing.expectEqualStrings("\x1b[?1036;2$y", term.takeAlerts().replies());
        }
    }
}

test "unobserved tails end at their own final byte and leave strings to Ghostty" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    for ("\x1b[38:2::1:2:3m\x1b(B\x1b[5 q\x1b[?9999$p") |ch| term.write(&.{ch});
    try std.testing.expect(term.output.observer.phase == .idle);
    _ = term.takeAlerts();
    for ("\x1b[38:2:\x1b]2;[?1036l\x07\x1b(\x1bPignored[?1036l\x1b\\") |ch| term.write(&.{ch});
    try std.testing.expectEqualStrings("[?1036l", (try term.titleBytes()) orelse "");
    term.write("\x1b[?1036$p");
    try std.testing.expectEqualStrings("\x1b[?1036;1$y", term.takeAlerts().replies());
}

test "reload splits pending script alerts without dropping native replies or a later bell" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    term.resetScriptEvents(true);
    term.write("\x07\x1b]9;old\x07\x1b[5n\x1b]133;A\x07");
    term.resetScriptEvents(true);
    term.write("\x07\x1b]9;new\x07\x1b[5n\x1b]133;B\x07");
    const batch = term.takeAlerts();
    try std.testing.expect(batch.ring and batch.script_ring);
    try std.testing.expectEqual(1, batch.script_start);
    try std.testing.expectEqual(2, batch.count);
    try std.testing.expectEqual(1, batch.shell.count);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[0n", batch.replies());
    term.write("\x1b]9;next\x07");
    try std.testing.expectEqual(0, term.takeAlerts().script_start);
}

test "DEL inside ESC and CSI preserves title, mode and query parsing across splits" {
    const input = "\x1b]2;outer\x07\x1b\x7f[22;2t\x1b]2;inner\x07\x1b[2\x7f3;2t" ++
        "\x1b[\x7f?1036l\x1b[?1036$\x7fp\x1b[1\x7f3t";
    for (0..input.len + 1) |split| {
        var term = try Terminal.init(20, 3);
        defer term.deinit();
        term.write(input[0..split]);
        term.write(input[split..]);
        try std.testing.expectEqualStrings("outer", (try term.titleBytes()) orelse "");
        try std.testing.expectEqualStrings("\x1b[?1036;2$y\x1b[3;0;0t", term.takeAlerts().replies());
        term.write("\x1b[2\x7f2\x18t\x1b[2\x7f2\x1at");
        try std.testing.expectEqual(0, term.output.title_depth);
    }
}

test "window title stack isolates nested programs and clears on RIS" {
    var t = try Terminal.init(20, 3);
    defer t.deinit();
    t.write("\x1b[22t\x1b]2;outer\x07\x1b[22;");
    t.write("2t\x1b]2;inner\x07\x1b[23;1t");
    try std.testing.expectEqualStrings("inner", (try t.titleBytes()).?);
    _ = t.takeTitleChange();
    t.write("\x1b[23;0t");
    try std.testing.expect(t.takeTitleChange());
    try std.testing.expectEqualStrings("outer", (try t.titleBytes()).?);
    t.write("\x1b[23;2t");
    try std.testing.expect(try t.titleBytes() == null);
    t.write("\x1b]2;stale\x07\x1b[22t\x1bc\x1b[23t");
    try std.testing.expect(try t.titleBytes() == null);
}

test "title stack preserves all 128 entries and ignores overflow and underflow" {
    var t = try Terminal.init(20, 3);
    defer t.deinit();
    var buf: [3]u8 = undefined;
    for (0..128) |i| {
        t.write("\x1b]2;");
        t.write(try std.fmt.bufPrint(&buf, "{d}", .{i}));
        t.write("\x07\x1b[22;2t");
    }
    t.write("\x1b]2;overflow\x07\x1b[22;0t");
    for (0..128) |i| {
        t.write("\x1b[23;0t");
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}", .{127 - i}), (try t.titleBytes()).?);
    }
    t.write("\x1b]2;keep\x07\x1b[22;1t\x1b[22;3t\x1b]2;current\x07");
    _ = t.takeTitleChange();
    t.write("\x1b[23;2t\x1b[23t");
    try std.testing.expect(!t.takeTitleChange());
    try std.testing.expectEqualStrings("current", (try t.titleBytes()).?);
}

test "split OSC titles are session local and remain owned across writes" {
    var first = try Terminal.init(20, 3);
    defer first.deinit();
    var second = try Terminal.init(20, 3);
    defer second.deinit();
    const a = std.testing.allocator;
    first.write("\x1b]2;项目");
    try std.testing.expect(!first.takeTitleChange());
    first.write("一\x1b\\");
    try std.testing.expect(first.takeTitleChange());
    try std.testing.expect(!first.takeTitleChange());
    const saved = (try first.title(a)).?;
    defer a.free(saved);
    first.write("\x1b]0;new\x07");
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("项目一"), saved);
    try std.testing.expect(try second.title(a) == null);
    try std.testing.expect(!second.takeTitleChange());
    first.write("\x1b]2;\x07");
    try std.testing.expect(try first.title(a) == null);
    first.write("\x1b]2;active\x07\x1b]133;C\x07old output\x1b]133;D\x07");
    try std.testing.expect(first.takeTitleChange());
    first.write("\x1bc");
    try std.testing.expect(first.takeTitleChange());
    try std.testing.expect(try first.title(a) == null);
    try std.testing.expectError(error.NoCommandOutput, first.text(a, .command_output));
}

test "DEC 12 controls blinking independently of the selected cursor style" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try term.setCursorDefaults(.underline, true);
    term.write("\x1b[?12l\x1b[?12$p\x1bP$q q\x1b\\");
    try std.testing.expectEqualStrings("\x1b[?12;2$y\x1bP1$r3 q\x1b\\", term.takeAlerts().replies());
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expect(view.cursor_blink);
    for ("\x1b[?12;25h\x1b[6 q\x1b[?12$p\x1bP$q q\x1b\\") |ch| term.write(&.{ch});
    try std.testing.expectEqualStrings("\x1b[?12;1$y\x1bP1$r6 q\x1b\\", term.takeAlerts().replies());
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expect(view.cursor_blink and view.cursor_style == .beam);
    term.write("\x1b[?12s\x1b[?12l");
    try term.beginFrame(&view);
    _ = try view.finish(arena.allocator());
    try std.testing.expect(!view.cursor_blink);
    term.write("\x1b[?12r\x1b[!p\x1b[?12$p");
    try std.testing.expectEqualStrings("\x1b[?12;1$y", term.takeAlerts().replies());
    term.write("\x1bc\x1b[?12$p");
    try std.testing.expectEqualStrings("\x1b[?12;2$y", term.takeAlerts().replies());
}

test "cursor defaults, application override and DECSCUSR reset" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try term.setCursorDefaults(.underline, true);
    try view.begin(term.handle);
    _ = try view.finish(arena.allocator());
    try std.testing.expectEqual(grid.CursorStyle.underline, view.cursor_style);
    try std.testing.expect(view.cursor_blink);
    term.write("\x1b[6 q");
    try view.begin(term.handle);
    _ = try view.finish(arena.allocator());
    try std.testing.expectEqual(grid.CursorStyle.beam, view.cursor_style);
    try std.testing.expect(!view.cursor_blink);
    term.write("\x1b[0 q");
    try view.begin(term.handle);
    _ = try view.finish(arena.allocator());
    try std.testing.expectEqual(grid.CursorStyle.underline, view.cursor_style);
    try std.testing.expect(view.cursor_blink);
}

test "focus reports are opt-in and do not move the viewport" {
    var term = try Terminal.init(10, 2);
    defer term.deinit();
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", try term.focus(true, &buf));
    term.write("old\r\nnew\r\nlast\x1b[?1004h");
    try std.testing.expectEqualStrings("\x1b[I", term.takeAlerts().replies());
    try term.scroll(.top);
    try std.testing.expectEqualStrings("\x1b[O", try term.focus(false, &buf));
    try std.testing.expectEqualStrings("\x1b[I", try term.focus(true, &buf));
    const text = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("old\nnew", text);
    term.write("\x1b[?1004l");
    try std.testing.expectEqualStrings("", try term.focus(false, &buf));
    for ("\x1b[?1004;2004h\x1b[?1004s\x1b[?1004l\x1b[?1004r") |byte| term.write(&.{byte});
    try std.testing.expectEqualStrings("\x1b[O\x1b[O", term.takeAlerts().replies());
    try std.testing.expectEqualStrings("\x1b[I", try term.focus(true, &buf));
    term.write("\x1bc\x1b[?1004h\x1b[?1004h\x1b[?1004$p");
    try std.testing.expectEqualStrings("\x1b[I\x1b[I\x1b[?1004;1$y", term.takeAlerts().replies());
}

test "OSC 176 updates only the requesting terminal and never answers queries" {
    var one = try Terminal.init(20, 3);
    defer one.deinit();
    var two = try Terminal.init(20, 3);
    defer two.deinit();
    one.write("\x1b]176;Termole.");
    one.write("项目\x1b\\");
    try std.testing.expect(one.hasAlerts() and !two.hasAlerts());
    try std.testing.expectEqual(try Terminal.parseAppId("Termole.项目"), one.takeAlerts().app_id.?);
    one.write("\x1b]176;?\x07\x1b]176;bad id\x07\x1b]176;\xff\x07\x1b]176;cancel\x18");
    try std.testing.expect(!one.hasAlerts());
    one.write("\x1bc");
    try std.testing.expectEqual(0, one.takeAlerts().app_id.?[0]);
    one.write("\x1b]176;A\x07\x1b]176;\x07");
    try std.testing.expectEqual(0, one.takeAlerts().app_id.?[0]);
    var long: [129]u8 = @splat('x');
    one.write("\x1b]176;");
    one.write(&long);
    one.write("\x07");
    try std.testing.expect(!one.hasAlerts());
}

test "OSC 22 pointer and OSC 555 flash are independent of BEL and other sessions" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    var other = try Terminal.init(20, 3);
    defer other.deinit();
    term.write("\x1b[?1042l\x1b]22;point");
    term.write("er\x07\x1b]55");
    try std.testing.expectEqual(Terminal.Pointer.hand, term.pointerShape());
    try std.testing.expectEqual(Terminal.Pointer.text, other.pointerShape());
    try std.testing.expect(!term.hasAlerts());
    term.write("5;\x1b\\");
    try std.testing.expect(term.hasAlerts());
    const alerts = term.takeAlerts();
    try std.testing.expect(alerts.flash and !alerts.ring and alerts.count == 0);
    try std.testing.expect(!term.hasAlerts() and !other.hasAlerts());
    term.write("\x1b]555;\x18\x1b]5550;\x07\x1b]22;ne-resize\x07");
    try std.testing.expect(!term.hasAlerts());
    try std.testing.expectEqual(Terminal.Pointer.nesw, term.pointerShape());
    term.write("\x1b]22;\x07");
    try std.testing.expectEqual(Terminal.Pointer.text, term.pointerShape());
    term.write("\x1b]555\x07");
    try std.testing.expect(term.takeAlerts().flash);
    term.write("\x1b]555;" ++ ("ignored" ++ "ignored" ++ "ignored" ++ "ignored" ++ "ignored"));
    term.write("more\x07");
    try std.testing.expect(term.takeAlerts().flash);
}

test "OSC 7 supplies a directory for new terminals" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    const a = std.testing.allocator;
    try std.testing.expect(try term.reportedDirectory(a) == null);
    term.write("\x1b]7;file:///D:/my%20folder\x07");
    const dir = (try term.reportedDirectory(a)).?;
    defer a.free(dir);
    try std.testing.expectEqualStrings("file:///D:/my%20folder", dir);
}

test "theme reports follow committed changes and reset clears only subscriptions" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    const dark = "\x1b[?997;1n";
    const light = "\x1b[?997;2n";
    term.write("\x1b[?99");
    term.write("6n\x1b[?996;1n\x1b[?996\x18n");
    term.setLightTheme(true);
    term.write("\x1b[?2031h");
    try std.testing.expectEqualStrings(dark, term.takeAlerts().replies());
    term.setLightTheme(false);
    term.setLightTheme(false);
    term.setLightTheme(true);
    try std.testing.expectEqualStrings(dark ++ light, term.takeAlerts().replies());
    term.write("\x1b[?2031s\x1b[?2031l");
    term.setLightTheme(false);
    term.write("\x1b[?2031r");
    term.setLightTheme(true);
    try std.testing.expectEqualStrings(light, term.takeAlerts().replies());
    term.write("\x1bc\x1b[?996n");
    term.setLightTheme(false);
    try std.testing.expectEqualStrings(light, term.takeAlerts().replies());
}

test "visibility queries do not subscribe and reports track only changes" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    const shown = "\x1b[?999;1n";
    const hidden = "\x1b[?999;2n";
    term.write("\x1b[?99");
    term.write("8n\x1b[?998;1n\x1b[?998\x18n");
    try std.testing.expectEqualStrings(hidden, term.takeAlerts().replies());
    term.visibility(true);
    try std.testing.expectEqualStrings("", term.takeAlerts().replies());
    term.write("\x1b[?2033;1042h\x1b[?998n");
    try std.testing.expectEqualStrings(shown ++ shown, term.takeAlerts().replies());
    term.visibility(false);
    try std.testing.expectEqualStrings(hidden, term.takeAlerts().replies());
    term.visibility(false);
    try std.testing.expectEqualStrings("", term.takeAlerts().replies());
    term.write("\x1b[?2033l");
    term.visibility(true);
    try std.testing.expectEqualStrings("", term.takeAlerts().replies());
    term.write("\x1b[?2033h");
    try std.testing.expectEqualStrings(shown, term.takeAlerts().replies());
    term.write("\x1bc\x1b[?998n");
    try std.testing.expectEqualStrings(shown, term.takeAlerts().replies());
    term.visibility(false);
    try std.testing.expectEqualStrings("", term.takeAlerts().replies());
}

test "live search retains matching content and drops overwritten results" {
    for ([_][]const u8{ "foo", "Foo", "été" }) |needle| {
        var term = try Terminal.init(16, 3);
        defer term.deinit();
        var search = try Terminal.Search.init(term);
        defer search.deinit();
        try search.update(needle);
        try std.testing.expectEqual(0, search.total);
        term.write(needle);
        try search.refresh();
        try std.testing.expectEqual(1, search.total);
        term.write("\r\n");
        term.write(needle);
        try search.refresh();
        try std.testing.expectEqual(2, search.total);
        try std.testing.expectEqual(2, search.position);
        try std.testing.expect(!search.stale());
        term.write("\x1b[Hxxx\x1b[2;1Hxxx");
        try search.refresh();
        try std.testing.expectEqual(0, search.total);
        try std.testing.expectError(error.NoSelection, term.text(std.testing.allocator, .active_selection));
    }
}

test "dense smart search rotates through cached ranges and wraps both ways" {
    var term = try Terminal.init(80, 8);
    defer term.deinit();
    try term.configureHistory(2500);
    const line: [70]u8 = @splat('X');
    for (0..2000) |_| term.write(line ++ "\r\n");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("X");
    try std.testing.expectEqual(140000, search.total);
    const smart = &search.smart.?;
    try std.testing.expectEqual(65536, smart.hits.items.len);
    try std.testing.expect(smart.cachedHit(1) == null);
    try std.testing.expectEqual(1999 * 80 + 68, smart.cachedHit(139998).?.first);
    try search.move(false);
    try std.testing.expectEqual(140000, search.position);
    try search.move(false);
    try std.testing.expectEqual(139999, search.position);
    try std.testing.expectEqual(1, smart.cachedHit(1).?.first);
    try std.testing.expect(smart.cachedHit(139998) == null);
    try search.move(true);
    try search.move(true);
    try std.testing.expectEqual(1, search.position);
    try search.move(true);
    try std.testing.expectEqual(2, search.position);
    // Land mid-history without stepping through 70,000 hits.
    try search.updateAt("X", 1000 * 80 + 30);
    try std.testing.expectEqual(140000 - 70030, search.position);
    try std.testing.expectEqual(1000 * 80 + 29, search.smart.?.cachedHit(70029).?.first);
    try std.testing.expectEqual(1000 * 80 + 31, search.smart.?.cachedHit(70031).?.first);
    try search.move(true);
    try std.testing.expectEqual(140000 - 70029, search.position);
    try search.move(false);
    try std.testing.expectEqual(140000 - 70030, search.position);
}

test "smart search offsets expire on overwrite, reflow, screen switch and reset" {
    var term = try Terminal.init(12, 3);
    defer term.deinit();
    term.write("TargetTarget\r\nTarget");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("Target");
    try std.testing.expectEqual(3, search.total);
    try search.move(true);
    try std.testing.expectEqual(2, search.position);
    term.write("\rhidden");
    try search.move(true);
    try std.testing.expectEqual(2, search.total);
    try term.resize(7, 4, 8, 16);
    try search.move(false);
    try std.testing.expectEqual(2, search.total);
    const selected = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualStrings("Target", selected);
    term.write("\x1b[?1049h");
    try search.move(true);
    try std.testing.expectEqual(0, search.total);
    term.write("Target");
    try search.move(true);
    try std.testing.expectEqual(1, search.total);
    term.write("\x1b[?1049l");
    try search.move(true);
    try std.testing.expectEqual(2, search.total);
    term.write("\x1bc");
    try search.move(true);
    try std.testing.expectEqual(0, search.total);
}

test "search extension preserves typed case across different UTF-8 lengths" {
    const a = std.testing.allocator;
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    term.write("xßy\r\nxẞy");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("ß");
    try std.testing.expectEqual(2, search.total);
    try std.testing.expect(try search.extendQuery(a, true, .character, &Terminal.word_breaks, 2, "ß") == null);
    const left = (try search.extendQuery(a, true, .character, &Terminal.word_breaks, 3, "ß")).?;
    defer a.free(left);
    try std.testing.expectEqualStrings("xß", left);
    const right = (try search.extendQuery(a, false, .character, &Terminal.word_breaks, 4, left)).?;
    defer a.free(right);
    try std.testing.expectEqualStrings("xßy", right);
    try std.testing.expectEqual(2, search.total);
    const copied = try term.text(a, .active_selection);
    defer a.free(copied);
    try std.testing.expectEqualStrings("xẞy", copied);
}

test "smart search follows case across soft wraps, wide cells and history" {
    const a = std.testing.allocator;
    var term = try Terminal.init(8, 2);
    defer term.deinit();
    term.write("12345中Foo\r\nfoo\r\nFOO\r\nFoo!");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("foo");
    try std.testing.expectEqual(4, search.total);
    try search.update("Foo");
    try std.testing.expectEqual(2, search.total);
    try std.testing.expectEqual(1, search.position);
    try search.move(true);
    try std.testing.expectEqual(2, search.position);
    const expanded = (try search.extendQuery(a, true, .character, &Terminal.word_breaks, 4096, "Foo")).?;
    defer a.free(expanded);
    try std.testing.expectEqualStrings("中Foo", expanded);
    try search.update("Foo\nfoo");
    try std.testing.expectEqual(1, search.total);
    const selected = try term.text(a, .active_selection);
    defer a.free(selected);
    try std.testing.expectEqualStrings("Foo\nfoo", selected);
    try search.update("FoO");
    try std.testing.expectEqual(0, search.total);
    try search.update("Foo");
    try search.move(false);
    try std.testing.expectEqual(2, search.position);
    try search.move(false);
    try std.testing.expectEqual(1, search.position);
}

test "Unicode smart search folds lowercase queries and keeps original text" {
    var term = try Terminal.init(40, 3);
    defer term.deinit();
    term.write("Été été ÉTÉ Σς σΣ");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("été");
    try std.testing.expectEqual(3, search.total);
    const selected = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualStrings("ÉTÉ", selected);
    try search.update("Été");
    try std.testing.expectEqual(1, search.total);
    try search.update("σσ");
    try std.testing.expectEqual(2, search.total);
    try search.update("");
    try std.testing.expectEqual(0, search.total);
}

test "search word extension consumes separators directionally" {
    const a = std.testing.allocator;
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    term.write("one::two  three");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("two");
    const left = (try search.extendQuery(a, true, .word, &Terminal.word_breaks, 4096, "two")).?;
    defer a.free(left);
    try std.testing.expectEqualStrings("::two", left);
    const right = (try search.extendQuery(a, false, .word, &Terminal.word_breaks, 4096, left)).?;
    defer a.free(right);
    try std.testing.expectEqualStrings("::two  three", right);
}

test "search word and token extension classify OSC 66 text and cross wide wrap gaps" {
    const a = std.testing.allocator;
    var term = try Terminal.init(8, 5);
    defer term.deinit();
    term.write("xab\x1b]66;w=2;:\x07cd\x1b]66;w=1; \x07ef\r\n1234567中Z");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("x");
    const word = (try search.extendQuery(a, false, .word, &Terminal.word_breaks, 4096, "x")).?;
    defer a.free(word);
    try std.testing.expectEqualStrings("xab", word);
    const token = (try search.extendQuery(a, false, .token, &Terminal.word_breaks, 4096, word)).?;
    defer a.free(token);
    try std.testing.expectEqualStrings("xab:cd", token);
    try search.update("123456");
    const wrap = (try search.extendQuery(a, false, .word, &Terminal.word_breaks, 4096, "123456")).?;
    defer a.free(wrap);
    try std.testing.expectEqualStrings("1234567中Z", wrap);
    try search.update("Z");
    const reverse = (try search.extendQuery(a, true, .word, &Terminal.word_breaks, 4096, "Z")).?;
    defer a.free(reverse);
    try std.testing.expectEqualStrings("1234567中Z", reverse);
    term.write("\r\nq\x1b]66;w=2;字\x07end");
    try search.update("q");
    const sized = (try search.extendQuery(a, false, .word, &Terminal.word_breaks, 4096, "q")).?;
    defer a.free(sized);
    try std.testing.expectEqualStrings("q字end", sized);
}

test "character search extension skips unused cells but retains real spaces and hard breaks" {
    const a = std.testing.allocator;
    var term = try Terminal.init(8, 5);
    defer term.deinit();
    term.write("中\r\nab c\r\n\r\n末");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("ab");
    const left = try search.extendQuery(a, true, .character, &Terminal.word_breaks, 4096, "ab");
    defer if (left) |bytes| a.free(bytes);
    try std.testing.expectEqualStrings("中\nab", left orelse "");
    try std.testing.expectEqual(1, search.total);
    const space = try search.extendQuery(a, false, .character, &Terminal.word_breaks, 4096, left.?);
    defer if (space) |bytes| a.free(bytes);
    try std.testing.expectEqualStrings("中\nab ", space orelse "");
    try search.update("c");
    try std.testing.expect(try search.extendQuery(a, false, .character, &Terminal.word_breaks, 2, "c") == null);
    const right = try search.extendQuery(a, false, .character, &Terminal.word_breaks, 4096, "c");
    defer if (right) |bytes| a.free(bytes);
    try std.testing.expectEqualStrings("c\n\n末", right orelse "");
    try std.testing.expectEqual(1, search.total);
    try std.testing.expect(try search.extendQuery(a, false, .character, &Terminal.word_breaks, 4096, right.?) == null);
}

test "search line expansion across hard breaks" {
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    term.write("one\r\ntwo\r\nend");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("two");
    const a = std.testing.allocator;
    const down = (try search.extendQuery(a, false, .line, &Terminal.word_breaks, 4096, "two")).?;
    defer a.free(down);
    try std.testing.expectEqualStrings("two\nend", down);
    const up = (try search.extendQuery(a, true, .line, &Terminal.word_breaks, 4096, down)).?;
    defer a.free(up);
    try std.testing.expectEqualStrings("one\ntwo\nend", up);
    try search.update("two\nend");
    try std.testing.expectEqual(1, search.total);
}

test "search extension keeps an older match across wide cells and soft wraps" {
    const a = std.testing.allocator;
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    term.write("12345中abc:def\r\n12345中abc:def");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("a");
    try search.move(true);
    const left = (try search.extendQuery(a, true, .character, &Terminal.word_breaks, 4096, "a")).?;
    defer a.free(left);
    try std.testing.expectEqualStrings("中a", left);
    try std.testing.expectEqual(2, search.position);
    const word = (try search.extendQuery(a, false, .word, &Terminal.word_breaks, 4096, left)).?;
    defer a.free(word);
    try std.testing.expectEqualStrings("中abc", word);
    try std.testing.expectEqual(2, search.position);
    try std.testing.expect(try search.extendQuery(a, false, .token, &Terminal.word_breaks, 5, word) == null);
    const token = (try search.extendQuery(a, false, .token, &Terminal.word_breaks, 4096, word)).?;
    defer a.free(token);
    try std.testing.expectEqualStrings("中abc:def", token);
    try search.update("missing");
    try std.testing.expect(try search.extendQuery(a, true, .line, &Terminal.word_breaks, 4096, "missing") == null);
}

test "search cancellation follows history content through reflow and eviction" {
    var term = try Terminal.init(12, 3);
    defer term.deinit();
    term.write("1234567890\r\nanchor\r\nrow2\r\nrow3\r\nrow4\r\nlast");
    try term.scroll(.{ .lines = -2 });
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("last");
    try term.resize(6, 3, 8, 16);
    try search.restore();
    const visible = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(visible);
    try std.testing.expectEqualStrings("anchor\nrow2\nrow3", visible);
    try search.update("last");
    term.write("\r\nnext");
    try search.update("");
    const restored = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings(visible, restored);
    try term.configureHistory(3);
    // Narrow rows fit many lines on one page. Force actual page eviction.
    for (0..10000) |_| term.write("\r\nnew");
    const remaining = try term.text(std.testing.allocator, .scrollback);
    defer std.testing.allocator.free(remaining);
    try std.testing.expect(std.mem.indexOf(u8, remaining, "anchor") == null);
    try search.restore();
    try std.testing.expect(!term.canScroll(true));
}

test "search cancellation follows matches onto a different screen and restores its viewport" {
    for ([_][]const u8{ "match", "Match" }) |needle| {
        var term = try Terminal.init(16, 2);
        defer term.deinit();
        term.write("Match\r\nmiddle\r\nlast\x1b[?1049h\x1b[HMatch");
        var search = try Terminal.Search.init(term);
        defer search.deinit();
        try search.update(needle);
        try std.testing.expectEqual(1, search.total);
        term.write("\x1b[?1049l");
        try term.scroll(.bottom);
        try search.refresh();
        try std.testing.expectEqual(1, search.total);
        try std.testing.expect(term.canScroll(false));
        try search.restore();
        try std.testing.expect(!term.canScroll(false));
        try std.testing.expectError(error.NoSelection, term.text(std.testing.allocator, .active_selection));
        term.write("\x1b[?1049h\x1b[HMatch");
        try search.move(false);
        try std.testing.expectEqual(1, search.total);
        try search.restore();
        try std.testing.expectError(error.NoSelection, term.text(std.testing.allocator, .active_selection));
    }
}

test "search after reset ignores old viewport anchors even on the same screen" {
    var term = try Terminal.init(16, 2);
    defer term.deinit();
    term.write("old\r\nmiddle\r\nlast");
    try term.scroll(.top);
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("last");
    term.write("\x1bcfirst\r\nsecond\r\nthird");
    try term.select(.{ .x = 0, .y = 0 }, .{ .x = 5, .y = 0 });
    try search.restore();
    const selected = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualStrings("second", selected);
    try search.update("first");
    try std.testing.expect(term.canScroll(false));
    try search.restore();
    try std.testing.expect(!term.canScroll(false));
}

test "an alternate-screen search does not move the primary viewport on cancellation" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    term.write("first\r\nnext\r\nlast\x1b[?1049h");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    term.write("\x1b[?1049l");
    try term.scroll(.top);
    try term.select(.{ .x = 0, .y = 0 }, .{ .x = 4, .y = 0 });
    try search.restore();
    try std.testing.expect(!term.canScroll(true) and term.canScroll(false));
    const selected = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualStrings("first", selected);
}

test "search cancellation follows new output if started at the bottom" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    term.write("first\r\nnext\r\nlast");
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("first");
    term.write("\r\nnew");
    try search.restore();
    const visible = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(visible);
    try std.testing.expectEqualStrings("last\nnew", visible);
}

test "search wraps through soft-wrapped history, clears misses and restores viewport" {
    const a = std.testing.allocator;
    var term = try Terminal.init(8, 2);
    defer term.deinit();
    term.write("1234567needle\r\nmore\r\nneedle\r\nlast");
    try term.scroll(.{ .lines = -1 });
    const original = try term.text(a, .visible);
    defer a.free(original);
    var search = try Terminal.Search.init(term);
    defer search.deinit();
    try search.update("needle");
    try std.testing.expectEqual(@as(usize, 2), search.total);
    try std.testing.expectEqual(@as(usize, 1), search.position);
    try search.move(true);
    try std.testing.expectEqual(@as(usize, 2), search.position);
    const match = try term.text(a, .active_selection);
    defer a.free(match);
    try std.testing.expectEqualStrings("needle", match);
    try search.move(true);
    try std.testing.expectEqual(@as(usize, 1), search.position);
    try search.move(false);
    try std.testing.expectEqual(@as(usize, 2), search.position);
    try search.update("missing");
    try std.testing.expectEqual(@as(usize, 0), search.total);
    try std.testing.expectError(error.NoSelection, term.text(a, .active_selection));
    const restored = try term.text(a, .visible);
    defer a.free(restored);
    try std.testing.expectEqualStrings(original, restored);
    try search.update("");
}

test "prompt navigation follows OSC 133 markers" {
    var term = try Terminal.init(16, 2);
    defer term.deinit();
    const a = std.testing.allocator;
    term.write("\x1b]133;A\x07first\r\noutput1\r\n\x1b]133;A\x07second\r\noutput2\r\nend");
    try term.scroll(.{ .prompts = -1 });
    const prior = try term.text(a, .visible);
    defer a.free(prior);
    try std.testing.expectEqualStrings("second\noutput2", prior);
    try term.scroll(.top);
    try term.scroll(.{ .prompts = 1 });
    const next = try term.text(a, .visible);
    defer a.free(next);
    try std.testing.expectEqualStrings(prior, next);
}

test "prompt navigation skips continuation lines and clamps at the active screen" {
    const a = std.testing.allocator;
    var term = try Terminal.init(24, 2);
    defer term.deinit();
    term.write("\x1b]133;A\x07first\r\nout\r\n\x1b]133;A\x07second\r\n\x1b]133;P;k=c\x07continued\r\n\x1b]133;B\x07input\r\n\x1b]133;C\x07result\r\n\x1b]133;D\x07\x1b]133;A\x07third");
    for ([_]i32{ -1, -1, -1, 1, 1, 1 }, [_][]const u8{
        "second\ncontinued", "first\nout",    "first\nout",
        "second\ncontinued", "result\nthird", "result\nthird",
    }) |delta, expected| {
        try term.scroll(.{ .prompts = delta });
        const visible = try term.text(a, .visible);
        defer a.free(visible);
        try std.testing.expectEqualStrings(expected, visible);
    }
}

test "shell markers preserve ordering, decoded commands and optional signed status" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.write("\x1b]133;A\x07");
    try std.testing.expect(!term.hasAlerts());
    term.resetScriptEvents(true);
    for ("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C;cmdline_url=echo%20%E4%B8%AD\x07ok\x1b]133;D;-9\x07\x1b]133;D\x07") |ch| term.write(&.{ch});
    const batch = term.takeAlerts();
    try std.testing.expectEqual(5, batch.shell.count);
    const items = batch.shell.items;
    try std.testing.expectEqual(Terminal.ShellEvents.Kind.promptStart, items[0].kind);
    try std.testing.expectEqual(Terminal.ShellEvents.Kind.inputStart, items[1].kind);
    try std.testing.expectEqual(Terminal.ShellEvents.Kind.commandStart, items[2].kind);
    try std.testing.expectEqualStrings("echo 中", batch.shell.detail(items[2]));
    try std.testing.expectEqual(Terminal.ShellEvents.Kind.commandEnd, items[3].kind);
    try std.testing.expectEqual(@as(?i32, -9), items[3].exit_code);
    try std.testing.expectEqual(null, items[4].exit_code);
    term.write("\x1bc");
    for (0..40) |_| term.write("\x1b]133;A\x07");
    try std.testing.expectEqual(32, term.takeAlerts().shell.count);
    term.write("\x1b]133;D;0\x07");
    term.resetScriptEvents(false);
    try std.testing.expect(!term.hasAlerts());
}

test "secondary and right prompt markers do not end command output" {
    const a = std.testing.allocator;
    var term = try Terminal.init(32, 4);
    defer term.deinit();
    term.resetScriptEvents(true);
    term.write("\x1b]133;C\x07one\x1b]133;P;k=r\x07two\x1b]133;P;k=c\x07three\x1b]133;P;k=s\x07four\x1b]133;D\x07");
    const batch = term.takeAlerts();
    try std.testing.expectEqual(5, batch.shell.count);
    const out = try term.text(a, .command_output);
    defer a.free(out);
    try std.testing.expectEqualStrings("onetwothreefour", out);
}

test "duplicate command end after prompt redraw retains completed output" {
    const a = std.testing.allocator;
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    term.write("\x1b]133;C\x07result\x1b]133;D;0\x07\r\x1b]133;A\x07prompt>\x1b]133;D\x07");
    const out = try term.text(a, .command_output);
    defer a.free(out);
    try std.testing.expectEqualStrings("result", out);
}

test "command output starting at pending wrap excludes preceding cell" {
    const a = std.testing.allocator;
    var term = try Terminal.init(5, 2);
    defer term.deinit();
    term.write("12345\x1b]133;C\x07abcdef\x1b]133;D\x07");
    const out = try term.text(a, .command_output);
    defer a.free(out);
    try std.testing.expectEqualStrings("abcdef", out);
    term.write("\r\n12345\x1b]133;C\x07\x1b]133;D\x07");
    try std.testing.expectError(error.NoCommandOutput, term.text(a, .command_output));
}

test "command boundary at right margin preserves hard breaks and follows reflow" {
    const a = std.testing.allocator;
    var term = try Terminal.init(5, 4);
    defer term.deinit();
    const begin = "12345\x1b]133;C\x07";
    const end = "\x1b]133;D\x07";
    term.write(begin ++ "\r\n" ++ end);
    const blank = try term.text(a, .command_output);
    defer a.free(blank);
    try std.testing.expectEqualStrings("\n", blank);
    term.write(begin ++ "\r\nabc\r\n" ++ end);
    const lines = try term.text(a, .command_output);
    defer a.free(lines);
    try std.testing.expectEqualStrings("\nabc\n", lines);
    term.write(begin ++ "abc");
    try term.resize(12, 4, 9, 18);
    term.write("def" ++ end);
    const wide = try term.text(a, .command_output);
    defer a.free(wide);
    try std.testing.expectEqualStrings("abcdef", wide);
}

test "restoring a saved alternate screen mode switches grids and retires Sixel" {
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    try term.resize(8, 3, 2, 3);
    term.write("main\x1b[?1049s\x1b[?1049h\x1b[H\x1bP7q#2!6~\x1b\\");
    try std.testing.expect(term.output.pixel_count != 0);
    for ("\x1b[?1049r") |byte| term.write(&.{byte});
    try std.testing.expect(!try term.isAlternate());
    try std.testing.expectEqual(0, term.output.pixel_count);
    try std.testing.expectEqual(Terminal.Cell{ .x = 4, .y = 0 }, try term.insertionCell());
}

test "repeated DECSET 1049 preserves the active alternate screen" {
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    try term.resize(8, 3, 2, 3);
    term.write("main\x1b[?1049h\x1b[H\x1bP7q#2!6~\x1b\\\x1b[Halt\x1b[?1049;2004h");
    try std.testing.expect(try term.privateMode(2004));
    const text_alt = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text_alt);
    try std.testing.expect(std.mem.startsWith(u8, text_alt, "alt"));
    try std.testing.expect(term.output.pixel_count != 0);
}

test "screen switches cancel active selections on both grids, repeated entry preserves them" {
    const a = std.testing.allocator;
    const first = Terminal.Cell{ .x = 0, .y = 0 };
    const last = Terminal.Cell{ .x = 2, .y = 0 };
    for ([_][]const u8{ "47", "1047", "1049" }) |id| {
        var term = try Terminal.init(12, 5);
        defer term.deinit();
        var buf: [32]u8 = undefined;
        const enter = try std.fmt.bufPrint(&buf, "\x1b[?{s}h", .{id});
        term.write("main");
        try term.select(first, last);
        for (enter) |byte| term.write(&.{byte});
        try std.testing.expectError(error.NoSelection, term.text(a, .active_selection));
        term.write("\x1b[Halt");
        try term.select(first, last);
        term.write(enter);
        const selected = try term.text(a, .active_selection);
        defer a.free(selected);
        try std.testing.expectEqualStrings("alt", selected);
        term.write("\x1b[?47l");
        try std.testing.expectError(error.NoSelection, term.text(a, .active_selection));
        term.write("\x1b[?47h");
        try std.testing.expectError(error.NoSelection, term.text(a, .active_selection));
    }
}

test "DECRQM reports the active screen through all three switch aliases" {
    var term = try Terminal.init(12, 5);
    defer term.deinit();
    const query = "\x1b[?47$p\x1b[?1047$p\x1b[?1049$p";
    for ([_][]const u8{ "\x1b[?47h", "\x1b[?1047h", "\x1b[?1049h" }) |enter| {
        term.write(enter);
        for (query) |byte| term.write(&.{byte});
        try std.testing.expectEqualStrings("\x1b[?47;1$y\x1b[?1047;1$y\x1b[?1049;1$y", term.takeAlerts().replies());
        term.write("\x1b[?1047l" ++ query);
        try std.testing.expectEqualStrings("\x1b[?47;2$y\x1b[?1047;2$y\x1b[?1049;2$y", term.takeAlerts().replies());
    }
}

test "47 and 1047 carry cursor coordinates both ways without borrowing DECSC" {
    inline for (.{ "47", "1047" }) |id| {
        var term = try Terminal.init(12, 5);
        defer term.deinit();
        term.write("\x1b[2;3H\x1b7\x1b[3;6H\x1b[?" ++ id ++ "h");
        try std.testing.expectEqual(Terminal.Cell{ .x = 5, .y = 2 }, try term.insertionCell());
        term.write("\x1b[4;9H\x1b[?" ++ id ++ "l");
        try std.testing.expectEqual(Terminal.Cell{ .x = 8, .y = 3 }, try term.insertionCell());
        term.write("\x1b8");
        try std.testing.expectEqual(Terminal.Cell{ .x = 2, .y = 1 }, try term.insertionCell());
    }
}

test "alternate switches retire only alternate Sixel images" {
    var term = try Terminal.init(12, 5);
    defer term.deinit();
    try term.resize(12, 5, 2, 3);
    const image = "\x1b[H\x1bP7q#2!6~\x1b\\";
    term.write(image);
    const primary = term.output.pixel_count;
    try std.testing.expect(primary > 0);
    inline for (.{ "47", "1047", "1049" }) |id| {
        term.write("\x1b[?" ++ id ++ "h" ++ image ++ "\x1b[?47h");
        try std.testing.expectEqual(primary * 2, term.output.pixel_count);
        term.write("\x1b[?" ++ id ++ "l");
        try std.testing.expectEqual(primary, term.output.pixel_count);
        try std.testing.expect(term.output.images.items[0].screen == c.GHOSTTY_TERMINAL_SCREEN_PRIMARY);
    }
}

test "47 retires alternate images on exit and 1047 starts clean" {
    var term = try Terminal.init(12, 5);
    defer term.deinit();
    try term.resize(12, 5, 2, 3);
    term.write("main\x1b[?47h\x1b[H\x1b]133;C\x07stale\x1b]133;D\x07\x1bP7q#2!6~\x1b\\\x1b[?47h");
    try std.testing.expect(term.output.pixel_count != 0);
    term.write("\x1b[?47l");
    try std.testing.expectEqual(0, term.output.pixel_count);
    for ("\x1b[?1047h") |byte| term.write(&.{byte});
    try std.testing.expectError(error.NoCommandOutput, term.text(std.testing.allocator, .command_output));
    const content = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, "stale") == null);
    try std.testing.expectEqual(0, term.output.pixel_count);
    term.write("\x1b[Hfresh\x1b[?1047h");
    const fresh = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(fresh);
    try std.testing.expect(std.mem.startsWith(u8, fresh, "fresh"));
    term.write("\x1b[?1047l");
    const main = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(main);
    try std.testing.expect(std.mem.startsWith(u8, main, "main"));
}

test "DEC 47 shares the saved screen with 1047 and 1049 and reenters a clean grid" {
    var term = try Terminal.init(16, 3);
    defer term.deinit();
    for ("\x1b[?47hkept\x1b[?47s\x1b[?47l\x1b[?1047r") |byte| term.write(&.{byte});
    try std.testing.expect(try term.isAlternate());
    term.write("\x1b[Hsecond\x1b[?1049s\x1b[?47l\x1b[?47r\x1b[?1049$p");
    try std.testing.expectEqualStrings("\x1b[?1049;1$y", term.takeAlerts().replies());
    const text = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "second") == null);
    term.write("\x1b[?47l\x1b[?47s\x1b[?1049h\x1b[?1049r");
    try std.testing.expect(!try term.isAlternate());
}

test "XTRESTORE 1048 saves the current cursor in parameter order" {
    var term = try Terminal.init(16, 3);
    defer term.deinit();
    term.write("\x1b[?1048s\x1b[2;5H\x1b[?1048r\x1b[H\x1b8");
    try std.testing.expectEqual(Terminal.Cell{ .x = 4, .y = 1 }, try term.insertionCell());
    term.write("\x1b[?47h\x1b[?47s\x1b[?47l\x1b[3;7H\x1b[?1048;47r\x1b[?47l\x1b[H\x1b8");
    try std.testing.expectEqual(Terminal.Cell{ .x = 6, .y = 2 }, try term.insertionCell());
    term.write("\x1b[1;10H\x1b[?47;1048r");
    try std.testing.expect(try term.isAlternate());
    const alternate = try term.insertionCell();
    term.write("\x1b[2;2H\x1b8");
    try std.testing.expectEqual(alternate, try term.insertionCell());
    term.write("\x1b[?47l\x1b[H\x1b8");
    try std.testing.expectEqual(Terminal.Cell{ .x = 6, .y = 2 }, try term.insertionCell());
}

test "1047 and 1049 share saved screen state and ignore oversized switch lists" {
    var term = try Terminal.init(8, 3);
    defer term.deinit();
    term.write("\x1b[?1047h\x1b[?1047s\x1b[?1047l");
    try std.testing.expect(!try term.isAlternate());
    term.write("\x1b[?1049r");
    try std.testing.expect(try term.isAlternate());
    term.write("\x1b[?1049;");
    for (0..31) |_| term.write("1;");
    term.write("2004l");
    try std.testing.expect(try term.isAlternate());
    term.write("\x1b[?1049l\x1b[?1049s\x1b[?1047h\x1b[?1047r");
    try std.testing.expect(!try term.isAlternate());
}

test "DEC 47 keeps live command output only until leaving the alternate screen" {
    const a = std.testing.allocator;
    var term = try Terminal.init(32, 6);
    defer term.deinit();
    term.write("\x1b[?47h\x1b]133;C\x07alternate\x1b]133;D\x07\x1b[?47h");
    const alt = try term.text(a, .command_output);
    defer a.free(alt);
    try std.testing.expectEqualStrings("alternate", alt);
    term.write("\x1b[?47l");
    try std.testing.expectError(error.NoCommandOutput, term.text(a, .command_output));
    term.write("\x1b[?47h");
    try std.testing.expectError(error.NoCommandOutput, term.text(a, .command_output));
    term.write("\x1b]133;C\x07another\x1b]133;D\x07");
    term.write("\x1b[?104");
    term.write("7l\x1b[?47h");
    try std.testing.expectError(error.NoCommandOutput, term.text(a, .command_output));
}

test "command snapshots and in-progress ranges belong to their screen" {
    const a = std.testing.allocator;
    var term = try Terminal.init(32, 6);
    defer term.deinit();
    const begin = "\x1b]133;C\x07";
    const end = "\x1b]133;D;0\x07";
    term.write(begin ++ "previous" ++ end ++ "\r\n" ++ begin ++ "before");
    term.write("\x1b[?1049h");
    try std.testing.expectError(error.NoCommandOutput, term.text(a, .command_output));
    term.write("\x1b[H" ++ begin ++ "alternate" ++ end);
    const alt = try term.text(a, .command_output);
    defer a.free(alt);
    try std.testing.expectEqualStrings("alternate", alt);
    term.write("\x1b[?1049l");
    const previous = try term.text(a, .command_output);
    defer a.free(previous);
    try std.testing.expectEqualStrings("previous", previous);
    term.write(" after" ++ end);
    const current = try term.text(a, .command_output);
    defer a.free(current);
    try std.testing.expectEqualStrings("before after", current);
    term.write("\x1b[?1049h");
    try std.testing.expectError(error.NoCommandOutput, term.text(a, .command_output));
    term.write(begin ++ "unfinished\x1b[?1049l\x1bc");
    try std.testing.expectError(error.NoCommandOutput, term.text(a, .command_output));
}

test "command output excludes prompt and prior command" {
    var term = try Terminal.init(30, 4);
    defer term.deinit();
    term.write("unmarked\r\n");
    try std.testing.expectError(error.NoCommandOutput, term.text(std.testing.allocator, .command_output));
    term.write("\x1b]133;A\x07> \x1b]133;B\x07first\r\n\x1b]133;C\x07old\r\n\x1b]133;D;0\x07");
    term.write("\x1b]133;A\x07> \x1b]133;B\x07second\r\n\x1b]133;C\x07new\r\nline\r\n\x1b]133;D;0\x07\x1b]133;A\x07> ");
    const out = try term.text(std.testing.allocator, .command_output);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("new\nline\n", out);
    term.write("\x1b]133;B\x07empty\r\n\x1b]133;C\x07\x1b]133;D;0\x07\x1b]133;A\x07> ");
    try std.testing.expectError(error.NoCommandOutput, term.text(std.testing.allocator, .command_output));
}

test "command output preserves hard line endings but not soft wraps" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, []const u8 }{
        .{ "abc\r\n", "abc\n" },
        .{ "abc\r\n\r\n", "abc\n\n" },
        .{ "\r\n", "\n" },
        .{ "12345\r\n", "12345\n" },
        .{ "1234567", "1234567" },
        .{ "1234567\r\n", "1234567\n" },
        .{ "1234567\r\nabc\r\n\r\n\r\n", "1234567\nabc\n\n\n" },
        .{ "1234567\r", "12345" },
    }) |case| {
        var term = try Terminal.init(5, 3);
        defer term.deinit();
        term.write("\x1b]133;A\x07> \x1b]133;B\x07x\r\n\x1b]133;C\x07");
        term.write(case[0]);
        term.write("\x1b]133;D;0\x07");
        const output = try term.text(a, .command_output);
        defer a.free(output);
        try std.testing.expectEqualStrings(case[1], output);
    }
}

test "completed output survives prompt redraw, split markers and scroll" {
    var term = try Terminal.init(12, 3);
    defer term.deinit();
    const a = std.testing.allocator;
    term.write("\x1b]133;A\x07> \x1b]133;B\x07cmd\r\n\x1b]13");
    term.write("3;C\x07one\r\ntwo\r\nthree\r\n末尾\x1b]133;D;0\x1b");
    term.write("\\\r\x1b]133;A\x07overwritten\r\nprompt\r\n> ");
    term.write("\x1b]133;A\x07> ");
    const out = try term.text(a, .command_output);
    defer a.free(out);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n末尾", out);
    term.write("\x1b]133;B\x07cmd\r\n\x1b]133;C\x07next");
    const prior = try term.text(a, .command_output);
    defer a.free(prior);
    try std.testing.expectEqualStrings(out, prior);
    term.write("\x1b]133;A\x07> ");
    const next = try term.text(a, .command_output);
    defer a.free(next);
    try std.testing.expectEqualStrings("next", next);
}

test "output at right margin includes the pending wrap cell" {
    var term = try Terminal.init(5, 3);
    defer term.deinit();
    term.write("\x1b]133;A\x07> \x1b]133;B\x07x\r\n\x1b]133;C\x0712345\x1b]133;D\x07");
    const out = try term.text(std.testing.allocator, .command_output);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("12345", out);
}

test "history limits isolate sessions and preserve the active screen" {
    const a = std.testing.allocator;
    for ([_]u32{ 0, 1000, 5000 }) |limit| {
        var term = try Terminal.init(80, 24);
        defer term.deinit();
        try term.configureHistory(limit);
        try term.resize(80, 3, 10, 20);
        term.write("first\r\n");
        for (0..1001) |_| term.write("row\r\n");
        if (limit != 0) {
            // 1000 history lines plus three visible rows, including the blank cursor row.
            const at_limit = try term.text(a, .scrollback);
            defer a.free(at_limit);
            try std.testing.expect(std.mem.startsWith(u8, at_limit, "first\n"));
            try std.testing.expectEqual(1001, std.mem.count(u8, at_limit, "row"));
        }
        for (1001..4000) |_| term.write("row\r\n");
        term.write("last");
        const all = try term.text(a, .scrollback);
        defer a.free(all);
        try std.testing.expect(std.mem.endsWith(u8, all, "row\nrow\nlast"));
        const count = std.mem.count(u8, all, "row\n");
        switch (limit) {
            0 => try std.testing.expectEqualStrings("row\nrow\nlast", all),
            1000 => {
                // libghostty-vt prunes entire pages, not single lines.
                try std.testing.expect(count > 2 and count <= 1002);
                try std.testing.expect(!std.mem.startsWith(u8, all, "first\n"));
            },
            else => try std.testing.expect(std.mem.startsWith(u8, all, "first\n") and count == 4000),
        }
    }
}

test "scrollback clamps at both ends and keeps selections attached to history" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    const a = std.testing.allocator;
    term.write("one\r\ntwo\r\nthree\r\nfour\r\nfive");
    try term.scroll(.page_up);
    try std.testing.expect(try term.cursor() == null);
    const page = try term.text(a, .visible);
    defer a.free(page);
    try std.testing.expectEqualStrings("two\nthree", page);
    try term.select(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 0 });
    try term.scroll(.{ .lines = -500 });
    const first = try term.text(a, .visible);
    defer a.free(first);
    try std.testing.expectEqualStrings("one\ntwo", first);
    try term.scroll(.page_down);
    try term.scroll(.bottom);
    const last = try term.text(a, .visible);
    defer a.free(last);
    try std.testing.expectEqualStrings("four\nfive", last);
    const selected = try term.text(a, .active_selection);
    defer a.free(selected);
    try std.testing.expectEqualStrings("two", selected);
    try std.testing.expectEqual(Terminal.Cell{ .x = 4, .y = 1 }, (try term.cursor()).?);
}

test "OSC 52 reset discards older writes and queries but accepts the next request" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.clipboardPolicy(.enabled);
    for ([_][]const u8{ "\x1b[!p", "\x1bc" }) |reset| {
        term.write("\x1b]52;cp;YQ==\x07\x1b]52;c;?\x07");
        term.write(reset);
        term.write("\x1b]52;p;Yg==\x07");
        var batch = term.takeClipboard();
        defer batch.clear();
        try std.testing.expectEqual(1, batch.count);
        try std.testing.expectEqualStrings("b", batch.items[0].text.?);
    }
}

test "OSC 52 multiple targets" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    term.clipboardPolicy(.enabled);
    for ([_][]const u8{ "cp", "pc", "sspc", "", "s", "xc" }, "cpscsc") |targets, first| {
        term.write("\x1b]52;");
        term.write(targets);
        term.write(";YQ==\x07\x1b]52;");
        term.write(targets);
        term.write(";?\x07");
        var requests = term.takeClipboard();
        defer requests.clear();
        try std.testing.expectEqual(2, requests.count);
        try std.testing.expectEqualStrings("a", requests.items[0].text.?);
        try std.testing.expect(requests.items[1].text == null);
        for (requests.items[0..2]) |r| {
            try std.testing.expectEqual(first, r.target);
            try std.testing.expect(r.bel);
            try std.testing.expectEqual(targets.len > 1 and targets[0] != 'x', r.alternate != null);
        }
    }
    term.write("\x1b]52;cp;AA==\x07\x1b]52;cp;***\x07\x1b]52;cp;/w==\x07\x1b]52;cp;YQ==\x18");
    try std.testing.expectEqual(0, term.output.clipboard.count);
    term.write("\x1b]52;cp;Y");
    term.clipboardPolicy(.disabled);
    term.clipboardPolicy(.@"copy-enabled");
    term.write("Q==\x07\x1b]52;cp;?\x07");
    try std.testing.expectEqual(0, term.output.clipboard.count);
    term.clipboardPolicy(.@"paste-enabled");
    term.write("\x1b]52;cp;YQ==\x07\x1b]52;cp;?\x1b\\");
    try std.testing.expectEqual(1, term.output.clipboard.count);
    try std.testing.expect(!term.output.clipboard.items[0].bel);
}

test "OSC 52 cannot span a focus or permission change" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    for ([_][]const u8{ "c", "s", "pc", "" }) |target| {
        for ([_][]const u8{ "?", "YQ==" }) |payload| {
            term.clipboardPolicy(.enabled);
            term.write("\x1b]52;");
            term.write(target);
            term.write(";");
            term.write(payload);
            term.clipboardPolicy(.disabled);
            term.clipboardPolicy(.enabled);
            term.write("\x07");
            try std.testing.expectEqual(0, term.output.clipboard.count);
            term.clipboardPolicy(.disabled);
            term.write("\x1b]52;");
            term.write(target);
            term.write(";");
            term.clipboardPolicy(.enabled);
            term.write(payload);
            term.write("\x1b\\\x1b]52;p;?\x07");
            try std.testing.expectEqual(1, term.output.clipboard.count);
            try std.testing.expectEqual(@as(u8, 'p'), term.output.clipboard.items[0].target);
        }
    }
}

test "OSC 52 split writes and queries obey per-terminal permissions" {
    var term = try Terminal.init(40, 4);
    defer term.deinit();
    const write = "\x1b]52;c;5Lit5paH\x07";
    const read = "\x1b]52;p;?\x1b\\";
    term.write(write ++ read);
    try std.testing.expect(!term.hasAlerts());
    term.clipboardPolicy(.@"copy-enabled");
    term.write(write[0..6]);
    term.write(write[6..] ++ read);
    var copies = term.takeClipboard();
    defer copies.clear();
    try std.testing.expectEqual(1, copies.count);
    try std.testing.expectEqualStrings("中文", copies.items[0].text.?);
    term.clipboardPolicy(.@"paste-enabled");
    term.write(write ++ read);
    var queries = term.takeClipboard();
    defer queries.clear();
    try std.testing.expectEqual(1, queries.count);
    try std.testing.expect(queries.items[0].text == null and queries.items[0].target == 'p');
    try std.testing.expect(!queries.items[0].bel);
    term.write("\x1b]52;p;?");
    term.write("\x07" ++ read ++ "\x1b]52;c;?\x07");
    var mixed = term.takeClipboard();
    defer mixed.clear();
    try std.testing.expectEqual(3, mixed.count);
    try std.testing.expect(mixed.items[0].bel and !mixed.items[1].bel and mixed.items[2].bel);
    term.clipboardPolicy(.enabled);
    term.write(write ++ read);
    try std.testing.expectEqual(2, term.output.clipboard.count);
    term.clipboardPolicy(.disabled);
    try std.testing.expect(!term.hasAlerts());
}

test "paste honors DECSET 2004, normalizes Windows lines and strips escape injection" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    var out: [128]u8 = undefined;
    var lines = "中文\r\nb\nc\r".*;
    try std.testing.expectError(error.ConfirmPaste, term.paste(&lines, &out, false));
    try std.testing.expectEqualStrings("中文\rb\rc\r", try term.paste(&lines, &out, true));
    term.write("\x1b[?2004h");
    var payload = "x\r\ny\x1b[201~".*;
    try std.testing.expectEqualStrings("\x1b[200~x\ny[201~\x1b[201~", try term.paste(&payload, &out, false));
    var unicode = "中文🦀\u{80}\u{9b}201~\u{9f}\u{a0}尾".*;
    try std.testing.expectEqualStrings("\x1b[200~中文🦀201~\u{a0}尾\x1b[201~", try term.paste(&unicode, &out, false));
    try std.testing.expectEqualStrings("", try term.paste(&.{}, &out, false));
    var plain = "abc".*;
    try std.testing.expectError(error.PasteEncodingFailed, term.paste(&plain, out[0..1], false));
    term.write("\x1b[?2004l");
    try std.testing.expectEqualStrings("abc", try term.paste(&plain, &out, false));
    var carriage = "run\r".*;
    try std.testing.expectError(error.ConfirmPaste, term.paste(&carriage, &out, false));
    try std.testing.expectEqualStrings("run\r", &carriage);
    var controls = "a\x00\x03\x07\x08\x1b\x1f\x7fb\t中文".*;
    try std.testing.expectEqualStrings("ab\t中文", try term.paste(&controls, &out, true));
    var only = "\x03\x1b".*;
    try std.testing.expectEqualStrings("", try term.paste(&only, &out, true));
}

test "double click and drag use displayed OSC 66 word boundaries" {
    var term = try Terminal.init(24, 3);
    defer term.deinit();
    term.write("a\x1b]66;w=4;中文\x07b\x1b]66;w=2;:\x07c d");
    const a = std.testing.allocator;
    for (0..9) |x| {
        const click = Terminal.Cell{ .x = @intCast(x), .y = 0 };
        try term.selectWords(click, click, &Terminal.word_breaks);
        const word = try term.text(a, .active_selection);
        defer a.free(word);
        try std.testing.expectEqualStrings(if (x < 6) "a中文b" else if (x < 8) ":" else "c", word);
        try term.selectWords(click, click, &Terminal.whitespace);
        const token = try term.text(a, .active_selection);
        defer a.free(token);
        try std.testing.expectEqualStrings("a中文b:c", token);
    }
    const left = Terminal.Cell{ .x = 3, .y = 0 };
    const right = Terminal.Cell{ .x = 8, .y = 0 };
    for ([_]bool{ true, false }) |reverse| {
        try term.selectWords(if (reverse) right else left, if (reverse) left else right, &Terminal.word_breaks);
        const text = try term.text(a, .active_selection);
        defer a.free(text);
        try std.testing.expectEqualStrings("a中文b:c", text);
    }
}

test "word selection respects punctuation and whitespace modes" {
    var term = try Terminal.init(32, 2);
    defer term.deinit();
    term.write("see [dir/name.txt] now");
    const a = std.testing.allocator;
    const click = Terminal.Cell{ .x = 7, .y = 0 };
    try term.selectWords(click, click, &Terminal.word_breaks);
    const word = try term.text(a, .active_selection);
    defer a.free(word);
    try std.testing.expectEqualStrings("dir/name.txt", word);
    try term.selectWords(click, click, &Terminal.whitespace);
    const token = try term.text(a, .active_selection);
    defer a.free(token);
    try std.testing.expectEqualStrings("[dir/name.txt]", token);
}

test "triple click excludes every column of sized quotes across soft wraps" {
    const a = std.testing.allocator;
    var term = try Terminal.init(10, 5);
    defer term.deinit();
    term.write("pre \x1b]66;w=3;\"\x07a中\x1b]66;w=3;文\x07b\x1b]66;w=2;\"\x07 end");
    for ([_]Terminal.Cell{ .{ .x = 9, .y = 0 }, .{ .x = 2, .y = 1 } }) |point| {
        try std.testing.expect(try term.selectRows(point, point, true, &Terminal.word_breaks));
        const selected = try term.text(a, .active_selection);
        defer a.free(selected);
        try std.testing.expectEqualStrings("a中文b", selected);
        var range: c.GhosttySelection = undefined;
        try std.testing.expect(c.ghostty_terminal_get(term.handle, c.GHOSTTY_TERMINAL_DATA_SELECTION, &range) == c.GHOSTTY_SUCCESS);
        try std.testing.expectEqual(7, try term.screenOffset(range.start, 10));
        try std.testing.expectEqual(13, try term.screenOffset(range.end, 10));
    }
    for ([_]Terminal.Cell{ .{ .x = 6, .y = 0 }, .{ .x = 5, .y = 1 } }) |quote| {
        try std.testing.expect(!try term.selectRows(quote, quote, true, &Terminal.word_breaks));
        const line = try term.text(a, .active_selection);
        defer a.free(line);
        try std.testing.expectEqualStrings("pre \"a中文b\" end", line);
    }
}

test "a quote within indivisible OSC 66 text cannot split the selection" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    term.write("p '\x1b]66;w=3;'abc\x07xyz' q");
    const point = Terminal.Cell{ .x = 7, .y = 0 };
    try std.testing.expect(try term.selectRows(point, point, true, &Terminal.word_breaks));
    const selected = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualStrings("'abcxyz", selected);
}

test "triple click uses nested quotes across wraps and falls back to a logical row" {
    var term = try Terminal.init(12, 5);
    defer term.deinit();
    term.write("  \"a '中文' and b\" end\r\nnext 'open");
    const Cell = Terminal.Cell;
    const Case = struct { anchor: Cell, tip: ?Cell = null, quote: bool = true, expected: []const u8 };
    const inner = Cell{ .x = 7, .y = 0 };
    const tail = Cell{ .x = 8, .y = 2 };
    for ([_]Case{
        .{ .anchor = inner, .expected = "中文" },
        .{ .anchor = .{ .x = 2, .y = 1 }, .expected = "a '中文' and b" },
        .{ .anchor = inner, .quote = false, .expected = "  \"a '中文' and b\" end" },
        .{ .anchor = tail, .expected = "next 'open" },
        .{ .anchor = tail, .tip = inner, .expected = "  \"a '中文' and b\" end\nnext 'open" },
        .{ .anchor = inner, .tip = tail, .expected = "中文' and b\" end\nnext 'open" },
    }) |case| {
        _ = try term.selectRows(case.anchor, case.tip orelse case.anchor, case.quote, &Terminal.word_breaks);
        const selected = try term.text(std.testing.allocator, .active_selection);
        defer std.testing.allocator.free(selected);
        try std.testing.expectEqualStrings(case.expected, selected);
    }
}

test "drag anchor survives leaving the viewport and reversing" {
    var term = try Terminal.init(10, 2);
    defer term.deinit();
    term.write("aaa\r\nbbb\r\nccc\r\nddd");
    try std.testing.expect(!term.canScroll(false));
    try term.trackAnchor(.{ .x = 1, .y = 0 });
    defer term.endExtension();
    try term.scroll(.top);
    try std.testing.expect(!term.canScroll(true));
    try term.extendSelection(.{ .x = 1, .y = 0 }, .cell, &Terminal.word_breaks);
    const a = std.testing.allocator;
    const up = try term.text(a, .active_selection);
    defer a.free(up);
    try std.testing.expectEqualStrings("aa\nbbb\ncc", up);
    try term.scroll(.bottom);
    try term.extendSelection(.{ .x = 2, .y = 1 }, .block, &Terminal.word_breaks);
    const down = try term.text(a, .active_selection);
    defer a.free(down);
    try std.testing.expectEqualStrings("cc\ndd", down);
}

test "extension keeps the farther endpoint across direction changes and scrolling" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    const Cell = Terminal.Cell;
    const a = std.testing.allocator;
    const left = Cell{ .x = 4, .y = 0 };
    const right = Cell{ .x = 10, .y = 0 };
    term.write("one two three\r\nfour five");
    try std.testing.expect(try term.beginExtension(right, .cell, false) == null);
    try term.selectWords(left, left, &Terminal.word_breaks);
    const word = (try term.beginExtension(right, .word, false)).?;
    try term.extendSelection(right, word, &Terminal.word_breaks);
    const full = try term.text(a, .active_selection);
    defer a.free(full);
    try std.testing.expectEqualStrings("two three", full);
    const middle = Cell{ .x = 5, .y = 0 };
    const unit = (try term.beginExtension(middle, .word, true)).?;
    try std.testing.expect(unit == .cell);
    try term.extendSelection(middle, unit, &Terminal.word_breaks);
    const shorter = try term.text(a, .active_selection);
    defer a.free(shorter);
    try std.testing.expectEqualStrings("wo three", shorter);
    term.write("\r\nsix");
    try term.extendSelection(.{ .x = 2, .y = 0 }, unit, &Terminal.word_breaks);
    const crossed = try term.text(a, .active_selection);
    defer a.free(crossed);
    try std.testing.expectEqualStrings("e\nfou", crossed);
    term.endExtension();
    try std.testing.expectError(error.SelectionFailed, term.extendSelection(left, unit, &Terminal.word_breaks));
}

test "extension through a wide pivot keeps the whole glyph" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    term.write("ab中文cd");
    try term.select(.{ .x = 1, .y = 0 }, .{ .x = 4, .y = 0 });
    const unit = (try term.beginExtension(.{ .x = 0, .y = 0 }, .cell, false)).?;
    try term.extendSelection(.{ .x = 6, .y = 0 }, unit, &Terminal.word_breaks);
    const selected = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualStrings("文c", selected);
}

test "right drag adjusts the nearest block corner and ignores forced character mode" {
    var term = try Terminal.init(10, 3);
    defer term.deinit();
    term.write("012345\r\nabcdef\r\nABCDEF");
    try term.selectRange(.{ .start = .{ .x = 1, .y = 0 }, .end = .{ .x = 3, .y = 1 }, .rectangle = true });
    const point = Terminal.Cell{ .x = 0, .y = 2 };
    try std.testing.expect(try term.beginExtension(point, .block, true) == null);
    const unit = (try term.beginExtension(point, .cell, false)).?;
    try std.testing.expect(unit == .block);
    try term.extendSelection(point, unit, &Terminal.word_breaks);
    const selected = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualStrings("0123\nabcd\nABCD", selected);
    term.write("\x1bc");
    try std.testing.expectError(error.SelectionFailed, term.extendSelection(point, unit, &Terminal.word_breaks));
}

test "block selection normalizes all corners, preserves wrapped rows and includes wide glyphs" {
    var term = try Terminal.init(6, 4);
    defer term.deinit();
    term.write("abcdefghiJKL\r\n中a文z");
    const a = std.testing.allocator;
    for ([_]u16{ 1, 3 }) |x| {
        for ([_]u16{ 0, 2 }) |y| {
            const range = Terminal.Range{ .start = .{ .x = x, .y = y }, .end = .{ .x = 4 - x, .y = 2 - y }, .rectangle = true };
            try term.selectRange(range);
            const text = try term.text(a, .active_selection);
            defer a.free(text);
            try std.testing.expectEqualStrings("bcd\nhiJ\n中a文", text);
        }
    }
    try std.testing.expectError(error.InvalidCell, term.selectRange(.{ .start = .{ .x = 6, .y = 0 }, .end = .{ .x = 1, .y = 1 }, .rectangle = true }));
    var view = try grid.Grid.init();
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try view.begin(term.handle);
    const cells = try view.finish(arena.allocator());
    var highlighted: usize = 0;
    for (cells) |cell| {
        if (!std.meta.eql(cell.bg, view.selection_bg)) continue;
        try std.testing.expect(if (cell.y == 2) cell.x <= 4 else cell.x >= 1 and cell.x <= 3);
        highlighted += 1;
    }
    try std.testing.expectEqual(11, highlighted);
}

test "whole word dragging spans rows in either direction with wide cells" {
    var term = try Terminal.init(24, 3);
    defer term.deinit();
    term.write("first dir/file\r\n中文　last");
    const breaks = Terminal.whitespace ++ [_]u32{'/'};
    const left = Terminal.Cell{ .x = 6, .y = 0 };
    const right = Terminal.Cell{ .x = 3, .y = 1 };
    for ([_]bool{ true, false }) |reverse| {
        try term.selectWords(if (reverse) right else left, if (reverse) left else right, &breaks);
        const selected = try term.text(std.testing.allocator, .active_selection);
        defer std.testing.allocator.free(selected);
        try std.testing.expectEqualStrings("dir/file\n中文", selected);
    }
    try term.selectWords(left, left, &breaks);
    const part = try term.text(std.testing.allocator, .active_selection);
    defer std.testing.allocator.free(part);
    try std.testing.expectEqualStrings("dir", part);
}

test "tracked selection normalizes reverse drag and both halves of a wide cell" {
    var term = try Terminal.init(10, 2);
    defer term.deinit();
    term.write("a中bc\r\nnext");
    const a = std.testing.allocator;
    try term.select(.{ .x = 3, .y = 0 }, .{ .x = 2, .y = 0 });
    const reverse = try term.text(a, .active_selection);
    defer a.free(reverse);
    try std.testing.expectEqualStrings("中b", reverse);
    try term.select(.{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 });
    const forward = try term.text(a, .active_selection);
    defer a.free(forward);
    try std.testing.expectEqualStrings("a中", forward);
    try std.testing.expectEqual(Terminal.Cell{ .x = 9, .y = 1 }, try term.hitTest(65535, 65535));
    term.clearSelection();
    try std.testing.expectError(error.NoSelection, term.text(a, .active_selection));
}

test "split UTF-8, SGR, carriage return and erase" {
    var term = try Terminal.init(12, 2);
    defer term.deinit();
    for ("old\r\x1b[K\x1b[31m终端\x1b[0m") |byte| term.write(&.{byte});
    const snapshot = try term.text(std.testing.allocator, .scrollback);
    defer std.testing.allocator.free(snapshot);
    try std.testing.expectEqualStrings("终端", snapshot);
    try std.testing.expectEqual(Terminal.Cell{ .x = 4, .y = 0 }, (try term.cursor()).?);
    term.write("\x1b[?25l");
    try std.testing.expect(try term.cursor() == null);
}

test "invalid geometry leaves session intact" {
    try std.testing.expectError(error.InvalidGeometry, Terminal.init(0, 1));
    var term = try Terminal.init(10, 2);
    defer term.deinit();
    term.write("ok");
    try std.testing.expectError(error.InvalidGeometry, term.resize(10, 1, 0xffffffff, 1));
    try term.resize(20, 4, 8, 16);
    const snapshot = try term.text(std.testing.allocator, .scrollback);
    defer std.testing.allocator.free(snapshot);
    try std.testing.expectEqualStrings("ok", snapshot);
}

test "viewport excludes history and selection uses viewport coordinates" {
    const a = std.testing.allocator;
    var term = try Terminal.init(8, 2);
    defer term.deinit();
    term.write("past\r\nfirst\r\nlast");
    const history = try term.text(a, .scrollback);
    defer a.free(history);
    try std.testing.expectEqualStrings("past\nfirst\nlast", history);
    const visible = try term.text(a, .visible);
    defer a.free(visible);
    try std.testing.expectEqualStrings("first\nlast", visible);
    const part = try term.text(a, .{ .selected = .{
        .start = .{ .x = 1, .y = 0 },
        .end = .{ .x = 3, .y = 0 },
    } });
    defer a.free(part);
    try std.testing.expectEqualStrings("irs", part);
    try std.testing.expectError(error.InvalidCell, term.text(a, .{ .selected = .{
        .start = .{ .x = 0, .y = 0 },
        .end = .{ .x = 8, .y = 0 },
    } }));
}

test "XTGETTCAP recognizes foot 1.28.0 capability names" {
    var term = try Terminal.init(80, 24);
    defer term.deinit();
    try term.setTerminfoName("xterm");
    // Union of foot.info names and the aliases in generate-builtin-terminfo.py.
    const inventory =
        "colors setab setaf RGB AX Su Tc XF XT am bce bw ccc hs mir msgr npc xenl cols it lines " ++
        "pairs BD BE Cr Cs E3 Ms PE PS RV Rect Se Setulc Smulx Ss Sync TS XM XR acsc bel blink bold " ++
        "cbt civis clear cnorm cr csr cub1 cub cud1 cud cuf1 cuf cup cuu1 cuu cvvis dch1 dch dim " ++
        "dl1 dl dsl ech ed el1 el fd fe flash fsl home hpa ht hts ich il1 il ind indn initc invis " ++
        "is2 kDC3 kDC4 kDC5 kDC6 kDC7 kDC kDN3 kDN4 kDN5 kDN6 kDN7 kDN kEND3 kEND4 kEND5 kEND6 kEND7 " ++
        "kEND kHOM3 kHOM4 kHOM5 kHOM6 kHOM7 kHOM kIC3 kIC4 kIC5 kIC6 kIC7 kIC kLFT3 kLFT4 kLFT5 " ++
        "kLFT6 kLFT7 kLFT kNXT3 kNXT4 kNXT5 kNXT6 kNXT7 kNXT kPRV3 kPRV4 kPRV5 kPRV6 kPRV7 kPRV " ++
        "kRIT3 kRIT4 kRIT5 kRIT6 kRIT7 kRIT kUP3 kUP4 kUP5 kUP6 kUP7 kUP kbs kcbt kcub1 kcud1 kcuf1 " ++
        "kcuu1 kdch1 kend kf10 kf11 kf12 kf13 kf14 kf15 kf16 kf17 kf18 kf19 kf1 kf20 kf21 kf22 kf23 " ++
        "kf24 kf25 kf26 kf27 kf28 kf29 kf2 kf30 kf31 kf32 kf33 kf34 kf35 kf36 kf37 kf38 kf39 kf3 " ++
        "kf40 kf41 kf42 kf43 kf44 kf45 kf46 kf47 kf48 kf49 kf4 kf50 kf51 kf52 kf53 kf54 kf55 kf56 " ++
        "kf57 kf58 kf59 kf5 kf60 kf61 kf62 kf63 kf6 kf7 kf8 kf9 khome kich1 kind kmous knp kpp kri " ++
        "kxIN kxOUT nel oc op rc rep rev ri rin ritm rmacs rmam rmcup rmir rmkx rmm rmso rmul rmxx " ++
        "rs1 rs2 rv sc setal setrgbb setrgbf sgr0 sgr sitm smacs smam smcup smir smkx smm smso smul " ++
        "smxx tbc tsl u6 u7 u8 u9 vpa xm xr TN name Co query-os-name ";
    var names = std.mem.tokenizeScalar(u8, inventory, ' ');
    var count: usize = 0;
    while (names.next()) |name| {
        var buf: [128]u8 = undefined;
        term.write(try std.fmt.bufPrint(&buf, "\x1bP+q{x}\x1b\\", .{name}));
        const response = term.takeAlerts();
        const prefix = try std.fmt.bufPrint(&buf, "\x1bP1+r{x}", .{name});
        try std.testing.expectStringStartsWith(response.replies(), prefix);
        count += 1;
    }
    try std.testing.expectEqual(276, count);
}

test "XTGETTCAP capability classes" {
    var term = try Terminal.init(20, 8);
    defer term.deinit();
    const request = "\x1bP+q5846;616d;6277;7061697273;ff;7061697273;636c656172;71756572792D6F732D6E616D65\x1b\\";
    const expected = "\x1bP1+r5846\x1b\\\x1bP1+r616d\x1b\\\x1bP1+r6277\x1b\\" ++
        "\x1bP1+r7061697273=3635353336\x1b\\\x1bP0+rff\x1b\\\x1bP1+r7061697273=3635353336\x1b\\" ++
        "\x1bP1+r636c656172=1B5B481B5B324A\x1b\\\x1bP1+r71756572792D6F732D6E616D65=57696E646F7773\x1b\\";
    for (0..request.len + 1) |split| {
        term.write(request[0..split]);
        term.write(request[split..]);
        try std.testing.expectEqualStrings(expected, term.takeAlerts().replies());
    }
}

test "XTGETTCAP returns raw controls, bounds names and preserves session isolation" {
    var one = try Terminal.init(20, 8);
    defer one.deinit();
    var two = try Terminal.init(20, 8);
    defer two.deinit();
    const long: [129]u8 = @splat('x');
    try one.setTerminfoName(long[0..128]);
    try two.setTerminfoName("other");
    try std.testing.expectError(error.InvalidTerminfoName, one.setTerminfoName(&long));
    const query = "\x1bP+q6e616d65;637570;6372;696e64;4d73\x1b\\";
    const tail = "\x1bP1+r637570=1B5B256925703125643B257032256448\x1b\\" ++
        "\x1bP1+r6372=0D\x1b\\\x1bP1+r696e64=0A\x1b\\\x1bP1+r4d73=1B5D35323B25703125733B25703225731B5C\x1b\\";
    one.write(query);
    two.write(query);
    try std.testing.expectEqualStrings("\x1bP1+r6e616d65=" ++ std.fmt.bytesToHex(long[0..128].*, .upper) ++ "\x1b\\" ++ tail, one.takeAlerts().replies());
    try std.testing.expectEqualStrings("\x1bP1+r6e616d65=6F74686572\x1b\\" ++ tail, two.takeAlerts().replies());
}

test "XTGETTCAP returns the session name, colors, RGB support and unknown entries" {
    var term = try Terminal.init(20, 8);
    defer term.deinit();
    try term.setTerminfoName("xterm");
    term.write("\x1bP+q544e\x18\x1bP+qXYZ;1;zz\x1b\\");
    try std.testing.expectEqualStrings("", term.takeAlerts().replies());
    term.write("\x1bP+q54");
    term.configureSixel(false, Terminal.Sixel.defaults, null);
    term.write("4E\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1+r544E=787465726D\x1b\\", term.takeAlerts().replies());
    for ("\x1bP+q544e;6162637879;436f;524742;6b63757531\x1b\\") |byte| term.write(&.{byte});
    try std.testing.expectEqualStrings("\x1bP1+r544e=787465726D\x1b\\\x1bP0+r6162637879\x1b\\\x1bP1+r436f=323536\x1b\\\x1bP1+r524742=38\x1b\\\x1bP1+r6b63757531=1B4F41\x1b\\", term.takeAlerts().replies());
}

test "DECSTR resets input, title and Sixel state while preserving text and colors" {
    var term = try Terminal.init(20, 8);
    defer term.deinit();
    term.write("keep\x1b]2;old\x07\x1b[22;2t\x1b]4;5;#102030\x07\x1bP7q#1~\x1b\\");
    term.write("\x1b[?1;1000;1004;2004h\x1b[?1034;1036;1042;737769l\x1b[>4;2m\x1b[>11u");
    try std.testing.expect(term.output.images.items.len != 0);
    _ = term.takeAlerts();
    for ("\x1b[!p") |byte| term.write(&.{byte});
    term.write("\x1b[?4m\x1b[?u\x1b]4;5;?\x07\x07");
    const alerts = term.takeAlerts();
    try std.testing.expectEqualStrings("\x1b[>4;1m\x1b[?0u\x1b]4;5;rgb:1010/2020/3030\x07", alerts.replies());
    try std.testing.expect(alerts.ring and alerts.ime == true);
    try std.testing.expectEqual(Terminal.MetaMode.escape, term.metaMode());
    for ([_]u16{ 1, 1000, 1004, 2004 }) |id| try std.testing.expect(!try term.privateMode(id));
    try std.testing.expectEqual(0, term.output.title_depth);
    try std.testing.expectEqual(0, term.output.images.items.len);
    const result = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.startsWith(u8, result, "keep"));
}

test "DECSTR preserves a pending wrap and closes the active link" {
    var term = try Terminal.init(4, 3);
    defer term.deinit();
    term.write("\x1b]8;;https://example.org\x07abcd\x1b[!p!");
    const result = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("abcd!", std.mem.trimEnd(u8, result, "\n"));
    const uri = (try term.explicitLinkAt(std.testing.allocator, .{ .x = 3, .y = 0 })) orelse return error.LostLink;
    defer std.testing.allocator.free(uri);
    try std.testing.expectEqualStrings("https://example.org", uri);
    if (try term.explicitLinkAt(std.testing.allocator, .{ .x = 0, .y = 1 })) |unexpected| {
        defer std.testing.allocator.free(unexpected);
        return error.UnexpectedLink;
    }
}

test "DECSTR from alternate screen returns to normal and honors configured graphemes" {
    var term = try Terminal.init(20, 8);
    defer term.deinit();
    try term.graphemeDefault(false);
    term.write("normal\x1b[>3u\x1b[?1049hother\x1b[>7u\x1b[?2027;2033h\x1b[?25l\x1b]22;pointer\x07");
    _ = term.takeAlerts();
    term.write("\x1b[!\x18p");
    try std.testing.expect(try term.isAlternate());
    try std.testing.expectEqual(Terminal.Pointer.hand, term.pointerShape());
    term.write("\x1b[!p\x1b[?u\x1bP$qr\x1b\\");
    try std.testing.expect(!try term.isAlternate());
    try std.testing.expect(!try term.privateMode(2027));
    try std.testing.expect(!try term.privateMode(2033));
    try std.testing.expect(try term.privateMode(25));
    try std.testing.expectEqual(Terminal.Pointer.text, term.pointerShape());
    try std.testing.expectEqualStrings("\x1b[?0u\x1bP1$r1;8r\x1b\\", term.takeAlerts().replies());
    const result = try term.text(std.testing.allocator, .visible);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("normal", std.mem.trimEnd(u8, result, "\n"));
}

test "DECRQSS reports margins, style, cursor and unsupported requests" {
    var term = try Terminal.init(20, 8);
    defer term.deinit();
    term.write("\x1b[2;6r\x1b[1;31m\x1b[5 q\x1bP$qr\x1b\\\x1bP$qm\x1b\\\x1bP$q q\x1b\\\x1bP$qz\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r2;6r\x1b\\\x1bP1$r0;1;31m\x1b\\\x1bP1$r5 q\x1b\\\x1bP0$r\x1b\\", term.takeAlerts().replies());
    for ([_][]const u8{ "\x1bP1$r2;6;7r\x1b\\", "\x1bP1$r0;1\x07m\x1b\\", "\x1bP1$r7 q\x1b\\", "\x1bP1$r0m\x1b\\tail" }) |bad|
        try std.testing.expect(!Terminal.Output.settingReply(bad));
}

test "legacy Return Escape and Backspace retain modifiers and yield to Kitty" {
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [64]u8 = undefined;
    for ([_]struct { u32, Keyboard.Mods, []const u8, []const u8 }{
        .{ 13, .{ .super = true }, "\x1b[27;9;13~", "\x1b[27;9;13~" },
        .{ 13, .{ .alt = true }, "\x1b\r", "\x1b[27;3;13~" },
        .{ 27, .{ .alt = true }, "\x1b\x1b", "\x1b\x1b" },
        .{ 27, .{ .shift = true, .super = true }, "\x1b[27;10;27~", "\x1b[27;10;27~" },
        .{ 8, .{ .ctrl = true }, "\x08", "\x08" },
        .{ 8, .{ .super = true }, "\x7f", "\x1b[27;9;127~" },
        .{ 8, .{ .ctrl = true, .alt = true }, "\x1b\x08", "\x1b[27;7;8~" },
    }) |case| {
        term.write("\x1b[>4;1m");
        try std.testing.expectEqualStrings(case[2], (try keyboard.encode(term, case[0], case[1], .press, &buf)).?);
        term.write("\x1b[>4;2m");
        try std.testing.expectEqualStrings(case[3], (try keyboard.encode(term, case[0], case[1], .repeat, &buf)).?);
        try std.testing.expectEqualStrings("", (try keyboard.encode(term, case[0], case[1], .release, &buf)).?);
    }
    term.write("\x1b[>1u");
    try std.testing.expectEqualStrings("\x1b[9;9u", (try keyboard.encode(term, 9, .{ .super = true }, .press, &buf)).?);
}

test "modified Tab distinguishes backtab, Control and Super at both modifyOtherKeys levels" {
    var term = try Terminal.init(20, 4);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    var buf: [64]u8 = undefined;
    for (0..2) |level| {
        if (level == 1) term.write("\x1b[>4;2m");
        for (0..16) |bits| {
            const mods = Keyboard.Mods{ .shift = bits & 1 != 0, .alt = bits & 2 != 0, .ctrl = bits & 4 != 0, .super = bits & 8 != 0 };
            var expected: [32]u8 = undefined;
            const seq = if (bits == 0) "\t" else if (level == 0 and bits == 1) "\x1b[Z" else if (level == 0 and bits == 2) "\x1b\t" else try std.fmt.bufPrint(&expected, "\x1b[27;{d};9~", .{bits + 1});
            try std.testing.expectEqualStrings(seq, (try keyboard.encode(term, 9, mods, .press, &buf)).?);
        }
    }
}

test "XTMODKEYS keeps modifyOtherKeys independent of other keyboard resources" {
    var term = try Terminal.init(20, 2);
    defer term.deinit();
    for ([_][]const u8{ "0", "00", "1", "2", "0;0", "65540;1", "9999999999999;0" }) |resource| {
        term.write("\x1b[>4;2m\x1b[>");
        for (resource) |ch| term.write(&.{ch});
        term.write("m\x1b[?4m");
        try std.testing.expectEqualStrings("\x1b[>4;2m", term.takeAlerts().replies());
        try std.testing.expect(Keyboard.encodePrintable(term, .{ .ctrl = true }));
    }
    for ([_][]const u8{ "m", "4m", "4n", "4;1m" }) |reset| {
        term.write("\x1b[>4;2m\x1b[>");
        term.write(reset);
        try std.testing.expect(!Keyboard.encodePrintable(term, .{ .ctrl = true }));
    }
}

test "modifyOtherKeys level two encodes modified printable keys and yields to Kitty" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    var kb = try Keyboard.init();
    defer kb.deinit();
    const a = Keyboard.printable('A').?;
    var buf: [128]u8 = undefined;
    for ("\x1b[>4;2m") |ch| term.write(&.{ch});
    try std.testing.expect(Keyboard.encodePrintable(term, .{ .ctrl = true }));
    try std.testing.expect(!Keyboard.encodePrintable(term, .{}));
    try std.testing.expectEqualStrings("\x1b[27;5;97~", try kb.encodeText(term, a, .{ .ctrl = true }, .press, 'a', "a", &buf));
    try std.testing.expectEqualStrings("\x1b[27;2;65~", try kb.encodeText(term, a, .{ .shift = true }, .press, 'a', "A", &buf));
    try std.testing.expectEqualStrings("!", try kb.encodeText(term, Keyboard.printable('1').?, .{ .shift = true }, .press, '1', "!", &buf));
    try std.testing.expectEqualStrings("Ö", try kb.encodeText(term, a, .{ .shift = true }, .repeat, 'ö', "Ö", &buf));
    try std.testing.expectEqualStrings("\x1b[27;4;33~", try kb.encodeText(term, Keyboard.printable('1').?, .{ .shift = true, .alt = true }, .press, '1', "!", &buf));
    try std.testing.expectEqualStrings("\x1b[27;9;97~", try kb.encodeText(term, a, .{ .super = true }, .press, 'a', "a", &buf));
    try std.testing.expectEqualStrings("\x1b[27;5;128578~", try kb.encodeText(term, a, .{ .ctrl = true }, .press, '🙂', "🙂", &buf));
    try std.testing.expectError(error.KeyEncodingFailed, kb.encodeText(term, a, .{ .ctrl = true }, .press, 'a', "a", buf[0..1]));
    for ([_][]const u8{ "", "aa", "abcde", "\xff", "\xc3" }) |bad|
        try std.testing.expectError(error.KeyEncodingFailed, kb.encodeText(term, a, .{ .ctrl = true }, .press, 'a', bad, &buf));
    term.write("\x1b[>3u");
    try std.testing.expectEqualStrings("\x1b[97;5u", try kb.encodeText(term, a, .{ .ctrl = true }, .press, 'a', "a", &buf));
    term.write("\x1b[<u\x1b[>4n");
    try std.testing.expect(!Keyboard.encodePrintable(term, .{ .ctrl = true }));
    term.write("\x1b[>4;2m\x1bc\x1b[?4m");
    try std.testing.expectEqualStrings("\x1b[>4;1m", term.takeAlerts().replies());
}

test "Meta mode precedence, combined parameters, save and reset are session local" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    var other = try Terminal.init(20, 3);
    defer other.deinit();
    try std.testing.expectEqual(Terminal.MetaMode.escape, term.metaMode());
    for ("\x1b[?1036l\x1b[?1034;1036s") |ch| term.write(&.{ch});
    try std.testing.expectEqual(Terminal.MetaMode.high_bit, term.metaMode());
    term.write("\x1b[?1034;1036l\x1b[?1034$p\x1b[?1036$p");
    try std.testing.expectEqual(Terminal.MetaMode.plain, term.metaMode());
    try std.testing.expectEqualStrings("\x1b[?1034;2$y\x1b[?1036;2$y", term.takeAlerts().replies());
    term.write("\x1b[?1036;1034r\x1b[?1034$p\x1b[?1036$p");
    try std.testing.expectEqualStrings("\x1b[?1034;1$y\x1b[?1036;2$y", term.takeAlerts().replies());
    try std.testing.expectEqual(Terminal.MetaMode.high_bit, term.metaMode());
    try std.testing.expectEqual(Terminal.MetaMode.escape, other.metaMode());
    term.write("\x1b[?1034l\x1bc\x1b[?1034$p\x1b[?1036$p");
    try std.testing.expectEqualStrings("\x1b[?1034;1$y\x1b[?1036;1$y", term.takeAlerts().replies());
}

test "keyboard protocol query replies" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    term.write("\x1b[?u\x1b[>11u\x1b[?u\x1b[<u\x1b[?u\x1b[?0m\x1b[?1m\x1b[?2m\x1b[?4m\x1b[>4;2m\x1b[?4m\x1b[>4n\x1b[?4m\x1b[>q");
    try std.testing.expectEqualStrings("\x1b[?0u\x1b[?11u\x1b[?0u\x1b[>0;0m\x1b[>1;1m\x1b[>2;1m\x1b[>4;1m\x1b[>4;2m\x1b[>4;1m\x1bP>|" ++ Terminal.Output.identity ++ "\x1b\\", term.takeAlerts().replies());
}

test "legacy synchronized output interoperates with mode 2026" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    term.write("\x1bP=1s\x1b\\");
    try std.testing.expect(term.output.render_deadline != null);
    term.write("\x1bP=2s\x1b\\");
    try std.testing.expect(term.output.render_deadline == null);
    term.configureSixel(false, Terminal.Sixel.defaults, null);
    term.write("\x1bP=1s\x18\x1bP=1sX\x1b\\\x1bP=3s\x1b\\");
    try std.testing.expect(term.output.render_deadline == null);
    for ("\x1bP=1s\x1b\\") |byte| term.write(&.{byte});
    try std.testing.expect(try term.privateMode(2026));
    term.write("\x1b[?2026l");
    try std.testing.expect(term.output.render_deadline == null);
    term.write("\x1b[?2026h\x1bP=2s\x1b\\");
    try std.testing.expect(!try term.privateMode(2026));
    term.write("\x1bP=1s\x1b\\");
    try std.testing.expectEqual(0, try term.renderDelay(term.output.render_deadline.?));
    try std.testing.expect(!try term.privateMode(2026));
}

test "synchronized output ends on reset, resize, explicit release or timeout" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    for ([_][]const u8{ "\x1b[?2026l", "\x1bc" }) |release| {
        term.write("\x1b[?20");
        term.write("26htext");
        const deadline = term.output.render_deadline.?;
        try std.testing.expectEqual(1, try term.renderDelay(deadline - 1));
        term.write(release);
        try std.testing.expectEqual(null, term.output.render_deadline);
    }
    term.write("\x1b[?2026h");
    try term.resize(21, 3, 8, 16);
    try std.testing.expectEqual(null, term.output.render_deadline);
    term.write("\x1b[?2026h");
    try std.testing.expectEqual(0, try term.renderDelay(term.output.render_deadline.?));
    try std.testing.expect(!try term.privateMode(2026));
    term.write("\x1b[?2026h");
    try std.testing.expect(term.output.render_deadline != null);
}

test "window reports distinguish client grid and monitor across splits, moves and RIS" {
    var term = try Terminal.init(40, 10);
    defer term.deinit();
    try term.resize(40, 10, 9, 17);
    term.setWindowPixels(.{ .width = 388, .height = 201 }, .{ .width = 1920, .height = 1080 });
    term.visibility(true);
    const queries = "\x1b[11t\x1b[13t\x1b[13;2t\x1b[14t\x1b[14;2t\x1b[15t\x1b[16t\x1b[18t\x1b[19t";
    const expected = "\x1b[1t\x1b[3;0;0t\x1b[3;0;0t\x1b[4;170;360t\x1b[4;201;388t\x1b[5;1080;1920t\x1b[6;17;9t\x1b[8;10;40t\x1b[9;63;213t";
    term.write(queries);
    try std.testing.expectEqualStrings(expected, term.takeAlerts().replies());
    for (queries) |b| term.write(&.{b});
    try std.testing.expectEqualStrings(expected, term.takeAlerts().replies());
    term.visibility(false);
    term.setMonitorPixels(null);
    term.write("\x1b[15t\x1b[18t\x1b[19t\x1b[14;2t");
    try std.testing.expectEqualStrings("\x1b[5;0;0t\x1b[8;10;40t\x1b[9;0;0t\x1b[4;201;388t", term.takeAlerts().replies());
    term.setMonitorPixels(.{ .width = 1440, .height = 900 });
    term.write("\x1bc\x1b[11t\x1b[14;2t\x1b[15t\x1b[19t");
    try std.testing.expectEqualStrings("\x1b[2t\x1b[4;201;388t\x1b[5;900;1440t\x1b[9;52;160t", term.takeAlerts().replies());
    term.write("\x1b[14;1t\x1b[13;9t\x1b[15\x18t\x1b[21t");
    try std.testing.expect(!term.hasAlerts());
}

test "alternate scroll configuration sets the initial and reset mode without locking it" {
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    inline for (.{ false, true }) |enabled| {
        try term.alternateScrollDefault(enabled);
        try std.testing.expectEqual(enabled, try term.privateMode(1007));
        term.write(if (enabled) "\x1b[?1007l" else "\x1b[?1007h");
        try std.testing.expectEqual(!enabled, try term.privateMode(1007));
        term.write("\x1bc");
        try std.testing.expectEqual(enabled, try term.privateMode(1007));
    }
}

test "alternate scrolling obeys mode 1007 and application cursor keys" {
    const a = std.testing.allocator;
    var term = try Terminal.init(20, 3);
    defer term.deinit();
    var keyboard = try Keyboard.init();
    defer keyboard.deinit();
    term.write("\x1b[?1007h");
    try std.testing.expect(try keyboard.alternateScroll(term, a, 3) == null);
    term.write("\x1b[?1049h\x1b[?1007h");
    const down = (try keyboard.alternateScroll(term, a, 2)).?;
    defer a.free(down);
    try std.testing.expectEqualStrings("\x1b[B\x1b[B", down);
    term.write("\x1b[?1h");
    const up = (try keyboard.alternateScroll(term, a, -1)).?;
    defer a.free(up);
    try std.testing.expectEqualStrings("\x1bOA", up);
    term.write("\x1b[?1007l");
    try std.testing.expectEqual(0, (try keyboard.alternateScroll(term, a, 1)).?.len);
    term.write("\x1b[?1049l");
    try std.testing.expect(try keyboard.alternateScroll(term, a, 1) == null);
}

test "alternate screen and independent sessions preserve primary text" {
    const a = std.testing.allocator;
    var terminal = try Terminal.init(8, 2);
    defer terminal.deinit();
    var pipe = try Terminal.init(8, 2);
    defer pipe.deinit();
    terminal.write("primary\x1b[?1049h\x1b[Htui");
    pipe.write("separate");
    const alt = try terminal.text(a, .visible);
    defer a.free(alt);
    terminal.write("\x1b[?1049l");
    const primary = try terminal.text(a, .visible);
    defer a.free(primary);
    const other = try pipe.text(a, .visible);
    defer a.free(other);
    try std.testing.expectEqualStrings("tui", alt);
    try std.testing.expectEqualStrings("primary", primary);
    try std.testing.expectEqualStrings("separate", other);
}
