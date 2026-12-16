const std = @import("std");
const Db = @import("database.zig");
const discovery = @import("discovery.zig");
const Request = @import("../net/http.zig").Request;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const eq = std.mem.eql;

// Attach only the read-only V2 source. The local session row owns all new writes.
pub fn init(db: Db, a: Allocator) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS hidden(id TEXT PRIMARY KEY)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS origins(session TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE,project TEXT,parent TEXT,agent TEXT,workspace TEXT,cutoff INTEGER)", &.{});
    const path = discovery.env("OPENCODE_DB") orelse try discovery.path(a, "XDG_DATA_HOME", ".local/share", "opencode/opencode.db");
    if (eq(u8, path, ":memory:")) return empty(db);
    if (std.mem.indexOfAny(u8, path, "?#%") != null) return error.InvalidDatabasePath;
    const uri = try fmt(a, "file:{s}?mode=ro", .{path});
    db.exec("ATTACH DATABASE ? AS original", &.{uri}) catch {
        return empty(db);
    };
    const schema = try db.query(a, "SELECT count(*) FROM original.sqlite_schema WHERE name IN ('session_v2','session_message','session_part')", &.{});
    if (!eq(u8, schema, "3")) return empty(db);
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    try db.exec(
        \\INSERT OR IGNORE INTO sessions(id,directory,title,created,updated)
        \\SELECT id,directory,coalesce(title,'New session'),time_created,time_updated FROM original.session_v2
        \\WHERE time_archived IS NULL AND id NOT IN (SELECT id FROM hidden)
    , &.{});
    try db.exec(
        \\INSERT OR IGNORE INTO origins(session,project,parent,agent,workspace,cutoff)
        \\SELECT id,project_id,parent_id,agent,workspace_id,NULL FROM original.session_v2 WHERE id IN (SELECT id FROM sessions)
    , &.{});
    try db.exec(
        \\INSERT OR IGNORE INTO selections(session,ref) SELECT id,model FROM original.session_v2
        \\WHERE id IN (SELECT session FROM origins) AND json_valid(model) AND model->>'id' IS NOT NULL AND model->>'providerID' IS NOT NULL
    , &.{});
    try db.exec("COMMIT", &.{});
    try db.exec(
        \\CREATE TEMP VIEW prior AS SELECT m.id,o.session AS session,m.seq,m.type AS role,m.data,m.time_created AS created
        \\FROM origins o LEFT JOIN properties p ON p.session=o.session JOIN original.session_message m ON m.session_id=coalesce(p.source,o.session)
        \\WHERE o.cutoff IS NULL OR m.seq<=o.cutoff
    , &.{});
    try db.exec("CREATE TEMP VIEW prior_parts AS SELECT message_id,ordinal,data FROM original.session_part", &.{});
}
fn empty(db: Db) !void {
    try db.exec("CREATE TEMP VIEW prior AS SELECT NULL id,NULL session,NULL seq,NULL role,NULL data,NULL created WHERE 0", &.{});
    try db.exec("CREATE TEMP VIEW prior_parts AS SELECT NULL message_id,NULL ordinal,NULL data WHERE 0", &.{});
}

pub const Page = struct {
    offset: usize = 0,
    limit: usize = 100,
    asc: bool = false,
    parent: Text = "",
    pub fn read(req: Request) !Page {
        var page = Page{};
        if (req.param("limit")) |value| page.limit = std.math.clamp(std.fmt.parseInt(usize, value, 10) catch return error.Invalid, 1, 500);
        if (req.param("order")) |order| page.asc = eq(u8, order, "asc");
        page.parent = req.param("parentID") orelse "";
        if (req.param("cursor")) |cursor| {
            var fields = std.mem.splitScalar(u8, cursor, '.');
            page.asc = eq(u8, fields.next() orelse return error.Invalid, "a");
            page.offset = std.fmt.parseInt(u32, fields.next() orelse return error.Invalid, 10) catch return error.Invalid;
            page.parent = fields.rest();
        }
        return page;
    }
    pub fn send(page: Page, db: Db, a: Allocator, rows: Text) !Text {
        const count = try db.query(a, "SELECT json_array_length(?)", &.{rows});
        if (try std.fmt.parseInt(usize, count, 10) < page.limit) return fmt(a, "{{\"data\":{s}}}", .{rows});
        const next = try fmt(a, "{s}.{d}.{s}", .{ if (page.asc) @as(Text, "a") else "d", page.offset + page.limit, page.parent });
        const cursor = try std.json.Stringify.valueAlloc(a, .{ .next = next }, .{});
        return fmt(a, "{{\"data\":{s},\"cursor\":{s}}}", .{ rows, cursor });
    }
};
