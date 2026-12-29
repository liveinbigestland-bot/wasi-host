/// Core WASM — 可热更新的插件运行时核心
///
/// 所有 host func 通过 **纯 i32 offset** 传参（避开 wasmtime many pointer bug）
/// Core 导出给原生壳用 wasm32 指针，Core 调 host func 用 i32 offset
///
/// Core 导出函数（原生壳调用，Core 侧用 wasm32 指针类型）：
///   core_init      (config_ptr, config_len)             → i32
///   core_control   (action_ptr, action_len,             → i32  返回 response_len
///                   params_ptr, params_len,
///                   resp_ptr,  resp_cap)
///   core_tick      ()                                    → void
///   core_deinit    ()                                    → void
///   main           ()                                    → void
///
/// Core 导入函数（Core 调用，全部 i32 offset）：
///   env_log(level, msg_off, msg_len)
///   plugin_spawn/cancel/pause/resume/unload/state/info/list_active  — i32 in/out
///   dht_get/put/node_info/sidecar_ready
///   fs_read/write/exists/list_dir
///   content_hash/publish/fetch/cache_check
const std = @import("std");

// ============================================================================
// Host API Declarations — 全部 i32 offset 版本（和 host_bridge 注册一致）
// ============================================================================

extern fn env_now_ms() i64;
extern fn env_log(level: i32, msg_off: i32, msg_len: i32) void;
extern fn outbox_notify() void;

extern fn plugin_spawn(name_off: i32, name_len: i32, cfg_off: i32, cfg_len: i32, bytes_off: i32, bytes_len: i32) i32;
extern fn plugin_spawn_from_hash(name_off: i32, name_len: i32, cfg_off: i32, cfg_len: i32, hex_off: i32, hex_len: i32) i32;
extern fn plugin_cancel(handle: i32) i32;
extern fn plugin_pause(handle: i32) i32;
extern fn plugin_resume(handle: i32) i32;
extern fn plugin_unload(handle: i32) i32;
extern fn plugin_respawn(handle: i32, cfg_off: i32, cfg_len: i32) i32;
extern fn plugin_state(handle: i32, state_off: i32) i32;
extern fn plugin_info(handle: i32, buf_off: i32, buf_cap: i32) i32;
extern fn plugin_list_active(buf_off: i32, buf_cap: i32) i32;

extern fn dht_get(key_off: i32, key_len: i32, buf_off: i32, buf_cap: i32) i32;
extern fn dht_put(key_off: i32, key_len: i32, val_off: i32, val_len: i32, owner_off: i32, owner_len: i32, perm: i32) i32;
extern fn dht_node_info(buf_off: i32, buf_cap: i32) i32;
extern fn dht_sidecar_ready() i32;

extern fn fs_read(path_off: i32, path_len: i32, buf_off: i32, buf_cap: i32) i32;
extern fn fs_write(path_off: i32, path_len: i32, data_off: i32, data_len: i32) i32;
extern fn fs_exists(path_off: i32, path_len: i32) i32;
extern fn fs_delete(path_off: i32, path_len: i32) i32;
extern fn fs_list_dir(path_off: i32, path_len: i32, buf_off: i32, buf_cap: i32) i32;

extern fn content_hash(bytes_off: i32, bytes_len: i32, hex_off: i32) void;
extern fn content_publish(key_off: i32, key_len: i32, val_off: i32, val_len: i32) i32;
extern fn content_fetch(key_off: i32, key_len: i32, buf_off: i32, buf_cap: i32) i32;
extern fn content_fetch_save(key_off: i32, key_len: i32, hex_off: i32, hex_len: i32) i32;
extern fn content_cache_check(hex_off: i32, hex_len: i32) i32;
extern fn content_cache_list(buf_off: i32, buf_cap: i32) i32;
extern fn content_cache_clear() i32;

/// 宿主资源快照（跨平台 hw/sw/compute/net/gpu）。写入 buf，返回长度，0=失败
extern fn host_snapshot(buf_off: i32, buf_cap: i32) i32;

// 日志级别
const LOG_DEBUG: i32 = 0;
const LOG_INFO: i32 = 1;
const LOG_WARN: i32 = 2;
const LOG_ERROR: i32 = 3;

// ============================================================================
// Core 内部状态
// ============================================================================

var g_initialized: bool = false;
var g_commands_ready: bool = false;
var g_tick_count: u64 = 0;
var g_last_tick_ms: i64 = 0;
var g_hotreload_triggered: bool = false; // 防止重复触发热加载
var g_demo_hotreload_enabled: bool = false; // config "hotreload_demo":true 时启用生产启动时的 demo
var g_reload_hex_index: u32 = 0; // registry 遍历下标
var g_state_change_count: u64 = 0; // pollPM 检测到的状态变化总数；metrics 沿用 "events" 键保持兼容
var g_respawn_total: u32 = 0; // 累计 respawn 次数
var g_unload_total: u32 = 0; // 累计 unload 次数
var g_last_heartbeat_ms: i64 = 0; // Core 更新的心跳时间戳（原生壳可以读）
var g_last_discover_ms: i64 = 0; // 上次 discoverPeerRegistry 触发时间（毫秒）
var g_discover_running: bool = false; // discover 正在执行，防止重入
var g_last_publish_ms: i64 = 0; // 上次 registry publish 时间（毫秒）

// Core 自主 PM 轮询状态
const MAX_PM_TRACKED = 128;
var g_seen_states: [MAX_PM_TRACKED]u8 = undefined; // handle→state_code 映射
var g_pm_poll_last_ms: i64 = 0; // 上次 pollPM 时间
var g_sidecar_ready_seen: bool = false; // sidecar_ready 上一次看到的状态
var g_sidecar_ready_triggered: bool = false; // sidecar_ready 已触发过 publish/discover（只触发一次）

// Phase 33: manifest 加载标记 — 原生壳 sidecar_ready 后写 wasm-cache/plugins.manifest
// Core 自主读 manifest 替代 coreControl("register_local_plugins")
var g_manifest_loaded: bool = false;

// Phase 35: DHT 拓扑变化追踪 — 替代已删除的 on_event type 2/3 (new_node/dht_change)
// Core 每 5s 调 dht_node_info 自己对比，无需原生壳推事件
var g_last_routing_peers: i32 = -1; // -1 = 尚未采样
var g_last_store_count: i32 = -1;
var g_topology_poll_last_ms: i64 = 0;

// Phase 36: metrics 自动 emit — Core 每 15s 自报，原生壳不再主动轮询
var g_last_metrics_emit_ms: i64 = 0;
const METRICS_EMIT_INTERVAL_MS: i64 = 15000;

// net 速率计算：上次快照的 rx/tx 累计值（-1 = 尚未采样）
var g_prev_rx_mb: i64 = -1;
var g_prev_tx_mb: i64 = -1;

// Phase 37: 原生控制面只入队，Core 统一执行 PM 写动作。
const CORE_INBOX_DIR = "wasm-cache/inbox";
const CORE_CMD_FILE_MAX = 1024;
const CORE_CMD_BATCH = 4;
const CORE_HASH_LEN = 64;
const CORE_NAME_MAX = 96;
const CORE_CFG_MAX = 192;
const MAX_PENDING_UPDATES = 4;
const UPDATE_WAIT_MS: i64 = 3000;

const PendingUpdate = struct {
    active: bool = false,
    cmd_id: u64 = 0,
    old_handle: u32 = 0,
    hash: [CORE_HASH_LEN]u8 = [_]u8{0} ** CORE_HASH_LEN,
    cfg: [CORE_CFG_MAX]u8 = [_]u8{0} ** CORE_CFG_MAX,
    cfg_len: u16 = 0,
    started_ms: i64 = 0,
};
var g_pending_updates: [MAX_PENDING_UPDATES]PendingUpdate = [_]PendingUpdate{.{}} ** MAX_PENDING_UPDATES;

// respawn 计数器: handle → 已 respawn 次数 (超过 3 次就放弃)
var g_respawn_counts: [64]u8 = undefined;
var g_respawn_handles: [64]u32 = undefined;
var g_respawn_count: usize = 0;

// Core → Native 命令 outbox: 环形缓冲区
// Core 侧 emitCmd() 写入 JSON，Native 侧 core_poll_cmd() 读走
// 每条命令格式: {"cmd":"xxx","payload":{...}}
const MAX_CMD_LEN = 1024; // Windows host_snapshot JSON 较大，384 不够
const MAX_CMD_COUNT = 16;
var g_cmd_buf: [MAX_CMD_COUNT][MAX_CMD_LEN]u8 = undefined;
var g_cmd_len: [MAX_CMD_COUNT]u16 = undefined; // 每条命令实际长度（u16 支持 >255）
var g_cmd_head: u8 = 0; // 下一个写入位置
var g_cmd_tail: u8 = 0; // 下一个读取位置

// 远端 peer_ids 列表（最多 8 个）
const MAX_PEERS = 8;
const MAX_PEER_ID_LEN = 64;
var g_peer_ids: [MAX_PEERS][MAX_PEER_ID_LEN]u8 = undefined;
var g_peer_id_lens: [MAX_PEERS]u8 = undefined;
var g_peer_id_count: u8 = 0;

// 本地插件 registry 缓存: Core 已知的插件 name → hash 映射
// 每次热加载成功后更新，用于版本冲突检测
const MAX_LOCAL_PLUGINS = 16;
const MAX_PLUGIN_NAME_LEN = 64;
const MAX_PLUGIN_HASH_LEN = 64;
var g_local_plugin_names: [MAX_LOCAL_PLUGINS][MAX_PLUGIN_NAME_LEN]u8 = undefined;
var g_local_plugin_name_lens: [MAX_LOCAL_PLUGINS]u8 = undefined;
var g_local_plugin_hashes: [MAX_LOCAL_PLUGINS][MAX_PLUGIN_HASH_LEN]u8 = undefined;
var g_local_plugin_hash_lens: [MAX_LOCAL_PLUGINS]u8 = undefined;
var g_local_plugin_handles: [MAX_LOCAL_PLUGINS]u32 = undefined;
var g_local_plugin_count: u8 = 0;

// 本地发布插件缓存: 原生壳内嵌/注册的插件，需要 publish 到 DHT registry
// 这些不是 Core 运行时 spawn 的，而是"我有什么插件"的清单
const MAX_PUBLISH_PLUGINS = 8;
var g_publish_names: [MAX_PUBLISH_PLUGINS][MAX_PLUGIN_NAME_LEN]u8 = undefined;
var g_publish_name_lens: [MAX_PUBLISH_PLUGINS]u8 = undefined;
var g_publish_hashes: [MAX_PUBLISH_PLUGINS][MAX_PLUGIN_HASH_LEN]u8 = undefined;
var g_publish_hash_lens: [MAX_PUBLISH_PLUGINS]u8 = undefined;
var g_publish_sizes: [MAX_PUBLISH_PLUGINS]u32 = undefined;
var g_publish_count: u8 = 0;

/// 记录一个本地插件: name + hash + handle
fn updateLocalPlugin(name: []const u8, hash: []const u8, handle: u32) void {
    // 先查是否已存在同名 → 更新
    var i: usize = 0;
    while (i < g_local_plugin_count) : (i += 1) {
        const existing_name = g_local_plugin_names[i][0..g_local_plugin_name_lens[i]];
        if (std.mem.eql(u8, existing_name, name)) {
            // 同名 → 更新 hash + handle
            if (hash.len <= MAX_PLUGIN_HASH_LEN) {
                @memcpy(g_local_plugin_hashes[i][0..hash.len], hash);
                g_local_plugin_hash_lens[i] = @intCast(hash.len);
            }
            g_local_plugin_handles[i] = handle;
            return;
        }
    }
    // 新插件 → 追加
    if (g_local_plugin_count < MAX_LOCAL_PLUGINS) {
        const idx = g_local_plugin_count;
        if (name.len <= MAX_PLUGIN_NAME_LEN) {
            @memcpy(g_local_plugin_names[idx][0..name.len], name);
            g_local_plugin_name_lens[idx] = @intCast(name.len);
        }
        if (hash.len <= MAX_PLUGIN_HASH_LEN) {
            @memcpy(g_local_plugin_hashes[idx][0..hash.len], hash);
            g_local_plugin_hash_lens[idx] = @intCast(hash.len);
        }
        g_local_plugin_handles[idx] = handle;
        g_local_plugin_count += 1;
    }
}

/// 查本地插件 hash — 用于版本对比
fn getLocalPluginHash(name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < g_local_plugin_count) : (i += 1) {
        const n = g_local_plugin_names[i][0..g_local_plugin_name_lens[i]];
        if (std.mem.eql(u8, n, name)) {
            return g_local_plugin_hashes[i][0..g_local_plugin_hash_lens[i]];
        }
    }
    return null;
}

/// 查本地插件 handle — 版本切换时 unload 旧实例
fn getLocalPluginHandle(name: []const u8) ?u32 {
    var i: usize = 0;
    while (i < g_local_plugin_count) : (i += 1) {
        const n = g_local_plugin_names[i][0..g_local_plugin_name_lens[i]];
        if (std.mem.eql(u8, n, name)) {
            return g_local_plugin_handles[i];
        }
    }
    return null;
}

/// 删除本地插件缓存条目
fn removeLocalPlugin(name: []const u8) void {
    var i: usize = 0;
    while (i < g_local_plugin_count) : (i += 1) {
        const n = g_local_plugin_names[i][0..g_local_plugin_name_lens[i]];
        if (std.mem.eql(u8, n, name)) {
            // 移到末尾，减少数组
            if (i < g_local_plugin_count - 1) {
                g_local_plugin_names[i] = g_local_plugin_names[g_local_plugin_count - 1];
                g_local_plugin_name_lens[i] = g_local_plugin_name_lens[g_local_plugin_count - 1];
                g_local_plugin_hashes[i] = g_local_plugin_hashes[g_local_plugin_count - 1];
                g_local_plugin_hash_lens[i] = g_local_plugin_hash_lens[g_local_plugin_count - 1];
                g_local_plugin_handles[i] = g_local_plugin_handles[g_local_plugin_count - 1];
            }
            g_local_plugin_count -= 1;
            return;
        }
    }
}

/// 把 Core spawn 的插件也注册到 publish 缓存 — 让其他 peer 能 discover 到
fn addToPublishCache(name: []const u8, hash: []const u8, size: u32) void {
    // 先查是否已存在同名 → 更新 hash + size
    var i: usize = 0;
    while (i < g_publish_count) : (i += 1) {
        const existing_name = g_publish_names[i][0..g_publish_name_lens[i]];
        if (std.mem.eql(u8, existing_name, name)) {
            // 同名更新 — 只更新 hash（如果不同）和 size
            if (hash.len == 64) {
                @memcpy(g_publish_hashes[i][0..64], hash);
                g_publish_hash_lens[i] = 64;
            }
            g_publish_sizes[i] = size;
            return;
        }
    }
    // 新插件 → 追加
    if (g_publish_count < MAX_PUBLISH_PLUGINS) {
        const idx = g_publish_count;
        if (name.len > 0 and name.len <= MAX_PLUGIN_NAME_LEN) {
            @memcpy(g_publish_names[idx][0..name.len], name);
            g_publish_name_lens[idx] = @intCast(name.len);
        }
        if (hash.len == 64) {
            @memcpy(g_publish_hashes[idx][0..64], hash);
            g_publish_hash_lens[idx] = 64;
        }
        g_publish_sizes[idx] = size;
        g_publish_count += 1;
    }
}

/// 从 publish 缓存移除一个插件 — 卸载后不应继续 advertise
fn removeFromPublishCache(name: []const u8) void {
    var i: usize = 0;
    while (i < g_publish_count) : (i += 1) {
        const n = g_publish_names[i][0..g_publish_name_lens[i]];
        if (std.mem.eql(u8, n, name)) {
            if (i < g_publish_count - 1) {
                g_publish_names[i] = g_publish_names[g_publish_count - 1];
                g_publish_name_lens[i] = g_publish_name_lens[g_publish_count - 1];
                g_publish_hashes[i] = g_publish_hashes[g_publish_count - 1];
                g_publish_hash_lens[i] = g_publish_hash_lens[g_publish_count - 1];
                g_publish_sizes[i] = g_publish_sizes[g_publish_count - 1];
            }
            g_publish_count -= 1;
            return;
        }
    }
}

fn emitCmd(cmd_json: []const u8) void {
    if (cmd_json.len == 0 or cmd_json.len > MAX_CMD_LEN) return;
    g_cmd_buf[g_cmd_head] = [_]u8{0} ** MAX_CMD_LEN;
    @memcpy(g_cmd_buf[g_cmd_head][0..cmd_json.len], cmd_json);
    g_cmd_len[g_cmd_head] = @intCast(cmd_json.len);
    g_cmd_head = @intCast((g_cmd_head + 1) % MAX_CMD_COUNT);
    // 通知 host 立即 poll outbox（事件驱动唤醒）
    outbox_notify();
}

/// Phase 36: 格式化 metrics JSON（core_metrics action 和自动 emit 共用）
/// 返回长度，-1 表示格式化失败
fn formatMetrics(buf: []u8) i32 {
    const now_ms = env_now_ms();
    const n = std.fmt.bufPrint(buf, "{{\"tick_count\":{d},\"events\":{d},\"respawns\":{d},\"unloads\":{d},\"last_heartbeat\":{d},\"now\":{d},\"local_plugins\":{d},\"publish_plugins\":{d},\"peer_ids\":{d},\"discover_running\":{},\"hotreload_done\":{}}}", .{
        g_tick_count,        g_state_change_count, g_respawn_total,       g_unload_total,
        g_last_heartbeat_ms, now_ms,               g_local_plugin_count,  g_publish_count,
        g_peer_id_count,     g_discover_running,   g_hotreload_triggered,
    }) catch return -1;
    return @intCast(n.len);
}

/// Phase 36: 每 15s 自动把 metrics 推进 outbox，原生壳 pollCmd 即可看到
fn emitMetrics() void {
    var tmp: [MAX_CMD_LEN]u8 = undefined;
    const n = formatMetrics(&tmp);
    if (n <= 0) return;
    const body = tmp[0..@intCast(n)];

    // 顺带采集一次宿主快照，作为 "host" 字段附加进 metrics
    resetScratch();
    const snap_off: u32 = @intCast(@intFromPtr(&g_scratch[0]));
    const snap_len = host_snapshot(@intCast(snap_off), @intCast(g_scratch.len));
    const snap_json = if (snap_len > 0) g_scratch[0..@intCast(snap_len)] else "{}";

    // 从 snapshot JSON 提取 net 累计值，两次采样算实时速率（KB/s）
    const rx_now = extractNumField(snap_json, "rx_mb");
    const tx_now = extractNumField(snap_json, "tx_mb");
    var rx_kbs: i64 = 0;
    var tx_kbs: i64 = 0;
    if (g_prev_rx_mb >= 0 and rx_now >= 0) {
        const dt_mb: i64 = rx_now - g_prev_rx_mb;
        rx_kbs = @divTrunc(dt_mb * 1024, @divTrunc(METRICS_EMIT_INTERVAL_MS, 1000));
    }
    if (g_prev_tx_mb >= 0 and tx_now >= 0) {
        const dt_mb: i64 = tx_now - g_prev_tx_mb;
        tx_kbs = @divTrunc(dt_mb * 1024, @divTrunc(METRICS_EMIT_INTERVAL_MS, 1000));
    }
    g_prev_rx_mb = rx_now;
    g_prev_tx_mb = tx_now;

    var cmd: [MAX_CMD_LEN]u8 = undefined;
    const wrapped = std.fmt.bufPrint(&cmd, "{{\"cmd\":\"metrics\",\"data\":{s},\"host\":{s},\"net_speed\":{{\"rx_kbs\":{d},\"tx_kbs\":{d}}}}}", .{ body, snap_json, rx_kbs, tx_kbs }) catch return;
    emitCmd(wrapped);
}

/// 从 JSON 文本里提取 "key":数字 字段，返回 i64；找不到或非数字返回 -1
fn extractNumField(json: []const u8, key: []const u8) i64 {
    // 构造搜索模式: "key":
    var pattern: [64]u8 = undefined;
    var plen: usize = 0;
    pattern[plen] = '"';
    plen += 1;
    @memcpy(pattern[plen..][0..key.len], key);
    plen += key.len;
    pattern[plen] = '"';
    plen += 1;
    pattern[plen] = ':';
    plen += 1;
    const pos = findSubstr(json, pattern[0..plen]) orelse return -1;
    var i = pos + plen;
    if (i >= json.len) return -1;
    // 支持负数
    var neg = false;
    if (json[i] == '-') {
        neg = true;
        i += 1;
    }
    var val: i64 = 0;
    var seen = false;
    while (i < json.len and json[i] >= '0' and json[i] <= '9') : (i += 1) {
        val = val * 10 + (json[i] - '0');
        seen = true;
    }
    if (!seen) return -1;
    return if (neg) -val else val;
}

fn getRespawnCount(handle: u32) u8 {
    var i: usize = 0;
    while (i < g_respawn_count) : (i += 1) {
        if (g_respawn_handles[i] == handle) return g_respawn_counts[i];
    }
    return 0;
}

fn incRespawnCount(handle: u32) u8 {
    var i: usize = 0;
    while (i < g_respawn_count) : (i += 1) {
        if (g_respawn_handles[i] == handle) {
            g_respawn_counts[i] += 1;
            return g_respawn_counts[i];
        }
    }
    if (g_respawn_count < g_respawn_handles.len) {
        g_respawn_handles[g_respawn_count] = handle;
        g_respawn_counts[g_respawn_count] = 1;
        g_respawn_count += 1;
        return 1;
    }
    return 255;
}

// Core 自己的 scratch buffer（从 Core 的 WASM memory 前 1MB 里切）
// 用全局数组——wasm32 下会放在 memory 静态区，offset 固定
var g_scratch: [256 * 1024]u8 = undefined;
var g_scratch_offset: u32 = 0;

fn resetScratch() void {
    g_scratch_offset = 0;
}

fn findSubstr(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.mem.eql(u8, hay[i..][0..needle.len], needle)) return i;
    }
    return null;
}

/// g_scratch 在 WASM memory 里的绝对起始地址
fn scratchBase() u32 {
    return @intCast(@intFromPtr(&g_scratch[0]));
}

/// 给字符串数据在 scratch 里分配空间，返回 i32 WASM memory 绝对 offset
fn scratchWrite(data: []const u8) ?i32 {
    if (g_scratch_offset + @as(u32, @intCast(data.len)) > g_scratch.len) return null;
    const base: u32 = @intCast(@intFromPtr(&g_scratch[0]));
    @memcpy(g_scratch[g_scratch_offset..][0..data.len], data);
    const off = base + g_scratch_offset;
    g_scratch_offset += @intCast(data.len);
    return @intCast(off);
}

/// 给原始 bytes 在 scratch 里分配空间，返回 i32 WASM memory 绝对 offset
fn scratchAlloc(cap: usize) ?i32 {
    if (g_scratch_offset + @as(u32, @intCast(cap)) > g_scratch.len) return null;
    const base: u32 = @intCast(@intFromPtr(&g_scratch[0]));
    const off = base + g_scratch_offset;
    g_scratch_offset += @intCast(cap);
    return @intCast(off);
}

// 把 Core 内的 []const u8 写到原生壳传进来的 buf slice
fn writeResp(buf: []u8, resp: []const u8) i32 {
    const n = @min(resp.len, buf.len);
    @memcpy(buf[0..n], resp[0..n]);
    return @intCast(n);
}

fn parseInt(s: []const u8) u32 {
    var r: u32 = 0;
    for (s) |c| {
        if (c >= '0' and c <= '9') r = r * 10 + (c - '0');
    }
    return r;
}

/// 从 {"handle":42,...} 格式里提取 handle 值。找不到返回 0
fn extractHandle(json: []const u8) i32 {
    const key = "\"handle\":";
    const pos = std.mem.indexOf(u8, json, key) orelse return 0;
    const rest = json[pos + key.len ..];
    // 跳过空格
    var start: usize = 0;
    while (start < rest.len and rest[start] == ' ') start += 1;
    var val: i32 = 0;
    var is_neg = false;
    if (start < rest.len and rest[start] == '-') {
        is_neg = true;
        start += 1;
    }
    for (rest[start..]) |c| {
        if (c >= '0' and c <= '9') {
            val = val * 10 + @as(i32, @intCast(c - '0'));
        } else break;
    }
    return if (is_neg) -val else val;
}

/// 从 {"name":"phase6_test",...} 格式里提取插件名字。找不到返回空字符串
fn extractName(json: []const u8) []const u8 {
    const key = "\"name\":\"";
    const pos = std.mem.indexOf(u8, json, key) orelse return "";
    const rest = json[pos + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return "";
    return rest[0..end];
}

/// 从 dht_node_info 返回的 JSON 里提取 peer_id。找不到返回空字符串
/// 格式: {"sidecar":true,"peer_id":"2cf24d...",...}
fn extractPeerId(json: []const u8) []const u8 {
    const key = "\"peer_id\":\"";
    const pos = std.mem.indexOf(u8, json, key) orelse return "";
    const rest = json[pos + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return "";
    return rest[0..end];
}

// Core 内部 env_log 便捷封装
fn log(level: i32, msg: []const u8) void {
    resetScratch();
    if (scratchWrite(msg)) |off| {
        env_log(level, off, @intCast(msg.len));
    }
}

// ============================================================================
// Executable 入口
// ============================================================================

pub fn main() void {
    // 占位入口 — 原生壳会主动调 core_init/core_tick
}

export fn test_add() i32 {
    return 42;
}

// ============================================================================
// Core 导出函数 — 原生壳调用（wasm32 指针类型）
// ============================================================================

export fn core_init(config_ptr: [*]const u8, config_len: u32) i32 {
    g_scratch_offset = 0;
    g_initialized = true;
    g_commands_ready = false;
    g_tick_count = 0;
    g_last_tick_ms = env_now_ms();

    // 解析 config JSON（简单字符串搜索，Core WASM 没 JSON 库）
    const config = config_ptr[0..config_len];
    // 找 peer_ids 数组
    if (findSubstr(config, "\"peer_ids\":[")) |start| {
        const arr_start = start + 11; // 跳过 "peer_ids":[
        if (findSubstr(config[arr_start..], "]")) |end_off| {
            const arr = config[arr_start..][0..end_off];
            g_peer_id_count = 0;
            // 提取每个 "xxx"
            var pos: usize = 0;
            while (pos < arr.len and g_peer_id_count < MAX_PEERS) {
                if (findSubstr(arr[pos..], "\"")) |q_off| {
                    const q1 = pos + q_off + 1;
                    if (findSubstr(arr[q1..], "\"")) |q2_off| {
                        const q2 = q1 + q2_off;
                        const id = arr[q1..q2];
                        if (id.len > 0 and id.len <= MAX_PEER_ID_LEN) {
                            @memcpy(g_peer_ids[g_peer_id_count][0..id.len], id);
                            g_peer_id_lens[g_peer_id_count] = @intCast(id.len);
                            g_peer_id_count += 1;
                        }
                        pos = q2 + 1;
                        continue;
                    }
                }
                break;
            }
            if (g_peer_id_count > 0) {
                var msg_buf: [80]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "core init: {d} peer_ids configured", .{g_peer_id_count}) catch "";
                log(LOG_INFO, msg);
            }
        }
    }

    // 解析 hotreload_demo 开关 — 默认 false（生产不跑 demo）
    // config.json 里加 "hotreload_demo":true 才启用启动时自动跑 hotreload demo
    g_demo_hotreload_enabled = findSubstr(config, "\"hotreload_demo\":true") != null;

    log(LOG_INFO, "core initialized");

    // Phase 31: 冷启动缓存恢复 — 启动即扫描 wasm-cache/ 自动 spawn
    restoreFromCache();

    return 0;
}

export fn core_control(
    action_ptr: [*]const u8,
    action_len: u32,
    params_ptr: [*]const u8,
    params_len: u32,
    resp_ptr: [*]u8,
    resp_cap: u32,
) i32 {
    if (!g_initialized) return -1;
    resetScratch();

    const action = action_ptr[0..action_len];
    const params = params_ptr[0..params_len];
    const resp = resp_ptr[0..resp_cap];

    resetScratch();

    if (std.mem.eql(u8, action, "ping")) {
        return writeResp(resp, "{\"status\":\"ok\"}");
    }

    if (std.mem.eql(u8, action, "commands_ready")) {
        g_commands_ready = true;
        return writeResp(resp, "{\"ready\":true}");
    }

    if (std.mem.eql(u8, action, "status")) {
        const ready = dht_sidecar_ready();
        var tmp: [128]u8 = undefined;
        const n = std.fmt.bufPrint(&tmp,
            \\{{"initialized":true,"tick_count":{d},"sidecar_ready":{}}}
        , .{ g_tick_count, ready == 1 }) catch "{\"error\":\"fmt\"}";
        return writeResp(resp, n);
    }

    if (std.mem.eql(u8, action, "content_hash")) {
        // params 就是要 hash 的 bytes
        if (params_len == 0) return -1;
        const hex_off = scratchAlloc(64) orelse return -1;
        content_hash(@intCast(@intFromPtr(params.ptr)), @intCast(params.len), hex_off);
        // 直接用原生指针读 WASM memory（hex_off 是绝对偏移）
        const hex_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(hex_off)));
        const hex = hex_ptr[0..64];
        return writeResp(resp, hex);
    }

    if (std.mem.eql(u8, action, "dht_get")) {
        // params 就是 key
        if (params_len == 0) return -1;
        const n = dht_get(
            @intCast(@intFromPtr(params.ptr)),
            @intCast(params.len),
            @intCast(@intFromPtr(resp.ptr)),
            @intCast(resp.len),
        );
        return n;
    }

    if (std.mem.eql(u8, action, "dht_put")) {
        // params = "key|value" 格式
        const sep = std.mem.indexOf(u8, params, "|") orelse return -1;
        const key = params[0..sep];
        const val = params[sep + 1 ..];
        const ok = dht_put(
            @intCast(@intFromPtr(key.ptr)),
            @intCast(key.len),
            @intCast(@intFromPtr(val.ptr)),
            @intCast(val.len),
            0,
            0,
            2,
        );
        return if (ok == 1) writeResp(resp, "{\"status\":\"ok\"}") else writeResp(resp, "{\"error\":\"put failed\"}");
    }

    if (std.mem.eql(u8, action, "dht_node_info")) {
        return dht_node_info(@intCast(@intFromPtr(resp.ptr)), @intCast(resp.len));
    }

    if (std.mem.eql(u8, action, "plugin_list_active")) {
        return plugin_list_active(@intCast(@intFromPtr(resp.ptr)), @intCast(resp.len));
    }

    if (std.mem.eql(u8, action, "plugin_cancel")) {
        const handle = parseInt(params);
        const ok = plugin_cancel(@intCast(handle));
        return if (ok == 1) writeResp(resp, "{\"status\":\"ok\"}") else writeResp(resp, "{\"error\":\"not found\"}");
    }

    if (std.mem.eql(u8, action, "plugin_pause")) {
        const handle = parseInt(params);
        const ok = plugin_pause(@intCast(handle));
        return if (ok == 1) writeResp(resp, "{\"status\":\"ok\"}") else writeResp(resp, "{\"error\":\"not found\"}");
    }

    if (std.mem.eql(u8, action, "plugin_resume")) {
        const handle = parseInt(params);
        const ok = plugin_resume(@intCast(handle));
        return if (ok == 1) writeResp(resp, "{\"status\":\"ok\"}") else writeResp(resp, "{\"error\":\"not found\"}");
    }

    if (std.mem.eql(u8, action, "plugin_unload")) {
        const handle = parseInt(params);
        const ok = plugin_unload(@intCast(handle));
        return if (ok == 1) writeResp(resp, "{\"status\":\"ok\"}") else writeResp(resp, "{\"error\":\"not found\"}");
    }

    // ── plugin_spawn ──
    if (std.mem.eql(u8, action, "plugin_spawn")) {
        // params = "name" 或 "name|cfg" 或 "name|cfg|wasm_key"（用 content_fetch 从 DHT 拉 bytes）
        if (params_len == 0) return -1;
        const sep1 = std.mem.indexOf(u8, params, "|");
        const name = if (sep1) |s| params[0..s] else params;
        const after1 = if (sep1) |s| params[s + 1 ..] else "";
        const sep2 = std.mem.indexOf(u8, after1, "|");
        const cfg = if (sep2) |s| after1[0..s] else after1;
        const wasm_key = if (sep2) |s| after1[s + 1 ..] else "";
        const name_off = scratchWrite(name) orelse return -1;
        const cfg_off = scratchWrite(cfg) orelse return -1;

        var use_hash_path = false;
        var hash_for_spawn: []const u8 = "";

        if (wasm_key.len > 0) {
            // 模式 1: "name|cfg|wasm_key" — wasm_key 形如 "wasm/v1/<64hex>"
            // Phase 28: 零字节路径 — 提取 hash → fetch_save + spawn_from_hash
            const idx = std.mem.lastIndexOfScalar(u8, wasm_key, '/') orelse 0;
            const hex_hash = wasm_key[idx + 1 ..];
            if (hex_hash.len == 64) {
                resetScratch();
                const key_off = scratchWrite(wasm_key) orelse return -1;
                const hex_off = scratchWrite(hex_hash) orelse return -1;
                const cached = content_cache_check(hex_off, 64);
                if (cached == 0) {
                    const saved = content_fetch_save(key_off, @intCast(wasm_key.len), hex_off, 64);
                    if (saved == 0) {
                        log(LOG_WARN, "plugin_spawn: fetch_save failed, fallback");
                    } else {
                        use_hash_path = true;
                        hash_for_spawn = hex_hash;
                    }
                } else {
                    use_hash_path = true;
                    hash_for_spawn = hex_hash;
                }
            }
        }

        var handle: i32 = -1;
        if (use_hash_path and hash_for_spawn.len == 64) {
            resetScratch();
            const cfg_off2 = scratchWrite(cfg) orelse return -1;
            const name_off2 = scratchWrite(name) orelse return -1;
            const hex_off2 = scratchWrite(hash_for_spawn) orelse return -1;
            handle = plugin_spawn_from_hash(
                @intCast(name_off2),
                @intCast(name.len),
                @intCast(cfg_off2),
                @intCast(cfg.len),
                @intCast(hex_off2),
                64,
            );
            log(LOG_INFO, "plugin_spawn: spawn_from_hash (zero-copy path)");
        } else {
            // 模式 2: 无 wasm_key → plugin_spawn(bytes=0) 让 host 从文件按 name 加载
            handle = plugin_spawn(
                @intCast(name_off),
                @intCast(name.len),
                @intCast(cfg_off),
                @intCast(cfg.len),
                0,
                0,
            );
        }
        var tmp: [64]u8 = undefined;
        const n = std.fmt.bufPrint(&tmp, "{{\"handle\":{d}}}", .{handle}) catch return -1;
        return writeResp(resp, n);
    }

    // ── plugin_state ──
    if (std.mem.eql(u8, action, "plugin_state")) {
        const handle = parseInt(params);
        const n = plugin_state(
            @intCast(handle),
            @intCast(@intFromPtr(resp.ptr)),
        );
        return n;
    }

    // ── plugin_info ──
    if (std.mem.eql(u8, action, "plugin_info")) {
        const handle = parseInt(params);
        const n = plugin_info(
            @intCast(handle),
            @intCast(@intFromPtr(resp.ptr)),
            @intCast(resp.len),
        );
        return n;
    }

    // ── fs_exists ──
    if (std.mem.eql(u8, action, "fs_exists")) {
        if (params_len == 0) return -1;
        const n = fs_exists(
            @intCast(@intFromPtr(params.ptr)),
            @intCast(params.len),
        );
        const ok = n == 1;
        return if (ok) writeResp(resp, "{\"exists\":true}") else writeResp(resp, "{\"exists\":false}");
    }

    // ── fs_read ──
    if (std.mem.eql(u8, action, "fs_read")) {
        // params = path（resp 作为 read buf）
        if (params_len == 0) return -1;
        const n = fs_read(
            @intCast(@intFromPtr(params.ptr)),
            @intCast(params.len),
            @intCast(@intFromPtr(resp.ptr)),
            @intCast(resp.len),
        );
        return n;
    }

    // ── fs_write ──
    if (std.mem.eql(u8, action, "fs_write")) {
        // params = "path|data"
        if (params_len == 0) return -1;
        const sep = std.mem.indexOf(u8, params, "|") orelse return -1;
        const path = params[0..sep];
        const data = params[sep + 1 ..];
        const n = fs_write(
            @intCast(@intFromPtr(path.ptr)),
            @intCast(path.len),
            @intCast(@intFromPtr(data.ptr)),
            @intCast(data.len),
        );
        return n;
    }

    // ── fs_list_dir ──
    if (std.mem.eql(u8, action, "fs_list_dir")) {
        if (params_len == 0) return -1;
        const n = fs_list_dir(
            @intCast(@intFromPtr(params.ptr)),
            @intCast(params.len),
            @intCast(@intFromPtr(resp.ptr)),
            @intCast(resp.len),
        );
        return n;
    }

    // ── content_publish ──
    if (std.mem.eql(u8, action, "content_publish")) {
        // params = "key|value"
        if (params_len == 0) return -1;
        const sep = std.mem.indexOf(u8, params, "|") orelse return -1;
        const key = params[0..sep];
        const val = params[sep + 1 ..];
        const ok = content_publish(
            @intCast(@intFromPtr(key.ptr)),
            @intCast(key.len),
            @intCast(@intFromPtr(val.ptr)),
            @intCast(val.len),
        );
        return if (ok == 1) writeResp(resp, "{\"status\":\"ok\"}") else writeResp(resp, "{\"error\":\"publish failed\"}");
    }

    // ── content_fetch ──
    if (std.mem.eql(u8, action, "content_fetch")) {
        if (params_len == 0) return -1;
        const n = content_fetch(
            @intCast(@intFromPtr(params.ptr)),
            @intCast(params.len),
            @intCast(@intFromPtr(resp.ptr)),
            @intCast(resp.len),
        );
        return n;
    }

    // ── content_cache_check ──
    if (std.mem.eql(u8, action, "content_cache_check")) {
        if (params_len == 0) return -1;
        const n = content_cache_check(
            @intCast(@intFromPtr(params.ptr)),
            @intCast(params.len),
        );
        const found = n == 1;
        return if (found) writeResp(resp, "{\"cached\":true}") else writeResp(resp, "{\"cached\":false}");
    }

    // ── pm_status: Core.tick 定期查询 PM 状态变化 ──
    if (std.mem.eql(u8, action, "pm_status")) {
        return plugin_list_active(
            @intCast(@intFromPtr(resp.ptr)),
            @intCast(resp.len),
        );
    }

    // ── content_cache_list: 列出 wasm-cache 目录 ──
    if (std.mem.eql(u8, action, "content_cache_list")) {
        const cap: i32 = 4096;
        const buf_off = scratchAlloc(@intCast(cap)) orelse return -1;
        const list_len = content_cache_list(buf_off, cap);
        // 直接用原生指针读 WASM memory（不用 g_scratch 数组）
        const abs_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(buf_off)));
        const list_str = abs_ptr[0..@intCast(list_len)];
        return writeResp(resp, list_str);
    }

    // ── content_cache_clear: 清空 wasm-cache 目录 ──
    if (std.mem.eql(u8, action, "content_cache_clear")) {
        const removed = content_cache_clear();
        var tmp: [32]u8 = undefined;
        const n = std.fmt.bufPrint(&tmp, "{{\"removed\":{d}}}", .{removed}) catch return -1;
        return writeResp(resp, n);
    }

    // ── publish_my_registry: Core 构建 registry JSON 并 publish 到 DHT ──
    if (std.mem.eql(u8, action, "publish_my_registry")) {
        resetScratch();
        const ok = publishMyRegistry();
        var tmp: [48]u8 = undefined;
        const n = std.fmt.bufPrint(&tmp, "{{\"published\":{d}}}", .{ok}) catch return -1;
        return writeResp(resp, n);
    }

    // ── core_metrics: Core 自监控状态（手动查询入口，--help/调试用）──
    if (std.mem.eql(u8, action, "core_metrics")) {
        var tmp: [MAX_CMD_LEN]u8 = undefined;
        const n = formatMetrics(&tmp);
        if (n < 0) return -1;
        const len: usize = @intCast(n);
        return writeResp(resp, tmp[0..len]);
    }

    // ── discover_peer_registry: 遍历 g_peer_ids，拉远端 peer 的插件索引 ──
    if (std.mem.eql(u8, action, "discover_peer_registry")) {
        return discoverPeerRegistry(resp);
    }

    // ── core_get_peer_ids: 返回当前配置的 peer_ids ──
    if (std.mem.eql(u8, action, "core_get_peer_ids")) {
        var tmp: [128]u8 = undefined;
        var pos: usize = 0;
        const header = std.fmt.bufPrint(tmp[pos..], "{{\"count\":{d},\"ids\":[", .{g_peer_id_count}) catch "";
        @memcpy(tmp[pos..][0..header.len], header);
        pos += header.len;
        var i: usize = 0;
        while (i < g_peer_id_count) : (i += 1) {
            const id = g_peer_ids[i][0..g_peer_id_lens[i]];
            const entry = std.fmt.bufPrint(tmp[pos..], "\"{s}\",", .{id}) catch continue;
            @memcpy(tmp[pos..][0..entry.len], entry);
            pos += entry.len;
        }
        if (pos > 0 and tmp[pos - 1] == ',') pos -= 1;
        const footer = std.fmt.bufPrint(tmp[pos..], "]}}", .{}) catch "";
        @memcpy(tmp[pos..][0..footer.len], footer);
        pos += footer.len;
        return writeResp(resp, tmp[0..pos]);
    }

    // 未知 action
    return writeResp(resp, "{\"error\":\"unknown action\"}");
}

/// 从 registry JSON 里提取第 N 个 plugin 的 hash 值
/// registry 格式: {"plugins":[{"name":"...","hash":"2cf2...","size":N},...]}
fn extractHashAt(registry: []const u8, index: usize) ?[64]u8 {
    var idx: usize = 0;
    var search_start: usize = 0;
    while (idx <= index) {
        // 找下一个 "hash":" 位置
        const key = "\"hash\":\"";
        const pos = std.mem.indexOfPos(u8, registry, search_start, key) orelse return null;
        const val_start = pos + key.len;
        // 读 64 位 hex
        if (val_start + 64 > registry.len) return null;
        if (idx == index) {
            var hex: [64]u8 = undefined;
            @memcpy(&hex, registry[val_start..][0..64]);
            return hex;
        }
        // 跳到下一个 hash（当前 hash 后第 64+2 位是结束引号，再后搜下一个 key）
        search_start = val_start + 64 + 2;
        idx += 1;
    }
    return null;
}

/// 从 registry JSON 里提取第 N 个 plugin 的 name
fn extractNameAt(registry: []const u8, index: usize) ?[]const u8 {
    var idx: usize = 0;
    var search_start: usize = 0;
    while (idx <= index) {
        const key = "\"name\":\"";
        const pos = std.mem.indexOfPos(u8, registry, search_start, key) orelse return null;
        const val_start = pos + key.len;
        const val_end = std.mem.indexOfScalar(u8, registry[val_start..], '"') orelse return null;
        if (idx == index) return registry[val_start..][0..val_end];
        search_start = val_start + val_end + 1;
        idx += 1;
    }
    return null;
}

const ParsedCommand = struct {
    cmd_id: u64 = 0,
    handle: u32 = 0,
    action: [24]u8 = undefined,
    action_len: u8 = 0,
    hash: [CORE_HASH_LEN]u8 = undefined,
    hash_len: u8 = 0,
    name: [CORE_NAME_MAX]u8 = undefined,
    name_len: u8 = 0,
    cfg: [CORE_CFG_MAX]u8 = undefined,
    cfg_len: u16 = 0,
};

var g_inbox_poll_last_ms: i64 = 0;

fn extractJsonStringInto(json: []const u8, field: []const u8, out: []u8) ?usize {
    var key_buf: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\":\"", .{field}) catch return null;
    const pos = std.mem.indexOf(u8, json, key) orelse return null;
    const start = pos + key.len;
    const rel_end = std.mem.indexOfScalar(u8, json[start..], '"') orelse return null;
    if (rel_end > out.len) return null;
    @memcpy(out[0..rel_end], json[start..][0..rel_end]);
    return rel_end;
}

fn extractJsonConfigInto(json: []const u8, out: []u8) ?usize {
    const key = "\"config\":";
    const pos = std.mem.indexOf(u8, json, key) orelse return null;
    var i = pos + key.len;
    while (i < json.len and (json[i] == ' ' or json[i] == '\t')) : (i += 1) {}
    if (i >= json.len or json[i] != '{') return null;

    const start = i;
    var depth: u32 = 0;
    var in_string = false;
    var escaped = false;
    while (i < json.len) : (i += 1) {
        const c = json[i];
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
        } else if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) {
                const end = i + 1;
                const len = end - start;
                if (len > out.len) return null;
                @memcpy(out[0..len], json[start..end]);
                return len;
            }
        }
    }
    return null;
}

fn extractU64Field(json: []const u8, field: []const u8) ?u64 {
    var key_buf: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\":", .{field}) catch return null;
    const pos = std.mem.indexOf(u8, json, key) orelse return null;
    var i = pos + key.len;
    while (i < json.len and json[i] == ' ') : (i += 1) {}
    const start = i;
    var value: u64 = 0;
    while (i < json.len and json[i] >= '0' and json[i] <= '9') : (i += 1) {
        value = value * 10 + @as(u64, @intCast(json[i] - '0'));
    }
    if (i == start) return null;
    return value;
}

fn parseCommand(json: []const u8) ParsedCommand {
    var cmd = ParsedCommand{};
    cmd.cmd_id = extractU64Field(json, "cmd_id") orelse 0;
    if (extractIntField(json, "handle")) |h| {
        if (h > 0) cmd.handle = @intCast(h);
    }
    if (extractJsonStringInto(json, "action", &cmd.action)) |n| {
        cmd.action_len = @intCast(n);
    }
    if (extractJsonStringInto(json, "hash", &cmd.hash)) |n| {
        if (n <= CORE_HASH_LEN) cmd.hash_len = @intCast(n);
    }
    if (extractJsonStringInto(json, "name", &cmd.name)) |n| {
        cmd.name_len = @intCast(n);
    }
    if (extractJsonConfigInto(json, &cmd.cfg)) |n| {
        cmd.cfg_len = @intCast(n);
    }
    return cmd;
}

fn emitControlResult(cmd_id: u64, action: []const u8, ok: bool, result: i32) void {
    var buf: [MAX_CMD_LEN]u8 = undefined;
    const text = std.fmt.bufPrint(&buf,
        \\{{"cmd":"cmd_result","cmd_id":{d},"action":"{s}","ok":{},"result":{d}}}
    , .{ cmd_id, action, ok, result }) catch return;
    emitCmd(text);
}

fn deleteInboxPath(path: []const u8) void {
    resetScratch();
    const path_off = scratchWrite(path) orelse return;
    _ = fs_delete(path_off, @intCast(path.len));
}

fn startHashedPlugin(hash: []const u8, name: []const u8, cfg: []const u8) i32 {
    if (hash.len != CORE_HASH_LEN) return -1;
    const cached = content_cache_check(@intCast(@intFromPtr(hash.ptr)), @intCast(hash.len));
    if (cached != 1) {
        var key_buf: [80]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "wasm/v1/{s}", .{hash}) catch return -1;
        resetScratch();
        const key_off = scratchWrite(key) orelse return -1;
        const hash_off = scratchWrite(hash) orelse return -1;
        if (content_fetch_save(key_off, @intCast(key.len), hash_off, @intCast(hash.len)) != 1) {
            return -1;
        }
    }

    const cfg_text = if (cfg.len == 0) "{}" else cfg;
    resetScratch();
    const name_off = scratchWrite(name) orelse return -1;
    const cfg_off = scratchWrite(cfg_text) orelse return -1;
    const hash_off = scratchWrite(hash) orelse return -1;
    return plugin_spawn_from_hash(
        name_off,
        @intCast(name.len),
        cfg_off,
        @intCast(cfg_text.len),
        hash_off,
        @intCast(hash.len),
    );
}

fn executeImmediateCommand(cmd: *ParsedCommand) i32 {
    const action = cmd.action[0..cmd.action_len];
    if (std.mem.eql(u8, action, "plugin_stop")) return plugin_cancel(@intCast(cmd.handle));
    if (std.mem.eql(u8, action, "plugin_pause")) return plugin_pause(@intCast(cmd.handle));
    if (std.mem.eql(u8, action, "plugin_resume")) return plugin_resume(@intCast(cmd.handle));
    if (std.mem.eql(u8, action, "plugin_unload")) return plugin_unload(@intCast(cmd.handle));
    if (std.mem.eql(u8, action, "plugin_load") or std.mem.eql(u8, action, "plugin_fetch")) {
        const hash = cmd.hash[0..cmd.hash_len];
        const supplied_name = cmd.name[0..cmd.name_len];
        var name_buf: [CORE_NAME_MAX]u8 = undefined;
        var name: []const u8 = supplied_name;
        if (name.len == 0 and hash.len >= 16) {
            name = std.fmt.bufPrint(&name_buf, "{s}.wasm", .{hash[0..16]}) catch "plugin.wasm";
        }
        return startHashedPlugin(hash, name, cmd.cfg[0..cmd.cfg_len]);
    }
    return -1;
}

fn storePendingUpdate(cmd: *ParsedCommand, now_ms: i64) bool {
    var i: usize = 0;
    while (i < MAX_PENDING_UPDATES) : (i += 1) {
        if (g_pending_updates[i].active and g_pending_updates[i].cmd_id == cmd.cmd_id) return true;
    }
    i = 0;
    while (i < MAX_PENDING_UPDATES) : (i += 1) {
        const pending = &g_pending_updates[i];
        if (pending.active) continue;
        pending.* = .{
            .active = true,
            .cmd_id = cmd.cmd_id,
            .old_handle = cmd.handle,
            .hash = cmd.hash,
            .cfg = cmd.cfg,
            .cfg_len = cmd.cfg_len,
            .started_ms = now_ms,
        };
        _ = plugin_cancel(@intCast(cmd.handle));
        return true;
    }
    return false;
}

fn pollPendingUpdates(now_ms: i64) void {
    var i: usize = 0;
    while (i < MAX_PENDING_UPDATES) : (i += 1) {
        const pending = &g_pending_updates[i];
        if (!pending.active) continue;

        resetScratch();
        const info_cap: i32 = 256;
        const info_off = scratchAlloc(@intCast(info_cap)) orelse continue;
        const info_len = plugin_info(@intCast(pending.old_handle), info_off, info_cap);
        var ready = info_len <= 0;
        if (info_len > 0) {
            const info_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(info_off)));
            const info_json = info_ptr[0..@intCast(info_len)];
            var state_buf: [24]u8 = undefined;
            if (extractJsonStringInto(info_json, "state", &state_buf)) |state_len| {
                const state = state_buf[0..state_len];
                const still_active = std.mem.eql(u8, state, "starting") or
                    std.mem.eql(u8, state, "running") or
                    std.mem.eql(u8, state, "paused");
                ready = !still_active;
            } else {
                ready = true;
            }
        }
        if (!ready and now_ms - pending.started_ms < UPDATE_WAIT_MS) continue;

        const hash = pending.hash[0..CORE_HASH_LEN];
        var name_buf: [CORE_NAME_MAX]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{s}.wasm", .{hash[0..16]}) catch "plugin.wasm";
        const result = startHashedPlugin(hash, name, pending.cfg[0..pending.cfg_len]);
        emitControlResult(pending.cmd_id, "plugin_update", result > 0, result);
        pending.active = false;
    }
}

fn drainInbox(now_ms: i64) void {
    resetScratch();
    const dir_off = scratchWrite(CORE_INBOX_DIR) orelse return;
    const list_cap: i32 = 2048;
    const list_off = scratchAlloc(@intCast(list_cap)) orelse return;
    const list_len = fs_list_dir(dir_off, @intCast(CORE_INBOX_DIR.len), list_off, list_cap);
    if (list_len <= 0) return;

    const list_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(list_off)));
    const list_json = list_ptr[0..@intCast(list_len)];

    var names: [CORE_CMD_BATCH][96]u8 = undefined;
    var name_lens: [CORE_CMD_BATCH]usize = [_]usize{0} ** CORE_CMD_BATCH;
    var name_count: usize = 0;
    var scan: usize = 0;
    while (name_count < CORE_CMD_BATCH) {
        const q1_rel = std.mem.indexOfPos(u8, list_json, scan, "\"") orelse break;
        const q1 = q1_rel + 1;
        const q2_rel = std.mem.indexOfScalarPos(u8, list_json, q1, '"') orelse break;
        const name_len = q2_rel - q1;
        scan = q2_rel + 1;
        if (name_len == 0 or name_len >= names[name_count].len) continue;
        const name = list_json[q1..q2_rel];
        if (!std.mem.endsWith(u8, name, ".json")) continue;
        @memcpy(names[name_count][0..name_len], name);
        name_lens[name_count] = name_len;
        name_count += 1;
    }

    var name_index: usize = 0;
    while (name_index < name_count) : (name_index += 1) {
        const name = names[name_index][0..name_lens[name_index]];
        var path_buf: [160]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ CORE_INBOX_DIR, name }) catch continue;

        resetScratch();
        const path_off = scratchWrite(path) orelse continue;
        const file_cap: i32 = CORE_CMD_FILE_MAX;
        const file_off = scratchAlloc(file_cap) orelse continue;
        const file_len = fs_read(path_off, @intCast(path.len), file_off, file_cap);
        if (file_len <= 0) {
            deleteInboxPath(path);
            emitControlResult(0, "read_command", false, -1);
            continue;
        }

        const file_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(file_off)));
        const file_json = file_ptr[0..@intCast(file_len)];
        var cmd = parseCommand(file_json);
        const action = cmd.action[0..cmd.action_len];

        if (cmd.action_len == 0) {
            emitControlResult(cmd.cmd_id, "invalid_command", false, -1);
            deleteInboxPath(path);
            continue;
        }

        if (std.mem.eql(u8, action, "plugin_update")) {
            if (storePendingUpdate(&cmd, now_ms)) {
                // pending 已保存全部字段，立即删除 inbox 文件；结果在等待完成后回报。
                deleteInboxPath(path);
            }
            // 队列满时保留文件，下轮继续尝试。
            continue;
        }

        // ── 事件驱动 PM 通知：worker 完成时原生壳写 pm_event 文件 ──
        // 替代 Core 每 300ms 盲查 plugin_list_active 的轮询模式
        // cmd.handle = handle, cmd.name = state_str (completed/failed/timeout/cancelled)
        if (std.mem.eql(u8, action, "pm_event")) {
            handlePmEvent(cmd.handle, cmd.name[0..cmd.name_len]);
            deleteInboxPath(path);
            continue;
        }

        // ── P1: 拓扑变化事件驱动 — Rust sidecar 检测到 peer 连接/断开时推送 ──
        // 替代 Core 每 30s 盲拉 dht_get("__topology__") 的轮询模式
        if (std.mem.eql(u8, action, "topology_changed")) {
            pollDhtTopology(); // 立即拉最新拓扑
            deleteInboxPath(path);
            continue;
        }

        // ── P2: 本节点发布 registry 事件驱动 ──
        // Rust sidecar 检测到 put "registry/..." 时推送
        // Core 收到后立即 publishMyRegistry（本地发布），替代 120s 盲拉远端
        if (std.mem.eql(u8, action, "registry_published")) {
            _ = publishMyRegistry(); // 立即发布本地 registry
            deleteInboxPath(path);
            continue;
        }

        // ── P2+: 远端 put registry 到本节点事件驱动 ──
        // Rust sidecar hook Kademlia InboundRequest::PutRecord 检测 registry/ key
        // Core 收到后立即 discoverPeerRegistry（定向拉远端 registry）
        if (std.mem.eql(u8, action, "peer_updated")) {
            // 用 scratch buffer 做 discover 响应
            var disc_buf: [4096]u8 = undefined;
            _ = discoverPeerRegistry(&disc_buf);
            deleteInboxPath(path);
            continue;
        }

        const result = executeImmediateCommand(&cmd);
        emitControlResult(cmd.cmd_id, action, result > 0, result);
        deleteInboxPath(path);
    }
}

/// 处理 worker 完成事件（事件驱动）。
/// 复用 pollPM 的状态变化处理逻辑，但只针对单个 handle，不遍历全部。
fn handlePmEvent(handle: u32, state_str: []const u8) void {
    if (handle == 0 or handle >= MAX_PM_TRACKED) return;

    // 状态映射 → code (4=completed, 5=failed, 6=timeout, 7=cancelled, 1=running等)
    const state_code: u8 = if (std.mem.eql(u8, state_str, "completed")) 4 else if (std.mem.eql(u8, state_str, "failed")) 5 else if (std.mem.eql(u8, state_str, "timeout")) 6 else if (std.mem.eql(u8, state_str, "cancelled")) 7 else if (std.mem.eql(u8, state_str, "running")) 1 else return;

    const last = g_seen_states[handle];
    const is_new = last == 0;
    const changed = !is_new and last != state_code;

    if (is_new or changed) {
        g_seen_states[handle] = state_code;
        if (changed) g_state_change_count += 1;

        // 终态（completed/failed/timeout/cancelled）才触发处理
        if (state_code >= 4) {
            // 构造简化 payload — autoUnload/smartHandleEvent 接受
            var payload: [128]u8 = undefined;
            var off: usize = 0;
            off += (std.fmt.bufPrint(payload[off..], "{{\"handle\":{d}}}", .{handle}) catch "").len;

            if (state_code == 4 or state_code == 7) {
                autoUnload(payload[0..off]);
            } else if (state_code == 5) {
                smartHandleEvent(payload[0..off], .failed);
            } else if (state_code == 6) {
                smartHandleEvent(payload[0..off], .timeout);
            }
        }
    }
}

export fn core_tick() void {
    if (!g_initialized) return;
    g_tick_count += 1;

    const now_ms = env_now_ms();
    g_last_heartbeat_ms = now_ms; // 更新心跳！让原生壳知道 Core 活着

    // Phase 37: PM 尚未由原生壳接好时不能消费遗留 inbox（启动 smoke tick 早于 PM）。
    if (g_commands_ready) {
        pollPendingUpdates(now_ms);
        if (g_inbox_poll_last_ms == 0 or now_ms - g_inbox_poll_last_ms >= 100) {
            g_inbox_poll_last_ms = now_ms;
            drainInbox(now_ms);
        }
    }

    // 每秒打一条 alive log
    if (g_tick_count % 50 == 0) {
        log(LOG_DEBUG, "tick alive");
    }

    // sidecar ready 后触发热加载演示链（只触发一次）
    // 仅在 config "hotreload_demo":true 时启用 — 生产默认不跑 demo
    if (g_demo_hotreload_enabled and !g_hotreload_triggered and g_tick_count > 10) {
        const ready = dht_sidecar_ready();
        if (ready == 1) {
            runHotreloadDemo();
            g_hotreload_triggered = true;
        }
    }

    // discover 的前提：sidecar ready。不再依赖 demo 触发——
    // demo 没跑时（生产默认），discover 也要能正常工作。
    if (!g_hotreload_triggered) {
        const ready = dht_sidecar_ready();
        if (ready == 1) g_hotreload_triggered = true;
    }

    // ── Core 自主 PM 轮询 (每 30s 兜底) ──
    // 事件驱动后，worker 完成会写 pm_event → drainInbox 立即处理
    // 30s 兜底只用于：inbox 写文件失败 / pm_event 丢消息 / sidecar_ready 状态检测
    {
        const pm_interval_ms: i64 = 30000;
        if (g_last_tick_ms == 0 or (now_ms - g_pm_poll_last_ms >= pm_interval_ms)) {
            g_pm_poll_last_ms = now_ms;
            pollPM();
        }
    }

    // ── Phase 35: DHT 拓扑轮询 (每 5min 兜底) ──
    // P1 事件驱动后，Rust sidecar 检测到 peer 连接/断开会推送 topology_changed 事件
    // Core drainInbox 收到后立即 pollDhtTopology()
    // 5min 兜底只用于：事件丢失 / sidecar 重启 / 首次启动
    {
        const topo_interval_ms: i64 = 5 * 60 * 1000;
        if (now_ms - g_topology_poll_last_ms >= topo_interval_ms) {
            g_topology_poll_last_ms = now_ms;
            pollDhtTopology();
        }
    }

    // ── Phase 36: metrics 自动 emit (每 5s) ──
    // 原生壳只需 pollCmd，不再主动 coreControl("core_metrics")
    if (now_ms - g_last_metrics_emit_ms >= METRICS_EMIT_INTERVAL_MS) {
        g_last_metrics_emit_ms = now_ms;
        emitMetrics();
    }

    // ── 自动 discover 远端 peer 插件 + 版本冲突热更新 (每 120s) ──
    // 需要: sidecar ready + 配置了 peer_ids + 不在运行中
    // 原 30s 太高 — N 个 peer 每 30s 盲拉 registry 造成 N² DHT 流量；版本发布是低频事件
    if (g_hotreload_triggered and !g_discover_running and g_peer_id_count > 0) {
        // P2: 10min 兜底 — 远端 registry 变化完整事件化需 hook Kademlia RecordReceived
        const discover_interval_ms: i64 = 10 * 60 * 1000; // 10min
        if (g_last_discover_ms == 0 or (now_ms - g_last_discover_ms >= discover_interval_ms)) {
            const ready = dht_sidecar_ready();
            if (ready == 1) {
                g_discover_running = true;
                g_last_discover_ms = now_ms;
                resetScratch();
                log(LOG_INFO, "auto discover: scanning remote peers...");
                // 用 scratch 的 4KB 做 discover 响应缓冲
                var disc_buf: [4096]u8 = undefined;
                const disc_ret = discoverPeerRegistry(&disc_buf);
                if (disc_ret > 0) {
                    // discoverPeerRegistry 已经 emitCmd(discover_done) 了
                    var msg: [64]u8 = undefined;
                    const m = std.fmt.bufPrint(&msg, "auto discover done ({d}B)", .{disc_ret}) catch "";
                    log(LOG_INFO, m);
                }
                g_discover_running = false;
            }
        }
    }

    // ── 定期重发布本地 registry (每 5min) ──
    // DHT 值可能过期或被覆盖，保持自己的 registry 新鲜
    if (g_hotreload_triggered and g_publish_count > 0) {
        const publish_interval_ms: i64 = 5 * 60 * 1000; // 5 分钟
        if (g_last_publish_ms == 0 or (now_ms - g_last_publish_ms >= publish_interval_ms)) {
            const ready = dht_sidecar_ready();
            if (ready == 1) {
                resetScratch();
                _ = publishMyRegistry();
                g_last_publish_ms = now_ms;
            }
        }
    }

    g_last_tick_ms = now_ms;
}

/// 远端 peer 插件发现: 遍历 g_peer_ids，拉每个 peer 的 registry JSON
/// 对比本地已加载的插件，发现新的自动 spawn
/// 返回 JSON: {"peers":[...]} 每个 peer 包含 peer_id, found(bool), plugin_count, plugins
fn discoverPeerRegistry(resp: []u8) i32 {
    if (g_peer_id_count == 0) {
        return writeResp(resp, "{\"peers\":[],\"error\":\"no peer_ids configured\"}");
    }
    if (dht_sidecar_ready() != 1) {
        return writeResp(resp, "{\"peers\":[],\"error\":\"sidecar not ready\"}");
    }

    // 版本冲突检测暂留 Phase 21

    var peers_json: [256]u8 = undefined;
    var peers_pos: usize = 0;
    const header = "{\"peers\":[";
    @memcpy(peers_json[0..header.len], header);
    peers_pos = header.len;

    var found_peers: u8 = 0;
    var spawned_count: u8 = 0;

    var pi: u8 = 0;
    while (pi < g_peer_id_count) : (pi += 1) {
        const peer_id = g_peer_ids[pi][0..g_peer_id_lens[pi]];
        resetScratch();

        // 构造 registry key: registry/<peer_id>/plugins
        var key_buf: [64]u8 = undefined;
        var key_s: []const u8 = "";
        var ks_pos: usize = 0;
        const pre = "registry/";
        const mid = "/plugins";
        if (pre.len + peer_id.len + mid.len <= key_buf.len) {
            @memcpy(key_buf[ks_pos..][0..pre.len], pre);
            ks_pos += pre.len;
            @memcpy(key_buf[ks_pos..][0..peer_id.len], peer_id);
            ks_pos += peer_id.len;
            @memcpy(key_buf[ks_pos..][0..mid.len], mid);
            ks_pos += mid.len;
            key_s = key_buf[0..ks_pos];
        }
        const key_off = scratchWrite(key_s) orelse continue;

        // dht_get — 用 scratchAlloc 拿 2KB buffer (不再用 scratchWrite(&get_resp) 占满 scratch)
        const get_cap: i32 = 2048;
        const get_resp_off = scratchAlloc(@intCast(get_cap)) orelse continue;
        const get_len = dht_get(key_off, @intCast(key_s.len), get_resp_off, get_cap);
        if (get_len < 0) continue;
        const get_len_us: usize = @intCast(get_len);
        const off_us: usize = @intCast(get_resp_off);
        const get_resp_bytes = g_scratch[off_us..][0..get_len_us];
        if (get_resp_bytes.len == 0 or std.mem.eql(u8, get_resp_bytes, "null")) continue;

        found_peers += 1;

        // ═══════════════════════════════════════════════════════════
        // 阶段 1: 先把所有 (name, hash) 提取到本地 stack 数组
        // resetScratch 后 get_resp_bytes 会失效，必须先保存
        // ═══════════════════════════════════════════════════════════
        const MaxLocalEntries = 16;
        var local_names: [MaxLocalEntries][MAX_PLUGIN_NAME_LEN]u8 = undefined;
        var local_name_lens: [MaxLocalEntries]u8 = undefined;
        var local_hashes: [MaxLocalEntries][64]u8 = undefined;
        var local_count: u8 = 0;
        {
            var plugin_count: u8 = 0;
            var scan: usize = 0;
            while (findSubstr(get_resp_bytes[scan..], "\"name\"")) |off| {
                plugin_count += 1;
                scan += off + 6;
                if (scan >= get_resp_bytes.len) break;
            }
            var ei: u8 = 0;
            while (ei < plugin_count and ei < MaxLocalEntries) : (ei += 1) {
                const n = extractNameAt(get_resp_bytes, ei) orelse continue;
                const h = extractHashAt(get_resp_bytes, ei) orelse continue;
                if (n.len == 0 or h.len == 0) continue;
                if (n.len <= MAX_PLUGIN_NAME_LEN) {
                    @memcpy(local_names[ei][0..n.len], n);
                    local_name_lens[ei] = @intCast(n.len);
                }
                const h_slice: []const u8 = &h;
                @memcpy(local_hashes[ei][0..64], h_slice);
                local_count += 1;
            }
        }

        // resetScratch: 释放 get_resp 空间 — 给 fetch buffer 腾位置
        resetScratch();

        // ═══════════════════════════════════════════════════════════
        // 阶段 2: 遍历本地数组 — 版本检测 + fetch + spawn
        // ═══════════════════════════════════════════════════════════
        var new_versions: u8 = 0;
        var version_switches: u8 = 0;
        var di: u8 = 0;
        while (di < local_count) : (di += 1) {
            const name = local_names[di][0..local_name_lens[di]];
            const hash_slice: []const u8 = &local_hashes[di];

            // 版本冲突检测
            var is_switch = false;
            if (getLocalPluginHash(name)) |local_hash| {
                if (!std.mem.eql(u8, local_hash, hash_slice)) {
                    is_switch = true;
                } else {
                    continue; // 同名同 hash → 已安装，跳过
                }
            }

            // 版本切换: 先 unload 旧实例
            if (is_switch) {
                const old_handle = getLocalPluginHandle(name) orelse 0;
                if (old_handle > 0) {
                    var msg: [80]u8 = undefined;
                    const m = std.fmt.bufPrint(&msg, "version switch {s} handle={d}→new", .{ name, old_handle }) catch "";
                    log(LOG_WARN, m);
                    _ = plugin_unload(@intCast(old_handle));
                    removeLocalPlugin(name);
                    removeFromPublishCache(name);
                }
                version_switches += 1;
            } else {
                new_versions += 1;
            }

            // Core 零字节搬运路径 — 只传 dht_key + hash 字符串
            resetScratch();

            // 先查本地缓存是否已存在 — 避免重复拉 DHT
            const hex_off = scratchWrite(hash_slice) orelse break;
            const cached = content_cache_check(hex_off, 64);
            const wk_pre = "wasm/v1/";
            var wasm_key: [72]u8 = undefined;
            @memcpy(wasm_key[0..wk_pre.len], wk_pre);
            @memcpy(wasm_key[wk_pre.len..][0..64], local_hashes[di][0..]);
            const wk_s = wasm_key[0..72];
            const wk_off = scratchWrite(wk_s) orelse break;

            if (cached == 0) {
                // host 内部拉 DHT + 写 wasm-cache/<hash>.wasm — Core 零 buffer
                const saved = content_fetch_save(wk_off, @intCast(wk_s.len), hex_off, 64);
                if (saved == 0) continue;
            }

            // spawn_from_hash — host 从 cache 读 wasm，Core 只传 64B hash
            const cfg_off = scratchWrite("{}") orelse break;
            const name_off = scratchWrite(name) orelse break;
            const h = plugin_spawn_from_hash(name_off, @intCast(name.len), cfg_off, 2, hex_off, 64);
            if (h > 0) {
                spawned_count += 1;
                updateLocalPlugin(name, hash_slice, @intCast(h));
                addToPublishCache(name, hash_slice, 0); // host 知道 size，Core 传 0 即可
                var cmd: [MAX_CMD_LEN]u8 = undefined;
                var cp: usize = 0;
                cp += (std.fmt.bufPrint(cmd[cp..], "{{\"cmd\":\"{s}\",\"peer\":\"{s}\",\"plugin\":\"{s}\",\"handle\":{d}}}", .{ if (is_switch) "version_switched" else "discover_spawned", peer_id, name, h }) catch "").len;
                emitCmd(cmd[0..cp]);
            }
        }

        if (new_versions > 0 or version_switches > 0) {
            var ps_msg: [96]u8 = undefined;
            const pmsg = std.fmt.bufPrint(&ps_msg, "discover {s}: new={d} switch={d}", .{ peer_id, new_versions, version_switches }) catch "";
            log(LOG_INFO, pmsg);
        }

        // peer info: {"peer_id":"xxx","found":true,"plugin_count":N},
        const peer_entry_fmt = std.fmt.bufPrint(peers_json[peers_pos..], "{{\"peer_id\":\"{s}\",\"found\":true,\"plugin_count\":{d}}},", .{ peer_id, local_count }) catch "";
        if (peers_pos + peer_entry_fmt.len < peers_json.len) {
            @memcpy(peers_json[peers_pos..][0..peer_entry_fmt.len], peer_entry_fmt);
            peers_pos += peer_entry_fmt.len;
        }
    }

    if (peers_pos > 0 and peers_json[peers_pos - 1] == ',') peers_pos -= 1;
    // footer: ],"found_peers":N,"spawned":N}
    const footer_fmt = std.fmt.bufPrint(peers_json[peers_pos..], "],\"found_peers\":{d},\"spawned\":{d}}}", .{ found_peers, spawned_count }) catch "";
    if (peers_pos + footer_fmt.len < peers_json.len) {
        @memcpy(peers_json[peers_pos..][0..footer_fmt.len], footer_fmt);
        peers_pos += footer_fmt.len;
    }

    // emitCmd: discover_done
    var dc: [MAX_CMD_LEN]u8 = undefined;
    var dcp: usize = 0;
    dcp += (std.fmt.bufPrint(dc[dcp..], "{{\"cmd\":\"discover_done\",\"found_peers\":{d},\"spawned\":{d}}}", .{ found_peers, spawned_count }) catch "").len;
    emitCmd(dc[0..dcp]);

    resetScratch();
    return writeResp(resp, peers_json[0..peers_pos]);
}

/// Phase 33: 读 wasm-cache/plugins.manifest 加载 embedded plugins 到 publish cache
/// 原生壳 sidecar_ready 后写 manifest，Core 自主读（替代 coreControl register_local_plugins）
fn loadEmbeddedManifest() void {
    if (g_manifest_loaded) return; // 只加载一次

    const path = "wasm-cache/plugins.manifest";
    resetScratch();
    const path_off = scratchWrite(path) orelse return;
    const exists = fs_exists(@intCast(path_off), @intCast(path.len));
    if (exists != 1) return; // 原生壳还没写，下次再试

    const cap: i32 = 2048;
    const buf_off = scratchAlloc(@intCast(cap)) orelse return;
    const n = fs_read(@intCast(path_off), @intCast(path.len), buf_off, cap);
    if (n <= 2) return; // "[]" = 2 字节，空数组

    const buf_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(buf_off)));
    const json = buf_ptr[0..@intCast(n)];
    log(LOG_INFO, "loading wasm-cache/plugins.manifest");

    // 简单字符串搜索解析 JSON 数组
    var scan: usize = 0;
    while (scan < json.len and g_publish_count < MAX_PUBLISH_PLUGINS) {
        const name_hk = std.mem.indexOfPos(u8, json, scan, "\"name\":\"") orelse break;
        const name_start = name_hk + "\"name\":\"".len;
        const name_end = std.mem.indexOfScalarPos(u8, json, name_start, '"') orelse break;
        const name = json[name_start..name_end];

        const hash_hk = std.mem.indexOfPos(u8, json, name_end, "\"hash\":\"") orelse break;
        const hash_start = hash_hk + "\"hash\":\"".len;
        const hash_end = std.mem.indexOfScalarPos(u8, json, hash_start, '"') orelse break;
        const hash = json[hash_start..hash_end];

        const size_hk = std.mem.indexOfPos(u8, json, hash_end, "\"size\":") orelse break;
        const num_start = size_hk + "\"size\":".len;
        var size: u32 = 0;
        var sp = num_start;
        while (sp < json.len and json[sp] >= '0' and json[sp] <= '9') {
            size = size * 10 + @as(u32, @intCast(json[sp] - '0'));
            sp += 1;
        }
        scan = sp;

        if (name.len == 0 or hash.len != MAX_PLUGIN_HASH_LEN) continue;

        addToPublishCache(name, hash, size);
        var tmp: [80]u8 = undefined;
        const m = std.fmt.bufPrint(&tmp, "manifest: loaded {s} hash={s}...", .{ name, hash[0..8] }) catch "";
        log(LOG_INFO, m);
    }

    g_manifest_loaded = true;
}

/// 构建并 publish 本节点的插件 registry 到 DHT
/// 自动获取 peer_id，同时写 per-peer key 和 global fallback
/// 返回 1 成功，0 失败
fn publishMyRegistry() u32 {
    // Phase 33: 首次 publish 前尝试读 wasm-cache/plugins.manifest
    // 原生壳 sidecar_ready 后写 manifest，Core 自主读取
    loadEmbeddedManifest();

    if (g_publish_count == 0) {
        log(LOG_WARN, "publish_registry: no local plugins registered");
        return 0;
    }
    if (dht_sidecar_ready() != 1) {
        log(LOG_WARN, "publish_registry: sidecar not ready");
        return 0;
    }
    resetScratch();

    // 1. 调 dht_node_info 拿 peer_id
    const ni_cap: i32 = 512;
    const ni_buf_off = scratchAlloc(@intCast(ni_cap)) orelse return 0;
    const ni_len = dht_node_info(ni_buf_off, ni_cap);
    if (ni_len <= 0) return 0;
    const ni_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(ni_buf_off)));
    const ni_json = ni_ptr[0..@intCast(ni_len)];
    const peer_id = extractPeerId(ni_json);

    // 2. 构建 registry JSON（含 host 资源画像）
    const reg_cap: i32 = 4096;
    const reg_buf_off = scratchAlloc(@intCast(reg_cap)) orelse return 0;
    const reg_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(reg_buf_off)));
    const reg_slice: []u8 = reg_ptr[0..@intCast(reg_cap)];
    var reg_pos: usize = 0;

    // {"peer_id":"<peer_id>","plugins":[
    const header_fmt = std.fmt.bufPrint(reg_slice[reg_pos..], "{{\"peer_id\":\"{s}\",\"plugins\":[", .{peer_id}) catch "";
    @memcpy(reg_slice[reg_pos..][0..header_fmt.len], header_fmt);
    reg_pos += header_fmt.len;

    // 逐个 plugin
    var pi: u8 = 0;
    while (pi < g_publish_count) : (pi += 1) {
        if (pi > 0) {
            reg_slice[reg_pos] = ',';
            reg_pos += 1;
        }
        const name = g_publish_names[pi][0..g_publish_name_lens[pi]];
        const hash = g_publish_hashes[pi][0..g_publish_hash_lens[pi]];
        const entry_fmt = std.fmt.bufPrint(reg_slice[reg_pos..], "{{\"name\":\"{s}\",\"hash\":\"{s}\",\"size\":{d}}}", .{ name, hash, g_publish_sizes[pi] }) catch "";
        @memcpy(reg_slice[reg_pos..][0..entry_fmt.len], entry_fmt);
        reg_pos += entry_fmt.len;
    }
    // ]}
    reg_slice[reg_pos] = ']';
    reg_pos += 1;

    // 追加 host 资源画像（host_snapshot 采集的 JSON，直接嵌入）
    reg_slice[reg_pos] = ',';
    reg_pos += 1;
    const host_label = "\"host\":";
    @memcpy(reg_slice[reg_pos..][0..host_label.len], host_label);
    reg_pos += host_label.len;
    // 调 host_snapshot 写进 scratch 尾部（scratchAlloc 已分配 reg_buf，用独立小缓冲）
    var host_buf: [1024]u8 = undefined;
    const host_off: u32 = @intCast(@intFromPtr(&host_buf[0]));
    const host_len = host_snapshot(@intCast(host_off), @intCast(host_buf.len));
    if (host_len > 0) {
        @memcpy(reg_slice[reg_pos..][0..@intCast(host_len)], host_buf[0..@intCast(host_len)]);
        reg_pos += @intCast(host_len);
    } else {
        // snapshot 失败时写空对象，保持 JSON 合法
        const empty = "{}";
        @memcpy(reg_slice[reg_pos..][0..empty.len], empty);
        reg_pos += empty.len;
    }

    reg_slice[reg_pos] = '}';
    reg_pos += 1;
    const reg_json = reg_slice[0..reg_pos];

    // 3. 构建 registry key: registry/<peer_id>/plugins 或 fallback registry/plugins
    var key_buf: [128]u8 = undefined;
    var key_pos: usize = 0;
    if (peer_id.len > 0 and "registry/".len + peer_id.len + "/plugins".len <= key_buf.len) {
        @memcpy(key_buf[key_pos..][0.."registry/".len], "registry/");
        key_pos += "registry/".len;
        @memcpy(key_buf[key_pos..][0..peer_id.len], peer_id);
        key_pos += peer_id.len;
        @memcpy(key_buf[key_pos..][0.."/plugins".len], "/plugins");
        key_pos += "/plugins".len;
    } else {
        @memcpy(key_buf[0.."registry/plugins".len], "registry/plugins");
        key_pos = "registry/plugins".len;
    }
    const key_s = key_buf[0..key_pos];

    // 4. publish per-peer key
    const key_off = scratchWrite(key_s) orelse return 0;
    const reg_off = scratchWrite(reg_json) orelse return 0;
    const ok_per = dht_put(key_off, @intCast(key_s.len), reg_off, @intCast(reg_json.len), 0, 0, 2);
    var msg: [80]u8 = undefined;
    if (ok_per == 1) {
        const m = std.fmt.bufPrint(&msg, "publish registry → {s} ({d}B, {d} plugins)", .{ key_s, reg_json.len, g_publish_count }) catch "";
        log(LOG_INFO, m);
    } else {
        const m = std.fmt.bufPrint(&msg, "publish registry per-peer FAILED: {s}", .{key_s}) catch "";
        log(LOG_WARN, m);
    }

    // 5. 兼容 fallback: 同时 publish 全局 registry/plugins
    if (key_pos != "registry/plugins".len or !std.mem.eql(u8, key_s, "registry/plugins")) {
        const key_fb_off = scratchWrite("registry/plugins") orelse return 0;
        const ok_fb = dht_put(key_fb_off, @intCast("registry/plugins".len), reg_off, @intCast(reg_json.len), 0, 0, 2);
        if (ok_fb == 1) {
            log(LOG_INFO, "publish registry → registry/plugins (global fallback)");
        }
    }

    // 6. 通知 Native
    var cmd: [MAX_CMD_LEN]u8 = undefined;
    var cp: usize = 0;
    cp += (std.fmt.bufPrint(cmd[cp..], "{{\"cmd\":\"registry_published\",\"plugins\":{d}}}", .{g_publish_count}) catch "").len;
    emitCmd(cmd[0..cp]);

    return 1;
}

/// Core 冷启动缓存恢复 — 扫描 wasm-cache/ 里已有的 .wasm，自动 spawn
/// Phase 31: 重启后自动恢复之前 discover 过的插件，不用等 fetch
fn restoreFromCache() void {
    log(LOG_INFO, "=== restore from cache start ===");
    resetScratch();

    // 1. 枚举缓存列表 → JSON 数组 ["hash1","hash2",...]
    const list_cap: i32 = 4096;
    const list_off = scratchAlloc(@intCast(list_cap)) orelse return;
    const n = content_cache_list(list_off, list_cap);
    if (n <= 0 or n == 2) {
        // "[]" = 2 字节，空数组
        log(LOG_INFO, "cache empty — nothing to restore");
        return;
    }
    const list_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(list_off)));
    const json = list_ptr[0..@intCast(n)];
    log(LOG_INFO, "cache list retrieved");

    // 2. 遍历 JSON 数组 — 提取每个 hash，自动 spawn_from_hash
    var restored_count: u32 = 0;
    var scan: usize = 0;
    while (scan < json.len) {
        const q_off = std.mem.indexOfScalarPos(u8, json, scan, '"') orelse break;
        const q2 = std.mem.indexOfScalarPos(u8, json, q_off + 1, '"') orelse break;
        const hash = json[q_off + 1 .. q2];
        scan = q2 + 1;

        if (hash.len != 64) continue;

        // 用 hash 作为临时 name (core-restored-<前8位>)
        // 实际应用中可以保存 hash→name 映射，但 Phase 31 先自动 spawn
        resetScratch();
        const hex_off = scratchWrite(hash) orelse continue;
        const cfg_off = scratchWrite("{}") orelse continue;
        const name_buf = "core-restored";
        const name_off = scratchWrite(name_buf) orelse continue;

        const h = plugin_spawn_from_hash(
            @intCast(name_off),
            @intCast(name_buf.len),
            @intCast(cfg_off),
            2,
            @intCast(hex_off),
            64,
        );
        if (h > 0) {
            restored_count += 1;
            const short_hash = hash[0..8];
            updateLocalPlugin(short_hash, hash, @intCast(h));
            addToPublishCache(short_hash, hash, 0);
            var tmp: [80]u8 = undefined;
            const m = std.fmt.bufPrint(&tmp, "restored: handle={d} hash={s}...", .{ h, hash[0..8] }) catch "";
            log(LOG_INFO, m);
        }
    }

    var msg: [64]u8 = undefined;
    const final = std.fmt.bufPrint(&msg, "=== restore done ({d} plugins) ===", .{restored_count}) catch "";
    log(LOG_INFO, final);
}

/// 完整热加载演示链 (Phase 28: 零字节搬运版本)
/// dht_get registry → cache_check → fetch_save(没命中) → spawn_from_hash
fn runHotreloadDemo() void {
    log(LOG_INFO, "=== hotreload demo start ===");

    // 1. dht_get("registry/plugins") 拿索引
    const registry_key_off = scratchWrite("registry/plugins") orelse return;
    const registry_cap: i32 = 4096;
    const registry_buf_off = scratchAlloc(@intCast(registry_cap)) orelse return;
    const registry_len = dht_get(
        @intCast(registry_key_off),
        @intCast("registry/plugins".len),
        registry_buf_off,
        registry_cap,
    );
    if (registry_len <= 0) {
        log(LOG_WARN, "hotreload: registry get returned no data (not found, timeout, or fetch error); see host [dht] log");
        return;
    }
    const reg_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(registry_buf_off)));
    const registry = reg_ptr[0..@intCast(registry_len)];
    log(LOG_INFO, "hotreload: got registry");

    // 2. 遍历 registry plugins — Core 零字节搬运，只传 hash
    var idx: usize = 0;
    while (idx < 3) {
        const name = extractNameAt(registry, idx) orelse break;
        const hash = extractHashAt(registry, idx) orelse break;

        // 每次循环 resetScratch — 保持小 scratch 整洁
        resetScratch();

        const hash_slice: []const u8 = &hash;
        const hash_off = scratchWrite(hash_slice) orelse break;

        // 缓存优先: content_cache_check(hash)
        const cached = content_cache_check(hash_off, @intCast(hash.len));
        if (cached == 0) {
            // 缓存 miss → host 内部从 DHT 拉 + 写 cache，Core 全程零 buffer
            const key = std.fmt.bufPrint(&g_scratch, "wasm/v1/{s}", .{&hash}) catch break;
            const key_off = scratchWrite(key) orelse break;
            const saved = content_fetch_save(key_off, @intCast(key.len), hash_off, @intCast(hash.len));
            if (saved == 0) {
                log(LOG_WARN, "hotreload: fetch_save failed");
                idx += 1;
                continue;
            }
            log(LOG_INFO, "hotreload: fetched from DHT + saved to cache");
        } else {
            log(LOG_INFO, "hotreload: cache hit");
        }

        // spawn_from_hash — host 从 cache 文件读 wasm，Core 只传 64B hash
        resetScratch();
        const cfg_off = scratchWrite("{}") orelse break;
        const name_off = scratchWrite(name) orelse break;
        const h_off = scratchWrite(hash_slice) orelse break;
        const handle = plugin_spawn_from_hash(
            @intCast(name_off),
            @intCast(name.len),
            @intCast(cfg_off),
            2,
            @intCast(h_off),
            @intCast(hash.len),
        );

        updateLocalPlugin(name, hash_slice, @intCast(handle));
        addToPublishCache(name, hash_slice, 0);

        var tmp: [64]u8 = undefined;
        const n = std.fmt.bufPrint(&tmp, "hotreload: spawn handle={d}", .{handle}) catch break;
        log(LOG_INFO, n);

        idx += 1;
    }

    log(LOG_INFO, "=== hotreload demo done ===");
    emitCmd("{\"cmd\":\"hotreload_done\",\"spawn\":true}");
}

export fn core_deinit() void {
    log(LOG_INFO, "core_deinit");
    g_initialized = false;
    // 清空 outbox
    g_cmd_head = 0;
    g_cmd_tail = 0;
}

/// core_poll_cmd: Native 壳每帧调用，读走 Core 发出的命令
/// 返回值: 命令 JSON 的 WASM memory 绝对偏移；-1 表示队列为空
/// 命令存在 g_scratch 绝对偏移位置（供 Native 直接读）
export fn core_poll_cmd() i32 {
    if (g_cmd_tail == g_cmd_head) return -1;
    const idx = g_cmd_tail;
    g_cmd_tail = @intCast((g_cmd_tail + 1) % MAX_CMD_COUNT);
    const len = g_cmd_len[idx];
    // 拷贝到 g_scratch 里让 Native 能读（用绝对偏移）
    const base: u32 = @intCast(@intFromPtr(&g_scratch[0]));
    @memcpy(g_scratch[0..len], g_cmd_buf[idx][0..len]);
    if (len < g_scratch.len) g_scratch[len] = 0;
    return @intCast(base);
}

/// 非 running 状态后自动 unload 插件（释放 PM 资源）
fn autoUnload(json: []const u8) void {
    if (json.len == 0) return;
    const handle = extractHandle(json);
    if (handle <= 0) return;
    resetScratch();
    g_unload_total += 1;
    // 同步移除本地 registry 缓存（保持版本对比基线一致）
    const name = extractName(json);
    if (name.len > 0) {
        removeLocalPlugin(name);
        removeFromPublishCache(name);
    }
    const msg = std.fmt.bufPrint(&g_scratch, "auto_unload handle={d} ({s})", .{ handle, name }) catch "auto_unload";
    log(LOG_INFO, msg);
    _ = plugin_unload(@intCast(handle));
    // 通知 Native: Core 主动 unload 了一个插件
    var cmd: [MAX_CMD_LEN]u8 = undefined;
    const c = std.fmt.bufPrint(&cmd, "{{\"cmd\":\"plugin_unloaded\",\"handle\":{d}}}", .{handle}) catch return;
    emitCmd(c);
}

const FailureKind = enum { failed, timeout };

fn smartHandleEvent(json: []const u8, kind: FailureKind) void {
    if (json.len == 0) return;
    const handle = extractHandle(json);
    if (handle <= 0) return;
    const name = extractName(json);
    const count = incRespawnCount(@intCast(handle));
    if (count <= 3) {
        // respawn
        const cfg_off = scratchWrite("{}") orelse {
            autoUnload(json);
            return;
        };
        const res = plugin_respawn(@intCast(handle), cfg_off, 2);
        resetScratch();
        g_respawn_total += 1;
        // respawn 成功且 handle 变了 → 同步更新本地 registry 缓存
        if (res > 0 and res != handle and name.len > 0) {
            if (getLocalPluginHash(name)) |hash| {
                updateLocalPlugin(name, hash, @intCast(res));
                var msg: [80]u8 = undefined;
                const m = std.fmt.bufPrint(&msg, "respawn: {s} handle {d}→{d}", .{ name, handle, res }) catch "";
                log(LOG_INFO, m);
            }
        }
        const msg = std.fmt.bufPrint(&g_scratch, "respawn handle={d} attempt={d}→new={d}", .{ handle, count, res }) catch "";
        log(LOG_WARN, msg);
        // 通知 Native: Core 完成了 respawn
        var cmd: [MAX_CMD_LEN]u8 = undefined;
        const c = std.fmt.bufPrint(&cmd, "{{\"cmd\":\"plugin_respawned\",\"old_handle\":{d},\"new_handle\":{d},\"attempt\":{d}}}", .{ handle, res, count }) catch return;
        emitCmd(c);
    } else {
        // 超过 3 次 → 放弃，unload
        resetScratch();
        g_unload_total += 1;
        // 同步移除本地 registry 缓存
        if (name.len > 0) {
            removeLocalPlugin(name);
            removeFromPublishCache(name);
        }
        const msg = std.fmt.bufPrint(&g_scratch, "give up respawn handle={d} (3x), unload", .{handle}) catch "";
        log(LOG_ERROR, msg);
        _ = plugin_unload(@intCast(handle));
        // 通知 Native: Core 放弃 respawn 并 unload
        var cmd: [MAX_CMD_LEN]u8 = undefined;
        const c = std.fmt.bufPrint(&cmd, "{{\"cmd\":\"plugin_gave_up\",\"handle\":{d}}}", .{handle}) catch return;
        emitCmd(c);
    }
    _ = kind;
}

/// Phase 35: 从 JSON 里提取整数字段（如 "routing_peers":3）
fn extractIntField(json: []const u8, field: []const u8) ?i32 {
    var key_buf: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\":", .{field}) catch return null;
    const pos = std.mem.indexOf(u8, json, key) orelse return null;
    const num_start = pos + key.len;
    var val: i32 = 0;
    var i = num_start;
    if (i < json.len and json[i] == '-') i += 1;
    const digits_start = i;
    while (i < json.len and json[i] >= '0' and json[i] <= '9') {
        val = val * 10 + @as(i32, @intCast(json[i] - '0'));
        i += 1;
    }
    if (i == digits_start) return null;
    if (num_start < json.len and json[num_start] == '-') val = -val;
    return val;
}

/// Phase 35: Core 自主 DHT 拓扑轮询 — 每 5s 对比 routing_peers / store_count
/// 替代已删除的 on_event type 2 (new_node) / type 3 (dht_change):
///   routing_peers 增加 → 有新节点加入路由表 → 立即 discover 找新插件
///   store_count 变化  → DHT 存储变化（可能是新 registry 写入）→ 立即 discover + republish
fn pollDhtTopology() void {
    if (dht_sidecar_ready() != 1) return;

    resetScratch();
    const cap: i32 = 512;
    const buf_off = scratchAlloc(@intCast(cap)) orelse return;
    const n = dht_node_info(buf_off, cap);
    if (n <= 0) return;

    const buf_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(buf_off)));
    const json = buf_ptr[0..@intCast(n)];

    const routing = extractIntField(json, "routing_peers") orelse return;
    const store = extractIntField(json, "store_count") orelse return;

    // 首次采样: 只记录基线，不触发
    if (g_last_routing_peers < 0) {
        g_last_routing_peers = routing;
        g_last_store_count = store;
        return;
    }

    const routing_increased = routing > g_last_routing_peers;
    const store_changed = store != g_last_store_count;

    if (routing_increased) {
        log(LOG_INFO, "dht topology: routing_peers increased → trigger discover");
        g_last_discover_ms = 0; // core_tick 下一轮立即 discover
    }
    if (store_changed) {
        log(LOG_INFO, "dht topology: store_count changed → trigger discover + republish");
        g_last_discover_ms = 0;
        g_last_publish_ms = 0; // core_tick 下一轮立即 republish
    }

    g_last_routing_peers = routing;
    g_last_store_count = store;
}

/// Core 自主 PM 轮询 — 每 300ms 从 host 拿活动插件列表，对比状态变化
/// 原生壳不再需要 snapshotAll + 状态对比 + 调 core.onEvent
fn pollPM() void {
    // ── 顺便检测 sidecar_ready 状态变化 (替代原生壳推 onEvent type=1) ──
    // 原生壳现在只需要 publish embedded plugins，Core 自己检测 sidecar 是否就绪
    if (!g_sidecar_ready_triggered) {
        const ready = dht_sidecar_ready() == 1;
        if (ready and !g_sidecar_ready_seen) {
            // false→true: sidecar 刚就绪 → publish registry + 触发首次 discover
            g_sidecar_ready_triggered = true;
            g_sidecar_ready_seen = true;
            log(LOG_INFO, "sidecar_ready (self-detected) → auto publish + start discover timer");
            if (g_publish_count > 0) {
                _ = publishMyRegistry();
                g_last_publish_ms = env_now_ms();
            }
            // 解锁 discover 定时器（即使 runHotreloadDemo 没跑也能 discover）
            g_hotreload_triggered = true;
            g_last_discover_ms = 0; // 让 core_tick 下一次立即跑 discover
        } else if (ready) {
            g_sidecar_ready_seen = true;
        }
    }

    resetScratch();
    const buf_cap: i32 = 4096;
    const buf_off = scratchAlloc(@intCast(buf_cap)) orelse return;
    const n = plugin_list_active(buf_off, buf_cap);
    if (n <= 0 or n == 2) return; // 空数组 "[]" = 2 字节

    const buf_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(buf_off)));
    const json = buf_ptr[0..@intCast(n)];

    // 正向遍历: 记录活跃 handles 位图，同时检测状态变化
    var active: [MAX_PM_TRACKED]bool = [_]bool{false} ** MAX_PM_TRACKED;

    // 遍历 JSON 数组 — 逐个找 "handle": 位置解析每个 entry
    var scan: usize = 0;
    while (scan < json.len) {
        const hk_pos = std.mem.indexOfPos(u8, json, scan, "\"handle\":") orelse break;
        const num_start = hk_pos + "\"handle\":".len;
        var handle: u32 = 0;
        var np = num_start;
        while (np < json.len and json[np] >= '0' and json[np] <= '9') {
            handle = handle * 10 + @as(u32, @intCast(json[np] - '0'));
            np += 1;
        }
        scan = np;
        if (handle == 0 or handle >= MAX_PM_TRACKED) continue;
        active[handle] = true; // 标记活跃

        // 找同一 entry 里的 state 字符串
        const state_key = "\"state\":\"";
        const state_str = blk: {
            if (std.mem.indexOfPos(u8, json, hk_pos, state_key)) |sk_pos| {
                const s_start = hk_pos + sk_pos + state_key.len;
                const s_end = std.mem.indexOfScalar(u8, json[s_start..], '"') orelse break :blk "";
                break :blk json[s_start..][0..s_end];
            }
            break :blk "";
        };
        if (state_str.len == 0) continue;

        // 找同一 entry 里的 name 字符串
        const name_str = blk: {
            if (std.mem.indexOfPos(u8, json, hk_pos, "\"name\":\"")) |nk_pos| {
                const n_start = nk_pos + "\"name\":\"".len;
                const n_end = std.mem.indexOfScalar(u8, json[n_start..], '"') orelse break :blk "";
                break :blk json[n_start..][0..n_end];
            }
            break :blk "";
        };

        // 状态映射 → code (4=completed, 5=failed, 6=timeout, 7=cancelled, 1=running等)
        const state_code: u8 = if (std.mem.eql(u8, state_str, "completed")) 4 else if (std.mem.eql(u8, state_str, "failed")) 5 else if (std.mem.eql(u8, state_str, "timeout")) 6 else if (std.mem.eql(u8, state_str, "cancelled")) 7 else 1;

        const last = g_seen_states[handle];
        const is_new = last == 0;
        const changed = !is_new and last != state_code;

        if (is_new or changed) {
            g_seen_states[handle] = state_code;
            if (changed) g_state_change_count += 1; // Phase 35: 统计 pollPM 检测到的状态变化（原 on_event 计数）
            if (state_code >= 4) {
                // 构造简化 payload — autoUnload/smartHandleEvent 接受
                var payload: [128]u8 = undefined;
                var off: usize = 0;
                off += (std.fmt.bufPrint(payload[off..], "{{\"handle\":{d},\"name\":\"", .{handle}) catch "").len;
                if (name_str.len > 0 and name_str.len + off + 4 <= payload.len) {
                    @memcpy(payload[off..][0..name_str.len], name_str);
                    off += name_str.len;
                }
                off += (std.fmt.bufPrint(payload[off..], "\"}}", .{}) catch "").len;

                if (state_code == 4 or state_code == 7) {
                    autoUnload(payload[0..off]);
                } else if (state_code == 5) {
                    smartHandleEvent(payload[0..off], .failed);
                } else if (state_code == 6) {
                    smartHandleEvent(payload[0..off], .timeout);
                }
            }
        }
    }

    // ── 反向清理: 已消失的 handle → 清除残留 g_seen_states ──
    // PM 可能重用 handle 号（unload 后分给新插件），如果旧状态残留 → pollPM 误判变化
    {
        var h: usize = 1; // handle 从 1 开始（0 无效）
        while (h < MAX_PM_TRACKED) : (h += 1) {
            if (g_seen_states[h] != 0 and !active[h]) {
                g_seen_states[h] = 0; // 清除残留
                // 残留 local_plugin / publish_cache 已在 autoUnload / smartHandleEvent 放弃路径清除
                // 这里只需要清 g_seen_states 防 handle 重用误判
            }
        }
    }
}
