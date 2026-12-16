//! Browser v4 control channel. Attachment and dispatch run only on the HTTP loop.
const std = @import("std");
const http = @import("http.zig");
const Db = @import("../store/database.zig");
const Text = []const u8;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const heap = std.heap.page_allocator;
pub const prefix = "/api/rpc/experimental.browser/";
extern fn time(?*i64) i64;
const Attachment = struct {
    request: http.Request,
    session: Text,
    connection: Text,
    state: ?Text = null,
    tunnels: @import("tunnel.zig").Owner = .{},
    fn free(self: *Attachment) void {
        self.tunnels.deinit();
        heap.free(self.session);
        heap.free(self.connection);
        if (self.state) |state| heap.free(state);
    }
};
const Pending = struct {
    session: Text,
    connection: Text,
    id: Text,
    command: Text,
    deadline: i64,
    outcome: ?Text = null,
};
var attachments: [32]?Attachment = @splat(null);
var pending: [32]?Pending = @splat(null);
const Input = struct {
    sessionID: Text,
    connectionID: Text,
    version: ?u32 = null,
    requestID: ?Text = null,
    state: ?Value = null,
    outcome: ?Value = null,
};
fn eq(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}
fn encode(a: Allocator, v: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, v, .{});
}
fn find(sid: Text) ?*Attachment {
    for (&attachments) |*slot| if (slot.*) |*peer| {
        if (eq(peer.session, sid)) return peer;
    };
    return null;
}
pub fn available(sid: Text) bool {
    return find(sid) != null;
}
fn closed(_: *anyopaque, arg: ?*anyopaque) callconv(.c) void {
    const slot: *?Attachment = @ptrCast(@alignCast(arg.?));
    if (slot.*) |*peer| peer.free();
    slot.* = null;
}
fn event(a: Allocator, connection: Text, kind: Text, id: ?Text) !Text {
    return encode(a, .{ .type = "rpc.experimental.browser.control", .data = .{ .type = kind, .connectionID = connection, .version = 4, .requestID = id } });
}
fn attach(req: http.Request, a: Allocator, input: Input) !Text {
    if (input.version != 4 or input.connectionID.len == 0 or input.connectionID.len > 256) return error.Invalid;
    var free: ?*?Attachment = null;
    for (&attachments) |*slot| {
        if (slot.*) |peer| {
            if (eq(peer.session, input.sessionID)) {
                free = slot;
                break;
            }
        } else free = slot;
    }
    const slot = free orelse return error.Conflict;
    const data = try encode(a, .{ .type = "rpc.experimental.browser.control", .data = .{ .type = "attached", .connectionID = input.connectionID, .version = 4, .capabilities = .{"tunnel.ws.v1"} } });
    const sid = try heap.dupe(u8, input.sessionID);
    const connection = heap.dupe(u8, input.connectionID) catch |err| {
        heap.free(sid);
        return err;
    };
    if (slot.*) |*old| {
        old.request.onClose(null, null);
        old.request.reply(200, "{\"output\":\"replaced\"}");
        old.free();
    }
    slot.* = .{ .session = sid, .connection = connection, .request = req };
    req.onClose(closed, @ptrCast(slot));
    http.broadcast(data);
    return error.Deferred;
}
pub fn route(db: Db, a: Allocator, req: http.Request) !Text {
    const method = req.path[prefix.len..];
    const methods = [_]Text{ "attach", "state", "command", "result", "tunnel.ticket", "tunnel.grant", "tunnel.open", "tunnel.read", "tunnel.write", "tunnel.close" };
    for (methods) |known| {
        if (eq(method, known)) break;
    } else return error.UnknownMethod;
    const body = std.json.parseFromSliceLeaky(struct { input: Input }, a, req.body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
    const input = body.input;
    if (eq(method, "attach")) {
        _ = db.query(a, "SELECT 1 FROM sessions WHERE id=?", &.{input.sessionID}) catch |err| {
            if (err == error.NotFound) return error.MissingSession;
            return err;
        };
        return attach(req, a, input);
    }
    const peer = find(input.sessionID) orelse return error.NotFound;
    if (!eq(peer.connection, input.connectionID)) return error.Conflict;
    if (std.mem.startsWith(u8, method, "tunnel.")) return peer.tunnels.route(db, a, req, method);
    if (eq(method, "state")) {
        const state = input.state orelse return error.Invalid;
        if (state != .object) return error.Invalid;
        const data = try encode(heap, state);
        if (peer.state) |previous| heap.free(previous);
        peer.state = data;
        return "";
    }
    const request = input.requestID orelse return error.Invalid;
    for (&pending) |*slot| {
        const item = if (slot.*) |*value| value else continue;
        if (!eq(item.session, input.sessionID) or !eq(item.connection, input.connectionID) or !eq(item.id, request)) continue;
        if (eq(method, "command")) return item.command;
        if (!eq(method, "result")) return error.NotFound;
        if (item.outcome != null) return error.Conflict;
        const outcome = input.outcome orelse return error.Invalid;
        item.outcome = try encode(heap, outcome);
        return "";
    }
    return error.NotFound;
}
pub fn cancel(session: Text) void {
    for (&pending) |*slot| if (slot.*) |item| {
        if (eq(session, item.session)) {
            if (item.outcome) |result| heap.free(result);
            slot.* = null;
        }
    };
}
// Pending request strings live in the owning provider job's arena. Consume or
// cancel every slot before releasing the job, even when a window is replaced.
pub fn dispatch(db: Db, a: Allocator, sid: Text, requested: *?Text, action: Value) !?Text {
    if (requested.*) |id| {
        for (&pending) |*slot| if (slot.*) |item| {
            if (!eq(item.id, id)) continue;
            if (item.outcome) |result| {
                const copy = try a.dupe(u8, result);
                heap.free(result);
                slot.* = null;
                return copy;
            }
            if (find(sid)) |peer| {
                if (eq(peer.connection, item.connection) and time(null) < item.deadline) return null;
            }
            slot.* = null;
            http.broadcast(try event(a, item.connection, "cancel", id));
            return error.Disconnected;
        };
        return error.Disconnected;
    }
    const peer = find(sid) orelse return error.Disconnected;
    if (action != .object) return error.Invalid;
    const kind = action.object.get("type") orelse return error.Invalid;
    if (kind != .string) return error.Invalid;
    if (eq(kind.string, "tabs.list")) if (peer.state) |state| return try a.dupe(u8, state);
    const slot = for (&pending) |*entry| {
        if (entry.* == null) break entry;
    } else return error.Conflict;
    const id = try db.query(a, "SELECT 'req_'||lower(hex(randomblob(16)))", &.{});
    const notice = try event(a, peer.connection, "command", id);
    slot.* = .{ .id = id, .session = sid, .connection = try a.dupe(u8, peer.connection), .deadline = time(null) + 45, .command = try encode(a, .{ .output = .{ .action = action, .files = .{} } }) };
    requested.* = id;
    http.broadcast(notice);
    return null;
}

pub fn upgrade(a: Allocator, req: http.Request) !void {
    const peer = find(req.header("x-opencode-browser-session") orelse return error.Invalid) orelse return error.Invalid;
    if (!eq(peer.connection, req.header("x-opencode-browser-connection") orelse "")) return error.Invalid;
    try peer.tunnels.binary.upgrade(a, req);
}
pub fn poll() void {
    for (&attachments) |*slot| if (slot.*) |*peer| {
        peer.tunnels.binary.pump(&peer.tunnels) catch peer.tunnels.binary.close();
    };
}
