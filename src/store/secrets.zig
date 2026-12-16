const std = @import("std");
const Db = @import("database.zig");
const http = @import("../net/http.zig");
const Text = []const u8;
const Scope = enum { global, project };
const Input = struct { name: Text, scope: Scope, projectID: ?Text = null, value: Text };
const summary = "json_object('id',id,'name',name,'scope',scope,'projectID',nullif(project,''),'timeCreated',created,'timeUpdated',updated)";

pub fn init(db: Db) !void {
    try db.exec(
        \\CREATE TABLE IF NOT EXISTS environment_secrets(
        \\ id TEXT PRIMARY KEY, scope TEXT NOT NULL,project TEXT NOT NULL,name TEXT NOT NULL,
        \\ value TEXT NOT NULL,created INTEGER,updated INTEGER,UNIQUE(scope,project,name))
    , &.{});
}

fn validate(name: Text, scope: Scope, project: Text) !void {
    if (name.len == 0 or name.len > 128 or std.ascii.isDigit(name[0])) return error.Invalid;
    for (name) |ch| if (ch != '_' and !std.ascii.isUpper(ch) and !std.ascii.isDigit(ch)) return error.Invalid;
    if ((scope == .project) != (project.len != 0)) return error.Invalid;
}

pub fn route(db: Db, a: std.mem.Allocator, req: http.Request) !Text {
    const project = req.param("projectID") orelse "";
    const filter = req.param("scope") orelse "";
    if (req.method == .get) {
        return db.query(a, "SELECT json_object('data',json_group_array(" ++ summary ++ ")) FROM environment_secrets WHERE (?1='' OR scope=?1) AND (?2='' OR project=?2 OR scope='global')", &.{ filter, project });
    }
    const input = switch (req.method) {
        .put => std.json.parseFromSliceLeaky(Input, a, req.body, .{}) catch return error.Invalid,
        .delete => Input{ .scope = std.meta.stringToEnum(Scope, filter) orelse return error.Invalid, .name = req.param("name") orelse return error.Invalid, .value = "", .projectID = project },
        else => return error.NotFound,
    };
    const pid = input.projectID orelse "";
    try validate(input.name, input.scope, pid);
    const scope = @tagName(input.scope);
    // Keep both the event and HTTP response independent of the incoming value.
    const event = try std.json.Stringify.valueAlloc(a, .{ .type = "env_secret.updated", .data = .{ .name = input.name, .scope = scope, .projectID = input.projectID } }, .{});
    if (req.method == .delete) {
        try db.exec("DELETE FROM environment_secrets WHERE scope=? AND project=? AND name=?", &.{ scope, pid, input.name });
        http.broadcast(event);
        return "";
    }
    if (input.value.len == 0 or input.value.len > 65536 or std.mem.indexOfScalar(u8, input.value, 0) != null) return error.Invalid;
    const result = try db.query(a,
        \\INSERT INTO environment_secrets VALUES('sec_'||lower(hex(randomblob(16))),?,?,?,?,unixepoch()*1000,unixepoch()*1000)
        \\ON CONFLICT(scope,project,name) DO UPDATE SET value=excluded.value,updated=excluded.updated
        \\RETURNING json_object('data',
    ++ summary ++ ")", &.{ scope, pid, input.name, input.value });
    http.broadcast(event);
    return result;
}
