const std = @import("std");
const http = @import("../net/http.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Entry = struct { path: Text, type: Text };
const rawPrefix = "/api/fs/read/";

fn decode(a: Allocator, encoded: Text) !Text {
    const decoded = std.Uri.percentDecodeInPlace(try a.dupe(u8, encoded));
    if (std.mem.indexOfScalar(u8, decoded, 0) != null or !std.unicode.utf8ValidateSlice(decoded)) return error.Invalid;
    return decoded;
}
pub fn directory(a: Allocator, req: http.Request) !Text {
    const path = req.param("location%5Bdirectory%5D") orelse req.param("location[directory]") orelse req.header("x-opencode-directory") orelse @import("../store/discovery.zig").env("HOME") orelse return error.Invalid;
    const root = try decode(a, path);
    if (!std.fs.path.isAbsolute(root)) return error.Invalid;
    return root;
}
fn json(a: Allocator, data: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, data, .{});
}
pub fn read(req: http.Request) bool {
    return req.method == .get and std.mem.startsWith(u8, req.path, rawPrefix);
}

pub fn route(io: std.Io, a: Allocator, req: http.Request, tmp: Text) !Text {
    const root = try directory(a, req);
    const raw = if (read(req)) req.path[rawPrefix.len..] else req.param("path") orelse ".";
    const name = try decode(a, raw);
    const path = try std.fs.path.resolve(a, &.{ root, name });
    if (read(req)) {
        const stat = try Dir.cwd().statFile(io, path, .{});
        if (stat.kind != .file) return error.Invalid;
        return Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024));
    }
    if (req.method == .post and std.mem.eql(u8, req.path, "/api/experimental/fs/write")) {
        const parent = std.fs.path.dirname(path) orelse return error.Invalid;
        const uploads = try std.fs.path.join(a, &.{ tmp, "uploads" });
        if (std.mem.startsWith(u8, parent, uploads) and parent.len > uploads.len and parent[uploads.len] == '/') try Dir.cwd().createDirPath(io, parent);
        const original = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| if (err == error.FileNotFound) null else return err;
        if (original) |stat| if (stat.kind != .file) return error.Invalid;
        var dest = try Dir.cwd().createFileAtomic(io, path, .{ .replace = original != null });
        defer dest.deinit(io);
        try dest.file.writeStreamingAll(io, req.body);
        if (original) |stat| {
            try dest.file.setPermissions(io, stat.permissions);
            try dest.replace(io);
        } else try dest.link(io);
        return json(a, .{ .location = .{ .directory = root }, .data = .{ .path = path, .size = req.body.len } });
    }
    const find = std.mem.eql(u8, req.path, "/api/fs/find");
    if (req.method != .get or (!find and !std.mem.eql(u8, req.path, "/api/fs/list"))) return error.NotFound;
    const term = try decode(a, req.param("query") orelse "");
    const kind = req.param("type");
    const limit = if (req.param("limit")) |n| @min(try std.fmt.parseInt(usize, n, 10), 10000) else if (find) @as(usize, 100) else 10000;
    var dir = try Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer dir.close(io);
    var entries: std.ArrayList(Entry) = .empty;
    var it = try dir.walkSelectively(a);
    defer {
        while (it.stack.items.len > 0) it.leave(io);
        it.deinit();
    }
    var scanned: usize = 0;
    while (entries.items.len < limit and scanned < 50000) : (scanned += 1) {
        const item = try it.next(io) orelse break;
        if (!std.unicode.utf8ValidateSlice(item.path)) continue;
        const folder = item.kind == .directory;
        if (find and folder and !std.mem.eql(u8, item.basename, ".git") and !std.mem.eql(u8, item.basename, "node_modules") and it.stack.items.len < 64) it.enter(io, item) catch continue;
        const tag: Text = if (folder) "directory" else "file";
        if (kind) |filter| if (!std.mem.eql(u8, filter, tag)) continue;
        if (term.len > 0 and std.ascii.indexOfIgnoreCase(item.path, term) == null) continue;
        try entries.append(a, .{ .path = try std.fs.path.join(a, &.{ path, item.path }), .type = tag });
    }
    return json(a, .{ .location = .{ .directory = root }, .data = entries.items });
}
