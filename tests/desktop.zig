const std = @import("std");
const c = @import("sdk");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

// The special z-order handles are unaligned integer sentinels.
extern "user32" fn SetWindowPos(c.HWND, isize, i32, i32, i32, i32, u32) c.BOOL;
const topmost = -1;
const not_topmost = -2;

pub fn client(io: std.Io) !void {
    const output = c.GetStdHandle(c.STD_OUTPUT_HANDLE);
    if (c.SetConsoleMode(output, c.ENABLE_PROCESSED_OUTPUT | c.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return error.ConsoleMode;
    var previous = c.COORD{};
    for (0..600) |_| {
        var info: c.CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (c.GetConsoleScreenBufferInfo(output, &info) == 0) return error.ConsoleSize;
        if (!std.meta.eql(previous, info.dwSize)) {
            previous = info.dwSize;
            var buf: [64]u8 = undefined;
            try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buf, "\x1b[?25l\x1b]2;desktop-{d}x{d}\x07", .{ previous.X, previous.Y }));
        }
        c.Sleep(25);
    }
}

fn waitWindow(pid: u32, cols: i32, rows: i32) !c.HWND {
    var buf: [64]u8 = undefined;
    var title: [64]u16 = undefined;
    const n = try std.unicode.utf8ToUtf16Le(&title, try std.fmt.bufPrint(&buf, "desktop-{d}x{d}", .{ cols, rows }));
    title[n] = 0;
    for (0..200) |_| {
        var prev: c.HWND = null;
        while (c.FindWindowExW(null, prev, wide("Termole.Zig"), &title)) |h| {
            prev = h;
            var owner: u32 = 0;
            if (c.GetWindowThreadProcessId(h, &owner) != 0 and owner == pid and c.IsWindowVisible(h) != 0) return h;
        }
        c.Sleep(25);
    }
    return error.DesktopGridTimeout;
}

fn button(flags: u32) !void {
    var event = c.INPUT{ .type = c.INPUT_MOUSE };
    event.unnamed_0.mi.dwFlags = flags;
    if (c.SendInput(1, &event, @sizeOf(c.INPUT)) != 1) return error.MouseInput;
}

fn absoluteMove(x: i32, y: i32) !c.INPUT {
    const left = c.GetSystemMetrics(c.SM_XVIRTUALSCREEN);
    const top = c.GetSystemMetrics(c.SM_YVIRTUALSCREEN);
    const width = c.GetSystemMetrics(c.SM_CXVIRTUALSCREEN);
    const height = c.GetSystemMetrics(c.SM_CYVIRTUALSCREEN);
    if (x < left or y < top or x >= left + width or y >= top + height) return error.PointerOutsideDesktop;
    var event = c.INPUT{ .type = c.INPUT_MOUSE };
    const move = &event.unnamed_0.mi;
    move.dwFlags = c.MOUSEEVENTF_MOVE | c.MOUSEEVENTF_ABSOLUTE | c.MOUSEEVENTF_VIRTUALDESK | c.MOUSEEVENTF_MOVE_NOCOALESCE;
    move.dx = @intCast(@divFloor(@as(i64, x - left) * 65536 + 32768, width));
    move.dy = @intCast(@divFloor(@as(i64, y - top) * 65536 + 32768, height));
    return event;
}

fn movePointer(x: i32, y: i32) !void {
    try @import("desktop_state").requireVisible();
    var event = try absoluteMove(x, y);
    if (c.SendInput(1, &event, @sizeOf(c.INPUT)) != 1) {
        std.debug.print("pointer move rejected (Win32 {d})\n", .{c.GetLastError()});
        return error.MouseInput;
    }
    for (0..50) |_| {
        var p: c.POINT = undefined;
        if (c.GetCursorPos(&p) == 0) return error.CursorMove;
        if (p.x == x and p.y == y) return;
        c.Sleep(5);
    }
    return error.PointerMoved;
}

fn expectPointer(hwnd: c.HWND, point: c.POINT, visible: bool) !void {
    for (0..100) |_| {
        var info = c.CURSORINFO{ .cbSize = @sizeOf(c.CURSORINFO) };
        if (c.GetCursorInfo(&info) == 0) return error.CursorInfo;
        if (!std.meta.eql(point, info.ptScreenPos) or c.WindowFromPoint(point) != hwnd) return error.PointerMoved;
        if ((info.flags & c.CURSOR_SHOWING != 0) == visible) return;
        c.Sleep(10);
    }
    return error.PointerVisibility;
}

fn checkTypingPointer(hwnd: c.HWND) !void {
    if (c.GetForegroundWindow() != hwnd) return error.PointerFocus;
    var point = c.POINT{ .x = 120, .y = 100 };
    if (c.ClientToScreen(hwnd, &point) == 0) return error.Geometry;
    try movePointer(point.x, point.y);
    try expectPointer(hwnd, point, true);
    for (0..2) |i| {
        if (c.PostMessageW(hwnd, c.WM_CHAR, 'a', 1) == 0) return error.TypingPost;
        try expectPointer(hwnd, point, false);
        if (i == 0) {
            point.x += 10;
            try movePointer(point.x, point.y);
        } else if (c.PostMessageW(hwnd, c.WM_MOUSEWHEEL, 120 << 16, 0) == 0) return error.WheelPost;
        try expectPointer(hwnd, point, true);
    }
}

fn checkPointer(hwnd: c.HWND, pid: u32) !void {
    var old: c.POINT = undefined;
    if (c.GetCursorPos(&old) == 0) return error.CursorMove;
    var moved = false;
    errdefer if (moved) {
        movePointer(old.x, old.y) catch |err| std.debug.print("pointer restore: {s}\n", .{@errorName(err)});
    };
    try drag(hwnd, pid, &moved);
    try checkTypingPointer(hwnd);
    try movePointer(old.x, old.y);
}

fn drag(hwnd: c.HWND, pid: u32, moved: *bool) !void {
    var rect: c.RECT = undefined;
    var client_rect: c.RECT = undefined;
    if (c.GetWindowRect(hwnd, &rect) == 0 or c.GetClientRect(hwnd, &client_rect) == 0) return error.Geometry;
    if (c.GetAsyncKeyState(c.VK_LBUTTON) < 0 or c.GetAsyncKeyState(c.VK_RBUTTON) < 0 or c.GetSystemMetrics(c.SM_SWAPBUTTON) != 0) return error.MouseBusy;
    // The rounded corner and invisible resize margin vary with DWM and DPI.
    const corner = for (1..24) |inset| {
        const d: i32 = @intCast(inset);
        const point = c.POINT{ .x = rect.right - d, .y = rect.bottom - d };
        if (c.WindowFromPoint(point) == hwnd and c.SendMessageW(hwnd, c.WM_NCHITTEST, 0, (@as(isize, point.y) << 16) | point.x) == c.HTBOTTOMRIGHT) break point;
    } else return error.NoResizeBorder;
    const x = corner.x;
    const y = corner.y;
    if (x + 128 >= c.GetSystemMetrics(c.SM_CXSCREEN) or y + 96 >= c.GetSystemMetrics(c.SM_CYSCREEN)) return error.SmallDesktop;
    moved.* = true;
    try movePointer(x, y);
    var p: c.POINT = undefined;
    if (c.GetCursorPos(&p) == 0) return error.CursorMove;
    if (p.x != x or p.y != y) {
        std.debug.print("cursor expected {d},{d} got {d},{d}\n", .{ x, y, p.x, p.y });
        return error.PointerMoved;
    }
    if (c.WindowFromPoint(p) != hwnd or c.GetAsyncKeyState(c.VK_LBUTTON) < 0 or
        c.SendMessageW(hwnd, c.WM_NCHITTEST, 0, (@as(isize, y) << 16) | x) != c.HTBOTTOMRIGHT) return error.BorderHit;
    // Queue the whole gesture together so unrelated motion cannot be
    // interleaved between the last move and release.
    var events: [10]c.INPUT = @splat(.{ .type = c.INPUT_MOUSE });
    events[0].unnamed_0.mi.dwFlags = c.MOUSEEVENTF_LEFTDOWN;
    for (events[1..9], 1..) |*event, i| {
        const delta: i32 = @intCast(i);
        event.* = try absoluteMove(x + delta * 16, y + delta * 12);
    }
    events[9].unnamed_0.mi.dwFlags = c.MOUSEEVENTF_LEFTUP;
    const sent = c.SendInput(events.len, &events, @sizeOf(c.INPUT));
    if (sent != events.len) {
        if (sent != 0) try button(c.MOUSEEVENTF_LEFTUP);
        return error.MouseInput;
    }
    c.Sleep(200);
    var after: c.RECT = undefined;
    if (c.GetClientRect(hwnd, &after) == 0) return error.Geometry;
    if (client_rect.right < 48 or client_rect.bottom < 14 or @mod(client_rect.right, 48) != 0 or @mod(client_rect.bottom, 14) != 0) return error.InitialGrid;
    const w = @divExact(client_rect.right, 48);
    const h = @divExact(client_rect.bottom, 14);
    const cols = 48 + @divFloor(128 + @divFloor(w, 2), w);
    const rows = 14 + @divFloor(96 + @divFloor(h, 2), h);
    std.debug.print("drag {d}x{d} -> {d}x{d} px, cell {d}x{d}, expected {d}x{d}\n", .{ client_rect.right, client_rect.bottom, after.right, after.bottom, w, h, cols, rows });
    if (after.right != cols * w or after.bottom != rows * h) return error.SnapMismatch;
    if (try waitWindow(pid, cols, rows) != hwnd) return error.WindowChanged;
}

fn sample(hwnd: c.HWND, bg: c.HWND) ![2]i32 {
    var p = c.POINT{ .x = 20, .y = 40 };
    if (c.ClientToScreen(hwnd, &p) == 0) return error.Geometry;
    var origin = p;
    if (c.ScreenToClient(bg, &origin) == 0) return error.Geometry;
    const dc = c.GetDC(bg) orelse return error.Background;
    defer _ = c.ReleaseDC(bg, dc);
    if (c.PatBlt(dc, 0, 0, 800, 600, c.BLACKNESS) == 0) return error.Background;
    for (0..20) |i| {
        if (c.PatBlt(dc, origin.x + @as(i32, @intCast(i)) * 8, origin.y, 4, 40, c.WHITENESS) == 0) return error.Background;
    }
    if (c.PatBlt(dc, origin.x, origin.y + 40, 80, 100, c.WHITENESS) == 0) return error.Background;
    _ = c.GdiFlush();
    c.Sleep(500);
    if (c.DwmFlush() < 0) return error.Dwm;
    if (c.WindowFromPoint(p) != hwnd or c.WindowFromPoint(.{ .x = p.x + 159, .y = p.y + 139 }) != hwnd) return error.Occluded;
    const screen = c.GetDC(null) orelse return error.Screen;
    defer _ = c.ReleaseDC(null, screen);
    const copy = c.CreateCompatibleDC(screen) orelse return error.Screen;
    defer _ = c.DeleteDC(copy);
    const bitmap = c.CreateCompatibleBitmap(screen, 160, 140) orelse return error.Screen;
    defer _ = c.DeleteObject(bitmap);
    const saved = c.SelectObject(copy, bitmap);
    defer _ = c.SelectObject(copy, saved);
    if (c.BitBlt(copy, 0, 0, 160, 140, screen, p.x, p.y, c.SRCCOPY) == 0) return error.Screen;
    var result: [2]i32 = .{ 0, 0 };
    for (0..16) |i| {
        const x: i32 = @intCast(i);
        for ([_]i32{ 20, 90 }, [_]i32{ 10 + x * 8, 32 + x }, [_]i32{ 14 + x * 8, 112 + x }, 0..) |y, white, black, j| {
            const a = c.GetPixel(copy, white, y);
            const b = c.GetPixel(copy, black, y);
            if (a == c.CLR_INVALID or b == c.CLR_INVALID) return error.Screen;
            result[j] += @as(i32, @intCast(a & 255)) - @as(i32, @intCast(b & 255));
        }
    }
    for (&result) |*v| v.* = @divTrunc(v.*, 16);
    return result;
}

fn cpuTime(process: c.HANDLE) !u64 {
    var created: c.FILETIME = undefined;
    var exited: c.FILETIME = undefined;
    var kernel: c.FILETIME = undefined;
    var user: c.FILETIME = undefined;
    if (c.GetProcessTimes(process, &created, &exited, &kernel, &user) == 0) return error.ProcessTimes;
    const k = (@as(u64, kernel.dwHighDateTime) << 32) | kernel.dwLowDateTime;
    const u = (@as(u64, user.dwHighDateTime) << 32) | user.dwLowDateTime;
    return k + u;
}

pub fn run(io: std.Io, self: []const u8, exe: []const u8) !void {
    const previous = c.SetThreadDpiAwarenessContext(c.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.Dpi;
    defer _ = c.SetThreadDpiAwarenessContext(previous);
    const bg = c.CreateWindowExW(c.WS_EX_TOOLWINDOW, wide("STATIC"), wide("Termole contrast target"), c.WS_POPUP, 40, 40, 800, 600, null, null, c.GetModuleHandleW(null), null) orelse return error.Background;
    defer _ = c.DestroyWindow(bg);
    _ = c.ShowWindow(bg, c.SW_SHOWNOACTIVATE);
    _ = c.UpdateWindow(bg);
    var enabled: u32 = 1;
    var len: u32 = @sizeOf(u32);
    var user: c.HKEY = null;
    if (c.RegOpenCurrentUser(c.KEY_QUERY_VALUE | c.KEY_ENUMERATE_SUB_KEYS, &user) != c.ERROR_SUCCESS) return error.TransparencySetting;
    defer _ = c.RegCloseKey(user);
    const status = c.RegGetValueW(user, wide("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"), wide("EnableTransparency"), c.RRF_RT_REG_DWORD, null, &enabled, &len);
    if (status != c.ERROR_SUCCESS and status != c.ERROR_FILE_NOT_FOUND) return error.TransparencySetting;
    const Case = enum { alpha, blur, solid };
    for ([_]Case{ .alpha, .blur, .solid }) |case| {
        var msg: c.MSG = undefined;
        while (c.PeekMessageW(&msg, bg, 0, 0, c.PM_REMOVE) != 0) _ = c.DispatchMessageW(&msg);
        const alpha = if (case == .solid) "colors.alpha=1.0" else "colors.alpha=0.5";
        const blur = if (case == .alpha) "colors.blur=false" else "colors.blur=true";
        var child = try std.process.spawn(io, .{ .argv = &.{ exe, "-W", "48x14", "-o", "pad=0x0", "-o", "colors.background=000000", "-o", alpha, "-o", blur, "-o", "mouse.hide-when-typing=true", "--", self, "--desktop-client" } });
        defer child.kill(io);
        const pid = c.GetProcessId(child.id.?);
        const hwnd = try waitWindow(pid, 48, 14);
        defer {
            _ = c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0);
            _ = c.WaitForSingleObject(child.id.?, 2000);
        }
        // Keep the two test windows adjacent even when the test runner
        // cannot take foreground activation from another application.
        if (SetWindowPos(hwnd, topmost, 80, 80, 0, 0, c.SWP_NOSIZE) == 0) return error.Geometry;
        if (c.SetWindowPos(bg, hwnd, 0, 0, 0, 0, c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOACTIVATE) == 0) return error.Background;
        _ = c.SetForegroundWindow(hwnd);
        c.Sleep(300);
        var backdrop: u32 = 0;
        const contrast = try sample(hwnd, bg);
        if (c.DwmGetWindowAttribute(hwnd, c.DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, @sizeOf(u32)) < 0) return error.Backdrop;
        std.debug.print("{s} effects={d} backdrop={d} fine={d} broad={d}\n", .{ @tagName(case), enabled, backdrop, contrast[0], contrast[1] });
        const acrylic = case == .blur and enabled != 0;
        if (backdrop != @as(u32, if (acrylic) c.DWMSBT_TRANSIENTWINDOW else c.DWMSBT_NONE)) return error.WrongBackdrop;
        // A solid fallback also erases fine stripes. Wide areas must still
        // be distinguishable through Acrylic, but not through opaque black.
        if (case == .solid) {
            _ = c.ShowWindow(bg, c.SW_HIDE);
            c.Sleep(300);
            if (contrast[0] != 0 or contrast[1] != 0) return error.NotOpaque;
        } else if (acrylic) {
            if (@abs(contrast[0]) > 15 or contrast[1] < 3 or contrast[1] <= 2 * @abs(contrast[0])) return error.NoBlur;
        } else if (contrast[0] < 90 or contrast[0] > 200 or @abs(contrast[0] - contrast[1]) > 10) return error.NoAlpha;
        if (case == .alpha) try checkPointer(hwnd, pid);
        const flags = c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOACTIVATE;
        if (SetWindowPos(bg, not_topmost, 0, 0, 0, 0, flags) == 0 or SetWindowPos(hwnd, not_topmost, 0, 0, 0, 0, flags) == 0) return error.Geometry;
        if (case == .solid) {
            const start = c.GetTickCount64();
            const before = try cpuTime(child.id.?);
            if (c.WaitForSingleObject(child.id.?, 5000) != c.WAIT_TIMEOUT) return error.IdleWindowClosed;
            const ticks = try cpuTime(child.id.?) - before;
            std.debug.print("idle terminal: {d} us CPU over {d} ms\n", .{ ticks / 10, c.GetTickCount64() - start });
        }
    }
}
