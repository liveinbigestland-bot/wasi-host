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
///   on_event       (event_type, data_ptr, data_len)      → void
///   on_timer       (timer_id, cookie)                    → void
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
extern fn env_sleep_ms(ms: i32) void;
extern fn env_log(level: i32, msg_off: i32, msg_len: i32) void;

extern fn plugin_spawn(name_off: i32, name_len: i32, cfg_off: i32, cfg_len: i32, bytes_off: i32, bytes_len: i32) i32;
extern fn plugin_cancel(handle: i32) i32;
extern fn plugin_pause(handle: i32) i32;
extern fn plugin_resume(handle: i32) i32;
extern fn plugin_unload(handle: i32) i32;
extern fn plugin_respawn(handle: i32, cfg_off: i32, cfg_len: i32) i32;
extern fn plugin_state(handle: i32, state_off: i32) i32;
extern fn plugin_info(handle: i32, buf_off: i32, buf_cap: i32) i32;
extern fn plugin_list_active(buf_off: i32, buf_cap: i32) i32;

extern fn dht_get(key_off: i32, key_len: i32, buf_off: i32, buf_cap: i32) i32;
extern fn dht_put(key_off: i32, key_len: i32, val_off: i32, val_len: i32, perm: i32) i32;
extern fn dht_node_info(buf_off: i32, buf_cap: i32) i32;
extern fn dht_sidecar_ready() i32;

extern fn fs_read(path_off: i32, path_len: i32, buf_off: i32, buf_cap: i32) i32;
extern fn fs_write(path_off: i32, path_len: i32, data_off: i32, data_len: i32) i32;
extern fn fs_exists(path_off: i32, path_len: i32) i32;
extern fn fs_list_dir(path_off: i32, path_len: i32, buf_off: i32, buf_cap: i32) i32;

extern fn content_hash(bytes_off: i32, bytes_len: i32, hex_off: i32) void;
extern fn content_publish(key_off: i32, key_len: i32, val_off: i32, val_len: i32) i32;
extern fn content_fetch(key_off: i32, key_len: i32, buf_off: i32, buf_cap: i32) i32;
extern fn content_cache_check(hex_off: i32, hex_len: i32) i32;
extern fn content_cache_save(hex_off: i32, hex_len: i32, bytes_off: i32, bytes_len: i32) i32;
extern fn content_cache_list(buf_off: i32, buf_cap: i32) i32;
extern fn content_cache_clear() i32;

// 日志级别
const LOG_DEBUG: i32 = 0;
const LOG_INFO: i32 = 1;
const LOG_WARN: i32 = 2;
const LOG_ERROR: i32 = 3;

// ============================================================================
// Core 内部状态
// ============================================================================

var g_initialized: bool = false;
var g_tick_count: u64 = 0;
var g_last_tick_ms: i64 = 0;
var g_hotreload_triggered: bool = false; // 防止重复触发热加载
var g_reload_hex_index: u32 = 0; // registry 遍历下标
var g_event_count: u64 = 0; // 收到的事件总数
var g_respawn_total: u32 = 0; // 累计 respawn 次数
var g_unload_total: u32 = 0; // 累计 unload 次数
var g_last_heartbeat_ms: i64 = 0; // Core 更新的心跳时间戳（原生壳可以读）
var g_last_discover_ms: i64 = 0; // 上次 discoverPeerRegistry 触发时间（毫秒）
var g_discover_running: bool = false; // discover 正在执行，防止重入
var g_last_publish_ms: i64 = 0; // 上次 registry publish 时间（毫秒）

// respawn 计数器: handle → 已 respawn 次数 (超过 3 次就放弃)
var g_respawn_counts: [64]u8 = undefined;
var g_respawn_handles: [64]u32 = undefined;
var g_respawn_count: usize = 0;

// Core → Native 命令 outbox: 环形缓冲区
// Core 侧 emitCmd() 写入 JSON，Native 侧 core_poll_cmd() 读走
// 每条命令格式: {"cmd":"xxx","payload":{...}}
const MAX_CMD_LEN = 256;
const MAX_CMD_COUNT = 8;
var g_cmd_buf: [MAX_CMD_COUNT][MAX_CMD_LEN]u8 = undefined;
var g_cmd_len: [MAX_CMD_COUNT]u8 = undefined; // 每条命令实际长度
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
var g_scratch: [1024 * 1024]u8 = undefined;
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

/// 从原生壳传的 JSON 数组里解析 publish plugins
/// 格式: [{"name":"a.wasm","hash":"abc","size":123},{"name":"b",...}]
/// 解析到 g_publish_* 全局数组。成功返回 1，失败返回 0
fn parsePublishPlugins(json: []const u8) u32 {
    if (json.len == 0) return 0;
    g_publish_count = 0;

    // 逐个找 "name":"..." 位置
    var scan: usize = 0;
    while (g_publish_count < MAX_PUBLISH_PLUGINS) {
        const key = "\"name\":\"";
        const pos = std.mem.indexOfPos(u8, json, scan, key) orelse break;
        const val_start = pos + key.len;
        const name_end = std.mem.indexOfScalar(u8, json[val_start..], '"') orelse break;
        const name = json[val_start..][0..name_end];
        if (name.len == 0 or name.len > MAX_PLUGIN_NAME_LEN) {
            scan = val_start + name_end + 1;
            continue;
        }
        // 后面必须有同一个 plugin 对象里的 hash
        const scan_after_name = val_start + name_end + 1;
        if (std.mem.indexOfPos(u8, json, scan_after_name, "\"hash\":\"")) |hash_pos| {
            const hash_start = hash_pos + "\"hash\":\"".len;
            // hash 是 64 位 hex，直接读
            if (hash_start + 64 <= json.len) {
                const hash = json[hash_start..][0..64];
                // 找 size
                var size_val: u32 = 0;
                if (std.mem.indexOfPos(u8, json, hash_start + 64, "\"size\":")) |size_pos| {
                    const size_rest = json[size_pos + "\"size\":".len ..];
                    for (size_rest) |c| {
                        if (c >= '0' and c <= '9') {
                            size_val = size_val * 10 + @as(u32, @intCast(c - '0'));
                        } else break;
                    }
                }
                // 存
                const idx = g_publish_count;
                @memcpy(g_publish_names[idx][0..name.len], name);
                g_publish_name_lens[idx] = @intCast(name.len);
                @memcpy(g_publish_hashes[idx][0..64], hash);
                g_publish_hash_lens[idx] = 64;
                g_publish_sizes[idx] = size_val;
                g_publish_count += 1;
            }
        }
        scan = val_start + name_end + 1;
    }
    return 1;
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

    log(LOG_INFO, "core initialized");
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
            3,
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

        var bytes_off: i32 = 0;
        var bytes_len: i32 = 0;

        if (wasm_key.len > 0) {
            // 模式 1: "name|cfg|wasm_key" — 用 content_fetch 拿 bytes
            const key_off = scratchWrite(wasm_key) orelse return -1;
            const cap: i32 = 8 * 1024 * 1024; // 8MB
            bytes_off = scratchAlloc(@intCast(cap)) orelse return -1;
            const fetched = content_fetch(
                @intCast(key_off),
                @intCast(wasm_key.len),
                bytes_off,
                cap,
            );
            if (fetched > 0) {
                bytes_len = fetched;
                log(LOG_INFO, "plugin_spawn: loaded wasm from DHT");
            } else {
                log(LOG_WARN, "plugin_spawn: content_fetch failed, fallback to file");
                bytes_off = 0;
                bytes_len = 0;
            }
        }

        const handle = plugin_spawn(
            @intCast(name_off),
            @intCast(name.len),
            @intCast(cfg_off),
            @intCast(cfg.len),
            bytes_off,
            bytes_len,
        );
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

    // ── register_local_plugins: 原生壳告诉 Core 内嵌的插件清单 ──
    // params = JSON 数组: [{"name":"a.wasm","hash":"abc...","size":123}, ...]
    if (std.mem.eql(u8, action, "register_local_plugins")) {
        resetScratch();
        const got = parsePublishPlugins(params);
        var tmp: [48]u8 = undefined;
        const n = std.fmt.bufPrint(&tmp, "{{\"registered\":{d},\"ok\":{d}}}", .{ g_publish_count, got }) catch return -1;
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

    // ── core_metrics: Core 自监控状态 ──
    if (std.mem.eql(u8, action, "core_metrics")) {
        const now_ms = env_now_ms();
        var tmp: [256]u8 = undefined;
        const n = std.fmt.bufPrint(&tmp, "{{\"tick_count\":{d},\"events\":{d},\"respawns\":{d},\"unloads\":{d},\"last_heartbeat\":{d},\"now\":{d},\"local_plugins\":{d},\"publish_plugins\":{d},\"peer_ids\":{d},\"discover_running\":{},\"hotreload_done\":{}}}", .{
            g_tick_count,        g_event_count,      g_respawn_total,       g_unload_total,
            g_last_heartbeat_ms, now_ms,             g_local_plugin_count,  g_publish_count,
            g_peer_id_count,     g_discover_running, g_hotreload_triggered,
        }) catch return -1;
        return writeResp(resp, n);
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

export fn core_tick() void {
    if (!g_initialized) return;
    g_tick_count += 1;

    const now_ms = env_now_ms();
    g_last_heartbeat_ms = now_ms; // 更新心跳！让原生壳知道 Core 活着

    // 每秒打一条 alive log
    if (g_tick_count % 50 == 0) {
        log(LOG_DEBUG, "tick alive");
    }

    // sidecar ready 后触发热加载演示链（只触发一次）
    if (!g_hotreload_triggered and g_tick_count > 10) {
        const ready = dht_sidecar_ready();
        if (ready == 1) {
            runHotreloadDemo();
            g_hotreload_triggered = true;
        }
    }

    // ── 自动 discover 远端 peer 插件 + 版本冲突热更新 (每 30s) ──
    // 需要: sidecar ready + 配置了 peer_ids + 不在运行中
    if (g_hotreload_triggered and !g_discover_running and g_peer_id_count > 0) {
        const discover_interval_ms: i64 = 30 * 1000;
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

        // dht_get
        var get_resp: [512]u8 = undefined;
        const get_resp_off = scratchWrite(&get_resp) orelse continue;
        const get_len = dht_get(key_off, @intCast(key_s.len), get_resp_off, @intCast(get_resp.len));
        if (get_len < 0) continue;
        const get_len_us: usize = @intCast(get_len);
        const off_us: usize = @intCast(get_resp_off);
        const get_resp_bytes = g_scratch[off_us..][0..get_len_us];
        if (get_resp_bytes.len == 0 or std.mem.eql(u8, get_resp_bytes, "null")) continue;

        found_peers += 1;

        // 数 plugins 数量
        var plugin_count: u8 = 0;
        var scan: usize = 0;
        while (findSubstr(get_resp_bytes[scan..], "\"name\"")) |off| {
            plugin_count += 1;
            scan += off + 6;
            if (scan >= get_resp_bytes.len) break;
        }

        // 遍历远端 peer 的所有 plugins，检查版本冲突
        var new_versions: u8 = 0;
        var version_switches: u8 = 0;
        var pi2: u8 = 0;
        while (pi2 < plugin_count and pi2 < MAX_LOCAL_PLUGINS) : (pi2 += 1) {
            const name = extractNameAt(get_resp_bytes, pi2) orelse continue;
            const hash = extractHashAt(get_resp_bytes, pi2) orelse continue;
            if (name.len == 0 or hash.len == 0) continue;

            // 版本冲突检测
            var is_switch = false;
            const hash_slice: []const u8 = &hash;
            if (getLocalPluginHash(name)) |local_hash| {
                if (!std.mem.eql(u8, local_hash, hash_slice)) {
                    // 同名不同 hash → 版本冲突！
                    is_switch = true;
                } else {
                    // 同名同 hash → 已安装，跳过
                    continue;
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

            // 走完整热加载: content_fetch → plugin_spawn(bytes)
            var wasm_key: [64]u8 = undefined;
            var wk_pos: usize = 0;
            const wk_pre = "wasm/v1/";
            if (wk_pre.len + hash.len <= wasm_key.len) {
                @memcpy(wasm_key[wk_pos..][0..wk_pre.len], wk_pre);
                wk_pos += wk_pre.len;
                @memcpy(wasm_key[wk_pos..][0..hash.len], hash);
                wk_pos += hash.len;
            }
            const wk_s = wasm_key[0..wk_pos];
            const wk_off = scratchWrite(wk_s) orelse continue;

            var fetch_resp: [1024 * 1024]u8 = undefined;
            const fetch_off = scratchWrite(&fetch_resp) orelse continue;
            const fetch_len = content_fetch(wk_off, @intCast(wk_s.len), fetch_off, @intCast(fetch_resp.len));
            if (fetch_len > 0) {
                const bytes_off = fetch_off;
                const bytes_len: i32 = fetch_len;
                var cfg_buf: [32]u8 = undefined;
                @memcpy(cfg_buf[0..2], "{}");
                const cfg_off = scratchWrite(cfg_buf[0..2]) orelse continue;
                const h = plugin_spawn(scratchWrite(name) orelse continue, @intCast(name.len), cfg_off, 2, bytes_off, @intCast(bytes_len));
                if (h > 0) {
                    spawned_count += 1;
                    updateLocalPlugin(name, hash_slice, @intCast(h));
                    // 加入 publish 缓存 — 让 version switch/new spawn 的插件也被 publish
                    addToPublishCache(name, hash_slice, @intCast(@abs(bytes_len)));
                    // 持久化 wasm 字节码到本地缓存 — 下次重启不用再从 DHT 拉
                    const hex_off_cs = scratchWrite(hash_slice) orelse continue;
                    const saved = content_cache_save(hex_off_cs, @intCast(hash_slice.len), bytes_off, bytes_len);
                    if (saved == 1) log(LOG_DEBUG, "discover: saved wasm to cache");
                    var cmd: [MAX_CMD_LEN]u8 = undefined;
                    var cp: usize = 0;
                    if (is_switch) {
                        const p1 = "{\"cmd\":\"version_switched\",\"peer\":\"";
                        @memcpy(cmd[cp..][0..p1.len], p1);
                        cp += p1.len;
                        @memcpy(cmd[cp..][0..peer_id.len], peer_id);
                        cp += peer_id.len;
                        const p2 = "\",\"plugin\":\"";
                        @memcpy(cmd[cp..][0..p2.len], p2);
                        cp += p2.len;
                        @memcpy(cmd[cp..][0..name.len], name);
                        cp += name.len;
                        const p3 = "\"}";
                        @memcpy(cmd[cp..][0..p3.len], p3);
                        cp += p3.len;
                    } else {
                        const p1 = "{\"cmd\":\"discover_spawned\",\"peer\":\"";
                        @memcpy(cmd[cp..][0..p1.len], p1);
                        cp += p1.len;
                        @memcpy(cmd[cp..][0..peer_id.len], peer_id);
                        cp += peer_id.len;
                        const p2 = "\",\"plugin\":\"";
                        @memcpy(cmd[cp..][0..p2.len], p2);
                        cp += p2.len;
                        @memcpy(cmd[cp..][0..name.len], name);
                        cp += name.len;
                        const p3 = "\",\"handle\":";
                        @memcpy(cmd[cp..][0..p3.len], p3);
                        cp += p3.len;
                        const hp = std.fmt.bufPrint(cmd[cp..], "{d}}}", .{h}) catch "";
                        cp += hp.len;
                    }
                    emitCmd(cmd[0..cp]);
                }
            }
        }

        // peer info: {"peer_id":"xxx","found":true,"plugin_count":N},
        const peer_entry_fmt = std.fmt.bufPrint(peers_json[peers_pos..], "{{\"peer_id\":\"{s}\",\"found\":true,\"plugin_count\":{d}}},", .{ peer_id, plugin_count }) catch "";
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

/// 构建并 publish 本节点的插件 registry 到 DHT
/// 自动获取 peer_id，同时写 per-peer key 和 global fallback
/// 返回 1 成功，0 失败
fn publishMyRegistry() u32 {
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

    // 2. 构建 registry JSON
    const reg_cap: i32 = 1024;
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
    reg_slice[reg_pos] = '}';
    reg_pos += 1;
    const reg_json = reg_slice[0..reg_pos];

    // 3. 构建 registry key: registry/<peer_id>/plugins 或 fallback registry/plugins
    var key_buf: [64]u8 = undefined;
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
    const ok_per = dht_put(key_off, @intCast(key_s.len), reg_off, @intCast(reg_json.len), 3);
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
        const ok_fb = dht_put(key_fb_off, @intCast("registry/plugins".len), reg_off, @intCast(reg_json.len), 3);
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

/// 完整热加载演示链: dht_get registry → 解析 hash → content_fetch wasm → plugin_spawn(bytes路径)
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
        log(LOG_WARN, "hotreload: registry not found");
        return;
    }
    const reg_ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(registry_buf_off)));
    const registry = reg_ptr[0..@intCast(registry_len)];
    log(LOG_INFO, "hotreload: got registry");

    // 2. 遍历 registry plugins，逐个 fetch + spawn + cache
    var idx: usize = 0;
    while (idx < 3) {
        const name = extractNameAt(registry, idx) orelse break;
        const hash = extractHashAt(registry, idx) orelse break;

        // 缓存优先: content_cache_check(hash)
        const hash_off = scratchWrite(&hash) orelse break;
        const cached = content_cache_check(@intCast(hash_off), @intCast(hash.len));
        var wasm_len: i32 = 0;
        const wasm_cap: i32 = 8 * 1024 * 1024;
        const wasm_off = scratchAlloc(@intCast(wasm_cap)) orelse break;

        if (cached == 1) {
            // 缓存命中 → fs_read("wasm-cache/<hash>.wasm")
            log(LOG_INFO, "hotreload: cache hit, loading from disk");
            const path = std.fmt.bufPrint(&g_scratch, "wasm-cache/{s}.wasm", .{&hash}) catch break;
            const path_off = scratchWrite(path) orelse break;
            wasm_len = fs_read(@intCast(path_off), @intCast(path.len), wasm_off, wasm_cap);
            if (wasm_len <= 0) {
                log(LOG_WARN, "hotreload: cache read failed, try DHT");
                const key = std.fmt.bufPrint(&g_scratch, "wasm/v1/{s}", .{&hash}) catch break;
                const key_off = scratchWrite(key) orelse break;
                wasm_len = content_fetch(@intCast(key_off), @intCast(key.len), wasm_off, wasm_cap);
            } else {
                log(LOG_INFO, "hotreload: loaded from cache");
            }
        } else {
            // 缓存 miss → content_fetch DHT
            const key = std.fmt.bufPrint(&g_scratch, "wasm/v1/{s}", .{&hash}) catch break;
            const key_off = scratchWrite(key) orelse break;
            wasm_len = content_fetch(@intCast(key_off), @intCast(key.len), wasm_off, wasm_cap);
            if (wasm_len <= 0) {
                log(LOG_WARN, "hotreload: content_fetch failed");
                idx += 1;
                continue;
            }
            log(LOG_INFO, "hotreload: fetched from DHT");
            // 持久化到缓存
            const saved = content_cache_save(@intCast(hash_off), @intCast(hash.len), wasm_off, wasm_len);
            if (saved == 1) log(LOG_INFO, "hotreload: saved to cache");
        }

        if (wasm_len <= 0) {
            idx += 1;
            continue;
        }

        // spawn: 直传 wasm bytes
        const cfg_json = "{}";
        const name_off = scratchWrite(name) orelse break;
        const cfg_off = scratchWrite(cfg_json) orelse break;
        const handle = plugin_spawn(
            @intCast(name_off),
            @intCast(name.len),
            @intCast(cfg_off),
            @intCast(cfg_json.len),
            wasm_off,
            wasm_len,
        );
        // 把 spawn 的插件记入本地 registry 缓存 — 版本对比的基础
        const hash_slice_hd: []const u8 = &hash;
        updateLocalPlugin(name, hash_slice_hd, @intCast(handle));
        // 同时加入 publish 缓存 — Core spawn 的插件也能被其他 peer discover
        addToPublishCache(name, hash_slice_hd, @intCast(@abs(wasm_len)));
        var tmp: [64]u8 = undefined;
        const n = std.fmt.bufPrint(&tmp, "hotreload: spawn handle={d}", .{handle}) catch break;
        log(LOG_INFO, n);

        idx += 1;
    }

    log(LOG_INFO, "=== hotreload demo done ===");
    // 通知 Native: hotreload 演示完成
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
    return @intCast(base);
}

export fn on_event(event_type: u32, data_ptr: [*]const u8, data_len: u32) void {
    if (!g_initialized) return;
    g_event_count += 1;
    g_last_heartbeat_ms = env_now_ms();
    const data = if (data_len > 0) data_ptr[0..data_len] else "";
    switch (event_type) {
        1 => {
            // sidecar ready → 自动 publish 本地 registry + 自动 discover
            log(LOG_INFO, "sidecar_ready → auto publish registry + discover");
            resetScratch();
            if (g_publish_count > 0) {
                _ = publishMyRegistry();
                g_last_publish_ms = env_now_ms();
            }
            // 触发首次 discoverPeerRegistry
            g_last_discover_ms = 0; // 让下一个 tick 立即跑
        },
        2 => {
            // new_node: 新 peer 加入 DHT → 快速 discover 看有没有新插件
            log(LOG_INFO, "new_node → trigger discover");
            g_last_discover_ms = 0;
        },
        3 => {
            // dht_change: DHT 拓扑变化 → 立即 discover + 重发布自己的 registry
            log(LOG_INFO, "dht_change → trigger discover + republish");
            g_last_discover_ms = 0;
            g_last_publish_ms = 0;
        },
        4 => {
            // plugin_completed: auto-unload（正常完成，释放资源）
            resetScratch();
            log(LOG_INFO, "plugin_completed → auto-unload");
            autoUnload(data);
        },
        5 => {
            // plugin_failed: auto-respawn（最多 3 次，超过就 unload）
            resetScratch();
            log(LOG_WARN, "plugin_failed");
            smartHandleEvent(data, .failed);
        },
        6 => {
            // plugin_timeout: auto-respawn（最多 3 次）
            resetScratch();
            log(LOG_WARN, "plugin_timeout");
            smartHandleEvent(data, .timeout);
        },
        7 => {
            // plugin_cancelled: auto-unload（主动取消，不 respawn）
            resetScratch();
            log(LOG_WARN, "plugin_cancelled → auto-unload");
            autoUnload(data);
        },
        else => log(LOG_INFO, "event"),
    }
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

export fn on_timer(timer_id: u32, cookie: u64) void {
    if (!g_initialized) return;
    _ = cookie;
    log(LOG_INFO, "timer fired");
    _ = timer_id;
}
