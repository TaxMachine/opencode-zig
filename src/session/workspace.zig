const std = @import("std");
const permissions = @import("permissions.zig");
const Db = @import("../store/database.zig");
const Calls = @import("../model/calls.zig").Calls;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const hostapi = @import("../plugins-host/hostapi.zig");
const Registry = @import("../plugins-host/registry.zig");
const Tool = enum { browser, decisions_ask, ctx_execute, ctx_batch, mcp, read, write, edit, shell, git_status, git_diff, list };
const media = @import("../model/media.zig");
const Args = struct { action: std.json.Value = .null, language: Text = "shell", code: Text = "", commands: []const Text = &.{}, server: Text = "", tool: Text = "", arguments: std.json.Value = .null, path: Text = "", content: ?Text = null, oldString: ?Text = null, newString: ?Text = null, replaceAll: bool = false, command: Text = "" };
const Invocation = struct { change: ?@import("../store/turn_diff.zig").Change = null, request: ?Text = null, tool: Tool, args: Args, input: Text = "", gate: permissions.Gate = .unseen, result: ?Text = null, files: []const media.File = &.{} };
const Work = @This();
const jobs = @import("jobs.zig");
const State = enum { initial, authorizing, shell, running, settled };
state: State = .initial,
cursor: usize = 0,
root: Text = "",
sid: Text = "",
planning: bool = false,
intent: Text = "",
gov: ?hostapi.Governor = null,
reg: *Registry = undefined,
cctx: hostapi.Ctx = undefined,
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
        if (self.gov != null and !self.interrupted.load(.acquire)) return self.spawn();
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
            const tool = toolFrom(call.name.items) orelse continue;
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
                .shell => item.args.command,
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
            if (item.tool == .shell and item.gate == .unseen and self.gov != null and try permissions.unconfiguredShell(db, a, job.session, resource)) {
                if (hostapi.govLowRisk(&self.gov.?, a, job.session, resource) catch false) item.gate = .allowed;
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
        if (item.tool != .shell) return self.spawn();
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
        if (item.tool == .shell and item.result == null) return;
        if (item.result == null) item.result = self.execute(item) catch |err| std.json.Stringify.valueAlloc(self.allocator, .{ .@"error" = @errorName(err) }, .{}) catch "{\"error\":\"OutOfMemory\"}";
        if (self.gov) |*gov| {
            const result = item.result.?;
            if (item.tool != .decisions_ask and (hostapi.govElide(gov, self.allocator, self.sid, self.intent, result) catch false)) {
                self.elided += result.len;
                item.result = "Output omitted by the configured decision governor.";
            }
        }
    }
}
/// The tool a call names. The shell tool was called "bash" before it took
/// the original's name, so old sessions keep working.
fn toolFrom(name: Text) ?Tool {
    if (std.mem.eql(u8, name, "bash")) return .shell;
    return std.meta.stringToEnum(Tool, name);
}

fn execute(self: *Work, item: *Invocation) !Text {
    const a = self.allocator;
    const io = self.io;
    if (!std.fs.path.isAbsolute(self.root)) return error.InvalidWorkspace;
    const args = item.args;
    switch (item.tool) {
        .decisions_ask => return if (self.gov) |*gov| hostapi.govAsk(gov, a, self.sid, item.input) else hostapi.unavailable_text,
        .mcp => {
            const result = try @import("../mcp/mcp.zig").call(a, self.root, self.sid, args.server, args.tool, if (args.arguments == .null) try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{}) else args.arguments);
            // Media the server returned travels as a file item, like the
            // original: the desktop renders it and the request carries it.
            const parts = try mcpMedia(a, result);
            item.files = parts.files;
            return parts.text;
        },
        .git_status => return self.process(&.{ "/usr/bin/git", "--no-optional-locks", "status", "--short", "--branch" }),
        .git_diff => return self.process(&.{ "/usr/bin/git", "diff", "--no-ext-diff", "--no-textconv", "HEAD" }),
        .ctx_execute => return hostapi.ctxExec(&self.cctx, self.reg.get("context-mode"), a, self.sid, self.root, args.language, args.code),
        .ctx_batch => return hostapi.ctxBatch(&self.cctx, self.reg.get("context-mode"), a, self.sid, self.root, args.commands),
        .shell => unreachable,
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
        if (size > media.max_bytes) return error.TooLarge;
        const bytes = try a.alloc(u8, size);
        if (try file.readPositionalAll(io, bytes, 0) != size) return error.FileChanged;
        if (item.tool == .read) {
            // A file the model can see travels as media: the desktop renders it
            // and the request carries it as an image, exactly like the original.
            if (media.detect(bytes)) |mime| {
                if (!media.ingestable(mime)) return error.UnsupportedMedia;
                item.files = try mediaFiles(a, mime, args.path, bytes);
                return try std.fmt.allocPrint(a, "{s} read successfully", .{media.kind(mime)});
            }
            if (size > 1024 * 1024) return error.TooLarge;
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.BinaryFile;
            return bytes;
        }
        if (size > 1024 * 1024) return error.TooLarge;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.BinaryFile;
        before = bytes;
    }
    if (item.tool == .edit) {
        const bytes = before orelse return error.FileNotFound;
        const old = args.oldString orelse return error.InvalidEdit;
        const replacement = args.newString orelse return error.InvalidEdit;
        if (old.len == 0) return error.InvalidEdit;
        const matches = std.mem.count(u8, bytes, old);
        if (matches == 0) return error.ExpectedOneMatch;
        if (!args.replaceAll and matches != 1) return error.ExpectedOneMatch;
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

const McpMedia = struct { text: Text, files: []const media.File };

/// Split an MCP tool result into its text and the media it carries. Media
/// leaves the result text so the base64 payload never lands in the context.
fn mcpMedia(a: Allocator, result: Text) !McpMedia {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, result, .{}) catch return .{ .text = result, .files = &.{} };
    if (parsed != .object) return .{ .text = result, .files = &.{} };
    const data = parsed.object.get("data") orelse return .{ .text = result, .files = &.{} };
    if (data != .object) return .{ .text = result, .files = &.{} };
    const content = data.object.get("content") orelse return .{ .text = result, .files = &.{} };
    if (content != .array) return .{ .text = result, .files = &.{} };
    var files: std.ArrayList(media.File) = .empty;
    var texts: std.ArrayList(Text) = .empty;
    for (content.array.items) |part| {
        if (part != .object) continue;
        const kind = part.object.get("type") orelse continue;
        if (kind != .string) continue;
        if (std.mem.eql(u8, kind.string, "text")) {
            const text = part.object.get("text");
            if (text != null and text.? == .string) try texts.append(a, text.?.string);
            continue;
        }
        if (!std.mem.eql(u8, kind.string, "image") and !std.mem.eql(u8, kind.string, "audio")) continue;
        const payload = part.object.get("data");
        const mime_raw = part.object.get("mimeType");
        if (payload == null or payload.? != .string or mime_raw == null or mime_raw.? != .string) continue;
        const mime = try essence(a, mime_raw.?.string);
        if (!media.ingestable(mime)) continue;
        const uri = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ mime, payload.?.string });
        try files.append(a, .{ .mime = mime, .name = null, .uri = uri });
    }
    if (files.items.len == 0) return .{ .text = result, .files = &.{} };
    return .{ .text = try std.mem.join(a, "\n", texts.items), .files = files.items };
}

/// The bare media type: lowercased, without parameters.
fn essence(a: Allocator, raw: Text) !Text {
    const end = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    const trimmed = std.mem.trim(u8, raw[0..end], " \t");
    const out = try a.alloc(u8, trimmed.len);
    return std.ascii.lowerString(out, trimmed);
}

fn mediaFiles(a: Allocator, mime: Text, name: Text, bytes: []const u8) ![]const media.File {
    const encoder = std.base64.standard.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(bytes.len));
    _ = encoder.encode(encoded, bytes);
    const uri = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ mime, encoded });
    const file = try a.create(media.File);
    file.* = .{ .mime = mime, .name = name, .uri = uri };
    const list = try a.alloc(media.File, 1);
    list[0] = file.*;
    return list;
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
