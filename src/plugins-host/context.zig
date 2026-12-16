const std = @import("std");
const Db = @import("../store/database.zig");
const Registry = @import("registry.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;

pub fn index(db: Db, sid: Text, source: Text, text: Text) !void {
    if (text.len == 0 or source.len == 0 or source.len > 1024) return error.Invalid;
    try db.exec("INSERT INTO documents(session,source,body) VALUES(?,?,?)", &.{ sid, source, text });
    try db.exec(
        \\DELETE FROM documents WHERE rowid IN (
        \\ SELECT rowid FROM (SELECT rowid,sum(length(CAST(body AS BLOB))) OVER (ORDER BY rowid DESC) AS total
        \\ FROM documents WHERE session=?) WHERE total>33554432)
    , &.{sid});
}

pub fn condense(db: Db, registry: *Registry, a: Allocator, sid: Text, source: Text, body: Text) !Text {
    const needs = if (registry.get("context-mode").active()) registry.get("context-mode").run(.{ 4, @intCast(body.len), 0, 0 }) catch @intFromBool(body.len > 16384) else @intFromBool(body.len > 16384);
    if (needs == 0) return body;
    if (!registry.get("context-mode").active()) return "Result exceeds context limit.";
    try index(db, sid, source, body);
    const preview = try a.dupe(u8, body[0..16384]);
    const n = try registry.get("context-mode").transform(3, preview, 4096);
    const result = try std.json.Stringify.valueAlloc(a, .{ .source = source, .bytes = body.len, .preview = preview[0..n], .retrieval = "Use ctx_search to retrieve indexed excerpts." }, .{});
    return result;
}

pub fn stats(db: Db, a: Allocator, sid: Text) !Text {
    return db.query(a,
        \\SELECT json_object('documents',count(*),'bytes',coalesce(sum(length(CAST(body AS BLOB))),0),
        \\ 'sources',count(DISTINCT source),'limitBytes',33554432) FROM documents WHERE session=?
    , &.{sid});
}

pub fn resumeSession(db: Db, a: Allocator, sid: Text) !Text {
    return db.query(a,
        \\SELECT json_object('goal',json((SELECT goal FROM sessions WHERE id=?1)),
        \\ 'recent',json((SELECT json_group_array(json_object('role',role,'text',substr(body,1,600))) FROM
        \\ (SELECT role,body FROM messages WHERE session=?1 ORDER BY rowid DESC LIMIT 6))),
        \\ 'sources',json((SELECT json_group_array(source) FROM (SELECT DISTINCT source FROM documents WHERE session=?1 LIMIT 20))))
    , &.{sid});
}
