const std = @import("std");
const win = @import("sdk");
const Request = @This();
const allocator = std.heap.page_allocator;
var workers: std.atomic.Value(u32) = .init(0);

refs: std.atomic.Value(u32) = .init(2),
cancelled: std.atomic.Value(bool) = .init(false),
done: std.atomic.Value(bool) = .init(false),
completion: win.HANDLE,
host: [:0]u16,
path: [:0]u16,
port: u16,
secure: bool,
status: u32 = 0,
body: std.ArrayList(u8) = .empty,
failure: ?anyerror = null,

pub fn start(url: []const u8) !*Request {
    if (url.len == 0 or url.len > 8192) return error.InvalidUrl;
    for (url) |ch| if (ch <= 32 or ch == 127 or ch == '\\') return error.InvalidUrl;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, url);
    defer allocator.free(wide);
    var parts = win.URL_COMPONENTS{
        .dwStructSize = @sizeOf(win.URL_COMPONENTS),
        .dwHostNameLength = 1,
        .dwUrlPathLength = 1,
        .dwExtraInfoLength = 1,
        .dwUserNameLength = 1,
        .dwPasswordLength = 1,
    };
    if (win.WinHttpCrackUrl(wide.ptr, 0, 0, &parts) == 0 or parts.dwHostNameLength == 0 or
        parts.dwUserNameLength != 0 or parts.dwPasswordLength != 0 or
        (parts.nScheme != win.INTERNET_SCHEME_HTTP and parts.nScheme != win.INTERNET_SCHEME_HTTPS)) return error.InvalidUrl;
    const host = try allocator.dupeSentinel(u16, parts.lpszHostName[0..parts.dwHostNameLength], 0);
    errdefer allocator.free(host);
    const base = if (parts.dwUrlPathLength == 0) std.unicode.utf8ToUtf16LeStringLiteral("/") else parts.lpszUrlPath[0..parts.dwUrlPathLength];
    const extra = if (parts.dwExtraInfoLength == 0) &[_]u16{} else std.mem.sliceTo(parts.lpszExtraInfo[0..parts.dwExtraInfoLength], '#');
    const path = try allocator.allocSentinel(u16, base.len + extra.len, 0);
    errdefer allocator.free(path);
    @memcpy(path[0..base.len], base);
    @memcpy(path[base.len..], extra);
    const self = try allocator.create(Request);
    errdefer allocator.destroy(self);
    const completion = win.CreateEventW(null, 1, 0, null) orelse return error.HttpEvent;
    errdefer _ = win.CloseHandle(completion);
    self.* = .{ .host = host, .path = path, .port = parts.nPort, .secure = parts.nScheme == win.INTERNET_SCHEME_HTTPS, .completion = completion };
    const count = workers.fetchAdd(1, .monotonic);
    errdefer _ = workers.fetchSub(1, .monotonic);
    if (count >= 32) return error.TooManyRequests;
    const worker = try std.Thread.spawn(.{}, run, .{self});
    worker.detach();
    return self;
}

pub fn cancel(self: *Request) void {
    self.cancelled.store(true, .release);
    self.release();
}

fn release(self: *Request) void {
    if (self.refs.fetchSub(1, .acq_rel) != 1) return;
    _ = win.CloseHandle(self.completion);
    allocator.free(self.host);
    allocator.free(self.path);
    self.body.deinit(allocator);
    allocator.destroy(self);
}

fn run(self: *Request) void {
    defer _ = workers.fetchSub(1, .monotonic);
    defer self.release();
    self.get() catch |err| {
        self.failure = err;
        self.body.clearAndFree(allocator);
    };
    self.done.store(true, .release);
    _ = win.SetEvent(self.completion);
}

fn get(self: *Request) !void {
    if (self.cancelled.load(.acquire)) return error.Cancelled;
    const session = win.WinHttpOpen(std.unicode.utf8ToUtf16LeStringLiteral("Termole"), win.WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, null, null, 0) orelse return error.HttpOpen;
    defer _ = win.WinHttpCloseHandle(session);
    if (win.WinHttpSetTimeouts(session, 5000, 5000, 5000, 10000) == 0) return error.HttpTimeouts;
    const connection = win.WinHttpConnect(session, self.host.ptr, self.port, 0) orelse return error.HttpConnect;
    defer _ = win.WinHttpCloseHandle(connection);
    const req = win.WinHttpOpenRequest(connection, null, self.path.ptr, null, null, null, if (self.secure) @as(u32, win.WINHTTP_FLAG_SECURE) else 0) orelse return error.HttpRequest;
    defer _ = win.WinHttpCloseHandle(req);
    if (self.cancelled.load(.acquire)) return error.Cancelled;
    if (win.WinHttpSendRequest(req, null, 0, null, 0, 0, 0) == 0) return error.HttpSend;
    if (self.cancelled.load(.acquire)) return error.Cancelled;
    if (win.WinHttpReceiveResponse(req, null) == 0) return error.HttpReceive;
    var size: u32 = @sizeOf(u32);
    if (win.WinHttpQueryHeaders(req, win.WINHTTP_QUERY_STATUS_CODE | win.WINHTTP_QUERY_FLAG_NUMBER, null, &self.status, &size, null) == 0) return error.HttpStatus;
    var buf: [16384]u8 = undefined;
    while (!self.cancelled.load(.acquire)) {
        var n: u32 = 0;
        if (win.WinHttpReadData(req, &buf, buf.len, &n) == 0) return error.HttpRead;
        if (n == 0) return;
        if (self.body.items.len + n > 4 * 1024 * 1024) return error.ResponseTooLarge;
        try self.body.appendSlice(allocator, buf[0..n]);
    }
    return error.Cancelled;
}
