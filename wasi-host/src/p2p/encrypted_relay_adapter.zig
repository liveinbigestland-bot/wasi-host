///
/// 包装 relay/client.RelayClient，为 ChordNode.sendAndWait() 提供
/// 多路复用的同步请求/响应模式（v3, TCP-only）。
///
/// readerLoop 是唯一操作 TCP fd 的线程（poll 单线程事件循环）：
///   - 响应帧（FLAG_RESPONSE）：按 req_id 找到挂起调用并唤醒；
///   - 请求帧：经本地 TCP 注入 Chord 节点，响应以同一 req_id 回写；
///   - POLLOUT：pump client outbox（外部线程只入队，绝不直接写 fd）。
/// 多请求可同时在途，互不串扰。
const std = @import("std");
const posix = std.posix;
const logging = @import("logging");
const log = logging.log;

const relay_client = @import("../relay/client.zig");
const NodeID = @import("../relay/registry.zig").NodeID;
const TcpTransport = @import("transport/tcp.zig").TcpTransport;

pub const RelayAddr = relay_client.RelayAddr;

pub const EncryptedRelayConfig = struct {
    enabled: bool = false,
    relays: []const RelayAddr = &.{},
    use_tcp: bool = true,
    heartbeat_interval_ms: u64 = 25_000,
    timeout_ms: u64 = 5_000,
    listen_port: u16 = 20808,
    /// 入站请求注入本地 Chord TCP 监听器的地址（默认 loopback）
    inject_host: []const u8 = "127.0.0.1",
    /// 入站请求注入端口（0 = 用 listen_port）
    inject_port: u16 = 0,
};

/// 单个在途请求：reader 按 req_id 填充响应并 set event
const PendingCall = struct {
    event: std.Thread.ResetEvent = .{},
    data: [65536]u8 = undefined,
    len: usize = 0,
};

pub const EncryptedRelayAdapter = struct {
    alloc: std.mem.Allocator,
    config: EncryptedRelayConfig,
    node_id: [20]u8,
    secret_key: [32]u8,
    public_key: [32]u8,

    client: relay_client.RelayClient,
    connected: bool,

    consecutive_failures: u32 = 0,
    last_backoff_end_ms: i64 = 0,

    relay_index: usize = 0,
    attempts_on_relay: u32 = 0,
    relay_switch_threshold: u32 = 3,
    relays_exhausted: bool = false,

    connect_mutex: std.Thread.Mutex = .{},

    calls: std.AutoHashMap(u32, *PendingCall),
    calls_mutex: std.Thread.Mutex = .{},
    next_req_id: u32,

    pub fn init(alloc: std.mem.Allocator, config: EncryptedRelayConfig, node_id: [20]u8, secret_key: [32]u8, public_key: [32]u8) !EncryptedRelayAdapter {
        const client_config = relay_client.ClientConfig{
            .relays = config.relays,
            .node_id = node_id,
            .secret_key = secret_key,
            .public_key = public_key,
            .use_tcp = config.use_tcp,
            .timeout_ms = config.timeout_ms,
            .heartbeat_interval_ms = config.heartbeat_interval_ms,
        };

        return EncryptedRelayAdapter{
            .alloc = alloc,
            .config = config,
            .node_id = node_id,
            .secret_key = secret_key,
            .public_key = public_key,
            .client = try relay_client.RelayClient.init(alloc, client_config),
            .connected = false,
            .calls = std.AutoHashMap(u32, *PendingCall).init(alloc),
            .next_req_id = std.crypto.random.int(u32),
        };
    }

    pub fn deinit(self: *EncryptedRelayAdapter) void {
        self.calls_mutex.lock();
        var it = self.calls.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.event.set();
            self.alloc.destroy(entry.value_ptr.*);
        }
        self.calls.clearRetainingCapacity();
        self.calls_mutex.unlock();
        self.calls.deinit();
        self.client.deinit();
    }

    pub fn resetExhausted(self: *EncryptedRelayAdapter) void {
        self.relays_exhausted = false;
        self.relay_index = 0;
        self.attempts_on_relay = 0;
        self.consecutive_failures = 0;
        self.connected = false;
        log.info("[encrypted_relay] 已重置 exhausted 状态", .{});
    }

    pub fn connect(self: *EncryptedRelayAdapter) !void {
        if (self.connected) return;
        try self.client.connectAndRegister();
        self.connected = true;
        self.consecutive_failures = 0;
    }

    /// 多路复用发送请求并等待响应
    pub fn sendRequest(self: *EncryptedRelayAdapter, target_id: [20]u8, data: []const u8, resp_buf: []u8, timeout_ms: u64) !usize {
        try self.ensureConnected();

        const call = try self.alloc.create(PendingCall);
        call.* = .{};
        const req_id = blk: {
            self.calls_mutex.lock();
            defer self.calls_mutex.unlock();
            const id = self.next_req_id;
            self.next_req_id +%= 1;
            try self.calls.put(id, call);
            break :blk id;
        };

        self.client.sendData(target_id, req_id, 0, data) catch |err| {
            self.removeCall(req_id, call);
            return err;
        };

        const signaled = blk: {
            call.event.timedWait(timeout_ms * std.time.ns_per_ms) catch break :blk false;
            break :blk true;
        };

        if (!signaled) {
            self.removeCall(req_id, call);
            self.consecutive_failures += 1;
            return error.Timeout;
        }

        // 必须先从 call 拷贝响应，再 removeCall（removeCall 会 destroy call，
        // 否则此处为释放后使用，响应恰好到达时段错误）
        self.consecutive_failures = 0;
        const copy_len = @min(call.len, resp_buf.len);
        @memcpy(resp_buf[0..copy_len], call.data[0..copy_len]);
        self.removeCall(req_id, call);
        return copy_len;
    }

    fn removeCall(self: *EncryptedRelayAdapter, req_id: u32, call: *PendingCall) void {
        self.calls_mutex.lock();
        defer self.calls_mutex.unlock();
        if (self.calls.fetchRemove(req_id)) |kv| {
            self.alloc.destroy(kv.value);
        } else {
            self.alloc.destroy(call);
        }
    }

    pub fn startReaderLoop(self: *EncryptedRelayAdapter) !std.Thread {
        return try std.Thread.spawn(.{}, readerLoopFn, .{self});
    }

    fn ensureConnected(self: *EncryptedRelayAdapter) !void {
        if (self.connected) return;
        self.connect_mutex.lock();
        defer self.connect_mutex.unlock();
        if (self.connected) return;
        try self.client.connectAndRegister();
        self.connected = true;
    }
};

/// 此时间内无入站字节：NAT 映射可能静默失效，强制重连
const dead_peer_ms: i64 = 10_000;

fn readerLoopFn(adapter: *EncryptedRelayAdapter) void {
    var rs = relay_client.ReadStream.init();
    var io_buf: [16384]u8 = undefined;
    var consecutive_fails: u32 = 0;
    var last_read_ms = std.time.milliTimestamp();

    while (true) {
        if (adapter.relays_exhausted) {
            log.info("[encrypted_relay/reader] 所有中继不可用, reader 退出", .{});
            return;
        }

        const want_out = adapter.client.hasPendingWrites();
        var pfds = [_]posix.pollfd{.{
            .fd = adapter.client.fd,
            .events = posix.POLL.IN | (if (want_out) posix.POLL.OUT else @as(i16, 0)),
            .revents = 0,
        }};
        const poll_rc = posix.poll(&pfds, 2000) catch {
            if (!handleDisconnect(adapter, &consecutive_fails)) return;
            rs = relay_client.ReadStream.init();
            last_read_ms = std.time.milliTimestamp();
            continue;
        };

        if (poll_rc == 0) {
            // poll 空闲：发心跳，检查僵死
            adapter.client.sendPing() catch {};
            const now = std.time.milliTimestamp();
            if (now - last_read_ms <= dead_peer_ms) {
                consecutive_fails = 0;
                continue;
            }
            log.warn("[encrypted_relay/reader] {}ms 无入站，判定连接僵死，强制重连", .{now - last_read_ms});
            if (!handleDisconnect(adapter, &consecutive_fails)) return;
            rs = relay_client.ReadStream.init();
            last_read_ms = std.time.milliTimestamp();
            continue;
        }

        const rev = pfds[0].revents;
        var failed = false;
        if ((rev & (posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
            failed = true;
        }
        // HUP 但仍有 IN：先读完再说
        if ((rev & posix.POLL.HUP) != 0 and (rev & posix.POLL.IN) == 0) {
            failed = true;
        }

        if (!failed and (rev & posix.POLL.IN) != 0) {
            var got_any = false;
            while (true) {
                const n = posix.recv(adapter.client.fd, &io_buf, 0) catch |err| switch (err) {
                    error.WouldBlock => break,
                    else => {
                        failed = true;
                        break;
                    },
                };
                if (n == 0) {
                    failed = true;
                    break;
                }
                rs.append(io_buf[0..n]) catch {
                    failed = true;
                    break;
                };
                got_any = true;
            }

            if (got_any) {
                consecutive_fails = 0;
                last_read_ms = std.time.milliTimestamp();
                while (rs.nextFrame()) |frame_const| {
                    processFrame(adapter, frame_const);
                    rs.consume(frame_const.len);
                }
            }
        }

        if (!failed and (rev & posix.POLL.OUT) != 0) {
            adapter.client.pumpWritable() catch {
                failed = true;
            };
        }

        if (failed) {
            if (!handleDisconnect(adapter, &consecutive_fails)) return;
            rs = relay_client.ReadStream.init();
            last_read_ms = std.time.milliTimestamp();
        }
    }
}

fn processFrame(adapter: *EncryptedRelayAdapter, frame: []const u8) void {
    if (frame.len < relay_client.FRAME_HEADER_LEN) return;

    if (frame[0] == relay_client.TYPE_CTRL) {
        const body = frame[relay_client.FRAME_HEADER_LEN..];
        if (body.len >= 1 and body[0] == relay_client.CTRL_PING) {
            adapter.client.sendPong() catch {};
        }
        return;
    }

    if (frame[0] != relay_client.TYPE_DATA) return;
    if (frame.len < relay_client.FRAME_HEADER_LEN + relay_client.DATA_BODY_HEADER) return;

    const req_id = std.mem.readInt(u32, frame[3..7], .big);
    const flags = frame[7];
    var peer_id: NodeID = undefined;
    @memcpy(&peer_id, frame[8..28]);
    const payload = frame[relay_client.FRAME_HEADER_LEN + relay_client.DPAYLOAD_OFFSET ..];

    if (flags & relay_client.FLAG_RESPONSE != 0) {
        adapter.calls_mutex.lock();
        if (adapter.calls.get(req_id)) |c| {
            c.len = @min(payload.len, c.data.len);
            @memcpy(c.data[0..c.len], payload[0..c.len]);
            c.event.set();
        }
        adapter.calls_mutex.unlock();
    } else {
        dispatchInject(adapter, req_id, peer_id, payload);
    }
}

/// 异步注入任务：payload 为调用方复制的独立副本
const InjectJob = struct {
    adapter: *EncryptedRelayAdapter,
    req_id: u32,
    peer_id: NodeID,
    payload: []u8,
};

fn injectWorker(job: *InjectJob) void {
    const adapter = job.adapter;
    defer {
        adapter.alloc.free(job.payload);
        adapter.alloc.destroy(job);
    }
    handleIncomingRequest(adapter, job.req_id, &job.peer_id, job.payload);
}

/// reader 是唯一读 fd 的线程，绝不能被最长 5s 的本地 sendAndWait 卡住：
/// 否则其他 pending 响应无人读取（连锁超时）、outbox 无法 pump（本端
/// 响应迟到 → 对端超时）。复制 payload 后交给短命工作线程，reader
/// 立即回到事件循环。
fn dispatchInject(adapter: *EncryptedRelayAdapter, req_id: u32, peer_id: NodeID, payload: []const u8) void {
    const payload_copy = adapter.alloc.dupe(u8, payload) catch return;
    const job = adapter.alloc.create(InjectJob) catch {
        adapter.alloc.free(payload_copy);
        return;
    };
    job.* = .{ .adapter = adapter, .req_id = req_id, .peer_id = peer_id, .payload = payload_copy };
    const t = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, injectWorker, .{job}) catch {
        adapter.alloc.free(job.payload);
        adapter.alloc.destroy(job);
        return;
    };
    t.detach();
}

/// 入站请求经本地 TCP 注入 Chord 节点，响应以同 req_id 回写
fn handleIncomingRequest(adapter: *EncryptedRelayAdapter, req_id: u32, peer_id: *const NodeID, payload: []const u8) void {
    const inject_port = if (adapter.config.inject_port > 0) adapter.config.inject_port else adapter.config.listen_port;
    var resp_buf: [65536]u8 = undefined;
    const resp_n = TcpTransport.sendAndWait(
        adapter.config.inject_host,
        inject_port,
        payload,
        &resp_buf,
        5000,
    ) catch {
        // 注入失败也回写空响应：上游收到完整帧后立即进入 fallback，
        // 不必空等满超时（与 tcp.zig 的 UDP 快速失败语义对齐）
        adapter.client.sendData(peer_id.*, req_id, relay_client.FLAG_RESPONSE, &.{}) catch {};
        return;
    };

    adapter.client.sendData(peer_id.*, req_id, relay_client.FLAG_RESPONSE, resp_buf[0..resp_n]) catch {};
}

/// 断连处理：标记离线 → relay 轮换 → backoff → 重连。
/// 返回 false = reader 应退出（仅当未配置中继或被显式标记 exhausted）。
/// 单中继场景绝不永久放弃：relay 重启期间节点靠指数退避循环重连。
fn handleDisconnect(adapter: *EncryptedRelayAdapter, consecutive_fails: *u32) bool {
    adapter.connected = false;
    adapter.client.clearOutbox();

    if (adapter.config.relays.len == 0 or adapter.relays_exhausted) return false;

    var attempt: u32 = 0;
    while (true) {
        consecutive_fails.* += 1;

        // 每 relay_switch_threshold 次失败轮换一个中继（取模循环，不永久放弃）
        if (attempt > 0 and attempt % adapter.relay_switch_threshold == 0) {
            adapter.relay_index = (adapter.relay_index + 1) % adapter.config.relays.len;
            log.info("[encrypted_relay/reader] 切换到中继[{}]", .{adapter.relay_index});
        }

        const shift: u6 = @intCast(@min(consecutive_fails.*, @as(u32, 6)));
        const backoff_ms: u64 = @min(@as(u64, 1000) << shift, @as(u64, 60000));
        log.info("[encrypted_relay/reader] 断开, {}ms 后重试#{}", .{ backoff_ms, consecutive_fails.* });
        std.time.sleep(backoff_ms * std.time.ns_per_ms);

        if (readerConnectLocked(adapter)) {
            consecutive_fails.* = 0;
            adapter.attempts_on_relay = 0;
            log.info("[encrypted_relay/reader] 重连成功", .{});
            return true;
        }
        attempt += 1;
    }
}

fn readerConnectLocked(adapter: *EncryptedRelayAdapter) bool {
    adapter.connect_mutex.lock();
    defer adapter.connect_mutex.unlock();
    if (adapter.connected) {
        return true;
    }
    adapter.client.connectTo(adapter.relay_index) catch {
        return false;
    };
    adapter.client.register() catch {
        return false;
    };
    adapter.connected = true;
    return true;
}
