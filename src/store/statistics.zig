//! Aggregate local and read-only history without copying transcripts into Zig.
const std = @import("std");
const Db = @import("database.zig");
const Request = @import("../net/http.zig").Request;
const Text = []const u8;

const tokens =
    \\json_object('input',coalesce(sum(input),0),'output',coalesce(sum(output),0),
    \\ 'reasoning',coalesce(sum(reasoning),0),'cache',json_object('read',coalesce(sum(cache_read),0),'write',coalesce(sum(cache_write),0)))
;
const query =
    \\WITH records AS (
    \\ SELECT m.id,m.session,m.role,m.created,im.projection AS data,u.counters,s.ref
    \\ FROM messages m LEFT JOIN step_usage u ON u.message=m.id LEFT JOIN imported_messages im ON im.id=m.id
    \\ LEFT JOIN selections s ON s.session=m.session
    \\ UNION ALL SELECT id,session,role,created,data,NULL,NULL FROM prior
    \\), filtered AS MATERIALIZED (
    \\ SELECT r.id,r.session,r.role,r.created,o.parent,
    \\ coalesce(r.data->'model',r.counters->'model',r.ref) AS model,
    \\ coalesce(r.data->>'$.tokens.input',r.counters->>'input',0) AS input,
    \\ coalesce(r.data->>'$.tokens.output',r.counters->>'output',0) AS output,
    \\ coalesce(r.data->>'$.tokens.reasoning',r.counters->>'reasoning',0) AS reasoning,
    \\ coalesce(r.data->>'$.tokens.cache.read',r.counters->>'cacheRead',0) AS cache_read,
    \\ coalesce(r.data->>'$.tokens.cache.write',r.counters->>'cacheWrite',0) AS cache_write,
    \\ coalesce(r.data->>'cost',r.counters->>'cost',0) AS cost
    \\ FROM records r LEFT JOIN origins o ON o.session=r.session
    \\ WHERE r.role IN ('user','assistant') AND r.created>=CAST(?1 AS INTEGER) AND r.created<CAST(?2 AS INTEGER)
    \\ AND (?3='' OR coalesce(o.project,'global')=?3)
    \\), steps AS (SELECT * FROM filtered WHERE role='assistant' AND id NOT LIKE 'msg_shell_%'),
    \\ days AS (SELECT date(created/1000+coalesce((SELECT seconds FROM stats_zone WHERE ts<=created/1000 ORDER BY ts DESC LIMIT 1),0),'unixepoch') AS day,count(*) AS n FROM steps GROUP BY day ORDER BY day),
    \\ streaks AS (SELECT count(*) AS n FROM (SELECT julianday(day)-row_number() OVER(ORDER BY day) AS grp FROM days) GROUP BY grp),
    \\ models AS (SELECT model,count(*) AS n,sum(cost) AS cost,
++ tokens ++
    \\ AS usage FROM steps WHERE model IS NOT NULL GROUP BY model ORDER BY n DESC),
    \\ calls AS (
    \\ SELECT c.value->>'$.function.name' AS name,
    \\ CASE WHEN r.value IS NULL THEN 'unfinished' WHEN r.value->>'content' LIKE '{"error":%' THEN 'error' ELSE 'completed' END AS status
    \\ FROM steps JOIN spans ON message=steps.id JOIN json_each(request,'$.tool_calls') c
    \\ LEFT JOIN json_each(replies) r ON c.key=r.key WHERE ?4!='none'
    \\ UNION ALL SELECT data->>'name',data->>'$.state.status' FROM steps JOIN prior_parts ON message_id=steps.id
    \\ WHERE ?4!='none' AND data->>'type'='tool'
    \\), tools AS (SELECT name,count(*) AS n,count(*) FILTER(WHERE status='completed') AS ok,
    \\ count(*) FILTER(WHERE status='error') AS failed FROM calls GROUP BY name ORDER BY n DESC),
    \\ totals AS (SELECT json_object('calls',coalesce(sum(n),0),'succeeded',coalesce(sum(ok),0),
    \\ 'failed',coalesce(sum(failed),0),'unfinished',coalesce(sum(n-ok-failed),0)) AS result FROM tools)
    \\ SELECT json_object('data',json_object(
    \\ 'range',json_object('from',coalesce(CAST(nullif(?1,'') AS INTEGER),(SELECT min(created) FROM filtered),CAST(?2 AS INTEGER)),'to',CAST(?2 AS INTEGER)),
    \\ 'sessions',(SELECT count(DISTINCT session) FROM filtered WHERE parent IS NULL),
    \\ 'subagents',(SELECT count(DISTINCT session) FROM filtered WHERE parent IS NOT NULL),
    \\ 'prompts',(SELECT count(*) FROM filtered WHERE role='user' AND parent IS NULL),
    \\ 'steps',count(*),'tokens',
++ tokens ++
    \\ ,'cost',coalesce(sum(cost),0),'activeDays',(SELECT count(*) FROM days),'streak',coalesce((SELECT max(n) FROM streaks),0),
    \\ 'activity',json((SELECT json_group_array(json_object('date',day,'steps',n)) FROM days)),
    \\ 'models',json((SELECT json_group_array(json_object('model',json(model),'steps',n,'cost',cost,'tokens',json(usage))) FROM models)),
    \\ 'tools',json_patch(json_object('mode',?4),json_object('totals',CASE WHEN ?4!='none' THEN json((SELECT result FROM totals)) END,
    \\ 'usage',CASE WHEN ?4='detail' THEN json((SELECT json_group_array(json_object('name',name,'calls',n,'succeeded',ok,'failed',failed,'unfinished',n-ok-failed)) FROM tools)) END)))) FROM steps
;

pub fn read(io: std.Io, db: Db, a: std.mem.Allocator, req: Request) !Text {
    const mode = req.param("tools") orelse "summary";
    if (!std.mem.eql(u8, mode, "summary") and !std.mem.eql(u8, mode, "none") and !std.mem.eql(u8, mode, "detail")) return error.Invalid;
    const from = req.param("from") orelse "";
    const to = req.param("to") orelse try db.query(a, "SELECT CAST(unixepoch('subsec')*1000 AS INTEGER)", &.{});
    const end = std.fmt.parseInt(i64, to, 10) catch return error.Invalid;
    if (from.len != 0) {
        const start = std.fmt.parseInt(i64, from, 10) catch return error.Invalid;
        if (start > end) return error.Invalid;
    }
    const zone = std.Uri.percentDecodeInPlace(try a.dupe(u8, req.param("timezone") orelse "UTC"));
    try db.exec("CREATE TEMP TABLE IF NOT EXISTS stats_zone(ts INTEGER PRIMARY KEY, seconds INTEGER)", &.{});
    try db.exec("DELETE FROM stats_zone", &.{});
    if (!std.mem.eql(u8, zone, "UTC")) try offsets(db, io, a, zone);
    return db.query(a, query, &.{ from, to, req.param("project") orelse "", mode });
}

// Use local zoneinfo transitions without mutating process-wide TZ. Requests
// can run alongside provider and shell workers using different time zones.
fn offsets(db: Db, io: std.Io, a: std.mem.Allocator, zone: Text) !void {
    for (zone) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_+-/", ch) == null) return error.Invalid;
    }
    const path = try std.mem.concat(a, u8, &.{ "/usr/share/zoneinfo/", zone });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024)) catch return error.Invalid;
    var reader = std.Io.Reader.fixed(bytes);
    var tz = std.Tz.parse(a, &reader) catch return error.Invalid;
    defer tz.deinit();
    if (tz.timetypes.len == 0) return error.Invalid;
    const Offset = struct { ts: i64, seconds: i32 };
    const rows = try a.alloc(Offset, tz.transitions.len + 1);
    rows[0] = .{ .ts = std.math.minInt(i64), .seconds = tz.timetypes[0].offset };
    for (tz.transitions, 1..) |change, i| rows[i] = .{ .ts = change.ts, .seconds = change.timetype.offset };
    try db.exec("INSERT OR REPLACE INTO stats_zone SELECT value->>'ts',value->>'seconds' FROM json_each(?)", &.{try std.json.Stringify.valueAlloc(a, rows, .{})});
}
