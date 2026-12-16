//! The WebSocket is only a carrier. Require a signed Noise transcript and
//! a paired worker key or current invite before publishing online status.
const std = @import("std");
const http = @import("http.zig");
const Db = @import("../store/database.zig");
const Socket = @import("socket.zig").Socket;
const Noise = @import("noise.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const heap = std.heap.page_allocator;
extern fn time(?*i64) i64;
var peers: [16]?Peer = @splat(null);

pub fn accept(io: std.Io, db: Db, a: Allocator, req: http.Request) !void {
    if (req.header("Origin") != null) return error.Invalid;
    const config = try @import("../store/settings.zig").config(io, a, db);
    const enabled = try db.query(a, "SELECT coalesce(?->>'$.experimental.machines',0)", &.{config});
    if (!std.mem.eql(u8, enabled, "1")) return error.Forbidden;
    const slot = for (&peers) |*entry| {
        if (entry.* == null) break entry;
    } else return error.Conflict;
    slot.* = .{ .io = io, .db = db, .socket = try Socket.upgrade(a, req), .deadline = time(null) + 15 };
}

fn authenticate(db: Db, a: Allocator, accepted: Noise.Handshake.Accepted) !Text {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    var key_buf: [43]u8 = undefined;
    const key = encoder.encode(&key_buf, &accepted.worker);
    const secret = accepted.secret orelse return db.query(a, "SELECT name FROM machines WHERE worker=?", &.{key});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&secret, &digest, .{});
    var hash_buf: [43]u8 = undefined;
    const hash = encoder.encode(&hash_buf, &digest);
    const name = try db.query(a,
        \\UPDATE machines SET invite_hash=NULL WHERE invite_hash=? AND expires>unixepoch('subsec')*1000
        \\AND (worker IS NULL OR replace_key=1) RETURNING name
    , &.{hash});
    _ = try db.query(a, "UPDATE machines SET worker=?,expires=NULL,replace_key=0 WHERE name=? RETURNING 1", &.{ key, name });
    disconnect(name);
    return name;
}

const Peer = struct {
    io: std.Io,
    db: Db,
    socket: Socket,
    deadline: i64,
    phase: enum { first, third, hello, online } = .first,
    handshake: Noise.Handshake = undefined,
    send: Noise.Cipher = undefined,
    recv: Noise.Cipher = undefined,
    name: Text = "",
    home: Text = "",
    mux: bool = false,
    settings_received: bool = false,
    credit: u32 = 256 * 1024,
    sequence: u32 = 0,
    pending: [8]Slot = @splat(null),
    fragments: std.ArrayList(u8) = .empty,

    fn close(self: *Peer) void {
        if (self.phase == .online) {
            self.db.exec("DELETE FROM online_machines WHERE name=?", &.{self.name}) catch {};
            http.broadcast("{\"type\":\"machine.updated\"}");
        }
        for (&self.pending) |*slot| fail(slot, 503);
        self.socket.close();
        heap.free(self.name);
        heap.free(self.home);
        self.fragments.deinit(heap);
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
    pub fn receive(self: *Peer, data: Text) !void {
        var arena = std.heap.ArenaAllocator.init(heap);
        defer arena.deinit();
        const a = arena.allocator();
        switch (self.phase) {
            .first => {
                const seed = try self.db.bytesAt(a, "SELECT seed FROM machine_identity WHERE id=1", &.{});
                if (seed.len != 32) return error.Invalid;
                const identity = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed[0..32].*);
                const response = try self.handshake.respond(self.io, identity, data);
                try self.socket.frame(2, &response);
                self.phase = .third;
            },
            .third => {
                const accepted = try self.handshake.finish(data);
                std.crypto.secureZero(u8, std.mem.asBytes(&self.handshake));
                const name = try authenticate(self.db, a, accepted);
                disconnect(name);
                self.name = try heap.dupe(u8, name);
                self.send = accepted.send;
                self.recv = accepted.receive;
                const welcome = try a.alloc(u8, name.len + 16);
                self.send.seal(welcome, name, "");
                try self.socket.frame(2, welcome);
                self.phase = .hello;
            },
            .hello, .online => {
                if (data.len < 17 or data.len > 65535) return error.Invalid;
                const frame = try a.alloc(u8, data.len - 16);
                try self.recv.open(frame, data, "");
                if (self.mux) return self.control(a, frame);
                if (frame[0] > 1 or self.fragments.items.len + frame.len > 2097152) return error.Invalid;
                try self.fragments.appendSlice(heap, frame[1..]);
                if (frame[0] == 1) return;
                defer self.fragments.clearRetainingCapacity();
                if (self.phase == .hello) try self.hello(a, self.fragments.items) else try handleMessage(self, a, self.fragments.items);
            },
        }
    }
    fn transmit(self: *Peer, a: Allocator, plain: Text) !void {
        const encrypted = try a.alloc(u8, plain.len + 16);
        var cipher = self.send;
        cipher.seal(encrypted, plain, "");
        try self.socket.frame(2, encrypted);
        self.send = cipher;
    }
    // Protocol 4 keeps the initial hello on the legacy carrier. Subsequent
    // control messages use channel 1, with byte credit in both directions.
    fn control(self: *Peer, a: Allocator, frame: Text) !void {
        if (frame.len < 5) return error.Invalid;
        const channel = std.mem.readInt(u32, frame[1..5], .big);
        const payload = frame[5..];
        if (frame[0] == 0x10) {
            if (channel != 0 or self.settings_received) return error.Invalid;
            const settings = try std.json.parseFromSliceLeaky(struct { version: u8, controlCredit: u32, channels: []const Text }, a, payload, .{ .ignore_unknown_fields = true });
            if (settings.version != 1 or settings.controlCredit < 262144) return error.Invalid;
            self.credit = try std.math.add(u32, self.credit, settings.controlCredit - 262144);
            self.settings_received = true;
            return;
        }
        if (channel != 1) return error.Invalid;
        if (frame[0] == 0x50) {
            if (payload.len != 4) return error.Invalid;
            const increment = std.mem.readInt(u32, payload[0..4], .big);
            if (increment == 0) return error.Invalid;
            self.credit = try std.math.add(u32, self.credit, increment);
            return;
        }
        if (frame[0] != 0x40 and frame[0] != 0x42) return error.Invalid;
        if (self.fragments.items.len + payload.len > 2097152) return error.Invalid;
        try self.fragments.appendSlice(heap, payload);
        if (payload.len != 0) {
            var credit_frame = [_]u8{ 0x50, 0, 0, 0, 1, 0, 0, 0, 0 };
            std.mem.writeInt(u32, credit_frame[5..9], @intCast(payload.len), .big);
            try self.transmit(a, &credit_frame);
        }
        if (frame[0] == 0x40) return;
        defer self.fragments.clearRetainingCapacity();
        try handleMessage(self, a, self.fragments.items);
    }
    fn hello(self: *Peer, a: Allocator, data: Text) !void {
        const Hello = struct { type: Text, protocol: u8, os: Text, arch: Text, home: Text, instance: Text, processes: []const std.json.Value, version: ?Text = null };
        const message = try std.json.parseFromSliceLeaky(Hello, a, data, .{ .ignore_unknown_fields = true });
        if (!std.mem.eql(u8, message.type, "hello") or (message.protocol != 3 and message.protocol != 4)) return error.Invalid;
        if (!std.fs.path.isAbsolute(message.home) and !std.fs.path.isAbsoluteWindows(message.home)) return error.Invalid;
        self.home = try heap.dupe(u8, message.home);
        const status = try std.json.Stringify.valueAlloc(a, .{ .type = "online", .os = message.os, .arch = message.arch, .version = message.version }, .{ .emit_null_optional_fields = false });
        try self.db.exec("INSERT INTO online_machines VALUES(?,?)", &.{ self.name, status });
        self.mux = message.protocol == 4;
        if (self.mux) try self.transmit(a, "\x10\x00\x00\x00\x00" ++
            \\{"version":1,"controlCredit":524288,"channels":[]}
        );
        self.phase = .online;
        http.broadcast("{\"type\":\"machine.updated\"}");
    }
};
pub fn disconnect(name: Text) void {
    for (&peers) |*slot| if (slot.*) |*peer| {
        if (!std.mem.eql(u8, peer.name, name)) continue;
        peer.close();
        slot.* = null;
    };
}
pub fn poll() void {
    for (&peers) |*slot| if (slot.*) |*peer| {
        if (peer.phase != .online and time(null) >= peer.deadline) {
            peer.close();
            slot.* = null;
            continue;
        }
        for (&peer.pending) |*request| if (request.*) |*item| {
            if (time(null) >= item.deadline) {
                fail(request, if (item.stage == .update) 503 else 504);
                continue;
            }
            if (item.paused and item.request.buffered() < 131072) {
                var arena = std.heap.ArenaAllocator.init(heap);
                defer arena.deinit();
                item.paused = false;
                sendRequest(peer, arena.allocator(), item) catch fail(request, 503);
            }
        };
        peer.socket.drain(peer, 2) catch {
            peer.close();
            slot.* = null;
        };
    };
}

const Range = @import("../store/blobs.zig").Range;
const Pending = struct {
    request: http.Request,
    id: u32,
    path: Text,
    stage: enum { list, probe, read, update },
    deadline: i64,
    range: Range = .{ .start = 0, .end = 1 },
    size: usize = 0,
    modified: f64 = 0,
    sent: usize = 0,
    paused: bool = false,
    partial: bool = false,

    fn release(self: *Pending) void {
        heap.free(self.path);
    }
};
const Slot = ?Pending;
fn cancelled(_: *anyopaque, arg: ?*anyopaque) callconv(.c) void {
    const slot: *Slot = @ptrCast(@alignCast(arg.?));
    if (slot.*) |*pending| pending.release();
    slot.* = null;
}
fn finish(slot: *Slot, status: c_int, data: Text, mime: [*:0]const u8) void {
    const pending = if (slot.*) |*item| item else return;
    pending.request.onClose(null, null);
    if (pending.sent != 0) pending.request.endFile(status == 200) else pending.request.respond(status, data, mime);
    pending.release();
    slot.* = null;
}
fn fail(slot: *Slot, status: c_int) void {
    finish(slot, status, "{}", "application/json");
}

pub fn files(a: Allocator, req: http.Request, name: Text, written: Text, list: bool) !Text {
    const peer = try online(name);
    const slot = try vacant(peer);
    const path = if (written[0] == '~') try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, peer.home, "/\\"), written[1..] }) else written;
    if (path.len > 8192 or std.mem.startsWith(u8, path, "\\\\")) return error.Invalid;
    slot.* = .{ .request = req, .id = 0, .stage = if (list) .list else .probe, .path = try heap.dupe(u8, path), .deadline = time(null) + 30 };
    sendRequest(peer, a, &slot.*.?) catch |err| {
        cancelled(req.handle, slot);
        return err;
    };
    req.onClose(cancelled, slot);
    return error.Deferred;
}

fn sendRequest(peer: *Peer, a: Allocator, pending: *Pending) !void {
    peer.sequence +%= 1;
    pending.id = peer.sequence;
    const range = pending.range;
    const read = .{ .offset = range.start + pending.sent, .length = @min(262144, range.end - range.start - pending.sent) };
    const message = try std.json.Stringify.valueAlloc(a, .{ .type = "fs", .req = pending.id, .call = if (pending.stage == .list) @as(Text, "list") else "read", .path = pending.path, .range = if (pending.stage == .list) null else @as(?@TypeOf(read), read) }, .{ .emit_null_optional_fields = false });
    try sendControl(peer, a, message);
}
fn sendControl(peer: *Peer, a: Allocator, message: Text) !void {
    const prefix: Text = if (peer.mux) "\x42\x00\x00\x00\x01" else "\x00";
    const plain = try std.mem.concat(a, u8, &.{ prefix, message });
    if (plain.len > 65519) return error.Invalid;
    if (peer.mux and message.len > peer.credit) return error.Conflict;
    try peer.transmit(a, plain);
    if (peer.mux) peer.credit -= @intCast(message.len);
}
const Entry = struct {
    path: Text,
    type: Text,
    fn less(_: void, left: Entry, right: Entry) bool {
        if (!std.mem.eql(u8, left.type, right.type)) return std.mem.eql(u8, left.type, "directory");
        return std.mem.lessThan(u8, left.path, right.path);
    }
};
fn listing(peer: *Peer, a: Allocator, slot: *Slot, result: std.json.Value) !void {
    if (result != .array) return error.Invalid;
    var entries: std.ArrayList(Entry) = .empty;
    const dir = std.mem.trimEnd(u8, slot.*.?.path, "/\\");
    for (result.array.items) |item| {
        if (item != .object) return error.Invalid;
        const name = item.object.get("name") orelse return error.Invalid;
        const kind = item.object.get("type") orelse return error.Invalid;
        if (name != .string or kind != .string) return error.Invalid;
        if (!std.mem.eql(u8, kind.string, "directory") and !std.mem.eql(u8, kind.string, "file")) continue;
        if (name.string.len == 0 or std.mem.indexOfAny(u8, name.string, "/\\\x00") != null or std.mem.eql(u8, name.string, ".") or std.mem.eql(u8, name.string, "..")) return error.Invalid;
        const path = try std.fmt.allocPrint(a, "{s}:{s}/{s}", .{ peer.name, dir, name.string });
        try entries.append(a, .{ .path = path, .type = kind.string });
    }
    std.mem.sort(Entry, entries.items, {}, Entry.less);
    finish(slot, 200, try std.json.Stringify.valueAlloc(a, .{ .data = entries.items }, .{}), "application/json");
}
const ReadResult = struct { info: struct { type: Text, size: usize, mtimeMs: f64 }, bytes: Text };
fn readResult(peer: *Peer, a: Allocator, slot: *Slot, value: std.json.Value) !void {
    const result = try std.json.parseFromValueLeaky(ReadResult, a, value, .{ .ignore_unknown_fields = true });
    const pending = &slot.*.?;
    const req = pending.request;
    const size = result.info.size;
    if (!std.mem.eql(u8, result.info.type, "file")) return fail(slot, 409);
    if (pending.stage == .probe) {
        pending.size = size;
        pending.modified = result.info.mtimeMs;
        const tag = try std.fmt.allocPrintSentinel(a, "\"{d}-{d}\"", .{ size, pending.modified }, 0);
        req.addHeader("ETag", tag.ptr);
        req.addHeader("Accept-Ranges", "bytes");
        var date_buffer: [64]u8 = undefined;
        const modified = try httpDate(pending.modified, &date_buffer);
        req.addHeader("Last-Modified", modified.ptr);
        req.addHeader("X-Content-Type-Options", "nosniff");
        if (req.header("If-None-Match")) |tags| {
            var iter = std.mem.splitScalar(u8, tags, ',');
            while (iter.next()) |raw| {
                const token = std.mem.trim(u8, raw, " \t");
                const normalized = if (std.mem.startsWith(u8, token, "W/")) token[2..] else token;
                if (std.mem.eql(u8, normalized, tag) or std.mem.eql(u8, token, "*")) return finish(slot, 304, "", mediaType(pending.path));
            }
        } else if (std.mem.eql(u8, req.header("If-Modified-Since") orelse "", modified)) {
            return finish(slot, 304, "", mediaType(pending.path));
        }
        const validator = req.header("If-Range") orelse tag;
        const matches = std.mem.eql(u8, validator, tag) or std.mem.eql(u8, validator, modified);
        pending.range = .{ .start = 0, .end = size };
        if (if (matches) req.header("Range") else null) |raw| {
            pending.partial = true;
            pending.range = @import("../store/blobs.zig").byteRange(raw, size) catch {
                req.addHeader("Content-Range", (try std.fmt.allocPrintSentinel(a, "bytes */{d}", .{size}, 0)).ptr);
                return fail(slot, 416);
            };
        }
        if (size == 0) return finish(slot, 200, "", mediaType(pending.path));
        pending.stage = .read;
    } else {
        if (size != pending.size or result.info.mtimeMs != pending.modified) return fail(slot, 409);
        const decoder = std.base64.standard.Decoder;
        const length = try decoder.calcSizeForSlice(result.bytes);
        if (length == 0 or length > @min(262144, pending.range.end - pending.range.start - pending.sent)) return error.Invalid;
        const dest = try a.alloc(u8, length);
        try decoder.decode(dest, result.bytes);
        if (pending.sent == 0) {
            const partial = pending.partial;
            const range = pending.range;
            if (partial) {
                const header = try std.fmt.allocPrintSentinel(a, "bytes {d}-{d}/{d}", .{ range.start, range.end - 1, size }, 0);
                req.addHeader("Content-Range", header.ptr);
            }
            const total = try std.fmt.allocPrintSentinel(a, "{d}", .{range.end - range.start}, 0);
            req.startFile(if (partial) 206 else 200, total.ptr, mediaType(pending.path));
        }
        pending.sent += length;
        try req.sendFileChunk(dest);
        if (pending.sent == pending.range.end - pending.range.start) return finish(slot, 200, "", "application/octet-stream");
    }
    // Never request more remote bytes while the HTTP consumer is lagging.
    pending.deadline = time(null) + 30;
    pending.paused = req.buffered() >= 262144;
    if (!pending.paused) try sendRequest(peer, a, pending);
}
fn handleMessage(peer: *Peer, a: Allocator, data: Text) !void {
    const Reply = struct { type: Text, req: ?u32 = null, ok: ?bool = null, result: std.json.Value = .null, @"error": ?struct { kind: Text } = null };
    const reply = try std.json.parseFromSliceLeaky(Reply, a, data, .{ .ignore_unknown_fields = true });
    const updating = std.mem.eql(u8, reply.type, "update");
    if (!updating and !std.mem.eql(u8, reply.type, "fs")) return;
    for (&peer.pending) |*slot| {
        const pending = slot.* orelse continue;
        if (pending.paused or reply.req != pending.id or updating != (pending.stage == .update)) continue;
        if (updating) return updateResult(peer, a, slot, data);
        if (reply.ok != true) {
            const kind = if (reply.@"error") |detail| detail.kind else "failed";
            return fail(slot, if (std.mem.eql(u8, kind, "not_found")) 404 else 409);
        }
        if (pending.stage == .list) return listing(peer, a, slot, reply.result);
        return readResult(peer, a, slot, reply.result);
    }
}

fn online(name: Text) !*Peer {
    for (&peers) |*entry| {
        const peer = if (entry.*) |*candidate| candidate else continue;
        if (peer.phase == .online and std.mem.eql(u8, name, peer.name)) return peer;
    }
    return error.NoTransport;
}
fn vacant(peer: *Peer) !*Slot {
    for (&peer.pending) |*entry| if (entry.* == null) return entry;
    return error.Conflict;
}
const Update = struct {
    version: Text = "0.2.0",
    mode: enum { drain, force } = .drain,
};

pub fn update(a: Allocator, req: http.Request, name: Text) !Text {
    const input = std.json.parseFromSliceLeaky(Update, a, req.body, .{}) catch return error.Invalid;
    var parts = std.mem.splitScalar(u8, input.version, '.');
    for (0..3) |_| {
        const part = parts.next() orelse return error.Invalid;
        if (part.len == 0 or (part.len > 1 and part[0] == '0')) return error.Invalid;
        for (part) |byte| if (!std.ascii.isDigit(byte)) return error.Invalid;
    }
    if (parts.next() != null) return error.Invalid;
    const peer = try online(name);
    const slot = try vacant(peer);
    for (peer.pending) |entry| {
        if (entry) |pending| if (pending.stage == .update) return error.Conflict;
    }
    peer.sequence +%= 1;
    const message = try std.json.Stringify.valueAlloc(a, .{
        .type = "update",
        .req = peer.sequence,
        .version = input.version,
        .mode = input.mode,
    }, .{});
    const version = try heap.dupe(u8, input.version);
    sendControl(peer, a, message) catch |err| {
        heap.free(version);
        return err;
    };
    slot.* = .{ .request = req, .id = peer.sequence, .stage = .update, .path = version, .deadline = time(null) + 30 };
    req.onClose(cancelled, slot);
    return error.Deferred;
}

fn updateResult(peer: *Peer, a: Allocator, slot: *Slot, data: Text) !void {
    const Reply = struct {
        ok: bool,
        state: ?enum { downloading, draining, restarting, @"up-to-date" } = null,
        runningProcesses: ?u32 = null,
        activeForwards: ?u32 = null,
        message: ?Text = null,
        reason: ?Text = null,
    };
    const reply = try std.json.parseFromSliceLeaky(Reply, a, data, .{ .ignore_unknown_fields = true });
    if (!reply.ok) {
        const detail = reply.message orelse reply.reason orelse "Worker refused update";
        const body = try std.json.Stringify.valueAlloc(a, .{ .message = detail, .resource = peer.name }, .{});
        return finish(slot, 409, body, "application/json");
    }
    const result = .{
        .machine = peer.name,
        .version = slot.*.?.path,
        .state = reply.state orelse return fail(slot, 503),
        .runningProcesses = reply.runningProcesses,
        .activeForwards = reply.activeForwards,
    };
    const body = try std.json.Stringify.valueAlloc(a, .{ .data = result }, .{ .emit_null_optional_fields = false });
    finish(slot, 200, body, "application/json");
}

const dates = @cImport({
    @cInclude("time.h");
});
fn httpDate(milliseconds: f64, buffer: *[64]u8) ![:0]const u8 {
    if (!std.math.isFinite(milliseconds) or @abs(milliseconds) > 253402300799999) return error.Invalid;
    const seconds: dates.time_t = @intFromFloat(@floor(milliseconds / 1000));
    var utc: dates.struct_tm = undefined;
    if (dates.gmtime_r(&seconds, &utc) == null) return error.Invalid;
    const n = dates.strftime(buffer, buffer.len, "%a, %d %b %Y %H:%M:%S GMT", &utc);
    if (n == 0) return error.Invalid;
    return buffer[0..n :0];
}

fn mediaType(path: Text) [*:0]const u8 {
    const ext = std.fs.path.extension(path);
    const types = .{
        .{ ".png", "image/png" },                 .{ ".jpeg", "image/jpeg" },       .{ ".jpg", "image/jpeg" },
        .{ ".gif", "image/gif" },                 .{ ".webp", "image/webp" },       .{ ".avif", "image/avif" },
        .{ ".mp4", "video/mp4" },                 .{ ".webm", "video/webm" },       .{ ".mov", "video/quicktime" },
        .{ ".mp3", "audio/mpeg" },                .{ ".wav", "audio/wav" },         .{ ".ogg", "audio/ogg" },
        .{ ".m4a", "audio/mp4" },                 .{ ".flac", "audio/flac" },       .{ ".pdf", "application/pdf" },
        .{ ".txt", "text/plain; charset=utf-8" }, .{ ".json", "application/json" },
    };
    inline for (types) |pair| if (std.ascii.eqlIgnoreCase(ext, pair[0])) return pair[1];
    return "application/octet-stream";
}
