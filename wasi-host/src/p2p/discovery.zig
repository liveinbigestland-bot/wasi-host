/// libp2p sidecar 数据面抽象。
///
/// DhtEntry 与 NodeState 中的所有切片均由调用方提供的 allocator 拥有。
/// NotFound 仅表示一次成功查询没有可见记录；进程、协议与超时故障均作为错误返回。
const std = @import("std");

pub const ControlHandlerFn = *const fn (
    action: []const u8,
    params: std.json.Value,
    arena: std.mem.Allocator,
) ?[]u8;

pub const NodeState = struct {
    management_id: []u8,
    peer_id: []u8,
    public_key_hex: []u8,
    listen_addrs: [][]u8,
    external_addrs: [][]u8,
    connected_peers: u32,
    routing_peers: u32,
    store_count: usize,
    autonat_status: []u8,
    relay_enabled: bool,
    epoch: u64,

    pub fn deinit(self: *NodeState, alloc: std.mem.Allocator) void {
        alloc.free(self.management_id);
        alloc.free(self.peer_id);
        alloc.free(self.public_key_hex);
        freeStrings(alloc, self.listen_addrs);
        freeStrings(alloc, self.external_addrs);
        alloc.free(self.autonat_status);
        self.* = undefined;
    }

    fn freeStrings(alloc: std.mem.Allocator, values: [][]u8) void {
        for (values) |value| alloc.free(value);
        alloc.free(values);
    }
};

/// DHT 单条记录。key/value/owner 由调用方 allocator 拥有。
pub const DhtEntry = struct {
    found: bool,
    key: []u8,
    value: []u8,
    owner: []u8,
    permission: u8,
    version: u64,

    pub fn deinit(self: *DhtEntry, alloc: std.mem.Allocator) void {
        alloc.free(self.key);
        alloc.free(self.value);
        alloc.free(self.owner);
        self.* = undefined;
    }
};

pub const Discovery = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        deinit: *const fn (ctx: *anyopaque) void,
        state: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!NodeState,
        dhtGet: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, key: []const u8) anyerror!?DhtEntry,
        dhtPut: *const fn (
            ctx: *anyopaque,
            key: []const u8,
            value: []const u8,
            owner: []const u8,
            permission: u8,
        ) anyerror!bool,
        diagnoseRaw: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator) anyerror![]u8,
        /// 注册本节点能提供 hash 对应的字节码文件（供 stream fetch 拉取）。
        /// Rust sidecar 未实现前返回 error.Unsupported。
        provide: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, hash_hex: []const u8, cache_path: []const u8) anyerror!bool,
        /// 通过 libp2p stream 从指定 peer 拉取 hash 对应的字节码。
        /// Rust sidecar 未实现前返回 error.Unsupported。
        fetchStream: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, hash_hex: []const u8, peer_id: []const u8) anyerror![]u8,
    };

    pub fn deinit(self: *Discovery) void {
        self.vtable.deinit(self.ctx);
    }

    pub fn state(self: *Discovery, alloc: std.mem.Allocator) !NodeState {
        return self.vtable.state(self.ctx, alloc);
    }

    pub fn dhtGet(self: *Discovery, alloc: std.mem.Allocator, key: []const u8) !?DhtEntry {
        return self.vtable.dhtGet(self.ctx, alloc, key);
    }

    pub fn dhtPut(self: *Discovery, key: []const u8, value: []const u8, owner: []const u8, permission: u8) !bool {
        return self.vtable.dhtPut(self.ctx, key, value, owner, permission);
    }

    pub fn diagnose(self: *Discovery, alloc: std.mem.Allocator) ![]u8 {
        return self.vtable.diagnoseRaw(self.ctx, alloc);
    }

    pub fn provide(self: *Discovery, alloc: std.mem.Allocator, hash_hex: []const u8, cache_path: []const u8) !bool {
        return self.vtable.provide(self.ctx, alloc, hash_hex, cache_path);
    }

    pub fn fetchStream(self: *Discovery, alloc: std.mem.Allocator, hash_hex: []const u8, peer_id: []const u8) ![]u8 {
        return self.vtable.fetchStream(self.ctx, alloc, hash_hex, peer_id);
    }
};

var g_discovery: ?*Discovery = null;

pub fn setDiscovery(d: ?*Discovery) void {
    g_discovery = d;
}

pub fn getDiscovery() ?*Discovery {
    return g_discovery;
}

test "Discovery vtable dispatch and snapshot ownership" {
    const Fake = struct {
        calls: u32 = 0,
        last_key: []const u8 = "",
    };
    var fake = Fake{};
    const vt = Discovery.VTable{
        .deinit = struct {
            fn f(_: *anyopaque) void {}
        }.f,
        .state = struct {
            fn f(_: *anyopaque, alloc: std.mem.Allocator) anyerror!NodeState {
                const lists = try alloc.alloc([]u8, 1);
                lists[0] = try alloc.dupe(u8, "/ip4/127.0.0.1/tcp/1");
                return .{
                    .management_id = try alloc.dupe(u8, "0123456789012345678901234567890123456789"),
                    .peer_id = try alloc.dupe(u8, "12D3KooWTest"),
                    .public_key_hex = try alloc.dupe(u8, "abcd"),
                    .listen_addrs = lists,
                    .external_addrs = try alloc.alloc([]u8, 0),
                    .connected_peers = 1,
                    .routing_peers = 1,
                    .store_count = 2,
                    .autonat_status = try alloc.dupe(u8, "private"),
                    .relay_enabled = false,
                    .epoch = 3,
                };
            }
        }.f,
        .dhtGet = struct {
            fn f(ctx: *anyopaque, alloc: std.mem.Allocator, key: []const u8) anyerror!?DhtEntry {
                const fctx: *Fake = @ptrCast(@alignCast(ctx));
                fctx.last_key = key;
                fctx.calls += 1;
                return DhtEntry{
                    .found = true,
                    .key = try alloc.dupe(u8, key),
                    .value = try alloc.dupe(u8, "v"),
                    .owner = try alloc.dupe(u8, "o"),
                    .permission = 2,
                    .version = 1,
                };
            }
        }.f,
        .dhtPut = struct {
            fn f(ctx: *anyopaque, _: []const u8, _: []const u8, _: []const u8, _: u8) anyerror!bool {
                @as(*Fake, @ptrCast(@alignCast(ctx))).calls += 1;
                return true;
            }
        }.f,
        .diagnoseRaw = struct {
            fn f(_: *anyopaque, alloc: std.mem.Allocator) anyerror![]u8 {
                return try alloc.dupe(u8, "{\"ok\":true}");
            }
        }.f,
        .provide = struct {
            fn f(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!bool {
                return error.Unsupported;
            }
        }.f,
        .fetchStream = struct {
            fn f(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) anyerror![]u8 {
                return error.Unsupported;
            }
        }.f,
    };

    var d = Discovery{ .ctx = @ptrCast(&fake), .vtable = &vt };
    const alloc = std.testing.allocator;
    var entry = (try d.dhtGet(alloc, "k")).?;
    defer entry.deinit(alloc);
    try std.testing.expectEqualStrings("v", entry.value);
    try std.testing.expect(try d.dhtPut("k", "v", "o", 2));

    var snapshot = try d.state(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 3), snapshot.epoch);
    try std.testing.expectEqual(@as(u32, 2), fake.calls);
    try std.testing.expectEqualStrings("k", fake.last_key);
}
