//! Generic plugin host API: the capabilities guests reach through effect
//! round-trips (kv storage, document index, subprocess exec, oracle model
//! calls, logging). Plugin-specific logic lives in the WASM guests under
//! plugins/; this file knows nothing about any particular plugin beyond
//! the governor convenience wrappers at the bottom.
const std = @import("std");
const Db = @import("../store/database.zig");
const Catalog = @import("../model/catalog.zig");
const Registry = @import("registry.zig");
const http = @import("../net/http.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Handle = *anyopaque;
extern fn curl_easy_init() ?Handle;
extern fn curl_easy_cleanup(Handle) void;
extern fn curl_easy_setopt(Handle, c_int, ...) c_int;
extern fn curl_easy_perform(Handle) c_int;
extern fn curl_easy_getinfo(Handle, c_int, ...) c_int;
extern fn curl_slist_append(?Handle, [*:0]const u8) ?Handle;
extern fn curl_slist_free_all(?Handle) void;

pub const Ctx = struct {
    db: Db,
    io: std.Io,
    models: []const Catalog.Model,
    routes: []const Catalog.Route,
    namespace: Text,
    interrupted: ?*std.atomic.Value(bool) = null,
};

pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS plugin_kv(namespace TEXT NOT NULL,key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(namespace,key))", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS goal_history(session TEXT REFERENCES sessions ON DELETE CASCADE, goal TEXT, event TEXT, detail TEXT, created INTEGER DEFAULT(unixepoch()*1000))", &.{});
    try db.exec("CREATE INDEX IF NOT EXISTS goal_session ON goal_history(session)", &.{});
}

fn field(obj: Value, name: Text) Value {
    return if (obj == .object) obj.object.get(name) orelse .null else .null;
}
fn textOf(v: Value) Text {
    return if (v == .string) v.string else "";
}
fn intOf(v: Value) i64 {
    return switch (v) {
        .integer => v.integer,
        .float => @intFromFloat(v.float),
        else => 0,
    };
}
fn objOf(a: Allocator) std.json.ObjectMap {
    _ = a;
    return .empty;
}
fn putBool(a: Allocator, map: *std.json.ObjectMap, key: Text, value: bool) !void {
    try map.put(a, key, .{ .bool = value });
}

/// Drive one guest operation: repeatedly call invoke2 with an envelope
/// {input, phase, state, effect_result, now} until the guest returns
/// {done: ...}, executing each requested effect in between.
pub fn drive(a: Allocator, plugin: *const Registry.Plugin, operation: u32, input: Value, ctx: *Ctx) !Value {
    var state: Value = .null;
    var result: Value = .null;
    var phase: i64 = 0;
    while (phase < 32) : (phase += 1) {
        var env = objOf(a);
        try env.put(a, "input", input);
        try env.put(a, "phase", .{ .integer = phase });
        try env.put(a, "state", state);
        try env.put(a, "effect_result", result);
        try env.put(a, "now", .{ .integer = http.nowMs() });
        const env_value: Value = .{ .object = env };
        const env_text = try std.json.Stringify.valueAlloc(a, env_value, .{});
        const out = try plugin.callText(a, operation, env_text, "");
        if (out.len == 0) return error.EmptyGuestOutput;
        const parsed = try std.json.parseFromSliceLeaky(Value, a, out, .{});
        if (parsed != .object) return error.BadGuestOutput;
        if (parsed.object.get("done")) |done| return done;
        const effect = parsed.object.get("effect") orelse return error.BadGuestOutput;
        state = parsed.object.get("state") orelse .null;
        result = try perform(a, ctx, effect);
    }
    return error.TooManyPhases;
}

fn perform(a: Allocator, ctx: *Ctx, effect: Value) !Value {
    const kind = textOf(field(effect, "effect"));
    if (std.mem.eql(u8, kind, "kv_get")) {
        const key = textOf(field(effect, "key"));
        const v = try ctx.db.query(a, "SELECT coalesce((SELECT value FROM plugin_kv WHERE namespace=? AND key=?),'')", &.{ ctx.namespace, key });
        return if (v.len == 0) .null else .{ .string = v };
    }
    if (std.mem.eql(u8, kind, "kv_put")) {
        try ctx.db.exec("INSERT OR REPLACE INTO plugin_kv(namespace,key,value) VALUES(?,?,?)", &.{ ctx.namespace, textOf(field(effect, "key")), textOf(field(effect, "value")) });
        return .{ .bool = true };
    }
    if (std.mem.eql(u8, kind, "kv_del")) {
        try ctx.db.exec("DELETE FROM plugin_kv WHERE namespace=? AND key=?", &.{ ctx.namespace, textOf(field(effect, "key")) });
        return .{ .bool = true };
    }
    if (std.mem.eql(u8, kind, "index_put")) {
        const session = textOf(field(effect, "session"));
        const source = textOf(field(effect, "source"));
        const text = textOf(field(effect, "text"));
        if (text.len == 0 or source.len == 0 or source.len > 1024) return error.Invalid;
        try ctx.db.exec("INSERT INTO documents(session,source,body) VALUES(?,?,?)", &.{ session, source, text });
        try ctx.db.exec(
            \\DELETE FROM documents WHERE rowid IN (
            \\ SELECT rowid FROM (SELECT rowid,sum(length(CAST(body AS BLOB))) OVER (ORDER BY rowid DESC) AS total
            \\ FROM documents WHERE session=?) WHERE total>33554432)
        , &.{session});
        return .{ .bool = true };
    }
    if (std.mem.eql(u8, kind, "index_search")) {
        const session = textOf(field(effect, "session"));
        const query = textOf(field(effect, "query"));
        const limit = if (field(effect, "limit") == .integer) try std.fmt.allocPrint(a, "{d}", .{field(effect, "limit").integer}) else textOf(field(effect, "limit"));
        const text = try ctx.db.query(a,
            \\WITH hits AS MATERIALIZED (SELECT source,snippet(documents,2,'','','...',40) AS excerpt FROM documents WHERE documents MATCH ? AND session=? ORDER BY rank LIMIT ?)
            \\SELECT json_group_array(json_object('source',source,'text',excerpt)) FROM hits
        , &.{ query, session, limit });
        return try std.json.parseFromSliceLeaky(Value, a, text, .{});
    }
    if (std.mem.eql(u8, kind, "index_sources")) {
        const session = textOf(field(effect, "session"));
        const text = try ctx.db.query(a, "SELECT json_group_array(source) FROM (SELECT DISTINCT source FROM documents WHERE session=? LIMIT 20)", &.{session});
        return try std.json.parseFromSliceLeaky(Value, a, text, .{});
    }
    if (std.mem.eql(u8, kind, "index_stats")) {
        const session = textOf(field(effect, "session"));
        const text = try ctx.db.query(a,
            \\SELECT json_object('documents',count(*),'bytes',coalesce(sum(length(CAST(body AS BLOB))),0),
            \\ 'sources',count(DISTINCT source),'limitBytes',33554432) FROM documents WHERE session=?
        , &.{session});
        return try std.json.parseFromSliceLeaky(Value, a, text, .{});
    }
    if (std.mem.eql(u8, kind, "index_doctor")) {
        const session = textOf(field(effect, "session"));
        const text = try ctx.db.query(a, "SELECT json_object('fts5',sqlite_compileoption_used('ENABLE_FTS5'),'sqlite',sqlite_version(),'indexed',count(*)) FROM documents WHERE session=?", &.{session});
        return try std.json.parseFromSliceLeaky(Value, a, text, .{});
    }
    if (std.mem.eql(u8, kind, "exec")) {
        return performExec(a, ctx, effect);
    }
    if (std.mem.eql(u8, kind, "oracle_decision")) {
        return oracleDecision(a, ctx, effect);
    }
    if (std.mem.eql(u8, kind, "oracle_text")) {
        return oracleText(a, ctx, effect);
    }
    if (std.mem.eql(u8, kind, "log")) {
        std.log.warn("{s}", .{textOf(field(effect, "message"))});
        return .{ .bool = true };
    }
    return error.UnknownEffect;
}

fn errObj(a: Allocator, name: Text) !Value {
    var out = objOf(a);
    try out.put(a, "error", .{ .string = name });
    return .{ .object = out };
}
fn performExec(a: Allocator, ctx: *Ctx, effect: Value) !Value {
    if (ctx.interrupted) |flag| {
        if (flag.load(.acquire)) return errObj(a, "Interrupted");
    }
    const argv_val = field(effect, "argv");
    if (argv_val != .array or argv_val.array.items.len == 0) return errObj(a, "Invalid");
    var argv: std.ArrayList(Text) = .empty;
    for (argv_val.array.items) |item| {
        if (item != .string) return errObj(a, "Invalid");
        try argv.append(a, item.string);
    }
    const cwd = textOf(field(effect, "cwd"));
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    const timeout_ms = intOf(field(effect, "timeout_ms"));
    const secs: i64 = @max(1, if (timeout_ms > 0) @divTrunc(timeout_ms, 1000) else 30);
    const result = std.process.run(a, ctx.io, .{ .argv = argv.items, .cwd = .{ .path = if (cwd.len == 0) "." else cwd }, .environ_map = &env, .stdout_limit = .limited(131072), .stderr_limit = .limited(131072), .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(secs) } } }) catch |err| return errObj(a, @errorName(err));
    if (!std.unicode.utf8ValidateSlice(result.stdout) or !std.unicode.utf8ValidateSlice(result.stderr)) return errObj(a, "BinaryOutput");
    var out = objOf(a);
    try out.put(a, "stdout", .{ .string = result.stdout });
    try out.put(a, "stderr", .{ .string = result.stderr });
    try out.put(a, "exitCode", .{ .integer = @as(i64, if (result.term == .exited) result.term.exited else -1) });
    return .{ .object = out };
}

const RouteHit = struct { endpoint: [:0]const u8, authorization: ?Text, modelID: Text };
fn findRoute(ctx: *Ctx, providerID: Text, id: Text, kind: Text) ?RouteHit {
    for (ctx.models, ctx.routes) |model, route| {
        if (!std.mem.eql(u8, model.providerID, providerID) or !std.mem.eql(u8, model.id, id)) continue;
        if (!std.mem.eql(u8, model.type, kind)) return null;
        return .{ .endpoint = route.endpoint, .authorization = route.authorization, .modelID = route.modelID };
    }
    return null;
}
const Outcome = union(enum) { ok: Text, timeout, failed: c_long };
const Sink = struct {
    bytes: std.ArrayList(u8) = .empty,
    a: Allocator,
    fn write(ptr: [*]const u8, size: usize, count: usize, self: *Sink) callconv(.c) usize {
        const n = size * count;
        if (n > 262144 -| self.bytes.items.len) return 0;
        self.bytes.appendSlice(self.a, ptr[0..n]) catch return 0;
        return n;
    }
};
fn httpPost(a: Allocator, endpoint: [:0]const u8, authorization: ?Text, body: Text, timeout_ms: i64) Outcome {
    const handle = curl_easy_init() orelse return .{ .failed = 0 };
    defer curl_easy_cleanup(handle);
    var headers = curl_slist_append(null, "Content-Type: application/json") orelse return .{ .failed = 0 };
    defer curl_slist_free_all(headers);
    if (authorization) |auth| headers = curl_slist_append(headers, (a.dupeZ(u8, auth) catch return .{ .failed = 0 }).ptr) orelse return .{ .failed = 0 };
    var sink = Sink{ .a = a };
    const body_z = a.dupeZ(u8, body) catch return .{ .failed = 0 };
    if (curl_easy_setopt(handle, 10002, endpoint.ptr) != 0 or curl_easy_setopt(handle, 10023, headers) != 0 or
        curl_easy_setopt(handle, 10015, body_z.ptr) != 0 or curl_easy_setopt(handle, 20011, &Sink.write) != 0 or curl_easy_setopt(handle, 10001, &sink) != 0 or
        curl_easy_setopt(handle, 99, @as(c_long, 1)) != 0 or
        curl_easy_setopt(handle, 155, @as(c_long, std.math.clamp(timeout_ms, 100, 15000))) != 0) return .{ .failed = 0 };
    const code = curl_easy_perform(handle);
    if (code == 28) return .timeout;
    if (code != 0) return .{ .failed = 0 };
    var status: c_long = 0;
    _ = curl_easy_getinfo(handle, 0x200002, &status);
    if (status < 200 or status >= 300) return .{ .failed = status };
    return .{ .ok = sink.bytes.items };
}
fn errResult(a: Allocator, status: i64, message: Text, timeout_flag: bool) !Value {
    var out = objOf(a);
    try putBool(a, &out, "ok", false);
    try out.put(a, "status", .{ .integer = status });
    try out.put(a, "error", .{ .string = message });
    try putBool(a, &out, "timeout", timeout_flag);
    return .{ .object = out };
}
fn oracleDecision(a: Allocator, ctx: *Ctx, effect: Value) !Value {
    const model = field(effect, "model");
    const providerID = textOf(field(model, "providerID"));
    const id = textOf(field(model, "id"));
    const route = findRoute(ctx, providerID, id, "decision") orelse return errResult(a, 404, "model not found", false);
    const body = try std.json.Stringify.valueAlloc(a, .{ .model = route.modelID, .state = field(effect, "state"), .questions = field(effect, "questions") }, .{});
    return switch (httpPost(a, route.endpoint, route.authorization, body, intOf(field(effect, "timeoutMs")))) {
        .ok => |text| blk: {
            const parsed = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch return errResult(a, 502, "invalid response", false);
            const answers = field(parsed, "answers");
            if (answers != .object) return errResult(a, 502, "invalid response", false);
            var out = objOf(a);
            try putBool(a, &out, "ok", true);
            try out.put(a, "answers", answers);
            break :blk Value{ .object = out };
        },
        .timeout => try errResult(a, 0, "timeout", true),
        .failed => |status| try errResult(a, status, "request failed", false),
    };
}
fn oracleText(a: Allocator, ctx: *Ctx, effect: Value) !Value {
    const model = field(effect, "model");
    const providerID = textOf(field(model, "providerID"));
    const id = textOf(field(model, "id"));
    const route = findRoute(ctx, providerID, id, "chat") orelse return errResult(a, 404, "model not found", false);
    const body = try std.json.Stringify.valueAlloc(a, .{ .model = route.modelID, .stream = false, .messages = .{.{ .role = "user", .content = field(effect, "prompt") }} }, .{});
    return switch (httpPost(a, route.endpoint, route.authorization, body, intOf(field(effect, "timeoutMs")))) {
        .ok => |text| blk: {
            const Reply = struct { choices: []const struct { message: struct { content: ?Text = null } } };
            const reply = std.json.parseFromSliceLeaky(Reply, a, text, .{ .ignore_unknown_fields = true }) catch return errResult(a, 502, "invalid response", false);
            if (reply.choices.len == 0 or reply.choices[0].message.content == null) return errResult(a, 502, "invalid response", false);
            var out = objOf(a);
            try putBool(a, &out, "ok", true);
            try out.put(a, "text", .{ .string = reply.choices[0].message.content.? });
            break :blk Value{ .object = out };
        },
        .timeout => try errResult(a, 0, "timeout", true),
        .failed => |status| try errResult(a, status, "request failed", false),
    };
}

/// Options object for the plugin whose config package name ends with the
/// given suffix, parsed from the merged global config. Generic over
/// plugins: callers pass the suffix, guests interpret the fields.
pub fn pluginOptions(a: Allocator, io: std.Io, db: Db, package_suffix: Text) !Value {
    const discovery = @import("../store/discovery.zig");
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const config = try discovery.config(io, tmp, db);
    const pattern = try std.fmt.allocPrint(a, "%{s}", .{package_suffix});
    const raw = db.query(tmp, "SELECT coalesce((SELECT value->'options' FROM json_each(?,'$.plugins') WHERE type='object' AND value->>'package' LIKE ? LIMIT 1),'{}')", &.{ config, pattern }) catch return .{ .object = .empty };
    return std.json.parseFromSliceLeaky(Value, a, raw, .{ .ignore_unknown_fields = true }) catch return .{ .object = .empty };
}

pub const Governor = struct {
    registry: *Registry,
    ctx: Ctx,
    config: Value,
};

fn govDrive(gov: *Governor, a: Allocator, operation: u32, input: Value) !Value {
    return drive(a, gov.registry.get("decisions-governor"), operation, input, &gov.ctx);
}
fn inputObj(a: Allocator) std.json.ObjectMap {
    _ = a;
    return .empty;
}

pub fn govElide(gov: *Governor, a: Allocator, sid: Text, intent: Text, body: Text) !bool {
    var input = inputObj(a);
    try input.put(a, "kind", .{ .string = "elide" });
    try input.put(a, "sid", .{ .string = sid });
    try input.put(a, "intent", .{ .string = intent });
    try input.put(a, "body", .{ .string = body[0..@min(body.len, 262144)] });
    try input.put(a, "bodyLen", .{ .integer = @intCast(body.len) });
    try input.put(a, "config", gov.config);
    const done = try govDrive(gov, a, 40, .{ .object = input });
    return field(done, "elide") == .bool and field(done, "elide").bool;
}

pub fn govLowRisk(gov: *Governor, a: Allocator, sid: Text, command: Text) !bool {
    var input = inputObj(a);
    try input.put(a, "kind", .{ .string = "lowrisk" });
    try input.put(a, "sid", .{ .string = sid });
    try input.put(a, "command", .{ .string = command });
    try input.put(a, "config", gov.config);
    const done = try govDrive(gov, a, 41, .{ .object = input });
    return field(done, "allowed") == .bool and field(done, "allowed").bool;
}

pub const unavailable_text = "Decision model unavailable or timed out. Decide without it.";

pub fn govAsk(gov: *Governor, a: Allocator, sid: Text, input_text: Text) !Text {
    var input = inputObj(a);
    try input.put(a, "kind", .{ .string = "ask" });
    try input.put(a, "sid", .{ .string = sid });
    try input.put(a, "argsText", .{ .string = input_text });
    try input.put(a, "config", gov.config);
    const done = try govDrive(gov, a, 42, .{ .object = input });
    if (field(done, "text") == .string) return field(done, "text").string;
    return unavailable_text;
}

pub fn govStats(gov: *Governor, a: Allocator, sid: Text, messages: i64) !Text {
    var input = inputObj(a);
    try input.put(a, "sid", .{ .string = sid });
    try input.put(a, "messages", .{ .integer = messages });
    try input.put(a, "config", gov.config);
    const done = try govDrive(gov, a, 43, .{ .object = input });
    return std.json.Stringify.valueAlloc(a, done, .{});
}

pub const Routed = struct {
    ref: Catalog.Ref,
    historyCap: u32 = 262144,
    titleMaxChars: u32 = 48,
    titleEnabled: bool = true,
};

pub fn govRoute(gov: *Governor, a: Allocator, selected: Catalog.Ref, prompt: Text) Routed {
    var input = inputObj(a);
    var sel = inputObj(a);
    sel.put(a, "providerID", .{ .string = selected.providerID }) catch return .{ .ref = selected };
    sel.put(a, "id", .{ .string = selected.id }) catch return .{ .ref = selected };
    input.put(a, "selected", .{ .object = sel }) catch return .{ .ref = selected };
    input.put(a, "promptLen", .{ .integer = @intCast(prompt.len) }) catch return .{ .ref = selected };
    input.put(a, "newlines", .{ .integer = @intCast(std.mem.count(u8, prompt, &[_]u8{10})) }) catch return .{ .ref = selected };
    input.put(a, "config", gov.config) catch return .{ .ref = selected };
    const done = govDrive(gov, a, 44, .{ .object = input }) catch return .{ .ref = selected };
    return .{
        .ref = .{ .providerID = textOf(field(done, "providerID")), .id = textOf(field(done, "id")), .variant = selected.variant },
        .historyCap = @intCast(@max(0, intOf(field(done, "historyCap")))),
        .titleMaxChars = @intCast(@max(0, intOf(field(done, "titleMaxChars")))),
        .titleEnabled = field(done, "titleEnabled") != .bool or field(done, "titleEnabled").bool,
    };
}

pub fn govTitle(gov: *Governor, a: Allocator, text: []const u8, max_chars: u32, enabled: bool) usize {
    if (!enabled) return 0;
    const buf = a.dupe(u8, text) catch return 0;
    return gov.registry.get("decisions-governor").transform(0, buf, max_chars) catch 0;
}

fn errByName(name: Text) anyerror {
    if (std.mem.eql(u8, name, "UnsupportedLanguage")) return error.UnsupportedLanguage;
    if (std.mem.eql(u8, name, "BinaryOutput")) return error.BinaryOutput;
    if (std.mem.eql(u8, name, "Interrupted")) return error.Interrupted;
    if (std.mem.eql(u8, name, "BatchTooLarge")) return error.BatchTooLarge;
    if (std.mem.eql(u8, name, "TooLarge")) return error.TooLarge;
    if (std.mem.eql(u8, name, "Conflict")) return error.Conflict;
    if (std.mem.eql(u8, name, "NotFound")) return error.NotFound;
    return error.Invalid;
}
fn doneTextOf(done: Value) !Text {
    if (field(done, "error") == .string) return errByName(field(done, "error").string);
    return textOf(field(done, "text"));
}
fn strArray(a: Allocator, items: []const Text) !Value {
    var arr: std.json.Array = .init(a);
    for (items) |item| try arr.append(.{ .string = item });
    return .{ .array = arr };
}

pub fn ctxExec(ctx: *Ctx, plugin: *const Registry.Plugin, a: Allocator, sid: Text, root: Text, language: Text, code: Text) !Text {
    var input = objOf(a);
    try input.put(a, "kind", .{ .string = "exec" });
    try input.put(a, "sid", .{ .string = sid });
    try input.put(a, "language", .{ .string = language });
    try input.put(a, "code", .{ .string = code });
    try input.put(a, "cwd", .{ .string = root });
    const done = try drive(a, plugin, 40, .{ .object = input }, ctx);
    return doneTextOf(done);
}

pub fn ctxBatch(ctx: *Ctx, plugin: *const Registry.Plugin, a: Allocator, sid: Text, root: Text, commands: []const Text) !Text {
    if (commands.len > 12) return error.BatchTooLarge;
    var input = objOf(a);
    try input.put(a, "kind", .{ .string = "batch" });
    try input.put(a, "sid", .{ .string = sid });
    try input.put(a, "commands", try strArray(a, commands));
    try input.put(a, "cwd", .{ .string = root });
    const done = try drive(a, plugin, 40, .{ .object = input }, ctx);
    return doneTextOf(done);
}

pub fn ctxSearch(ctx: *Ctx, plugin: *const Registry.Plugin, a: Allocator, sid: Text, query: ?Text, queries: []const Text, limit: u32) !Text {
    var input = objOf(a);
    try input.put(a, "sid", .{ .string = sid });
    try input.put(a, "limit", .{ .integer = limit });
    if (query) |q| {
        try input.put(a, "query", .{ .string = q });
    } else {
        try input.put(a, "queries", try strArray(a, queries));
    }
    const done = try drive(a, plugin, 41, .{ .object = input }, ctx);
    return doneTextOf(done);
}

pub fn ctxMisc(ctx: *Ctx, plugin: *const Registry.Plugin, a: Allocator, sid: Text, mode: Text, recent: Value, goal: Value) !Text {
    var input = objOf(a);
    try input.put(a, "mode", .{ .string = mode });
    try input.put(a, "sid", .{ .string = sid });
    try input.put(a, "recent", recent);
    try input.put(a, "goal", goal);
    const done = try drive(a, plugin, 42, .{ .object = input }, ctx);
    return doneTextOf(done);
}

pub fn ctxResume(ctx: *Ctx, plugin: *const Registry.Plugin, a: Allocator, sid: Text) !Text {
    const recent_text = try ctx.db.query(a, "SELECT json_group_array(json_object('role',role,'text',substr(body,1,600))) FROM (SELECT role,body FROM messages WHERE session=? ORDER BY rowid DESC LIMIT 6)", &.{sid});
    const recent = std.json.parseFromSliceLeaky(Value, a, recent_text, .{}) catch Value{ .array = std.json.Array.init(a) };
    const goal_text = try ctx.db.query(a, "SELECT coalesce(goal,'{}') FROM sessions WHERE id=?", &.{sid});
    const goal = std.json.parseFromSliceLeaky(Value, a, goal_text, .{}) catch Value{ .object = .empty };
    return ctxMisc(ctx, plugin, a, sid, "resume", recent, goal);
}

pub fn ctxIndex(ctx: *Ctx, a: Allocator, sid: Text, source: Text, text: Text) !void {
    var effect = objOf(a);
    try effect.put(a, "effect", .{ .string = "index_put" });
    try effect.put(a, "session", .{ .string = sid });
    try effect.put(a, "source", .{ .string = source });
    try effect.put(a, "text", .{ .string = text });
    _ = try perform(a, ctx, .{ .object = effect });
}

pub fn ctxCondense(ctx: *Ctx, plugin: *const Registry.Plugin, a: Allocator, sid: Text, source: Text, body: Text) !Text {
    if (body.len <= 16384) return body;
    if (body.len <= 262144) {
        var input = objOf(a);
        try input.put(a, "sid", .{ .string = sid });
        try input.put(a, "source", .{ .string = source });
        try input.put(a, "body", .{ .string = body });
        try input.put(a, "bodyLen", .{ .integer = @intCast(body.len) });
        if (drive(a, plugin, 43, .{ .object = input }, ctx)) |done| {
            if (field(done, "text") == .string) return field(done, "text").string;
        } else |_| {}
    }
    try ctxIndex(ctx, a, sid, source, body);
    const preview = try a.dupe(u8, body[0..16384]);
    const n = plugin.transform(3, preview, 4096) catch 0;
    return std.json.Stringify.valueAlloc(a, .{ .source = source, .bytes = body.len, .preview = preview[0..n], .retrieval = "Use ctx_search to retrieve indexed excerpts." }, .{});
}

pub const Goal = struct {
    id: Text = "",
    objective: Text = "",
    state: u32 = 0,
    budget: u32 = 0,
    used: u32 = 0,
    tokens: u64 = 0,
    token_budget: ?u64 = null,
    max_duration_seconds: ?u64 = null,
    elapsed_seconds: u64 = 0,
    active_since: ?u64 = null,
    limit_reason: ?Text = null,
    auto: bool = false,
    stalled: u32 = 0,
    evidence: Text = "",
    revision: u32 = 0,
    plan: ?Value = null,
};

fn mapGoalError(name: Text) anyerror {
    if (std.mem.eql(u8, name, "Conflict")) return error.Conflict;
    if (std.mem.eql(u8, name, "NotFound")) return error.NotFound;
    return error.Invalid;
}

pub fn govGoalHandle(ctx: *Ctx, registry: *Registry, a: Allocator, sid: Text, body: ?Text) !Text {
    if (!registry.get("goal").active()) return error.NotFound;
    const saved = try ctx.db.query(a, "SELECT coalesce(goal,'{}') FROM sessions WHERE id=?", &.{sid});
    if (body == null) return saved;
    const input_val = try std.json.parseFromSliceLeaky(Value, a, body.?, .{});
    const planning = std.mem.eql(u8, try ctx.db.query(a, "SELECT coalesce((SELECT agent FROM origins WHERE session=?),'build')", &.{sid}), "plan");
    const saved_val = std.json.parseFromSliceLeaky(Value, a, saved, .{}) catch Value{ .object = .empty };
    const outstanding: i64 = blk: {
        if (field(saved_val, "plan") == .null) break :blk -1;
        const rows = ctx.db.query(a, "SELECT count(*) FROM json_each(?,'$.plan.phases') p,json_each(p.value,'$.tasks') t WHERE p.value->>'status' IS NOT 'completed' OR t.value->>'status' IS NOT 'completed'", &.{saved}) catch break :blk -1;
        break :blk std.fmt.parseInt(i64, rows, 10) catch -1;
    };
    var id_bytes: [12]u8 = undefined;
    ctx.io.random(&id_bytes);
    const new_id = try std.fmt.allocPrint(a, "goal_{x}", .{&id_bytes});
    var input = objOf(a);
    try input.put(a, "actionInput", input_val);
    try input.put(a, "state", saved_val);
    try input.put(a, "planning", .{ .bool = planning });
    try input.put(a, "outstanding", .{ .integer = outstanding });
    try input.put(a, "new_id", .{ .string = new_id });
    const history_val = blk: {
        if (!std.mem.eql(u8, textOf(field(input_val, "action")), "history")) break :blk .null;
        const rows = ctx.db.query(a, "SELECT json_group_array(json_object('id',goal,'action',event,'detail',json(detail),'created',created)) FROM (SELECT * FROM goal_history WHERE session=? ORDER BY rowid DESC LIMIT 100)", &.{sid}) catch break :blk .null;
        break :blk std.json.parseFromSliceLeaky(Value, a, rows, .{}) catch .null;
    };
    try input.put(a, "history", history_val);
    const done = try drive(a, registry.get("goal"), 40, .{ .object = input }, ctx);
    if (field(done, "error") == .string) return mapGoalError(field(done, "error").string);
    if (field(done, "text") == .string) return field(done, "text").string;
    const state_text = field(done, "responseText");
    if (state_text != .string) return error.Invalid;
    try ctx.db.exec("SAVEPOINT goal_change", &.{});
    errdefer {
        ctx.db.exec("ROLLBACK TO goal_change", &.{}) catch {};
        ctx.db.exec("RELEASE goal_change", &.{}) catch {};
    }
    if (field(done, "history") == .object) {
        const hist = field(done, "history");
        const detail = try std.json.Stringify.valueAlloc(a, field(hist, "detail"), .{});
        const parsed = std.json.parseFromSliceLeaky(Goal, a, state_text.string, .{}) catch Goal{};
        try ctx.db.exec("INSERT INTO goal_history(session,goal,event,detail) VALUES(?,?,?,?)", &.{ sid, parsed.id, textOf(field(hist, "event")), detail });
    }
    try ctx.db.exec("UPDATE sessions SET goal=? WHERE id=?", &.{ state_text.string, sid });
    try ctx.db.exec("RELEASE goal_change", &.{});
    return state_text.string;
}

pub fn govCharge(ctx: *Ctx, registry: *Registry, a: Allocator, sid: Text, id: Text, tokens: u64) !bool {
    if (id.len == 0) return false;
    if (!registry.get("goal").active()) return false;
    const raw = try ctx.db.query(a, "SELECT coalesce(goal,'{}') FROM sessions WHERE id=?", &.{sid});
    const saved_val = std.json.parseFromSliceLeaky(Value, a, raw, .{}) catch return false;
    var input = objOf(a);
    try input.put(a, "state", saved_val);
    try input.put(a, "id", .{ .string = id });
    try input.put(a, "tokens", .{ .integer = @intCast(tokens) });
    const done = drive(a, registry.get("goal"), 41, .{ .object = input }, ctx) catch return false;
    if (field(done, "write") != .bool or !field(done, "write").bool) return false;
    if (field(done, "history") == .object) {
        const hist = field(done, "history");
        const detail = try std.json.Stringify.valueAlloc(a, field(hist, "detail"), .{});
        try ctx.db.exec("INSERT INTO goal_history(session,goal,event,detail) VALUES(?,?,?,?)", &.{ sid, id, textOf(field(hist, "event")), detail });
    }
    try ctx.db.exec("UPDATE sessions SET goal=? WHERE id=?", &.{ textOf(field(done, "stateText")), sid });
    return field(done, "exhausted") == .bool and field(done, "exhausted").bool;
}
