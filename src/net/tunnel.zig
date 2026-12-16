//! Browser RPC transport for explicitly granted local development servers.
//! Ownership follows the browser attachment, including held read requests.
const std = @import("std");
const Db = @import("../store/database.zig");
const http = @import("http.zig");
const c = @cImport({
    @cUndef("_FORTIFY_SOURCE");
    @cInclude("arpa/inet.h");
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
    @cInclude("poll.h");
    @cInclude("errno.h");
});
const Text = []const u8;
const Allocator = std.mem.Allocator;
const heap = std.heap.page_allocator;
const chunk_size = 65536;
const Target = struct { host: Text, port: u16 };
const Input = struct {
    protocol: ?u8 = null,
    target: ?Target = null,
    tunnelID: ?Text = null,
    ports: []const u16 = &.{},
    data: ?Text = null,
    end: bool = false,
};
fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

pub const Owner = struct {
    binary: Binary = .{},
    ports: std.AutoHashMapUnmanaged(u16, void) = .empty,
    pub fn deinit(self: *Owner) void {
        for (&streams) |*stream| {
            if (stream.owner == self) stream.close();
        }
        self.binary.close();
        self.ports.deinit(heap);
    }
    pub fn route(self: *Owner, db: Db, a: Allocator, req: http.Request, method: Text) !Text {
        const body = std.json.parseFromSliceLeaky(struct { input: Input }, a, req.body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
        const input = body.input;
        if (eq(method, "tunnel.ticket")) {
            if (input.protocol != 1) return error.Invalid;
            const ticket = try db.query(a, "SELECT lower(hex(randomblob(32)))", &.{});
            @memcpy(&self.binary.ticket, ticket);
            self.binary.expires = time(null) + 30;
            return std.json.Stringify.valueAlloc(a, .{ .output = .{ .ticket = ticket, .expiresIn = 30, .protocol = 1, .path = path } }, .{});
        }
        if (eq(method, "tunnel.grant") or eq(method, "tunnel.open")) {
            const target = input.target orelse return error.Invalid;
            if (!eq(target.host, "127.0.0.1") and !std.ascii.eqlIgnoreCase(target.host, "localhost")) return error.Forbidden;
            if (target.port == 0 or target.port == server_port) return error.Forbidden;
            if (eq(method, "tunnel.grant")) {
                if (input.ports.len > 64) return error.Invalid;
                for (input.ports) |port| if (port == 0 or port == server_port) return error.Forbidden;
                try self.ports.ensureUnusedCapacity(heap, @intCast(input.ports.len + 1));
                self.ports.putAssumeCapacity(target.port, {});
                for (input.ports) |port| self.ports.putAssumeCapacity(port, {});
                return "";
            }
            if (!self.ports.contains(target.port)) return error.Forbidden;
            for (&streams) |*stream| {
                if (stream.owner == null) return stream.open(self, db, a, req, target.port);
            }
            return error.Conflict;
        }
        const id = input.tunnelID orelse return error.NotFound;
        for (&streams) |*stream| {
            if (stream.owner != self or !eq(id, &stream.id)) continue;
            if (eq(method, "tunnel.close")) {
                stream.close();
                return "";
            }
            if (stream.opening != null) return error.Conflict;
            if (eq(method, "tunnel.read")) {
                if (stream.reader != null) return error.Conflict;
                stream.reader = req;
                req.onClose(disconnect, stream);
                return error.Deferred;
            }
            if (!eq(method, "tunnel.write")) return error.NotFound;
            if (stream.ending or stream.writer != null) return error.Conflict;
            const data = input.data orelse return error.Invalid;
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(data) catch return error.Invalid;
            if (size > chunk_size) return error.Invalid;
            const bytes = try heap.alloc(u8, size);
            decoder.decode(bytes, data) catch {
                heap.free(bytes);
                return error.Invalid;
            };
            stream.output = bytes;
            stream.ending = input.end;
            stream.writer = req;
            req.onClose(disconnect, stream);
            return error.Deferred;
        }
        return error.NotFound;
    }
};
pub var server_port: u16 = 0;
var streams: [64]Stream = @splat(.{});
fn disconnect(conn: *anyopaque, arg: ?*anyopaque) callconv(.c) void {
    const stream: *Stream = @ptrCast(@alignCast(arg.?));
    // A held request has its own HTTP connection. Never reply on a dead one.
    if (stream.opening != null) stream.opening = null;
    if (stream.reader != null and stream.reader.?.connection() == conn) stream.reader = null;
    if (stream.writer != null and stream.writer.?.connection() == conn) stream.writer = null;
    stream.close();
}
fn respond(slot: *?http.Request, status: c_int, data: Text) void {
    const req = slot.* orelse return;
    slot.* = null;
    req.onClose(null, null);
    req.reply(status, data);
}
const Stream = struct {
    owner: ?*Owner = null,
    fd: c_int = -1,
    id: [32]u8 = undefined,
    opening: ?http.Request = null,
    reader: ?http.Request = null,
    writer: ?http.Request = null,
    output: Text = "",
    sent: usize = 0,
    ending: bool = false,
    fn open(self: *Stream, owner: *Owner, db: Db, a: Allocator, req: http.Request, port: u16) !Text {
        const id = try db.query(a, "SELECT lower(hex(randomblob(16)))", &.{});
        const fd = try dial(port);
        self.* = .{ .owner = owner, .fd = fd, .opening = req };
        @memcpy(&self.id, id);
        req.onClose(disconnect, self);
        return error.Deferred;
    }
    fn close(self: *Stream) void {
        _ = c.close(self.fd);
        heap.free(self.output);
        respond(&self.opening, 503, "{}");
        respond(&self.reader, 200, "{\"output\":{\"data\":\"\",\"eof\":true}}");
        respond(&self.writer, 503, "{}");
        self.* = .{};
    }
    fn pump(self: *Stream, a: Allocator) !void {
        if (self.opening != null) {
            var desc = c.struct_pollfd{ .fd = self.fd, .events = c.POLLOUT, .revents = 0 };
            if (c.poll(&desc, 1, 0) <= 0) return;
            var status: c_int = 0;
            var size: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(self.fd, c.SOL_SOCKET, c.SO_ERROR, &status, &size) != 0 or status != 0) return error.Disconnected;
            respond(&self.opening, 200, try std.json.Stringify.valueAlloc(a, .{ .output = @as(Text, &self.id) }, .{}));
        }
        if (self.writer != null) {
            const bytes = self.output[self.sent..];
            if (bytes.len > 0) {
                const n = c.send(self.fd, bytes.ptr, bytes.len, c.MSG_NOSIGNAL);
                if (n < 0 and c.__errno_location().* != c.EAGAIN) return error.Disconnected;
                if (n > 0) self.sent += @intCast(n);
            }
            if (self.sent == self.output.len) {
                if (self.ending) _ = c.shutdown(self.fd, c.SHUT_WR);
                heap.free(self.output);
                self.output = "";
                self.sent = 0;
                respond(&self.writer, 204, "");
            }
        }
        if (self.reader == null) return;
        var buffer: [chunk_size]u8 = undefined;
        const n = c.recv(self.fd, &buffer, buffer.len, 0);
        if (n < 0 and c.__errno_location().* == c.EAGAIN) return;
        if (n <= 0) return error.Disconnected;
        const encoder = std.base64.standard.Encoder;
        const data = encoder.encode(try a.alloc(u8, encoder.calcSize(@intCast(n))), buffer[0..@intCast(n)]);
        respond(&self.reader, 200, try std.json.Stringify.valueAlloc(a, .{ .output = .{ .data = data, .eof = false } }, .{}));
    }
};
pub fn poll() void {
    for (&streams) |*stream| {
        if (stream.owner == null) continue;
        var arena = std.heap.ArenaAllocator.init(heap);
        defer arena.deinit();
        stream.pump(arena.allocator()) catch stream.close();
    }
}

fn dial(port: u16) !c_int {
    const fd = c.socket(c.AF_INET, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
    if (fd < 0) return error.Conflict;
    var addr = std.mem.zeroes(c.struct_sockaddr_in);
    addr.sin_family = c.AF_INET;
    addr.sin_port = c.htons(port);
    addr.sin_addr.s_addr = c.htonl(c.INADDR_LOOPBACK);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_in)) != 0 and c.__errno_location().* != c.EINPROGRESS) {
        _ = c.close(fd);
        return error.Conflict;
    }
    return fd;
}

pub const path = "/api/experimental/browser/tunnel";
const Socket = @import("socket.zig").Socket;
extern fn time(?*i64) i64;
const Channel = struct {
    id: u32,
    fd: c_int,
    connecting: bool = true,
    credit: usize,
    queue: std.ArrayList(u8) = .empty,
    end_requested: bool = false,
    write_done: bool = false,
    read_done: bool = false,
    fn release(self: *Channel) void {
        _ = c.close(self.fd);
        self.queue.deinit(heap);
    }
};
const Binary = struct {
    socket: ?Socket = null,
    expires: i64 = 0,
    ticket: [64]u8 = undefined,
    channels: [128]?Channel = @splat(null),
    owner: ?*Owner = null,
    pub fn upgrade(self: *Binary, a: Allocator, req: http.Request) !void {
        const ticket = req.header("x-opencode-browser-ticket") orelse return error.Invalid;
        if (req.header("Origin") != null or !eq(req.header("x-opencode-browser-protocol") orelse "", "1")) return error.Invalid;
        if (self.expires <= time(null) or ticket.len != 64 or !std.crypto.timing_safe.eql([64]u8, ticket[0..64].*, self.ticket)) return error.Invalid;
        const socket = try Socket.upgrade(a, req);
        self.close();
        self.expires = 0;
        self.socket = socket;
    }
    pub fn close(self: *Binary) void {
        if (self.socket) |*socket| socket.close();
        self.socket = null;
        for (&self.channels) |*slot| if (slot.*) |*channel| {
            channel.release();
            slot.* = null;
        };
    }
    fn send(self: *Binary, kind: u8, id: u32, body: Text) !void {
        var buf: [16394]u8 = undefined;
        if (body.len > buf.len - 10) return error.Invalid;
        buf[0] = 1;
        buf[1] = kind;
        std.mem.writeInt(u32, buf[2..6], id, .big);
        std.mem.writeInt(u32, buf[6..10], @intCast(body.len), .big);
        @memcpy(buf[10..][0..body.len], body);
        try self.socket.?.frame(2, buf[0 .. 10 + body.len]);
    }
    fn reset(self: *Binary, id: u32, code: u8) !void {
        try self.send(6, id, &.{ 0, code });
    }
    pub fn receive(self: *Binary, frame: Text) !void {
        if (frame.len < 10 or frame.len > 65546 or frame[0] != 1) return error.Invalid;
        const id = std.mem.readInt(u32, frame[2..6], .big);
        const body = frame[10..];
        if (body.len != std.mem.readInt(u32, frame[6..10], .big)) return error.Invalid;
        if (id == 0) {
            if (body.len != 8) return error.Invalid;
            if (frame[1] == 7) return self.send(8, 0, body);
            if (frame[1] == 8) return;
            return error.Closed;
        }
        var vacant: ?*?Channel = null;
        var connecting: usize = 0;
        for (&self.channels) |*slot| {
            const channel = if (slot.*) |*ch| ch else {
                vacant = slot;
                continue;
            };
            if (channel.connecting) connecting += 1;
            if (channel.id != id) continue;
            switch (frame[1]) {
                3 => {
                    if (channel.connecting or channel.end_requested or body.len > 65536 - channel.queue.items.len) return error.Invalid;
                    try channel.queue.appendSlice(heap, body);
                },
                4 => {
                    if (body.len != 4) return error.Invalid;
                    const delta = std.mem.readInt(u32, body[0..4], .big);
                    if (delta == 0 or delta > 4194304 - channel.credit) return error.Invalid;
                    channel.credit += delta;
                },
                5 => {
                    if (body.len != 0) return error.Invalid;
                    channel.end_requested = true;
                },
                6 => {
                    channel.release();
                    slot.* = null;
                },
                else => return error.Invalid,
            }
            return;
        }
        if (frame[1] == 6) return;
        if (frame[1] != 1 or body.len < 7 or body.len > 259) return self.reset(id, 4);
        const port = std.mem.readInt(u16, body[0..2], .big);
        const window = std.mem.readInt(u32, body[2..6], .big);
        if (window == 0 or window > 4194304) return self.reset(id, 4);
        const host = body[6..];
        if ((!eq(host, "127.0.0.1") and !std.ascii.eqlIgnoreCase(host, "localhost")) or !self.owner.?.ports.contains(port)) return self.reset(id, 2);
        if (connecting >= 32) return self.reset(id, 3);
        const slot = vacant orelse return self.reset(id, 3);
        slot.* = .{ .id = id, .fd = dial(port) catch return self.reset(id, 1), .credit = window };
    }
    fn transfer(self: *Binary, ch: *Channel) !void {
        if (ch.connecting) {
            var desc = c.struct_pollfd{ .fd = ch.fd, .events = c.POLLOUT, .revents = 0 };
            if (c.poll(&desc, 1, 0) <= 0) return;
            var status: c_int = 0;
            var size: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(ch.fd, c.SOL_SOCKET, c.SO_ERROR, &status, &size) != 0 or status != 0) return error.Disconnected;
            try self.send(2, ch.id, &.{ 0, 1, 0, 0 });
            ch.connecting = false;
        }
        if (ch.queue.items.len > 0) {
            const n = c.send(ch.fd, ch.queue.items.ptr, ch.queue.items.len, c.MSG_NOSIGNAL);
            if (n < 0 and c.__errno_location().* != c.EAGAIN) return error.Disconnected;
            if (n > 0) {
                const sent: usize = @intCast(n);
                const rest = ch.queue.items[sent..];
                std.mem.copyForwards(u8, ch.queue.items[0..rest.len], rest);
                ch.queue.items.len = rest.len;
                var delta: [4]u8 = undefined;
                std.mem.writeInt(u32, &delta, @intCast(sent), .big);
                try self.send(4, ch.id, &delta);
            }
        }
        if (ch.end_requested and !ch.write_done and ch.queue.items.len == 0) {
            _ = c.shutdown(ch.fd, c.SHUT_WR);
            ch.write_done = true;
        }
        if (ch.read_done or ch.credit == 0) return;
        var buf: [16384]u8 = undefined;
        const n = c.recv(ch.fd, &buf, @min(buf.len, ch.credit), 0);
        if (n < 0) {
            if (c.__errno_location().* == c.EAGAIN) return;
            return error.Disconnected;
        }
        if (n == 0) {
            try self.send(5, ch.id, "");
            ch.read_done = true;
            return;
        }
        try self.send(3, ch.id, buf[0..@intCast(n)]);
        ch.credit -= @intCast(n);
    }
    pub fn pump(self: *Binary, owner: *Owner) !void {
        const socket = if (self.socket) |*s| s else return;
        self.owner = owner;
        try socket.drain(self, 2);
        for (&self.channels) |*slot| if (slot.*) |*ch| {
            if (socket.output.items.len >= 262144) break;
            self.transfer(ch) catch {
                try self.reset(ch.id, if (ch.connecting) 1 else 6);
                ch.release();
                slot.* = null;
                continue;
            };
            if (ch.read_done and ch.write_done) {
                ch.release();
                slot.* = null;
            }
        };
    }
};
