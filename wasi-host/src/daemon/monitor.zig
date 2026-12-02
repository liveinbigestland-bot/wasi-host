/// 通过 wasi-host 独立 UDP 控制面查询 libp2p sidecar 状态并判定健康。
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const config_mod = @import("config.zig");

pub const NodeStatus = struct {
    management_id: []const u8 = "",
    peer_id: []const u8 = "",
    public_key: []const u8 = "",
    listen_addrs: []const []const u8 = &.{},
    external_addrs: []const []const u8 = &.{},
    connected_peers: u32 = 0,
    routing_peers: u32 = 0,
    store_count: usize = 0,
    autonat_status: []const u8 = "",
    relay_peer_id: ?[]const u8 = null,
    relay_reservation: bool = false,
    sidecar_epoch: u64 = 0,
    sidecar_ready: bool = false,
    alive: bool = false,

    pub fn deinit(self: *NodeStatus, alloc: std.mem.Allocator) void {
        if (self.management_id.len > 0) alloc.free(self.management_id);
        if (self.peer_id.len > 0) alloc.free(self.peer_id);
        if (self.public_key.len > 0) alloc.free(self.public_key);
        freeStringList(alloc, self.listen_addrs);
        freeStringList(alloc, self.external_addrs);
        if (self.autonat_status.len > 0) alloc.free(self.autonat_status);
        if (self.relay_peer_id) |peer_id| {
            if (peer_id.len > 0) alloc.free(peer_id);
        }
        self.* = NodeStatus{};
    }

    fn freeStringList(alloc: std.mem.Allocator, values: []const []const u8) void {
        if (values.len == 0) return;
        for (values) |value| alloc.free(value);
        alloc.free(values);
    }
};

pub const HealthStatus = enum(u8) {
    ready = 0,
    not_ready = 1,
    sidecar_unavailable = 2,
    no_routing_peers = 3,
    relay_unavailable = 4,
    invalid_response = 5,
    unknown = 6,
};

const Envelope = struct {
    ok: bool,
};

const NodeStatusResp = struct {
    ok: bool,
    node_id: []const u8,
    peer_id: []const u8,
    public_key: []const u8,
    listen_addrs: []const []const u8,
    external_addrs: []const []const u8,
    connected_peers: u32,
    routing_peers: u32,
    store_count: usize,
    autonat_status: []const u8,
    relay_peer_id: ?[]const u8 = null,
    relay_reservation: bool,
    sidecar_epoch: u64,
    sidecar_ready: bool,
};

pub const Monitor = struct {
    alloc: std.mem.Allocator,
    config: config_mod.DaemonConfig,
    node_status: NodeStatus,
    health: HealthStatus = .unknown,
    consecutive_failures: u32 = 0,
    control_host_buf: [64]u8 = undefined,
    control_host: []const u8 = "127.0.0.1",
    control_port: u16 = 20810,
    bootstrap_required: bool = false,
    relay_required: bool = false,

    pub fn init(alloc: std.mem.Allocator, cfg: config_mod.DaemonConfig) !Monitor {
        return Monitor{
            .alloc = alloc,
            .config = cfg,
            .node_status = NodeStatus{},
        };
    }

    pub fn deinit(self: *Monitor) void {
        self.node_status.deinit(self.alloc);
    }

    /// 配置来自共享 config JSON 的 p2p 段；host 会复制到监控器自身存储。
    pub fn configureControl(
        self: *Monitor,
        host: []const u8,
        port: u16,
        bootstrap_required: bool,
        relay_required: bool,
    ) !void {
        if (host.len == 0 or host.len > self.control_host_buf.len) return error.InvalidAddress;
        _ = try std.net.Address.parseIp(host, port);
        @memcpy(self.control_host_buf[0..host.len], host);
        self.control_host = self.control_host_buf[0..host.len];
        self.control_port = port;
        self.bootstrap_required = bootstrap_required;
        self.relay_required = relay_required;
    }

    /// 执行一次控制面健康检查。参数为 p2p.control_port，不是 P2P 监听端口。
    pub fn check(self: *Monitor, control_port: u16) !void {
        if (control_port != 0) self.control_port = control_port;
        self.queryNodeStatus() catch |err| {
            self.node_status.alive = false;
            self.health = if (err == error.InvalidResponse) .invalid_response else .sidecar_unavailable;
            self.recordFailure();
            std.debug.print("[monitor] node_status 查询失败: {}\n", .{err});
            return;
        };

        self.health = self.evaluateHealth();
        if (self.health == .ready) {
            self.consecutive_failures = 0;
        } else {
            self.recordFailure();
        }
    }

    fn recordFailure(self: *Monitor) void {
        self.consecutive_failures +|= 1;
    }

    pub fn evaluateHealth(self: *const Monitor) HealthStatus {
        const node = &self.node_status;
        if (!node.alive) return .sidecar_unavailable;
        if (!node.sidecar_ready or node.listen_addrs.len == 0) return .not_ready;
        if (self.bootstrap_required and node.routing_peers == 0) return .no_routing_peers;
        if (self.relay_required and !node.relay_reservation) return .relay_unavailable;
        return .ready;
    }

    fn queryNodeStatus(self: *Monitor) !void {
        const request = try std.json.stringifyAlloc(self.alloc, .{
            .control = .{ .node_status = .{} },
            .token = self.config.control_token,
        }, .{});
        defer self.alloc.free(request);

        var response_buf: [65536]u8 = undefined;
        const n = try controlRoundtrip(
            self.control_host,
            self.control_port,
            request,
            &response_buf,
            self.config.ping_timeout_ms,
        );
        try self.applyNodeStatusJson(response_buf[0..n]);
    }

    /// 解析并原子替换状态快照；解析失败时保留上一份有效快照。
    pub fn applyNodeStatusJson(self: *Monitor, response: []const u8) !void {
        var next = try parseNodeStatus(self.alloc, response);
        errdefer next.deinit(self.alloc);
        self.node_status.deinit(self.alloc);
        self.node_status = next;
        self.health = self.evaluateHealth();
    }

    pub fn getHealth(self: *Monitor) HealthStatus {
        return self.health;
    }

    pub fn getNodeStatus(self: *Monitor) NodeStatus {
        return self.node_status;
    }
};

pub fn validNodeId(node_id: []const u8) bool {
    if (node_id.len != 40) return false;
    for (node_id) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

pub fn parseNodeStatus(alloc: std.mem.Allocator, response: []const u8) !NodeStatus {
    const envelope = std.json.parseFromSlice(Envelope, alloc, response, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidResponse;
    defer envelope.deinit();
    if (!envelope.value.ok) return error.SidecarUnavailable;

    const parsed = std.json.parseFromSlice(NodeStatusResp, alloc, response, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidResponse;
    defer parsed.deinit();
    const r = parsed.value;
    if (!r.ok or !validNodeId(r.node_id) or r.peer_id.len == 0 or
        r.public_key.len == 0 or r.autonat_status.len == 0)
    {
        return error.InvalidResponse;
    }
    if (r.relay_peer_id) |peer_id| {
        if (peer_id.len == 0) return error.InvalidResponse;
    }

    var status = NodeStatus{};
    errdefer status.deinit(alloc);
    const mid = try alloc.alloc(u8, r.node_id.len);
    @memcpy(mid, r.node_id);
    for (mid) |*c| c.* = std.ascii.toLower(c.*);
    status.management_id = mid;
    status.peer_id = try alloc.dupe(u8, r.peer_id);
    status.public_key = try alloc.dupe(u8, r.public_key);
    status.listen_addrs = try cloneStringList(alloc, r.listen_addrs);
    status.external_addrs = try cloneStringList(alloc, r.external_addrs);
    status.connected_peers = r.connected_peers;
    status.routing_peers = r.routing_peers;
    status.store_count = r.store_count;
    status.autonat_status = try alloc.dupe(u8, r.autonat_status);
    if (r.relay_peer_id) |peer_id| status.relay_peer_id = try alloc.dupe(u8, peer_id);
    status.relay_reservation = r.relay_reservation;
    status.sidecar_epoch = r.sidecar_epoch;
    status.sidecar_ready = r.sidecar_ready;
    status.alive = true;
    return status;
}

fn cloneStringList(alloc: std.mem.Allocator, values: []const []const u8) ![]const []const u8 {
    if (values.len == 0) return &.{};
    const result = try alloc.alloc([]const u8, values.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |value| alloc.free(value);
        alloc.free(result);
    }
    for (values, 0..) |value, i| {
        if (value.len == 0) return error.InvalidResponse;
        result[i] = try alloc.dupe(u8, value);
        initialized += 1;
    }
    return result;
}

fn controlRoundtrip(host: []const u8, port: u16, request: []const u8, buf: []u8, timeout_ms: u64) !usize {
    const target = std.net.Address.parseIp(host, port) catch return error.InvalidAddress;
    const fd = try posix.socket(target.any.family, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
    defer safeClose(fd);
    setRecvTimeout(fd, timeout_ms) catch {};

    try posix.connect(fd, &target.any, target.getOsSockLen());
    const sent = try posix.send(fd, request, 0);
    if (sent != request.len) return error.SendFailed;
    return posix.recv(fd, buf, 0) catch |err| switch (err) {
        error.WouldBlock, error.ConnectionTimedOut => error.ControlTimeout,
        error.ConnectionRefused, error.ConnectionResetByPeer => error.SidecarUnavailable,
        else => err,
    };
}

fn setRecvTimeout(fd: posix.socket_t, timeout_ms: u64) !void {
    if (builtin.os.tag == .windows) {
        const ms: u32 = @intCast(@min(timeout_ms, std.math.maxInt(u32)));
        try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &std.mem.toBytes(ms));
    } else {
        const tv = posix.timeval{
            .sec = @as(isize, @intCast(timeout_ms / 1000)),
            .usec = @as(isize, @intCast((timeout_ms % 1000) * 1000)),
        };
        try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &std.mem.toBytes(tv));
    }
}

/// 避免 Zig 0.14 的 posix.close 将意外 errno 映射为 unreachable。
fn safeClose(fd: posix.socket_t) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.syscall3(.close, @intCast(@as(isize, @intCast(fd))), 0, 0);
    } else if (builtin.os.tag == .windows) {
        _ = std.os.windows.ws2_32.closesocket(fd);
    } else {
        posix.close(fd);
    }
}
