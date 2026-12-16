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
    fn complete(self: *Job) !Text {
        const a = self.arena.allocator();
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
        const payload = if (self.overlay == .object) try variant_mod.apply(a, switch (self.route.protocol) {
            .chat => .chat,
            .responses => .responses,
            .messages => .messages,
            .gemini => .gemini,
            .interactions => .interactions,
        }, self.body, self.overlay) else self.body;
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
