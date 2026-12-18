const std = @import("std");
const discovery = @import("../store/discovery.zig");
const files = @import("files.zig");
const Request = @import("../net/http.zig").Request;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
pub const Skill = struct { id: Text, name: Text, path: Text, description: Text = "", content: Text, autoinvoke: bool = true };
pub const prefix = "/api/experimental/skill/";

fn manifest(id: Text, path: Text, body: Text) Skill {
    var result = Skill{ .id = id, .name = id, .path = path, .content = body };
    var lines = std.mem.splitScalar(u8, body, '\n');
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, lines.first(), "\r"), "---")) return result;
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), "---")) {
            result.content = lines.rest();
            break;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \r\t\"'");
        if (std.mem.eql(u8, key, "name")) result.name = value;
        if (std.mem.eql(u8, key, "description")) result.description = value;
        if (std.mem.eql(u8, key, "autoinvoke")) result.autoinvoke = !std.mem.eql(u8, value, "false");
    }
    return result;
}

pub fn collect(io: std.Io, a: Allocator, root: Text) ![]const Skill {
    const home = discovery.env("HOME") orelse return error.Invalid;
    const directories = [_]Text{
        try std.fs.path.join(a, &.{ root, ".opencode/skills" }),
        try std.fs.path.join(a, &.{ root, ".agents/skills" }),
        try std.fs.path.join(a, &.{ root, ".claude/skills" }),
        try discovery.path(a, "XDG_CONFIG_HOME", ".config", "opencode/skills"),
        try std.fs.path.join(a, &.{ home, ".agents/skills" }),
        try std.fs.path.join(a, &.{ home, ".claude/skills" }),
    };
    var list: std.ArrayList(Skill) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var remaining: usize = 8 * 1024 * 1024;
    for (directories) |base| {
        var dir = Dir.openDirAbsolute(io, base, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |item| {
            if (list.items.len >= 1024 or remaining == 0) return list.items;
            if (!std.unicode.utf8ValidateSlice(item.name)) continue;
            const single = item.kind == .file and std.mem.endsWith(u8, item.name, ".md");
            if (!single and item.kind != .directory) continue;
            const id = if (single) item.name[0 .. item.name.len - 3] else item.name;
            if (id.len == 0 or seen.contains(id)) continue;
            const path = if (single) try std.fs.path.join(a, &.{ base, item.name }) else try std.fs.path.join(a, &.{ base, id, "SKILL.md" });
            const stat = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch continue;
            if (stat.kind != .file or stat.size > @min(remaining, 524288)) continue;
            const body = Dir.cwd().readFileAlloc(io, path, a, .limited(remaining)) catch continue;
            if (!std.unicode.utf8ValidateSlice(body)) continue;
            const key = try a.dupe(u8, id);
            try seen.put(a, key, {});
            try list.append(a, manifest(key, path, body));
            remaining -= body.len;
        }
    }
    return list.items;
}

pub fn route(io: std.Io, a: Allocator, req: Request) !Text {
    const root = try files.directory(a, req);
    const skills = try collect(io, a, root);
    if (std.mem.eql(u8, req.path, "/api/skill")) return std.json.Stringify.valueAlloc(a, .{ .location = .{ .directory = root }, .data = skills }, .{});
    const tail = std.Uri.percentDecodeInPlace(try a.dupe(u8, req.path[prefix.len..]));
    var segments = std.mem.splitScalar(u8, tail, '/');
    const id = segments.next() orelse return error.Invalid;
    if (!std.mem.eql(u8, segments.next() orelse return error.Invalid, "file")) return error.Invalid;
    const skill = for (skills) |entry| {
        if (std.mem.eql(u8, entry.id, id)) break entry;
    } else return error.NotFound;
    const base = std.fs.path.dirname(skill.path) orelse return error.NotFound;
    var dir = try Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    defer dir.close(io);
    while (segments.next()) |name| {
        if (name.len == 0 or std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, ".") or std.mem.indexOfScalar(u8, name, 0) != null) return error.Invalid;
        if (segments.rest().len == 0) {
            const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
            if (stat.kind != .file or stat.size > 16 * 1024 * 1024) return error.Invalid;
            const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
            defer file.close(io);
            const data = try a.alloc(u8, stat.size);
            return data[0..try file.readPositionalAll(io, data, 0)];
        }
        const child = try dir.openDir(io, name, .{ .follow_symlinks = false });
        dir.close(io);
        dir = child;
    }
    return error.NotFound;
}

pub fn lookup(io: std.Io, a: Allocator, root: Text, id: Text) !Text {
    if (!std.fs.path.isAbsolute(root)) return error.Invalid;
    for (try collect(io, a, root)) |skill| {
        if (std.mem.eql(u8, skill.id, id)) return std.fmt.allocPrint(a, "Skill: {s}\nBase directory: {s}\n{s}", .{ skill.name, std.fs.path.dirname(skill.path) orelse root, skill.content });
    }
    return error.NotFound;
}
