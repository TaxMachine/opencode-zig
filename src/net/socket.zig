const std = @import("std");
const http = @import("http.zig");
const Text = []const u8;
const heap = std.heap.page_allocator;
const c = @cImport({
    @cUndef("_FORTIFY_SOURCE");
    @cInclude("sys/socket.h");
    @cInclude("errno.h");
});
pub const Socket = struct {
    socket: http.Upgrade,
    input: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    pub fn upgrade(a: std.mem.Allocator, req: http.Request) !Socket {
        const key = req.header("Sec-WebSocket-Key") orelse return error.Invalid;
        if (!std.ascii.eqlIgnoreCase(req.header("Upgrade") orelse "", "websocket")) return error.Invalid;
        var peer = Socket{ .socket = undefined };
        errdefer peer.output.deinit(heap);
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(try std.mem.concat(a, u8, &.{ key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11" }), &digest, .{});
        var digest64: [28]u8 = undefined;
        const response = try std.fmt.allocPrint(a, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{std.base64.standard.Encoder.encode(&digest64, &digest)});
        try peer.output.appendSlice(heap, response);
        peer.socket = try http.transfer(req);
        return peer;
    }
    pub fn close(self: *Socket) void {
        self.input.deinit(heap);
        self.output.deinit(heap);
        self.socket.close();
    }
    pub fn frame(self: *Socket, opcode: u8, body: Text) !void {
        if (self.output.items.len + body.len > 2 * 1024 * 1024) return error.TooLarge;
        try self.output.ensureUnusedCapacity(heap, body.len + 10);
        self.output.appendAssumeCapacity(128 | opcode);
        if (body.len < 126) self.output.appendAssumeCapacity(@intCast(body.len)) else {
            const short = body.len <= 65535;
            self.output.appendAssumeCapacity(if (short) 126 else 127);
            var length: [8]u8 = undefined;
            std.mem.writeInt(u64, &length, body.len, .big);
            self.output.appendSliceAssumeCapacity(if (short) length[6..] else &length);
        }
        self.output.appendSliceAssumeCapacity(body);
    }
    pub fn drain(self: *Socket, peer: anytype, opcode: u8) !void {
        if (self.output.items.len > 0) {
            const sent = c.send(self.socket.fd, self.output.items.ptr, self.output.items.len, c.MSG_NOSIGNAL);
            if (sent > 0) discard(&self.output, @intCast(sent)) else if (c.__errno_location().* != c.EAGAIN) return error.Closed;
        }
        // Bound the per-peer work per tick while draining large file frames.
        for (0..16) |_| if (!try self.readFrames(peer, opcode)) break;
    }
    fn readFrames(self: *Socket, peer: anytype, opcode: u8) !bool {
        var chunk: [32768]u8 = undefined;
        const n = c.recv(self.socket.fd, &chunk, chunk.len, 0);
        if (n == 0) return error.Closed;
        if (n < 0) {
            if (c.__errno_location().* == c.EAGAIN) return false;
            return error.Closed;
        }
        try self.input.appendSlice(heap, chunk[0..@intCast(n)]);
        while (self.input.items.len >= 2) {
            const buf = self.input.items;
            if (buf[0] & 0xf0 != 128 or buf[1] & 128 == 0) return error.Invalid;
            var length: usize = buf[1] & 127;
            var pos: usize = 2;
            if (length == 126) {
                if (buf.len < 4) return true;
                length = std.mem.readInt(u16, buf[2..4], .big);
                pos = 4;
            } else if (length == 127) {
                if (buf.len < 10) return true;
                length = std.mem.readInt(u64, buf[2..10], .big);
                pos = 10;
            }
            if (length > 2 * 1024 * 1024) return error.TooLarge;
            const end = pos + 4 + length;
            if (buf.len < end) return true;
            const data = buf[pos + 4 .. end];
            for (data, 0..) |*byte, i| byte.* ^= buf[pos + i % 4];
            switch (buf[0] & 15) {
                1, 2 => if ((buf[0] & 15) == opcode) try peer.receive(data) else return error.Invalid,
                9 => try self.frame(10, data),
                10 => {},
                else => return error.Closed,
            }
            discard(&self.input, end);
        }
        return true;
    }
};
fn discard(list: *std.ArrayList(u8), n: usize) void {
    std.mem.copyForwards(u8, list.items[0 .. list.items.len - n], list.items[n..]);
    list.items.len -= n;
}
