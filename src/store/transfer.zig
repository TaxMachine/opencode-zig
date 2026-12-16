const std = @import("std");
const Db = @import("database.zig");
const Catalog = @import("../model/catalog.zig");
const Text = []const u8;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS imported_messages(id TEXT PRIMARY KEY REFERENCES messages ON DELETE CASCADE,projection TEXT NOT NULL)", &.{});
}

pub fn serialize(db: Db, a: Allocator, info: Text, rows: Text, sanitize: bool) !Text {
    // A sanitized archive is built from a whitelist. Unknown metadata and
    // nested tool payloads must not reintroduce paths or attachment bytes.
    const head = if (sanitize) try db.query(a,
        \\SELECT json_object('id',?1->>'$.data.id','title','[redacted:session-title]',
        \\ 'location',json_object('directory','/[redacted]'),'projectID','global',
        \\ 'time',json_object('created',?1->>'$.data.time.created','updated',?1->>'$.data.time.updated'))
    , &.{info}) else try db.query(a, "SELECT ?->'data'", &.{info});
    return db.query(a,
        \\SELECT json_object('data',json_object('info',json(?1),'messages',json_group_array(json(
        \\ CASE WHEN ?3='0' THEN value ELSE json_object('id',value->>'id','type',value->>'type',
        \\ 'sessionID',?1->>'id','time',json_object('created',value->>'$.time.created','completed',value->>'$.time.completed'),
        \\ 'text','[redacted:message]','content',json_array(json_object('type','text','text','[redacted:message]'))) END))))
        \\ FROM json_each(?2) WHERE (value->>'type'!='assistant' OR value->>'$.time.completed' IS NOT NULL)
        \\ AND NOT(value->>'type' IN ('shell','compaction') AND coalesce(value->>'status','')='running')
    , &.{ head, rows, if (sanitize) "1" else "0" });
}

const Input = struct {
    info: struct {
        id: Text,
        title: ?Text = null,
        parentID: ?Text = null,
        model: ?Catalog.Ref = null,
        agent: ?Text = null,
        metadata: ?Value = null,
    },
    location: ?struct { directory: Text } = null,
    messages: []const Value,
};

pub fn restore(db: Db, a: Allocator, body: Text, root: Text, default_model: Text, comptime identifier: anytype) !Text {
    const input = std.json.parseFromSliceLeaky(Input, a, body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
    const info = input.info;
    const sid = try identifier(a, "ses_", info.id);
    const directory = if (input.location) |location| location.directory else root;
    if (!std.fs.path.isAbsolute(directory) or std.mem.indexOfScalar(u8, directory, 0) != null) return error.Invalid;
    const exists = try db.query(a, "SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?)", &.{sid});
    if (eq(u8, exists, "1")) return error.Conflict;
    if (info.parentID) |parent| _ = try db.query(a, "SELECT 1 FROM sessions WHERE id=?", &.{parent});
    try db.exec("INSERT INTO sessions(id,title,directory,created,updated) VALUES(?1,?2,?3,coalesce(?4->>'$.info.time.created',unixepoch()*1000),coalesce(?4->>'$.info.time.updated',unixepoch()*1000))", &.{ sid, info.title orelse "New session", directory, body });
    try db.exec("INSERT INTO origins(session,agent,parent) VALUES(?,?,nullif(?,''))", &.{ sid, info.agent orelse "build", info.parentID orelse "" });
    const model = if (info.model) |ref| try std.json.Stringify.valueAlloc(a, ref, .{}) else default_model;
    try db.exec("INSERT INTO selections VALUES(?,?)", &.{ sid, model });
    if (info.metadata) |metadata| try db.exec("INSERT INTO properties(session,metadata) VALUES(?,?)", &.{ sid, try std.json.Stringify.valueAlloc(a, metadata, .{}) });
    for (input.messages) |message| {
        if (message != .object) return error.Invalid;
        const id = message.object.get("id") orelse return error.Invalid;
        const role = message.object.get("type") orelse return error.Invalid;
        if (id != .string or role != .string) return error.Invalid;
        _ = try identifier(a, "msg_", id.string);
        const allowed = [_]Text{ "assistant", "user", "synthetic", "system", "skill", "shell", "compaction", "agent-switched", "model-switched", "location-switched", "idle" };
        for (allowed) |kind| {
            if (eq(u8, kind, role.string)) break;
        } else return error.Invalid;
        const projection = try std.json.Stringify.valueAlloc(a, message, .{});
        if (eq(u8, role.string, "assistant")) {
            const time = message.object.get("time") orelse continue;
            if (time != .object or (time.object.get("completed") orelse Value.null) == .null) continue;
        }
        if (eq(u8, role.string, "shell") or eq(u8, role.string, "compaction")) {
            const status = message.object.get("status") orelse Value.null;
            if (status == .string and eq(u8, status.string, "running")) continue;
        }
        const taken = try db.query(a, "SELECT EXISTS(SELECT 1 FROM messages WHERE id=?1 UNION ALL SELECT 1 FROM inbox WHERE id=?1 UNION ALL SELECT 1 FROM prior WHERE id=?1)", &.{id.string});
        if (eq(u8, taken, "1")) return error.Conflict;
        try db.exec(
            \\INSERT INTO messages(id,session,role,body,created) VALUES(?1,?2,?3,
            \\ coalesce(?4->>'text',?4->>'summary',(SELECT group_concat(value->>'text',char(10)) FROM json_each(?4,'$.content') WHERE value->>'type'='text'),''),
            \\ coalesce(?4->>'$.time.created',unixepoch()*1000))
        , &.{ id.string, sid, role.string, projection });
        try db.exec("INSERT INTO imported_messages VALUES(?,?)", &.{ id.string, projection });
        if (eq(u8, role.string, "assistant")) try restoreCalls(db, id.string, projection);
    }
    return sid;
}

fn restoreCalls(db: Db, id: Text, projection: Text) !void {
    try db.exec(
        \\INSERT INTO spans(message,request,replies)
        \\SELECT ?1,json_object('role','assistant','content',(SELECT body FROM messages WHERE id=?1),
        \\ 'tool_calls',json_group_array(json_object('type','function','id',value->>'id','function',
        \\ json_object('name',value->>'name','arguments',coalesce(value->>'$.state.input','{}'))))),
        \\ json_group_array(json_object('role','tool','tool_call_id',value->>'id','content',
        \\ coalesce(value->>'$.state.content',value->>'$.state.error','Interrupted')))
        \\ FROM json_each(?2,'$.content') WHERE value->>'type'='tool' HAVING count(*)>0
    , &.{ id, projection });
}
