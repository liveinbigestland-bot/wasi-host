/// libp2p sidecar 网络配置。地址均使用 multiaddr；bootstrap/relay 地址必须包含 /p2p/<PeerId>。
const std = @import("std");

pub const RelayConfig = struct {
    client: bool = false,
    server: bool = false,
    addresses: []const []const u8 = &.{},
    max_reservations: u32 = 128,
    max_circuits_per_peer: u32 = 8,
    max_circuit_duration_s: u64 = 3600,
    max_circuit_bytes: u64 = 64 * 1024 * 1024,
};

pub const P2PConfig = struct {
    enabled: bool = false,
    listen_addrs: []const []const u8 = &.{},
    external_addrs: []const []const u8 = &.{},
    bootstrap: []const []const u8 = &.{},
    key_file: []const u8 = "p2p_key.bin",
    data_dir: []const u8 = "p2p_data",
    run_duration_s: u64 = 15,
    control_host: []const u8 = "127.0.0.1",
    control_port: u16 = 20810,
    /// 空值表示 wasi-host 同目录下的 wasi-host-p2pd。
    sidecar_path: []const u8 = "",
    request_timeout_ms: u64 = 10_000,
    max_frame_bytes: u32 = 1024 * 1024,
    max_record_bytes: u32 = 1024 * 1024,
    relay: RelayConfig = .{},
    /// 是否作为 voluntary seed 节点（自动注册到 DHT wasi-host/seeds KV）。
    /// true 的节点定期 republish 自己的 PeerID；普通节点只 get 不写。
    voluntary_seeding: bool = false,
    /// seed republish 间隔（秒），默认 1 小时。
    republish_interval_s: u64 = 3600,
    /// partial 目录 LRU 清理阈值（秒），默认 24 小时。
    lru_threshold_s: u64 = 86400,
};

pub fn validate(cfg: P2PConfig) !void {
    if (!cfg.enabled) return;
    if (cfg.listen_addrs.len == 0) return error.MissingListenAddress;
    if (cfg.request_timeout_ms == 0) return error.InvalidRequestTimeout;
    if (cfg.max_frame_bytes == 0 or cfg.max_frame_bytes > 16 * 1024 * 1024) return error.InvalidFrameLimit;
    if (cfg.max_record_bytes == 0 or cfg.max_record_bytes > cfg.max_frame_bytes) return error.InvalidRecordLimit;
    if (!std.mem.eql(u8, cfg.control_host, "127.0.0.1") and !std.mem.eql(u8, cfg.control_host, "::1")) {
        return error.ControlMustBeLoopback;
    }
    for (cfg.bootstrap) |addr| try validatePeerAddress(addr);
    for (cfg.relay.addresses) |addr| try validatePeerAddress(addr);
    for (cfg.external_addrs) |addr| {
        if (std.mem.indexOf(u8, addr, "/ip4/127.") != null or
            std.mem.indexOf(u8, addr, "/ip4/10.") != null or
            std.mem.indexOf(u8, addr, "/ip4/192.168.") != null or
            std.mem.indexOf(u8, addr, "/ip6/::1") != null)
            return error.NonPublicExternalAddress;
    }
}

fn validatePeerAddress(addr: []const u8) !void {
    if (std.mem.lastIndexOf(u8, addr, "/p2p/") == null) return error.MissingPeerId;
}

test "config validates peer addresses and loopback control" {
    const cfg = P2PConfig{
        .enabled = true,
        .listen_addrs = &.{"/ip4/0.0.0.0/tcp/20808"},
        .bootstrap = &.{"/dns4/example.com/tcp/20808/p2p/12D3KooWTest"},
    };
    try validate(cfg);

    var invalid = cfg;
    invalid.bootstrap = &.{"/dns4/example.com/tcp/20808"};
    try std.testing.expectError(error.MissingPeerId, validate(invalid));
    invalid = cfg;
    invalid.control_host = "0.0.0.0";
    try std.testing.expectError(error.ControlMustBeLoopback, validate(invalid));
}

test "private and loopback addresses cannot be external" {
    const cfg = P2PConfig{
        .enabled = true,
        .listen_addrs = &.{"/ip4/0.0.0.0/tcp/20808"},
        .external_addrs = &.{"/ip4/192.168.2.10/tcp/20808"},
    };
    try std.testing.expectError(error.NonPublicExternalAddress, validate(cfg));
}
