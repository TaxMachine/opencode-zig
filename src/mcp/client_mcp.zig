//! Rune hosts a JSON-RPC server on the client side of an upgraded socket.
//! Only the event loop touches the socket. Worker calls enqueue owned frames
//! and wait on a bounded request slot without blocking session dispatch.
const std = @import("std");
const http = @import("../net/http.zig");
const Db = @import("../store/database.zig");
const files = @import("../session/files.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;
const heap = std.heap.page_allocator;
const Socket = @import("../net/socket.zig").Socket;
pub const path = "/api/experimental/client-mcp";
var runtime: std.Io = undefined;
var lock: std.Io.Mutex = .init;
var clients: [16]?Peer = @splat(null);
var next_id: u32 = 3;
const Pending = struct { id: u32, event: std.Io.Event = .unset, result: ?Text = null };
fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}
fn json(a: Allocator, v: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, v, .{});
}
fn nameOf(req: http.Request) !Text {
    const name = req.param("name") orelse return error.Invalid;
    if (name.len == 0 or name.len > 128) return error.Invalid;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.Invalid;
    return name;
}
pub fn init(db: Db, io: std.Io) !void {
    runtime = io;
    try db.exec("CREATE TEMP TABLE client_tickets(ticket TEXT PRIMARY KEY,name TEXT,root TEXT,expires INTEGER)", &.{});
}
pub fn token(db: Db, a: Allocator, req: http.Request) !Text {
    if (!eq(req.header("x-opencode-ticket") orelse "", "1")) return error.Invalid;
    const root = try files.directory(a, req);
    const name = try nameOf(req);
    try db.exec("DELETE FROM client_tickets WHERE expires<=unixepoch()", &.{});
    const ticket = try db.query(a, "INSERT INTO client_tickets VALUES(lower(hex(randomblob(32))),?,?,unixepoch()+30) RETURNING ticket", &.{ name, root });
    return json(a, .{ .location = .{ .directory = root }, .data = .{ .ticket = ticket, .expires_in = 30 } });
}
const Peer = struct {
    name: Text,
    root: Text,
    socket: Socket,
    state: enum { initializing, listing, ready } = .initializing,
    requests: [8]?*Pending = @splat(null),

    fn close(self: *Peer) void {
        for (self.requests) |entry| if (entry) |pending| pending.event.set(runtime);
        heap.free(self.name);
        heap.free(self.root);
        self.socket.close();
    }
    pub fn receive(self: *Peer, body: Text) !void {
        const Response = struct { id: ?u32 = null, method: ?Text = null, result: ?Value = null };
        const parsed = try std.json.parseFromSlice(Response, heap, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const response = parsed.value;
        if (response.method) |method| {
            if (eq(method, "notifications/tools/list_changed")) try self.socket.frame(1,
                \\{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
            );
            return;
        }
        const id = response.id orelse return;
        if (id == 1 and self.state == .initializing) {
            if (response.result == null) return error.Handshake;
            try self.socket.frame(1,
                \\{"jsonrpc":"2.0","method":"notifications/initialized"}
            );
            try self.socket.frame(1,
                \\{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
            );
            self.state = .listing;
            return;
        }
        if (id == 2) {
            if (response.result == null) return error.Handshake;
            self.state = .ready;
            http.broadcast("{\"type\":\"mcp.updated\"}");
            return;
        }
        for (&self.requests) |*entry| {
            const pending = entry.* orelse continue;
            if (pending.id != id) continue;
            if (response.result) |result| pending.result = try json(heap, result);
            entry.* = null;
            pending.event.set(runtime);
            break;
        }
    }
};
pub fn poll() void {
    if (!lock.tryLock()) return;
    defer lock.unlock(runtime);
    for (&clients) |*slot| if (slot.*) |*peer| {
        peer.socket.drain(peer, 1) catch {
            peer.close();
            slot.* = null;
            http.broadcast("{\"type\":\"mcp.updated\"}");
        };
    };
}
pub fn connect(db: Db, a: Allocator, req: http.Request, authenticated: bool) !void {
    const name = try nameOf(req);
    const root = try files.directory(a, req);
    if (!authenticated) {
        const ticket = req.param("ticket") orelse return error.Invalid;
        _ = try db.query(a, "DELETE FROM client_tickets WHERE ticket=? AND name=? AND root=? AND expires>unixepoch() RETURNING 1", &.{ ticket, name, root });
    } else if (req.header("Origin") != null) return error.Invalid;
    lock.lockUncancelable(runtime);
    defer lock.unlock(runtime);
    const free = for (&clients) |*slot| {
        if (slot.* == null) break slot;
    } else return error.Conflict;
    const ownName = try heap.dupe(u8, name);
    errdefer heap.free(ownName);
    const ownRoot = try heap.dupe(u8, root);
    errdefer heap.free(ownRoot);
    var peer = Peer{ .name = ownName, .root = ownRoot, .socket = undefined };
    peer.socket = try Socket.upgrade(a, req);
    peer.socket.frame(1,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"opencode","version":"zig"}}}
    ) catch {
        peer.close();
        return;
    };
    free.* = peer;
}
pub fn names(a: Allocator, root: Text) ![]const Text {
    lock.lockUncancelable(runtime);
    defer lock.unlock(runtime);
    var result: std.ArrayList(Text) = .empty;
    for (&clients) |*slot| if (slot.*) |*peer| {
        if (peer.state == .ready and eq(root, peer.root)) try result.append(a, try a.dupe(u8, peer.name));
    };
    return result.items;
}
pub fn call(a: Allocator, root: Text, sid: Text, name: Text, tool: Text, args: Value) !Text {
    var pending = Pending{ .id = 0 };
    {
        lock.lockUncancelable(runtime);
        defer lock.unlock(runtime);
        const peer = for (&clients) |*slot| {
            if (slot.*) |*client| if (client.state == .ready and eq(client.root, root) and eq(client.name, name)) break client;
        } else return error.NoSuchServer;
        const entry = for (&peer.requests) |*item| {
            if (item.* == null) break item;
        } else return error.TooManyRequests;
        pending.id = next_id;
        next_id +%= 1;
        if (next_id < 3) next_id = 3;
        const request = if (tool.len == 0) try json(a, .{ .jsonrpc = "2.0", .id = pending.id, .method = "tools/list", .params = struct {}{} }) else try json(a, .{ .jsonrpc = "2.0", .id = pending.id, .method = "tools/call", .params = .{ .name = tool, .arguments = args, ._meta = .{ .@"ai.opencode/sessionID" = sid } } });
        try peer.socket.frame(1, request);
        entry.* = &pending;
    }
    pending.event.waitTimeout(runtime, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(60) } }) catch {
        lock.lockUncancelable(runtime);
        defer lock.unlock(runtime);
        for (&clients) |*slot| if (slot.*) |*peer| {
            for (&peer.requests) |*entry| if (entry.* == &pending) {
                entry.* = null;
            };
        };
    };
    const result = pending.result orelse return error.ClientDisconnected;
    defer heap.free(result);
    return a.dupe(u8, result);
}
