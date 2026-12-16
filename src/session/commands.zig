const std = @import("std");
const Db = @import("../store/database.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub fn init(db: Db) !void {
    try db.exec("CREATE TEMP TABLE command_templates(root TEXT,name TEXT, description TEXT, config TEXT,PRIMARY KEY(root,name))", &.{});
}

pub fn reload(db: Db, doc: Text, root: Text) !void {
    try db.exec("DELETE FROM command_templates WHERE root=?", &.{root});
    try db.exec(
        \\INSERT INTO command_templates SELECT ?2,key, coalesce(value->>'description',''),value
        \\FROM json_each(?1,'$.commands') WHERE type='object' AND json_type(value,'$.template')='text'
    , &.{ doc, root });
}

fn arguments(a: Allocator, input: Text) ![]const Text {
    var words: std.ArrayList(Text) = .empty;
    var rest = std.mem.trimStart(u8, input, " \r\n\t");
    while (rest.len != 0) {
        const quote = rest[0];
        var length = std.mem.indexOfAny(u8, rest, " \t\r\n\"'") orelse rest.len;
        var start: usize = 0;
        var end: usize = length;
        if (quote == '\'' or quote == '"') {
            start = 1;
            end = std.mem.indexOfScalarPos(u8, rest, 1, quote) orelse rest.len;
            length = @min(end + 1, rest.len);
        } else if (std.ascii.startsWithIgnoreCase(rest, "[image ")) {
            if (std.mem.indexOfScalar(u8, rest, ']')) |close| {
                length = close + 1;
                end = length;
            }
        }
        try words.append(a, rest[start..end]);
        rest = std.mem.trimStart(u8, rest[length..], " \r\n\t");
    }
    return words.items;
}

const Placeholder = struct { number: usize, end: usize };
fn position(template: Text, start: usize) ?Placeholder {
    if (start >= template.len or template[start] == '0') return null;
    var end = start;
    while (end < template.len and std.ascii.isDigit(template[end])) end += 1;
    if (end == start) return null;
    const n = std.fmt.parseInt(usize, template[start..end], 10) catch std.math.maxInt(usize);
    return .{ .number = n, .end = end };
}

pub fn expand(a: Allocator, template: Text, input: Text) !Text {
    const args = try arguments(a, input);
    var last: usize = 0;
    for (template, 0..) |ch, i| {
        if (ch != '$') continue;
        const field = position(template, i + 1) orelse continue;
        last = @max(last, field.number);
    }
    var output: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var substituted = false;
    while (i < template.len) {
        if (output.items.len > 131072) return error.Invalid;
        if (template[i] != '$') {
            try output.append(a, template[i]);
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, template[i..], "$ARGUMENTS")) {
            try output.appendSlice(a, input);
            i += "$ARGUMENTS".len;
        } else if (position(template, i + 1)) |field| {
            if (field.number <= args.len) {
                const index = field.number - 1;
                const word = if (field.number == last) try std.mem.join(a, " ", args[index..]) else args[index];
                try output.appendSlice(a, word);
            }
            i = field.end;
        } else {
            try output.append(a, '$');
            i += 1;
            continue;
        }
        substituted = true;
    }
    if (!substituted and input.len > 0) {
        try output.appendSlice(a, "\n\n");
        try output.appendSlice(a, input);
    }
    return std.mem.trim(u8, output.items, " \t\r\n");
}
