const std = @import("std");
const Terminal = @import("vt").Terminal;

pub fn main(init: std.process.Init) !void {
    var terminal = try Terminal.init(80, 24);
    defer terminal.deinit();
    var args = try std.process.Args.Iterator.Windows.init(init.arena.allocator(), init.minimal.args.vector);
    _ = args.next();
    if (args.next()) |arg| {
        if (!std.mem.eql(u8, arg, "--bench-search")) return error.Usage;
        try terminal.configureHistory(12000);
        for (0..10000) |i| terminal.write(if (i % 10 == 0) "Target: CAFÉ 中文\r\n" else "target: café 中文\r\n");
        var search = try Terminal.Search.init(terminal);
        defer search.deinit();
        for ([_][]const u8{ "Target", "café", "X" }, [_]usize{ 1000, 10000, 160000 }) |query, expected| {
            if (query[0] == 'X') {
                terminal.write("\x1bc\x1b[3J");
                for (0..10000) |_| terminal.write("XXXXXXXXXXXXXXXX\r\n");
            }
            const start = std.Io.Clock.awake.now(init.io);
            try search.update(query);
            const found = std.Io.Clock.awake.now(init.io);
            for (0..5) |_| try search.move(true);
            const end = std.Io.Clock.awake.now(init.io);
            if (search.total != expected or search.position != 6) return error.SearchMismatch;
            std.debug.print("{s}: {d} hits, first {d} us, five moves {d} us\n", .{ query, search.total, start.durationTo(found).toMicroseconds(), found.durationTo(end).toMicroseconds() });
        }
        return;
    }
    var buffer: [16384]u8 = undefined;
    while (true) {
        const n = std.Io.File.stdin().readStreaming(init.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        terminal.write(buffer[0..n]);
    }
    const snapshot = try terminal.text(init.gpa, .scrollback);
    defer init.gpa.free(snapshot);
    try std.Io.File.stdout().writeStreamingAll(init.io, snapshot);
}
