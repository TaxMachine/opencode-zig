const std = @import("std");
const Db = @import("database.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;

pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS properties(session TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE, metadata TEXT, archived INTEGER, viewed INTEGER, staged TEXT, source TEXT)", &.{});
    try db.exec("CREATE TEMP TABLE copies(old TEXT PRIMARY KEY, new TEXT UNIQUE)", &.{});
}

pub fn update(db: Db, sid: Text, body: Text) !void {
    try db.exec("SAVEPOINT update_session", &.{});
    errdefer {
        db.exec("ROLLBACK TO update_session", &.{}) catch {};
        db.exec("RELEASE update_session", &.{}) catch {};
    }
    try db.exec("UPDATE sessions SET title=coalesce(?1->>'title',title),updated=unixepoch()*1000 WHERE id=?2", &.{ body, sid });
    try db.exec(
        \\INSERT INTO properties(session,metadata,archived) VALUES (?1,?2->'metadata',CASE WHEN ?2->>'archived' THEN unixepoch()*1000 END)
        \\ON CONFLICT(session) DO UPDATE SET metadata=coalesce(excluded.metadata,metadata),
        \\archived=CASE WHEN json_type(?2,'$.archived') IS NULL THEN archived ELSE excluded.archived END
    , &.{ sid, body });
    try db.exec("RELEASE update_session", &.{});
}

// A fork references the immutable prefix in the read-only database and copies
// only overlay messages. Map local IDs once so spans follow the copied rows.
pub fn fork(db: Db, a: Allocator, parent: Text, before: ?Text) !Text {
    const id = try db.query(a, "SELECT 'ses_'||lower(hex(randomblob(16)))", &.{});
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    const boundary = before orelse "";
    if (before != null) _ = try db.query(a, "SELECT 1 FROM prior WHERE session=?1 AND id=?2 UNION ALL SELECT 1 FROM messages WHERE session=?1 AND id=?2", &.{ parent, boundary });
    try db.exec("INSERT INTO sessions(id,directory,title) SELECT ?,directory,title||' (fork)' FROM sessions WHERE id=?", &.{ id, parent });
    try db.exec("INSERT INTO selections SELECT ?,ref FROM selections WHERE session=?", &.{ id, parent });
    try db.exec("INSERT INTO instruction_entries(session,key,value) SELECT ?,key,value FROM instruction_entries WHERE session=? AND value IS NOT NULL", &.{ id, parent });
    try db.exec("INSERT INTO properties(session,source) SELECT ?1,coalesce((SELECT source FROM properties WHERE session=?2),?2)", &.{ id, parent });
    try db.exec(
        \\INSERT INTO origins(session,project,parent,agent,workspace,cutoff)
        \\SELECT ?1,coalesce(project,'global'),?2,coalesce(agent,'build'),workspace,
        \\coalesce((SELECT seq-1 FROM prior WHERE session=?2 AND id=?3),(SELECT max(seq) FROM prior WHERE session=?2),-1)
        \\FROM (SELECT 1) LEFT JOIN origins ON session=?2
    , &.{ id, parent, boundary });
    try db.exec("DELETE FROM copies", &.{});
    try db.exec(
        \\INSERT INTO copies SELECT id,'msg_'||lower(hex(randomblob(16))) FROM messages
        \\WHERE session=?1 AND NOT EXISTS(SELECT 1 FROM prior WHERE session=?1 AND id=?2)
        \\AND rowid<coalesce((SELECT rowid FROM messages WHERE session=?1 AND id=?2),9223372036854775807)
    , &.{ parent, boundary });
    try db.exec("INSERT INTO messages(id,session,role,body,created) SELECT new,?,role,body,created FROM messages JOIN copies ON old=id ORDER BY messages.rowid", &.{id});
    try db.exec("INSERT INTO turn_changes SELECT new,path,original,final FROM turn_changes JOIN copies ON old=message", &.{});
    try db.exec("INSERT INTO imported_messages SELECT new,projection FROM imported_messages JOIN copies ON old=id", &.{});
    try db.exec("INSERT INTO message_inputs SELECT new,extra,content FROM message_inputs JOIN copies ON old=id", &.{});
    try db.exec("INSERT INTO message_delivery SELECT new,mode,created FROM message_delivery JOIN copies ON old=id", &.{});
    try db.exec("INSERT INTO spans SELECT new,request,replies,reasoning FROM spans JOIN copies ON old=message", &.{});
    try db.exec("DELETE FROM copies", &.{});
    try db.exec("COMMIT", &.{});
    return id;
}

pub fn stage(db: Db, a: Allocator, sid: Text, mid: Text) !Text {
    _ = try db.query(a, "SELECT 1 FROM prior WHERE session=?1 AND id=?2 UNION ALL SELECT 1 FROM messages WHERE session=?1 AND id=?2", &.{ sid, mid });
    try db.exec("INSERT INTO properties(session,staged) VALUES(?,?) ON CONFLICT(session) DO UPDATE SET staged=excluded.staged", &.{ sid, mid });
    return std.json.Stringify.valueAlloc(a, .{ .data = .{ .messageID = mid } }, .{});
}
pub fn commit(db: Db, a: Allocator, sid: Text) !void {
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    const mid = try db.query(a, "SELECT staged FROM properties WHERE session=? AND staged IS NOT NULL", &.{sid});
    try db.exec("DELETE FROM messages WHERE session=?1 AND rowid>=coalesce((SELECT rowid FROM messages WHERE id=?2 AND session=?1),9223372036854775807)", &.{ sid, mid });
    try db.exec("DELETE FROM messages WHERE session=?1 AND EXISTS(SELECT 1 FROM prior WHERE session=?1 AND id=?2)", &.{ sid, mid });
    try db.exec("UPDATE origins SET cutoff=coalesce((SELECT seq-1 FROM prior WHERE session=?1 AND id=?2),cutoff) WHERE session=?1", &.{ sid, mid });
    try db.exec("UPDATE origins SET window_seq=NULL WHERE session=?", &.{sid});
    try db.exec("UPDATE properties SET staged=NULL WHERE session=?", &.{sid});
    try db.exec("COMMIT", &.{});
}
