const std = @import("std");
const json = std.json;
const builtin = @import("builtin");
const posix = std.posix;
const logging = @import("logging");

// ── Phase 1: wasm3 → wasmtime 替换 ────────────────────────────────
const wasmtime_rt = @import("wasmtime");

// wasm3 @cImport 已移除 —— Phase 1 用 wasmtime runtime 替代

const p2p_config_mod = @import("src/p2p/config.zig");
const plugin_mod = @import("src/plugin/manager.zig");
const content_mod = @import("src/plugin/content.zig");
const discovery_mod = @import("src/p2p/discovery.zig");
const sidecar_mod = @import("src/p2p/sidecar_discovery.zig");
const seeds_mod = @import("src/p2p/seeds.zig");
const control_mod = @import("src/control/server.zig");

/// 进程级分配器（runPlugin 作为线程入口时无法通过参数获得）
var g_alloc: std.mem.Allocator = undefined;
/// 进程级 wasmtime Engine 单例
var g_engine: wasmtime_rt.EngineSingleton = .{};
/// 动态插件运行时管理器（worker 完成时回写结果）
var g_plugin_manager: ?*plugin_mod.Manager = null;
/// 进程内 libp2p Discovery 实例，与控制面共用。
var g_disc: ?discovery_mod.Discovery = null;
/// 进程模式插件的 ChildProcess 指针表（handle → *ChildProcess）
var g_proc_map: std.AutoHashMap(u64, *std.process.Child) = undefined;

const plug_ai = @embedFile("plug/ai_plugin.wasm");
const plug_api = @embedFile("plug/api_plugin.wasm");
const EmbeddedPlug = struct {
    path: []const u8,
    data: []const u8,
};

// 文件级小工具：buffer 拼接
fn append(dst: []u8, off: usize, src: []const u8) usize {
    const n = @min(src.len, dst.len - off);
    @memcpy(dst[off..][0..n], src[0..n]);
    return off + n;
}
fn appendInt(dst: []u8, off: usize, v: u32) usize {
    if (off >= dst.len) return off;
    const written = std.fmt.bufPrint(dst[off..], "{d}", .{v}) catch return off;
    return off + written.len;
}

const embedded_list = [_]EmbeddedPlug{
    .{ .path = "plug/ai_plugin.wasm", .data = plug_ai },
    .{ .path = "plug/api_plugin.wasm", .data = plug_api },
};

const PlugConfig = struct {
    name: []const u8,
    embed_path: []const u8,
    mem_kb: u32,
    timeout_ms: u32,
    network: bool,
    write: bool,
    allow_host_info: bool,
    isolation: enum { thread, process } = .thread,
};

const AppConfig = struct {
    plugins: []PlugConfig,
};

const TopConfig = struct {
    p2p: ?p2p_config_mod.P2PConfig = null,
    plugins: ?[]PlugConfig = null,
    control_token: ?[]const u8 = null,
};

fn readCpuUsage() f32 {
    if (builtin.os.tag != .linux) return 0.0;
    const f = std.fs.openFileAbsolute("/proc/stat", .{}) catch return 0.0;
    defer f.close();
    var buf: [512]u8 = undefined;
    const n = f.read(&buf) catch return 0.0;
    const content = buf[0..n];
    var iter = std.mem.tokenizeAny(u8, content, " \n");
    var sum: u64 = 0;
    var idle: u64 = 0;
    var idx: u8 = 0;
    while (iter.next()) |tok| {
        const val = std.fmt.parseUnsigned(u64, tok, 10) catch {
            idx += 1;
            if (idx > 8) break;
            continue;
        };
        sum += val;
        if (idx == 4) idle = val;
        idx += 1;
        if (idx > 8) break;
    }
    if (sum == 0) return 0.0;
    return 100.0 - (@as(f32, @floatFromInt(idle)) / @as(f32, @floatFromInt(sum)) * 100.0);
}

fn getCpuCores() u32 {
    return @intCast(std.Thread.getCpuCount() catch @as(usize, 1));
}

var os_name_buf: [32]u8 = undefined;

fn initOsNameBuf() void {
    const name = @tagName(builtin.os.tag);
    @memcpy(os_name_buf[0..name.len], name);
    os_name_buf[name.len] = 0;
}

fn readFreeMemory() u64 {
    if (builtin.os.tag != .linux) return 0;
    const file = std.fs.openFileAbsoluteZ("/proc/meminfo", .{}) catch return 0;
    defer file.close();
    var buf: [4096]u8 = undefined;
    const n = file.readAll(&buf) catch return 0;
    const content = buf[0..n];
    var iter = std.mem.tokenizeAny(u8, content, " \n");
    while (iter.next()) |label| {
        if (std.mem.eql(u8, label, "MemFree:")) {
            if (iter.next()) |val_str| {
                return std.fmt.parseUnsigned(u64, val_str, 10) catch 0;
            }
        }
    }
    return 0;
}

fn lookupEmbedded(path: []const u8) ?[]const u8 {
    for (&embedded_list) |e| {
        if (std.mem.eql(u8, e.path, path)) return e.data;
    }
    return null;
}

// ── wasm3 M3RawCall host functions 已注释 ────────────────────────────
// Phase 1: wasmtime host func 注册后续处理，当前先让插件能跑起来。
// TODO: Phase 2 实现 wasmtime linker.define_func 版本的 host_cpu_cores 等
///
// WASI errno: __WASI_ERRNO_ACCES = 2 (Permission denied)
// const WASI_ERRNO_ACCES: u32 = 2;
// fn wasi_stub_denied(...) ...
// fn linkWriteBlockingStubs(mod: ?*wasm3.M3Module) ...
// fn host_cpu_cores(...) ...
// fn host_cpu_usage(...) ...
// fn host_mem_total(...) ...
// fn host_mem_free(...) ...
// fn host_os_tag(...) ...

const TimeoutGuard = struct {
    timer: std.time.Timer,
    timeout_ns: u64,
    expired: bool,
    fn start(timeout_ms: u64) !TimeoutGuard {
        return TimeoutGuard{
            .timer = try std.time.Timer.start(),
            .timeout_ns = timeout_ms * std.time.ns_per_ms,
            .expired = false,
        };
    }
    fn check(self: *TimeoutGuard) bool {
        if (self.expired) return true;
        if (self.timer.read() >= self.timeout_ns) {
            self.expired = true;
            return true;
        }
        return false;
    }
};

/// WASM 执行 worker 上下文（wasmtime 版本）。
/// Phase 1：fuel 配额 + 同步 call；取消/暂停靠 fuel 耗尽间接熔断。
const PluginCallWork = struct {
    cfg: PlugConfig,
    instance: wasmtime_rt.PluginInstance,
    compiled: wasmtime_rt.CompiledModule,
    mgr: ?*plugin_mod.Manager,
    plugin_handle: u64,
    start_time: i128,
    control: *plugin_mod.ControlBlock,
    /// 模块字节码（worker 结束后释放）
    owned_bytes: []const u8,
    /// 动态模式 cfg.name 由 worker 释放
    name_owned: bool,
    /// 异步模式：worker 自行释放 work；同步模式由等待方 join 后释放
    self_free: bool,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .{ .raw = false },

    fn durationMs(self: *PluginCallWork) u64 {
        const duration_ns = std.time.nanoTimestamp() - self.start_time;
        if (duration_ns >= 0) {
            return @intCast(@divTrunc(@as(u128, @intCast(duration_ns)), @as(u128, std.time.ns_per_ms)));
        }
        return 0;
    }

    fn postComplete(self: *PluginCallWork, dur_ms: u64) void {
        std.debug.print("=== [完成] {s} ===\n", .{self.cfg.name});
        if (self.mgr) |pm| pm.setResult(self.plugin_handle, .completed, 0, dur_ms, null);
    }

    fn run(self: *PluginCallWork) void {
        defer self.done.store(true, .release);
        plugin_mod.tls_control = self.control;
        defer plugin_mod.tls_control = null;

        // Phase 1: wasmtime call 是阻塞的 —— 没有 yield 钩子
        // 取消检查在 call 完成后进行；fuel 配额做粗粒度熔断
        var call_err: ?anyerror = null;
        if (self.instance.call()) |_| {} else |e| call_err = e;
        const dur_ms = self.durationMs();
        const sig = self.control.signal.load(.acquire);

        if (sig == plugin_mod.sig_timeout) {
            std.debug.print("[超时] {s}: 执行超时 {d}ms\n", .{ self.cfg.name, self.cfg.timeout_ms });
            if (self.mgr) |pm| pm.setResult(self.plugin_handle, .timeout, -1, dur_ms, "execution timeout");
            notifyCorePluginEvent(self.plugin_handle, .timeout);
        } else if (sig == plugin_mod.sig_cancel) {
            std.debug.print("[取消] {s}: 已被请求终止\n", .{self.cfg.name});
            if (self.mgr) |pm| pm.setResult(self.plugin_handle, .cancelled, -7, dur_ms, "cancelled");
            notifyCorePluginEvent(self.plugin_handle, .cancelled);
        } else if (call_err) |err| {
            std.debug.print("[错误] {s}: 执行失败 ({})\n", .{ self.cfg.name, err });
            if (self.mgr) |pm| pm.setResult(self.plugin_handle, .failed, -5, dur_ms, @errorName(err));
            notifyCorePluginEvent(self.plugin_handle, .failed);
        } else {
            self.postComplete(dur_ms);
            notifyCorePluginEvent(self.plugin_handle, .completed);
        }

        // 释放 wasmtime 资源
        self.instance.deinit();
        self.compiled.deinit();
        g_alloc.free(self.owned_bytes);
        if (self.name_owned) g_alloc.free(self.cfg.name);
        if (self.self_free) g_alloc.destroy(self);
    }
};

fn reportPluginError(handle: u64, code: i32, msg: []const u8) void {
    if (g_plugin_manager) |pm| pm.setResult(handle, .failed, code, 0, msg);
}

/// P1: 事件驱动通知 Core：插件状态已变化。
/// 复用 tryEnqueueCoreCommand 写 inbox/ 文件机制，Core drainInbox 时读到立即处理。
/// 替代 Core 每 300ms 盲查 plugin_state() 的轮询模式。
fn notifyCorePluginEvent(handle: u64, state: plugin_mod.State) void {
    if (!g_core_command_mode) return;
    var arena = std.heap.ArenaAllocator.init(g_alloc);
    defer arena.deinit();
    const state_str: []const u8 = switch (state) {
        .starting => "starting",
        .running => "running",
        .completed => "completed",
        .failed => "failed",
        .timeout => "timeout",
        .cancelled => "cancelled",
        .paused => "paused",
    };
    // 复用通用 inbox 写入 — action="pm_event"，Core 解析后只处理这个 handle
    _ = tryEnqueueCoreCommand(arena.allocator(), "pm_event", handle, "", state_str, .{});
}

/// P1: Rust sidecar 主动推送事件回调（拓扑变化等）。
/// 写 inbox/topology_changed.json → Core drainInbox 读到触发 pollDhtTopology。
fn sidecarOnEvent(_: ?*anyopaque, topic: []const u8, payload_json: []const u8) void {
    if (!g_core_command_mode) return;
    var arena = std.heap.ArenaAllocator.init(g_alloc);
    defer arena.deinit();
    // P1: 拓扑变化 → topology_changed
    if (std.mem.eql(u8, topic, "topology_changed")) {
        _ = tryEnqueueCoreCommand(arena.allocator(), "topology_changed", 0, "", payload_json, .{});
        return;
    }
    // P2: 本节点发布 registry → registry_published
    if (std.mem.eql(u8, topic, "registry_published")) {
        _ = tryEnqueueCoreCommand(arena.allocator(), "registry_published", 0, "", payload_json, .{});
        return;
    }
    // P2+: 远端 put registry 到本节点 → peer_updated
    if (std.mem.eql(u8, topic, "peer_updated")) {
        _ = tryEnqueueCoreCommand(arena.allocator(), "peer_updated", 0, "", payload_json, .{});
        return;
    }
}

/// 启动期入口：复制字节码后同步执行（保持原有调用方式）
fn runPlugin(cfg: PlugConfig, wasm_bin: []const u8, network_enabled: bool) void {
    const bytes = g_alloc.dupe(u8, wasm_bin) catch {
        std.debug.print("[错误] {s}: 内存不足，无法复制字节码\n", .{cfg.name});
        return;
    };
    _ = launchPlugin(cfg, bytes, network_enabled, true) catch return;
}

/// 动态装载入口（控制通道触发）：fire-and-forget，立即返回句柄
fn dynamicLaunch(
    ctx: ?*anyopaque,
    name: []const u8,
    bytes: []const u8,
    snap: plugin_mod.ConfigSnapshot,
) !u64 {
    _ = ctx;
    // name 来自 Manager 的临时缓冲，这里独立复制并交由 worker 释放
    const owned_name = g_alloc.dupe(u8, name) catch return error.OutOfMemory;
    errdefer g_alloc.free(owned_name);
    const cfg = PlugConfig{
        .name = owned_name,
        .embed_path = owned_name,
        .mem_kb = snap.mem_kb,
        .timeout_ms = snap.timeout_ms,
        .network = snap.network,
        .write = snap.write,
        .allow_host_info = snap.allow_host_info,
    };
    return launchPlugin(cfg, bytes, g_disc != null, false);
}

// ── 本地控制通道（daemon API 经 127.0.0.1 UDP 调用）──

const control_info_json = struct {
    handle: u64,
    name: []const u8,
    state: []const u8,
    duration_ms: u64,
    exit_code: i32,
    error_message: ?[]const u8,
    config: plugin_mod.ConfigSnapshot,
};

fn infoToJson(arena: std.mem.Allocator, info: anytype) !control_info_json {
    return .{
        .handle = info.handle,
        .name = try arena.dupe(u8, info.name),
        .state = @tagName(info.state),
        .duration_ms = info.duration_ms,
        .exit_code = info.exit_code,
        .error_message = if (info.error_message) |m| try arena.dupe(u8, m) else null,
        .config = info.config,
    };
}

/// Core 初始化成功后，写操作先落到 inbox，由 Core 统一调度。
/// 初始化失败或入队失败时保持 false，控制面继续走原有同步 PM 路径。
var g_core_command_mode: bool = false;
// ARMv7 不支持 64 位原子操作；文件内 cmd_id 仍以 JSON u64 传输。
var g_core_cmd_next_id = std.atomic.Value(u32).init(1);
const core_inbox_dir = "wasm-cache/inbox";

fn tryEnqueueCoreCommand(
    arena: std.mem.Allocator,
    action: []const u8,
    handle: u64,
    hash: []const u8,
    name: []const u8,
    cfg: plugin_mod.ConfigSnapshot,
) ?u64 {
    if (!g_core_command_mode) return null;

    // 运行期播种一次，避免快速重启后从 1 覆盖上次遗留的 inbox 文件。
    if (g_core_cmd_next_id.load(.monotonic) == 1) {
        const seed: u32 = @truncate(@as(u64, @intCast(@max(1, std.time.milliTimestamp()))));
        _ = g_core_cmd_next_id.cmpxchgWeak(1, seed, .monotonic, .monotonic);
    }
    const cmd_id = g_core_cmd_next_id.fetchAdd(1, .monotonic);
    const payload = std.json.stringifyAlloc(arena, .{
        .cmd_id = cmd_id,
        .action = action,
        .handle = handle,
        .hash = hash,
        .name = name,
        .config = cfg,
    }, .{}) catch return null;

    std.fs.cwd().makePath(core_inbox_dir) catch |err| {
        if (err != error.PathAlreadyExists) {
            std.debug.print("[core-cmd] make inbox failed: {}\n", .{err});
            return null;
        }
    };
    var path_buf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{d:0>16}.json", .{ core_inbox_dir, cmd_id }) catch return null;
    var tmp_buf: [176]u8 = undefined;
    const tmp_path = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path}) catch return null;
    std.fs.cwd().writeFile(.{ .sub_path = tmp_path, .data = payload }) catch |err| {
        std.debug.print("[core-cmd] write {s} failed: {}\n", .{ tmp_path, err });
        return null;
    };
    std.fs.cwd().rename(tmp_path, path) catch |err| {
        std.debug.print("[core-cmd] rename {s} failed: {}\n", .{ tmp_path, err });
        std.fs.cwd().deleteFile(tmp_path) catch {};
        return null;
    };
    return cmd_id;
}

fn queuedControlResponse(arena: std.mem.Allocator, cmd_id: u64) ?[]u8 {
    return std.json.stringifyAlloc(arena, .{
        .ok = true,
        .queued = true,
        .cmd_id = cmd_id,
    }, .{}) catch null;
}

/// 控制通道处理器；所有临时分配都在 arena 中，由本地控制 server 释放。
fn pluginControlHandler(
    action: []const u8,
    params: std.json.Value,
    arena: std.mem.Allocator,
) ?[]u8 {
    // 节点状态查询（不依赖 plugin manager）
    if (std.mem.eql(u8, action, "node_status")) {
        const disc = discovery_mod.getDiscovery() orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "sidecar unavailable" }, .{}) catch null;
        };
        const st = disc.state(arena) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        // arena 统一释放，不能调用 NodeState.deinit 逐块释放。
        return std.json.stringifyAlloc(arena, .{
            .ok = true,
            .node_id = st.management_id,
            .peer_id = st.peer_id,
            .public_key = st.public_key_hex,
            .listen_addrs = st.listen_addrs,
            .external_addrs = st.external_addrs,
            .connected_peers = st.connected_peers,
            .routing_peers = st.routing_peers,
            .store_count = st.store_count,
            .autonat_status = st.autonat_status,
            .relay_enabled = st.relay_enabled,
            .sidecar_epoch = st.epoch,
            .sidecar_ready = true,
        }, .{}) catch null;
    }

    // 诊断报告（完整网络/relay/bootstrap/store 状态）
    if (std.mem.eql(u8, action, "node_diagnose")) {
        const disc = discovery_mod.getDiscovery() orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "sidecar unavailable" }, .{}) catch null;
        };
        const raw = disc.diagnose(arena) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        return raw;
    }

    // DHT put
    if (std.mem.eql(u8, action, "dht_put")) {
        const disc = discovery_mod.getDiscovery() orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "sidecar unavailable" }, .{}) catch null;
        };
        const key = params.object.get("key") orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing key" }, .{}) catch null;
        };
        const value = params.object.get("value") orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing value" }, .{}) catch null;
        };
        const accepted = disc.dhtPut(key.string, value.string, "lan-test", 2) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        return std.json.stringifyAlloc(arena, .{ .ok = true, .accepted = accepted }, .{}) catch null;
    }

    // DHT get
    if (std.mem.eql(u8, action, "dht_get")) {
        const disc = discovery_mod.getDiscovery() orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "sidecar unavailable" }, .{}) catch null;
        };
        const key_val = params.object.get("key") orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing key" }, .{}) catch null;
        };
        const entry = disc.dhtGet(arena, key_val.string) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        if (entry) |e| {
            return std.json.stringifyAlloc(arena, .{
                .ok = true,
                .found = true,
                .key = e.key,
                .value = e.value,
                .owner = e.owner,
            }, .{}) catch null;
        }
        return std.json.stringifyAlloc(arena, .{ .ok = true, .found = false }, .{}) catch null;
    }

    const pm = g_plugin_manager orelse {
        return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "plugin manager unavailable" }, .{}) catch null;
    };

    if (std.mem.eql(u8, action, "plugin_load")) {
        const p = if (params == .object) params.object else {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "params must be object" }, .{}) catch null;
        };
        const ref = p.get("ref") orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing ref" }, .{}) catch null;
        };
        if (ref != .string) {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "ref must be string" }, .{}) catch null;
        }
        const cfg = if (p.get("config")) |c| configFromControlJson(c) else plugin_mod.ConfigSnapshot{};

        if (g_core_command_mode) {
            // Core 不能读 plug/ 或任意路径；原生壳先把 ref 规范化到内容缓存。
            if (readLocalPluginBytes(arena, ref.string)) |local_bytes| {
                const hex = content_mod.hashHex(local_bytes);
                var cache_ok = true;
                content_mod.writeCache(&hex, local_bytes) catch |err| {
                    cache_ok = false;
                    std.debug.print("[core-cmd] cache load bytes failed: {}\n", .{err});
                };
                if (cache_ok) {
                    const base = std.fs.path.basename(ref.string);
                    const name = if (std.mem.endsWith(u8, base, ".wasm"))
                        base
                    else
                        std.fmt.allocPrint(arena, "{s}.wasm", .{base}) catch "";
                    if (tryEnqueueCoreCommand(arena, action, 0, &hex, name, cfg)) |cmd_id| {
                        return queuedControlResponse(arena, cmd_id);
                    }
                }
            } else |err| {
                std.debug.print("[core-cmd] normalize plugin_load ref failed: {}\n", .{err});
            }
        }

        const handle = pm.startFromFile(ref.string, cfg) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        return std.json.stringifyAlloc(arena, .{ .ok = true, .handle = handle }, .{}) catch null;
    }

    if (std.mem.eql(u8, action, "plugin_publish")) {
        const p = if (params == .object) params.object else {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "params must be object" }, .{}) catch null;
        };
        const ref = p.get("ref") orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing ref" }, .{}) catch null;
        };
        if (ref != .string) {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "ref must be string" }, .{}) catch null;
        }
        if (discovery_mod.getDiscovery() == null) {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "p2p unavailable" }, .{}) catch null;
        }

        const local_bytes = readLocalPluginBytes(arena, ref.string) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };

        const hex = content_mod.publish(arena, local_bytes) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        return std.json.stringifyAlloc(arena, .{
            .ok = true,
            .hash = @as([]const u8, &hex),
            .size = local_bytes.len,
        }, .{}) catch null;
    }

    if (std.mem.eql(u8, action, "plugin_fetch")) {
        const p = if (params == .object) params.object else {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "params must be object" }, .{}) catch null;
        };
        const hash_val = p.get("hash") orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing hash" }, .{}) catch null;
        };
        if (hash_val != .string) {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "hash must be string" }, .{}) catch null;
        }
        const hex = content_mod.normalizeHash(hash_val.string) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        const want_load = if (p.get("load")) |v| (if (v == .bool) v.bool else true) else true;
        const cfg = if (p.get("config")) |c| configFromControlJson(c) else plugin_mod.ConfigSnapshot{};

        if (want_load and g_core_command_mode) {
            const display_name = std.fmt.allocPrint(arena, "{s}.wasm", .{hex[0..16]}) catch "";
            if (tryEnqueueCoreCommand(arena, action, 0, &hex, display_name, cfg)) |cmd_id| {
                return queuedControlResponse(arena, cmd_id);
            }
        }

        // 1. 本地缓存优先
        var source: []const u8 = "cache";
        var bytes: []u8 = blk: {
            if (content_mod.readCache(arena, &hex) catch null) |b| break :blk b;
            if (discovery_mod.getDiscovery() == null) {
                return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "p2p unavailable" }, .{}) catch null;
            }
            const fetched = content_mod.fetch(arena, &hex) catch |err| {
                return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
            };
            content_mod.writeCache(&hex, fetched) catch |err| {
                std.debug.print("[content] 缓存写入失败: {}\n", .{err});
            };
            source = "dht";
            break :blk fetched;
        };

        var response_info = FetchResponse{
            .ok = true,
            .hash = &hex,
            .size = bytes.len,
            .source = source,
            .handle = null,
        };

        if (want_load) {
            // worker 以 g_alloc 释放字节码：独立复制一份，使其脱离 arena 生命周期
            const launch_bytes = g_alloc.dupe(u8, bytes) catch {
                return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "out of memory" }, .{}) catch null;
            };
            bytes = launch_bytes;
            const display_name = std.fmt.allocPrint(arena, "{s}.wasm", .{hex[0..16]}) catch return null;
            const handle = pm.startFromBytes(display_name, launch_bytes, cfg) catch |err| {
                return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
            };
            response_info.handle = handle;
        }

        return std.json.stringifyAlloc(arena, response_info, .{}) catch null;
    }

    if (std.mem.eql(u8, action, "plugin_list")) {
        const files = pm.listPluginFiles(arena) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        const names = arena.alloc([]const u8, files.len) catch return null;
        for (files, 0..) |f, i| names[i] = f;
        return std.json.stringifyAlloc(arena, .{ .ok = true, .plugins = names }, .{}) catch null;
    }

    if (std.mem.eql(u8, action, "plugin_active")) {
        const infos = pm.snapshotAll(arena) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        const out = arena.alloc(control_info_json, infos.len) catch return null;
        for (infos, 0..) |info, i| {
            out[i] = infoToJson(arena, info) catch return null;
        }
        return std.json.stringifyAlloc(arena, .{ .ok = true, .active = out }, .{}) catch null;
    }

    // 以下动作都需要整数 handle
    if (std.mem.eql(u8, action, "plugin_stop") or
        std.mem.eql(u8, action, "plugin_pause") or
        std.mem.eql(u8, action, "plugin_resume") or
        std.mem.eql(u8, action, "plugin_info"))
    {
        const handle = controlHandleParam(params) orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing/invalid handle" }, .{}) catch null;
        };

        if (std.mem.eql(u8, action, "plugin_info")) {
            const maybe_info = pm.snapshot(arena, handle) catch |err| {
                return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
            };
            const info = maybe_info orelse {
                return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "handle not found" }, .{}) catch null;
            };
            const out = infoToJson(arena, info) catch return null;
            return std.json.stringifyAlloc(arena, .{ .ok = true, .info = out }, .{}) catch null;
        }

        if (!std.mem.eql(u8, action, "plugin_info") and g_core_command_mode) {
            if (tryEnqueueCoreCommand(arena, action, handle, "", "", plugin_mod.ConfigSnapshot{})) |cmd_id| {
                return queuedControlResponse(arena, cmd_id);
            }
        }

        const changed = if (std.mem.eql(u8, action, "plugin_stop"))
            pm.cancel(handle)
        else if (std.mem.eql(u8, action, "plugin_pause"))
            pm.pause(handle)
        else
            pm.resumePlugin(handle);

        return std.json.stringifyAlloc(arena, .{ .ok = changed }, .{}) catch null;
    }

    if (std.mem.eql(u8, action, "plugin_unload")) {
        const handle = controlHandleParam(params) orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing/invalid handle" }, .{}) catch null;
        };
        if (g_core_command_mode) {
            if (tryEnqueueCoreCommand(arena, action, handle, "", "", plugin_mod.ConfigSnapshot{})) |cmd_id| {
                return queuedControlResponse(arena, cmd_id);
            }
        }
        const ok = pm.unload(handle);
        return std.json.stringifyAlloc(arena, .{ .ok = ok }, .{}) catch null;
    }

    // 热更新：取消旧实例 → 按 hash 拉取新字节码 → 以原配置重新装载
    if (std.mem.eql(u8, action, "plugin_update")) {
        const p = if (params == .object) params.object else {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "params must be object" }, .{}) catch null;
        };
        const handle = controlHandleParam(params) orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing/invalid handle" }, .{}) catch null;
        };
        const hash_val = p.get("hash") orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "missing hash" }, .{}) catch null;
        };
        if (hash_val != .string) {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "hash must be string" }, .{}) catch null;
        }
        const hex = content_mod.normalizeHash(hash_val.string) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };

        // 读取旧实例配置快照
        const maybe_info = pm.snapshot(arena, handle) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        const old_info = maybe_info orelse {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "handle not found" }, .{}) catch null;
        };
        const cfg = old_info.config;

        if (g_core_command_mode) {
            if (tryEnqueueCoreCommand(arena, action, handle, &hex, "", cfg)) |cmd_id| {
                return queuedControlResponse(arena, cmd_id);
            }
        }

        // 取消旧实例并等待其结束
        _ = pm.cancel(handle);
        var wait_ms: u32 = 0;
        while (wait_ms < 3000) : (wait_ms += 20) {
            const s = (pm.snapshot(arena, handle) catch null) orelse break;
            const st = s.state;
            if (st != .starting and st != .running and st != .paused) break;
            std.time.sleep(20 * std.time.ns_per_ms);
        }

        // 拉取新字节码（缓存优先，缺失则 DHT）
        var source: []const u8 = "cache";
        const bytes: []u8 = blk: {
            if (content_mod.readCache(arena, &hex) catch null) |b| break :blk b;
            if (discovery_mod.getDiscovery() == null) {
                return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "p2p unavailable" }, .{}) catch null;
            }
            const fetched = content_mod.fetch(arena, &hex) catch |err| {
                return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
            };
            content_mod.writeCache(&hex, fetched) catch {};
            source = "dht";
            break :blk fetched;
        };

        // 复制字节码脱离 arena，并构造展示名
        const launch_bytes = g_alloc.dupe(u8, bytes) catch {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "out of memory" }, .{}) catch null;
        };
        const display_name = std.fmt.allocPrint(arena, "{s}.wasm", .{hex[0..16]}) catch return null;
        const new_handle = pm.startFromBytes(display_name, launch_bytes, cfg) catch |err| {
            return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = @errorName(err) }, .{}) catch null;
        };
        return std.json.stringifyAlloc(arena, .{ .ok = true, .old_handle = handle, .handle = new_handle, .source = source }, .{}) catch null;
    }

    return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "unknown action" }, .{}) catch null;
}

/// fetch 动作响应
const FetchResponse = struct {
    ok: bool,
    hash: []const u8,
    size: usize,
    source: []const u8,
    handle: ?u64,
};

/// 按 manager 相同约定读取本地插件：.wasm 结尾视为路径，否则解析为 plug/<ref>.wasm
fn readLocalPluginBytes(arena: std.mem.Allocator, ref: []const u8) ![]u8 {
    const path = if (std.mem.endsWith(u8, ref, ".wasm"))
        try arena.dupe(u8, ref)
    else
        try std.fmt.allocPrint(arena, "plug/{s}.wasm", .{ref});

    const file = std.fs.cwd().openFile(path, .{}) catch return error.PluginFileNotFound;
    defer file.close();
    return try file.readToEndAlloc(arena, 32 * 1024 * 1024);
}

fn controlHandleParam(params: std.json.Value) ?u64 {
    if (params != .object) return null;
    const h = params.object.get("handle") orelse return null;
    return switch (h) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (f >= 0) @intFromFloat(f) else null,
        else => null,
    };
}

fn configFromControlJson(v: std.json.Value) plugin_mod.ConfigSnapshot {
    var cfg = plugin_mod.ConfigSnapshot{};
    if (v != .object) return cfg;
    if (v.object.get("mem_kb")) |x| {
        if (x == .integer and x.integer > 0) cfg.mem_kb = @intCast(x.integer);
    }
    if (v.object.get("timeout_ms")) |x| {
        if (x == .integer and x.integer > 0) cfg.timeout_ms = @intCast(x.integer);
    }
    if (v.object.get("network")) |x| {
        if (x == .bool) cfg.network = x.bool;
    }
    if (v.object.get("write")) |x| {
        if (x == .bool) cfg.write = x.bool;
    }
    if (v.object.get("allow_host_info")) |x| {
        if (x == .bool) cfg.allow_host_info = x.bool;
    }
    return cfg;
}

/// 装载核心（wasmtime 版本）。owned_bytes 所有权在本函数终止时统一释放（解析已复制数据）。
/// wait=true：阻塞至完成/超时（启动期语义）；wait=false：立即返回（动态语义）。
fn launchPlugin(
    cfg: PlugConfig,
    owned_bytes: []const u8,
    network_enabled: bool,
    wait: bool,
) !u64 {
    _ = network_enabled; // Phase 1: host func 注册暂未启用

    // 成功路径转交 worker，失败路径 defer 释放
    var bytes_owned: bool = true;
    defer if (bytes_owned) g_alloc.free(owned_bytes);

    const name = if (cfg.name.len > 0) cfg.name else cfg.embed_path;

    const handle = if (g_plugin_manager) |pm| pm.allocHandle() else 0;
    const start_time = std.time.nanoTimestamp();

    std.debug.print("\n=== [启动] {s} (mem={d}KB, timeout={d}ms, net={}, write={}, host_info={}) ===\n", .{
        name, cfg.mem_kb, cfg.timeout_ms, cfg.network, cfg.write, cfg.allow_host_info,
    });

    // 登记注册表，获取控制块（取消/暂停/超时）
    const control = if (g_plugin_manager) |pm|
        pm.register(handle, name, .{
            .mem_kb = cfg.mem_kb,
            .timeout_ms = cfg.timeout_ms,
            .network = cfg.network,
            .write = cfg.write,
            .allow_host_info = cfg.allow_host_info,
        }) catch |e| {
            std.debug.print("[错误] {s}: 注册表登记失败 ({})\n", .{ name, e });
            reportPluginError(handle, -8, "Failed to register plugin");
            return e;
        }
    else blk: {
        const c = try g_alloc.create(plugin_mod.ControlBlock);
        c.* = .{};
        break :blk c;
    };

    var guard = TimeoutGuard.start(cfg.timeout_ms) catch {
        std.debug.print("[错误] {s}: 无法创建定时器\n", .{name});
        reportPluginError(handle, -1, "Failed to create timer");
        return error.PluginLaunchFailed;
    };

    // ── 进程模式：spawn plugin_runner.exe ──
    if (cfg.isolation == .process) {
        return launchPluginProcess(handle, name, owned_bytes, cfg, wait);
    }

    // ── wasmtime: Compile ──
    const engine = g_engine.get();
    const compiled = wasmtime_rt.CompiledModule.compile(engine, owned_bytes) catch |err| {
        std.debug.print("[错误] {s}: 模块编译失败 ({})\n", .{ name, err });
        reportPluginError(handle, -2, "Failed to compile WASM module");
        return error.PluginLaunchFailed;
    };

    if (guard.check()) {
        std.debug.print("[超时] {s}: 编译超时\n", .{name});
        reportPluginError(handle, -2, "Compile timeout");
        compiled.deinit();
        return error.PluginLaunchFailed;
    }

    // ── wasmtime: Instantiate ──
    // Phase 2: store_userdata 注入 Discovery 指针，让 host func 能 DHT 访问
    const instance_opts = wasmtime_rt.PluginInstance.Options{
        .timeout_ms = cfg.timeout_ms,
        .memory_kb = cfg.mem_kb,
        .inherit_stdio = true,
        .inherit_host = false,
        .store_userdata = if (g_disc) |*disc| @ptrCast(disc) else null,
    };
    var instance = wasmtime_rt.PluginInstance.init(engine, compiled, instance_opts) catch |err| {
        std.debug.print("[错误] {s}: 实例化失败 ({})\n", .{ name, err });
        reportPluginError(handle, -3, @errorName(err));
        compiled.deinit();
        return error.PluginLaunchFailed;
    };

    if (guard.check()) {
        std.debug.print("[超时] {s}: 实例化超时\n", .{name});
        reportPluginError(handle, -3, "Instantiate timeout");
        instance.deinit();
        compiled.deinit();
        return error.PluginLaunchFailed;
    }

    // ── 构造 work 并启动 worker ──
    const work = try g_alloc.create(PluginCallWork);
    errdefer g_alloc.destroy(work);
    work.* = .{
        .cfg = cfg,
        .instance = instance,
        .compiled = compiled,
        .mgr = g_plugin_manager,
        .plugin_handle = handle,
        .start_time = start_time,
        .control = control,
        .owned_bytes = owned_bytes,
        .name_owned = !wait,
        .self_free = !wait,
    };
    bytes_owned = false;

    work.thread = std.Thread.spawn(.{}, PluginCallWork.run, .{work}) catch |e| {
        std.debug.print("[错误] {s}: 无法创建执行线程 ({})\n", .{ name, e });
        reportPluginError(handle, -6, "Failed to spawn worker thread");
        // worker 未启动，我们来释放 resources
        instance.deinit();
        compiled.deinit();
        g_alloc.destroy(work);
        return e;
    };

    if (!wait) {
        // 动态模式：立即返回句柄，worker 自行释放 work；完成事件经事件队列通知
        return handle;
    }

    // 同步模式：等待 worker，最长 cfg.timeout_ms（10ms 步长轮询）
    var waited: u64 = 0;
    const step_ms: u64 = 10;
    while (waited < cfg.timeout_ms) {
        if (work.done.load(.acquire)) break;
        std.time.sleep(step_ms * std.time.ns_per_ms);
        waited += step_ms;
    }

    if (work.done.load(.acquire)) {
        work.thread.?.join();
        g_alloc.destroy(work);
        return handle;
    }

    // 超时：先发取消信号 —— wasmtime call 是同步阻塞的，无法在指令边界中断
    // 给 200ms 宽限，若仍不退出则 detach（泄漏 store/module 引用是不可避免的）
    control.timeoutCancel();
    var grace: u64 = 0;
    while (grace < 200) {
        if (work.done.load(.acquire)) break;
        std.time.sleep(10 * std.time.ns_per_ms);
        grace += 10;
    }

    if (work.done.load(.acquire)) {
        work.thread.?.join();
        g_alloc.destroy(work);
    } else {
        std.debug.print("[超时] {s}: 执行超时 {d}ms（worker 已 detach）\n", .{ name, cfg.timeout_ms });
        work.thread.?.detach();
    }
    return handle;
}

// ──────────────────────────────────────────────────────────────────────
// 进程模式插件启动：spawn plugin_runner.exe 独立进程
// ──────────────────────────────────────────────────────────────────────

/// 进程模式的 wait helper（独立线程持有 ChildProcess 并 wait）
const ProcessWaitWork = struct {
    handle: u64,
    name: []const u8,
    wasm_path: []const u8,
    start_ms: i64,
    mgr: ?*plugin_mod.Manager,
    done: std.atomic.Value(bool) = .{ .raw = false },
    thread: ?std.Thread = null,

    fn run(self: *ProcessWaitWork) void {
        defer {
            self.done.store(true, .release);
            g_alloc.destroy(self);
        }

        const child_ptr = g_proc_map.get(self.handle) orelse return;
        const term = child_ptr.wait() catch |err| {
            std.debug.print("[进程] {s}: wait 失败 ({})\n", .{ self.name, err });
            if (self.mgr) |pm| {
                pm.setResult(self.handle, .failed, -1, 0, "wait error");
            }
            notifyCorePluginEvent(self.handle, .failed);
            cleanupProcess(self.handle, self.wasm_path, true);
            return;
        };

        const duration_ms: u64 = @intCast(std.time.milliTimestamp() - self.start_ms);
        const exit_code: i32 = switch (term) {
            .Exited => |code| @intCast(code),
            .Signal => |sig| @intCast(sig),
            .Stopped => |sig| @intCast(sig),
            else => -1,
        };

        const state: plugin_mod.State = if (exit_code == 0) .completed else .failed;
        const err_msg: ?[]const u8 = if (exit_code != 0) "plugin_runner exited non-zero" else null;

        std.debug.print("[进程] {s} exit={d} ({}, {d}ms)\n", .{ self.name, exit_code, state, duration_ms });

        if (self.mgr) |pm| {
            pm.setResult(self.handle, state, exit_code, duration_ms, err_msg);
        }
        notifyCorePluginEvent(self.handle, state);

        cleanupProcess(self.handle, self.wasm_path, true);
    }
};

/// 清理进程模式的资源（ChildProcess + 临时 wasm 文件）
fn cleanupProcess(handle: u64, wasm_path: []const u8, free_wasm_path: bool) void {
    if (g_proc_map.get(handle)) |child_ptr| {
        // 已经被 cleanup 过吗？fetchPutAssumeCapacity 不适合，直接 remove
        if (g_proc_map.remove(handle)) {
            g_alloc.destroy(child_ptr);
        }
    }
    if (free_wasm_path and wasm_path.len > 0) {
        std.fs.cwd().deleteFile(wasm_path) catch {};
        g_alloc.free(wasm_path);
    }
}

fn launchPluginProcess(
    handle: u64,
    name: []const u8,
    owned_bytes: []const u8,
    cfg: PlugConfig,
    wait: bool,
) !u64 {
    var bytes_owned = true;
    defer if (bytes_owned) g_alloc.free(owned_bytes);

    // 确保目录存在
    std.fs.cwd().makeDir("wasm-cache") catch {};

    // 1. 写临时 wasm 文件
    const wasm_path = std.fmt.allocPrint(g_alloc, "wasm-cache/plugin_{d}.wasm", .{handle}) catch {
        reportPluginError(handle, -10, "alloc path failed");
        return error.PluginLaunchFailed;
    };
    // 手动管理 path_owned（避免 defer double free）

    std.fs.cwd().writeFile(.{ .sub_path = wasm_path, .data = owned_bytes }) catch |err| {
        g_alloc.free(wasm_path);
        std.debug.print("[错误] {s}: 写临时 wasm 文件失败 ({})\n", .{ name, err });
        reportPluginError(handle, -11, "write temp wasm failed");
        return error.PluginLaunchFailed;
    };
    bytes_owned = false; // 文件写完，副本独立

    // 2. spawn plugin_runner.exe
    const timeout_str = std.fmt.allocPrint(g_alloc, "{d}", .{cfg.timeout_ms}) catch |err| {
        g_alloc.free(wasm_path);
        std.debug.print("[错误] {s}: timeout alloc ({})\n", .{ name, err });
        return error.PluginLaunchFailed;
    };
    defer g_alloc.free(timeout_str);

    const argv = [_][]const u8{ "zig-out/bin/plugin_runner.exe", wasm_path, timeout_str };
    const child_ptr = g_alloc.create(std.process.Child) catch {
        g_alloc.free(wasm_path);
        reportPluginError(handle, -12, "alloc ChildProcess");
        return error.PluginLaunchFailed;
    };
    child_ptr.* = std.process.Child.init(&argv, g_alloc);
    child_ptr.stdin_behavior = .Close;
    child_ptr.stdout_behavior = .Inherit;
    child_ptr.stderr_behavior = .Inherit;

    child_ptr.spawn() catch |err| {
        g_alloc.destroy(child_ptr);
        g_alloc.free(wasm_path);
        std.debug.print("[错误] {s}: spawn plugin_runner 失败 ({})\n", .{ name, err });
        reportPluginError(handle, -13, "spawn plugin_runner failed");
        return error.PluginLaunchFailed;
    };

    g_proc_map.put(handle, child_ptr) catch {
        std.debug.print("[错误] {s}: g_proc_map.put 失败\n", .{name});
        _ = child_ptr.kill() catch null;
        g_alloc.destroy(child_ptr);
        g_alloc.free(wasm_path);
        return error.PluginLaunchFailed;
    };

    std.debug.print("[进程] {s} (handle={d}) plugin_runner spawned\n", .{ name, handle });

    const mgr = g_plugin_manager;
    const start_ms = std.time.milliTimestamp();

    if (wait) {
        // 同步等待
        const term = child_ptr.wait() catch |err| {
            std.debug.print("[进程] {s}: wait 失败 ({})\n", .{ name, err });
            reportPluginError(handle, -14, "child wait error");
            _ = g_proc_map.remove(handle);
            g_alloc.destroy(child_ptr);
            g_alloc.free(wasm_path);
            return error.PluginLaunchFailed;
        };
        const duration_ms: u64 = @intCast(std.time.milliTimestamp() - start_ms);
        const exit_code: i32 = switch (term) {
            .Exited => |code| @intCast(code),
            .Signal => |sig| @intCast(sig),
            .Stopped => |sig| @intCast(sig),
            else => -1,
        };
        const state: plugin_mod.State = if (exit_code == 0) .completed else .failed;
        const err_msg: ?[]const u8 = if (exit_code != 0) "plugin_runner exited non-zero" else null;
        if (mgr) |pm| pm.setResult(handle, state, exit_code, duration_ms, err_msg);
        _ = g_proc_map.remove(handle);
        g_alloc.destroy(child_ptr);
        g_alloc.free(wasm_path);
        return handle;
    }

    // 异步模式：spawn helper thread（helper 持有 wasm_path 所有权）
    const work = g_alloc.create(ProcessWaitWork) catch {
        reportPluginError(handle, -15, "alloc ProcessWaitWork");
        _ = g_proc_map.remove(handle);
        _ = child_ptr.kill() catch null;
        g_alloc.destroy(child_ptr);
        g_alloc.free(wasm_path);
        return error.PluginLaunchFailed;
    };
    work.* = .{
        .handle = handle,
        .name = name,
        .wasm_path = wasm_path,
        .mgr = mgr,
        .start_ms = start_ms,
    };

    work.thread = std.Thread.spawn(.{}, ProcessWaitWork.run, .{work}) catch |err| {
        std.debug.print("[错误] {s}: helper thread spawn 失败 ({})\n", .{ name, err });
        _ = g_proc_map.remove(handle);
        _ = child_ptr.kill() catch null;
        g_alloc.destroy(child_ptr);
        g_alloc.free(wasm_path);
        g_alloc.destroy(work);
        reportPluginError(handle, -16, "wait thread spawn failed");
        return err;
    };

    return handle;
}

pub fn main() !void {
    initOsNameBuf();

    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();
    g_alloc = alloc;

    // ── 进程模式插件 ChildProcess 表 ─────────────────────────
    g_proc_map = std.AutoHashMap(u64, *std.process.Child).init(alloc);
    defer g_proc_map.deinit();

    // ── 初始化 wasmtime Engine 单例 ────────────────────────
    g_engine.init() catch |err| {
        std.debug.print("[错误] 无法初始化 wasmtime Engine: {}\n", .{err});
        return error.WasmtimeInitFailed;
    };
    defer g_engine.deinit();

    // ── Phase 3: 加载 Core WASM ────────────────────────────────
    const core_bytes: ?[]u8 = std.fs.cwd().readFileAlloc(alloc, "zig-out/plugins/core.wasm", 10 * 1024 * 1024) catch |err| blk: {
        std.debug.print("[core] zig-out/plugins/core.wasm 未找到: {} (跳过 Core 集成)\n", .{err});
        break :blk null;
    };
    defer if (core_bytes) |b| alloc.free(b);

    // HostBridgeContext — Core host func callback 从这里拿 discovery/pm/log/vtable
    var bridge_ctx: wasmtime_rt.HostBridgeContext = .{
        .allocator = alloc,
        .discovery_ptr = if (g_disc) |*d| @ptrCast(d) else null,
        .pm_ptr = if (g_plugin_manager) |pm| @ptrCast(pm) else null,
        .sidecar_ready = g_disc != null,
        .logFn = struct {
            fn log(level: u32, msg: []const u8) void {
                const prefix = switch (level) {
                    0 => "[core:debug]",
                    1 => "[core:info] ",
                    2 => "[core:warn] ",
                    else => "[core:err]  ",
                };
                std.debug.print("{s} {s}\n", .{ prefix, msg });
            }
        }.log,
    };

    // ── DHT vtable 填充 ──
    bridge_ctx.dht = .{
        .get = struct {
            fn get(_a: std.mem.Allocator, key: []const u8, resp_buf: []u8) i32 {
                const disc = if (g_disc) |*d| d else {
                    std.debug.print("[dht] WASM get key={s}: discovery unavailable\n", .{key});
                    return -1;
                };
                const entry = disc.dhtGet(_a, key) catch |err| {
                    std.debug.print("[dht] WASM get key={s} failed: {s}\n", .{ key, @errorName(err) });
                    return -1;
                };
                const e = entry orelse return -1;
                if (!e.found) return -1;
                const n = @min(e.value.len, resp_buf.len);
                @memcpy(resp_buf[0..n], e.value[0..n]);
                return @intCast(n);
            }
        }.get,
        .put = struct {
            fn put(_a_: std.mem.Allocator, key: []const u8, value: []const u8, owner: []const u8, permission: u8) i32 {
                _ = _a_;
                const disc = if (g_disc) |*d| d else return 0;
                return @intFromBool(disc.dhtPut(key, value, owner, permission) catch false);
            }
        }.put,
        .node_info = struct {
            fn node_info(a_: std.mem.Allocator, resp_buf: []u8) i32 {
                const disc = if (g_disc) |*d| d else {
                    const msg = "{\"sidecar\":false,\"node_id\":null}";
                    const n = @min(msg.len, resp_buf.len);
                    @memcpy(resp_buf[0..n], msg[0..n]);
                    return @intCast(n);
                };
                const state = disc.state(a_) catch {
                    const msg = "{\"sidecar\":\"timeout\"}";
                    const n = @min(msg.len, resp_buf.len);
                    @memcpy(resp_buf[0..n], msg[0..n]);
                    return @intCast(n);
                };
                defer {
                    a_.free(state.management_id);
                    a_.free(state.peer_id);
                    a_.free(state.public_key_hex);
                    for (state.listen_addrs) |addr| a_.free(addr);
                    a_.free(state.listen_addrs);
                    for (state.external_addrs) |addr| a_.free(addr);
                    a_.free(state.external_addrs);
                    a_.free(state.autonat_status);
                }
                var buf: [512]u8 = undefined;
                var off: usize = 0;
                off = append(buf[0..], off, "{\"sidecar\":true,\"peer_id\":\"");
                off = append(buf[0..], off, state.peer_id);
                off = append(buf[0..], off, "\",\"store_count\":");
                off = appendInt(buf[0..], off, @intCast(state.store_count));
                off = append(buf[0..], off, ",\"connected_peers\":");
                off = appendInt(buf[0..], off, @intCast(state.connected_peers));
                off = append(buf[0..], off, ",\"routing_peers\":");
                off = appendInt(buf[0..], off, @intCast(state.routing_peers));
                off = append(buf[0..], off, ",\"relay_enabled\":");
                off = append(buf[0..], off, if (state.relay_enabled) "true" else "false");
                off = append(buf[0..], off, "}");
                const m = @min(off, resp_buf.len);
                @memcpy(resp_buf[0..m], buf[0..m]);
                return @intCast(m);
            }
        }.node_info,
        .sidecar_ready = struct {
            fn ready() bool {
                return g_disc != null;
            }
        }.ready,
    };

    // ── Plugin vtable 填充 ──
    bridge_ctx.plugin = .{
        .spawn = struct {
            fn spawn(name_: []const u8, cfg_: []const u8, wasm_bytes: []const u8) i32 {
                const pm = g_plugin_manager orelse return -1;

                // 1. 拿 wasm bytes：有传 → 直接用；没传 → 从文件路径 fallback
                var owned_bytes: ?[]u8 = null;
                var bytes: []const u8 = wasm_bytes;

                if (wasm_bytes.len == 0) {
                    // 文件 fallback（Phase 6 遗留路径）
                    const paths: [3][]const u8 = [3][]const u8{
                        std.fmt.allocPrint(g_alloc, "zig-out/plugins/{s}.wasm", .{name_}) catch return -1,
                        std.fmt.allocPrint(g_alloc, "plug/{s}.wasm", .{name_}) catch return -1,
                        std.fmt.allocPrint(g_alloc, "plugins/{s}.wasm", .{name_}) catch return -1,
                    };
                    var target: []const u8 = "";
                    for (paths) |p| {
                        const f = std.fs.cwd().openFile(p, .{}) catch continue;
                        f.close();
                        target = p;
                        break;
                    }
                    for (paths) |p| g_alloc.free(p);
                    if (target.len == 0) return -1;
                    const file = std.fs.cwd().openFile(target, .{}) catch return -1;
                    defer file.close();
                    const b = file.readToEndAlloc(g_alloc, 1024 * 1024 * 10) catch return -1;
                    owned_bytes = b;
                    bytes = b;
                }
                defer if (owned_bytes) |b| g_alloc.free(b);

                // 2. 解析 cfg JSON（可选）
                var cfg_snap = plugin_mod.ConfigSnapshot{};
                if (cfg_.len > 0) {
                    var p = std.json.parseFromSlice(std.json.Value, g_alloc, cfg_, .{}) catch {
                        return -1;
                    };
                    defer p.deinit();
                    const root = p.value.object;
                    if (root.get("timeout_ms")) |v| {
                        cfg_snap.timeout_ms = @intCast(v.integer);
                    }
                    if (root.get("mem_kb")) |v| {
                        cfg_snap.mem_kb = @intCast(v.integer);
                    }
                    if (root.get("network")) |v| {
                        cfg_snap.network = v.bool;
                    }
                    if (root.get("write")) |v| {
                        cfg_snap.write = v.bool;
                    }
                }

                // 3. startFromBytes
                const handle = pm.startFromBytes(name_, bytes, cfg_snap) catch return -1;
                return @intCast(handle);
            }
        }.spawn,
        // Core 只传 name + cfg + hash，host 从 wasm-cache/<hash>.wasm 读字节码
        .spawn_from_hash = struct {
            fn spawn_from_hash(name_: []const u8, cfg_: []const u8, hash_hex: []const u8) i32 {
                const pm = g_plugin_manager orelse return -1;
                if (!content_mod.isValidHash(hash_hex)) {
                    std.debug.print("[core-cmd] invalid spawn hash len={d} value={s}\n", .{ hash_hex.len, hash_hex });
                    return -1;
                }
                const path = std.fmt.allocPrint(g_alloc, "{s}/{s}.wasm", .{ content_mod.cache_dir, hash_hex }) catch return -1;
                defer g_alloc.free(path);
                const file = std.fs.cwd().openFile(path, .{}) catch |err| {
                    std.debug.print("[core-cmd] open spawn cache {s}: {}\n", .{ path, err });
                    return -1;
                };
                defer file.close();
                const bytes = file.readToEndAlloc(g_alloc, 1024 * 1024 * 10) catch return -1;
                // 成功启动后所有权移交 PM/worker；解析或启动失败仍由这里释放。
                var release_bytes = true;
                defer if (release_bytes) g_alloc.free(bytes);

                // 解析 cfg JSON
                var cfg_snap = plugin_mod.ConfigSnapshot{};
                if (cfg_.len > 0) {
                    var p = std.json.parseFromSlice(std.json.Value, g_alloc, cfg_, .{}) catch |err| {
                        std.debug.print("[core-cmd] spawn cfg parse failed len={d}: {}\n", .{ cfg_.len, err });
                        return -1;
                    };
                    defer p.deinit();
                    const root = p.value.object;
                    if (root.get("timeout_ms")) |v| cfg_snap.timeout_ms = @intCast(v.integer);
                    if (root.get("mem_kb")) |v| cfg_snap.mem_kb = @intCast(v.integer);
                    if (root.get("network")) |v| cfg_snap.network = v.bool;
                    if (root.get("write")) |v| cfg_snap.write = v.bool;
                    if (root.get("allow_host_info")) |v| cfg_snap.allow_host_info = v.bool;
                }
                // 从调用 startFromBytes 起所有权归 PM（失败路径也由 PM 释放）。
                release_bytes = false;
                const handle = pm.startFromBytes(name_, bytes, cfg_snap) catch |err| {
                    std.debug.print("[core-cmd] spawn_from_hash {s} failed: {}\n", .{ hash_hex, err });
                    return -1;
                };
                return @intCast(handle);
            }
        }.spawn_from_hash,
        .plugin_cancel = struct {
            fn cancel(handle: u32) i32 {
                const pm = g_plugin_manager orelse return 0;
                return @intFromBool(pm.cancel(handle));
            }
        }.cancel,
        .plugin_pause = struct {
            fn pause(handle: u32) i32 {
                const pm = g_plugin_manager orelse return 0;
                return @intFromBool(pm.pause(handle));
            }
        }.pause,
        .plugin_resume = struct {
            fn do_resume(handle: u32) i32 {
                const pm = g_plugin_manager orelse return 0;
                return @intFromBool(pm.resumePlugin(handle));
            }
        }.do_resume,
        .plugin_unload = struct {
            fn unload(handle: u32) i32 {
                const pm = g_plugin_manager orelse return 0;
                return @intFromBool(pm.unload(handle));
            }
        }.unload,
        .respawn = struct {
            fn do_respawn(handle: u32, cfg_: []const u8) i32 {
                const pm = g_plugin_manager orelse return -1;
                // 1. snapshot 拿原插件名
                const snap = pm.snapshot(g_alloc, handle) catch return -1;
                const rec = snap orelse return -1;
                defer plugin_mod.Manager.freeInfo(g_alloc, rec);
                const name_copy = g_alloc.dupe(u8, rec.name) catch return -1;
                defer g_alloc.free(name_copy);
                // 2. 先 unload
                const ok = pm.unload(handle);
                if (!ok) return -1;
                // 3. 重新 spawn（bytes_len=0 → 文件 fallback）
                // 构造空 bytes slice
                const no_bytes: []const u8 = "";
                // 复用 spawn 的文件查找 + cfg 解析 + startFromBytes 逻辑
                var owned_bytes: ?[]u8 = null;
                var bytes: []const u8 = no_bytes;
                const paths: [3][]const u8 = [3][]const u8{
                    std.fmt.allocPrint(g_alloc, "zig-out/plugins/{s}.wasm", .{name_copy}) catch return -1,
                    std.fmt.allocPrint(g_alloc, "plug/{s}.wasm", .{name_copy}) catch return -1,
                    std.fmt.allocPrint(g_alloc, "plugins/{s}.wasm", .{name_copy}) catch return -1,
                };
                var target: []const u8 = "";
                for (paths) |p| {
                    const f = std.fs.cwd().openFile(p, .{}) catch continue;
                    f.close();
                    target = p;
                    break;
                }
                for (paths) |p| g_alloc.free(p);
                if (target.len == 0) return -1;
                const file = std.fs.cwd().openFile(target, .{}) catch return -1;
                defer file.close();
                const b = file.readToEndAlloc(g_alloc, 1024 * 1024 * 10) catch return -1;
                owned_bytes = b;
                bytes = b;
                defer if (owned_bytes) |bb| g_alloc.free(bb);
                // cfg 解析
                var cfg_snap = plugin_mod.ConfigSnapshot{};
                if (cfg_.len > 0) {
                    var p = std.json.parseFromSlice(std.json.Value, g_alloc, cfg_, .{}) catch return -1;
                    defer p.deinit();
                    const root = p.value.object;
                    if (root.get("timeout_ms")) |v| cfg_snap.timeout_ms = @intCast(v.integer);
                    if (root.get("mem_kb")) |v| cfg_snap.mem_kb = @intCast(v.integer);
                    if (root.get("network")) |v| cfg_snap.network = v.bool;
                    if (root.get("write")) |v| cfg_snap.write = v.bool;
                }
                const new_handle = pm.startFromBytes(name_copy, bytes, cfg_snap) catch return -1;
                return @intCast(new_handle);
            }
        }.do_respawn,
        .state = struct {
            fn state(handle: u32, resp_buf: []u8) i32 {
                const pm = g_plugin_manager orelse return -1;
                const snap = pm.snapshot(g_alloc, handle) catch return -1;
                const rec = snap orelse return -1;
                defer plugin_mod.Manager.freeInfo(g_alloc, rec);
                const state_str = switch (rec.state) {
                    .running => "running",
                    .paused => "paused",
                    .completed => "completed",
                    .failed => "failed",
                    .cancelled => "cancelled",
                    .timeout => "timeout",
                    else => "unknown",
                };
                // 简单字符串拼接: {"handle":<num>,"state":"<str>"}
                var num_str: [32]u8 = undefined;
                const num_len = std.fmt.bufPrint(&num_str, "{d}", .{handle}) catch return -1;
                const empty_part: []const u8 = "\"handle\":";
                const q: []const u8 = "\"";
                const colon: []const u8 = ",";
                const out = std.fmt.allocPrint(g_alloc, "{s}{s}{s}{s}{s}{s}{s}{s}{s}", .{
                    q,     empty_part[1..], num_len,
                    colon, q,               "state",
                    q,     ":",             q,
                }) catch return -1;
                defer g_alloc.free(out);
                const total = out.len + state_str.len + 2; // + closing "}
                const m = @min(total, resp_buf.len);
                var off: usize = 0;
                if (off < m) {
                    const n = @min(out.len, m - off);
                    @memcpy(resp_buf[off..][0..n], out[0..n]);
                    off += n;
                }
                if (off < m) {
                    const n = @min(state_str.len, m - off);
                    @memcpy(resp_buf[off..][0..n], state_str[0..n]);
                    off += n;
                }
                if (off < m) {
                    resp_buf[off] = '"';
                    off += 1;
                }
                if (off < m) {
                    resp_buf[off] = '}';
                    off += 1;
                }
                return @intCast(off);
            }
        }.state,
        .info = struct {
            fn info(h_: u32, resp_buf: []u8) i32 {
                const pm = g_plugin_manager orelse return -1;
                const snap = pm.snapshot(g_alloc, h_) catch return -1;
                const rec = snap orelse return -1;
                defer plugin_mod.Manager.freeInfo(g_alloc, rec);
                const state_str = switch (rec.state) {
                    .running => "running",
                    .paused => "paused",
                    .completed => "completed",
                    .failed => "failed",
                    .cancelled => "cancelled",
                    .timeout => "timeout",
                    .starting => "starting",
                };
                var buf: [384]u8 = undefined;
                var off: usize = 0;
                off = append(buf[0..], off, "{\"handle\":");
                off = appendInt(buf[0..], off, h_);
                off = append(buf[0..], off, ",\"name\":\"");
                off = append(buf[0..], off, rec.name);
                off = append(buf[0..], off, "\",\"state\":\"");
                off = append(buf[0..], off, state_str);
                off = append(buf[0..], off, "\",\"duration_ms\":");
                off = appendInt(buf[0..], off, @intCast(rec.duration_ms));
                off = append(buf[0..], off, ",\"exit_code\":");
                off = appendInt(buf[0..], off, @intCast(rec.exit_code));
                off = append(buf[0..], off, "}");
                const m = @min(off, resp_buf.len);
                @memcpy(resp_buf[0..m], buf[0..m]);
                return @intCast(m);
            }
        }.info,
        .list_active = struct {
            fn list_active(resp_buf: []u8) i32 {
                const empty = "[]";
                const pm = g_plugin_manager orelse {
                    const n = @min(empty.len, resp_buf.len);
                    @memcpy(resp_buf[0..n], empty[0..n]);
                    return @intCast(n);
                };
                const all = pm.snapshotAll(g_alloc) catch {
                    const n = @min(empty.len, resp_buf.len);
                    @memcpy(resp_buf[0..n], empty[0..n]);
                    return @intCast(n);
                };
                defer {
                    for (all) |info| plugin_mod.Manager.freeInfo(g_alloc, info);
                    g_alloc.free(all);
                }
                if (all.len == 0) {
                    const n = @min(empty.len, resp_buf.len);
                    @memcpy(resp_buf[0..n], empty[0..n]);
                    return @intCast(n);
                }
                // 拼完整 JSON 数组: [{"handle":N,"name":"...","state":"...","duration_ms":N,"exit_code":N}, ...]
                var off: usize = 0;
                off = append(resp_buf[off..], off, "[");
                for (all, 0..) |info, i| {
                    if (i > 0) off = append(resp_buf[off..], off, ",");
                    off = append(resp_buf[off..], off, "{\"handle\":");
                    off = appendInt(resp_buf[off..], off, @intCast(info.handle));
                    off = append(resp_buf[off..], off, ",\"name\":\"");
                    off = append(resp_buf[off..], off, info.name);
                    off = append(resp_buf[off..], off, "\",\"state\":\"");
                    const state_str = switch (info.state) {
                        .running => "running",
                        .paused => "paused",
                        .completed => "completed",
                        .failed => "failed",
                        .cancelled => "cancelled",
                        .timeout => "timeout",
                        .starting => "starting",
                    };
                    off = append(resp_buf[off..], off, state_str);
                    off = append(resp_buf[off..], off, "\",\"duration_ms\":");
                    off = appendInt(resp_buf[off..], off, @intCast(@min(info.duration_ms, std.math.maxInt(u32))));
                    off = append(resp_buf[off..], off, ",\"exit_code\":");
                    off = appendInt(resp_buf[off..], off, @intCast(@abs(info.exit_code)));
                    off = append(resp_buf[off..], off, "}");
                }
                off = append(resp_buf[off..], off, "]");
                return @intCast(off);
            }
        }.list_active,
    };

    // ── Content vtable 填充 ──
    bridge_ctx.content = .{
        .hash = struct {
            fn hash(input: []const u8, out: []u8) i32 {
                const hex = content_mod.hashHex(input);
                if (out.len < 64) return 0;
                @memcpy(out[0..64], &hex);
                return 64;
            }
        }.hash,
        // Core 自己构造 DHT key/value，直接写 Discovery
        .publish = struct {
            fn publish(a_: std.mem.Allocator, key: []const u8, value: []const u8) i32 {
                _ = a_;
                const disc = if (g_disc) |*d| d else return 0;
                const owner = key;
                return @intFromBool(disc.dhtPut(key, value, owner, 3) catch false);
            }
        }.publish,
        // Core 用完整 DHT key（如 "wasm/v1/<hex>"）拉取
        .fetch = struct {
            fn fetch(a: std.mem.Allocator, key: []const u8, resp_buf: []u8) i32 {
                const disc = if (g_disc) |*d| d else {
                    std.debug.print("[dht] content get key={s}: discovery unavailable\n", .{key});
                    return -1;
                };
                const entry = disc.dhtGet(a, key) catch |err| {
                    std.debug.print("[dht] content get key={s} failed: {s}\n", .{ key, @errorName(err) });
                    return -1;
                };
                const e = entry orelse return -1;
                if (!e.found) return -1;
                const n = @min(e.value.len, resp_buf.len);
                @memcpy(resp_buf[0..n], e.value[0..n]);
                return @intCast(n);
            }
        }.fetch,
        // Core 只传 dht_key + hash，host 内部拉取 + 直接写磁盘，不碰 Core scratch
        .fetch_save = struct {
            fn fetch_save(a: std.mem.Allocator, dht_key: []const u8, hash_hex: []const u8) i32 {
                _ = dht_key; // content.fetch 按同一约定构造 wasm/v1/<hash>
                if (!content_mod.isValidHash(hash_hex)) return 0;
                // 先检查 cache 已存在
                const path = std.fmt.allocPrint(g_alloc, "{s}/{s}.wasm", .{ content_mod.cache_dir, hash_hex }) catch return 0;
                defer g_alloc.free(path);
                if (std.fs.cwd().openFile(path, .{})) |f| {
                    f.close();
                    return 1; // 已存在 = 成功
                } else |_| {}
                // DHT 值是 Base64；fetch 负责解码并校验 SHA256，不能直接写缓存。
                const bytes = content_mod.fetch(a, hash_hex) catch |err| {
                    std.debug.print("[content] fetch_save hash={s} failed: {s}\n", .{ hash_hex, @errorName(err) });
                    return 0;
                };
                defer a.free(bytes);
                content_mod.writeCache(hash_hex, bytes) catch |err| {
                    std.debug.print("[content] cache write hash={s} failed: {s}\n", .{ hash_hex, @errorName(err) });
                    return 0;
                };
                return 1;
            }
        }.fetch_save,
        // Core 传 hash_hex（64 字符小写 hex），查本地 wasm-cache/<hex>.wasm
        .cache_check = struct {
            fn cache_check(hash_hex: []const u8) i32 {
                if (!content_mod.isValidHash(hash_hex)) return 0;
                const path = std.fmt.allocPrint(g_alloc, "{s}/{s}.wasm", .{ content_mod.cache_dir, hash_hex }) catch return 0;
                defer g_alloc.free(path);
                const file = std.fs.cwd().openFile(path, .{}) catch return 0;
                file.close();
                return 1;
            }
        }.cache_check,
        .cache_list = struct {
            fn cache_list(buf: []u8) i32 {
                std.fs.cwd().makeDir(content_mod.cache_dir) catch {};
                var dir = std.fs.cwd().openDir(content_mod.cache_dir, .{ .iterate = true }) catch {
                    @memcpy(buf[0..2], "[]");
                    return 2;
                };
                defer dir.close();
                var off: usize = 0;
                off = append(buf, off, "[");
                var first = true;
                var count: usize = 0;
                var it = dir.iterate();
                while (it.next() catch null) |entry| {
                    if (entry.kind != .file) continue;
                    const name = entry.name;
                    if (!std.mem.endsWith(u8, name, ".wasm")) continue;
                    if (!first) off = append(buf, off, ",");
                    first = false;
                    off = append(buf, off, "\"");
                    off = append(buf, off, name[0 .. name.len - 5]);
                    off = append(buf, off, "\"");
                    count += 1;
                    if (count >= 16) break;
                }
                off = append(buf, off, "]");
                return @intCast(off);
            }
        }.cache_list,
        .cache_clear = struct {
            fn cache_clear() i32 {
                var dir = std.fs.cwd().openDir(content_mod.cache_dir, .{ .iterate = true }) catch return 0;
                defer dir.close();
                var it = dir.iterate();
                var removed: i32 = 0;
                while (it.next() catch null) |entry| {
                    if (!std.mem.endsWith(u8, entry.name, ".wasm")) continue;
                    dir.deleteFile(entry.name) catch continue;
                    removed += 1;
                }
                return removed;
            }
        }.cache_clear,
    };

    var g_core_instance: ?wasmtime_rt.CoreInstance = null;
    defer if (g_core_instance) |*c| c.deinit();

    // ── Cache TTL: 清理 wasm-cache 里超过 7 天的文件 ──
    {
        const cache_dir = content_mod.cache_dir;
        std.fs.cwd().makeDir(cache_dir) catch {};
        const maybe_dir = std.fs.cwd().openDir(cache_dir, .{ .iterate = true }) catch null;
        if (maybe_dir) |d| {
            var dd = d;
            defer dd.close();
            const now_ns = std.time.nanoTimestamp();
            const max_age_ns: i128 = 7 * 24 * 3600 * 1_000_000_000; // 7 天 in ns
            var it = dd.iterate();
            var cleaned: i32 = 0;
            while (it.next() catch null) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.name, ".wasm")) continue;
                const stat = dd.statFile(entry.name) catch continue;
                const age = now_ns - stat.mtime;
                if (age > max_age_ns) {
                    dd.deleteFile(entry.name) catch continue;
                    cleaned += 1;
                }
            }
            if (cleaned > 0) std.debug.print("[cache] cleaned {d} expired files (>7d)\n", .{cleaned});
        }
    }

    if (core_bytes) |bytes| {
        std.debug.print("[core] loading core.wasm ({}B)...\n", .{bytes.len});
        g_core_instance = wasmtime_rt.CoreInstance.init(g_engine.get(), bytes, &bridge_ctx) catch |err| blk: {
            std.debug.print("[core] CoreInstance.init failed: {}\n", .{err});
            break :blk null;
        };
        if (g_core_instance) |*core| {
            std.debug.print("[core] ✅ Core WASM 嵌入成功！\n", .{});
            const config_json = "{\"log_level\":\"info\"}";
            const ret = core.coreInit(config_json);
            std.debug.print("[core] core_init({d}B config) = {d}\n", .{ config_json.len, ret });
            g_core_command_mode = ret == 0;
            if (g_core_command_mode) {
                std.fs.cwd().makePath(core_inbox_dir) catch |err| {
                    if (err != error.PathAlreadyExists) {
                        std.debug.print("[core-cmd] precreate inbox failed: {}\n", .{err});
                    }
                };
            }

            var resp_buf: [64]u8 = undefined;
            const ping = "ping";
            const ctl_ret = core.coreControl(ping, "", &resp_buf);
            if (ctl_ret > 0) {
                std.debug.print("[core] core_control('ping') = {d}, resp='{s}'\n", .{ ctl_ret, resp_buf[0..@intCast(ctl_ret)] });
            } else {
                std.debug.print("[core] core_control('ping') = {d}\n", .{ctl_ret});
            }

            const status = "status";
            const st_ret = core.coreControl(status, "", &resp_buf);
            if (st_ret > 0) {
                std.debug.print("[core] core_control('status') = {d}, resp='{s}'\n", .{ st_ret, resp_buf[0..@intCast(st_ret)] });
            }

            // 验证无效 action 返回 -1
            const bad = "unknown_action_xyz";
            const bad_ret = core.coreControl(bad, "", &resp_buf);
            std.debug.print("[core] core_control('unknown') = {d} (预期 -1)\n", .{bad_ret});

            // content_hash e2e 测试 — 完整 host func callback 链
            const hash_payload = "hello";
            const hash_ret = core.coreControl("content_hash", hash_payload, &resp_buf);
            if (hash_ret > 0) {
                std.debug.print("[core] core_control('content_hash','{s}') = {d}, resp='{s}'\n", .{ hash_payload, hash_ret, resp_buf[0..@intCast(hash_ret)] });
            }

            // fs_exists e2e — 验证 fsPathSafe 白名单 + 真实文件系统访问
            // 先确保 wasm-cache 目录存在
            std.fs.cwd().makeDir("wasm-cache") catch {};
            const fs_ret = core.coreControl("fs_exists", "wasm-cache", &resp_buf);
            if (fs_ret > 0) {
                std.debug.print("[core] core_control('fs_exists','wasm-cache') = {d}, resp='{s}'\n", .{ fs_ret, resp_buf[0..@intCast(fs_ret)] });
            }

            // fs_exists — 白名单外路径应该被 fsPathSafe 拒绝（返回 -1）
            const fs_bad = core.coreControl("fs_exists", "../secret", &resp_buf);
            std.debug.print("[core] core_control('fs_exists','../secret') = {d} (预期 -1)\n", .{fs_bad});

            // plugin_list_active — 真实 PM snapshot
            const list_ret = core.coreControl("plugin_list_active", "", &resp_buf);
            if (list_ret > 0) {
                std.debug.print("[core] core_control('plugin_list_active') = {d}, resp='{s}'\n", .{ list_ret, resp_buf[0..@intCast(list_ret)] });
            }

            // plugin_spawn — 真实 PM.startFromBytes 流程
            const spawn_ret = core.coreControl("plugin_spawn", "phase6_test", &resp_buf);
            if (spawn_ret > 0) {
                std.debug.print("[core] core_control('plugin_spawn','phase6_test') = {d}, resp='{s}'\n", .{ spawn_ret, resp_buf[0..@intCast(spawn_ret)] });
                // spawn 成功 → PM 里有 handle 了，cancel 一下清理
                const cancel_ret = core.coreControl("plugin_cancel", "0", &resp_buf);
                std.debug.print("[core] core_control('plugin_cancel',handle) = {d}\n", .{cancel_ret});
            } else {
                // spawn 失败（没有 phase6_test.wasm 或 PM 无 launcher）— 属预期
                std.debug.print("[core] core_control('plugin_spawn','phase6_test') = {d} (无 wasm 或 launcher)\n", .{spawn_ret});
            }

            // content_cache_check — 空缓存应该返回 0 (cached=false)
            const cache_ret = core.coreControl("content_cache_check", "0000000000000000000000000000000000000000000000000000000000000000", &resp_buf);
            if (cache_ret > 0) {
                std.debug.print("[core] core_control('content_cache_check') = {d}, resp='{s}'\n", .{ cache_ret, resp_buf[0..@intCast(cache_ret)] });
            }

            // content_cache_list — 列出 wasm-cache 目录
            const cache_list_ret = core.coreControl("content_cache_list", "", &resp_buf);
            if (cache_list_ret > 0) {
                std.debug.print("[core] core_control('content_cache_list') = {d}, resp='{s}'\n", .{ cache_list_ret, resp_buf[0..@intCast(cache_list_ret)] });
            }

            // core_metrics — Core 自监控状态
            const metrics_ret = core.coreControl("core_metrics", "", &resp_buf);
            if (metrics_ret > 0) {
                std.debug.print("[core] core_control('core_metrics') = {d}, resp='{s}'\n", .{ metrics_ret, resp_buf[0..@intCast(metrics_ret)] });
            }

            // dht_node_info — 无 sidecar → graceful fallback JSON
            const ni_ret = core.coreControl("dht_node_info", "", &resp_buf);
            if (ni_ret > 0) {
                std.debug.print("[core] core_control('dht_node_info') = {d}, resp='{s}'\n", .{ ni_ret, resp_buf[0..@intCast(ni_ret)] });
            }

            // content_publish dry-run — 无 sidecar → graceful -1
            const pub_ret = core.coreControl("content_publish", "test/phase7:hello", &resp_buf);
            if (pub_ret > 0) {
                std.debug.print("[core] core_control('content_publish','test/phase7:hello') = {d}, resp='{s}'\n", .{ pub_ret, resp_buf[0..@intCast(pub_ret)] });
            } else {
                std.debug.print("[core] core_control('content_publish','test/phase7:hello') = {d} (no sidecar, expected)\n", .{pub_ret});
            }

            // content_fetch dry-run — 无 sidecar → graceful -1
            const fet_ret = core.coreControl("content_fetch", "test/phase7", &resp_buf);
            if (fet_ret > 0) {
                std.debug.print("[core] core_control('content_fetch','test/phase7') = {d}, resp='{s}'\n", .{ fet_ret, resp_buf[0..@intCast(fet_ret)] });
            } else {
                std.debug.print("[core] core_control('content_fetch','test/phase7') = {d} (no sidecar, expected)\n", .{fet_ret});
            }

            // tick 测试
            core.coreTick();
            std.debug.print("[core] core_tick() called\n", .{});
        }
    }

    // ── CLI args ───────────────────────────────────────────────
    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);
    const config_path = if (args.len > 1) args[1] else "config.json";

    // ── 加载配置 ─────────────────────────────────────────────
    const cfg_text = blk: {
        const file = std.fs.cwd().openFile(config_path, .{}) catch |err| {
            std.debug.print("[info] {s} not found ({}), using defaults\n", .{ config_path, err });
            break :blk null;
        };
        defer file.close();
        break :blk try file.readToEndAlloc(alloc, 1024 * 64);
    };
    defer if (cfg_text) |t| alloc.free(t);

    const top_cfg = if (cfg_text) |text|
        try json.parseFromSlice(TopConfig, alloc, text, .{ .ignore_unknown_fields = true })
    else
        null;
    defer if (top_cfg) |p| p.deinit();

    const p2p_cfg = if (top_cfg) |c| c.value.p2p else null;

    // ── 动态插件运行时 ───────────────────────────────────────
    const plugin_manager = try plugin_mod.Manager.init(alloc);
    defer plugin_manager.deinit();
    g_plugin_manager = plugin_manager;
    defer g_plugin_manager = null;
    plugin_mod.global_manager = plugin_manager;
    defer plugin_mod.global_manager = null;
    plugin_manager.setLauncher(dynamicLaunch, null);

    // PM/launcher 已就绪，允许 Core 消费上次异常退出遗留的 inbox 命令。
    if (g_core_instance) |*core| {
        var ready_resp: [32]u8 = undefined;
        const ready_ret = core.coreControl("commands_ready", "", &ready_resp);
        if (ready_ret <= 0) g_core_command_mode = false;
    }

    // ── libp2p sidecar 与独立本地控制面 ─────────────────────
    var sidecar: sidecar_mod.SidecarDiscovery = undefined;
    var sidecar_active = false;
    defer if (sidecar_active) {
        discovery_mod.setDiscovery(null);
        g_disc = null;
        sidecar.deinit();
    };
    var control_server: control_mod.Server = undefined;
    var control_active = false;
    defer if (control_active) control_server.deinit();
    const network_enabled = p2p_cfg != null and p2p_cfg.?.enabled;

    if (p2p_cfg) |cfg| {
        if (cfg.enabled) {
            std.debug.print("\n=== [P2P] 启动 libp2p sidecar ===\n", .{});
            std.debug.print("[p2p] listen={d} bootstrap={d} relay_server={}\n", .{
                cfg.listen_addrs.len, cfg.bootstrap.len, cfg.relay.server,
            });
            try p2p_config_mod.validate(cfg);
            sidecar = try sidecar_mod.SidecarDiscovery.init(alloc, .{
                .sidecar_path = cfg.sidecar_path,
                .config_path = config_path,
                .request_timeout_ms = cfg.request_timeout_ms,
                .max_frame_bytes = cfg.max_frame_bytes,
            });
            sidecar_active = true;
            g_disc = sidecar.discovery();
            if (g_disc) |*d| discovery_mod.setDiscovery(d);

            // P1: 注册事件回调 — Rust sidecar 拓扑变化时写 inbox/topology_changed.json
            // Core drainInbox 读到后触发 pollDhtTopology，替代 30s 盲拉
            sidecar.core.on_event = sidecarOnEvent;
            sidecar.core.on_event_ctx = null;

            control_server = try control_mod.Server.init(alloc, .{
                .host = cfg.control_host,
                .port = cfg.control_port,
                .token = if (top_cfg) |c| c.value.control_token else null,
            }, pluginControlHandler);
            try control_server.start();
            control_active = true;

            std.debug.print("=== [P2P] 初始化完成 ===\n\n", .{});

            // 动态 seed 列表：voluntary_seeding=true 的节点自动注册到 DHT
            if (cfg.voluntary_seeding) {
                if (g_disc) |*disc| {
                    const state = disc.state(alloc) catch |err| {
                        std.debug.print("[seeds] 获取 node state 失败: {}\n", .{err});
                        return;
                    };
                    std.debug.print("[seeds] 注册为 voluntary seed: {s}\n", .{state.peer_id});
                    seeds_mod.registerSelf(alloc, state.peer_id) catch |err| {
                        std.debug.print("[seeds] 注册失败: {}\n", .{err});
                    };
                }
            }
        } else {
            std.debug.print("[p2p] P2P 网络已禁用\n", .{});
        }
    } else {
        std.debug.print("[p2p] 无 P2P 配置, 跳过\n", .{});
    }

    // ── WASM 插件执行 ────────────────────────────────────────
    const configs: []PlugConfig = if (top_cfg) |c| c.value.plugins orelse blk: {
        break :blk &[_]PlugConfig{};
    } else blk: {
        var defaults: [embedded_list.len]PlugConfig = undefined;
        for (&defaults, 0..) |*d, i| {
            d.* = .{
                .name = &.{},
                .embed_path = embedded_list[i].path,
                .mem_kb = 512,
                .timeout_ms = 5000,
                .network = false,
                .write = false,
                .allow_host_info = true,
            };
        }
        break :blk &defaults;
    };

    // wasmtime call 在 worker 线程内同步执行；外层按插件并发，join 等待全部返回。
    var threads = std.ArrayList(std.Thread).init(alloc);
    defer {
        for (threads.items) |t| t.join();
        threads.deinit();
    }

    for (configs) |plug_cfg| {
        const name = if (plug_cfg.name.len > 0) plug_cfg.name else plug_cfg.embed_path;
        const wasm_data = lookupEmbedded(plug_cfg.embed_path) orelse {
            std.debug.print("[skip] {s}: embedded file {s} not found\n", .{ name, plug_cfg.embed_path });
            continue;
        };

        if (plug_cfg.isolation == .process) {
            // ── 进程模式：spawn plugin_runner.exe（异步） ──
            const owned = try alloc.dupe(u8, wasm_data);
            _ = launchPluginProcess(0, name, owned, plug_cfg, false) catch |err| {
                std.debug.print("[error] 无法启动进程模式插件 {s}: {}\n", .{ name, err });
                alloc.free(owned);
                continue;
            };
        } else {
            // ── 线程模式（原有路径） ──
            const thread = std.Thread.spawn(.{}, runPlugin, .{ plug_cfg, wasm_data, network_enabled }) catch |err| {
                std.debug.print("[error] 无法启动插件线程 {s}: {}\n", .{ name, err });
                continue;
            };
            try threads.append(thread);
        }
    }

    for (threads.items) |t| t.join();
    threads.clearRetainingCapacity();
    std.debug.print("\nAll plugins executed.\n", .{});

    // Tokio 在 sidecar 内驱动网络；宿主仅按配置保持进程与控制面存活。
    if (network_enabled) {
        const run_duration = p2p_cfg.?.run_duration_s;
        std.debug.print("[p2p] sidecar 已就绪，保持运行 {d}s\n", .{run_duration});
        // 事件驱动循环：用 poll() 的 timeout 作为高精度定时器，替代固定 sleep(20ms)。
        // 所有 fd（控制通道 UDP / sidecar IPC）已在独立线程处理，主循环只负责：
        //   1. 按 Core 节流间隔 tick Core WASM（最小有效间隔 = metrics 15s）
        //   2. 每 100ms poll Core outbox（命令/metrics 需要低延迟读取）
        //   3. 检测 sidecar ready 边沿
        //   4. 每 republish_interval_s 触发 voluntary seed republish
        const start_ns = std.time.nanoTimestamp();
        // republish 间隔从配置读（默认 1 小时）
        const republish_interval_ns: i128 = @as(i128, @intCast(p2p_cfg.?.republish_interval_s)) * std.time.ns_per_s;
        // LRU 清理阈值从配置读（默认 24 小时）
        const lru_threshold_s: u64 = p2p_cfg.?.lru_threshold_s;
        // Core tick 间隔：metrics 每 15s 是最短有效任务；其余子任务节流更久。
        // 15s tick 一次足以覆盖所有 Core 内部节流，空跑开销降为原来的 0.013%。
        const core_tick_interval_ns: i128 = 15 * std.time.ns_per_s;
        // outbox poll 间隔：命令（metrics/状态）需要及时读取，保持 100ms
        const cmd_poll_interval_ns: i128 = 100 * std.time.ns_per_ms;
        var last_cmd_poll_ns: i128 = start_ns;
        var last_core_tick_ns: i128 = start_ns - core_tick_interval_ns; // 首次立即 tick
        var last_republish_ns: i128 = start_ns;
        var last_disc_state = g_disc != null;
        // 节点状态自发布：每 30s 把本机 NodeState PUT 到 DHT "node:<peer_id>"
        // 供只读 web 仪表盘跨节点发现（MVP 方案 A）
        const status_publish_interval_ns: i128 = 30 * std.time.ns_per_s;
        var last_status_publish_ns: i128 = start_ns - status_publish_interval_ns; // 首次立即发布
        const run_deadline_ns: i128 = start_ns + @as(i128, run_duration) * 1_000_000_000;

        while (std.time.nanoTimestamp() < run_deadline_ns) {
            const now = std.time.nanoTimestamp();

            // ── 计算下次需要做事的时间，作为 poll timeout ──
            // Core emitCmd() 会通过 outbox_notify 设置唤醒标志，
            // 此时立即返回（不等 100ms），实现命令低延迟响应。
            const wakeup = wasmtime_rt.g_outbox_wakeup.swap(false, .acq_rel);
            const next_cmd_poll: i128 = last_cmd_poll_ns + cmd_poll_interval_ns;
            const next_core_tick: i128 = last_core_tick_ns + core_tick_interval_ns;
            const next_republish: i128 = last_republish_ns + republish_interval_ns;
            const next_wakeup: i128 = @min(next_cmd_poll, @min(next_core_tick, next_republish));
            const remaining_ns: i128 = next_wakeup - now;
            if (wakeup or remaining_ns <= 0) {
                // 有命令待处理或已到期，立即处理（不睡）
            } else {
                // 高精度睡眠到下次到期（替代原固定 sleep(20ms) 空转）
                // Windows WSAPoll 不支持空 fd 数组，直接用 std.time.sleep
                const wait_ns: u64 = @intCast(@min(remaining_ns, std.math.maxInt(u64)));
                std.time.sleep(wait_ns);
            }

            const wake_ns = std.time.nanoTimestamp();

            if (g_core_instance) |*core| {
                // ── Core outbox poll（100ms 周期或唤醒信号立即触发）──
                if (wakeup or wake_ns - last_cmd_poll_ns >= cmd_poll_interval_ns) {
                    last_cmd_poll_ns = wake_ns;
                    while (core.pollCmd()) |cmd| {
                        std.debug.print("[core→host] {s}\n", .{cmd});
                    }
                }

                // ── Core tick（每 5s，内部有各自节流）──
                if (wake_ns - last_core_tick_ns >= core_tick_interval_ns) {
                    last_core_tick_ns = wake_ns;
                    // coreTick 期间切短超时（2s），避免 discover/publish 周期 sidecar 卡死
                    // 时主循环阻塞 10s。control handler 路径仍用完整超时（10s）。
                    if (sidecar_active) sidecar.setTickMode(true);
                    core.coreTick();
                    if (sidecar_active) sidecar.setTickMode(false);
                }

                // ── sidecar ready 事件：首次检测到 Discovery 就绪时触发 ──
                const disc_now = g_disc != null;
                if (disc_now and !last_disc_state) {
                    // 自动 publish embedded plugins 字节码到 DHT（原生壳做 SHA256 + publish，Core 无此能力）
                    var hexes: [embedded_list.len][content_mod.HASH_HEX_LEN]u8 = undefined;
                    for (embedded_list, 0..) |plug, i| {
                        const hex = content_mod.publish(g_alloc, plug.data) catch |err| {
                            std.debug.print("[sidecar] publish {s} failed: {}\n", .{ plug.path, err });
                            hexes[i] = "0000000000000000000000000000000000000000000000000000000000000000".*;
                            continue;
                        };
                        hexes[i] = hex;
                        std.debug.print("[sidecar] published {s} → wasm/v1/{s} ({d}B)\n", .{ plug.path, hex, plug.data.len });
                    }

                    // Phase 33: 写 wasm-cache/plugins.manifest → Core 自主读取（零 coreControl 调用）
                    {
                        var reg_json: [1024]u8 = undefined;
                        var roff: usize = 0;
                        roff = append(reg_json[0..], roff, "[");
                        for (embedded_list, 0..) |plug, i| {
                            if (i > 0) roff = append(reg_json[0..], roff, ",");
                            const name = std.fs.path.basename(plug.path);
                            roff = append(reg_json[0..], roff, "{\"name\":\"");
                            roff = append(reg_json[0..], roff, name);
                            roff = append(reg_json[0..], roff, "\",\"hash\":\"");
                            roff = append(reg_json[0..], roff, &hexes[i]);
                            roff = append(reg_json[0..], roff, "\",\"size\":");
                            roff = appendInt(reg_json[0..], roff, @intCast(plug.data.len));
                            roff = append(reg_json[0..], roff, "}");
                        }
                        roff = append(reg_json[0..], roff, "]");
                        std.fs.cwd().writeFile(.{ .sub_path = "wasm-cache/plugins.manifest", .data = reg_json[0..roff] }) catch |err| {
                            std.debug.print("[sidecar] write manifest failed: {}\n", .{err});
                        };
                        std.debug.print("[sidecar] wrote wasm-cache/plugins.manifest ({d} plugins)\n", .{embedded_list.len});
                    }
                    // sidecar_ready 事件由 Core pollPM 自检测替代 — 不再需要原生壳推 onEvent
                }
                last_disc_state = disc_now;

                // ── 后台 republish：每 1 小时重新注册自己为 seed ──
                if (wake_ns - last_republish_ns >= republish_interval_ns) {
                    last_republish_ns = wake_ns;
                    if (p2p_cfg.?.voluntary_seeding) {
                        if (g_disc) |*disc| {
                            if (disc.state(g_alloc)) |state| {
                                seeds_mod.registerSelf(g_alloc, state.peer_id) catch |err| {
                                    std.debug.print("[seeds] republish 失败: {}\n", .{err});
                                };
                                std.debug.print("[seeds] republish 完成: {s}\n", .{state.peer_id});
                            } else |err| {
                                std.debug.print("[seeds] republish: 获取 state 失败: {}\n", .{err});
                            }
                        }
                    }
                    // 同时清理过期的 partial 目录（阈值从配置读）
                    content_mod.cleanupStalePartials(lru_threshold_s);
                }

                // ── 节点状态自发布：每 30s 把本机 NodeState PUT 到 DHT "node:<peer_id>" ──
                // 供只读 web 仪表盘跨节点发现（MVP 方案 A，无 controller 依赖）
                if (wake_ns - last_status_publish_ns >= status_publish_interval_ns) {
                    last_status_publish_ns = wake_ns;
                    if (g_disc) |*disc| {
                        if (disc.state(g_alloc)) |state_val| {
                            var state = state_val;
                            // 构造 key: "node:<peer_id>"
                            var key_buf: [128]u8 = undefined;
                            const key_len = std.fmt.bufPrint(&key_buf, "node:{s}", .{state.peer_id}) catch {
                                std.debug.print("[status-pub] key 构造失败（peer_id 过长）\n", .{});
                                state.deinit(g_alloc);
                                continue;
                            };

                            // 构造 value JSON（紧凑，避免 allocator 麻烦）
                            var val_buf: [1024]u8 = undefined;
                            var voff: usize = 0;
                            const v = val_buf[0..];
                            voff = append(v, voff, "{\"peer_id\":\"");
                            voff = append(v, voff, state.peer_id);
                            voff = append(v, voff, "\",\"management_id\":\"");
                            voff = append(v, voff, state.management_id);
                            voff = append(v, voff, "\",\"routing_peers\":");
                            voff = appendInt(v, voff, state.routing_peers);
                            voff = append(v, voff, ",\"connected_peers\":");
                            voff = appendInt(v, voff, state.connected_peers);
                            voff = append(v, voff, ",\"store_count\":");
                            // store_count 是 usize，appendInt 接受 u32，安全 cast
                            voff = appendInt(v, voff, @intCast(state.store_count));
                            voff = append(v, voff, ",\"autonat\":\"");
                            voff = append(v, voff, state.autonat_status);
                            voff = append(v, voff, "\",\"ts\":");
                            const now_s: u32 = @intCast(@divFloor(std.time.timestamp(), 1));
                            voff = appendInt(v, voff, now_s);
                            voff = append(v, voff, "}");
                            const value_str = v[0..voff];

                            // PUT 到 DHT
                            const accepted = disc.dhtPut(key_len, value_str, state.management_id, 2) catch |err| {
                                std.debug.print("[status-pub] dhtPut 失败: {}\n", .{err});
                                state.deinit(g_alloc);
                                continue;
                            };
                            if (accepted) {
                                std.debug.print("[status-pub] published {s} ({d}B)\n", .{ key_len, value_str.len });
                            } else {
                                std.debug.print("[status-pub] dhtPut 未接受 {s}\n", .{key_len});
                            }
                            state.deinit(g_alloc);
                        } else |err| {
                            std.debug.print("[status-pub] 获取 state 失败: {}\n", .{err});
                        }
                    }
                }
            }
        }
        if (g_core_instance) |*core| {
            core.coreTick(); // final tick
        }
    } else {
        // 非 P2P 模式也 tick 一下 Core（如果存在）
        if (g_core_instance) |*core| {
            core.coreTick();
        }
    }
}
