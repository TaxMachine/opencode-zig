const std = @import("std");
const Ptr = *anyopaque;
const Str = [*:0]const u8;
const Callback = *const fn (Ptr, ?Ptr) callconv(.c) void;
extern fn event_base_new() ?Ptr;
extern fn event_base_dispatch(Ptr) c_int;
extern fn event_base_free(Ptr) void;
extern fn evhttp_new(Ptr) ?Ptr;
extern fn evhttp_free(Ptr) void;
extern fn evhttp_bind_socket(Ptr, Str, u16) c_int;
extern fn evhttp_set_gencb(Ptr, Callback, ?Ptr) void;
extern fn evhttp_set_max_body_size(Ptr, isize) void;
extern fn evhttp_set_timeout(Ptr, c_int) void;
extern fn evhttp_set_allowed_methods(Ptr, u16) void;
extern fn evhttp_request_get_command(Ptr) c_int;
extern fn evhttp_request_get_uri(Ptr) Str;
extern fn evhttp_request_get_input_headers(Ptr) Ptr;
extern fn evhttp_request_get_output_headers(Ptr) Ptr;
extern fn evhttp_request_get_input_buffer(Ptr) Ptr;
extern fn evhttp_find_header(Ptr, Str) ?Str;
extern fn evhttp_add_header(Ptr, Str, Str) c_int;
extern fn evbuffer_get_length(Ptr) usize;
extern fn evbuffer_pullup(Ptr, isize) ?[*]u8;
extern fn evbuffer_new() ?Ptr;
extern fn evbuffer_free(Ptr) void;
extern fn evbuffer_add(Ptr, [*]const u8, usize) c_int;
extern fn evhttp_send_reply(Ptr, c_int, ?Str, ?Ptr) void;
extern fn evhttp_send_reply_start(Ptr, c_int, Str) void;
extern fn evhttp_send_reply_chunk(Ptr, Ptr) void;
extern fn evhttp_request_get_connection(Ptr) Ptr;
extern fn evhttp_connection_set_closecb(Ptr, ?Callback, ?Ptr) void;
extern fn evhttp_connection_get_bufferevent(Ptr) Ptr;
extern fn bufferevent_get_output(Ptr) Ptr;
extern fn evhttp_send_reply_end(Ptr) void;
extern fn event_new(Ptr, c_int, c_short, *const fn (c_int, c_short, ?Ptr) callconv(.c) void, ?Ptr) ?Ptr;
// A null timeout arms an event without one; a zero timeval fires it once, now.
extern fn event_add(Ptr, ?*const [2]c_long) c_int;
extern fn event_free(Ptr) void;
var loop: Ptr = undefined;

/// Runs `handler` when the process receives `sig` (8 is EV_SIGNAL, 16 EV_PERSIST).
pub fn signal(sig: c_int, handler: *const fn (c_int, c_short, ?Ptr) callconv(.c) void) !void {
    const event = event_new(loop, sig, 8 | 16, handler, null) orelse return error.Event;
    if (event_add(event, null) != 0) return error.Event;
}
extern fn pipe2(*[2]c_int, c_int) c_int;
extern fn write(c_int, [*]const u8, usize) isize;
extern fn read(c_int, [*]u8, usize) isize;
const Timespec = extern struct { sec: c_long, nsec: c_long };
extern fn clock_gettime(c_int, *Timespec) c_int;
// Pipe ends; O_NONBLOCK (04000) so a wake never blocks the caller.
const pipe_flags: c_int = 0o4000 | 0o2000000;
var wake_read: c_int = -1;
var wake_write: c_int = -1;
var tick_fn: *const fn (c_int, c_short, ?Ptr) callconv(.c) void = undefined;

pub fn nowMs() i64 {
    var ts: Timespec = undefined;
    _ = clock_gettime(1, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

/// Safe from any thread. One byte means a worker finished, so the loop runs
/// the tick now instead of waiting for its timer; a full pipe only means a
/// wake is already queued.
pub fn wake() void {
    if (wake_write < 0) return;
    _ = write(wake_write, "x", 1);
}
fn woken(_: c_int, _: c_short, _: ?Ptr) callconv(.c) void {
    var buf: [256]u8 = undefined;
    while (read(wake_read, &buf, buf.len) == @as(isize, @intCast(buf.len))) {}
    tick_fn(0, 0, null);
}
var woken_event: ?Ptr = null;

const Text = []const u8;
pub const Request = struct {
    handle: Ptr,
    method: enum(c_int) { get = 1, post = 2, put = 8, delete = 16, patch = 256, _ },
    path: Text,
    body: Text,
    pub fn param(req: Request, name: Text) ?Text {
        const uri = std.mem.span(evhttp_request_get_uri(req.handle));
        const start = std.mem.indexOfScalar(u8, uri, '?') orelse return null;
        var pairs = std.mem.splitScalar(u8, uri[start + 1 ..], '&');
        while (pairs.next()) |pair| {
            const split = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            if (std.mem.eql(u8, pair[0..split], name)) return pair[split + 1 ..];
        }
        return null;
    }
    pub fn init(handle: Ptr) Request {
        const input = evhttp_request_get_input_buffer(handle);
        const uri = std.mem.span(evhttp_request_get_uri(handle));
        return .{ .handle = handle, .path = uri[0 .. std.mem.indexOfScalar(u8, uri, '?') orelse uri.len], .method = @enumFromInt(evhttp_request_get_command(handle)), .body = if (evbuffer_pullup(input, -1)) |ptr| ptr[0..evbuffer_get_length(input)] else "" };
    }
    pub fn header(req: Request, key: Str) ?Text {
        return std.mem.span(evhttp_find_header(evhttp_request_get_input_headers(req.handle), key) orelse return null);
    }
    pub fn reply(req: Request, status: c_int, text: Text) void {
        req.respond(status, text, "application/json");
    }
    pub fn bytes(req: Request, text: Text) void {
        req.respond(200, text, "application/octet-stream");
    }
    pub fn addHeader(req: Request, key: Str, val: Str) void {
        _ = evhttp_add_header(evhttp_request_get_output_headers(req.handle), key, val);
    }
    pub fn respond(req: Request, status: c_int, text: Text, contentType: Str) void {
        _ = evhttp_add_header(evhttp_request_get_output_headers(req.handle), "Content-Type", contentType);
        const buf = evbuffer_new() orelse return evhttp_send_reply(req.handle, 500, null, null);
        defer evbuffer_free(buf);
        _ = evbuffer_add(buf, text.ptr, text.len);
        evhttp_send_reply(req.handle, status, null, buf);
    }
    pub fn startFile(req: Request, status: c_int, length: Str, mime: Str) void {
        req.addHeader("Content-Type", mime);
        req.addHeader("Content-Length", length);
        evhttp_send_reply_start(req.handle, status, if (status == 206) "Partial Content" else "OK");
    }
    pub fn buffered(req: Request) usize {
        return evbuffer_get_length(bufferevent_get_output(evhttp_connection_get_bufferevent(req.connection())));
    }
    pub fn sendFileChunk(req: Request, data: Text) !void {
        const buf = evbuffer_new() orelse return error.OutOfMemory;
        defer evbuffer_free(buf);
        if (evbuffer_add(buf, data.ptr, data.len) != 0) return error.OutOfMemory;
        evhttp_send_reply_chunk(req.handle, buf);
    }
    pub fn endFile(req: Request, complete: bool) void {
        if (complete) evhttp_send_reply_end(req.handle) else evhttp_connection_free(req.connection());
    }
    pub fn connection(req: Request) Ptr {
        return evhttp_request_get_connection(req.handle);
    }
    pub fn onClose(req: Request, callback: ?Callback, arg: ?Ptr) void {
        evhttp_connection_set_closecb(evhttp_request_get_connection(req.handle), callback, arg);
    }
    pub fn subscribe(req: Request) void {
        for (&listeners) |*slot| {
            if (slot.* != null) continue;
            slot.* = req.handle;
            evhttp_connection_set_closecb(evhttp_request_get_connection(req.handle), closed, @ptrCast(slot));
            _ = evhttp_add_header(evhttp_request_get_output_headers(req.handle), "Content-Type", "text/event-stream");
            evhttp_send_reply_start(req.handle, 200, "OK");
            chunk(slot, "{\"type\":\"server.connected\"}");
            return;
        }
        req.reply(503, "{}");
    }
};
var listeners = [_]?Ptr{null} ** 16;
fn closed(_: Ptr, arg: ?Ptr) callconv(.c) void {
    const slot: *?Ptr = @ptrCast(@alignCast(arg.?));
    slot.* = null;
}
fn chunk(slot: *?Ptr, text: Text) void {
    const req = slot.* orelse return;
    const conn = evhttp_request_get_connection(req);
    if (evbuffer_get_length(bufferevent_get_output(evhttp_connection_get_bufferevent(conn))) > 1024 * 1024) {
        slot.* = null;
        evhttp_send_reply_end(req);
        return;
    }
    const buf = evbuffer_new() orelse return;
    defer evbuffer_free(buf);
    for ([_]Text{ "data: ", text, "\n\n" }) |part| _ = evbuffer_add(buf, part.ptr, part.len);
    evhttp_send_reply_chunk(req, buf);
}
pub fn broadcast(text: Text) void {
    for (&listeners) |*slot| chunk(slot, text);
}
pub fn serve(port: u16, callback: Callback, tick: *const fn (c_int, c_short, ?Ptr) callconv(.c) void, listening: ?*const fn () void) !void {
    tick_fn = tick;
    var fds: [2]c_int = undefined;
    if (pipe2(&fds, pipe_flags) != 0) return error.Event;
    wake_read = fds[0];
    wake_write = fds[1];
    const base = event_base_new() orelse return error.Event;
    defer event_base_free(base);
    const server = evhttp_new(base) orelse return error.Event;
    defer evhttp_free(server);
    evhttp_set_max_body_size(server, 16 * 1024 * 1024);
    evhttp_set_timeout(server, 60);
    evhttp_set_allowed_methods(server, 1 | 2 | 8 | 16 | 256);
    evhttp_set_gencb(server, callback, null);
    if (evhttp_bind_socket(server, "127.0.0.1", port) != 0) return error.PortBusy;
    loop = base;
    // The timer only paces streaming and housekeeping; workers wake the loop.
    const timer = event_new(base, -1, 16, tick, null) orelse return error.Event;
    defer event_free(timer);
    if (event_add(timer, &.{ 0, 50000 }) != 0) return error.Event;
    woken_event = event_new(base, fds[0], 2 | 16, woken, null) orelse return error.Event;
    defer event_free(woken_event.?);
    if (event_add(woken_event.?, null) != 0) return error.Event;
    const terminalTimer = event_new(base, -1, 16, terminalTick, null) orelse return error.Event;
    defer event_free(terminalTimer);
    if (event_add(terminalTimer, &.{ 0, 16000 }) != 0) return error.Event;
    std.debug.print("Listening on http://127.0.0.1:{d}\n", .{port});
    if (listening) |ready| ready();
    if (event_base_dispatch(base) < 0) return error.Event;
}

extern fn bufferevent_getfd(Ptr) c_int;
extern fn bufferevent_disable(Ptr, c_short) c_int;
extern fn evhttp_connection_free(Ptr) void;

// libevent shuts down both directions on free, including duplicated socket
// descriptors. Retain the connection until the upgraded peer disconnects.
pub const Upgrade = struct {
    conn: Ptr,
    fd: c_int,
    pub fn close(self: Upgrade) void {
        evhttp_connection_free(self.conn);
    }
};
pub fn transfer(req: Request) !Upgrade {
    const conn = evhttp_request_get_connection(req.handle);
    const bev = evhttp_connection_get_bufferevent(conn);
    if (bufferevent_disable(bev, 2 | 4) != 0) return error.Socket;
    return .{ .conn = conn, .fd = bufferevent_getfd(bev) };
}
fn terminalTick(_: c_int, _: c_short, _: ?Ptr) callconv(.c) void {
    @import("../term/terminal.zig").poll();
    @import("../mcp/client_mcp.zig").poll();
    @import("machine_link.zig").poll();
    @import("tunnel.zig").poll();
    @import("browser.zig").poll();
}

// A waiter holds the request only until idle, client disconnect, or timeout.
// Detach the close callback before reuse on an HTTP keep-alive connection.
const Waiter = struct {
    req: Request,
    session: Text,
    deadline: i64,
};
var waiters = [_]?Waiter{null} ** 64;
extern fn time(?*i64) i64;
fn disconnected(_: Ptr, arg: ?Ptr) callconv(.c) void {
    const slot: *?Waiter = @ptrCast(@alignCast(arg.?));
    if (slot.*) |waiter| std.heap.page_allocator.free(waiter.session);
    slot.* = null;
}
pub fn waitForIdle(req: Request, sid: Text) !void {
    for (&waiters) |*slot| {
        if (slot.* != null) continue;
        slot.* = .{ .req = req, .session = try std.heap.page_allocator.dupe(u8, sid), .deadline = time(null) + 55 };
        evhttp_connection_set_closecb(evhttp_request_get_connection(req.handle), disconnected, @ptrCast(slot));
        return;
    }
    return error.Conflict;
}
pub fn releaseWaiters(comptime idle: fn (Text) bool) void {
    for (&waiters) |*slot| {
        const waiter = slot.* orelse continue;
        const ready = idle(waiter.session);
        if (!ready and time(null) < waiter.deadline) continue;
        evhttp_connection_set_closecb(evhttp_request_get_connection(waiter.req.handle), null, null);
        std.heap.page_allocator.free(waiter.session);
        slot.* = null;
        waiter.req.reply(if (ready) 204 else 503, "");
    }
}

// Log readers pull from the committed SQLite sequence rather than a second
// in-memory queue. Slow readers retain a cursor, never the backlog.
const LogReader = struct {
    handle: ?Ptr,
    session: Text,
    cursor: i64,
    watermark: i64,
    follow: bool,
    synced: bool = false,
};
var readers: [16]?LogReader = @splat(null);
fn logClosed(_: Ptr, arg: ?Ptr) callconv(.c) void {
    const slot: *?LogReader = @ptrCast(@alignCast(arg.?));
    if (slot.*) |reader| std.heap.page_allocator.free(reader.session);
    slot.* = null;
}
pub fn openLog(req: Request, sid: Text, watermark: i64) !void {
    const after = if (req.param("after")) |raw| std.fmt.parseInt(u63, raw, 10) catch return error.Invalid else null;
    const follow = req.param("follow") orelse "false";
    if (!std.mem.eql(u8, follow, "true") and !std.mem.eql(u8, follow, "false")) return error.Invalid;
    const slot = for (&readers) |*entry| {
        if (entry.* == null) break entry;
    } else return error.Conflict;
    slot.* = .{ .handle = req.handle, .session = try std.heap.page_allocator.dupe(u8, sid), .cursor = after orelse @as(i64, -1), .watermark = watermark, .follow = std.mem.eql(u8, follow, "true") };
    req.onClose(logClosed, slot);
    req.addHeader("Content-Type", "text/event-stream");
    evhttp_send_reply_start(req.handle, 200, "OK");
}
fn closeLog(slot: *?LogReader) void {
    const reader = slot.* orelse return;
    if (reader.handle) |handle| {
        evhttp_connection_set_closecb(evhttp_request_get_connection(handle), null, null);
        evhttp_send_reply_end(handle);
    }
    std.heap.page_allocator.free(reader.session);
    slot.* = null;
}
pub fn pumpLogs(db: @import("../store/database.zig")) void {
    for (&readers) |*slot| {
        const reader = if (slot.*) |*r| r else continue;
        const handle = reader.handle orelse continue;
        const output = bufferevent_get_output(evhttp_connection_get_bufferevent(evhttp_request_get_connection(handle)));
        for (0..16) |_| {
            if (evbuffer_get_length(output) > 128 * 1024) break;
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            if (!reader.synced and reader.cursor >= reader.watermark) {
                const marker = std.json.Stringify.valueAlloc(a, .{ .type = "log.synced", .aggregateID = reader.session, .seq = if (reader.watermark < 0) null else @as(?i64, reader.watermark) }, .{ .emit_null_optional_fields = false }) catch break;
                chunk(&reader.handle, marker);
                reader.synced = true;
                if (!reader.follow) closeLog(slot);
                break;
            }
            if (reader.cursor == std.math.maxInt(i64)) break;
            const seq = std.fmt.allocPrint(a, "{d}", .{reader.cursor + 1}) catch break;
            const event = db.query(a, "SELECT body FROM session_log WHERE session=? AND seq=?", &.{ reader.session, seq }) catch break;
            chunk(&reader.handle, event);
            reader.cursor += 1;
        }
    }
}
