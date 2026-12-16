const std = @import("std");
const Db = @import("database.zig");
const http = @import("../net/http.zig");
const discovery = @import("discovery.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const Handle = *anyopaque;
extern fn curl_easy_init() ?Handle;
extern fn curl_easy_cleanup(Handle) void;
extern fn curl_easy_setopt(Handle, c_int, ...) c_int;
extern fn curl_easy_perform(Handle) c_int;
extern fn curl_easy_getinfo(Handle, c_int, ...) c_int;
extern fn curl_slist_append(?Handle, [*:0]const u8) ?Handle;
extern fn curl_slist_free_all(?Handle) void;
extern fn time(?*i64) i64;
const client_id = "opencode-cli";
const Token = struct { access_token: Text, refresh_token: ?Text = null, expires_in: i64, org_id: ?Text = null };
const Device = struct { device_code: Text, user_code: Text, verification_uri_complete: Text, expires_in: i64, interval: i64 = 5 };
const Value = struct { type: Text, key: ?Text = null, access: ?Text = null, refresh: ?Text = null, expires: ?i64 = null, methodID: ?Text = null, metadata: ?std.json.Value = null };
const Create = struct { integrationID: Text, id: ?Text = null, label: ?Text = null, activate: bool = true, value: Value };
pub fn eq(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}
fn json(a: Allocator, input: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, input, .{});
}
fn parse(comptime T: type, a: Allocator, body: Text) !T {
    return std.json.parseFromSliceLeaky(T, a, body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
}
fn now() i64 {
    return time(null) * 1000;
}
pub var changed = false;

pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS accounts(id TEXT PRIMARY KEY,provider TEXT NOT NULL,label TEXT NOT NULL,active INTEGER NOT NULL,value TEXT NOT NULL)", &.{});
    try db.exec("CREATE UNIQUE INDEX IF NOT EXISTS current_account ON accounts(provider) WHERE active=1", &.{});
    try db.exec("CREATE TEMP TABLE device_attempt(id TEXT PRIMARY KEY,code TEXT,status TEXT,expires INTEGER,interval INTEGER,due INTEGER)", &.{});
}
pub fn keys(db: Db, a: Allocator) !Text {
    return db.query(a, "SELECT json_group_object(provider,json_object('key',coalesce(value->>'key',value->>'access'))) FROM accounts WHERE active=1", &.{});
}
fn save(db: Db, a: Allocator, create: Create) !Text {
    const v = create.value;
    const key = if (eq(v.type, "key")) v.key else if (eq(v.type, "oauth") and v.refresh != null and v.expires != null) v.access else null;
    const secret = key orelse return error.Invalid;
    if (secret.len == 0 or std.mem.indexOfAny(u8, secret, "\r\n\x00") != null) return error.Invalid;
    const id = create.id orelse try db.query(a, "SELECT 'cred_'||lower(hex(randomblob(16)))", &.{});
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    if (create.activate) try db.exec("UPDATE accounts SET active=0 WHERE provider=?", &.{create.integrationID});
    try db.exec("INSERT INTO accounts SELECT ?1,?2,?3,NOT EXISTS(SELECT 1 FROM accounts WHERE provider=?2 AND active=1),?4", &.{ id, create.integrationID, create.label orelse create.integrationID, try json(a, v) });
    try db.exec("COMMIT", &.{});
    changed = true;
    return id;
}
const Buffer = struct {
    a: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    limit: usize = 65536,
    fn write(ptr: [*]const u8, size: usize, count: usize, self: *Buffer) callconv(.c) usize {
        const n = size * count;
        if (n > self.limit -| self.bytes.items.len) return 0;
        self.bytes.appendSlice(self.a, ptr[0..n]) catch return 0;
        return n;
    }
};
fn console() Text {
    return discovery.env("ZIG_CONSOLE_URL") orelse "https://opencode.ai/console";
}
fn post(a: Allocator, endpoint: Text, input: anytype) !Text {
    const url = try std.fmt.allocPrintSentinel(a, "{s}/auth/device/{s}", .{ console(), endpoint }, 0);
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://127.0.0.1:")) return error.Invalid;
    const handle = curl_easy_init() orelse return error.OutOfMemory;
    defer curl_easy_cleanup(handle);
    const headers = curl_slist_append(null, "Content-Type: application/json") orelse return error.OutOfMemory;
    defer curl_slist_free_all(headers);
    var response = Buffer{ .a = a };
    const payload = try a.dupeZ(u8, try json(a, input));
    if (curl_easy_setopt(handle, 10002, url.ptr) != 0 or curl_easy_setopt(handle, 10023, headers) != 0 or
        curl_easy_setopt(handle, 10015, payload.ptr) != 0 or curl_easy_setopt(handle, 20011, &Buffer.write) != 0 or
        curl_easy_setopt(handle, 10001, &response) != 0 or curl_easy_setopt(handle, 13, @as(c_long, 10)) != 0 or curl_easy_perform(handle) != 0) return error.OAuthUnavailable;
    return response.bytes.items;
}
// Rotated tokens keep the workspace the sign-in chose; only a token naming a
// different organization replaces it.
fn tokenValue(a: Allocator, token: Token, previous: ?Text, org: ?Text) !Value {
    if (token.expires_in <= 0 or token.expires_in > 315360000) return error.Invalid;
    return .{ .type = "oauth", .methodID = "device", .access = token.access_token, .refresh = token.refresh_token orelse previous orelse return error.Invalid, .expires = now() + token.expires_in * 1000, .metadata = if (org) |id| try parse(std.json.Value, a, try json(a, .{ .orgID = id, .orgName = id })) else null };
}
pub fn refresh(db: Db, a: Allocator, provider: Text) !void {
    if (!eq(provider, "opencode")) return;
    const saved = db.query(a, "SELECT value FROM accounts WHERE active=1 AND provider=? AND value->>'type'='oauth' AND (value->>'expires')<=unixepoch()*1000+30000", &.{provider}) catch |err| if (err == error.NotFound) return else return err;
    const current = try parse(Value, a, saved);
    if (!eq(current.methodID orelse "", "device")) return error.UnsupportedModel;
    const result = try post(a, "token", .{ .client_id = client_id, .grant_type = "refresh_token", .refresh_token = current.refresh });
    const updated = try tokenValue(a, try parse(Token, a, result), current.refresh, tokenOrg(current, (parse(Token, a, result) catch unreachable).org_id));
    try db.exec("UPDATE accounts SET value=? WHERE provider=? AND active=1 AND value=?", &.{ try json(a, updated), provider, saved });
    changed = true;
}
fn begin(db: Db, a: Allocator) !Text {
    const device = try parse(Device, a, try post(a, "code", .{ .client_id = client_id, .supports_org_scope = true }));
    const id = try db.query(a, "SELECT 'attempt_'||lower(hex(randomblob(16)))", &.{});
    const created = now();
    const expires = created + std.math.clamp(device.expires_in, 1, 3600) * 1000;
    const interval = std.math.clamp(device.interval, 1, 120) * 1000;
    const link = device.verification_uri_complete;
    // verification_uri_complete is path-absolute ("/console/device?..."), so it
    // replaces the console base's path instead of appending to it.
    const url = if (std.mem.startsWith(u8, link, "/")) blk: {
        const base = console();
        const scheme = std.mem.indexOf(u8, base, "://") orelse return error.Invalid;
        const host_end = std.mem.indexOfScalarPos(u8, base, scheme + 3, '/') orelse base.len;
        break :blk try fmt(a, "{s}{s}", .{ base[0..host_end], link });
    } else link;
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://127.0.0.1:")) return error.Invalid;
    try db.exec("DELETE FROM device_attempt WHERE expires<unixepoch()*1000", &.{});
    try db.exec("INSERT INTO device_attempt VALUES(?,?,'pending',?,?,?)", &.{ id, device.device_code, try fmt(a, "{d}", .{expires}), try fmt(a, "{d}", .{interval}), try fmt(a, "{d}", .{created + interval}) });
    return json(a, .{ .data = .{ .attemptID = id, .url = url, .instructions = try fmt(a, "Enter code: {s}", .{device.user_code}), .mode = "auto", .time = .{ .created = created, .expires = expires } } });
}
fn poll(db: Db, a: Allocator, id: Text) !Text {
    const row = try db.query(a, "SELECT json_object('status',status,'code',code,'expires',expires,'due',due) FROM device_attempt WHERE id=?", &.{id});
    const state = try parse(struct { status: Text, code: ?Text, expires: i64, due: i64 }, a, row);
    var status = state.status;
    if (eq(status, "pending")) {
        if (now() >= state.expires) status = "expired" else if (now() >= state.due) {
            try db.exec("UPDATE device_attempt SET due=unixepoch()*1000+interval WHERE id=?", &.{id});
            const result = try post(a, "token", .{ .client_id = client_id, .device_code = state.code, .grant_type = "urn:ietf:params:oauth:grant-type:device_code" });
            const reply = try parse(struct { @"error": ?Text = null }, a, result);
            if (reply.@"error") |reason| {
                if (eq(reason, "slow_down")) try db.exec("UPDATE device_attempt SET interval=interval+5000,due=due+5000 WHERE id=?", &.{id}) else if (!eq(reason, "authorization_pending")) status = "failed";
            } else {
                const token = try parse(Token, a, result);
                const v = try tokenValue(a, token, null, token.org_id orelse firstOrg(a, token.access_token));
                _ = try save(db, a, .{ .integrationID = "opencode", .value = v });
                status = "complete";
            }
        }
        if (!eq(status, "pending")) try db.exec("UPDATE device_attempt SET status=?,code=NULL WHERE id=?", &.{ status, id });
    }
    return json(a, .{ .data = .{ .status = status } });
}
const entry = "json_object('id',id,'integrationID',provider,'active',json(ifnull(case when active=1 then 'true' end,'false')),'label',label,'method',value->>'type','type','credential')";
fn accounts(db: Db, a: Allocator, req: http.Request) !Text {
    if (eq(req.path, "/api/credential")) {
        if (req.method == .get) return db.query(a, "SELECT json_object('data',json_group_array(" ++ entry ++ ")) FROM accounts", &.{});
        if (req.method != .post) return error.NotFound;
        const id = try save(db, a, try parse(Create, a, req.body));
        return db.query(a, "SELECT json_object('data'," ++ entry ++ ") FROM accounts WHERE id=?", &.{id});
    }
    var parts = std.mem.splitScalar(u8, req.path["/api/credential/".len..], '/');
    const id = parts.next() orelse return error.Invalid;
    const provider = try db.query(a, "SELECT provider FROM accounts WHERE id=?", &.{id});
    if (req.method == .patch) {
        const input = try parse(struct { label: Text }, a, req.body);
        try db.exec("UPDATE accounts SET label=? WHERE id=?", &.{ input.label, id });
    } else if (req.method == .delete or (req.method == .post and eq(parts.rest(), "activate"))) {
        try db.exec("BEGIN", &.{});
        errdefer db.exec("ROLLBACK", &.{}) catch {};
        if (req.method == .delete) {
            try db.exec("DELETE FROM accounts WHERE id=?", &.{id});
            try db.exec("UPDATE accounts SET active=1 WHERE id=(SELECT id FROM accounts WHERE provider=? ORDER BY active DESC,rowid DESC LIMIT 1)", &.{provider});
        } else {
            try db.exec("UPDATE accounts SET active=0 WHERE provider=?", &.{provider});
            try db.exec("UPDATE accounts SET active=1 WHERE id=?", &.{id});
        }
        try db.exec("COMMIT", &.{});
    } else return error.NotFound;
    changed = true;
    return "";
}
fn info(db: Db, a: Allocator, id: Text, name: Text) !std.json.Value {
    const connections = try db.query(a, "SELECT json_group_array(" ++ entry ++ ") FROM accounts WHERE provider=? ORDER BY active DESC", &.{id});
    const key = .{ .type = "key", .label = "API key" };
    const methods = if (eq(id, "opencode")) try json(a, .{ key, .{ .type = "oauth", .id = "device", .label = "Sign in with OpenCode" } }) else try json(a, .{key});
    return parse(std.json.Value, a, try db.query(a, "SELECT json_object('id',?,'name',?,'methods',json(?),'connections',json(?))", &.{ id, name, methods, connections }));
}
pub fn route(db: Db, a: Allocator, req: http.Request, models: anytype) !Text {
    if (std.mem.startsWith(u8, req.path, "/api/credential")) return accounts(db, a, req);
    if (eq(req.path, "/api/integration")) {
        var list: std.ArrayList(std.json.Value) = .empty;
        for (models.providers) |p| {
            if (eq(p.id, "opencode-go")) continue; // Go rides the OpenCode integration itself
            try list.append(a, try info(db, a, p.id, p.name));
        }
        for (@import("../model/catalog.zig").builtin) |item| {
            if (eq(item.id, "opencode-go")) continue;
            for (models.providers) |p| {
                if (eq(p.id, item.id)) break;
            } else try list.append(a, try info(db, a, item.id, item.id));
        }
        return json(a, .{ .data = list.items });
    }
    var parts = std.mem.splitScalar(u8, req.path["/api/integration/".len..], '/');
    const id = parts.next() orelse return error.Invalid;
    const tail = parts.rest();
    if (req.method == .get and tail.len == 0) return json(a, .{ .data = try info(db, a, id, id) });
    if (req.method == .post and eq(tail, "connect/key")) {
        const input = try parse(struct { key: Text }, a, req.body);
        _ = try save(db, a, .{ .integrationID = id, .value = .{ .type = "key", .key = input.key } });
        return "";
    }
    if (!eq(id, "opencode")) return error.NotFound;
    if (req.method == .post and eq(tail, "connect/oauth")) return begin(db, a);
    if (!std.mem.startsWith(u8, tail, "connect/oauth/")) return error.NotFound;
    const attempt = tail["connect/oauth/".len..];
    if (req.method == .delete) {
        try db.exec("DELETE FROM device_attempt WHERE id=?", &.{attempt});
        return "";
    }
    if (req.method == .get) return poll(db, a, attempt);
    return error.NotFound;
}

fn tokenOrg(current: Value, next: ?Text) ?Text {
    if (next) |id| return id;
    const metadata = current.metadata orelse return null;
    if (metadata != .object) return null;
    const saved = metadata.object.get("orgID") orelse return null;
    return if (saved == .string) saved.string else null;
}

// A token that names no organization belongs to the member's first one.
fn firstOrg(a: Allocator, access: Text) ?Text {
    const url = std.fmt.allocPrintSentinel(a, "{s}/api/orgs", .{console()}, 0) catch return null;
    const reply = fetch(a, url, access, "x-org-id", null) catch return null;
    if (reply.status != 200) return null;
    const Org = struct { id: Text, name: Text };
    const orgs = parse([]const Org, a, reply.body) catch return null;
    var first: ?Org = null;
    for (orgs) |org| {
        const order = std.mem.order(u8, org.name, (first orelse org).name);
        if (first == null or order == .lt or (order == .eq and std.mem.lessThan(u8, org.id, first.?.id))) first = org;
    }
    return if (first) |org| org.id else null;
}

const Response = struct { status: c_long, body: Text };

/// One authenticated Console request. The status travels with the body so a
/// documented refusal (403) stays distinguishable from an outage.
pub fn fetch(a: Allocator, url: [:0]const u8, token: Text, header: Text, org: ?Text) !Response {
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://127.0.0.1:")) return error.Invalid;
    if (std.mem.indexOfAny(u8, token, "\r\n\x00") != null) return error.Invalid;
    const handle = curl_easy_init() orelse return error.OutOfMemory;
    defer curl_easy_cleanup(handle);
    var headers = curl_slist_append(null, "Accept: application/json") orelse return error.OutOfMemory;
    defer curl_slist_free_all(headers);
    headers = curl_slist_append(headers, (try std.fmt.allocPrintSentinel(a, "Authorization: Bearer {s}", .{token}, 0)).ptr) orelse return error.OutOfMemory;
    if (org) |id| {
        if (std.mem.indexOfAny(u8, id, "\r\n\x00") != null) return error.Invalid;
        if (!eq(header, "x-org-id") and !eq(header, "x-opencode-org-id")) return error.Invalid;
        headers = curl_slist_append(headers, (try std.fmt.allocPrintSentinel(a, "{s}: {s}", .{ header, id }, 0)).ptr) orelse return error.OutOfMemory;
    }
    var response = Buffer{ .a = a, .limit = 1048576 };
    if (curl_easy_setopt(handle, 10002, url.ptr) != 0 or curl_easy_setopt(handle, 10023, headers) != 0 or
        curl_easy_setopt(handle, 20011, &Buffer.write) != 0 or curl_easy_setopt(handle, 10001, &response) != 0 or
        curl_easy_setopt(handle, 13, @as(c_long, 10)) != 0 or curl_easy_perform(handle) != 0) return error.ConsoleUnavailable;
    var status: c_long = 0;
    _ = curl_easy_getinfo(handle, 0x200002, &status);
    return .{ .status = status, .body = response.bytes.items };
}

/// The signed-in Console workspace of the active OpenCode account, if any.
pub const Workspace = struct { credential: Value, server: Text, orgID: Text };
pub fn workspace(db: Db, a: Allocator) !?Workspace {
    const saved = db.query(a, "SELECT value FROM accounts WHERE active=1 AND provider='opencode'", &.{}) catch |err| return if (err == error.NotFound) null else err;
    const v = try parse(Value, a, saved);
    const usable = eq(v.type, "key") or (eq(v.type, "oauth") and v.refresh != null and v.expires != null);
    if (!usable or v.metadata == null or v.metadata.? != .object) return null;
    const meta = v.metadata.?.object;
    const org = meta.get("orgID") orelse return null;
    if (org != .string or org.string.len == 0) return null;
    var server = console();
    if (meta.get("server")) |custom| {
        if (custom == .string and std.mem.startsWith(u8, custom.string, "https://")) server = custom.string;
    }
    // Credentials saved before the retired host was shut down map path for path.
    const retired = "https://console.opencode.ai";
    if (std.mem.startsWith(u8, server, retired)) server = try std.mem.concat(a, u8, &.{ console(), server[retired.len..] });
    return .{ .credential = v, .server = std.mem.trimEnd(u8, server, "/"), .orgID = org.string };
}
