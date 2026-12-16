const std = @import("std");
const http = @import("../net/http.zig");
const Db = @import("../store/database.zig");
const c = @cImport({
    @cUndef("_FORTIFY_SOURCE");
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("sys/wait.h");
    @cInclude("signal.h");
    @cInclude("fcntl.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
});
const Text = []const u8;
const Allocator = std.mem.Allocator;
pub const prefix = "/api/experimental/job";
const Info = struct {
    id: Text,
    sessionID: Text,
    shellID: Text,
    kind: Text = "shell",
    command: Text,
    status: Text = "running",
    time: struct { started: i64, completed: ?i64 = null },
};
const Run = struct {
    info: Info,
    mode: enum { shell, foreground, detaching, background } = .shell,
    dir: Text,
    shell_path: Text,
    pid: c_int,
    fd: c_int,
    err_fd: ?c_int = null,
    errors: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    arena: std.heap.ArenaAllocator,
    state: enum { running, cancelled, timeout, reaped } = .running,
    code: i32 = 0,
    truncated: bool = false,

    fn stop(self: *Run) void {
        if (self.state != .running) return;
        _ = c.kill(-self.pid, c.SIGKILL);
        self.state = .cancelled;
    }
    fn drain(self: *Run) void {
        self.drainPipe(self.fd, &self.output);
        if (self.err_fd) |fd| self.drainPipe(fd, &self.errors);
    }
    fn drainPipe(self: *Run, fd: c_int, dest: *std.ArrayList(u8)) void {
        var buf: [16384]u8 = undefined;
        for (0..32) |_| {
            const count = c.read(fd, &buf, buf.len);
            if (count <= 0) break;
            const n = @min(@as(usize, @intCast(count)), 262144 - self.output.items.len - self.errors.items.len);
            if (n < count) self.truncated = true;
            dest.appendSlice(self.arena.allocator(), buf[0..n]) catch {
                self.truncated = true;
            };
        }
    }
    fn emit(self: *Run, a: Allocator, started: bool) !void {
        if (self.mode == .foreground) return; // tool shells surface as tool parts, not shell notes
        const info = self.info;
        const status: Text = if (started) "running" else if (self.state == .cancelled) "killed" else if (self.state == .timeout) "timeout" else "exited";
        const shell = .{ .id = info.shellID, .command = info.command, .status = status, .cwd = self.dir, .shell = self.shell_path, .file = "", .time = info.time, .metadata = .{ .sessionID = info.sessionID }, .exit = self.code };
        const output = .{ .output = self.output.items, .size = self.output.items.len, .cursor = self.output.items.len, .truncated = self.truncated };
        const event = .{ .type = if (started) @as(Text, "session.shell.started") else "session.shell.ended", .data = .{ .sessionID = info.sessionID, .shell = shell, .output = output } };
        http.broadcast(try std.json.Stringify.valueAlloc(a, event, .{}));
        http.broadcast(try std.json.Stringify.valueAlloc(a, .{ .type = "experimental.job.updated", .data = .{ .info = info } }, .{}));
    }
};
var runs: [8]?Run = @splat(null);
fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}
fn now() i64 {
    return c.time(null) * 1000;
}
pub fn start(db: Db, a: Allocator, sid: Text, body: Text) !Text {
    const input = std.json.parseFromSliceLeaky(struct { command: Text }, a, body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
    _ = try launch(db, a, sid, input.command, false);
    return "";
}

pub fn launch(db: Db, a: Allocator, sid: Text, command_text: Text, foreground: bool) !Text {
    if (command_text.len == 0 or command_text.len > 65536 or std.mem.indexOfScalar(u8, command_text, 0) != null) return error.Invalid;
    const vacant = for (&runs) |*slot| {
        if (slot.* == null) break slot;
    } else return error.Conflict;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    errdefer arena.deinit();
    const owned = arena.allocator();
    const dir = try owned.dupeZ(u8, try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid}));
    const id = try db.query(owned, "SELECT 'sh_'||lower(hex(randomblob(16)))", &.{});
    const command = try owned.dupeZ(u8, command_text);
    const session = try owned.dupe(u8, sid);
    const handle = try a.dupe(u8, id);
    var pipes: [2]c_int = undefined;
    if (c.pipe2(&pipes, c.O_CLOEXEC) != 0) return error.Pipe;
    defer _ = c.close(pipes[1]);
    errdefer _ = c.close(pipes[0]);
    if (c.fcntl(pipes[0], c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.Pipe;
    // The shell API combines output, but model tool results distinguish stderr.
    var errors: [2]c_int = undefined;
    if (foreground and c.pipe2(&errors, c.O_CLOEXEC) != 0) return error.Pipe;
    defer if (foreground) {
        _ = c.close(errors[1]);
    };
    errdefer if (foreground) {
        _ = c.close(errors[0]);
    };
    if (foreground and c.fcntl(errors[0], c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.Pipe;
    const defaults = [_]?[*:0]const u8{ "PATH=/usr/local/bin:/usr/bin:/bin", "LANG=C.UTF-8", null };
    const env = if (environments.get(sid)) |saved| saved.entries else &defaults;
    const configured = try db.query(a, "SELECT coalesce((SELECT path FROM configured_shell LIMIT 1),'/bin/bash')", &.{});
    const name = std.fs.path.basename(configured);
    const incompatible = eq(name, "fish") or eq(name, "nu");
    const shell_path = try owned.dupeZ(u8, if (foreground and incompatible) "/bin/bash" else configured);
    const bash = eq(std.fs.path.basename(shell_path), "bash");
    const pid = c.fork();
    if (pid < 0) return error.Spawn;
    if (pid == 0) {
        if (c.setpgid(0, 0) != 0 or c.chdir(dir.ptr) != 0) c._exit(126);
        if (c.dup2(pipes[1], 1) < 0 or c.dup2(if (foreground) errors[1] else pipes[1], 2) < 0) c._exit(126);
        _ = c.close(0);
        _ = c.open("/dev/null", c.O_RDONLY);
        _ = c.close_range(3, 0xffffffff, 0);
        const argv = [_]?[*:0]const u8{ shell_path.ptr, "-c", command.ptr, null };
        const bash_argv = [_]?[*:0]const u8{ shell_path.ptr, "--noprofile", "--norc", "-c", command.ptr, null };
        const args = if (bash) bash_argv[0..].ptr else argv[0..].ptr;
        _ = c.execve(shell_path.ptr, @ptrCast(args), @ptrCast(env.ptr));
        c._exit(127);
    }
    _ = c.setpgid(pid, pid);
    vacant.* = .{ .info = .{ .id = id, .sessionID = session, .shellID = id, .command = command, .time = .{ .started = now() } }, .pid = pid, .dir = dir, .shell_path = shell_path, .fd = pipes[0], .arena = arena };
    if (foreground) {
        vacant.*.?.mode = .foreground;
        vacant.*.?.err_fd = errors[0];
        for (&pending_bg) |*p| if (p.*) |x| if (eq(x, sid)) {
            vacant.*.?.mode = .detaching;
            p.* = null;
        };
    }
    vacant.*.?.emit(a, true) catch {};
    return handle;
}
pub fn interrupt(sid: Text) bool {
    var found = false;
    for (&runs) |*slot| if (slot.*) |*job| {
        if (eq(job.info.sessionID, sid)) {
            job.stop();
            found = true;
        }
    };
    return found;
}
pub fn route(a: Allocator, req: http.Request) !Text {
    if (req.method == .get and eq(req.path, prefix)) {
        var list: std.ArrayList(Info) = .empty;
        for (&runs) |*slot| if (slot.*) |*job| {
            if (req.param("sessionID")) |id| if (!eq(job.info.sessionID, id)) continue;
            try list.append(a, job.info);
        };
        return std.json.Stringify.valueAlloc(a, .{ .data = list.items }, .{});
    }
    var parts = std.mem.splitScalar(u8, std.mem.trimStart(u8, req.path[prefix.len..], "/"), '/');
    const id = parts.next() orelse return error.Invalid;
    if (req.method != .post or !eq(parts.rest(), "cancel")) return error.NotFound;
    for (&runs) |*slot| if (slot.*) |*job| {
        if (eq(id, job.info.id)) {
            job.stop();
            return "";
        }
    };
    return error.NotFound;
}
var pending_bg: [8]?Text = @splat(null);
var pending_bg_next: usize = 0;
pub fn background(db: Db, sid: Text) void {
    for (&runs) |*slot| {
        const job = if (slot.*) |*entry| entry else continue;
        if (job.mode == .foreground and job.state == .running and eq(job.info.sessionID, sid)) job.mode = .detaching;
    }
    // Requested before the shell launched: detach as soon as it starts.
    // Only during an active execution (a claim exists); a stray call with
    // no run under way must not affect the next launch.
    var buf: [64]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&buf);
    const active = db.query(scratch.allocator(), "SELECT EXISTS(SELECT 1 FROM claims WHERE session=?)", &.{sid}) catch return;
    if (std.mem.eql(u8, active, "0")) return;
    for (pending_bg) |p| if (p) |x| if (eq(x, sid)) return;
    pending_bg[pending_bg_next % pending_bg.len] = std.heap.page_allocator.dupe(u8, sid) catch return;
    pending_bg_next += 1;
}

// The foreground caller owns only the ID. A detached process keeps its own
// command and buffers after the provider step's arena is released.
pub fn take(a: Allocator, id: Text) !?Text {
    for (&runs) |*slot| {
        const job = if (slot.*) |*entry| entry else continue;
        if (!eq(job.info.id, id)) continue;
        if (job.mode == .detaching) {
            job.mode = .background;
            job.emit(a, true) catch {};
            return try std.json.Stringify.valueAlloc(a, .{ .status = "background", .jobID = id }, .{});
        }
        if (job.state != .reaped) return null;
        defer {
            job.arena.deinit();
            slot.* = null;
        }
        return try std.json.Stringify.valueAlloc(a, .{ .stdout = job.output.items, .stderr = job.errors.items, .exitCode = job.code, .truncated = job.truncated }, .{});
    }
    return error.NotFound;
}

pub fn tick(db: Db, comptime notify: anytype) void {
    for (&runs) |*slot| {
        const job = if (slot.*) |*item| item else continue;
        // Keep the handle alive until the workspace has acknowledged the handoff.
        if (job.state == .reaped or job.mode == .detaching) continue;
        job.drain();
        var status: c_int = 0;
        if (c.waitpid(job.pid, &status, c.WNOHANG) <= 0) {
            if (job.state == .running and now() - job.info.time.started > 120000) {
                job.stop();
                job.state = .timeout;
            }
            continue;
        }
        job.drain();
        _ = c.close(job.fd);
        if (job.err_fd) |fd| _ = c.close(fd);
        const info = &job.info;
        info.time.completed = now();
        job.code = if (status & 127 == 0) (status >> 8) & 255 else 128 + (status & 127);
        info.status = if (job.state == .cancelled) "cancelled" else if (job.code != 0) "error" else "completed";
        const a = job.arena.allocator();
        if (!std.unicode.utf8ValidateSlice(job.output.items)) {
            job.output.clearRetainingCapacity();
            job.truncated = true;
        }
        if (!std.unicode.utf8ValidateSlice(job.errors.items)) {
            job.errors.clearRetainingCapacity();
            job.truncated = true;
        }
        if (job.mode == .background) job.output.appendSlice(a, job.errors.items) catch {
            job.truncated = true;
        };
        job.emit(a, false) catch {};
        if (job.mode == .foreground) {
            job.state = .reaped;
            continue;
        }
        if (job.mode == .background) {
            if (job.state != .cancelled) notify(a, info.sessionID, info.id, info.status, job.output.items) catch |err| std.log.err("background report: {t}", .{err});
        } else db.exec("INSERT INTO messages(id,session,role,body) VALUES('msg_shell_'||?,?,'assistant',?)", &.{ info.id, info.sessionID, job.output.items }) catch {};
        job.arena.deinit();
        slot.* = null;
    }
}

pub fn busy(sid: Text) bool {
    for (&runs) |*slot| if (slot.*) |*job| {
        if (job.mode != .background and eq(job.info.sessionID, sid)) return true;
    };
    return false;
}

fn shellInfo(a: Allocator, job: *Run) !std.json.ObjectMap {
    var info: std.json.ObjectMap = .empty;
    const status: Text = switch (job.state) {
        .running => "running",
        .cancelled => "killed",
        .timeout => "timeout",
        .reaped => "exited",
    };
    try info.put(a, "id", .{ .string = job.info.shellID });
    try info.put(a, "status", .{ .string = status });
    try info.put(a, "command", .{ .string = job.info.command });
    try info.put(a, "cwd", .{ .string = job.dir });
    try info.put(a, "shell", .{ .string = job.shell_path });
    try info.put(a, "file", .{ .string = "" });
    try info.put(a, "pid", .{ .integer = @as(i64, job.pid) });
    if (job.state != .running) try info.put(a, "exit", .{ .integer = job.code });
    var metadata: std.json.ObjectMap = .empty;
    try metadata.put(a, "sessionID", .{ .string = job.info.sessionID });
    try info.put(a, "metadata", .{ .object = metadata });
    var time: std.json.ObjectMap = .empty;
    try time.put(a, "started", .{ .integer = job.info.time.started });
    if (job.info.time.completed) |done| try time.put(a, "completed", .{ .integer = done });
    try info.put(a, "time", .{ .object = time });
    return info;
}

fn findRun(id: Text) ?*Run {
    for (&runs) |*slot| if (slot.*) |*job| {
        if (eq(job.info.shellID, id)) return job;
    };
    return null;
}

pub fn running(a: Allocator) !Text {
    var items: std.json.Array = .init(a);
    for (&runs) |*slot| if (slot.*) |*job| {
        if (job.state == .running) try items.append(.{ .object = try shellInfo(a, job) });
    };
    var wrapped: std.json.ObjectMap = .empty;
    try wrapped.put(a, "data", .{ .array = items });
    const value: std.json.Value = .{ .object = wrapped };
    return std.json.Stringify.valueAlloc(a, value, .{});
}

pub fn get(a: Allocator, id: Text) !Text {
    const job = findRun(id) orelse return error.NotFound;
    var wrapped: std.json.ObjectMap = .empty;
    try wrapped.put(a, "data", .{ .object = try shellInfo(a, job) });
    const value: std.json.Value = .{ .object = wrapped };
    return std.json.Stringify.valueAlloc(a, value, .{});
}

pub fn page(a: Allocator, id: Text, cursor: usize, limit: usize) !Text {
    const job = findRun(id) orelse return error.NotFound;
    const combined = try std.mem.concat(a, u8, &.{ job.output.items, job.errors.items });
    const offset = @min(cursor, combined.len);
    var end = @min(combined.len, offset +| limit);
    while (end > offset and end < combined.len and (combined[end] & 0xc0) == 0x80) end -= 1;
    var data: std.json.ObjectMap = .empty;
    try data.put(a, "output", .{ .string = combined[offset..end] });
    try data.put(a, "cursor", .{ .integer = @intCast(end) });
    try data.put(a, "size", .{ .integer = @intCast(combined.len) });
    try data.put(a, "truncated", .{ .bool = job.truncated });
    var wrapped: std.json.ObjectMap = .empty;
    try wrapped.put(a, "data", .{ .object = data });
    const value: std.json.Value = .{ .object = wrapped };
    return std.json.Stringify.valueAlloc(a, value, .{});
}

pub fn remove(id: Text) !Text {
    const job = findRun(id) orelse return error.NotFound;
    job.stop();
    return "";
}

// Session overrides live only in memory. The parent constructs envp before
// fork; running children keep their own snapshot across replacement.
const Environment = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const ?[*:0]const u8,
};
var environments: std.StringHashMapUnmanaged(Environment) = .empty;
const heap = std.heap.page_allocator;

pub fn clearEnvironment(sid: Text) void {
    if (environments.fetchRemove(sid)) |old| old.value.arena.deinit();
}

pub fn setEnvironment(sid: Text, body: Text) !Text {
    var arena = std.heap.ArenaAllocator.init(heap);
    errdefer arena.deinit();
    const a = arena.allocator();
    const input = std.json.parseFromSliceLeaky(struct { variables: std.json.Value }, a, body, .{ .allocate = .alloc_always }) catch return error.Invalid;
    if (input.variables != .object) return error.Invalid;
    var entries: std.ArrayList(?[*:0]const u8) = .empty;
    var fields = input.variables.object.iterator();
    while (fields.next()) |entry| {
        const name = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null) return error.Invalid;
        if (value != .string or std.mem.indexOfScalar(u8, value.string, 0) != null) return error.Invalid;
        const pair = try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ name, value.string }, 0);
        try entries.append(a, pair.ptr);
    }
    try entries.append(a, null);
    const key = try a.dupe(u8, sid);
    try environments.ensureUnusedCapacity(heap, 1);
    clearEnvironment(sid);
    environments.putAssumeCapacity(key, .{ .arena = arena, .entries = entries.items });
    return "";
}
