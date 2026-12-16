const std = @import("std");
const Db = @import("../store/database.zig");
const Registry = @import("registry.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eq = std.mem.eql;

pub const Goal = struct {
    id: Text = "",
    objective: Text = "",
    state: u32 = 0,
    budget: u32 = 0,
    used: u32 = 0,
    tokens: u64 = 0,
    token_budget: ?u64 = null,
    max_duration_seconds: ?u64 = null,
    elapsed_seconds: u64 = 0,
    active_since: ?u64 = null,
    limit_reason: ?Text = null,
    auto: bool = false,
    stalled: u32 = 0,
    evidence: Text = "",
    revision: u32 = 0,
    plan: ?Value = null,
};
const Input = struct {
    action: Text,
    max_auto_turns: ?u32 = null,
    token_budget: ?u64 = null,
    max_duration_seconds: ?u64 = null,
    auto: bool = false,
    progress: bool = false,
    objective: Text = "",
    budget: u32 = 0,
    evidence: Text = "",
    blocker: Text = "",
    plan: ?Value = null,
    expected_revision: ?u32 = null,
    plan_ops: ?[]const Operation = null,
    revisit_evidence: ?Text = null,
    goal_id: ?Text = null,
};
fn encode(a: Allocator, v: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, v, .{});
}
pub fn init(db: Db) !void {
    try db.exec("CREATE TABLE IF NOT EXISTS goal_history(session TEXT REFERENCES sessions ON DELETE CASCADE, goal TEXT, event TEXT, detail TEXT, created INTEGER DEFAULT(unixepoch()*1000))", &.{});
    try db.exec("CREATE INDEX IF NOT EXISTS goal_session ON goal_history(session)", &.{});
}
fn validateNative(a: Allocator, plan: Value, old: ?Value) !void {
    if (plan != .object) return error.Invalid;
    const criteria = plan.object.get("completionCriteria") orelse return error.Invalid;
    if (criteria != .array or criteria.array.items.len == 0) return error.Invalid;
    if (old) |prior| {
        const saved = prior.object.get("completionCriteria") orelse return error.Invalid;
        if (!eq(u8, try encode(a, saved), try encode(a, criteria))) return error.Conflict;
    }
    const phases = plan.object.get("phases") orelse return error.Invalid;
    if (phases != .array or phases.array.items.len == 0) return error.Invalid;
    for (phases.array.items) |phase| {
        if (phase != .object) return error.Invalid;
        const tasks = phase.object.get("tasks") orelse return error.Invalid;
        if (tasks != .array or tasks.array.items.len == 0) return error.Invalid;
        for (tasks.array.items) |task| {
            if (task != .object or task.object.get("id") == null) return error.Invalid;
            const status = task.object.get("status") orelse return error.Invalid;
            if (status != .string) return error.Invalid;
            if (eq(u8, status.string, "completed")) {
                const proof = task.object.get("evidence") orelse return error.Invalid;
                if (proof != .string or proof.string.len == 0) return error.Invalid;
            }
        }
    }
}
fn validate(registry: *Registry, a: Allocator, plan: Value, old: ?Value) !void {
    const plan_text = encode(a, plan) catch return validateNative(a, plan, old);
    const old_text = if (old) |prior| encode(a, prior) catch return validateNative(a, plan, old) else "";
    if (plan_text.len <= 262144 and old_text.len <= 262144) {
        if (registry.get("goal").callText(a, 10, plan_text, old_text)) |out| {
            if (eq(u8, out, "ok")) return;
            if (eq(u8, out, "Conflict")) return error.Conflict;
            if (eq(u8, out, "Invalid")) return error.Invalid;
        } else |_| {}
    }
    return validateNative(a, plan, old);
}

pub fn handle(db: Db, registry: *Registry, a: Allocator, sid: Text, body: ?Text) !Text {
    if (!registry.get("goal").active()) return error.NotFound;
    const saved = try db.query(a, "SELECT coalesce(goal,'{}') FROM sessions WHERE id=?", &.{sid});
    const input = std.json.parseFromSliceLeaky(Input, a, body orelse return saved, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
    if (eq(u8, input.action, "history")) return db.query(a, "SELECT json_group_array(json_object('id',goal,'action',event,'detail',json(detail),'created',created)) FROM (SELECT * FROM goal_history WHERE session=? ORDER BY rowid DESC LIMIT 100)", &.{sid});
    var current = try std.json.parseFromSliceLeaky(Goal, a, saved, .{ .ignore_unknown_fields = true });
    if (input.goal_id) |id| if (!eq(u8, id, current.id)) return error.Conflict;
    const actions = [_]Text{ "create", "pause", "resume", "complete", "cancel", "advance", "clear", "edit", "replace", "unmet", "plan", "checkpoint" };
    const index = for (actions, 0..) |action, i| {
        if (eq(u8, input.action, action)) break i;
    } else return error.Invalid;
    const planning = eq(u8, try db.query(a, "SELECT coalesce((SELECT agent FROM origins WHERE session=?),'build')", &.{sid}), "plan");
    if (planning and index == 2) return error.Conflict;
    const now = try seconds(db, a);
    accrue(&current, now);
    if (index == 5) {
        current.used +|= 1;
        current.stalled = if (input.progress) 0 else current.stalled +| 1;
    }
    if (index == 2) current.stalled = 0;
    const next = try registry.get("goal").run(.{ @intCast(index), current.state, current.used, current.budget });
    if (next > 6) return error.Conflict;
    switch (index) {
        0, 8 => {
            if (input.objective.len == 0) return error.Invalid;
            if (input.max_auto_turns == 0 or input.token_budget == 0 or input.max_duration_seconds == 0) return error.Invalid;
            current = .{ .max_duration_seconds = input.max_duration_seconds, .token_budget = input.token_budget, .id = try db.query(a, "SELECT 'goal_'||lower(hex(randomblob(12)))", &.{}), .objective = input.objective, .budget = input.max_auto_turns orelse if (input.auto and input.budget == 0) 25 else input.budget, .auto = input.auto };
        },
        3 => {
            if (input.evidence.len == 0) return error.Invalid;
            if (current.plan != null) {
                const outstanding = try db.query(a, "SELECT count(*) FROM json_each(?,'$.plan.phases') p,json_each(p.value,'$.tasks') t WHERE p.value->>'status' IS NOT 'completed' OR t.value->>'status' IS NOT 'completed'", &.{saved});
                if (!eq(u8, outstanding, "0")) return error.Conflict;
            }
            current.evidence = input.evidence;
        },
        6 => current = .{},
        7 => {
            if (input.objective.len == 0) return error.Invalid;
            current.objective = input.objective;
        },
        9 => {
            if (input.blocker.len == 0) return error.Invalid;
            current.evidence = input.blocker;
        },
        10 => {
            if (input.expected_revision != current.revision) return error.Conflict;
            if (input.plan != null and input.plan_ops != null) return error.Invalid;
            const plan = input.plan orelse try applyOperations(a, current.plan orelse return error.Conflict, input.plan_ops orelse return error.Invalid, input.revisit_evidence);
            try validate(registry, a, plan, current.plan);
            current.plan = plan;
            current.revision += 1;
        },
        11 => {
            if (input.evidence.len == 0) return error.Invalid;
            current.evidence = input.evidence;
        },
        else => {},
    }
    current.state = if (next == 1 and (planning or current.stalled >= 2)) 2 else next;
    current.active_since = if (current.state == 1) now else null;
    if (current.state == 5) current.limit_reason = "max_auto_turns";
    const result = try encode(a, current);
    try db.exec("SAVEPOINT goal_change", &.{});
    errdefer {
        db.exec("ROLLBACK TO goal_change", &.{}) catch {};
        db.exec("RELEASE goal_change", &.{}) catch {};
    }
    try db.exec("INSERT INTO goal_history(session,goal,event,detail) VALUES(?,?,?,?)", &.{ sid, current.id, input.action, body.? });
    try db.exec("UPDATE sessions SET goal=? WHERE id=?", &.{ result, sid });
    try db.exec("RELEASE goal_change", &.{});
    return result;
}

fn seconds(db: Db, a: Allocator) !u64 {
    return std.fmt.parseInt(u64, try db.query(a, "SELECT unixepoch()", &.{}), 10);
}
fn accrue(goal: *Goal, now: u64) void {
    if (goal.active_since) |since| goal.elapsed_seconds +|= now -| since;
    goal.active_since = if (goal.state == 1) now else null;
}

// Called within the step transaction, so a failed commit cannot double charge
// the goal. A replacement never inherits an earlier request's usage.
pub fn charge(db: Db, a: Allocator, sid: Text, id: Text, tokens: u64) !bool {
    if (id.len == 0) return false;
    const raw = try db.query(a, "SELECT coalesce(goal,'{}') FROM sessions WHERE id=?", &.{sid});
    var goal = try std.json.parseFromSliceLeaky(Goal, a, raw, .{ .ignore_unknown_fields = true });
    if (!eq(u8, goal.id, id)) return false;
    accrue(&goal, try seconds(db, a));
    goal.tokens +|= tokens;
    if (goal.state == 1) {
        if (goal.token_budget) |limit| if (goal.tokens >= limit) {
            goal.limit_reason = "token_budget";
        };
        if (goal.max_duration_seconds) |limit| if (goal.elapsed_seconds >= limit) {
            goal.limit_reason = "max_duration_seconds";
        };
        if (goal.limit_reason != null) {
            goal.state = 5;
            goal.active_since = null;
            const detail = try encode(a, .{ .reason = goal.limit_reason, .tokens = goal.tokens, .elapsed_seconds = goal.elapsed_seconds });
            try db.exec("INSERT INTO goal_history(session,goal,event,detail) VALUES(?,?,'exhausted',?)", &.{ sid, id, detail });
        }
    }
    try db.exec("UPDATE sessions SET goal=? WHERE id=?", &.{ try encode(a, goal), sid });
    return goal.state == 5;
}

const Operation = struct {
    op: enum { set_phase, set_task, append_decision },
    phase_id: ?Text = null,
    task_id: ?Text = null,
    status: ?enum { pending, in_progress, completed, blocked } = null,
    blocker: ?Text = null,
    verification: ?Text = null,
    evidence: ?Text = null,
    decision: ?Text = null,
};

fn matches(item: *const Value, id: Text) bool {
    const key = item.object.get("id") orelse return false;
    return key == .string and eq(u8, key.string, id);
}

fn target(plan: *Value, op: Operation) !*Value {
    const phases = plan.object.getPtr("phases") orelse return error.Invalid;
    var result: ?*Value = null;
    for (phases.array.items) |*phase| {
        if (op.op == .set_phase) {
            if (!matches(phase, op.phase_id orelse return error.Invalid)) continue;
            if (result != null) return error.Conflict;
            result = phase;
            continue;
        }
        const tasks = phase.object.getPtr("tasks") orelse return error.Invalid;
        for (tasks.array.items) |*task| {
            if (!matches(task, op.task_id orelse return error.Invalid)) continue;
            if (result != null) return error.Conflict;
            result = task;
        }
    }
    return result orelse error.NotFound;
}

fn applyOperations(a: Allocator, previous: Value, ops: []const Operation, revisit: ?Text) !Value {
    if (ops.len == 0 or ops.len > 32) return error.Invalid;
    var plan = try std.json.parseFromSliceLeaky(Value, a, try encode(a, previous), .{});
    for (ops) |op| {
        if (op.op == .append_decision) {
            const decision = op.decision orelse return error.Invalid;
            if (std.mem.trim(u8, decision, " \t\r\n").len == 0 or decision.len > 2000) return error.Invalid;
            if (!plan.object.contains("decisions")) try plan.object.put(a, "decisions", try std.json.parseFromSliceLeaky(Value, a, "[]", .{}));
            const decisions = plan.object.getPtr("decisions").?;
            if (decisions.* != .array or decisions.array.items.len >= 32) return error.Invalid;
            try decisions.array.append(.{ .string = decision });
            continue;
        }
        const item = try target(&plan, op);
        const current = item.object.get("status") orelse return error.Invalid;
        if (current != .string) return error.Invalid;
        if (op.status) |status| {
            if (eq(u8, current.string, "completed") and status != .completed and std.mem.trim(u8, revisit orelse "", " \r\n\t").len == 0) return error.Conflict;
            try item.object.put(a, "status", .{ .string = @tagName(status) });
            if (status != .blocked) _ = item.object.orderedRemove("blocker");
        }
        if (op.blocker) |value| try item.object.put(a, "blocker", .{ .string = value });
        if (op.evidence) |value| try item.object.put(a, "evidence", .{ .string = value });
        if (op.verification) |value| try item.object.put(a, "verification", .{ .string = value });
        const status = item.object.get("status").?.string;
        const proof: Text = if (eq(u8, status, "blocked")) "blocker" else if (eq(u8, status, "completed")) (if (op.op == .set_task) "evidence" else "verification") else continue;
        const value = item.object.get(proof) orelse return error.Invalid;
        if (value != .string or std.mem.trim(u8, value.string, " \r\n\t").len == 0) return error.Invalid;
    }
    return plan;
}
