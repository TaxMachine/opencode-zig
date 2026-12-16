const std = @import("std");
var scratch: [16384]u8 = undefined;

// Preserve the first lines and diagnostic lines, folding adjacent repeats.
fn preview(bytes: u32, limit: u32) u32 {
    if (bytes > scratch.len) return 0;
    const max = @min(bytes, limit);
    var output: usize = 0;
    var lines = std.mem.splitScalar(u8, scratch[0..bytes], '\n');
    var previous: u64 = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (output > max / 2 and std.mem.indexOf(u8, line, "error") == null and std.mem.indexOf(u8, line, "failed") == null and std.mem.indexOf(u8, line, "warning") == null) continue;
        const hash = std.hash.Wyhash.hash(0, line);
        if (hash == previous) continue;
        previous = hash;
        if (output >= max) break;
        if (output != 0) {
            scratch[output] = '\n';
            output += 1;
        }
        var count = @min(line.len, max - output);
        while (count > 0 and !std.unicode.utf8ValidateSlice(line[0..count])) count -= 1;
        std.mem.copyForwards(u8, scratch[output..][0..count], line[0..count]);
        output += count;
    }
    return @intCast(output);
}
export fn hook(operation: u32, bytes: u32, remaining: u32, requested: u32) u32 {
    return switch (operation) {
        0xffffffff => @intFromPtr(&scratch),
        0 => @min(bytes, remaining),
        2 => @min(requested, 20),
        3 => preview(bytes, remaining),
        else => 0,
    };
}
