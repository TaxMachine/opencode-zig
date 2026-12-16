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
        else => "",
    };
    return (@as(u64, @intCast(out.len)) << 32) | @as(u64, @intCast(@intFromPtr(out.ptr)));
}
