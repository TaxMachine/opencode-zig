const std = @import("std");
const Db = @import("database.zig");
const Request = @import("../net/http.zig").Request;
const Allocator = std.mem.Allocator;
const Text = []const u8;
const fmt = std.fmt.allocPrint;
pub const prefix = "/api/experimental/blob";
pub const media = "/api/experimental/media/";

pub fn init(db: Db, a: Allocator) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS binary_data(hash TEXT PRIMARY KEY, data BLOB NOT NULL)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS uploads(id TEXT PRIMARY KEY,hash TEXT REFERENCES binary_data,mime TEXT,bytes INTEGER,session_id TEXT,name TEXT,metadata TEXT,time_created INTEGER,time_updated INTEGER)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS removed_blobs(id TEXT PRIMARY KEY)", &.{});
    const attached = try db.query(a, "SELECT count(*) FROM pragma_database_list WHERE name='original'", &.{});
    if (std.mem.eql(u8, attached, "1")) {
        const tables = try db.query(a, "SELECT count(*) FROM original.sqlite_schema WHERE name IN ('blob','blob_v2','blob_ref_v2')", &.{});
        if (std.mem.eql(u8, tables, "3")) {
            try db.exec("CREATE TEMP VIEW source_data AS SELECT hash,data FROM original.blob UNION SELECT hash,data FROM binary_data", &.{});
            try db.exec("CREATE TEMP VIEW source_uploads AS SELECT id,hash,mime,bytes,session_id,name,metadata,time_created,time_updated FROM original.blob_v2", &.{});
            try db.exec("CREATE TEMP VIEW referenced AS SELECT blob_id FROM original.blob_ref_v2 UNION SELECT id FROM uploads", &.{});
        }
    }
    try db.exec("CREATE TEMP VIEW IF NOT EXISTS source_data AS SELECT hash,data FROM binary_data", &.{});
    try db.exec("CREATE TEMP VIEW IF NOT EXISTS source_uploads AS SELECT * FROM uploads WHERE 0", &.{});
    try db.exec("CREATE TEMP VIEW IF NOT EXISTS referenced AS SELECT id AS blob_id FROM uploads", &.{});
    try db.exec("CREATE TEMP VIEW assets AS SELECT * FROM uploads UNION ALL SELECT * FROM source_uploads WHERE id NOT IN (SELECT id FROM removed_blobs) AND id NOT IN (SELECT id FROM uploads)", &.{});
}
const info =
    \\json_object('id',id,'name',name,'sessionID',session_id,'mime',mime,'bytes',bytes,'metadata',json(metadata),
    \\'type',CASE WHEN mime LIKE 'image/%' THEN 'image' WHEN mime LIKE 'audio/%' THEN 'audio' WHEN mime LIKE 'video/%' THEN 'video' ELSE 'file' END,
    \\'time',json_object('created',time_created,'updated',time_updated))
;
fn decode(a: Allocator, raw: Text) !Text {
    const result = std.Uri.percentDecodeInPlace(try a.dupe(u8, raw));
    if (!std.unicode.utf8ValidateSlice(result) or std.mem.indexOfScalar(u8, result, 0) != null) return error.Invalid;
    return result;
}
fn load(db: Db, a: Allocator, id: Text) !Text {
    return db.query(a, "SELECT json_object('data'," ++ info ++ ") FROM assets WHERE id=?", &.{id});
}
const Cursor = struct { offset: usize = 0, session: Text = "", mime: Text = "" };
fn token(a: Allocator, cursor: Cursor) !Text {
    const raw = try std.json.Stringify.valueAlloc(a, cursor, .{});
    const encoder = std.base64.url_safe_no_pad.Encoder;
    return encoder.encode(try a.alloc(u8, encoder.calcSize(raw.len)), raw);
}
fn list(db: Db, a: Allocator, req: Request) !Text {
    var page = Cursor{ .session = req.param("sessionID") orelse "", .mime = try decode(a, req.param("mime") orelse "") };
    if (req.param("cursor")) |raw| {
        const decoder = std.base64.url_safe_no_pad.Decoder;
        const data = try a.alloc(u8, decoder.calcSizeForSlice(raw) catch return error.Invalid);
        decoder.decode(data, raw) catch return error.Invalid;
        page = std.json.parseFromSliceLeaky(Cursor, a, data, .{}) catch return error.Invalid;
    }
    const limit = std.fmt.parseInt(u16, req.param("limit") orelse "50", 10) catch return error.Invalid;
    if (limit == 0 or limit > 500 or page.offset > std.math.maxInt(u32)) return error.Invalid;
    const rows = try db.query(a, "SELECT json_group_array(" ++ info ++ ") FROM (SELECT * FROM assets WHERE (?1='' OR session_id=?1) AND instr(mime,?2)=1 ORDER BY time_created DESC,id LIMIT ?3 OFFSET ?4)", &.{ page.session, page.mime, try fmt(a, "{d}", .{limit}), try fmt(a, "{d}", .{page.offset}) });
    const count = try std.fmt.parseInt(usize, try db.query(a, "SELECT json_array_length(?)", &.{rows}), 10);
    const next = if (count == limit) try token(a, .{ .offset = page.offset + limit, .mime = page.mime, .session = page.session }) else null;
    const previous = if (page.offset != 0) try token(a, .{ .offset = page.offset -| limit, .mime = page.mime, .session = page.session }) else null;
    const cursor = try std.json.Stringify.valueAlloc(a, .{ .next = next, .previous = previous }, .{ .emit_null_optional_fields = false });
    return fmt(a, "{{\"data\":{s},\"cursor\":{s}}}", .{ rows, cursor });
}

pub fn route(db: Db, a: Allocator, req: Request) !Text {
    if (std.mem.eql(u8, req.path, prefix) and req.method == .get) return list(db, a, req);
    try db.exec("SAVEPOINT upload", &.{});
    errdefer {
        db.exec("ROLLBACK TO upload", &.{}) catch {};
        db.exec("RELEASE upload", &.{}) catch {};
    }
    var id: Text = std.mem.trimStart(u8, req.path[prefix.len..], "/");
    if (req.method == .post and id.len == 0) {
        id = try db.query(a, "SELECT 'blob_'||lower(hex(randomblob(13)))", &.{});
        const mime = req.header("Content-Type") orelse "application/octet-stream";
        const name = try decode(a, req.param("name") orelse "");
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(req.body, &digest, .{});
        const hash = std.fmt.bytesToHex(digest, .lower);
        try db.insertBytes("INSERT OR IGNORE INTO binary_data VALUES(?,?)", &.{&hash}, req.body);
        try db.exec("INSERT INTO uploads VALUES(?1,?2,?3,(SELECT length(data) FROM binary_data WHERE hash=?2),nullif(?4,''),nullif(?5,''),NULL,unixepoch()*1000,unixepoch()*1000)", &.{ id, &hash, mime, req.param("sessionID") orelse "", name });
    } else if (req.method == .patch) {
        const input = std.json.parseFromSliceLeaky(struct { name: ?Text = null, metadata: ?std.json.Value = null }, a, req.body, .{}) catch return error.Invalid;
        if (input.metadata) |metadata| if (metadata != .object or (try std.json.Stringify.valueAlloc(a, metadata, .{})).len > 102400) return error.Invalid;
        try db.exec("INSERT OR IGNORE INTO uploads SELECT * FROM assets WHERE id=?", &.{id});
        try db.exec("UPDATE uploads SET name=coalesce(?1->>'name',name),metadata=coalesce(?1->'metadata',metadata),time_updated=unixepoch()*1000 WHERE id=?2", &.{ req.body, id });
    } else if (req.method == .delete) {
        const hash = try db.query(a, "SELECT hash FROM assets WHERE id=?", &.{id});
        try db.exec("INSERT OR IGNORE INTO removed_blobs SELECT id FROM source_uploads WHERE id=?", &.{id});
        try db.exec("DELETE FROM uploads WHERE id=?", &.{id});
        try db.exec("DELETE FROM binary_data WHERE hash=?1 AND NOT EXISTS(SELECT 1 FROM uploads WHERE hash=?1)", &.{hash});
        try db.exec("RELEASE upload", &.{});
        return "";
    } else if (req.method != .get) return error.NotFound;
    const result = try load(db, a, id);
    try db.exec("RELEASE upload", &.{});
    return result;
}

pub const Range = struct { start: usize, end: usize };
pub fn byteRange(raw: Text, size: usize) !Range {
    if (size == 0 or !std.mem.startsWith(u8, raw, "bytes=")) return error.Invalid;
    const dash = std.mem.indexOfScalar(u8, raw, '-') orelse return error.Invalid;
    if (dash == 6) {
        const suffix = try std.fmt.parseInt(usize, raw[7..], 10);
        if (suffix == 0) return error.Invalid;
        return .{ .start = size -| suffix, .end = size };
    }
    const start = try std.fmt.parseInt(usize, raw[6..dash], 10);
    const end = if (dash + 1 == raw.len) size else @min(size, (try std.fmt.parseInt(usize, raw[dash + 1 ..], 10)) +| 1);
    if (start >= end) return error.Invalid;
    return .{ .start = start, .end = end };
}
pub fn content(db: Db, a: Allocator, req: Request) !void {
    const isMedia = std.mem.startsWith(u8, req.path, media);
    const sql = if (isMedia) @as([:0]const u8, "SELECT json_object('hash',hash,'mime',mime,'bytes',bytes) FROM assets JOIN referenced ON id=blob_id WHERE hash=?") else "SELECT json_object('hash',hash,'mime',mime,'bytes',bytes) FROM assets WHERE id=?";
    const key = if (isMedia) req.path[media.len..] else req.path[prefix.len + 1 .. req.path.len - 8];
    const metadata = try db.query(a, sql, &.{key});
    const meta = try std.json.parseFromSliceLeaky(struct { hash: Text, mime: Text, bytes: usize }, a, metadata, .{});
    const etag = try std.fmt.allocPrintSentinel(a, "\"{s}\"", .{meta.hash}, 0);
    req.addHeader("ETag", etag.ptr);
    req.addHeader("Accept-Ranges", "bytes");
    req.addHeader("X-Content-Type-Options", "nosniff");
    req.addHeader("Content-Security-Policy", "default-src 'none'; sandbox");
    if (std.mem.eql(u8, req.header("If-None-Match") orelse "", etag)) return req.reply(304, "");
    var range = Range{ .start = 0, .end = meta.bytes };
    const partial = req.header("Range");
    if (partial) |raw| {
        range = byteRange(raw, meta.bytes) catch {
            req.addHeader("Content-Range", (try std.fmt.allocPrintSentinel(a, "bytes */{d}", .{meta.bytes}, 0)).ptr);
            return req.reply(416, "");
        };
        req.addHeader("Content-Range", (try std.fmt.allocPrintSentinel(a, "bytes {d}-{d}/{d}", .{ range.start, range.end - 1, meta.bytes }, 0)).ptr);
    }
    const bytes = try db.bytesAt(a, "SELECT substr(data,?2,?3) FROM binary_data WHERE hash=?1 UNION ALL SELECT substr(data,?2,?3) FROM source_data WHERE hash=?1 LIMIT 1", &.{ meta.hash, try fmt(a, "{d}", .{range.start + 1}), try fmt(a, "{d}", .{range.end - range.start}) });
    req.respond(if (partial != null) 206 else 200, bytes, (try a.dupeZ(u8, meta.mime)).ptr);
}
