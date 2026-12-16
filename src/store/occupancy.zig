//! Store provider counters per step. Reconstruct the current context on demand
//! so inspecting a session doesn't require persisting another copy of each prompt.
const std = @import("std");
const Db = @import("database.zig");
const Catalog = @import("../model/catalog.zig");
const Request = @import("../net/http.zig").Request;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eq = std.mem.eql;

pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS step_usage(message TEXT PRIMARY KEY REFERENCES messages ON DELETE CASCADE, seq INTEGER, counters TEXT NOT NULL)", &.{});
}
pub fn record(db: Db, job: anytype) !void {
    const counters = try std.json.Stringify.valueAlloc(job.arena.allocator(), job.usage, .{});
    try db.exec("INSERT INTO step_usage SELECT ?1,coalesce(max(seq),0),?2 FROM session_log WHERE session=?3", &.{ job.id, counters, job.session });
}
const Counts = struct { input: u64 = 0, cacheRead: u64 = 0, cacheWrite: u64 = 0 };
const Step = struct { seq: u64, messageID: Text, prompt: u64, input: u64, output: u64, reasoning: u64, cacheRead: u64, cacheWrite: u64, delta: i64 = 0, label: Text = "Model step" };
const Part = struct { index: usize, slot: Text, wire: Text, role: Text, category: Text, title: Text, chars: usize, tokens: usize, offsetTokens: usize, text: ?Text = null };
const PromptPart = struct { label: Text, source: Text, chars: usize, tokens: usize, text: ?Text };
const Item = struct { id: Text, label: Text, tokens: usize, chars: usize };
const Bucket = struct { id: Text, tokens: usize = 0, count: usize = 0, items: []const Item = &.{} };
const Index = struct {
    parts: std.ArrayList(Part) = .empty,
    tools: std.ArrayList(PromptPart) = .empty,
    total: usize = 0,
    fn add(self: *Index, a: Allocator, slot: Text, role: Text, category: Text, title: Text, chars: usize, text: ?Text) !void {
        const tokens = (chars + 3) / 4;
        try self.parts.append(a, .{ .index = self.parts.items.len, .slot = slot, .wire = slot, .role = role, .category = category, .title = title, .chars = chars, .tokens = tokens, .offsetTokens = self.total, .text = text });
        self.total += tokens;
    }
    fn buckets(self: Index, a: Allocator, top: usize) ![]const Bucket {
        var result: std.ArrayList(Bucket) = .empty;
        for ([_]Text{ "baseline", "chat", "notices", "compaction", "shell", "mcp", "files", "media", "agents" }) |category| {
            var bucket = Bucket{ .id = category };
            var items: std.ArrayList(Item) = .empty;
            for (self.parts.items) |part| {
                if (!eq(u8, part.category, category)) continue;
                bucket.count += 1;
                bucket.tokens += part.tokens;
                var pos: usize = 0;
                while (pos < items.items.len and items.items[pos].tokens >= part.tokens) pos += 1;
                if (pos >= top) continue;
                try items.insert(a, pos, .{ .id = try std.fmt.allocPrint(a, "part-{d}", .{part.index}), .label = part.title, .tokens = part.tokens, .chars = part.chars });
                if (items.items.len > top) _ = items.pop();
            }
            if (bucket.count == 0) continue;
            bucket.items = items.items;
            try result.append(a, bucket);
        }
        return result.items;
    }
};
fn flag(req: Request, key: Text) !bool {
    const value = req.param(key) orelse return false;
    if (eq(u8, value, "true")) return true;
    if (eq(u8, value, "false")) return false;
    return error.Invalid;
}
fn encode(a: Allocator, data: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, .{ .data = data }, .{ .emit_null_optional_fields = false });
}
const Summary = struct { seq: u64, compactions: usize, mediaCount: usize, mediaBytes: usize };
const Row = struct { role: Text, chars: usize, kind: Text };
pub fn read(db: Db, a: Allocator, req: Request, sid: Text, raw: bool, ref: Catalog.Ref, limit: u64, catalog: Text) !Text {
    const include = try flag(req, if (raw) "includePrompt" else "includeText");
    const top = std.fmt.parseInt(usize, req.param("topItems") orelse "12", 10) catch return error.Invalid;
    if (top < 1 or top > 50) return error.Invalid;
    var index = Index{};
    const tools = try std.json.parseFromSliceLeaky([]Value, a, catalog, .{});
    for (tools) |tool| {
        const name = tool.object.get("function").?.object.get("name").?.string;
        const body = try std.json.Stringify.valueAlloc(a, tool, .{});
        const text = if (include) body else null;
        try index.add(a, "tools", "tools", "baseline", name, body.len, text);
        try index.tools.append(a, .{ .label = name, .source = "tools", .chars = body.len, .tokens = (body.len + 3) / 4, .text = text });
    }
    const summary = try std.json.parseFromSliceLeaky(Summary, a, try db.query(a,
        \\SELECT json_object('seq',coalesce((SELECT max(seq) FROM session_log WHERE session=?1),0),
        \\ 'compactions',(SELECT count(*) FROM messages WHERE session=?1 AND role='compaction'),
        \\ 'mediaCount',count(*),'mediaBytes',coalesce(sum(length(f.value->>'uri')*3/4),0))
        \\ FROM messages m JOIN message_inputs mi ON mi.id=m.id,json_each(mi.extra,'$.files') f
        \\ WHERE m.session=?1 AND m.rowid>=coalesce((SELECT max(rowid) FROM messages WHERE session=?1 AND role='compaction'),0)
        \\ AND f.value->>'uri' LIKE 'data:image/%'
    , &.{sid}), .{});
    const rows = try db.query(a,
        \\WITH epoch AS (SELECT coalesce(max(rowid),0) boundary FROM messages WHERE session=?1 AND role='compaction'),
        \\ parts AS (
        \\ SELECT 0 layer,seq,0 pos,role,coalesce(length(data->>'text'),length(data->>'content'),0) chars,'chat' kind FROM prior,epoch WHERE session=?1 AND boundary=0 AND role IN ('assistant','user')
        \\ UNION ALL SELECT 1,m.rowid,0,CASE WHEN m.role='assistant' THEN 'assistant' ELSE 'user' END,
        \\ length(coalesce(s.request,m.body)),CASE m.role WHEN 'synthetic' THEN 'notices' WHEN 'compaction' THEN 'compaction' ELSE 'chat' END
        \\ FROM messages m LEFT JOIN spans s ON s.message=m.id,epoch WHERE m.session=?1 AND m.rowid>=boundary
        \\ UNION ALL SELECT 1,m.rowid,r.key+1,'tool',length(r.value),CASE json_extract(s.request,'$.tool_calls['||r.key||'].function.name') WHEN 'bash' THEN 'shell' WHEN 'mcp' THEN 'mcp' ELSE 'files' END
        \\ FROM messages m JOIN spans s ON s.message=m.id,json_each(s.replies) r,epoch WHERE m.session=?1 AND m.rowid>=boundary)
        \\ SELECT json_group_array(json_object('role',role,'chars',chars,'kind',kind)) FROM (SELECT * FROM parts ORDER BY layer,seq,pos)
    , &.{sid});
    for (try std.json.parseFromSliceLeaky([]Row, a, rows, .{})) |row| try index.add(a, "messages", row.role, row.kind, row.role, row.chars, null);
    const history = try db.query(a,
        \\SELECT json_group_array(json_object('seq',seq,'messageID',id,'prompt',input+read+write,'input',input,'output',output,'reasoning',reasoning,'cacheRead',read,'cacheWrite',write)) FROM (
        \\ SELECT seq,m.id,counters->>'input' input,counters->>'output' output,coalesce(counters->>'cacheRead',0) read,
        \\ coalesce(counters->>'cacheWrite',0) write,coalesce(counters->>'reasoning',0) reasoning
        \\ FROM messages m JOIN step_usage ON message=m.id WHERE session=?1 AND m.rowid>=coalesce((SELECT max(rowid) FROM messages WHERE session=?1 AND role='compaction'),0) ORDER BY m.rowid)
    , &.{sid});
    const steps = try std.json.parseFromSliceLeaky([]Step, a, history, .{});
    var last = Counts{};
    var session = Counts{};
    var measured: u64 = 0;
    var misses: usize = 0;
    for (steps) |*step| {
        step.delta = @as(i64, @intCast(step.prompt)) - @as(i64, @intCast(measured));
        measured = step.prompt;
        last = .{ .input = step.input, .cacheRead = step.cacheRead, .cacheWrite = step.cacheWrite };
        session.input += step.input;
        session.cacheRead += step.cacheRead;
        session.cacheWrite += step.cacheWrite;
        if (step.input > 0 and step.cacheRead == 0) misses += 1;
    }
    if (raw) return encode(a, .{ .sessionID = sid, .throughSeq = summary.seq, .source = "estimated", .model = ref, .measuredPrompt = measured, .parts = index.parts.items });
    const latest = if (steps.len > 0) steps[steps.len - 1] else null;
    return encode(a, .{ .sessionID = sid, .throughSeq = summary.seq, .compacted = summary.compactions > 0, .compactionCount = summary.compactions, .estimatedTotal = index.total, .window = .{ .measured = measured, .limit = limit, .model = ref, .lastOutput = if (latest) |step| step.output else 0, .lastReasoning = if (latest) |step| step.reasoning else 0 }, .cache = .{ .last = last, .session = session, .misses = misses }, .media = .{ .count = summary.mediaCount, .bytes = summary.mediaBytes }, .prompt = .{ .source = "estimated", .system = @as([]const PromptPart, &.{}), .tools = index.tools.items }, .buckets = try index.buckets(a, top), .steps = steps });
}
