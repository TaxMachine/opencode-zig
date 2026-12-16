const std = @import("std");
var scratch: [16384]u8 = undefined;

// Preserve the first lines and diagnostic lines, folding adjacent repeats.
fn preview(bytes: u32, limit: u32) u32 {
    if (bytes > scratch.len) return 0;
    const max = @min(bytes, limit);
    var output: usize = 0;
    var lines = std.mem.splitScalar(u8, scratch[0..bytes], '\n');
    var previous: u64 = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (output > max / 2 and std.mem.indexOf(u8, line, "error") == null and std.mem.indexOf(u8, line, "failed") == null and std.mem.indexOf(u8, line, "warning") == null) continue;
        const hash = std.hash.Wyhash.hash(0, line);
        if (hash == previous) continue;
        previous = hash;
        if (output >= max) break;
        if (output != 0) {
            scratch[output] = '\n';
            output += 1;
        }
        var count = @min(line.len, max - output);
        while (count > 0 and !std.unicode.utf8ValidateSlice(line[0..count])) count -= 1;
        std.mem.copyForwards(u8, scratch[output..][0..count], line[0..count]);
        output += count;
    }
    return @intCast(output);
}
export fn hook(operation: u32, bytes: u32, remaining: u32, requested: u32) u32 {
    return switch (operation) {
        0xffffffff => @intFromPtr(&scratch),
        0 => @min(bytes, remaining),
        2 => @min(requested, 20),
        3 => preview(bytes, remaining),
        4 => @intFromBool(bytes > 16384),
        else => 0,
    };
}

var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

export fn alloc(len: u32) u32 {
    const buf = arena.allocator().alloc(u8, len) catch return 0;
    return @intCast(@intFromPtr(buf.ptr));
}

// Build a safe FTS5 MATCH expression: each whitespace term becomes a quoted
// phrase term, joined by AND, so user text can never inject query syntax.
fn matchQuery(a: std.mem.Allocator, terms: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, terms, " \t\r\n");
    while (tokens.next()) |raw| {
        const token = std.mem.trim(u8, raw, "\"'()*:\x00");
        if (token.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(a, " AND ");
        try out.append(a, '"');
        for (token) |c| {
            if (c == '"') try out.append(a, '"');
            try out.append(a, c);
        }
        try out.append(a, '"');
    }
    return out.items;
}

export fn invoke2(op: u32, p1: u32, l1: u32, p2: u32, l2: u32) u64 {
    _ = p2;
    _ = l2;
    const a = arena.allocator();
    const out: []const u8 = blk: {
        if (op != 10) break :blk "";
        const terms: []const u8 = if (l1 == 0) "" else @as([*]const u8, @ptrFromInt(p1))[0..l1];
        break :blk matchQuery(a, terms) catch "";
    };
    return (@as(u64, @intCast(out.len)) << 32) | @as(u64, @intCast(@intFromPtr(out.ptr)));
}
