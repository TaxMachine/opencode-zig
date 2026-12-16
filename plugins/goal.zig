const std = @import("std");
const State = enum(u32) { absent, active, paused, complete, cancelled, exhausted, unmet };
const Action = enum(u32) { create, pause, resumeGoal, finish, cancel, advance, clear, edit, replace, unmet, plan, checkpoint };

// A zero budget means unlimited. Reject transitions instead of resurrecting a closed goal.
export fn hook(action: u32, current: u32, used: u32, budget: u32) u32 {
    if (current > 6 or action > 11) return 255;
    const state: State = @enumFromInt(current);
    const closed = state == .complete or state == .cancelled or state == .exhausted or state == .unmet;
    const next: State = switch (@as(Action, @enumFromInt(action))) {
        .create => if (state == .absent or closed) .active else return 255,
        .pause => if (state == .active) .paused else return 255,
        .resumeGoal => if (state == .paused) .active else return 255,
        .finish => if (state == .active) .complete else return 255,
        .cancel => if (state == .active or state == .paused) .cancelled else return 255,
        .advance => if (state != .active) return 255 else if (budget > 0 and used >= budget) .exhausted else .active,
        .clear => .absent,
        .edit, .plan, .checkpoint => if (state == .active or state == .paused) state else return 255,
        .replace => .active,
        .unmet => if (state == .active) .unmet else return 255,
    };
    return @intFromEnum(next);
}

const GValue = std.json.Value;
var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

export fn alloc(len: u32) u32 {
    const buf = arena.allocator().alloc(u8, len) catch return 0;
    return @intCast(@intFromPtr(buf.ptr));
}

fn encode(a: std.mem.Allocator, v: GValue) []const u8 {
    return std.json.Stringify.valueAlloc(a, v, .{}) catch return "";
}

fn validatePlan(a: std.mem.Allocator, plan: GValue, old: ?GValue) []const u8 {
    if (plan != .object) return "Invalid";
    const criteria = plan.object.get("completionCriteria") orelse return "Invalid";
    if (criteria != .array or criteria.array.items.len == 0) return "Invalid";
    if (old) |prior| {
        if (prior != .object) return "Invalid";
        const saved = prior.object.get("completionCriteria") orelse return "Invalid";
        if (!std.mem.eql(u8, encode(a, saved), encode(a, criteria))) return "Conflict";
    }
    const phases = plan.object.get("phases") orelse return "Invalid";
    if (phases != .array or phases.array.items.len == 0) return "Invalid";
    for (phases.array.items) |phase| {
        if (phase != .object) return "Invalid";
        const tasks = phase.object.get("tasks") orelse return "Invalid";
        if (tasks != .array or tasks.array.items.len == 0) return "Invalid";
        for (tasks.array.items) |task| {
            if (task != .object or task.object.get("id") == null) return "Invalid";
            const status = task.object.get("status") orelse return "Invalid";
            if (status != .string) return "Invalid";
            if (std.mem.eql(u8, status.string, "completed")) {
                const proof = task.object.get("evidence") orelse return "Invalid";
                if (proof != .string or proof.string.len == 0) return "Invalid";
            }
        }
    }
    return "ok";
}

export fn invoke2(op: u32, p1: u32, l1: u32, p2: u32, l2: u32) u64 {
    const a = arena.allocator();
    const out: []const u8 = blk: {
        if (op != 10) break :blk "";
        const plan = std.json.parseFromSliceLeaky(GValue, a, if (l1 == 0) "" else @as([*]const u8, @ptrFromInt(p1))[0..l1], .{}) catch break :blk "Invalid";
        var old: ?GValue = null;
        if (l2 > 0) old = std.json.parseFromSliceLeaky(GValue, a, @as([*]const u8, @ptrFromInt(p2))[0..l2], .{}) catch null;
        break :blk validatePlan(a, plan, old);
    };
    return (@as(u64, @intCast(out.len)) << 32) | @as(u64, @intCast(@intFromPtr(out.ptr)));
}
