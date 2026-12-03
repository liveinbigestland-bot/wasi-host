const std = @import("std");
const json = std.json;
const builtin = @import("builtin");
const logging = @import("logging");

const wasm3 = @cImport({
    @cInclude("wasm3.h");
    @cInclude("m3_env.h");
    @cInclude("m3_api_wasi.h");
});

const p2p_config_mod = @import("src/p2p/config.zig");
const p2p_bindings = @import("src/host/p2p_bindings.zig");
const plugin_mod = @import("src/plugin/manager.zig");
const content_mod = @import("src/plugin/content.zig");
const discovery_mod = @import("src/p2p/discovery.zig");
const sidecar_mod = @import("src/p2p/sidecar_discovery.zig");
const control_mod = @import("src/control/server.zig");

/// 进程级分配器（runPlugin 作为线程入口时无法通过参数获得）
var g_alloc: std.mem.Allocator = undefined;
/// 动态插件运行时管理器（worker 完成时回写结果）
var g_plugin_manager: ?*plugin_mod.Manager = null;
/// 进程内 libp2p Discovery 实例，wasm3 userdata 与控制面共用。
var g_disc: ?discovery_mod.Discovery = null;

const plug_ai = @embedFile("plug/ai_plugin.wasm");
const plug_api = @embedFile("plug/api_plugin.wasm");
const EmbeddedPlug = struct {
    path: []const u8,
    data: []const u8,
};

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

// ── M3RawCall host functions ──────────────────────────────────────
// wasm3 M3RawCall signature:
//   const void* (*)(IM3Runtime, IM3ImportContext, uint64_t* _sp, void* _mem)
//
// Return NULL (= m3Err_none) for success.
// Write return value: *((type*)_sp) = value

// WASI errno: __WASI_ERRNO_ACCES = 2 (Permission denied)
// 用于沙箱 stub：当 cfg.write=false 时阻止 WASM 写文件能力。
const WASI_ERRNO_ACCES: u32 = 2;

/// 沙箱 stub：始终返回 WASI EACCES（Permission denied），用于覆盖
/// m3_LinkWASI 已链接的 fd_write/path_open/fd_fdstat_set_flags，
/// 在 cfg.write=false 时强制阻断 WASM 对宿主文件系统的写入/打开能力。
fn wasi_stub_denied(
    _: ?*anyopaque,
    _: ?*anyopaque,
    sp: ?*u64,
    _: ?*anyopaque,
) callconv(.C) ?*const anyopaque {
    if (sp) |s| {
        // 返回值写入 sp[0] 低 32 位（WASI errno 为 u16/u32 都兼容）
        @as(*u32, @ptrCast(@alignCast(s))).* = WASI_ERRNO_ACCES;
    }
    return null; // m3Err_none：分发成功，errno 由 WASM 读取
}

/// 在 m3_LinkWASI 之后链接沙箱 stub，覆盖写能力相关函数。
/// 链接顺序：m3_LinkWASI 在前，本函数在后 — wasm3 的 FindAndLinkFunction
/// 对每个匹配 import 调用 CompileRawFunction，后调用覆盖前绑定。
fn linkWriteBlockingStubs(mod: ?*wasm3.M3Module) void {
    const stub: wasm3.M3RawCall = @ptrCast(&wasi_stub_denied);
    // fd_write: i(i*i*) — 阻断所有 fd 写入（含 stdout/stderr，配置 write=false 即不允许）
    _ = wasm3.m3_LinkRawFunction(mod, "wasi_unstable", "fd_write", "i(i*i*)", stub);
    _ = wasm3.m3_LinkRawFunction(mod, "wasi_snapshot_preview1", "fd_write", "i(i*i*)", stub);
    // fd_fdstat_set_flags: i(ii) — 阻止把 fd 改为可写
    _ = wasm3.m3_LinkRawFunction(mod, "wasi_unstable", "fd_fdstat_set_flags", "i(ii)", stub);
    _ = wasm3.m3_LinkRawFunction(mod, "wasi_snapshot_preview1", "fd_fdstat_set_flags", "i(ii)", stub);
    // path_open: i(ii*iiIIi*) — 阻止打开任何路径（含只读打开，避免探测沙箱边界）
    _ = wasm3.m3_LinkRawFunction(mod, "wasi_unstable", "path_open", "i(ii*iiIIi*)", stub);
    _ = wasm3.m3_LinkRawFunction(mod, "wasi_snapshot_preview1", "path_open", "i(ii*iiIIi*)", stub);
}

fn host_cpu_cores(_: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    @as(*u32, @ptrCast(@alignCast(sp))).* = getCpuCores();
    return null;
}

fn host_cpu_usage(_: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    @as(*f32, @ptrCast(@alignCast(sp))).* = readCpuUsage();
    return null;
}

fn host_mem_total(_: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    sp.?.* = std.process.totalSystemMemory() catch 0;
    return null;
}

fn host_mem_free(_: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    sp.?.* = readFreeMemory();
    return null;
}

fn host_os_tag(runtime: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    var mem_len: u32 = 0;
    const i3runtime = @as(wasm3.IM3Runtime, @ptrCast(@alignCast(runtime)));
    const mem_base = wasm3.m3_GetMemory(i3runtime, &mem_len, 0);

    const name_len = std.mem.indexOfScalar(u8, &os_name_buf, 0) orelse @min(@as(usize, 31), os_name_buf.len);
    const safe_offset = if (mem_len > 128) mem_len - 128 else 0;

    if (mem_base) |base| {
        const dest = base + safe_offset;
        @memcpy(dest[0..name_len], os_name_buf[0..name_len]);
        dest[name_len] = 0;
    }
    @as(*u32, @ptrCast(@alignCast(sp))).* = safe_offset;
    return null;
}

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

/// WASM 执行 worker 上下文。
/// launchPlugin 在堆上分配 work；worker 接管 env/runtime，完成 m3_Call、
/// 事件上报、结果回写和资源释放。控制信号（取消/超时）通过 m3_Yield 与
/// 循环回边钩子在指令边界生效，worker 因此总能正常退出并释放资源；
/// 仅当卡在原生宿主调用（如阻塞 socket）时才由等待方 detach。
const PluginCallWork = struct {
    cfg: PlugConfig,
    env: *wasm3.M3Environment,
    runtime: *wasm3.M3Runtime,
    entry_fn: *wasm3.M3Function,
    mgr: ?*plugin_mod.Manager,
    plugin_handle: u64,
    start_time: i128,
    control: *plugin_mod.ControlBlock,
    /// 模块字节码（wasm3 不拷贝，worker 结束后释放）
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

        const call_result = wasm3.m3_Call(self.entry_fn, 0, null);
        const dur_ms = self.durationMs();
        const sig = self.control.signal.load(.acquire);

        if (sig == plugin_mod.sig_timeout) {
            std.debug.print("[超时] {s}: 执行超时 {d}ms\n", .{ self.cfg.name, self.cfg.timeout_ms });
            if (self.mgr) |pm| pm.setResult(self.plugin_handle, .timeout, -1, dur_ms, "execution timeout");
        } else if (sig == plugin_mod.sig_cancel) {
            std.debug.print("[取消] {s}: 已被请求终止\n", .{self.cfg.name});
            if (self.mgr) |pm| pm.setResult(self.plugin_handle, .cancelled, -7, dur_ms, "cancelled");
        } else if (call_result) |msg| {
            const slice = std.mem.sliceTo(msg, 0);
            if (std.mem.indexOf(u8, slice, "exit") != null) {
                self.postComplete(dur_ms);
            } else {
                std.debug.print("[错误] {s}: 执行失败 ({s})\n", .{ self.cfg.name, slice });
                if (self.mgr) |pm| pm.setResult(self.plugin_handle, .failed, -5, dur_ms, slice);
            }
        } else {
            self.postComplete(dur_ms);
        }

        // 释放运行时与环境（worker 接管的所有权）
        wasm3.m3_FreeRuntime(self.runtime);
        wasm3.m3_FreeEnvironment(self.env);
        g_alloc.free(self.owned_bytes);
        if (self.name_owned) g_alloc.free(self.cfg.name);
        if (self.self_free) g_alloc.destroy(self);
    }
};

fn reportPluginError(handle: u64, code: i32, msg: []const u8) void {
    if (g_plugin_manager) |pm| pm.setResult(handle, .failed, code, 0, msg);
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

/// 装载核心。owned_bytes 所有权在本函数终止时统一释放（解析已复制数据）。
/// wait=true：阻塞至完成/超时（启动期语义）；wait=false：立即返回（动态语义）。
fn launchPlugin(
    cfg: PlugConfig,
    owned_bytes: []const u8,
    network_enabled: bool,
    wait: bool,
) !u64 {
    // wasm3 不拷贝字节码：早期错误路径这里释放，成功路径转交 worker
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

    const env = wasm3.m3_NewEnvironment() orelse {
        std.debug.print("[错误] {s}: 创建环境失败\n", .{name});
        reportPluginError(handle, -1, "Failed to create WASM environment");
        return error.PluginLaunchFailed;
    };
    // 资源所有权标志：早期错误路径由 defer 释放；成功路径转交给 worker。
    var env_owned: bool = true;
    defer if (env_owned) wasm3.m3_FreeEnvironment(env);

    const disc_userdata: ?*anyopaque = if (discovery_mod.getDiscovery()) |d| @ptrCast(d) else null;
    const runtime = wasm3.m3_NewRuntime(env, cfg.mem_kb * 1024, disc_userdata) orelse {
        std.debug.print("[错误] {s}: 创建运行时失败\n", .{name});
        reportPluginError(handle, -1, "Failed to create WASM runtime");
        return error.PluginLaunchFailed;
    };
    var runtime_owned: bool = true;
    defer if (runtime_owned) wasm3.m3_FreeRuntime(runtime);

    if (guard.check()) {
        std.debug.print("[超时] {s}: 初始化超时\n", .{name});
        reportPluginError(handle, -1, "Initialization timeout");
        return error.PluginLaunchFailed;
    }

    var mod: ?*wasm3.M3Module = null;
    if (wasm3.m3_ParseModule(env, &mod, owned_bytes.ptr, @intCast(owned_bytes.len)) != 0) {
        std.debug.print("[错误] {s}: 模块解析失败\n", .{name});
        reportPluginError(handle, -2, "Failed to parse WASM module");
        return error.PluginLaunchFailed;
    }
    if (guard.check()) {
        reportPluginError(handle, -2, "Parse timeout");
        return error.PluginLaunchFailed;
    }

    if (wasm3.m3_LoadModule(runtime, mod) != 0) {
        std.debug.print("[错误] {s}: 模块加载失败\n", .{name});
        reportPluginError(handle, -3, "Failed to load WASM module");
        return error.PluginLaunchFailed;
    }
    if (guard.check()) {
        reportPluginError(handle, -3, "Load timeout");
        return error.PluginLaunchFailed;
    }

    _ = wasm3.m3_LinkWASI(mod);
    // P0-2 沙箱强制：在 m3_LinkWASI 之后覆盖 fd_write/path_open/fd_fdstat_set_flags，
    // 使 cfg.write=false 时 WASM 无法绕过配置直接调用 WASI 写入或打开文件。
    if (!cfg.write) {
        linkWriteBlockingStubs(mod);
        std.debug.print("[沙箱] {s}: write=false → 已阻断 WASI fd_write/path_open/fd_fdstat_set_flags\n", .{name});
    }
    if (guard.check()) {
        reportPluginError(handle, -3, "Link timeout");
        return error.PluginLaunchFailed;
    }

    if (cfg.allow_host_info) {
        inline for (.{
            .{ "cpu_cores", "i()", &host_cpu_cores },
            .{ "cpu_usage", "f()", &host_cpu_usage },
            .{ "mem_total", "I()", &host_mem_total },
            .{ "mem_free", "I()", &host_mem_free },
            .{ "os_tag", "*()", &host_os_tag },
        }) |entry| {
            const result = wasm3.m3_LinkRawFunction(mod, "host", entry[0], entry[1], @ptrCast(entry[2]));
            if (result) |msg| {
                const slice = std.mem.sliceTo(msg, 0);
                if (std.mem.indexOf(u8, slice, "function lookup") == null) {
                    std.debug.print("[警告] {s}: 绑定 {s} 失败 ({s})\n", .{ name, entry[0], slice });
                }
            }
        }
    }

    // 注册 P2P 宿主函数（如果 P2P 网络已启用）
    if (network_enabled and cfg.network) {
        inline for (.{
            .{ "dht_get", "i(ii)", &p2p_bindings.host_dht_get },
            .{ "dht_put", "i(iiiii)", &p2p_bindings.host_dht_put },
            .{ "node_info", "i()", &p2p_bindings.host_node_info },
        }) |entry| {
            const result = wasm3.m3_LinkRawFunction(mod, "host", entry[0], entry[1], @ptrCast(entry[2]));
            if (result) |msg| {
                const slice = std.mem.sliceTo(msg, 0);
                if (std.mem.indexOf(u8, slice, "function lookup") == null) {
                    std.debug.print("[警告] {s}: 绑定 {s} 失败 ({s})\n", .{ name, entry[0], slice });
                }
            }
        }
        std.debug.print("[p2p] 已为 {s} 注册 P2P 宿主函数\n", .{name});
    }
    if (guard.check()) {
        reportPluginError(handle, -3, "Binding timeout");
        return error.PluginLaunchFailed;
    }

    var entry_fn: ?*wasm3.M3Function = null;
    if (wasm3.m3_FindFunction(&entry_fn, runtime, "_start") != 0) {
        std.debug.print("[警告] {s}: 未找到 _start 入口\n", .{name});
        reportPluginError(handle, -4, "Failed to find _start entry point");
        return error.PluginLaunchFailed;
    }
    if (entry_fn == null) {
        reportPluginError(handle, -4, "Missing _start entry point");
        return error.PluginLaunchFailed;
    }

    const work = try g_alloc.create(PluginCallWork);
    errdefer g_alloc.destroy(work);
    work.* = .{
        .cfg = cfg,
        .env = env,
        .runtime = runtime,
        .entry_fn = entry_fn.?,
        .mgr = g_plugin_manager,
        .plugin_handle = handle,
        .start_time = start_time,
        .control = control,
        .owned_bytes = owned_bytes,
        .name_owned = !wait,
        .self_free = !wait,
    };
    env_owned = false;
    runtime_owned = false;
    bytes_owned = false;

    work.thread = std.Thread.spawn(.{}, PluginCallWork.run, .{work}) catch |e| {
        std.debug.print("[错误] {s}: 无法创建执行线程 ({})\n", .{ name, e });
        reportPluginError(handle, -6, "Failed to spawn worker thread");
        g_alloc.destroy(work);
        env_owned = true;
        runtime_owned = true;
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

    // 超时：先发取消信号，worker 应在指令边界退出；给予 200ms 宽限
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
        // 卡在原生宿主调用（如阻塞 socket）：无法中断，detach 兜底
        std.debug.print("[超时] {s}: 执行超时 {d}ms（worker 已 detach）\n", .{ name, cfg.timeout_ms });
        work.thread.?.detach();
    }
    return handle;
}

pub fn main() !void {
    initOsNameBuf();

    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();
    g_alloc = alloc;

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

            control_server = try control_mod.Server.init(alloc, .{
                .host = cfg.control_host,
                .port = cfg.control_port,
                .token = if (top_cfg) |c| c.value.control_token else null,
            }, pluginControlHandler);
            try control_server.start();
            control_active = true;

            std.debug.print("=== [P2P] 初始化完成 ===\n\n", .{});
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

    // runPlugin 内部已将 m3_Call 移至 worker 线程并带超时熔断；
    // 外层仍按插件并发执行，join 等待全部返回（超时的 worker 已 detach）。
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
        const thread = std.Thread.spawn(.{}, runPlugin, .{ plug_cfg, wasm_data, network_enabled }) catch |err| {
            std.debug.print("[error] 无法启动插件线程 {s}: {}\n", .{ name, err });
            continue;
        };
        try threads.append(thread);
    }

    for (threads.items) |t| t.join();
    threads.clearRetainingCapacity();
    std.debug.print("\nAll plugins executed.\n", .{});

    // Tokio 在 sidecar 内驱动网络；宿主仅按配置保持进程与控制面存活。
    if (network_enabled) {
        const run_duration = p2p_cfg.?.run_duration_s;
        std.debug.print("[p2p] sidecar 已就绪，保持运行 {d}s\n", .{run_duration});
        std.time.sleep(run_duration * std.time.ns_per_s);
    }
}
