const std = @import("std");
const Db = @import("../store/database.zig");
const http = @import("../net/http.zig");
const files = @import("files.zig");
const Text = []const u8;
const Repo = struct {
    root: Text,
    io: std.Io,
    a: std.mem.Allocator,

    fn git(self: Repo, args: []const Text) !Text {
        var env = std.process.Environ.Map.init(self.a);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("GIT_TERMINAL_PROMPT", "0");
        const argv = try std.mem.concat(self.a, Text, &.{ &.{ "/usr/bin/git", "--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false" }, args });
        const result = try std.process.run(self.a, self.io, .{
            .argv = argv,
            .cwd = .{ .path = self.root },
            .environ_map = &env,
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(65536),
            .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(8) } },
        });
        if (result.term != .exited or result.term.exited != 0) return error.GitFailure;
        if (!std.unicode.utf8ValidateSlice(result.stdout)) return error.Invalid;
        return std.mem.trimEnd(u8, result.stdout, "\r\n");
    }

    fn respond(self: Repo, data: anytype) !Text {
        return std.json.Stringify.valueAlloc(self.a, .{ .location = .{ .directory = self.root }, .data = data }, .{});
    }

    fn diff(self: Repo, patch: bool) !Text {
        const Entry = struct { file: Text, additions: u32, deletions: u32, status: Text, patch: Text };
        var entries: std.ArrayList(Entry) = .empty;
        const raw = try self.git(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--numstat", "-z", "HEAD" });
        var lines = std.mem.tokenizeScalar(u8, raw, 0);
        while (lines.next()) |line| {
            var cols = std.mem.splitScalar(u8, line, '\t');
            const additions = std.fmt.parseInt(u32, cols.next() orelse continue, 10) catch 0;
            const deletions = std.fmt.parseInt(u32, cols.next() orelse continue, 10) catch 0;
            const file = cols.rest();
            const delta = if (patch) try self.git(&.{ "--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "HEAD", "--", file }) else "";
            const status: Text = if (std.mem.indexOf(u8, delta, "\nnew file mode ") != null) "added" else if (std.mem.indexOf(u8, delta, "\ndeleted file mode ") != null) "deleted" else "modified";
            try entries.append(self.a, .{ .file = file, .additions = additions, .deletions = deletions, .status = status, .patch = delta });
        }
        return self.respond(entries.items);
    }
};

pub fn handle(io: std.Io, a: std.mem.Allocator, db: Db, req: http.Request) !Text {
    var repo = Repo{ .root = try files.directory(a, req), .io = io, .a = a };
    if (std.mem.eql(u8, req.path, "/api/worktree")) {
        const Input = struct { projectID: Text, directory: ?Text = null, from: ?Text = null, name: ?Text = null, branch: ?Text = null, force: bool = false };
        const input = if (req.method == .get) Input{ .projectID = req.param("projectID") orelse "global" } else std.json.parseFromSliceLeaky(Input, a, req.body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
        repo.root = input.from orelse db.query(a, "SELECT directory FROM sessions JOIN origins ON session=id WHERE project=? ORDER BY length(directory) LIMIT 1", &.{input.projectID}) catch repo.root;
        if (req.method == .get) {
            var trees: std.ArrayList(struct { directory: Text }) = .empty;
            const output = repo.git(&.{ "worktree", "list", "--porcelain", "-z" }) catch return "[]";
            var lines = std.mem.tokenizeScalar(u8, output, 0);
            while (lines.next()) |line| if (std.mem.startsWith(u8, line, "worktree ")) {
                try trees.append(a, .{ .directory = line[9..] });
            };
            return std.json.Stringify.valueAlloc(a, trees.items, .{});
        }
        if (req.method == .delete) {
            const dir = input.directory orelse return error.Invalid;
            if (!std.fs.path.isAbsolute(dir)) return error.Invalid;
            _ = try repo.git(if (input.force) &.{ "worktree", "remove", "--force", "--", dir } else &.{ "worktree", "remove", "--", dir });
            return "";
        }
        if (req.method != .post) return error.Invalid;
        const name = input.name orelse try db.query(a, "SELECT 'work-'||lower(hex(randomblob(6)))", &.{});
        if (name.len == 0 or name[0] == '.' or std.mem.indexOfAny(u8, name, "/\x00") != null) return error.Invalid;
        const parent = input.directory orelse try @import("../store/discovery.zig").path(a, "XDG_DATA_HOME", ".local/share", "opencode/worktrees");
        if (!std.fs.path.isAbsolute(parent)) return error.Invalid;
        const target = try std.fs.path.join(a, &.{ parent, name });
        if (input.branch) |branch| {
            if (branch.len == 0 or branch[0] == '-') return error.Invalid;
            _ = try repo.git(&.{ "worktree", "add", "--", target, branch });
        } else _ = try repo.git(&.{ "worktree", "add", "-b", name, "--", target, "HEAD" });
        return std.json.Stringify.valueAlloc(a, .{ .directory = target }, .{});
    }
    if (req.method == .post and std.mem.eql(u8, req.path, "/api/vcs/init")) {
        _ = try repo.git(&.{"init"});
        return "";
    }
    if (req.method != .get) return error.NotFound;
    if (std.mem.eql(u8, req.path, "/api/vcs")) {
        const branch = repo.git(&.{ "branch", "--show-current" }) catch return repo.respond(.{ .branch = struct {}{} });
        const default = repo.git(&.{ "symbolic-ref", "--short", "refs/remotes/origin/HEAD" }) catch "";
        return repo.respond(.{ .provider = "git", .branch = .{ .current = branch, .default = if (std.mem.startsWith(u8, default, "origin/")) default[7..] else default } });
    }
    if (std.mem.eql(u8, req.path, "/api/vcs/branch")) {
        const output = try repo.git(&.{ "branch", "--format=%(refname:short)" });
        var branches: std.ArrayList(Text) = .empty;
        var lines = std.mem.tokenizeScalar(u8, output, '\n');
        const search = std.Uri.percentDecodeInPlace(try a.dupe(u8, req.param("search") orelse ""));
        while (lines.next()) |line| {
            if (std.ascii.indexOfIgnoreCase(line, search) != null) try branches.append(a, line);
            if (branches.items.len == 50) break;
        }
        return repo.respond(branches.items);
    }
    if (std.mem.eql(u8, req.path, "/api/vcs/status")) return repo.diff(false);
    if (std.mem.eql(u8, req.path, "/api/vcs/diff")) return repo.diff(true);
    return error.NotFound;
}
