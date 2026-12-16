const std = @import("std");
var scratch: [16384]u8 = undefined;

export fn hook(operation: u32, length: u32, limit: u32, confidence: u32) u32 {
    if (operation == 0xffffffff) return @intFromPtr(&scratch);
    if (operation == 2) {
        const difficulty: u32 = if (length > 5000 or confidence > 50) 3 else if (length > 1200 or confidence > 12) 2 else if (length > 200) 1 else 0;
        return @intFromBool(difficulty >= limit);
    }
    if (operation == 3) return @min(length, @max(131072, limit *| 8192 +| confidence *| 4));
    if (operation == 4) return @intFromBool(length < limit);
    if (operation == 1) return if (confidence >= 900 and confidence <= 1000) @min(length, limit) else length;
    if (operation != 0 or length > scratch.len or limit < 4) return 0;
    const text = std.mem.trim(u8, scratch[0..length], " \t\r\n");
    var read: usize = 0;
    if (text.len > 0 and text[0] == '/') {
        while (read < text.len and !std.ascii.isWhitespace(text[read])) read += 1;
    }
    if (std.mem.trim(u8, text[read..], " \t\r\n").len < 8) return 0;
    var written: usize = 0;
    var space = false;
    var chars: usize = 0;
    var last: usize = 0;
    while (read < text.len) {
        const rest = text[read..];
        if (std.mem.startsWith(u8, rest, "```")) {
            const end = std.mem.indexOf(u8, rest[3..], "```") orelse break;
            read += end + 6;
            space = true;
            continue;
        }
        if (rest[0] == '<') {
            if (std.mem.indexOfScalar(u8, rest, '>')) |end| {
                read += end + 1;
                space = true;
                continue;
            }
        }
        if (std.mem.startsWith(u8, rest, "https://") or std.mem.startsWith(u8, rest, "http://")) {
            while (read < text.len and !std.ascii.isWhitespace(text[read])) read += 1;
            space = true;
            continue;
        }
        if (std.ascii.isWhitespace(rest[0]) or rest[0] == '`') {
            space = space or rest[0] != '`';
            read += 1;
            continue;
        }
        const width = std.unicode.utf8ByteSequenceLength(rest[0]) catch break;
        if (rest.len < width) break;
        const gap = space and written > 0;
        if (chars + @as(usize, @intFromBool(gap)) + 1 > limit) {
            if (chars == limit) written = last;
            if (written + 3 <= length) {
                @memcpy(scratch[written..][0..3], "…");
                written += 3;
            }
            break;
        }
        last = written;
        if (gap) {
            scratch[written] = ' ';
            written += 1;
            chars += 1;
        }
        space = false;
        for (0..width) |i| scratch[written + i] = rest[i];
        written += width;
        read += width;
        chars += 1;
    }
    return @intCast(written);
}
