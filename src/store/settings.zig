//! User settings are stored in the Zig overlay. Keep the original JSONC
//! documents intact, including comments, credentials and unrelated fields.
const std = @import("std");
const Db = @import("database.zig");
const discovery = @import("discovery.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS settings_patch(id INTEGER PRIMARY KEY, patch TEXT NOT NULL)", &.{});
}

pub fn config(io: std.Io, a: Allocator, db: Db) !Text {
    return scoped(io, a, db, "");
}
pub fn scoped(io: std.Io, a: Allocator, db: Db, directory: Text) !Text {
    const base = try discovery.scoped(io, a, db, directory);
    return db.query(a, "SELECT json_patch(?,coalesce((SELECT patch FROM settings_patch WHERE id=1),'{}'))", &.{base});
}

pub fn read(io: std.Io, a: Allocator, db: Db, model: Text, directory: Text) !Text {
    // Never return raw provider settings or MCP headers through the GUI.
    const doc = try scoped(io, a, db, directory);
    return db.query(a,
        \\SELECT json_array(json_object('type','document','info',json_patch('{}',json_object(
        \\ 'model',json_object('providerID',?2->>'providerID','model',?2->>'id'),
        \\ 'agents',json((SELECT json_group_object(id,json_patch('{}',json_object('model',info->'model','mode',info->>'mode','hidden',info->'hidden'))) FROM profiles WHERE root=?4)),
        \\ 'experimental',json((SELECT json_group_object(key,json(value)) FROM (SELECT key,CASE type WHEN 'true' THEN 'true' ELSE 'false' END value FROM json_each(?1,'$.experimental') WHERE type IN ('true','false')))),
        \\ 'mcp',json_object('servers',json(?3)),
        \\ 'default_agent',?1->>'default_agent','shell',?1->>'shell','plugins',json((SELECT json_group_array(CASE type WHEN 'text' THEN value ELSE value->>0 END) FROM json_each(?1,'$.plugins') WHERE type IN ('text','array')))))))
    , &.{ doc, model, try publicServers(a, db, doc), directory });
}

fn validateModel(value: Value) !void {
    if (value == .null) return;
    if (value != .string) return error.Invalid;
    var names = std.mem.splitScalar(u8, value.string, '#');
    const name = names.first();
    if (names.next()) |variant| {
        if (variant.len == 0 or names.next() != null) return error.Invalid;
    }
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return error.Invalid;
    if (slash == 0 or slash + 1 == name.len) return error.Invalid;
}

pub fn patch(io: std.Io, a: Allocator, db: Db, body: Text) !void {
    const input = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch return error.Invalid;
    if (input != .object) return error.Invalid;
    var entries = input.object.iterator();
    while (entries.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "shell")) {
            if (value == .null) continue;
            if (value != .string or value.string.len == 0 or std.mem.indexOfScalar(u8, value.string, 0) != null) return error.Invalid;
            continue;
        }
        if (value != .object) return error.Invalid;
        var fields = value.object.iterator();
        if (std.mem.eql(u8, key, "agents")) {
            while (fields.next()) |item| {
                const agent = item.value_ptr.*;
                if (item.key_ptr.*.len == 0 or agent != .object or agent.object.count() > 1) return error.Invalid;
                if (agent.object.count() != 0) try validateModel(agent.object.get("model") orelse return error.Invalid);
            }
            continue;
        }
        if (!std.mem.eql(u8, key, "experimental")) return error.Invalid;
        while (fields.next()) |item| {
            const flag = item.key_ptr.*;
            if (!std.mem.eql(u8, flag, "mcp_apps") and !std.mem.eql(u8, flag, "env_secrets")) return error.Invalid;
            if (item.value_ptr.* != .bool and item.value_ptr.* != .null) return error.Invalid;
        }
    }
    // Merge at leaf paths, retaining explicit JSON nulls as deletion markers
    // for values inherited from the original global documents.
    try db.exec("BEGIN", &.{});
    errdefer db.exec("ROLLBACK", &.{}) catch {};
    try db.exec("INSERT OR IGNORE INTO settings_patch VALUES(1,'{}')", &.{});
    var leaves = input.object.iterator();
    while (leaves.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (value != .object) {
            try db.exec("UPDATE settings_patch SET patch=json_set(patch,'$.shell',json(?)) WHERE id=1", &.{try std.json.Stringify.valueAlloc(a, value, .{})});
            continue;
        }
        var nested = value.object.iterator();
        while (nested.next()) |item| {
            const encoded = try std.json.Stringify.valueAlloc(a, item.key_ptr.*, .{});
            const is_agent = std.mem.eql(u8, key, "agents");
            const leaf = if (is_agent) item.value_ptr.object.get("model") orelse continue else item.value_ptr.*;
            const path = try std.fmt.allocPrint(a, "$.{s}.{s}{s}", .{ key, encoded, if (is_agent) @as(Text, ".model") else "" });
            try db.exec("UPDATE settings_patch SET patch=json_set(patch,?,json(?)) WHERE id=1", &.{ path, try std.json.Stringify.valueAlloc(a, leaf, .{}) });
        }
    }
    try @import("profiles.zig").reload(db, try config(io, a, db));
    try db.exec("COMMIT", &.{});
}

// Rune identifies managed integrations by their gateway path. Return only
// the public endpoint and protocol, never credentials or local launch options.
fn publicServers(a: Allocator, db: Db, doc: Text) !Text {
    const raw = try db.query(a,
        \\SELECT json_patch(json_remove(coalesce(?1->'mcp','{}'),'$.servers'),coalesce(?1->'$.mcp.servers','{}'))
    , &.{doc});
    const servers = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    var result = try std.json.parseFromSliceLeaky(Value, a, "{}", .{});
    if (servers != .object) return "{}";
    var entries = servers.object.iterator();
    while (entries.next()) |entry| {
        const config_value = entry.value_ptr.*;
        if (config_value != .object) continue;
        const kind = config_value.object.get("type") orelse continue;
        if (kind != .string) continue;
        var visible = try std.json.parseFromSliceLeaky(Value, a, "{}", .{});
        try visible.object.put(a, "type", kind);
        try result.object.put(a, entry.key_ptr.*, visible);
        if (!std.mem.eql(u8, kind.string, "remote")) continue;
        const url = config_value.object.get("url") orelse continue;
        const oauth = config_value.object.get("oauth") orelse continue;
        if (url != .string or oauth != .bool or oauth.bool) continue;
        const endpoint = url.string[0 .. std.mem.indexOfAny(u8, url.string, "?#") orelse url.string.len];
        const uri = std.Uri.parse(endpoint) catch continue;
        if (uri.host == null or uri.user != null or uri.password != null) continue;
        if (!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) continue;
        const marker = "/api/integration-gateway/";
        const offset = std.mem.lastIndexOf(u8, endpoint, marker) orelse continue;
        const suffix = endpoint[offset + marker.len ..];
        if (suffix.len <= 4 or !std.mem.endsWith(u8, suffix, "/mcp")) continue;
        if (std.mem.indexOfScalar(u8, suffix[0 .. suffix.len - 4], '/') != null) continue;
        try visible.object.put(a, "url", .{ .string = endpoint });
        try visible.object.put(a, "oauth", oauth);
        if (config_value.object.get("protocol")) |protocol| {
            if (protocol == .string) try visible.object.put(a, "protocol", protocol);
        }
        try result.object.put(a, entry.key_ptr.*, visible);
    }
    return std.json.Stringify.valueAlloc(a, result, .{});
}
