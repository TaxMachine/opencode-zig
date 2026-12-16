//! Keep terminal emulation separate from the raw WebSocket replay buffer.
const std = @import("std");
const Screen = @This();
const Handle = *anyopaque;
const Draw = *const fn (Handle, u64, ?[*]const u32, usize, c_uint, c_uint, c_uint, Handle, c_ulong, Handle) callconv(.c) c_int;
const Write = *const fn (Handle, [*]const u8, usize, ?Handle) callconv(.c) void;
extern fn tsm_screen_new(*?Handle, ?Handle, ?Handle) c_int;
extern fn tsm_screen_unref(Handle) void;
extern fn tsm_screen_set_max_sb(Handle, c_uint) void;
extern fn tsm_screen_resize(Handle, c_uint, c_uint) c_int;
extern fn tsm_screen_get_cursor_x(Handle) c_uint;
extern fn tsm_screen_get_cursor_y(Handle) c_uint;
extern fn tsm_screen_sb_get_line_count(Handle) c_uint;
extern fn tsm_screen_sb_up(Handle, c_uint) void;
extern fn tsm_screen_sb_down(Handle, c_uint) void;
extern fn tsm_screen_sb_reset(Handle) void;
extern fn tsm_screen_draw(Handle, Draw, Handle) c_ulong;
extern fn tsm_vte_new(*?Handle, Handle, Write, ?Handle, ?Handle, ?Handle) c_int;
extern fn tsm_vte_unref(Handle) void;
extern fn tsm_vte_input(Handle, [*]const u8, usize) void;

screen: Handle,
vte: Handle,

// The attached frontend owns terminal replies. A second responder would
// duplicate device reports in the shell's input stream.
fn ignore(_: Handle, _: [*]const u8, _: usize, _: ?Handle) callconv(.c) void {}

pub fn init(cols: u16, rows: u16) !Screen {
    var handle: ?Handle = null;
    if (tsm_screen_new(&handle, null, null) != 0) return error.OutOfMemory;
    errdefer tsm_screen_unref(handle.?);
    var vte: ?Handle = null;
    if (tsm_vte_new(&vte, handle.?, ignore, null, null, null) != 0) return error.OutOfMemory;
    errdefer tsm_vte_unref(vte.?);
    const result = Screen{ .screen = handle.?, .vte = vte.? };
    try result.resize(cols, rows);
    return result;
}
pub fn deinit(self: Screen) void {
    tsm_vte_unref(self.vte);
    tsm_screen_unref(self.screen);
}
pub fn resize(self: Screen, cols: u16, rows: u16) !void {
    if (cols == 0 or rows == 0 or @as(usize, cols) * rows > 262144) return error.Invalid;
    if (tsm_screen_resize(self.screen, cols, rows) != 0) return error.OutOfMemory;
    tsm_screen_set_max_sb(self.screen, @min(4096, 262144 / @as(u32, cols)));
}
pub fn feed(self: Screen, bytes: []const u8) void {
    tsm_vte_input(self.vte, bytes.ptr, bytes.len);
}
const Render = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    remaining: usize,
    columns: usize,
    failed: bool = false,
    fn draw(_: Handle, _: u64, chars: ?[*]const u32, len: usize, width: c_uint, x: c_uint, y: c_uint, _: Handle, _: c_ulong, ctx: Handle) callconv(.c) c_int {
        const out: *Render = @ptrCast(@alignCast(ctx));
        if (out.failed or y >= out.remaining) return 0;
        out.cell(chars, len, width, x) catch {
            out.failed = true;
        };
        return 0;
    }
    fn cell(self: *Render, chars: ?[*]const u32, len: usize, width: c_uint, x: c_uint) !void {
        if (width != 0) {
            if (len == 0 or chars == null) try self.bytes.append(self.allocator, ' ') else for (chars.?[0..len]) |point| {
                var encoded: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(std.math.cast(u21, point) orelse 0xfffd, &encoded) catch continue;
                try self.bytes.appendSlice(self.allocator, encoded[0..n]);
            }
        }
        if (x + 1 == self.columns) {
            while (self.bytes.items.len > 0 and self.bytes.items[self.bytes.items.len - 1] == ' ') _ = self.bytes.pop();
            try self.bytes.append(self.allocator, '\n');
        }
    }
};
const View = struct { text: []const u8, cols: u16, rows: u16, cursor: struct { x: u32, y: u32 } };
pub fn view(self: Screen, a: std.mem.Allocator, cols: u16, rows: u16, lines: u16) !View {
    const cursor_x = tsm_screen_get_cursor_x(self.screen);
    const cursor_y = tsm_screen_get_cursor_y(self.screen);
    const history = @min(lines -| rows, tsm_screen_sb_get_line_count(self.screen));
    var out = Render{ .allocator = a, .remaining = history, .columns = cols };
    defer tsm_screen_sb_reset(self.screen);
    if (history > 0) tsm_screen_sb_up(self.screen, history);
    while (out.remaining > 0) {
        _ = tsm_screen_draw(self.screen, Render.draw, &out);
        const step = @min(rows, out.remaining);
        tsm_screen_sb_down(self.screen, @intCast(step));
        out.remaining -= step;
    }
    out.remaining = rows;
    _ = tsm_screen_draw(self.screen, Render.draw, &out);
    if (out.failed) return error.OutOfMemory;
    _ = out.bytes.pop();
    var text: []const u8 = out.bytes.items;
    for (0..rows -| lines) |_| {
        const end = std.mem.indexOfScalar(u8, text, '\n') orelse break;
        text = text[end + 1 ..];
    }
    return .{ .text = text, .cols = cols, .rows = rows, .cursor = .{ .x = cursor_x, .y = cursor_y } };
}
