/// 插件内容寻址：字节码 ↔ SHA256 内容身份 ↔ DHT 分发/拉取。
///
/// 唯一归一化模块——控制通道 handler 等调用方只消费本模块，
/// 不各自实现哈希/编码/校验约定。
///
/// 约定（v2 迁移：DHT value 从 base64(bin) 改为 manifest 索引）：
/// - 内容身份：SHA256(字节码) 的 64 字符小写十六进制
/// - DHT 键：  wasm/v2/<hex>   （manifest，几百字节）
/// - DHT 值：  JSON manifest：{ "root": hex, "size": N, "peers": [peer_id,...] }
/// - bin 本体：通过 discovery.fetchStream() 点对点拉取（Rust sidecar 未就绪前回退旧 key）
/// - 本地缓存：wasm-cache/<hex>.wasm（权威副本）
/// - 兼容旧 key：wasm/v1/<hex> 仍可读（base64 value），用于过渡期回退
const std = @import("std");

const discovery = @import("../p2p/discovery.zig");
const meta_types = @import("../p2p/metadata/types.zig");
const Permission = meta_types.Permission;

pub const HASH_HEX_LEN: usize = 64;

/// 单次可发布的最大原始字节：base64 膨胀 + JSON 信封须在单个 UDP 数据报（~65.5KB）内
/// 仅用于 v1 回退路径；v2 manifest 模式无大小限制（bin 走 stream）
pub const max_plugin_bytes: usize = 512 * 1024 * 1024; // 512MB, 大 bin 任意大小

pub const cache_dir = "wasm-cache";

const b64_enc = std.base64.standard.Encoder;
const b64_dec = std.base64.standard.Decoder;

// ── Manifest（v2 DHT value 格式） ──────────────────

/// DHT value 的 JSON manifest。peers 列表最多 10 个 PeerID。
pub const Manifest = struct {
    root: [HASH_HEX_LEN]u8,
    size: u64,
    peers: [][]const u8,

    pub fn deinit(self: *Manifest, alloc: std.mem.Allocator) void {
        for (self.peers) |p| alloc.free(p);
        alloc.free(self.peers);
        self.* = undefined;
    }
};

/// 从 registry JSON 提取 "host.tier" 字段，用于 peer 优先级排序
fn extractTierScore(registry_json: []const u8) u8 {
    // 找 "tier":"<name>"
    const needle = "\"tier\":\"";
    const pos = std.mem.indexOf(u8, registry_json, needle) orelse return 1;
    const start = pos + needle.len;
    const end = std.mem.indexOfScalarPos(u8, registry_json, start, '"') orelse return 1;
    const tier = registry_json[start..end];
    if (std.mem.eql(u8, tier, "gpu")) return 4;
    if (std.mem.eql(u8, tier, "server")) return 3;
    if (std.mem.eql(u8, tier, "mid")) return 2;
    if (std.mem.eql(u8, tier, "edge-sbc")) return 1;
    return 1; // 未知 tier，默认最低但仍可用
}

/// 从 registry JSON 提取 "net.probe_ms" 字段（外网 TCP 探活延迟）
/// 返回 -1 = 无外网；否则返回 ms 值
fn extractProbeMs(registry_json: []const u8) i32 {
    const needle = "\"probe_ms\":";
    const pos = std.mem.indexOf(u8, registry_json, needle) orelse return -1;
    var i = pos + needle.len;
    if (i >= registry_json.len) return -1;
    var neg = false;
    if (registry_json[i] == '-') {
        neg = true;
        i += 1;
    }
    var val: i32 = 0;
    var seen = false;
    while (i < registry_json.len and registry_json[i] >= '0' and registry_json[i] <= '9') : (i += 1) {
        val = val * 10 + (registry_json[i] - '0');
        seen = true;
    }
    if (!seen) return -1;
    return if (neg) -val else val;
}

/// 对 peers 按 (tier + probe_ms) 综合评分排序
/// tier 高的优先；同 tier 时 probe_ms 低的（网络快）优先
/// 每个 peer 一次轻量 DHT get 拿 registry，失败则评分最低
fn rankPeersByTier(alloc: std.mem.Allocator, peers: [][]const u8) !void {
    if (peers.len <= 1) return;
    const disc = discovery.getDiscovery() orelse return;

    // 收集 (peer, tier_score, probe_ms) 三元组
    const ScoredPeer = struct {
        peer: []const u8,
        tier_score: u8, // 0-4
        probe_ms: i32, // -1 = 无外网
    };
    var scored = try alloc.alloc(ScoredPeer, peers.len);
    defer alloc.free(scored);

    for (peers, 0..) |peer, i| {
        scored[i] = .{ .peer = peer, .tier_score = 0, .probe_ms = -1 };
        // 构造 registry key: registry/<peer_id>/plugins
        var key_buf: [160]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "registry/{s}/plugins", .{peer}) catch continue;
        if (disc.dhtGet(alloc, key) catch null) |entry| {
            var e = entry;
            defer e.deinit(alloc);
            scored[i].tier_score = extractTierScore(e.value);
            scored[i].probe_ms = extractProbeMs(e.value);
        }
    }

    // 综合排序：先 tier 降序，同 tier 时 probe_ms 升序（小=快）
    // probe_ms=-1（无外网）排最后
    std.mem.sort(ScoredPeer, scored, {}, struct {
        fn lessThan(_: void, a: ScoredPeer, b: ScoredPeer) bool {
            if (a.tier_score != b.tier_score) return a.tier_score > b.tier_score;
            // 同 tier：无外网的排后面
            if (a.probe_ms < 0 and b.probe_ms < 0) return false;
            if (a.probe_ms < 0) return false;
            if (b.probe_ms < 0) return true;
            // 都有外网：延迟低的优先
            return a.probe_ms < b.probe_ms;
        }
    }.lessThan);

    // 把排序结果写回 peers
    for (scored, 0..) |sp, i| {
        peers[i] = sp.peer;
    }
}

/// manifest 中 peers 列表上限。
pub const max_peers_in_manifest: usize = 10;

fn manifestKey(alloc: std.mem.Allocator, hex: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "wasm/v2/{s}", .{hex});
}

/// 序列化 manifest 为 DHT value（JSON）。
fn serializeManifest(alloc: std.mem.Allocator, root: []const u8, size: u64, peers: []const []const u8) ![]u8 {
    var list = std.ArrayList(u8).init(alloc);
    defer list.deinit();
    const w = list.writer();
    try w.print("{{\"root\":\"{s}\",\"size\":{d},\"peers\":[", .{ root, size });
    for (peers, 0..) |p, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("\"{s}\"", .{p});
    }
    try w.writeAll("]}");
    return try list.toOwnedSlice();
}

/// 解析 manifest JSON。peers 上限 max_peers_in_manifest。
fn parseManifest(alloc: std.mem.Allocator, json: []const u8) !Manifest {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{ .ignore_unknown_fields = true }) catch return error.InvalidManifest;
    defer parsed.deinit();
    const root_v = parsed.value.object.get("root") orelse return error.InvalidManifest;
    const size_v = parsed.value.object.get("size") orelse return error.InvalidManifest;
    const peers_v = parsed.value.object.get("peers") orelse return error.InvalidManifest;
    const root_str = root_v.string;
    if (root_str.len != HASH_HEX_LEN) return error.InvalidManifest;
    var root: [HASH_HEX_LEN]u8 = undefined;
    @memcpy(&root, root_str);
    const size = size_v.integer;
    const peers_arr = peers_v.array.items;
    const n = @min(peers_arr.len, max_peers_in_manifest);
    const peers = try alloc.alloc([]const u8, n);
    errdefer alloc.free(peers);
    for (peers_arr[0..n], 0..) |p, i| {
        peers[i] = try alloc.dupe(u8, p.string);
    }
    return Manifest{ .root = root, .size = @intCast(size), .peers = peers };
}

// ── 哈希 ─────────────────────────────────────────

pub fn hashBytes(bytes: []const u8) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(bytes);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn hashHex(bytes: []const u8) [HASH_HEX_LEN]u8 {
    return std.fmt.bytesToHex(&hashBytes(bytes), .lower);
}

pub fn isValidHash(s: []const u8) bool {
    if (s.len != HASH_HEX_LEN) return false;
    for (s) |c| {
        switch (c) {
            '0'...'9', 'a'...'f', 'A'...'F' => {},
            else => return false,
        }
    }
    return true;
}

/// 接受大小写 hex，归一化为小写定长数组
pub fn normalizeHash(s: []const u8) ![HASH_HEX_LEN]u8 {
    if (!isValidHash(s)) return error.InvalidHash;
    var out: [HASH_HEX_LEN]u8 = undefined;
    for (s, 0..) |c, i| {
        out[i] = std.ascii.toLower(c);
    }
    return out;
}

// ── 内容键 ────────────────────────────────────────

pub fn contentKey(alloc: std.mem.Allocator, hex: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "wasm/v1/{s}", .{hex});
}

pub fn contentOwner(alloc: std.mem.Allocator, hex: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "sha256/{s}", .{hex});
}

// ── Base64 ────────────────────────────────────────

pub fn b64Encode(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, b64_enc.calcSize(bytes.len));
    _ = b64_enc.encode(out, bytes);
    return out;
}

pub fn b64Decode(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const decoded_len = b64_dec.calcSizeForSlice(trimmed) catch return error.InvalidBase64;
    const out = try alloc.alloc(u8, decoded_len);
    b64_dec.decode(out, trimmed) catch {
        alloc.free(out);
        return error.InvalidBase64;
    };
    return out;
}

// ── 本地磁盘缓存 ──────────────────────────────────

fn cachePath(alloc: std.mem.Allocator, hex: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}.wasm", .{ cache_dir, hex });
}

/// 读取本地缓存。返回 null 表示无缓存；若缓存内容与文件名哈希不符
/// （被篡改/截断）返回 error.CorruptCache，调用方应回退到 DHT 拉取。
pub fn readCache(alloc: std.mem.Allocator, hex: []const u8) !?[]u8 {
    const path = try cachePath(alloc, hex);
    defer alloc.free(path);
    const file = std.fs.cwd().openFile(path, .{}) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
    defer file.close();
    const bytes = try file.readToEndAlloc(alloc, max_plugin_bytes);

    // 缓存同样不可信：重算内容哈希比对
    const actual = hashHex(bytes);
    if (!std.mem.eql(u8, &actual, hex)) {
        alloc.free(bytes);
        return error.CorruptCache;
    }
    return bytes;
}

pub fn writeCache(hex: []const u8, bytes: []const u8) !void {
    std.fs.cwd().makePath(cache_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };
    const path = try cachePath(std.heap.page_allocator, hex);
    defer std.heap.page_allocator.free(path);

    var file = try std.fs.cwd().createFile(path, .{});
    defer file.close();
    try file.writeAll(bytes);
}

// ── DHT 发布 / 拉取 ───────────────────────────────

/// 发布字节码到内容键；返回内容 hash。
/// v2 流程：写本地缓存 → DHT put manifest（不再塞 bin 本体）。
pub fn publish(alloc: std.mem.Allocator, bytes: []const u8) ![HASH_HEX_LEN]u8 {
    if (bytes.len == 0) return error.EmptyPlugin;

    const hex = hashHex(bytes);

    // 1. 写本地权威缓存
    try writeCache(&hex, bytes);

    // 2. DHT put manifest（peers 初始包含自己）
    const disc = discovery.getDiscovery() orelse return error.NoDiscovery;
    const key = try manifestKey(alloc, &hex);
    defer alloc.free(key);
    const owner = try contentOwner(alloc, &hex);
    defer alloc.free(owner);

    // 拿自己的 peer_id，作为初始 peer 写进 manifest
    var initial_peers: [1][]const u8 = undefined;
    var my_peer: ?[]const u8 = null;
    if (disc.state(alloc)) |state| {
        my_peer = state.peer_id;
        initial_peers[0] = state.peer_id;
    } else |_| {}
    defer if (my_peer) |p| alloc.free(p);

    const manifest_value = try serializeManifest(alloc, &hex, bytes.len, &initial_peers);
    defer alloc.free(manifest_value);

    const ok = try disc.dhtPut(key, manifest_value, owner, @intFromEnum(Permission.public_read));
    if (!ok) return error.PublishRejected;

    // 3. 注册本节点为提供方（通知 sidecar 能响应 FetchChunk）
    const cache_path = try cachePath(alloc, &hex);
    defer alloc.free(cache_path);
    _ = disc.provide(alloc, &hex, cache_path) catch {};

    return hex;
}

/// 从 DHT 拉取并验证；hash 不匹配即拒绝（防止持有节点以假内容应答）。
/// v2 流程：读缓存 → DHT get manifest → stream 拉（manifest peers → seeds 补充）→ 回退 v1。
pub fn fetch(alloc: std.mem.Allocator, hex: []const u8) ![]u8 {
    if (!isValidHash(hex)) return error.InvalidHash;

    // 1. 本地缓存优先
    if (try readCache(alloc, hex)) |bytes| return bytes;

    const disc = discovery.getDiscovery() orelse return error.NoDiscovery;

    // 2. v2 manifest 路径
    const key_v2 = try manifestKey(alloc, hex);
    defer alloc.free(key_v2);
    if (try disc.dhtGet(alloc, key_v2)) |entry| {
        var e = entry;
        defer e.deinit(alloc);
        var manifest = parseManifest(alloc, e.value) catch null;
        if (manifest) |*m| {
            defer m.deinit(alloc);

            // 3a. 按 host.tier 优先级排序 peers（tier 高的优先 fetch）
            rankPeersByTier(alloc, m.peers) catch {};

            // 3b. 遍历排序后的 peers
            for (m.peers) |peer| {
                if (disc.fetchStream(alloc, hex, peer)) |bytes| {
                    errdefer alloc.free(bytes);
                    const got = hashHex(bytes);
                    if (std.mem.eql(u8, &got, hex)) {
                        try writeCache(hex, bytes);
                        cleanupPartial(hex);
                        addSelfToPeers(alloc, hex);
                        return bytes;
                    }
                    alloc.free(bytes);
                } else |_| {
                    // stream 失败，把这个 peer 从 manifest 移除（懒惰清理）
                    removeDeadPeer(alloc, hex, peer);
                }
            }

            // 3b. manifest peers 全失败 → 从 seeds 列表补充 peer 候选
            const seeds_mod = @import("../p2p/seeds.zig");
            if (seeds_mod.getSeeds(alloc)) |seeds| {
                defer {
                    for (seeds) |s| {
                        var seed_entry = s;
                        seed_entry.deinit(alloc);
                    }
                    alloc.free(seeds);
                }
                for (seeds) |seed| {
                    // 跳过已经试过的 peer（manifest 里已有的）
                    var already_tried = false;
                    for (m.peers) |p| {
                        if (std.mem.eql(u8, p, seed.peer_id)) {
                            already_tried = true;
                            break;
                        }
                    }
                    if (already_tried) continue;

                    if (disc.fetchStream(alloc, hex, seed.peer_id)) |bytes| {
                        errdefer alloc.free(bytes);
                        const got = hashHex(bytes);
                        if (std.mem.eql(u8, &got, hex)) {
                            try writeCache(hex, bytes);
                            cleanupPartial(hex);
                            addSelfToPeers(alloc, hex);
                            return bytes;
                        }
                        alloc.free(bytes);
                    } else |_| {
                        // seed peer 也失败，试下一个
                    }
                }
            } else |_| {
                // getSeeds 失败，忽略
            }
        }
    }

    // 4. 回退 v1：旧 DHT value（base64），兼容未升级节点
    const key_v1 = try contentKey(alloc, hex);
    defer alloc.free(key_v1);
    var entry = (try disc.dhtGet(alloc, key_v1)) orelse return error.NotFound;
    defer entry.deinit(alloc);

    const bytes = try b64Decode(alloc, entry.value);
    errdefer alloc.free(bytes);

    const got = hashHex(bytes);
    if (!std.mem.eql(u8, &got, hex)) return error.HashMismatch;

    // v1 回退拉到的也写缓存，下次走 v2
    try writeCache(hex, bytes);
    cleanupPartial(hex);
    addSelfToPeers(alloc, hex);
    return bytes;
}

/// 下载完成后清理 .partial 目录（断点续传的临时 chunk 文件）。
/// 静默失败：目录不存在或删除失败都忽略，不影响主流程。
fn cleanupPartial(hex: []const u8) void {
    var buf: [256]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "wasm-cache/{s}.partial", .{hex}) catch return;
    std.fs.cwd().deleteTree(path) catch {};
}

/// 长期未完成的下载 partial 目录 LRU 清理。
/// 扫 wasm-cache/ 下所有 *.partial 目录，按最后修改时间排序，
/// 超过 threshold_s 没动静的删掉。
/// 在主循环里定期调用（比如每小时）。
pub fn cleanupStalePartials(threshold_s: u64) void {
    var cache_handle = std.fs.cwd().openDir(cache_dir, .{ .iterate = true }) catch return;
    defer cache_handle.close();

    const now: u64 = @intCast(std.time.timestamp());

    var it = cache_handle.iterate();
    while (it.next() catch null) |entry| {
        // 只处理目录，且名字以 .partial 结尾
        if (entry.kind != .directory) continue;
        if (!std.mem.endsWith(u8, entry.name, ".partial")) continue;

        const stat = cache_handle.statFile(entry.name) catch continue;
        const mtime: u64 = @intCast(stat.mtime);
        if (now - mtime > threshold_s) {
            var path_buf: [300]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ cache_dir, entry.name }) catch continue;
            std.fs.cwd().deleteTree(path) catch {};
        }
    }
}

/// fetch 成功后，把自己加进 manifest 的 peers 列表（种子积累）。
/// 静默失败：任何错误都忽略，不阻塞主流程。
///
/// 流程：
/// 1. 拿自己的 PeerID（disc.state）
/// 2. DHT get manifest
/// 3. 去重（自己已在列表就跳过）
/// 4. 超过 max_peers_in_manifest 就跳过（不替换，避免冲突）
/// 5. DHT put 回去
pub fn addSelfToPeers(alloc: std.mem.Allocator, hex: []const u8) void {
    const disc = discovery.getDiscovery() orelse return;

    // 1. 拿自己的 PeerID
    const state = disc.state(alloc) catch return;
    defer alloc.free(state.peer_id);
    const my_peer = state.peer_id;

    // 2. DHT get manifest
    const key = manifestKey(alloc, hex) catch return;
    defer alloc.free(key);
    var entry = (disc.dhtGet(alloc, key) catch null) orelse return;
    defer entry.deinit(alloc);

    // 3. 解析 manifest
    var manifest = parseManifest(alloc, entry.value) catch return;
    defer manifest.deinit(alloc);

    // 4. 去重
    for (manifest.peers) |p| {
        if (std.mem.eql(u8, p, my_peer)) return; // 已在列表，跳过
    }

    // 5. 超过上限就跳过
    if (manifest.peers.len >= max_peers_in_manifest) return;

    // 6. 加自己进 peers
    var new_peers = std.ArrayList([]const u8).init(alloc);
    defer new_peers.deinit();
    for (manifest.peers) |p| new_peers.append(p) catch return;
    new_peers.append(my_peer) catch return;

    // 7. 序列化并 put 回去
    const value = serializeManifest(alloc, &manifest.root, manifest.size, new_peers.items) catch return;
    defer alloc.free(value);
    const ok = disc.dhtPut(key, value, my_peer, @intFromEnum(@import("../p2p/metadata/types.zig").Permission.public_read)) catch return;
    if (!ok) return;
}

/// fetch 时某个 peer 拉取失败，把它从 manifest peers 列表移除（懒惰清理）。
/// 静默失败：任何错误都忽略。
///
/// 流程：
/// 1. DHT get manifest
/// 2. 过滤掉 dead_peer
/// 3. 如果 peers 数量没变（dead_peer 不在列表），直接返回
/// 4. DHT put 回更新后的 manifest
pub fn removeDeadPeer(alloc: std.mem.Allocator, hex: []const u8, dead_peer: []const u8) void {
    const disc = discovery.getDiscovery() orelse return;

    // 1. DHT get manifest
    const key = manifestKey(alloc, hex) catch return;
    defer alloc.free(key);
    var entry = (disc.dhtGet(alloc, key) catch null) orelse return;
    defer entry.deinit(alloc);

    // 2. 解析 manifest
    var manifest = parseManifest(alloc, entry.value) catch return;
    defer manifest.deinit(alloc);

    // 3. 过滤掉 dead_peer
    var new_peers = std.ArrayList([]const u8).init(alloc);
    defer new_peers.deinit();
    var changed = false;
    for (manifest.peers) |p| {
        if (std.mem.eql(u8, p, dead_peer)) {
            changed = true; // 找到了死 peer，跳过它
            continue;
        }
        new_peers.append(p) catch return;
    }

    // 4. 没找到死 peer，不用 put
    if (!changed) return;

    // 4b. 过滤后 peers 为空时不要回写——会把 publisher 的 manifest 覆盖成空列表，
    //     造成节点本地阴影记录，之后所有 dhtGet 都读到空 peers，永远无法再 fetch。
    if (new_peers.items.len == 0) return;

    // 5. put 回更新后的 manifest
    const value = serializeManifest(alloc, &manifest.root, manifest.size, new_peers.items) catch return;
    defer alloc.free(value);
    const ok = disc.dhtPut(key, value, dead_peer, @intFromEnum(@import("../p2p/metadata/types.zig").Permission.public_read)) catch return;
    if (!ok) return;
}

test "hash hex roundtrip stable" {
    const hex = hashHex("hello");
    try std.testing.expect(isValidHash(&hex));
    // sha256("hello") 已知值
    try std.testing.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", &hex);
}

test "normalize hash upper to lower" {
    const out = try normalizeHash("2CF24DBA5FB0A30E26E83B2AC5B9E29E1B161E5C1FA7425E73043362938B9824");
    try std.testing.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", &out);
}

test "b64 encode decode" {
    const alloc = std.testing.allocator;
    const data = "plugin bytes \x00\x01\x02\xff";
    const enc = try b64Encode(alloc, data);
    defer alloc.free(enc);
    const dec = try b64Decode(alloc, enc);
    defer alloc.free(dec);
    try std.testing.expectEqualStrings(data, dec);
}

test "extractTierScore parses each tier" {
    // 各 tier 正常解析
    try std.testing.expectEqual(@as(u8, 4), extractTierScore("\"tier\":\"gpu\""));
    try std.testing.expectEqual(@as(u8, 3), extractTierScore("\"tier\":\"server\""));
    try std.testing.expectEqual(@as(u8, 2), extractTierScore("\"tier\":\"mid\""));
    try std.testing.expectEqual(@as(u8, 1), extractTierScore("\"tier\":\"edge-sbc\""));
    // 嵌在完整 registry JSON 里
    const reg = "{\"peer_id\":\"abc\",\"plugins\":[],\"host\":{\"compute\":{\"tier\":\"mid\"}}}";
    try std.testing.expectEqual(@as(u8, 2), extractTierScore(reg));
    // 缺失 tier 字段 → 默认 1
    try std.testing.expectEqual(@as(u8, 1), extractTierScore("{\"peer_id\":\"abc\"}"));
    // 未知 tier → 默认 1
    try std.testing.expectEqual(@as(u8, 1), extractTierScore("\"tier\":\"mainframe\""));
}

test "extractProbeMs parses latency" {
    // 正常延迟值
    try std.testing.expectEqual(@as(i32, 264), extractProbeMs("\"probe_ms\":264"));
    // 无外网（-1）
    try std.testing.expectEqual(@as(i32, -1), extractProbeMs("\"probe_ms\":-1"));
    // 嵌在完整 net 字段里
    const reg = "{\"net\":{\"rx_mb\":100,\"tx_mb\":50,\"probe_ms\":85}}";
    try std.testing.expectEqual(@as(i32, 85), extractProbeMs(reg));
    // 缺失字段 → -1
    try std.testing.expectEqual(@as(i32, -1), extractProbeMs("{\"rx_mb\":100}"));
}
