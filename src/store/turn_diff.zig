//! Compare the first preimage with the final write for each path in a turn
//! range. Later changes to the working tree cannot affect a recorded diff.
const std = @import("std");
const Db = @import("database.zig");
const Request = @import("../net/http.zig").Request;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const Change = struct { path: Text, before: ?Text, after: Text };
const Diff = struct { file: Text, patch: Text, additions: usize = 0, deletions: usize = 0, status: Text };

pub fn init(db: Db) !void {
    try db.exec(
        \\CREATE TABLE IF NOT EXISTS turn_changes(
        \\ message TEXT REFERENCES messages ON DELETE CASCADE,path TEXT,original TEXT,final TEXT,
        \\ PRIMARY KEY(message,path))
    , &.{});
}

pub fn record(db: Db, message: Text, change: Change) !void {
    try db.exec(
        \\INSERT INTO turn_changes VALUES(?1,?2,CASE WHEN ?3='1' THEN ?4 END,?5)
        \\ON CONFLICT(message,path) DO UPDATE SET final=excluded.final
    , &.{ message, change.path, if (change.before != null) "1" else "0", change.before orelse "", change.after });
}

fn snapshot(body: Text) !i32 {
    const fd = linux.memfd_create("opencode-turn", 1);
    if (fd > std.math.maxInt(i32)) return error.Snapshot;
    const handle: i32 = @intCast(fd);
    errdefer _ = linux.close(handle);
    var pos: usize = 0;
    while (pos < body.len) {
        const n = linux.write(handle, body[pos..].ptr, body.len - pos);
        if (n == 0 or n > body.len - pos) return error.Snapshot;
        pos += n;
    }
    return handle;
}
fn compare(io: std.Io, a: Allocator, change: Change, context: usize) !Diff {
    const before = try snapshot(change.before orelse "");
    defer _ = linux.close(before);
    const after = try snapshot(change.after);
    defer _ = linux.close(after);
    const pid = linux.getpid();
    const first = try std.fmt.allocPrint(a, "/proc/{d}/fd/{d}", .{ pid, before });
    const last = try std.fmt.allocPrint(a, "/proc/{d}/fd/{d}", .{ pid, after });
    const original = if (change.before == null) "/dev/null" else try std.mem.concat(a, u8, &.{ "a/", change.path });
    const final = try std.mem.concat(a, u8, &.{ "b/", change.path });
    const lines = try std.fmt.allocPrint(a, "-U{d}", .{context});
    var env = std.process.Environ.Map.init(a);
    const result = try std.process.run(a, io, .{ .argv = &.{ "/usr/bin/diff", lines, "--label", original, "--label", final, first, last }, .environ_map = &env, .stdout_limit = .limited(8 * 1024 * 1024), .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } } });
    if (result.term != .exited or result.term.exited > 1) return error.Diff;
    var diff = Diff{ .file = change.path, .patch = result.stdout, .status = if (change.before == null) "added" else "modified" };
    var it = std.mem.splitScalar(u8, result.stdout, '\n');
    _ = it.next();
    _ = it.next();
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '+') diff.additions += 1;
        if (line[0] == '-') diff.deletions += 1;
    }
    return diff;
}
fn boundary(db: Db, a: Allocator, sid: Text, id: Text) !Text {
    const row = try db.query(a, "SELECT CASE WHEN role='user' THEN rowid ELSE -1 END FROM messages WHERE session=?1 AND id=?2 UNION ALL SELECT CASE WHEN role='user' THEN 0 ELSE -1 END FROM prior WHERE session=?1 AND id=?2", &.{ sid, id });
    if (std.mem.eql(u8, row, "-1")) return error.Invalid;
    return row;
}
pub fn read(db: Db, io: std.Io, a: Allocator, sid: Text, req: Request) !Text {
    const context = if (req.param("context")) |value| std.fmt.parseInt(u31, value, 10) catch return error.Invalid else 2097152;
    const start = if (req.param("from")) |id| try boundary(db, a, sid, id) else try db.query(a, "SELECT coalesce(max(rowid),0) FROM messages WHERE session=? AND role='user'", &.{sid});
    const end = if (req.param("to")) |id| try boundary(db, a, sid, id) else start;
    if (try std.fmt.parseInt(u64, start, 10) > try std.fmt.parseInt(u64, end, 10)) return error.Invalid;
    const raw = try db.query(a,
        \\WITH touched AS (SELECT path,min(m.rowid) first,max(m.rowid) last FROM messages m JOIN turn_changes c ON c.message=m.id
        \\ WHERE m.session=?1 AND m.rowid>CAST(?2 AS INTEGER) AND m.rowid<coalesce((SELECT min(rowid) FROM messages
        \\ WHERE session=?1 AND role='user' AND rowid>CAST(?3 AS INTEGER)),9223372036854775807) GROUP BY path ORDER BY path)
        \\SELECT json_group_array(json_object('path',t.path,'before',a.original,'after',b.final)) FROM touched t
        \\ JOIN messages x ON x.rowid=t.first JOIN messages y ON y.rowid=t.last
        \\ JOIN turn_changes a ON a.message=x.id AND a.path=t.path JOIN turn_changes b ON b.message=y.id AND b.path=t.path
        \\ WHERE a.original IS NOT b.final
    , &.{ sid, start, end });
    const changes = try std.json.parseFromSliceLeaky([]Change, a, raw, .{});
    var diffs: std.ArrayList(Diff) = .empty;
    for (changes) |change| try diffs.append(a, try compare(io, a, change, context));
    return std.json.Stringify.valueAlloc(a, .{ .data = diffs.items }, .{});
}
