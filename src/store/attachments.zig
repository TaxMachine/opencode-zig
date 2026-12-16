//! Snapshot attachments at admission. A retry or a later step must see the
//! original bytes even if the source changes after the prompt was queued.
const std = @import("std");
const Db = @import("database.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const limit = 20 * 1024 * 1024;

pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS queued_inputs(id TEXT PRIMARY KEY REFERENCES inbox ON DELETE CASCADE, extra TEXT, content TEXT)", &.{});
    try db.exec("CREATE TABLE IF NOT EXISTS message_inputs(id TEXT PRIMARY KEY REFERENCES messages ON DELETE CASCADE, extra TEXT, content TEXT)", &.{});
}

pub const Prompt = struct {
    text: Text,
    files: []const Value = &.{},
    metadata: ?Value = null,
};

fn field(file: Value, key: Text) !Text {
    if (file != .object) return error.Invalid;
    const value = file.object.get(key) orelse return "";
    if (value != .string) return error.Invalid;
    return value.string;
}

pub fn admit(io: std.Io, db: Db, a: Allocator, sid: Text, id: Text, prompt: Prompt) !void {
    if (prompt.files.len == 0 and prompt.metadata == null) return;
    var parts: std.ArrayList(Value) = .empty;
    if (prompt.text.len > 0) try parts.append(a, try textPart(a, prompt.text));
    var remaining: usize = limit;
    for (prompt.files) |file| {
        const uri = try field(file, "uri");
        var mime = try field(file, "mime");
        var bytes: Text = undefined;
        var url = uri;
        if (std.mem.startsWith(u8, uri, "data:")) {
            const sep = std.mem.indexOf(u8, uri, ";base64,") orelse return error.Invalid;
            mime = uri[5..sep];
            const encoded = uri[sep + 8 ..];
            const decoder = std.base64.standard.Decoder;
            const length = decoder.calcSizeForSlice(encoded) catch return error.Invalid;
            if (length > remaining) return error.Invalid;
            const buf = try a.alloc(u8, length);
            decoder.decode(buf, encoded) catch return error.Invalid;
            bytes = buf;
        } else if (std.mem.startsWith(u8, uri, "media:")) {
            const hash = uri[6..];
            mime = try db.query(a, "SELECT mime FROM assets JOIN referenced ON id=blob_id WHERE hash=? AND bytes<=CAST(? AS INTEGER)", &.{ hash, try std.fmt.allocPrint(a, "{d}", .{remaining}) });
            bytes = try db.bytesAt(a, "SELECT data FROM source_data WHERE hash=?", &.{hash});
        } else if (std.mem.startsWith(u8, uri, "file:///")) {
            const root = try db.query(a, "SELECT directory FROM sessions WHERE id=?", &.{sid});
            const local = try readLocal(io, a, root, uri[7..], remaining);
            bytes = local.bytes;
            if (mime.len == 0 or std.mem.eql(u8, mime, "application/octet-stream")) mime = local.mime;
        } else return error.Invalid;
        if (!std.mem.startsWith(u8, uri, "data:") and std.mem.startsWith(u8, mime, "image/")) {
            const encoder = std.base64.standard.Encoder;
            const encoded = encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes);
            url = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ mime, encoded });
        }
        if (bytes.len > remaining) return error.Invalid;
        remaining -= bytes.len;
        if (std.mem.startsWith(u8, mime, "text/") or std.mem.eql(u8, mime, "application/json")) {
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.Invalid;
            const text = try std.fmt.allocPrint(a, "Attachment: {s}\n{s}", .{ try field(file, "name"), bytes });
            try parts.append(a, try textPart(a, text));
            continue;
        }
        if (!std.mem.startsWith(u8, mime, "image/")) return error.Invalid;
        var image = try std.json.parseFromSliceLeaky(Value, a, "{\"type\":\"image_url\",\"image_url\":{}}", .{});
        try image.object.getPtr("image_url").?.object.put(a, "url", .{ .string = url });
        try parts.append(a, image);
    }
    const extra = try std.json.Stringify.valueAlloc(a, .{ .files = prompt.files, .metadata = prompt.metadata }, .{ .emit_null_optional_fields = false });
    const content = if (prompt.files.len == 0) "null" else try std.json.Stringify.valueAlloc(a, parts.items, .{});
    try db.exec("INSERT INTO queued_inputs VALUES(?,?,nullif(?,'null'))", &.{ id, extra, content });
}
fn textPart(a: Allocator, text: Text) !Value {
    var value = try std.json.parseFromSliceLeaky(Value, a, "{\"type\":\"text\"}", .{});
    try value.object.put(a, "text", .{ .string = text });
    return value;
}

const Local = struct { bytes: Text, mime: Text };
fn readLocal(io: std.Io, a: Allocator, root: Text, uri: Text, remaining: usize) !Local {
    var components = std.mem.splitScalar(u8, uri, '?');
    const path = std.Uri.percentDecodeInPlace(try a.dupe(u8, components.first()));
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.Invalid;
    const base = try std.Io.Dir.realPathFileAbsoluteAlloc(io, root, a);
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind != .file and stat.kind != .directory) return error.Invalid;
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    const real = buf[0..try file.realPath(io, &buf)];
    if (!std.mem.startsWith(u8, real, base)) return error.Invalid;
    if (base.len > 1 and real.len > base.len and real[base.len] != '/') return error.Invalid;
    const info = try file.stat(io);
    if (info.kind == .directory) {
        const dir = std.Io.Dir{ .handle = file.handle };
        var iterator = dir.iterate();
        var names: std.ArrayList(u8) = .empty;
        while (try iterator.next(io)) |entry| {
            if (names.items.len + entry.name.len + 2 > remaining) return error.Invalid;
            try names.appendSlice(a, entry.name);
            if (entry.kind == .directory) try names.append(a, '/');
            try names.append(a, '\n');
        }
        return .{ .bytes = names.items, .mime = "text/plain" };
    }
    if (info.kind != .file or info.size > remaining) return error.Invalid;
    const bytes = try a.alloc(u8, info.size);
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.Invalid;
    if (components.next()) |query| {
        var start: usize = 1;
        var end: usize = std.math.maxInt(usize);
        var params = std.mem.splitScalar(u8, query, '&');
        while (params.next()) |param| {
            var kv = std.mem.splitScalar(u8, param, '=');
            const key = kv.first();
            const n = std.fmt.parseInt(usize, kv.next() orelse return error.Invalid, 10) catch return error.Invalid;
            if (std.mem.eql(u8, key, "start")) start = n else if (std.mem.eql(u8, key, "end")) end = n else return error.Invalid;
        }
        if (start == 0 or end < start) return error.Invalid;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var line: usize = 1;
        while (line < start) : (line += 1) _ = lines.next() orelse return error.Invalid;
        const selected = lines.rest();
        while (line <= end) : (line += 1) _ = lines.next() orelse break;
        return .{ .bytes = selected[0 .. selected.len - lines.rest().len], .mime = "text/plain" };
    }
    const ext = std.fs.path.extension(path);
    const mime: Text = if (std.ascii.eqlIgnoreCase(ext, ".png")) "image/png" else if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) "image/jpeg" else if (std.ascii.eqlIgnoreCase(ext, ".webp")) "image/webp" else "text/plain";
    return .{ .bytes = bytes, .mime = mime };
}
