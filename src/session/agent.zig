const std = @import("std");
const calls = @import("../model/calls.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Tool = struct {
    type: Text = "function",
    function: struct { name: Text, description: Text, parameters: std.json.Value },
};

const system_txt = @embedFile("system.txt");

/// The model-family prompt fragments, byte for byte as the original ships
/// them. They are assembled by the same rules the original's optimize plugin
/// applies, so a model's system prompt matches upstream exactly.
const meta_ember_txt = @embedFile("meta-ember.txt");
const meta_txt = @embedFile("meta.txt");
const gpt_txt = @embedFile("gpt.txt");
const gpt_6_2_txt = @embedFile("gpt-6.2.txt");
const gpt_astra_txt = @embedFile("gpt-astra.txt");
const gpt_astra_6_3_txt = @embedFile("gpt-astra-6.3.txt");
const anthropic_txt = @embedFile("anthropic.txt");
const kimi_txt = @embedFile("kimi.txt");
const trinity_txt = @embedFile("trinity.txt");

/// The model a prompt is assembled for.
pub const ModelInfo = struct {
    id: Text,
    name: Text = "",
    family: ?Text = null,
};

const Mode = enum { override, append, after_first_line };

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

/// How a family fragment joins the base prompt.
fn combine(a: Allocator, text: Text, rendered: Text, mode: Mode) !Text {
    return switch (mode) {
        .override => rendered,
        .append => std.fmt.allocPrint(a, "{s}\n\n{s}", .{ text, rendered }),
        .after_first_line => afterFirstLine(a, text, rendered),
    };
}

/// The tool names the model is offered, read from the tool catalog.
fn toolNames(a: Allocator, tools: Text) ![]const Text {
    var names: std.ArrayList(Text) = .empty;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, tools, .{}) catch return names.items;
    if (parsed != .array) return names.items;
    for (parsed.array.items) |tool| {
        if (tool != .object) continue;
        const function = tool.object.get("function") orelse continue;
        if (function != .object) continue;
        const name = function.object.get("name") orelse continue;
        if (name != .string) continue;
        try names.append(a, name.string);
    }
    return names.items;
}

fn offers(names: []const Text, name: Text) bool {
    for (names) |offered| {
        if (std.mem.eql(u8, offered, name)) return true;
    }
    return false;
}

/// The tool guidance the original renders into the base prompt: one block
/// per tool it offers, in the original's order.
fn toolGuidance(a: Allocator, names: []const Text) !Text {
    var guidance: std.ArrayList(Text) = .empty;
    if (offers(names, "shell")) {
        try guidance.append(a, "- Prefer dedicated tools over shell commands; fall back to the shell when a tool cannot do what you need.");
        try guidance.append(a, "- Do not chain shell commands with separators like `echo \"====\";` or `printf '---'`; the output becomes noisy in a way that makes the user's side of the conversation worse.");
    }
    if (offers(names, "write")) {
        try guidance.append(a, "- Use the write tool to create files or completely replace their content. Prefer using the edit tool for targeted changes.");
    }
    if (offers(names, "edit")) {
        try guidance.append(a, "- Use the edit tool for targeted changes to existing text files. It replaces the exact text in `oldString` with `newString`, and the values must differ. By default, `oldString` must occur exactly once. If it occurs multiple times, include more surrounding context to make it unique or set `replaceAll` to true to replace every occurrence.");
    }
    if (offers(names, "question")) {
        try guidance.append(a, "- When a decision or clarification genuinely needs the user's input, including at the end of a turn (such as choosing a direction, picking between plan options, or confirming an action that needs approval), use the `question` tool instead of asking in plain text. Do not ask unnecessary questions that you can resolve from the codebase or context.");
    }
    // The original has no skill tool; this backend's own skill plugin adds one.
    if (offers(names, "skill_manage")) {
        try guidance.append(a, "- Use skill_manage to save or improve reusable skills when you work out a non-trivial workflow worth repeating, hit errors or dead ends and find the working path, or the user corrects your approach. Prefer targeted patches over full rewrites. Skills capture lessons, not logs: generalizable rules, the commands that work, and how to verify.");
    }
    return std.mem.join(a, "\n", guidance.items);
}

/// The OpenAI family's fragment, chosen exactly as the original chooses it.
fn openAiFragment(a: Allocator, id: Text) !?Text {
    const lower = try std.ascii.allocLowerString(a, id);
    if (std.mem.indexOf(u8, lower, "gpt-astra-latest") != null) return gpt_astra_6_3_txt;
    const versions = [_]Text{ "gpt-6.2", "gpt-6-2", "gpt-62", "gpt-latest", "gpt-sol-latest", "gpt-terra-latest" };
    for (versions) |version| {
        if (std.mem.indexOf(u8, lower, version) != null) return gpt_6_2_txt;
    }
    if (std.mem.indexOf(u8, lower, "gpt") == null) return null;
    if (std.mem.indexOf(u8, lower, "astra") == null) return gpt_txt;
    const version = astraVersion(lower) orelse return gpt_astra_txt;
    return if (version.major > 6 or (version.major == 6 and version.minor >= 3)) gpt_astra_6_3_txt else gpt_astra_txt;
}

/// The `gpt-(\d)(?:[.-]?(\d+))?-astra` version the original reads.
fn astraVersion(id: Text) ?struct { major: u8, minor: u8 } {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, id, at, "gpt-")) |found| {
        at = found + 4;
        if (at >= id.len) return null;
        const digit = id[at];
        if (!std.ascii.isDigit(digit)) continue;
        var pos = at + 1;
        var minor: u8 = 0;
        if (pos < id.len and (id[pos] == '.' or id[pos] == '-')) {
            var digits = pos + 1;
            while (digits < id.len and std.ascii.isDigit(id[digits])) digits += 1;
            if (digits > pos + 1) {
                var value: u32 = 0;
                for (id[pos + 1 .. digits]) |char| value = value * 10 + (char - '0');
                minor = @intCast(@min(value, 255));
                pos = digits;
            }
        }
        if (!std.mem.startsWith(u8, id[pos..], "-astra")) continue;
        const after = pos + 6;
        if (after < id.len and (std.ascii.isAlphanumeric(id[after]) or id[after] == '_')) continue;
        return .{ .major = digit - '0', .minor = minor };
    }
    return null;
}

/// The Kimi family: the catalog family decides it, the id or name only
/// covers models without one.
fn kimiFragment(a: Allocator, model: ModelInfo) !?Text {
    if (model.family) |family| {
        const lower = try std.ascii.allocLowerString(a, family);
        if (std.mem.startsWith(u8, lower, "kimi")) return kimi_txt;
        return null;
    }
    var joined: std.ArrayList(u8) = .empty;
    try joined.appendSlice(a, model.id);
    try joined.append(a, ' ');
    try joined.appendSlice(a, model.name);
    const lower = try std.ascii.allocLowerString(a, joined.items);
    return if (std.mem.indexOf(u8, lower, "kimi") != null) kimi_txt else null;
}

/// Whether a model-family fragment applies, which is what turns the base
/// prompt into that model's prompt.
fn familyApplies(a: Allocator, model: ModelInfo) !bool {
    if (try openAiFragment(a, model.id) != null) return true;
    const id = try std.ascii.allocLowerString(a, model.id);
    if (std.mem.indexOf(u8, id, "claude") != null) return true;
    if (std.mem.indexOf(u8, id, "trinity") != null) return true;
    if (std.mem.indexOf(u8, id, "muse") != null) return true;
    if (try kimiFragment(a, model) != null) return true;
    return false;
}

/// The label the original gives the base prompt.
pub fn promptLabel(a: Allocator, model: ModelInfo) !Text {
    if (try familyApplies(a, model)) return std.fmt.allocPrint(a, "Model system prompt ({s})", .{model.id});
    return "Base harness prompt";
}

/// The default primary-agent system prompt, rendered like the original's
/// SessionSystemPrompt.make plus the model-family fragments its optimize
/// plugin applies: the base prompt, then the family's override, append or
/// after-first-line fragment, in the original's rule order.
/// The gateway only serves free models to requests carrying the genuine
/// assembled developer prompt, so built-in agents must not send none.
pub fn systemPrompt(a: Allocator, tools: Text, model: ModelInfo) !Text {
    const guidance = try toolGuidance(a, try toolNames(a, tools));
    var text = try renderFragment(a, system_txt, guidance);
    const id = try std.ascii.allocLowerString(a, model.id);
    if (try openAiFragment(a, model.id)) |fragment| text = try combine(a, text, try renderFragment(a, fragment, guidance), .override);
    if (std.mem.indexOf(u8, id, "claude") != null) text = try combine(a, text, try renderFragment(a, anthropic_txt, guidance), .append);
    if (std.mem.indexOf(u8, id, "trinity") != null) text = try combine(a, text, try renderFragment(a, trinity_txt, guidance), .override);
    if (std.mem.indexOf(u8, id, "muse-ember") != null) text = try combine(a, text, try renderFragment(a, meta_ember_txt, guidance), .after_first_line);
    if (std.mem.indexOf(u8, id, "muse") != null) text = try combine(a, text, try renderFragment(a, meta_txt, guidance), .append);
    if (try kimiFragment(a, model)) |fragment| text = try combine(a, text, try renderFragment(a, fragment, guidance), .append);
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
    try list.append(a, .{ .function = .{ .name = "shell", .description = "Execute a shell command and return its output. Quote file paths containing spaces or special characters. Prefer dedicated tools over shell commands when possible. When output is large, the full result is saved to a file and a truncated preview is returned. Rely on automatic truncation unless filtering the output is more useful. Commands still running after their timeout move to the background. Background commands return immediately, and you will be notified when they complete. The current session ID is available in the OPENCODE_SESSION_ID environment variable.", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Shell command string to execute\"}},\"required\":[\"command\"],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "edit", .description = "Edit a file by replacing `oldString` with `newString` (must differ). Preserve exact indentation without line-number prefixes. Use `\\n` for line breaks; existing LF/CRLF endings are preserved unless `oldString` and `newString` differ only in `\\r`. `oldString` must match once unless `replaceAll` is true; add context to disambiguate.", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File to edit\"},\"oldString\":{\"type\":\"string\",\"description\":\"Exact text to find and replace\"},\"newString\":{\"type\":\"string\",\"description\":\"Text to replace oldString with (must differ from oldString)\"},\"replaceAll\":{\"type\":\"boolean\",\"description\":\"Whether to replace every occurrence of oldString. When false, oldString must match exactly once. Defaults to false.\"}},\"required\":[\"path\",\"oldString\",\"newString\"],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "write", .description = "Writes a file to the local filesystem, overwriting if one exists.\n\nMissing parent directories are created automatically.\n\nUse this tool to create new files or overwrite existing files. For partial changes, use the edit tool instead.", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to the file to write to\"},\"content\":{\"type\":\"string\",\"description\":\"Content to write to the file\"}},\"required\":[\"path\",\"content\"],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "list", .description = "List a workspace directory, use . for root", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"],\"additionalProperties\":false}", .{}) } });
    try list.append(a, .{ .function = .{ .name = "read", .description = "Read the contents of a file or directory. Supports text files, images, and PDFs. Each text line is prefixed by its 1-based line number as <line>: <content>. The prefix is for reference and is not part of the file content. Directory entries are returned one per line. Use offset and limit to read large files or directories in sections. Prefer one larger read over many small slices, and use grep to find specific content in large files.", .parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File or directory to read\"}},\"required\":[\"path\"],\"additionalProperties\":false}", .{}) } });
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
    /// Media the tool handed over: the desktop renders it and the request
    /// carries it as an image, like the original's file content items.
    files: []const @import("../model/media.zig").File = &.{},
};

pub fn planTool(name: Text) bool {
    for ([_]Text{ "read", "list", "git_status", "git_diff", "ctx_search", "ctx_resume", "ctx_stats", "ctx_doctor", "get_goal", "get_goal_history", "decisions_stats", "skill_view", "skills_list" }) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}
