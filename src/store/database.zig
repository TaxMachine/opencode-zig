const std = @import("std");
const Database = @This();
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Handle = *opaque {};
extern fn sqlite3_open_v2([*:0]const u8, *?Handle, c_int, ?[*:0]const u8) c_int;
extern fn sqlite3_close(Handle) c_int;
extern fn sqlite3_prepare_v2(Handle, [*:0]const u8, c_int, *?Handle, ?*anyopaque) c_int;
extern fn sqlite3_bind_text(Handle, c_int, [*]const u8, c_int, ?*anyopaque) c_int;
extern fn sqlite3_step(Handle) c_int;
extern fn sqlite3_column_text(Handle, c_int) ?[*:0]const u8;
extern fn sqlite3_finalize(Handle) c_int;
extern fn sqlite3_errmsg(Handle) [*:0]const u8;

handle: Handle,

pub fn open(path: [*:0]const u8) !Database {
    var handle: ?Handle = null;
    const status = sqlite3_open_v2(path, &handle, 2 | 4 | 0x40 | 0x00010000, null);
    const db = Database{ .handle = handle orelse return error.Database };
    errdefer db.close();
    if (status != 0) return error.Database;
    try db.exec("PRAGMA foreign_keys=ON", &.{});
    try db.exec("PRAGMA cache_size=-256", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS sessions(id TEXT PRIMARY KEY, directory TEXT NOT NULL, title TEXT NOT NULL, created INTEGER DEFAULT (unixepoch()*1000), updated INTEGER DEFAULT (unixepoch()*1000), goal TEXT)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS messages(id TEXT PRIMARY KEY, session TEXT REFERENCES sessions ON DELETE CASCADE, role TEXT NOT NULL, body TEXT NOT NULL, created INTEGER DEFAULT (unixepoch()*1000))", &.{});
    try db.exec("CREATE INDEX IF NOT EXISTS history ON messages(session)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS inbox(id TEXT PRIMARY KEY, session TEXT REFERENCES sessions ON DELETE CASCADE, body TEXT NOT NULL, ready INTEGER)", &.{});
    try db.exec("CREATE VIRTUAL TABLE IF NOT EXISTS documents USING fts5(session UNINDEXED,source UNINDEXED, body)", &.{});
    return db;
}

pub fn close(db: Database) void {
    _ = sqlite3_close(db.handle);
}

fn statement(db: Database, sql: [:0]const u8, args: []const Text) !Handle {
    var stmt: ?Handle = null;
    if (sqlite3_prepare_v2(db.handle, sql, -1, &stmt, null) != 0) {
        std.log.err("SQL: {s}\n{s}", .{ sqlite3_errmsg(db.handle), sql });
        return error.Database;
    }
    errdefer _ = sqlite3_finalize(stmt.?);
    for (args, 1..) |arg, i| {
        if (sqlite3_bind_text(stmt.?, @intCast(i), arg.ptr, @intCast(arg.len), null) != 0) return error.Database;
    }
    return stmt.?;
}

pub fn exec(db: Database, sql: [:0]const u8, args: []const Text) !void {
    const stmt = try db.statement(sql, args);
    defer _ = sqlite3_finalize(stmt);
    switch (sqlite3_step(stmt)) {
        101 => {},
        19 => return error.Conflict,
        else => return error.Database,
    }
}

pub fn query(db: Database, a: Allocator, sql: [:0]const u8, args: []const Text) !Text {
    const stmt = try db.statement(sql, args);
    defer _ = sqlite3_finalize(stmt);
    switch (sqlite3_step(stmt)) {
        100 => {},
        101 => return error.NotFound,
        else => return error.Database,
    }
    const result = sqlite3_column_text(stmt, 0) orelse return "null";
    return a.dupe(u8, std.mem.span(result));
}

// Use a separate read-only handle. Never run Zig schema migrations on OpenCode's database.
pub fn activeKeys(a: Allocator, path: [:0]const u8) !?[]const u8 {
    var handle: ?Handle = null;
    const status = sqlite3_open_v2(path, &handle, 1, null);
    const db = Database{ .handle = handle orelse return null };
    defer db.close();
    if (status != 0) return null;
    if (std.mem.eql(u8, try db.query(a, "SELECT count(*) FROM sqlite_schema WHERE name='credential'", &.{}), "0")) return null;
    return try db.query(a,
        \\SELECT json_group_object(integration_id,json_object('key',json_extract(value,'$.key')))
        \\FROM credential WHERE active=1 AND integration_id IS NOT NULL AND json_extract(value,'$.type')='key'
        \\AND integration_id NOT LIKE 'mcp\\_%' ESCAPE '\'
    , &.{});
}

extern fn sqlite3_bind_blob(Handle, c_int, [*]const u8, c_int, ?*anyopaque) c_int;
extern fn sqlite3_column_blob(Handle, c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(Handle, c_int) c_int;

pub fn insertBytes(db: Database, sql: [:0]const u8, args: []const Text, bytes: Text) !void {
    const stmt = try db.statement(sql, args);
    defer _ = sqlite3_finalize(stmt);
    if (sqlite3_bind_blob(stmt, @intCast(args.len + 1), bytes.ptr, @intCast(bytes.len), null) != 0) return error.Database;
    if (sqlite3_step(stmt) != 101) return error.Database;
}

pub fn bytesAt(db: Database, a: Allocator, sql: [:0]const u8, args: []const Text) !Text {
    const stmt = try db.statement(sql, args);
    defer _ = sqlite3_finalize(stmt);
    switch (sqlite3_step(stmt)) {
        100 => {},
        101 => return error.NotFound,
        else => return error.Database,
    }
    const bytes = sqlite3_column_blob(stmt, 0) orelse return "";
    return a.dupe(u8, bytes[0..@intCast(sqlite3_column_bytes(stmt, 0))]);
}
