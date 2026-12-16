const std = @import("std");
const Db = @import("../store/database.zig");
const http = @import("../net/http.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const Trigger = struct { type: Text, every: ?Text = null, at: ?Text = null, tz: Text = "UTC" };
const Target = struct { session: Text };
const Action = struct { type: Text, prompt: Text, to: ?Target = null };
const Spec = struct { name: Text, sessionID: ?Text = null, action: Action, trigger: Trigger, expires: ?Text = null };
pub const prefix = "/api/experimental/automation";
extern fn time(?*i64) i64;
var nextDue: i64 = std.math.maxInt(i64);

fn same(lhs: Text, rhs: Text) bool {
    return std.mem.eql(u8, lhs, rhs);
}
fn parse(comptime T: type, a: Allocator, raw: Text) !T {
    return std.json.parseFromSliceLeaky(T, a, raw, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
}
fn json(a: Allocator, data: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, data, .{});
}
fn stamp(a: Allocator, n: i64) !Text {
    return fmt(a, "{d}", .{n});
}
fn duration(input: Text) !i64 {
    var words = std.mem.tokenizeScalar(u8, input, ' ');
    const n = std.fmt.parseInt(u32, words.next() orelse return error.Invalid, 10) catch return error.Invalid;
    if (n == 0) return error.Invalid;
    const unit = words.next() orelse return error.Invalid;
    if (words.next() != null) return error.Invalid;
    const units = [_]Text{ "second", "minute", "hour", "day", "week" };
    const seconds = [_]i64{ 1, 60, 3600, 86400, 604800 };
    for (units, seconds) |name, multiplier| {
        if (same(std.mem.trimEnd(u8, unit, "s"), name)) return std.math.mul(i64, n, multiplier * 1000) catch return error.Invalid;
    }
    return error.Invalid;
}
fn instant(db: Db, a: Allocator, input: Text) !i64 {
    if (std.mem.startsWith(u8, input, "in ")) return time(null) * 1000 +| try duration(input[3..]);
    const raw = try db.query(a, "SELECT unixepoch(?)*1000", &.{input});
    return std.fmt.parseInt(i64, raw, 10) catch error.Invalid;
}
pub fn init(db: Db, a: Allocator) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS schedules(id TEXT PRIMARY KEY,spec TEXT,session TEXT,owner TEXT,directory TEXT,status TEXT,due INTEGER,interval INTEGER,expires INTEGER,runs INTEGER DEFAULT 0,created INTEGER,updated INTEGER,last INTEGER,outcome TEXT)", &.{});
    try db.exec("CREATE INDEX IF NOT EXISTS due_jobs ON schedules(status,due)", &.{});
    try refresh(db, a);
}
fn refresh(db: Db, a: Allocator) !void {
    const soonest = try db.query(a, "SELECT min(due) FROM schedules WHERE status='active'", &.{});
    nextDue = std.fmt.parseInt(i64, soonest, 10) catch std.math.maxInt(i64);
}
const info =
    \\json_object('id',id,'sessionID',owner,'directory',directory,'projectID',coalesce((SELECT project FROM origins WHERE origins.session=schedules.session),'global'),
    \\'name',spec->>'name','action',json_set(spec->'action','$.to.session',session),'trigger',spec->'trigger','tz',coalesce(spec->>'$.trigger.tz','UTC'),
    \\'status',status,'nextDueAt',CASE WHEN status='active' THEN due END,'expires',expires,'runCount',runs,'lastRunAt',last,'lastOutcome',outcome,
    \\'time',json_object('created',created,'updated',updated))
;
fn schedule(db: Db, a: Allocator, id: Text, spec: Text) !void {
    const input = try parse(Spec, a, spec);
    if (input.name.len == 0 or !same(input.action.type, "prompt") or input.action.prompt.len == 0 or input.action.prompt.len > 131072) return error.Invalid;
    const target = if (input.action.to) |to| to.session else input.sessionID orelse return error.Invalid;
    const directory = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{target});
    const trigger = input.trigger;
    const interval = if (same(trigger.type, "every")) try duration(trigger.every orelse return error.Invalid) else 0;
    const due = if (interval > 0) time(null) * 1000 +| interval else if (same(trigger.type, "at")) try instant(db, a, trigger.at orelse return error.Invalid) else return error.Invalid;
    const expires = if (input.expires) |expiry| try stamp(a, try instant(db, a, expiry)) else "";
    try db.exec(
        \\INSERT INTO schedules(id,spec,session,owner,directory,status,due,interval,expires,created,updated)
        \\VALUES(?,?,?,?,?,'active',?,?,nullif(?,''),unixepoch()*1000,unixepoch()*1000)
        \\ON CONFLICT(id) DO UPDATE SET spec=excluded.spec,session=excluded.session,directory=excluded.directory,due=excluded.due,
        \\interval=excluded.interval,expires=excluded.expires,updated=excluded.updated
    , &.{ id, spec, target, input.sessionID orelse target, directory, try stamp(a, due), try stamp(a, interval), expires });
}
fn fire(db: Db, a: Allocator, id: Text) !void {
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    const message = try db.query(a, "SELECT 'msg_'||lower(hex(randomblob(16)))", &.{});
    try db.exec(
        \\INSERT INTO inbox(id,session,body,ready) SELECT ?1,session,spec->>'$.action.prompt',1 FROM schedules
        \\WHERE id=?2 AND (expires IS NULL OR expires>unixepoch()*1000) AND session IN (SELECT id FROM sessions)
    , &.{ message, id });
    try db.exec("INSERT INTO deliveries(id,mode) SELECT id,'queue' FROM inbox WHERE id=?", &.{message});
    try db.exec(
        \\UPDATE schedules SET last=unixepoch()*1000,updated=unixepoch()*1000,runs=runs+1,
        \\outcome=CASE WHEN expires<=unixepoch()*1000 THEN 'expired' WHEN EXISTS(SELECT 1 FROM inbox WHERE id=?1) THEN 'fired' ELSE 'failed' END,
        \\status=CASE WHEN interval=0 OR expires<=unixepoch()*1000 THEN 'done' WHEN NOT EXISTS(SELECT 1 FROM inbox WHERE id=?1) THEN 'paused' ELSE status END,
        \\due=unixepoch()*1000+interval WHERE id=?2
    , &.{ message, id });
    try db.exec("COMMIT", &.{});
    http.broadcast(try json(a, .{ .type = "automation.updated", .data = .{ .id = id } }));
}
pub fn tick(db: Db) !bool {
    if (nextDue > time(null) * 1000) return false;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ids = try db.query(a, "SELECT json_group_array(id) FROM (SELECT id FROM schedules WHERE status='active' AND due<=unixepoch()*1000 ORDER BY due LIMIT 8)", &.{});
    for (try parse([]Text, a, ids)) |id| try fire(db, a, id);
    try refresh(db, a);
    return true;
}
pub fn route(db: Db, a: Allocator, req: http.Request) !Text {
    const suffix = std.mem.trimStart(u8, req.path[prefix.len..], "/");
    if (suffix.len == 0 and req.method == .get) {
        return db.query(a, "SELECT json_object('data',json_group_array(" ++ info ++ ")) FROM schedules WHERE (?1='' OR owner=?1) AND (?2='' OR directory=?2)", &.{ req.param("sessionID") orelse "", std.Uri.percentDecodeInPlace(try a.dupe(u8, req.param("directory") orelse "")) });
    }
    var parts = std.mem.splitScalar(u8, suffix, '/');
    const id = if (suffix.len == 0) try db.query(a, "SELECT 'aut_'||lower(hex(randomblob(16)))", &.{}) else parts.next() orelse return error.Invalid;
    if (suffix.len == 0) {
        if (req.method != .post) return error.Invalid;
        try schedule(db, a, id, req.body);
    } else {
        const spec = try db.query(a, "SELECT spec FROM schedules WHERE id=?", &.{id});
        const action = parts.rest();
        if (req.method == .post and same(action, "run")) try fire(db, a, id) else if (req.method == .post and same(action, "pause")) try db.exec("UPDATE schedules SET status='paused',updated=unixepoch()*1000 WHERE id=?", &.{id}) else if (req.method == .post and same(action, "resume")) try db.exec("UPDATE schedules SET status='active',updated=unixepoch()*1000 WHERE id=?", &.{id}) else if (action.len != 0) return error.NotFound else if (req.method == .patch) try schedule(db, a, id, try db.query(a, "SELECT json_patch(?,?)", &.{ spec, req.body })) else if (req.method == .delete) {
            try db.exec("DELETE FROM schedules WHERE id=?", &.{id});
            try refresh(db, a);
            return "";
        } else if (req.method != .get) return error.Invalid;
    }
    try refresh(db, a);
    return db.query(a, "SELECT json_object('data'," ++ info ++ ") FROM schedules WHERE id=?", &.{id});
}
