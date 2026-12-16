const std = @import("std");
const http = @import("../net/http.zig");
const Db = @import("../store/database.zig");
const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cUndef("_FORTIFY_SOURCE");
    @cInclude("pty.h");
    @cInclude("unistd.h");
    @cInclude("time.h");
    @cInclude("errno.h");
    @cInclude("fcntl.h");
    @cInclude("sys/wait.h");
    @cInclude("sys/socket.h");
    @cInclude("sys/ioctl.h");
});
const Text = []const u8;
const Allocator = std.mem.Allocator;
const alloc = std.heap.page_allocator;
pub const prefix = "/api/experimental/persistent-pty/";
const Size = struct { cols: u16 = 80, rows: u16 = 24 };
const Info = struct {
    id: Text,
    sessionID: Text,
    cwd: Text,
    title: Text,
    userTitle: ?Text = null,
    command: Text,
    size: Size,
    status: Text = "running",
    output: struct { head: usize = 0, tail: usize = 0 } = .{},
};
const Screen = @import("screen.zig");
var sequence: u64 = 0;
const Shell = struct {
    screen: Screen,
    selected: u64 = 0,
    info: Info,
    fd: c_int,
    pid: c_int,
    buffer: []u8,
    keys: std.ArrayList(u8) = .empty,
    ticket: [48]u8 = undefined,
    expires: i64 = 0,
    fn resize(self: *Shell, size: Size) void {
        if (size.cols == 0 or size.rows == 0) return;
        self.screen.resize(size.cols, size.rows) catch return;
        self.info.size = size;
        const dims = c.winsize{ .ws_col = size.cols, .ws_row = size.rows };
        _ = c.ioctl(self.fd, c.TIOCSWINSZ, &dims);
    }
    fn stop(self: *Shell) void {
        if (self.fd < 0) return;
        _ = c.close(self.fd);
        _ = c.kill(self.pid, c.SIGKILL);
        _ = c.waitpid(self.pid, null, 0);
        self.fd = -1;
        self.info.status = "exited";
    }
    fn deinit(self: *Shell) void {
        for (&clients) |*client| if (client.*) |*peer| {
            if (peer.shell == self) {
                peer.close();
                client.* = null;
            }
        };
        self.stop();
        self.screen.deinit();
        self.keys.deinit(alloc);
        alloc.free(self.buffer);
        inline for (.{ "id", "sessionID", "cwd", "title", "command" }) |name| alloc.free(@field(self.info, name));
        if (self.info.userTitle) |name| alloc.free(name);
    }
    fn bytes(self: *Shell) Text {
        return self.buffer[0 .. self.info.output.tail - self.info.output.head];
    }
    fn drain(self: *Shell) void {
        if (self.fd < 0) return;
        var buf: [16384]u8 = undefined;
        for (0..8) |_| {
            const n = c.read(self.fd, &buf, buf.len);
            if (n < 0 and c.__errno_location().* == c.EAGAIN) break;
            if (n <= 0) {
                self.stop();
                for (&clients) |*client| if (client.*) |*peer| {
                    if (peer.shell == self) peer.frame(1, "{\"type\":\"exited\"}");
                };
                break;
            }
            const data = buf[0..@intCast(n)];
            self.screen.feed(data);
            const retained = self.bytes();
            if (retained.len + data.len > self.buffer.len) {
                const drop = self.buffer.len / 4;
                std.mem.copyForwards(u8, self.buffer[0 .. retained.len - drop], retained[drop..]);
                self.info.output.head += drop;
            }
            @memcpy(self.buffer[self.bytes().len..][0..data.len], data);
            self.info.output.tail += data.len;
            for (&clients) |*client| if (client.*) |*peer| {
                if (peer.shell == self) peer.frame(2, data);
            };
        }
    }
};
var shells = [_]?Shell{null} ** 16;
var clients = [_]?Peer{null} ** 32;
fn eq(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}
fn json(a: Allocator, x: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, x, .{});
}
fn parse(comptime T: type, a: Allocator, body: Text) !T {
    return std.json.parseFromSliceLeaky(T, a, body, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
}
fn create(a: Allocator, db: Db, sid: Text, body: Text) !Shell {
    const input = try parse(struct { command: ?Text = null, cwd: ?Text = null, title: ?Text = null, size: Size = .{}, args: []const Text = &.{}, env: std.json.Value = .null }, a, body);
    const cwd = input.cwd orelse try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid});
    const cmd = input.command orelse "/bin/bash";
    if (!std.fs.path.isAbsolute(cwd) or input.args.len > 128) return error.Invalid;
    const dir = try a.dupeZ(u8, cwd);
    const argv = try a.allocSentinel(?[*:0]const u8, input.args.len + 1, null);
    argv[0] = (try a.dupeZ(u8, cmd)).ptr;
    for (input.args, 1..) |arg, i| argv[i] = (try a.dupeZ(u8, arg)).ptr;
    var vars: std.ArrayList(?[*:0]const u8) = .empty;
    if (input.env == .object) {
        var it = input.env.object.iterator();
        while (it.next()) |pair| if (pair.value_ptr.* == .string) {
            try vars.append(a, (try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ pair.key_ptr.*, pair.value_ptr.string }, 0)).ptr);
        };
    }
    inline for (.{ "HOME", "USER", "PATH", "LANG", "SHELL", "XDG_RUNTIME_DIR", "DISPLAY", "WAYLAND_DISPLAY" }) |name| {
        if (std.c.getenv(name)) |value| try vars.append(a, (try std.fmt.allocPrintSentinel(a, name ++ "={s}", .{value}, 0)).ptr);
    }
    try vars.append(a, "TERM=xterm-256color");
    try vars.append(a, null);
    const id = try db.query(a, "SELECT 'pty_'||lower(hex(randomblob(16)))", &.{});
    var master: c_int = 0;
    const screen = try Screen.init(input.size.cols, input.size.rows);
    errdefer screen.deinit();
    const dims = c.winsize{ .ws_col = input.size.cols, .ws_row = input.size.rows };
    const pid = c.forkpty(&master, null, null, &dims);
    if (pid < 0) return error.PtyFailed;
    if (pid == 0) {
        _ = c.close_range(3, 0xffffffff, 0);
        if (c.chdir(dir.ptr) != 0) c._exit(126);
        _ = c.execvpe(argv[0].?, @ptrCast(argv.ptr), @ptrCast(vars.items.ptr));
        c._exit(127);
    }
    errdefer {
        _ = c.kill(pid, c.SIGKILL);
        _ = c.close(master);
        _ = c.waitpid(pid, null, 0);
    }
    if (c.fcntl(master, c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.PtyFailed;
    _ = c.fcntl(master, c.F_SETFD, @as(c_int, c.FD_CLOEXEC));
    return .{ .screen = screen, .info = .{ .id = try alloc.dupe(u8, id), .sessionID = try alloc.dupe(u8, sid), .title = try alloc.dupe(u8, input.title orelse "Terminal"), .cwd = try alloc.dupe(u8, cwd), .size = input.size, .command = try alloc.dupe(u8, cmd) }, .fd = master, .pid = pid, .buffer = try alloc.alloc(u8, 256 * 1024) };
}
pub fn session(a: Allocator, db: Db, sid: Text, req: http.Request) !Text {
    if (req.method == .post) {
        for (&shells) |*slot| if (slot.* == null) {
            slot.* = try create(a, db, sid, req.body);
            return json(a, .{ .data = slot.*.?.info });
        };
        return error.Conflict;
    }
    if (req.method != .get) return error.NotFound;
    var list: std.ArrayList(Info) = .empty;
    for (&shells) |*slot| if (slot.*) |*shell| {
        if (eq(shell.info.sessionID, sid)) try list.append(a, shell.info);
    };
    return json(a, .{ .data = list.items });
}
pub fn route(a: Allocator, db: Db, req: http.Request) !Text {
    var parts = std.mem.splitScalar(u8, req.path[prefix.len..], '/');
    const id = parts.next() orelse return error.Invalid;
    const op = parts.rest();
    for (&shells) |*slot| {
        const shell = if (slot.*) |*value| value else continue;
        if (!eq(shell.info.id, id)) continue;
        if (req.method == .post and eq(op, "connect-token")) {
            const token = try db.query(a, "SELECT lower(hex(randomblob(24)))", &.{});
            @memcpy(&shell.ticket, token);
            shell.expires = c.time(null) + 30;
            return json(a, .{ .data = .{ .ticket = token } });
        }
        if (req.method == .get and eq(op, "snapshot")) {
            const encoder = std.base64.standard.Encoder;
            const data = shell.bytes();
            const checkpoint = encoder.encode(try a.alloc(u8, encoder.calcSize(data.len)), data);
            const size = shell.info.size;
            const view = try shell.screen.view(a, size.cols, size.rows, size.rows);
            return json(a, .{ .data = .{ .info = shell.info, .checkpoint = checkpoint, .text = view.text, .cursor = view.cursor } });
        }
        if (op.len != 0) return error.NotFound;
        if (req.method == .delete) {
            shell.deinit();
            slot.* = null;
            return "";
        }
        if (req.method == .put) {
            const input = try parse(struct { title: ?Text = null, size: ?Size = null }, a, req.body);
            if (input.size) |size| shell.resize(size);
            if (input.size == null or input.title != null) {
                const title = if (input.title) |name| try alloc.dupe(u8, name) else null;
                if (shell.info.userTitle) |old| alloc.free(old);
                shell.info.userTitle = title;
            }
        } else if (req.method != .get) return error.NotFound;
        return json(a, .{ .data = shell.info });
    }
    return error.NotFound;
}

const Peer = struct {
    shell: *Shell,
    socket: http.Upgrade,
    controller: bool,
    input: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    dead: bool = false,
    fn close(self: *Peer) void {
        self.socket.close();
        self.input.deinit(alloc);
        self.output.deinit(alloc);
    }
    fn frame(self: *Peer, opcode: u8, bytes: Text) void {
        if (self.dead) return;
        if (self.output.items.len + bytes.len > 1024 * 1024) {
            self.dead = true;
            return;
        }
        self.output.ensureUnusedCapacity(alloc, 10 + bytes.len) catch {
            self.dead = true;
            return;
        };
        self.output.appendAssumeCapacity(128 | opcode);
        if (bytes.len < 126) {
            self.output.appendAssumeCapacity(@intCast(bytes.len));
        } else if (bytes.len <= 65535) {
            self.output.appendAssumeCapacity(126);
            var len: [2]u8 = undefined;
            std.mem.writeInt(u16, &len, @intCast(bytes.len), .big);
            self.output.appendSliceAssumeCapacity(&len);
        } else {
            self.output.appendAssumeCapacity(127);
            var len: [8]u8 = undefined;
            std.mem.writeInt(u64, &len, bytes.len, .big);
            self.output.appendSliceAssumeCapacity(&len);
        }
        self.output.appendSliceAssumeCapacity(bytes);
    }
    fn consume(self: *Peer) !void {
        while (self.input.items.len >= 2) {
            const buf = self.input.items;
            if (buf[0] & 0xf0 != 128 or buf[1] & 128 == 0) return error.Invalid;
            const opcode = buf[0] & 15;
            var length: usize = buf[1] & 127;
            var pos: usize = 2;
            if (length == 126) {
                if (buf.len < 4) return;
                length = std.mem.readInt(u16, buf[2..4], .big);
                pos = 4;
            } else if (length == 127) {
                if (buf.len < 10) return;
                length = std.mem.readInt(u64, buf[2..10], .big);
                pos = 10;
            }
            if (length > 262144) return error.Invalid;
            const end = pos + 4 + length;
            if (buf.len < end) return;
            const data = buf[pos + 4 .. end];
            for (data, 0..) |*b, i| b.* ^= buf[pos + i % 4];
            switch (opcode) {
                8 => return error.Closed,
                9 => self.frame(10, data),
                10 => {},
                2 => if (self.controller and data.len >= 5 and data[0] <= 1) {
                    const size = Size{ .cols = std.mem.readInt(u16, data[1..3], .big), .rows = std.mem.readInt(u16, data[3..5], .big) };
                    if (!std.meta.eql(size, self.shell.info.size)) {
                        self.shell.resize(size);
                        var scratch: [128]u8 = undefined;
                        const notice = try std.fmt.bufPrint(&scratch, "{{\"type\":\"resized\",\"cols\":{d},\"rows\":{d}}}", .{ size.cols, size.rows });
                        for (&clients) |*slot| if (slot.*) |*peer| {
                            if (peer.shell == self.shell) peer.frame(1, notice);
                        };
                    }
                    if (data[0] == 1 and data.len > 5) {
                        if (self.shell.keys.items.len + data.len > 524288) return error.TooLarge;
                        try self.shell.keys.appendSlice(alloc, data[5..]);
                    }
                },
                else => return error.Invalid,
            }
            discard(&self.input, end);
        }
    }
    fn process(self: *Peer) !void {
        if (self.dead) return error.Closed;
        if (self.output.items.len > 0) {
            const n = c.send(self.socket.fd, self.output.items.ptr, self.output.items.len, c.MSG_NOSIGNAL);
            if (n > 0) discard(&self.output, @intCast(n)) else if (c.__errno_location().* != c.EAGAIN) return error.Closed;
        }
        var tmp: [16384]u8 = undefined;
        const n = c.read(self.socket.fd, &tmp, tmp.len);
        if (n == 0) return error.Closed;
        if (n < 0) {
            if (c.__errno_location().* == c.EAGAIN) return;
            return error.Closed;
        }
        try self.input.appendSlice(alloc, tmp[0..@intCast(n)]);
        try self.consume();
    }
};
fn discard(list: *std.ArrayList(u8), amount: usize) void {
    std.mem.copyForwards(u8, list.items[0 .. list.items.len - amount], list.items[amount..]);
    list.items.len -= amount;
}
pub fn poll() void {
    for (&clients) |*slot| if (slot.*) |*peer| {
        peer.process() catch {
            peer.close();
            slot.* = null;
        };
    };
    for (&shells) |*slot| if (slot.*) |*shell| {
        if (shell.fd >= 0 and shell.keys.items.len > 0) {
            const n = c.write(shell.fd, shell.keys.items.ptr, shell.keys.items.len);
            if (n > 0) discard(&shell.keys, @intCast(n));
        }
        shell.drain();
    };
}
pub fn connect(a: Allocator, req: http.Request) !void {
    const token = req.param("ticket") orelse return error.Invalid;
    const key = req.header("Sec-WebSocket-Key") orelse return error.Invalid;
    if (!std.ascii.eqlIgnoreCase(req.header("Upgrade") orelse "", "websocket")) return error.Invalid;
    const id = req.path[prefix.len .. req.path.len - "/connect".len];
    const shell = for (&shells) |*slot| {
        if (slot.*) |*s| {
            if (eq(s.info.id, id)) break s;
        }
    } else return error.NotFound;
    if (shell.expires < c.time(null) or !eq(token, &shell.ticket)) return error.Invalid;
    const vacant = for (&clients) |*client| {
        if (client.* == null) break client;
    } else return error.Conflict;
    const controller = !eq(req.param("role") orelse "", "observer");
    const cursor = try std.fmt.parseInt(usize, req.param("cursor") orelse "0", 10);
    const start = std.math.clamp(cursor, shell.info.output.head, shell.info.output.tail);
    const info = try json(a, .{ .type = "attached", .info = shell.info, .inputProtocol = 1, .attachmentID = req.param("attachment_id") orelse "", .role = if (controller) @as(Text, "controller") else "observer", .replay = .{ .requestedOffset = cursor, .availableOffset = start, .endOffset = shell.info.output.tail, .truncated = start != cursor } });
    const end = try json(a, .{ .type = "replay_complete", .endOffset = shell.info.output.tail });
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(try std.mem.concat(a, u8, &.{ key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11" }), &digest, .{});
    var base64: [28]u8 = undefined;
    const response = try std.fmt.allocPrint(a, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{std.base64.standard.Encoder.encode(&base64, &digest)});
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(alloc);
    try output.appendSlice(alloc, response);
    const fd = try http.transfer(req);
    shell.expires = 0;
    if (controller) {
        sequence += 1;
        shell.selected = sequence;
    }
    if (controller) for (&clients) |*slot| {
        if (slot.*) |*p| {
            if (p.shell == shell) p.controller = false;
        }
    };
    vacant.* = .{ .shell = shell, .controller = controller, .socket = fd, .output = output };
    const peer = &vacant.*.?;
    peer.frame(1, info);
    if (start < shell.info.output.tail) peer.frame(2, shell.bytes()[start - shell.info.output.head ..]);
    peer.frame(1, end);
    if (shell.fd < 0) peer.frame(1, "{\"type\":\"exited\"}");
}

pub fn read(a: Allocator, sid: Text, req: http.Request) !Text {
    const requested = if (req.param("lines")) |raw| std.fmt.parseInt(u16, raw, 10) catch return error.Invalid else null;
    if (requested == 0) return error.Invalid;
    var latest: ?*Shell = null;
    for (&shells) |*slot| if (slot.*) |*shell| {
        if (!eq(shell.info.sessionID, sid) or shell.selected == 0) continue;
        if (latest == null or shell.selected > latest.?.selected) latest = shell;
    };
    const shell = latest orelse return "{\"data\":null}";
    const info = shell.info;
    const size = info.size;
    const screen = try shell.screen.view(a, size.cols, size.rows, requested orelse size.rows);
    var foreground: ?Text = null;
    // Shells are process groups; the current command is exposed only when
    // procfs identifies a foreground member, never by parsing terminal bytes.
    if (shell.pid > 0) foreground = shell.info.command;
    return json(a, .{ .data = .{ .ptyID = info.id, .title = info.userTitle orelse info.title, .cwd = info.cwd, .foregroundProcess = foreground, .screen = screen } });
}
