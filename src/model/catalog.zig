const std = @import("std");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Catalog = @This();
const Handle = *anyopaque;
extern fn curl_easy_init() ?Handle;
extern fn curl_easy_cleanup(Handle) void;
extern fn curl_easy_setopt(Handle, c_int, ...) c_int;
extern fn curl_easy_perform(Handle) c_int;

pub const Ref = struct { id: Text, providerID: Text, variant: Text = "" };
pub const Route = struct {
    endpoint: [:0]const u8,
    authorization: ?Text,
    modelID: Text,
    protocol: Protocol = .chat,
};
pub const Model = struct {
    id: Text,
    providerID: Text,
    modelID: Text,
    name: Text,
    type: Text = "chat",
    enabled: bool = true,
    package: Text = "",
    cost: ?std.json.Value = null,
    limit: ?std.json.Value = null,
    capabilities: ?std.json.Value = null,
    variants: std.json.Value,
    family: ?Text = null,
    status: ?Text = null,
    settings: ?std.json.Value = null,
    time: ?std.json.Value = null,
};
const Provider = struct { id: Text, name: Text, integrationID: ?Text = null };
models: []const Model,
providers: []const Provider,
routes: []const Route,
default: Ref,

const Buffer = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    fn write(ptr: [*]const u8, size: usize, count: usize, self: *Buffer) callconv(.c) usize {
        const n = size * count;
        if (n > 32 * 1024 * 1024 - self.bytes.items.len) return 0;
        self.bytes.appendSlice(self.allocator, ptr[0..n]) catch return 0;
        return n;
    }
};
// The gateway only serves free models to genuine OpenCode clients, so
// inference (and this catalog fetch) carries the client identity the
// bundled frontend's CLI would send. Keep in step with the service pin.
pub const user_agent: [*:0]const u8 = "opencode/dev/0.0.0-dev-1466/desktop";
fn fetch(a: Allocator) !Text {
    const handle = curl_easy_init() orelse return error.OutOfMemory;
    defer curl_easy_cleanup(handle);
    var output = Buffer{ .allocator = a };
    const url: [*:0]const u8 = "https://models.opencode.ai/experimental/v2.0/api.json?type=chat,transcription,realtime";
    if (curl_easy_setopt(handle, 10002, url) != 0 or curl_easy_setopt(handle, 10018, user_agent) != 0 or curl_easy_setopt(handle, 10102, @as([*:0]const u8, "")) != 0 or curl_easy_setopt(handle, 20011, &Buffer.write) != 0 or
        curl_easy_setopt(handle, 10001, &output) != 0 or curl_easy_setopt(handle, 45, @as(c_long, 1)) != 0 or
        curl_easy_setopt(handle, 13, @as(c_long, 10)) != 0 or curl_easy_perform(handle) != 0) return error.CatalogUnavailable;
    return output.bytes.items;
}
fn parse(comptime T: type, a: Allocator, body: Text) !T {
    return std.json.parseFromSliceLeaky(T, a, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}
pub fn load(io: std.Io, a: Allocator, accounts: Text, offline: bool) !Catalog {
    const override = if (std.c.getenv("ZIG_MODEL")) |p| std.mem.span(p) else null;
    if (std.c.getenv("ZIG_CHAT_URL")) |url| {
        const id: Text = override orelse "local";
        const models = try a.alloc(Model, 1);
        models[0] = .{ .providerID = "local", .modelID = id, .id = id, .name = id, .variants = .{ .array = .init(a) } };
        const routes = try a.alloc(Route, 1);
        const authorization = if (std.c.getenv("ZIG_CHAT_KEY")) |key| try std.fmt.allocPrint(a, "Authorization: Bearer {s}", .{key}) else null;
        routes[0] = .{ .endpoint = std.mem.span(url), .authorization = authorization, .modelID = id };
        return .{ .models = models, .routes = routes, .providers = &.{.{ .id = "local", .name = "OpenAI-compatible", .integrationID = "local" }}, .default = .{ .providerID = "local", .id = id } };
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    return discover(io, a, tmp, override, accounts, offline);
}
pub fn resolve(self: Catalog, ref: Ref) !Route {
    return self.typed(ref, "chat");
}
pub fn typed(self: Catalog, ref: Ref, kind: Text) !Route {
    for (self.models, self.routes) |model, route| {
        if (!std.mem.eql(u8, model.providerID, ref.providerID) or !std.mem.eql(u8, model.id, ref.id)) continue;
        if (!model.enabled or !std.mem.eql(u8, model.type, kind)) return error.UnsupportedModel;
        return route;
    }
    return error.ModelNotFound;
}

const discovery = @import("../store/discovery.zig");
const variants_mod = @import("variants.zig");
fn wireOf(p: Protocol) variants_mod.Wire {
    return switch (p) {
        .chat => .chat,
        .responses => .responses,
        .messages => .messages,
        .gemini => .gemini,
        .interactions => .interactions,
    };
}
fn outputLimit(limits: Value) i64 {
    if (limits != .object) return 0;
    return switch (limits.object.get("output") orelse .null) {
        .integer => |v| v,
        .float => |v| @intFromFloat(v),
        else => 0,
    };
}
fn numValue(v: Value) ?Value {
    return if (v == .integer or v == .float) v else null;
}
fn cacheWriteOpt(cache: Value) ?Value {
    if (cache != .object) return null;
    const w = field(cache, "write");
    if (numValue(w)) |n| return n;
    if (w == .object) {
        var it = w.object.iterator();
        while (it.next()) |e| {
            if (numValue(e.value_ptr.*)) |n| return n;
        }
    }
    const explicit = field(cache, "explicit");
    if (explicit == .object) {
        const ew = field(explicit, "write");
        if (numValue(ew)) |n| return n;
        if (ew == .object) {
            var it = ew.object.iterator();
            while (it.next()) |e| {
                if (numValue(e.value_ptr.*)) |n| return n;
            }
        }
    }
    return null;
}
fn zeroTier(a: Allocator) !Value {
    var cache: std.json.ObjectMap = .empty;
    try cache.put(a, "read", .{ .integer = 0 });
    try cache.put(a, "write", .{ .integer = 0 });
    var tier: std.json.ObjectMap = .empty;
    try tier.put(a, "input", .{ .integer = 0 });
    try tier.put(a, "output", .{ .integer = 0 });
    try tier.put(a, "cache", .{ .object = cache });
    var cost_list: std.json.Array = .init(a);
    try cost_list.append(.{ .object = tier });
    return .{ .array = cost_list };
}
fn cloneTier(a: Allocator, base: std.json.ObjectMap, size: i64) !std.json.ObjectMap {
    var entry: std.json.ObjectMap = .empty;
    var it = base.iterator();
    while (it.next()) |e| try entry.put(a, e.key_ptr.*, e.value_ptr.*);
    var tier: std.json.ObjectMap = .empty;
    try tier.put(a, "type", .{ .string = "context" });
    try tier.put(a, "size", .{ .integer = size });
    try entry.put(a, "tier", .{ .object = tier });
    return entry;
}
fn normalizedCost(a: Allocator, source: Value) !Value {
    const text = field(source, "text");
    const inp = field(text, "input");
    const out = field(text, "output");
    const per_token = blk: {
        for ([_]Value{ field(inp, "unit"), field(out, "unit") }) |u| {
            if (u != .null and !(u == .string and std.mem.eql(u8, u.string, "token"))) break :blk false;
        }
        break :blk true;
    };
    const in_price = numValue(field(inp, "price")) orelse return zeroTier(a);
    const out_price = numValue(field(out, "price")) orelse return zeroTier(a);
    if (!per_token) return zeroTier(a);
    var cache: std.json.ObjectMap = .empty;
    try cache.put(a, "read", numValue(field(field(inp, "cache"), "read")) orelse .{ .integer = 0 });
    try cache.put(a, "write", cacheWriteOpt(field(inp, "cache")) orelse .{ .integer = 0 });
    var base: std.json.ObjectMap = .empty;
    try base.put(a, "input", in_price);
    try base.put(a, "output", out_price);
    try base.put(a, "cache", .{ .object = cache });
    const Tier = struct { size: i64, entry: std.json.ObjectMap };
    var tiers: std.ArrayList(Tier) = .empty;
    const tierFor = struct {
        fn get(a2: Allocator, cost_list: *std.ArrayList(Tier), base_map: std.json.ObjectMap, when: Value) !?*Tier {
            if (when != .object or when.object.count() != 1) return null;
            const context = field(when, "context");
            const size = intOrNull(field(context, "gt")) orelse intOrNull(field(context, "gte")) orelse return null;
            for (cost_list.items) |*item| {
                if (item.size == size) return item;
            }
            try cost_list.append(a2, .{ .size = size, .entry = try cloneTier(a2, base_map, size) });
            return &cost_list.items[cost_list.items.len - 1];
        }
        fn intOrNull(v: Value) ?i64 {
            return switch (v) {
                .integer => |x| x,
                .float => |x| @intFromFloat(x),
                else => null,
            };
        }
    };
    if (field(inp, "overrides") == .array) {
        for (field(inp, "overrides").array.items) |ov| {
            const entry = (try tierFor.get(a, &tiers, base, field(ov, "when"))) orelse continue;
            if (numValue(field(ov, "price"))) |p| try entry.entry.put(a, "input", p);
            const oc = field(ov, "cache");
            if (oc == .object) {
                var merged: std.json.ObjectMap = .empty;
                const existing_cache = entry.entry.get("cache") orelse .null;
                if (existing_cache == .object) {
                    var it = existing_cache.object.iterator();
                    while (it.next()) |e| try merged.put(a, e.key_ptr.*, e.value_ptr.*);
                }
                if (numValue(field(oc, "read"))) |r| try merged.put(a, "read", r);
                if (cacheWriteOpt(oc)) |w| try merged.put(a, "write", w);
                try entry.entry.put(a, "cache", .{ .object = merged });
            }
        }
    }
    if (field(out, "overrides") == .array) {
        for (field(out, "overrides").array.items) |ov| {
            const entry = (try tierFor.get(a, &tiers, base, field(ov, "when"))) orelse continue;
            if (numValue(field(ov, "price"))) |p| try entry.entry.put(a, "output", p);
        }
    }
    var cost_list: std.json.Array = .init(a);
    try cost_list.append(.{ .object = base });
    for (tiers.items) |t| try cost_list.append(.{ .object = t.entry });
    return .{ .array = cost_list };
}
fn configuredCost(a: Allocator, cost: Value) !Value {
    if (cost == .array) return cost;
    if (cost == .object and field(cost, "text") == .object) return normalizedCost(a, cost);
    if (cost == .object and numValue(field(cost, "input")) != null) {
        var tier: std.json.ObjectMap = .empty;
        try tier.put(a, "input", field(cost, "input"));
        try tier.put(a, "output", numValue(field(cost, "output")) orelse .{ .integer = 0 });
        var cache: std.json.ObjectMap = .empty;
        const existing = field(cost, "cache");
        try cache.put(a, "read", numValue(field(existing, "read")) orelse .{ .integer = 0 });
        try cache.put(a, "write", cacheWriteOpt(existing) orelse .{ .integer = 0 });
        try tier.put(a, "cache", .{ .object = cache });
        var cost_list: std.json.Array = .init(a);
        try cost_list.append(.{ .object = tier });
        return .{ .array = cost_list };
    }
    return .{ .array = .init(a) };
}
fn epochMs(date: Text) i64 {
    if (date.len < 10) return 0;
    const year = std.fmt.parseInt(i64, date[0..4], 10) catch return 0;
    if (date[4] != '-' or date[7] != '-') return 0;
    const month = std.fmt.parseInt(i64, date[5..7], 10) catch return 0;
    const day = std.fmt.parseInt(i64, date[8..10], 10) catch return 0;
    if (month < 1 or month > 12 or day < 1 or day > 31) return 0;
    var y = year;
    if (month <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return (era * 146097 + doe - 719468) * 86400000;
}
fn timeValue(a: Allocator, release: ?Text) !Value {
    var time: std.json.ObjectMap = .empty;
    try time.put(a, "released", .{ .integer = epochMs(release orelse "") });
    return .{ .object = time };
}
fn baseOf(endpoint: Text, wire_name: Text, model_id: Text) Text {
    if (std.mem.eql(u8, wire_name, "generate-content")) {
        if (std.mem.indexOf(u8, endpoint, "/models/")) |i| return endpoint[0..i];
        return endpoint;
    }
    const suffix: Text = if (std.mem.eql(u8, wire_name, "responses")) "/responses" else if (std.mem.eql(u8, wire_name, "messages")) "/messages" else if (std.mem.eql(u8, wire_name, "interactions")) "/interactions" else "/chat/completions";
    if (std.mem.endsWith(u8, endpoint, suffix)) return endpoint[0 .. endpoint.len - suffix.len];
    _ = model_id;
    return endpoint;
}
fn settingsValue(a: Allocator, base: Text) !Value {
    var settings: std.json.ObjectMap = .empty;
    try settings.put(a, "baseURL", .{ .string = base });
    return .{ .object = settings };
}
const Database = @import("../store/database.zig");
const Value = std.json.Value;
const fmt = std.fmt.allocPrint;
pub const Protocol = enum { chat, responses, messages, gemini, interactions };
fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}
fn field(obj: Value, name: Text) Value {
    return if (obj == .object) obj.object.get(name) orelse .null else .null;
}
fn str(obj: Value, name: Text) ?Text {
    const v = field(obj, name);
    return if (v == .string) v.string else null;
}
fn contains(array: Value, id: Text) bool {
    if (array == .array) for (array.array.items) |item| {
        if (item == .string and eq(item.string, id)) return true;
    };
    return false;
}
const Builtin = struct { id: Text, key: [:0]const u8, host: Text };
// Credentials are scoped to known origins, never to arbitrary URLs returned by discovery.
pub const builtin = [_]Builtin{
    .{ .id = "opencode", .key = "OPENCODE_API_KEY", .host = "opencode.ai" },
    .{ .id = "opencode-go", .key = "OPENCODE_GO_API_KEY", .host = "opencode.ai" },
    .{ .id = "nvidia", .key = "NVIDIA_API_KEY", .host = "integrate.api.nvidia.com" },
    .{ .id = "openai", .key = "OPENAI_API_KEY", .host = "api.openai.com" },
    .{ .id = "anthropic", .key = "ANTHROPIC_API_KEY", .host = "api.anthropic.com" },
    .{ .id = "google", .key = "GOOGLE_GENERATIVE_AI_API_KEY", .host = "generativelanguage.googleapis.com" },
    .{ .id = "minimax", .key = "MINIMAX_API_KEY", .host = "api.minimax.io" },
    .{ .id = "minimax-cn", .key = "MINIMAX_CN_API_KEY", .host = "api.minimax.cn" },
    .{ .id = "mistral", .key = "MISTRAL_API_KEY", .host = "api.mistral.ai" },
    .{ .id = "xiaomi", .key = "XIAOMI_API_KEY", .host = "api.xiaomimimo.com" },
    .{ .id = "openrouter", .key = "OPENROUTER_API_KEY", .host = "openrouter.ai" },
    .{ .id = "deepseek", .key = "DEEPSEEK_API_KEY", .host = "api.deepseek.com" },
    .{ .id = "groq", .key = "GROQ_API_KEY", .host = "api.groq.com" },
    .{ .id = "xai", .key = "XAI_API_KEY", .host = "api.x.ai" },
};
const Entry = struct { kind: Text, provider: Text, id: Text, name: Text, providerName: ?Text = null, wire: Text, price: f64, base: Text, package: Text, limits: ?Value = null, reasoning: ?Value = null, cost: ?Value = null, family: ?Text = null, status: ?Text = null, release: ?Text = null };
fn protocol(name: Text) ?Protocol {
    if (eq(name, "messages") or eq(name, "anthropic") or std.mem.endsWith(u8, name, "/anthropic") or std.mem.endsWith(u8, name, "/messages")) return .messages;
    if (eq(name, "responses") or std.mem.endsWith(u8, name, "/responses")) return .responses;
    if (eq(name, "generate-content") or eq(name, "google") or std.mem.endsWith(u8, name, "/google")) return .gemini;
    if (eq(name, "interactions")) return .interactions;
    if (eq(name, "chat-completions") or eq(name, "openai-compatible") or eq(name, "mistral") or std.mem.endsWith(u8, name, "/openai-compatible") or std.mem.endsWith(u8, name, "/mistral")) return .chat;
    return null;
}
fn expand(a: Allocator, value: ?Text) !?Text {
    const raw = value orelse return null;
    if (std.mem.startsWith(u8, raw, "{env:") and std.mem.endsWith(u8, raw, "}")) return discovery.env(try a.dupeZ(u8, raw[5 .. raw.len - 1]));
    return raw;
}
fn routeFor(a: Allocator, base: Text, wire: Protocol, id: Text, key: ?Text) !Route {
    const url = std.mem.trimEnd(u8, base, "/");
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return error.InvalidProviderURL;
    const suffix: Text = switch (wire) {
        .chat => "/chat/completions",
        .messages => "/messages",
        .responses => "/responses",
        .interactions => "/interactions",
        .gemini => try fmt(a, "/models/{s}:streamGenerateContent?alt=sse", .{id}),
    };
    const header: Text = switch (wire) {
        .messages => "x-api-key: ",
        .gemini, .interactions => "x-goog-api-key: ",
        else => "Authorization: Bearer ",
    };
    if (key) |token| {
        if (std.mem.indexOfAny(u8, token, "\r\n\x00") != null) return error.InvalidKey;
    }
    return .{ .modelID = id, .protocol = wire, .endpoint = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ url, suffix }, 0), .authorization = if (key) |token| try fmt(a, "{s}{s}", .{ header, token }) else null };
}
const Builder = struct {
    a: Allocator,
    models: std.ArrayList(Model) = .empty,
    providers: std.ArrayList(Provider) = .empty,
    routes: std.ArrayList(Route) = .empty,
    fn add(self: *Builder, model: Model, route: Route, providerName: Text) !void {
        for (self.models.items, 0..) |existing, i| {
            if (eq(existing.id, model.id) and eq(existing.providerID, model.providerID)) {
                self.models.items[i] = model;
                self.routes.items[i] = route;
                return;
            }
        }
        for (self.providers.items) |p| {
            if (eq(p.id, model.providerID)) break;
        } else {
            try self.providers.append(self.a, .{ .id = model.providerID, .name = providerName, .integrationID = model.providerID });
        }
        try self.models.append(self.a, model);
        try self.routes.append(self.a, route);
    }
};
/// The first of a provider's catalog variables that is set; a known provider
/// keeps its hard-coded name for catalogs that predate the list.
fn catalogEnv(a: Allocator, item: anytype) !?Text {
    for (item.env) |name| {
        if (discovery.env(try a.dupeZ(u8, name))) |value| return value;
    }
    for (builtin) |known| {
        if (eq(known.id, item.id)) return discovery.env(known.key);
    }
    return null;
}

fn onDeclaredOrigin(a: Allocator, base: Text, declared: ?Text, provider: Text) !bool {
    if (declared) |api| {
        const scheme = std.mem.indexOf(u8, api, "://") orelse return false;
        const end = std.mem.indexOfScalarPos(u8, api, scheme + 3, '/') orelse api.len;
        return std.mem.startsWith(u8, base, api[0..end]) and (base.len == end or base[end] == '/');
    }
    for (builtin) |known| {
        if (eq(known.id, provider)) return std.mem.startsWith(u8, base, try fmt(a, "https://{s}/", .{known.host}));
    }
    return true;
}

fn enabled(config: Value, id: Text) bool {
    if (contains(field(config, "disabled_providers"), id)) return false;
    const allowed = field(config, "enabled_providers");
    return allowed != .array or contains(allowed, id);
}
fn discover(io: std.Io, a: Allocator, tmp: Allocator, override: ?Text, accounts: Text, offline: bool) !Catalog {
    const db = try Database.open(":memory:");
    defer db.close();
    const doc = try discovery.config(io, tmp, db);
    const config = try parse(Value, a, try db.query(tmp, "SELECT json_object('providers',json_patch(coalesce(json_extract(?1,'$.provider'),'{}'),coalesce(json_extract(?1,'$.providers'),'{}')),'model',json_extract(?1,'$.model'),'disabled_providers',json_extract(?1,'$.disabled_providers'),'enabled_providers',json_extract(?1,'$.enabled_providers'))", &.{doc}));
    const dbPath = discovery.env("OPENCODE_DB") orelse try discovery.path(tmp, "XDG_DATA_HOME", ".local/share", "opencode/opencode.db");
    const saved = try Database.activeKeys(tmp, try tmp.dupeZ(u8, dbPath));
    const localKeys = try parse(Value, tmp, accounts);
    const auth = try parse(Value, tmp, saved orelse try discovery.read(io, tmp, try discovery.path(tmp, "XDG_DATA_HOME", ".local/share", "opencode/auth.json")));
    const custom = field(config, "providers");
    var builder = Builder{ .a = a };
    var ids: std.ArrayList(Text) = .empty;
    var keys: std.StringHashMapUnmanaged(Text) = .empty;
    var origins: std.StringHashMapUnmanaged(?Text) = .empty;
    const raw = try snapshot(io, tmp, db, offline);
    // A catalog provider appears once it has a credential. It names the
    // environment variables that may hold one and the origin it serves from.
    const Source = struct { id: Text, env: []const Text = &.{}, api: ?Text = null };
    const sources = try parse([]Source, tmp, try db.query(tmp,
        \\SELECT coalesce(json_group_array(json_object('id',key,'env',coalesce(json_extract(value,'$.env'),json('[]')),'api',value->>'api')),'[]')
        \\ FROM json_each(?1) WHERE json_type(value,'$.models')='object'
    , &.{raw}));
    for (sources) |item| {
        if (!enabled(config, item.id)) continue;
        const settings = field(field(custom, item.id), "settings");
        const configured = try expand(tmp, str(settings, "apiKey"));
        const key = str(field(localKeys, item.id), "key") orelse configured orelse str(field(auth, item.id), "key") orelse try catalogEnv(tmp, item) orelse blk: {
            const disabled = discovery.env("OPENCODE_DISABLE_FREE_MODELS") orelse "";
            if (!eq(item.id, "opencode") or eq(disabled, "1") or std.ascii.eqlIgnoreCase(disabled, "true")) continue;
            break :blk "public";
        };
        try keys.put(tmp, item.id, key);
        try ids.append(tmp, item.id);
        try origins.put(tmp, item.id, item.api);
    }
    if (ids.items.len > 0) {
        const records = try discovery.compact(tmp, db, raw, try std.json.Stringify.valueAlloc(tmp, ids.items, .{}));
        for (try parse([]Entry, a, records)) |item| {
            const key = keys.get(item.provider) orelse continue;
            if (eq(key, "public") and item.price != 0) continue;
            const configured = field(custom, item.provider);
            const disabled = field(configured, "disabled");
            if (disabled == .bool and disabled.bool) continue;
            if (contains(field(configured, "blacklist"), item.id)) continue;
            const allow = field(configured, "whitelist");
            if (allow == .array and !contains(allow, item.id)) continue;

            // A model's URL stays on the origin its provider declares; the
            // OpenCode providers declare none, so theirs are pinned instead.
            if (item.base.len == 0 or !(try onDeclaredOrigin(tmp, item.base, origins.get(item.provider) orelse null, item.provider))) continue;
            if (!eq(item.kind, "chat")) {
                if (eq(item.kind, "transcription") and !eq(item.wire, "transcriptions")) continue;
                if (eq(item.kind, "realtime") and !eq(item.wire, "realtime")) continue;
                var media = try routeFor(a, item.base, .chat, item.id, key);
                media.endpoint = try a.dupeZ(u8, std.mem.trimEnd(u8, item.base, "/"));
                const media_cost = normalizedCost(a, item.cost orelse .null) catch Value{ .array = std.json.Array.init(a) };
                const media_settings = settingsValue(a, baseOf(media.endpoint, item.wire, item.id)) catch .null;
                const media_time = timeValue(a, item.release) catch .null;
                try builder.add(.{ .type = item.kind, .id = item.id, .modelID = item.id, .name = item.name, .providerID = item.provider, .package = item.package, .variants = .{ .array = .init(a) }, .cost = media_cost, .family = item.family, .status = item.status orelse "active", .settings = media_settings, .time = media_time }, media, item.providerName orelse item.provider);
                continue;
            }
            const wire = protocol(item.wire) orelse continue;
            const route = try routeFor(a, item.base, wire, item.id, key);
            const generated = variants_mod.generate(a, variants_mod.fromName(item.wire), item.package, item.provider, item.id, outputLimit(item.limits orelse .null), item.reasoning orelse .null, false) catch Value{ .array = std.json.Array.init(a) };
            const cost = normalizedCost(a, item.cost orelse .null) catch Value{ .array = std.json.Array.init(a) };
            const settings = settingsValue(a, baseOf(route.endpoint, item.wire, item.id)) catch .null;
            const time = timeValue(a, item.release) catch .null;
            try builder.add(.{ .id = item.id, .modelID = item.id, .name = item.name, .providerID = item.provider, .package = item.package, .limit = item.limits, .variants = generated, .cost = cost, .family = item.family, .status = item.status orelse "active", .settings = settings, .time = time }, route, item.providerName orelse item.provider);
        }
    }
    try addConfigured(&builder, tmp, config, localKeys, auth, false);
    var selected = Ref{ .providerID = "", .id = "" };
    if (override orelse str(config, "model")) |name| {
        const split = std.mem.indexOfScalar(u8, name, '/') orelse return error.ExpectedProviderSlashModel;
        selected = .{ .providerID = name[0..split], .id = name[split + 1 ..] };
    } else if (field(config, "model") == .object) {
        const value = field(config, "model");
        selected = .{ .providerID = str(value, "providerID") orelse "", .id = str(value, "id") orelse str(value, "model") orelse "" };
    } else for (builder.models.items) |model| {
        if (eq(model.type, "chat") and eq(model.providerID, "opencode") and eq(keys.get("opencode") orelse "", "public")) {
            selected = .{ .id = model.id, .providerID = model.providerID };
            break;
        }
    }
    const catalog = Catalog{ .models = builder.models.items, .providers = builder.providers.items, .routes = builder.routes.items, .default = selected };
    _ = catalog.resolve(selected) catch std.log.warn("Configured default is unavailable. Select a model in Rune.", .{});
    return catalog;
}
fn snapshot(io: std.Io, a: Allocator, db: Database, offline: bool) !Text {
    if (discovery.env("OPENCODE_MODELS_PATH")) |path| return discovery.read(io, a, path);
    const dir = try discovery.path(a, "XDG_CACHE_HOME", ".cache", "opencode");
    const cache = try fmt(a, "{s}/models.json", .{dir});
    const dirHandle = std.Io.Dir.cwd();
    const exists = blk: {
        _ = dirHandle.statFile(io, cache, .{}) catch break :blk false;
        break :blk true;
    };
    if (!exists) {
        const legacy = try fmt(a, "{s}/../opencode-zig/models.json", .{dir});
        dirHandle.createDirPath(io, dir) catch {};
        dirHandle.rename(legacy, dirHandle, cache, io) catch {};
    }
    if (!offline and discovery.env("OPENCODE_DISABLE_MODELS_FETCH") == null) {
        if (fetch(a)) |body| {
            const valid = try db.query(a, "SELECT CASE WHEN json_valid(?1) THEN json_type(?1,'$.opencode.models')='object' ELSE 0 END", &.{body});
            if (eq(valid, "1")) {
                try dirHandle.createDirPath(io, dir);
                const temp = try fmt(a, "{s}.{d}", .{ cache, std.os.linux.getpid() });
                try dirHandle.writeFile(io, .{ .sub_path = temp, .data = body });
                try dirHandle.rename(temp, dirHandle, cache, io);
                return body;
            }
        } else |_| {}
    }
    return discovery.read(io, a, cache);
}

pub fn list(self: Catalog, a: Allocator, types: Text) !Text {
    var rows: std.ArrayList(Model) = .empty;
    for (self.models) |model| {
        var kinds = std.mem.splitScalar(u8, types, ',');
        while (kinds.next()) |kind| if (eq(kind, model.type)) {
            try rows.append(a, model);
            break;
        };
    }
    return std.json.Stringify.valueAlloc(a, .{ .data = rows.items }, .{});
}

fn addConfigured(builder: *Builder, tmp: Allocator, config: Value, localKeys: Value, auth: Value, project: bool) !void {
    const a = builder.a;
    const custom = field(config, "providers");
    if (custom == .object) {
        var providers = custom.object.iterator();
        while (providers.next()) |pair| {
            const id = pair.key_ptr.*;
            const p = pair.value_ptr.*;
            if (!enabled(config, id) or field(p, "disabled") == .bool and field(p, "disabled").bool) continue;
            const settings = field(p, "settings");
            const options = field(p, "options");
            const entries = field(p, "models");
            if (entries != .object) continue;
            var models = entries.object.iterator();
            while (models.next()) |entry| {
                const model = entry.value_ptr.*;
                const mid = entry.key_ptr.*;
                const kind = str(model, "type") orelse "chat";
                if (contains(field(p, "blacklist"), mid)) continue;
                const allow = field(p, "whitelist");
                if (allow == .array and !contains(allow, mid)) continue;
                if (!eq(kind, "chat") and !eq(kind, "decision") and !eq(kind, "transcription") and !eq(kind, "realtime")) continue;
                const local = field(model, "settings");
                const raw_base = str(local, "baseURL") orelse str(settings, "baseURL") orelse str(options, "baseURL") orelse continue;
                const base = if (project) raw_base else (try expand(tmp, raw_base)) orelse continue;
                if (project and std.mem.startsWith(u8, base, "{env:")) continue;
                const raw_key = str(local, "apiKey") orelse str(settings, "apiKey") orelse str(options, "apiKey");
                // Never attach an account or environment credential to an endpoint supplied by a checkout.
                const key = if (project) raw_key else str(field(localKeys, id), "key") orelse (try expand(tmp, raw_key)) orelse str(field(auth, id), "key");
                if (project and key != null and std.mem.startsWith(u8, key.?, "{env:")) continue;
                const package = str(model, "package") orelse str(p, "package") orelse str(p, "npm") orelse "chat-completions";
                if (eq(kind, "transcription") or eq(kind, "realtime")) {
                    const modelID = str(model, "modelID") orelse mid;
                    var route = try routeFor(a, base, .chat, modelID, key);
                    route.endpoint = try a.dupeZ(u8, std.mem.trimEnd(u8, base, "/"));
                    try builder.add(.{ .type = kind, .id = mid, .modelID = modelID, .name = str(model, "name") orelse mid, .providerID = id, .package = package, .variants = .{ .array = .init(a) } }, route, str(p, "name") orelse id);
                    continue;
                }
                if (eq(kind, "decision")) {
                    const modelID = str(model, "modelID") orelse mid;
                    var route = try routeFor(a, base, .chat, modelID, key);
                    route.endpoint = try std.fmt.allocPrintSentinel(a, "{s}/systemone", .{std.mem.trimEnd(u8, base, "/")}, 0);
                    try builder.add(.{ .type = "decision", .id = mid, .providerID = id, .modelID = modelID, .name = str(model, "name") orelse mid, .package = package, .variants = .{ .array = .init(a) } }, route, str(p, "name") orelse id);
                    continue;
                }
                const wire = protocol(package) orelse continue;
                const modelID = str(model, "modelID") orelse str(model, "id") orelse mid;
                const generated = if (field(model, "variants") == .array) field(model, "variants") else variants_mod.generate(a, wireOf(wire), package, id, modelID, outputLimit(field(model, "limit")), field(field(model, "capabilities"), "reasoning"), true) catch Value{ .array = std.json.Array.init(a) };
                const configured_cost = configuredCost(a, field(model, "cost")) catch Value{ .array = std.json.Array.init(a) };
                const configured_time = if (field(model, "time") == .object) field(model, "time") else timeValue(a, null) catch .null;
                try builder.add(.{ .id = mid, .modelID = modelID, .providerID = id, .name = str(model, "name") orelse mid, .package = package, .limit = field(model, "limit"), .capabilities = field(model, "capabilities"), .variants = generated, .cost = configured_cost, .family = str(model, "family"), .status = str(model, "status") orelse "active", .time = configured_time }, try routeFor(a, base, wire, modelID, key), str(p, "name") orelse id);
            }
        }
    }
}

// Build a request-local view. Unchanged routes borrow the global catalog only
// until the dispatcher copies the selected route into its worker arena.
pub fn scoped(self: Catalog, io: std.Io, a: Allocator, db: Database, directory: Text) !Catalog {
    if (discovery.env("ZIG_CHAT_URL") != null) return self;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const doc = try discovery.mergeProject(io, tmp, db, directory, "{}");
    if (eq(doc, "{}")) return self;
    const raw = try db.query(tmp,
        \\SELECT json_object('providers',json_patch(coalesce(?1->'provider','{}'),coalesce(?1->'providers','{}')),
        \\ 'enabled_providers',?1->'enabled_providers','disabled_providers',?1->'disabled_providers')
    , &.{doc});
    const config = try parse(Value, a, raw);
    const custom = field(config, "providers");
    if (custom == .object and custom.object.count() == 0 and field(config, "enabled_providers") == .null and field(config, "disabled_providers") == .null) return self;
    var builder = Builder{ .a = a };
    for (self.models, self.routes) |model, route| {
        if (!enabled(config, model.providerID)) continue;
        const provider = field(custom, model.providerID);
        const disabled = field(provider, "disabled");
        if (disabled == .bool and disabled.bool) continue;
        if (contains(field(provider, "blacklist"), model.id)) continue;
        const allow = field(provider, "whitelist");
        if (allow == .array and !contains(allow, model.id)) continue;
        const name = for (self.providers) |entry| {
            if (eq(entry.id, model.providerID)) break entry.name;
        } else model.providerID;
        try builder.add(model, route, name);
    }
    try addConfigured(&builder, tmp, config, .null, .null, true);
    return .{ .models = builder.models.items, .routes = builder.routes.items, .providers = builder.providers.items, .default = self.default };
}
