//! Stateless requests share the provider adapters, but never create session rows.
const std = @import("std");
const http = @import("../net/http.zig");
const Catalog = @import("catalog.zig");
const Job = @import("provider.zig").Job;
const heap = std.heap.page_allocator;
const Pending = struct { request: ?http.Request, job: *Job };
var requests: [4]?Pending = @splat(null);

fn disconnected(_: *anyopaque, arg: ?*anyopaque) callconv(.c) void {
    const pending: *Pending = @ptrCast(@alignCast(arg.?));
    pending.request = null;
    pending.job.interrupted.store(true, .release);
}

pub fn start(req: http.Request, route: Catalog.Route, prompt: []const u8, mode: @import("audio.zig").Mode) !void {
    return submit(req, route, prompt, mode, "");
}
pub fn session(req: http.Request, route: Catalog.Route, sid: []const u8, payload: []const u8) !void {
    return submit(req, route, payload, .text, sid);
}
fn submit(req: http.Request, route: Catalog.Route, prompt: []const u8, mode: @import("audio.zig").Mode, sid: []const u8) !void {
    const slot = for (&requests) |*entry| {
        if (entry.* == null) break entry;
    } else return error.Conflict;
    const job = try heap.create(Job);
    errdefer heap.destroy(job);
    job.* = .{ .session = "", .id = "", .route = route, .buffer = undefined, .body = undefined, .arena = std.heap.ArenaAllocator.init(heap) };
    errdefer job.arena.deinit();
    const a = job.arena.allocator();
    job.route.endpoint = try a.dupeZ(u8, route.endpoint);
    job.route.modelID = try a.dupe(u8, route.modelID);
    if (route.authorization) |header| job.route.authorization = try a.dupe(u8, header);
    job.mode = mode;
    job.session = try a.dupe(u8, sid);
    if (mode == .text) {
        job.buffer = try a.alloc(u8, 2 * 1024 * 1024);
        const payload = if (sid.len > 0) prompt else try std.json.Stringify.valueAlloc(a, .{
            .model = route.modelID,
            .stream = true,
            .messages = .{.{ .role = "user", .content = prompt }},
        }, .{});
        job.body = try a.dupeZ(u8, try @import("wire.zig").request(a, route.protocol, payload));
    } else {
        job.body = try a.dupeZ(u8, prompt);
        job.buffer = &.{};
    }
    const thread = try std.Thread.spawn(.{}, Job.run, .{job});
    thread.detach();
    slot.* = .{ .request = req, .job = job };
    req.onClose(disconnected, &slot.*.?);
}

pub fn tick(db: @import("../store/database.zig")) void {
    for (&requests) |*slot| {
        const pending = slot.* orelse continue;
        const job = pending.job;
        if (!job.done.load(.acquire)) continue;
        if (pending.request) |req| {
            req.onClose(null, null);
            const a = job.arena.allocator();
            if (job.answer) |text| {
                const result = response(db, job, text) catch {
                    req.reply(500, "{}");
                    release(slot, job);
                    continue;
                };
                req.reply(200, result);
            } else {
                req.reply(502, std.json.Stringify.valueAlloc(a, .{ .@"error" = job.failure }, .{}) catch "{}");
            }
        }
        release(slot, job);
    }
}
fn release(slot: *?Pending, job: *Job) void {
    slot.* = null;
    job.arena.deinit();
    heap.destroy(job);
}

fn response(db: @import("../store/database.zig"), job: *Job, text: []const u8) ![]const u8 {
    if (job.mode != .text) return text;
    const a = job.arena.allocator();
    if (job.session.len == 0) return std.json.Stringify.valueAlloc(a, .{ .data = .{ .text = text } }, .{});
    const usage = job.usage;
    const tokens = .{ .input = usage.input, .output = usage.output, .reasoning = usage.reasoning, .cache = .{ .read = usage.cacheRead, .write = usage.cacheWrite } };
    const body = try std.json.Stringify.valueAlloc(a, .{ .data = .{ .text = text, .tokens = tokens, .cost = usage.cost } }, .{});
    try db.exec(
        \\INSERT INTO transient_usage SELECT ?1,?2->>'input',?2->>'output',?2->>'reasoning',?2->>'cacheRead',?2->>'cacheWrite',?2->>'cost'
        \\ WHERE EXISTS(SELECT 1 FROM sessions WHERE id=?1)
        \\ ON CONFLICT(session) DO UPDATE SET input=input+excluded.input,output=output+excluded.output,
        \\ reasoning=reasoning+excluded.reasoning,read=read+excluded.read,write=write+excluded.write,cost=cost+excluded.cost
    , &.{ job.session, try std.json.Stringify.valueAlloc(a, usage, .{}) });
    return body;
}
