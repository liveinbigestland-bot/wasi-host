/// P2P 宿主函数 — Phase 1 占位
///
/// Phase 1: wasm3 → wasmtime runtime 替换，host func 注册后续处理（Phase 2）。
/// 这里保留函数签名，去掉 wasm3 依赖，避免编译错误。
///
/// Phase 2 实现方向：
///   - 用 wasmtime_linker_define_func 注册 host_dht_get/put/node_info
///   - 通过 wasmtime_store_userdata / context userdata 注入 Discovery 指针
///   - 用 wasmtime_context_memory_get 读写 WASM 线性内存
const std = @import("std");

// wasm3 @cImport 已移除 —— Phase 1 用 wasmtime linker 注册 host functions

const discovery_mod = @import("../p2p/discovery.zig");
const Discovery = discovery_mod.Discovery;
const meta_types = @import("../p2p/metadata/types.zig");
const Permission = meta_types.Permission;

// ── Phase 1: stub — 保留旧的 wasm3 M3RawCall 签名以兼容未来可能的回滚 ────
// 这些函数目前不会被调用（launchPlugin 里的 m3_LinkRawFunction 已注释）。
// 新的 wasmtime 版本将在 Phase 2 实现。

/// Phase 1: 返回 0（未找到）—— 真正实现见 Phase 2 TODO
pub fn host_dht_get(_: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    if (sp) |s| @as(*i32, @ptrCast(@alignCast(s))).* = 0;
    return null;
}

/// Phase 1: 返回 1（错误）—— 真正实现见 Phase 2 TODO
pub fn host_dht_put(_: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    if (sp) |s| @as(*i32, @ptrCast(@alignCast(s))).* = 1;
    return null;
}

/// Phase 1: 返回 0（无数据）—— 真正实现见 Phase 2 TODO
pub fn host_node_info(_: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    if (sp) |s| @as(*i32, @ptrCast(@alignCast(s))).* = 0;
    return null;
}

// Phase 2 实现参考（伪代码）：
//
// fn getDiscoveryFromContext(ctx: *h.Context) ?*Discovery {
//     const ud = h.c.wasmtime_context_userdata(ctx);
//     if (ud) |u| return @as(*Discovery, @ptrCast(@alignCast(u)));
//     return null;
// }
//
// fn readWasmMem(ctx: *h.Context, ptr: u32, len: u32) []const u8 {
//     var mem: ?*h.Memory = null;
//     if (!h.c.wasmtime_context_memory_get(ctx, "memory", 6, &mem)) return "";
//     const data = h.c.wasmtime_memory_data(ctx, mem.?) orelse return "";
//     const size = h.c.wasmtime_memory_data_size(ctx, mem.?);
//     if (ptr + len > size) return "";
//     return data[ptr .. ptr + len];
// }
