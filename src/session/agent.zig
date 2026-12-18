const std = @import("std");
const calls = @import("../model/calls.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Tool = struct {
    type: Text = "function",
    function: struct { name: Text, description: Text, parameters: std.json.Value },
};

const system_txt = @embedFile("system.txt");

/// The default primary-agent system prompt, rendered like the original's
/// SessionSystemPrompt.make: tool guidance follows the tools offered.
/// The gateway only serves free models to requests carrying the genuine
/// assembled developer prompt, so built-in agents must not send none.
const meta_ember_txt = @embedFile("meta-ember.txt");
const meta_txt = @embedFile("meta.txt");

fn renderFragment(a: Allocator, template: Text, guidance: Text) !Text {
    return std.mem.replaceOwned(u8, a, template, "${OPENCODE_TOOL_GUIDANCE}", guidance);
}

fn afterFirstLine(a: Allocator, text: Text, rendered: Text) !Text {
    const newline = std.mem.indexOfScalar(u8, text, '\n') orelse return std.fmt.allocPrint(a, "{s}\n\n{s}", .{ text, rendered });
    const head = text[0..newline];
    const tail = std.mem.trimStart(u8, text[newline + 1 ..], "\n");
    if (tail.len == 0) return std.fmt.allocPrint(a, "{s}\n\n{s}", .{ head, rendered });
    return std.fmt.allocPrint(a, "{s}\n\n{s}\n\n{s}", .{ head, std.mem.trimEnd(u8, rendered, " \t\r\n"), tail });
}

/// The default primary-agent system prompt, rendered like the original's
/// SessionSystemPrompt.make plus its model-family prompt fragments: tool
/// guidance follows the tools offered, and muse models get the meta
/// fragments inserted/appended exactly as the original assembles them.
/// The gateway only serves free models to requests carrying the genuine
/// assembled developer prompt, so built-in agents must not send none.
pub fn systemPrompt(a: Allocator, tools: Text, model_id: Text) !Text {
    var guidance: std.ArrayList(Text) = .empty;
    if (std.mem.indexOf(u8, tools, "\"shell\"") != null) {
        try guidance.append(a, "- Prefer dedicated tools over shell commands; fall back to the shell when a tool cannot do what you need.");
        try guidance.append(a, "- Do not chain shell commands with separators like `echo \"====\";` or `printf '---'`; the output becomes noisy in a way that makes the user's side of the conversation worse.");
    }
    if (std.mem.indexOf(u8, tools, "\"write\"") != null) {
        try guidance.append(a, "- Use the write tool to create files or completely replace their content. Prefer using the edit tool for targeted changes.");
    }
    if (std.mem.indexOf(u8, tools, "\"edit\"") != null) {
        try guidance.append(a, "- Use the edit tool for targeted changes to existing text files. It replaces the exact text in `oldString` with `newString`, and the values must differ. By default, `oldString` must occur exactly once. If it occurs multiple times, include more context to uniquely identify the instance.");
    }
    if (std.mem.indexOf(u8, tools, "\"skill_manage\"") != null) {
        try guidance.append(a, "- Use skill_manage to save or improve reusable skills when you work out a non-trivial workflow worth repeating, hit errors or dead ends and find the working path, or the user corrects your approach. Prefer targeted patches over full rewrites. Skills capture lessons, not logs: generalizable rules, the commands that work, and how to verify.");
    }
    const joined = try std.mem.join(a, "\n", guidance.items);
    var text = try renderFragment(a, system_txt, joined);
    if (std.ascii.indexOfIgnoreCase(model_id, "muse-ember") != null) {
        text = try afterFirstLine(a, text, try renderFragment(a, meta_ember_txt, joined));
    }
    if (std.ascii.indexOfIgnoreCase(model_id, "muse") != null) {
        text = try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ text, try renderFragment(a, meta_txt, joined) });
    }
    return text;
}

pub fn catalog(a: Allocator, registry: *const @import("../plugins-host/registry.zig"), planning: bool, root: Text, browser: bool) !Text {
    var list: std.ArrayList(Tool) = .empty;
    const empty = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"object","properties":{},"additionalProperties":false}
    , .{});
    if (registry.get("goal").active()) try list.append(a, .{ .function = .{ .name = "get_goal", .description = "Show this session's goal, status and budget.", .parameters = empty } });
    if (registry.get("goal").active()) try list.append(a, .{ .function = .{ .name = "get_goal_history", .description = "Read session goal history and checkpoints", .parameters = empty } });
    if (registry.get("goal").active()) try list.append(a, .{ .function = .{ .name = "goal_checkpoint", .description = "Record progress evidence", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\": \"object\", \"properties\": {\"evidence\": {\"type\": \"string\"}}}", .{}) } });
    if (registry.get("goal").active()) try list.append(a, .{ .function = .{ .name = "update_goal_plan", .description = "Submit a plan or atomic plan_ops (set_task, set_phase, append_decision) at the expected revision.", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\": \"object\", \"properties\": {\"goal_id\": {\"type\": \"string\"}, \"expected_revision\": {\"type\": \"integer\"}, \"plan\": {\"type\": \"object\"},\"plan_ops\":{\"type\":\"array\",\"items\":{\"type\":\"object\"}},\"revisit_evidence\":{\"type\":\"string\"}}}", .{}) } });
    if (registry.get("goal").active()) try list.append(a, .{ .function = .{ .name = "update_goal", .description = "Close the active goal only with verified evidence or a concrete blocker", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\": \"object\", \"properties\": {\"status\": {\"type\": \"string\"}, \"evidence\": {\"type\": \"string\"}, \"blocker\": {\"type\": \"string\"}}}", .{}) } });
    if (registry.get("decisions-governor").active()) try list.append(a, .{ .function = .{ .name = "decisions_stats", .description = "Report context and title statistics.", .parameters = empty } });
    if (registry.get("decisions-governor").active()) {
        // The plugin's ASK_INPUT schema and description, verbatim.
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"type":"object","additionalProperties":false,"required":["evidence","questions"],"properties":{"evidence":{"type":"string","description":"The text every question is asked about. Keep it compact."},"questions":{"type":"array","minItems":1,"description":"Typed questions to ask about the evidence.","items":{"type":"object","additionalProperties":false,"required":["name","kind","instructions"],"properties":{"name":{"type":"string","description":"Unique name, echoed on the answer."},"kind":{"type":"string","enum":["predicate","choice","score"]},"instructions":{"type":"string"},"trueCriteria":{"type":"string","description":"predicate only: what makes it true"},"falseCriteria":{"type":"string","description":"predicate only: what makes it false"},"choices":{"type":"array","items":{"type":"string"},"description":"choice only: the values to pick from"},"levels":{"type":"array","items":{"type":"string"},"description":"score only: ordered levels, lowest first"}}}}}}
        , .{});
        try list.append(a, .{ .function = .{ .name = "decisions_ask", .description = "Ask one or more typed questions (predicate / choice / score) about a piece of evidence using a cheap decision model. Returns probabilities, not prose. Use this to batch many small judgements in a single step.", .parameters = schema } });
    }
    if (registry.get("context-mode").active()) {
        for ([_]struct { name: Text, description: Text }{
            .{ .name = "ctx_stats", .description = "Show indexed sources and byte use" },
            .{ .name = "ctx_resume", .description = "Recover the recent session and indexed sources" },
            .{ .name = "ctx_doctor", .description = "Check context index availability" },
        }) |item| try list.append(a, .{ .function = .{ .name = item.name, .description = item.description, .parameters = empty } });
        try list.append(a, .{ .function = .{ .name = "ctx_execute", .description = "Run Python or shell in a read-only, offline workspace sandbox. Large results are indexed.", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\": \"object\", \"properties\": {\"language\": {\"enum\": [\"shell\", \"python\"], \"type\": \"string\"}, \"code\": {\"type\": \"string\"}}, \"required\": [\"language\", \"code\"], \"additionalProperties\": false}", .{}) } });
        try list.append(a, .{ .function = .{ .name = "ctx_batch", .description = "Run up to twelve isolated shell commands and index large results", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\": \"object\", \"properties\": {\"commands\": {\"type\": \"array\", \"items\": {\"type\": \"string\"}}}, \"required\": [\"commands\"], \"additionalProperties\": false}", .{}) } });
        const query = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"type":"object","properties":{"query":{"type":"string"},"queries":{"type":"array","items":{"type":"string"}},"limit":{"type":"integer","minimum":1,"maximum":20}},"additionalProperties":false}
        , .{});
        const index = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"type":"object","properties":{"source":{"type":"string"},"text":{"type":"string"}},"required":["source","text"],"additionalProperties":false}
        , .{});
        try list.append(a, .{ .function = .{ .name = "ctx_search", .description = "Search indexed material in this session.", .parameters = query } });
        try list.append(a, .{ .function = .{ .name = "ctx_index", .description = "Save text in this session's index for future searches.", .parameters = index } });
    }
    if (registry.get("skill-evolution").active()) {
        try list.append(a, .{ .function = .{ .name = "skills_list", .description = "List available skills (name, description, provenance/lifecycle state) without loading their content. Check here before creating a skill.", .parameters = empty } });
        const view_schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"type":"object","properties":{"name":{"type":"string","description":"Skill identifier as shown by skills_list."},"file_path":{"type":"string","description":"Optional supporting file under references/, templates/ or scripts/ to load instead of SKILL.md."}},"required":["name"],"additionalProperties":false}
        , .{});
        try list.append(a, .{ .function = .{ .name = "skill_view", .description = "Load a skill's full SKILL.md content (or one supporting file) into context.", .parameters = view_schema } });
        const manage_schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"type":"object","additionalProperties":false,"required":["action","name"],"properties":{"action":{"type":"string","enum":["create","patch","edit","delete","write_file","remove_file","lock","unlock"],"description":"create new; patch targeted fix (preferred); edit full rewrite; delete remove; write_file/remove_file supporting files; lock/unlock freeze a skill."},"name":{"type":"string","description":"Skill identifier: lowercase letters, digits, '-' or '_'."},"description":{"type":"string","description":"create only: one-line summary shown in the skill index."},"content":{"type":"string","description":"create: full SKILL.md (frontmatter added if missing). patch/edit: full replacement body."},"old_string":{"type":"string","description":"patch only: exact text to replace; must occur exactly once."},"new_string":{"type":"string","description":"patch only: replacement text."},"file_path":{"type":"string","description":"write_file/remove_file: references/, templates/ or scripts/ plus filename."},"file_content":{"type":"string","description":"write_file only: file content."}}}
        , .{});
        try list.append(a, .{ .function = .{ .name = "skill_manage", .description = "Create, patch, edit or delete the agent's own skills (procedural memory), like Hermes skill_manage. Save a skill when you work out a non-trivial workflow worth repeating, find the working path after errors or dead ends, or the user corrects your approach. Prefer targeted patches over full rewrites, check skills_list first to avoid duplicates, and capture lessons not logs: generalizable rules plus why, commands that work, and how to verify — no incident narration, PR/issue numbers or dates.", .parameters = manage_schema } });
    }
    try list.append(a, .{ .function = .{ .name = "git_diff", .description = "Read the working diff against HEAD", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{},\"required\":[],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "git_status", .description = "Get the repository status", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{},\"required\":[],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "bash", .description = "Run a shell command in the workspace", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "edit", .description = "Replace an exact unique substring in a workspace file", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"oldString\":{\"type\":\"string\"},\"newString\":{\"type\":\"string\"}},\"required\":[\"path\",\"oldString\",\"newString\"],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "write", .description = "Write a workspace text file by relative path", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "list", .description = "List a workspace directory, use . for root", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "read", .description = "Read a workspace text file by relative path", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"],\"additionalProperties\":false}", .{}) } });
    if (browser) {
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"type":"object","properties":{"action":{"type":"object","properties":{"type":{"type":"string"}},"required":["type"]}},"required":["action"]}
        , .{});
        try list.append(a, .{ .function = .{ .name = "browser", .description = "Use this session's attached browser. Supply action.type such as tabs.list, tabs.open, snapshot, navigate or click, with explicit tabID for page operations.", .parameters = schema } });
    }
    const servers = try @import("../mcp/mcp.zig").names(a, root);
    if (servers.len != 0) {
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"type":"object","properties":{"server":{"type":"string"},"tool":{"type":"string"},"arguments":{"type":"object"}},"required":["server"],"additionalProperties":false}
        , .{});
        const description = try std.fmt.allocPrint(a, "Omit tool to discover tools, or provide tool and arguments to call one. Servers: {s}", .{servers});
        try list.append(a, .{ .function = .{ .name = "mcp", .description = description, .parameters = schema } });
    }
    if (planning) {
        var i: usize = 0;
        while (i < list.items.len) {
            if (planTool(list.items[i].function.name)) i += 1 else _ = list.orderedRemove(i);
        }
    }
    return std.json.Stringify.valueAlloc(a, list.items, .{});
}

// Persist an assistant call and its replies as one indivisible history item. Trimming
// must never leave a tool reply without its corresponding call in a provider request.
pub const Group = struct {
    role: Text = "assistant",
    content: Text,
    tool_calls: []const calls.Wire,
};
pub const Result = struct {
    role: Text = "tool",
    tool_call_id: Text,
    content: Text,
};

pub fn planTool(name: Text) bool {
    for ([_]Text{ "read", "list", "git_status", "git_diff", "ctx_search", "ctx_resume", "ctx_stats", "ctx_doctor", "get_goal", "get_goal_history", "decisions_stats", "skill_view", "skills_list" }) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}
