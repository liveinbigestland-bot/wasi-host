/// Core Host Bridge Context — 纯 vtable，零 Discovery/PM 依赖
///
/// host_bridge.zig 里的 callback 通过 wasmtime caller → context → userdata
/// 拿到这个 struct，然后调对应的 vtable 函数。
///
/// main.zig（唯一有 Discovery/PluginManager import 的地方）
/// 负责在 CoreInstance.init 前填好 vtable。
const std = @import("std");

/// log level 常量（和 Core 里定义的对齐）
pub const LogLevel = enum(u32) { debug = 0, info = 1, warn = 2, err = 3 };

pub const DhtVTable = struct {
    /// dht_get: 从 DHT 拿 key，写入 resp_buf（WASM memory）。返回实际写入字节数，-1 表示未找到或错误
    get: ?*const fn (alloc: std.mem.Allocator, key: []const u8, resp_buf: []u8) i32 = null,
    /// dht_put: 写入 DHT。返回 1=成功 0=失败
    put: ?*const fn (alloc: std.mem.Allocator, key: []const u8, value: []const u8, owner: []const u8, permission: u8) i32 = null,
    /// dht_node_info: 写入当前节点 JSON 信息到 resp_buf。返回写入字节数
    node_info: ?*const fn (alloc: std.mem.Allocator, resp_buf: []u8) i32 = null,
    /// dht_sidecar_ready: sidecar 是否 ready
    sidecar_ready: ?*const fn () bool = null,
};

pub const PluginVTable = struct {
    /// plugin_spawn: 启动插件实例。bytes_len>0 → PM.startFromBytes；bytes_len=0 → 从文件按 name 加载。返回 handle (>0)，-1 表示失败
    spawn: ?*const fn (name: []const u8, cfg: []const u8, bytes: []const u8) i32 = null,
    /// plugin_spawn_from_hash: 只传 name + cfg + hash，host 自己从 wasm-cache/<hash>.wasm 读字节码 spawn。返回 handle
    spawn_from_hash: ?*const fn (name: []const u8, cfg: []const u8, hash_hex: []const u8) i32 = null,
    plugin_cancel: ?*const fn (handle: u32) i32 = null,
    plugin_pause: ?*const fn (handle: u32) i32 = null,
    plugin_resume: ?*const fn (handle: u32) i32 = null,
    plugin_unload: ?*const fn (handle: u32) i32 = null,
    /// plugin_respawn: 重启已完成/失败的插件。先 unload 再 spawn（从原 name 重新加载）
    respawn: ?*const fn (handle: u32, cfg: []const u8) i32 = null,
    /// plugin_state: 写入插件状态 JSON 到 resp_buf
    state: ?*const fn (handle: u32, resp_buf: []u8) i32 = null,
    /// plugin_info: 写入插件详情 JSON
    info: ?*const fn (handle: u32, resp_buf: []u8) i32 = null,
    /// plugin_list_active: 写入活动插件列表 JSON 数组
    list_active: ?*const fn (resp_buf: []u8) i32 = null,
};

pub const ContentVTable = struct {
    /// content_hash: 对 input 做 SHA256，hex 写入 out。返回 hex 长度（64）
    hash: ?*const fn (input: []const u8, out: []u8) i32 = null,
    /// content_publish: 发布字节码到 DHT
    publish: ?*const fn (alloc: std.mem.Allocator, key: []const u8, value: []const u8) i32 = null,
    /// content_fetch: 从 DHT 拉取，写入 resp_buf（Core scratch 路径）
    fetch: ?*const fn (alloc: std.mem.Allocator, key: []const u8, resp_buf: []u8) i32 = null,
    /// content_fetch_save: host 内部从 DHT 流式拉取 wasm + 直接写 wasm-cache/<hash>.wasm
    /// 全程不碰 Core scratch，Core 只传 dht_key + hash（各 64B）。返回 1=成功 0=失败
    fetch_save: ?*const fn (alloc: std.mem.Allocator, dht_key: []const u8, hash_hex: []const u8) i32 = null,
    /// content_cache_check: 本地缓存里是否有这个 hash
    cache_check: ?*const fn (hash_hex: []const u8) i32 = null,
    /// content_cache_save: 把 bytes 写入本地缓存 wasm-cache/<hex>.wasm。返回 1=成功
    cache_save: ?*const fn (hash_hex: []const u8, bytes: []const u8) i32 = null,
    /// content_cache_list: 列出 wasm-cache 目录下所有 .wasm 文件，写入 buf 为 JSON 数组。返回写入字节数
    cache_list: ?*const fn (buf: []u8) i32 = null,
    /// content_cache_clear: 清空 wasm-cache 目录。返回 1=成功
    cache_clear: ?*const fn () i32 = null,
};

/// HostBridgeContext — 通过 store userdata 传给 Core host funcs 的回调表
pub const HostBridgeContext = struct {
    allocator: std.mem.Allocator,

    // ── WASM memory 快路径 ──
    mem_base: [*]u8 = undefined,
    mem_size: usize = 0,

    // ── vtable（main.zig 填好，host_bridge.zig 里的 callback 直接调）──
    dht: DhtVTable = .{},
    plugin: PluginVTable = .{},
    content: ContentVTable = .{},

    // ── Discovery/PM 原始指针（可选，vtable 优先）──
    discovery_ptr: ?*anyopaque = null,
    pm_ptr: ?*anyopaque = null,
    sidecar_ready: bool = false,

    // ── 日志回调 ──
    logFn: ?*const fn (level: u32, msg: []const u8) void = null,
};
