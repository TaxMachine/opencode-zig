const std = @import("std");
const Value = std.json.Value;
const Text = []const u8;
const Stream = @This();

// Provider block indices include text and reasoning. Map only tool blocks to
// dense call slots, retaining their provider index until the final fragment.
indices: [8]?i64 = @splat(null),

fn get(v: Value, key: Text) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
fn str(v: Value, key: Text) Text {
    const item = get(v, key);
    return if (item == .string) item.string else "";
}
fn eq(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}
fn index(event: Value) i64 {
    const n = get(event, "index");
    return if (n == .integer) n.integer else 0;
}
fn begin(self: *Stream, sink: anytype, event: Value, block: Value) !void {
    const calls = &sink.job.calls;
    if (calls.count >= self.indices.len) return error.TooManyCalls;
    self.indices[calls.count] = index(event);
    // Messages announce a call with an empty `input`, Interactions with `arguments`.
    const input = get(block, if (sink.job.route.protocol == .interactions) "arguments" else "input");
    const args = if (input == .object and input.object.count() > 0) try std.json.Stringify.valueAlloc(sink.allocator, input, .{}) else null;
    try calls.append(sink.allocator, &.{.{ .index = calls.count, .id = str(block, "id"), .function = .{ .name = str(block, "name"), .arguments = args } }});
}
fn fragment(self: *Stream, sink: anytype, event: Value, text: Text) !void {
    for (self.indices, 0..) |id, i| {
        if (id == null or id.? != index(event)) continue;
        try sink.job.calls.append(sink.allocator, &.{.{ .index = i, .function = .{ .arguments = text } }});
        return;
    }
    return error.InvalidToolIndex;
}
pub fn consume(self: *Stream, sink: anytype, data: Text) !void {
    var temp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer temp.deinit();
    const a = temp.allocator();
    const event = try std.json.parseFromSliceLeaky(Value, a, data, .{});
    const kind = str(event, "type");
    const delta = get(event, "delta");
    switch (sink.job.route.protocol) {
        .responses => {
            if (eq(kind, "response.output_text.delta")) try sink.publish(str(event, "delta"));
            if (eq(kind, "response.reasoning_text.delta")) try sink.job.reasoning_bytes.appendSlice(sink.allocator, str(event, "delta"));
            if (eq(kind, "response.reasoning_summary_text.delta")) try sink.job.reasoning_bytes.appendSlice(sink.allocator, str(event, "delta"));
            if (eq(kind, "response.output_item.done")) {
                const item = get(event, "item");
                if (eq(str(item, "type"), "function_call")) try sink.job.calls.append(sink.allocator, &.{.{ .index = sink.job.calls.count, .id = str(item, "call_id"), .function = .{ .name = str(item, "name"), .arguments = str(item, "arguments") } }});
            }
            if (eq(kind, "response.failed") or eq(kind, "response.incomplete")) return error.Provider;
            if (eq(kind, "response.completed")) {
                sink.ended = true;
                if (sink.job.reasoning_bytes.items.len == 0) {
                    const resp = get(event, "response");
                    const output = get(resp, "output");
                    if (output == .array) for (output.array.items) |item| {
                        if (!eq(str(item, "type"), "reasoning")) continue;
                        const summary = get(item, "summary");
                        if (summary == .array) for (summary.array.items) |part| try sink.job.reasoning_bytes.appendSlice(sink.allocator, str(part, "text"));
                    };
                }
            }
        },
        .messages => {
            const block = get(event, "content_block");
            if (eq(kind, "content_block_start")) {
                if (eq(str(block, "type"), "tool_use")) try self.begin(sink, event, block);
                if (eq(str(block, "type"), "text")) try sink.publish(str(block, "text"));
            }
            if (eq(kind, "content_block_delta")) {
                if (eq(str(delta, "type"), "text_delta")) try sink.publish(str(delta, "text"));
                if (eq(str(delta, "type"), "thinking_delta")) try sink.job.reasoning_bytes.appendSlice(sink.allocator, str(delta, "thinking"));
                if (eq(str(delta, "type"), "input_json_delta")) try self.fragment(sink, event, str(delta, "partial_json"));
            }
            if (eq(kind, "message_stop")) sink.ended = true;
        },
        .interactions => {
            const ty = str(event, "event_type");
            const block = get(event, "step");
            if (eq(ty, "step.start") and eq(str(block, "type"), "function_call")) try self.begin(sink, event, block);
            if (eq(ty, "step.delta") or eq(ty, "content.delta")) {
                if (eq(str(delta, "type"), "text")) try sink.publish(str(delta, "text"));
                if (eq(str(delta, "type"), "thinking")) try sink.job.reasoning_bytes.appendSlice(sink.allocator, str(delta, "thinking"));
                if (eq(str(delta, "type"), "arguments_delta")) try self.fragment(sink, event, str(delta, "arguments"));
            }
            if (eq(ty, "interaction.completed")) sink.ended = true;
        },
        .gemini => {
            const choices = get(event, "candidates");
            if (choices != .array or choices.array.items.len == 0) return;
            const choice = choices.array.items[0];
            const parts = get(get(choice, "content"), "parts");
            if (parts == .array) for (parts.array.items) |part| {
                const thought = get(part, "thought");
                if (thought == .bool and thought.bool) try sink.job.reasoning_bytes.appendSlice(sink.allocator, str(part, "text")) else try sink.publish(str(part, "text"));
                const call = get(part, "functionCall");
                if (call == .object) {
                    const slot = sink.job.calls.count;
                    const id = try std.fmt.allocPrint(a, "call_{d}", .{slot});
                    try sink.job.calls.append(sink.allocator, &.{.{ .index = slot, .id = id, .function = .{ .name = str(call, "name"), .arguments = try std.json.Stringify.valueAlloc(a, get(call, "args"), .{}) } }});
                }
            };
            if (str(choice, "finishReason").len > 0) sink.ended = true;
        },
        .chat => unreachable,
    }
}
