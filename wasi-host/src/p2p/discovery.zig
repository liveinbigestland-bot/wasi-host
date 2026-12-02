/// 网络发现 / DHT 数据面抽象层（Phase 1 接缝）。
///
/// 目的：把「应用逻辑」与「网络后端」解耦。当前后端是自研 Chord
/// （ChordDiscovery 包装 ChordNode），未来 Phase 2 可替换为 Rust libp2p
/// sidecar 实现同一接口，应用层（content.zig / p2p_bindings.zig /
/// main.zig 状态上报）无需改动。
///
/// 设计原则：
/// - 接口只描述「能对网络后端做什么」，不描述「如何构造后端」——
///   构造/join 选项等生命周期编排留在 main.zig 组合根。
/// - dhtGet 返回的切片由调用方传入的 allocator 分配并拥有，调用方负责释放。
///   这样契约清晰，不依赖后端内部 arena 的生命周期。
/// - 用 vtable（ctx + 函数指针表）而非 interface/anytype，避免 Zig 泛型膨胀，
///   且 sidecar 经 IPC 注入也能适配。
const std = @import("std");

const chord_types = @import("./chord/types.zig");
const ring = @import("./chord/ring.zig");

pub const NodeId = ring.NodeId;
pub const NodeAddr = chord_types.NodeAddr;

/// 控制通道处理器签名（与 node.zig ControlHandler 同形）
pub const ControlHandlerFn = *const fn (
    action: []const u8,
    params: std.json.Value,
    arena: std.mem.Allocator,
) ?[]u8;

/// 节点拓扑快照（供 node_status / node_info 上报）
pub const NodeState = struct {
    own_id: NodeId,
    own_host: []const u8,
    own_port: u16,
    own_pk_hex: []const u8,
    successor: ?NodeAddr,
    predecessor: ?NodeAddr,
    store_count: usize,
};

/// DHT 单条记录（dhtGet 返回值）。切片由调用方 allocator 拥有。
pub const DhtEntry = struct {
    found: bool,
    key: []const u8,
    value: []const u8,
    owner: []const u8,
    permission: u8,
    version: u64,
};

pub const Discovery = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// 驱动后端周期性维护（stabilize / 中继重连等）。main 主循环调用。
        tick: *const fn (ctx: *anyopaque) void,
        /// 释放后端资源。
        deinit: *const fn (ctx: *anyopaque) void,
        /// 拓扑快照。
        state: *const fn (ctx: *anyopaque) NodeState,
        /// 找到负责 key_id 的节点地址。
        locateKey: *const fn (ctx: *anyopaque, key_id: NodeId) anyerror!NodeAddr,
        /// 取值。key_id 由调用方按自身规则预计算（content 用 SHA-256、
        /// 插件键用 SHA-1），后端用它路由；key 是原始串，用于存储/RPC。
        /// 返回 null 表示未找到（或权限不足）。切片由 alloc 拥有，调用方释放。
        dhtGet: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, key_id: NodeId, key: []const u8) anyerror!?DhtEntry,
        /// 存值。同上，key_id 用于路由，key/value 用于存储。返回是否被接受。
        dhtPut: *const fn (
            ctx: *anyopaque,
            key_id: NodeId,
            key: []const u8,
            value: []const u8,
            owner: []const u8,
            permission: u8,
        ) anyerror!bool,
        /// 启动本地 TCP 监听器（入站请求注入依赖它）。
        startTcpListener: *const fn (ctx: *anyopaque, host: []const u8, port: u16) anyerror!void,
        /// 设置控制通道处理器。
        setControlHandler: *const fn (ctx: *anyopaque, handler: ?ControlHandlerFn) void,
        /// 设置控制通道 token。
        setControlToken: *const fn (ctx: *anyopaque, token: []const u8) void,
    };

    pub fn tick(self: *Discovery) void {
        self.vtable.tick(self.ctx);
    }

    pub fn deinit(self: *Discovery) void {
        self.vtable.deinit(self.ctx);
    }

    pub fn state(self: *Discovery) NodeState {
        return self.vtable.state(self.ctx);
    }

    pub fn locateKey(self: *Discovery, key_id: NodeId) !NodeAddr {
        return self.vtable.locateKey(self.ctx, key_id);
    }

    pub fn dhtGet(self: *Discovery, alloc: std.mem.Allocator, key_id: NodeId, key: []const u8) !?DhtEntry {
        return self.vtable.dhtGet(self.ctx, alloc, key_id, key);
    }

    pub fn dhtPut(self: *Discovery, key_id: NodeId, key: []const u8, value: []const u8, owner: []const u8, permission: u8) !bool {
        return self.vtable.dhtPut(self.ctx, key_id, key, value, owner, permission);
    }

    pub fn startTcpListener(self: *Discovery, host: []const u8, port: u16) !void {
        return self.vtable.startTcpListener(self.ctx, host, port);
    }

    pub fn setControlHandler(self: *Discovery, handler: ?ControlHandlerFn) void {
        self.vtable.setControlHandler(self.ctx, handler);
    }

    pub fn setControlToken(self: *Discovery, token: []const u8) void {
        self.vtable.setControlToken(self.ctx, token);
    }
};

// ── 进程内单例（由 main 设置，供无参路径取用）──────────────

var g_discovery: ?*Discovery = null;

pub fn setDiscovery(d: ?*Discovery) void {
    g_discovery = d;
}

pub fn getDiscovery() ?*Discovery {
    return g_discovery;
}

// ── 测试 ───────────────────────────────────────────────────

test "Discovery vtable dispatch" {
    const fake_ctx = struct {
        calls: u32 = 0,
        last_key: []const u8 = "",
    };
    var ctx = fake_ctx{};

    const vt = Discovery.VTable{
        .tick = struct {
            fn f(c: *anyopaque) void {
                @as(*fake_ctx, @ptrCast(@alignCast(c))).calls += 1;
            }
        }.f,
        .deinit = struct {
            fn f(c: *anyopaque) void {
                _ = c;
            }
        }.f,
        .state = struct {
            fn f(c: *anyopaque) NodeState {
                _ = c;
                return .{
                    .own_id = 0,
                    .own_host = "h",
                    .own_port = 1,
                    .own_pk_hex = "pk",
                    .successor = null,
                    .predecessor = null,
                    .store_count = 0,
                };
            }
        }.f,
        .locateKey = struct {
            fn f(c: *anyopaque, id: NodeId) anyerror!NodeAddr {
                _ = c;
                _ = id;
                return NodeAddr{ .id = 0, .host = "x", .port = 2 };
            }
        }.f,
        .dhtGet = struct {
            fn f(c: *anyopaque, alloc: std.mem.Allocator, key_id: NodeId, key: []const u8) anyerror!?DhtEntry {
                _ = key_id;
                const fc = @as(*fake_ctx, @ptrCast(@alignCast(c)));
                fc.last_key = key;
                fc.calls += 1;
                const dup = try alloc.dupe(u8, "v");
                return DhtEntry{ .found = true, .key = key, .value = dup, .owner = "o", .permission = 0, .version = 1 };
            }
        }.f,
        .dhtPut = struct {
            fn f(c: *anyopaque, key_id: NodeId, key: []const u8, value: []const u8, owner: []const u8, permission: u8) anyerror!bool {
                _ = c;
                _ = key_id;
                _ = value;
                _ = owner;
                _ = permission;
                _ = key;
                return true;
            }
        }.f,
        .startTcpListener = struct {
            fn f(c: *anyopaque, host: []const u8, port: u16) anyerror!void {
                _ = c;
                _ = host;
                _ = port;
            }
        }.f,
        .setControlHandler = struct {
            fn f(c: *anyopaque, handler: ?ControlHandlerFn) void {
                _ = c;
                _ = handler;
            }
        }.f,
        .setControlToken = struct {
            fn f(c: *anyopaque, token: []const u8) void {
                _ = c;
                _ = token;
            }
        }.f,
    };

    var d = Discovery{ .ctx = @ptrCast(&ctx), .vtable = &vt };
    d.tick();
    try std.testing.expectEqual(@as(u32, 1), ctx.calls);

    const s = d.state();
    try std.testing.expectEqualStrings("h", s.own_host);

    const loc = try d.locateKey(42);
    try std.testing.expectEqual(@as(u16, 2), loc.port);

    const alloc = std.testing.allocator;
    const entry = try d.dhtGet(alloc, 0, "k");
    try std.testing.expect(entry != null);
    try std.testing.expect(entry.?.found);
    try std.testing.expectEqualStrings("v", entry.?.value);
    alloc.free(entry.?.value);
    try std.testing.expectEqualStrings("k", ctx.last_key);
    try std.testing.expectEqual(@as(u32, 2), ctx.calls);

    const ok = try d.dhtPut(0, "k", "v", "o", 0);
    try std.testing.expect(ok);
}
