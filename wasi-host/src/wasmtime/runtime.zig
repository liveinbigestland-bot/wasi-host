/// wasmtime Runtime 封装 — 插件执行核心
///
/// 架构：
///   Engine（进程单例）→ Module（可共享）→ Store + Context（插件隔离）→ Linker → Instance
///
/// 每个插件实例独占一个 Store + Context，拥有独立的：
///   - WASI 文件系统视图（preopen dir 白名单）
///   - Fuel 配额（超时熔断）
///   - 内存上限（wasmtime_store_limiter）
const std = @import("std");
const builtin = @import("builtin");
const h = @import("headers.zig");

// Re-export headers 让外部可以访问 cImport 类型
pub const headers = h;
pub const c = h.c;
pub const HostBridgeContext = @import("host_context.zig").HostBridgeContext;

// 导出 CoreInstance（Core WASM 专用封装）
pub const CoreInstance = @import("core_instance.zig").CoreInstance;

// outbox 唤醒原子标志（Core emitCmd → host_bridge 回调 → 主循环检查）
pub var g_outbox_wakeup = std.atomic.Value(bool).init(false);

// ============================================================================
// Engine 单例（进程级唯一）
// ============================================================================

/// 进程级 wasmtime Engine 单例。
/// wasmtime Engine 是 thread-safe 的，可以被多个 Store 共享。
pub const EngineSingleton = struct {
    engine: ?*h.Engine = null,
    cfg: ?*h.Config = null,

    pub fn init(self: *EngineSingleton) !void {
        const cfg = h.c.wasm_config_new() orelse return error.ConfigNew;
        self.cfg = cfg;

        // 启用 fuel 计量 — 允许 context_set_fuel / add_fuel / get_fuel
        h.c.wasmtime_config_consume_fuel_set(cfg, true);

        // 启用 Cranelift（x86_64）/ Pulley（armv7）— wasmtime 自动选择
        // 启用 GC（官方 artifact 带 gc-drc collector）

        const eng = h.c.wasm_engine_new_with_config(cfg) orelse return error.EngineNew;
        self.engine = eng;
    }

    pub fn deinit(self: *EngineSingleton) void {
        if (self.engine) |eng| h.c.wasm_engine_delete(eng);
        // NOTE: engine_new_with_config takes ownership of cfg — engine_delete will free it
        self.engine = null;
        self.cfg = null;
    }

    pub fn get(self: *EngineSingleton) *h.Engine {
        return self.engine.?;
    }
};

// ============================================================================
// CompiledModule — 可在多 Store 间共享的已编译模块
// ============================================================================

pub const CompiledModule = struct {
    mod: *h.Module,
    wasm_bytes: []const u8, // 不拥有，调用方管理生命周期

    pub fn compile(engine: *h.Engine, wasm_bytes: []const u8) !CompiledModule {
        var mod: ?*h.Module = null;
        const err = h.c.wasmtime_module_new(engine, @ptrCast(wasm_bytes.ptr), wasm_bytes.len, &mod);
        if (err != null) return error.ModuleNew;
        return .{ .mod = mod.?, .wasm_bytes = wasm_bytes };
    }

    pub fn deinit(self: CompiledModule) void {
        h.c.wasmtime_module_delete(self.mod);
    }
};

// ============================================================================
// PluginInstance — 一个运行中的插件实例
// ============================================================================

pub const PluginInstance = struct {
    store: *h.Store,
    ctx: *h.Context,
    linker: *h.Linker,
    instance: h.Instance,
    module: CompiledModule,
    entry_func: h.Func,

    pub const Options = struct {
        /// 超时毫秒数；1ms ≈ 1M fuel（保守估计），0 表示不设 fuel 上限
        timeout_ms: u64 = 10_000,
        /// 显式 fuel 覆盖（0 = 按 timeout_ms 自动计算）
        fuel_override: u64 = 0,
        /// 线性内存上限（KB），0 表示无限制。wasmtime_store_limiter 底层强制
        memory_kb: u64 = 512,
        /// WASI preopen 目录（沙箱文件系统白名单）
        preopen_dirs: []const []const u8 = &.{},
        /// 继承宿主 stdin/stdout/stderr
        inherit_stdio: bool = true,
        /// 继承宿主 argv/env
        inherit_host: bool = false,
        /// 注入 store userdata（Discovery 指针等），host func 会用到
        store_userdata: ?*anyopaque = null,
    };

    pub fn init(engine: *h.Engine, module: CompiledModule, opts: Options) !PluginInstance {
        // Store + Context（注入 userdata）
        const store = h.c.wasmtime_store_new(engine, opts.store_userdata, null) orelse return error.StoreNew;
        const ctx = h.c.wasmtime_store_context(store) orelse return error.StoreNew;

        // 内存上限 — store_limiter：limit 每个 Store 的线性内存增长
        // 负数 = 保留默认（不限制），0 = 视为不限制（用 -1）
        const mem_limit: i64 = if (opts.memory_kb > 0) @as(i64, @intCast(opts.memory_kb)) * 1024 else -1;
        h.c.wasmtime_store_limiter(store, mem_limit, -1, -1, -1, -1);

        // Fuel — 根据 timeout_ms 自动计算，或显式覆盖
        const fuel: u64 = if (opts.fuel_override > 0) opts.fuel_override
            else if (opts.timeout_ms == 0) 0
            else opts.timeout_ms * 1_000_000; // 1ms ≈ 1M fuel（保守估计，1 fuel ≈ 1ns CPU 时间）
        if (fuel > 0) {
            const fuel_err = h.c.wasmtime_context_set_fuel(ctx, fuel);
            if (fuel_err != null) return error.FuelSet;
        }

        // WASI context — 沙箱配置
        const wasi_cfg = h.c.wasi_config_new();
        if (wasi_cfg == null) return error.WasiConfig;

        if (opts.inherit_stdio) {
            h.c.wasi_config_inherit_stdin(wasi_cfg);
            h.c.wasi_config_inherit_stdout(wasi_cfg);
            h.c.wasi_config_inherit_stderr(wasi_cfg);
        }
        if (opts.inherit_host) {
            h.c.wasi_config_inherit_argv(wasi_cfg);
            h.c.wasi_config_inherit_env(wasi_cfg);
        }
        // Preopen dirs — host path == guest path，默认读写权限
        for (opts.preopen_dirs) |dir| {
            _ = h.c.wasi_config_preopen_dir(wasi_cfg, dir.ptr, dir.ptr, 0b111, 0b111);
        }

        // wasmtime_context_set_wasi takes ownership of wasi_cfg
        const set_err = h.c.wasmtime_context_set_wasi(ctx, wasi_cfg);
        if (set_err != null) return error.WasiSet;

        // Linker — 内置 WASI preview1
        const linker = h.c.wasmtime_linker_new(engine) orelse return error.LinkerNew;
        const wasi_link_err = h.c.wasmtime_linker_define_wasi(linker);
        if (wasi_link_err != null) return error.WasiLink;

        // 注册 host func — Phase 2 真实实现（带 Discovery 注入）
        const bridge = @import("host_bridge.zig");
        bridge.registerHostFuncs(linker);

        // Instantiate
        var instance: h.Instance = undefined;
        var trap: ?*h.Trap = null;
        const inst_err = h.c.wasmtime_linker_instantiate(linker, ctx, module.mod, &instance, &trap);
        if (inst_err != null) {
            // 获取 error message
            var msg: h.c.wasm_byte_vec_t = undefined;
            h.c.wasmtime_error_message(inst_err, &msg);
            std.debug.print("[wasmtime] instantiate err: {s}\n", .{msg.data[0..msg.size]});
            h.c.wasm_byte_vec_delete(&msg);
            return error.Instantiate;
        }
        if (trap != null) {
            var msg: h.c.wasm_byte_vec_t = undefined;
            h.c.wasm_trap_message(trap, &msg);
            std.debug.print("[wasmtime] instantiate trap: {s}\n", .{msg.data[0..msg.size]});
            h.c.wasm_byte_vec_delete(&msg);
            return error.InstantiateTrap;
        }

        // 找入口函数 — 优先 main（reactor），其次 _start（command）
        var entry: ?h.Func = null;

        // 先找 "main"
        {
            var exp: h.Extern = undefined;
            if (h.c.wasmtime_instance_export_get(ctx, &instance, "main", 4, &exp)) {
                if (exp.kind == h.ExternKind.func) entry = exp.of.func;
            }
        }
        // 再找 "_start"
        if (entry == null) {
            var exp: h.Extern = undefined;
            if (h.c.wasmtime_instance_export_get(ctx, &instance, "_start", 6, &exp)) {
                if (exp.kind == h.ExternKind.func) entry = exp.of.func;
            }
        }

        const entry_func = entry orelse return error.ExportNotFound;

        return .{
            .store = store,
            .ctx = ctx,
            .linker = linker,
            .instance = instance,
            .module = module,
            .entry_func = entry_func,
        };
    }

    pub fn deinit(self: *PluginInstance) void {
        h.c.wasmtime_store_delete(self.store); // store owns context
        h.c.wasmtime_linker_delete(self.linker);
        // module 不在这里 delete — 外部管理 CompiledModule 生命周期
    }

    /// 调用入口函数
    /// trap（含 fuel 耗尽）返回 error.Trap；host 函数未 stub 等内部错误忽略
    pub fn call(self: *PluginInstance) !void {
        var trap: ?*h.Trap = null;
        const err = h.c.wasmtime_func_call(self.ctx, &self.entry_func, null, 0, null, 0, &trap);
        if (err != null) {
            // WASM 内部可能调用了未 stub 的 host func 并 recover
            return;
        }
        if (trap != null) {
            // fuel 耗尽 / OOB / 非法指令等 — 宿主可据此判定超时或崩溃
            return error.Trap;
        }
    }

    /// 消耗 fuel — 外部可用来提前熔断
    pub fn addFuel(self: *PluginInstance, delta: i64) void {
        h.c.wasmtime_context_add_fuel(self.ctx, delta);
    }

    /// 读取剩余 fuel
    pub fn remainingFuel(self: *PluginInstance) u64 {
        return h.c.wasmtime_context_get_fuel(self.ctx);
    }
};
