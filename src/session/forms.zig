const std = @import("std");
const http = @import("../net/http.zig");
const Database = @import("../store/database.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Field = struct {
    key: Text,
    type: enum { string, integer, number, boolean, multiselect, external },
    required: bool = false,
    minLength: usize = 0,
    maxLength: usize = 524288,
    minItems: usize = 0,
    maxItems: usize = 1024,
    minimum: f64 = -std.math.floatMax(f64),
    maximum: f64 = std.math.floatMax(f64),
    custom: bool = false,
    options: ?[]const struct { value: Text } = null,

    fn option(self: Field, text: Text) bool {
        if (self.custom) return true;
        const options = self.options orelse return true;
        for (options) |item| if (std.mem.eql(u8, text, item.value)) return true;
        return false;
    }
    fn valid(self: Field, item: Value) bool {
        switch (self.type) {
            .string, .external => {
                if (item != .string or !self.option(item.string)) return false;
                const size = std.unicode.utf8CountCodepoints(item.string) catch return false;
                return size >= self.minLength and size <= self.maxLength;
            },
            .integer, .number => {
                const n: f64 = switch (item) {
                    .integer => @floatFromInt(item.integer),
                    .float => item.float,
                    else => return false,
                };
                return (self.type == .number or @trunc(n) == n) and n >= self.minimum and n <= self.maximum;
            },
            .boolean => return item == .bool,
            .multiselect => {
                if (item != .array) return false;
                const values = item.array.items;
                if (values.len < self.minItems or values.len > self.maxItems) return false;
                for (values) |v| if (v != .string or !self.option(v.string)) return false;
                return true;
            },
        }
    }
};
const Input = struct { id: ?Text = null, title: Text, fields: []const Field };
fn parse(comptime T: type, a: Allocator, text: Text) !T {
    return std.json.parseFromSliceLeaky(T, a, text, .{ .ignore_unknown_fields = true }) catch return error.Invalid;
}
pub fn init(db: Database) !void {
    try db.exec("CREATE TEMP TABLE forms(id TEXT PRIMARY KEY,session TEXT,info TEXT,state TEXT DEFAULT '{\"status\":\"pending\"}')", &.{});
}
pub fn pending(db: Database, a: Allocator, sid: Text) !Text {
    return db.query(a, "SELECT json_object('data',json_group_array(json(info))) FROM forms WHERE (?1='' OR session=?1) AND state->>'status'='pending'", &.{sid});
}
pub fn route(db: Database, a: Allocator, req: http.Request, sid: Text, action: Text) !Text {
    if (std.mem.eql(u8, action, "form")) {
        if (req.method == .get) return pending(db, a, sid);
        if (req.method != .post) return error.NotFound;
        const input = try parse(Input, a, req.body);
        if (input.fields.len == 0 or input.fields.len > 128) return error.Invalid;
        for (input.fields, 0..) |field, i| {
            if (field.key.len == 0) return error.Invalid;
            for (input.fields[0..i]) |prior| if (std.mem.eql(u8, prior.key, field.key)) return error.Invalid;
        }
        const id = input.id orelse try db.query(a, "SELECT 'frm_'||lower(hex(randomblob(16)))", &.{});
        if (!std.mem.startsWith(u8, id, "frm_")) return error.Invalid;
        const info = try db.query(a, "SELECT json_set(?,'$.id',?,'$.sessionID',?)", &.{ req.body, id, sid });
        try db.exec("INSERT INTO forms(id,session,info) VALUES(?,?,?)", &.{ id, sid, info });
        http.broadcast(try std.fmt.allocPrint(a, "{{\"type\":\"form.created\",\"data\":{{\"form\":{s}}}}}", .{info}));
        return std.fmt.allocPrint(a, "{{\"data\":{s}}}", .{info});
    }
    var parts = std.mem.splitScalar(u8, action[5..], '/');
    const id = parts.next() orelse return error.NotFound;
    const detail = try db.query(a, "SELECT json_set(info,'$.state',json(state)) FROM forms WHERE session=? AND id=?", &.{ sid, id });
    if (req.method == .get and parts.rest().len == 0) return std.fmt.allocPrint(a, "{{\"data\":{s}}}", .{detail});
    const state = try db.query(a, "SELECT ?->>'$.state.status'", &.{detail});
    if (!std.mem.eql(u8, state, "pending")) return error.Conflict;
    if (req.method == .delete and parts.rest().len == 0) {
        try db.exec("UPDATE forms SET state='{\"status\":\"cancelled\"}' WHERE id=?", &.{id});
        http.broadcast(try std.json.Stringify.valueAlloc(a, .{ .type = "form.cancelled", .data = .{ .id = id, .sessionID = sid } }, .{}));
    } else if (req.method == .post and std.mem.eql(u8, parts.rest(), "reply")) {
        const form = try parse(Input, a, detail);
        const input = try parse(struct { answer: Value }, a, req.body);
        if (input.answer != .object) return error.Invalid;
        for (form.fields) |field| {
            const item = input.answer.object.get(field.key) orelse {
                if (field.required) return error.Invalid;
                continue;
            };
            if (!field.valid(item)) return error.Invalid;
        }
        const reply = try std.json.Stringify.valueAlloc(a, .{ .status = "answered", .answer = input.answer }, .{});
        try db.exec("UPDATE forms SET state=? WHERE id=?", &.{ reply, id });
        http.broadcast(try std.json.Stringify.valueAlloc(a, .{ .type = "form.replied", .data = .{ .sessionID = sid, .id = id, .answer = input.answer } }, .{}));
    } else return error.NotFound;
    return "";
}
