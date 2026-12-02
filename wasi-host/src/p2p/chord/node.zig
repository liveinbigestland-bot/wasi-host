/// Chord 节点：加入网络、Stabilize、消息处理、事件循环
const std = @import("std");
const ring = @import("ring.zig");
const types = @import("types.zig");
const routing = @import("routing.zig");
const udp = @import("../transport/udp.zig");
const tcp_mod = @import("../transport/tcp.zig");
const bootstrap_mod = @import("../transport/bootstrap.zig");
const proxy = @import("../proxy.zig");
const relay = @import("../relay_v2.zig");
const encrypted_relay_mod = @import("../encrypted_relay_adapter.zig");
const kv_store = @import("../metadata/store.zig");
const meta_permission = @import("../metadata/permission.zig");
const replication = @import("../metadata/replication.zig");
const config_mod = @import("../config.zig");

const NodeId = ring.NodeId;
const Message = types.Message;
const MsgType = types.MsgType;
const NodeAddr = types.NodeAddr;
const Routing = routing.Routing;
const UdpSocket = udp.UdpSocket;
const TcpTransport = tcp_mod.TcpTransport;
const TransportMode = config_mod.TransportMode;
const KVStore = kv_store.KVStore;
const ReplicationManager = replication.ReplicationManager;
const DHTEntry = @import("../metadata/types.zig").DHTEntry;
const Permission = @import("../metadata/types.zig").Permission;

/// 时间戳（毫秒）
fn timestamp() i64 {
    return std.time.milliTimestamp();
}

/// Bootstrap 发送回调（适配 bootstrap.Client 到 ChordNode.sendAndWait）
/// 判断是否为内网 IP
fn isPrivateIP(host: []const u8) bool {
    if (std.mem.startsWith(u8, host, "10.")) return true;
    if (std.mem.startsWith(u8, host, "172.")) {
        const second = std.fmt.parseInt(u16, host[4..6], 10) catch return false;
        if (second >= 16 and second <= 31) return true;
    }
    if (std.mem.startsWith(u8, host, "192.168.")) return true;
    if (std.mem.startsWith(u8, host, "127.")) return true;
    return false;
}

fn chordNodeBootstrapSend(ctx: *anyopaque, msg: types.Message, expected_type: types.MsgType, target: types.NodeAddr, timeout_ms: u64) anyerror!types.Message {
    const self: *ChordNode = @ptrCast(@alignCast(ctx));
    return self.sendAndWait(msg, expected_type, target, timeout_ms);
}

/// 本地控制处理器：解析 action + params，返回 JSON 响应字节（分配在 arena 中）
pub const ControlHandler = *const fn (
    action: []const u8,
    params: std.json.Value,
    arena: std.mem.Allocator,
) ?[]u8;

/// Chord DHT 节点
pub const ChordNode = struct {
    alloc: std.mem.Allocator,
    msg_arena: std.heap.ArenaAllocator,
    own_id: NodeId,
    own_host: []const u8,
    own_port: u16,
    routing: Routing,
    socket: UdpSocket,
    running: bool,

    // 传输模式
    transport_mode: TransportMode = .udp,
    /// 对外通告的 TCP 端口（0 = 不支持 TCP）
    tcp_port: u16 = 0,
    /// 外部映射端口（0 = 与 tcp_port 相同）
    /// 内部监听 tcp_port，但通告 external_tcp_port 给其他节点
    external_tcp_port: u16 = 0,
    /// TCP 传输（用于 accept 入站 + sendAndWait 出站）
    tcp_transport: ?TcpTransport = null,
    /// TCP accept 线程
    tcp_thread: ?std.Thread = null,

    // WebSocket 代理配置
    proxy_enabled: bool = false,
    proxy_transport: []const u8 = "tcp",
    proxy_remote_host: []const u8 = "",
    proxy_remote_port: u16 = 0,
    proxy_remote_path: []const u8 = "/chord",
    proxy_route_host: []const u8 = "",
    proxy_route_port: u16 = 0,
    // 原生 TCP Relay 客户端（替代 index.js）
    relay_client: ?*relay.RelayClient = null,
    // 加密中继适配器
    encrypted_relay: ?*encrypted_relay_mod.EncryptedRelayAdapter = null,
    // 中继服务审批状态
    relay_service_approved: bool = false,
    /// 中继服务请求次数（上限 3 次）
    relay_service_request_count: u32 = 0,
    /// 是否有可用外网中继（false = 仅内部环）
    relay_external_available: bool = true,
    // 兜底 Bootstrap 节点地址列表（当后继不可达时尝试重新加入）
    bootstrap_addrs: []NodeAddr = &.{},

    // DHT KV 存储
    store: KVStore,
    replication_mgr: ReplicationManager,
    last_save: i64 = 0,
    save_interval_ms: u64 = 60000, // 每分钟持久化一次
    own_pk_hex: []const u8 = "", // 本机公钥十六进制

    /// 本地控制通道处理器（由 main.zig 设置；仅接受 loopback 来源）
    control_handler: ?ControlHandler = null,

    /// 控制通道鉴权 token；null 表示不要求（仅 loopback）
    control_token: ?[]const u8 = null,

    // 定时器状态
    last_stabilize: i64 = 0,
    last_fix_fingers: i64 = 0,
    last_check_pred: i64 = 0,
    last_relay_req_ms: i64 = 0,
    last_join_retry_ms: i64 = 0,
    stabilize_ms: u64,
    fix_fingers_ms: u64,

    /// 获取通告给其他节点的 TCP 端口
    pub fn advertiseTcpPort(self: ChordNode) u16 {
        return if (self.external_tcp_port > 0) self.external_tcp_port else self.tcp_port;
    }

    /// 分配器 + 节点 ID + 监听地址 + 配置 → 初始化 Chord 节点
    pub fn init(
        alloc: std.mem.Allocator,
        own_id: NodeId,
        host: []const u8,
        bind_host: []const u8,
        port: u16,
        stabilize_ms: u64,
        proxy_transport: []const u8,
        proxy_remote_host: []const u8,
        proxy_remote_port: u16,
        proxy_remote_path: []const u8,
        proxy_route_host: []const u8,
        proxy_route_port: u16,
        data_dir: []const u8,
        own_pk_hex: []const u8,
        relay_client: ?*relay.RelayClient,
        encrypted_relay: ?*encrypted_relay_mod.EncryptedRelayAdapter,
        transport_mode: TransportMode,
        tcp_port: u16,
        external_tcp_port: u16,
        bootstrap_addrs: []NodeAddr,
    ) !ChordNode {
        const socket = try UdpSocket.bindHost(bind_host, port);
        const actual_port = socket.localPort();
        std.debug.print("[chord] UDP 监听 {s}:{d}\n", .{ bind_host, actual_port });

        const using_relay = relay_client != null;
        var node = ChordNode{
            .alloc = alloc,
            .msg_arena = std.heap.ArenaAllocator.init(alloc),
            .own_id = own_id,
            .own_host = host,
            .own_port = actual_port,
            .routing = Routing.init(own_id, host, actual_port, tcp_port),
            .socket = socket,
            .running = false,
            .stabilize_ms = stabilize_ms,
            .fix_fingers_ms = stabilize_ms * 2,
            // relay 模式下禁用旧的 proxy 路径，reply() 走直接 UDP
            .proxy_enabled = !using_relay and proxy_remote_host.len > 0,
            .proxy_transport = proxy_transport,
            .proxy_remote_host = proxy_remote_host,
            .proxy_remote_port = proxy_remote_port,
            .proxy_remote_path = proxy_remote_path,
            .proxy_route_host = proxy_route_host,
            .proxy_route_port = proxy_route_port,
            .relay_client = relay_client,
            .encrypted_relay = encrypted_relay,
            .store = KVStore.init(alloc, try alloc.dupe(u8, data_dir)),
            .replication_mgr = ReplicationManager.init(alloc),
            .own_pk_hex = try alloc.dupe(u8, own_pk_hex),
            .transport_mode = transport_mode,
            .tcp_port = tcp_port,
            .external_tcp_port = external_tcp_port,
            .bootstrap_addrs = bootstrap_addrs,
        };
        // 加载持久化数据
        node.store.load() catch |err| {
            std.debug.print("[store] 加载持久化数据失败: {}\n", .{err});
        };
        return node;
    }

    /// 启动 TCP 监听器（transport_mode == tcp 或 dual 时调用）
    pub fn startTcpListener(self: *ChordNode, host: []const u8, port: u16) !void {
        if (self.transport_mode == .udp) return; // UDP 模式不需要 TCP
        const effective_port = if (port > 0) port else self.own_port;
        // 按配置 listen_host 绑定；0.0.0.0 可接受直接入站，127.0.0.1 仅限本地注入
        const transport = try TcpTransport.initBind(host, effective_port);
        self.tcp_transport = transport;
        self.tcp_port = transport.port;
        self.routing.own_tcp_port = self.advertiseTcpPort(); // 同步通告端口到路由表
        // 同时更新所有 successor 条目的 tcp_port
        if (self.routing.successor) |*succ| {
            if (succ.id == self.own_id) {
                succ.tcp_port = self.advertiseTcpPort();
            }
        }
        for (&self.routing.backup_successors) |*slot| {
            if (slot.*) |*b| {
                if (b.id == self.own_id) {
                    b.tcp_port = self.advertiseTcpPort();
                }
            }
        }
        std.debug.print("[chord] TCP 监听 :{d} (通告 tcp_port={d})\n", .{ transport.port, self.advertiseTcpPort() });
        // 启动 accept 线程（处理入站 TCP 连接）
        const T = struct {
            fn runLoop(trans: *TcpTransport, udp_port: u16) void {
                trans.acceptLoop(udp_port);
            }
        };
        self.tcp_thread = try std.Thread.spawn(.{}, T.runLoop, .{ &self.tcp_transport.?, self.own_port });
    }

    /// 关闭 TCP 监听器
    pub fn stopTcpListener(self: *ChordNode) void {
        if (self.tcp_transport) |*t| {
            t.running = false;
            t.listener.deinit();
        }
        if (self.tcp_thread) |t| {
            t.join();
            self.tcp_thread = null;
        }
        self.tcp_transport = null;
    }

    /// 加入 Chord 环：联系 Bootstrap 节点
    /// 使用 bootstrap 模块实现多策略连接
    pub fn join(self: *ChordNode, bootstrap: types.NodeAddr) !void {
        std.debug.print("[chord] 加入网络: target node={s}:{d}\n", .{ bootstrap.host, bootstrap.port });

        const client = bootstrap_mod.Client{
            .sendFn = chordNodeBootstrapSend,
            .ctx = @ptrCast(self),
        };
        // 单地址也走 bootstrap 模块（获得快速探测 + 重试能力）
        const result = try client.findSuccessor(self.own_id, &[_]types.NodeAddr{bootstrap}, .{});

        var succ = result.successor;
        if (succ.id == self.own_id) {
            // 自环：引导节点路由表残留指向我们（重启场景），查询其真实身份
            succ = self.resolveBootstrapIdentity(bootstrap, bootstrap);
        }
        std.debug.print("[chord] 后继节点: id={s} addr={s}:{d} tcp={d}\n", .{
            ring.idToHex(succ.id), succ.host, succ.port, succ.tcp_port,
        });
        self.routing.setSuccessor(succ);

        // ── Finger 表快速填充：利用后继节点批量填充初始 finger 条目 ──
        if (self.routing.successor) |s| {
            // finger[0] 必然指向 successor
            self.routing.fingers[0].node = s;
            self.quickFillFingers(s);
        }
    }

    /// 多引导节点加入（跨环融合）。
    ///
    /// 顺序向每个 bootstrap 发 find_successor(own_id)（响应槽为单槽，不能并发；
    /// 超时放宽以覆盖经加密中继绕回的响应）：
    /// - 首个成功响应：按 Chord 语义设为后继 + finger 快速填充；
    /// - 其余成功响应：不覆盖后继，向学到的节点主动 notify。对方下一轮
    ///   stabilize 会沿 notify 反向学习，跨环节点经若干轮 stabilize 收敛为单环。
    pub fn joinMulti(self: *ChordNode, bootstraps: []const types.NodeAddr) !void {
        return self.joinMultiEx(bootstraps, true);
    }

    /// 分区修复用的轻量重通告：解析身份 → 探测 → greet，但不覆盖本机后继。
    pub fn reannounceBootstraps(self: *ChordNode, bootstraps: []const types.NodeAddr) void {
        _ = self.joinMultiEx(bootstraps, false) catch {};
    }

    fn joinMultiEx(self: *ChordNode, bootstraps: []const types.NodeAddr, overwrite_successor: bool) !void {
        if (bootstraps.len == 0) return;

        const probe_timeout_ms: u64 = 6000;
        var joined = false;

        for (bootstraps) |raw_boot| {
            // 公网 bootstrap 配置中只有 host:port（id=0），而 relay 按 NodeID 路由，
            // 必须先经直连 UDP 解析真实身份（顺带拿到 tcp_port），否则中继必失败。
            var boot = raw_boot;
            if (boot.id == 0 and !isPrivateIP(boot.host)) {
                boot = self.resolveIdentityDirectUdp(raw_boot, 2500) orelse blk: {
                    // alwaysdata 等环境禁 UDP：回退 TCP 解析身份（拿真实 id + 通告 tcp_port）
                    if (self.resolveIdentityTcp(raw_boot, 3000)) |b| break :blk b;
                    std.debug.print("[chord] joinMulti: 引导 {s}:{d} 身份解析失败（UDP+TCP），跳过\n", .{ raw_boot.host, raw_boot.port });
                    continue;
                };
                std.debug.print("[chord] joinMulti: 解析引导身份 {s} ({s}:{d})\n", .{
                    ring.idToHex(boot.id), boot.host, boot.port,
                });
            }
            // 探测 + 重试：relay 会话在启动/重连窗口可能短暂不可用，
            // 一次失败不应永久放弃该引导节点。
            var learned: ?NodeAddr = null;
            for (0..3) |attempt| {
                if (attempt > 0) std.time.sleep(@as(u64, 600) * std.time.ns_per_ms);
                const resp = self.sendAndWait(
                    Message{ .find_successor = .{ .target = self.own_id } },
                    .find_successor_resp,
                    boot,
                    probe_timeout_ms,
                ) catch continue;
                learned = switch (resp) {
                    .find_successor_resp => |body| .{
                        .id = body.node_id,
                        .host = body.node_addr,
                        .port = body.node_port,
                        .tcp_port = body.node_tcp_port,
                    },
                    else => null,
                };
                if (learned != null) break;
            }

            const raw = learned orelse {
                std.debug.print("[chord] joinMulti: 引导 {s}:{d} 多次探测均失败\n", .{ boot.host, boot.port });
                continue;
            };
            var learned_node = raw;

            if (overwrite_successor and !joined) {
                joined = true;
                if (learned_node.id == self.own_id) {
                    // 自环：对方路由表残留指向我们，查询引导节点真实身份打破循环
                    learned_node = self.resolveBootstrapIdentity(boot, boot);
                }
                self.routing.setSuccessor(learned_node);
                self.routing.fingers[0].node = learned_node;
                self.quickFillFingers(learned_node);
                std.debug.print("[chord] joinMulti: 后继={s} (via {s}:{d})\n", .{
                    ring.idToHex(learned_node.id), learned_node.host, learned_node.port,
                });
            } else {
                joined = true;
                std.debug.print("[chord] joinMulti: 重通告跨环节点 {s} (via {s}:{d})\n", .{
                    ring.idToHex(learned_node.id), boot.host, boot.port,
                });
            }

            // greet：让对方环立即感知我们（失败无害，stabilize/fallback 会继续修复）
            self.greetNode(learned_node);
        }

        if (!joined) {
            std.debug.print("[chord] joinMulti: 所有 {d} 个引导节点均失败，保持孤立\n", .{bootstraps.len});
            return error.AllBootstrapFailed;
        }
    }

    /// 查询引导节点真实身份（自环打破用）。失败时返回 fallback。
    fn resolveBootstrapIdentity(self: *ChordNode, boot: NodeAddr, fallback: NodeAddr) NodeAddr {
        return self.resolveIdentityDirectUdp(boot, 2500) orelse
            self.resolveIdentityTcp(boot, 3000) orelse fallback;
    }

    /// TCP 版身份解析：UDP 被禁环境（如 alwaysdata）的回退路径。
    /// 端口优先用配置的 tcp_port，缺省回退到 Chord 端口。
    fn resolveIdentityTcp(self: *ChordNode, boot: NodeAddr, wait_ms: u64) ?NodeAddr {
        const port: u16 = if (boot.tcp_port > 0) boot.tcp_port else boot.port;
        const data = (Message{ .get_identity = {} }).encode(self.alloc) catch return null;
        defer self.alloc.free(data);
        var buf: [65536]u8 = undefined;
        const n = TcpTransport.sendAndWait(boot.host, port, data, &buf, wait_ms) catch return null;
        const resp = Message.decode(buf[0..n], self.msg_arena.allocator()) catch return null;
        return switch (resp) {
            .identity_resp => |body| NodeAddr{
                .id = body.node_id,
                .host = body.node_addr,
                .port = body.node_port,
                .tcp_port = body.node_tcp_port,
            },
            else => null,
        };
    }

    /// 经直连 UDP 查询节点身份（绕过 transport_mode 与 relay：
    /// relay 按 NodeID 路由，id 未知时无法走中继，只能先用 UDP 换取身份）。
    fn resolveIdentityDirectUdp(self: *ChordNode, boot: NodeAddr, wait_ms: u64) ?NodeAddr {
        const addr = std.net.Address.parseIp(boot.host, boot.port) catch return null;
        const data = (Message{ .get_identity = {} }).encode(self.alloc) catch return null;
        defer self.alloc.free(data);
        self.socket.sendTo(addr, data) catch return null;

        const deadline = timestamp() + @as(i64, @intCast(wait_ms));
        while (timestamp() < deadline) {
            var buf: [65535]u8 = undefined;
            const result = self.socket.recvFrom(&buf) catch |err| switch (err) {
                error.WouldBlock => {
                    std.time.sleep(10 * std.time.ns_per_ms);
                    continue;
                },
                else => return null,
            };
            const resp = Message.decode(buf[0..result.n], self.msg_arena.allocator()) catch continue;
            switch (resp) {
                .identity_resp => |body| return NodeAddr{
                    .id = body.node_id,
                    .host = body.node_addr,
                    .port = body.node_port,
                    .tcp_port = body.node_tcp_port,
                },
                else => self.handleMessage(resp, result.addr),
            }
        }
        return null;
    }

    /// 利用后继批量填充初始 finger：start 落在 (own, succ] 区间的条目直接指向 succ；
    /// 其余向后继发 find_successor 查询。
    fn quickFillFingers(self: *ChordNode, succ: NodeAddr) void {
        var i: u8 = 1;
        while (i < 16 and i < ring.M) : (i += 1) {
            const start = ring.fingerStart(self.own_id, i);
            if (ring.betweenLeftInclusive(start, self.own_id, succ.id)) {
                self.routing.fingers[i].node = succ;
            } else {
                const f_resp = self.sendAndWait(
                    Message{ .find_successor = .{ .target = start } },
                    .find_successor_resp,
                    succ,
                    3000,
                ) catch continue;
                switch (f_resp) {
                    .find_successor_resp => |fb| {
                        self.routing.fingers[i].node = .{
                            .id = fb.node_id,
                            .host = fb.node_addr,
                            .port = fb.node_port,
                            .tcp_port = fb.node_tcp_port,
                        };
                    },
                    else => {},
                }
            }
        }
        std.debug.print("[chord] join: 快速填充了 {d} 个 finger 条目\n", .{i});
    }

    /// 主动向节点发 notify（joinMulti 的跨环 greet 用）
    fn greetNode(self: *ChordNode, node: NodeAddr) void {
        if (node.id == self.own_id) return;
        _ = self.sendAndWait(Message{ .notify = .{
            .node_id = self.own_id,
            .node_addr = self.own_host,
            .node_port = self.own_port,
            .node_tcp_port = self.advertiseTcpPort(),
        } }, .notify_ok, node, 5000) catch |err| {
            std.debug.print("[chord] joinMulti: greet → {s} 失败: {}\n", .{ ring.idToHex(node.id), err });
            return;
        };
        std.debug.print("[chord] joinMulti: greet → {s} 成功\n", .{ring.idToHex(node.id)});
    }

    /// 事件循环主循环（单次迭代，供外部定时调用）
    pub fn tick(self: *ChordNode) !void {
        const now = timestamp();

        // 处理收到的消息（耗尽 recv 缓冲区）
        while (true) {
            var buf: [65535]u8 = undefined;
            const result = self.socket.recvFrom(&buf) catch |err| {
                if (err == error.WouldBlock) break;
                std.debug.print("[chord] recv 错误: {}\n", .{err});
                break;
            };
            const data = buf[0..result.n];

            // 本地控制通道：在 Chord 协议解码前拦截 {"control":{...}}
            const trimmed = std.mem.trim(u8, data, " \t\r\n");
            if (std.mem.startsWith(u8, trimmed, "{\"control\"")) {
                self.handleControl(trimmed, result.addr);
                continue;
            }

            const msg = Message.decode(data, self.msg_arena.allocator()) catch |err| {
                std.debug.print("[chord] 消息解码失败: {}\n", .{err});
                continue;
            };
            self.handleMessage(msg, result.addr);
        }

        // 定时 Stabilize
        if (self.routing.successor != null) {
            // 孤立节点（后继仍指向自己）周期性重新尝试 join：
            // 启动时引导节点尚未就绪、网络瞬断都可能导致首次 join 失败，不能永久停留孤立状态
            if (self.routing.successor.?.id == self.own_id and self.bootstrap_addrs.len > 0) {
                if (now - self.last_join_retry_ms >= 15_000) {
                    self.last_join_retry_ms = now;
                    std.debug.print("[chord] 节点孤立，15s 后重试 joinMulti（{d} 个引导节点）\n", .{self.bootstrap_addrs.len});
                    self.joinMulti(self.bootstrap_addrs) catch |err| {
                        std.debug.print("[chord] 重试 join 失败: {}\n", .{err});
                    };
                }
            } else if (self.bootstrap_addrs.len > 0 and now - self.last_join_retry_ms >= 60_000) {
                // 非孤立节点也定期向所有 bootstrap 重通告：
                // 修复与对端环失联后形成的静态分区（后继不指向自己，但已不在同一环）
                self.last_join_retry_ms = now;
                self.reannounceBootstraps(self.bootstrap_addrs);
            }
            if (now - self.last_stabilize >= @as(i64, @intCast(self.stabilize_ms))) {
                try self.doStabilize();
                self.last_stabilize = now;
            }

            // 定时 FixFingers
            if (now - self.last_fix_fingers >= @as(i64, @intCast(self.fix_fingers_ms))) {
                try self.doFixFingers();
                self.last_fix_fingers = now;
            }

            // 定时检查前驱存活
            if (now - self.last_check_pred >= @as(i64, @intCast(self.stabilize_ms * 2))) {
                try self.doCheckPredecessor();
                self.last_check_pred = now;
            }

            // 加密中继排尽检测 — 每 30s 检查一次，自动向主控申请
            if (now - self.last_relay_req_ms >= 30_000) {
                self.last_relay_req_ms = now;
                if (self.encrypted_relay) |erc| {
                    if (erc.relays_exhausted and !self.relay_service_approved and self.relay_external_available) {
                        std.debug.print("[chord] 加密中继已排尽, 向主控申请中继服务\n", .{});
                        const succ = self.routing.successor orelse {
                            std.debug.print("[chord] 无后继节点, 跳过中继申请\n", .{});
                            return;
                        };
                        self.sendRelayServiceRequest(succ) catch |err| {
                            std.debug.print("[chord] 中继申请发送失败: {}\n", .{err});
                        };
                    }
                }
            }

            // 处理副本同步队列
            try self.processReplication();

            // 定时持久化存储
            if (now - self.last_save >= @as(i64, @intCast(self.save_interval_ms))) {
                self.store.save() catch |err| {
                    std.debug.print("[store] 自动保存失败: {}\n", .{err});
                };
                self.last_save = now;
            }
        }
    }

    // ═══════════════════════════════════════════════
    // 消息处理
    // ═══════════════════════════════════════════════

    /// 处理本地控制信封 {"control": {"action": params}}
    fn handleControl(self: *ChordNode, data: []const u8, from: std.net.Address) void {
        // 安全：控制通道只接受 loopback 来源，外部数据报静默丢弃
        if (!isLocalhost(from)) {
            std.debug.print("[control] 拒绝非 loopback 控制请求: {}\n", .{from});
            return;
        }

        const handler = self.control_handler orelse {
            self.socket.sendTo(from, "{\"ok\":false,\"error\":\"control disabled\"}") catch {};
            return;
        };

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        var resp_bytes: []const u8 = "{\"ok\":false,\"error\":\"bad request\"}";

        const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch {
            self.socket.sendTo(from, resp_bytes) catch {};
            return;
        };

        const root = parsed.value;
        if (root != .object) {
            self.socket.sendTo(from, resp_bytes) catch {};
            return;
        }
        // token 鉴权（如配置则必须匹配）
        if (self.control_token) |expected| {
            const provided_val = root.object.get("token");
            const provided = if (provided_val) |pv| (if (pv == .string) pv.string else null) else null;
            if (provided == null or !std.mem.eql(u8, provided.?, expected)) {
                std.debug.print("[control] token 拒绝 from {}\n", .{from});
                self.socket.sendTo(from, "{\"ok\":false,\"error\":\"unauthorized\"}") catch {};
                return;
            }
        }

        const control = root.object.get("control");
        if (control == null or control.? != .object) {
            self.socket.sendTo(from, resp_bytes) catch {};
            return;
        }

        // control 对象应恰好含一个动作键
        var it = control.?.object.iterator();
        const entry = it.next() orelse {
            self.socket.sendTo(from, resp_bytes) catch {};
            return;
        };

        if (handler(entry.key_ptr.*, entry.value_ptr.*, a)) |out| {
            resp_bytes = out;
        } else {
            resp_bytes = "{\"ok\":false,\"error\":\"handler failed\"}";
        }

        self.socket.sendTo(from, resp_bytes) catch |err| {
            std.debug.print("[control] 响应发送失败: {}\n", .{err});
        };
    }

    fn handleMessage(self: *ChordNode, msg: Message, from: std.net.Address) void {
        switch (msg) {
            .ping => {
                std.debug.print("[chord] ← ping from {}\n", .{from});
                self.reply(from, Message{ .pong = {} }) catch {};
            },
            .find_successor => |body| {
                std.debug.print("[chord] find_successor from {} (port={d})\n", .{ from, @as(u16, from.in.sa.port) });
                const answer = self.routing.findSuccessor(body.target);
                // 标准 Chord 递归解析：target ∈ (本节点, 后继] 才由后继直接应答；
                // 否则转发给本地估算的最近前驱继续解析。纯本地查表在 finger 表
                // 未收敛时会误答（遍历停滞、环无法闭合）。
                const can_direct = if (self.routing.successor) |s|
                    (s.id != self.own_id and ring.between(body.target, self.own_id, s.id))
                else
                    false;
                if (!can_direct and answer.id != self.own_id) {
                    if (self.sendAndWait(
                        Message{ .find_successor = .{ .target = body.target } },
                        .find_successor_resp,
                        answer,
                        6000,
                    )) |fwd_resp| {
                        switch (fwd_resp) {
                            .find_successor_resp => |fb| {
                                self.reply(from, Message{ .find_successor_resp = fb }) catch {};
                                return;
                            },
                            else => {},
                        }
                    } else |_| {}
                    // 转发失败：退回本地估算
                }
                self.reply(from, Message{ .find_successor_resp = .{
                    .node_id = answer.id,
                    .node_addr = answer.host,
                    .node_port = answer.port,
                    .node_tcp_port = answer.tcp_port,
                } }) catch {};
            },
            .get_predecessor => {
                const pred = self.routing.predecessor;
                self.reply(from, Message{ .get_predecessor_resp = .{
                    .node_id = if (pred) |p| p.id else null,
                    .node_addr = if (pred) |p| p.host else "",
                    .node_port = if (pred) |p| p.port else 0,
                    .node_tcp_port = if (pred) |p| p.tcp_port else 0,
                } }) catch {};
            },
            .notify => |body| {
                const candidate = NodeAddr{ .id = body.node_id, .host = body.node_addr, .port = body.node_port, .tcp_port = body.node_tcp_port };
                std.debug.print("[chord] ← notify from {} id={s} host={s}:{d} tcp={d}, my_pred={?s}:{?d}\n", .{
                    from,                                               ring.idToHex(body.node_id),                         candidate.host, candidate.port, candidate.tcp_port,
                    if (self.routing.predecessor) |p| p.host else null, if (self.routing.predecessor) |p| p.port else null,
                });
                const old_pred = self.routing.predecessor;
                self.routing.notifyCandidate(candidate);
                if (self.routing.predecessor != null and !std.meta.eql(self.routing.predecessor, old_pred)) {
                    std.debug.print("[chord] 前驱更新为 {s}:{d}\n", .{ candidate.host, candidate.port });
                }
                // 即时入环：孤立节点（自指后继）收到他人 notify，立即设为后继，
                // 不等下一轮 stabilize（外网节点 stabilize 间隔长，可省一个完整周期）
                if (self.routing.successor) |s| {
                    if (s.id == self.own_id and candidate.id != self.own_id) {
                        self.routing.setSuccessor(candidate);
                        std.debug.print("[chord] notify: 孤立节点即时入环，后继={s}\n", .{ring.idToHex(candidate.id)});
                    }
                }
                // 记住见过面的节点：加入备份后继，供故障恢复 revive/alternative 拉回
                if (candidate.id != self.own_id) self.routing.addBackupSuccessor(candidate);
                self.reply(from, Message{ .notify_ok = {} }) catch {};
            },
            .get_identity => {
                std.debug.print("[chord] ← get_identity from {}\n", .{from});
                self.reply(from, Message{ .identity_resp = .{
                    .node_id = self.own_id,
                    .node_addr = self.own_host,
                    .node_port = self.own_port,
                    .node_tcp_port = self.advertiseTcpPort(),
                } }) catch {};
            },
            .relay_service_req => |body| {
                std.debug.print("[chord] ← relay_service_req from id={s} ({s}:{d})\n", .{
                    ring.idToHex(body.node_id), body.node_addr, body.node_port,
                });
                // 自动审批（以后可扩展为审核队列）
                const resp = self.reply(from, Message{
                    .relay_service_resp = .{
                        .approved = true,
                        .relay_host = "", // 中继地址由申请方自身配置决定
                        .relay_port = 0,
                    },
                });
                if (resp) |_| {
                    std.debug.print("[chord] → relay_service_resp(approved) to {s}\n", .{ring.idToHex(body.node_id)});
                } else |err| {
                    std.debug.print("[chord] relay_service_resp 发送失败: {}\n", .{err});
                }
            },
            .relay_service_resp => |body| {
                if (body.approved) {
                    self.relay_service_approved = true;
                    self.relay_service_request_count = 0;
                    std.debug.print("[chord] ← 加密中继已获批", .{});
                    if (body.relay_host.len > 0) {
                        std.debug.print(": {s}:{d}", .{ body.relay_host, body.relay_port });
                    }
                    std.debug.print("\n", .{});
                    // 重置加密中继适配器（允许重新尝试连接）
                    if (self.encrypted_relay) |erc| {
                        erc.resetExhausted();
                    }
                    // 关闭原生 relay 客户端，防止双客户端冲突
                    if (self.relay_client) |rc| {
                        rc.disable();
                        std.debug.print("[chord] 原生 relay 客户端已禁用\n", .{});
                    }
                    self.relay_external_available = true;
                } else {
                    std.debug.print("[chord] ← 加密中继申请被拒\n", .{});
                }
            },

            .pong, .find_successor_resp, .get_predecessor_resp, .notify_ok, .ping_req, .ping_resp, .identity_resp => {
                // 这些是响应类型，应该在 sendAndWait 中处理
            },

            // ── DHT 存储消息 ──────────────────────────────────
            .dht_put => |body| {
                std.debug.print("[store] ← dht_put key={s} from {}\n", .{ body.key, from });
                const perm = Permission.fromU8(body.permission);
                // 检查写入权限：新条目始终允许，更新条目需要匹配 owner
                const existing = self.store.get(body.key);
                if (existing) |entry| {
                    if (!std.mem.eql(u8, entry.owner, body.owner)) {
                        std.debug.print("[store] dht_put 权限拒绝: owner 不匹配\n", .{});
                        self.reply(from, Message{ .dht_put_resp = .{ .ok = false, .version = entry.version } }) catch {};
                        return;
                    }
                }
                _ = self.store.put(body.key, body.value, body.owner, perm) catch |err| {
                    std.debug.print("[store] dht_put 失败: {}\n", .{err});
                    self.reply(from, Message{ .dht_put_resp = .{ .ok = false, .version = 0 } }) catch {};
                    return;
                };
                // 队列副本同步
                if (self.store.get(body.key)) |entry| {
                    self.replication_mgr.enqueue(&entry) catch |err| {
                        std.debug.print("[store] 副本入队失败: {}\n", .{err});
                    };
                }
                self.reply(from, Message{ .dht_put_resp = .{ .ok = true, .version = self.store.get(body.key).?.version } }) catch {};
            },
            .dht_put_resp => {
                // 在 sendAndWait 中处理
            },
            .dht_get => |body| {
                std.debug.print("[store] ← dht_get key={s} from {}\n", .{ body.key, from });
                if (self.store.get(body.key)) |entry| {
                    // 检查读取权限
                    const result = meta_permission.checkRead(&entry, self.own_pk_hex);
                    if (result != .allowed) {
                        std.debug.print("[store] dht_get 权限拒绝: {}\n", .{result});
                        self.reply(from, Message{ .dht_get_resp = .{
                            .found = false,
                            .key = body.key,
                            .value = "",
                            .owner = "",
                            .permission = 0,
                            .version = 0,
                            .timestamp = 0,
                        } }) catch {};
                        return;
                    }
                    self.reply(from, Message{ .dht_get_resp = .{
                        .found = true,
                        .key = entry.key,
                        .value = entry.value,
                        .owner = entry.owner,
                        .permission = @intFromEnum(entry.permission),
                        .version = entry.version,
                        .timestamp = entry.timestamp,
                    } }) catch {};
                } else {
                    self.reply(from, Message{ .dht_get_resp = .{
                        .found = false,
                        .key = body.key,
                        .value = "",
                        .owner = "",
                        .permission = 0,
                        .version = 0,
                        .timestamp = 0,
                    } }) catch {};
                }
            },
            .dht_get_resp => {
                // 在 sendAndWait 中处理
            },
            .dht_delete => |body| {
                std.debug.print("[store] ← dht_delete key={s} from {}\n", .{ body.key, from });
                if (self.store.get(body.key)) |entry| {
                    if (!std.mem.eql(u8, entry.owner, body.owner)) {
                        std.debug.print("[store] dht_delete 权限拒绝: owner 不匹配\n", .{});
                        self.reply(from, Message{ .dht_delete_resp = .{ .ok = false } }) catch {};
                        return;
                    }
                }
                const ok = self.store.delete(body.key);
                self.reply(from, Message{ .dht_delete_resp = .{ .ok = ok } }) catch {};
            },
            .dht_delete_resp => {
                // 在 sendAndWait 中处理
            },
            .dht_replicate => |body| {
                // 副本存储：不检查权限，信任主节点
                const perm = Permission.fromU8(body.permission);
                _ = self.store.put(body.key, body.value, body.owner, perm) catch |err| {
                    std.debug.print("[store] dht_replicate 失败: {}\n", .{err});
                    self.reply(from, Message{ .dht_replicate_resp = .{ .ok = false } }) catch {};
                    return;
                };
                self.reply(from, Message{ .dht_replicate_resp = .{ .ok = true } }) catch {};
            },
            .dht_replicate_resp => {
                // 在 sendAndWait 中处理
            },
        }
    }

    /// 判断目标 IP 是否为私网/回环地址（用于 proxy 模式下区分 LAN/WAN 流量）
    fn isPrivateTarget(addr: u32) bool {
        // addr 来自 std.net.Address.in.sa.addr，始终是网络字节序
        // 转为主机字节序后取前两个八位组判断
        const host = std.mem.bigToNative(u32, addr);
        const first = @as(u8, @truncate(host >> 24));
        const second = @as(u8, @truncate(host >> 16));
        return first == 10 or first == 127 or (first == 192 and second == 168) or (first == 172 and second >= 16 and second <= 31);
    }

    /// 判断地址是否为 127.0.0.1（回环地址）
    fn isLocalhost(addr: std.net.Address) bool {
        const host = std.mem.bigToNative(u32, addr.in.sa.addr);
        return @as(u8, @truncate(host >> 24)) == 127;
    }

    /// 检查地址是否匹配 route_host:route_port（用于代理路由判断）
    fn addrMatchesRoute(self: *ChordNode, addr: std.net.Address) bool {
        if (self.proxy_route_host.len == 0 or self.proxy_route_port == 0) return false;
        if (addr.in.sa.port != std.mem.nativeToBig(u16, self.proxy_route_port)) return false;
        const parsed = std.net.Address.parseIp(self.proxy_route_host, 0) catch return false;
        return addr.in.sa.addr == parsed.in.sa.addr;
    }

    /// 跨网边界判定：自身通告地址为公网、目标为私网地址时，直连必然不可达
    /// （公网路由无法到达 192.168.x/10.x/172.16-31.x，TCP 会阻塞在 SYN 黑洞上）
    fn directUnreachable(self: ChordNode, target_host: []const u8) bool {
        return !isPrivateIP(self.own_host) and isPrivateIP(target_host);
    }

    fn reply(self: *ChordNode, to: std.net.Address, msg: Message) !void {
        if (self.proxy_enabled) {
            // 与 sendAndWait 保持一致的代理路由逻辑
            const should_proxy = if (self.proxy_route_host.len > 0 and self.proxy_route_port > 0)
                self.addrMatchesRoute(to)
            else
                // 无 route_host: 所有流量走代理，但排除本地回环（127.0.0.1 的回复直接 UDP）
                !isLocalhost(to);
            if (should_proxy) {
                const data = try msg.encode(self.alloc);
                defer self.alloc.free(data);
                var buf: [65536]u8 = undefined;
                _ = proxy.sendViaProxy(
                    self.alloc,
                    self.proxy_transport,
                    self.proxy_remote_host,
                    self.proxy_remote_port,
                    self.proxy_remote_path,
                    to.in.sa.addr,
                    to.in.sa.port,
                    data,
                    &buf,
                    5000,
                ) catch {};
                return;
            }
        }
        return self.replyDirect(to, msg);
    }

    fn replyDirect(self: *ChordNode, to: std.net.Address, msg: Message) !void {
        const data = try msg.encode(self.alloc);
        defer self.alloc.free(data);
        try self.socket.sendTo(to, data);
    }

    /// 发送消息并等待指定类型的响应（带超时）
    /// 只接受 expected_type 类型的消息作为有效响应，忽略其他消息（防止其他节点的消息干扰）
    /// 传输优先级：self-target → TCP → relay → WebSocket proxy → UDP
    pub fn sendAndWait(self: *ChordNode, msg: Message, expected_type: MsgType, target: NodeAddr, timeout_ms: u64) !Message {
        // ═══ 1. Self-target optimization: handle locally to avoid loopback UDP issue ═══
        // 只有当 host:port + 节点 ID 都匹配才算 self-target
        // NAT 后的多节点共享同一公网 IP，但 ID 不同→走 relay/UDP 通道
        if (target.id == self.own_id and std.mem.eql(u8, target.host, self.own_host) and target.port == self.own_port) {
            switch (msg) {
                .ping => return Message{ .pong = {} },
                .get_predecessor => {
                    const pred = self.routing.predecessor;
                    return Message{ .get_predecessor_resp = .{
                        .node_id = if (pred) |p| p.id else null,
                        .node_addr = if (pred) |p| p.host else "",
                        .node_port = if (pred) |p| p.port else 0,
                        .node_tcp_port = if (pred) |p| p.tcp_port else 0,
                    } };
                },
                .find_successor => |body| {
                    const succ = self.routing.findSuccessor(body.target);
                    return Message{ .find_successor_resp = .{
                        .node_id = succ.id,
                        .node_addr = succ.host,
                        .node_port = succ.port,
                        .node_tcp_port = succ.tcp_port,
                    } };
                },
                .notify => |body| {
                    const candidate = NodeAddr{ .id = body.node_id, .host = body.node_addr, .port = body.node_port, .tcp_port = body.node_tcp_port };
                    std.debug.print("[chord] self-target notify from id={s} host={s}:{d} tcp={d}\n", .{
                        ring.idToHex(body.node_id), candidate.host, candidate.port, candidate.tcp_port,
                    });
                    self.routing.notifyCandidate(candidate);
                    return Message{ .notify_ok = {} };
                },
                .dht_get => |body| {
                    if (self.store.get(body.key)) |entry| {
                        return Message{ .dht_get_resp = .{
                            .found = true,
                            .key = entry.key,
                            .value = entry.value,
                            .owner = entry.owner,
                            .permission = @intFromEnum(entry.permission),
                            .version = entry.version,
                            .timestamp = entry.timestamp,
                        } };
                    } else {
                        return Message{ .dht_get_resp = .{
                            .found = false,
                            .key = body.key,
                            .value = "",
                            .owner = "",
                            .permission = 0,
                            .version = 0,
                            .timestamp = 0,
                        } };
                    }
                },
                .dht_put => |body| {
                    const perm = Permission.fromU8(body.permission);
                    _ = self.store.put(body.key, body.value, body.owner, perm) catch {
                        return Message{ .dht_put_resp = .{ .ok = false, .version = 0 } };
                    };
                    if (self.store.get(body.key)) |entry| {
                        self.replication_mgr.enqueue(&entry) catch {};
                    }
                    return Message{ .dht_put_resp = .{ .ok = true, .version = self.store.get(body.key).?.version } };
                },
                .dht_delete => |body| {
                    const ok = self.store.delete(body.key);
                    return Message{ .dht_delete_resp = .{ .ok = ok } };
                },
                .get_identity => {
                    return Message{ .identity_resp = .{
                        .node_id = self.own_id,
                        .node_addr = self.own_host,
                        .node_port = self.own_port,
                        .node_tcp_port = self.advertiseTcpPort(),
                    } };
                },
                inline else => {},
            }
        }

        // ═══ 2. TCP 直接传输路径（最低延迟，性能最优）═══
        // 跨网边界保护：公网节点发往私网地址必然不可达（SYN 黑洞会阻塞），跳过直连
        if (self.transport_mode != .udp and target.tcp_port > 0 and !self.directUnreachable(target.host)) {
            const encoded = try msg.encode(self.alloc);
            defer self.alloc.free(encoded);
            var buf: [65536]u8 = undefined;
            if (TcpTransport.sendAndWait(target.host, target.tcp_port, encoded, &buf, timeout_ms)) |resp_len| {
                const resp = try Message.decode(buf[0..resp_len], self.msg_arena.allocator());
                const tag_matches = switch (resp) {
                    inline else => |_, tag| tag == expected_type,
                };
                if (!tag_matches) {
                    std.debug.print("[chord] TCP: 期望={s}, 收到={s}\n", .{ @tagName(expected_type), @tagName(resp) });
                    return error.ProxyWrongType;
                }
                std.debug.print("[chord] TCP 成功 → {s}:{d}\n", .{ target.host, target.tcp_port });
                return resp;
            } else |err| {
                std.debug.print("[chord] TCP 失败 {s}:{d}: {}, fallback\n", .{ target.host, target.tcp_port, err });
                // TCP 失败，fall through 到 relay/UDP
            }
        }

        // ═══ 3. 原生 TCP Relay 路径（适合外网节点间通信）═══
        // Encrypted relay path (ED25519 auth, NodeID routing)
        if (self.encrypted_relay) |client| {
            // 走 relay 的两种情况：
            //   a) 目标是公网地址（原始逻辑）
            //   b) 自身通告公网 + 目标私网：跨网边界，直连不可达，按 NodeID 经 relay 转发
            if (!isPrivateIP(target.host) or self.directUnreachable(target.host)) {
                const encoded = try msg.encode(self.alloc);
                defer self.alloc.free(encoded);
                var buf: [65536]u8 = undefined;
                const target_node_id = ring.idToBytes(target.id);
                var resp_len: usize = 0;
                if (client.sendRequest(target_node_id, encoded, &buf, timeout_ms)) |len| {
                    resp_len = len;
                } else |err| {
                    std.debug.print("[chord] encrypted relay send err: {}\n", .{err});
                    if (self.transport_mode == .tcp) return error.ProxyFailed;
                }
                if (resp_len > 0) {
                    const resp = try Message.decode(buf[0..resp_len], self.msg_arena.allocator());
                    const tag_matches = switch (resp) {
                        inline else => |_, tag| tag == expected_type,
                    };
                    if (!tag_matches) {
                        std.debug.print("[chord] encrypted relay: expected={s}, got={s}\n", .{ @tagName(expected_type), @tagName(resp) });
                        return error.ProxyWrongType;
                    }
                    std.debug.print("[chord] encrypted relay ok -> {s}\n", .{ring.idToHex(target.id)});
                    return resp;
                }
            }
        }

        relay_blk: {
            if (self.relay_client) |client| {
                // 加密中继获批后，不再使用原生 relay（防止双客户端冲突）
                if (self.relay_service_approved) break :relay_blk;
                // 中继协议仅支持 IPv4（路由键使用 u32 IP 地址）
                if (std.mem.indexOfScalar(u8, target.host, ':') != null) {
                    std.debug.print("[chord] relay 跳过（目标 {s} 为 IPv6，中继协议不支持）\n", .{target.host});
                    if (self.transport_mode == .tcp) return error.ProxyFailed;
                    break :relay_blk;
                }
                // 跳过内网 IP（直接 UDP 更快，relay 路由表也不会有内网节点）
                if (isPrivateIP(target.host)) {
                    break :relay_blk;
                }
                const encoded = try msg.encode(self.alloc);
                defer self.alloc.free(encoded);
                const target_addr = std.net.Address.parseIp(target.host, target.port) catch |err| {
                    std.debug.print("[chord] relay 地址解析失败: {s} ({})\n", .{ target.host, err });
                    return error.InvalidAddress;
                };
                var buf: [65536]u8 = undefined;
                const resp_len = client.sendRequest(
                    std.mem.nativeToBig(u32, target_addr.in.sa.addr),
                    target.port,
                    encoded,
                    &buf,
                    timeout_ms,
                ) catch |err| {
                    std.debug.print("[chord] relay send err: {}\n", .{err});
                    if (self.transport_mode == .tcp) return error.ProxyFailed;
                    // dual mode: TCP 已尝试并失败，relay 也失败 → fall through to UDP
                    break :relay_blk;
                };
                std.debug.print("[chord] relay resp raw: {s}\n", .{buf[0..@min(resp_len, @as(usize, 512))]});
                const resp = try Message.decode(buf[0..resp_len], self.msg_arena.allocator());
                const tag_matches = switch (resp) {
                    inline else => |_, tag| tag == expected_type,
                };
                if (!tag_matches) {
                    std.debug.print("[chord] relay: 期望={s}, 收到={s}\n", .{ @tagName(expected_type), @tagName(resp) });
                    return error.ProxyWrongType;
                }
                return resp;
            }
        }

        // ═══ 3b. TCP 兜底（relay 通道不稳定时，目标支持 TCP 则直接连接）═══
        // 跨网边界保护：公网→私网直连同样跳过
        if (target.tcp_port > 0 and !self.directUnreachable(target.host)) {
            const encoded = try msg.encode(self.alloc);
            defer self.alloc.free(encoded);
            var buf: [65536]u8 = undefined;
            if (TcpTransport.sendAndWait(target.host, target.tcp_port, encoded, &buf, timeout_ms)) |resp_len| {
                const resp = try Message.decode(buf[0..resp_len], self.msg_arena.allocator());
                const tag_matches = switch (resp) {
                    inline else => |_, tag| tag == expected_type,
                };
                if (!tag_matches) {
                    std.debug.print("[chord] TCP fallback: 期望={s}, 收到={s}\n", .{ @tagName(expected_type), @tagName(resp) });
                    return error.ProxyWrongType;
                }
                std.debug.print("[chord] TCP fallback 成功 → {s}:{d}\n", .{ target.host, target.tcp_port });
                return resp;
            } else |err| {
                std.debug.print("[chord] TCP fallback 失败 {s}:{d}: {}\n", .{ target.host, target.tcp_port, err });
            }
        }

        // ═══ 4. WebSocket 代理路径（旧版代理兼容）═══
        if (self.proxy_enabled) {
            const should_proxy = if (self.proxy_route_host.len > 0 and self.proxy_route_port > 0)
                std.mem.eql(u8, target.host, self.proxy_route_host) and target.port == self.proxy_route_port
            else
                !std.mem.eql(u8, target.host, "127.0.0.1") and !std.mem.eql(u8, target.host, self.own_host);

            if (should_proxy) {
                const target_addr = std.net.Address.parseIp(target.host, target.port) catch |err| {
                    std.debug.print("[chord] 代理地址解析失败: {s} ({})\n", .{ target.host, err });
                    return error.InvalidAddress;
                };

                const encoded = try msg.encode(self.alloc);
                defer self.alloc.free(encoded);

                var buf: [65536]u8 = undefined;
                const resp_len = proxy.sendViaProxy(
                    self.alloc,
                    self.proxy_transport,
                    self.proxy_remote_host,
                    self.proxy_remote_port,
                    self.proxy_remote_path,
                    target_addr.in.sa.addr,
                    target.port, // 网络字节序
                    encoded,
                    &buf,
                    timeout_ms,
                ) catch |err| {
                    std.debug.print("[chord] proxy send err: {}\n", .{err});
                    return error.ProxyFailed;
                };
                const resp = try Message.decode(buf[0..resp_len], self.msg_arena.allocator());
                const tag_matches = switch (resp) {
                    inline else => |_, tag| tag == expected_type,
                };
                if (!tag_matches) {
                    std.debug.print("[chord] proxy: 期望={s}, 收到={s}, 重试\n", .{ @tagName(expected_type), @tagName(resp) });
                    return error.ProxyWrongType;
                }
                return resp;
            }
        }

        // ═══ 5. UDP 传输路径（兜底）═══
        const target_addr = std.net.Address.parseIp(target.host, target.port) catch |err| {
            std.debug.print("[chord] 地址解析失败 {}: {s}\n", .{ err, target.host });
            return error.InvalidAddress;
        };

        const data = try msg.encode(self.alloc);
        defer self.alloc.free(data);
        try self.socket.sendTo(target_addr, data);

        // 等待响应（非阻塞轮询）
        const deadline = timestamp() + @as(i64, @intCast(timeout_ms));
        while (timestamp() < deadline) {
            var buf: [65535]u8 = undefined;
            const result = self.socket.recvFrom(&buf) catch |err| switch (err) {
                error.WouldBlock => {
                    std.time.sleep(10 * std.time.ns_per_ms);
                    continue;
                },
                else => |e| return e,
            };
            const resp = Message.decode(buf[0..result.n], self.msg_arena.allocator()) catch continue;
            // 检查消息类型是否匹配（过滤其他节点的干扰消息）
            const tag_matches = switch (resp) {
                inline else => |_, tag| tag == expected_type,
            };
            if (!tag_matches) {
                // 处理非期望消息防止并发 stabilize 互相丢失
                self.handleMessage(resp, result.addr);
                continue;
            }
            return resp;
        }
        return error.Timeout;
    }

    // ═══════════════════════════════════════════════
    // Chord 维护协议
    // ═══════════════════════════════════════════════

    /// 在 successor 失效时，从备份列表、finger 表和前驱中寻找替代节点
    fn findAlternativeSuccessor(self: *ChordNode, dead_succ: NodeAddr) ?NodeAddr {
        // 1. 从备份后继列表检查（O(1) 切换，无需网络开销大扫描）
        const backups = self.routing.allReachableSuccessors();
        for (backups) |maybe_bak| {
            const bak = maybe_bak orelse continue;
            if (bak.id == dead_succ.id or bak.id == self.own_id) continue;
            const ping_bak = self.sendAndWait(Message{ .ping = {} }, .pong, bak, 3000);
            if (ping_bak) |_| {
                std.debug.print("[chord] findAlternative: 备份后继 {s}:{d} 存活\n", .{ ring.idToHex(bak.id), bak.port });
                // 从列表中移除死节点，将备份提升为主续
                _ = self.routing.removeSuccessor(dead_succ.id);
                return bak;
            } else |_| {
                std.debug.print("[chord] findAlternative: 备份后继 {s}:{d} 无响应, 移除\n", .{ ring.idToHex(bak.id), bak.port });
                _ = self.routing.removeSuccessor(bak.id);
            }
        }

        // 2. 从 finger 表扫描（finger[0] 范围最小，最可能负责这段区间）
        for (self.routing.fingers) |finger| {
            const node = finger.node orelse continue;
            // 跳过死节点与自身：自身"存活"是平凡成立的，把自己选为后继会制造
            // 无法自愈的孤立自环（finger 表中含自身条目时尤其致命）
            if (node.id == dead_succ.id or node.id == self.own_id) continue;
            // ping 验证存活
            const ping_result = self.sendAndWait(Message{ .ping = {} }, .pong, node, 3000);
            if (ping_result) |_| {
                std.debug.print("[chord] findAlternative: finger 节点 {s}:{d} 存活\n", .{ ring.idToHex(node.id), node.port });
                return node;
            } else |_| continue;
        }
        // 3. 尝试前驱
        if (self.routing.predecessor) |pred| {
            if (pred.id != dead_succ.id and pred.id != self.own_id) {
                const ping_pred = self.sendAndWait(Message{ .ping = {} }, .pong, pred, 3000);
                if (ping_pred) |_| {
                    std.debug.print("[chord] findAlternative: 前驱 {s}:{d} 存活\n", .{ ring.idToHex(pred.id), pred.port });
                    return pred;
                } else |_| {}
            }
        }
        return null;
    }

    /// 兜底：使用 Bootstrap 模块联系种子节点重新加入环
    /// 支持多地址顺序重试 + 指数退避
    fn tryBootstrapFallback(self: *ChordNode) bool {
        if (self.bootstrap_addrs.len == 0) return false;

        const client = bootstrap_mod.Client{
            .sendFn = chordNodeBootstrapSend,
            .ctx = @ptrCast(self),
        };
        const result = client.findSuccessor(self.own_id, self.bootstrap_addrs, .{}) catch |err| {
            std.debug.print("[chord] tryBootstrap: 所有 {d} 个 Bootstrap 节点均失败: {}\n", .{ self.bootstrap_addrs.len, err });
            return false;
        };
        // 全量重连：清空备份后继列表
        self.routing.backup_successors = .{ null, null };

        // 自环检测：Bootstrap 返回了本机 ID，说明该节点的路由表仍指向我们
        // （如重启后残留的 finger 表项）。改用 Bootstrap 节点自身作为后继
        // 以打破无限循环。通过 get_identity 获取引导节点的真实 Chord ID。
        if (result.successor.id == self.own_id) {
            std.debug.print("[chord] tryBootstrap: 自环检测，查询引导节点 {s}:{d} 真实 ID\n", .{
                result.used_addr.host, result.used_addr.port,
            });
            // 向引导节点发送 get_identity 获取其真实 NodeId
            const id_resp = self.sendAndWait(Message{ .get_identity = {} }, .identity_resp, result.used_addr, 5000) catch |err| {
                std.debug.print("[chord] tryBootstrap: 查询引导节点 ID 失败: {}，使用配置地址\n", .{err});
                self.routing.setSuccessor(result.used_addr);
                return true;
            };
            switch (id_resp) {
                .identity_resp => |body| {
                    const real_addr = NodeAddr{
                        .id = body.node_id,
                        .host = body.node_addr,
                        .port = body.node_port,
                        .tcp_port = body.node_tcp_port,
                    };
                    self.routing.setSuccessor(real_addr);
                    std.debug.print("[chord] tryBootstrap: 引导节点真实 ID={s} 已设为后继\n", .{ring.idToHex(body.node_id)});
                },
                else => {
                    self.routing.setSuccessor(result.used_addr);
                },
            }
            return true;
        }

        self.routing.setSuccessor(result.successor);
        std.debug.print("[chord] tryBootstrap: 通过 {s}:{d} 找到后继 {s}:{d} tcp={d}\n", .{
            result.used_addr.host,             result.used_addr.port,
            ring.idToHex(result.successor.id), result.successor.port,
            result.successor.tcp_port,
        });
        return true;
    }

    /// Stabilize: 验证后继并通知
    fn doStabilize(self: *ChordNode) !void {
        const succ = self.routing.successor orelse {
            // 后继为空 -> 孤立节点(seed)，指向自身形成单节点环
            std.debug.print("[chord] stabilize: 孤立节点，设置自指后继\n", .{});
            self.routing.setSuccessor(.{
                .id = self.own_id,
                .host = self.own_host,
                .port = self.own_port,
                .tcp_port = self.advertiseTcpPort(),
            });
            return;
        };
        std.debug.print("[chord] stabilize: 后继={s}\n", .{ring.idToHex(succ.id)});

        // 询问后继的前驱
        const resp = self.sendAndWait(Message{ .get_predecessor = {} }, .get_predecessor_resp, succ, 5000) catch |err| {
            std.debug.print("[chord] stabilize: 联系后继失败 {}\n", .{err});
            // 尝试找替代后继
            if (self.findAlternativeSuccessor(succ)) |alt| {
                std.debug.print("[chord] stabilize: 切换到替代后继 {s}:{d}\n", .{ ring.idToHex(alt.id), alt.port });
                self.routing.setSuccessor(alt);
            } else if (self.tryBootstrapFallback()) {
                // 兜底：重新连接 Bootstrap 节点
                std.debug.print("[chord] stabilize: 通过 Bootstrap 成功重新加入\n", .{});
            } else {
                std.debug.print("[chord] stabilize: 未找到替代后继，保持当前后继\n", .{});
            }
            return;
        };

        switch (resp) {
            .get_predecessor_resp => |body| {
                if (body.node_id) |pred_id| {
                    const pred_addr = NodeAddr{ .id = pred_id, .host = body.node_addr, .port = body.node_port };
                    // 后继指向自己时，直接采用前驱作为后继（孤立节点发现新节点加入）
                    if (succ.id == self.own_id and pred_id != self.own_id) {
                        self.routing.setSuccessor(pred_addr);
                        std.debug.print("[chord] stabilize: 孤立节点检测到新节点，更新后继为 {s}\n", .{ring.idToHex(pred_id)});
                    } else if (pred_id != self.own_id and ring.between(pred_id, self.own_id, succ.id)) {
                        self.routing.setSuccessor(pred_addr);
                        std.debug.print("[chord] stabilize: 更新后继为 {s}\n", .{ring.idToHex(pred_id)});
                    }
                }
            },
            else => {},
        }

        // 兜底：后继仍是自己时尝试 Bootstrap 重新加入
        if (succ.id == self.own_id) {
            if (self.routing.successor) |cur| {
                if (cur.id == self.own_id) {
                    if (self.tryBootstrapFallback()) {
                        std.debug.print("[chord] stabilize: 孤立节点通过 Bootstrap 成功重新加入\n", .{});
                    }
                }
            }
        }

        // 通知后继（孤立自指后继不通知自己：self-notify 会把前驱毒化为自身，
        // 形成 between(own,own,own) 恒真的自环死锁，且 bootstrap 为空时无法自愈）
        const current_succ = self.routing.successor orelse return;
        if (current_succ.id == self.own_id) return;
        _ = self.sendAndWait(Message{ .notify = .{
            .node_id = self.own_id,
            .node_addr = self.own_host,
            .node_port = self.own_port,
            .node_tcp_port = self.advertiseTcpPort(),
        } }, .notify_ok, current_succ, 5000) catch |err| {
            std.debug.print("[chord] stabilize: notify 失败 {}\n", .{err});
            return;
        };
        std.debug.print("[chord] stabilize: notify 成功发送到 {s}\n", .{ring.idToHex(current_succ.id)});

        // 查询 successor 的 successor，填充备份列表
        if (current_succ.id != self.own_id) {
            const next_id = current_succ.id +% 1;
            const next_resp = self.sendAndWait(Message{ .find_successor = .{ .target = next_id } }, .find_successor_resp, current_succ, 3000) catch |err| {
                std.debug.print("[chord] stabilize: 查询后继的后继失败 {}\n", .{err});
                return;
            };
            switch (next_resp) {
                .find_successor_resp => |body| {
                    const backup = NodeAddr{ .id = body.node_id, .host = body.node_addr, .port = body.node_port, .tcp_port = body.node_tcp_port };
                    if (backup.id != self.own_id and backup.id != current_succ.id) {
                        self.routing.addBackupSuccessor(backup);
                        std.debug.print("[chord] stabilize: 添加备份后继 {s}:{d}\n", .{ ring.idToHex(backup.id), backup.port });
                    }
                },
                else => {},
            }
        }

        // 备份后继活性复检：离线后恢复的节点经此被环内节点主动找回。
        // （bootstrap 为空的节点返回后自身无法发起 join，只能由在环节点拉回。）
        self.reviveBackups();
    }

    /// 复检备份后继与 finger 表：离线后恢复的节点经此被环内节点主动找回。
    /// （bootstrap 为空的节点返回后自身无法发起 join，只能由在环节点拉回。）
    fn reviveBackups(self: *ChordNode) void {
        const cur_succ = self.routing.successor orelse return;
        if (cur_succ.id == self.own_id) return; // 孤立：无正确区间可判断
        // 候选：备份后继 + finger 表条目（去重，跳过自身/当前后继）
        var seen: [19]u160 = undefined;
        var seen_len: usize = 0;
        var finger_pings: usize = 0;
        const candidates = self.routing.allReachableSuccessors();
        for (candidates) |maybe_bak| {
            const bak = maybe_bak orelse continue;
            if (self.tryReviveOne(bak, cur_succ)) return;
            seen[seen_len] = bak.id;
            seen_len += 1;
        }
        for (self.routing.fingers) |finger| {
            const node = finger.node orelse continue;
            var dup = false;
            for (seen[0..seen_len]) |sid| {
                if (sid == node.id) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            if (self.tryReviveOne(node, cur_succ)) return;
            finger_pings += 1;
            if (finger_pings >= 8) break; // 每轮限量，避免大环下扫描过久
            if (seen_len < seen.len) {
                seen[seen_len] = node.id;
                seen_len += 1;
            }
        }
    }

    /// ping 单个候选：存活且按 ID 序应位于本节点与当前后继之间的，提升回后继。
    fn tryReviveOne(self: *ChordNode, bak: NodeAddr, cur_succ: NodeAddr) bool {
        if (bak.id == self.own_id or bak.id == cur_succ.id) return false;
        _ = self.sendAndWait(Message{ .ping = {} }, .pong, bak, 1500) catch return false;
        if (ring.between(bak.id, self.own_id, cur_succ.id)) {
            self.routing.setSuccessor(bak);
            std.debug.print("[chord] revive: 节点 {s} 存活且位置正确，提升为后继\n", .{ring.idToHex(bak.id)});
            return true; // 一轮只提升一个，其余下轮处理
        }
        return false;
    }

    /// 迭代查找 key_id 的负责节点：从本地估计出发，逐跳逼近，
    /// 直到被问节点给出权威应答（answer 满足 key_id ∈ (asked, answer]），最多 8 跳。
    pub fn locateKey(self: *ChordNode, key_id: NodeId) !NodeAddr {
        var current = self.routing.findSuccessor(key_id);
        var hops: u32 = 0;
        while (hops < 8) : (hops += 1) {
            const resp = try self.sendAndWait(.{
                .find_successor = .{ .target = key_id },
            }, .find_successor_resp, current, 5_000);

            const body = switch (resp) {
                .find_successor_resp => |b| b,
                else => return error.UnexpectedResponse,
            };
            const answer = NodeAddr{
                .id = body.node_id,
                .host = body.node_addr,
                .port = body.node_port,
                .tcp_port = body.node_tcp_port,
            };

            std.debug.print("[locate] hop={d} asked={s} answer={s}\n", .{
                hops,
                ring.idToHex(current.id)[0..8],
                ring.idToHex(answer.id)[0..8],
            });

            // 权威终止：answer 就是 asked 的直接后继且 key 在其负责区间，
            // 或 asked 自指（单节点环）
            if (answer.id == current.id or ring.between(key_id, current.id, answer.id)) {
                return answer;
            }
            current = answer;
        }
        return error.TooManyHops;
    }

    /// 修复 finger 表下一项
    fn doFixFingers(self: *ChordNode) !void {
        const node = self.routing.findSuccessor(self.routing.fingers[self.routing.next_finger].start);
        self.routing.fingers[self.routing.next_finger].node = node;
        std.debug.print("[chord] fix finger[{d}] → {s}\n", .{
            self.routing.next_finger,
            ring.idToHex(node.id),
        });
        self.routing.next_finger = (self.routing.next_finger + 1) % ring.M;
    }

    /// 检查前驱是否存活
    fn doCheckPredecessor(self: *ChordNode) !void {
        if (self.routing.predecessor) |pred| {
            const resp = self.sendAndWait(Message{ .ping = {} }, .pong, pred, 5000) catch {
                std.debug.print("[chord] 前驱 {s} 无响应, 清除\n", .{ring.idToHex(pred.id)});
                self.routing.predecessor = null;
                return;
            };
            _ = resp;
        }
    }

    /// 处理副本同步队列：向所有可达后继节点复制条目
    fn processReplication(self: *ChordNode) !void {
        // 每次 tick 最多处理一个条目的一步复制，避免阻塞
        const item = self.replication_mgr.next() orelse return;

        // 获取所有可达后继（主 + 备份，最多 3 个）
        const targets = self.routing.allReachableSuccessors();

        // 尝试向每个目标复制
        for (targets) |maybe_target| {
            if (self.replication_mgr.isCurrentDone()) break;
            const target = maybe_target orelse continue;
            if (target.id == self.own_id) continue;

            const replicate_msg = Message{ .dht_replicate = .{
                .key = item.key,
                .value = item.value,
                .owner = item.owner,
                .permission = item.permission,
                .version = item.version,
                .timestamp = item.timestamp,
            } };

            const result = self.sendAndWait(replicate_msg, .dht_replicate_resp, target, 3000);
            if (result) |resp| {
                _ = resp;
                std.debug.print("[store] 副本已复制到 {s}:{d}\n", .{ ring.idToHex(target.id), target.port });
                self.replication_mgr.markAttempted();
            } else |_| {
                std.debug.print("[store] 副本复制到 {s}:{d} 失败\n", .{ ring.idToHex(target.id), target.port });
            }
        }

        // 完成或跳过（无可用目标时也弹出）
        if (self.replication_mgr.isCurrentDone() or targets[0] == null) {
            self.replication_mgr.popFront();
        }
    }

    /// 打印路由状态
    pub fn printState(self: *ChordNode) void {
        std.debug.print("--- Chord 路由状态 ---\n", .{});
        std.debug.print("本机 ID:  {s}\n", .{ring.idToHex(self.own_id)});
        if (self.routing.predecessor) |p| {
            std.debug.print("前驱:     {s}:{d} (id={s})\n", .{ p.host, p.port, ring.idToHex(p.id) });
        } else {
            std.debug.print("前驱:     (无)\n", .{});
        }
        if (self.routing.successor) |s| {
            std.debug.print("后继:     {s}:{d} (id={s})\n", .{ s.host, s.port, ring.idToHex(s.id) });
        } else {
            std.debug.print("后继:     (无)\n", .{});
        }
        // 打印备份后继列表
        var backup_count: u8 = 0;
        for (&self.routing.backup_successors) |*slot| {
            if (slot.*) |b| {
                backup_count += 1;
                std.debug.print("  后继备{d}: {s}:{d} (id={s})\n", .{ backup_count, b.host, b.port, ring.idToHex(b.id) });
            }
        }
        std.debug.print("Finger 表: {d} 条目\n", .{ring.M});
        var count: usize = 0;
        for (self.routing.fingers, 0..) |f, i| {
            if (f.node) |n| {
                std.debug.print("  [{d:>3}] start={s}... → {s}\n", .{
                    i, ring.idToHex(f.start)[0..8], ring.idToHex(n.id)[0..8],
                });
                count += 1;
            }
        }
        if (count > 0) std.debug.print("  已填充 {d} 项\n", .{count});
        std.debug.print("DHT 存储: {d} 条目, {d} 待复制\n", .{ self.store.count(), self.replication_mgr.pendingCount() });
        std.debug.print("------------------------\n", .{});
    }

    /// 向目标节点申请加密中继服务
    /// 申请失败累计 3 次后标记 relay_external_available = false
    pub fn sendRelayServiceRequest(self: *ChordNode, target: NodeAddr) !void {
        if (self.relay_service_request_count >= 3) {
            std.debug.print("[chord] 加密中继申请已达上限(3次), 标记无外网中继\n", .{});
            self.relay_external_available = false;
            return;
        }

        const req_msg = Message{ .relay_service_req = .{
            .node_id = self.own_id,
            .node_addr = self.own_host,
            .node_port = self.own_port,
        } };

        self.relay_service_request_count += 1;
        std.debug.print("[chord] → relay_service_req to {s}:{d} (第{d}次)\n", .{
            target.host, target.port, self.relay_service_request_count,
        });

        const resp = self.sendAndWait(req_msg, .relay_service_resp, target, 10000) catch |err| {
            std.debug.print("[chord] relay_service_req 失败: {} (第{d}/3)\n", .{ err, self.relay_service_request_count });
            if (self.relay_service_request_count >= 3) {
                self.relay_external_available = false;
                std.debug.print("[chord] 3次申请均失败, 设置无外网中继, 仅内部环\n", .{});
            }
            return;
        };

        switch (resp) {
            .relay_service_resp => |body| {
                if (body.approved) {
                    self.relay_service_approved = true;
                    self.relay_service_request_count = 0;
                    std.debug.print("[chord] 加密中继申请获批", .{});
                    if (body.relay_host.len > 0) {
                        std.debug.print(": {s}:{d}", .{ body.relay_host, body.relay_port });
                    }
                    std.debug.print("\n", .{});
                    if (self.encrypted_relay) |erc| {
                        erc.resetExhausted();
                    }
                    // 关闭原生 relay 客户端，防止双客户端冲突
                    if (self.relay_client) |rc| {
                        rc.disable();
                        std.debug.print("[chord] 原生 relay 客户端已禁用\n", .{});
                    }
                    self.relay_external_available = true;
                } else {
                    std.debug.print("[chord] 加密中继申请被拒\n", .{});
                    if (self.relay_service_request_count >= 3) {
                        self.relay_external_available = false;
                    }
                }
            },
            else => {
                std.debug.print("[chord] relay_service_req 意外响应类型\n", .{});
                if (self.relay_service_request_count >= 3) {
                    self.relay_external_available = false;
                }
            },
        }
    }

    pub fn deinit(self: *ChordNode) void {
        // 关闭 TCP 监听
        self.stopTcpListener();
        // 保存 DHT 存储
        self.store.save() catch |err| {
            std.debug.print("[store] 持久化失败: {}\n", .{err});
        };
        self.store.deinit();
        self.replication_mgr.deinit();
        // 释放引导节点列表（main.zig 通过 toOwnedSlice 构建并转入此处）
        if (self.bootstrap_addrs.len > 0) self.alloc.free(self.bootstrap_addrs);
        if (self.own_pk_hex.len > 0) self.alloc.free(self.own_pk_hex);
        self.msg_arena.deinit();
        self.socket.close();
    }
};
