//! Media sniffing for tool output: the same magic-byte rules the original
//! uses, so a file the model can see is a file the tool can hand over.
const std = @import("std");

pub const Text = []const u8;

/// A media file a tool handed over: the shape the original stores in a tool
/// result and the desktop renders (`{type:"file",uri,mime,name}`).
pub const File = struct {
    mime: Text,
    name: ?Text = null,
    uri: Text,
};

/// The media limit the original applies to a file a tool ingests.
pub const max_bytes = 20 * 1024 * 1024;

fn startsWith(bytes: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, bytes, prefix);
}

fn ascii(bytes: []const u8, start: usize, end: usize) []const u8 {
    if (start >= bytes.len or end > bytes.len or end <= start) return "";
    return bytes[start..end];
}

/// The original's text heuristic: no NUL bytes, valid UTF-8, few control
/// characters.
fn isText(bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    for (bytes) |byte| {
        if (byte == 0) return false;
    }
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    var controls: usize = 0;
    for (bytes) |byte| {
        if (byte < 9 or (byte > 13 and byte < 32)) controls += 1;
    }
    return @as(f64, @floatFromInt(controls)) / @as(f64, @floatFromInt(bytes.len)) <= 0.3;
}

/// The media type of a file's first bytes, or null when it is not media.
pub fn detect(bytes: []const u8) ?Text {
    if (startsWith(bytes, &.{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a })) return "image/png";
    if (startsWith(bytes, &.{ 0xff, 0xd8, 0xff })) return "image/jpeg";
    const signature = ascii(bytes, 0, 6);
    if (std.mem.eql(u8, signature, "GIF87a") or std.mem.eql(u8, signature, "GIF89a")) return "image/gif";
    if (bytes.len >= 18 and startsWith(bytes, &.{ 0x42, 0x4d })) {
        const dib = std.mem.readInt(u32, bytes[14..18], .little);
        for ([_]u32{ 12, 16, 40, 52, 56, 64, 108, 124 }) |size| {
            if (dib == size) return "image/bmp";
        }
    }
    if (startsWith(bytes, "%PDF-")) return "application/pdf";
    if (startsWith(bytes, "RIFF") and startsWith(bytes[8..], "WEBP")) return "image/webp";
    if (container(bytes)) |mime| {
        if (std.mem.startsWith(u8, mime, "audio/") or std.mem.startsWith(u8, mime, "video/") or
            std.mem.eql(u8, mime, "image/avif") or std.mem.eql(u8, mime, "image/heic")) return mime;
    }
    // A PDF that starts past a textual preamble is still a PDF.
    const head = ascii(bytes, 0, 1024);
    if (std.mem.indexOf(u8, head, "%PDF-")) |at| {
        if (at > 0 and isText(bytes[0..at]) and !isText(bytes)) return "application/pdf";
    }
    return null;
}

/// The model layer's container sniffer: audio, video and ISO-BMFF images.
fn container(bytes: []const u8) ?Text {
    if (bytes.len >= 12 and std.mem.eql(u8, ascii(bytes, 0, 4), "RIFF")) {
        const riff = ascii(bytes, 8, 12);
        if (std.mem.eql(u8, riff, "WEBP")) return "image/webp";
        if (std.mem.eql(u8, riff, "WAVE")) return "audio/wav";
        if (std.mem.eql(u8, riff, "AVI ")) return "video/x-msvideo";
    }
    if (bytes.len >= 12 and std.mem.eql(u8, ascii(bytes, 0, 4), "FORM")) {
        const form = ascii(bytes, 8, 12);
        if (std.mem.eql(u8, form, "AIFF") or std.mem.eql(u8, form, "AIFC")) return "audio/aiff";
    }
    if (startsWith(bytes, "%PDF")) return "application/pdf";
    if (bytes.len >= 12 and std.mem.eql(u8, ascii(bytes, 4, 8), "ftyp")) {
        const brand = ascii(bytes, 8, 12);
        const box_end = @min(std.mem.readInt(u32, bytes[0..4], .big), bytes.len);
        const generic = std.mem.eql(u8, brand, "mif1") or std.mem.eql(u8, brand, "msf1");
        var has_avif = false;
        var index: usize = 16;
        while (index + 4 <= box_end and index + 4 <= bytes.len) : (index += 4) {
            const compatible = ascii(bytes, index, index + 4);
            if (std.mem.eql(u8, compatible, "avif") or std.mem.eql(u8, compatible, "avis")) has_avif = true;
        }
        if (std.mem.eql(u8, brand, "avif") or std.mem.eql(u8, brand, "avis") or (generic and has_avif)) return "image/avif";
        if (generic or std.mem.eql(u8, brand, "heic") or std.mem.eql(u8, brand, "heix") or
            std.mem.eql(u8, brand, "hevc") or std.mem.eql(u8, brand, "hevx")) return "image/heic";
        if (std.mem.eql(u8, brand, "qt  ")) return "video/quicktime";
        if (std.mem.eql(u8, brand, "M4A ")) return "audio/mp4";
        return "video/mp4";
    }
    if (startsWith(bytes, &.{ 0x1a, 0x45, 0xdf, 0xa3 })) {
        const head = ascii(bytes, 4, 64);
        if (std.mem.indexOf(u8, head, "\x42\x82\x88matroska") != null) return "video/x-matroska";
        return "video/webm";
    }
    if (startsWith(bytes, "ID3") and bytes.len > 3 and bytes[3] >= 2 and bytes[3] <= 4) return "audio/mpeg";
    if (bytes.len >= 3 and bytes[0] == 0xff) {
        if ((bytes[1] & 0xf6) == 0xf0) return "audio/aac";
        const layer = (bytes[1] >> 1) & 0x03;
        if ((bytes[1] & 0xe0) == 0xe0 and ((bytes[1] >> 3) & 0x03) != 1 and
            (layer == 1 or layer == 2) and (bytes[2] >> 4) != 0x0f and ((bytes[2] >> 2) & 0x03) != 0x03) return "audio/mpeg";
    }
    if (startsWith(bytes, &.{ 0x4f, 0x67, 0x67, 0x53, 0x00 })) {
        if (std.mem.eql(u8, ascii(bytes, 28, 35), "\x80theora")) return "video/ogg";
        return "audio/ogg";
    }
    if (startsWith(bytes, "fLaC")) return "audio/flac";
    return null;
}

/// The media the original ingests from a tool read: images, PDFs and the
/// audio/video containers Gemini accepts.
pub fn ingestable(mime: Text) bool {
    const images = [_]Text{ "image/png", "image/jpeg", "image/gif", "image/webp", "application/pdf" };
    for (images) |known| {
        if (std.mem.eql(u8, mime, known)) return true;
    }
    const containers = [_]Text{
        "audio/wav",       "audio/mpeg",  "audio/aiff", "audio/aac",      "audio/ogg",
        "audio/flac",      "audio/mp4",   "video/mp4",  "video/mpeg",     "video/quicktime",
        "video/x-msvideo", "video/x-flv", "video/webm", "video/x-ms-wmv", "video/3gpp",
    };
    for (containers) |known| {
        if (std.mem.eql(u8, mime, known)) return true;
    }
    return false;
}

/// Whether the model can take this media inline as an image.
pub fn isImage(mime: Text) bool {
    return std.mem.startsWith(u8, mime, "image/");
}

/// The pixel size of an image, read from its header.
pub const Dim = struct { width: u32, height: u32, mime: Text };

/// The dimensions of a media file, when its header names them. The original
/// reports them so the context view can show what a picture cost.
pub fn dimensions(a: std.mem.Allocator, mime: Text, uri: Text) !?Dim {
    if (!isImage(mime)) return null;
    const head = (try dataPrefix(a, uri, 1024)) orelse return null;
    if (std.mem.startsWith(u8, head, &.{ 0x89, 0x50, 0x4e, 0x47 })) {
        if (head.len < 24) return null;
        return .{ .width = std.mem.readInt(u32, head[16..20], .big), .height = std.mem.readInt(u32, head[20..24], .big), .mime = mime };
    }
    if (std.mem.startsWith(u8, head, "GIF8")) {
        if (head.len < 10) return null;
        return .{ .width = std.mem.readInt(u16, head[6..8], .little), .height = std.mem.readInt(u16, head[8..10], .little), .mime = mime };
    }
    if (head.len >= 2 and head[0] == 0xff and head[1] == 0xd8) {
        var index: usize = 2;
        while (index + 9 <= head.len) {
            if (head[index] != 0xff) {
                index += 1;
                continue;
            }
            const marker = head[index + 1];
            if (marker == 0xd8 or marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) {
                index += 2;
                continue;
            }
            const length = std.mem.readInt(u16, head[index + 2 ..][0..2], .big);
            const is_frame = (marker >= 0xc0 and marker <= 0xc3) or (marker >= 0xc5 and marker <= 0xc7) or
                (marker >= 0xc9 and marker <= 0xcb) or (marker >= 0xcd and marker <= 0xcf);
            if (is_frame) {
                if (index + 9 > head.len) return null;
                return .{ .height = std.mem.readInt(u16, head[index + 5 ..][0..2], .big), .width = std.mem.readInt(u16, head[index + 7 ..][0..2], .big), .mime = mime };
            }
            if (length < 2) return null;
            index += 2 + length;
        }
        return null;
    }
    if (std.mem.startsWith(u8, head, "RIFF") and head.len >= 30 and std.mem.startsWith(u8, head[8..], "WEBP")) {
        const chunk = head[12..16];
        if (std.mem.eql(u8, chunk, "VP8 ")) {
            if (head.len < 30) return null;
            return .{ .width = std.mem.readInt(u16, head[26..28], .little) & 0x3fff, .height = std.mem.readInt(u16, head[28..30], .little) & 0x3fff, .mime = mime };
        }
        if (std.mem.eql(u8, chunk, "VP8L")) {
            if (head.len < 25) return null;
            const bits = std.mem.readInt(u32, head[21..25], .little);
            return .{ .width = (bits & 0x3fff) + 1, .height = ((bits >> 14) & 0x3fff) + 1, .mime = mime };
        }
        if (std.mem.eql(u8, chunk, "VP8X")) {
            if (head.len < 30) return null;
            const width = (@as(u32, head[24]) | (@as(u32, head[25]) << 8) | (@as(u32, head[26]) << 16)) + 1;
            const height = (@as(u32, head[27]) | (@as(u32, head[28]) << 8) | (@as(u32, head[29]) << 16)) + 1;
            return .{ .width = width, .height = height, .mime = mime };
        }
    }
    return null;
}

/// The first bytes of a data URL's payload.
fn dataPrefix(a: std.mem.Allocator, uri: Text, max: usize) !?[]u8 {
    const sep = std.mem.indexOf(u8, uri, ";base64,") orelse return null;
    const payload = uri[sep + 8 ..];
    const chars = @min(payload.len, (max / 3) * 4);
    const trimmed = payload[0 .. chars - (chars % 4)];
    if (trimmed.len == 0) return null;
    const size = std.base64.standard.Decoder.calcSizeForSlice(trimmed) catch return null;
    const out = try a.alloc(u8, size);
    _ = std.base64.standard.Decoder.decode(out, trimmed) catch return null;
    return out;
}

/// The label the original prints for a media file it read.
pub fn kind(mime: Text) Text {
    if (std.mem.eql(u8, mime, "application/pdf")) return "PDF";
    if (std.mem.startsWith(u8, mime, "audio/")) return "Audio";
    if (std.mem.startsWith(u8, mime, "video/")) return "Video";
    return "Image";
}
