const std = @import("std");
const Db = @import("database.zig");
const Catalog = @import("../model/catalog.zig");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn init(db: Db) !void {
    try db.exec("CREATE TEMP TABLE loaded_roots(root TEXT PRIMARY KEY,model TEXT)", &.{});
    try db.exec("CREATE TEMP TABLE local_rules(root TEXT,action TEXT,resource TEXT,effect TEXT)", &.{});
    try db.exec("CREATE TEMP TABLE configured_shell(path TEXT)", &.{});
    try @import("../session/commands.zig").init(db);
    try db.exec("CREATE TEMP TABLE profiles(root TEXT,id TEXT,info TEXT NOT NULL,preferred INTEGER,PRIMARY KEY(root,id))", &.{});
}

// Rebuilt in the same transaction as permission rules so profile changes
// cannot expose new tools while the previous permissions are still in force.
pub fn reload(db: Db, doc: Text) !void {
    try db.exec("DELETE FROM configured_shell", &.{});
    try db.exec(
        \\INSERT INTO configured_shell SELECT CASE WHEN substr(shell,1,1)='/' THEN shell ELSE '/usr/bin/'||shell END
        \\FROM (SELECT ?->>'shell' shell) WHERE shell IS NOT NULL AND shell!='' AND instr(shell,char(0))=0
    , &.{doc});
    try db.exec("DELETE FROM profiles", &.{});
    try db.exec("DELETE FROM command_templates", &.{});
    try db.exec("DELETE FROM local_rules", &.{});
    try db.exec("DELETE FROM loaded_roots", &.{});
    try install(db, doc, "");
}
fn install(db: Db, doc: Text, root: Text) !void {
    try @import("../session/commands.zig").reload(db, doc, root);
    try db.exec(
        \\WITH entries AS (SELECT key id,value config FROM json_each(json_patch(
        \\ '{"build":{},"plan":{}}',coalesce(?1->'agents','{}'))) WHERE type='object'),
        \\ active AS (SELECT id,config,config->>'model' model FROM entries WHERE coalesce(config->>'disabled',0)=0)
        \\ INSERT INTO profiles SELECT ?2,id,json_patch(json_object('id',id,'name',id,'mode',coalesce(config->>'mode','primary'),
        \\ 'hidden',json(coalesce(config->'hidden','false')),'permissions',json(coalesce(config->'permissions','[]')),
        \\ 'request',json('{"settings":{},"headers":{},"body":{}}')),
        \\ json_object('description',config->>'description','color',config->>'color','steps',config->>'steps',
        \\ 'system',coalesce(config->>'system',config->>'prompt'),'model',CASE
        \\ WHEN json_type(config,'$.model')='object' THEN json_object('providerID',model->>'providerID','id',coalesce(model->>'model',model->>'id'))
        \\ WHEN instr(model,'/')>1 THEN json_object('providerID',substr(model,1,instr(model,'/')-1),
        \\ 'id',substr(substr(model,instr(model,'/')+1),1,instr(substr(model,instr(model,'/')+1)||'#','#')-1)) END)),
        \\ id=coalesce(?1->>'default_agent','build') FROM active
    , &.{ doc, root });
}

pub fn read(db: Db, a: Allocator, directory: Text, id: ?Text) !Text {
    if (id) |name| return db.query(a, "SELECT json_object('location',json_object('directory',?1),'data',json(info)) FROM profiles WHERE root=?1 AND id=?2", &.{ directory, name });
    return db.query(a, "SELECT json_object('location',json_object('directory',?),'data',json_group_array(json(info))) FROM (SELECT info FROM profiles WHERE root=?1 ORDER BY preferred DESC,rowid)", &.{directory});
}

pub const Profile = struct { id: Text, model: ?Catalog.Ref = null, mode: Text = "primary" };
pub fn select(db: Db, a: Allocator, directory: Text, id: ?Text) !Profile {
    const raw = if (id) |name| try db.query(a, "SELECT info FROM profiles WHERE root=? AND id=?", &.{ directory, name }) else try db.query(a, "SELECT info FROM profiles WHERE root=? AND info->>'mode'!='subagent' ORDER BY preferred DESC,rowid LIMIT 1", &.{directory});
    return std.json.parseFromSliceLeaky(Profile, a, raw, .{ .ignore_unknown_fields = true });
}

// Keep simultaneous sessions isolated. Only the HTTP loop populates the
// temporary tables, and a reload invalidates all locations in one transaction.
pub fn ensure(io: std.Io, db: Db, a: Allocator, root: Text) !void {
    if (root.len == 0) return;
    const present = try db.query(a, "SELECT EXISTS(SELECT 1 FROM loaded_roots WHERE root=?)", &.{root});
    if (std.mem.eql(u8, present, "1")) return;
    const doc = try @import("settings.zig").scoped(io, a, db, root);
    try db.exec("SAVEPOINT load_root", &.{});
    errdefer {
        db.exec("ROLLBACK TO load_root", &.{}) catch {};
        db.exec("RELEASE load_root", &.{}) catch {};
    }
    try install(db, doc, root);
    try db.exec("INSERT INTO local_rules SELECT ?1,value->>'action',value->>'resource',value->>'effect' FROM json_each(?2,'$.permissions') WHERE type='object'", &.{ root, doc });
    try db.exec("INSERT INTO loaded_roots VALUES(?,?->'model')", &.{ root, doc });
    try db.exec("RELEASE load_root", &.{});
}
