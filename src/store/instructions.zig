//! Session instruction entries are snapshotted inside the same transaction as
//! the step claim. An edit during inference belongs to the next step.
const std = @import("std");
const Db = @import("database.zig");
const Request = @import("../net/http.zig").Request;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const limit = 256 * 1024;
pub const prefix = "instructions/entries";

pub fn init(db: Db) !void {
    try db.exec(
        \\CREATE TABLE IF NOT EXISTS instruction_entries(
        \\ session TEXT REFERENCES sessions ON DELETE CASCADE,
        \\ key TEXT NOT NULL, value TEXT, announced TEXT, PRIMARY KEY(session,key))
    , &.{});
}

pub fn route(db: Db, a: Allocator, req: Request, sid: Text, action: Text) !Text {
    if (std.mem.eql(u8, action, prefix) and req.method == .get) {
        return db.query(a,
            \\SELECT json_object('data',json_group_array(json_object('key',key,'value',json(value))))
            \\FROM (SELECT key,value FROM instruction_entries WHERE session=? AND value IS NOT NULL ORDER BY key)
        , &.{sid});
    }
    if (!std.mem.startsWith(u8, action, prefix ++ "/")) return error.NotFound;
    const key = std.Uri.percentDecodeInPlace(try a.dupe(u8, action[prefix.len + 1 ..]));
    if (key.len == 0) return error.Invalid;
    for (key, 0..) |ch, i| {
        if (std.ascii.isLower(ch) or std.ascii.isDigit(ch)) continue;
        if (i == 0 or (ch != '.' and ch != '_' and ch != '-')) return error.Invalid;
    }
    if (req.method == .delete) {
        try db.exec("UPDATE instruction_entries SET value=NULL WHERE session=? AND key=?", &.{ sid, key });
        return "";
    }
    if (req.method != .put) return error.NotFound;
    const input = std.json.parseFromSliceLeaky(struct { value: Value }, a, req.body, .{}) catch return error.Invalid;
    const value = try std.json.Stringify.valueAlloc(a, input.value, .{});
    if (value.len > limit) {
        const message = try std.fmt.allocPrint(a, "Instruction entry value is {d} bytes; the limit is {d} bytes", .{ value.len, limit });
        req.reply(413, try std.json.Stringify.valueAlloc(a, .{ ._tag = "InstructionEntryValueTooLargeError", .actualBytes = value.len, .maxBytes = limit, .message = message }, .{}));
        return error.Deferred;
    }
    try db.exec("INSERT INTO instruction_entries(session,key,value) VALUES(?,?,?) ON CONFLICT(session,key) DO UPDATE SET value=excluded.value", &.{ sid, key, value });
    return "";
}

pub fn snapshot(db: Db, a: Allocator, sid: Text, announce: bool) !Text {
    const rows = try db.query(a,
        \\SELECT json_group_array(json_object('key',key,'value',value,'changed',announced IS NOT NULL AND announced IS NOT value))
        \\FROM (SELECT * FROM instruction_entries WHERE session=? AND (value IS NOT NULL OR announced IS NOT NULL) ORDER BY key)
    , &.{sid});
    if (std.mem.eql(u8, rows, "[]")) return "";
    const Entry = struct { key: Text, value: ?Text, changed: u8 };
    const entries = try std.json.parseFromSliceLeaky([]Entry, a, rows, .{});
    var blocks: std.ArrayList(Text) = .empty;
    for (entries) |entry| {
        const raw = entry.value orelse {
            try blocks.append(a, try std.fmt.allocPrint(a, "The context under \"{s}\" no longer applies. Disregard it.", .{entry.key}));
            continue;
        };
        if (entry.changed != 0) try blocks.append(a, try std.fmt.allocPrint(a, "The context under \"{s}\" changed and supersedes the previous value:", .{entry.key}));
        const value = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
        const text = if (value == .string) value.string else try std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2 });
        try blocks.append(a, try std.fmt.allocPrint(a, "<context key=\"{s}\">\n{s}\n</context>", .{ entry.key, text }));
    }
    if (announce) try db.exec("UPDATE instruction_entries SET announced=value WHERE session=? AND announced IS NOT value", &.{sid});
    return std.mem.join(a, "\n", blocks.items);
}
