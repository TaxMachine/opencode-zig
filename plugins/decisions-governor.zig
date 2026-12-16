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
