const c = @import("sdk");

// OpenInputDesktop can still return Default while the console is locked.
// In that state PrintWindow may succeed with a solid black or white bitmap.
pub fn requireVisible() !void {
    var data: [*c]u16 = null;
    var size: u32 = 0;
    if (c.WTSQuerySessionInformationW(null, c.WTS_CURRENT_SESSION, c.WTSSessionInfoEx, &data, &size) != 0) {
        defer c.WTSFreeMemory(data);
        if (data != null and size >= @sizeOf(c.WTSINFOEXW)) {
            const info: *const c.WTSINFOEXW = @ptrCast(@alignCast(data));
            if (info.Level == 1 and info.Data.WTSInfoExLevel1.SessionFlags == c.WTS_SESSIONSTATE_LOCK)
                return error.DesktopLocked;
        }
    }
    const desktop = c.OpenInputDesktop(0, 0, c.DESKTOP_READOBJECTS) orelse return error.InputDesktopUnavailable;
    _ = c.CloseDesktop(desktop);
}
