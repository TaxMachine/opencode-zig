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
    const a = arena.allocator();
    const s1: []const u8 = if (l1 == 0) "" else @as([*]const u8, @ptrFromInt(p1))[0..l1];
    _ = p2;
    _ = l2;
    const out: []const u8 = switch (op) {
        10 => blk: {
            break :blk matchQuery(a, s1) catch "";
        },
        40 => blk: {
            const env = std.json.parseFromSliceLeaky(GValue, a, s1, .{}) catch break :blk "";
            const outv = execStep(a, env) catch break :blk "";
            break :blk std.json.Stringify.valueAlloc(a, outv, .{}) catch "";
        },
        41 => blk: {
            const env = std.json.parseFromSliceLeaky(GValue, a, s1, .{}) catch break :blk "";
            const outv = searchStep(a, env) catch break :blk "";
            break :blk std.json.Stringify.valueAlloc(a, outv, .{}) catch "";
        },
        42 => blk: {
            const env = std.json.parseFromSliceLeaky(GValue, a, s1, .{}) catch break :blk "";
            const outv = miscStep(a, env) catch break :blk "";
            break :blk std.json.Stringify.valueAlloc(a, outv, .{}) catch "";
        },
        43 => blk: {
            const env = std.json.parseFromSliceLeaky(GValue, a, s1, .{}) catch break :blk "";
            const outv = condenseStep(a, env) catch break :blk "";
            break :blk std.json.Stringify.valueAlloc(a, outv, .{}) catch "";
        },
        else => "",
    };
    return (@as(u64, @intCast(out.len)) << 32) | @as(u64, @intCast(@intFromPtr(out.ptr)));
}

const GValue = std.json.Value;
fn gfield(obj: GValue, name: []const u8) GValue {
    return if (obj == .object) obj.object.get(name) orelse .null else .null;
}
fn gtext(v: GValue) []const u8 {
    return if (v == .string) v.string else "";
}
fn gint(v: GValue) i64 {
    return switch (v) {
        .integer => |x| x,
        .float => |x| @intFromFloat(x),
        else => 0,
    };
}
fn doneEnv(a: std.mem.Allocator, done: GValue) !GValue {
    var env: std.json.ObjectMap = .empty;
    try env.put(a, "done", done);
    return .{ .object = env };
}
fn effectEnv(a: std.mem.Allocator, effect: GValue, state: GValue) !GValue {
    var env: std.json.ObjectMap = .empty;
    try env.put(a, "effect", effect);
    try env.put(a, "state", state);
    return .{ .object = env };
}
fn doneErr(a: std.mem.Allocator, name: []const u8) !GValue {
    var done: std.json.ObjectMap = .empty;
    try done.put(a, "error", .{ .string = name });
    return doneEnv(a, .{ .object = done });
}
fn doneText(a: std.mem.Allocator, text: []const u8) !GValue {
    var done: std.json.ObjectMap = .empty;
    try done.put(a, "text", .{ .string = text });
    return doneEnv(a, .{ .object = done });
}
fn sandboxArgv(a: std.mem.Allocator, root: []const u8, runner: []const u8, code: []const u8) !GValue {
    var list: std.json.Array = .init(a);
    const parts = [_][]const u8{ "/usr/bin/bwrap", "--unshare-all", "--die-with-parent", "--new-session", "--ro-bind", "/usr", "/usr", "--symlink", "usr/bin", "/bin", "--symlink", "usr/lib64", "/lib64", "--symlink", "usr/lib", "/lib", "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--ro-bind", root, "/work", "--chdir", "/work", runner, "-c", code };
    for (parts) |p| try list.append(.{ .string = p });
    return .{ .array = list };
}
fn execEffect(a: std.mem.Allocator, argv: GValue, cwd: []const u8) !GValue {
    var effect: std.json.ObjectMap = .empty;
    try effect.put(a, "effect", .{ .string = "exec" });
    try effect.put(a, "argv", argv);
    try effect.put(a, "cwd", .{ .string = cwd });
    return .{ .object = effect };
}
fn execStep(a: std.mem.Allocator, env: GValue) !GValue {
    const input = gfield(env, "input");
    const state = gfield(env, "state");
    const result = gfield(env, "effect_result");
    const root = gtext(gfield(input, "cwd"));
    if (state == .null or state != .object) {
        const is_batch = std.mem.eql(u8, gtext(gfield(input, "kind")), "batch");
        const first_code: []const u8 = if (is_batch) blk: {
            const cmds = gfield(input, "commands");
            if (cmds != .array or cmds.array.items.len == 0 or cmds.array.items.len > 12) return doneErr(a, "Invalid");
            break :blk gtext(cmds.array.items[0]);
        } else blk: {
            const language = gtext(gfield(input, "language"));
            if (!std.mem.eql(u8, language, "python") and !std.mem.eql(u8, language, "shell")) return doneErr(a, "UnsupportedLanguage");
            const code = gtext(gfield(input, "code"));
            if (code.len == 0) return doneErr(a, "Invalid");
            break :blk code;
        };
        const runner: []const u8 = if (!is_batch and std.mem.eql(u8, gtext(gfield(input, "language")), "python")) "/usr/bin/python3" else "/bin/bash";
        var next: std.json.ObjectMap = .empty;
        try next.put(a, "stage", .{ .string = "exec_try" });
        try next.put(a, "batch", .{ .bool = is_batch });
        try next.put(a, "index", .{ .integer = 0 });
        const outputs: std.json.Array = .init(a);
        try next.put(a, "outputs", .{ .array = outputs });
        return effectEnv(a, try execEffect(a, try sandboxArgv(a, root, runner, first_code), root), .{ .object = next });
    }
    if (gfield(result, "error") == .string) return doneErr(a, gfield(result, "error").string);
    var outputs: std.json.Array = .init(a);
    if (gfield(state, "outputs") == .array) outputs = gfield(state, "outputs").array;
    try outputs.append(result);
    const is_batch = gfield(state, "batch") == .bool and gfield(state, "batch").bool;
    if (!is_batch) {
        return doneText(a, try std.json.Stringify.valueAlloc(a, result, .{}));
    }
    const cmds = gfield(input, "commands");
    const idx: usize = @intCast(@max(0, gint(gfield(state, "index")) + 1));
    if (cmds == .array and idx < cmds.array.items.len) {
        var next: std.json.ObjectMap = .empty;
        try next.put(a, "stage", .{ .string = "exec_try" });
        try next.put(a, "batch", .{ .bool = true });
        try next.put(a, "index", .{ .integer = @intCast(idx) });
        try next.put(a, "outputs", .{ .array = outputs });
        return effectEnv(a, try execEffect(a, try sandboxArgv(a, root, "/bin/bash", gtext(cmds.array.items[idx])), root), .{ .object = next });
    }
    var joined: std.ArrayList(u8) = .empty;
    for (outputs.items, 0..) |item, i| {
        if (i > 0) try joined.appendSlice(a, "\n");
        try joined.appendSlice(a, try std.json.Stringify.valueAlloc(a, item, .{}));
    }
    return doneText(a, joined.items);
}
fn searchStep(a: std.mem.Allocator, env: GValue) !GValue {
    const input = gfield(env, "input");
    const state = gfield(env, "state");
    const result = gfield(env, "effect_result");
    var queries: std.ArrayList([]const u8) = .empty;
    var single = false;
    if (gfield(input, "query") == .string) {
        single = true;
        try queries.append(a, gfield(input, "query").string);
    } else if (gfield(input, "queries") == .array) {
        for (gfield(input, "queries").array.items) |q| {
            if (q == .string) try queries.append(a, q.string);
        }
    }
    if (queries.items.len == 0 or queries.items.len > 20) return doneErr(a, "Invalid");
    const limit: i64 = @min(20, if (gfield(input, "limit") == .null) 5 else gint(gfield(input, "limit")));
    if (state == .null or state != .object) {
        const match = try matchQuery(a, queries.items[0]);
        if (match.len == 0) return doneErr(a, "Invalid");
        var next: std.json.ObjectMap = .empty;
        try next.put(a, "stage", .{ .string = "search_try" });
        try next.put(a, "index", .{ .integer = 0 });
        try next.put(a, "single", .{ .bool = single });
        try next.put(a, "limit", .{ .integer = limit });
        const results: std.json.Array = .init(a);
        try next.put(a, "results", .{ .array = results });
        var effect: std.json.ObjectMap = .empty;
        try effect.put(a, "effect", .{ .string = "index_search" });
        try effect.put(a, "session", gfield(input, "sid"));
        try effect.put(a, "query", .{ .string = match });
        try effect.put(a, "limit", .{ .integer = limit });
        return effectEnv(a, .{ .object = effect }, .{ .object = next });
    }
    var results: std.json.Array = .init(a);
    if (gfield(state, "results") == .array) results = gfield(state, "results").array;
    try results.append(result);
    const idx: usize = @intCast(@max(0, gint(gfield(state, "index")) + 1));
    const is_single = gfield(state, "single") == .bool and gfield(state, "single").bool;
    if (!is_single and idx < queries.items.len) {
        const match = try matchQuery(a, queries.items[idx]);
        if (match.len == 0) return doneErr(a, "Invalid");
        var next: std.json.ObjectMap = .empty;
        try next.put(a, "stage", .{ .string = "search_try" });
        try next.put(a, "index", .{ .integer = @intCast(idx) });
        try next.put(a, "single", .{ .bool = false });
        try next.put(a, "limit", gfield(state, "limit"));
        try next.put(a, "results", .{ .array = results });
        var effect: std.json.ObjectMap = .empty;
        try effect.put(a, "effect", .{ .string = "index_search" });
        try effect.put(a, "session", gfield(input, "sid"));
        try effect.put(a, "query", .{ .string = match });
        try effect.put(a, "limit", gfield(state, "limit"));
        return effectEnv(a, .{ .object = effect }, .{ .object = next });
    }
    if (is_single) return doneText(a, try std.json.Stringify.valueAlloc(a, results.items[0], .{}));
    return doneText(a, try std.json.Stringify.valueAlloc(a, GValue{ .array = results }, .{}));
}
fn miscStep(a: std.mem.Allocator, env: GValue) !GValue {
    const input = gfield(env, "input");
    const state = gfield(env, "state");
    const result = gfield(env, "effect_result");
    const mode = gtext(gfield(input, "mode"));
    if (state == .null or state != .object) {
        var effect: std.json.ObjectMap = .empty;
        const kind: []const u8 = if (std.mem.eql(u8, mode, "doctor")) "index_doctor" else if (std.mem.eql(u8, mode, "resume")) "index_sources" else "index_stats";
        try effect.put(a, "effect", .{ .string = kind });
        try effect.put(a, "session", gfield(input, "sid"));
        var next: std.json.ObjectMap = .empty;
        try next.put(a, "stage", .{ .string = "misc_try" });
        return effectEnv(a, .{ .object = effect }, .{ .object = next });
    }
    if (std.mem.eql(u8, mode, "resume")) {
        var done: std.json.ObjectMap = .empty;
        try done.put(a, "goal", gfield(input, "goal"));
        try done.put(a, "recent", gfield(input, "recent"));
        try done.put(a, "sources", result);
        return doneText(a, try std.json.Stringify.valueAlloc(a, GValue{ .object = done }, .{}));
    }
    return doneText(a, try std.json.Stringify.valueAlloc(a, result, .{}));
}
fn condenseStep(a: std.mem.Allocator, env: GValue) !GValue {
    const input = gfield(env, "input");
    const state = gfield(env, "state");
    if (state == .null or state != .object) {
        const body = gtext(gfield(input, "body"));
        const body_len = gint(gfield(input, "bodyLen"));
        if (body_len <= 16384) return doneText(a, body);
        var effect: std.json.ObjectMap = .empty;
        try effect.put(a, "effect", .{ .string = "index_put" });
        try effect.put(a, "session", gfield(input, "sid"));
        try effect.put(a, "source", gfield(input, "source"));
        try effect.put(a, "text", .{ .string = body });
        var next: std.json.ObjectMap = .empty;
        try next.put(a, "stage", .{ .string = "indexed" });
        return effectEnv(a, .{ .object = effect }, .{ .object = next });
    }
    const body = gtext(gfield(input, "body"));
    const body_len = gint(gfield(input, "bodyLen"));
    const n = @min(body.len, 16384);
    @memcpy(scratch[0..n], body[0..n]);
    const written = preview(@intCast(n), 4096);
    const preview_text = try a.dupe(u8, scratch[0..written]);
    const value = try std.json.Stringify.valueAlloc(a, .{ .source = gtext(gfield(input, "source")), .bytes = body_len, .preview = preview_text, .retrieval = "Use ctx_search to retrieve indexed excerpts." }, .{});
    return doneText(a, value);
}
