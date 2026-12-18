const std = @import("std");
const Db = @import("../store/database.zig");
const http = @import("../net/http.zig");
const settings = @import("../store/settings.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Effect = enum { allow, deny, ask };
const Reply = enum { once, always, reject };
const Source = struct { type: Text = "tool", messageID: Text, id: Text };
const Input = struct { id: ?Text = null, action: Text, resources: []const Text, metadata: ?std.json.Value = null, source: ?Source = null };
const same = struct {
    fn equal(x: Text, y: Text) bool {
        return std.mem.eql(u8, x, y);
    }
}.equal;
fn encode(a: Allocator, obj: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, obj, .{});
}

pub fn init(db: Db, io: std.Io) !void {
    try db.exec("CREATE TEMP TABLE rules(action TEXT,resource TEXT,effect TEXT)", &.{});
    try @import("../store/profiles.zig").init(db);
    try reload(db, io);
    try db.exec("CREATE TEMP TABLE pending(id TEXT PRIMARY KEY,session TEXT,body TEXT,decision TEXT,internal INTEGER)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS grants(id TEXT PRIMARY KEY,directory TEXT,action TEXT,resource TEXT,created INTEGER DEFAULT(unixepoch()*1000), UNIQUE(directory,action,resource))", &.{});
}

fn policy(db: Db, a: Allocator, sid: Text, input: Input) !Effect {
    var effect: Effect = .allow;
    if (input.resources.len == 0 or input.action.len == 0) return error.Invalid;
    for (input.resources) |resource| {
        const verdict = try db.query(a,
            \\SELECT coalesce((SELECT value->>'effect' FROM profiles JOIN origins ON agent=profiles.id AND profiles.root=(SELECT directory FROM sessions WHERE id=origins.session),json_each(info,'$.permissions')
            \\ WHERE session=?3 AND (?1 GLOB (value->>'action') OR ((?1='bash' OR ?1='shell') AND (value->>'action'='bash' OR value->>'action'='shell'))) AND ?2 GLOB (value->>'resource') ORDER BY key DESC LIMIT 1),
            \\ (SELECT effect FROM local_rules WHERE root=(SELECT directory FROM sessions WHERE id=?3) AND (?1 GLOB action OR ((?1='bash' OR ?1='shell') AND (action='bash' OR action='shell'))) AND ?2 GLOB resource ORDER BY rowid DESC LIMIT 1),
            \\ (SELECT effect FROM rules WHERE (?1 GLOB action OR ((?1='bash' OR ?1='shell') AND (action='bash' OR action='shell'))) AND ?2 GLOB resource ORDER BY rowid DESC LIMIT 1),
            \\(SELECT 'allow' FROM grants WHERE (action=?1 OR ((?1='bash' OR ?1='shell') AND (action='bash' OR action='shell'))) AND resource=?2 AND directory=(SELECT directory FROM sessions WHERE id=?3)), (CASE WHEN ?1='read' AND (?2 LIKE '%.env' OR ?2 LIKE '%.env.%') AND ?2 NOT LIKE '%.env.example' THEN 'ask' ELSE 'allow' END))
        , &.{ input.action, resource, sid });
        if (same(verdict, "deny")) return .deny;
        if (!same(verdict, "allow")) effect = .ask;
    }
    return effect;
}

const Asked = struct { id: Text, effect: Effect };
fn ask(db: Db, a: Allocator, sid: Text, input: Input, internal: bool) !Asked {
    const effect = try policy(db, a, sid, input);
    const id = input.id orelse try db.query(a, "SELECT 'per_'||lower(hex(randomblob(16)))", &.{});
    if (effect == .ask) {
        const request = .{ .id = id, .sessionID = sid, .action = input.action, .resources = input.resources, .save = input.resources, .metadata = input.metadata, .source = input.source };
        const event = try encode(a, .{ .type = "permission.asked", .data = request });
        try db.exec("INSERT INTO pending(id,session,body,internal) VALUES(?,?,?,?)", &.{ id, sid, try encode(a, request), if (internal) "1" else "0" });
        http.broadcast(event);
    }
    return .{ .id = id, .effect = effect };
}

pub fn list(db: Db, a: Allocator, sid: Text) !Text {
    return db.query(a, "SELECT json_object('data',json_group_array(json(body))) FROM pending WHERE decision IS NULL AND (?1='' OR session=?1)", &.{sid});
}

pub fn route(db: Db, a: Allocator, sid: Text, action: Text, req: http.Request) !Text {
    if (same(action, "permission")) {
        if (req.method == .get) return list(db, a, sid);
        if (req.method != .post) return error.NotFound;
        const input = std.json.parseFromSliceLeaky(Input, a, req.body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
        return encode(a, .{ .data = try ask(db, a, sid, input, false) });
    }
    var parts = std.mem.splitScalar(u8, action["permission/".len..], '/');
    const id = parts.next() orelse return error.NotFound;
    const body = try db.query(a, "SELECT body FROM pending WHERE id=? AND session=? AND decision IS NULL", &.{ id, sid });
    if (req.method == .get and parts.rest().len == 0) return std.fmt.allocPrint(a, "{{\"data\":{s}}}", .{body});
    if (req.method != .post or !same(parts.rest(), "reply")) return error.NotFound;
    const input = std.json.parseFromSliceLeaky(struct { decision: Reply }, a, req.body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
    const event = try encode(a, .{ .type = "permission.replied", .data = .{ .sessionID = sid, .requestID = id, .reply = input.decision } });
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    if (input.decision == .always) try db.exec(
        \\INSERT OR IGNORE INTO grants(id,directory,action,resource)
        \\SELECT 'psv_'||lower(hex(randomblob(16))),directory,?1->>'action',value FROM sessions,json_each(?1,'$.resources') WHERE sessions.id=?2
    , &.{ body, sid });
    try db.exec("UPDATE pending SET decision=? WHERE id=?", &.{ @tagName(input.decision), id });
    try db.exec("DELETE FROM pending WHERE internal=0 AND id=?", &.{id});
    try db.exec("COMMIT", &.{});
    http.broadcast(event);
    return "";
}

pub const Gate = union(enum) { unseen, waiting: Text, allowed, denied };
pub fn authorize(db: Db, a: Allocator, gate: *Gate, sid: Text, source: ?Source, action: Text, resource: Text, metadata: std.json.Value) !void {
    switch (gate.*) {
        .unseen => {
            const result = try ask(db, a, sid, .{ .source = source, .action = action, .resources = &.{resource}, .metadata = metadata }, true);
            gate.* = switch (result.effect) {
                .allow => .allowed,
                .deny => .denied,
                .ask => .{ .waiting = result.id },
            };
        },
        .waiting => |id| {
            const decision = db.query(a, "SELECT decision FROM pending WHERE id=? AND decision IS NOT NULL", &.{id}) catch |err| if (err == error.NotFound) return else return err;
            gate.* = if (same(decision, "reject")) .denied else .allowed;
            try db.exec("DELETE FROM pending WHERE id=?", &.{id});
        },
        else => {},
    }
}

pub fn unconfiguredShell(db: Db, a: Allocator, sid: Text, command: Text) !bool {
    const scoped = try db.query(a, "SELECT count(*) FROM profiles JOIN origins ON agent=profiles.id AND profiles.root=(SELECT directory FROM sessions WHERE id=origins.session),json_each(info,'$.permissions') WHERE session=? AND ('bash' GLOB (value->>'action') OR 'shell' GLOB (value->>'action')) AND ? GLOB (value->>'resource')", &.{ sid, command });
    if (!same(scoped, "0")) return false;
    const local = try db.query(a, "SELECT count(*) FROM local_rules WHERE root=(SELECT directory FROM sessions WHERE id=?) AND ('bash' GLOB action OR 'shell' GLOB action) AND ? GLOB resource", &.{ sid, command });
    if (!same(local, "0")) return false;
    const count = try db.query(a, "SELECT count(*) FROM rules WHERE ('bash' GLOB action OR 'shell' GLOB action) AND ? GLOB resource", &.{command});
    return same(count, "0");
}

pub fn reload(db: Db, io: std.Io) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    const doc = try settings.config(io, a, db);
    try @import("../store/profiles.zig").reload(db, doc);
    try db.exec("DELETE FROM rules", &.{});
    try db.exec("INSERT INTO rules SELECT value->>'action',value->>'resource',value->>'effect' FROM json_each(?,'$.permissions') WHERE type='object'", &.{doc});
    try db.exec("COMMIT", &.{});
}
