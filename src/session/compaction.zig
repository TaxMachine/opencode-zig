const std = @import("std");
const Database = @import("../store/database.zig");
const http = @import("../net/http.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;

pub fn init(db: Database) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS compact_queue(id TEXT PRIMARY KEY REFERENCES inbox ON DELETE CASCADE)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS compact_claim(session TEXT PRIMARY KEY REFERENCES claims ON DELETE CASCADE, input TEXT NOT NULL)", &.{});
}

pub fn enqueue(db: Database, a: Allocator, sid: Text, id: Text, delivery: Text) !Text {
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    try db.exec("INSERT INTO inbox VALUES(?,?,'',1)", &.{ id, sid });
    try db.exec("INSERT INTO compact_queue VALUES(?)", &.{id});
    try db.exec("INSERT INTO deliveries(id,mode) VALUES(?,?)", &.{ id, delivery });
    const item = try db.query(a, "SELECT json_object('id',id,'type','compaction','sessionID',?2,'delivery',mode,'time',json_object('created',created),'payload',json_object()) FROM deliveries WHERE id=?1", &.{ id, sid });
    const event = try db.query(a, "SELECT json_object('type','session.inbox.enqueued','data',json_object('sessionID',?1,'inboxID',?2,'item',json(?3)))", &.{ sid, id, item });
    const response = try std.fmt.allocPrint(a, "{{\"data\":{s}}}", .{item});
    try db.exec("COMMIT", &.{});
    http.broadcast(event);
    return response;
}

pub fn choose(db: Database, a: Allocator, sid: Text, recover: bool) !?Text {
    const sql = if (recover) @as([:0]const u8, "SELECT input FROM compact_claim WHERE session=?") else
        \\SELECT id FROM inbox JOIN deliveries USING(id) JOIN compact_queue USING(id)
        \\WHERE session=?1 AND ready=1 AND (mode='steer' OR inbox.rowid=(
        \\ SELECT i.rowid FROM inbox i JOIN deliveries d USING(id) WHERE i.session=?1 AND ready=1 ORDER BY d.mode='steer' DESC,i.rowid LIMIT 1))
        \\AND inbox.rowid<coalesce((SELECT min(i.rowid) FROM inbox i JOIN move_queue USING(id) JOIN deliveries USING(id) WHERE session=?1 AND ready=1 AND mode='steer'),9223372036854775807)
        \\ORDER BY inbox.rowid LIMIT 1
    ;
    return db.query(a, sql, &.{sid}) catch |err| if (err == error.NotFound) null else return err;
}

pub fn request(db: Database, a: Allocator, payload: Text) !Text {
    return db.query(a,
        \\SELECT json_insert(json_remove(?1,'$.tools'),'$.messages[#]',json_object('role','user','content',
        \\'Summarize this conversation for continuation. Keep the objective, decisions, paths, verified results and outstanding work. Do not perform any actions.'))
    , &.{payload});
}

pub fn finish(db: Database, job: anytype) !void {
    const a = job.arena.allocator();
    const ok = job.answer != null and job.answer.?.len > 0 and job.calls.count == 0 and !job.interrupted.load(.acquire);
    const event = try std.json.Stringify.valueAlloc(a, .{
        .type = if (ok) @as(Text, "session.compaction.ended") else "session.compaction.failed",
        .data = .{ .sessionID = job.session, .inputID = job.compaction, .reason = "manual", .text = job.answer orelse "", .@"error" = if (ok) null else job.failure },
    }, .{});
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    if (ok) try db.exec("INSERT INTO messages(id,session,role,body) VALUES(?,?,'compaction',?)", &.{ job.compaction.?, job.session, job.answer.? });
    try db.exec("DELETE FROM claims WHERE session=?", &.{job.session});
    try db.exec("COMMIT", &.{});
    http.broadcast(event);
}
