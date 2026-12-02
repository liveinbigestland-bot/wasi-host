/// Chord 后端对 Discovery 接口的实现（Phase 1 适配器）。
///
/// 不持有资源、不改变行为：所有方法委托给现有 ChordNode。
/// dhtGet / dhtPut 的本地快路径逻辑逐字复刻自 p2p_bindings.zig，
/// 以保证迁移后行为完全一致。
///
/// 用法（main.zig 组合根）：
///   var disc = Discovery{ .ctx = @ptrCast(&chord), .vtable = &vtable };
///   discovery_mod.setDiscovery(&disc);
const std = @import("std");
const discovery = @import("../discovery.zig");
const node_mod = @import("node.zig");
const types = @import("types.zig");
const meta_types = @import("../metadata/types.zig");

const ChordNode = node_mod.ChordNode;
const Message = types.Message;
const MsgType = types.MsgType;
const Permission = meta_types.Permission;
const Discovery = discovery.Discovery;
const NodeState = discovery.NodeState;
const DhtEntry = discovery.DhtEntry;
const NodeId = discovery.NodeId;
const NodeAddr = discovery.NodeAddr;

fn cast(ctx: *anyopaque) *ChordNode {
    return @as(*ChordNode, @ptrCast(@alignCast(ctx)));
}

fn tickFn(ctx: *anyopaque) void {
    cast(ctx).tick() catch |err| {
        std.debug.print("[discovery] tick 错误: {}\n", .{err});
    };
}

fn deinitFn(ctx: *anyopaque) void {
    cast(ctx).deinit();
}

fn stateFn(ctx: *anyopaque) NodeState {
    const node = cast(ctx);
    return .{
        .own_id = node.own_id,
        .own_host = node.own_host,
        .own_port = node.own_port,
        .own_pk_hex = node.own_pk_hex,
        .successor = node.routing.successor,
        .predecessor = node.routing.predecessor,
        .store_count = node.store.count(),
    };
}

fn locateKeyFn(ctx: *anyopaque, key_id: NodeId) anyerror!NodeAddr {
    return cast(ctx).locateKey(key_id);
}

/// 复刻 p2p_bindings.host_dht_get：本地命中查权限（public_read/group 才可见），
/// 否则远程 RPC。返回切片由 alloc 拥有，调用方释放。
fn dhtGetFn(ctx: *anyopaque, alloc: std.mem.Allocator, key_id: NodeId, key: []const u8) anyerror!?DhtEntry {
    const node = cast(ctx);
    const target = node.routing.findSuccessor(key_id);
    const is_local = target.id == node.own_id or
        (std.mem.eql(u8, target.host, node.own_host) and target.port == node.own_port);

    if (is_local) {
        const entry = node.store.get(key) orelse return null;
        if (entry.permission != .public_read and entry.permission != .group) return null;
        return DhtEntry{
            .found = true,
            .key = try alloc.dupe(u8, entry.key),
            .value = try alloc.dupe(u8, entry.value),
            .owner = try alloc.dupe(u8, entry.owner),
            .permission = @intFromEnum(entry.permission),
            .version = entry.version,
        };
    }

    const resp = node.sendAndWait(
        Message{ .dht_get = .{ .key = key } },
        .dht_get_resp,
        target,
        5000,
    ) catch return null;

    const body = switch (resp) {
        .dht_get_resp => |b| b,
        else => return null,
    };
    if (!body.found) return null;
    return DhtEntry{
        .found = true,
        .key = try alloc.dupe(u8, body.key),
        .value = try alloc.dupe(u8, body.value),
        .owner = try alloc.dupe(u8, body.owner),
        .permission = body.permission,
        .version = body.version,
    };
}

/// 复刻 p2p_bindings.host_dht_put：本地命中写 store + 入复制队列，否则远程 RPC。
fn dhtPutFn(
    ctx: *anyopaque,
    key_id: NodeId,
    key: []const u8,
    value: []const u8,
    owner: []const u8,
    permission: u8,
) anyerror!bool {
    const node = cast(ctx);
    const target = node.routing.findSuccessor(key_id);
    const is_local = target.id == node.own_id or
        (std.mem.eql(u8, target.host, node.own_host) and target.port == node.own_port);

    if (is_local) {
        const perm = Permission.fromU8(permission);
        _ = node.store.put(key, value, owner, perm) catch return false;
        if (node.store.get(key)) |entry| {
            node.replication_mgr.enqueue(&entry) catch {};
        }
        return true;
    }

    const resp = node.sendAndWait(Message{ .dht_put = .{
        .key = key,
        .value = value,
        .owner = owner,
        .permission = permission,
        .version = 0,
        .timestamp = std.time.milliTimestamp(),
    } }, .dht_put_resp, target, 5000) catch return false;

    return switch (resp) {
        .dht_put_resp => |b| b.ok,
        else => false,
    };
}

fn startTcpListenerFn(ctx: *anyopaque, host: []const u8, port: u16) anyerror!void {
    try cast(ctx).startTcpListener(host, port);
}

fn setControlHandlerFn(ctx: *anyopaque, handler: ?discovery.ControlHandlerFn) void {
    // 签名与 node.ControlHandler 完全一致，直接赋值；编译器会校验同形。
    cast(ctx).control_handler = handler;
}

fn setControlTokenFn(ctx: *anyopaque, token: []const u8) void {
    cast(ctx).control_token = token;
}

pub const vtable: Discovery.VTable = .{
    .tick = tickFn,
    .deinit = deinitFn,
    .state = stateFn,
    .locateKey = locateKeyFn,
    .dhtGet = dhtGetFn,
    .dhtPut = dhtPutFn,
    .startTcpListener = startTcpListenerFn,
    .setControlHandler = setControlHandlerFn,
    .setControlToken = setControlTokenFn,
};

// 防止未使用告警：Message/MsgType 类型在上面已用，NodeId/NodeAddr 同理。
comptime {
    _ = MsgType;
}
