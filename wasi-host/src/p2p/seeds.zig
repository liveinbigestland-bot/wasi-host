//! 动态 seed 列表管理（DHT KV）。
//!
//! 设计：
//! - DHT key:  "wasi-host/seeds"
//! - DHT value: JSON { "seeds": [ { "peer_id": "...", "last_heartbeat": 1700000000 } ] }
//! - 节点启动时 get 一次（拿到全网 seed PeerID 列表）
//! - voluntary_seeding=true 的节点定期 republish 自己（心跳）
//! - 超过 24h 无心跳的条目自动清理
//!
//! 普通节点只 get 不写；seed 节点 get-modify-put 注册自己。
const std = @import("std");

const discovery = @import("discovery.zig");
const meta_types = @import("metadata/types.zig");
const Permission = meta_types.Permission;

/// DHT key for seed 列表。
pub const SEEDS_KEY: []const u8 = "wasi-host/seeds";

/// 心跳过期时间（24h）。
pub const heartbeat_expire_s: u64 = 86400;

/// seeds 列表上限（超出 LRU 替换最旧）。
pub const max_seeds: usize = 10;

/// 单个 seed 条目。
pub const SeedEntry = struct {
    peer_id: []const u8,
    last_heartbeat: u64,

    pub fn deinit(self: *SeedEntry, alloc: std.mem.Allocator) void {
        alloc.free(self.peer_id);
        self.* = undefined;
    }
};

/// 从 DHT get 当前 seed 列表。
/// 返回的列表由调用方负责释放（每个 peer_id + 整个数组）。
pub fn getSeeds(alloc: std.mem.Allocator) ![]SeedEntry {
    const disc = discovery.getDiscovery() orelse return error.NoDiscovery;
    const entry = (try disc.dhtGet(alloc, SEEDS_KEY)) orelse return &.{};
    var e = entry;
    defer e.deinit(alloc);

    return parseSeedsJson(alloc, e.value);
}

/// 注册自己为 seed（get-modify-put）。
/// - 先 get 现有列表
/// - 把自己加进去（去重）
/// - 清理超过 24h 无心跳的条目
/// - 上限 max_seeds，超出 LRU 替换最旧
/// - put 回去
pub fn registerSelf(alloc: std.mem.Allocator, my_peer_id: []const u8) !void {
    const disc = discovery.getDiscovery() orelse return error.NoDiscovery;
    const now: u64 = @intCast(std.time.timestamp());

    // 1. get 现有列表
    const seeds = getSeeds(alloc) catch &.{};
    defer {
        for (seeds) |s| {
            var entry = s;
            entry.deinit(alloc);
        }
        alloc.free(seeds);
    }

    // 2. 构造新列表：清理过期 + 去重 + 加自己
    var new_list = std.ArrayList(SeedEntry).init(alloc);
    defer new_list.deinit();

    var already_exists = false;
    for (seeds) |s| {
        // 跳过过期条目
        if (now - s.last_heartbeat > heartbeat_expire_s) continue;
        // 去重
        if (std.mem.eql(u8, s.peer_id, my_peer_id)) {
            already_exists = true;
            // 更新心跳
            try new_list.append(.{
                .peer_id = try alloc.dupe(u8, s.peer_id),
                .last_heartbeat = now,
            });
        } else {
            try new_list.append(.{
                .peer_id = try alloc.dupe(u8, s.peer_id),
                .last_heartbeat = s.last_heartbeat,
            });
        }
    }

    // 3. 加自己（如果不存在）
    if (!already_exists) {
        try new_list.append(.{
            .peer_id = try alloc.dupe(u8, my_peer_id),
            .last_heartbeat = now,
        });
    }

    // 4. 上限控制：LRU 替换最旧（按 last_heartbeat 排序，保留最新的 max_seeds 个）
    if (new_list.items.len > max_seeds) {
        // 按 last_heartbeat 降序排序（最新在前）
        std.mem.sort(SeedEntry, new_list.items, {}, struct {
            fn lessThan(_: void, a: SeedEntry, b: SeedEntry) bool {
                return a.last_heartbeat > b.last_heartbeat;
            }
        }.lessThan);
        // 删掉超出的部分（最旧的）
        while (new_list.items.len > max_seeds) {
            const removed = new_list.pop().?;
            alloc.free(removed.peer_id);
        }
    }

    // 5. 序列化并 put
    const value = try serializeSeedsJson(alloc, new_list.items);
    defer alloc.free(value);

    const ok = try disc.dhtPut(SEEDS_KEY, value, my_peer_id, @intFromEnum(Permission.public_read));
    if (!ok) return error.RegisterFailed;
}

/// 解析 seeds JSON。
fn parseSeedsJson(alloc: std.mem.Allocator, json: []const u8) ![]SeedEntry {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{ .ignore_unknown_fields = true }) catch return &.{};
    defer parsed.deinit();

    const seeds_v = parsed.value.object.get("seeds") orelse return &.{};
    const arr = seeds_v.array.items;

    const seeds = try alloc.alloc(SeedEntry, arr.len);
    errdefer alloc.free(seeds);

    for (arr, 0..) |item, i| {
        const peer_id = item.object.get("peer_id") orelse return error.InvalidSeedsJson;
        const heartbeat = item.object.get("last_heartbeat") orelse return error.InvalidSeedsJson;
        seeds[i] = .{
            .peer_id = try alloc.dupe(u8, peer_id.string),
            .last_heartbeat = @intCast(heartbeat.integer),
        };
    }
    return seeds;
}

/// 序列化 seeds 为 JSON。
fn serializeSeedsJson(alloc: std.mem.Allocator, seeds: []const SeedEntry) ![]u8 {
    var list = std.ArrayList(u8).init(alloc);
    defer list.deinit();
    const w = list.writer();
    try w.writeAll("{\"seeds\":[");
    for (seeds, 0..) |s, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("{{\"peer_id\":\"{s}\",\"last_heartbeat\":{d}}}", .{ s.peer_id, s.last_heartbeat });
    }
    try w.writeAll("]}");
    return try list.toOwnedSlice();
}

test "seeds JSON roundtrip" {
    const alloc = std.testing.allocator;
    const seeds = [_]SeedEntry{
        .{ .peer_id = try alloc.dupe(u8, "12D3KooWA"), .last_heartbeat = 1000 },
        .{ .peer_id = try alloc.dupe(u8, "12D3KooWB"), .last_heartbeat = 2000 },
    };
    defer {
        for (seeds) |s| alloc.free(s.peer_id);
    }

    const json = try serializeSeedsJson(alloc, &seeds);
    defer alloc.free(json);

    const parsed = try parseSeedsJson(alloc, json);
    defer {
        for (parsed) |s| alloc.free(s.peer_id);
        alloc.free(parsed);
    }

    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualStrings("12D3KooWA", parsed[0].peer_id);
    try std.testing.expectEqual(@as(u64, 1000), parsed[0].last_heartbeat);
}

test "parse invalid JSON returns empty" {
    const alloc = std.testing.allocator;
    const parsed = try parseSeedsJson(alloc, "not json");
    try std.testing.expectEqual(@as(usize, 0), parsed.len);
}
