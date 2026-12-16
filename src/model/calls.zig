const std = @import("std");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const List = std.ArrayList(u8);

pub const Delta = struct {
    index: ?usize = null,
    id: ?Text = null,
    function: ?struct { name: ?Text = null, arguments: ?Text = null } = null,
};
pub const Message = struct {
    content: ?Text = null,
    tool_calls: ?[]const Delta = null,
};

pub const Call = struct {
    id: List = .empty,
    name: List = .empty,
    arguments: List = .empty,

    pub fn wire(self: *const Call) Wire {
        return .{ .id = self.id.items, .function = .{ .name = self.name.items, .arguments = self.arguments.items } };
    }
};
pub const Wire = struct {
    id: Text,
    type: Text = "function",
    function: struct { name: Text, arguments: Text },
};

pub const Calls = struct {
    items: [8]Call = @splat(.{}),
    count: usize = 0,

    pub fn append(self: *Calls, a: Allocator, parts: []const Delta) !void {
        for (parts, 0..) |part, i| {
            const index = part.index orelse i;
            if (index >= self.items.len) return error.TooManyCalls;
            self.count = @max(index + 1, self.count);
            const call = &self.items[index];
            if (part.id) |id| try call.id.appendSlice(a, id);
            if (part.function) |func| {
                if (func.name) |name| try call.name.appendSlice(a, name);
                if (func.arguments) |args| try call.arguments.appendSlice(a, args);
            }
            if (call.id.items.len > 256 or call.name.items.len > 128 or call.arguments.items.len > 65536) return error.InvalidCall;
        }
    }
    pub fn validate(self: *const Calls) !void {
        for (self.items[0..self.count], 0..) |call, i| {
            if (call.id.items.len == 0 or call.name.items.len == 0) return error.InvalidCall;
            for (self.items[0..i]) |prev| {
                if (std.mem.eql(u8, prev.id.items, call.id.items)) return error.InvalidCall;
            }
        }
    }
};
