//! Small guest SDK for OpenCode Zig plugins; see plugins/README.md.
//!
//! The host ABI (src/plugins-host/runtime.zig) expects these exports:
//!
//!   hook(a, b, c, d) -> u32             numeric hook; a == 0xffffffff asks
//!                                       for the scratch offset (text ABI)
//!   alloc(len) -> ptr                   guest memory for host-written inputs
//!   invoke2(op, p1, l1, p2, l2) -> u64  text ops; result is (len << 32) | ptr
//!
//! A plugin is one Zig file beside this module: write the handlers, register
//! them, and the exports come for free:
//!
//!   const plugin = @import("plugin.zig");
//!
//!   fn hook(a: u32, b: u32, c: u32, d: u32) u32 {
//!       if (a == 0xffffffff) return plugin.scratchOffset();
//!       return 0;
//!   }
//!
//!   fn text(op: u32, s1: []const u8, s2: []const u8) []const u8 {
//!       const a = plugin.allocator();
//!       _ = a;
//!       return switch (op) {
//!           else => "",
//!       };
//!   }
//!
//!   comptime {
//!       _ = plugin.Base(hook, text); // pass null for text when hook-only
//!   }
//!
//! Do not re-export hook/alloc/invoke2 from the plugin; Base owns those
//! names. goal.zig is a minimal working example.
const std = @import("std");

pub const Value = std.json.Value;

/// Arena backing alloc and handler allocations; it lives for the store's
/// life and the host discards the store after every call.
pub var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

pub fn allocator() std.mem.Allocator {
    return arena.allocator();
}

/// 16 KiB scratch for the host's in-place text transforms: after
/// hook(0xffffffff, 0, 0, 0) returns the offset, the host writes the input
/// here, calls hook(op, len, limit, 0), and reads len bytes back.
pub var scratch: [16384]u8 = undefined;

pub fn scratchOffset() u32 {
    return @intFromPtr(&scratch);
}

/// JSON envelope helpers shared by the plugins' host calls.
pub const json = struct {
    pub fn field(obj: Value, name: []const u8) Value {
        return if (obj == .object) obj.object.get(name) orelse .null else .null;
    }
    pub fn text(v: Value) []const u8 {
        return if (v == .string) v.string else "";
    }
    pub fn int(v: Value) i64 {
        return switch (v) {
            .integer => |x| x,
            .float => |x| @intFromFloat(x),
            else => 0,
        };
    }
    pub fn encode(a: std.mem.Allocator, v: Value) []const u8 {
        return std.json.Stringify.valueAlloc(a, v, .{}) catch "";
    }
    pub fn parse(a: std.mem.Allocator, s: []const u8) ?Value {
        return std.json.parseFromSliceLeaky(Value, a, s, .{}) catch null;
    }
};

/// Wraps the plugin's handlers in the exports the host loads (the wasm
/// memory export is emitted automatically). textFn may be null for
/// hook-only plugins; the host then never calls invoke2.
pub fn Base(
    comptime hookFn: fn (a: u32, b: u32, c: u32, d: u32) u32,
    comptime textFn: ?fn (op: u32, s1: []const u8, s2: []const u8) []const u8,
) type {
    return struct {
        pub export fn alloc(len: u32) u32 {
            const buf = arena.allocator().alloc(u8, len) catch return 0;
            return @intCast(@intFromPtr(buf.ptr));
        }

        pub export fn hook(a: u32, b: u32, c: u32, d: u32) u32 {
            return hookFn(a, b, c, d);
        }

        pub export fn invoke2(op: u32, p1: u32, l1: u32, p2: u32, l2: u32) u64 {
            const out: []const u8 = if (textFn) |t| t(op, input(p1, l1), input(p2, l2)) else "";
            return (@as(u64, @intCast(out.len)) << 32) | @as(u64, @intCast(@intFromPtr(out.ptr)));
        }
    };
}

fn input(ptr: u32, len: u32) []const u8 {
    return if (len == 0) "" else @as([*]const u8, @ptrFromInt(ptr))[0..len];
}
