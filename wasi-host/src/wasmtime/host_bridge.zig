/// Host Func Bridge — wasmtime host functions 注册
///
/// 设计决策：
///   Zig 0.14 不允许同一个源文件（discovery.zig）出现在多个子模块。
///   所以 host_bridge.zig 保持零 Discovery 依赖 — 纯 wasmtime 封装层。
///   需要 Discovery 的 host func 由 main.zig 直接注册（那里有 discovery import）。
///
/// Phase 2 完整实现：
///   - 系统信息 host func：纯 Zig 实现，放这里 ✅
///   - DHT / 插件管理 host func：需要 Discovery，放 main.zig
///   - store userdata：main.zig 在 PluginInstance.Options.store_userdata 传 Discovery 指针
///   - wasmtime_context_userdata() 在 callback 里取回
const std = @import("std");
const h = @import("headers.zig");
const hc = @import("host_context.zig");
const snap = @import("host_snapshot.zig");

// ============================================================================
// Utility — 从 callback 拿到 HostBridgeContext
// ============================================================================

fn getBridgeCtx(caller: ?*h.c.wasmtime_caller_t) ?*hc.HostBridgeContext {
    const ctx = h.c.wasmtime_caller_context(caller) orelse return null;
    const ud = h.c.wasmtime_context_get_data(ctx) orelse return null;
    return @ptrCast(@alignCast(ud));
}

fn readWasmMem(caller: ?*h.c.wasmtime_caller_t, ptr: u32, len: u32) []const u8 {
    const bridge = getBridgeCtx(caller) orelse return "";
    const base = bridge.mem_base;
    const size = bridge.mem_size;
    if (ptr + len > size) return "";
    return base[ptr..][0..len];
}

/// safeWasmBuf: 从 WASM memory 拿可写 buffer，带 bounds check。越界返回 null
fn safeWasmBuf(bridge: *hc.HostBridgeContext, ptr: u32, cap: u32) ?[]u8 {
    if (ptr + cap > bridge.mem_size) return null;
    if (ptr + cap < ptr) return null; // 溢出
    return bridge.mem_base[ptr..][0..cap];
}

// ============================================================================
// 系统信息 Host Funcs（纯 Zig，不需要 Discovery）
// ============================================================================

fn hostCpuCores(
    _: ?*anyopaque,
    _: ?*h.c.wasmtime_caller_t,
    _: [*c]const h.c.wasmtime_val_t,
    _: usize,
    results: [*c]h.c.wasmtime_val_t,
    _: usize,
) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I32;
    results[0].of.i32 = @intCast(std.Thread.getCpuCount() catch 4);
    return null;
}

fn hostCpuUsage(
    _: ?*anyopaque,
    _: ?*h.c.wasmtime_caller_t,
    _: [*c]const h.c.wasmtime_val_t,
    _: usize,
    results: [*c]h.c.wasmtime_val_t,
    _: usize,
) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_F32;
    results[0].of.f32 = 0.0;
    return null;
}

fn hostMemTotal(
    _: ?*anyopaque,
    _: ?*h.c.wasmtime_caller_t,
    _: [*c]const h.c.wasmtime_val_t,
    _: usize,
    results: [*c]h.c.wasmtime_val_t,
    _: usize,
) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I64;
    results[0].of.i64 = @intCast(std.process.totalSystemMemory() catch 0);
    return null;
}

fn hostMemFree(
    _: ?*anyopaque,
    _: ?*h.c.wasmtime_caller_t,
    _: [*c]const h.c.wasmtime_val_t,
    _: usize,
    results: [*c]h.c.wasmtime_val_t,
    _: usize,
) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I64;
    results[0].of.i64 = 0;
    return null;
}

fn hostOsTag(
    _: ?*anyopaque,
    _: ?*h.c.wasmtime_caller_t,
    _: [*c]const h.c.wasmtime_val_t,
    _: usize,
    results: [*c]h.c.wasmtime_val_t,
    _: usize,
) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I32;
    results[0].of.i32 = 0;
    return null;
}

fn hostPluginSpawn(
    _: ?*anyopaque,
    _: ?*h.c.wasmtime_caller_t,
    _: [*c]const h.c.wasmtime_val_t,
    _: usize,
    results: [*c]h.c.wasmtime_val_t,
    _: usize,
) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I32;
    results[0].of.i32 = -1;
    return null;
}

// DHT stubs — Phase 2 完整实现移到 main.zig（有 discovery import）
fn hostStubDhtGet(_: ?*anyopaque, _: ?*h.c.wasmtime_caller_t, _: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I32;
    results[0].of.i32 = -1;
    return null;
}
fn hostStubDhtPut(_: ?*anyopaque, _: ?*h.c.wasmtime_caller_t, _: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I32;
    results[0].of.i32 = -1;
    return null;
}
fn hostStubDhtNodeInfo(_: ?*anyopaque, _: ?*h.c.wasmtime_caller_t, _: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I32;
    results[0].of.i32 = 0;
    return null;
}
fn hostStubDhtSidecarReady(_: ?*anyopaque, _: ?*h.c.wasmtime_caller_t, _: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I32;
    results[0].of.i32 = 0;
    return null;
}

// ============================================================================
// Functype 构造（手动底层调用，避开 C inline helper）
// ============================================================================

fn makeFT0R(kind: u8) *h.c.wasm_functype_t {
    var p: h.c.wasm_valtype_vec_t = undefined;
    var r: h.c.wasm_valtype_vec_t = undefined;
    h.c.wasm_valtype_vec_new_empty(&p);
    const vt = h.c.wasm_valtype_new(kind) orelse @panic("valtype_new");
    const arr = [_]*h.c.wasm_valtype_t{vt};
    h.c.wasm_valtype_vec_new(&r, 1, &arr[0]);
    return h.c.wasm_functype_new(&p, &r) orelse @panic("functype_new");
}

fn makeFT4R(kinds_params: []const u8, kind_result: u8) *h.c.wasm_functype_t {
    var p: h.c.wasm_valtype_vec_t = undefined;
    var r: h.c.wasm_valtype_vec_t = undefined;
    // wasm_valtype_vec_new 接受 const[] — 用可变 buf 构造
    const arr_params: [8]*h.c.wasm_valtype_t = .{ null, null, null, null, null, null, null, null };
    for (kinds_params, 0..) |k, i| {
        arr_params[i] = h.c.wasm_valtype_new(k) orelse @panic("valtype_new");
    }
    h.c.wasm_valtype_vec_new(&p, kinds_params.len, &arr_params[0]);
    const vt = h.c.wasm_valtype_new(kind_result) orelse @panic("valtype_new");
    const arr_r = [_]*h.c.wasm_valtype_t{vt};
    h.c.wasm_valtype_vec_new(&r, 1, &arr_r[0]);
    return h.c.wasm_functype_new(&p, &r) orelse @panic("functype_new");
}

// ============================================================================
// Public API — 注册所有 host funcs 到 linker
// ============================================================================

/// 注册所有 host func（系统信息 + DHT stub）
/// 需要 Discovery 的真实 DHT host func 由 main.zig 在之后覆盖（同一命名空间）
pub fn registerHostFuncs(linker: *h.Linker) void {
    // ── 0→i32（系统信息 + stub）──
    const i32_cbs = [_]struct { n: []const u8, cb: h.c.wasmtime_func_callback_t }{
        .{ .n = "cpu_cores", .cb = @ptrCast(&hostCpuCores) },
        .{ .n = "os_tag", .cb = @ptrCast(&hostOsTag) },
        .{ .n = "plugin_spawn", .cb = @ptrCast(&hostPluginSpawn) },
        .{ .n = "dht_get", .cb = @ptrCast(&hostStubDhtGet) },
        .{ .n = "dht_put", .cb = @ptrCast(&hostStubDhtPut) },
        .{ .n = "dht_node_info", .cb = @ptrCast(&hostStubDhtNodeInfo) },
        .{ .n = "dht_sidecar_ready", .cb = @ptrCast(&hostStubDhtSidecarReady) },
    };
    const ty_i32 = makeFT0R(h.c.WASMTIME_I32);
    for (i32_cbs) |s| {
        _ = h.c.wasmtime_linker_define_func(
            linker,
            "host",
            4,
            s.n.ptr,
            s.n.len,
            ty_i32,
            s.cb,
            null,
            null,
        );
    }
    h.c.wasm_functype_delete(ty_i32);

    // ── 0→f32 ──
    const ty_f32 = makeFT0R(h.c.WASMTIME_F32);
    _ = h.c.wasmtime_linker_define_func(
        linker,
        "host",
        4,
        "cpu_usage",
        9,
        ty_f32,
        @ptrCast(&hostCpuUsage),
        null,
        null,
    );
    h.c.wasm_functype_delete(ty_f32);

    // ── 0→i64 ──
    const i64_cbs = [_]struct { n: []const u8, cb: h.c.wasmtime_func_callback_t }{
        .{ .n = "mem_total", .cb = @ptrCast(&hostMemTotal) },
        .{ .n = "mem_free", .cb = @ptrCast(&hostMemFree) },
    };
    const ty_i64 = makeFT0R(h.c.WASMTIME_I64);
    for (i64_cbs) |s| {
        _ = h.c.wasmtime_linker_define_func(
            linker,
            "host",
            4,
            s.n.ptr,
            s.n.len,
            ty_i64,
            s.cb,
            null,
            null,
        );
    }
    h.c.wasm_functype_delete(ty_i64);
}

// ============================================================================
// Utility — 给 main.zig 用的内存读取 helper
// ============================================================================

pub fn readMem(ctx: *h.Context, ptr: u32, len: u32) []const u8 {
    var mem: ?*h.c.wasmtime_memory_t = null;
    if (!h.c.wasmtime_context_memory_get(ctx, "memory", 6, &mem)) return "";
    const data = h.c.wasmtime_memory_data(ctx, mem.?) orelse return "";
    const size = h.c.wasmtime_memory_data_size(ctx, mem.?);
    if (ptr + len > size) return "";
    return data[ptr..][0..len];
}

pub fn writeMem(ctx: *h.Context, ptr: u32, bytes: []const u8) bool {
    var mem: ?*h.c.wasmtime_memory_t = null;
    if (!h.c.wasmtime_context_memory_get(ctx, "memory", 6, &mem)) return false;
    const data = h.c.wasmtime_memory_data(ctx, mem.?) orelse return false;
    const size = h.c.wasmtime_memory_data_size(ctx, mem.?);
    if (ptr + bytes.len > size) return false;
    @memcpy(data[ptr..][0..bytes.len], bytes);
    return true;
}

// ============================================================================
// Phase 3: Core WASM 完整 Host Funcs
// ============================================================================
// Core 声明了 17 个 extern host funcs（env/plugin/dht/fs/content）。
// 原生壳把它们注册到 wasmtime linker，让 Core 能调用宿主能力。
//
// 设计原则：
//   - Core 的 host funcs 不持有全局状态（用 store userdata 指向状态）
//   - Core 还没真正跑起来（Phase 3b 才嵌入），先把 stub 写全能实例化

// ── env namespace ──

fn coreEnvNowMs(_: ?*anyopaque, _: ?*h.c.wasmtime_caller_t, _: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    results[0].kind = h.c.WASMTIME_I64;
    results[0].of.i64 = @intCast(std.time.milliTimestamp());
    return null;
}

fn coreEnvLog(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, _: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const level: u32 = @intCast(@as(i32, @intCast(args[0].of.i32)));
    const msg_ptr: u32 = @intCast(@as(i32, @intCast(args[1].of.i32)));
    const msg_len: u32 = @intCast(@as(i32, @intCast(args[2].of.i32)));
    const ctx = getBridgeCtx(caller) orelse return null;
    const msg = readWasmMem(caller, msg_ptr, msg_len);
    if (ctx.logFn) |lf| {
        lf(level, msg);
    } else {
        // fallback: 直接 stderr
        std.debug.print("[core:{}] {s}\n", .{ level, msg });
    }
    return null;
}

// ── outbox 唤醒信号 ──
// Core emitCmd() 调 outbox_notify() → host 设置原子标志
// 主循环 poll 前检查标志，有命令时立即返回（不等 100ms）
fn coreOutboxNotify(_: ?*anyopaque, _: ?*h.c.wasmtime_caller_t, _: [*c]const h.c.wasmtime_val_t, _: usize, _: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    // runtime.zig 的 g_outbox_wakeup 由 main.zig 主循环检查
    // 这里通过 @import 回引（避免循环依赖：host_bridge 已被 runtime import）
    @import("runtime.zig").g_outbox_wakeup.store(true, .release);
    return null;
}

// ── plugin namespace ──

fn corePluginSpawn(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const name_ptr: u32 = @intCast(args[0].of.i32);
    const name_len: u32 = @intCast(args[1].of.i32);
    const cfg_ptr: u32 = @intCast(args[2].of.i32);
    const cfg_len: u32 = @intCast(args[3].of.i32);
    const bytes_ptr: u32 = @intCast(args[4].of.i32);
    const bytes_len: u32 = @intCast(args[5].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const name = readWasmMem(caller, name_ptr, name_len);
    const cfg = readWasmMem(caller, cfg_ptr, cfg_len);
    const bytes = if (bytes_len > 0) readWasmMem(caller, bytes_ptr, bytes_len) else "";
    results[0].of.i32 = if (bridge.plugin.spawn) |cb| cb(name, cfg, bytes) else -1;
    return null;
}

fn corePluginSpawnFromHash(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const name_ptr: u32 = @intCast(args[0].of.i32);
    const name_len: u32 = @intCast(args[1].of.i32);
    const cfg_ptr: u32 = @intCast(args[2].of.i32);
    const cfg_len: u32 = @intCast(args[3].of.i32);
    const hash_ptr: u32 = @intCast(args[4].of.i32);
    const hash_len: u32 = @intCast(args[5].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const name = readWasmMem(caller, name_ptr, name_len);
    const cfg = readWasmMem(caller, cfg_ptr, cfg_len);
    const hash = readWasmMem(caller, hash_ptr, hash_len);
    results[0].of.i32 = if (bridge.plugin.spawn_from_hash) |cb| cb(name, cfg, hash) else -1;
    return null;
}

fn corePluginCancel(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const handle: u32 = @intCast(args[0].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    results[0].of.i32 = if (bridge.plugin.plugin_cancel) |cb| cb(handle) else -1;
    return null;
}

fn corePluginPause(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const handle: u32 = @intCast(args[0].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    results[0].of.i32 = if (bridge.plugin.plugin_pause) |cb| cb(handle) else -1;
    return null;
}

fn corePluginResume(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const handle: u32 = @intCast(args[0].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    results[0].of.i32 = if (bridge.plugin.plugin_resume) |cb| cb(handle) else -1;
    return null;
}

fn corePluginUnload(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const handle: u32 = @intCast(args[0].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    results[0].of.i32 = if (bridge.plugin.plugin_unload) |cb| cb(handle) else -1;
    return null;
}

fn corePluginRespawn(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const handle: u32 = @intCast(args[0].of.i32);
    const cfg_ptr: u32 = @intCast(args[1].of.i32);
    const cfg_len: u32 = @intCast(args[2].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const cfg = readWasmMem(caller, cfg_ptr, cfg_len);
    results[0].of.i32 = if (bridge.plugin.respawn) |cb| cb(handle, cfg) else -1;
    return null;
}

fn corePluginState(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    _ = args;
    _ = caller;
    // plugin_state 在 Core.zig 里签名是 plugin_state(handle, state_out) i32
    // Phase 5: 简化返回，state JSON 由 plugin_info 提供
    results[0].of.i32 = -1;
    return null;
}

fn corePluginInfo(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const handle: u32 = @intCast(args[0].of.i32);
    const resp_ptr: u32 = @intCast(args[1].of.i32);
    const resp_cap: u32 = @intCast(args[2].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const resp_buf = safeWasmBuf(bridge, resp_ptr, resp_cap) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    results[0].of.i32 = if (bridge.plugin.info) |cb| cb(handle, resp_buf) else -1;
    return null;
}

fn corePluginListActive(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const resp_ptr: u32 = @intCast(args[0].of.i32);
    const resp_cap: u32 = @intCast(args[1].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const resp_buf = safeWasmBuf(bridge, resp_ptr, resp_cap) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    results[0].of.i32 = if (bridge.plugin.list_active) |cb| cb(resp_buf) else -1;
    return null;
}

// ── DHT namespace ──

fn coreDhtGet(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const key_ptr: u32 = @intCast(args[0].of.i32);
    const key_len: u32 = @intCast(args[1].of.i32);
    const resp_ptr: u32 = @intCast(args[2].of.i32);
    const resp_cap: u32 = @intCast(args[3].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const key = readWasmMem(caller, key_ptr, key_len);
    const resp_buf = safeWasmBuf(bridge, resp_ptr, resp_cap) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    results[0].of.i32 = if (bridge.dht.get) |cb| cb(bridge.allocator, key, resp_buf) else -1;
    return null;
}

fn coreDhtPut(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const key_ptr: u32 = @intCast(args[0].of.i32);
    const key_len: u32 = @intCast(args[1].of.i32);
    const val_ptr: u32 = @intCast(args[2].of.i32);
    const val_len: u32 = @intCast(args[3].of.i32);
    const owner_ptr: u32 = @intCast(args[4].of.i32);
    const owner_len: u32 = @intCast(args[5].of.i32);
    const permission: u8 = @intCast(args[6].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const key = readWasmMem(caller, key_ptr, key_len);
    const value = readWasmMem(caller, val_ptr, val_len);
    const owner = readWasmMem(caller, owner_ptr, owner_len);
    results[0].of.i32 = if (bridge.dht.put) |cb| cb(bridge.allocator, key, value, owner, permission) else -1;
    return null;
}

fn coreDhtNodeInfo(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const resp_ptr: u32 = @intCast(args[0].of.i32);
    const resp_cap: u32 = @intCast(args[1].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const resp_buf = safeWasmBuf(bridge, resp_ptr, resp_cap) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    results[0].of.i32 = if (bridge.dht.node_info) |cb| cb(bridge.allocator, resp_buf) else -1;
    return null;
}

fn coreDhtSidecarReady(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, _: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = 0;
        return null;
    };
    results[0].of.i32 = if (bridge.dht.sidecar_ready) |cb| @intFromBool(cb()) else @intFromBool(bridge.sidecar_ready);
    return null;
}

// ── FS namespace（白名单目录沙箱）─────────────────────
// Core 只能访问 wasm-cache/ 和 p2p_data/ 下的相对路径。
// 禁止包含 ".." 路径穿越。

const fs_allowed_dirs = [_][]const u8{ "wasm-cache/", "p2p_data/" };

/// 检查路径是否安全——必须以允许目录开头，不能含 ".."
fn fsPathSafe(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    for (fs_allowed_dirs) |dir| {
        if (std.mem.startsWith(u8, path, dir)) return true;
    }
    return false;
}

fn coreFsRead(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const path_ptr: u32 = @intCast(args[0].of.i32);
    const path_len: u32 = @intCast(args[1].of.i32);
    const buf_ptr: u32 = @intCast(args[2].of.i32);
    const buf_cap: u32 = @intCast(args[3].of.i32);
    results[0].of.i32 = -1;
    const bridge = getBridgeCtx(caller) orelse return null;
    const path = readWasmMem(caller, path_ptr, path_len);
    if (!fsPathSafe(path)) return null;
    const file = std.fs.cwd().openFile(path, .{}) catch return null;
    defer file.close();
    const buf = safeWasmBuf(bridge, buf_ptr, buf_cap) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const n = file.readAll(buf) catch return null;
    results[0].of.i32 = @intCast(n);
    return null;
}

fn coreFsWrite(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const path_ptr: u32 = @intCast(args[0].of.i32);
    const path_len: u32 = @intCast(args[1].of.i32);
    const data_ptr: u32 = @intCast(args[2].of.i32);
    const data_len: u32 = @intCast(args[3].of.i32);
    results[0].of.i32 = -1;
    const path = readWasmMem(caller, path_ptr, path_len);
    if (!fsPathSafe(path)) return null;
    const data = readWasmMem(caller, data_ptr, data_len);
    const file = std.fs.cwd().createFile(path, .{}) catch return null;
    defer file.close();
    _ = file.writeAll(data) catch return null;
    results[0].of.i32 = @intCast(data.len);
    return null;
}

fn coreFsExists(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const path_ptr: u32 = @intCast(args[0].of.i32);
    const path_len: u32 = @intCast(args[1].of.i32);
    results[0].of.i32 = 0;
    const path = readWasmMem(caller, path_ptr, path_len);
    if (!fsPathSafe(path)) return null;
    const file = std.fs.cwd().openFile(path, .{}) catch return null;
    file.close();
    results[0].of.i32 = 1;
    return null;
}

fn coreFsDelete(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const path_ptr: u32 = @intCast(args[0].of.i32);
    const path_len: u32 = @intCast(args[1].of.i32);
    results[0].of.i32 = 0;
    const path = readWasmMem(caller, path_ptr, path_len);
    if (!fsPathSafe(path)) return null;
    std.fs.cwd().deleteFile(path) catch return null;
    results[0].of.i32 = 1;
    return null;
}

fn coreFsListDir(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const path_ptr: u32 = @intCast(args[0].of.i32);
    const path_len: u32 = @intCast(args[1].of.i32);
    const buf_ptr: u32 = @intCast(args[2].of.i32);
    const buf_cap: u32 = @intCast(args[3].of.i32);
    results[0].of.i32 = -1;
    const bridge = getBridgeCtx(caller) orelse return null;
    const path = readWasmMem(caller, path_ptr, path_len);
    if (!fsPathSafe(path)) return null;
    var dir = std.fs.cwd().openDir(path, .{ .iterate = true }) catch return null;
    defer dir.close();
    // 写入 JSON 数组格式: ["name1","name2",...]
    var out = safeWasmBuf(bridge, buf_ptr, buf_cap) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    var pos: usize = 0;
    const sep = [_]u8{','};
    const open = [_]u8{'['};
    const close = [_]u8{']'};
    if (pos < out.len) {
        out[pos] = open[0];
        pos += 1;
    }
    var iter = dir.iterate();
    var first = true;
    while (iter.next() catch null) |entry| {
        if (!first) {
            if (pos + sep.len < out.len) {
                @memcpy(out[pos..][0..sep.len], &sep);
                pos += sep.len;
            } else break;
        }
        first = false;
        const name = entry.name;
        const quoted = std.fmt.allocPrint(bridge.allocator, "\"{s}\"", .{name}) catch continue;
        defer bridge.allocator.free(quoted);
        if (pos + quoted.len < out.len) {
            @memcpy(out[pos..][0..quoted.len], quoted);
            pos += quoted.len;
        } else break;
    }
    if (pos < out.len) {
        out[pos] = close[0];
        pos += 1;
    }
    results[0].of.i32 = @intCast(pos);
    return null;
}

// ── content namespace ──

fn coreContentHash(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, _: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const input_ptr: u32 = @intCast(args[0].of.i32);
    const input_len: u32 = @intCast(args[1].of.i32);
    const out_ptr: u32 = @intCast(args[2].of.i32);
    const bridge = getBridgeCtx(caller) orelse return null;
    const input = readWasmMem(caller, input_ptr, input_len);
    // hash 输出固定 64 hex 字符
    const out_buf = safeWasmBuf(bridge, out_ptr, 64) orelse return null;
    if (bridge.content.hash) |cb| {
        _ = cb(input, out_buf);
    }
    return null;
}

fn coreContentPublish(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const key_ptr: u32 = @intCast(args[0].of.i32);
    const key_len: u32 = @intCast(args[1].of.i32);
    const val_ptr: u32 = @intCast(args[2].of.i32);
    const val_len: u32 = @intCast(args[3].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const key = readWasmMem(caller, key_ptr, key_len);
    const value = readWasmMem(caller, val_ptr, val_len);
    results[0].of.i32 = if (bridge.content.publish) |cb| cb(bridge.allocator, key, value) else -1;
    return null;
}

fn coreContentFetch(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const key_ptr: u32 = @intCast(args[0].of.i32);
    const key_len: u32 = @intCast(args[1].of.i32);
    const resp_ptr: u32 = @intCast(args[2].of.i32);
    const resp_cap: u32 = @intCast(args[3].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    const key = readWasmMem(caller, key_ptr, key_len);
    const resp_buf = safeWasmBuf(bridge, resp_ptr, resp_cap) orelse {
        results[0].of.i32 = -1;
        return null;
    };
    results[0].of.i32 = if (bridge.content.fetch) |cb| cb(bridge.allocator, key, resp_buf) else -1;
    return null;
}

fn coreContentCacheCheck(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const hash_ptr: u32 = @intCast(args[0].of.i32);
    const hash_len: u32 = @intCast(args[1].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = 0;
        return null;
    };
    const hash = readWasmMem(caller, hash_ptr, hash_len);
    results[0].of.i32 = if (bridge.content.cache_check) |cb| cb(hash) else 0;
    return null;
}

fn coreContentFetchSave(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const key_ptr: u32 = @intCast(args[0].of.i32);
    const key_len: u32 = @intCast(args[1].of.i32);
    const hash_ptr: u32 = @intCast(args[2].of.i32);
    const hash_len: u32 = @intCast(args[3].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = 0;
        return null;
    };
    const key = readWasmMem(caller, key_ptr, key_len);
    const hash = readWasmMem(caller, hash_ptr, hash_len);
    results[0].of.i32 = if (bridge.content.fetch_save) |cb| cb(bridge.allocator, key, hash) else 0;
    return null;
}

fn coreContentCacheList(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const buf_ptr: u32 = @intCast(args[0].of.i32);
    const buf_cap: u32 = @intCast(args[1].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = 0;
        return null;
    };
    const buf = safeWasmBuf(bridge, buf_ptr, buf_cap) orelse {
        results[0].of.i32 = 0;
        return null;
    };
    results[0].of.i32 = if (bridge.content.cache_list) |cb| cb(buf) else 0;
    return null;
}

fn coreContentCacheClear(_: ?*anyopaque, _caller: ?*h.c.wasmtime_caller_t, _args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    _ = _caller;
    _ = _args;
    results[0].of.i32 = 0;
    return null;
}

// ── host snapshot namespace ──
// host_snapshot(buf_off: i32, buf_cap: i32) → i32  写入长度
fn coreHostSnapshot(_: ?*anyopaque, caller: ?*h.c.wasmtime_caller_t, args: [*c]const h.c.wasmtime_val_t, _: usize, results: [*c]h.c.wasmtime_val_t, _: usize) callconv(.C) ?*h.Trap {
    const buf_ptr: u32 = @intCast(args[0].of.i32);
    const buf_cap: u32 = @intCast(args[1].of.i32);
    const bridge = getBridgeCtx(caller) orelse {
        results[0].of.i32 = 0;
        return null;
    };
    const buf = safeWasmBuf(bridge, buf_ptr, buf_cap) orelse {
        results[0].of.i32 = 0;
        return null;
    };
    const n = snap.snapshot(buf);
    results[0].of.i32 = @intCast(n);
    return null;
}

// ============================================================================
// registerCoreHostFuncs — 完整 Core host func 注册
// ============================================================================

pub fn registerCoreHostFuncs(linker: *h.Linker) void {
    // ── env namespace ──
    // env_now_ms() → i64
    {
        var p: h.c.wasm_valtype_vec_t = undefined;
        var r: h.c.wasm_valtype_vec_t = undefined;
        h.c.wasm_valtype_vec_new_empty(&p);
        const vt = h.c.wasm_valtype_new(h.c.WASMTIME_I64) orelse @panic("vt");
        const arr = [_]*h.c.wasm_valtype_t{vt};
        h.c.wasm_valtype_vec_new(&r, 1, &arr[0]);
        const ty = h.c.wasm_functype_new(&p, &r) orelse @panic("ft");
        _ = h.c.wasmtime_linker_define_func(linker, "env", 3, "env_now_ms", 10, ty, @ptrCast(&coreEnvNowMs), null, null);
        h.c.wasm_functype_delete(ty);
    }
    // env_log(level: u32, msg_ptr: i32, msg_len: u32) → void
    {
        var p: h.c.wasm_valtype_vec_t = undefined;
        var r: h.c.wasm_valtype_vec_t = undefined;
        const vs: [3]*h.c.wasm_valtype_t = .{
            h.c.wasm_valtype_new(h.c.WASMTIME_I32) orelse @panic("vt"),
            h.c.wasm_valtype_new(h.c.WASMTIME_I32) orelse @panic("vt"),
            h.c.wasm_valtype_new(h.c.WASMTIME_I32) orelse @panic("vt"),
        };
        h.c.wasm_valtype_vec_new(&p, 3, &vs[0]);
        h.c.wasm_valtype_vec_new_empty(&r);
        const ty = h.c.wasm_functype_new(&p, &r) orelse @panic("ft");
        _ = h.c.wasmtime_linker_define_func(linker, "env", 3, "env_log", 7, ty, @ptrCast(&coreEnvLog), null, null);
        h.c.wasm_functype_delete(ty);
    }
    // outbox_notify() → void — Core emitCmd 后通知 host 立即 poll
    {
        var p: h.c.wasm_valtype_vec_t = undefined;
        var r: h.c.wasm_valtype_vec_t = undefined;
        h.c.wasm_valtype_vec_new_empty(&p);
        h.c.wasm_valtype_vec_new_empty(&r);
        const ty = h.c.wasm_functype_new(&p, &r) orelse @panic("ft");
        _ = h.c.wasmtime_linker_define_func(linker, "env", 3, "outbox_notify", 13, ty, @ptrCast(&coreOutboxNotify), null, null);
        h.c.wasm_functype_delete(ty);
    }

    // ── plugin namespace — 所有 plugin_* 返回 i32 ──
    register1R(linker, "env", "plugin_spawn", @ptrCast(&corePluginSpawn), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "plugin_spawn_from_hash", @ptrCast(&corePluginSpawnFromHash), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "plugin_cancel", @ptrCast(&corePluginCancel), &.{h.c.WASMTIME_I32}, h.c.WASMTIME_I32);
    register1R(linker, "env", "plugin_pause", @ptrCast(&corePluginPause), &.{h.c.WASMTIME_I32}, h.c.WASMTIME_I32);
    register1R(linker, "env", "plugin_resume", @ptrCast(&corePluginResume), &.{h.c.WASMTIME_I32}, h.c.WASMTIME_I32);
    register1R(linker, "env", "plugin_unload", @ptrCast(&corePluginUnload), &.{h.c.WASMTIME_I32}, h.c.WASMTIME_I32);
    register1R(linker, "env", "plugin_respawn", @ptrCast(&corePluginRespawn), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "plugin_state", @ptrCast(&corePluginState), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "plugin_info", @ptrCast(&corePluginInfo), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "plugin_list_active", @ptrCast(&corePluginListActive), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);

    // ── DHT namespace ──
    register1R(linker, "env", "dht_get", @ptrCast(&coreDhtGet), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "dht_put", @ptrCast(&coreDhtPut), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "dht_node_info", @ptrCast(&coreDhtNodeInfo), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register0R(linker, "env", "dht_sidecar_ready", @ptrCast(&coreDhtSidecarReady), h.c.WASMTIME_I32);

    // ── FS namespace ──
    register1R(linker, "env", "fs_read", @ptrCast(&coreFsRead), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "fs_write", @ptrCast(&coreFsWrite), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "fs_exists", @ptrCast(&coreFsExists), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "fs_delete", @ptrCast(&coreFsDelete), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "fs_list_dir", @ptrCast(&coreFsListDir), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);

    // ── content namespace ──
    register1R(linker, "env", "content_hash", @ptrCast(&coreContentHash), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, null); // void return
    register1R(linker, "env", "content_publish", @ptrCast(&coreContentPublish), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "content_fetch", @ptrCast(&coreContentFetch), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "content_fetch_save", @ptrCast(&coreContentFetchSave), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "content_cache_check", @ptrCast(&coreContentCacheCheck), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "content_cache_list", @ptrCast(&coreContentCacheList), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
    register1R(linker, "env", "content_cache_clear", @ptrCast(&coreContentCacheClear), &.{}, h.c.WASMTIME_I32);

    // ── host snapshot ──
    register1R(linker, "env", "host_snapshot", @ptrCast(&coreHostSnapshot), &.{ h.c.WASMTIME_I32, h.c.WASMTIME_I32 }, h.c.WASMTIME_I32);
}

// ── helper: 注册 0 params / 1 result ──
fn register0R(linker: *h.Linker, ns: []const u8, name: []const u8, cb: h.c.wasmtime_func_callback_t, result_kind: u8) void {
    var p: h.c.wasm_valtype_vec_t = undefined;
    var r: h.c.wasm_valtype_vec_t = undefined;
    h.c.wasm_valtype_vec_new_empty(&p);
    const vt = h.c.wasm_valtype_new(result_kind) orelse @panic("vt");
    const arr = [_]*h.c.wasm_valtype_t{vt};
    h.c.wasm_valtype_vec_new(&r, 1, &arr[0]);
    const ty = h.c.wasm_functype_new(&p, &r) orelse @panic("ft");
    const err = h.c.wasmtime_linker_define_func(linker, ns.ptr, ns.len, name.ptr, name.len, ty, cb, null, null);
    if (err != null) {
        var msg: h.c.wasm_byte_vec_t = undefined;
        h.c.wasmtime_error_message(err, &msg);
        const m = msg.data orelse null;
        std.debug.print("[core] linker define {s}::{s} FAILED\n", .{ ns, name });
        if (m) |ptr| std.debug.print("  msg: {s}\n", .{ptr[0..msg.size]});
    }
    h.c.wasm_functype_delete(ty);
}

// ── helper: 注册 N params / 1 result ──
fn register1R(linker: *h.Linker, ns: []const u8, name: []const u8, cb: h.c.wasmtime_func_callback_t, param_kinds: []const u8, result_kind: ?u8) void {
    var p: h.c.wasm_valtype_vec_t = undefined;
    var r: h.c.wasm_valtype_vec_t = undefined;
    const max_params: usize = 8;
    var vs: [max_params]*h.c.wasm_valtype_t = undefined;
    for (param_kinds, 0..) |k, i| {
        vs[i] = h.c.wasm_valtype_new(k) orelse @panic("vt");
    }
    h.c.wasm_valtype_vec_new(&p, param_kinds.len, &vs[0]);

    if (result_kind) |rk| {
        const vt = h.c.wasm_valtype_new(rk) orelse @panic("vt");
        const arr = [_]*h.c.wasm_valtype_t{vt};
        h.c.wasm_valtype_vec_new(&r, 1, &arr[0]);
    } else {
        h.c.wasm_valtype_vec_new_empty(&r);
    }
    const ty = h.c.wasm_functype_new(&p, &r) orelse @panic("ft");
    const err = h.c.wasmtime_linker_define_func(linker, ns.ptr, ns.len, name.ptr, name.len, ty, cb, null, null);
    if (err != null) {
        var msg: h.c.wasm_byte_vec_t = undefined;
        h.c.wasmtime_error_message(err, &msg);
        const m = msg.data orelse null;
        std.debug.print("[core] linker define {s}::{s} FAILED\n", .{ ns, name });
        if (m) |ptr| std.debug.print("  msg: {s}\n", .{ptr[0..msg.size]});
    }
    h.c.wasm_functype_delete(ty);
}
