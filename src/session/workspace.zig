const std = @import("std");
const permissions = @import("permissions.zig");
const Db = @import("../store/database.zig");
const Calls = @import("../model/calls.zig").Calls;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const governor = @import("../plugins-host/governor.zig");
const Tool = enum { browser, decisions_ask, ctx_execute, ctx_batch, mcp, read, write, edit, bash, git_status, git_diff, list };
const Args = struct { action: std.json.Value = .null, language: Text = "shell", code: Text = "", commands: []const Text = &.{}, server: Text = "", tool: Text = "", arguments: std.json.Value = .null, path: Text = "", content: ?Text = null, oldString: ?Text = null, newString: ?Text = null, command: Text = "" };
const Invocation = struct { change: ?@import("../store/turn_diff.zig").Change = null, request: ?Text = null, tool: Tool, args: Args, input: Text = "", gate: permissions.Gate = .unseen, result: ?Text = null };
const Work = @This();
const jobs = @import("jobs.zig");
const State = enum { initial, authorizing, shell, running, settled };
state: State = .initial,
cursor: usize = 0,
root: Text = "",
sid: Text = "",
planning: bool = false,
intent: Text = "",
oracle: ?governor.Oracle = null,
elided: usize = 0,
items: [8]?Invocation = @splat(null),
finished: std.atomic.Value(bool) = .init(false),
io: std.Io = undefined,
allocator: Allocator = undefined,
interrupted: *std.atomic.Value(bool) = undefined,

pub fn prepare(self: *Work, io: std.Io, db: Db, job: anytype) !bool {
    if (self.state == .settled) return true;
    if (self.state == .shell) {
        const item = &self.items[self.cursor].?;
        item.result = try jobs.take(self.allocator, item.request.?) orelse return false;
        if (self.oracle != null and !self.interrupted.load(.acquire)) return self.spawn();
        self.cursor += 1;
        return self.advance(db);
    }
    if (self.state == .running) {
        if (!self.finished.load(.acquire)) return false;
        return self.advance(db);
    }
    const a = job.arena.allocator();
    if (job.interrupted.load(.acquire)) {
        try db.exec("DELETE FROM pending WHERE internal=1 AND session=?", &.{job.session});
        return true;
    }
    if (self.state == .initial) {
        if (job.answer == null or job.calls.count == 0) return true;
        self.io = io;
        self.sid = job.session;
        self.allocator = a;
        self.interrupted = &job.interrupted;
        self.root = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{job.session});
        try @import("../store/profiles.zig").ensure(io, db, a, self.root);
        for (job.calls.items[0..job.calls.count], 0..) |call, i| {
            if (self.planning and !@import("agent.zig").planTool(call.name.items)) {
                self.items[i] = .{ .tool = .read, .args = .{}, .gate = .denied };
                continue;
            }
            const tool = std.meta.stringToEnum(Tool, call.name.items) orelse continue;
            const args = std.json.parseFromSliceLeaky(Args, a, call.arguments.items, .{ .ignore_unknown_fields = true }) catch continue;
            self.items[i] = .{ .tool = tool, .args = args, .input = try a.dupe(u8, call.arguments.items) };
        }
        self.state = .authorizing;
    }
    var allowed = false;
    for (&self.items, 0..) |*entry, i| {
        const item = if (entry.*) |*v| v else continue;
        if (item.gate == .unseen or item.gate == .waiting) {
            const call = job.calls.items[i].wire();
            const resource = switch (item.tool) {
                .browser => call.function.arguments,
                .decisions_ask => "decision oracle",
                .mcp => try std.fmt.allocPrint(a, "{s}/{s}", .{ item.args.server, item.args.tool }),
                .bash => item.args.command,
                .ctx_execute, .ctx_batch => call.function.arguments,
                .git_status, .git_diff => @tagName(item.tool),
                else => if (item.args.path.len == 0) "." else item.args.path,
            };
            const action: Text = switch (item.tool) {
                .ctx_execute, .ctx_batch => "bash",
                .write, .edit => "edit",
                .git_status, .git_diff => "git",
                else => @tagName(item.tool),
            };
            const metadata = if (item.gate == .unseen) try std.json.parseFromSliceLeaky(std.json.Value, a, call.function.arguments, .{}) else .null;
            if (item.tool == .bash and item.gate == .unseen and self.oracle != null and try permissions.unconfiguredShell(db, a, job.session, resource)) {
                if (governor.lowRisk(&self.oracle.?, a, resource) catch false) item.gate = .allowed;
            }
            try permissions.authorize(db, a, &item.gate, job.session, .{ .id = call.id, .messageID = job.id }, action, resource, metadata);
        }
        switch (item.gate) {
            .waiting => return false,
            .allowed => {
                if (item.tool == .browser) {
                    if (item.result == null) item.result = @import("../net/browser.zig").dispatch(db, a, job.session, &item.request, item.args.action) catch "{\"error\":\"Browser unavailable\"}";
                    if (item.result == null) return false;
                } else allowed = true;
            },
            .denied => item.result = "{\"error\":\"Permission denied\"}",
            .unseen => unreachable,
        }
    }
    if (!allowed) {
        self.state = .settled;
        return true;
    }
    return self.advance(db);
}
// Keep execution ordered across mixed tool groups. Only the event loop owns
// process handles; the worker yields before the next authorized shell.
fn advance(self: *Work, db: Db) !bool {
    while (self.cursor < self.items.len and !self.interrupted.load(.acquire)) : (self.cursor += 1) {
        const item = if (self.items[self.cursor]) |*value| value else continue;
        if (item.gate != .allowed or item.result != null) continue;
        if (item.tool != .bash) return self.spawn();
        item.request = jobs.launch(db, self.allocator, self.sid, item.args.command, true) catch |err| {
            item.result = try std.json.Stringify.valueAlloc(self.allocator, .{ .@"error" = @errorName(err) }, .{});
            continue;
        };
        self.state = .shell;
        return false;
    }
    self.state = .settled;
    return true;
}
fn spawn(self: *Work) !bool {
    self.finished.store(false, .release);
    const thread = try std.Thread.spawn(.{}, run, .{self});
    self.state = .running;
    thread.detach();
    return false;
}
fn run(self: *Work) void {
    defer {
        self.finished.store(true, .release);
        @import("../net/http.zig").wake();
    }
    while (self.cursor < self.items.len) : (self.cursor += 1) {
        if (self.interrupted.load(.acquire)) break;
        const entry = &self.items[self.cursor];
        const item = if (entry.*) |*v| v else continue;
        if (item.gate != .allowed or item.tool == .browser) continue;
        if (item.tool == .bash and item.result == null) return;
        if (item.result == null) item.result = self.execute(item) catch |err| std.json.Stringify.valueAlloc(self.allocator, .{ .@"error" = @errorName(err) }, .{}) catch "{\"error\":\"OutOfMemory\"}";
        if (self.oracle) |*client| {
            const result = item.result.?;
            if (item.tool != .decisions_ask and (governor.elide(self.allocator, client, self.intent, result) catch false)) {
                self.elided += result.len;
                item.result = "Output omitted by the configured decision governor.";
            }
        }
    }
}
fn execute(self: *Work, item: *Invocation) !Text {
    const a = self.allocator;
    const io = self.io;
    if (!std.fs.path.isAbsolute(self.root)) return error.InvalidWorkspace;
    const args = item.args;
    switch (item.tool) {
        .decisions_ask => return governor.askTool(a, if (self.oracle) |*client| client else null, item.input),
        .mcp => return @import("../mcp/mcp.zig").call(a, self.root, self.sid, args.server, args.tool, if (args.arguments == .null) try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{}) else args.arguments),
        .git_status => return self.process(&.{ "/usr/bin/git", "--no-optional-locks", "status", "--short", "--branch" }),
        .git_diff => return self.process(&.{ "/usr/bin/git", "diff", "--no-ext-diff", "--no-textconv", "HEAD" }),
        .ctx_execute => return self.sandbox(args.language, args.code),
        .ctx_batch => {
            if (args.commands.len > 12) return error.BatchTooLarge;
            var results: std.ArrayList(Text) = .empty;
            for (args.commands) |command| {
                if (self.interrupted.load(.acquire)) return error.Interrupted;
                try results.append(a, try self.sandbox("shell", command));
            }
            return std.mem.join(a, "\n", results.items);
        },
        .bash => unreachable,
        else => {},
    }
    var dir = try std.Io.Dir.openDirAbsolute(io, self.root, .{ .iterate = item.tool == .list });
    defer dir.close(io);
    var segments = std.mem.splitScalar(u8, args.path, '/');
    var name = segments.next() orelse return error.InvalidPath;
    while (true) {
        if (std.mem.eql(u8, name, "..") or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidPath;
        const next = segments.next();
        if (next == null and item.tool != .list) break;
        if (name.len == 0 and args.path.len != 0) return error.InvalidPath;
        if (name.len != 0 and !std.mem.eql(u8, name, ".")) {
            const child = try dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = item.tool == .list });
            dir.close(io);
            dir = child;
        }
        name = next orelse break;
    }
    if (item.tool == .list) {
        var buffer: std.ArrayList(u8) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (buffer.items.len + entry.name.len > 16000) break;
            if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
            try buffer.appendSlice(a, entry.name);
            try buffer.appendSlice(a, if (entry.kind == .directory) "/\n" else "\n");
        }
        return buffer.items;
    }
    if (name.len == 0 or std.mem.eql(u8, name, ".")) return error.InvalidPath;
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| if (err == error.FileNotFound and item.tool == .write) null else return err;
    if (stat) |info| if (info.kind != .file) return error.NotRegularFile;
    var content = args.content orelse "";
    if (item.tool == .write and args.content == null) return error.MissingContent;
    var before: ?Text = null;
    if (stat != null) {
        const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
        defer file.close(io);
        const size = (try file.stat(io)).size;
        if (size > 1024 * 1024) return error.TooLarge;
        const bytes = try a.alloc(u8, size);
        if (try file.readPositionalAll(io, bytes, 0) != size) return error.FileChanged;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.BinaryFile;
        if (item.tool == .read) return bytes;
        before = bytes;
    }
    if (item.tool == .edit) {
        const bytes = before orelse return error.FileNotFound;
        const old = args.oldString orelse return error.InvalidEdit;
        const replacement = args.newString orelse return error.InvalidEdit;
        if (old.len == 0 or std.mem.count(u8, bytes, old) != 1) return error.ExpectedOneMatch;
        content = try std.mem.replaceOwned(u8, a, bytes, old, replacement);
    }
    var tmp = try dir.createFileAtomic(io, name, .{ .replace = stat != null });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, content);
    if (stat) |info| {
        const check = try dir.statFile(io, name, .{ .follow_symlinks = false });
        if (check.inode != info.inode or check.mtime.nanoseconds != info.mtime.nanoseconds) return error.FileChanged;
        try tmp.file.setPermissions(io, info.permissions);
        try tmp.replace(io);
    } else try tmp.link(io);
    item.change = .{ .path = args.path, .before = before, .after = content };
    return "Saved";
}
fn process(self: *Work, argv: []const Text) !Text {
    const a = self.allocator;
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    const result = try std.process.run(a, self.io, .{ .argv = argv, .cwd = .{ .path = self.root }, .environ_map = &env, .stdout_limit = .limited(131072), .stderr_limit = .limited(131072), .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(30) } } });
    if (!std.unicode.utf8ValidateSlice(result.stdout) or !std.unicode.utf8ValidateSlice(result.stderr)) return error.BinaryOutput;
    return std.json.Stringify.valueAlloc(a, .{ .stdout = result.stdout, .stderr = result.stderr, .exitCode = if (result.term == .exited) @as(i32, result.term.exited) else -1 }, .{});
}

fn sandbox(self: *Work, language: Text, code: Text) !Text {
    const runner: Text = if (std.mem.eql(u8, language, "python")) "/usr/bin/python3" else if (std.mem.eql(u8, language, "shell")) "/bin/bash" else return error.UnsupportedLanguage;
    if (code.len == 0) return error.Invalid;
    return self.process(&.{
        "/usr/bin/bwrap", "--unshare-all", "--die-with-parent", "--new-session",
        "--ro-bind",      "/usr",          "/usr",              "--symlink",
        "usr/bin",        "/bin",          "--symlink",         "usr/lib64",
        "/lib64",         "--symlink",     "usr/lib",           "/lib",
        "--proc",         "/proc",         "--dev",             "/dev",
        "--tmpfs",        "/tmp",          "--ro-bind",         self.root,
        "/work",          "--chdir",       "/work",             runner,
        "-c",             code,
    });
}
