const std = @import("std");
const Db = @import("database.zig");
const Request = @import("../net/http.zig").Request;
const files = @import("../session/files.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
pub const prefix = "/api/experimental/artifacts";
const Input = struct {
    title: ?Text = null,
    entry: ?Text = null,
    sessionID: ?Text = null,
    provider: enum { local } = .local,
    visibility: enum { local } = .local,
    files: std.json.Value,
};
const info =
    \\json_object('id',id,'title',title,'provider','local','visibility','local','entry',entry,
    \\'sessionID',sid,'url','/api/experimental/artifacts/'||id||'/view/'||entry,
    \\'time',json_object('created',created,'updated',updated))
;
pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS publications(id TEXT PRIMARY KEY, directory TEXT, sid TEXT, title TEXT, entry TEXT, created INTEGER, updated INTEGER)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS published_files(id TEXT REFERENCES publications ON DELETE CASCADE, path TEXT, body BLOB, PRIMARY KEY(id,path))", &.{});
}
fn valid(path: Text) bool {
    if (std.mem.indexOfAny(u8, path, "\\\x00?#") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}
fn publish(db: Db, a: Allocator, dir: Text, id: Text, req: Request) !void {
    const input = std.json.parseFromSliceLeaky(Input, a, req.body, .{}) catch return error.Invalid;
    if (input.files != .object or input.files.object.count() > 1024) return error.Invalid;
    const entry = input.entry orelse if (req.method == .patch) try db.query(a, "SELECT entry FROM publications WHERE id=? AND directory=?", &.{ id, dir }) else "index.html";
    if (!input.files.object.contains(entry)) return error.Invalid;
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    if (req.method == .post) {
        try db.exec("INSERT INTO publications VALUES(?,?,nullif(?,''),?,?,unixepoch()*1000,unixepoch()*1000)", &.{ id, dir, input.sessionID orelse "", input.title orelse return error.Invalid, entry });
    } else {
        _ = try db.query(a, "SELECT 1 FROM publications WHERE id=? AND directory=?", &.{ id, dir });
        try db.exec("UPDATE publications SET title=coalesce(nullif(?,''),title),entry=?,updated=unixepoch()*1000,sid=coalesce(nullif(?,''),sid) WHERE id=?", &.{ input.title orelse "", entry, input.sessionID orelse "", id });
        try db.exec("DELETE FROM published_files WHERE id=?", &.{id});
    }
    var it = input.files.object.iterator();
    while (it.next()) |item| {
        if (!valid(item.key_ptr.*) or item.value_ptr.* != .string) return error.Invalid;
        try db.insertBytes("INSERT INTO published_files VALUES(?,?,?)", &.{ id, item.key_ptr.* }, item.value_ptr.string);
    }
    try db.exec("COMMIT", &.{});
}
pub fn route(db: Db, a: Allocator, req: Request) !Text {
    const dir = try files.directory(a, req);
    const key = std.mem.trimStart(u8, req.path[prefix.len..], "/");
    if (req.method == .get and std.mem.eql(u8, key, "providers")) return std.json.Stringify.valueAlloc(a, .{ .location = .{ .directory = dir }, .data = .{.{ .id = "local", .name = "Local", .capabilities = .{"static"}, .audiences = .{"local"}, .defaultAudience = "local", .default = true }} }, .{});
    if (req.method == .get and key.len == 0) return db.query(a, "SELECT json_object('location',json_object('directory',?1),'data',json_group_array(" ++ info ++ ")) FROM publications WHERE directory=?1 AND (?2='' OR sid=?2) AND ?3='local'", &.{ dir, req.param("sessionID") orelse "", req.param("provider") orelse "local" });
    if (req.method == .get) return db.query(a,
        \\WITH sizes AS (SELECT path,body,length(body) AS n FROM published_files WHERE id=?1),
        \\ranked AS (SELECT *,sum(CASE WHEN n<=65536 THEN n ELSE 0 END) OVER (ORDER BY path) AS total FROM sizes)
        \\SELECT json_object('location',json_object('directory',directory),'data',json_object('info',
    ++ info ++
        \\,'files',json((SELECT json_group_object(path,cast(body AS TEXT)) FROM ranked WHERE n<=65536 AND total<=262144)),
        \\'omitted',json((SELECT json_group_object(path,n) FROM ranked WHERE n>65536 OR total>262144)),
        \\'source','live')) FROM publications WHERE id=?1 AND directory=?2
    , &.{ key, dir });
    if (req.method == .delete and key.len != 0) {
        try db.exec("DELETE FROM publications WHERE id=? AND directory=?", &.{ key, dir });
        return "";
    }
    const id = if (req.method == .post and key.len == 0) try db.query(a, "SELECT 'art_'||lower(hex(randomblob(16)))", &.{}) else if (req.method == .patch and key.len > 0) key else return error.Invalid;
    try publish(db, a, dir, id, req);
    return db.query(a, "SELECT json_object('location',json_object('directory',directory),'data'," ++ info ++ ") FROM publications WHERE id=?", &.{id});
}
pub fn view(db: Db, a: Allocator, req: Request) !void {
    const tail = req.path[prefix.len + 1 ..];
    const pos = std.mem.indexOf(u8, tail, "/view/") orelse return error.NotFound;
    const path = std.Uri.percentDecodeInPlace(try a.dupe(u8, tail[pos + 6 ..]));
    if (!valid(path)) return error.Invalid;
    const data = try db.bytesAt(a, "SELECT body FROM published_files WHERE id=? AND path=?", &.{ tail[0..pos], path });
    const extension = std.fs.path.extension(path);
    const mime: [*:0]const u8 = if (std.mem.eql(u8, extension, ".html")) "text/html; charset=utf-8" else if (std.mem.eql(u8, extension, ".js")) "text/javascript" else if (std.mem.eql(u8, extension, ".css")) "text/css" else if (std.mem.eql(u8, extension, ".svg")) "image/svg+xml" else "text/plain; charset=utf-8";
    req.addHeader("Content-Security-Policy", "sandbox allow-scripts; default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; base-uri 'none'");
    req.addHeader("X-Content-Type-Options", "nosniff");
    req.respond(200, data, mime);
}
