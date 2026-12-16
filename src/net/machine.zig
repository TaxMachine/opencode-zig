//! Machine inventory and path-bound read credentials. Never resolve a worker's
//! absolute path against the local filesystem, even when the worker is offline.
const std = @import("std");
const Db = @import("../store/database.zig");
const Request = @import("http.zig").Request;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const encoder = std.base64.url_safe_no_pad.Encoder;
pub const prefix = "/api/experimental/machine";
pub const read_path = prefix ++ "/file/read";
const Reach = struct { type: enum { url }, url: Text };
const Add = struct { name: Text, reach: []const Reach, replace: bool = false };

pub fn init(db: Db) !void {
    try db.exec("CREATE TEMP TABLE online_machines(name TEXT PRIMARY KEY,status TEXT)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS machine_identity(id INTEGER PRIMARY KEY,seed BLOB NOT NULL)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS machines(name TEXT PRIMARY KEY,worker BLOB UNIQUE,invite_hash TEXT,expires INTEGER,replace_key INTEGER)", &.{});
}
fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}
fn valid(name: Text) bool {
    if (name.len < 2 or name.len > 63 or !std.ascii.isLower(name[0]) or eq(name, "local")) return false;
    for (name) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-') return false;
    return true;
}
fn encoded(a: Allocator, bytes: Text) !Text {
    return encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}
fn encode(a: Allocator, value: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, value, .{});
}
fn timestamp(db: Db, a: Allocator) !i64 {
    return std.fmt.parseInt(i64, try db.query(a, "SELECT CAST(unixepoch('subsec')*1000 AS INTEGER)", &.{}), 10);
}
fn identity(io: std.Io, db: Db, a: Allocator) !Text {
    var seed: [32]u8 = undefined;
    try io.randomSecure(&seed);
    defer std.crypto.secureZero(u8, &seed);
    try db.insertBytes("INSERT OR IGNORE INTO machine_identity VALUES(1,?)", &.{}, &seed);
    const saved = try db.bytesAt(a, "SELECT seed FROM machine_identity WHERE id=1", &.{});
    if (saved.len != seed.len) return error.Database;
    const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(saved[0..32].*);
    return encoded(a, &pair.public_key.toBytes());
}
fn invite(io: std.Io, db: Db, a: Allocator, input: Add) !Text {
    if (!valid(input.name)) return error.Invalid;
    if (input.reach.len == 0) return error.NoTransport;
    for (input.reach) |reach| {
        const url = std.Uri.parse(reach.url) catch return error.Invalid;
        if (url.host == null or url.user != null or url.password != null) return error.Invalid;
        if (!eq(url.scheme, "https") and !eq(url.scheme, "http") and !eq(url.scheme, "ws") and !eq(url.scheme, "wss")) return error.Invalid;
    }
    const home = try identity(io, db, a);
    var secret: [32]u8 = undefined;
    try io.randomSecure(&secret);
    defer std.crypto.secureZero(u8, &secret);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&secret, &digest, .{});
    const expires = try timestamp(db, a) + 300000;
    const wire = try encode(a, .{ .v = 1, .home = home, .secret = try encoded(a, &secret), .expires = expires, .reach = input.reach });
    const join = try std.mem.concat(a, u8, &.{ "ocjoin_", try encoded(a, wire) });
    if (join.len > 4096) return error.Invalid;
    const result = try encode(a, .{ .data = .{ .name = input.name, .join = join, .expires = expires, .reach = input.reach } });
    _ = db.query(a,
        \\INSERT INTO machines(name,invite_hash,expires,replace_key) VALUES(?,?,?,?)
        \\ON CONFLICT(name) DO UPDATE SET invite_hash=excluded.invite_hash,expires=excluded.expires,replace_key=excluded.replace_key
        \\WHERE worker IS NULL OR excluded.replace_key=1 RETURNING name
    , &.{ input.name, try encoded(a, &digest), try std.fmt.allocPrint(a, "{d}", .{expires}), if (input.replace) "1" else "0" }) catch |err| if (err == error.NotFound) return error.Conflict else return err;
    return result;
}
fn decodedPath(a: Allocator, req: Request) !Text {
    const raw = try a.dupe(u8, req.param("path") orelse return error.Invalid);
    for (raw) |*ch| if (ch.* == '+') {
        ch.* = ' ';
    };
    const text = std.Uri.percentDecodeInPlace(raw);
    if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return error.Invalid;
    return text;
}
fn machineName(text: Text) !Text {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.Invalid;
    const name = text[0..colon];
    if (!valid(name)) {
        if (!std.mem.startsWith(u8, name, "wrk_") or name.len <= 4) return error.Invalid;
        for (name[4..]) |ch| if (!std.ascii.isAlphanumeric(ch)) return error.Invalid;
    }
    const path = text[colon + 1 ..];
    if (path.len == 0 or std.mem.startsWith(u8, path, "//")) return error.Invalid;
    if (path[0] == '/' or path[0] == '~' or path[0] == '\\') return name;
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '/' or path[2] == '\\')) return name;
    return error.Invalid;
}
fn mac(a: Allocator, auth: Text, path: Text, expires: Text) ![32]u8 {
    const body = try std.mem.concat(a, u8, &.{ "machine-read\x00", expires, "\x00", path });
    var result: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&result, body, auth);
    return result;
}
pub fn verify(db: Db, a: Allocator, req: Request, auth: Text) !bool {
    const ticket = req.param("ticket") orelse return false;
    const sep = std.mem.indexOfScalar(u8, ticket, '.') orelse return false;
    const expiry = ticket[0..sep];
    const expires = std.fmt.parseInt(i64, expiry, 10) catch return false;
    if (expires <= try timestamp(db, a)) return false;
    const signature = ticket[sep + 1 ..];
    if (signature.len != 43) return false;
    const expected = try encoded(a, &try mac(a, auth, try decodedPath(a, req), expiry));
    return std.crypto.timing_safe.eql([43]u8, expected[0..43].*, signature[0..43].*);
}
fn issue(db: Db, a: Allocator, auth: Text, path: Text) !Text {
    const expires = try timestamp(db, a) + 3600000;
    const stamp = try std.fmt.allocPrint(a, "{d}", .{expires});
    const signature = try encoded(a, &try mac(a, auth, path, stamp));
    var url: std.ArrayList(u8) = .empty;
    try url.appendSlice(a, read_path ++ "?path=");
    const hex = "0123456789ABCDEF";
    for (path) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "._~-", byte) != null) try url.append(a, byte) else try url.appendSlice(a, &.{ '%', hex[byte >> 4], hex[byte & 15] });
    }
    try url.appendSlice(a, "&ticket=");
    try url.appendSlice(a, stamp);
    try url.append(a, '.');
    try url.appendSlice(a, signature);
    return encode(a, .{ .data = .{ .url = url.items, .expires = expires } });
}
pub fn route(io: std.Io, db: Db, a: Allocator, req: Request, auth: Text) !Text {
    const config = try @import("../store/settings.zig").config(io, a, db);
    const enabled = try db.query(a, "SELECT coalesce(?->>'$.experimental.machines',0)", &.{config});
    if (!eq(enabled, "1")) return error.Forbidden;
    if (eq(req.path, prefix)) {
        if (req.method == .get) return db.query(a,
            \\SELECT json_object('data',json_group_array(json_object('id',name,'status',json(coalesce(status,json_object('type',CASE WHEN worker IS NULL THEN 'unpaired' ELSE 'offline' END))))))
            \\FROM (SELECT name,worker,status FROM machines LEFT JOIN online_machines USING(name) ORDER BY name)
        , &.{});
        if (req.method == .post) return invite(io, db, a, std.json.parseFromSliceLeaky(Add, a, req.body, .{}) catch return error.Invalid);
    }
    if (std.mem.startsWith(u8, req.path, prefix ++ "/file/")) {
        const path = try decodedPath(a, req);
        const name = try machineName(path);
        if (req.method == .post and eq(req.path, prefix ++ "/file/ticket")) return issue(db, a, auth, path);
        if (req.method != .get or (!eq(req.path, read_path) and !eq(req.path, prefix ++ "/file/list"))) return error.NotFound;
        _ = try db.query(a, "SELECT 1 FROM machines WHERE name=?", &.{name});
        return @import("machine_link.zig").files(a, req, name, path[name.len + 1 ..], !eq(req.path, read_path));
    }
    if (req.method == .post and std.mem.startsWith(u8, req.path, prefix ++ "/") and std.mem.endsWith(u8, req.path, "/update")) {
        const suffix = req.path[prefix.len + 1 ..];
        if (suffix.len <= "/update".len) return error.Invalid;
        const name = suffix[0 .. suffix.len - "/update".len];
        if (!valid(name)) return error.Invalid;
        _ = try db.query(a, "SELECT 1 FROM machines WHERE name=?", &.{name});
        return @import("machine_link.zig").update(a, req, name);
    }
    if (req.method == .delete and std.mem.startsWith(u8, req.path, prefix ++ "/")) {
        const name = req.path[prefix.len + 1 ..];
        if (!valid(name)) return error.Invalid;
        @import("machine_link.zig").disconnect(name);
        _ = try db.query(a, "DELETE FROM machines WHERE name=? RETURNING 1", &.{name});
        return "";
    }
    return error.NotFound;
}
