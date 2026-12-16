const std = @import("std");
const Catalog = @import("catalog.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Handle = *anyopaque;
extern fn curl_easy_init() ?Handle;
extern fn curl_easy_cleanup(Handle) void;
extern fn curl_easy_setopt(Handle, c_int, ...) c_int;
extern fn curl_easy_perform(Handle) c_int;
extern fn curl_easy_getinfo(Handle, c_int, ...) c_int;
extern fn curl_slist_append(?Handle, [*:0]const u8) ?Handle;
extern fn curl_slist_free_all(?Handle) void;
extern fn curl_mime_init(Handle) ?Handle;
extern fn curl_mime_free(Handle) void;
extern fn curl_mime_addpart(Handle) ?Handle;
extern fn curl_mime_name(Handle, [*:0]const u8) c_int;
extern fn curl_mime_filename(Handle, [*:0]const u8) c_int;
extern fn curl_mime_type(Handle, [*:0]const u8) c_int;
extern fn curl_mime_data(Handle, [*]const u8, usize) c_int;

pub const Mode = enum { text, transcription, webrtc, websocket };
pub const Voice = struct {
    model: Text,
    transport: struct { type: enum { webrtc, websocket }, sdp: ?Text = null, dcid: ?u32 = null },
    session: std.json.Value = .null,
};
pub const Recording = struct {
    model: Catalog.Ref,
    audio: struct { data: Text, mime: Text, name: ?Text = null },
    language: ?Text = null,
    prompt: ?Text = null,
};
pub fn models(a: Allocator, catalog: Catalog) !Text {
    var entries: std.ArrayList(struct { model: Text, name: Text, provider: Text, engine: Text = "openai", available: bool = true, transports: []const Text = &.{ "webrtc", "websocket" } }) = .empty;
    for (catalog.models) |model| {
        if (!std.mem.eql(u8, model.type, "realtime")) continue;
        try entries.append(a, .{ .model = try std.fmt.allocPrint(a, "{s}/{s}", .{ model.providerID, model.id }), .name = model.name, .provider = model.providerID });
    }
    return std.json.Stringify.valueAlloc(a, .{ .data = .{ .models = entries.items, .default = if (entries.items.len > 0) entries.items[0].model else null } }, .{});
}
fn part(form: Handle, name: [*:0]const u8, body: Text) !Handle {
    const entry = curl_mime_addpart(form) orelse return error.OutOfMemory;
    if (curl_mime_name(entry, name) != 0 or curl_mime_data(entry, body.ptr, body.len) != 0) return error.Mime;
    return entry;
}
fn recording(a: Allocator, form: Handle, model: Text, input: Recording) !void {
    const decoder = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(input.audio.data));
    try decoder.decode(bytes, input.audio.data);
    const mime = input.audio.mime;
    if (!std.mem.startsWith(u8, mime, "audio/") or std.mem.indexOfAny(u8, mime, "\x00\r\n") != null) return error.Invalid;
    const file = try part(form, "file", bytes);
    const filename = input.audio.name orelse try std.fmt.allocPrint(a, "audio.{s}", .{mime[6..]});
    if (curl_mime_filename(file, (try a.dupeZ(u8, filename)).ptr) != 0 or curl_mime_type(file, (try a.dupeZ(u8, mime)).ptr) != 0) return error.Mime;
    _ = try part(form, "model", model);
    if (input.language) |lang| _ = try part(form, "language", lang);
    if (input.prompt) |prompt| _ = try part(form, "prompt", prompt);
}
const Buffer = struct {
    bytes: std.ArrayList(u8) = .empty,
    a: Allocator,
    fn write(ptr: [*]const u8, size: usize, count: usize, self: *Buffer) callconv(.c) usize {
        const n = size * count;
        if (n > 2097152 - self.bytes.items.len) return 0;
        self.bytes.appendSlice(self.a, ptr[0..n]) catch return 0;
        return n;
    }
};
fn option(handle: Handle, key: c_int, v: anytype) !void {
    if (curl_easy_setopt(handle, key, v) != 0) return error.Transport;
}
fn parse(comptime T: type, a: Allocator, body: Text) !T {
    return std.json.parseFromSliceLeaky(T, a, body, .{ .ignore_unknown_fields = true });
}
pub fn send(job: anytype) !Text {
    const a = job.arena.allocator();
    const handle = curl_easy_init() orelse return error.OutOfMemory;
    defer curl_easy_cleanup(handle);
    const form = curl_mime_init(handle) orelse return error.OutOfMemory;
    defer curl_mime_free(form);
    var headers: ?Handle = null;
    defer curl_slist_free_all(headers);
    if (job.route.authorization) |key| headers = curl_slist_append(null, (try a.dupeZ(u8, key)).ptr) orelse return error.OutOfMemory;
    const base = job.route.endpoint;
    var suffix: Text = "/audio/transcriptions";
    if (job.mode == .transcription) {
        try recording(a, form, job.route.modelID, try parse(Recording, a, job.body));
    } else {
        const voice = try parse(Voice, a, job.body);
        var session = voice.session;
        if (session == .null) session = try parse(std.json.Value, a, "{}");
        if (session != .object) return error.Invalid;
        try session.object.put(a, "model", .{ .string = job.route.modelID });
        if (!session.object.contains("type")) try session.object.put(a, "type", .{ .string = "realtime" });
        if (job.mode == .webrtc) {
            suffix = if (voice.transport.dcid) |dcid| try std.fmt.allocPrint(a, "/realtime/calls?dcid={d}", .{dcid}) else "/realtime/calls";
            _ = try part(form, "sdp", voice.transport.sdp orelse return error.Invalid);
            _ = try part(form, "session", try std.json.Stringify.valueAlloc(a, session, .{}));
        } else {
            suffix = "/realtime/client_secrets";
            headers = curl_slist_append(headers, "Content-Type: application/json") orelse return error.OutOfMemory;
            const payload = try std.json.Stringify.valueAlloc(a, .{ .session = session }, .{});
            try option(handle, 10015, (try a.dupeZ(u8, payload)).ptr);
        }
    }
    if (job.mode != .websocket) try option(handle, 10269, form);
    const url = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ base, suffix }, 0);
    var response = Buffer{ .a = a };
    try option(handle, 10002, url.ptr);
    try option(handle, 10023, headers);
    try option(handle, 13, @as(c_long, 50));
    try option(handle, 20011, &Buffer.write);
    try option(handle, 10001, &response);
    if (curl_easy_perform(handle) != 0) return error.Transport;
    var status: c_long = 0;
    _ = curl_easy_getinfo(handle, 0x200002, &status);
    const data = response.bytes.items;
    if (status < 200 or status >= 300) {
        job.recordFailure(data, status, 0);
        return error.Provider;
    }
    switch (job.mode) {
        .text => unreachable,
        .transcription => {
            const reply = try parse(struct { text: Text, language: ?Text = null, duration: ?f64 = null }, a, data);
            return std.json.Stringify.valueAlloc(a, .{ .data = reply }, .{ .emit_null_optional_fields = false });
        },
        .webrtc => return std.json.Stringify.valueAlloc(a, .{ .data = .{ .transport = .{ .type = "webrtc", .sdp = data } } }, .{}),
        .websocket => {
            const reply = try parse(struct { value: Text, expires_at: i64 }, a, data);
            const socket = try std.fmt.allocPrint(a, "ws{s}/realtime?model={s}", .{ base[4..], job.route.modelID });
            return std.json.Stringify.valueAlloc(a, .{ .data = .{ .transport = .{ .type = "websocket", .url = socket, .token = reply.value, .expiresAt = reply.expires_at *| 1000 } } }, .{});
        },
    }
}
