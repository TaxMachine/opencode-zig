const std = @import("std");
const State = enum(u32) { absent, active, paused, complete, cancelled, exhausted, unmet };
const Action = enum(u32) { create, pause, resumeGoal, finish, cancel, advance, clear, edit, replace, unmet, plan, checkpoint };

// A zero budget means unlimited. Reject transitions instead of resurrecting a closed goal.
fn transition(action: u32, current: u32, used: u32, budget: u32) u32 {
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

export fn hook(action: u32, current: u32, used: u32, budget: u32) u32 {
    return transition(action, current, used, budget);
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
    const s1: []const u8 = if (l1 == 0) "" else @as([*]const u8, @ptrFromInt(p1))[0..l1];
    const s2: []const u8 = if (l2 == 0) "" else @as([*]const u8, @ptrFromInt(p2))[0..l2];
    const out: []const u8 = switch (op) {
        10 => blk: {
            const plan = std.json.parseFromSliceLeaky(GValue, a, s1, .{}) catch break :blk "Invalid";
            var old: ?GValue = null;
            if (l2 > 0) old = std.json.parseFromSliceLeaky(GValue, a, s2, .{}) catch null;
            break :blk validatePlan(a, plan, old);
        },
        40 => blk: {
            const env = std.json.parseFromSliceLeaky(GValue, a, s1, .{}) catch break :blk "";
            const outv = handleGoal(a, env) catch |err| blk2: {
                var done: std.json.ObjectMap = .empty;
                done.put(a, "error", .{ .string = @errorName(err) }) catch break :blk2 GValue{ .object = .empty };
                var env2: std.json.ObjectMap = .empty;
                env2.put(a, "done", .{ .object = done }) catch break :blk2 GValue{ .object = .empty };
                break :blk2 GValue{ .object = env2 };
            };
            break :blk std.json.Stringify.valueAlloc(a, outv, .{}) catch "";
        },
        41 => blk: {
            const env = std.json.parseFromSliceLeaky(GValue, a, s1, .{}) catch break :blk "";
            const outv = chargeGoal(a, env) catch break :blk "";
            break :blk std.json.Stringify.valueAlloc(a, outv, .{}) catch "";
        },
        else => "",
    };
    return (@as(u64, @intCast(out.len)) << 32) | @as(u64, @intCast(@intFromPtr(out.ptr)));
}
const GoalS = struct {
    id: []const u8 = "",
    objective: []const u8 = "",
    state: u32 = 0,
    budget: u32 = 0,
    used: u32 = 0,
    tokens: u64 = 0,
    token_budget: ?u64 = null,
    max_duration_seconds: ?u64 = null,
    elapsed_seconds: u64 = 0,
    active_since: ?u64 = null,
    limit_reason: ?[]const u8 = null,
    auto: bool = false,
    stalled: u32 = 0,
    evidence: []const u8 = "",
    revision: u32 = 0,
    plan: ?GValue = null,
};
const OperationS = struct {
    op: enum { set_phase, set_task, append_decision },
    phase_id: ?[]const u8 = null,
    task_id: ?[]const u8 = null,
    status: ?enum { pending, in_progress, completed, blocked } = null,
    blocker: ?[]const u8 = null,
    verification: ?[]const u8 = null,
    evidence: ?[]const u8 = null,
    decision: ?[]const u8 = null,
};
const InputS = struct {
    action: []const u8,
    max_auto_turns: ?u32 = null,
    token_budget: ?u64 = null,
    max_duration_seconds: ?u64 = null,
    auto: bool = false,
    progress: bool = false,
    objective: []const u8 = "",
    budget: u32 = 0,
    evidence: []const u8 = "",
    blocker: []const u8 = "",
    plan: ?GValue = null,
    expected_revision: ?u32 = null,
    plan_ops: ?[]const OperationS = null,
    revisit_evidence: ?[]const u8 = null,
    goal_id: ?[]const u8 = null,
};
fn gfield(obj: GValue, name: []const u8) GValue {
    return if (obj == .object) obj.object.get(name) orelse .null else .null;
}
fn gtext(v: GValue) []const u8 {
    return if (v == .string) v.string else "";
}
fn gint(v: GValue) i64 {
    return switch (v) {
        .integer => |x| x,
        .float => |x| @intFromFloat(x),
        else => 0,
    };
}
fn accrueG(goal: *GoalS, now: u64) void {
    if (goal.active_since) |since| goal.elapsed_seconds +|= now -| since;
    goal.active_since = if (goal.state == 1) now else null;
}
fn matchesG(item: *const GValue, id: []const u8) bool {
    const key = item.object.get("id") orelse return false;
    return key == .string and std.mem.eql(u8, key.string, id);
}
fn targetG(plan: *GValue, op: OperationS) !*GValue {
    const phases = plan.object.getPtr("phases") orelse return error.Invalid;
    var result: ?*GValue = null;
    for (phases.array.items) |*phase| {
        if (op.op == .set_phase) {
            if (!matchesG(phase, op.phase_id orelse return error.Invalid)) continue;
            if (result != null) return error.Conflict;
            result = phase;
            continue;
        }
        const tasks = phase.object.getPtr("tasks") orelse return error.Invalid;
        for (tasks.array.items) |*task| {
            if (!matchesG(task, op.task_id orelse return error.Invalid)) continue;
            if (result != null) return error.Conflict;
            result = task;
        }
    }
    return result orelse error.NotFound;
}
fn applyOps(a: std.mem.Allocator, previous: GValue, ops: []const OperationS, revisit: ?[]const u8) !GValue {
    if (ops.len == 0 or ops.len > 32) return error.Invalid;
    var plan = try std.json.parseFromSliceLeaky(GValue, a, encode(a, previous), .{});
    for (ops) |op| {
        if (op.op == .append_decision) {
            const decision = op.decision orelse return error.Invalid;
            if (std.mem.trim(u8, decision, " \t\n").len == 0 or decision.len > 2000) return error.Invalid;
            if (!plan.object.contains("decisions")) try plan.object.put(a, "decisions", try std.json.parseFromSliceLeaky(GValue, a, "[]", .{}));
            const decisions = plan.object.getPtr("decisions").?;
            if (decisions.* != .array or decisions.array.items.len >= 32) return error.Invalid;
            try decisions.array.append(.{ .string = decision });
            continue;
        }
        const item = try targetG(&plan, op);
        const current = item.object.get("status") orelse return error.Invalid;
        if (current != .string) return error.Invalid;
        if (op.status) |status| {
            if (std.mem.eql(u8, current.string, "completed") and status != .completed and std.mem.trim(u8, revisit orelse "", " \n\t").len == 0) return error.Conflict;
            try item.object.put(a, "status", .{ .string = @tagName(status) });
            if (status != .blocked) _ = item.object.orderedRemove("blocker");
        }
        if (op.blocker) |value| try item.object.put(a, "blocker", .{ .string = value });
        if (op.evidence) |value| try item.object.put(a, "evidence", .{ .string = value });
        if (op.verification) |value| try item.object.put(a, "verification", .{ .string = value });
        const status = item.object.get("status").?.string;
        const proof: []const u8 = if (std.mem.eql(u8, status, "blocked")) "blocker" else if (std.mem.eql(u8, status, "completed")) (if (op.op == .set_task) "evidence" else "verification") else continue;
        const value = item.object.get(proof) orelse return error.Invalid;
        if (value != .string or std.mem.trim(u8, value.string, " \n\t").len == 0) return error.Invalid;
    }
    return plan;
}
fn doneErr(a: std.mem.Allocator, name: []const u8) !GValue {
    var done: std.json.ObjectMap = .empty;
    try done.put(a, "error", .{ .string = name });
    var env: std.json.ObjectMap = .empty;
    try env.put(a, "done", .{ .object = done });
    return .{ .object = env };
}
fn doneVal(a: std.mem.Allocator, done: std.json.ObjectMap) !GValue {
    var env: std.json.ObjectMap = .empty;
    try env.put(a, "done", .{ .object = done });
    return .{ .object = env };
}
fn handleGoal(a: std.mem.Allocator, env: GValue) !GValue {
    const input = gfield(env, "input");
    const action_input = gfield(input, "actionInput");
    const now: u64 = @intCast(@max(0, @divTrunc(gint(gfield(env, "now")), 1000)));
    const input_s = std.json.parseFromSliceLeaky(InputS, a, encode(a, action_input), .{ .ignore_unknown_fields = true }) catch return doneErr(a, "Invalid");
    if (std.mem.eql(u8, input_s.action, "history")) {
        var done: std.json.ObjectMap = .empty;
        try done.put(a, "text", .{ .string = encode(a, gfield(input, "history")) });
        return doneVal(a, done);
    }
    var current = std.json.parseFromSliceLeaky(GoalS, a, encode(a, gfield(input, "state")), .{ .ignore_unknown_fields = true }) catch GoalS{};
    if (input_s.goal_id) |id| {
        if (!std.mem.eql(u8, id, current.id)) return doneErr(a, "Conflict");
    }
    const actions = [_][]const u8{ "create", "pause", "resume", "complete", "cancel", "advance", "clear", "edit", "replace", "unmet", "plan", "checkpoint" };
    const index = for (actions, 0..) |action, i| {
        if (std.mem.eql(u8, input_s.action, action)) break i;
    } else return doneErr(a, "Invalid");
    const planning = gfield(input, "planning") == .bool and gfield(input, "planning").bool;
    if (planning and index == 2) return doneErr(a, "Conflict");
    accrueG(&current, now);
    if (index == 5) {
        current.used +|= 1;
        current.stalled = if (input_s.progress) 0 else current.stalled +| 1;
    }
    if (index == 2) current.stalled = 0;
    const next = transition(@intCast(index), current.state, current.used, current.budget);
    if (next > 6) return doneErr(a, "Conflict");
    switch (index) {
        0, 8 => {
            if (input_s.objective.len == 0) return doneErr(a, "Invalid");
            if ((input_s.max_auto_turns orelse 1) == 0 or (input_s.token_budget orelse 1) == 0 or (input_s.max_duration_seconds orelse 1) == 0) return doneErr(a, "Invalid");
            current = .{ .max_duration_seconds = input_s.max_duration_seconds, .token_budget = input_s.token_budget, .id = gtext(gfield(input, "new_id")), .objective = input_s.objective, .budget = input_s.max_auto_turns orelse if (input_s.auto and input_s.budget == 0) 25 else input_s.budget, .auto = input_s.auto };
        },
        3 => {
            if (input_s.evidence.len == 0) return doneErr(a, "Invalid");
            if (current.plan != null and gint(gfield(input, "outstanding")) != 0) return doneErr(a, "Conflict");
            current.evidence = input_s.evidence;
        },
        6 => current = .{},
        7 => {
            if (input_s.objective.len == 0) return doneErr(a, "Invalid");
            current.objective = input_s.objective;
        },
        9 => {
            if (input_s.blocker.len == 0) return doneErr(a, "Invalid");
            current.evidence = input_s.blocker;
        },
        10 => {
            const expected = input_s.expected_revision orelse return doneErr(a, "Conflict");
            if (expected != current.revision) return doneErr(a, "Conflict");
            if (input_s.plan != null and input_s.plan_ops != null) return doneErr(a, "Invalid");
            const plan = if (input_s.plan) |p| p else try applyOps(a, current.plan orelse return doneErr(a, "Conflict"), input_s.plan_ops orelse return doneErr(a, "Invalid"), input_s.revisit_evidence);
            const verdict = validatePlan(a, plan, current.plan);
            if (std.mem.eql(u8, verdict, "Conflict")) return doneErr(a, "Conflict");
            if (!std.mem.eql(u8, verdict, "ok")) return doneErr(a, "Invalid");
            current.plan = plan;
            current.revision +|= 1;
        },
        11 => {
            if (input_s.evidence.len == 0) return doneErr(a, "Invalid");
            current.evidence = input_s.evidence;
        },
        else => {},
    }
    current.state = if (next == 1 and (planning or current.stalled >= 2)) 2 else next;
    current.active_since = if (current.state == 1) now else null;
    if (current.state == 5) current.limit_reason = "max_auto_turns";
    var done: std.json.ObjectMap = .empty;
    try done.put(a, "responseText", .{ .string = try std.json.Stringify.valueAlloc(a, current, .{}) });
    var history: std.json.ObjectMap = .empty;
    try history.put(a, "event", .{ .string = input_s.action });
    try history.put(a, "detail", action_input);
    try done.put(a, "history", .{ .object = history });
    return doneVal(a, done);
}
fn chargeGoal(a: std.mem.Allocator, env: GValue) !GValue {
    const input = gfield(env, "input");
    const now: u64 = @intCast(@max(0, @divTrunc(gint(gfield(env, "now")), 1000)));
    const id = gtext(gfield(input, "id"));
    var done: std.json.ObjectMap = .empty;
    if (id.len == 0) {
        try done.put(a, "write", .{ .bool = false });
        try done.put(a, "exhausted", .{ .bool = false });
        return doneVal(a, done);
    }
    var goal = std.json.parseFromSliceLeaky(GoalS, a, encode(a, gfield(input, "state")), .{ .ignore_unknown_fields = true }) catch GoalS{};
    if (!std.mem.eql(u8, goal.id, id)) {
        try done.put(a, "write", .{ .bool = false });
        try done.put(a, "exhausted", .{ .bool = false });
        return doneVal(a, done);
    }
    accrueG(&goal, now);
    goal.tokens +|= @intCast(@max(0, gint(gfield(input, "tokens"))));
    var history: std.json.ObjectMap = .empty;
    if (goal.state == 1) {
        if (goal.token_budget) |limit| {
            if (goal.tokens >= limit) goal.limit_reason = "token_budget";
        }
        if (goal.max_duration_seconds) |limit| {
            if (goal.elapsed_seconds >= limit) goal.limit_reason = "max_duration_seconds";
        }
        if (goal.limit_reason != null) {
            goal.state = 5;
            goal.active_since = null;
            var detail: std.json.ObjectMap = .empty;
            try detail.put(a, "reason", .{ .string = goal.limit_reason.? });
            try detail.put(a, "tokens", .{ .integer = @intCast(goal.tokens) });
            try detail.put(a, "elapsed_seconds", .{ .integer = @intCast(goal.elapsed_seconds) });
            try history.put(a, "event", .{ .string = "exhausted" });
            try history.put(a, "detail", .{ .object = detail });
        }
    }
    try done.put(a, "write", .{ .bool = true });
    try done.put(a, "stateText", .{ .string = try std.json.Stringify.valueAlloc(a, goal, .{}) });
    try done.put(a, "exhausted", .{ .bool = goal.state == 5 });
    if (history.count() > 0) try done.put(a, "history", .{ .object = history });
    return doneVal(a, done);
}
