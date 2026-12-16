//! OpenCode Console usage limits. Rune polls this while a session is open, so
//! the two Console requests run on a worker and never on the event loop.
const std = @import("std");
const http = @import("../net/http.zig");
const Db = @import("../store/database.zig");
const credentials = @import("../store/credentials.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const heap = std.heap.page_allocator;
const console = "https://opencode.ai/console";

const Meter = struct { percent: f64, limited: bool, resetsAt: i64 };
const Go = struct { rolling: Meter, weekly: Meter, monthly: Meter };
const BudgetModel = struct { providerID: Text, modelID: Text, name: Text, spent: ?f64 = null };
const Budget = struct { id: Text, limit: f64, spent: f64, scope: Text, per: Text, coverage: Text, models: []const BudgetModel, vendors: []const Text, inputPriceAtLeast: ?f64 = null, picked: bool, shared: bool, resetsAt: i64 };
const Info = struct { workspace: struct { id: Text, name: ?Text, usageURL: Text }, go: ?Go, budgets: []const Budget };

// Console dates are RFC 3339. Days-from-civil avoids depending on the C locale.
fn millis(iso: Text) !i64 {
    if (iso.len < 20 or iso[4] != '-' or iso[7] != '-' or (iso[10] != 'T' and iso[10] != ' ') or iso[13] != ':' or iso[16] != ':') return error.Invalid;
    const year = try std.fmt.parseInt(i64, iso[0..4], 10);
    const month = try std.fmt.parseInt(u32, iso[5..7], 10);
    const day = try std.fmt.parseInt(u32, iso[8..10], 10);
    if (month < 1 or month > 12 or day < 1 or day > 31) return error.Invalid;
    const y: i64 = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @intCast((month + 9) % 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    var seconds = days * 86400 + (try std.fmt.parseInt(i64, iso[11..13], 10)) * 3600 + (try std.fmt.parseInt(i64, iso[14..16], 10)) * 60 + (try std.fmt.parseInt(i64, iso[17..19], 10));
    var fraction: i64 = 0;
    var zone = iso[19..];
    if (zone.len > 0 and zone[0] == '.') {
        const end = std.mem.indexOfAny(u8, zone, "Zz+-") orelse return error.Invalid;
        const digits = zone[1..end];
        if (digits.len == 0 or digits.len > 9) return error.Invalid;
        fraction = @divTrunc(try std.fmt.parseInt(i64, digits, 10) * 1000, std.math.pow(i64, 10, @intCast(digits.len)));
        zone = zone[end..];
    }
    if (zone.len == 1 and (zone[0] == 'Z' or zone[0] == 'z')) return seconds * 1000 + fraction;
    if (zone.len != 6 or (zone[0] != '+' and zone[0] != '-') or zone[3] != ':') return error.Invalid;
    const offset = (try std.fmt.parseInt(i64, zone[1..3], 10)) * 3600 + (try std.fmt.parseInt(i64, zone[4..6], 10)) * 60;
    seconds -= if (zone[0] == '+') offset else -offset;
    return seconds * 1000 + fraction;
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    request: ?http.Request,
    directory: Text,
    workspace: credentials.Workspace,
    done: std.atomic.Value(bool) = .init(false),
    status: c_int = 200,
    body: Text = "{}",

    fn run(self: *Job) void {
        defer {
            self.done.store(true, .release);
            http.wake();
        }
        const result = self.read() catch {
            self.status = 503;
            self.body = "{\"message\":\"OpenCode Console usage limits are unavailable\"}";
            return;
        };
        self.status = result.status;
        self.body = result.body;
    }
    fn read(self: *Job) !struct { status: c_int, body: Text } {
        const a = self.arena.allocator();
        const w = self.workspace;
        const token = if (credentials.eq(w.credential.type, "oauth")) w.credential.access.? else w.credential.key.?;
        const budgets = try credentials.fetch(a, try std.fmt.allocPrintSentinel(a, "{s}/api/policies/current-budgets", .{w.server}, 0), token, "x-org-id", w.orgID);
        if (budgets.status != 200 and budgets.status != 403) return error.ConsoleUnavailable;
        const scheme = std.mem.indexOf(u8, w.server, "://") orelse return error.Invalid;
        const origin = w.server[0 .. scheme + 3 + (std.mem.indexOfScalarPos(u8, w.server, scheme + 3, '/') orelse w.server.len - scheme - 3)];
        const go = try credentials.fetch(a, try std.fmt.allocPrintSentinel(a, "{s}/zen/go/v1/usage", .{origin}, 0), token, "x-opencode-org-id", w.orgID);
        if (go.status != 200 and go.status != 403) return error.ConsoleUnavailable;

        var name: ?Text = null;
        if (w.credential.metadata) |meta| {
            if (meta.object.get("orgName")) |saved| {
                if (saved == .string) name = saved.string;
            }
        }
        const budget_list: []const Budget = if (budgets.status == 403) &.{} else try budgetsOf(a, budgets.body);
        const allowance: ?Go = if (go.status == 403) null else try goOf(a, go.body);
        const info = Info{ .workspace = .{ .id = w.orgID, .name = name, .usageURL = try std.fmt.allocPrint(a, "{s}/{s}/activity/overview", .{ w.server, w.orgID }) }, .go = allowance, .budgets = budget_list };
        return .{ .status = 200, .body = try std.json.Stringify.valueAlloc(a, .{ .location = .{ .directory = self.directory }, .data = info }, .{ .emit_null_optional_fields = false }) };
    }
};

const ConsoleBudget = struct {
    ruleID: Text,
    limitDollars: f64,
    spentDollars: f64,
    scope: Text,
    per: Text,
    coverage: Text,
    models: []const struct { providerID: Text, modelID: Text, name: Text, spentDollars: ?f64 = null },
    vendors: []const struct { id: Text, name: Text },
    inputPriceAtLeast: ?f64 = null,
    picked: bool,
    shared: bool,
    resetsAt: Text,
};
fn budgetsOf(a: Allocator, body: Text) ![]const Budget {
    const source = try std.json.parseFromSliceLeaky([]const ConsoleBudget, a, body, .{ .ignore_unknown_fields = true });
    const result = try a.alloc(Budget, source.len);
    for (source, result) |item, *out| {
        const models = try a.alloc(BudgetModel, item.models.len);
        for (item.models, models) |model, *target| target.* = .{ .providerID = model.providerID, .modelID = model.modelID, .name = model.name, .spent = model.spentDollars };
        const vendors = try a.alloc(Text, item.vendors.len);
        for (item.vendors, vendors) |vendor, *target| target.* = vendor.name;
        for ([_]f64{ item.limitDollars, item.spentDollars }) |amount| if (!std.math.isFinite(amount) or amount < 0) return error.Invalid;
        out.* = .{ .id = item.ruleID, .limit = item.limitDollars, .spent = item.spentDollars, .scope = item.scope, .per = item.per, .coverage = item.coverage, .models = models, .vendors = vendors, .inputPriceAtLeast = item.inputPriceAtLeast, .picked = item.picked, .shared = item.shared, .resetsAt = try millis(item.resetsAt) };
    }
    return result;
}
const ConsoleMeter = struct { status: Text, percent: f64, resetsAt: Text };
fn meterOf(value: ConsoleMeter) !Meter {
    if (!std.math.isFinite(value.percent) or value.percent < 0 or value.percent > 100) return error.Invalid;
    return .{ .percent = value.percent, .limited = std.mem.eql(u8, value.status, "rate-limited"), .resetsAt = try millis(value.resetsAt) };
}
fn goOf(a: Allocator, body: Text) !Go {
    const usage = (try std.json.parseFromSliceLeaky(struct { usage: struct { rolling: ConsoleMeter, weekly: ConsoleMeter, monthly: ConsoleMeter } }, a, body, .{ .ignore_unknown_fields = true })).usage;
    return .{ .rolling = try meterOf(usage.rolling), .weekly = try meterOf(usage.weekly), .monthly = try meterOf(usage.monthly) };
}

var jobs: [4]?*Job = @splat(null);
fn disconnected(_: *anyopaque, arg: ?*anyopaque) callconv(.c) void {
    const job: *Job = @ptrCast(@alignCast(arg.?));
    job.request = null;
}
pub fn start(db: Db, req: http.Request, directory: Text) !void {
    var scratch = std.heap.ArenaAllocator.init(heap);
    defer scratch.deinit();
    const a = scratch.allocator();
    const signed_in = try db.query(a, "SELECT count(*) FROM accounts WHERE active=1 AND provider='opencode' AND (value->>'type'='key' OR (value->>'refresh' IS NOT NULL AND value->>'expires' IS NOT NULL))", &.{});
    const slot = for (&jobs) |*entry| {
        if (entry.* == null) break entry;
    } else return error.Conflict;
    const job = try heap.create(Job);
    errdefer heap.destroy(job);
    job.* = .{ .arena = std.heap.ArenaAllocator.init(heap), .request = req, .directory = "", .workspace = undefined };
    errdefer job.arena.deinit();
    const owned = job.arena.allocator();
    job.directory = try owned.dupe(u8, directory);
    // Without a signed-in workspace there is nothing to report, which is a
    // successful empty answer rather than an outage.
    const workspace = if (credentials.eq(signed_in, "0")) null else try credentials.workspace(db, owned);
    const reply = workspace orelse {
        req.reply(200, try std.json.Stringify.valueAlloc(owned, .{ .location = .{ .directory = directory }, .data = null }, .{}));
        job.arena.deinit();
        heap.destroy(job);
        return;
    };
    job.workspace = reply;
    const thread = std.Thread.spawn(.{}, Job.run, .{job}) catch {
        req.reply(503, "{\"message\":\"OpenCode Console usage limits are unavailable\"}");
        job.arena.deinit();
        heap.destroy(job);
        return;
    };
    thread.detach();
    slot.* = job;
    req.onClose(disconnected, job);
}
pub fn finish() void {
    for (&jobs) |*entry| {
        const job = entry.* orelse continue;
        if (!job.done.load(.acquire)) continue;
        if (job.request) |req| {
            req.onClose(null, null);
            req.reply(job.status, job.body);
        }
        job.arena.deinit();
        heap.destroy(job);
        entry.* = null;
    }
}
