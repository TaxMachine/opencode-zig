//! Context usage: the same accounting the original reports, so the desktop's
//! Context tab shows the live window instead of an empty ring. The provider's
//! own prompt tokens calibrate the estimates, exactly like the original.
const std = @import("std");
const Db = @import("database.zig");
const Catalog = @import("../model/catalog.zig");
const Request = @import("../net/http.zig").Request;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eq = std.mem.eql;
const media = @import("../model/media.zig");

pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS step_usage(message TEXT PRIMARY KEY REFERENCES messages ON DELETE CASCADE, seq INTEGER, counters TEXT NOT NULL)", &.{});
}
pub fn record(db: Db, job: anytype) !void {
    const counters = try std.json.Stringify.valueAlloc(job.arena.allocator(), job.usage, .{});
    try db.exec("INSERT INTO step_usage SELECT ?1,coalesce(max(seq),0),?2 FROM session_log WHERE session=?3", &.{ job.id, counters, job.session });
}

/// The buckets the original reports, in its order.
const Category = enum {
    codemode,
    files,
    shell,
    agents,
    media,
    compaction,
    notices,
    skills,
    agents_global,
    agents_local,
    mcp,
    cm_catalog,
    baseline,
    reasoning,
    chat,
};

const Dim = media.Dim;

/// One wire item of the context: a message part with its bucket, label and
/// the direction that marks Code Mode request/response tokens.
const Item = struct {
    category: Category,
    label: Text,
    tokens: usize,
    chars: usize,
    id: Text,
    seq: u64 = 0,
    role: Text = "user",
    wire: Text = "",
    dir: Text = "",
    is_cm: bool = false,
    media_bytes: usize = 0,
    dim: ?Dim = null,
};

const Bucket = struct {
    id: Category,
    tokens: usize = 0,
    count: usize = 0,
    in_tok: usize = 0,
    out_tok: usize = 0,
    items: std.ArrayList(BucketItem) = .empty,
};

const Step = struct {
    seq: u64,
    messageID: Text,
    prompt: u64,
    input: u64,
    output: u64,
    reasoning: u64,
    cacheRead: u64,
    cacheWrite: u64,
    modelKey: Text = "",
};

const PromptPart = struct { label: Text, source: Text, chars: usize, tokens: usize, text: ?Text = null };
const BucketItem = struct {
    id: Text,
    label: Text,
    tokens: usize,
    chars: usize,
    inTok: ?usize = null,
    outTok: ?usize = null,
};
const BucketOut = struct {
    id: Text,
    tokens: usize,
    count: usize,
    items: []const BucketItem,
    inTok: ?usize = null,
    outTok: ?usize = null,
};
const StepOut = struct {
    seq: u64,
    messageID: Text,
    prompt: u64,
    input: u64,
    output: u64,
    reasoning: u64,
    cacheRead: u64,
    cacheWrite: u64,
    delta: i64,
    primary: ?Text = null,
    label: Text,
};
const RawPart = struct {
    index: usize,
    slot: Text,
    wire: Text,
    role: Text,
    category: Text,
    title: Text,
    chars: usize,
    tokens: usize,
    offsetTokens: usize,
    text: ?Text = null,
};
const Counts = struct { input: u64 = 0, cacheRead: u64 = 0, cacheWrite: u64 = 0 };
const CacheStep = struct { input: u64 = 0, cacheRead: u64 = 0, cacheWrite: u64 = 0 };

/// The message rows of the current epoch: everything since the last
/// compaction, with the assistant call, its replies and its usage.
const Message = struct {
    seq: u64,
    id: Text,
    role: Text,
    body: Text = "",
    request: ?Value = null,
    replies: ?Value = null,
    reasoning: ?Text = null,
    usage: ?Value = null,
    files: ?Value = null,
    content: ?Value = null,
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

/// The original estimates prose at four characters per token and dense tool
/// output at three and a half.
fn estimate(chars: usize, cpt: f64) usize {
    if (chars == 0) return 0;
    return @intFromFloat(@round(@as(f64, @floatFromInt(chars)) / cpt));
}

/// Audio and video are counted by their size; a video costs at least what one
/// frame, an image, does. Images and PDFs have fixed estimates.
fn estimateMedia(mime: Text, base64_length: usize) usize {
    var buffer: [64]u8 = undefined;
    const lower = if (mime.len <= buffer.len) std.ascii.lowerString(buffer[0..mime.len], mime) else return 0;
    if (std.mem.startsWith(u8, lower, "image/")) return 1500;
    if (eq(u8, lower, "application/pdf")) return 2000;
    if (std.mem.startsWith(u8, lower, "video/")) return @max(1500, (base64_length + 499) / 500);
    if (std.mem.startsWith(u8, lower, "audio/")) return (base64_length + 649) / 650;
    return 0;
}

fn compact(a: Allocator, value: Text, max: usize) Text {
    var out: std.ArrayList(u8) = .empty;
    var last_space = true;
    for (value) |char| {
        const space = char == ' ' or char == '\t' or char == '\n' or char == '\r';
        if (space) {
            if (last_space) continue;
            out.append(a, ' ') catch return value;
            last_space = true;
        } else {
            out.append(a, char) catch return value;
            last_space = false;
        }
    }
    const trimmed = std.mem.trim(u8, out.items, " ");
    return trimmed[0..@min(trimmed.len, max)];
}

fn field(value: ?Value, key: Text) ?Value {
    const object = value orelse return null;
    if (object != .object) return null;
    return object.object.get(key);
}
fn text(value: ?Value) ?Text {
    const item = value orelse return null;
    return if (item == .string) item.string else null;
}
fn number(value: ?Value) u64 {
    const item = value orelse return 0;
    return switch (item) {
        .integer => if (item.integer < 0) 0 else @intCast(item.integer),
        .float => if (item.float < 0) 0 else @intFromFloat(item.float),
        else => 0,
    };
}

/// The bucket a tool call belongs to, following the original's rules: file
/// tools, shell tools and Code Mode's own calls; everything else is Code Mode.
const Class = struct { category: Category, is_cm: bool };
fn classify(name: Text) Class {
    if (eq(u8, name, "read") or eq(u8, name, "edit") or eq(u8, name, "write") or eq(u8, name, "grep") or
        eq(u8, name, "glob") or eq(u8, name, "ls") or eq(u8, name, "list")) return .{ .category = .files, .is_cm = false };
    if (eq(u8, name, "shell") or eq(u8, name, "bash")) return .{ .category = .shell, .is_cm = false };
    if (eq(u8, name, "skill") or std.mem.startsWith(u8, name, "skill_")) return .{ .category = .skills, .is_cm = false };
    if (eq(u8, name, "subagent") or eq(u8, name, "task")) return .{ .category = .agents, .is_cm = false };
    return .{ .category = .codemode, .is_cm = true };
}

/// The label the original gives a tool call: its path, command or name.
fn toolLabel(a: Allocator, name: Text, arguments: Text) Text {
    const parsed = std.json.parseFromSliceLeaky(Value, a, arguments, .{}) catch return name;
    if (parsed != .object) return name;
    const path = text(parsed.object.get("path")) orelse text(parsed.object.get("filePath")) orelse text(parsed.object.get("pattern")) orelse "";
    if (path.len > 0) return path;
    const command = text(parsed.object.get("command")) orelse "";
    if (command.len > 0) return compact(a, command, 48);
    const query = text(parsed.object.get("query")) orelse text(parsed.object.get("description")) orelse text(parsed.object.get("id")) orelse "";
    if (query.len > 0) return compact(a, query, 48);
    return name;
}

/// The bytes a data URL carries.
fn dataBytes(uri: Text) usize {
    const sep = std.mem.indexOf(u8, uri, ";base64,") orelse return 0;
    return (uri.len - sep - 8) * 3 / 4;
}

/// The assistant step a message reports, when the provider counted it.
fn stepFor(a: Allocator, message: Message) !?Step {
    if (!eq(u8, message.role, "assistant")) return null;
    const usage = message.usage orelse return null;
    if (usage != .object) return null;
    const input = number(usage.object.get("input"));
    const cache_read = number(usage.object.get("cacheRead"));
    const cache_write = number(usage.object.get("cacheWrite"));
    const prompt = input + cache_read + cache_write;
    // A step the provider did not count carries no context.
    if (prompt == 0) return null;
    var model_key: Text = "";
    if (usage.object.get("model")) |model| {
        if (model == .object) {
            const provider = text(model.object.get("providerID")) orelse "";
            const id = text(model.object.get("id")) orelse "";
            model_key = try std.fmt.allocPrint(a, "{s}/{s}", .{ provider, id });
        }
    }
    return .{
        .seq = message.seq,
        .messageID = message.id,
        .prompt = prompt,
        .input = input,
        .output = number(usage.object.get("output")),
        .reasoning = number(usage.object.get("reasoning")),
        .cacheRead = cache_read,
        .cacheWrite = cache_write,
        .modelKey = model_key,
    };
}

/// The wire items one message contributes to the context, in wire order.
fn itemsFor(a: Allocator, message: Message) ![]const Item {
    var items: std.ArrayList(Item) = .empty;
    const wire = try std.fmt.allocPrint(a, "messages[{d}]", .{message.seq});
    if (eq(u8, message.role, "assistant")) {
        if (message.reasoning) |reasoning| {
            if (reasoning.len > 0) try items.append(a, .{
                .category = .reasoning,
                .label = if (compact(a, reasoning, 56).len == 0) "Reasoning" else compact(a, reasoning, 56),
                .tokens = estimate(reasoning.len, 4.0),
                .chars = reasoning.len,
                .id = try std.fmt.allocPrint(a, "reason-{d}", .{message.seq}),
                .seq = message.seq,
                .role = "assistant",
                .wire = wire,
            });
        }
        if (message.request) |request| {
            if (request == .object) {
                if (text(request.object.get("content"))) |content| {
                    if (content.len > 0) try items.append(a, .{
                        .category = .chat,
                        .label = if (compact(a, content, 56).len == 0) "Assistant reply" else compact(a, content, 56),
                        .tokens = estimate(content.len, 4.0),
                        .chars = content.len,
                        .id = try std.fmt.allocPrint(a, "text-{d}", .{message.seq}),
                        .seq = message.seq,
                        .role = "assistant",
                        .wire = wire,
                    });
                }
                if (request.object.get("tool_calls")) |calls| {
                    if (calls == .array) {
                        for (calls.array.items, 0..) |call, index| {
                            if (call != .object) continue;
                            const spec = call.object.get("function") orelse continue;
                            if (spec != .object) continue;
                            const name = text(spec.object.get("name")) orelse continue;
                            const arguments = text(spec.object.get("arguments")) orelse "{}";
                            const call_id = text(call.object.get("id")) orelse try std.fmt.allocPrint(a, "call-{d}", .{index});
                            const class = classify(name);
                            const label = toolLabel(a, name, arguments);
                            const chars = name.len + arguments.len;
                            const part_wire = try std.fmt.allocPrint(a, "messages[{d}].content[{d}]", .{ message.seq, index + 1 });
                            try items.append(a, .{
                                .category = class.category,
                                .label = label,
                                .tokens = estimate(chars, 3.5),
                                .chars = chars,
                                .id = try std.fmt.allocPrint(a, "{s}:{s}", .{ message.id, call_id }),
                                .seq = message.seq,
                                .role = "assistant",
                                .wire = part_wire,
                                .dir = "in",
                                .is_cm = class.is_cm,
                            });
                            // The result of the same call joins its item.
                            if (message.replies) |replies| {
                                if (replies == .array and index < replies.array.items.len) {
                                    const reply = replies.array.items[index];
                                    if (reply == .object) {
                                        if (text(reply.object.get("content"))) |content| {
                                            if (content.len > 0) try items.append(a, .{
                                                .category = class.category,
                                                .label = label,
                                                .tokens = estimate(content.len, 3.5),
                                                .chars = content.len,
                                                .id = try std.fmt.allocPrint(a, "{s}:{s}", .{ message.id, call_id }),
                                                .seq = message.seq,
                                                .role = "assistant",
                                                .wire = part_wire,
                                                .dir = "out",
                                                .is_cm = class.is_cm,
                                            });
                                        }
                                        if (reply.object.get("files")) |files| {
                                            if (files == .array) {
                                                for (files.array.items) |file| {
                                                    if (file != .object) continue;
                                                    const mime_type = text(file.object.get("mime")) orelse continue;
                                                    const uri = text(file.object.get("uri")) orelse continue;
                                                    const base64_length = blk: {
                                                        const sep = std.mem.indexOf(u8, uri, ";base64,") orelse break :blk 0;
                                                        break :blk uri.len - sep - 8;
                                                    };
                                                    const tok = estimateMedia(mime_type, base64_length);
                                                    if (tok == 0) continue;
                                                    try items.append(a, .{
                                                        .category = .media,
                                                        .label = text(file.object.get("name")) orelse mime_type,
                                                        .tokens = tok,
                                                        .chars = 0,
                                                        .id = try std.fmt.allocPrint(a, "{s}:{s}:media", .{ message.id, call_id }),
                                                        .seq = message.seq,
                                                        .role = "assistant",
                                                        .wire = part_wire,
                                                        .media_bytes = dataBytes(uri),
                                                        .dim = try media.dimensions(a, mime_type, uri),
                                                    });
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return items.items;
    }
    if (eq(u8, message.role, "user") or eq(u8, message.role, "synthetic")) {
        if (message.body.len > 0) try items.append(a, .{
            .category = if (eq(u8, message.role, "synthetic")) .notices else .chat,
            .label = if (compact(a, message.body, 56).len == 0) "User message" else compact(a, message.body, 56),
            .tokens = @max(1, estimate(message.body.len, 4.0)),
            .chars = message.body.len,
            .id = try std.fmt.allocPrint(a, "user-{d}", .{message.seq}),
            .seq = message.seq,
            .role = if (eq(u8, message.role, "synthetic")) "system" else "user",
            .wire = wire,
        });
        // Attachments follow the prompt text in wire order: text ones join the
        // files bucket, images and media their own.
        if (message.files) |files| {
            if (files == .array) {
                for (files.array.items, 0..) |file, index| {
                    if (file != .object) continue;
                    const mime_type = text(file.object.get("mime")) orelse continue;
                    const uri = text(file.object.get("uri")) orelse "";
                    const name = text(file.object.get("name")) orelse "";
                    const base64_length = blk: {
                        const sep = std.mem.indexOf(u8, uri, ";base64,") orelse break :blk 0;
                        break :blk uri.len - sep - 8;
                    };
                    if (std.mem.startsWith(u8, mime_type, "text/") or eq(u8, mime_type, "application/json")) {
                        const label = if (name.len > 0) name else "attachment";
                        try items.append(a, .{
                            .category = .files,
                            .label = label,
                            .tokens = estimate(base64_length * 3 / 4, 4.0),
                            .chars = base64_length * 3 / 4,
                            .id = try std.fmt.allocPrint(a, "file-{d}:{d}", .{ message.seq, index }),
                            .seq = message.seq,
                            .role = "user",
                            .wire = wire,
                        });
                        continue;
                    }
                    const tok = estimateMedia(mime_type, base64_length);
                    if (tok == 0) continue;
                    try items.append(a, .{
                        .category = .media,
                        .label = if (name.len > 0) name else mime_type,
                        .tokens = tok,
                        .chars = 0,
                        .id = try std.fmt.allocPrint(a, "input-{d}:{d}", .{ message.seq, index }),
                        .seq = message.seq,
                        .role = "user",
                        .wire = wire,
                        .media_bytes = dataBytes(uri),
                        .dim = try media.dimensions(a, mime_type, uri),
                    });
                }
            }
        }
        return items.items;
    }
    if (eq(u8, message.role, "compaction")) {
        if (message.body.len > 0) try items.append(a, .{
            .category = .compaction,
            .label = "Compaction checkpoint",
            .tokens = estimate(message.body.len, 4.0),
            .chars = message.body.len,
            .id = try std.fmt.allocPrint(a, "compaction-{d}", .{message.seq}),
            .seq = message.seq,
            .role = "user",
            .wire = wire,
        });
        return items.items;
    }
    if (eq(u8, message.role, "skill")) {
        if (message.body.len > 0) try items.append(a, .{
            .category = .skills,
            .label = "Skill",
            .tokens = estimate(message.body.len, 4.0),
            .chars = message.body.len,
            .id = try std.fmt.allocPrint(a, "skill-{d}", .{message.seq}),
            .seq = message.seq,
            .role = "user",
            .wire = wire,
        });
        return items.items;
    }
    if (message.body.len > 0) try items.append(a, .{
        .category = .notices,
        .label = message.role,
        .tokens = @max(1, estimate(message.body.len, 4.0)),
        .chars = message.body.len,
        .id = try std.fmt.allocPrint(a, "{s}-{d}", .{ message.role, message.seq }),
        .seq = message.seq,
        .role = "system",
        .wire = wire,
    });
    return items.items;
}

fn commit(buckets: *[15]Bucket, a: Allocator, merged: *std.StringHashMap(usize), item: Item, tokens: usize) !void {
    if (tokens == 0) return;
    var bucket = &buckets[@intFromEnum(item.category)];
    bucket.tokens += tokens;
    if (item.is_cm and std.mem.eql(u8, item.dir, "in")) bucket.in_tok += tokens;
    if (item.is_cm and std.mem.eql(u8, item.dir, "out")) bucket.out_tok += tokens;
    if (merged.get(item.id)) |at| {
        const hit = &bucket.items.items[at];
        hit.tokens += tokens;
        hit.chars += item.chars;
        if (std.mem.eql(u8, item.dir, "in")) {
            hit.inTok = (hit.inTok orelse 0) + tokens;
        } else if (std.mem.eql(u8, item.dir, "out")) {
            hit.outTok = (hit.outTok orelse 0) + tokens;
        }
    } else {
        try bucket.items.append(a, .{
            .id = item.id,
            .label = item.label,
            .tokens = tokens,
            .chars = item.chars,
            .inTok = if (std.mem.eql(u8, item.dir, "in")) tokens else null,
            .outTok = if (std.mem.eql(u8, item.dir, "out")) tokens else null,
        });
        if (item.id.len > 0) try merged.put(item.id, bucket.items.items.len - 1);
        bucket.count += 1;
    }
}

/// The largest request the model takes while leaving room for its reply: 15%
/// of the window, or 16k when that is more.
fn windowLimits(limits: Value) struct { limit: u64, trigger: ?u64, reserve: ?u64 } {
    const window = blk: {
        if (limits != .object) break :blk 0;
        const input = number(limits.object.get("input"));
        const context = number(limits.object.get("context"));
        if (input > 0 and context > 0) break :blk @min(input, context);
        break :blk if (input > 0) input else context;
    };
    if (window == 0) return .{ .limit = 0, .trigger = null, .reserve = null };
    const share: u64 = @intFromFloat(@floor(@as(f64, @floatFromInt(window)) * 0.15));
    const reserve = @max(share, if (window >= 32000) @as(u64, 16000) else 0);
    if (reserve >= window) return .{ .limit = window, .trigger = null, .reserve = null };
    return .{ .limit = window, .trigger = window - reserve, .reserve = reserve };
}

pub fn read(db: Db, a: Allocator, req: Request, sid: Text, raw_mode: bool, ref: Catalog.Ref, limits: Value, catalog: Text, system_text: Text, system_label: Text) !Text {
    const include = try flag(req, if (raw_mode) "includePrompt" else "includeText");
    const top = std.fmt.parseInt(usize, req.param("topItems") orelse "12", 10) catch return error.Invalid;
    if (top < 1 or top > 50) return error.Invalid;

    const summary = try std.json.parseFromSliceLeaky(struct {
        seq: u64,
        compactions: usize,
    }, a, try db.query(a,
        \\SELECT json_object('seq',coalesce((SELECT max(seq) FROM session_log WHERE session=?1),0),
        \\ 'compactions',(SELECT count(*) FROM messages WHERE session=?1 AND role='compaction'))
    , &.{sid}), .{});

    // The system prompt and the tool definitions are the request's fixed
    // prefix; the original reports them as their own parts.
    var system: std.ArrayList(PromptPart) = .empty;
    const agent_id = try db.query(a, "SELECT coalesce((SELECT agent FROM origins WHERE session=?),'build')", &.{sid});
    const agent_system = try db.query(a, "SELECT coalesce((SELECT info->>'system' FROM profiles JOIN origins ON profiles.id=agent AND profiles.root=(SELECT directory FROM sessions WHERE id=?1) WHERE session=?1),'')", &.{sid});
    if (agent_system.len > 0) try system.append(a, .{
        .label = try std.fmt.allocPrint(a, "Agent prompt: {s}", .{agent_id}),
        .source = try std.fmt.allocPrint(a, "agent/{s}", .{agent_id}),
        .chars = agent_system.len,
        .tokens = estimate(agent_system.len, 4.0),
        .text = if (include) agent_system else null,
    });
    try system.append(a, .{
        .label = system_label,
        .source = "core/system",
        .chars = system_text.len,
        .tokens = estimate(system_text.len, 4.0),
        .text = if (include) system_text else null,
    });

    var tools: std.ArrayList(PromptPart) = .empty;
    var tool_chars: usize = 0;
    if (std.json.parseFromSliceLeaky([]Value, a, catalog, .{})) |parsed| {
        for (parsed) |tool| {
            if (tool != .object) continue;
            const spec = tool.object.get("function") orelse continue;
            if (spec != .object) continue;
            const name = text(spec.object.get("name")) orelse continue;
            const description = text(spec.object.get("description")) orelse "";
            const parameters = spec.object.get("parameters") orelse Value.null;
            const body = try std.json.Stringify.valueAlloc(a, .{ .name = name, .description = description, .inputSchema = parameters }, .{});
            tool_chars += body.len;
            try tools.append(a, .{
                .label = name,
                .source = try std.fmt.allocPrint(a, "tool/{s}", .{name}),
                .chars = body.len,
                .tokens = estimate(body.len, 3.5),
                .text = if (include) body else null,
            });
        }
    } else |_| {}

    // The epoch's messages, with their assistant calls and usage.
    const rows = try db.query(a,
        \\WITH epoch AS (SELECT coalesce(max(rowid),0) boundary FROM messages WHERE session=?1 AND role='compaction')
        \\SELECT json_group_array(json(item)) FROM (
        \\ SELECT json_object('seq',m.rowid,'id',m.id,'role',m.role,'body',m.body,
        \\ 'request',CASE WHEN json_valid(s.request) THEN json(s.request) ELSE NULL END,'replies',CASE WHEN json_valid(s.replies) THEN json(s.replies) ELSE NULL END,'reasoning',s.reasoning,'usage',CASE WHEN json_valid(u.counters) THEN json(u.counters) ELSE NULL END,
        \\ 'files',CASE WHEN json_valid(mi.extra) THEN json(mi.extra->'$.files') ELSE NULL END,
        \\ 'content',CASE WHEN json_valid(mi.content) THEN json(mi.content) ELSE NULL END) AS item
        \\ FROM messages m
        \\ LEFT JOIN spans s ON s.message=m.id
        \\ LEFT JOIN step_usage u ON u.message=m.id
        \\ LEFT JOIN message_inputs mi ON mi.id=m.id
        \\ WHERE m.session=?1 AND m.rowid >= (SELECT boundary FROM epoch)
        \\ ORDER BY m.rowid)
    , &.{sid});
    const messages = try std.json.parseFromSliceLeaky([]Message, a, rows, .{ .ignore_unknown_fields = true });

    var buckets: [15]Bucket = undefined;
    for (&buckets, 0..) |*bucket, index| bucket.* = .{ .id = @enumFromInt(index) };
    var merged: std.StringHashMap(usize) = .init(a);
    var pending: std.ArrayList(Item) = .empty;
    var all: std.ArrayList(Item) = .empty;
    var steps: std.ArrayList(StepOut) = .empty;
    var dims: std.ArrayList(Dim) = .empty;
    var media_count: usize = 0;
    var media_bytes: usize = 0;
    var prev_prompt: ?u64 = null;
    var prev_model: ?Text = null;
    var last: ?Step = null;
    var session_counts = Counts{};
    var misses: usize = 0;

    // The fixed prefix goes straight into its bucket, like the original.
    for (system.items, 0..) |part, index| {
        if (part.tokens == 0) continue;
        var bucket = &buckets[@intFromEnum(Category.baseline)];
        bucket.tokens += part.tokens;
        bucket.count += 1;
        bucket.items.append(a, .{ .id = try std.fmt.allocPrint(a, "sys:{d}:{s}", .{ index, part.source }), .label = part.label, .tokens = part.tokens, .chars = part.chars }) catch {};
    }
    if (tools.items.len > 0) {
        // The wire holds the definitions as one JSON array, separators included.
        const chars = tool_chars + tools.items.len + 1;
        const tokens = estimate(chars, 3.5);
        if (tokens > 0) {
            var bucket = &buckets[@intFromEnum(Category.cm_catalog)];
            bucket.tokens += tokens;
            bucket.count += 1;
            bucket.items.append(a, .{ .id = "tools", .label = try std.fmt.allocPrint(a, "Tool definitions ({d})", .{tools.items.len}), .tokens = tokens, .chars = chars }) catch {};
        }
    }

    for (messages) |message| {
        if (try stepFor(a, message)) |step| {
            const changed = if (prev_model) |model| !eq(u8, model, step.modelKey) else false;
            const is_first = prev_prompt == null or changed;
            const delta: i64 = if (is_first) @intCast(step.prompt) else @as(i64, @intCast(step.prompt)) - @as(i64, @intCast(prev_prompt.?));
            // A provider that drops prior-turn thinking makes the prompt drop;
            // the reasoning bucket shrinks with it.
            if (!is_first and delta < 0) {
                const rsn = &buckets[@intFromEnum(Category.reasoning)];
                if (rsn.tokens > 0) {
                    const keep: usize = @intCast(@max(0, @as(i64, @intCast(rsn.tokens)) + delta));
                    const scale = @as(f64, @floatFromInt(keep)) / @as(f64, @floatFromInt(rsn.tokens));
                    rsn.tokens = keep;
                    for (rsn.items.items) |*hit| hit.tokens = @intFromFloat(@round(@as(f64, @floatFromInt(hit.tokens)) * scale));
                    var kept: usize = 0;
                    for (rsn.items.items) |hit| {
                        if (hit.tokens > 0) {
                            rsn.items.items[kept] = hit;
                            kept += 1;
                        }
                    }
                    rsn.items.shrinkRetainingCapacity(kept);
                    rsn.count = kept;
                }
            }
            var estimated: usize = 0;
            for (pending.items) |item| estimated += item.tokens;
            const ratio = if (!is_first and delta > 0 and estimated > 0) @as(f64, @floatFromInt(delta)) / @as(f64, @floatFromInt(estimated)) else 1.0;
            const calibrated = !is_first and delta > 0 and estimated > 0 and ratio >= 0.3 and ratio <= 3.0;
            var remainder = delta;
            var totals = [_]usize{0} ** 15;
            var largest: usize = 0;
            var largest_label: Text = "";
            for (pending.items, 0..) |item, index| {
                var tokens = item.tokens;
                if (calibrated) {
                    tokens = if (index == pending.items.len - 1)
                        @intCast(@max(0, remainder))
                    else
                        @intFromFloat(@round(@as(f64, @floatFromInt(item.tokens)) * ratio));
                    remainder -= @as(i64, @intCast(tokens));
                }
                try commit(&buckets, a, &merged, item, tokens);
                if (tokens > largest) {
                    largest = tokens;
                    largest_label = item.label;
                }
                if (tokens > 0) totals[@intFromEnum(item.category)] += tokens;
            }
            var primary: ?Category = null;
            var best: usize = 0;
            for (totals, 0..) |total, index| {
                if (total <= best) continue;
                best = total;
                primary = @enumFromInt(index);
            }
            if (primary == null and is_first and system.items.len > 0) primary = .baseline;
            const label = if (largest_label.len > 0) largest_label else if (is_first) "initial request" else "continuation";
            try steps.append(a, .{
                .seq = step.seq,
                .messageID = step.messageID,
                .prompt = step.prompt,
                .input = step.input,
                .output = step.output,
                .reasoning = step.reasoning,
                .cacheRead = step.cacheRead,
                .cacheWrite = step.cacheWrite,
                .delta = delta,
                .primary = if (primary) |value| @tagName(value) else null,
                .label = label[0..@min(label.len, 64)],
            });
            session_counts.input += step.input;
            session_counts.cacheRead += step.cacheRead;
            session_counts.cacheWrite += step.cacheWrite;
            if (steps.items.len > 1 and !changed and step.prompt > 0 and @as(f64, @floatFromInt(step.cacheRead)) / @as(f64, @floatFromInt(step.prompt)) < 0.5) misses += 1;
            prev_prompt = step.prompt;
            prev_model = step.modelKey;
            last = step;
            pending.clearRetainingCapacity();
        }
        const items = try itemsFor(a, message);
        for (items) |item| {
            try pending.append(a, item);
            try all.append(a, item);
        }
    }
    // Without a measured step the estimates stand on their own.
    if (steps.items.len == 0) {
        for (pending.items) |item| try commit(&buckets, a, &merged, item, item.tokens);
    }
    // Media is only reported for the context the last measured step saw.
    const through: u64 = if (last) |step| step.seq else std.math.maxInt(u64);
    for (all.items) |item| {
        if (item.category != .media or item.seq > through) continue;
        media_count += 1;
        media_bytes += item.media_bytes;
        if (item.dim) |value| try dims.append(a, value);
    }

    var out: std.ArrayList(BucketOut) = .empty;
    for (&buckets) |*bucket| {
        if (bucket.tokens == 0) continue;
        std.mem.sort(BucketItem, bucket.items.items, {}, struct {
            fn lessThan(_: void, left: BucketItem, right: BucketItem) bool {
                return left.tokens > right.tokens;
            }
        }.lessThan);
        // Only the Code Mode bucket reports request/response tokens.
        const shown = bucket.items.items[0..@min(top, bucket.items.items.len)];
        var items: std.ArrayList(BucketItem) = .empty;
        for (shown) |item| {
            try items.append(a, .{
                .id = item.id,
                .label = item.label,
                .tokens = item.tokens,
                .chars = item.chars,
                .inTok = if (bucket.id == .codemode) item.inTok else null,
                .outTok = if (bucket.id == .codemode) item.outTok else null,
            });
        }
        try out.append(a, .{
            .id = @tagName(bucket.id),
            .tokens = bucket.tokens,
            .count = bucket.count,
            .items = items.items,
            .inTok = if (bucket.id == .codemode and bucket.in_tok > 0) bucket.in_tok else null,
            .outTok = if (bucket.id == .codemode and bucket.out_tok > 0) bucket.out_tok else null,
        });
    }
    std.mem.sort(BucketOut, out.items, {}, struct {
        fn lessThan(_: void, left: BucketOut, right: BucketOut) bool {
            return left.tokens > right.tokens;
        }
    }.lessThan);

    var total: usize = 0;
    for (out.items) |bucket| total += bucket.tokens;

    if (raw_mode) {
        var parts: std.ArrayList(RawPart) = .empty;
        var offset: usize = 0;
        for (system.items) |part| {
            try parts.append(a, .{
                .index = parts.items.len,
                .slot = "system",
                .wire = try std.fmt.allocPrint(a, "system[{d}]", .{parts.items.len}),
                .role = "system",
                .category = "baseline",
                .title = part.label,
                .chars = part.chars,
                .tokens = part.tokens,
                .offsetTokens = offset,
                .text = if (include) part.text else null,
            });
            offset += part.tokens;
        }
        if (tools.items.len > 0) {
            const chars = tool_chars + tools.items.len + 1;
            const tokens = estimate(chars, 3.5);
            var joined: std.ArrayList(u8) = .empty;
            if (include) {
                try joined.append(a, '[');
                for (tools.items, 0..) |tool, index| {
                    if (index > 0) try joined.append(a, ',');
                    if (tool.text) |body| try joined.appendSlice(a, body);
                }
                try joined.append(a, ']');
            }
            try parts.append(a, .{
                .index = parts.items.len,
                .slot = "tools",
                .wire = "tools.definitions[]",
                .role = "tools",
                .category = "cm_catalog",
                .title = try std.fmt.allocPrint(a, "Tool definitions ({d})", .{tools.items.len}),
                .chars = if (include) joined.items.len else chars,
                .tokens = tokens,
                .offsetTokens = offset,
                .text = if (include) joined.items else null,
            });
            offset += tokens;
        }
        for (all.items) |item| {
            try parts.append(a, .{
                .index = parts.items.len,
                .slot = "messages",
                .wire = item.wire,
                .role = item.role,
                .category = @tagName(item.category),
                .title = item.label,
                .chars = item.chars,
                .tokens = item.tokens,
                .offsetTokens = offset,
            });
            offset += item.tokens;
        }
        return encode(a, .{
            .sessionID = sid,
            .throughSeq = summary.seq,
            .source = "estimated",
            .model = ref,
            .measuredPrompt = if (last) |step| step.prompt else 0,
            .parts = parts.items,
        });
    }

    const window = windowLimits(limits);
    return encode(a, .{
        .sessionID = sid,
        .throughSeq = summary.seq,
        .compacted = summary.compactions > 0,
        .compactionCount = summary.compactions,
        .estimatedTotal = total,
        .window = .{
            .measured = if (last) |step| step.prompt else 0,
            .limit = window.limit,
            .compactionTrigger = window.trigger,
            .reserve = window.reserve,
            .model = ref,
            .lastOutput = if (last) |step| step.output else 0,
            .lastReasoning = if (last) |step| step.reasoning else 0,
        },
        .cache = .{
            .last = if (last) |step| CacheStep{ .input = step.input, .cacheRead = step.cacheRead, .cacheWrite = step.cacheWrite } else CacheStep{},
            .session = CacheStep{ .input = session_counts.input, .cacheRead = session_counts.cacheRead, .cacheWrite = session_counts.cacheWrite },
            .misses = misses,
        },
        .media = .{ .count = media_count, .bytes = media_bytes, .dims = if (dims.items.len > 0) dims.items else null },
        .prompt = .{ .source = "estimated", .system = system.items, .tools = tools.items },
        .buckets = out.items,
        .steps = if (steps.items.len > 200) steps.items[steps.items.len - 200 ..] else steps.items,
    });
}
