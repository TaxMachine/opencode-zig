const std = @import("std");
const variant_mod = @import("model/variants.zig");
const http = @import("net/http.zig");
const Database = @import("store/database.zig");
const Registry = @import("plugins-host/registry.zig");
const provider = @import("model/provider.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const agent = @import("session/agent.zig");
const agentCall = @import("model/calls.zig");
const Job = provider.Job;
var db: Database = undefined;
var registry: Registry = .{};
var auth: Text = undefined;
const Catalog = @import("model/catalog.zig");
const accounts = @import("store/credentials.zig");
var modelArena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
var models: Catalog = undefined;
fn loadModels(offline: bool) !void {
    var next = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    errdefer next.deinit();
    const allocator = next.allocator();
    const catalog = try Catalog.load(runtimeIo, allocator, try accounts.keys(db, allocator), offline);
    const ref = try json(allocator, catalog.default);
    modelArena.deinit();
    modelArena = next;
    models = catalog;
    defaultRef = ref;
    accounts.changed = false;
    if (offline) {
        http.broadcast("{\"type\":\"integration.updated\"}");
        http.broadcast("{\"type\":\"model.updated\"}");
    }
}
var defaultRef: Text = undefined;
/// The model a session's prompt is assembled for: the catalog entry the
/// selected model names, so the family prompt matches the original's rules.
fn modelPromptInfo(a: Allocator, sid: Text) agent.ModelInfo {
    const ref = selection(a, sid) catch return .{ .id = "" };
    for (models.models) |model| {
        if (!eq(model.providerID, ref.providerID) or !eq(model.id, ref.id)) continue;
        return .{ .id = model.id, .name = model.name, .family = model.family };
    }
    return .{ .id = ref.id, .name = ref.id };
}

fn selection(a: Allocator, sid: Text) !Catalog.Ref {
    const saved = try db.query(a, "SELECT coalesce((SELECT ref FROM selections WHERE session=?),?)", &.{ sid, defaultRef });
    return parse(Catalog.Ref, a, saved);
}
const files = @import("session/files.zig");
var uploadDir: Text = undefined;
var runtimeIo: std.Io = undefined;
var workers = [_]?*Job{null} ** 4;

fn env(key: [*:0]const u8, fallback: Text) Text {
    return std.mem.span(std.c.getenv(key) orelse return fallback);
}
fn eq(left: Text, right: Text) bool {
    return std.mem.eql(u8, left, right);
}
fn json(a: Allocator, value: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, value, .{});
}
fn parse(comptime T: type, a: Allocator, body: Text) !T {
    return std.json.parseFromSliceLeaky(T, a, if (body.len == 0) "{}" else body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
}
extern fn time(?*i64) i64;
extern fn mallopt(c_int, c_int) c_int;
extern fn malloc_trim(usize) c_int;
var id_last_timestamp: std.atomic.Value(u64) = .init(0);
var id_counter: std.atomic.Value(u64) = .init(0);

// The original's identifier scheme (schema/identifier): a 48-bit
// timestamp-plus-counter prefix (complemented for ses_, which sorts
// descending) followed by random base62 characters. The gateway only
// serves free models to structured session ids, so mint them the same way.
fn ascendingId(a: Allocator, comptime prefix: Text, descending: bool) !Text {
    const timestamp: u64 = @intCast(time(null) * 1000);
    if (id_last_timestamp.load(.acquire) != timestamp) {
        id_last_timestamp.store(timestamp, .release);
        id_counter.store(0, .release);
    }
    const counter = id_counter.fetchAdd(1, .acq_rel) + 1;
    const current = timestamp * 0x1000 + counter;
    const value = if (descending) ~current else current;
    var time_hex: [12]u8 = undefined;
    for (0..6) |i| {
        const shift: u6 = @intCast(40 - 8 * i);
        const byte: u8 = @intCast((value >> shift) & 0xff);
        const hex = "0123456789abcdef";
        time_hex[i * 2] = hex[byte >> 4];
        time_hex[i * 2 + 1] = hex[byte & 0xf];
    }
    const chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    var random_bytes: [14]u8 = undefined;
    runtimeIo.random(&random_bytes);
    var tail: [14]u8 = undefined;
    for (random_bytes, 0..) |byte, i| tail[i] = chars[byte % 62];
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ prefix, &time_hex, &tail });
}

fn identifier(a: Allocator, comptime prefix: Text, provided: ?Text) !Text {
    if (provided) |id| {
        if (!std.mem.startsWith(u8, id, prefix) or id.len > 128 or id.len <= prefix.len) return error.Invalid;
        for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return error.Invalid;
        return id;
    }
    return ascendingId(a, prefix, std.mem.eql(u8, prefix, "ses_"));
}

fn databasePath(a: Allocator, managed: bool) ![:0]const u8 {
    if (std.c.getenv("ZIG_DB")) |path| return std.mem.span(path);
    if (!managed) return "opencode-zig.db";
    // A service outlives the directory it was started from.
    const path = try @import("store/discovery.zig").path(a, "XDG_STATE_HOME", ".local/state", "opencode/sessions.db");
    try std.Io.Dir.cwd().createDirPath(runtimeIo, std.fs.path.dirname(path).?);
    const legacy = try @import("store/discovery.zig").path(a, "XDG_STATE_HOME", ".local/state", "opencode-zig/sessions.db");
    const exists = blk: {
        _ = std.Io.Dir.cwd().statFile(runtimeIo, path, .{}) catch break :blk false;
        break :blk true;
    };
    if (!exists) std.Io.Dir.cwd().rename(legacy, std.Io.Dir.cwd(), path, runtimeIo) catch {};
    return a.dupeZ(u8, path);
}

pub fn main(init: std.process.Init) !void {
    _ = std.c.umask(0o077);
    const a = init.arena.allocator();
    const service = @import("net/service.zig");
    const managed = service.requested(init);
    const service_settings: ?service.Settings = if (managed) try service.settings(a, init.io) else null;
    const password = if (service_settings) |chosen| chosen.password else env("ZIG_SERVER_PASSWORD", "");
    if (!managed and password.len < 16) return error.SetZigServerPassword;
    const credentials = try fmt(a, "opencode:{s}", .{password});
    const encoder = std.base64.standard.Encoder;
    auth = try fmt(a, "Basic {s}", .{encoder.encode(try a.alloc(u8, encoder.calcSize(credentials.len)), credentials)});
    _ = mallopt(-8, 2); // M_ARENA_MAX: fewer glibc arenas retain less freed heap
    runtimeIo = init.io;
    uploadDir = try @import("store/discovery.zig").path(a, "XDG_CACHE_HOME", ".cache", "opencode/tmp");
    try provider.init();

    db = try Database.open(try databasePath(a, managed));
    defer db.close();
    try accounts.init(db);
    // goal_history table is created by hostapi.init below
    try forms.init(db);
    try secrets.init(db);
    try hostapi.init(db);
    govConfig = try hostapi.pluginOptions(a, init.io, db, "decisions-governor");
    defer modelArena.deinit();
    try loadModels(false);
    try db.exec("CREATE TABLE IF NOT EXISTS claims(session TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE,id TEXT NOT NULL)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS attempts(session TEXT PRIMARY KEY REFERENCES claims(session) ON DELETE CASCADE,n INTEGER NOT NULL)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS savings(session TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE,titles INTEGER DEFAULT 0,dropped INTEGER DEFAULT 0)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS spans(message TEXT PRIMARY KEY REFERENCES messages ON DELETE CASCADE,request TEXT NOT NULL,replies TEXT NOT NULL)", &.{});
    if (std.mem.eql(u8, try db.query(a, "SELECT count(*) FROM pragma_table_info('spans') WHERE name='reasoning'", &.{}), "0")) try db.exec("ALTER TABLE spans ADD COLUMN reasoning TEXT", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS deliveries(id TEXT PRIMARY KEY REFERENCES inbox ON DELETE CASCADE, mode TEXT NOT NULL, created INTEGER DEFAULT (unixepoch()*1000))", &.{});
    try db.exec("INSERT OR IGNORE INTO deliveries(id,mode) SELECT id,'steer' FROM inbox", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS selections(session TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE,ref TEXT NOT NULL)", &.{});
    try ops.init(db);
    try history.init(db, a);
    if (std.mem.eql(u8, try db.query(a, "SELECT count(*) FROM pragma_table_info('origins') WHERE name='window_seq'", &.{}), "0")) try db.exec("ALTER TABLE origins ADD COLUMN window_seq INTEGER", &.{});
    try compact.init(db);
    try db.exec("CREATE TABLE IF NOT EXISTS step_counts(session TEXT PRIMARY KEY REFERENCES claims ON DELETE CASCADE,completed INTEGER NOT NULL)", &.{});
    try blobs.init(db, a);
    try artifacts.init(db);
    try automation.init(db, a);
    try settings.init(db);
    try machine.init(db);
    try permissions.init(db, init.io);
    try mcp.init(init.io, a, db);
    try attachments.init(db);
    try instructions.init(db);
    try occupancy.init(db);
    try db.exec("CREATE TABLE IF NOT EXISTS transient_usage(session TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE,input INTEGER,output INTEGER,reasoning INTEGER,read INTEGER,write INTEGER,cost REAL)", &.{});
    try transfer.init(db);
    try turnDiff.init(db);
    try db.exec("CREATE TABLE IF NOT EXISTS move_queue(id TEXT PRIMARY KEY REFERENCES inbox ON DELETE CASCADE,directory TEXT NOT NULL)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS message_delivery(id TEXT PRIMARY KEY REFERENCES messages ON DELETE CASCADE,mode TEXT,created INTEGER)", &.{});
    // Forks also have origins.parent, but only linked children send notifications.
    try db.exec("CREATE TABLE IF NOT EXISTS linked_children(child TEXT PRIMARY KEY REFERENCES sessions ON DELETE CASCADE,parent TEXT NOT NULL REFERENCES sessions ON DELETE CASCADE)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS synthetic_queue(id TEXT PRIMARY KEY REFERENCES inbox ON DELETE CASCADE)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS session_log(session TEXT REFERENCES sessions ON DELETE CASCADE,seq INTEGER,body TEXT NOT NULL,PRIMARY KEY(session,seq)) WITHOUT ROWID", &.{});
    try clients.init(db, init.io);
    const dir = env("ZIG_PLUGINS", "out/plugins");
    defer registry.deinit();
    const loader = try std.Thread.spawn(.{}, Registry.load, .{ &registry, init.io, dir });
    defer loader.join();
    const port = if (service_settings) |chosen| chosen.port else try std.fmt.parseInt(u16, env("ZIG_PORT", "4197"), 10);
    @import("net/tunnel.zig").server_port = port;
    {
        const boot_claims = try db.query(a, "SELECT json_group_array(json_object('sid',session,'id',id)) FROM claims", &.{});
        for (try parse([]struct { sid: Text, id: Text }, a, boot_claims)) |claim| {
            bootResume(a, claim.sid) catch |err| std.log.err("resume {s}: {t}", .{ claim.sid, err });
        }
    }
    try http.serve(port, handle, tick, if (managed) service.listening else null);
}

fn handle(ptr: *anyopaque, _: ?*anyopaque) callconv(.c) void {
    const req = http.Request.init(ptr);
    if (req.method == .get and std.mem.startsWith(u8, req.path, terminal.prefix) and req.path.len > terminal.prefix.len + 8 and std.mem.endsWith(u8, req.path, "/connect")) {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        terminal.connect(temp.allocator(), req) catch req.reply(403, "{}");
        return;
    }
    if (req.method == .get and eq(req.path, @import("net/tunnel.zig").path)) {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        browser.upgrade(temp.allocator(), req) catch req.reply(403, "{}");
        return;
    }
    if (req.method == .get and eq(req.path, machine.prefix ++ "/link")) {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        @import("net/machine_link.zig").accept(runtimeIo, db, temp.allocator(), req) catch req.reply(403, "{}");
        return;
    }
    if (req.method == .get and eq(req.path, clients.path)) {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        clients.connect(db, temp.allocator(), req, eq(req.header("Authorization") orelse "", auth)) catch req.reply(403, "{}");
        return;
    }
    if (req.method == .get and eq(req.path, machine.read_path) and req.param("ticket") != null) {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        if (!(machine.verify(db, temp.allocator(), req, auth) catch false)) return req.reply(401, "{}");
    } else if (!eq(req.header("Authorization") orelse "", auth)) return req.reply(401, "{}");
    if (req.method == .get and eq(req.path, "/api/event")) return req.subscribe();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    if (std.c.getenv("ZIG_TRACE") != null) std.debug.print("{t} {s}\n", .{ req.method, req.path });
    if (req.method == .get and std.mem.startsWith(u8, req.path, artifacts.prefix ++ "/") and std.mem.indexOf(u8, req.path, "/view/") != null) {
        artifacts.view(db, arena.allocator(), req) catch |err| req.reply(if (err == error.Invalid) 400 else 404, "{}");
        return;
    }
    if (req.method == .get and (std.mem.startsWith(u8, req.path, blobs.media) or (std.mem.startsWith(u8, req.path, blobs.prefix ++ "/") and req.path.len > blobs.prefix.len + 9 and std.mem.endsWith(u8, req.path, "/content")))) {
        blobs.content(db, arena.allocator(), req) catch |err| req.reply(if (err == error.NotFound) 404 else 500, "{}");
        return;
    }
    const response = route(arena.allocator(), req) catch |err| {
        if (err == error.Deferred) return;
        const status: c_int = switch (err) {
            error.Invalid => 400,
            error.Forbidden => 403,
            error.NoTransport => 503,
            error.NotFound, error.FileNotFound, error.NoSuchServer => 404,
            error.Conflict => 409,
            error.ModelNotFound => 404,
            error.UnsupportedModel => 400,
            else => 500,
        };
        if (std.c.getenv("ZIG_TRACE") != null) std.debug.print("response {d} {t}\n", .{ status, err });
        req.reply(status, json(arena.allocator(), .{ .message = @errorName(err) }) catch "{}");
        return;
    };
    if (files.read(req) or std.mem.startsWith(u8, req.path, skills.prefix)) {
        req.bytes(response);
        http.wake();
        return;
    }
    req.reply(if (response.len == 0) 204 else 200, response);
    // A prompt, permission reply or config change unblocks work right away.
    if (wake or req.method != .get) http.wake();
}
const turnDiff = @import("store/turn_diff.zig");
const transfer = @import("store/transfer.zig");
const occupancy = @import("store/occupancy.zig");
const machine = @import("net/machine.zig");
const settings = @import("store/settings.zig");
const profiles = @import("store/profiles.zig");
const instructions = @import("store/instructions.zig");
const attachments = @import("store/attachments.zig");
const browser = @import("net/browser.zig");
const clients = @import("mcp/client_mcp.zig");
const mcp = @import("mcp/mcp.zig");
const artifacts = @import("store/artifacts.zig");
const skills = @import("session/skills.zig");
const secrets = @import("store/secrets.zig");
const blobs = @import("store/blobs.zig");
const forms = @import("session/forms.zig");
const audio = @import("model/audio.zig");
const generate = @import("model/generate.zig");
const compact = @import("session/compaction.zig");
const jobs = @import("session/jobs.zig");
const automation = @import("session/automation.zig");
const terminal = @import("term/terminal.zig");
const permissions = @import("session/permissions.zig");
const ops = @import("store/session_ops.zig");
const history = @import("store/history.zig");
const sessionSql = "json_object('id',id,'tokens',json((SELECT json_object('input',coalesce(sum(i),0),'output',coalesce(sum(o),0),'reasoning',coalesce(sum(r),0),'cache',json_object('read',coalesce(sum(cr),0),'write',coalesce(sum(cw),0))) FROM (SELECT input i,output o,reasoning r,read cr,write cw FROM transient_usage WHERE session=sessions.id UNION ALL SELECT counters->>'input',counters->>'output',counters->>'reasoning',counters->>'cacheRead',counters->>'cacheWrite' FROM messages m JOIN step_usage ON message=m.id WHERE m.session=sessions.id))),'cost',coalesce((SELECT cost FROM transient_usage WHERE session=sessions.id),0),'title',title,'agent',coalesce((SELECT agent FROM origins WHERE session=sessions.id),'build'),'projectID',coalesce((SELECT project FROM origins WHERE session=sessions.id),'global'),'parentID',(SELECT parent FROM origins WHERE session=sessions.id),'location',json_object('directory',directory),'metadata',json((SELECT metadata FROM properties WHERE session=sessions.id)),'revert',json((SELECT json_object('messageID',staged) FROM properties WHERE session=sessions.id AND staged IS NOT NULL)),'time',json_object('created',created,'updated',updated,'archived',(SELECT archived FROM properties WHERE session=sessions.id)),'model',json(coalesce((SELECT ref FROM selections WHERE session=sessions.id),?1)))";
fn route(a: Allocator, req: http.Request) !Text {
    const path = req.path;
    if (eq(path, machine.prefix) or std.mem.startsWith(u8, path, machine.prefix ++ "/")) return machine.route(runtimeIo, db, a, req, auth);
    const get = req.method == .get;
    const post = req.method == .post;
    if (get and (eq(path, "/api/agent") or std.mem.startsWith(u8, path, "/api/agent/") or eq(path, "/api/command") or eq(path, "/api/config"))) {
        try profiles.ensure(runtimeIo, db, a, try files.directory(a, req));
    }
    if (post and std.mem.startsWith(u8, path, "/api/rpc/")) {
        if (!std.mem.startsWith(u8, path, browser.prefix)) return rpcError(a, req, "rpc.not_found", "RPC not found.");
        return browser.route(db, a, req) catch |err| switch (err) {
            error.Deferred, error.Forbidden => return err,
            error.Invalid => rpcError(a, req, "rpc.invalid_input", "Invalid browser RPC input."),
            error.UnknownMethod => rpcError(a, req, "rpc.method_not_found", "Unknown browser method."),
            error.MissingSession => rpcError(a, req, "unavailable", "Session not found."),
            error.NotFound, error.Conflict => rpcError(a, req, "unavailable", "Browser attachment or request unavailable."),
            else => rpcError(a, req, "rpc.internal", "Browser RPC failed."),
        };
    }
    if (get and eq(path, "/api/experimental/voice/models")) return audio.models(a, try requestCatalog(a, req));
    if (post and eq(path, "/api/experimental/voice/session")) {
        const input = try parse(audio.Voice, a, req.body);
        const pos = std.mem.indexOfScalar(u8, input.model, '/') orelse return error.Invalid;
        const selected = Catalog.Ref{ .providerID = input.model[0..pos], .id = input.model[pos + 1 ..] };
        try accounts.refresh(db, a, selected.providerID);
        if (accounts.changed) try loadModels(true);
        try generate.start(req, try (try requestCatalog(a, req)).typed(selected, "realtime"), req.body, if (input.transport.type == .webrtc) .webrtc else .websocket);
        return error.Deferred;
    }
    if (post and eq(path, "/api/experimental/generate/transcription")) {
        const input = try parse(audio.Recording, a, req.body);
        try accounts.refresh(db, a, input.model.providerID);
        if (accounts.changed) try loadModels(true);
        try generate.start(req, try (try requestCatalog(a, req)).typed(input.model, "transcription"), req.body, .transcription);
        return error.Deferred;
    }
    if (post and (eq(path, "/api/experimental/generate/text") or eq(path, "/api/experimental/generate"))) {
        const input = try parse(struct { prompt: Text, model: ?Catalog.Ref = null }, a, req.body);
        const directory = try files.directory(a, req);
        try profiles.ensure(runtimeIo, db, a, directory);
        const selected = input.model orelse try locationModel(a, directory);
        try accounts.refresh(db, a, selected.providerID);
        if (accounts.changed) try loadModels(true);
        const scoped = try models.scoped(runtimeIo, a, db, directory);
        try generate.start(req, try scoped.resolve(selected), input.prompt, .text);
        return error.Deferred;
    }
    if (eq(path, "/api/vcs") or std.mem.startsWith(u8, path, "/api/vcs/") or eq(path, "/api/worktree")) return @import("session/vcs.zig").handle(runtimeIo, a, db, req);
    if (std.mem.startsWith(u8, path, terminal.prefix)) return terminal.route(a, db, req);
    if (get and eq(path, "/api/form")) return forms.pending(db, a, "");
    if (get and (eq(path, "/api/skill") or std.mem.startsWith(u8, path, skills.prefix))) return skills.route(runtimeIo, a, req);
    if (eq(path, "/api/experimental/secret")) return secrets.route(db, a, req);
    if (get and eq(path, "/api/experimental/usage/limits")) {
        try @import("model/usage.zig").start(db, req, try files.directory(a, req));
        return error.Deferred;
    }
    if (get and eq(path, "/api/experimental/flag")) {
        const location = try files.directory(a, req);
        const config = try settings.scoped(runtimeIo, a, db, location);
        return db.query(a, "SELECT json_object('location',json_object('directory',?1),'data',json_group_object(key,json(CASE type WHEN 'true' THEN 'true' ELSE 'false' END))) FROM json_each(?2,'$.experimental') WHERE type IN ('true','false')", &.{ location, config });
    }
    if (post and eq(path, clients.path ++ "/token")) return clients.token(db, a, req);
    if (get and eq(path, "/api/mcp")) {
        const root = try files.directory(a, req);
        try mcp.ensure(db, root);
        return mcp.serverList(a, root);
    }
    if (std.mem.startsWith(u8, path, automation.prefix)) {
        const response = try automation.route(db, a, req);
        if (post) wake = true;
        return response;
    }
    if (std.mem.startsWith(u8, path, jobs.prefix)) return jobs.route(a, req);
    if (eq(path, artifacts.prefix) or std.mem.startsWith(u8, path, artifacts.prefix ++ "/")) return artifacts.route(db, a, req);
    if (eq(path, blobs.prefix) or std.mem.startsWith(u8, path, blobs.prefix ++ "/")) return blobs.route(db, a, req);
    if (get and eq(path, "/api/mcp/resource")) {
        const root = try files.directory(a, req);
        try mcp.ensure(db, root);
        return mcp.app(db, req, root, "", .catalog);
    }
    const mcpBase = "/api/experimental/mcp/";
    if (std.mem.startsWith(u8, path, mcpBase)) {
        var server = std.mem.splitScalar(u8, path[mcpBase.len..], '/');
        const name = server.next() orelse return error.Invalid;
        if (name.len == 0) return error.Invalid;
        const root = try files.directory(a, req);
        try mcp.ensure(db, root);
        if (post and eq(server.rest(), "app/resource")) return mcp.app(db, req, root, name, .resource);
        if (post and eq(server.rest(), "app/call")) return mcp.app(db, req, root, name, .tool);
        if (server.rest().len == 0 and (req.method == .put or req.method == .delete)) {
            try mcp.change(root, name, if (req.method == .put) req.body else null);
            return "";
        }
        if (!post or (!eq(server.rest(), "connect") and !eq(server.rest(), "disconnect"))) return error.NotFound;
        try mcp.toggle(root, name, eq(server.rest(), "connect"));
        return "";
    }
    if (get and eq(path, "/api/permission/request")) return permissions.list(db, a, "");
    if (std.mem.startsWith(u8, path, "/api/fs/") or eq(path, "/api/experimental/fs/write")) return files.route(runtimeIo, a, req, uploadDir);
    if (get and eq(path, "/api/info")) return json(a, .{ .version = @import("net/service.zig").infoVersion(), .pid = std.os.linux.getpid(), .hostname = "localhost", .urls = .{}, .paths = .{ .tmp = uploadDir, .home = env("HOME", "/") }, .capabilities = struct {}{} });
    if (get and eq(path, "/api/session/active")) return db.query(a, "SELECT json_object('data',json_group_object(id," ++ sessionSql ++ ")) FROM sessions WHERE id IN (SELECT session FROM claims)", &.{defaultRef});
    if (get and eq(path, "/api/project")) return db.query(a, "SELECT json_group_array(json_object('id','global','worktree',directory,'time',json_object('created',created,'updated',updated))) FROM (SELECT directory,min(created) created,max(updated) updated FROM sessions GROUP BY directory)", &.{});
    if (get and eq(path, "/api/location")) {
        const directory = try files.directory(a, req);
        return json(a, .{ .directory = directory, .project = .{ .id = "global", .worktree = directory } });
    }
    if (get and eq(path, "/api/command")) {
        var list: std.ArrayList(@TypeOf(commands[0])) = .empty;
        for (commands, 0..) |entry, i| {
            const active = if (i < 5 or i == 7 or i == 8) registry.get("goal").active() else if (i < 7) registry.get("context-mode").active() else registry.get("decisions-governor").active();
            if (active) try list.append(a, entry);
        }
        const extra = try db.query(a, "SELECT json_group_array(json_object('name',name,'description',description)) FROM command_templates WHERE root=?", &.{try files.directory(a, req)});
        try list.appendSlice(a, try parse([]@TypeOf(commands[0]), a, extra));
        return json(a, .{ .location = .{ .directory = try files.directory(a, req) }, .data = list.items });
    }
    // Wasm modules are local sources. Package operations only accept targets
    // from the package inventory, which excludes local modules.
    const checking = post and eq(path, "/api/plugin/check");
    if (checking or (get and eq(path, "/api/plugin"))) {
        if (checking) {
            const input = try parse(struct { target: ?Text = null }, a, req.body);
            if (input.target != null) return error.Invalid;
        }
        return registry.list(a, try files.directory(a, req), env("ZIG_PLUGINS", "out/plugins"));
    }
    if (post and eq(path, "/api/plugin/update")) {
        const input = try parse(struct { targets: []const Text }, a, req.body);
        if (input.targets.len != 0) return error.Invalid;
        return "";
    }
    if (get and eq(path, "/api/config/shell")) return @import("store/discovery.zig").shells(runtimeIo, a);
    if (get and eq(path, "/api/shell")) return jobs.running(a);
    if (get and std.mem.startsWith(u8, path, "/api/shell/") and std.mem.endsWith(u8, path, "/output")) {
        const id = path["/api/shell/".len .. path.len - "/output".len];
        const cursor = try std.fmt.parseInt(usize, req.param("cursor") orelse "0", 10);
        const limit = try std.fmt.parseInt(usize, req.param("limit") orelse "65536", 10);
        return jobs.page(a, id, cursor, @min(limit, 1024 * 1024));
    }
    if (get and std.mem.startsWith(u8, path, "/api/shell/")) return jobs.get(a, path["/api/shell/".len..]);
    if (req.method == .delete and std.mem.startsWith(u8, path, "/api/shell/")) return jobs.remove(path["/api/shell/".len..]);
    if (get and eq(path, "/api/config")) {
        const directory = try files.directory(a, req);
        const model = try locationModel(a, directory);
        return settings.read(runtimeIo, a, db, try json(a, model), directory);
    }
    if (req.method == .patch and eq(path, "/api/experimental/config")) {
        try settings.patch(runtimeIo, a, db, req.body);
        http.broadcast("{\"type\":\"config.updated\"}");
        http.broadcast("{\"type\":\"agent.updated\"}");
        return "";
    }
    if (get and eq(path, "/api/provider")) return json(a, .{ .data = (try requestCatalog(a, req)).providers });
    if (eq(path, "/api/integration") or std.mem.startsWith(u8, path, "/api/integration/") or eq(path, "/api/credential") or std.mem.startsWith(u8, path, "/api/credential/")) {
        const payload = try accounts.route(db, a, req, models);
        if (accounts.changed) try loadModels(true);
        return payload;
    }
    if (get and eq(path, "/api/agent")) return profiles.read(db, a, try files.directory(a, req), null);
    if (get and std.mem.startsWith(u8, path, "/api/agent/")) return profiles.read(db, a, try files.directory(a, req), std.Uri.percentDecodeInPlace(try a.dupe(u8, path["/api/agent/".len..])));
    if (post and eq(path, "/api/location/reload")) {
        try mcp.reload(db);
        try permissions.reload(db, runtimeIo);
        http.broadcast("{\"type\":\"mcp.updated\"}");
        http.broadcast("{\"type\":\"agent.updated\"}");
        try loadModels(true);
        http.broadcast("{\"type\":\"skill.updated\"}");
        return "";
    }
    if (get and eq(path, "/api/model")) return (try requestCatalog(a, req)).list(a, std.Uri.percentDecodeInPlace(try a.dupe(u8, req.param("types") orelse "chat")));
    if (eq(path, "/api/session")) {
        if (get) {
            const page = try history.Page.read(req);
            const statement = "SELECT json_group_array(" ++ sessionSql ++ ") FROM (SELECT * FROM sessions WHERE (?2='' OR (?2='null' AND id NOT IN (SELECT session FROM origins WHERE parent IS NOT NULL)) OR id IN (SELECT session FROM origins WHERE parent=?2)) AND (?5='all' OR (id IN (SELECT session FROM properties WHERE archived IS NOT NULL))=(?5='true')) ORDER BY updated DESC,id LIMIT ?3 OFFSET ?4) AS sessions";
            const rows = try db.query(a, statement, &.{ defaultRef, page.parent, try fmt(a, "{d}", .{page.limit}), try fmt(a, "{d}", .{page.offset}), req.param("archived") orelse "all" });
            return page.send(db, a, rows);
        }
        if (!post) return error.NotFound;
        const input = try parse(struct { id: ?Text = null, parentID: ?Text = null, agent: ?Text = null, model: ?Catalog.Ref = null, title: Text = "New session", directory: ?Text = null, location: ?struct { directory: Text } = null }, a, req.body);
        const sid = try identifier(a, "ses_", input.id);
        const already = db.query(a, "SELECT 1 FROM sessions WHERE id=?", &.{sid}) catch |err| if (err == error.NotFound) "" else return err;
        if (already.len != 0) return session(a, sid);
        const directory = if (input.parentID) |parent| try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{parent}) else if (input.location) |loc| loc.directory else input.directory orelse try files.directory(a, req);
        const project = if (input.parentID) |parent| try db.query(a, "SELECT coalesce((SELECT project FROM origins WHERE session=?),'global')", &.{parent}) else "global";
        try profiles.ensure(runtimeIo, db, a, directory);
        const profile = try profiles.select(db, a, directory, input.agent);
        const requested = input.model orelse profile.model;
        if (requested) |ref| _ = try (try models.scoped(runtimeIo, a, db, directory)).resolve(ref);
        try db.exec("BEGIN", &.{});
        errdefer rollback();
        const created = try insertSession(a, sid, input.title, directory, project, input.parentID, profile.id, requested orelse try locationModel(a, directory));
        try db.exec("COMMIT", &.{});
        http.broadcast(created);
        return session(a, sid);
    }
    if (get and eq(path, "/api/experimental/session/stats")) return @import("store/statistics.zig").read(runtimeIo, db, a, req);
    if (post and eq(path, "/api/experimental/session/import")) {
        try db.exec("BEGIN", &.{});
        errdefer rollback();
        const restored = try transfer.restore(db, a, req.body, try files.directory(a, req), defaultRef, identifier);
        const result = try session(a, restored);
        try db.exec("COMMIT", &.{});
        return result;
    }
    const experimental = std.mem.startsWith(u8, path, "/api/experimental/session/");
    const base: Text = if (experimental) "/api/experimental/session/" else "/api/session/";
    if (!std.mem.startsWith(u8, path, base)) return error.NotFound;
    var parts = std.mem.splitScalar(u8, path[base.len..], '/');
    const sid = parts.next() orelse return error.Invalid;
    const action = parts.rest();
    if (!experimental and (eq(action, "form") or std.mem.startsWith(u8, action, "form/"))) {
        if (!eq(sid, "global")) _ = try db.query(a, "SELECT 1 FROM sessions WHERE id=?", &.{sid});
        return forms.route(db, a, req, sid, action);
    }
    _ = try db.query(a, "SELECT 1 FROM sessions WHERE id=?", &.{sid});
    if (eq(action, "agent") or eq(action, "command") or eq(action, "generate") or std.mem.startsWith(u8, action, "permission")) {
        try profiles.ensure(runtimeIo, db, a, try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid}));
    }
    if (experimental and std.mem.startsWith(u8, action, instructions.prefix)) return instructions.route(db, a, req, sid, action);
    if (experimental and get and eq(action, "log")) {
        const watermark = try db.query(a, "SELECT coalesce(max(seq),-1) FROM session_log WHERE session=?", &.{sid});
        try http.openLog(req, sid, try std.fmt.parseInt(i64, watermark, 10));
        return error.Deferred;
    }
    if (experimental and post and eq(action, "wait")) {
        if (idle(sid)) return "";
        try http.waitForIdle(req, sid);
        return error.Deferred;
    }
    if (experimental and post and eq(action, "skill")) {
        const input = try parse(struct { id: Text, @"resume": bool = true }, a, req.body);
        const dir = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid});
        const skill = try skills.lookup(runtimeIo, a, dir, input.id);
        _ = try admit(a, sid, try json(a, .{ .text = skill, .@"resume" = input.@"resume" }));
        http.broadcast(try json(a, .{ .type = "session.skill.activated", .data = .{ .sessionID = sid, .id = input.id, .name = input.id, .text = skill } }));
        return "";
    }
    if (!experimental and post and eq(action, "agent")) {
        if (busy(sid) != null) return error.Conflict;
        const change = try parse(struct { agent: Text }, a, req.body);
        const profile = try profiles.select(db, a, try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid}), change.agent);
        const name = profile.id;
        const previous = try db.query(a, "SELECT coalesce(agent,'') FROM origins WHERE session=?", &.{sid});
        try db.exec("BEGIN", &.{});
        errdefer rollback();
        try db.exec("INSERT INTO origins(session,agent) VALUES(?,?) ON CONFLICT(session) DO UPDATE SET agent=excluded.agent", &.{ sid, name });
        if (profile.model) |ref| {
            _ = try (try sessionCatalog(a, sid)).resolve(ref);
            try db.exec("INSERT OR REPLACE INTO selections(session,ref) VALUES(?,?)", &.{ sid, try json(a, ref) });
        }
        if (eq(name, "plan")) try db.exec("UPDATE sessions SET goal=json_set(goal,'$.state',2) WHERE id=? AND goal->>'state'=1", &.{sid});
        try db.exec("COMMIT", &.{});
        publish(a, sid, try json(a, .{ .type = "session.agent.selected", .data = .{ .sessionID = sid, .agent = name, .previous = previous } }));
        if (profile.model) |ref| publish(a, sid, try json(a, .{ .type = "session.model.selected", .data = .{ .sessionID = sid, .model = ref } }));
        return "";
    }
    if (experimental and get and eq(action, "terminal/read")) return terminal.read(a, sid, req);
    if (experimental and eq(action, "terminal")) return terminal.session(a, db, sid, req);
    if (experimental != (eq(action, "export") or eq(action, "goal") or std.mem.startsWith(u8, action, "context/"))) return error.NotFound;
    if (eq(action, "permission") or std.mem.startsWith(u8, action, "permission/")) return permissions.route(db, a, sid, action, req);
    if (post and eq(action, "view")) {
        try db.exec("INSERT INTO properties(session,viewed) VALUES(?,unixepoch()*1000) ON CONFLICT(session) DO UPDATE SET viewed=excluded.viewed", &.{sid});
        return "";
    }
    if (post and eq(action, "fork")) {
        const fork = try parse(struct { before: ?Text = null }, a, req.body);
        return session(a, try ops.fork(db, a, sid, fork.before));
    }
    if (get and eq(action, "diff")) return turnDiff.read(db, runtimeIo, a, sid, req);
    if (post and eq(action, "move")) return enqueueMove(a, sid, req.body);
    if (std.mem.startsWith(u8, action, "revert")) {
        if (busy(sid) != null) return error.Conflict;
        if (post and eq(action, "revert/stage")) {
            const input = try parse(struct { messageID: Text, files: bool = false }, a, req.body);
            if (input.files) return error.Invalid;
            return ops.stage(db, a, sid, input.messageID);
        }
        if (req.method == .delete and eq(action, "revert")) {
            try db.exec("UPDATE properties SET staged=NULL WHERE session=?", &.{sid});
            return "";
        }
        if (post and eq(action, "revert/commit")) {
            try ops.commit(db, a, sid);
            return "";
        }
    }
    if (post and eq(action, "model")) {
        const input = try parse(struct { model: Catalog.Ref }, a, req.body);
        _ = try (try sessionCatalog(a, sid)).resolve(input.model);
        const previous = try db.query(a, "SELECT json(ref) FROM selections WHERE session=?", &.{sid});
        try db.exec("INSERT OR REPLACE INTO selections VALUES(?,?)", &.{ sid, try json(a, input.model) });
        wake = true;
        publish(a, sid, try json(a, .{ .type = "session.model.selected", .data = .{ .sessionID = sid, .model = input.model, .previous = if (previous.len > 0) try parse(std.json.Value, a, previous) else null } }));
        return "";
    }
    if (action.len == 0) {
        if (req.method == .patch) {
            _ = try parse(struct { title: ?Text = null, archived: ?bool = null, metadata: ?std.json.Value = null }, a, req.body);
            try ops.update(db, sid, req.body);
        } else if (req.method == .delete) {
            if (busy(sid) != null) return error.Conflict;
            try db.exec("BEGIN", &.{});
            errdefer rollback();
            try db.exec("INSERT OR IGNORE INTO hidden SELECT session FROM origins WHERE session=?", &.{sid});
            try db.exec("DELETE FROM documents WHERE session=?", &.{sid});
            try db.exec("DELETE FROM sessions WHERE id=?", &.{sid});
            try db.exec("COMMIT", &.{});
            jobs.clearEnvironment(sid);
            return "true";
        } else if (!get) return error.NotFound;
        return session(a, sid);
    }
    const exporting = experimental and eq(action, "export");
    if (get and (eq(action, "message") or exporting)) {
        const page = if (exporting) history.Page{ .asc = true, .limit = std.math.maxInt(i32) } else try history.Page.read(req);
        const rows = try db.query(a,
            \\WITH ids AS (
            \\ SELECT id,0 AS layer,seq FROM prior WHERE session=?1
            \\ UNION ALL SELECT id,1,rowid FROM messages WHERE session=?1
            \\), chosen AS MATERIALIZED (
            \\ SELECT * FROM ids ORDER BY CASE WHEN ?2='asc' THEN layer ELSE -layer END,
            \\ CASE WHEN ?2='asc' THEN seq ELSE -seq END LIMIT ?3 OFFSET ?4
            \\), page AS (SELECT m.rowid AS seq,m.* FROM chosen c JOIN messages m ON c.id=m.id WHERE layer=1),
            \\parts AS (SELECT seq,0 AS pos,json_object('type','reasoning','text',spans.reasoning,'time',json_object('created',created,'completed',created)) AS part FROM page JOIN spans ON spans.message=page.id WHERE coalesce(spans.reasoning,'')!=''
            \\ UNION ALL SELECT seq,CASE WHEN coalesce(spans.reasoning,'')!='' THEN 1 ELSE 0 END AS pos,json_object('type','text','text',body) AS part FROM page LEFT JOIN spans ON spans.message=page.id WHERE body!=''
            \\ UNION ALL SELECT seq,call.key+1+CASE WHEN coalesce(spans.reasoning,'')!='' THEN 1 ELSE 0 END,json_object('type','tool','id',call.value->>'id','name',call.value->>'$.function.name','executed',json('true'),
            \\ 'state',json_object('status',CASE WHEN reply.value->>'content' LIKE '{"error":%' THEN 'error' ELSE 'completed' END,
            \\ 'input',json(CASE WHEN json_valid(call.value->>'$.function.arguments') THEN call.value->>'$.function.arguments' ELSE '{}' END),
            \\ 'content',json((SELECT json_group_array(json(item)) FROM (SELECT 0 AS ord,json_object('type','text','text',coalesce(reply.value->>'content','')) AS item UNION ALL SELECT f.key+1,json_object('type','file','uri',f.value->>'uri','mime',f.value->>'mime','name',f.value->>'name') FROM json_each(coalesce(reply.value->'$.files','[]')) f ORDER BY ord))),'time',json_object('created',created,'ran',created,'completed',created)))
            \\ FROM page JOIN spans ON spans.message=page.id,json_each(request,'$.tool_calls') AS call,json_each(replies) AS reply WHERE call.key=reply.key),
            \\ordered AS (SELECT * FROM parts ORDER BY seq,pos),
            \\combined AS (
            \\ SELECT 1 layer,p.seq,coalesce((SELECT json_set(projection,'$.sessionID',p.session,'$.id',p.id) FROM imported_messages WHERE id=p.id),json_patch(json_object('id',id,'sessionID',session,'type',role,'text',body,'agent',CASE WHEN role='assistant' THEN (SELECT agent FROM origins WHERE session=p.session) END,'finish',CASE WHEN role='assistant' AND EXISTS(SELECT 1 FROM parts WHERE seq=p.seq AND part->>'$.type'='tool') THEN 'tool-calls' WHEN role='assistant' THEN 'stop' END,'model',CASE WHEN role='assistant' THEN coalesce((SELECT json(ref) FROM selections WHERE session=p.session),json_object('id','','providerID','','variant','')) END,'summary',CASE WHEN role='compaction' THEN body END,'status',CASE WHEN role='compaction' THEN 'completed' END,'reason',CASE WHEN role='compaction' THEN 'manual' END,
            \\ 'time',json_object('created',created,'completed',created),'content',json((SELECT json_group_array(json(part)) FROM ordered WHERE ordered.seq=p.seq)),
            \\ 'tokens',CASE WHEN role='assistant' THEN json((SELECT json_object('input',coalesce(u.counters->>'input',0),'output',coalesce(u.counters->>'output',0),'reasoning',coalesce(u.counters->>'reasoning',0),'cache',json_object('read',coalesce(u.counters->>'cacheRead',0),'write',coalesce(u.counters->>'cacheWrite',0))) FROM step_usage u WHERE u.message=p.id)) END,
            \\ 'cost',CASE WHEN role='assistant' THEN coalesce((SELECT u.counters->>'cost' FROM step_usage u WHERE u.message=p.id),0) END),coalesce((SELECT extra FROM message_inputs WHERE id=p.id),'{}'))) AS entry FROM page p
            \\ UNION ALL
            \\ SELECT 0,h.seq,json_set(CASE WHEN h.role='assistant' AND EXISTS(SELECT 1 FROM prior_parts WHERE message_id=h.id)
            \\ THEN json_set(h.data,'$.content',json((SELECT json_group_array(json(data)) FROM (SELECT data FROM prior_parts WHERE message_id=h.id ORDER BY ordinal))))
            \\ ELSE h.data END,'$.id',h.id,'$.sessionID',h.session,'$.type',h.role)
            \\ FROM chosen c JOIN prior h ON c.id=h.id AND h.session=?1 WHERE c.layer=0
            \\) SELECT json_group_array(json(entry)) FROM (SELECT entry FROM combined ORDER BY layer,seq)
        , &.{ sid, if (page.asc) "asc" else "desc", try fmt(a, "{d}", .{page.limit}), try fmt(a, "{d}", .{page.offset}) });
        if (exporting) {
            const flag = req.param("sanitize") orelse "false";
            if (!eq(flag, "false") and !eq(flag, "true")) return error.Invalid;
            return transfer.serialize(db, a, try session(a, sid), rows, eq(flag, "true"));
        }
        return page.send(db, a, rows);
    }
    if (post and eq(action, "compact")) {
        const input = try parse(struct { id: ?Text = null, delivery: Delivery = .steer }, a, req.body);
        _ = try (try sessionCatalog(a, sid)).resolve(try selection(a, sid));
        const id = try identifier(a, "msg_", input.id);
        const response = try compact.enqueue(db, a, sid, id, @tagName(input.delivery));
        wake = true;
        return response;
    }
    if (post and eq(action, "command")) return command(a, sid, req.body);
    if (get and eq(action, "inbox")) return db.query(a,
        \\SELECT json_object('data',json_group_array(json_object('id',i.id,'sessionID',session,'type',CASE WHEN i.id IN (SELECT id FROM move_queue) THEN 'move' WHEN q.id IS NOT NULL THEN 'compaction' WHEN i.id IN (SELECT id FROM synthetic_queue) THEN 'synthetic' ELSE 'user' END,
        \\'payload',json(CASE WHEN i.id IN (SELECT id FROM move_queue) THEN body WHEN q.id IS NULL THEN json_patch(json_object('text',body),coalesce((SELECT extra FROM queued_inputs WHERE id=i.id),'{}')) ELSE '{}' END),'delivery',mode,'time',json_object('created',created))))
        \\FROM inbox i JOIN deliveries USING(id) LEFT JOIN compact_queue q USING(id) WHERE session=?
    , &.{sid});
    if (std.mem.startsWith(u8, action, "inbox/")) {
        const id = action[6..];
        _ = try db.query(a, "SELECT 1 FROM inbox WHERE session=? AND id=?", &.{ sid, id });
        if (req.method == .delete) {
            try db.exec("BEGIN", &.{});
            errdefer rollback();
            try db.exec("DELETE FROM inbox WHERE id=? AND session=?", &.{ id, sid });
            const event = try appendEvent(a, sid, try json(a, .{ .type = "session.inbox.cancelled", .data = .{ .sessionID = sid, .inboxID = id } }));
            try db.exec("COMMIT", &.{});
            http.broadcast(event);
            return "";
        }
        if (req.method == .patch) {
            const change = try parse(struct { delivery: Delivery }, a, req.body);
            try db.exec("BEGIN", &.{});
            errdefer rollback();
            try db.exec("UPDATE deliveries SET mode=? WHERE id=?", &.{ @tagName(change.delivery), id });
            const event = try appendEvent(a, sid, try json(a, .{ .type = "session.inbox.delivery.changed", .data = .{ .sessionID = sid, .inboxID = id, .delivery = change.delivery } }));
            try db.exec("COMMIT", &.{});
            http.broadcast(event);
            return "";
        }
    }
    if (post and eq(action, "generate")) {
        const input = try parse(struct { prompt: Text }, a, req.body);
        const selected = try selection(a, sid);
        try accounts.refresh(db, a, selected.providerID);
        if (accounts.changed) try loadModels(true);
        const resolved = try (try sessionCatalog(a, sid)).resolve(selected);
        const context = try instructions.snapshot(db, a, sid, false);
        const history_body = try historyPayload(a, sid, resolved.modelID, 262144, "[]", context, modelPromptInfo(a, sid));
        const payload = try db.query(a, "SELECT json_insert(?,'$.messages[#]',json_object('role','user','content',?))", &.{ history_body, input.prompt });
        try generate.session(req, resolved, sid, payload);
        return error.Deferred;
    }
    if (req.method == .put and eq(action, "environment")) return jobs.setEnvironment(sid, req.body);
    if (post and eq(action, "shell")) return jobs.start(db, a, sid, req.body);
    if (post and eq(action, "synthetic")) return synthetic(a, sid, req.body);
    if (post and eq(action, "prompt")) return admit(a, sid, req.body);
    if (post and eq(action, "background")) {
        jobs.background(db, sid);
        return "";
    }
    if (post and eq(action, "interrupt")) {
        const job = busy(sid);
        if (job) |j| j.interrupted.store(true, .release);
        return json(a, .{ .interrupted = jobs.interrupt(sid) or job != null });
    }
    if (eq(action, "goal") and (get or post)) return goalRequest(a, sid, if (get) null else req.body);
    if (experimental and get and (eq(action, "context/usage") or eq(action, "context/raw"))) {
        const ref = try selection(a, sid);
        var model_limits: std.json.Value = .null;
        for ((try sessionCatalog(a, sid)).models) |model| {
            if (!eq(ref.id, model.id) or !eq(ref.providerID, model.providerID)) continue;
            model_limits = model.limit orelse .null;
            break;
        }
        const directory = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid});
        const planning = eq(try db.query(a, "SELECT coalesce((SELECT agent FROM origins WHERE session=?),'build')", &.{sid}), "plan");
        try mcp.ensure(db, directory);
        const catalog = try agent.catalog(a, &registry, planning, directory, browser.available(sid));
        const model = modelPromptInfo(a, sid);
        const system_text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ try agent.systemPrompt(a, catalog, model), try environmentBlock(a, sid) });
        return occupancy.read(db, a, req, sid, eq(action, "context/raw"), ref, model_limits, catalog, system_text, try agent.promptLabel(a, model));
    }
    if (std.mem.startsWith(u8, action, "context/") and !registry.get("context-mode").active()) return error.NotFound;
    if (get and eq(action, "context/stats")) {
        var c = contextCtx();
        return hostapi.ctxMisc(&c, registry.get("context-mode"), a, sid, "stats", .null, .null);
    }
    if (get and eq(action, "context/resume")) {
        var c = contextCtx();
        return hostapi.ctxResume(&c, registry.get("context-mode"), a, sid);
    }
    if (req.method == .delete and eq(action, "context/index")) {
        const source = req.param("source");
        if (source) |name| try db.exec("DELETE FROM documents WHERE session=? AND source=?", &.{ sid, name }) else try db.exec("DELETE FROM documents WHERE session=?", &.{sid});
        return "";
    }
    if (post and eq(action, "context/index")) {
        const doc = try parse(struct { source: Text, text: Text }, a, req.body);
        {
            var c = contextCtx();
            try hostapi.ctxIndex(&c, a, sid, doc.source, doc.text);
        }
        return "true";
    }
    if (post and eq(action, "context/search")) {
        const query = try parse(struct { query: Text, limit: u32 = 5 }, a, req.body);
        {
            var c = contextCtx();
            return hostapi.ctxSearch(&c, registry.get("context-mode"), a, sid, query.query, &.{}, query.limit);
        }
    }
    return error.NotFound;
}
fn session(a: Allocator, sid: Text) !Text {
    return db.query(a, "SELECT json_object('data'," ++ sessionSql ++ ") FROM sessions WHERE id=?2", &.{ defaultRef, sid });
}
fn rollback() void {
    db.exec("ROLLBACK", &.{}) catch {};
}
fn contextCtx() hostapi.Ctx {
    return .{ .db = db, .io = runtimeIo, .models = models.models, .routes = models.routes, .namespace = "context-mode" };
}
const hostapi = @import("plugins-host/hostapi.zig");
var govConfig: std.json.Value = .null;
const Goal = hostapi.Goal;
fn goalRequest(a: Allocator, sid: Text, body: ?Text) !Text {
    var ctx = hostapi.Ctx{ .db = db, .io = runtimeIo, .models = models.models, .routes = models.routes, .namespace = "goal" };
    return hostapi.govGoalHandle(&ctx, &registry, a, sid, body);
}
const Delivery = enum { queue, steer };
fn admit(a: Allocator, sid: Text, body: Text) !Text {
    return admitWithProfile(a, sid, body, null, null);
}
fn admitWithProfile(a: Allocator, sid: Text, body: Text, profile: ?profiles.Profile, child: ?Child) !Text {
    const input = try parse(struct { id: ?Text = null, text: Text, files: []const std.json.Value = &.{}, metadata: ?std.json.Value = null, delivery: Delivery = .steer, @"resume": bool = true }, a, body);
    const id = try identifier(a, "msg_", input.id);
    if (try admitted(a, sid, id, "user")) |saved| return saved;
    {
        if ((input.text.len == 0 and input.files.len == 0) or input.text.len > 131072) return error.Invalid;
        if (profile != null and busy(sid) != null) return error.Conflict;
        try db.exec("BEGIN", &.{});
        errdefer rollback();
        const created = if (child) |link| try insertSession(a, sid, link.title, link.directory, link.project, link.parent, link.agent, link.model) else null;
        if (profile) |chosen| {
            try db.exec("UPDATE origins SET agent=? WHERE session=?", &.{ chosen.id, sid });
            if (chosen.model) |model| try db.exec("INSERT OR REPLACE INTO selections VALUES(?,?)", &.{ sid, try json(a, model) });
        }
        if (input.@"resume") _ = try (try sessionCatalog(a, sid)).resolve(try selection(a, sid));
        try db.exec("INSERT INTO inbox(id,session,body,ready) VALUES(?,?,?,CAST(? AS INTEGER))", &.{ id, sid, input.text, if (input.@"resume") "1" else "0" });
        const prompt = attachments.Prompt{ .text = input.text, .files = input.files, .metadata = input.metadata };
        try attachments.admit(runtimeIo, db, a, sid, id, prompt);
        try db.exec("INSERT INTO deliveries(id,mode) VALUES(?,?)", &.{ id, @tagName(input.delivery) });
        if (input.@"resume") try db.exec("UPDATE inbox SET ready=1 WHERE session=?", &.{sid});
        const item = .{ .type = "user", .payload = prompt, .delivery = input.delivery };
        const event = try appendEvent(a, sid, try json(a, .{ .type = "session.inbox.enqueued", .data = .{ .sessionID = sid, .inboxID = id, .item = item } }));
        try db.exec("COMMIT", &.{});
        if (input.@"resume") wake = true;
        if (created) |notice| http.broadcast(notice);
        http.broadcast(event);
    }
    return try admitted(a, sid, id, "user") orelse error.Database;
}
fn idle(sid: Text) bool {
    if (busy(sid) != null or jobs.busy(sid)) return false;
    var buf: [64]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&buf);
    const active = db.query(scratch.allocator(), "SELECT EXISTS(SELECT 1 FROM claims WHERE session=?1 UNION ALL SELECT 1 FROM inbox WHERE session=?1 AND ready=1)", &.{sid}) catch return false;
    return eq(active, "0");
}
fn busy(sid: Text) ?*Job {
    for (workers) |slot| if (slot) |job| {
        if (eq(sid, job.session)) return job;
    };
    return null;
}
// Check durable work on startup, admission and worker release. No idle SQL scans.
var wake = true;
fn tick(_: c_int, _: c_short, _: ?*anyopaque) callconv(.c) void {
    step();
}
var last_slow: i64 = 0;
var last_beat: i64 = 0;
var last_trim: i64 = 0;
fn step() void {
    if (registry.finished.swap(false, .acq_rel)) {
        http.broadcast("{\"type\":\"plugin.updated\"}");
        http.broadcast("{\"type\":\"command.updated\"}");
    }
    defer http.releaseWaiters(idle);
    generate.tick(db);
    mcp.tick(db);
    @import("model/usage.zig").finish();
    http.pumpLogs(db);
    jobs.tick(db, shellReport);
    // Housekeeping follows the clock, so extra wakes cannot speed it up.
    const now = http.nowMs();
    @import("net/service.zig").check(now);
    if (now - last_slow >= 1000) {
        last_slow = now;
        mcp.sweep();
        // Keep the trim frequent: a full-history scan frees several MB that
        // glibc otherwise retains until the next trim.
        if (now - last_trim >= 5000) {
            last_trim = now;
            _ = malloc_trim(0);
        }
        if (automation.tick(db) catch false) wake = true;
        if (now - last_beat >= 12000) {
            last_beat = now;
            http.broadcast("{\"type\":\"server.heartbeat\"}");
        }
    }
    for (&workers) |*slot| {
        if (slot.*) |job| {
            const done = job.done.load(.acquire);
            const available = job.published.load(.acquire);
            if (available > job.sent) {
                var frame = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer frame.deinit();
                emit(frame.allocator(), if (job.compaction != null) "session.compaction.delta" else "session.text.delta", job.session, job.id, job.buffer[job.sent..available]);
                job.sent = available;
                // The streamed text lands in the row as it pumps, like the original's
                // text.ended projection, so a server death mid-stream keeps what the
                // model already said.
                if (job.compaction == null) db.exec("UPDATE messages SET body=?2 WHERE id=?1 AND role='assistant'", &.{ job.id, job.buffer[0..available] }) catch {};
            }
            if (job.reasoning_sent < job.reasoning_bytes.items.len) {
                var rframe = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer rframe.deinit();
                emit(rframe.allocator(), "session.reasoning.delta", job.session, job.id, job.reasoning_bytes.items[job.reasoning_sent..]);
                job.reasoning_sent = job.reasoning_bytes.items.len;
            }
            if (!done) continue;
            const ready = if (job.compaction != null or job.last_step) true else job.workspace.prepare(runtimeIo, db, job) catch |err| {
                std.log.err("workspace request: {t}", .{err});
                job.answer = null;
                finish(job) catch continue;
                job.arena.deinit();
                std.heap.page_allocator.destroy(job);
                slot.* = null;
                _ = malloc_trim(0);
                wake = true;
                continue;
            };
            if (!ready) continue;
            finish(job) catch |err| {
                std.log.err("finish: {t}", .{err});
                continue;
            };
            job.arena.deinit();
            std.heap.page_allocator.destroy(job);
            slot.* = null;
            // Hand the scan's freed heap back to the OS right away instead
            // of waiting for the periodic trim.
            _ = malloc_trim(0);
            wake = true;
        }
    }
    if (!registry.settled.load(.acquire)) {
        // The loader wakes the loop when it settles; keep the pending work.
        wake = true;
        return;
    }
    if (!wake) return;
    wake = false;
    dispatch() catch |err| {
        wake = true;
        std.log.err("dispatch: {t}", .{err});
    };
}
fn dispatch() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const claims = try db.query(a, "SELECT json_group_array(json_object('sid',session,'id',id)) FROM claims", &.{});
    for (try parse([]struct { sid: Text, id: Text }, a, claims)) |claim| {
        if (busy(claim.sid) != null) continue;
        _ = try deliverMoves(a, claim.sid, true);
        for (&workers) |*slot| {
            if (slot.* != null) continue;
            slot.* = start(claim.sid, claim.id) catch |err| {
                failStart(a, claim.sid, err);
                break;
            };
            break;
        }
    }
    const rows = try db.query(a, "SELECT json_group_array(session) FROM (SELECT session FROM inbox WHERE ready=1 GROUP BY session ORDER BY min(rowid) LIMIT 4)", &.{});
    for (try parse([]Text, a, rows)) |sid| {
        if (busy(sid) != null) continue;
        if (!try deliverMoves(a, sid, false)) continue;
        for (&workers) |*slot| {
            if (slot.* != null) continue;
            slot.* = start(sid, null) catch |err| {
                failStart(a, sid, err);
                break;
            };
            break;
        }
    }
}
// A step that cannot start settles the session as failed, as a thrown drain
// does in the original: the error reaches the client and the prompt stays
// queued for the next wake, instead of being retried on every timer tick.
// Boot sweep for claims left by a previous process: count one resume
// against the per-turn budget (the terminal event resets it via the
// claim cascade), terminalize exhausted turns, and leave a synthetic
// notice the resumed step promotes like the original does.
fn bootResume(a: Allocator, sid: Text) !void {
    try db.exec("BEGIN", &.{});
    errdefer rollback();
    try db.exec("INSERT INTO attempts VALUES(?,1) ON CONFLICT(session) DO UPDATE SET n=n+1", &.{sid});
    const attempts = try std.fmt.parseInt(i64, try db.query(a, "SELECT n FROM attempts WHERE session=?", &.{sid}), 10);
    if (attempts > 10) {
        const Failure = @import("model/provider.zig").Failure;
        const event = try appendEvent(a, sid, try json(a, .{ .type = "session.execution.failed", .data = .{ .sessionID = sid, .@"error" = Failure{ .message = "Execution was interrupted repeatedly and will not be resumed automatically.", .code = "aborted", .category = "Aborted" } } }));
        try db.exec("DELETE FROM claims WHERE session=?", &.{sid});
        try db.exec("COMMIT", &.{});
        http.broadcast(event);
        return;
    }
    const note = try enqueueSynthetic(a, sid, try identifier(a, "msg_", null), .{ .text = "The server restarted while you were working. Continue from where you left off without repeating completed work.", .description = "Continuing after restart", .metadata = try parse(std.json.Value, a, "{\"notice\":\"restart\"}"), .@"resume" = true });
    try db.exec("COMMIT", &.{});
    http.broadcast(note.event);
}

// Freeze the tool catalog for an execution: MCP servers connect and the
// browser bridge comes and goes asynchronously, and a catalog that
// changes mid-execution diverges the prompt prefix and forfeits the
// whole cached history on every step. The claim marks execution
// lifetime; a 10-minute age cap refreshes stuck claims.
const CatalogSlot = struct { sid: ?Text = null, text: Text = "", at: i64 = 0 };
var catalog_slots: [32]CatalogSlot = @splat(.{});
var catalog_next: usize = 0;
fn catalogFrozen(a: Allocator, sid: Text, planning: bool, directory: Text) !Text {
    const now = http.nowMs();
    for (&catalog_slots) |*slot| {
        if (slot.sid) |held| {
            if (!eq(held, sid)) continue;
            // An active claim means an execution is mid-flight: its tool
            // catalog must stay byte-identical between steps regardless of
            // age, or the provider prefix cache (and prompt prefix) busts.
            const active = db.query(a, "SELECT EXISTS(SELECT 1 FROM claims WHERE session=?)", &.{sid}) catch "0";
            if (eq(active, "1")) return slot.text;
            if (now - slot.at < 600000) return slot.text;
        }
    }
    const built = try agent.catalog(a, &registry, planning, directory, browser.available(sid));
    const slot = &catalog_slots[catalog_next % catalog_slots.len];
    catalog_next += 1;
    if (slot.sid) |held| std.heap.page_allocator.free(held);
    if (slot.text.len > 0) std.heap.page_allocator.free(slot.text);
    slot.sid = try std.heap.page_allocator.dupe(u8, sid);
    slot.text = try std.heap.page_allocator.dupe(u8, built);
    slot.at = now;
    return slot.text;
}

fn failStart(a: Allocator, sid: Text, err: anyerror) void {
    std.log.err("start {s}: {t}", .{ sid, err });
    const Failure = @import("model/provider.zig").Failure;
    const event = json(a, .{ .type = "session.execution.failed", .data = .{ .sessionID = sid, .@"error" = Failure{ .message = @errorName(err), .code = @errorName(err), .category = "Unknown" } } }) catch return;
    publish(a, sid, event);
}

fn start(sid: Text, recover: ?Text) !*Job {
    const job = try std.heap.page_allocator.create(Job);
    errdefer std.heap.page_allocator.destroy(job);
    job.* = .{ .route = undefined, .session = undefined, .id = undefined, .body = undefined, .buffer = undefined, .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    errdefer job.arena.deinit();
    const a = job.arena.allocator();
    job.buffer = try a.alloc(u8, 2 * 1024 * 1024);
    const selected = try selection(a, sid);
    try accounts.refresh(db, a, selected.providerID);
    if (accounts.changed) try loadModels(true);
    const available = try sessionCatalog(a, sid);
    job.workspace.gov = .{ .registry = &registry, .ctx = .{ .db = db, .io = runtimeIo, .models = available.models, .routes = available.routes, .namespace = "decisions-governor" }, .config = govConfig };
    job.workspace.reg = &registry;
    job.workspace.cctx = .{ .db = db, .io = runtimeIo, .models = available.models, .routes = available.routes, .namespace = "context-mode", .interrupted = &job.interrupted };
    job.workspace.intent = try db.query(a, "SELECT coalesce((SELECT body FROM inbox WHERE session=?1 AND ready=1 ORDER BY rowid LIMIT 1),(SELECT body FROM messages WHERE session=?1 AND role='user' ORDER BY rowid DESC LIMIT 1),'')", &.{sid});
    const routed = hostapi.govRoute(&job.workspace.gov.?, a, selected, job.workspace.intent);
    const pick = routed.ref;
    var actual = pick;
    const resolved = available.resolve(pick) catch fallback: {
        actual = selected;
        break :fallback try available.resolve(selected);
    };
    job.usage.model = actual;
    // In-flight calls outlive a catalog rotation.
    job.route = .{ .endpoint = try a.dupeZ(u8, resolved.endpoint), .authorization = if (resolved.authorization) |header| try a.dupe(u8, header) else null, .protocol = resolved.protocol, .modelID = try a.dupe(u8, resolved.modelID) };
    job.session = try a.dupe(u8, sid);
    job.affinity = try db.query(a, "SELECT coalesce((SELECT parent FROM origins WHERE session=?1),?1)", &.{sid});
    job.variant = selected.variant;
    job.overlay = blk: {
        for (available.models) |model| {
            if (eq(model.providerID, actual.providerID) and eq(model.id, actual.id)) break :blk variant_mod.overlayFor(model.variants, selected.variant) orelse .null;
        }
        break :blk .null;
    };
    if (registry.get("goal").active()) job.goal_id = try db.query(a, "SELECT CASE WHEN goal->>'state'=1 THEN goal->>'id' ELSE '' END FROM sessions WHERE id=?", &.{sid});
    job.id = if (recover) |id| try a.dupe(u8, id) else try identifier(a, "msg_", null);
    try db.exec("BEGIN", &.{});
    errdefer rollback();
    const started = if (recover == null) try appendEvent(a, sid, try json(a, .{ .type = "session.execution.started", .data = .{ .sessionID = sid } })) else null;
    const User = struct { id: Text, text: Text, role: Text, event: Text = "", notification: ?Text = null };
    var delivered: std.ArrayList(User) = .empty;
    // A queued prompt starts only at idle. Steers join the next safe step,
    // including a continuation from a completed tool group.
    const steers = try db.query(a, "SELECT count(*) FROM inbox JOIN deliveries USING(id) WHERE session=? AND ready=1 AND mode='steer' AND id NOT IN (SELECT id FROM compact_queue) AND inbox.rowid<coalesce((SELECT min(i.rowid) FROM inbox i JOIN move_queue USING(id) JOIN deliveries USING(id) WHERE session=?1 AND ready=1 AND mode='steer'),9223372036854775807)", &.{sid});
    const countSteers = try std.fmt.parseInt(usize, steers, 10);
    job.compaction = try compact.choose(db, a, sid, recover != null);
    const promote = if (job.compaction != null) @as(usize, 0) else if (countSteers > 0) countSteers else @as(usize, @intFromBool(recover == null));
    for (0..promote) |_| {
        const pending = try db.query(a, "SELECT json_object('id',i.id,'text',body,'role',CASE WHEN i.id IN (SELECT id FROM synthetic_queue) THEN 'synthetic' ELSE 'user' END) FROM inbox i JOIN deliveries USING(id) WHERE session=? AND ready=1 AND i.id NOT IN (SELECT id FROM compact_queue UNION ALL SELECT id FROM move_queue) ORDER BY mode='steer' DESC,i.rowid LIMIT 1", &.{sid});
        var user = try parse(User, a, pending);
        user.event = try appendEvent(a, sid, try json(a, .{ .type = "session.inbox.delivered", .data = .{ .sessionID = sid, .inboxID = user.id, .messageID = user.id } }));
        if (eq(user.role, "synthetic")) {
            const payload = try db.query(a, "SELECT json_patch(json_object('sessionID',?1,'text',?2),extra) FROM queued_inputs WHERE id=?3", &.{ sid, user.text, user.id });
            user.notification = try appendEvent(a, sid, try json(a, .{ .type = "session.synthetic", .data = try parse(std.json.Value, a, payload) }));
        }
        try delivered.append(a, user);
        try db.exec("INSERT INTO messages(id,session,role,body) VALUES(?,?,?,?)", &.{ user.id, sid, user.role, user.text });
        try db.exec("INSERT INTO message_inputs SELECT * FROM queued_inputs WHERE id=?", &.{user.id});
        try db.exec("INSERT INTO message_delivery SELECT id,mode,created FROM deliveries WHERE id=?", &.{user.id});
        try db.exec("DELETE FROM inbox WHERE id=?", &.{user.id});
        if (user.notification != null) continue;
        const text = try a.dupe(u8, user.text[0..@min(user.text.len, 16384)]);
        const count = hostapi.govTitle(&job.workspace.gov.?, a, text, routed.titleMaxChars, routed.titleEnabled);
        if (count > 0) try db.exec("INSERT OR IGNORE INTO savings(session,titles) SELECT id,1 FROM sessions WHERE id=? AND title='New session'", &.{sid});
        if (count > 0) try db.exec("UPDATE sessions SET title=? WHERE id=? AND title='New session'", &.{ text[0..count], sid });
    }
    // Pin the source boundary before the first local continuation. New messages
    // in the original service belong to its own branch after this point.
    try db.exec("UPDATE origins SET cutoff=coalesce((SELECT max(seq) FROM prior WHERE session=?1),-1) WHERE session=?1 AND cutoff IS NULL", &.{sid});
    // The governor/context-mode cap is the working set: model-sized windows
    // make every gateway cache miss re-bill the whole history. The sticky
    // boundary in historyPayload keeps the prefix stable between drops.
    const guest_budget = registry.get("context-mode").run(.{ 0, 262144, routed.historyCap, 0 }) catch 262144;
    const budget = if (guest_budget == 0) @as(u32, 262144) else guest_budget;
    job.workspace.planning = eq(try db.query(a, "SELECT coalesce((SELECT agent FROM origins WHERE session=?),'build')", &.{sid}), "plan");
    const directory = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid});
    try profiles.ensure(runtimeIo, db, a, directory);
    // Count completed calls, not retries. A batch of steers resets the
    // allowance once, before the next request is assembled.
    if (delivered.items.len != 0) try db.exec("DELETE FROM step_counts WHERE session=?", &.{sid});
    const last = try db.query(a,
        \\SELECT (SELECT info->>'steps' FROM profiles JOIN origins ON profiles.id=agent AND profiles.root=(SELECT directory FROM sessions WHERE id=?1) WHERE session=?1) IS NOT NULL AND coalesce((SELECT completed FROM step_counts WHERE session=?1),0)+1 >=
        \\ (SELECT info->>'steps' FROM profiles JOIN origins ON profiles.id=agent AND profiles.root=(SELECT directory FROM sessions WHERE id=?1) WHERE session=?1)
    , &.{sid});
    job.last_step = job.compaction == null and eq(last, "1");
    try mcp.ensure(db, directory);
    const catalog = try catalogFrozen(a, sid, job.workspace.planning, directory);
    const snapshot = if (job.compaction == null) try instructions.snapshot(db, a, sid, true) else "";
    const context = if (job.last_step) try std.mem.concat(a, u8, &.{ snapshot, "\nThis is your last step: tools won't run. Reply with what you did, what's left, and what to do next." }) else snapshot;
    const base_payload = try historyPayload(a, sid, job.route.modelID, budget, catalog, context, modelPromptInfo(a, job.session));
    // The skill-writing nudge rides as a trailing ephemeral user message,
    // never inside the system prefix: mutable fields ahead of the immutable
    // tools+history prefix would bust the provider cache for one reminder.
    const payload = if (job.compaction == null and registry.get("skill-evolution").active()) blk: {
        var sctx = hostapi.Ctx{ .db = db, .io = runtimeIo, .models = models.models, .routes = models.routes, .namespace = "skill-evolution" };
        const pending = hostapi.skillNudgePeek(&sctx, a, sid) catch "";
        // Only at a natural turn boundary (tail is the user's prompt): after
        // tool results a trailing user message reads as an interruption.
        const at_boundary = blk2: {
            const parsed = parse(std.json.Value, a, base_payload) catch break :blk2 false;
            if (parsed != .object) break :blk2 false;
            const messages = parsed.object.get("messages") orelse break :blk2 false;
            if (messages != .array or messages.array.items.len == 0) break :blk2 false;
            const tail = messages.array.items[messages.array.items.len - 1];
            break :blk2 tail == .object and blk3: {
                const role = tail.object.get("role") orelse break :blk3 false;
                break :blk3 role == .string and eq(role.string, "user");
            };
        };
        if (pending.len > 0 and at_boundary) {
            _ = hostapi.skillNudgeTake(&sctx, a, sid) catch "";
            break :blk appendTrailingUser(a, base_payload, pending) catch base_payload;
        }
        break :blk base_payload;
    } else base_payload;

    if (recover == null) try db.exec("INSERT INTO savings(session,dropped) SELECT ?1,max(0,coalesce(sum(length(cast(body AS blob))),0)-(SELECT coalesce(sum(length(cast(json_extract(value,'$.content') AS blob))),0) FROM json_each(?2,'$.messages') WHERE json_extract(value,'$.role')!='tool')) FROM messages WHERE session=?1 ON CONFLICT(session) DO UPDATE SET dropped=dropped+excluded.dropped", &.{ sid, payload });
    const request = if (job.compaction != null) try compact.request(db, a, payload) else payload;
    job.body = try a.dupeZ(u8, try @import("model/wire.zig").request(a, job.route.protocol, request));
    if (recover == null) {
        try db.exec("INSERT INTO claims(session,id) VALUES(?,?)", &.{ sid, job.id });
        // The step's row exists from its start, like the original's Step.Started
        // projection, so a server that dies mid-stream leaves the step in place
        // instead of losing the text the model already streamed.
        try db.exec("INSERT OR IGNORE INTO messages(id,session,role,body) VALUES(?,?,'assistant','')", &.{ job.id, sid });
    }
    if (recover == null) if (job.compaction) |input| {
        try db.exec("INSERT INTO compact_claim VALUES(?,?)", &.{ sid, input });
        try db.exec("DELETE FROM inbox WHERE id=?", &.{input});
    };
    try db.exec("COMMIT", &.{});
    if (started) |event| http.broadcast(event);
    for (delivered.items) |user| {
        http.broadcast(user.event);
        if (user.notification) |event| http.broadcast(event) else emit(a, "session.user.message", sid, user.id, user.text);
    }
    if (job.compaction) |input| {
        publish(a, sid, json(a, .{ .type = "session.inbox.delivered", .data = .{ .sessionID = sid, .inboxID = input } }) catch "{}");
        http.broadcast(json(a, .{ .type = "session.compaction.started", .data = .{ .sessionID = sid, .reason = "manual", .inputID = input } }) catch "{}");
    } else {
        emit(a, "session.step.started", sid, job.id, "");
        emit(a, "session.text.started", sid, job.id, "");
    }
    const thread = std.Thread.spawn(.{}, Job.run, .{job}) catch {
        job.done.store(true, .release);
        http.wake();
        return job;
    };
    thread.detach();
    return job;
}
fn finish(job: *Job) !void {
    if (job.compaction != null) {
        try compact.finish(db, job);
        endExecution(job, job.answer != null and job.answer.?.len > 0 and job.calls.count == 0);
        return;
    }
    browser.cancel(job.session);
    var results: []const agent.Result = &.{};
    var answer = if (job.interrupted.load(.acquire)) null else job.answer;
    if (job.last_step and job.calls.count > 0 and answer != null and answer.?.len == 0) answer = "Tool step limit reached";
    try db.exec("BEGIN", &.{});
    errdefer rollback();
    if (job.interrupted.load(.acquire)) try db.exec("UPDATE inbox SET ready=0 WHERE session=?", &.{job.session});
    // The row exists from the step's start; settle its text now.
    if (answer) |text| try db.exec("INSERT INTO messages(id,session,role,body) VALUES(?,?,'assistant',?) ON CONFLICT(id) DO UPDATE SET body=excluded.body WHERE messages.role='assistant'", &.{ job.id, job.session, text });
    try db.exec("UPDATE sessions SET updated=unixepoch()*1000 WHERE id=?", &.{job.session});
    if (answer != null and job.calls.count > 0 and !job.last_step) {
        results = try recordCalls(job.arena.allocator(), job, answer.?);
        try db.exec("INSERT INTO step_counts VALUES(?,1) ON CONFLICT(session) DO UPDATE SET completed=completed+1", &.{job.session});
    } else try db.exec("DELETE FROM claims WHERE session=?", &.{job.session});
    if (answer != null) {
        try occupancy.record(db, job);
        for (job.workspace.items) |entry| {
            const item = entry orelse continue;
            if (item.change) |change| try turnDiff.record(db, job.id, change);
        }
    }
    var goal_ctx = hostapi.Ctx{ .db = db, .io = runtimeIo, .models = models.models, .routes = models.routes, .namespace = "goal" };
    const exhausted = try hostapi.govCharge(&goal_ctx, &registry, job.arena.allocator(), job.session, job.goal_id, job.usage.total());
    // Preserve tool replies in the transcript, but release the continuation
    // claim before dispatch can spend another step on an exhausted goal.
    if (exhausted and results.len > 0) try db.exec("DELETE FROM claims WHERE session=?", &.{job.session});
    if (job.calls.count == 0 and registry.get("goal").active()) try goalIdle(job, answer);
    const report = if ((results.len == 0 or exhausted) and !job.interrupted.load(.acquire)) try childReport(job, answer) else null;
    try db.exec("COMMIT", &.{});
    const a = job.arena.allocator();
    if (answer != null and job.compaction == null and registry.get("skill-evolution").active()) {
        var sctx = hostapi.Ctx{ .db = db, .io = runtimeIo, .models = models.models, .routes = models.routes, .namespace = "skill-evolution" };
        hostapi.skillNudgeCheck(&sctx, &registry, a, job.session) catch {};
    }
    if (report) |notification| http.broadcast(notification.event);
    if (answer) |text| {
        if (job.sent == 0) emit(a, "session.text.delta", job.session, job.id, text);
        emit(a, "session.text.ended", job.session, job.id, text);
    }
    toolEvents(a, job, results);
    if (answer == null) {
        if (job.interrupted.load(.acquire)) job.failure = .{ .message = "Interrupted" };
        // A step that never produced text leaves no row behind.
        try db.exec("DELETE FROM messages WHERE id=? AND role='assistant' AND body=''", &.{job.id});
        const event = .{ .type = "session.step.failed", .data = .{ .sessionID = job.session, .assistantMessageID = job.id, .@"error" = job.failure } };
        publish(a, job.session, json(a, event) catch return);
        endExecution(job, false);
        return;
    }
    emit(a, "session.step.ended", job.session, job.id, "");
    if (results.len == 0 or exhausted) endExecution(job, true);
}
fn endExecution(job: *Job, ok: bool) void {
    if (job.interrupted.load(.acquire)) return execution(job, "interrupted");
    if (!ok) return execution(job, "failed");
    execution(job, "succeeded");
}
fn execution(job: *Job, comptime kind: Text) void {
    const a = job.arena.allocator();
    const data = if (comptime eq(kind, "failed")) .{ .sessionID = job.session, .@"error" = job.failure } else if (comptime eq(kind, "interrupted")) .{ .sessionID = job.session, .reason = "user" } else .{ .sessionID = job.session };
    publish(a, job.session, json(a, .{ .type = "session.execution." ++ kind, .data = data }) catch return);
}
fn appendEvent(a: Allocator, sid: Text, event: Text) !Text {
    return db.query(a,
        \\INSERT INTO session_log(session,seq,body)
        \\SELECT ?1,n,json_set(?2,'$.seq',n,'$.version',1,'$.aggregateID',?1,
        \\ '$.created',CAST(unixepoch('subsec')*1000 AS INTEGER),'$.id','evt_'||lower(hex(randomblob(16))))
        \\FROM (SELECT coalesce(max(seq)+1,0) n FROM session_log WHERE session=?1) RETURNING body
    , &.{ sid, event });
}
fn publish(a: Allocator, sid: Text, event: Text) void {
    const saved = appendEvent(a, sid, event) catch |err| {
        std.log.err("session log: {t}", .{err});
        return;
    };
    http.broadcast(saved);
}
fn emit(a: Allocator, kind: Text, sid: Text, id: Text, text: Text) void {
    const event = json(a, .{ .type = kind, .data = .{ .sessionID = sid, .messageID = id, .assistantMessageID = id, .text = text, .delta = text } }) catch return;
    if (std.mem.endsWith(u8, kind, ".delta") or eq(kind, "session.user.message")) return http.broadcast(event);
    publish(a, sid, event);
}

const commands = [_]struct { name: Text, description: Text }{
    .{ .name = "goal", .description = "Set a goal or inspect the current objective" },
    .{ .name = "goal-pause", .description = "Pause the current goal" },
    .{ .name = "goal-resume", .description = "Resume the current goal" },
    .{ .name = "goal-complete", .description = "Complete a goal with evidence" },
    .{ .name = "goal-cancel", .description = "Cancel the current goal" },
    .{ .name = "ctx-index", .description = "Add text to this session's search index" },
    .{ .name = "ctx-search", .description = "Search this session's indexed text" },
    .{ .name = "pause_goal", .description = "Pause the active goal" },
    .{ .name = "resume_goal", .description = "Resume the paused goal" },
    .{ .name = "decisions-stats", .description = "Show local context and title statistics" },
};

fn command(a: Allocator, sid: Text, body: Text) !Text {
    const input = try parse(struct { name: Text, text: Text = "" }, a, body);
    const text = std.mem.trim(u8, input.text, " \t\r\n");
    const directory = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid});
    const config = db.query(a, "SELECT config FROM command_templates WHERE root=? AND name=?", &.{ directory, input.name }) catch |err| if (err == error.NotFound) "" else return err;
    if (config.len > 0) {
        const spec = try parse(CommandSpec, a, config);
        if (std.mem.indexOf(u8, spec.template, "!`") != null) return error.Invalid;
        const expanded = try @import("session/commands.zig").expand(a, spec.template, input.text);
        const prompt = try db.query(a, "SELECT json_set(json_remove(?,'$.name'),'$.text',?)", &.{ body, expanded });
        var profile = if (spec.agent) |name| try profiles.select(db, a, directory, name) else null;
        const fork = spec.subagent orelse spec.subtask orelse (profile != null and eq(profile.?.mode, "subagent"));
        if ((fork or spec.model != null) and profile == null) {
            const current = try db.query(a, "SELECT coalesce((SELECT agent FROM origins WHERE session=?),'build')", &.{sid});
            profile = try profiles.select(db, a, directory, current);
            profile.?.model = null;
        }
        if (spec.model) |model| profile.?.model = try commandModel(a, model);
        if (fork) {
            const model = profile.?.model orelse try selection(a, sid);
            _ = try (try sessionCatalog(a, sid)).resolve(model);
            const link = Child{
                .title = spec.description orelse input.name,
                .agent = profile.?.id,
                .parent = sid,
                .model = model,
                .directory = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid}),
                .project = try db.query(a, "SELECT coalesce((SELECT project FROM origins WHERE session=?),'global')", &.{sid}),
            };
            _ = try admitWithProfile(a, try identifier(a, "ses_", null), prompt, null, link);
        } else _ = try admitWithProfile(a, sid, prompt, profile, null);
        return "";
    }
    if (busy(sid) != null) return error.Conflict;
    try db.exec("BEGIN", &.{});
    errdefer rollback();
    const output = try commandResult(a, sid, input.name, text);
    if (eq(input.name, "goal") or eq(input.name, "resume_goal") or eq(input.name, "goal-resume")) {
        const goal = try parse(Goal, a, try goalRequest(a, sid, null));
        if (goal.auto and goal.state == 1 and text.len > 0 and !eq(text, "history") and !std.mem.startsWith(u8, text, "checkpoint ")) try queueGoal(a, sid, goal);
    }
    const id = try identifier(a, "msg_", null);
    try db.exec("INSERT INTO messages(id,session,role,body) VALUES(?,?,'assistant',?)", &.{ id, sid, output });
    try db.exec("COMMIT", &.{});
    emit(a, "session.step.started", sid, id, "");
    emit(a, "session.text.started", sid, id, "");
    emit(a, "session.text.ended", sid, id, output);
    emit(a, "session.step.ended", sid, id, "");
    return json(a, .{ .data = .{ .id = id, .text = output } });
}
fn commandResult(a: Allocator, sid: Text, name: Text, text: Text) anyerror!Text {
    if (eq(name, "pause_goal")) return commandResult(a, sid, "goal-pause", "");
    if (eq(name, "resume_goal")) return commandResult(a, sid, "goal-resume", "");
    if (eq(name, "goal")) {
        for ([_]Text{ "history", "pause", "resume", "cancel", "clear" }) |sub| {
            if (eq(text, sub)) return goalRequest(a, sid, try json(a, .{ .action = sub }));
        }
        for ([_]Text{ "edit", "replace", "checkpoint" }) |sub| {
            if (text.len > sub.len and text[sub.len] == ' ' and std.mem.startsWith(u8, text, sub)) return goalRequest(a, sid, try json(a, .{ .action = sub, .objective = text[sub.len + 1 ..], .evidence = text[sub.len + 1 ..] }));
        }
    }
    for (commands[0..5], 0..) |entry, i| {
        if (!eq(name, entry.name)) continue;
        if (!registry.get("goal").active()) return error.NotFound;
        if (i == 0 and text.len == 0) return goalRequest(a, sid, null);
        const actions = [_]Text{ "create", "pause", "resume", "complete", "cancel" };
        const payload = try json(a, .{ .action = actions[i], .objective = text, .auto = i == 0, .evidence = if (i == 3) text else "" });
        const state = try parse(Goal, a, try goalRequest(a, sid, payload));
        const labels = [_]Text{ "absent", "active", "paused", "complete", "cancelled", "exhausted", "unmet" };
        return fmt(a, "Goal ({s}): {s}", .{ labels[state.state], state.objective });
    }
    if (eq(name, "decisions-stats")) {
        if (!registry.get("decisions-governor").active()) return error.NotFound;
        var gov = hostapi.Governor{ .registry = &registry, .ctx = .{ .db = db, .io = runtimeIo, .models = models.models, .routes = models.routes, .namespace = "decisions-governor" }, .config = govConfig };
        const mc = try db.query(a, "SELECT count(*) FROM messages WHERE session=?", &.{sid});
        return hostapi.govStats(&gov, a, sid, (std.fmt.parseInt(i64, mc, 10) catch 0));
    }
    if (!registry.get("context-mode").active()) return error.NotFound;
    if (text.len == 0) return error.Invalid;
    if (eq(name, "ctx-index")) {
        {
            var c = contextCtx();
            try hostapi.ctxIndex(&c, a, sid, "command", text);
        }
        return "Text indexed in this session.";
    }
    if (eq(name, "ctx-search")) {
        var c = contextCtx();
        return hostapi.ctxSearch(&c, registry.get("context-mode"), a, sid, text, &.{}, 5);
    }
    return error.NotFound;
}

fn pluginCall(a: Allocator, sid: Text, call: agentCall.Wire) !Text {
    const name = call.function.name;
    const args = call.function.arguments;
    if (registry.get("context-mode").active()) {
        if (eq(name, "ctx_stats")) {
            var c = contextCtx();
            return hostapi.ctxMisc(&c, registry.get("context-mode"), a, sid, "stats", .null, .null);
        }
        if (eq(name, "ctx_resume")) {
            var c = contextCtx();
            return hostapi.ctxResume(&c, registry.get("context-mode"), a, sid);
        }
        if (eq(name, "ctx_doctor")) {
            var c = contextCtx();
            return hostapi.ctxMisc(&c, registry.get("context-mode"), a, sid, "doctor", .null, .null);
        }
    }
    if (eq(name, "ctx_search") and registry.get("context-mode").active()) {
        const q = try parse(struct { query: ?Text = null, queries: []const Text = &.{}, limit: u32 = 5 }, a, args);
        var c = contextCtx();
        return hostapi.ctxSearch(&c, registry.get("context-mode"), a, sid, q.query, q.queries, q.limit);
    }
    if (eq(name, "ctx_index") and registry.get("context-mode").active()) {
        const doc = try parse(struct { source: Text, text: Text }, a, args);
        if (doc.text.len == 0 or doc.source.len == 0) return error.Invalid;
        {
            var c = contextCtx();
            try hostapi.ctxIndex(&c, a, sid, doc.source, doc.text);
        }
        return "Indexed";
    }
    if (eq(name, "update_goal") or eq(name, "update_goal_plan") or eq(name, "goal_checkpoint")) {
        const input = try parse(struct { status: Text = "", evidence: Text = "", blocker: Text = "", goal_id: ?Text = null, expected_revision: ?u32 = null, plan: ?std.json.Value = null, plan_ops: ?std.json.Value = null, revisit_evidence: ?Text = null }, a, args);
        const action: Text = if (eq(name, "update_goal_plan")) "plan" else if (eq(name, "goal_checkpoint")) "checkpoint" else if (eq(input.status, "complete") or eq(input.status, "unmet")) input.status else return error.Invalid;
        return goalRequest(a, sid, try json(a, .{ .action = action, .evidence = input.evidence, .blocker = input.blocker, .plan = input.plan, .plan_ops = input.plan_ops, .revisit_evidence = input.revisit_evidence, .goal_id = input.goal_id, .expected_revision = input.expected_revision }));
    }
    if (eq(name, "get_goal_history")) return goalRequest(a, sid, "{\"action\":\"history\"}");
    if (eq(name, "get_goal")) return commandResult(a, sid, "goal", "");
    if (eq(name, "decisions_stats")) return commandResult(a, sid, "decisions-stats", "");
    if ((eq(name, "skill_manage") or eq(name, "skill_view") or eq(name, "skills_list")) and registry.get("skill-evolution").active()) {
        const root = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid});
        var sctx = hostapi.Ctx{ .db = db, .io = runtimeIo, .models = models.models, .routes = models.routes, .namespace = "skill-evolution" };
        if (eq(name, "skills_list")) return hostapi.skillManage(&sctx, &registry, a, root, try parse(std.json.Value, a, "{\"action\":\"list\"}"));
        const input = try parse(struct { action: Text = "", name: Text = "", description: Text = "", content: Text = "", old_string: Text = "", new_string: Text = "", file_path: Text = "", file_content: Text = "" }, a, args);
        const action = if (eq(name, "skill_view")) "view" else input.action;
        return hostapi.skillManage(&sctx, &registry, a, root, try parse(std.json.Value, a, try json(a, .{ .action = action, .name = input.name, .description = input.description, .content = input.content, .old_string = input.old_string, .new_string = input.new_string, .file_path = input.file_path, .file_content = input.file_content })));
    }
    return error.NotFound;
}

// Already inside finish's transaction. Both the index mutation and the next
// claim become durable together. No provider call runs inside this transaction.
fn recordCalls(a: Allocator, job: *Job, answer: Text) ![]const agent.Result {
    const wires = try a.alloc(agentCall.Wire, job.calls.count);
    const results = try a.alloc(agent.Result, job.calls.count);
    for (job.calls.items[0..job.calls.count], 0..) |call, i| {
        wires[i] = call.wire();
        const result = if (job.workspace.items[i]) |item| item.result orelse return error.Invalid else pluginCall(a, job.session, wires[i]) catch |err| switch (err) {
            error.Invalid, error.Conflict, error.NotFound, error.Database => try json(a, .{ .@"error" = @errorName(err) }),
            else => return err,
        };
        var cctx = contextCtx();
        results[i] = .{ .tool_call_id = call.id.items, .content = try hostapi.ctxCondense(&cctx, registry.get("context-mode"), a, job.session, call.name.items, result), .files = if (job.workspace.items[i]) |item| item.files else &.{} };
    }
    const group = agent.Group{ .content = answer, .tool_calls = wires };
    const next = try identifier(a, "msg_", null);
    try db.exec("INSERT INTO spans(message,request,replies,reasoning) VALUES(?,?,?,nullif(?,''))", &.{ job.id, try json(a, group), try json(a, results), job.reasoning });
    try db.exec("UPDATE claims SET id=? WHERE session=?", &.{ next, job.session });
    try db.exec("DELETE FROM attempts WHERE session=?", &.{job.session});
    return results;
}
fn toolEvents(a: Allocator, job: *Job, results: []const agent.Result) void {
    for (results, 0..) |result, i| {
        const call = job.calls.items[i].wire();
        const input = parse(std.json.Value, a, call.function.arguments) catch .null;
        const started = .{ .sessionID = job.session, .assistantMessageID = job.id, .id = call.id, .name = call.function.name, .input = input };
        publish(a, job.session, json(a, .{ .type = "session.tool.called", .data = started }) catch continue);
        const failed = std.mem.startsWith(u8, result.content, "{\"error\":");
        const data = .{ .sessionID = job.session, .assistantMessageID = job.id, .id = call.id, .name = call.function.name, .content = .{.{ .type = "text", .text = result.content }}, .@"error" = if (failed) result.content else null };
        publish(a, job.session, json(a, .{ .type = if (failed) "session.tool.failed" else "session.tool.success", .data = data }) catch continue);
    }
}

fn queueGoal(a: Allocator, sid: Text, goal: Goal) !void {
    const prompt = try fmt(a, "Continue your goal: {s}. Check get_goal for the current plan. Use update_goal with evidence when complete or a blocker if unable to continue.", .{goal.objective});
    const id = try identifier(a, "msg_", null);
    try db.exec("INSERT INTO inbox(id,session,body,ready) SELECT ?,?,?,1 WHERE NOT EXISTS(SELECT 1 FROM inbox WHERE session=?)", &.{ id, sid, prompt, sid });
    try db.exec("INSERT INTO deliveries(id,mode) SELECT id,'queue' FROM inbox WHERE id=?", &.{id});
    wake = true;
}
fn goalIdle(job: *Job, answer: ?Text) !void {
    const a = job.arena.allocator();
    const goal = try parse(Goal, a, try goalRequest(a, job.session, null));
    if (!goal.auto or goal.state != 1) return;
    if (answer == null) {
        _ = try goalRequest(a, job.session, "{\"action\":\"pause\"}");
        return;
    }
    const progress = try db.query(a, "SELECT EXISTS(SELECT 1 FROM spans JOIN messages ON messages.id=spans.message WHERE session=?1 AND messages.rowid>(SELECT max(rowid) FROM messages WHERE session=?1 AND role='user'))", &.{job.session});
    const advanced = try goalRequest(a, job.session, try json(a, .{ .action = "advance", .progress = eq(progress, "1") }));
    const next = try parse(Goal, a, advanced);
    if (next.state == 1) try queueGoal(a, job.session, next);
}

const Notification = struct { event: Text, response: Text };
const Synthetic = struct {
    id: ?Text = null,
    text: Text,
    description: ?Text = null,
    metadata: ?std.json.Value = null,
    delivery: Delivery = .steer,
    @"resume": bool = true,
};
fn synthetic(a: Allocator, sid: Text, body: Text) !Text {
    const input = try parse(Synthetic, a, body);
    const id = try identifier(a, "msg_", input.id);
    if (try admitted(a, sid, id, "synthetic")) |saved| return saved;
    if (input.metadata) |meta| if (meta != .object) return error.Invalid;
    try db.exec("BEGIN", &.{});
    errdefer rollback();
    const notification = try enqueueSynthetic(a, sid, id, input);
    try db.exec("COMMIT", &.{});
    http.broadcast(notification.event);
    wake = true;
    return notification.response;
}
// Admission shares the transaction with the child's terminal claim release.
fn enqueueSynthetic(a: Allocator, sid: Text, id: Text, input: Synthetic) !Notification {
    const extra = try std.json.Stringify.valueAlloc(a, .{ .description = input.description, .metadata = input.metadata }, .{ .emit_null_optional_fields = false });
    try db.exec("INSERT INTO inbox(id,session,body,ready) VALUES(?1,?2,?3,?4='1' AND NOT EXISTS(SELECT 1 FROM properties WHERE session=?2 AND staged IS NOT NULL))", &.{ id, sid, input.text, if (input.@"resume") "1" else "0" });
    try db.exec("INSERT INTO synthetic_queue VALUES(?)", &.{id});
    try db.exec("INSERT INTO queued_inputs VALUES(?,?,NULL)", &.{ id, extra });
    const created = try db.query(a, "INSERT INTO deliveries(id,mode) VALUES(?,?) RETURNING created", &.{ id, @tagName(input.delivery) });
    const payload = try db.query(a, "SELECT json_patch(json_object('text',?),?)", &.{ input.text, extra });
    const item = .{ .type = "synthetic", .delivery = input.delivery, .payload = try parse(std.json.Value, a, payload) };
    const event = try appendEvent(a, sid, try json(a, .{ .type = "session.inbox.enqueued", .data = .{ .sessionID = sid, .inboxID = id, .item = item } }));
    const response = try json(a, .{ .data = .{ .id = id, .sessionID = sid, .type = item.type, .delivery = item.delivery, .payload = item.payload, .time = .{ .created = try std.fmt.parseInt(i64, created, 10) } } });
    return .{ .event = event, .response = response };
}
fn childReport(job: *Job, answer: ?Text) !?Notification {
    const a = job.arena.allocator();
    const parent = db.query(a, "SELECT parent FROM linked_children WHERE child=? AND NOT EXISTS(SELECT 1 FROM inbox WHERE session=child AND ready=1)", &.{job.session}) catch |err| if (err == error.NotFound) return null else return err;
    const state: Text = if (answer != null) "completed" else "error";
    const label = try db.query(a, "SELECT title FROM sessions WHERE id=?", &.{job.session});
    const agentName = try db.query(a, "SELECT agent FROM origins WHERE session=?", &.{job.session});
    const text = try fmt(a, "<background-result kind=\"subagent\" sessionID=\"{s}\" state=\"{s}\">\n{s}\n</background-result>", .{ job.session, state, answer orelse job.failure.message });
    const metadata = try parse(std.json.Value, a, try json(a, .{ .source = "subagent", .childID = job.session, .agent = agentName, .state = state }));
    return try enqueueSynthetic(a, parent, try identifier(a, "msg_", null), .{ .text = text, .description = label, .metadata = metadata });
}

fn admitted(a: Allocator, sid: Text, id: Text, kind: Text) !?Text {
    const previous = db.query(a,
        \\SELECT json_object('data',json_object('id',id,'sessionID',session,'type',role,'delivery',mode,
        \\ 'payload',json_patch(json_object('text',body),coalesce(extra,'{}')),'time',json_object('created',created))) FROM (
        \\ SELECT id,session,CASE WHEN id IN (SELECT id FROM synthetic_queue) THEN 'synthetic' WHEN id IN (SELECT id FROM move_queue) THEN 'move' WHEN id IN (SELECT id FROM compact_queue) THEN 'compaction' ELSE 'user' END role,body,mode,created,extra
        \\ FROM inbox JOIN deliveries USING(id) LEFT JOIN queued_inputs USING(id) WHERE id=?1
        \\ UNION ALL SELECT id,session,role,body,coalesce(mode,'steer'),coalesce(message_delivery.created,messages.created),extra FROM messages LEFT JOIN message_inputs USING(id) LEFT JOIN message_delivery USING(id) WHERE id=?1
        \\ UNION ALL SELECT id,session,role,data->>'text','steer',created,data FROM prior WHERE id=?1
        \\ )
    , &.{id}) catch |err| if (err == error.NotFound) "" else return err;
    if (previous.len != 0) {
        const saved = try parse(struct { data: struct { sessionID: Text, type: Text } }, a, previous);
        if (!eq(saved.data.sessionID, sid) or !eq(saved.data.type, kind)) return error.Conflict;
        return previous;
    }
    return null;
}

fn shellReport(a: Allocator, sid: Text, id: Text, status: Text, output: Text) !void {
    const text = try fmt(a, "<background-result kind=\"shell\" id=\"{s}\" state=\"{s}\">\n{s}\n</background-result>", .{ id, status, output });
    const metadata = try parse(std.json.Value, a, try json(a, .{ .source = "shell", .shellID = id, .state = status }));
    try db.exec("BEGIN", &.{});
    errdefer rollback();
    const report = try enqueueSynthetic(a, sid, try identifier(a, "msg_", null), .{ .text = text, .description = "Background shell", .metadata = metadata });
    try db.exec("COMMIT", &.{});
    http.broadcast(report.event);
    wake = true;
}

fn enqueueMove(a: Allocator, sid: Text, body: Text) !Text {
    const move = try parse(struct { directory: Text, delivery: Delivery = .steer }, a, body);
    if (!std.fs.path.isAbsolute(move.directory) or std.mem.indexOfScalar(u8, move.directory, 0) != null) return error.Invalid;
    const target = try std.Io.Dir.openDirAbsolute(runtimeIo, move.directory, .{});
    target.close(runtimeIo);
    const id = try identifier(a, "msg_", null);
    const project = try db.query(a, "SELECT coalesce((SELECT project FROM origins JOIN sessions ON session=id WHERE directory=? AND project IS NOT NULL LIMIT 1),'global')", &.{move.directory});
    const payload = .{ .location = .{ .directory = move.directory }, .projectID = project };
    try db.exec("BEGIN", &.{});
    errdefer rollback();
    try db.exec("INSERT INTO inbox VALUES(?,?,?,1)", &.{ id, sid, try json(a, payload) });
    try db.exec("INSERT INTO deliveries(id,mode) VALUES(?,?)", &.{ id, @tagName(move.delivery) });
    try db.exec("INSERT INTO move_queue VALUES(?,?)", &.{ id, move.directory });
    const item = .{ .type = "move", .delivery = move.delivery, .payload = payload };
    const event = try appendEvent(a, sid, try json(a, .{ .type = "session.inbox.enqueued", .data = .{ .sessionID = sid, .inboxID = id, .item = item } }));
    try db.exec("COMMIT", &.{});
    http.broadcast(event);
    wake = true;
    if (idleExceptInbox(sid)) _ = try deliverMoves(a, sid, false);
    return "";
}
fn idleExceptInbox(sid: Text) bool {
    if (busy(sid) != null) return false;
    var buf: [64]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&buf);
    const active = db.query(scratch.allocator(), "SELECT EXISTS(SELECT 1 FROM claims WHERE session=?)", &.{sid}) catch return false;
    return eq(active, "0");
}
// A move is a control boundary, not model input. Queued moves must wait for
// the current execution to end, including any tool-result continuation.
fn deliverMoves(a: Allocator, sid: Text, continuing: bool) !bool {
    while (true) {
        const raw = db.query(a,
            \\SELECT json_object('id',i.id,'directory',m.directory,'project',CASE WHEN m.id IS NOT NULL THEN i.body->>'projectID' END)
            \\FROM inbox i JOIN deliveries USING(id) LEFT JOIN move_queue m USING(id)
            \\WHERE session=? AND ready=1 AND (mode='steer' OR ?='idle') ORDER BY mode='steer' DESC,i.rowid LIMIT 1
        , &.{ sid, if (continuing) "step" else "idle" }) catch |err| if (err == error.NotFound) return false else return err;
        const move = try parse(struct { id: Text, directory: ?Text, project: ?Text }, a, raw);
        const directory = move.directory orelse return true;
        const project = move.project orelse return error.Invalid;
        try db.exec("BEGIN", &.{});
        errdefer rollback();
        try db.exec("UPDATE sessions SET directory=?,updated=unixepoch()*1000 WHERE id=?", &.{ directory, sid });
        try db.exec("UPDATE origins SET project=?,workspace=NULL WHERE session=?", &.{ project, sid });
        try db.exec("DELETE FROM inbox WHERE id=?", &.{move.id});
        const delivered = try appendEvent(a, sid, try json(a, .{ .type = "session.inbox.delivered", .data = .{ .sessionID = sid, .inboxID = move.id } }));
        const moved = try appendEvent(a, sid, try json(a, .{ .type = "session.moved", .data = .{ .sessionID = sid, .location = .{ .directory = directory }, .projectID = project } }));
        try db.exec("COMMIT", &.{});
        http.broadcast(delivered);
        http.broadcast(moved);
    }
}

const HistoryRow = struct { seq: i64, used: i64 };
const HistoryStats = struct { newest: i64, window: i64, total: i64 };

fn historyStats(rows: []const HistoryRow, boundary: i64) HistoryStats {
    var stats: HistoryStats = .{ .newest = std.math.minInt(i64), .window = 0, .total = 0 };
    for (rows) |row| {
        stats.newest = @max(stats.newest, row.seq);
        stats.total = @max(stats.total, row.used);
        if (row.seq >= boundary) stats.window = @max(stats.window, row.used);
    }
    return stats;
}

fn historySizing(a: Allocator, sid: Text, msg_floor: i64) ![]HistoryRow {
    const sized_rows = try db.query(a,
        \\WITH old AS MATERIALIZED (
        \\ SELECT seq,role,id,data FROM prior WHERE session=?1 AND NOT EXISTS(SELECT 1 FROM messages WHERE session=?1 AND role='compaction') AND role IN ('assistant','user') ORDER BY seq DESC LIMIT 100
        \\), source AS (
        \\ SELECT seq,role,data,CASE WHEN EXISTS(SELECT 1 FROM prior_parts WHERE message_id=old.id)
        \\ THEN (SELECT json_group_array(json(data)) FROM (SELECT data FROM prior_parts WHERE message_id=old.id ORDER BY ordinal))
        \\ ELSE data->'content' END AS parts FROM old
        \\), recent AS (
        \\ SELECT m.rowid AS seq,CASE WHEN m.role='assistant' THEN 'assistant' ELSE 'user' END AS role,m.body,s.request,s.replies,m.id AS mid
        \\ FROM messages m LEFT JOIN spans s ON m.id=s.message WHERE m.session=?1 AND m.rowid>=?2 AND m.rowid>=coalesce((SELECT max(rowid) FROM messages WHERE session=?1 AND role='compaction'),0)
        \\ UNION ALL
        \\ SELECT seq-max(seq) OVER()-1,role,coalesce(data->>'text',
        \\ (SELECT group_concat(value->>'text',char(10)) FROM json_each(parts) WHERE value->>'type'='text'),''),
        \\ CASE WHEN EXISTS(SELECT 1 FROM json_each(parts) WHERE value->>'type'='tool') THEN
        \\ json_object('role','assistant','content',coalesce((SELECT group_concat(value->>'text',char(10)) FROM json_each(parts) WHERE value->>'type'='text'),''),
        \\ 'tool_calls',json((SELECT json_group_array(json_object('type','function','id',value->>'id','function',
        \\ json_object('name',value->>'name','arguments',coalesce(value->>'$.state.input','{}')))) FROM json_each(parts) WHERE value->>'type'='tool'))) END,
        \\ (SELECT json_group_array(json_object('role','tool','tool_call_id',value->>'id','content',
        \\ coalesce(value->>'$.state.content',value->>'$.state.error','Interrupted'))) FROM json_each(parts) WHERE value->>'type'='tool'),null
        \\ FROM source
        \\), sized AS (
        \\ SELECT *,sum(length(cast(coalesce(request,(SELECT json_object('role',role,'content',json(content)) FROM message_inputs WHERE id=mid AND content IS NOT NULL),json_object('role',role,'content',body)) AS blob))+coalesce(length(cast(replies AS blob)),0)) OVER(ORDER BY seq DESC) AS used,
        \\ sum(coalesce((SELECT length(cast(content AS blob)) FROM message_inputs WHERE id=mid),0)) OVER(ORDER BY seq DESC) AS media_used
        \\ FROM recent
        \\)
        \\SELECT json_group_array(json_object('seq',seq,'used',used)) FROM sized
    , &.{ sid, try fmt(a, "{d}", .{msg_floor}) });
    return parse([]HistoryRow, a, sized_rows);
}

fn appendTrailingUser(a: Allocator, payload: Text, text: Text) !Text {
    var parsed = try parse(std.json.Value, a, payload);
    if (parsed != .object) return payload;
    const messages = parsed.object.getPtr("messages") orelse return payload;
    if (messages.* != .array) return payload;
    var entry: std.json.ObjectMap = .empty;
    try entry.put(a, "role", .{ .string = "user" });
    try entry.put(a, "content", .{ .string = text });
    try messages.*.array.append(.{ .object = entry });
    return try json(a, parsed);
}

/// The environment block the original renders into the system prompt.
fn environmentBlock(a: Allocator, sid: Text) !Text {
    const directory = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid});
    const git_path = try std.fs.path.join(a, &.{ directory, ".git" });
    const is_git = (std.Io.Dir.cwd().statFile(runtimeIo, git_path, .{}) catch null) != null;
    return std.fmt.allocPrint(a, "Here is some useful information about the environment you are running in:\n<env>\n  Working directory: {s}\n  Workspace root folder: {s}\n  Is directory a git repo: {s}\n  Platform: {s}\n  Prefer /tmp/opencode over generic system temporary directories such as /tmp; it is pre-created and approved for external access.\n</env>\nWhen you create a worktree outside the current working directory and intend to use it as your primary working directory, consider using `execute` to call `tools.opencode.session.move` and make the worktree the session's working directory.", .{ directory, directory, if (is_git) "yes" else "no", @tagName(@import("builtin").os.tag) });
}

fn historyPayload(a: Allocator, sid: Text, model_id: Text, budget: u32, catalog: Text, context: Text, model: agent.ModelInfo) !Text {
    const env_block = try environmentBlock(a, sid);
    const system_default = try std.fmt.allocPrint(a, "{s}\n{s}", .{ try agent.systemPrompt(a, catalog, model), env_block });
    // Sticky window: the oldest included seq advances only when the window
    // exceeds the budget, and then only to ~50% of it, so consecutive
    // requests keep an identical prefix instead of sliding per step.
    var boundary: i64 = -9223372036854775807;
    {
        const eff: i64 = @min(3000000, @max(@as(i64, budget), 65536));
        const stored = db.query(a, "SELECT coalesce(window_seq,-9223372036854775807) FROM origins WHERE session=?", &.{sid}) catch |err| if (err == error.NotFound) "-9223372036854775807" else return err;
        boundary = try std.fmt.parseInt(i64, stored, 10);
        // Once a boundary is persisted the window is all that matters, so the
        // sizing scan starts there instead of walking the whole session each
        // step. A full scan runs again only when the boundary is missing or
        // looks stale after a revert reused rowids.
        var rows = try historySizing(a, sid, @max(boundary, 0));
        var stats = historyStats(rows, boundary);
        if (boundary != -9223372036854775807 and (rows.len == 0 or boundary > stats.newest)) {
            boundary = -9223372036854775807;
            rows = try historySizing(a, sid, 0);
            stats = historyStats(rows, boundary);
        }
        if (boundary != -9223372036854775807 and stats.window < @divTrunc(eff, 4)) {
            boundary = -9223372036854775807;
            rows = try historySizing(a, sid, 0);
            stats = historyStats(rows, boundary);
        }
        if (stats.window > eff) {
            const target = @divTrunc(eff, 2);
            var next: ?i64 = null;
            for (rows) |row| if (row.used <= target) {
                next = @min(next orelse row.seq, row.seq);
            };
            if (next == null) for (rows) |row| if (row.used <= eff) {
                next = @min(next orelse row.seq, row.seq);
            };
            const advanced = next orelse stats.newest;
            if (advanced != boundary) {
                try db.exec("UPDATE origins SET window_seq=? WHERE session=?", &.{ try fmt(a, "{d}", .{advanced}), sid });
                boundary = advanced;
            }
        }
    }
    return db.query(a,
        \\WITH old AS MATERIALIZED (
        \\ SELECT seq,role,id,data FROM prior WHERE session=?1 AND NOT EXISTS(SELECT 1 FROM messages WHERE session=?1 AND role='compaction') AND role IN ('assistant','user') ORDER BY seq DESC LIMIT 100
        \\), source AS (
        \\ SELECT seq,role,data,CASE WHEN EXISTS(SELECT 1 FROM prior_parts WHERE message_id=old.id)
        \\ THEN (SELECT json_group_array(json(data)) FROM (SELECT data FROM prior_parts WHERE message_id=old.id ORDER BY ordinal))
        \\ ELSE data->'content' END AS parts FROM old
        \\), recent AS (
        \\ SELECT m.rowid AS seq,CASE WHEN m.role='assistant' THEN 'assistant' ELSE 'user' END AS role,m.body,s.request,s.replies,m.id AS mid
        \\ FROM messages m LEFT JOIN spans s ON m.id=s.message WHERE m.session=?1 AND m.rowid>=?8 AND m.rowid>=coalesce((SELECT max(rowid) FROM messages WHERE session=?1 AND role='compaction'),0)
        \\ UNION ALL
        \\ SELECT seq-max(seq) OVER()-1,role,coalesce(data->>'text',
        \\ (SELECT group_concat(value->>'text',char(10)) FROM json_each(parts) WHERE value->>'type'='text'),''),
        \\ CASE WHEN EXISTS(SELECT 1 FROM json_each(parts) WHERE value->>'type'='tool') THEN
        \\ json_object('role','assistant','content',coalesce((SELECT group_concat(value->>'text',char(10)) FROM json_each(parts) WHERE value->>'type'='text'),''),
        \\ 'tool_calls',json((SELECT json_group_array(json_object('type','function','id',value->>'id','function',
        \\ json_object('name',value->>'name','arguments',coalesce(value->>'$.state.input','{}')))) FROM json_each(parts) WHERE value->>'type'='tool'))) END,
        \\ (SELECT json_group_array(json_object('role','tool','tool_call_id',value->>'id','content',
        \\ coalesce(value->>'$.state.content',value->>'$.state.error','Interrupted'))) FROM json_each(parts) WHERE value->>'type'='tool'),null
        \\ FROM source
        \\), sized AS (
        \\ SELECT *,sum(coalesce((SELECT length(cast(content AS blob)) FROM message_inputs WHERE id=mid),0)+coalesce((SELECT sum(length(g.value->>'uri')) FROM json_each(replies) f,json_each(coalesce(f.value->'$.files','[]')) g),0)) OVER(ORDER BY seq DESC) AS media_used
        \\ FROM recent
        \\), entries AS (
        \\ SELECT -9223372036854775807 AS seq,-1 AS position,json_object('role','system','content',coalesce(info->>'system',?6)) AS entry
        \\ FROM profiles JOIN origins ON profiles.id=agent AND profiles.root=(SELECT directory FROM sessions WHERE id=?1) WHERE session=?1 AND (info->>'system' IS NOT NULL OR agent IN ('build','plan'))
        \\ UNION ALL SELECT -9223372036854775806 AS seq,0 AS position,json_object('role','system','content',?5) AS entry WHERE ?5!=''
        \\ UNION ALL SELECT seq,0 AS position,coalesce(request,(SELECT json_object('role',role,'content',json(content)) FROM message_inputs WHERE id=mid AND content IS NOT NULL),json_object('role',role,'content',body)) AS entry FROM sized WHERE seq>=?7 AND media_used<=29360128
        \\ UNION ALL SELECT seq,part.key+1,json_remove(part.value,'$.files') FROM sized,json_each(replies) AS part WHERE seq>=?7 AND media_used<=29360128
        \\ UNION ALL SELECT seq,part.key+2,json_object('role','user','content',json((SELECT json_group_array(json(json_object('type','image_url','image_url',json_object('url',f.value->>'uri')))) FROM json_each(coalesce(part.value->'$.files','[]')) f WHERE f.value->>'mime' LIKE 'image/%'))) FROM sized,json_each(replies) AS part WHERE seq>=?7 AND media_used<=29360128 AND json_array_length(coalesce(part.value->'$.files','[]'))>0
        \\)
        \\SELECT json_patch(json_object('model',?2,'stream',json('true'),'messages',json_group_array(json(entry))),
        \\ CASE WHEN json_array_length(?4)>0 THEN json_object('tools',json(?4)) ELSE '{}' END)
        \\FROM (SELECT * FROM entries ORDER BY seq,position)
    , &.{ sid, model_id, try fmt(a, "{d}", .{@min(3000000, @max(budget, 65536))}), catalog, context, system_default, try fmt(a, "{d}", .{boundary}), try fmt(a, "{d}", .{@max(boundary, 0)}) });
}

fn insertSession(a: Allocator, sid: Text, title: Text, directory: Text, project: Text, parent_id: ?Text, agent_id: Text, model: Catalog.Ref) !Text {
    try db.exec("INSERT INTO sessions(id,title,directory) VALUES(?,?,?) ON CONFLICT(id) DO NOTHING", &.{ sid, title, directory });
    try db.exec("INSERT INTO origins(session,agent,parent,project,workspace) VALUES(?,?,nullif(?,''),?,(SELECT workspace FROM origins WHERE session=?))", &.{ sid, agent_id, parent_id orelse "", project, parent_id orelse "" });
    if (parent_id) |parent| try db.exec("INSERT INTO linked_children VALUES(?,?)", &.{ sid, parent });
    try db.exec("INSERT OR IGNORE INTO selections VALUES(?,?)", &.{ sid, try json(a, model) });
    return appendEvent(a, sid, try json(a, .{ .type = "session.created", .data = .{ .sessionID = sid, .projectID = project, .parentID = parent_id, .location = .{ .directory = directory }, .slug = sid, .title = title, .agent = agent_id, .model = model } }));
}

const Child = struct { parent: Text, title: Text, agent: Text, directory: Text, project: Text, model: Catalog.Ref };
const CommandSpec = struct {
    template: Text,
    description: ?Text = null,
    agent: ?Text = null,
    model: ?std.json.Value = null,
    subagent: ?bool = null,
    subtask: ?bool = null,
};
fn requestCatalog(a: Allocator, req: http.Request) !Catalog {
    return models.scoped(runtimeIo, a, db, try files.directory(a, req));
}
fn sessionCatalog(a: Allocator, sid: Text) !Catalog {
    const directory = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid});
    return models.scoped(runtimeIo, a, db, directory);
}
fn locationModel(a: Allocator, directory: Text) !Catalog.Ref {
    if (std.c.getenv("ZIG_MODEL") != null or std.c.getenv("ZIG_CHAT_URL") != null) return models.default;
    const raw = try db.query(a, "SELECT coalesce(model,'null') FROM loaded_roots WHERE root=?", &.{directory});
    if (eq(raw, "null")) return models.default;
    return commandModel(a, try parse(std.json.Value, a, raw));
}

fn commandModel(a: Allocator, value: std.json.Value) !Catalog.Ref {
    if (value == .object) {
        const explicit = try parse(struct { providerID: Text, model: ?Text = null, id: ?Text = null }, a, try json(a, value));
        return .{ .providerID = explicit.providerID, .id = explicit.model orelse explicit.id orelse return error.Invalid };
    }
    if (value != .string) return error.Invalid;
    const name = value.string[0 .. std.mem.indexOfScalar(u8, value.string, '#') orelse value.string.len];
    const split = std.mem.indexOfScalar(u8, name, '/') orelse return error.Invalid;
    if (split == 0 or split + 1 == name.len) return error.Invalid;
    return .{ .providerID = name[0..split], .id = name[split + 1 ..] };
}

// Rune uses a deliberately incomplete state request to discover browser support.
fn rpcError(a: Allocator, req: http.Request, kind: Text, message: Text) !Text {
    const internal = eq(kind, "rpc.internal");
    const tag: Text = if (internal) "RpcInternalError" else "RpcError";
    req.reply(if (internal) 500 else 400, try json(a, .{ ._tag = tag, .type = kind, .message = message }));
    return error.Deferred;
}
