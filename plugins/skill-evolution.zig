//! Hermes-style self-evolving skills: the guest owns the rules (skill
//! authoring validation, the advisory linter, provenance, curator
//! lifecycle transitions, creation nudges); the host wrapper in
//! hostapi.zig gathers skill files and provenance, applies the write the
//! guest returns, and records state. See plugins/README.md.
const std = @import("std");
const plugin = @import("plugin.zig");
const V = plugin.Value;
const f = plugin.json.field;
const txt = plugin.json.text;
const int = plugin.json.int;
const enc = plugin.json.encode;

const day_ms: i64 = 24 * 60 * 60 * 1000;
const stale_after: i64 = 30 * day_ms;
const archive_after: i64 = 90 * day_ms;
const oversized_body: usize = 24000; // Hermes oversized-body lint threshold
const max_skill: usize = 131072;
const max_ref: usize = 524288;
const nudge_steps: i64 = 5; // tool-using executions between creation nudges

fn hook(a: u32, b: u32, c: u32, d: u32) u32 {
    _ = .{ b, c, d };
    if (a == 0xffffffff) return plugin.scratchOffset();
    return 0;
}

fn isNameChar(ch: u8, first: bool) bool {
    if (std.ascii.isLower(ch) or std.ascii.isDigit(ch)) return true;
    return !first and (ch == '-' or ch == '_');
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name, 0..) |ch, i| if (!isNameChar(ch, i == 0)) return false;
    return true;
}

fn validFilePath(path: []const u8) bool {
    const dir = std.mem.indexOfScalar(u8, path, '/') orelse return false;
    const head = path[0..dir];
    if (!std.mem.eql(u8, head, "references") and !std.mem.eql(u8, head, "templates") and !std.mem.eql(u8, head, "scripts")) return false;
    const base = path[dir + 1 ..];
    if (base.len == 0 or base.len > 128) return false;
    for (base) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-' or ch == '_' or ch == '.')) return false;
    }
    return !std.mem.startsWith(u8, base, ".") and std.mem.indexOf(u8, base, "..") == null;
}

fn bodyOf(content: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, content, "---\n") and !std.mem.startsWith(u8, content, "---\r\n")) return content;
    var lines = std.mem.splitScalar(u8, content, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), "---")) return lines.rest();
    }
    return content;
}

fn incidentCount(body: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '#' and i + 1 < body.len and std.ascii.isDigit(body[i + 1])) count += 1;
        if (i + 10 <= body.len and std.ascii.isDigit(body[i]) and body[i + 4] == '-' and body[i + 7] == '-' and
            std.ascii.isDigit(body[i + 1]) and std.ascii.isDigit(body[i + 2]) and std.ascii.isDigit(body[i + 3]) and
            std.ascii.isDigit(body[i + 5]) and std.ascii.isDigit(body[i + 6]) and std.ascii.isDigit(body[i + 8]) and std.ascii.isDigit(body[i + 9]))
        {
            count += 1;
            i += 9;
        }
    }
    return count;
}

fn lint(a: std.mem.Allocator, content: []const u8, refs: usize) !V {
    var warns: std.json.Array = .init(a);
    const body = bodyOf(content);
    if (body.len > oversized_body) {
        var w: std.json.ObjectMap = .empty;
        try w.put(a, "rule", .{ .string = "oversized-body" });
        try w.put(a, "message", .{ .string = try std.fmt.allocPrint(a, "SKILL.md body is {d} chars (over ~{d}); skill_view loads the whole file into context. Move detail to references/ files.", .{ body.len, oversized_body }) });
        try warns.append(.{ .object = w });
    }
    if (incidentCount(body) >= 3) {
        var w: std.json.ObjectMap = .empty;
        try w.put(a, "rule", .{ .string = "incident-log-shape" });
        try w.put(a, "message", .{ .string = "Body reads like an incident log (issue/PR numbers or dates). Capture the generalizable rule plus why, stated once; drop the story." });
        try warns.append(.{ .object = w });
    }
    if (refs > 60) {
        var w: std.json.ObjectMap = .empty;
        try w.put(a, "rule", .{ .string = "references-sprawl" });
        try w.put(a, "message", .{ .string = try std.fmt.allocPrint(a, "{d} reference files; consolidate into fewer topic files extended in place.", .{refs}) });
        try warns.append(.{ .object = w });
    }
    return .{ .array = warns };
}

fn done(a: std.mem.Allocator, body_text: []const u8, warnings: V) !V {
    var out: std.json.ObjectMap = .empty;
    try out.put(a, "text", .{ .string = body_text });
    try out.put(a, "warnings", warnings);
    return .{ .object = out };
}

fn fail(a: std.mem.Allocator, message: []const u8) !V {
    var out: std.json.ObjectMap = .empty;
    try out.put(a, "error", .{ .string = message });
    try out.put(a, "text", .{ .string = message });
    return .{ .object = out };
}

fn withWrite(a: std.mem.Allocator, base: V, write_kind: []const u8, content: ?[]const u8, file_path: ?[]const u8, file_content: ?[]const u8, prov: ?V) !V {
    var out = base.object;
    var w: std.json.ObjectMap = .empty;
    try w.put(a, "kind", .{ .string = write_kind });
    if (content) |c| try w.put(a, "content", .{ .string = c });
    if (file_path) |p| try w.put(a, "file_path", .{ .string = p });
    if (file_content) |c| try w.put(a, "file_content", .{ .string = c });
    try out.put(a, "write", .{ .object = w });
    if (prov) |p| try out.put(a, "provenance", p);
    return .{ .object = out };
}

fn bumpProv(a: std.mem.Allocator, old: V, now: i64, patch: bool, view: bool) !V {
    var out: std.json.ObjectMap = .empty;
    const created = int(f(old, "created"));
    const origin = txt(f(old, "created_by"));
    try out.put(a, "created_by", .{ .string = if (origin.len == 0) "agent" else origin });
    try out.put(a, "created", .{ .integer = if (created == 0) now else created });
    try out.put(a, "last_used", .{ .integer = now });
    try out.put(a, "views", .{ .integer = int(f(old, "views")) + @as(i64, @intFromBool(view)) });
    try out.put(a, "patches", .{ .integer = int(f(old, "patches")) + @as(i64, @intFromBool(patch)) });
    try out.put(a, "locked", .{ .bool = f(old, "locked") == .bool and f(old, "locked").bool });
    try out.put(a, "state", .{ .string = "active" });
    return .{ .object = out };
}

fn frontmatter(a: std.mem.Allocator, name: []const u8, description: []const u8, content: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, content, "---\n") or std.mem.startsWith(u8, content, "---\r\n")) return content;
    return std.fmt.allocPrint(a, "---\nname: {s}\ndescription: {s}\nmetadata:\n  created_by: agent\n---\n{s}", .{ name, description, content });
}

fn manage(a: std.mem.Allocator, input: V) !V {
    const action = txt(f(input, "action"));
    const name = txt(f(input, "name"));
    const now = int(f(input, "now"));
    const existing = f(input, "existing");
    const has_existing = existing != .null;
    const old_content = txt(f(existing, "content"));
    const prov = if (has_existing) f(existing, "provenance") else V{ .object = .empty };
    const locked = f(prov, "locked") == .bool and f(prov, "locked").bool;
    var refs: usize = 0;
    if (f(existing, "files") == .array) refs = f(existing, "files").array.items.len;

    if (!validName(name)) return fail(a, "Invalid skill name: use 1-64 chars of lowercase letters, digits, '-' or '_' (starting with a letter or digit).");
    if (std.mem.eql(u8, action, "create")) {
        if (has_existing) return fail(a, try std.fmt.allocPrint(a, "Skill {s} already exists. Patch it instead of creating a duplicate.", .{name}));
        const description = txt(f(input, "description"));
        const content = txt(f(input, "content"));
        if (description.len == 0) return fail(a, "create requires a description (one line, shown in the skill index).");
        if (content.len == 0) return fail(a, "create requires content: the full SKILL.md.");
        const full = try frontmatter(a, name, description, content);
        if (full.len > max_skill) return fail(a, "Skill content is too large (limit 128 KiB). Move detail into references/ files.");
        var p: std.json.ObjectMap = .empty;
        try p.put(a, "created_by", .{ .string = "agent" });
        try p.put(a, "created", .{ .integer = now });
        try p.put(a, "last_used", .{ .integer = now });
        try p.put(a, "views", .{ .integer = 0 });
        try p.put(a, "patches", .{ .integer = 0 });
        try p.put(a, "locked", .{ .bool = false });
        try p.put(a, "state", .{ .string = "active" });
        const base = try done(a, try std.fmt.allocPrint(a, "Created skill {s}.", .{name}), try lint(a, full, 0));
        return withWrite(a, base, "replace", full, null, null, .{ .object = p });
    }
    if (!has_existing) return fail(a, try std.fmt.allocPrint(a, "Skill {s} not found. Use skills_list to see available skills.", .{name}));
    if (std.mem.eql(u8, action, "lock") or std.mem.eql(u8, action, "unlock")) {
        var p: std.json.ObjectMap = if (prov == .object) prov.object else .empty;
        try p.put(a, "locked", .{ .bool = std.mem.eql(u8, action, "lock") });
        const base = try done(a, try std.fmt.allocPrint(a, "{s} {s}.", .{ if (std.mem.eql(u8, action, "lock")) "Locked" else "Unlocked", name }), .{ .array = .init(a) });
        return withWrite(a, base, "none", null, null, null, .{ .object = p });
    }
    if (locked) return fail(a, try std.fmt.allocPrint(a, "Skill {s} is locked; skill_manage refuses to change it.", .{name}));

    if (std.mem.eql(u8, action, "delete")) {
        var out: std.json.ObjectMap = .empty;
        try out.put(a, "text", .{ .string = try std.fmt.allocPrint(a, "Deleted skill {s}.", .{name}) });
        try out.put(a, "delete_provenance", .{ .bool = true });
        return withWrite(a, .{ .object = out }, "delete", null, null, null, null);
    }
    if (std.mem.eql(u8, action, "patch") or std.mem.eql(u8, action, "edit")) {
        const content = txt(f(input, "content"));
        const new_string = txt(f(input, "new_string"));
        if (content.len > 0 and new_string.len > 0) return fail(a, "Give either content (full rewrite) or old_string/new_string (targeted patch), not both.");
        var full: []const u8 = undefined;
        if (content.len > 0) {
            const existing_description = txt(f(existing, "description"));
            full = try frontmatter(a, name, if (existing_description.len > 0) existing_description else name, content);
        } else {
            const old_string = txt(f(input, "old_string"));
            if (old_string.len == 0 or new_string.len == 0) return fail(a, "patch requires old_string and new_string (or content for a full rewrite).");
            const at = std.mem.indexOf(u8, old_content, old_string) orelse return fail(a, "old_string not found in SKILL.md. View the skill and copy the exact text.");
            if (std.mem.indexOf(u8, old_content[at + old_string.len ..], old_string) != null) return fail(a, "old_string occurs more than once. Include more context to make it unique.");
            full = try std.mem.concat(a, u8, &.{ old_content[0..at], new_string, old_content[at + old_string.len ..] });
        }
        if (full.len > max_skill) return fail(a, "Skill content is too large (limit 128 KiB). Move detail into references/ files.");
        const base = try done(a, try std.fmt.allocPrint(a, "Updated skill {s}.", .{name}), try lint(a, full, refs));
        return withWrite(a, base, "replace", full, null, null, try bumpProv(a, prov, now, true, false));
    }
    if (std.mem.eql(u8, action, "write_file")) {
        const file_path = txt(f(input, "file_path"));
        const file_content = txt(f(input, "file_content"));
        if (!validFilePath(file_path)) return fail(a, "file_path must be references/, templates/ or scripts/ plus a plain filename (lowercase, digits, '-', '_', '.').");
        if (file_content.len == 0 or file_content.len > max_ref) return fail(a, "file_content must be non-empty and at most 512 KiB.");
        const base = try done(a, try std.fmt.allocPrint(a, "Wrote {s} in skill {s}.", .{ file_path, name }), try lint(a, old_content, refs + 1));
        return withWrite(a, base, "write_file", null, file_path, file_content, try bumpProv(a, prov, now, true, false));
    }
    if (std.mem.eql(u8, action, "remove_file")) {
        const file_path = txt(f(input, "file_path"));
        if (!validFilePath(file_path)) return fail(a, "file_path must be references/, templates/ or scripts/ plus a plain filename.");
        var found = false;
        if (f(existing, "files") == .array) {
            for (f(existing, "files").array.items) |entry| if (std.mem.eql(u8, txt(f(entry, "path")), file_path)) {
                found = true;
            };
        }
        if (!found) return fail(a, try std.fmt.allocPrint(a, "No such file {s} in skill {s}.", .{ file_path, name }));
        const base = try done(a, try std.fmt.allocPrint(a, "Removed {s} from skill {s}.", .{ file_path, name }), .{ .array = .init(a) });
        return withWrite(a, base, "remove_file", null, file_path, null, try bumpProv(a, prov, now, true, false));
    }
    return fail(a, "Unknown action. Use create, patch, edit, delete, write_file, remove_file, lock or unlock.");
}

fn listSkills(a: std.mem.Allocator, input: V) !V {
    var out_list: std.ArrayList(u8) = .empty;
    const skills = f(input, "skills");
    var count: usize = 0;
    if (skills == .array) {
        for (skills.array.items) |skill| {
            const state = txt(f(skill, "state"));
            if (std.mem.eql(u8, state, "archived")) continue;
            count += 1;
            const description = txt(f(skill, "description"));
            const locked = f(skill, "locked") == .bool and f(skill, "locked").bool;
            const managed = f(skill, "managed") == .bool and f(skill, "managed").bool;
            const label: []const u8 = blk: {
                if (locked) break :blk "locked";
                if (!managed) break :blk "external";
                if (std.mem.eql(u8, state, "stale")) break :blk "stale";
                break :blk "agent";
            };
            try out_list.appendSlice(a, try std.fmt.allocPrint(a, "- {s} [{s}]", .{ txt(f(skill, "name")), label }));
            if (description.len > 0) try out_list.appendSlice(a, try std.fmt.allocPrint(a, " — {s}", .{description}));
            try out_list.append(a, '\n');
        }
    }
    const heading = try std.fmt.allocPrint(a, "{d} skill(s). Load one with skill_view; search before creating a duplicate.", .{count});
    const rendered = if (count == 0) heading else try std.mem.concat(a, u8, &.{ heading, "\n", out_list.items });
    return done(a, rendered, .{ .array = .init(a) });
}

fn curate(a: std.mem.Allocator, input: V) !V {
    const now = int(f(input, "now"));
    var transitions: std.json.Array = .init(a);
    const skills = f(input, "skills");
    if (skills == .array) {
        for (skills.array.items) |skill| {
            const managed = f(skill, "managed") == .bool and f(skill, "managed").bool;
            const agent_created = std.mem.eql(u8, txt(f(skill, "created_by")), "agent");
            if (!managed or !agent_created) continue;
            if (f(skill, "locked") == .bool and f(skill, "locked").bool) continue;
            const created = int(f(skill, "created"));
            const last_used = int(f(skill, "last_used"));
            const base = @max(created, last_used);
            if (base == 0) continue;
            const age = now - base;
            const to: ?[]const u8 = if (age >= archive_after) "archived" else if (age >= stale_after) "stale" else "active";
            const current = txt(f(skill, "state"));
            if (to == null or std.mem.eql(u8, to.?, current)) continue;
            var t: std.json.ObjectMap = .empty;
            try t.put(a, "name", .{ .string = txt(f(skill, "name")) });
            try t.put(a, "to", .{ .string = to.? });
            try transitions.append(.{ .object = t });
        }
    }
    var out: std.json.ObjectMap = .empty;
    try out.put(a, "transitions", .{ .array = transitions });
    try out.put(a, "text", .{ .string = "" });
    return .{ .object = out };
}

fn nudge(a: std.mem.Allocator, input: V) !V {
    const steps = int(f(input, "steps_since"));
    var out: std.json.ObjectMap = .empty;
    try out.put(a, "due", .{ .bool = steps >= nudge_steps });
    try out.put(a, "text", .{ .string = "Skill-writing check: if you worked out a non-trivial multi-step workflow, hit errors or dead ends and found the working path, or the user corrected your approach, save it for future reuse with skill_manage (create a new skill, or patch an existing one with a targeted fix). Capture lessons, not logs: generalizable rules with the why, the commands that work, and how to verify — no incident narration, PR/issue numbers or dates. Skip this if the work was one-off." });
    return .{ .object = out };
}

fn text(op: u32, s1: []const u8, s2: []const u8) []const u8 {
    _ = s2;
    const a = plugin.allocator();
    const env = plugin.json.parse(a, s1) orelse return "";
    const input = f(env, "input");
    const result: V = switch (op) {
        40 => manage(a, input) catch |err| blk: {
            var out: std.json.ObjectMap = .empty;
            out.put(a, "error", .{ .string = @errorName(err) }) catch break :blk .{ .object = .empty };
            out.put(a, "text", .{ .string = "Skill operation failed." }) catch break :blk .{ .object = .empty };
            break :blk V{ .object = out };
        },
        41 => listSkills(a, input) catch .null,
        42 => curate(a, input) catch .null,
        44 => nudge(a, input) catch .null,
        else => .null,
    };
    var wrapped: std.json.ObjectMap = .empty;
    wrapped.put(a, "done", result) catch return "";
    return enc(a, .{ .object = wrapped });
}

comptime {
    _ = plugin.Base(hook, text);
}
