//! Registration as the local OpenCode background service. On launch Rune looks
//! for this registration and adopts a running service whose /api/info answers
//! with the registered version and pid, instead of spawning `opencode serve
//! --service` (cli/src/services/service-registration.ts and the desktop's
//! sidecar probe). Files are created private: main sets the umask to 077.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;
const eq = std.mem.eql;
const discovery = @import("../store/discovery.zig");

/// The CLI version bundled with the Rune build this server was verified
/// against. A client adopts a service only on an exact match, so after a Rune
/// update it starts its own CLI rather than adopting an unverified service.
pub const version = "0.0.0-dev-1441";
/// The CLI's default port for this channel.
const default_port = 0xc0de;
const check_ms: i64 = 5000;

pub const Settings = struct { port: u16, password: Text };

var io: std.Io = undefined;
var chosen: Settings = undefined;
var id: Text = "";
var url: Text = "";
var registration: Text = "";
var last_check: i64 = 0;

/// `serve --service` on the command line.
pub fn requested(init: std.process.Init) bool {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    while (args.next()) |arg| if (eq(u8, arg, "--service")) return true;
    return false;
}

/// The version /api/info reports: the pinned protocol version once registered,
/// because a client compares it with the registration.
pub fn infoVersion() Text {
    return if (id.len == 0) "0.0.0-zig" else version;
}

/// Port and password from the environment, else the service config, else the
/// defaults. A generated password is saved to the config so
/// `opencode service get password` can return it, as the CLI does.
pub fn settings(a: Allocator, runtime: std.Io) !Settings {
    io = runtime;
    const cwd = std.Io.Dir.cwd();
    const config = try discovery.path(a, "XDG_CONFIG_HOME", ".config", "opencode/service.json");
    const text = cwd.readFileAlloc(runtime, config, a, .limited(65536)) catch "";
    const saved: Value = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch .null;
    const configured = field(saved, "port");
    const port = if (discovery.env("ZIG_PORT")) |value| try std.fmt.parseInt(u16, value, 10) else if (configured == .integer) @as(u16, @intCast(configured.integer)) else default_port;
    const from_env = discovery.env("ZIG_SERVER_PASSWORD") orelse "";
    const stored = if (field(saved, "password") == .string) field(saved, "password").string else "";
    const secret = if (from_env.len > 0) from_env else if (stored.len > 0) stored else try random(a);
    if (secret.len < 16) return error.WeakServicePassword;
    if (from_env.len == 0 and stored.len == 0) try savePassword(a, cwd, config, saved, secret);
    chosen = .{ .port = port, .password = secret };
    return chosen;
}

fn field(value: Value, name: Text) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn random(a: Allocator) !Text {
    var bytes: [32]u8 = undefined;
    io.random(&bytes);
    return std.fmt.allocPrint(a, "{x}", .{&bytes});
}

fn savePassword(a: Allocator, cwd: std.Io.Dir, config: Text, saved: Value, secret: Text) !void {
    var object: std.json.ObjectMap = if (saved == .object) saved.object else .empty;
    try object.put(a, "password", .{ .string = secret });
    const value: Value = .{ .object = object };
    try cwd.createDirPath(io, std.fs.path.dirname(config) orelse return error.InvalidPath);
    // Replaced through a new file, so the result is private and never partial.
    const temp = try std.fmt.allocPrint(a, "{s}.{d}.tmp", .{ config, std.os.linux.getpid() });
    try cwd.writeFile(io, .{ .sub_path = temp, .data = try std.json.Stringify.valueAlloc(a, value, .{}) });
    try cwd.rename(temp, cwd, config, io);
}

/// Called once the port is bound, so a client that sees the registration can
/// probe /api/info at once.
pub fn listening() void {
    registered(std.heap.page_allocator) catch |err| {
        std.log.err("service registration: {t}", .{err});
        std.process.exit(1);
    };
}

fn registered(a: Allocator) !void {
    id = try random(a);
    registration = try discovery.path(a, "XDG_STATE_HOME", ".local/state", "opencode/service.json");
    url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{chosen.port});
    const body = try std.json.Stringify.valueAlloc(a, .{ .id = id, .version = version, .url = url, .pid = std.os.linux.getpid(), .password = chosen.password }, .{});
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, std.fs.path.dirname(registration) orelse return error.InvalidPath);
    const temp = try std.fmt.allocPrint(a, "{s}.{s}.tmp", .{ registration, id });
    // Written beside the registration and renamed into place, so no client
    // ever reads a partial file.
    try cwd.writeFile(io, .{ .sub_path = temp, .data = body });
    try cwd.rename(temp, cwd, registration, io);
    try @import("http.zig").signal(15, exit);
    try @import("http.zig").signal(2, exit);
    std.debug.print("Registered as the local background service at {s} (protocol {s})\n", .{ url, version });
}

/// The CLI's rule: a registration that no longer names this process, or that
/// cannot be read, means this service was replaced and it steps down.
pub fn check(now: i64) void {
    if (id.len == 0 or now - last_check < check_ms) return;
    last_check = now;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const current = read(a);
    if (current == null or !ours(a, current.?)) {
        std.log.warn("service registration replaced or unreadable; shutting down", .{});
        std.process.exit(0);
    }
}

fn exit(_: c_int, _: c_short, _: ?*anyopaque) callconv(.c) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    const current = read(a);
    if (current != null and ours(a, current.?)) std.Io.Dir.cwd().deleteFile(io, registration) catch {};
    std.process.exit(0);
}

fn read(a: Allocator) ?Text {
    return std.Io.Dir.cwd().readFileAlloc(io, registration, a, .limited(4096)) catch null;
}

fn ours(a: Allocator, current: Text) bool {
    const Info = struct { id: Text = "", version: Text = "", url: Text = "", pid: i32 = 0, password: Text = "" };
    const found = std.json.parseFromSliceLeaky(Info, a, current, .{ .ignore_unknown_fields = true }) catch return false;
    return eq(u8, found.id, id) and eq(u8, found.version, version) and eq(u8, found.url, url) and found.pid == std.os.linux.getpid() and eq(u8, found.password, chosen.password);
}
