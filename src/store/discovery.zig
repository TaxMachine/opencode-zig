const std = @import("std");
const Database = @import("database.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const cwd = std.Io.Dir.cwd();

pub fn env(name: [:0]const u8) ?Text {
    const value = std.mem.span(std.c.getenv(name) orelse return null);
    return if (value.len == 0) null else value;
}

pub fn path(a: Allocator, key: [:0]const u8, fallback: Text, suffix: Text) !Text {
    const root = env(key) orelse try fmt(a, "{s}/{s}", .{ env("HOME") orelse return error.NoHome, fallback });
    return fmt(a, "{s}/{s}", .{ root, suffix });
}

pub fn read(io: std.Io, a: Allocator, name: Text) !Text {
    return cwd.readFileAlloc(io, name, a, .limited(32 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return "{}",
        else => return err,
    };
}

pub fn config(io: std.Io, a: Allocator, db: Database) !Text {
    return scoped(io, a, db, "");
}
pub fn scoped(io: std.Io, a: Allocator, db: Database, directory: Text) !Text {
    const root = try path(a, "XDG_CONFIG_HOME", ".config", "opencode");
    var result: Text = "{}";
    for ([_]?Text{ root, env("OPENCODE_CONFIG_DIR") }) |dir| {
        const base = dir orelse continue;
        for ([_]Text{ "config.json", "opencode.json", "opencode.jsonc" }) |file| {
            const content = try read(io, a, try fmt(a, "{s}/{s}", .{ base, file }));
            result = try db.query(a, "SELECT json_patch(?1,json(?2))", &.{ result, content });
        }
    }
    if (env("OPENCODE_CONFIG")) |file| result = try db.query(a, "SELECT json_patch(?1,json(?2))", &.{ result, try read(io, a, file) });
    result = try mergeProject(io, a, db, directory, result);
    if (env("OPENCODE_CONFIG_CONTENT")) |content| result = try db.query(a, "SELECT json_patch(?1,json(?2))", &.{ result, content });
    return result;
}

// Only copy routing metadata for enabled providers, never a whole models.dev DOM.
pub fn compact(a: Allocator, db: Database, raw: Text, ids: Text) !Text {
    return db.query(a,
        \\WITH supported(wire) AS (VALUES ('messages'),('responses'),('generate-content'),('interactions'),('chat-completions')),
        \\ selected AS MATERIALIZED (
        \\ SELECT key AS provider,value AS p FROM json_each(?1) WHERE key IN (SELECT value FROM json_each(?2))
        \\), entries AS (
        \\ SELECT provider,p,m.key AS id,m.value AS model,coalesce(m.value->>'type','chat') AS kind,
        \\ coalesce(m.value->>'recommended_api','chat-completions') AS recommended FROM selected,json_each(p,'$.models') m
        \\ WHERE coalesce(m.value->>'status','')!='deprecated' AND coalesce(m.value->>'type','chat') IN ('chat','transcription','realtime')
        \\), routed AS (
        \\ SELECT *, CASE
        \\  WHEN kind!='chat' OR recommended IN (SELECT wire FROM supported) THEN recommended
        \\  ELSE coalesce((SELECT j.key FROM json_each(model,'$.api') j WHERE j.key IN (SELECT wire FROM supported) LIMIT 1),recommended)
        \\ END AS wire FROM entries
        \\)
        \\SELECT json_group_array(json_object('provider',provider,'providerName',coalesce(p->>'name',provider),'id',id,'name',coalesce(model->>'name',id),
        \\ 'kind',kind,'wire',wire,'price',coalesce(model->>'$.cost.text.input.price',model->>'$.cost.input',-1),
        \\ 'base',coalesce(json_extract(model,'$.api.'||wire||'.base_url'),model->>'$.provider.api',p->>'api',''),
        \\ 'package',coalesce(json_extract(model,'$.api.'||wire||'.sdk.opencodeai'),''),
        \\ 'limits',json(model->'limit'),'reasoning',json(model->'$.capabilities.reasoning'),'cost',json(model->'$.cost'),'family',model->>'family','status',model->>'status','release',model->>'release_date')) FROM routed
    , &.{ raw, ids });
}

pub fn shells(io: std.Io, a: Allocator) !Text {
    const Option = struct { path: Text, name: Text, acceptable: bool };
    const content = cwd.readFileAlloc(io, "/etc/shells", a, .limited(65536)) catch "";
    var lines = std.mem.splitScalar(u8, if (content.len == 0) "/bin/bash\n/bin/zsh\n/bin/sh" else content, '\n');
    var options: std.ArrayList(Option) = .empty;
    while (lines.next()) |line| {
        const file = std.mem.trim(u8, line, " \t\r");
        if (!std.fs.path.isAbsolute(file)) continue;
        for (options.items) |item| {
            if (std.mem.eql(u8, item.path, file)) break;
        } else {
            const name = std.fs.path.basename(file);
            const acceptable = !std.mem.eql(u8, name, "fish") and !std.mem.eql(u8, name, "nu");
            try options.append(a, .{ .path = file, .name = name, .acceptable = acceptable });
        }
    }
    return std.json.Stringify.valueAlloc(a, options.items, .{});
}

pub fn mergeProject(io: std.Io, a: Allocator, db: Database, directory: Text, base: Text) !Text {
    var result = base;
    if (directory.len != 0 and env("OPENCODE_DISABLE_PROJECT_CONFIG") == null) {
        if (!std.fs.path.isAbsolute(directory)) return error.Invalid;
        var ancestors: std.ArrayList(Text) = .empty;
        var node: ?Text = try std.fs.path.resolve(a, &.{directory});
        while (node) |current| {
            try ancestors.append(a, current);
            node = std.fs.path.dirname(current);
        }
        // All hidden-directory documents override all direct documents.
        for ([_]Text{ "", ".opencode/" }) |prefix| {
            var depth = ancestors.items.len;
            while (depth > 0) {
                depth -= 1;
                for ([_]Text{ "opencode.json", "opencode.jsonc" }) |file| {
                    const filename = try fmt(a, "{s}/{s}{s}", .{ ancestors.items[depth], prefix, file });
                    const document = read(io, a, filename) catch |err| switch (err) {
                        error.NotDir => continue,
                        else => return err,
                    };
                    if (std.mem.eql(u8, document, "{}")) continue;
                    result = try db.query(a, "SELECT json_patch(?1,json(?2))", &.{ result, document });
                }
            }
        }
    }
    return result;
}
