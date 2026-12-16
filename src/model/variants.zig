//! Thinking-effort variants: generation mirrors core/src/variant.ts (the
//! per-package dialects) trimmed to the wire protocols this server speaks,
//! and application translates a selected variant's overlay onto the wire body.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;

pub const Wire = enum { chat, responses, messages, gemini, interactions };

pub fn fromName(name: Text) Wire {
    if (std.mem.eql(u8, name, "responses")) return .responses;
    if (std.mem.eql(u8, name, "messages")) return .messages;
    if (std.mem.eql(u8, name, "generate-content")) return .gemini;
    if (std.mem.eql(u8, name, "interactions")) return .interactions;
    return .chat;
}

const Ctx = struct {
    wire: Wire,
    pkg: Text,
    provider: Text,
    mid: Text,
    id: Text,
    output: i64,
};
const Support = struct {
    kind: enum { effort, toggle, budget },
    values: ?[]const Text = null,
    min: i64 = 0,
    max: ?i64 = null,
};
const EFFORTS = [_]Text{ "low", "medium", "high" };

fn lower(a: Allocator, text: Text) !Text {
    const out = try a.alloc(u8, text.len);
    for (out, text) |*o, c| o.* = std.ascii.toLower(c);
    return out;
}
fn has(haystack: Text, needle: Text) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}
fn field(obj: Value, name: Text) Value {
    return if (obj == .object) obj.object.get(name) orelse .null else .null;
}
fn textOf(v: Value) Text {
    return if (v == .string) v.string else "";
}
fn intOf(v: Value) ?i64 {
    return switch (v) {
        .integer => v.integer,
        .float => @intFromFloat(v.float),
        else => null,
    };
}

fn parseSupports(a: Allocator, reasoning: Value, default_effort: bool) ![]Support {
    var list: std.ArrayList(Support) = .empty;
    const fallback = [_]Support{.{ .kind = .effort }};
    if (reasoning == .null) return if (default_effort) a.dupe(Support, &fallback) else &.{};
    if (reasoning == .bool) {
        if (reasoning.bool) try list.append(a, .{ .kind = .effort });
        return list.items;
    }
    if (reasoning != .object) return &.{};
    const supported = switch (field(reasoning, "supported")) {
        .bool => |b| b,
        else => true,
    };
    if (!supported) return &.{};
    if (field(reasoning, "toggle") == .bool and field(reasoning, "toggle").bool) try list.append(a, .{ .kind = .toggle });
    switch (field(reasoning, "effort")) {
        .array => |arr| {
            var values: std.ArrayList(Text) = .empty;
            for (arr.items) |v| {
                if (v == .string and !std.mem.eql(u8, v.string, "default")) try values.append(a, v.string);
            }
            try list.append(a, .{ .kind = .effort, .values = values.items });
        },
        .bool => |b| if (b) try list.append(a, .{ .kind = .effort }),
        else => {},
    }
    const budget = field(reasoning, "budget");
    if (budget == .object) try list.append(a, .{ .kind = .budget, .min = intOf(field(budget, "min")) orelse 0, .max = intOf(field(budget, "max")) });
    return list.items;
}

fn variant(a: Allocator, id: Text, overlay: std.json.ObjectMap) !Value {
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "id", .{ .string = id });
    var it = overlay.iterator();
    while (it.next()) |e| try map.put(a, e.key_ptr.*, e.value_ptr.*);
    return .{ .object = map };
}
fn ovSettings(a: Allocator, settings: std.json.ObjectMap) !std.json.ObjectMap {
    var overlay: std.json.ObjectMap = .empty;
    try overlay.put(a, "settings", .{ .object = settings });
    return overlay;
}
fn ovBody(a: Allocator, body: std.json.ObjectMap) !std.json.ObjectMap {
    var overlay: std.json.ObjectMap = .empty;
    try overlay.put(a, "body", .{ .object = body });
    return overlay;
}
fn ovBoth(a: Allocator, settings: std.json.ObjectMap, body: std.json.ObjectMap) !std.json.ObjectMap {
    var overlay: std.json.ObjectMap = .empty;
    try overlay.put(a, "settings", .{ .object = settings });
    try overlay.put(a, "body", .{ .object = body });
    return overlay;
}
fn settingsOf(a: Allocator, key: Text, value: Value) !std.json.ObjectMap {
    var settings: std.json.ObjectMap = .empty;
    try settings.put(a, key, value);
    return ovSettings(a, settings);
}
fn thinkingSettings(a: Allocator, t: Text) !std.json.ObjectMap {
    var thinking: std.json.ObjectMap = .empty;
    try thinking.put(a, "type", .{ .string = t });
    return settingsOf(a, "thinking", .{ .object = thinking });
}
fn thinkingBudgetSettings(a: Allocator, tokens: i64) !std.json.ObjectMap {
    var thinking: std.json.ObjectMap = .empty;
    try thinking.put(a, "type", .{ .string = "enabled" });
    try thinking.put(a, "budgetTokens", .{ .integer = tokens });
    return settingsOf(a, "thinking", .{ .object = thinking });
}
fn bodyThinking(a: Allocator, t: Text) !std.json.ObjectMap {
    var thinking: std.json.ObjectMap = .empty;
    try thinking.put(a, "type", .{ .string = t });
    var body: std.json.ObjectMap = .empty;
    try body.put(a, "thinking", .{ .object = thinking });
    return ovBody(a, body);
}
fn chatTemplate(a: Allocator, kwargs: std.json.ObjectMap) !std.json.ObjectMap {
    var body: std.json.ObjectMap = .empty;
    try body.put(a, "chat_template_kwargs", .{ .object = kwargs });
    return ovBody(a, body);
}
fn kwargsOf(a: Allocator, key: Text, value: Value) !std.json.ObjectMap {
    var kwargs: std.json.ObjectMap = .empty;
    try kwargs.put(a, key, value);
    return kwargs;
}
fn toggle(a: Allocator, off: std.json.ObjectMap, on: std.json.ObjectMap) !std.json.Array {
    var list: std.json.Array = .init(a);
    try list.append(try variant(a, "none", off));
    try list.append(try variant(a, "thinking", on));
    return list;
}
fn templateToggle(a: Allocator, key: Text) !std.json.Array {
    return toggle(a, try chatTemplate(a, try kwargsOf(a, key, .{ .bool = false })), try chatTemplate(a, try kwargsOf(a, key, .{ .bool = true })));
}
const Spell = enum { reasoning_effort, responses, interactions_level, gemini_level, effort_setting };
fn spell(a: Allocator, kind: Spell, effort: Text) !std.json.ObjectMap {
    return switch (kind) {
        .reasoning_effort => settingsOf(a, "reasoningEffort", .{ .string = effort }),
        .responses => blk: {
            var settings: std.json.ObjectMap = .empty;
            try settings.put(a, "reasoningEffort", .{ .string = effort });
            try settings.put(a, "reasoningSummary", .{ .string = "auto" });
            var include: std.json.Array = .init(a);
            try include.append(.{ .string = "reasoning.encrypted_content" });
            try settings.put(a, "include", .{ .array = include });
            break :blk ovSettings(a, settings);
        },
        .interactions_level => blk: {
            var settings: std.json.ObjectMap = .empty;
            try settings.put(a, "thinkingLevel", .{ .string = effort });
            try settings.put(a, "thinkingSummaries", .{ .string = "auto" });
            break :blk ovSettings(a, settings);
        },
        .gemini_level => blk: {
            var config: std.json.ObjectMap = .empty;
            try config.put(a, "includeThoughts", .{ .bool = true });
            try config.put(a, "thinkingLevel", .{ .string = effort });
            break :blk settingsOf(a, "thinkingConfig", .{ .object = config });
        },
        .effort_setting => settingsOf(a, "effort", .{ .string = effort }),
    };
}
fn efforts(a: Allocator, values: []const Text, kind: Spell) !std.json.Array {
    var list: std.json.Array = .init(a);
    for (values) |v| try list.append(try variant(a, v, try spell(a, kind, v)));
    return list;
}
const BudgetSpell = enum { thinking_budget, alibaba_thinking, gemini_config, nvidia_body };
fn spellBudget(a: Allocator, kind: BudgetSpell, tokens: i64) !std.json.ObjectMap {
    return switch (kind) {
        .thinking_budget => thinkingBudgetSettings(a, tokens),
        .alibaba_thinking => blk: {
            var settings: std.json.ObjectMap = .empty;
            try settings.put(a, "enableThinking", .{ .bool = true });
            try settings.put(a, "thinkingBudget", .{ .integer = tokens });
            break :blk ovSettings(a, settings);
        },
        .gemini_config => blk: {
            var config: std.json.ObjectMap = .empty;
            try config.put(a, "includeThoughts", .{ .bool = true });
            try config.put(a, "thinkingBudget", .{ .integer = tokens });
            break :blk settingsOf(a, "thinkingConfig", .{ .object = config });
        },
        .nvidia_body => blk: {
            var kwargs: std.json.ObjectMap = .empty;
            try kwargs.put(a, "enable_thinking", .{ .bool = true });
            var body: std.json.ObjectMap = .empty;
            try body.put(a, "chat_template_kwargs", .{ .object = kwargs });
            try body.put(a, "reasoning_budget", .{ .integer = tokens });
            break :blk ovBody(a, body);
        },
    };
}
fn budgets(a: Allocator, ctx: Ctx, support: Support, ceiling: i64, kind: BudgetSpell) !std.json.Array {
    var list: std.json.Array = .init(a);
    const maximum = @min(@min(support.max orelse ceiling - 1, ctx.output - 1), ceiling - 1);
    if (maximum <= 0) return list;
    const high = @min(@max(support.min, @divTrunc(maximum + 1, 2)), maximum);
    try list.append(try variant(a, "high", try spellBudget(a, kind, high)));
    try list.append(try variant(a, "max", try spellBudget(a, kind, maximum)));
    return list;
}
fn emptyList(a: Allocator) std.json.Array {
    return std.json.Array.init(a);
}
fn valuesOr(support: Support, defaults: []const Text) []const Text {
    return support.values orelse defaults;
}

fn dOpenaiChat(a: Allocator, support: Support) !std.json.Array {
    if (support.kind != .effort) return emptyList(a);
    return efforts(a, valuesOr(support, &EFFORTS), .reasoning_effort);
}
fn dDeepseek(a: Allocator, support: Support) !std.json.Array {
    return switch (support.kind) {
        .effort => blk: {
            var list: std.json.Array = .init(a);
            for (valuesOr(support, &.{ "low", "high", "max" })) |v| {
                if (std.mem.eql(u8, v, "none")) {
                    try list.append(try variant(a, v, try bodyThinking(a, "disabled")));
                } else {
                    var settings: std.json.ObjectMap = .empty;
                    try settings.put(a, "reasoningEffort", .{ .string = v });
                    var thinking: std.json.ObjectMap = .empty;
                    try thinking.put(a, "type", .{ .string = "enabled" });
                    var body: std.json.ObjectMap = .empty;
                    try body.put(a, "thinking", .{ .object = thinking });
                    try list.append(try variant(a, v, try ovBoth(a, settings, body)));
                }
            }
            break :blk list;
        },
        .toggle => toggle(a, try bodyThinking(a, "disabled"), try bodyThinking(a, "enabled")),
        .budget => emptyList(a),
    };
}
fn dNvidia(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    const id = ctx.mid;
    if (has(id, "deepseek-v4")) {
        if (support.kind == .toggle) return templateToggle(a, "thinking");
        if (support.kind != .effort) return emptyList(a);
        var list: std.json.Array = .init(a);
        for (valuesOr(support, &.{ "none", "high", "max" })) |v| {
            var kwargs: std.json.ObjectMap = .empty;
            if (std.mem.eql(u8, v, "none")) {
                try kwargs.put(a, "thinking", .{ .bool = false });
            } else {
                try kwargs.put(a, "thinking", .{ .bool = true });
                try kwargs.put(a, "reasoning_effort", .{ .string = v });
            }
            try list.append(try variant(a, v, try chatTemplate(a, kwargs)));
        }
        return list;
    }
    if (has(id, "kimi-k2.6") or has(id, "kimi-k2-6")) return templateToggle(a, "thinking");
    if (has(id, "kimi-k3")) {
        if (support.kind == .toggle) return templateToggle(a, "thinking");
        if (support.kind != .effort) return emptyList(a);
        return efforts(a, valuesOr(support, &.{ "low", "high", "max" }), .reasoning_effort);
    }
    if (has(id, "minimax-m3")) {
        var off: std.json.ObjectMap = .empty;
        try off.put(a, "thinking_mode", .{ .string = "disabled" });
        var on: std.json.ObjectMap = .empty;
        try on.put(a, "thinking_mode", .{ .string = "enabled" });
        return toggle(a, try chatTemplate(a, off), try chatTemplate(a, on));
    }
    if (has(id, "glm")) {
        var on: std.json.ObjectMap = .empty;
        try on.put(a, "enable_thinking", .{ .bool = true });
        try on.put(a, "clear_thinking", .{ .bool = false });
        return toggle(a, try chatTemplate(a, try kwargsOf(a, "enable_thinking", .{ .bool = false })), try chatTemplate(a, on));
    }
    const toggle_only = has(id, "qwen") or has(id, "gemma") or has(id, "nemotron");
    return switch (support.kind) {
        .effort => if (toggle_only and support.values == null) templateToggle(a, "enable_thinking") else dOpenaiChat(a, support),
        .toggle => templateToggle(a, "enable_thinking"),
        .budget => budgets(a, ctx, support, ctx.output, .nvidia_body),
    };
}
fn dMoonshotChat(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    const id = ctx.mid;
    const toggleable = has(id, "k2.5") or has(id, "k2-5") or has(id, "k2.6") or has(id, "k2-6");
    const fixed = has(id, "k2-thinking") or has(id, "k2.7-code") or has(id, "k2-7-code");
    if (fixed) return emptyList(a);
    if (toggleable and (support.kind == .toggle or (support.kind == .effort and support.values == null)))
        return toggle(a, try thinkingSettings(a, "disabled"), try thinkingSettings(a, "enabled"));
    if (toggleable or support.kind != .effort) return emptyList(a);
    return efforts(a, valuesOr(support, &.{ "low", "high", "max" }), .reasoning_effort);
}
fn dAlibabaChat(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    const id = ctx.mid;
    const fixed = has(id, "-thinking") or has(id, "qwq") or has(id, "deepseek-r1") or has(id, "minimax-m2");
    return switch (support.kind) {
        .effort => blk: {
            if (fixed and support.values == null) break :blk emptyList(a);
            const hosted = has(id, "glm") or has(id, "deepseek");
            var list: std.json.Array = .init(a);
            for (valuesOr(support, if (hosted) &.{ "high", "max" } else &.{ "low", "medium", "xhigh" })) |v| {
                if (std.mem.eql(u8, v, "none")) {
                    try list.append(try variant(a, v, try settingsOf(a, "enableThinking", .{ .bool = false })));
                } else {
                    var settings: std.json.ObjectMap = .empty;
                    try settings.put(a, "enableThinking", .{ .bool = true });
                    try settings.put(a, "reasoningEffort", .{ .string = v });
                    try list.append(try variant(a, v, try ovSettings(a, settings)));
                }
            }
            break :blk list;
        },
        .toggle => toggle(a, try settingsOf(a, "enableThinking", .{ .bool = false }), try settingsOf(a, "enableThinking", .{ .bool = true })),
        .budget => budgets(a, ctx, support, 64000, .alibaba_thinking),
    };
}
fn parseUint(text: Text, start: usize) ?struct { value: i64, end: usize } {
    var i = start;
    var value: i64 = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) value = value * 10 + (text[i] - '0');
    if (i == start) return null;
    return .{ .value = value, .end = i };
}
fn dZaiChat(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    const id = ctx.mid;
    var major: i64 = -1;
    var minor: i64 = 0;
    if (std.mem.indexOf(u8, id, "glm")) |pos| {
        var i = pos + 3;
        if (i < id.len and id[i] == '-') i += 1;
        if (parseUint(id, i)) |m| {
            major = m.value;
            i = m.end;
            if (i < id.len and (id[i] == '.' or id[i] == '-' or id[i] == 'p')) {
                if (parseUint(id, i + 1)) |n| minor = n.value;
            }
        }
    }
    const coding = has(ctx.pkg, "zai-coding-plan");
    const latest = coding or major < 0 or major > 5 or (major == 5 and minor >= 3);
    const eff52 = major == 5 and minor == 2;
    if (support.kind == .toggle or (!latest and !eff52 and support.kind == .effort and support.values == null)) {
        if (latest) return emptyList(a);
        var on_thinking: std.json.ObjectMap = .empty;
        try on_thinking.put(a, "type", .{ .string = "enabled" });
        try on_thinking.put(a, "clear_thinking", .{ .bool = false });
        return toggle(a, try thinkingSettings(a, "disabled"), try settingsOf(a, "thinking", .{ .object = on_thinking }));
    }
    if (support.kind != .effort) return emptyList(a);
    var list: std.json.Array = .init(a);
    for (valuesOr(support, if (latest) &.{ "low", "high", "max" } else &.{ "high", "max" })) |v| {
        if (std.mem.eql(u8, v, "none") or std.mem.eql(u8, v, "minimal")) {
            try list.append(try variant(a, v, try thinkingSettings(a, "disabled")));
        } else {
            var thinking: std.json.ObjectMap = .empty;
            try thinking.put(a, "type", .{ .string = "enabled" });
            try thinking.put(a, "clear_thinking", .{ .bool = false });
            var settings: std.json.ObjectMap = .empty;
            try settings.put(a, "thinking", .{ .object = thinking });
            try settings.put(a, "reasoningEffort", .{ .string = v });
            try list.append(try variant(a, v, try ovSettings(a, settings)));
        }
    }
    return list;
}
fn dVenice(a: Allocator, support: Support) !std.json.Array {
    return switch (support.kind) {
        .effort => efforts(a, valuesOr(support, &EFFORTS), .reasoning_effort),
        .toggle => {
            var off: std.json.ObjectMap = .empty;
            try off.put(a, "enabled", .{ .bool = false });
            var on: std.json.ObjectMap = .empty;
            try on.put(a, "enabled", .{ .bool = true });
            return toggle(a, try settingsOf(a, "reasoning", .{ .object = off }), try settingsOf(a, "reasoning", .{ .object = on }));
        },
        .budget => emptyList(a),
    };
}
fn dWorkers(a: Allocator, support: Support) !std.json.Array {
    return switch (support.kind) {
        .effort => blk: {
            var list: std.json.Array = .init(a);
            for (valuesOr(support, &EFFORTS)) |v| {
                if (std.mem.eql(u8, v, "none")) {
                    var kwargs: std.json.ObjectMap = .empty;
                    try kwargs.put(a, "enable_thinking", .{ .bool = false });
                    try kwargs.put(a, "thinking", .{ .bool = false });
                    try list.append(try variant(a, v, try chatTemplate(a, kwargs)));
                } else {
                    try list.append(try variant(a, v, try settingsOf(a, "reasoningEffort", .{ .string = v })));
                }
            }
            break :blk list;
        },
        .toggle => {
            var off: std.json.ObjectMap = .empty;
            try off.put(a, "enable_thinking", .{ .bool = false });
            try off.put(a, "thinking", .{ .bool = false });
            var on: std.json.ObjectMap = .empty;
            try on.put(a, "enable_thinking", .{ .bool = true });
            try on.put(a, "thinking", .{ .bool = true });
            return toggle(a, try chatTemplate(a, off), try chatTemplate(a, on));
        },
        .budget => emptyList(a),
    };
}
fn dDeepinfra(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    if (has(ctx.mid, "kimi") and has(ctx.mid, "k2") and has(ctx.mid, "7-code")) return emptyList(a);
    return switch (support.kind) {
        .effort => efforts(a, valuesOr(support, &EFFORTS), .reasoning_effort),
        .toggle => {
            var off: std.json.ObjectMap = .empty;
            try off.put(a, "enabled", .{ .bool = false });
            var on: std.json.ObjectMap = .empty;
            try on.put(a, "enabled", .{ .bool = true });
            var off_body: std.json.ObjectMap = .empty;
            try off_body.put(a, "reasoning", .{ .object = off });
            var on_body: std.json.ObjectMap = .empty;
            try on_body.put(a, "reasoning", .{ .object = on });
            return toggle(a, try ovBody(a, off_body), try ovBody(a, on_body));
        },
        .budget => emptyList(a),
    };
}
fn dVertex(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    if (support.kind == .toggle) return templateToggle(a, if (has(ctx.mid, "deepseek")) "thinking" else "enable_thinking");
    return dOpenaiChat(a, support);
}
fn dChat(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    if (std.mem.eql(u8, ctx.provider, "nvidia") or has(ctx.pkg, "nvidia")) return dNvidia(a, ctx, support);
    if (has(ctx.pkg, "deepseek")) return dDeepseek(a, support);
    if (has(ctx.pkg, "moonshot")) return dMoonshotChat(a, ctx, support);
    if (has(ctx.pkg, "alibaba")) return dAlibabaChat(a, ctx, support);
    if (has(ctx.pkg, "zai")) return dZaiChat(a, ctx, support);
    if (has(ctx.pkg, "venice")) return dVenice(a, support);
    if (has(ctx.pkg, "deepinfra")) return dDeepinfra(a, ctx, support);
    if (has(ctx.pkg, "workers-ai")) return dWorkers(a, support);
    if (has(ctx.pkg, "vertex")) return dVertex(a, ctx, support);
    if (has(ctx.pkg, "cloudflare")) {
        if (std.mem.startsWith(u8, ctx.id, "openai/")) return dOpenResponses(a, support, true);
        if (std.mem.startsWith(u8, ctx.id, "anthropic/")) return dAnthropic(a, ctx, support);
    }
    return dOpenaiChat(a, support);
}
fn dOpenResponses(a: Allocator, support: Support, full: bool) !std.json.Array {
    if (support.kind != .effort) return emptyList(a);
    const defaults: []const Text = if (full) &.{ "none", "minimal", "low", "medium", "high", "xhigh" } else &EFFORTS;
    return efforts(a, valuesOr(support, defaults), .responses);
}
const ClaudeInfo = struct { family: ?Text = null, major: i64 = -1, minor: i64 = 0, manual: bool = false, always: bool = false };
fn claudeInfo(id_lower: Text) ClaudeInfo {
    const families = [_]Text{ "opus", "sonnet", "haiku", "fable", "mythos" };
    var info = ClaudeInfo{};
    for (families) |fam| {
        if (std.mem.indexOf(u8, id_lower, fam)) |pos| {
            info.family = fam;
            var i = pos + fam.len;
            while (i < id_lower.len and (id_lower[i] == '-' or id_lower[i] == '.')) i += 1;
            if (parseUint(id_lower, i)) |m| {
                info.major = m.value;
                i = m.end;
                if (i < id_lower.len and (id_lower[i] == '.' or id_lower[i] == '-')) {
                    if (parseUint(id_lower, i + 1)) |n| info.minor = n.value;
                }
            }
            break;
        }
    }
    if (info.family == null and std.mem.startsWith(u8, id_lower, "claude-")) {
        if (parseUint(id_lower, 7)) |m| {
            info.major = m.value;
            var i = m.end;
            if (i < id_lower.len and (id_lower[i] == '.' or id_lower[i] == '-')) {
                if (parseUint(id_lower, i + 1)) |n| {
                    info.minor = n.value;
                    i = n.end;
                }
            }
            if (i < id_lower.len and id_lower[i] == '-') i += 1;
            for (families) |fam| {
                if (std.mem.startsWith(u8, id_lower[i..], fam)) info.family = fam;
            }
        }
    }
    info.manual = (info.major == 3 and info.minor == 7) or (info.major == 4 and info.minor < 6);
    info.always = std.mem.eql(u8, info.family orelse "", "fable") or std.mem.eql(u8, info.family orelse "", "mythos") or has(id_lower, "mythos-preview");
    return info;
}
fn manualThinking(a: Allocator, ctx: Ctx) !?std.json.ObjectMap {
    const tokens = @min(@as(i64, 16000), ctx.output - 1);
    if (tokens < 1024) return null;
    return try thinkingBudgetSettings(a, tokens);
}
fn dAnthropic(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    const info = claudeInfo(ctx.mid);
    const opus45 = std.mem.eql(u8, info.family orelse "", "opus") and info.major == 4 and info.minor == 5;
    return switch (support.kind) {
        .effort => blk: {
            if (info.manual and !opus45) break :blk budgets(a, ctx, .{ .kind = .budget, .min = 1024 }, 32000, .thinking_budget);
            var enabled: ?std.json.ObjectMap = null;
            if (opus45) {
                enabled = try manualThinking(a, ctx);
            } else {
                var thinking: std.json.ObjectMap = .empty;
                try thinking.put(a, "type", .{ .string = "adaptive" });
                try thinking.put(a, "display", .{ .string = "summarized" });
                enabled = try settingsOf(a, "thinking", .{ .object = thinking });
            }
            const en = enabled orelse break :blk emptyList(a);
            const defaults: []const Text = if (info.major == 4 and info.minor == 6) &.{ "low", "medium", "high", "max" } else &.{ "low", "medium", "high", "xhigh", "max" };
            var list: std.json.Array = .init(a);
            for (valuesOr(support, defaults)) |v| {
                if (info.always and std.mem.eql(u8, v, "none")) continue;
                if (std.mem.eql(u8, v, "none")) {
                    try list.append(try variant(a, v, try thinkingSettings(a, "disabled")));
                } else {
                    var settings: std.json.ObjectMap = .empty;
                    const inner = en.get("settings") orelse .null;
                    if (inner == .object) {
                        var it = inner.object.iterator();
                        while (it.next()) |e| try settings.put(a, e.key_ptr.*, e.value_ptr.*);
                    }
                    try settings.put(a, "effort", .{ .string = v });
                    try list.append(try variant(a, v, try ovSettings(a, settings)));
                }
            }
            break :blk list;
        },
        .toggle => blk: {
            if (info.always) break :blk emptyList(a);
            var on: ?std.json.ObjectMap = null;
            if (info.manual) {
                on = try manualThinking(a, ctx);
            } else {
                var thinking: std.json.ObjectMap = .empty;
                try thinking.put(a, "type", .{ .string = "adaptive" });
                try thinking.put(a, "display", .{ .string = "summarized" });
                on = try settingsOf(a, "thinking", .{ .object = thinking });
            }
            const en = on orelse break :blk emptyList(a);
            break :blk toggle(a, try thinkingSettings(a, "disabled"), en);
        },
        .budget => budgets(a, ctx, support, 32000, .thinking_budget),
    };
}
fn dMinimaxMsg(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    if (has(ctx.mid, "minimax-m2") or has(ctx.mid, "minimax.m2")) return emptyList(a);
    const configurable = support.kind == .toggle or (support.kind == .effort and support.values == null);
    if (!configurable) return emptyList(a);
    var adaptive: std.json.ObjectMap = .empty;
    try adaptive.put(a, "type", .{ .string = "adaptive" });
    return toggle(a, try thinkingSettings(a, "disabled"), try settingsOf(a, "thinking", .{ .object = adaptive }));
}
fn dMoonshotMsg(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    if (support.kind != .effort) return emptyList(a);
    if (has(ctx.mid, "kimi-k2") or has(ctx.mid, "kimi.k2")) return emptyList(a);
    return efforts(a, valuesOr(support, &.{ "low", "high", "max" }), .effort_setting);
}
fn dAlibabaMsg(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    return switch (support.kind) {
        .effort => blk: {
            const hosted = has(ctx.mid, "glm") or has(ctx.mid, "deepseek");
            var list: std.json.Array = .init(a);
            for (valuesOr(support, if (hosted) &.{ "high", "max" } else &.{ "low", "medium", "xhigh" })) |v| {
                if (std.mem.eql(u8, v, "none")) {
                    try list.append(try variant(a, v, try thinkingSettings(a, "disabled")));
                } else {
                    var settings: std.json.ObjectMap = .empty;
                    try settings.put(a, "thinking", .{ .object = blk2: {
                        var t: std.json.ObjectMap = .empty;
                        try t.put(a, "type", .{ .string = "enabled" });
                        break :blk2 t;
                    } });
                    try settings.put(a, "effort", .{ .string = v });
                    try list.append(try variant(a, v, try ovSettings(a, settings)));
                }
            }
            break :blk list;
        },
        .toggle => toggle(a, try thinkingSettings(a, "disabled"), try thinkingSettings(a, "enabled")),
        .budget => budgets(a, ctx, support, 64000, .thinking_budget),
    };
}
fn dZaiMsg(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    const forced = has(ctx.mid, "glm-5.3") or has(ctx.mid, "glm-5-3") or has(ctx.mid, "glm-5p3");
    return switch (support.kind) {
        .effort => blk: {
            var list: std.json.Array = .init(a);
            for (valuesOr(support, if (forced) &.{ "low", "high", "max" } else &.{ "high", "max" })) |v| {
                const off = std.mem.eql(u8, v, "none") or std.mem.eql(u8, v, "minimal");
                var thinking: std.json.ObjectMap = .empty;
                try thinking.put(a, "type", .{ .string = if (off) "disabled" else "enabled" });
                var settings: std.json.ObjectMap = .empty;
                try settings.put(a, "thinking", .{ .object = thinking });
                try settings.put(a, "effort", .{ .string = v });
                try list.append(try variant(a, v, try ovSettings(a, settings)));
            }
            break :blk list;
        },
        .toggle => if (forced) emptyList(a) else toggle(a, try thinkingSettings(a, "disabled"), try thinkingSettings(a, "enabled")),
        .budget => emptyList(a),
    };
}
fn dMessages(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    if (has(ctx.pkg, "minimax")) return dMinimaxMsg(a, ctx, support);
    if (has(ctx.pkg, "moonshot")) return dMoonshotMsg(a, ctx, support);
    if (has(ctx.pkg, "alibaba")) return dAlibabaMsg(a, ctx, support);
    if (has(ctx.pkg, "zai")) return dZaiMsg(a, ctx, support);
    return dAnthropic(a, ctx, support);
}
fn dGemini(a: Allocator, ctx: Ctx, support: Support) !std.json.Array {
    return switch (support.kind) {
        .effort => efforts(a, valuesOr(support, &EFFORTS), .gemini_level),
        .toggle => {
            var off: std.json.ObjectMap = .empty;
            try off.put(a, "includeThoughts", .{ .bool = false });
            try off.put(a, "thinkingBudget", .{ .integer = 0 });
            var on: std.json.ObjectMap = .empty;
            try on.put(a, "includeThoughts", .{ .bool = true });
            try on.put(a, "thinkingBudget", .{ .integer = -1 });
            return toggle(a, try settingsOf(a, "thinkingConfig", .{ .object = off }), try settingsOf(a, "thinkingConfig", .{ .object = on }));
        },
        .budget => budgets(a, ctx, support, ctx.output, .gemini_config),
    };
}
fn dInteractions(a: Allocator, support: Support, supports: []const Support) !std.json.Array {
    if (support.kind == .toggle) {
        const all_toggle = blk: {
            for (supports) |s| {
                if (s.kind != .toggle) break :blk false;
            }
            break :blk true;
        };
        if (!all_toggle) return emptyList(a);
        return toggle(a, try settingsOf(a, "thinkingLevel", .{ .string = "minimal" }), blk: {
            var settings: std.json.ObjectMap = .empty;
            try settings.put(a, "thinkingLevel", .{ .string = "high" });
            try settings.put(a, "thinkingSummaries", .{ .string = "auto" });
            break :blk try ovSettings(a, settings);
        });
    }
    if (support.kind != .effort) return emptyList(a);
    return efforts(a, valuesOr(support, &EFFORTS), .interactions_level);
}
fn proto(a: Allocator, ctx: Ctx, support: Support, supports: []const Support) !std.json.Array {
    return switch (ctx.wire) {
        .chat, .gemini => if (ctx.wire == .gemini) dGemini(a, ctx, support) else dChat(a, ctx, support),
        .responses => blk: {
            const open = std.mem.eql(u8, ctx.provider, "xai") or std.mem.eql(u8, ctx.provider, "openrouter") or std.mem.eql(u8, ctx.provider, "venice") or std.mem.eql(u8, ctx.provider, "digitalocean") or has(ctx.pkg, "open-responses") or has(ctx.pkg, "openai-compatible");
            break :blk dOpenResponses(a, support, !open);
        },
        .messages => dMessages(a, ctx, support),
        .interactions => dInteractions(a, support, supports),
    };
}

/// Variant overlays for one model, mirroring Variant.resolve: toggle first
/// (its "none" entry), then effort, else budget, else toggle; deduped by id.
pub fn generate(a: Allocator, wire: Wire, package: Text, provider: Text, model_id: Text, output: i64, reasoning: Value, default_effort: bool) !Value {
    const supports = try parseSupports(a, reasoning, default_effort);
    if (supports.len == 0) return .{ .array = emptyList(a) };
    const ctx = Ctx{ .wire = wire, .pkg = try lower(a, package), .provider = provider, .mid = try lower(a, model_id), .id = model_id, .output = output };
    var toggle_vars: std.json.Array = .init(a);
    var effort_support: ?Support = null;
    var budget_support: ?Support = null;
    for (supports) |s| {
        switch (s.kind) {
            .toggle => toggle_vars = try proto(a, ctx, s, supports),
            .effort => effort_support = s,
            .budget => budget_support = s,
        }
    }
    const main = if (effort_support) |s| try proto(a, ctx, s, supports) else if (budget_support) |s| try proto(a, ctx, s, supports) else toggle_vars;
    var result: std.json.Array = .init(a);
    const seen = struct {
        fn contains(list: std.json.Array, id: Text) bool {
            for (list.items) |item| {
                if (std.mem.eql(u8, textOf(field(item, "id")), id)) return true;
            }
            return false;
        }
    };
    for (toggle_vars.items) |item| {
        const id = textOf(field(item, "id"));
        if (std.mem.eql(u8, id, "none") and !seen.contains(result, id)) try result.append(item);
    }
    for (main.items) |item| {
        const id = textOf(field(item, "id"));
        if (!seen.contains(result, id)) try result.append(item);
    }
    return .{ .array = result };
}

pub fn overlayFor(variants: Value, selected: Text) ?Value {
    if (selected.len == 0 or variants != .array) return null;
    for (variants.array.items) |item| {
        if (std.mem.eql(u8, textOf(field(item, "id")), selected)) return item;
    }
    return null;
}

fn mergeInto(a: Allocator, dst: *std.json.ObjectMap, src: Value) !void {
    if (src != .object) return;
    var it = src.object.iterator();
    while (it.next()) |e| try dst.put(a, e.key_ptr.*, e.value_ptr.*);
}
fn nestedObject(a: Allocator, dst: *std.json.ObjectMap, key: Text) !*std.json.ObjectMap {
    const existing = dst.get(key);
    if (existing) |v| {
        if (v == .object) {
            const copy = try a.dupe(Value, &.{v});
            return &copy[0].object;
        }
    }
    const created: std.json.ObjectMap = .empty;
    try dst.put(a, key, .{ .object = created });
    return &dst.getPtr(key).?.object;
}

/// Apply a selected variant overlay to an encoded wire body: body keys merge
/// at the top level, settings translate per protocol, headers are appended
/// by the caller from the same overlay.
pub fn apply(a: Allocator, wire: Wire, body_text: Text, overlay: Value) ![:0]const u8 {
    const parsed = std.json.parseFromSliceLeaky(Value, a, body_text, .{}) catch return a.dupeZ(u8, body_text);
    if (parsed != .object or overlay != .object) return a.dupeZ(u8, body_text);
    var root = parsed.object;
    try mergeInto(a, &root, field(overlay, "body"));
    const settings = field(overlay, "settings");
    if (settings == .object) switch (wire) {
        .chat => {
            if (field(settings, "reasoningEffort") == .string) try root.put(a, "reasoning_effort", field(settings, "reasoningEffort"));
            if (field(settings, "enableThinking") == .bool) try root.put(a, "enable_thinking", field(settings, "enableThinking"));
            if (intOf(field(settings, "thinkingBudget")) != null) try root.put(a, "reasoning_budget", field(settings, "thinkingBudget"));
            const reasoning = field(settings, "reasoning");
            if (reasoning == .object and field(reasoning, "enabled") == .bool) try root.put(a, "reasoning_enabled", field(reasoning, "enabled"));
            const thinking = field(settings, "thinking");
            if (thinking == .object) {
                var out: std.json.ObjectMap = .empty;
                if (field(thinking, "type") == .string) try out.put(a, "type", field(thinking, "type"));
                if (intOf(field(thinking, "budgetTokens")) != null) try out.put(a, "budget_tokens", field(thinking, "budgetTokens"));
                try root.put(a, "thinking", .{ .object = out });
            }
            if (field(settings, "effort") == .string) try root.put(a, "effort", field(settings, "effort"));
        },
        .responses => {
            const effort_text = textOf(field(settings, "reasoningEffort"));
            const summary = textOf(field(settings, "reasoningSummary"));
            if (effort_text.len > 0 or summary.len > 0) {
                const reasoning = try nestedObject(a, &root, "reasoning");
                if (effort_text.len > 0) try reasoning.put(a, "effort", field(settings, "reasoningEffort"));
                if (summary.len > 0) try reasoning.put(a, "summary", field(settings, "reasoningSummary"));
            }
            if (field(settings, "include") == .array) try root.put(a, "include", field(settings, "include"));
        },
        .messages => {
            const thinking = field(settings, "thinking");
            var budget: i64 = intOf(field(settings, "thinkingBudget")) orelse 0;
            if (thinking == .object) {
                var out: std.json.ObjectMap = .empty;
                if (field(thinking, "type") == .string) try out.put(a, "type", field(thinking, "type"));
                if (field(thinking, "display") == .string) try out.put(a, "display", field(thinking, "display"));
                if (intOf(field(thinking, "budgetTokens"))) |b| {
                    try out.put(a, "budget_tokens", .{ .integer = b });
                    budget = b;
                }
                try root.put(a, "thinking", .{ .object = out });
            }
            if (budget > 0) {
                const current: i64 = intOf(root.get("max_tokens") orelse .null) orelse 4096;
                try root.put(a, "max_tokens", .{ .integer = @max(current, budget + 1024) });
            }
            if (field(settings, "effort") == .string) try root.put(a, "effort", field(settings, "effort"));
            if (field(settings, "reasoningEffort") == .string) try root.put(a, "effort", field(settings, "reasoningEffort"));
        },
        .gemini => {
            const config = field(settings, "thinkingConfig");
            if (config == .object) {
                const generation = try nestedObject(a, &root, "generationConfig");
                try generation.put(a, "thinkingConfig", config);
            }
        },
        .interactions => {
            if (field(settings, "generation_config") == .object) {
                try root.put(a, "generation_config", field(settings, "generation_config"));
            } else {
                const generation = try nestedObject(a, &root, "generation_config");
                if (field(settings, "thinkingLevel") == .string) try generation.put(a, "thinking_level", field(settings, "thinkingLevel"));
                if (field(settings, "thinkingSummaries") == .string) try generation.put(a, "thinking_summaries", field(settings, "thinkingSummaries"));
            }
        },
    };
    const value: Value = .{ .object = root };
    const text = try std.json.Stringify.valueAlloc(a, value, .{});
    return a.dupeZ(u8, text);
}
