const std = @import("std");
const c = @cImport({
    @cInclude("wasmtime.h");
});

// One engine for every plugin module for the life of the process; modules
// and per-call stores are created against it (wasmtime engines are shareable).
var shared_engine: ?*c.wasm_engine_t = null;

pub const Module = struct {
    engine: *c.wasm_engine_t,
    module: *c.wasmtime_module_t,

    pub fn load(io: std.Io, a: std.mem.Allocator, dir: []const u8, name: []const u8) !Module {
        const path = try std.fmt.allocPrint(a, "{s}/{s}.wasm", .{ dir, name });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, std.heap.page_allocator, .limited(1024 * 1024));
        defer std.heap.page_allocator.free(bytes);
        const engine = shared_engine orelse blk: {
            const config = c.wasm_config_new() orelse return error.NoConfig;
            c.wasmtime_config_consume_fuel_set(config, true);
            const created = c.wasm_engine_new_with_config(config) orelse return error.NoEngine;
            shared_engine = created;
            break :blk created;
        };
        var module: ?*c.wasmtime_module_t = null;
        try check(c.wasmtime_module_new(engine, bytes.ptr, bytes.len, &module));
        return .{ .engine = engine, .module = module.? };
    }

    pub fn deinit(self: Module) void {
        c.wasmtime_module_delete(self.module);
    }

    pub fn run(self: Module, values: [4]u32) !u32 {
        return self.invoke(values, null);
    }

    // The guest supplies a scratch offset via hook(UINT32_MAX,...). Reacquire
    // its memory after the call because memory.grow may relocate the buffer.
    pub fn transform(self: Module, operation: u32, input: []u8, limit: u32) !usize {
        if (input.len > 16384) return error.InputTooLarge;
        return try self.invoke(.{ operation, @intCast(input.len), limit, 0 }, input);
    }

    fn invoke(self: Module, values: [4]u32, input: ?[]u8) !u32 {
        // Fresh store per invocation: no cross-session globals, host imports or WASI.
        const store = c.wasmtime_store_new(self.engine, null, null) orelse return error.NoStore;
        defer c.wasmtime_store_delete(store);
        c.wasmtime_store_limiter(store, 2097152, 64, 1, 1, 1);
        const context = c.wasmtime_store_context(store);
        try check(c.wasmtime_context_set_fuel(context, if (input != null) 5000000 else 100000));
        var instance: c.wasmtime_instance_t = undefined;
        var trap: ?*c.wasm_trap_t = null;
        defer if (trap) |ptr| c.wasm_trap_delete(ptr);
        try check(c.wasmtime_instance_new(context, self.module, null, 0, &instance, &trap));
        if (trap != null) return error.Trap;
        var item: c.wasmtime_extern_t = undefined;
        if (!c.wasmtime_instance_export_get(context, &instance, "hook", 4, &item)) return error.NoHook;
        defer c.wasmtime_extern_delete(&item);
        if (item.kind != c.WASMTIME_EXTERN_FUNC) return error.BadHook;
        if (input) |bytes| {
            var memory: c.wasmtime_extern_t = undefined;
            if (!c.wasmtime_instance_export_get(context, &instance, "memory", 6, &memory)) return error.NoMemory;
            defer c.wasmtime_extern_delete(&memory);
            if (memory.kind != c.WASMTIME_EXTERN_MEMORY) return error.NoMemory;
            const offset: usize = try call(context, &item, .{ 0xffffffff, 0, 0, 0 });
            const size = c.wasmtime_memory_data_size(context, &memory.of.memory);
            if (offset > size or bytes.len > size - offset) return error.InvalidBuffer;
            @memcpy(c.wasmtime_memory_data(context, &memory.of.memory)[offset..][0..bytes.len], bytes);
            const len = try call(context, &item, values);
            if (len > bytes.len) return error.InvalidResult;
            @memcpy(bytes[0..len], c.wasmtime_memory_data(context, &memory.of.memory)[offset..][0..len]);
            if (!std.unicode.utf8ValidateSlice(bytes[0..len])) return error.InvalidResult;
            return len;
        }
        return call(context, &item, values);
    }

    fn call(context: ?*c.wasmtime_context_t, item: *c.wasmtime_extern_t, values: [4]u32) !u32 {
        var trap: ?*c.wasm_trap_t = null;
        defer if (trap) |ptr| c.wasm_trap_delete(ptr);
        var args: [4]c.wasmtime_val_t = undefined;
        for (&args, values) |*arg, value| {
            arg.kind = c.WASMTIME_I32;
            arg.of.i32 = @bitCast(value);
        }
        var result: c.wasmtime_val_t = undefined;
        try check(c.wasmtime_func_call(context, &item.of.func, &args, 4, &result, 1, &trap));
        if (trap != null) return error.Trap;
        if (result.kind != c.WASMTIME_I32) return error.BadResult;
        return @bitCast(result.of.i32);
    }
};

fn check(err: ?*c.wasmtime_error_t) !void {
    if (err) |ptr| {
        c.wasmtime_error_delete(ptr);
        return error.WasmFailure;
    }
}
