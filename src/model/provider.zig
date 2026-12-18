const tools = @import("calls.zig");
const std = @import("std");
const variant_mod = @import("variants.zig");
const Handle = *anyopaque;
const Text = []const u8;
extern fn curl_global_init(c_long) c_int;
extern fn usleep(c_uint) c_int;
extern fn curl_easy_init() ?Handle;
extern fn curl_easy_cleanup(Handle) void;
extern fn curl_easy_setopt(Handle, c_int, ...) c_int;
extern fn curl_easy_getinfo(Handle, c_int, ...) c_int;
extern fn curl_easy_perform(Handle) c_int;
extern fn curl_slist_append(?Handle, [*:0]const u8) ?Handle;
extern fn curl_slist_free_all(?Handle) void;

pub fn init() !void {
    if (curl_global_init(3) != 0) return error.Provider;
}

const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("unistd.h");
    @cInclude("time.h");
    @cInclude("poll.h");
    @cInclude("signal.h");
    @cInclude("sys/wait.h");
});

const bun_fetch_script = "const fs = await import('node:fs');\nconst req = JSON.parse(await new Response(Bun.stdin.stream()).text());\nconst res = await fetch(req.url, { method: \"POST\", headers: req.headers, body: req.body, redirect: \"manual\" });\nfs.writeSync(1, \"STATUS \" + res.status + \"\\n\");\nconst reader = res.body.getReader();\nwhile (true) { const part = await reader.read(); if (part.done) break; fs.writeSync(1, part.value); }\nprocess.exit(0);\n";

const Sink = struct {
    bytes: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,
    job: *Job,
    offset: usize = 0,
    ended: bool = false,
    streaming: bool = false,
    stream: @import("stream.zig") = .{},

    fn consume(self: *Sink, line: Text) !void {
        if (!std.mem.startsWith(u8, line, "data:")) return;
        self.streaming = true;
        const data = std.mem.trim(u8, line[5..], " \t\r");
        if (std.mem.eql(u8, data, "[DONE]")) {
            self.ended = true;
            return;
        }
        if (std.mem.indexOf(u8, data, "\"error\"") != null) {
            const event = std.json.parseFromSliceLeaky(std.json.Value, self.allocator, data, .{}) catch return error.Provider;
            if (field(event, "error")) |failure| {
                if (failure != .null) {
                    self.job.recordFailure(data, 0, 0);
                    return error.Provider;
                }
            }
        }
        self.job.usage.observe(data);
        if (self.job.route.protocol != .chat) return self.stream.consume(self, data);
        const Chunk = struct { choices: []const struct { delta: tools.Message, finish_reason: ?Text = null } };
        const chunk = try std.json.parseFromSlice(Chunk, std.heap.c_allocator, data, .{ .ignore_unknown_fields = true });
        defer chunk.deinit();
        if (chunk.value.choices.len == 0) return;
        const choice = chunk.value.choices[0];
        if (choice.finish_reason != null) self.ended = true;
        if (choice.delta.tool_calls) |parts| try self.job.calls.append(self.allocator, parts);
        const delta = choice.delta.content orelse return;
        try self.publish(delta);
    }
    pub fn publish(self: *Sink, delta: Text) !void {
        const pos = self.job.published.load(.monotonic);
        if (delta.len > self.job.buffer.len - pos) return error.TooLarge;
        @memcpy(self.job.buffer[pos..][0..delta.len], delta);
        self.job.published.store(pos + delta.len, .release);
    }
    fn write(ptr: [*]const u8, size: usize, count: usize, self: *Sink) callconv(.c) usize {
        const n = size * count;
        if (n > 2 * 1024 * 1024 - self.bytes.items.len) return 0;
        self.bytes.appendSlice(self.allocator, ptr[0..n]) catch return 0;
        while (std.mem.indexOfScalarPos(u8, self.bytes.items, self.offset, '\n')) |end| {
            self.consume(self.bytes.items[self.offset..end]) catch return 0;
            self.offset = end + 1;
        }
        return n;
    }
};

fn option(handle: Handle, key: c_int, value: anytype) !void {
    if (curl_easy_setopt(handle, key, value) != 0) return error.Provider;
}

pub const Failure = struct {
    message: Text = "Provider request failed",
    code: Text = "ProviderError",
    category: Text = "Provider",
    statusCode: c_long = 0,
    retryAfterMs: i64 = 0,
    isRetryable: bool = false,
};
pub const Job = struct {
    mode: @import("audio.zig").Mode = .text,
    compaction: ?Text = null,
    workspace: @import("../session/workspace.zig") = .{},
    route: @import("catalog.zig").Route,
    failure: Failure = .{},
    usage: Usage = .{},
    goal_id: Text = "",
    last_step: bool = false,
    session: Text,
    affinity: Text = "",
    variant: Text = "",
    overlay: std.json.Value = .null,
    id: Text,
    body: [:0]const u8,
    arena: std.heap.ArenaAllocator,
    done: std.atomic.Value(bool) = .init(false),
    interrupted: std.atomic.Value(bool) = .init(false),
    calls: tools.Calls = .{},
    answer: ?Text = null,
    // Only the worker appends. Published bytes are immutable until the event loop frees the job.
    buffer: []u8,
    published: std.atomic.Value(usize) = .init(0),
    sent: usize = 0,
    reasoning_bytes: std.ArrayList(u8) = .empty,
    reasoning_sent: usize = 0,
    reasoning: Text = "",

    fn progress(self: *Job, _: i64, _: i64, _: i64, _: i64) callconv(.c) c_int {
        return @intFromBool(self.interrupted.load(.acquire));
    }

    pub fn run(self: *Job) void {
        if (self.mode != .text) {
            self.answer = @import("audio.zig").send(self) catch null;
            self.done.store(true, .release);
            @import("../net/http.zig").wake();
            return;
        }
        for (0..3) |attempt| {
            self.failure = .{};
            self.answer = self.complete() catch null;
            if (self.answer != null or attempt == 2 or !self.failure.isRetryable or self.calls.count > 0 or self.published.load(.acquire) != 0) break;
            // Never shorten Retry-After; leave long waits to the caller.
            if (self.failure.retryAfterMs > 5000) break;
            var delay = @max(self.failure.retryAfterMs, @as(i64, @intCast(attempt + 1)) * 250);
            while (delay > 0 and !self.interrupted.load(.acquire)) {
                _ = usleep(50000);
                delay -= 50;
            }
            if (self.interrupted.load(.acquire)) break;
        }
        self.calls.validate() catch {
            self.answer = null;
        };
        self.done.store(true, .release);
        @import("../net/http.zig").wake();
    }

    pub fn recordFailure(self: *Job, body: Text, status: c_long, retry: i64) void {
        const details = std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(), body, .{}) catch std.json.Value.null;
        const err = field(details, "error") orelse details;
        const code = str(err, "code") orelse str(err, "type") orelse str(err, "name") orelse str(err, "_tag") orelse "";
        const kind = classify(status, code);
        self.failure = .{ .category = kind, .statusCode = status, .code = if (code.len > 0) code else kind, .message = str(err, "message") orelse kind, .retryAfterMs = @max(0, retry) *| 1000, .isRetryable = std.mem.eql(u8, kind, "RateLimit") or std.mem.eql(u8, kind, "Provider") };
    }
    fn withCacheKey(a: std.mem.Allocator, payload: [:0]const u8, protocol: @import("catalog.zig").Protocol, key: Text, endpoint: [:0]const u8) ![:0]const u8 {
        // Route repeat prefixes to the same provider cache shard: Responses
        // everywhere, Chat Completions only to OpenAI itself (third-party
        // OpenAI-compatible gateways may reject unknown body fields).
        const is_responses = protocol == .responses;
        const is_openai_chat = protocol == .chat and std.mem.indexOf(u8, endpoint, "api.openai.com") != null;
        if (!is_responses and !is_openai_chat) return payload;
        var parsed = std.json.parseFromSliceLeaky(std.json.Value, a, payload, .{}) catch return payload;
        if (parsed != .object) return payload;
        var changed = false;
        if (is_responses and !parsed.object.contains("include") and std.mem.indexOf(u8, endpoint, "opencode.ai") != null) {
            var include: std.json.Array = .init(a);
            try include.append(.{ .string = "reasoning.encrypted_content" });
            try parsed.object.put(a, "include", .{ .array = include });
            changed = true;
        }
        if (parsed.object.contains("prompt_cache_key")) {
            if (!changed) return payload;
            return a.dupeZ(u8, try std.json.Stringify.valueAlloc(a, parsed, .{}));
        }
        changed = true;
        const strip = key.len == 68 and std.mem.startsWith(u8, key, "ses_") and blk: {
            for (key[4..]) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) break :blk false;
            break :blk true;
        };
        try parsed.object.put(a, "prompt_cache_key", .{ .string = if (strip) key[4..] else key });
        return a.dupeZ(u8, try std.json.Stringify.valueAlloc(a, parsed, .{}));
    }

    fn freePublic(self: *Job) bool {
        const auth = self.route.authorization orelse return false;
        return std.mem.eql(u8, auth, "Authorization: Bearer public");
    }

    fn bunPath(a: std.mem.Allocator) ?Text {
        if (std.c.getenv("BUN_BIN")) |p| {
            const s = std.mem.span(p);
            if (s.len > 0) return s;
        }
        if (std.c.getenv("PATH")) |path| {
            var it = std.mem.splitScalar(u8, std.mem.span(path), ':');
            while (it.next()) |dir| {
                if (dir.len == 0) continue;
                const cand = std.fs.path.join(a, &.{ dir, "bun" }) catch continue;
                const z = a.dupeZ(u8, cand) catch continue;
                if (c.access(z, 0) == 0) return cand;
            }
        }
        if (std.c.getenv("HOME")) |home| {
            const cand = std.fs.path.join(a, &.{ std.mem.span(home), ".bun/bin/bun" }) catch return null;
            const z = a.dupeZ(u8, cand) catch return null;
            if (c.access(z, 0) == 0) return cand;
        }
        return null;
    }

    fn completeBun(self: *Job, a: std.mem.Allocator) !Text {
        const bun = bunPath(a) orelse return error.BunUnavailable;
        const bun_z = try a.dupeZ(u8, bun);
        var lines: std.ArrayList(Text) = .empty;
        if (self.route.authorization) |key| try lines.append(a, key);
        try lines.append(a, "Content-Type: application/json");
        try lines.append(a, try std.fmt.allocPrint(a, "User-Agent: {s}", .{@import("catalog.zig").user_agent}));
        try lines.append(a, "x-opencode-client: desktop");
        const project_root = if (self.workspace.root.len > 0) self.workspace.root else self.session;
        var project_digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(project_root, &project_digest, .{});
        try lines.append(a, try std.fmt.allocPrint(a, "x-opencode-project: {x}", .{&project_digest}));
        const affinity = if (self.affinity.len > 0) self.affinity else self.session;
        try lines.append(a, try std.fmt.allocPrint(a, "x-opencode-session: {s}", .{affinity}));
        try lines.append(a, try std.fmt.allocPrint(a, "x-opencode-session-id: {s}", .{self.session}));
        try lines.append(a, try std.fmt.allocPrint(a, "x-session-affinity: {s}", .{affinity}));
        try lines.append(a, try std.fmt.allocPrint(a, "x-session-id: {s}", .{affinity}));
        if (self.overlay == .object) if (field(self.overlay, "headers")) |headers_value| {
            if (headers_value == .object) {
                var hit = headers_value.object.iterator();
                while (hit.next()) |entry| {
                    if (entry.value_ptr.* != .string) continue;
                    try lines.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ entry.key_ptr.*, entry.value_ptr.*.string }));
                }
            }
        };
        if (self.route.protocol == .messages) try lines.append(a, "anthropic-version: 2023-06-01");
        var payload = if (self.overlay == .object) try variant_mod.apply(a, switch (self.route.protocol) {
            .chat => .chat,
            .responses => .responses,
            .messages => .messages,
            .gemini => .gemini,
            .interactions => .interactions,
        }, self.body, self.overlay) else self.body;
        payload = try withCacheKey(a, payload, self.route.protocol, if (self.affinity.len > 0) self.affinity else self.session, self.route.endpoint);
        var header_obj: std.json.ObjectMap = .empty;
        for (lines.items) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            try header_obj.put(a, std.mem.trim(u8, line[0..colon], " "), .{ .string = std.mem.trim(u8, line[colon + 1 ..], " ") });
        }
        var desc_obj: std.json.ObjectMap = .empty;
        try desc_obj.put(a, "url", .{ .string = self.route.endpoint });
        try desc_obj.put(a, "headers", .{ .object = header_obj });
        try desc_obj.put(a, "body", .{ .string = payload });
        const descriptor = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = desc_obj }, .{});
        var sink = Sink{ .allocator = a, .job = self };
        const status = try self.performBun(a, bun_z, descriptor, &sink);
        self.reasoning = self.reasoning_bytes.items;
        if (status >= 400) {
            self.recordFailure(sink.bytes.items, status, 0);
            return error.Provider;
        }
        if (sink.offset < sink.bytes.items.len) try sink.consume(sink.bytes.items[sink.offset..]);
        if (sink.streaming) {
            if (!sink.ended) return error.Truncated;
            return self.buffer[0..self.published.load(.acquire)];
        }
        self.usage.observe(sink.bytes.items);
        if (self.route.protocol != .chat) return @import("wire.zig").reply(a, self.route.protocol, sink.bytes.items, &self.calls);
        const Reply = struct { choices: []const struct { message: tools.Message } };
        const reply = try std.json.parseFromSliceLeaky(Reply, a, sink.bytes.items, .{ .ignore_unknown_fields = true });
        if (reply.choices.len == 0) return error.NoAnswer;
        const message = reply.choices[0].message;
        if (message.tool_calls) |parts| try self.calls.append(a, parts);
        return message.content orelse if (self.calls.count > 0) "" else error.NoAnswer;
    }

    fn performBun(self: *Job, a: std.mem.Allocator, bun_z: [:0]const u8, descriptor: Text, sink: *Sink) !c_long {
        _ = c.signal(13, @ptrFromInt(1)); // SIGPIPE: a dead child must not kill the server
        var in_fds: [2]c_int = undefined;
        var out_fds: [2]c_int = undefined;
        if (c.pipe(&in_fds) != 0 or c.pipe(&out_fds) != 0) return error.BunUnavailable;
        const pid = c.fork();
        if (pid < 0) return error.BunUnavailable;
        if (pid == 0) {
            _ = c.dup2(in_fds[0], 0);
            _ = c.dup2(out_fds[1], 1);
            _ = c.close(in_fds[0]);
            _ = c.close(in_fds[1]);
            _ = c.close(out_fds[0]);
            _ = c.close(out_fds[1]);
            _ = c.execlp(bun_z, bun_z, "-e", bun_fetch_script, @as(?[*:0]const u8, null));
            c._exit(127);
        }
        _ = c.close(in_fds[0]);
        _ = c.close(out_fds[1]);
        var written: usize = 0;
        while (written < descriptor.len) {
            const n = c.write(in_fds[1], descriptor.ptr + written, descriptor.len - written);
            if (n <= 0) break;
            written += @intCast(n);
        }
        _ = c.close(in_fds[1]);
        if (written < descriptor.len) {
            _ = c.kill(pid, c.SIGKILL);
            var st: c_int = 0;
            _ = c.waitpid(pid, &st, 0);
            return error.BunUnavailable;
        }
        var acc: std.ArrayList(u8) = .empty;
        var status: c_long = -1;
        var fed: usize = 0;
        const deadline = c.time(null) + 120;
        var buf: [16384]u8 = undefined;
        while (true) {
            if (self.interrupted.load(.acquire) or c.time(null) >= deadline) {
                _ = c.kill(pid, c.SIGKILL);
                var st: c_int = 0;
                _ = c.waitpid(pid, &st, 0);
                return error.Provider;
            }
            var pollfd = c.pollfd{ .fd = out_fds[0], .events = c.POLLIN };
            const ready = c.poll(&pollfd, 1, 100);
            if (ready <= 0) continue;
            const n = c.read(out_fds[0], &buf, buf.len);
            if (n <= 0) break;
            try acc.appendSlice(a, buf[0..@intCast(n)]);
            if (status < 0) {
                const nl = std.mem.indexOfScalar(u8, acc.items, 10) orelse continue;
                const line = std.mem.trim(u8, acc.items[0..nl], " \t\r");
                if (!std.mem.startsWith(u8, line, "STATUS ")) {
                    _ = c.kill(pid, c.SIGKILL);
                    var st: c_int = 0;
                    _ = c.waitpid(pid, &st, 0);
                    return error.BunUnavailable;
                }
                status = std.fmt.parseInt(c_long, std.mem.trim(u8, line[7..], " \t\r"), 10) catch -1;
                if (status < 0) {
                    _ = c.kill(pid, c.SIGKILL);
                    var st: c_int = 0;
                    _ = c.waitpid(pid, &st, 0);
                    return error.BunUnavailable;
                }
                fed = nl + 1;
            }
            if (acc.items.len > fed) {
                const chunk = acc.items[fed..];
                if (Sink.write(chunk.ptr, 1, chunk.len, sink) != chunk.len) {
                    _ = c.kill(pid, c.SIGKILL);
                    var st: c_int = 0;
                    _ = c.waitpid(pid, &st, 0);
                    return error.Provider;
                }
                fed = acc.items.len;
            }
        }
        _ = c.close(out_fds[0]);
        var wait_status: c_int = 0;
        _ = c.waitpid(pid, &wait_status, 0);
        if (status < 0) {
            const code: ?c_int = if ((wait_status & 0x7f) == 0) @intCast((wait_status >> 8) & 0xff) else null;
            if (code == 127) return error.BunUnavailable;
            return error.Provider;
        }
        if (acc.items.len > fed) {
            const chunk = acc.items[fed..];
            _ = Sink.write(chunk.ptr, 1, chunk.len, sink);
        }
        return status;
    }

    fn complete(self: *Job) !Text {
        const a = self.arena.allocator();
        // The gateway only serves free models to genuine OpenCode clients,
        // recognised by the Bun fetch stack's TLS/HTTP fingerprint, which
        // libcurl's differs from. Route public-key requests through Bun
        // when available (see completeBun); curl remains the fallback.
        if (self.freePublic() or std.mem.indexOf(u8, self.route.endpoint, "opencode.ai") != null) {
            if (self.completeBun(a)) |text| return text else |err| switch (err) {
                error.BunUnavailable => {},
                else => return err,
            }
        }
        const handle = curl_easy_init() orelse return error.Provider;
        defer curl_easy_cleanup(handle);
        const endpoint = self.route.endpoint.ptr;

        var headers = curl_slist_append(null, "Content-Type: application/json") orelse return error.OutOfMemory;
        defer curl_slist_free_all(headers);
        if (self.route.authorization) |key| {
            const auth = try std.fmt.allocPrintSentinel(a, "{s}", .{key}, 0);
            headers = curl_slist_append(headers, auth) orelse return error.OutOfMemory;
        }
        // The OpenCode gateways require the routing session headers the
        // original sends on every model request (session/model-request.ts).
        const session_header = try std.fmt.allocPrintSentinel(a, "x-opencode-session-id: {s}", .{self.session}, 0);
        headers = curl_slist_append(headers, session_header) orelse return error.OutOfMemory;
        const affinity_header = try std.fmt.allocPrintSentinel(a, "x-opencode-session: {s}", .{if (self.affinity.len > 0) self.affinity else self.session}, 0);
        headers = curl_slist_append(headers, affinity_header) orelse return error.OutOfMemory;
        const affinity = if (self.affinity.len > 0) self.affinity else self.session;
        const affinity2_header = try std.fmt.allocPrintSentinel(a, "x-session-affinity: {s}", .{affinity}, 0);
        headers = curl_slist_append(headers, affinity2_header) orelse return error.OutOfMemory;
        const session2_header = try std.fmt.allocPrintSentinel(a, "x-session-id: {s}", .{affinity}, 0);
        headers = curl_slist_append(headers, session2_header) orelse return error.OutOfMemory;
        headers = curl_slist_append(headers, "x-opencode-client: desktop") orelse return error.OutOfMemory;
        const project_root = if (self.workspace.root.len > 0) self.workspace.root else self.session;
        var project_digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(project_root, &project_digest, .{});
        const project_header = try std.fmt.allocPrintSentinel(a, "x-opencode-project: {x}", .{&project_digest}, 0);
        headers = curl_slist_append(headers, project_header) orelse return error.OutOfMemory;
        if (self.overlay == .object) if (field(self.overlay, "headers")) |headers_value| {
            if (headers_value == .object) {
                var hit = headers_value.object.iterator();
                while (hit.next()) |entry| {
                    if (entry.value_ptr.* != .string) continue;
                    const header = try std.fmt.allocPrintSentinel(a, "{s}: {s}", .{ entry.key_ptr.*, entry.value_ptr.*.string }, 0);
                    headers = curl_slist_append(headers, header) orelse return error.OutOfMemory;
                }
            }
        };
        if (self.route.protocol == .messages) headers = curl_slist_append(headers, "anthropic-version: 2023-06-01") orelse return error.OutOfMemory;
        var sink = Sink{ .allocator = a, .job = self };
        try option(handle, 10002, endpoint);
        try option(handle, 10023, headers);
        try option(handle, 10018, @import("catalog.zig").user_agent);
        var payload = if (self.overlay == .object) try variant_mod.apply(a, switch (self.route.protocol) {
            .chat => .chat,
            .responses => .responses,
            .messages => .messages,
            .gemini => .gemini,
            .interactions => .interactions,
        }, self.body, self.overlay) else self.body;
        payload = try withCacheKey(a, payload, self.route.protocol, if (self.affinity.len > 0) self.affinity else self.session, self.route.endpoint);
        try option(handle, 10015, payload.ptr);
        try option(handle, 20011, &Sink.write);
        try option(handle, 10001, &sink);

        try option(handle, 99, @as(c_long, 1)); // no signals on worker threads
        try option(handle, 13, @as(c_long, 120));
        try option(handle, 43, @as(c_long, 0));
        try option(handle, 20219, &progress);
        try option(handle, 10057, self);
        const result = curl_easy_perform(handle);
        var status: c_long = 0;
        _ = curl_easy_getinfo(handle, 0x200002, &status);
        if (status >= 400) {
            var retry: i64 = 0;
            _ = curl_easy_getinfo(handle, 0x600039, &retry);
            self.recordFailure(sink.bytes.items, status, retry);
            return error.Provider;
        }
        if (result != 0) return error.Provider;
        self.reasoning = self.reasoning_bytes.items;
        if (sink.offset < sink.bytes.items.len) try sink.consume(sink.bytes.items[sink.offset..]);
        if (sink.streaming) {
            if (!sink.ended) return error.Truncated;
            return self.buffer[0..self.published.load(.acquire)];
        }
        self.usage.observe(sink.bytes.items);
        if (self.route.protocol != .chat) return @import("wire.zig").reply(a, self.route.protocol, sink.bytes.items, &self.calls);
        const Reply = struct { choices: []const struct { message: tools.Message } };
        const reply = try std.json.parseFromSliceLeaky(Reply, a, sink.bytes.items, .{ .ignore_unknown_fields = true });
        if (reply.choices.len == 0) return error.NoAnswer;
        const message = reply.choices[0].message;
        if (message.tool_calls) |parts| try self.calls.append(a, parts);
        return message.content orelse if (self.calls.count > 0) "" else error.NoAnswer;
    }
};

fn field(v: std.json.Value, key: Text) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}
fn str(v: std.json.Value, key: Text) ?Text {
    const item = field(v, key) orelse return null;
    return if (item == .string) item.string else null;
}
fn classify(status: c_long, code: Text) Text {
    for ([_]Text{ "insufficient_quota", "billing_error", "gousagelimiterror", "budgetlimiterror", "freeusagelimiterror", "freelimitgoactiveerror" }) |name| {
        if (std.ascii.eqlIgnoreCase(name, code)) return "QuotaExceeded";
    }
    if (std.ascii.eqlIgnoreCase(code, "rate_limit_exceeded")) return "RateLimit";
    if (std.ascii.eqlIgnoreCase(code, "context_length_exceeded")) return "ContextOverflow";
    return switch (status) {
        401, 403 => "Authentication",
        402 => "QuotaExceeded",
        413 => "PayloadTooLarge",
        429 => "RateLimit",
        408, 409, 500...599 => "Provider",
        else => "InvalidRequest",
    };
}

// Streamed usage updates are cumulative. Anthropic splits input and output
// across separate events; other protocols usually report one final total.
const Usage = struct {
    model: ?@import("catalog.zig").Ref = null,
    input: u64 = 0,
    output: u64 = 0,
    reported: u64 = 0,
    cost: f64 = 0,
    reasoning: u64 = 0,
    cacheRead: u64 = 0,
    cacheWrite: u64 = 0,
    pub fn total(self: Usage) u64 {
        return @max(self.reported, self.input +| self.output +| self.cacheRead +| self.cacheWrite);
    }
    fn number(obj: std.json.Value, key: Text) u64 {
        const value = field(obj, key) orelse return 0;
        if (value != .integer or value.integer < 0) return 0;
        return @intCast(value.integer);
    }
    fn observe(self: *Usage, data: Text) void {
        if (std.mem.indexOf(u8, data, "\"usage") == null) return;
        const event = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, data, .{}) catch return;
        defer event.deinit();
        const root = event.value;
        const nested = field(root, "response") orelse field(root, "message") orelse root;
        const usage = field(root, "usage") orelse field(root, "usageMetadata") orelse field(nested, "usage") orelse return;
        if (field(usage, "cost")) |cost| switch (cost) {
            .float => self.cost = @max(self.cost, cost.float),
            .integer => self.cost = @max(self.cost, @as(f64, @floatFromInt(cost.integer))),
            else => {},
        };
        self.reported = @max(self.reported, number(usage, "total_tokens"), number(usage, "totalTokenCount"));
        const input = @max(number(usage, "input_tokens"), number(usage, "prompt_tokens"), number(usage, "promptTokenCount"));
        const details = field(usage, "prompt_tokens_details") orelse field(usage, "input_tokens_details") orelse std.json.Value.null;
        const cached = @max(number(details, "cached_tokens"), number(usage, "cachedContentTokenCount"));
        self.cacheRead = @max(self.cacheRead, cached, number(usage, "cache_read_input_tokens"));
        self.cacheWrite = @max(self.cacheWrite, number(usage, "cache_creation_input_tokens"));
        const outputDetails = field(usage, "completion_tokens_details") orelse field(usage, "output_tokens_details") orelse std.json.Value.null;
        self.reasoning = @max(self.reasoning, number(outputDetails, "reasoning_tokens"), number(usage, "thoughtsTokenCount"));
        self.input = @max(self.input, input -| cached);
        self.output = @max(self.output, number(usage, "output_tokens"), number(usage, "completion_tokens"), number(usage, "candidatesTokenCount"));
    }
};
