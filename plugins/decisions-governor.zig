const std = @import("std");
var scratch: [16384]u8 = undefined;

export fn hook(operation: u32, length: u32, limit: u32, confidence: u32) u32 {
    if (operation == 0xffffffff) return @intFromPtr(&scratch);
    if (operation == 2) {
        const difficulty: u32 = if (length > 5000 or confidence > 50) 3 else if (length > 1200 or confidence > 12) 2 else if (length > 200) 1 else 0;
        return @intFromBool(difficulty >= limit);
    }
    if (operation == 3) return @min(length, @max(131072, limit *| 8192 +| confidence *| 4));
    if (operation == 4) return @intFromBool(length < limit);
    if (operation == 1) return if (confidence >= 900 and confidence <= 1000) @min(length, limit) else length;
    if (operation != 0 or length > scratch.len or limit < 4) return 0;
    const text = std.mem.trim(u8, scratch[0..length], " \t\r\n");
    var read: usize = 0;
    if (text.len > 0 and text[0] == '/') {
        while (read < text.len and !std.ascii.isWhitespace(text[read])) read += 1;
    }
    if (std.mem.trim(u8, text[read..], " \t\r\n").len < 8) return 0;
    var written: usize = 0;
    var space = false;
    var chars: usize = 0;
    var last: usize = 0;
    while (read < text.len) {
        const rest = text[read..];
        if (std.mem.startsWith(u8, rest, "```")) {
            const end = std.mem.indexOf(u8, rest[3..], "```") orelse break;
            read += end + 6;
            space = true;
            continue;
        }
        if (rest[0] == '<') {
            if (std.mem.indexOfScalar(u8, rest, '>')) |end| {
                read += end + 1;
                space = true;
                continue;
            }
        }
        if (std.mem.startsWith(u8, rest, "https://") or std.mem.startsWith(u8, rest, "http://")) {
            while (read < text.len and !std.ascii.isWhitespace(text[read])) read += 1;
            space = true;
            continue;
        }
        if (std.ascii.isWhitespace(rest[0]) or rest[0] == '`') {
            space = space or rest[0] != '`';
            read += 1;
            continue;
        }
        const width = std.unicode.utf8ByteSequenceLength(rest[0]) catch break;
        if (rest.len < width) break;
        const gap = space and written > 0;
        if (chars + @as(usize, @intFromBool(gap)) + 1 > limit) {
            if (chars == limit) written = last;
            if (written + 3 <= length) {
                @memcpy(scratch[written..][0..3], "…");
                written += 3;
            }
            break;
        }
        last = written;
        if (gap) {
            scratch[written] = ' ';
            written += 1;
            chars += 1;
        }
        space = false;
        for (0..width) |i| scratch[written + i] = rest[i];
        written += width;
        read += width;
        chars += 1;
    }
    return @intCast(written);
}
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;

fn field(obj: Value, name: Text) Value {
    return if (obj == .object) obj.object.get(name) orelse .null else .null;
}

fn textOf(v: Value) Text {
    return if (v == .string) v.string else "";
}

fn quoted(a: Allocator, v: Value) Text {
    return std.json.Stringify.valueAlloc(a, v, .{}) catch "\"\"";
}

fn looseObject(a: Allocator, text: Text) ?Value {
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

fn optionsOf(a: Allocator, question: Value) ![]const Text {
    var out: std.ArrayList(Text) = .empty;
    switch (field(question, "criteria")) {
        .array => |list| for (list.items) |item| try out.append(a, textOf(item)),
        .object => |map| for (map.keys()) |key| try out.append(a, key),
        else => {},
    }
    return out.items;
}

fn answersFrom(a: Allocator, questions: Value, raw: Value) !Text {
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

fn textPrompt(a: Allocator, state: Text, questions: Value) !Text {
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

var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
export fn alloc(len: u32) u32 {
    const buf = arena.allocator().alloc(u8, len) catch return 0;
    return @intCast(@intFromPtr(buf.ptr));
}
export fn invoke2(op: u32, p1: u32, l1: u32, p2: u32, l2: u32) u64 {
    const a = arena.allocator();
    const s1: []const u8 = if (l1 == 0) "" else @as([*]const u8, @ptrFromInt(p1))[0..l1];
    const s2: []const u8 = if (l2 == 0) "" else @as([*]const u8, @ptrFromInt(p2))[0..l2];
    const out: []const u8 = switch (op) {
        10 => blk: {
            const questions = std.json.parseFromSliceLeaky(Value, a, s2, .{}) catch break :blk "";
            break :blk textPrompt(a, s1, questions) catch "";
        },
        11 => blk: {
            const questions = std.json.parseFromSliceLeaky(Value, a, s1, .{}) catch break :blk "";
            const raw = std.json.parseFromSliceLeaky(Value, a, s2, .{}) catch break :blk "";
            break :blk answersFrom(a, questions, raw) catch "";
        },
        20 => blk: {
            const value = looseObject(a, s1) orelse break :blk "";
            break :blk std.json.Stringify.valueAlloc(a, value, .{}) catch "";
        },
        30 => blk: {
            const input = std.json.parseFromSliceLeaky(Value, a, s1, .{}) catch break :blk "{\"invalid\":\"Expected an object with evidence and questions.\"}";
            const parsed = parseAsk(a, input) catch break :blk "{\"invalid\":\"Expected an object with evidence and questions.\"}";
            break :blk switch (parsed) {
                .invalid => |msg| blk2: {
                    var wrap: std.json.ObjectMap = .empty;
                    wrap.put(a, "invalid", .{ .string = msg }) catch break :blk2 "";
                    const value: Value = .{ .object = wrap };
                    break :blk2 std.json.Stringify.valueAlloc(a, value, .{}) catch "";
                },
                .ok => |ask| blk2: {
                    var env: std.json.ObjectMap = .empty;
                    env.put(a, "evidence", .{ .string = ask.evidence }) catch break :blk2 "";
                    env.put(a, "questions", ask.questions) catch break :blk2 "";
                    var wrap: std.json.ObjectMap = .empty;
                    wrap.put(a, "ok", .{ .object = env }) catch break :blk2 "";
                    const value: Value = .{ .object = wrap };
                    break :blk2 std.json.Stringify.valueAlloc(a, value, .{}) catch "";
                },
            };
        },
        31 => blk: {
            const questions = std.json.parseFromSliceLeaky(Value, a, s1, .{}) catch break :blk "";
            const wire = std.json.parseFromSliceLeaky(Value, a, s2, .{}) catch break :blk "";
            break :blk publicAnswers(a, questions, wire) catch "";
        },
        40, 41, 42 => blk: {
            const env = std.json.parseFromSliceLeaky(Value, a, s1, .{}) catch break :blk "";
            const out = askStep(a, env) catch break :blk "";
            break :blk std.json.Stringify.valueAlloc(a, out, .{}) catch "";
        },
        43 => blk: {
            const env = std.json.parseFromSliceLeaky(Value, a, s1, .{}) catch break :blk "";
            const out = statsStep(a, env) catch break :blk "";
            break :blk std.json.Stringify.valueAlloc(a, out, .{}) catch "";
        },
        44 => blk: {
            const env = std.json.parseFromSliceLeaky(Value, a, s1, .{}) catch break :blk "";
            const out = routeStep(a, env) catch break :blk "";
            break :blk std.json.Stringify.valueAlloc(a, out, .{}) catch "";
        },
        else => "",
    };
    return (@as(u64, @intCast(out.len)) << 32) | @as(u64, @intCast(@intFromPtr(out.ptr)));
}
const Ask = union(enum) {
    invalid: Text,
    ok: struct { evidence: Text, questions: Value },
};

/// The decisions_ask arguments, validated in the plugin's order and with its
/// messages. Questions come out in the decision API's wire shape.
fn parseAsk(a: Allocator, input: Value) !Ask {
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

fn shown(a: Allocator, v: Value) Text {
    return switch (v) {
        .string => |s| s,
        .null => "undefined",
        else => quoted(a, v),
    };
}

const Weighted = struct { value: Value, rank: f64, label: Text = "", probability: Value };
fn byRank(_: void, x: Weighted, y: Weighted) bool {
    return x.rank < y.rank;
}

fn publicAnswers(a: Allocator, questions: Value, wire: Value) !Text {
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
const RefS = struct { providerID: []const u8 = "", id: []const u8 = "" };
const RuleS = struct { base: RefS = .{}, light: RefS = .{}, heavy: RefS = .{}, heavyAbove: u32 = 2 };
const OptionsG = struct {
    decisionModel: ?RefS = null,
    oracle: struct {
        kind: enum { decision, text, auto } = .auto,
        timeoutMs: u32 = 8000,
        maxCallsPerSession: u32 = 300,
        cacheSize: u32 = 512,
        fallbacks: []const RefS = &.{},
        textModel: ?RefS = null,
    } = .{},
    router: struct { enabled: bool = false, rules: []const RuleS = &.{} } = .{},
    title: struct { enabled: bool = true, maxChars: u32 = 48 } = .{},
    compaction: struct { enabled: bool = true, minTokens: u32 = 2000, keepRecent: u32 = 8 } = .{},
    permissions: struct { enabled: bool = false, maxProbability: f64 = 0.01 } = .{},
    governor: struct { enabled: bool = true, minTokens: u32 = 1200, dropBelow: f64 = 0.12 } = .{},
};

fn parseOptions(a: Allocator, config: Value) OptionsG {
    const text = std.json.Stringify.valueAlloc(a, config, .{}) catch return .{};
    return std.json.parseFromSliceLeaky(OptionsG, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return .{};
}
fn sGet(state: Value, key: Text) Value {
    return field(state, key);
}
fn sStr(state: Value, key: Text) Text {
    return textOf(field(state, key));
}
fn sInt(state: Value, key: Text) i64 {
    return switch (field(state, key)) {
        .integer => |v| v,
        .float => |v| @intFromFloat(v),
        else => 0,
    };
}
fn sFloat(state: Value, key: Text) f64 {
    return switch (field(state, key)) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        else => 0,
    };
}
fn numOf(v: Value) ?f64 {
    return switch (v) {
        .integer => |x| @floatFromInt(x),
        .float => |x| x,
        else => null,
    };
}
fn envDone(a: Allocator, done: Value) !Value {
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "done", done);
    return .{ .object = map };
}
fn envEffect(a: Allocator, effect: Value, state: Value) !Value {
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "effect", effect);
    try map.put(a, "state", state);
    return .{ .object = map };
}
fn effectKvGet(a: Allocator, key: Text) !Value {
    var effect: std.json.ObjectMap = .empty;
    try effect.put(a, "effect", .{ .string = "kv_get" });
    try effect.put(a, "key", .{ .string = key });
    return .{ .object = effect };
}
fn effectKvPut(a: Allocator, key: Text, value: Text) !Value {
    var effect: std.json.ObjectMap = .empty;
    try effect.put(a, "effect", .{ .string = "kv_put" });
    try effect.put(a, "key", .{ .string = key });
    try effect.put(a, "value", .{ .string = value });
    return .{ .object = effect };
}
fn effectLog(a: Allocator, message: Text) !Value {
    var effect: std.json.ObjectMap = .empty;
    try effect.put(a, "effect", .{ .string = "log" });
    try effect.put(a, "message", .{ .string = message });
    return .{ .object = effect };
}
fn setState(a: Allocator, state: Value, key: Text, value: Value) !Value {
    var map: std.json.ObjectMap = if (state == .object) state.object else .empty;
    try map.put(a, key, value);
    return .{ .object = map };
}
fn cacheKeyHex(a: Allocator, mode: Text, state_text: Text, questions: Value) !Text {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(mode);
    const len_bytes = std.mem.toBytes(@as(u64, @intCast(state_text.len)));
    hash.update(&len_bytes);
    hash.update(state_text);
    const encoded = try std.json.Stringify.valueAlloc(a, questions, .{});
    hash.update(encoded);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return std.fmt.allocPrint(a, "{x}", .{&digest});
}
fn unavailableDone(a: Allocator, kind: Text) !Value {
    var done: std.json.ObjectMap = .empty;
    if (std.mem.eql(u8, kind, "elide")) {
        try done.put(a, "elide", .{ .bool = false });
    } else if (std.mem.eql(u8, kind, "lowrisk")) {
        try done.put(a, "allowed", .{ .bool = false });
        try done.put(a, "risk", .null);
    } else {
        try done.put(a, "kind", .{ .string = "text" });
        try done.put(a, "text", .{ .string = "Decision model unavailable or timed out. Decide without it." });
    }
    return envDone(a, .{ .object = done });
}
fn finishAnswers(a: Allocator, state: Value, answers: Value) !Value {
    const kind = sStr(state, "kind");
    if (std.mem.eql(u8, kind, "elide")) {
        const prob = numOf(field(field(answers, "needed"), "noul")) orelse return envDone(a, blk: {
            var d: std.json.ObjectMap = .empty;
            try d.put(a, "elide", .{ .bool = false });
            break :blk Value{ .object = d };
        });
        if (!std.math.isFinite(prob) or prob < 0 or prob > 1) return envDone(a, blk: {
            var d: std.json.ObjectMap = .empty;
            try d.put(a, "elide", .{ .bool = false });
            break :blk Value{ .object = d };
        });
        const drop = sFloat(state, "dropBelow");
        const elide = @as(i64, @intFromFloat(prob * 1000)) < @as(i64, @intFromFloat(std.math.clamp(drop, 0, 1) * 1000));
        if (!elide) return envDone(a, blk: {
            var d: std.json.ObjectMap = .empty;
            try d.put(a, "elide", .{ .bool = false });
            break :blk Value{ .object = d };
        });
        var next = try setState(a, state, "stage", .{ .string = "elide_count_get" });
        next = try setState(a, next, "pending_elide", .{ .bool = true });
        const sid = sStr(state, "sid");
        const key = try std.fmt.allocPrint(a, "elided:{s}", .{sid});
        return envEffect(a, try effectKvGet(a, key), next);
    }
    if (std.mem.eql(u8, kind, "lowrisk")) {
        var done: std.json.ObjectMap = .empty;
        const risk = numOf(field(field(answers, "destructive"), "noul"));
        try putBool2(a, &done, "allowed", false);
        if (risk) |r| {
            if (std.math.isFinite(r) and r >= 0 and r <= 1) {
                try done.put(a, "risk", .{ .float = r });
                try putBool2(a, &done, "allowed", r <= std.math.clamp(sFloat(state, "maxProb"), 0, 0.01));
                return envDone(a, .{ .object = done });
            }
        }
        try done.put(a, "risk", .null);
        return envDone(a, .{ .object = done });
    }
    const pub_text = try publicAnswers(a, sGet(state, "questions"), .{ .object = blk: {
        var w: std.json.ObjectMap = .empty;
        try w.put(a, "answers", answers);
        break :blk w;
    } });
    var done: std.json.ObjectMap = .empty;
    try done.put(a, "kind", .{ .string = "answers" });
    try done.put(a, "text", .{ .string = pub_text });
    return envDone(a, .{ .object = done });
}
fn putBool2(a: Allocator, map: *std.json.ObjectMap, key: Text, value: bool) !void {
    try map.put(a, key, .{ .bool = value });
}
fn refValue(a: Allocator, ref: RefS) !Value {
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "providerID", .{ .string = ref.providerID });
    try map.put(a, "id", .{ .string = ref.id });
    return .{ .object = map };
}
fn attempt(a: Allocator, state: Value, opts: OptionsG) !Value {
    const mode = sStr(state, "mode");
    if (std.mem.eql(u8, mode, "text")) {
        if (opts.oracle.textModel == null) {
            const next = try setState(a, state, "stage", .{ .string = "disable_saved" });
            return envEffect(a, try effectKvPut(a, "oracle:disabled", "1"), next);
        }
        const prompt = textPrompt(a, sStr(state, "state_text"), sGet(state, "questions")) catch return unavailableDone(a, sStr(state, "kind"));
        var effect: std.json.ObjectMap = .empty;
        try effect.put(a, "effect", .{ .string = "oracle_text" });
        try effect.put(a, "model", try refValue(a, opts.oracle.textModel.?));
        try effect.put(a, "prompt", .{ .string = prompt });
        try effect.put(a, "timeoutMs", .{ .integer = opts.oracle.timeoutMs });
        const next = try setState(a, state, "stage", .{ .string = "text_try" });
        return envEffect(a, .{ .object = effect }, next);
    }
    const picks = sGet(state, "picks");
    const idx: usize = @intCast(@max(0, sInt(state, "index")));
    if (picks == .array and idx < picks.array.items.len) {
        var effect: std.json.ObjectMap = .empty;
        try effect.put(a, "effect", .{ .string = "oracle_decision" });
        try effect.put(a, "model", picks.array.items[idx]);
        try effect.put(a, "state", .{ .string = sStr(state, "state_text") });
        try effect.put(a, "questions", sGet(state, "questions"));
        try effect.put(a, "timeoutMs", .{ .integer = opts.oracle.timeoutMs });
        const next = try setState(a, state, "stage", .{ .string = "decision_try" });
        return envEffect(a, .{ .object = effect }, next);
    }
    return degrade(a, state, opts, "no decision model left");
}
fn logThen(a: Allocator, state: Value, after: Text, msg: Text) !Value {
    var next = try setState(a, state, "after", .{ .string = after });
    next = try setState(a, next, "stage", .{ .string = "after_log" });
    return envEffect(a, try effectLog(a, msg), next);
}
fn degrade(a: Allocator, state: Value, opts: OptionsG, reason: Text) !Value {
    var next = state;
    if (opts.oracle.textModel == null) {
        next = try setState(a, next, "after", .{ .string = "disable_saved" });
        next = try setState(a, next, "stage", .{ .string = "after_log" });
        const msg = try std.fmt.allocPrint(a, "oracle disabled: {s} (no oracle.textModel configured)", .{reason});
        return envEffect(a, try effectLog(a, msg), next);
    }
    next = try setState(a, next, "mode", .{ .string = "text" });
    next = try setState(a, next, "after", .{ .string = "mode_saved" });
    next = try setState(a, next, "stage", .{ .string = "after_log" });
    const msg = try std.fmt.allocPrint(a, "oracle falling back to text mode via {s}/{s}: {s}", .{ opts.oracle.textModel.?.providerID, opts.oracle.textModel.?.id, reason });
    return envEffect(a, try effectLog(a, msg), next);
}
fn askStep(a: Allocator, env: Value) !Value {
    const input = field(env, "input");
    const state = field(env, "state");
    const result = field(env, "effect_result");
    const opts = parseOptions(a, field(input, "config"));
    if (state == .null or state != .object) {
        const kind = textOf(field(input, "kind"));
        var machine: std.json.ObjectMap = .empty;
        try machine.put(a, "kind", .{ .string = kind });
        try machine.put(a, "sid", .{ .string = textOf(field(input, "sid")) });
        try machine.put(a, "stage", .{ .string = "disabled" });
        if (std.mem.eql(u8, kind, "elide")) {
            if (!opts.governor.enabled) return envDone(a, blk: {
                var d: std.json.ObjectMap = .empty;
                try d.put(a, "elide", .{ .bool = false });
                break :blk Value{ .object = d };
            });
            const body_len = intOf(field(input, "bodyLen"));
            if (body_len < @as(i64, @intCast(opts.governor.minTokens)) *| 4) return envDone(a, blk: {
                var d: std.json.ObjectMap = .empty;
                try d.put(a, "elide", .{ .bool = false });
                break :blk Value{ .object = d };
            });
            const body = textOf(field(input, "body"));
            var limit = @min(body.len, 4096);
            while (limit < body.len and (body[limit] & 0xc0) == 0x80) limit -= 1;
            const state_text = try std.json.Stringify.valueAlloc(a, .{ .request = textOf(field(input, "intent")), .excerpt = body[0..limit] }, .{});
            var needed: std.json.ObjectMap = .empty;
            try needed.put(a, "type", .{ .string = "noul" });
            try needed.put(a, "instructions", .{ .string = "Is this output necessary for answering the request?" });
            var questions: std.json.ObjectMap = .empty;
            try questions.put(a, "needed", .{ .object = needed });
            try machine.put(a, "state_text", .{ .string = state_text });
            try machine.put(a, "questions", .{ .object = questions });
            try machine.put(a, "dropBelow", .{ .float = opts.governor.dropBelow });
            try machine.put(a, "bodyLen", .{ .integer = body_len });
        } else if (std.mem.eql(u8, kind, "lowrisk")) {
            const command = textOf(field(input, "command"));
            const allowed_cmds = [_]Text{ "pwd", "uname", "uname -s", "uname -m", "whoami", "date -u" };
            var listed = false;
            for (allowed_cmds) |c| {
                if (std.mem.eql(u8, c, command)) listed = true;
            }
            if (!listed) return envDone(a, blk: {
                var d: std.json.ObjectMap = .empty;
                try d.put(a, "allowed", .{ .bool = false });
                try d.put(a, "risk", .null);
                break :blk Value{ .object = d };
            });
            var destructive: std.json.ObjectMap = .empty;
            try destructive.put(a, "type", .{ .string = "noul" });
            try destructive.put(a, "instructions", .{ .string = "Could this command change data, exfiltrate information or have side effects?" });
            var questions: std.json.ObjectMap = .empty;
            try questions.put(a, "destructive", .{ .object = destructive });
            try machine.put(a, "state_text", .{ .string = command });
            try machine.put(a, "questions", .{ .object = questions });
            try machine.put(a, "maxProb", .{ .float = opts.permissions.maxProbability });
        } else {
            const args = std.json.parseFromSliceLeaky(Value, a, textOf(field(input, "argsText")), .{}) catch return envDone(a, blk: {
                var d: std.json.ObjectMap = .empty;
                try d.put(a, "kind", .{ .string = "text" });
                try d.put(a, "text", .{ .string = "Expected an object with evidence and questions." });
                break :blk Value{ .object = d };
            });
            switch (try parseAsk(a, args)) {
                .invalid => |msg| return envDone(a, blk: {
                    var d: std.json.ObjectMap = .empty;
                    try d.put(a, "kind", .{ .string = "text" });
                    try d.put(a, "text", .{ .string = msg });
                    break :blk Value{ .object = d };
                }),
                .ok => |ask| {
                    try machine.put(a, "state_text", .{ .string = ask.evidence });
                    try machine.put(a, "questions", ask.questions);
                },
            }
        }
        var picks: std.json.Array = .init(a);
        const addPick = struct {
            fn f(a2: Allocator, list: *std.json.Array, ref: RefS) !void {
                for (list.items) |item| {
                    if (std.mem.eql(u8, textOf(field(item, "providerID")), ref.providerID) and std.mem.eql(u8, textOf(field(item, "id")), ref.id)) return;
                }
                try list.append(try refValue(a2, ref));
            }
        };
        if (opts.decisionModel) |first| try addPick.f(a, &picks, first);
        for (opts.oracle.fallbacks) |fb| try addPick.f(a, &picks, fb);
        try machine.put(a, "picks", .{ .array = picks });
        return envEffect(a, try effectKvGet(a, "oracle:disabled"), .{ .object = machine });
    }
    const stage = sStr(state, "stage");
    const kind = sStr(state, "kind");
    if (std.mem.eql(u8, stage, "disabled")) {
        if (result == .string and std.mem.eql(u8, result.string, "1")) return unavailableDone(a, kind);
        const next = try setState(a, state, "stage", .{ .string = "mode" });
        return envEffect(a, try effectKvGet(a, "oracle:mode"), next);
    }
    if (std.mem.eql(u8, stage, "mode")) {
        const mode = if (result == .string and (std.mem.eql(u8, result.string, "text") or std.mem.eql(u8, result.string, "decision"))) result.string else if (opts.oracle.kind == .text) "text" else "decision";
        var next = try setState(a, state, "mode", .{ .string = mode });
        next = try setState(a, next, "stage", .{ .string = "index" });
        return envEffect(a, try effectKvGet(a, "oracle:index"), next);
    }
    if (std.mem.eql(u8, stage, "index")) {
        var next = try setState(a, state, "index", .{ .integer = if (result == .string) std.fmt.parseInt(i64, result.string, 10) catch 0 else 0 });
        next = try setState(a, next, "stage", .{ .string = "budget" });
        const key = try std.fmt.allocPrint(a, "calls:{s}", .{sStr(state, "sid")});
        return envEffect(a, try effectKvGet(a, key), next);
    }
    if (std.mem.eql(u8, stage, "budget")) {
        const used = if (result == .string) std.fmt.parseInt(i64, result.string, 10) catch 0 else 0;
        if (used >= opts.oracle.maxCallsPerSession) return unavailableDone(a, kind);
        var next = try setState(a, state, "used", .{ .integer = used });
        const mode = sStr(state, "mode");
        const key_hex = try cacheKeyHex(a, mode, sStr(state, "state_text"), sGet(state, "questions"));
        next = try setState(a, next, "cache_key", .{ .string = key_hex });
        next = try setState(a, next, "stage", .{ .string = "cache" });
        const ckey = try std.fmt.allocPrint(a, "cache:{s}", .{key_hex});
        return envEffect(a, try effectKvGet(a, ckey), next);
    }
    if (std.mem.eql(u8, stage, "cache")) {
        if (result == .string and result.string.len > 0) {
            const answers = std.json.parseFromSliceLeaky(Value, a, result.string, .{}) catch return unavailableDone(a, kind);
            if (answers == .object) return finishAnswers(a, state, answers);
        }
        const used = sInt(state, "used") + 1;
        var next = try setState(a, state, "used", .{ .integer = used });
        next = try setState(a, next, "stage", .{ .string = "counted" });
        const key = try std.fmt.allocPrint(a, "calls:{s}", .{sStr(state, "sid")});
        const value = try std.fmt.allocPrint(a, "{d}", .{used});
        return envEffect(a, try effectKvPut(a, key, value), next);
    }
    if (std.mem.eql(u8, stage, "counted")) return attempt(a, state, opts);
    if (std.mem.eql(u8, stage, "decision_try")) {
        if (field(result, "ok") == .bool and field(result, "ok").bool) {
            const answers = field(result, "answers");
            var next = try setState(a, state, "pending_answers", answers);
            next = try setState(a, next, "stage", .{ .string = "cache_saved" });
            const ckey = try std.fmt.allocPrint(a, "cache:{s}", .{sStr(state, "cache_key")});
            const value = try std.json.Stringify.valueAlloc(a, answers, .{});
            return envEffect(a, try effectKvPut(a, ckey, value), next);
        }
        const picks = sGet(state, "picks");
        const cur: usize = @intCast(@max(0, sInt(state, "index")));
        const failed_pick = if (picks == .array and cur < picks.array.items.len) picks.array.items[cur] else .null;
        if (field(result, "timeout") == .bool and field(result, "timeout").bool) {
            var next = try setState(a, state, "after", .{ .string = "degrade" });
            next = try setState(a, next, "reason", .{ .string = "timeout" });
            next = try setState(a, next, "stage", .{ .string = "after_log" });
            const msg = try std.fmt.allocPrint(a, "decision model {s}/{s} timed out", .{ textOf(field(failed_pick, "providerID")), textOf(field(failed_pick, "id")) });
            return envEffect(a, try effectLog(a, msg), next);
        }
        var next = try setState(a, state, "index", .{ .integer = sInt(state, "index") + 1 });
        next = try setState(a, next, "after", .{ .string = "index_saved" });
        next = try setState(a, next, "stage", .{ .string = "after_log" });
        const msg = try std.fmt.allocPrint(a, "decision model {s}/{s} failed: HTTP {d}", .{ textOf(field(failed_pick, "providerID")), textOf(field(failed_pick, "id")), intOf(field(result, "status")) });
        return envEffect(a, try effectLog(a, msg), next);
    }
    if (std.mem.eql(u8, stage, "index_saved")) return attempt(a, state, opts);
    if (std.mem.eql(u8, stage, "mode_saved")) return attempt(a, state, opts);
    if (std.mem.eql(u8, stage, "cache_saved")) return finishAnswers(a, state, sGet(state, "pending_answers"));
    if (std.mem.eql(u8, stage, "disable_saved")) return unavailableDone(a, kind);
    if (std.mem.eql(u8, stage, "text_try")) {
        if (field(result, "ok") == .bool and field(result, "ok").bool) {
            const raw = looseObject(a, textOf(field(result, "text"))) orelse return logThen(a, state, "done_unavailable", "text oracle returned unparseable output");
            const answer_text = answersFrom(a, sGet(state, "questions"), raw) catch return logThen(a, state, "done_unavailable", "text oracle returned unparseable output");
            const answers = std.json.parseFromSliceLeaky(Value, a, answer_text, .{}) catch return logThen(a, state, "done_unavailable", "text oracle returned unparseable output");
            const answers_obj = field(answers, "answers");
            if (answers_obj != .object) return logThen(a, state, "done_unavailable", "text oracle returned unparseable output");
            var next = try setState(a, state, "pending_answers", answers_obj);
            next = try setState(a, next, "stage", .{ .string = "cache_saved" });
            const text_key = try cacheKeyHex(a, "text", sStr(state, "state_text"), sGet(state, "questions"));
            next = try setState(a, next, "cache_key", .{ .string = text_key });
            const ckey = try std.fmt.allocPrint(a, "cache:{s}", .{text_key});
            return envEffect(a, try effectKvPut(a, ckey, try std.json.Stringify.valueAlloc(a, answers_obj, .{})), next);
        }
        if (field(result, "timeout") == .bool and field(result, "timeout").bool) return logThen(a, state, "done_unavailable", "text oracle timed out");
        const status = intOf(field(result, "status"));
        const msg = try std.fmt.allocPrint(a, "text oracle failed: HTTP {d}", .{status});
        if (status == 401 or status == 403 or status == 404 or status == 429) return logThen(a, state, "disable_saved", msg);
        return logThen(a, state, "done_unavailable", msg);
    }
    if (std.mem.eql(u8, stage, "after_log")) {
        const after = sStr(state, "after");
        if (std.mem.eql(u8, after, "index_saved")) {
            const next = try setState(a, state, "stage", .{ .string = "index_saved" });
            const value = try std.fmt.allocPrint(a, "{d}", .{sInt(state, "index")});
            return envEffect(a, try effectKvPut(a, "oracle:index", value), next);
        }
        if (std.mem.eql(u8, after, "mode_saved")) {
            const next = try setState(a, state, "stage", .{ .string = "mode_saved" });
            return envEffect(a, try effectKvPut(a, "oracle:mode", "text"), next);
        }
        if (std.mem.eql(u8, after, "disable_saved")) {
            const next = try setState(a, state, "stage", .{ .string = "disable_saved" });
            return envEffect(a, try effectKvPut(a, "oracle:disabled", "1"), next);
        }
        if (std.mem.eql(u8, after, "degrade")) {
            const reason = sStr(state, "reason");
            return degrade(a, state, opts, if (reason.len > 0) reason else "no decision model left");
        }
        return unavailableDone(a, kind);
    }
    if (std.mem.eql(u8, stage, "elide_count_get")) {
        const prev = if (result == .string) std.fmt.parseInt(i64, result.string, 10) catch 0 else 0;
        const next = try setState(a, state, "stage", .{ .string = "elide_count_put" });
        const key = try std.fmt.allocPrint(a, "elided:{s}", .{sStr(state, "sid")});
        const value = try std.fmt.allocPrint(a, "{d}", .{prev + sInt(state, "bodyLen")});
        return envEffect(a, try effectKvPut(a, key, value), next);
    }
    if (std.mem.eql(u8, stage, "elide_count_put")) {
        var done: std.json.ObjectMap = .empty;
        try done.put(a, "elide", .{ .bool = true });
        return envDone(a, .{ .object = done });
    }
    return unavailableDone(a, kind);
}

fn intOf(v: Value) i64 {
    return switch (v) {
        .integer => v.integer,
        .float => @intFromFloat(v.float),
        else => 0,
    };
}

fn statsStep(a: Allocator, env: Value) !Value {
    const input = field(env, "input");
    const state = field(env, "state");
    const result = field(env, "effect_result");
    const sid = textOf(field(input, "sid"));
    if (state == .null or state != .object or sStr(state, "stage").len == 0) {
        var next: std.json.ObjectMap = .empty;
        try next.put(a, "stage", .{ .string = "calls" });
        const key = try std.fmt.allocPrint(a, "calls:{s}", .{sid});
        return envEffect(a, try effectKvGet(a, key), .{ .object = next });
    }
    if (std.mem.eql(u8, sStr(state, "stage"), "calls")) {
        var next: std.json.ObjectMap = .empty;
        try next.put(a, "stage", .{ .string = "elided" });
        try next.put(a, "calls", result);
        const key = try std.fmt.allocPrint(a, "elided:{s}", .{sid});
        return envEffect(a, try effectKvGet(a, key), .{ .object = next });
    }
    var done: std.json.ObjectMap = .empty;
    const calls = if (sGet(state, "calls") == .string) std.fmt.parseInt(i64, sGet(state, "calls").string, 10) catch 0 else 0;
    const elided = if (result == .string) std.fmt.parseInt(i64, result.string, 10) catch 0 else 0;
    try done.put(a, "oracleCalls", .{ .integer = calls });
    try done.put(a, "elidedBytes", .{ .integer = elided });
    try done.put(a, "messages", .{ .integer = intOf(field(input, "messages")) });
    return envDone(a, .{ .object = done });
}

fn routeStep(a: Allocator, env: Value) !Value {
    const input = field(env, "input");
    const opts = parseOptions(a, field(input, "config"));
    const selected = field(input, "selected");
    var pick = selected;
    if (opts.router.enabled) {
        const prompt_len = intOf(field(input, "promptLen"));
        const newlines = intOf(field(input, "newlines"));
        const difficulty: i64 = if (prompt_len > 5000 or newlines > 50) 3 else if (prompt_len > 1200 or newlines > 12) 2 else if (prompt_len > 200) 1 else 0;
        for (opts.oracle.fallbacks) |_| {}
        for (opts.router.rules) |rule| {
            if (!std.mem.eql(u8, rule.base.providerID, textOf(field(selected, "providerID"))) or !std.mem.eql(u8, rule.base.id, textOf(field(selected, "id")))) continue;
            const cand = if (difficulty >= rule.heavyAbove) rule.heavy else rule.light;
            if (std.mem.eql(u8, cand.providerID, textOf(field(selected, "providerID")))) pick = try refValue(a, cand);
            break;
        }
    }
    const cap: i64 = @min(@as(i64, 262144), @max(@as(i64, 131072), @as(i64, @intCast(opts.compaction.keepRecent)) * 8192 + @as(i64, @intCast(opts.compaction.minTokens)) * 4));
    var done: std.json.ObjectMap = .empty;
    try done.put(a, "providerID", field(pick, "providerID"));
    try done.put(a, "id", field(pick, "id"));
    try done.put(a, "historyCap", .{ .integer = cap });
    try done.put(a, "titleMaxChars", .{ .integer = opts.title.maxChars });
    try done.put(a, "titleEnabled", .{ .bool = opts.title.enabled });
    return envDone(a, .{ .object = done });
}
