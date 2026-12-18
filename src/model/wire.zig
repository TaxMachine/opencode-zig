const std = @import("std");
const Protocol = @import("catalog.zig").Protocol;
const Calls = @import("calls.zig").Calls;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
fn get(v: Value, k: Text) Value {
    return if (v == .object) v.object.get(k) orelse .null else .null;
}
fn str(v: Value, k: Text) Text {
    const x = get(v, k);
    return if (x == .string) x.string else "";
}
fn items(v: Value) []const Value {
    return if (v == .array) v.array.items else &.{};
}
fn eq(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}
fn parse(a: Allocator, text: Text) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{});
}
fn json(a: Allocator, data: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, data, .{});
}
fn cacheMark(a: Allocator, v: *Value) void {
    if (v.* != .object) return;
    var mark: std.json.ObjectMap = .empty;
    mark.put(a, "type", .{ .string = "ephemeral" }) catch return;
    v.*.object.put(a, "cache_control", .{ .object = mark }) catch {};
}

const List = struct {
    values: std.ArrayList(Value) = .empty,
    fn push(self: *List, a: Allocator, data: anytype) !void {
        try self.values.append(a, try parse(a, try json(a, data)));
    }
};

pub fn request(a: Allocator, protocol: Protocol, body: Text) !Text {
    if (protocol == .chat) return body;
    const payload = try parse(a, body);
    var tools = List{};
    for (items(get(payload, "tools"))) |tool| {
        const spec = get(tool, "function");
        const name = str(spec, "name");
        const description = str(spec, "description");
        const params = get(spec, "parameters");
        switch (protocol) {
            .messages => try tools.push(a, .{ .name = name, .description = description, .input_schema = params }),
            .gemini => try tools.push(a, .{ .name = name, .description = description, .parameters = params }),
            else => try tools.push(a, .{ .type = "function", .name = name, .description = description, .parameters = params }),
        }
    }
    var output = List{};
    var system: ?Text = null;
    var system_blocks = List{};
    var names: std.StringHashMapUnmanaged(Text) = .empty;
    for (items(get(payload, "messages"))) |message| {
        const role = str(message, "role");
        const content = str(message, "content");
        if (eq(role, "system") and protocol != .responses) {
            // Multiple system messages keep their order: joined for the
            // string-system protocols, kept as blocks for messages.
            system = if (system) |prior| try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ prior, content }) else content;
            if (protocol == .messages) try system_blocks.push(a, .{ .type = "text", .text = content });
            continue;
        }
        if (protocol == .responses and eq(role, "system")) {
            try output.push(a, .{ .type = "message", .role = "developer", .content = content });
            continue;
        }
        const tool = eq(role, "tool");
        const id = str(message, "tool_call_id");
        const name = names.get(id) orelse "";
        var blocks = List{};
        const parts = items(get(message, "content"));
        if (parts.len > 0) {
            for (parts) |part| {
                if (eq(str(part, "type"), "text")) {
                    const text = str(part, "text");
                    switch (protocol) {
                        .responses => try blocks.push(a, .{ .type = if (eq(role, "assistant")) @as(Text, "output_text") else @as(Text, "input_text"), .text = text }),
                        .gemini => try blocks.push(a, .{ .text = text }),
                        else => try blocks.push(a, .{ .type = "text", .text = text }),
                    }
                    continue;
                }
                const url = str(get(part, "image_url"), "url");
                const sep = std.mem.indexOf(u8, url, ";base64,") orelse return error.Invalid;
                if (sep < 5) return error.Invalid;
                const mime = url[5..sep];
                const bytes = url[sep + 8 ..];
                switch (protocol) {
                    .messages => try blocks.push(a, .{ .type = "image", .source = .{ .type = "base64", .media_type = mime, .data = bytes } }),
                    .responses => try blocks.push(a, .{ .type = "input_image", .image_url = url }),
                    .gemini => try blocks.push(a, .{ .inlineData = .{ .mimeType = mime, .data = bytes } }),
                    .interactions => try blocks.push(a, .{ .type = "image", .mime_type = mime, .data = bytes }),
                    .chat => unreachable,
                }
            }
            if (protocol == .gemini) {
                try output.push(a, .{ .role = role, .parts = blocks.values.items });
            } else if (protocol == .responses) {
                if (eq(role, "assistant")) {
                    try output.push(a, .{ .type = "message", .role = role, .status = "completed", .content = blocks.values.items });
                } else {
                    try output.push(a, .{ .type = "message", .role = role, .content = blocks.values.items });
                }
            } else try output.push(a, .{ .role = role, .content = blocks.values.items });
            continue;
        }
        switch (protocol) {
            .messages => if (tool) {
                try blocks.push(a, .{ .type = "tool_result", .tool_use_id = id, .content = content });
            } else if (content.len > 0) try blocks.push(a, .{ .type = "text", .text = content }),
            .responses => if (tool) {
                try output.push(a, .{ .type = "function_call_output", .call_id = id, .output = content });
            } else if (content.len > 0) {
                if (eq(role, "assistant")) {
                    try output.push(a, .{ .type = "message", .role = role, .status = "completed", .content = .{.{ .type = "output_text", .text = content }} });
                } else {
                    try output.push(a, .{ .type = "message", .role = role, .content = .{.{ .type = "input_text", .text = content }} });
                }
            },
            .gemini => if (tool) {
                try blocks.push(a, .{ .functionResponse = .{ .name = name, .response = .{ .name = name, .content = content } } });
            } else if (content.len > 0) try blocks.push(a, .{ .text = content }),
            .interactions => if (tool) {
                try output.push(a, .{ .type = "function_result", .call_id = id, .name = name, .result = content });
            } else if (content.len > 0) try output.push(a, .{ .role = if (eq(role, "assistant")) @as(Text, "model") else role, .content = content }),
            .chat => unreachable,
        }
        for (items(get(message, "tool_calls"))) |call| {
            const spec = get(call, "function");
            const args = str(spec, "arguments");
            const callID = str(call, "id");
            const fnName = str(spec, "name");
            try names.put(a, callID, fnName);
            switch (protocol) {
                .messages => try blocks.push(a, .{ .type = "tool_use", .id = callID, .name = fnName, .input = try parse(a, args) }),
                .responses => try output.push(a, .{ .type = "function_call", .call_id = callID, .name = fnName, .arguments = args }),
                .gemini => try blocks.push(a, .{ .functionCall = .{ .name = fnName, .args = try parse(a, args) } }),
                .interactions => try output.push(a, .{ .type = "function_call", .id = callID, .name = fnName, .arguments = try parse(a, args) }),
                .chat => unreachable,
            }
        }
        if (protocol == .messages) try output.push(a, .{ .role = if (tool) @as(Text, "user") else role, .content = blocks.values.items });
        if (protocol == .gemini) try output.push(a, .{ .role = if (eq(role, "assistant")) @as(Text, "model") else "user", .parts = blocks.values.items });
    }
    const model = str(payload, "model");
    const list = tools.values.items;
    const history = output.values.items;
    if (protocol == .messages) {
        // Ephemeral cache breakpoints on the stable prefix end (system,
        // tools) and the moving history tail: prefix caches match only up
        // to the first differing byte, so these turns repeat reads into
        // ~10% price instead of full input price.
        if (system_blocks.values.items.len > 0) cacheMark(a, &system_blocks.values.items[system_blocks.values.items.len - 1]);
        if (tools.values.items.len > 0) cacheMark(a, &tools.values.items[tools.values.items.len - 1]);
        if (output.values.items.len > 0) {
            const last = &output.values.items[output.values.items.len - 1];
            if (last.* == .object) {
                if (last.*.object.getPtr("content")) |content| {
                    if (content.* == .array and content.*.array.items.len > 0) cacheMark(a, &content.*.array.items[content.*.array.items.len - 1]);
                }
            }
        }
    }
    if (protocol == .messages and system_blocks.values.items.len > 0) return json(a, .{ .model = model, .system = system_blocks.values.items, .messages = history, .tools = list, .max_tokens = 4096, .stream = true });
    if (system) |prompt| switch (protocol) {
        .messages => return json(a, .{ .model = model, .system = prompt, .messages = history, .tools = list, .max_tokens = 4096, .stream = true }),
        .interactions => return json(a, .{ .model = model, .system_instruction = prompt, .input = history, .tools = list, .store = false, .stream = true }),
        .gemini => {
            const instruction = .{ .parts = .{.{ .text = prompt }} };
            if (list.len == 0) return json(a, .{ .contents = history, .systemInstruction = instruction });
            return json(a, .{ .contents = history, .systemInstruction = instruction, .tools = .{.{ .functionDeclarations = list }} });
        },
        else => {},
    };
    return switch (protocol) {
        .responses, .interactions => json(a, .{ .model = model, .input = history, .tools = list, .store = false, .stream = true }),
        .messages => json(a, .{ .model = model, .messages = history, .tools = list, .max_tokens = 4096, .stream = true }),
        .gemini => if (list.len > 0) json(a, .{ .contents = history, .tools = .{.{ .functionDeclarations = list }} }) else json(a, .{ .contents = history }),
        .chat => unreachable,
    };
}

pub fn reply(a: Allocator, protocol: Protocol, body: Text, calls: *Calls) !Text {
    const root = try parse(a, body);
    const parts = switch (protocol) {
        .messages => items(get(root, "content")),
        .interactions => items(get(root, "outputs")),
        .responses => items(get(root, "output")),
        .gemini => blk: {
            const choices = items(get(root, "candidates"));
            if (choices.len == 0) return error.NoAnswer;
            break :blk items(get(get(choices[0], "content"), "parts"));
        },
        .chat => unreachable,
    };
    var answer: std.ArrayList(u8) = .empty;
    for (parts) |part| {
        const kind = str(part, "type");
        if (eq(kind, "message")) {
            for (items(get(part, "content"))) |piece| try answer.appendSlice(a, str(piece, "text"));
        } else if (eq(kind, "text") or eq(kind, "output_text") or protocol == .gemini) {
            const thought = get(part, "thought");
            if (thought != .bool or !thought.bool) try answer.appendSlice(a, str(part, "text"));
        }
        const gemini = get(part, "functionCall");
        if (!eq(kind, "tool_use") and !eq(kind, "function_call") and gemini == .null) continue;
        const spec = if (gemini != .null) gemini else part;
        const args = get(spec, switch (protocol) {
            .messages => "input",
            .gemini => "args",
            else => "arguments",
        });
        const id = str(spec, if (protocol == .responses) "call_id" else "id");
        try calls.append(a, &.{.{ .index = calls.count, .id = if (id.len > 0) id else try std.fmt.allocPrint(a, "call_{d}", .{calls.count}), .function = .{ .name = str(spec, "name"), .arguments = if (args == .string) args.string else try json(a, args) } }});
    }
    if (answer.items.len == 0 and calls.count == 0) return error.NoAnswer;
    return answer.items;
}
