const std = @import("std");
const Catalog = @import("../model/catalog.zig");
const Registry = @import("registry.zig");
const Database = @import("../store/database.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Handle = *anyopaque;
extern fn curl_easy_init() ?Handle;
extern fn curl_easy_cleanup(Handle) void;
extern fn curl_easy_setopt(Handle, c_int, ...) c_int;
extern fn curl_easy_perform(Handle) c_int;
extern fn curl_slist_append(?Handle, [*:0]const u8) ?Handle;
extern fn curl_slist_free_all(?Handle) void;

const Rule = struct {
    base: Catalog.Ref,
    light: Catalog.Ref,
    heavy: Catalog.Ref,
    heavyAbove: u32 = 2,
};
const Options = struct {
    decisionModel: ?Catalog.Ref = null,
    // Defaults mirror the plugin's config.ts.
    oracle: struct {
        kind: enum { decision, text, auto } = .auto,
        timeoutMs: u32 = 8000,
        maxCallsPerSession: u32 = 300,
        cacheSize: u32 = 512,
        fallbacks: []const Catalog.Ref = &.{},
        textModel: ?Catalog.Ref = null,
    } = .{},
    router: struct { enabled: bool = false, rules: []const Rule = &.{} } = .{},
    title: struct { enabled: bool = true, maxChars: u32 = 48 } = .{},
    compaction: struct { enabled: bool = true, minTokens: u32 = 2000, keepRecent: u32 = 8 } = .{},
    permissions: struct { enabled: bool = false, maxProbability: f64 = 0.01 } = .{},
    governor: struct { enabled: bool = true, minTokens: u32 = 1200, dropBelow: f64 = 0.12 } = .{},
};
var options: Options = .{};
var plugins: *Registry = undefined;
pub fn init(a: Allocator, io: std.Io, db: Database, registry: *Registry) !void {
    plugins = registry;
    runtime = io;
    try db.exec("CREATE TABLE IF NOT EXISTS judgments(session TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE,calls INTEGER DEFAULT 0,elided INTEGER DEFAULT 0)", &.{});
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const config = try @import("../store/discovery.zig").config(io, tmp, db);
    const raw = db.query(tmp, "SELECT value->'options' FROM json_each(?,'$.plugins') WHERE type='object' AND value->>'package' LIKE '%decisions-governor' LIMIT 1", &.{config}) catch |err| if (err == error.NotFound) return else return err;
    options = std.json.parseFromSliceLeaky(Options, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
    shared = .{ .mode = if (options.oracle.kind == .text) .text else .decision };
    shared.cache = try a.alloc(?Shared.Entry, @min(options.oracle.cacheSize, 4096));
    @memset(shared.cache, null);
}
pub fn title(input: []u8) usize {
    if (!options.title.enabled) return 0;
    return plugins.get("decisions-governor").transform(0, input, options.title.maxChars) catch 0;
}
pub fn historyCap() u32 {
    if (!options.compaction.enabled) return 262144;
    return plugins.get("decisions-governor").run(.{ 3, 262144, options.compaction.keepRecent, options.compaction.minTokens }) catch 262144;
}
pub fn model(selected: Catalog.Ref, prompt: Text) Catalog.Ref {
    if (!options.router.enabled) return selected;
    for (options.router.rules) |rule| {
        if (!std.mem.eql(u8, selected.providerID, rule.base.providerID) or !std.mem.eql(u8, selected.id, rule.base.id)) continue;
        const score = plugins.get("decisions-governor").run(.{ 2, @intCast(prompt.len), rule.heavyAbove, @intCast(std.mem.count(u8, prompt, "\n")) }) catch return selected;
        const candidate = if (score == 1) rule.heavy else rule.light;
        if (std.mem.eql(u8, candidate.providerID, selected.providerID)) return candidate;
    }
    return selected;
}
const Buffer = struct {
    bytes: std.ArrayList(u8) = .empty,
    a: Allocator,
    limit: usize = 65536,
    fn write(ptr: [*]const u8, size: usize, count: usize, self: *Buffer) callconv(.c) usize {
        const n = size * count;
        if (n > self.limit -| self.bytes.items.len) return 0;
        self.bytes.appendSlice(self.a, ptr[0..n]) catch return 0;
        return n;
    }
};

const Route = struct { provider: Text, endpoint: [:0]const u8, authorization: ?Text, modelID: Text, protocol: Catalog.Protocol };
extern fn curl_easy_getinfo(Handle, c_int, ...) c_int;

// State the plugin keeps for the whole process: which decision model is next,
// whether we have dropped to the text model, and the answer cache. Sessions
// call from worker threads, so one lock covers all of it.
const Shared = struct {
    mode: enum { decision, text } = .decision,
    index: usize = 0,
    disabled: bool = false,
    cache: []?Entry = &.{},
    next: usize = 0,
    const Entry = struct { key: [32]u8, answer: Text };
};
var shared: Shared = .{};
var runtime: std.Io = undefined;
var lock: std.Io.Mutex = .init;

fn remember(key: [32]u8, answer: Text) void {
    if (shared.cache.len == 0) return;
    const slot = &shared.cache[shared.next % shared.cache.len];
    if (slot.*) |old| std.heap.page_allocator.free(old.answer);
    const copy = std.heap.page_allocator.dupe(u8, answer) catch return;
    slot.* = .{ .key = key, .answer = copy };
    shared.next += 1;
}
fn lookup(key: [32]u8) ?Text {
    for (shared.cache) |slot| {
        const entry = slot orelse continue;
        if (std.mem.eql(u8, &entry.key, &key)) return entry.answer;
    }
    return null;
}
fn cacheKey(state: Text, questions: Text) [32]u8 {
    var digest: [32]u8 = undefined;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(@tagName(shared.mode));
    // Length-prefixed so the boundary between the two parts cannot shift.
    hash.update(&std.mem.toBytes(state.len));
    hash.update(state);
    hash.update(questions);
    hash.final(&digest);
    return digest;
}

const Outcome = union(enum) { ok: Text, timeout, failed: c_long };

/// One JSON POST. A failure carries its HTTP status so a refusal (401, 403,
/// 404, 429) can be told apart from an outage; a timeout is its own case.
// Option 155 is CURLOPT_TIMEOUT_MS; FAILONERROR stays off because it would
// abort the transfer before the status could be read.
fn post(a: Allocator, route: Route, body: Text) Outcome {
    const handle = curl_easy_init() orelse return .{ .failed = 0 };
    defer curl_easy_cleanup(handle);
    var headers = curl_slist_append(null, "Content-Type: application/json") orelse return .{ .failed = 0 };
    defer curl_slist_free_all(headers);
    if (route.authorization) |auth| headers = curl_slist_append(headers, (a.dupeZ(u8, auth) catch return .{ .failed = 0 }).ptr) orelse return .{ .failed = 0 };
    var result = Buffer{ .a = a, .limit = 262144 };
    if (curl_easy_setopt(handle, 10002, route.endpoint.ptr) != 0 or curl_easy_setopt(handle, 10023, headers) != 0 or
        curl_easy_setopt(handle, 10015, (a.dupeZ(u8, body) catch return .{ .failed = 0 }).ptr) != 0 or
        curl_easy_setopt(handle, 20011, &Buffer.write) != 0 or curl_easy_setopt(handle, 10001, &result) != 0 or
        curl_easy_setopt(handle, 155, @as(c_long, std.math.clamp(options.oracle.timeoutMs, 100, 15000))) != 0) return .{ .failed = 0 };
    const code = curl_easy_perform(handle);
    if (code == 28) return .timeout;
    if (code != 0) return .{ .failed = 0 };
    var status: c_long = 0;
    _ = curl_easy_getinfo(handle, 0x200002, &status);
    if (status < 200 or status >= 300) return .{ .failed = status };
    return .{ .ok = result.bytes.items };
}
/// Errors that mean this model will never answer, as opposed to a blip.
fn permanent(status: c_long) bool {
    return status == 401 or status == 403 or status == 404 or status == 429;
}

fn field(obj: Value, name: Text) Value {
    return if (obj == .object) obj.object.get(name) orelse .null else .null;
}
fn textOf(v: Value) Text {
    return if (v == .string) v.string else "";
}
fn quoted(a: Allocator, v: Value) Text {
    return std.json.Stringify.valueAlloc(a, v, .{}) catch "\"\"";
}

/// Loose JSON: a fenced block, or the outermost braces of prose around them.
fn looseObjectNative(a: Allocator, text: Text) ?Value {
    var raw = text;
    if (std.mem.indexOf(u8, raw, "```")) |open| {
        const fence = raw[open + 3 ..];
        const start = (std.mem.indexOfScalar(u8, fence, '\n') orelse 0) + 1;
        const stop = std.mem.indexOf(u8, fence[start..], "```") orelse return null;
        raw = fence[start .. start + stop];
    }
    const first = std.mem.indexOfScalar(u8, raw, '{') orelse return null;
    const last = std.mem.lastIndexOfScalar(u8, raw, '}') orelse return null;
    if (last <= first) return null;
    const value = std.json.parseFromSliceLeaky(Value, a, raw[first .. last + 1], .{}) catch return null;
    return if (value == .object) value else null;
}

// Allowed answers of one question: choice criteria map each value to a
// description, score criteria list the levels in order.
fn optionsOf(a: Allocator, question: Value) ![]const Text {
    var out: std.ArrayList(Text) = .empty;
    switch (field(question, "criteria")) {
        .array => |list| for (list.items) |item| try out.append(a, textOf(item)),
        .object => |map| for (map.keys()) |key| try out.append(a, key),
        else => {},
    }
    return out.items;
}

// The text model answers plain JSON; reshape it into the decision API's answer
// object so every caller reads one shape whichever mode produced it.
fn answersFromNative(a: Allocator, questions: Value, raw: Value) !Text {
    var answers: std.json.ObjectMap = .empty;
    var it = questions.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const kind = textOf(field(entry.value_ptr.*, "type"));
        const value = field(raw, name);
        var answer: std.json.ObjectMap = .empty;
        if (value == .null) {
            try answer.put(a, "type", .{ .string = "refusal" });
            try answer.put(a, "message", .{ .string = "missing" });
        } else if (std.mem.eql(u8, kind, "noul")) {
            const probability: f64 = switch (value) {
                .integer => @floatFromInt(value.integer),
                .float => value.float,
                .bool => if (value.bool) 1 else 0,
                .string => std.fmt.parseFloat(f64, value.string) catch std.math.nan(f64),
                else => std.math.nan(f64),
            };
            if (!std.math.isFinite(probability)) {
                try answer.put(a, "type", .{ .string = "refusal" });
                try answer.put(a, "message", .{ .string = "invalid" });
            } else {
                try answer.put(a, "type", .{ .string = "noul" });
                try answer.put(a, "noul", .{ .float = std.math.clamp(probability, 0, 1) });
            }
        } else {
            const allowed = try optionsOf(a, entry.value_ptr.*);
            var probabilities: std.json.ObjectMap = .empty;
            var answered = false;
            if (std.mem.eql(u8, kind, "choice")) {
                for (allowed) |option| {
                    try probabilities.put(a, option, .{ .float = 0 });
                    const same = switch (value) {
                        .string => |v| std.mem.eql(u8, v, option),
                        else => std.mem.eql(u8, quoted(a, value), quoted(a, .{ .string = option })),
                    };
                    if (same and !answered) {
                        answered = true;
                        try answer.put(a, "type", .{ .string = "choice" });
                        try answer.put(a, "choice", .{ .string = option });
                        try probabilities.put(a, option, .{ .float = 1 });
                    }
                }
            } else if (value == .integer or value == .float) {
                const score: f64 = if (value == .integer) @floatFromInt(value.integer) else value.float;
                if (score >= 0 and score < @as(f64, @floatFromInt(allowed.len))) {
                    answered = true;
                    try answer.put(a, "type", .{ .string = "score" });
                    try answer.put(a, "score", .{ .float = score });
                    for (allowed, 0..) |_, index| try probabilities.put(a, try std.fmt.allocPrint(a, "{d}", .{index}), .{ .float = if (@as(f64, @floatFromInt(index)) == score) 1 else 0 });
                }
            }
            if (answered) {
                try answer.put(a, "probabilities", .{ .object = probabilities });
                try answer.put(a, "confidence", .{ .float = 1 });
            } else {
                try answer.put(a, "type", .{ .string = "refusal" });
                try answer.put(a, "message", .{ .string = if (std.mem.eql(u8, kind, "choice")) "invalid choice" else "invalid score" });
            }
        }
        try answers.put(a, name, .{ .object = answer });
    }
    const wrapped: Value = .{ .object = answers };
    return std.json.Stringify.valueAlloc(a, .{ .answers = wrapped }, .{});
}

fn textPromptNative(a: Allocator, state: Text, questions: Value) !Text {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "You are a strict classifier. Reply with one JSON object and nothing else.\n", .{});
    try out.print(a, "Shape: {{\"<question name>\": <answer value>}}. Use the exact question names as keys.\n", .{});
    try out.print(a, "probability -> a number from 0 to 1. choice -> one of the listed values. score -> an integer level index, lowest first.\n\n", .{});
    try out.print(a, "EVIDENCE:\n{s}\n\nQUESTIONS:\n", .{state});
    var index: usize = 1;
    var it = questions.object.iterator();
    while (it.next()) |entry| {
        const question = entry.value_ptr.*;
        const kind = textOf(field(question, "type"));
        const allowed = try optionsOf(a, question);
        try out.print(a, "{d}. name=\"{s}\": {s}\n", .{ index, entry.key_ptr.*, textOf(field(question, "instructions")) });
        if (std.mem.eql(u8, kind, "noul")) {
            try out.print(a, "   Answer with a probability from 0 to 1.", .{});
        } else if (std.mem.eql(u8, kind, "choice")) {
            try out.print(a, "   Answer with exactly one of: ", .{});
            for (allowed, 0..) |option, n| {
                if (n > 0) try out.print(a, ", ", .{});
                try out.print(a, "\"{s}\"", .{option});
            }
        } else {
            try out.print(a, "   Answer with the level index from 0 to {d}, lowest first:", .{allowed.len -| 1});
            for (allowed, 0..) |option, n| try out.print(a, " {d}={s},", .{ n, option });
        }
        try out.print(a, "\n", .{});
        index += 1;
    }
    return out.items;
}

// The WASM guest owns the text transforms (prompt building, loose-JSON
// extraction, answer reshaping); the native copies below are the fallback
// for oversized inputs or a missing/failed guest.
fn textPrompt(a: Allocator, state: Text, questions: Value) !Text {
    if (state.len <= 262144) {
        const encoded = std.json.Stringify.valueAlloc(a, questions, .{}) catch return textPromptNative(a, state, questions);
        if (encoded.len <= 262144) {
            if (plugins.get("decisions-governor").callText(a, 10, state, encoded)) |prompt| {
                if (prompt.len > 0) {
                    return prompt;
                }
            } else |_| {}
        }
    }
    return textPromptNative(a, state, questions);
}
fn answersFrom(a: Allocator, questions: Value, raw: Value) !Text {
    const q = std.json.Stringify.valueAlloc(a, questions, .{}) catch return answersFromNative(a, questions, raw);
    const r = std.json.Stringify.valueAlloc(a, raw, .{}) catch return answersFromNative(a, questions, raw);
    if (q.len <= 262144 and r.len <= 262144) {
        if (plugins.get("decisions-governor").callText(a, 11, q, r)) |out| {
            if (out.len > 0) {
                return out;
            }
        } else |_| {}
    }
    return answersFromNative(a, questions, raw);
}
fn looseObject(a: Allocator, text: Text) ?Value {
    if (text.len <= 262144) {
        if (plugins.get("decisions-governor").callText(a, 20, text, "")) |out| {
            if (out.len > 0) {
                const value = std.json.parseFromSliceLeaky(Value, a, out, .{}) catch return looseObjectNative(a, text);
                if (value == .object) return value;
            }
            return looseObjectNative(a, text);
        } else |_| {}
    }
    return looseObjectNative(a, text);
}

pub const Oracle = struct {
    chain: []const Route = &.{},
    text: ?Route = null,
    remaining: u32,
    calls: u32 = 0,

    /// Every failure resolves to an error, so a caller can only ever fall back.
    pub fn ask(self: *Oracle, a: Allocator, state: Text, questions: Value) !Text {
        lock.lockUncancelable(runtime);
        defer lock.unlock(runtime);
        if (shared.disabled) return error.OracleDisabled;
        if (self.calls >= self.remaining) return error.BudgetExhausted;
        const encoded = try std.json.Stringify.valueAlloc(a, questions, .{});
        const key = cacheKey(state, encoded);
        // A repeated question is answered from the cache and costs no call.
        if (lookup(key)) |cached| return a.dupe(u8, cached);
        self.calls += 1;
        if (shared.mode == .text) return self.askText(a, state, questions);
        while (shared.index < self.chain.len) {
            const route = self.chain[shared.index];
            const request = try std.json.Stringify.valueAlloc(a, .{ .model = route.modelID, .state = state, .questions = questions }, .{});
            switch (post(a, route, request)) {
                .ok => |answer| {
                    remember(key, answer);
                    return answer;
                },
                // A slow model says nothing about the next one, so only a real
                // failure moves on down the chain.
                .timeout => {
                    std.log.warn("decision model {s}/{s} timed out", .{ route.provider, route.modelID });
                    return self.degrade(a, state, questions, "timeout");
                },
                .failed => |status| {
                    std.log.warn("decision model {s}/{s} failed: HTTP {d}", .{ route.provider, route.modelID, status });
                    shared.index += 1;
                },
            }
        }
        return self.degrade(a, state, questions, "no decision model left");
    }
    /// The decision models are unusable: drop to the text model if there is
    /// one, otherwise stop asking for the rest of the process.
    fn degrade(self: *Oracle, a: Allocator, state: Text, questions: Value, reason: Text) !Text {
        if (self.text == null) {
            shared.disabled = true;
            std.log.warn("oracle disabled: {s} (no oracle.textModel configured)", .{reason});
            return error.OracleUnavailable;
        }
        shared.mode = .text;
        std.log.warn("oracle falling back to text mode via {s}/{s}: {s}", .{ self.text.?.provider, self.text.?.modelID, reason });
        return self.askText(a, state, questions);
    }
    fn askText(self: *Oracle, a: Allocator, state: Text, questions: Value) !Text {
        const route = self.text orelse {
            shared.disabled = true;
            return error.OracleUnavailable;
        };
        // Keyed by the mode that answered, which differs from the caller's
        // lookup key right after a degrade.
        const key = cacheKey(state, try std.json.Stringify.valueAlloc(a, questions, .{}));
        const request = try std.json.Stringify.valueAlloc(a, .{ .model = route.modelID, .stream = false, .messages = .{.{ .role = "user", .content = try textPrompt(a, state, questions) }} }, .{});
        const body = switch (post(a, route, request)) {
            .ok => |body| body,
            .timeout => {
                std.log.warn("text oracle timed out", .{});
                return error.OracleTimeout;
            },
            .failed => |status| {
                std.log.warn("text oracle failed: HTTP {d}", .{status});
                if (permanent(status)) shared.disabled = true;
                return error.OracleUnavailable;
            },
        };
        const Reply = struct { choices: []const struct { message: struct { content: ?Text = null } } };
        const reply = std.json.parseFromSliceLeaky(Reply, a, body, .{ .ignore_unknown_fields = true }) catch return error.OracleAnswer;
        if (reply.choices.len == 0 or reply.choices[0].message.content == null) return error.OracleAnswer;
        const raw = looseObject(a, reply.choices[0].message.content.?) orelse {
            std.log.warn("text oracle returned unparseable output", .{});
            return error.OracleAnswer;
        };
        const answer = try answersFrom(a, questions, raw);
        remember(key, answer);
        return answer;
    }
};

fn routeFor(a: Allocator, models: Catalog, pick: Catalog.Ref, kind: Text) !?Route {
    for (models.models, models.routes) |item, route| {
        if (!std.mem.eql(u8, item.type, kind) or !std.mem.eql(u8, item.id, pick.id) or !std.mem.eql(u8, item.providerID, pick.providerID)) continue;
        // The text model is asked with plain chat completions.
        if (std.mem.eql(u8, kind, "chat") and route.protocol != .chat) return null;
        return .{ .provider = try a.dupe(u8, pick.providerID), .endpoint = try a.dupeZ(u8, route.endpoint), .authorization = if (route.authorization) |auth| try a.dupe(u8, auth) else null, .modelID = try a.dupe(u8, route.modelID), .protocol = route.protocol };
    }
    return null;
}

/// One oracle per step, sharing the process-wide mode, chain position and
/// cache. An empty chain means no configured decision model is usable.
pub fn oracle(a: Allocator, db: Database, sid: Text, models: Catalog) !?Oracle {
    const pick = options.decisionModel orelse return null;
    if (!plugins.get("decisions-governor").active()) return null;
    const consumed = try db.query(a, "SELECT coalesce((SELECT calls FROM judgments WHERE session=?),0)", &.{sid});
    const used = try std.fmt.parseInt(u32, consumed, 10);
    if (used >= options.oracle.maxCallsPerSession) return null;
    var chain: std.ArrayList(Route) = .empty;
    // The configured model first, then any fallbacks; a provider and model pair
    // is used once, as the plugin's chain() does.
    if (try routeFor(a, models, pick, "decision")) |route| try chain.append(a, route);
    for (options.oracle.fallbacks) |ref| {
        var duplicate = false;
        for (chain.items) |existing| if (std.mem.eql(u8, existing.modelID, ref.id) and std.mem.eql(u8, existing.provider, ref.providerID)) {
            duplicate = true;
        };
        if (duplicate) continue;
        if (try routeFor(a, models, ref, "decision")) |route| try chain.append(a, route);
    }
    const text = if (options.oracle.textModel) |ref| try routeFor(a, models, ref, "chat") else null;
    return .{ .chain = chain.items, .text = text, .remaining = options.oracle.maxCallsPerSession - used };
}

pub fn elide(a: Allocator, oracleClient: *Oracle, intent: Text, body: Text) !bool {
    if (!options.governor.enabled or body.len < options.governor.minTokens *| 4) return false;
    var limit = @min(body.len, 4096);
    while (limit < body.len and (body[limit] & 0xc0) == 0x80) limit -= 1;
    const state = try std.json.Stringify.valueAlloc(a, .{ .request = intent, .excerpt = body[0..limit] }, .{});
    const questions = try std.json.parseFromSliceLeaky(Value, a,
        \\{"needed":{"type":"noul","instructions":"Is this output necessary for answering the request?"}}
    , .{});
    const result = try oracleClient.ask(a, state, questions);
    const reply = try std.json.parseFromSliceLeaky(struct { answers: struct { needed: struct { noul: f64 } } }, a, result, .{ .ignore_unknown_fields = true });
    const probability = reply.answers.needed.noul;
    if (probability < 0 or probability > 1 or !std.math.isFinite(probability)) return false;
    return try plugins.get("decisions-governor").run(.{ 4, @intFromFloat(probability * 1000), @intFromFloat(std.math.clamp(options.governor.dropBelow, 0, 1) * 1000), 0 }) == 1;
}

// Only unambiguous, read-only commands can be considered. Explicit rules and
// grants are evaluated first. An unavailable oracle preserves the prompt.
pub fn lowRisk(client: *Oracle, a: Allocator, command: Text) !bool {
    if (!options.permissions.enabled) return false;
    const commands = [_]Text{ "pwd", "uname", "uname -s", "uname -m", "whoami", "date -u" };
    for (commands) |allowed| {
        if (std.mem.eql(u8, command, allowed)) break;
    } else return false;
    const questions = try std.json.parseFromSliceLeaky(Value, a,
        \\{"destructive":{"type":"noul","instructions":"Could this command change data, exfiltrate information or have side effects?"}}
    , .{});
    const data = try client.ask(a, command, questions);
    const reply = try std.json.parseFromSliceLeaky(struct { answers: struct { destructive: struct { noul: f64 } } }, a, data, .{ .ignore_unknown_fields = true });
    const risk = reply.answers.destructive.noul;
    if (!std.math.isFinite(risk) or risk < 0 or risk > 1) return false;
    return risk <= std.math.clamp(options.permissions.maxProbability, 0, 0.01);
}

pub const unavailable = "Decision model unavailable or timed out. Decide without it.";

// How the plugin's String() shows a question kind that is not a string.
fn shown(a: Allocator, v: Value) Text {
    return switch (v) {
        .string => |s| s,
        .null => "undefined",
        else => quoted(a, v),
    };
}

const Ask = union(enum) {
    invalid: Text,
    ok: struct { evidence: Text, questions: Value },
};

/// The decisions_ask arguments, validated in the plugin's order and with its
/// messages. Questions come out in the decision API's wire shape.
fn parseAskNative(a: Allocator, input: Value) !Ask {
    if (input != .object) return .{ .invalid = "Expected an object with evidence and questions." };
    const evidence = field(input, "evidence");
    if (evidence != .string or std.mem.trim(u8, evidence.string, " \t\n\r").len == 0) return .{ .invalid = "`evidence` must be a non-empty string." };
    const questions = field(input, "questions");
    if (questions != .array or questions.array.items.len == 0) return .{ .invalid = "`questions` must be a non-empty array." };
    var wire: std.json.ObjectMap = .empty;
    for (questions.array.items) |raw| {
        const name = field(raw, "name");
        const instructions = field(raw, "instructions");
        if (name != .string or instructions != .string) return .{ .invalid = "Each question needs `name` and `instructions` strings." };
        const kind = field(raw, "kind");
        const known = kind == .string;
        var question: std.json.ObjectMap = .empty;
        if (known and std.mem.eql(u8, kind.string, "predicate")) {
            var criteria: std.json.ObjectMap = .empty;
            for ([_][]const u8{ "trueCriteria", "falseCriteria" }, [_][]const u8{ "true", "false" }) |from, to| {
                if (field(raw, from) == .string) try criteria.put(a, to, field(raw, from));
            }
            try question.put(a, "type", .{ .string = "noul" });
            try question.put(a, "instructions", instructions);
            if (criteria.count() > 0) try question.put(a, "criteria", .{ .object = criteria });
        } else if (known and std.mem.eql(u8, kind.string, "choice")) {
            const choices = field(raw, "choices");
            if (choices != .array or choices.array.items.len == 0) return .{ .invalid = try std.fmt.allocPrint(a, "Choice question \"{s}\" needs a non-empty `choices` array.", .{name.string}) };
            // Each allowed value maps to an empty description.
            var criteria: std.json.ObjectMap = .empty;
            for (choices.array.items) |choice_value| {
                if (choice_value == .string) try criteria.put(a, choice_value.string, .{ .string = "" });
            }
            try question.put(a, "type", .{ .string = "choice" });
            try question.put(a, "instructions", instructions);
            try question.put(a, "criteria", .{ .object = criteria });
        } else if (known and std.mem.eql(u8, kind.string, "score")) {
            const levels = field(raw, "levels");
            if (levels != .array or levels.array.items.len == 0) return .{ .invalid = try std.fmt.allocPrint(a, "Score question \"{s}\" needs a non-empty `levels` array.", .{name.string}) };
            var criteria: std.json.Array = .init(a);
            for (levels.array.items) |level| {
                if (level == .string) try criteria.append(level);
            }
            try question.put(a, "type", .{ .string = "score" });
            try question.put(a, "instructions", instructions);
            try question.put(a, "criteria", .{ .array = criteria });
        } else return .{ .invalid = try std.fmt.allocPrint(a, "Unknown question kind \"{s}\".", .{shown(a, kind)}) };
        try wire.put(a, name.string, .{ .object = question });
    }
    return .{ .ok = .{ .evidence = evidence.string, .questions = .{ .object = wire } } };
}

const Weighted = struct { value: Value, rank: f64, label: Text = "", probability: Value };
fn byRank(_: void, x: Weighted, y: Weighted) bool {
    return x.rank < y.rank;
}

// The answer shape the plugin's tool returns, as @opencode/ai forms it from the
// decision API's reply: one entry per question, in question order.
fn publicAnswersNative(a: Allocator, questions: Value, wire: Value) !Text {
    const answers = field(wire, "answers");
    var list: std.json.Array = .init(a);
    var it = questions.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const given = field(answers, name);
        const kind = textOf(field(given, "type"));
        const choice = std.mem.eql(u8, kind, "choice");
        var answer: std.json.ObjectMap = .empty;
        try answer.put(a, "name", .{ .string = name });
        if (std.mem.eql(u8, kind, "noul")) {
            try answer.put(a, "type", .{ .string = "predicate" });
            try answer.put(a, "probability", field(given, "noul"));
        } else if (choice or std.mem.eql(u8, kind, "score")) {
            const allowed = try optionsOf(a, entry.value_ptr.*);
            var weighted: std.ArrayList(Weighted) = .empty;
            const probabilities = field(given, "probabilities");
            if (probabilities == .object) {
                var pit = probabilities.object.iterator();
                while (pit.next()) |p| {
                    var label: Text = p.key_ptr.*;
                    // Choices are keyed by their value and ranked as listed;
                    // score levels are keyed by their index.
                    const rank = if (choice) @as(f64, @floatFromInt(blk: {
                        for (allowed, 0..) |option, index| {
                            if (std.mem.eql(u8, option, label)) break :blk index;
                        }
                        break :blk allowed.len;
                    })) else std.fmt.parseFloat(f64, label) catch std.math.nan(f64);
                    if (!choice and rank >= 0 and rank == @trunc(rank) and rank < @as(f64, @floatFromInt(allowed.len))) label = allowed[@intFromFloat(rank)];
                    try weighted.append(a, .{ .value = if (choice) .{ .string = label } else .{ .float = rank }, .rank = rank, .label = label, .probability = p.value_ptr.* });
                }
            }
            std.sort.insertion(Weighted, weighted.items, {}, byRank);
            var ordered: std.json.Array = .init(a);
            for (weighted.items) |w| {
                var item: std.json.ObjectMap = .empty;
                try item.put(a, "value", w.value);
                if (!choice) try item.put(a, "label", .{ .string = w.label });
                try item.put(a, "probability", w.probability);
                try ordered.append(.{ .object = item });
            }
            const confidence = field(given, "confidence");
            try answer.put(a, "type", .{ .string = kind });
            try answer.put(a, if (choice) "choice" else "score", field(given, kind));
            try answer.put(a, "probabilities", .{ .array = ordered });
            if (confidence == .float or confidence == .integer) try answer.put(a, "confidence", confidence);
        } else {
            // A question the model declined, or that was never answered.
            try answer.put(a, "type", .{ .string = "error" });
            try answer.put(a, "reason", .{ .string = "refusal" });
            if (field(given, "message") == .string) try answer.put(a, "message", field(given, "message"));
        }
        try list.append(.{ .object = answer });
    }
    var wrapped: std.json.ObjectMap = .empty;
    try wrapped.put(a, "answers", .{ .array = list });
    const value: Value = .{ .object = wrapped };
    return std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2 });
}

/// The decisions_ask tool: the plugin's input shape, error messages and
/// answer shape. Every oracle failure is the same sentence for the model.
pub fn askTool(a: Allocator, client: ?*Oracle, input: Text) !Text {
    const args = std.json.parseFromSliceLeaky(Value, a, input, .{}) catch return "Expected an object with evidence and questions.";
    const guest_parsed = blk: {
        if (input.len > 262144) break :blk null;
        const out = plugins.get("decisions-governor").callText(a, 30, input, "") catch break :blk null;
        if (out.len == 0) break :blk null;
        const decoded = std.json.parseFromSliceLeaky(Value, a, out, .{}) catch break :blk null;
        if (field(decoded, "invalid") == .string) return field(decoded, "invalid").string;
        const okv = field(decoded, "ok");
        if (okv == .object and field(okv, "evidence") == .string and field(okv, "questions") == .object) {
            break :blk .{ .evidence = field(okv, "evidence").string, .questions = field(okv, "questions") };
        }
        break :blk null;
    };
    const parsed = if (guest_parsed) |g| Ask{ .ok = .{ .evidence = g.evidence, .questions = g.questions } } else try parseAskNative(a, args);
    switch (parsed) {
        .invalid => |message| return message,
        .ok => |ask| {
            const oracleClient = client orelse return unavailable;
            const result = oracleClient.ask(a, ask.evidence, ask.questions) catch return unavailable;
            if (result.len <= 262144) {
                const q = std.json.Stringify.valueAlloc(a, ask.questions, .{}) catch return unavailable;
                if (q.len <= 262144) {
                    if (plugins.get("decisions-governor").callText(a, 31, q, result)) |out| {
                        if (out.len > 0) return out;
                    } else |_| {}
                }
            }
            const wire = std.json.parseFromSliceLeaky(Value, a, result, .{}) catch return unavailable;
            return publicAnswersNative(a, ask.questions, wire);
        },
    }
}
