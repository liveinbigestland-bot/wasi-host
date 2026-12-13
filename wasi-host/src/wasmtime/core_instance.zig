/// CoreInstance — Core WASM 专用封装
///
/// 核心设计：原生壳 ↔ Core 通过 **WASM linear memory** 中转数据
///   原生壳 → 写 WASM memory → 传 offset(i32) 给 Core
///   Core → 读 WASM memory → 写 response 到 WASM memory → 原生壳读
///
/// 为什么用 memory 中转？
///   Zig 0.14 在 struct 方法里 @intFromPtr([*]const u8) many pointer 会
///   破坏栈帧，导致后续 wasmtime_val_t union 访问 crash。
///   纯 i32 offset 完全避开这个问题。
///
/// WASM memory 管理：
///   原生壳维护 bump allocator（scratch region），每次调用前 reset
///   Core 也可以直接用 offset 读写同一个 WASM memory
const std = @import("std");
const h = @import("headers.zig");
const hb = @import("host_bridge.zig");
const hc = @import("host_context.zig");

// 内联 compile（避免 runtime.zig ↔ core_instance.zig 循环引用）
fn compileModule(engine: *h.Engine, wasm_bytes: []const u8) !*h.Module {
    var mod: ?*h.Module = null;
    const err = h.c.wasmtime_module_new(engine, @ptrCast(wasm_bytes.ptr), wasm_bytes.len, &mod);
    if (err != null) return error.ModuleNew;
    return mod.?;
}

pub const CoreInstance = struct {
    // store 持有 ctx/linker/instance 的生命周期
    store: *h.Store,
    ctx: *h.Context,
    linker: *h.Linker,
    instance: h.Instance,
    module: *h.Module,
    module_bytes: []const u8,

    // 暴露给 main.zig 的 HostBridgeContext（填好 discovery/pm 指针后传给 store userdata）
    // 由 main.zig 持有生命周期，CoreInstance 只做指针引用
    bridge_ctx: *hc.HostBridgeContext,

    // WASM memory（原生壳通过它读写 Core 的 linear memory）
    memory: h.c.wasmtime_memory_t,
    mem_base: [*]u8, // WASM memory base pointer（原生壳可直接读写）
    mem_size: usize, // WASM memory 当前大小（字节）
    scratch_offset: u32, // bump allocator 游标

    // 导出函数句柄
    f_init: h.Func,
    f_control: h.Func,
    f_tick: ?h.Func,
    f_deinit: ?h.Func,
    f_on_event: ?h.Func,
    f_on_timer: ?h.Func,
    f_poll_cmd: ?h.Func,

    // 约定的 scratch region：1MB，从 offset 0 开始
    // Core 的 heap 通常在 WASM memory 后半段，前 1MB 安全
    const SCRATCH_SIZE: u32 = 1024 * 1024;

    pub fn init(engine: *h.Engine, wasm_bytes: []const u8, bridge_ctx: *hc.HostBridgeContext) !CoreInstance {
        const mod = compileModule(engine, wasm_bytes) catch |err| {
            std.debug.print("[core] compile error: {}\n", .{err});
            return err;
        };

        // store userdata = bridge_ctx（所有 host func callback 从这里拿回 discovery/pm/allocator）
        const store = h.c.wasmtime_store_new(engine, @ptrCast(bridge_ctx), null) orelse return error.StoreNew;
        const ctx = h.c.wasmtime_store_context(store) orelse unreachable;

        const fuel_err = h.c.wasmtime_context_set_fuel(ctx, 1_000_000_000);
        _ = fuel_err;

        const wasi_cfg = h.c.wasi_config_new();
        const set_err = h.c.wasmtime_context_set_wasi(ctx, wasi_cfg);
        if (set_err != null) return error.WasiSet;

        // WASI preopen dirs — Core 原生 fd_read/fd_write 的沙箱白名单
        const preopens: [2][:0]const u8 = .{ "wasm-cache", "p2p_data" };
        for (preopens) |dir| {
            std.fs.cwd().makePath(dir) catch |e| {
                if (e != error.PathAlreadyExists) std.debug.print("[core] preopen {s} create: {}\n", .{ dir, e });
            };
            const ok = h.c.wasi_config_preopen_dir(
                wasi_cfg,
                dir,
                dir,
                h.c.WASMTIME_WASI_DIR_PERMS_READ | h.c.WASMTIME_WASI_DIR_PERMS_WRITE,
                h.c.WASMTIME_WASI_FILE_PERMS_READ | h.c.WASMTIME_WASI_FILE_PERMS_WRITE,
            );
            if (!ok) std.debug.print("[core] preopen {s} failed\n", .{dir});
        }

        const linker = h.c.wasmtime_linker_new(engine) orelse return error.LinkerNew;
        _ = h.c.wasmtime_linker_define_wasi(linker);
        hb.registerCoreHostFuncs(linker);

        // 实例化
        var instance: h.Instance = undefined;
        var trap: ?*h.Trap = null;
        const inst_err = h.c.wasmtime_linker_instantiate(linker, ctx, mod, &instance, &trap);
        if (inst_err != null) {
            var msg: h.c.wasm_byte_vec_t = undefined;
            h.c.wasmtime_error_message(inst_err, &msg);
            defer h.c.wasm_byte_vec_delete(&msg);
            std.debug.print("[core] instantiate err: {s}\n", .{msg.data[0..msg.size]});
            return error.Instantiate;
        }
        if (trap != null) {
            var msg: h.c.wasm_byte_vec_t = undefined;
            h.c.wasm_trap_message(trap, &msg);
            defer h.c.wasm_byte_vec_delete(&msg);
            std.debug.print("[core] instantiate trap: {s}\n", .{msg.data[0..msg.size]});
            return error.InstantiateTrap;
        }

        // 查找 memory 导出（"memory" 是 wasm32-wasi Executable 的默认名字）
        var ex_mem: h.Extern = undefined;
        if (!h.c.wasmtime_instance_export_get(ctx, &instance, "memory", 6, &ex_mem)) {
            std.debug.print("[core] memory export not found!\n", .{});
            return error.ExportNotFound;
        }
        if (ex_mem.kind != h.c.WASMTIME_EXTERN_MEMORY) {
            std.debug.print("[core] export 'memory' is not memory (kind={d})\n", .{ex_mem.kind});
            return error.ExportNotFound;
        }
        const memory = ex_mem.of.memory;
        const mem_base_ptr = h.c.wasmtime_memory_data(ctx, &memory) orelse return error.MemoryData;
        const mem_size = h.c.wasmtime_memory_data_size(ctx, &memory);

        // 写入 bridge_ctx——host func callback 用它做 WASM memory 快路径
        bridge_ctx.mem_base = mem_base_ptr;
        bridge_ctx.mem_size = mem_size;

        std.debug.print("[core] memory: base={x}, size={d} ({}KB)\n", .{
            @intFromPtr(mem_base_ptr), mem_size, mem_size / 1024,
        });

        // 查找导出函数
        var f_init: ?h.Func = null;
        var f_control: ?h.Func = null;
        var f_tick: ?h.Func = null;
        var f_deinit: ?h.Func = null;
        var f_on_event: ?h.Func = null;
        var f_on_timer: ?h.Func = null;
        var f_poll_cmd: ?h.Func = null;

        inline for (.{
            .{ "core_init", 9, &f_init },
            .{ "core_control", 12, &f_control },
            .{ "core_tick", 9, &f_tick },
            .{ "core_deinit", 11, &f_deinit },
            .{ "on_event", 8, &f_on_event },
            .{ "on_timer", 8, &f_on_timer },
            .{ "core_poll_cmd", 13, &f_poll_cmd },
        }) |exp| {
            var ex: h.Extern = undefined;
            if (h.c.wasmtime_instance_export_get(ctx, &instance, exp[0], exp[1], &ex)) {
                if (ex.kind == h.c.WASMTIME_EXTERN_FUNC) {
                    exp[2].* = ex.of.func;
                }
            }
        }

        if (f_init == null) return error.ExportNotFound;
        if (f_control == null) return error.ExportNotFound;

        return .{
            .store = store,
            .ctx = ctx,
            .linker = linker,
            .instance = instance,
            .module = mod,
            .module_bytes = wasm_bytes,
            .bridge_ctx = bridge_ctx,
            .memory = memory,
            .mem_base = mem_base_ptr,
            .mem_size = mem_size,
            .scratch_offset = 0,
            .f_init = f_init.?,
            .f_control = f_control.?,
            .f_tick = f_tick,
            .f_deinit = f_deinit,
            .f_on_event = f_on_event,
            .f_on_timer = f_on_timer,
            .f_poll_cmd = f_poll_cmd,
        };
    }

    pub fn deinit(self: *CoreInstance) void {
        if (self.f_deinit) |_| {
            _ = self.callVoid(self.f_deinit.?);
        }
        h.c.wasmtime_module_delete(self.module);
        h.c.wasmtime_store_delete(self.store);
        h.c.wasmtime_linker_delete(self.linker);
    }

    // ── WASM memory 读写工具 ──

    /// 从 scratch region 分配一段空间，写入 data，返回 offset
    pub fn allocAndWrite(self: *CoreInstance, data: []const u8) ?u32 {
        // bump allocator：每次调用前 reset 到 0
        if (self.scratch_offset + data.len > SCRATCH_SIZE) return null;
        if (self.scratch_offset + data.len > self.mem_size) return null;
        const offset = self.scratch_offset;
        const dst = self.mem_base[offset..][0..data.len];
        @memcpy(dst, data);
        self.scratch_offset += @intCast(data.len + 1); // +1 预留 null 或对齐
        return @intCast(offset);
    }

    /// 重置 scratch allocator（每次 coreInit/coreControl 前调用）
    pub fn resetScratch(self: *CoreInstance) void {
        self.scratch_offset = 0;
    }

    /// 从 WASM memory 读取一段数据
    pub fn readMemory(self: *const CoreInstance, offset: u32, len: u32) ?[]u8 {
        const off: usize = @intCast(offset);
        const sz: usize = @intCast(len);
        if (off + sz > self.mem_size) return null;
        return self.mem_base[off..][0..sz];
    }

    // ── 原生壳调用 Core 导出函数 ──

    pub fn coreInit(self: *CoreInstance, config_json: []const u8) i32 {
        self.resetScratch();
        const cfg_offset = self.allocAndWrite(config_json) orelse return -1;
        var args: [2]h.Val = undefined;
        args[0].kind = h.c.WASMTIME_I32;
        args[0].of.i32 = @intCast(cfg_offset);
        args[1].kind = h.c.WASMTIME_I32;
        args[1].of.i32 = @intCast(config_json.len);
        var trap: ?*h.Trap = null;
        var result: h.Val = undefined;
        const err = h.c.wasmtime_func_call(self.ctx, &self.f_init, &args[0], 2, &result, 1, &trap);
        if (err != null or trap != null) return -1;
        return result.of.i32;
    }

    pub fn coreControl(
        self: *CoreInstance,
        action: []const u8,
        params: []const u8,
        resp_buf: []u8,
    ) i32 {
        self.resetScratch();
        const act_off = self.allocAndWrite(action) orelse return -1;
        const par_off = self.allocAndWrite(params) orelse return -1;

        // response buffer 也放到 WASM memory 里，让 Core 写入
        const resp_cap: u32 = @intCast(@min(resp_buf.len, 4096));
        if (self.scratch_offset + resp_cap > self.mem_size) return -1;
        const resp_off: u32 = self.scratch_offset;
        self.scratch_offset += resp_cap;
        // 零初始化 response region
        const resp_region = self.mem_base[resp_off..][0..resp_cap];
        @memset(resp_region, 0);

        var args: [6]h.Val = undefined;
        args[0].kind = h.c.WASMTIME_I32;
        args[0].of.i32 = @intCast(act_off);
        args[1].kind = h.c.WASMTIME_I32;
        args[1].of.i32 = @intCast(action.len);
        args[2].kind = h.c.WASMTIME_I32;
        args[2].of.i32 = @intCast(par_off);
        args[3].kind = h.c.WASMTIME_I32;
        args[3].of.i32 = @intCast(params.len);
        args[4].kind = h.c.WASMTIME_I32;
        args[4].of.i32 = @intCast(resp_off);
        args[5].kind = h.c.WASMTIME_I32;
        args[5].of.i32 = @intCast(resp_cap);
        var trap: ?*h.Trap = null;
        var result: h.Val = undefined;
        const err = h.c.wasmtime_func_call(self.ctx, &self.f_control, &args[0], 6, &result, 1, &trap);
        if (err != null or trap != null) return -1;

        // 把 Core 写入 WASM memory 的 response 拷贝回 host buf
        const ret_len = result.of.i32;
        if (ret_len > 0) {
            const cap_i32: i32 = @intCast(resp_cap);
            const copy_len: usize = @intCast(@min(ret_len, cap_i32));
            const wasm_resp = self.mem_base[resp_off..][0..copy_len];
            @memcpy(resp_buf[0..copy_len], wasm_resp);
        }
        return result.of.i32;
    }

    pub fn coreTick(self: *CoreInstance) void {
        if (self.f_tick) |func| {
            _ = self.callVoid(func);
        }
    }

    pub fn onEvent(self: *CoreInstance, event_type: u32, data: []const u8) void {
        if (self.f_on_event) |func| {
            self.resetScratch();
            const data_off = self.allocAndWrite(data) orelse return;
            var args: [3]h.Val = undefined;
            args[0].kind = h.c.WASMTIME_I32;
            args[0].of.i32 = @intCast(event_type);
            args[1].kind = h.c.WASMTIME_I32;
            args[1].of.i32 = @intCast(data_off);
            args[2].kind = h.c.WASMTIME_I32;
            args[2].of.i32 = @intCast(data.len);
            _ = h.c.wasmtime_func_call(self.ctx, &func, &args[0], 3, null, 0, null);
        }
    }

    pub fn onTimer(self: *CoreInstance, timer_id: u32, cookie: u64) void {
        if (self.f_on_timer) |func| {
            var args: [2]h.Val = undefined;
            args[0].kind = h.c.WASMTIME_I32;
            args[0].of.i32 = @intCast(timer_id);
            args[1].kind = h.c.WASMTIME_I64;
            args[1].of.i64 = @intCast(cookie);
            _ = h.c.wasmtime_func_call(self.ctx, &func, &args[0], 2, null, 0, null);
        }
    }

    /// pollCmd: 读走 Core 发出的命令。返回命令 JSON（从 WASM memory 读），或 null（队列为空）
    pub fn pollCmd(self: *CoreInstance) ?[]const u8 {
        const func = self.f_poll_cmd orelse return null;
        var results: [1]h.Val = undefined;
        var trap: ?*h.Trap = null;
        const err = h.c.wasmtime_func_call(self.ctx, &func, null, 0, &results[0], 1, &trap);
        if (err != null or trap != null) return null;
        const offset: u32 = @intCast(results[0].of.i32);
        if (offset == 0xFFFFFFFF or results[0].of.i32 < 0) return null; // -1 表示空
        // 读 g_scratch 里的命令字符串（最多 256 字节）
        const slice = self.readMemory(offset, 256) orelse return null;
        // 找实际长度（命令以 0 结尾或到达最大）
        var actual_len: usize = 0;
        while (actual_len < slice.len and slice[actual_len] != 0) : (actual_len += 1) {}
        if (actual_len == 0) return null;
        return slice[0..actual_len];
    }

    fn callVoid(self: *CoreInstance, func: h.Func) void {
        var trap: ?*h.Trap = null;
        const err = h.c.wasmtime_func_call(self.ctx, &func, null, 0, null, 0, &trap);
        if (err != null) return;
        if (trap != null) return;
    }
};
