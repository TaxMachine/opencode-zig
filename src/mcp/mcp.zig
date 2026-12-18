const std = @import("std");
const discovery = @import("../store/discovery.zig");
const http = @import("../net/http.zig");
const Db = @import("../store/database.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const heap = std.heap.page_allocator;
const c = @cImport({
    @cUndef("_FORTIFY_SOURCE");
    @cInclude("poll.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});
const Config = struct {
    type: Text,
    command: []const Text = &.{},
    cwd: ?Text = null,
    pool: bool = false,
    environment: Value = .null,
    headers: Value = .null,
    url: ?Text = null,
    disabled: bool = false,
    enabled: bool = true,
    protocol: Text = "auto",
};
const Server = struct {
    name: Text,
    config: Config,
    disabled: std.atomic.Value(bool),
    source: ?*Server = null,
    restricted: bool = false,
    owned: ?std.heap.ArenaAllocator = null,
};
var servers: []Server = &.{};
var config_arena = std.heap.ArenaAllocator.init(heap);
var locations: std.StringHashMapUnmanaged(std.ArrayList(*Server)) = .empty;
var runtime: std.Io = undefined;
var idle: i64 = 90;
const mutex = std.Io.Mutex;
var poolLock: mutex = .init;
var slots: [16]Slot = @splat(.{});
fn eq(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}
fn json(a: Allocator, data: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, data, .{});
}
fn parse(comptime T: type, a: Allocator, text: Text) !T {
    return std.json.parseFromSliceLeaky(T, a, text, .{ .ignore_unknown_fields = true });
}
fn value(v: Value, key: Text) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
fn expand(a: Allocator, text: Text) !Text {
    if (std.mem.startsWith(u8, text, "{env:") and std.mem.endsWith(u8, text, "}")) return discovery.env(try a.dupeZ(u8, text[5 .. text.len - 1])) orelse error.MissingVariable;
    return text;
}
pub fn init(io: std.Io, a: Allocator, db: Db) !void {
    runtime = io;
    if (discovery.env("ZIG_MCP_IDLE_SECONDS")) |v| idle = std.math.clamp(try std.fmt.parseInt(i64, v, 10), 1, 3600);
    _ = a;
    try reload(db);
}

// Only the HTTP loop installs configurations. Slots borrow their server
// until the last worker releases it, including workers waiting on a slot.
pub fn reload(db: Db) !void {
    var next = std.heap.ArenaAllocator.init(heap);
    errdefer next.deinit();
    var scratch = std.heap.ArenaAllocator.init(heap);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const doc = try discovery.config(runtime, tmp, db);
    const replacement = try parseServers(db, next.allocator(), tmp, doc, false);
    poolLock.lockUncancelable(runtime);
    defer poolLock.unlock(runtime);
    for (&slots) |*slot| if (slot.users != 0) return error.Conflict;
    for (&slots) |*slot| {
        if (slot.server == null) continue;
        slot.close();
        heap.free(slot.key);
        slot.* = .{};
    }
    var roots = locations.valueIterator();
    while (roots.next()) |entries| {
        for (entries.items) |entry| if (entry.owned) |arena| arena.deinit();
    }
    config_arena.deinit();
    config_arena = next;
    locations = .empty;
    servers = replacement;
}

pub fn ensure(db: Db, root: Text) !void {
    if (locations.contains(root)) return;
    var scratch = std.heap.ArenaAllocator.init(heap);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const doc = try discovery.mergeProject(runtime, tmp, db, root, "{}");
    const a = config_arena.allocator();
    const local: []Server = if (eq(doc, "{}")) &.{} else try parseServers(db, a, tmp, doc, true);
    // Every location owns its switches. Only the transport identity is shared
    // for global servers that opt into pooling with a fixed working directory.
    var entries: std.ArrayList(Server) = .empty;
    try entries.appendSlice(a, local);
    for (servers) |*original| {
        if (findIn(local, original.name) != null) continue;
        var item = original.*;
        if (item.config.pool and item.config.cwd != null) item.source = original;
        try entries.append(a, item);
    }
    poolLock.lockUncancelable(runtime);
    defer poolLock.unlock(runtime);
    var pointers: std.ArrayList(*Server) = .empty;
    for (entries.items) |*item| try pointers.append(a, item);
    try locations.put(a, try a.dupe(u8, root), pointers);
}

fn parseServers(db: Db, a: Allocator, tmp: Allocator, config: Text, project: bool) ![]Server {
    const raw = try db.query(tmp, "SELECT json_patch(json_remove(coalesce(json_extract(?1,'$.mcp'),'{}'),'$.servers'),coalesce(json_extract(?1,'$.mcp.servers'),'{}'))", &.{config});
    const entries = try parse(Value, tmp, raw);
    if (entries != .object) return &.{};
    var list: std.ArrayList(Server) = .empty;
    var it = entries.object.iterator();
    while (it.next()) |entry| {
        const raw_entry = try json(a, entry.value_ptr.*);
        var settings = parse(Config, a, raw_entry) catch {
            if (!project) continue;
            // An explicit disabled override can omit the command and type.
            const original = findIn(servers, entry.key_ptr.*) orelse continue;
            var inherited = original.config;
            const enabled = value(entry.value_ptr.*, "enabled");
            const disabled = value(entry.value_ptr.*, "disabled");
            if (enabled != .bool and disabled != .bool) continue;
            inherited.disabled = (enabled == .bool and !enabled.bool) or (disabled == .bool and disabled.bool);
            inherited.enabled = !inherited.disabled;
            try list.append(a, .{ .name = original.name, .config = inherited, .disabled = .init(inherited.disabled) });
            continue;
        };
        const restricted = project and std.mem.indexOf(u8, raw_entry, "{env:") != null;
        if (restricted) settings.disabled = true;
        if (!eq(settings.type, "local") and !eq(settings.type, "remote")) continue;
        try list.append(a, .{ .name = try a.dupe(u8, entry.key_ptr.*), .config = settings, .restricted = restricted, .disabled = .init(settings.disabled or !settings.enabled) });
    }
    return list.items;
}
fn findIn(entries: []Server, name: Text) ?*Server {
    for (entries) |*item| if (eq(item.name, name)) return item;
    return null;
}
fn find(root: Text, name: Text) ?*Server {
    const entries = locations.get(root) orelse return null;
    for (entries.items) |entry| if (eq(entry.name, name)) return entry;
    return null;
}
pub fn names(a: Allocator, root: Text) !Text {
    var list: std.ArrayList(Text) = .empty;
    for ((locations.get(root) orelse return error.NotFound).items) |server| if (!server.disabled.load(.acquire)) {
        try list.append(a, server.name);
    };
    try list.appendSlice(a, try @import("client_mcp.zig").names(a, root));
    // The server list lands in a tool description inside the cached prefix;
    // keep its bytes deterministic regardless of connection order.
    std.mem.sort(Text, list.items, {}, struct {
        fn less(_: void, x: Text, y: Text) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    return std.mem.join(a, ", ", list.items);
}
pub fn serverList(a: Allocator, root: Text) !Text {
    var entries: std.ArrayList(struct { name: Text, status: struct { status: Text, @"error": ?Text = null } }) = .empty;
    poolLock.lockUncancelable(runtime);
    defer poolLock.unlock(runtime);
    for ((locations.get(root) orelse return error.NotFound).items) |server| {
        const state: Text = if (server.disabled.load(.acquire)) "disabled" else for (&slots) |*slot| {
            if (slot.server != (server.source orelse server)) continue;
            if (slot.connected.load(.acquire)) break "connected";
            if (slot.failed.load(.acquire)) break "failed";
        } else "pending";
        try entries.append(a, .{ .name = server.name, .status = .{ .status = state, .@"error" = if (eq(state, "failed")) "MCP initialization failed" else null } });
    }
    for (try @import("client_mcp.zig").names(a, root)) |name| try entries.append(a, .{ .name = name, .status = .{ .status = "connected" } });
    return std.json.Stringify.valueAlloc(a, .{ .location = .{ .directory = root }, .data = entries.items }, .{ .emit_null_optional_fields = false });
}
pub fn toggle(root: Text, name: Text, enabled: bool) !void {
    const item = find(root, name) orelse return error.NoSuchServer;
    if (enabled and item.restricted) return error.Forbidden;
    item.disabled.store(!enabled, .release);
    if (enabled) try connect(root, name);
    sweep();
    http.broadcast("{\"type\":\"mcp.updated\"}");
}
pub fn sweep() void {
    if (!poolLock.tryLock()) return;
    defer poolLock.unlock(runtime);
    for (&slots) |*slot| {
        const server = slot.server orelse continue;
        if (slot.users != 0) continue;
        if (server.disabled.load(.acquire) or slot.last + idle <= c.time(null)) {
            slot.close();
            heap.free(slot.key);
            slot.* = .{};
        }
    }
}
fn acquire(name: Text, root: Text) !*Slot {
    poolLock.lockUncancelable(runtime);
    defer poolLock.unlock(runtime);
    const item = find(root, name) orelse return error.NoSuchServer;
    if (item.disabled.load(.acquire)) return error.Disabled;
    const server = item.source orelse item;
    const key = if (server.config.pool and server.config.cwd != null) server.config.cwd.? else root;
    var vacant: ?*Slot = null;
    for (&slots) |*slot| {
        if (slot.server == server and eq(slot.key, key)) {
            slot.users += 1;
            return slot;
        }
        if (slot.server == null) vacant = slot;
    }
    const slot = vacant orelse return error.PoolFull;
    slot.* = .{ .server = server, .key = try heap.dupe(u8, key), .users = 1 };
    return slot;
}
const Slot = struct {
    server: ?*Server = null,
    key: Text = "",
    users: usize = 0,
    last: i64 = 0,
    lock: mutex = .init,
    child: ?std.process.Child = null,
    failed: std.atomic.Value(bool) = .init(false),
    connected: std.atomic.Value(bool) = .init(false),
    next: u32 = 1,
    session: ?Text = null,
    modern: bool = false,
    resources: bool = false,
    fn close(self: *Slot) void {
        if (self.child) |*child| child.kill(runtime);
        self.child = null;
        if (self.session) |id| heap.free(id);
        self.session = null;
        self.connected.store(false, .release);
    }
    fn release(self: *Slot) void {
        self.lock.unlock(runtime);
        poolLock.lockUncancelable(runtime);
        defer poolLock.unlock(runtime);
        self.last = c.time(null);
        self.users -= 1;
    }
    fn spawn(self: *Slot, a: Allocator) !void {
        const config = self.server.?.config;
        if (config.command.len == 0) return error.InvalidCommand;
        var env = std.process.Environ.Map.init(a);
        inline for (.{ "PATH", "HOME", "USER", "LANG", "XDG_RUNTIME_DIR", "DISPLAY", "WAYLAND_DISPLAY", "XDG_CONFIG_HOME", "XDG_DATA_HOME" }) |key| {
            if (discovery.env(key)) |v| try env.put(key, v);
        }
        if (config.environment == .object) {
            var it = config.environment.object.iterator();
            while (it.next()) |e| if (e.value_ptr.* == .string) {
                try env.put(e.key_ptr.*, try expand(a, e.value_ptr.string));
            };
        }
        const cwd = config.cwd orelse self.key;
        const dir = if (eq(cwd, "~")) discovery.env("HOME") orelse return error.NoHome else cwd;
        self.child = try std.process.spawn(runtime, .{ .argv = config.command, .cwd = .{ .path = dir }, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore, .environ_map = &env });
    }
    fn exchange(self: *Slot, a: Allocator, data: Text, id: ?u32) !Value {
        if (self.child) |*child| {
            try child.stdin.?.writeStreamingAll(runtime, data);
            try child.stdin.?.writeStreamingAll(runtime, "\n");
            if (id == null) return .null;
            var bytes: std.ArrayList(u8) = .empty;
            const end = c.time(null) + 30;
            var pos: usize = 0;
            while (bytes.items.len < 2 * 1024 * 1024) {
                var pollfd = c.pollfd{ .fd = child.stdout.?.handle, .events = c.POLLIN };
                if (c.time(null) >= end or c.poll(&pollfd, 1, 30000) <= 0) return error.McpTimeout;
                var buf: [16384]u8 = undefined;
                const n = c.read(pollfd.fd, &buf, buf.len);
                if (n <= 0) return error.McpDisconnected;
                try bytes.appendSlice(a, buf[0..@intCast(n)]);
                while (std.mem.indexOfScalarPos(u8, bytes.items, pos, '\n')) |newline| {
                    const line = bytes.items[pos..newline];
                    pos = newline + 1;
                    const msg = parse(Value, a, line) catch continue;
                    const response = value(msg, "id");
                    if (response == .integer and response.integer == id.?) return msg;
                }
            }
            return error.ResponseTooLarge;
        }
        return remote(self, a, data, id);
    }
    fn rpc(self: *Slot, a: Allocator, method: Text, params: Value) !Value {
        const id = self.next;
        self.next +%= 1;
        var body = params;
        if (self.modern) {
            if (body != .object) body = try parse(Value, a, "{}");
            var meta = try parse(Value, a,
                \\{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"opencode","version":"zig"},"io.modelcontextprotocol/clientCapabilities":{}}
            );
            const sid = value(value(body, "_meta"), "ai.opencode/sessionID");
            if (sid == .string) try meta.object.put(a, "ai.opencode/sessionID", sid);
            try body.object.put(a, "_meta", meta);
        }
        const response = try self.exchange(a, try json(a, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = body }), id);
        if (value(response, "error") != .null) return error.McpRequestFailed;
        return value(response, "result");
    }
    fn start(self: *Slot, a: Allocator) !void {
        self.failed.store(false, .release);
        errdefer self.failed.store(true, .release);
        const config = self.server.?.config;
        if (eq(config.type, "local")) try self.spawn(a);
        self.modern = !eq(config.protocol, "legacy");
        if (self.modern) {
            const reply = self.rpc(a, "server/discover", .null) catch Value.null;
            if (value(reply, "supportedVersions") == .array) {
                self.resources = value(value(reply, "capabilities"), "resources") != .null;
                self.connected.store(true, .release);
                return;
            }
            if (eq(config.protocol, "2026-07-28")) return error.UnsupportedVersion;
            self.close();
            if (eq(config.type, "local")) try self.spawn(a);
            self.modern = false;
        }
        const handshake = try self.rpc(a, "initialize", try parse(Value, a,
            \\{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"opencode","version":"zig"}}
        ));
        self.resources = value(value(handshake, "capabilities"), "resources") != .null;
        if (value(handshake, "protocolVersion") != .string) return error.InvalidHandshake;
        _ = try self.exchange(a,
            \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        , null);
        self.connected.store(true, .release);
    }
};

pub fn call(a: Allocator, root: Text, sid: Text, name: Text, tool: Text, args: Value) !Text {
    const slot = acquire(name, root) catch |err| switch (err) {
        error.NoSuchServer => return @import("client_mcp.zig").call(a, root, sid, name, tool, args),
        else => return err,
    };
    slot.lock.lockUncancelable(runtime);
    defer slot.release();
    {
        poolLock.lockUncancelable(runtime);
        defer poolLock.unlock(runtime);
        const item = find(root, name) orelse return error.NoSuchServer;
        if (item.disabled.load(.acquire)) return error.Disabled;
    }
    errdefer slot.close();
    if (!slot.connected.load(.acquire)) try slot.start(a);
    if (tool.len == 0) return json(a, try slot.rpc(a, "tools/list", try parse(Value, a, "{}")));
    return json(a, try slot.rpc(a, "tools/call", try parse(Value, a, try json(a, .{ .name = tool, .arguments = args }))));
}
const Handle = *anyopaque;
extern fn curl_easy_init() ?Handle;
extern fn curl_easy_cleanup(Handle) void;
extern fn curl_easy_setopt(Handle, c_int, ...) c_int;
extern fn curl_easy_perform(Handle) c_int;
extern fn curl_slist_append(?Handle, [*:0]const u8) ?Handle;
extern fn curl_slist_free_all(?Handle) void;
const Response = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    session: ?Text = null,
    fn write(ptr: [*]const u8, size: usize, count: usize, self: *Response) callconv(.c) usize {
        const n = size * count;
        if (n > 2 * 1024 * 1024 - self.bytes.items.len) return 0;
        self.bytes.appendSlice(self.allocator, ptr[0..n]) catch return 0;
        return n;
    }
    fn header(ptr: [*]const u8, size: usize, count: usize, self: *Response) callconv(.c) usize {
        const line = ptr[0 .. size * count];
        const key = "mcp-session-id:";
        if (std.ascii.startsWithIgnoreCase(line, key)) {
            const session = std.mem.trim(u8, line[key.len..], " \t\r\n");
            if (session.len > 1024 or std.mem.indexOfAny(u8, session, "\r\n\x00") != null) return 0;
            self.session = self.allocator.dupe(u8, session) catch return 0;
        }
        return line.len;
    }
};
fn remote(slot: *Slot, a: Allocator, data: Text, id: ?u32) !Value {
    const config = slot.server.?.config;
    const url = try expand(a, config.url orelse return error.InvalidEndpoint);
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return error.InvalidEndpoint;
    const handle = curl_easy_init() orelse return error.OutOfMemory;
    defer curl_easy_cleanup(handle);
    var headers = curl_slist_append(null, "Content-Type: application/json") orelse return error.OutOfMemory;
    defer curl_slist_free_all(headers);
    headers = curl_slist_append(headers, "Accept: application/json, text/event-stream") orelse return error.OutOfMemory;
    if (slot.session) |session| {
        const line = try std.fmt.allocPrintSentinel(a, "Mcp-Session-Id: {s}", .{session}, 0);
        headers = curl_slist_append(headers, line.ptr) orelse return error.OutOfMemory;
    }
    if (config.headers == .object) {
        var it = config.headers.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .string) return error.InvalidHeader;
            const raw = try expand(a, entry.value_ptr.string);
            const line = try std.fmt.allocPrintSentinel(a, "{s}: {s}", .{ entry.key_ptr.*, raw }, 0);
            if (std.mem.indexOfAny(u8, line, "\r\n\x00") != null) return error.InvalidHeader;
            headers = curl_slist_append(headers, line.ptr) orelse return error.OutOfMemory;
        }
    }
    var response = Response{ .allocator = a };
    if (curl_easy_setopt(handle, 10002, (try a.dupeZ(u8, url)).ptr) != 0 or
        curl_easy_setopt(handle, 10023, headers) != 0 or curl_easy_setopt(handle, 10015, (try a.dupeZ(u8, data)).ptr) != 0 or
        curl_easy_setopt(handle, 20011, &Response.write) != 0 or curl_easy_setopt(handle, 10001, &response) != 0 or
        curl_easy_setopt(handle, 20079, &Response.header) != 0 or curl_easy_setopt(handle, 10029, &response) != 0 or
        curl_easy_setopt(handle, 13, @as(c_long, 30)) != 0 or curl_easy_setopt(handle, 45, @as(c_long, 1)) != 0 or
        curl_easy_perform(handle) != 0) return error.McpTransport;
    if (response.session) |session| {
        const copy = try heap.dupe(u8, session);
        if (slot.session) |previous| heap.free(previous);
        slot.session = copy;
    }
    if (id == null) return .null;
    const body = std.mem.trim(u8, response.bytes.items, " \t\r\n");
    if (std.mem.startsWith(u8, body, "{")) return parse(Value, a, body);
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const msg = try parse(Value, a, line[5..]);
        const response_id = value(msg, "id");
        if (response_id == .integer and response_id.integer == id.?) return msg;
    }
    return error.McpResponse;
}

// Runtime entries have a shorter lifetime than file-backed configuration.
// Dispose rejected input immediately and retire a replaced entry only once
// its transport has no borrowers.
pub fn change(root: Text, name: Text, body: ?Text) !void {
    var arena = std.heap.ArenaAllocator.init(heap);
    var installed = false;
    defer if (!installed) arena.deinit();
    const a = arena.allocator();
    var replacement: ?*Server = null;
    if (body) |raw| {
        if (raw.len > 262144) return error.Invalid;
        const input = parse(struct { config: Config }, a, try a.dupe(u8, raw)) catch return error.Invalid;
        const config = input.config;
        if (!eq(config.protocol, "auto") and !eq(config.protocol, "legacy") and !eq(config.protocol, "2026-07-28")) return error.Invalid;
        if (eq(config.type, "local")) {
            if (config.command.len == 0 or config.command[0].len == 0) return error.Invalid;
            for (config.command) |arg| if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.Invalid;
        } else if (eq(config.type, "remote")) {
            const url = std.Uri.parse(config.url orelse return error.Invalid) catch return error.Invalid;
            if (url.host == null or (!eq(url.scheme, "https") and !eq(url.scheme, "http"))) return error.Invalid;
        } else return error.Invalid;
        const entry = try a.create(Server);
        entry.* = .{ .name = try a.dupe(u8, name), .config = config, .disabled = .init(config.disabled or !config.enabled) };
        entry.owned = arena;
        replacement = entry;
    }
    {
        poolLock.lockUncancelable(runtime);
        defer poolLock.unlock(runtime);
        const entries = locations.getPtr(root) orelse return error.NotFound;
        for (entries.items, 0..) |old, index| {
            if (!eq(old.name, name)) continue;
            for (&slots) |*slot| {
                if (slot.server != old) continue;
                if (slot.users != 0) return error.Conflict;
                slot.close();
                heap.free(slot.key);
                slot.* = .{};
            }
            if (replacement) |entry| entries.items[index] = entry else _ = entries.orderedRemove(index);
            if (old.owned) |previous| previous.deinit();
            break;
        } else try entries.append(config_arena.allocator(), replacement orelse return error.NoSuchServer);
        installed = replacement != null;
    }
    if (replacement) |entry| {
        if (!entry.disabled.load(.acquire)) try connect(root, name);
    }
    http.broadcast("{\"type\":\"mcp.updated\"}");
}

var changed = std.atomic.Value(bool).init(false);
pub fn tick(db: Db) void {
    pumpApps(db);
    if (changed.swap(false, .acq_rel)) http.broadcast("{\"type\":\"mcp.updated\"}");
}
fn connect(root: Text, name: Text) !void {
    const slot = try acquire(name, root);
    const thread = std.Thread.spawn(.{}, initialize, .{slot}) catch |err| {
        poolLock.lockUncancelable(runtime);
        defer poolLock.unlock(runtime);
        slot.users -= 1;
        return err;
    };
    thread.detach();
}
fn initialize(slot: *Slot) void {
    defer {
        changed.store(true, .release);
        http.wake();
    }
    slot.lock.lockUncancelable(runtime);
    defer slot.release();
    if (slot.connected.load(.acquire)) return;
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    slot.start(arena.allocator()) catch slot.close();
}

// HTTP requests are owned by the event loop. Workers only operate on pinned
// slots and an arena that survives until the loop observes completion.
const permissions = @import("../session/permissions.zig");
const Operation = enum { catalog, resource, tool };
const AppInput = struct {
    sessionID: Text,
    uri: Text = "",
    name: Text = "",
    arguments: Value = .null,
};
const AppJob = struct {
    arena: std.heap.ArenaAllocator,
    root: Text,
    op: Operation,
    req: ?http.Request,
    input: AppInput = .{ .sessionID = "" },
    targets: [16]*Slot = undefined,
    count: usize = 0,
    gate: permissions.Gate = .allowed,
    checking_visibility: bool = false,
    origin: ?*Server = null,
    running: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    result: Text = "{}",
    status: c_int = 200,

    fn unpin(self: *AppJob) void {
        poolLock.lockUncancelable(runtime);
        defer poolLock.unlock(runtime);
        for (self.targets[0..self.count]) |slot| slot.users -= 1;
        self.count = 0;
    }
    fn run(self: *AppJob) void {
        defer {
            self.done.store(true, .release);
            http.wake();
        }
        self.result = self.perform() catch |err| {
            self.status = if (err == error.Forbidden) 403 else 502;
            return;
        };
    }
    fn perform(self: *AppJob) !Text {
        const a = self.arena.allocator();
        if (self.op == .catalog) {
            var resources: std.ArrayList(Value) = .empty;
            var templates: std.ArrayList(Value) = .empty;
            for (self.targets[0..self.count]) |slot| {
                slot.lock.lockUncancelable(runtime);
                defer slot.lock.unlock(runtime);
                if (!slot.connected.load(.acquire) or !slot.resources) continue;
                try pages(slot, a, "resources/list", "resources", &resources);
                pages(slot, a, "resources/templates/list", "resourceTemplates", &templates) catch |err| if (err != error.McpRequestFailed) return err;
            }
            return json(a, .{ .location = .{ .directory = self.root }, .data = .{ .resources = resources.items, .templates = templates.items } });
        }
        const slot = self.targets[0];
        slot.lock.lockUncancelable(runtime);
        defer slot.lock.unlock(runtime);
        if (self.origin.?.disabled.load(.acquire)) return error.Forbidden;
        if (!slot.connected.load(.acquire)) try slot.start(a);
        const input = self.input;
        if (self.op == .resource) {
            const response = try slot.rpc(a, "resources/read", try parse(Value, a, try json(a, .{ .uri = input.uri })));
            const contents = value(response, "contents");
            if (contents != .array) return error.Invalid;
            for (contents.array.items) |*part| {
                if (part.* != .object) return error.Invalid;
                const kind: Text = if (value(part.*, "text") == .string) "text" else if (value(part.*, "blob") == .string) "blob" else return error.Invalid;
                try part.object.put(a, "type", .{ .string = kind });
            }
            return json(a, .{ .location = .{ .directory = self.root }, .data = .{ .server = slot.server.?.name, .uri = input.uri, .contents = contents } });
        }
        var tools: std.ArrayList(Value) = .empty;
        try pages(slot, a, "tools/list", "tools", &tools);
        for (tools.items) |tool| {
            const name = value(tool, "name");
            if (name != .string or !eq(name.string, input.name)) continue;
            const visibility = value(value(value(tool, "_meta"), "ui"), "visibility");
            if (visibility == .array) {
                for (visibility.array.items) |scope| {
                    if (scope == .string and eq(scope.string, "app")) break;
                } else return error.Forbidden;
            }
            // Check visibility before prompting and recheck after approval,
            // since servers can change their tools while a prompt is open.
            if (self.checking_visibility) return "";
            const params = try parse(Value, a, try json(a, .{ .name = input.name, .arguments = input.arguments, ._meta = .{ .@"ai.opencode/sessionID" = input.sessionID } }));
            var response = try slot.rpc(a, "tools/call", params);
            if (response != .object or value(response, "content") != .array) return error.Invalid;
            if (!response.object.contains("isError")) try response.object.put(a, "isError", .{ .bool = false });
            return json(a, .{ .location = .{ .directory = self.root }, .data = response });
        }
        return error.Forbidden;
    }
};
fn pages(slot: *Slot, a: Allocator, method: Text, key: Text, output: *std.ArrayList(Value)) !void {
    var cursor: ?Text = null;
    for (0..32) |_| {
        var params = try parse(Value, a, "{}");
        if (cursor) |token| try params.object.put(a, "cursor", .{ .string = token });
        const response = try slot.rpc(a, method, params);
        const entries = value(response, key);
        if (entries != .array) return error.Invalid;
        for (entries.array.items) |entry| {
            if (entry != .object or value(entry, "name") != .string) return error.Invalid;
            var row = entry;
            if (!eq(key, "tools")) try row.object.put(a, "server", .{ .string = slot.server.?.name });
            try output.append(a, row);
        }
        const next = value(response, "nextCursor");
        if (next == .null) return;
        if (next != .string or eq(next.string, cursor orelse "")) return error.Invalid;
        cursor = next.string;
    }
    return error.ResponseTooLarge;
}
var app_jobs: [4]?*AppJob = @splat(null);
fn appClosed(_: *anyopaque, arg: ?*anyopaque) callconv(.c) void {
    const job: *AppJob = @ptrCast(@alignCast(arg.?));
    job.req = null;
}
pub fn app(db: Db, req: http.Request, root: Text, name: Text, op: Operation) !Text {
    try enqueueApp(db, req, root, name, op);
    return error.Deferred;
}

// Returning Deferred from here would trigger errdefer and invalidate the job.
fn enqueueApp(db: Db, req: http.Request, root: Text, name: Text, op: Operation) !void {
    const entry = for (&app_jobs) |*item| {
        if (item.* == null) break item;
    } else return error.Conflict;
    const job = try heap.create(AppJob);
    errdefer heap.destroy(job);
    job.* = .{ .arena = std.heap.ArenaAllocator.init(heap), .root = "", .op = op, .req = req };
    errdefer job.arena.deinit();
    errdefer job.unpin();
    const a = job.arena.allocator();
    job.root = try a.dupe(u8, root);
    if (op == .catalog) {
        poolLock.lockUncancelable(runtime);
        defer poolLock.unlock(runtime);
        for ((locations.get(root) orelse return error.NotFound).items) |server| {
            if (server.disabled.load(.acquire)) continue;
            for (&slots) |*slot| {
                if (slot.server != (server.source orelse server) or !slot.connected.load(.acquire)) continue;
                slot.users += 1;
                job.targets[job.count] = slot;
                job.count += 1;
                break;
            }
        }
    } else {
        const input = parse(AppInput, a, try a.dupe(u8, req.body)) catch return error.Invalid;
        const directory = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{input.sessionID});
        if (!eq(directory, root)) return error.Forbidden;
        const config = try @import("../store/settings.zig").scoped(runtime, a, db, root);
        const enabled = try db.query(a, "SELECT coalesce(?->>'$.experimental.mcp_apps',0)", &.{config});
        if (!eq(enabled, "1")) return error.Forbidden;
        try @import("../store/profiles.zig").ensure(runtime, db, a, root);
        job.input = input;
        if (op == .resource and input.uri.len == 0) return error.Invalid;
        if (op == .tool) {
            if (input.name.len == 0) return error.Invalid;
            if (input.arguments == .null) job.input.arguments = try parse(Value, a, "{}");
            if (job.input.arguments != .object) return error.Invalid;
        }
        job.origin = find(root, name) orelse return error.NoSuchServer;
        job.targets[0] = try acquire(name, root);
        job.count = 1;
        job.checking_visibility = op == .tool;
        if (op == .resource and !std.mem.startsWith(u8, input.uri, "ui://")) {
            try requestAccess(db, job);
            if (job.gate == .denied) return error.Forbidden;
        }
    }
    entry.* = job;
    req.onClose(appClosed, job);
}
fn requestAccess(db: Db, job: *AppJob) !void {
    const a = job.arena.allocator();
    const name = job.origin.?.name;
    const input = job.input;
    const tool = job.op == .tool;
    const action = try std.fmt.allocPrint(a, "{s}_{s}", .{ name, input.name });
    for (action) |*ch| {
        if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '-' and ch.* != '_') ch.* = '_';
    }
    const resource = try std.fmt.allocPrint(a, "{s}:{s}", .{ name, input.uri });
    const metadata = if (tool) try json(a, .{ .input = input.arguments, .app = true }) else try json(a, .{ .server = name, .uri = input.uri });
    job.gate = .unseen;
    try permissions.authorize(db, a, &job.gate, input.sessionID, null, if (tool) action else "opencode_read_mcp_resource", if (tool) "*" else resource, try parse(Value, a, metadata));
}

fn pumpApps(db: Db) void {
    for (&app_jobs) |*entry| {
        const job = entry.* orelse continue;
        if (job.running) {
            if (!job.done.load(.acquire)) continue;
            if (job.checking_visibility and job.status == 200 and job.req != null) {
                job.running = false;
                job.checking_visibility = false;
                job.done.store(false, .release);
                job.result = "{}";
                requestAccess(db, job) catch {
                    job.gate = .denied;
                };
                continue;
            }
        } else {
            if (job.gate == .waiting) {
                const id = job.gate.waiting;
                if (job.req == null) {
                    db.exec("DELETE FROM pending WHERE id=?", &.{id}) catch {};
                } else {
                    var scratch = std.heap.ArenaAllocator.init(heap);
                    defer scratch.deinit();
                    const decision = db.query(scratch.allocator(), "SELECT coalesce(decision,'') FROM pending WHERE id=?", &.{id}) catch "reject";
                    if (decision.len == 0) continue;
                    db.exec("DELETE FROM pending WHERE id=?", &.{id}) catch {};
                    job.gate = if (eq(decision, "reject")) .denied else .allowed;
                }
            }
            if (job.op != .catalog and job.req != null and job.gate == .allowed) {
                var scratch = std.heap.ArenaAllocator.init(heap);
                defer scratch.deinit();
                const directory = db.query(scratch.allocator(), "SELECT directory FROM sessions WHERE id=?", &.{job.input.sessionID}) catch "";
                if (!eq(directory, job.root) or find(job.root, job.origin.?.name) != job.origin) job.gate = .denied;
            }
            if (job.req != null and job.gate == .allowed) {
                if (std.Thread.spawn(.{}, AppJob.run, .{job})) |thread| {
                    job.running = true;
                    thread.detach();
                    continue;
                } else |_| job.status = 503;
            } else job.status = 403;
        }
        if (job.req) |req| {
            req.onClose(null, null);
            req.reply(job.status, job.result);
        }
        job.unpin();
        job.arena.deinit();
        heap.destroy(job);
        entry.* = null;
    }
}
