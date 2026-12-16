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
