const std = @import("std");
const Module = @import("runtime.zig").Module;
const Text = []const u8;
const Registry = @This();
const Status = enum(u8) { loading, active, failed };
const Plugin = struct {
    name: Text,
    id: Text,
    status: std.atomic.Value(Status) = .init(.loading),
    module: Module = undefined,
    failure: ?Text = null,

    fn load(self: *Plugin, io: std.Io, dir: Text) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        self.module = Module.load(io, arena.allocator(), dir, self.name) catch |err| {
            std.log.err("{s}: {t}", .{ self.name, err });
            self.failure = @errorName(err);
            self.status.store(.failed, .release);
            return;
        };
        self.status.store(.active, .release);
    }
    pub fn active(self: *const Plugin) bool {
        return self.status.load(.acquire) == .active;
    }
    pub fn transform(self: *const Plugin, operation: u32, bytes: []u8, limit: u32) !usize {
        if (!self.active()) return error.NotFound;
        return self.module.transform(operation, bytes, limit);
    }
    pub fn callText(self: *const Plugin, a: std.mem.Allocator, operation: u32, in1: []const u8, in2: []const u8) ![]u8 {
        if (!self.active()) return error.NotFound;
        return self.module.callText(a, operation, in1, in2);
    }
    pub fn run(self: *const Plugin, values: [4]u32) !u32 {
        if (self.status.load(.acquire) != .active) return error.NotFound;
        return self.module.run(values);
    }
};

goal: Plugin = .{ .name = "goal", .id = "local.goal-mode.server" },
context: Plugin = .{ .name = "context-mode", .id = "context-mode" },
governor: Plugin = .{ .name = "decisions-governor", .id = "opencode-decisions-governor" },
finished: std.atomic.Value(bool) = .init(false),
// Set once every plugin is active or failed; drains wait for it so a
// prompt admitted during startup is not run without routing and tools.
settled: std.atomic.Value(bool) = .init(false),

pub fn load(self: *Registry, io: std.Io, dir: Text) void {
    inline for (.{ &self.goal, &self.context, &self.governor }) |plugin| plugin.load(io, dir);
    self.finished.store(true, .release);
    self.settled.store(true, .release);
    @import("../net/http.zig").wake();
}
pub fn deinit(self: *Registry) void {
    inline for (.{ &self.goal, &self.context, &self.governor }) |plugin| {
        if (plugin.status.load(.acquire) == .active) plugin.module.deinit();
    }
}
pub fn list(self: *Registry, a: std.mem.Allocator, directory: Text, plugin_dir: Text) !Text {
    const Entry = struct {
        id: Text,
        source: struct { type: Text = "local", path: Text },
        features: struct { server: bool = true } = .{},
        state: struct { status: Text, @"error": ?Text },
    };
    var items: std.ArrayList(Entry) = .empty;
    inline for (.{ &self.goal, &self.context, &self.governor }) |plugin| {
        const status = plugin.status.load(.acquire);
        if (status != .loading) {
            const path = try std.fmt.allocPrint(a, "{s}/{s}.wasm", .{ plugin_dir, plugin.name });
            try items.append(a, .{
                .id = plugin.id,
                .source = .{ .path = path },
                .state = .{ .status = @tagName(status), .@"error" = plugin.failure },
            });
        }
    }
    const response = .{ .location = .{ .directory = directory }, .data = items.items };
    return std.json.Stringify.valueAlloc(a, response, .{ .emit_null_optional_fields = false });
}
