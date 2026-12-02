/// Encrypted Relay Server (v3, TCP-only) — 入口模块
///
/// 单 TCP 端口监听，NodeID 注册 + ED25519 鉴权 + 密文透传。
///
/// ## 设计要点（对应 8 条原则）
///
/// 1. 节点身份 = NodeID（公钥 SHA1），与网络地址无关；
/// 2. 每个连接独立线程 + 独立会话；
/// 3. 注册表：active 主表 NodeID→Session（路由只查它）；
///    pending 表 fd→Session（握手中，未鉴权不影响任何在环会话）；
/// 4. 数据帧按目标 NodeID 路由，req_id/flags 原样透传；
/// 5. 相同 NodeID 新连接必须鉴权，然后锁内原子替换旧会话；
/// 6. req_id 区分并发请求，单连接多路复用；
/// 7. 所有注册表操作在 mutex 内；
/// 8. 任意入站帧刷新活动时间，超时会话被回收。
///
/// ## 线程模型
///
/// 每个连接线程用非阻塞 poll 单线程处理收发：入站帧经路由入目标会话
/// outbox，由目标连接自己的线程在 POLLOUT 时发出。绝无跨线程写同一 fd
/// （Windows Winsock 会死锁）。
const std = @import("std");
const posix = std.posix;
const builtin = @import("builtin");

const proto = @import("client.zig");
const Registry = @import("registry.zig").Registry;
const NodeID = @import("registry.zig").NodeID;
const Auth = @import("auth.zig").Auth;
const fwd_mod = @import("forwarder.zig");
const Forwarder = fwd_mod.Forwarder;

/// posix.close() 在 Zig 0.14 对意外 errno 会 unreachable，容错版本。
fn safeClose(fd: posix.socket_t) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.syscall3(.close, @intCast(@as(isize, @intCast(fd))), 0, 0);
    } else if (builtin.os.tag == .windows) {
        // 直接调用 ws2_32：std.os.windows.closesocket 会把 WSAENOTSOCK
        // 映射为 error.Unexpected
        _ = std.os.windows.ws2_32.closesocket(fd);
    } else {
        std.posix.close(fd);
    }
}

/// 容错 shutdown：Windows 上 std.posix.shutdown 对 WSAENOTSOCK 直接
/// unreachable（catch 不到），fd 可能已被其他路径关闭。
fn safeShutdown(fd: posix.socket_t) void {
    if (builtin.os.tag == .windows) {
        _ = std.os.windows.ws2_32.shutdown(fd, std.os.windows.ws2_32.SD_BOTH);
    } else if (builtin.os.tag == .linux) {
        _ = std.os.linux.shutdown(fd, 2); // SHUT_RDWR
    } else {
        posix.shutdown(fd, .both) catch {};
    }
}

const MAX_BUF: usize = 65538;

pub const RelayConfig = struct {
    listen_host: []const u8 = "0.0.0.0",
    listen_host_owned: ?[]u8 = null,
    listen_port: u16 = 20809,
    max_sessions: u32 = 1000,
    heartbeat_timeout_ms: u64 = 60_000,
    max_packets_per_second: u32 = 1000,
    max_packet_size: usize = MAX_BUF,
    reap_interval_ms: u64 = 10_000,
    /// 连接线程 poll 周期：跨线程入队 outbox 后最迟此时被感知
    io_poll_ms: i32 = 100,
};

pub const RelayServer = struct {
    config: RelayConfig,
    alloc: std.mem.Allocator,
    tcp_listen_fd: posix.socket_t,
    registry: Registry,
    forwarder: Forwarder,
    running: bool,
    stopped: bool,
    accept_thread: ?std.Thread = null,
    reap_thread: ?std.Thread = null,

    pub fn init(alloc: std.mem.Allocator, config: RelayConfig) !RelayServer {
        const tcp_fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        errdefer safeClose(tcp_fd);
        const reuse: u32 = 1;
        _ = posix.setsockopt(tcp_fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&reuse)) catch {};
        const addr = try std.net.Address.parseIp(config.listen_host, config.listen_port);
        try posix.bind(tcp_fd, &addr.any, addr.getOsSockLen());
        try posix.listen(tcp_fd, 128);

        return RelayServer{
            .config = config,
            .alloc = alloc,
            .tcp_listen_fd = tcp_fd,
            .registry = Registry.init(alloc, .{
                .max_sessions = config.max_sessions,
                .heartbeat_timeout_ms = config.heartbeat_timeout_ms,
                .max_packets_per_second = config.max_packets_per_second,
            }),
            .forwarder = Forwarder.init(alloc, .{ .max_frame_size = config.max_packet_size }),
            .running = false,
            .stopped = false,
        };
    }

    pub fn deinit(self: *RelayServer) void {
        self.stop();
        self.forwarder.deinit();
        self.registry.deinit();
    }

    pub fn run(self: *RelayServer) !void {
        self.running = true;
        var a: std.net.Address = undefined;
        var l: posix.socklen_t = @sizeOf(std.net.Address);
        posix.getsockname(self.tcp_listen_fd, &a.any, &l) catch {};
        std.debug.print("[relay2] v3 加密中继已启动 :{d} (TCP)\n", .{a.getPort()});

        self.accept_thread = try std.Thread.spawn(.{}, tcpAcceptLoop, .{self});
        self.reap_thread = try std.Thread.spawn(.{}, reapLoop, .{self});

        while (self.running) std.time.sleep(1 * std.time.ns_per_s);
    }

    pub fn stop(self: *RelayServer) void {
        self.running = false;
        if (!self.stopped) {
            self.stopped = true;
            // shutdown 让阻塞中的 poll/accept 立即醒来（Windows 上仅 close
            // 不会中断另一线程内阻塞的 accept）
            safeShutdown(self.tcp_listen_fd);
            safeClose(self.tcp_listen_fd);
        }
        if (self.accept_thread) |t| {
            t.join();
            self.accept_thread = null;
        }
        if (self.reap_thread) |t| {
            t.join();
            self.reap_thread = null;
        }
    }

    fn tcpAcceptLoop(self: *RelayServer) void {
        while (self.running) {
            // 不直接阻塞 accept：Windows 上 close 另一线程阻塞中的监听
            // socket 不会唤醒 accept，导致 stop()/进程退出永久挂死。
            var pfd = [_]posix.pollfd{.{
                .fd = self.tcp_listen_fd,
                .events = posix.POLL.IN,
                .revents = 0,
            }};
            const pr = posix.poll(&pfd, 200) catch continue;
            if (pr == 0 or (pfd[0].revents & posix.POLL.IN) == 0) continue;

            var client_addr: std.net.Address = undefined;
            var addr_len: posix.socklen_t = @sizeOf(std.net.Address);
            const fd = posix.accept(self.tcp_listen_fd, &client_addr.any, &addr_len, 0) catch continue;
            const thread = std.Thread.spawn(.{}, handleTCPConnection, .{ self, fd, client_addr }) catch {
                safeClose(fd);
                continue;
            };
            thread.detach();
        }
    }

    fn sendCtrlBlocking(fd: posix.socket_t, ctrl_type: u8, payload: []const u8) void {
        var buf: [256]u8 = undefined;
        const n = proto.encodeCtrl(&buf, ctrl_type, payload) catch return;
        sendAll(fd, buf[0..n]) catch {};
    }

    fn reject(fd: posix.socket_t, code: u8) void {
        sendCtrlBlocking(fd, proto.CTRL_ERROR, &.{code});
    }

    fn mapBeginError(err: anyerror) u8 {
        return switch (err) {
            error.BadIdentity => proto.ERR_BAD_IDENTITY,
            error.AlreadyPending, error.UnexpectedState => proto.ERR_ALREADY_PENDING,
            error.SessionLimitReached => proto.ERR_SESSION_LIMIT,
            else => proto.ERR_SESSION_LIMIT,
        };
    }

    fn reapLoop(self: *RelayServer) void {
        while (self.running) {
            // 分片睡眠，保证 stop() 时 200ms 内退出
            var waited_ms: u64 = 0;
            while (self.running and waited_ms < self.config.reap_interval_ms) {
                const remaining_ms: u64 = self.config.reap_interval_ms - waited_ms;
                const step_ms: u64 = if (remaining_ms < 200) remaining_ms else 200;
                std.time.sleep(step_ms * std.time.ns_per_ms);
                waited_ms += step_ms;
            }
            if (!self.running) break;
            const reaped = self.registry.reapExpired();
            if (reaped > 0) {
                std.debug.print("[relay2] 回收超时会话 {d} 个\n", .{reaped});
            }
        }
    }

    /// 单个 TCP 连接生命周期：阻塞握手 → 非阻塞 poll 事件循环。
    fn handleTCPConnection(self: *RelayServer, fd: posix.socket_t, addr: std.net.Address) void {
        defer safeClose(fd);

        var node_id: NodeID = undefined;
        var authenticated = false;
        defer if (authenticated) self.registry.unregisterIfFdMatches(node_id, fd);

        // ── 1. 阻塞握手（8s 超时） ──
        setRecvTimeout(fd, 8000) catch {};

        var reg_body: [64]u8 = undefined;
        const reg_len = readBlockingFrame(fd, &reg_body) catch return;
        if (reg_len != 54 or reg_body[0] != proto.CTRL_REGISTER or reg_body[1] != proto.PROTO_VERSION) {
            reject(fd, proto.ERR_BAD_VERSION);
            return;
        }
        @memcpy(&node_id, reg_body[2..22]);
        var pk: [32]u8 = undefined;
        @memcpy(&pk, reg_body[22..54]);

        const pending_session = self.registry.beginRegister(node_id, addr, pk, fd) catch |err| {
            reject(fd, mapBeginError(err));
            return;
        };
        const challenge = pending_session.challenge orelse {
            reject(fd, proto.ERR_BAD_IDENTITY);
            return;
        };
        sendCtrlBlocking(fd, proto.CTRL_CHALLENGE, &challenge);

        var auth_body: [128]u8 = undefined;
        const auth_len = readBlockingFrame(fd, &auth_body) catch {
            self.registry.dropPending(fd);
            return;
        };
        if (auth_len != 85 or auth_body[0] != proto.CTRL_AUTH) {
            self.registry.dropPending(fd);
            reject(fd, proto.ERR_BAD_IDENTITY);
            return;
        }
        var claimed_id: NodeID = undefined;
        @memcpy(&claimed_id, auth_body[1..21]);
        var sig: [64]u8 = undefined;
        @memcpy(&sig, auth_body[21..85]);
        if (!std.mem.eql(u8, &claimed_id, &node_id) or
            !Auth.verifySignature(pk, &challenge, sig))
        {
            self.registry.dropPending(fd);
            reject(fd, proto.ERR_BAD_IDENTITY);
            return;
        }

        const replaced_fd = self.registry.commitPending(fd) catch {
            self.registry.dropPending(fd);
            reject(fd, proto.ERR_BAD_IDENTITY);
            return;
        };
        sendCtrlBlocking(fd, proto.CTRL_AUTH_OK, &.{0});
        authenticated = true;

        if (replaced_fd) |old_fd| {
            // posix.shutdown 在 Linux/Windows 对失效 fd 走 unreachable，必须用容错版本
            safeShutdown(old_fd);
        }

        // ── 2. 非阻塞 poll 事件循环 ──
        setNonblocking(fd) catch return;
        var rs = proto.ReadStream.init();
        var io_buf: [16384]u8 = undefined;

        while (self.running) {
            const has_out = self.registry.sessionHasOutbox(fd);
            var pfds = [_]posix.pollfd{.{
                .fd = fd,
                .events = posix.POLL.IN | (if (has_out) posix.POLL.OUT else @as(i16, 0)),
                .revents = 0,
            }};
            const poll_rc = posix.poll(&pfds, self.config.io_poll_ms) catch {
                break;
            };
            if (poll_rc == 0) continue;
            const rev = pfds[0].revents;

            if ((rev & (posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
                break;
            }

            if ((rev & posix.POLL.IN) != 0) {
                while (true) {
                    const n = posix.recv(fd, &io_buf, 0) catch |err| switch (err) {
                        error.WouldBlock => break,
                        error.ConnectionResetByPeer => {
                            return;
                        },
                        else => {
                            return;
                        },
                    };
                    if (n == 0) {
                        return;
                    }
                    rs.append(io_buf[0..n]) catch {
                        return;
                    };
                }

                while (rs.nextFrame()) |frame_const| {
                    const frame = @constCast(frame_const);
                    defer rs.consume(frame.len);

                    // 任意入站帧都证明连接存活，刷新回收计时
                    self.registry.touch(node_id);

                    if (frame[0] == proto.TYPE_CTRL) {
                        const body = frame[proto.FRAME_HEADER_LEN..];
                        if (body.len >= 1 and body[0] == proto.CTRL_PING) {
                            sendPong(fd);
                        }
                    } else if (frame[0] == proto.TYPE_DATA) {
                        self.forwarder.route(&self.registry, node_id, frame) catch |err| {
                            switch (err) {
                                error.TargetOffline, error.CannotSelfRoute, error.RateLimited => {},
                                else => std.debug.print("[relay2] route error: {}\n", .{err}),
                            }
                        };
                    }
                }
            }

            if ((rev & posix.POLL.OUT) != 0) {
                self.registry.pumpOutbox(fd) catch {
                    break;
                };
            }

            // POLL.HUP 且数据已排空：nextFrame 无帧时下次 poll 仍 HUP，
            // recv 会返回 0 退出；此处若 HUP 且无 outbox 待发则退。
            if ((rev & posix.POLL.HUP) != 0 and !self.registry.sessionHasOutbox(fd)) {
                // 可能缓冲里还有帧；给 IN 一轮处理，recv 会在下一轮返回 0。
            }
        }
    }
};

fn sendPong(fd: posix.socket_t) void {
    var buf: [4]u8 = undefined;
    const n = proto.encodeCtrl(&buf, proto.CTRL_PONG, &.{}) catch return;
    _ = posix.send(fd, buf[0..n], 0) catch {};
}

fn sendAll(fd: posix.socket_t, buf: []const u8) !void {
    var sent: usize = 0;
    while (sent < buf.len) {
        const n = posix.send(fd, buf[sent..], 0) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        sent += n;
    }
}

fn readBlockingFrame(fd: posix.socket_t, body_out: []u8) !usize {
    var head: [proto.FRAME_HEADER_LEN]u8 = undefined;
    try recvAll(fd, &head);
    const body_len = std.mem.readInt(u16, head[1..3], .big);
    if (body_len > body_out.len) return error.FrameTooLarge;
    try recvAll(fd, body_out[0..body_len]);
    return body_len;
}

fn recvAll(fd: posix.socket_t, buf: []u8) !void {
    var got: usize = 0;
    while (got < buf.len) {
        const n = posix.recv(fd, buf[got..], 0) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        got += n;
    }
}

fn setRecvTimeout(fd: posix.socket_t, ms: u32) !void {
    if (builtin.os.tag == .windows) {
        const v: u32 = ms;
        try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&v));
    } else {
        const tv = posix.timeval{
            .sec = @intCast(ms / 1000),
            .usec = @intCast((ms % 1000) * 1000),
        };
        try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
    }
}

fn setNonblocking(fd: posix.socket_t) !void {
    if (builtin.os.tag == .windows) {
        var nonblock: u32 = 1;
        const rc = std.os.windows.ws2_32.ioctlsocket(fd, std.os.windows.ws2_32.FIONBIO, &nonblock);
        if (rc != 0) return error.IoctlFailed;
    } else {
        const fl = std.os.linux.fcntl(fd, std.os.linux.F.GETFL, 0);
        _ = std.os.linux.fcntl(fd, std.os.linux.F.SETFL, fl | @as(usize, std.os.linux.SOCK.NONBLOCK));
    }
}

// ── 可执行入口 ──

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    var config = RelayConfig{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--port") or std.mem.eql(u8, a, "-p")) {
            i += 1;
            if (i < args.len) config.listen_port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.startsWith(u8, a, "--port=")) {
            config.listen_port = try std.fmt.parseInt(u16, a["--port=".len..], 10);
        } else if (std.mem.eql(u8, a, "--host")) {
            i += 1;
            if (i < args.len) config.listen_host = args[i];
        }
    }

    var server = try RelayServer.init(alloc, config);
    defer server.deinit();

    try server.run();
}

// ── 端到端集成测试：真实 TCP loopback（回归跨线程写同 socket 死锁） ──

const Ed25519 = std.crypto.sign.Ed25519;

const TestPending = struct {
    event: std.Thread.ResetEvent = .{},
    data: [4096]u8 = undefined,
    len: usize = 0,
};

const TestPeer = struct {
    alloc: std.mem.Allocator,
    client: proto.RelayClient,
    id: NodeID,
    echo: bool,
    running: bool = true,
    calls: std.AutoHashMap(u32, *TestPending),
    mutex: std.Thread.Mutex = .{},
    next_req: u32 = 1,
    thread: std.Thread,

    fn spawn(alloc: std.mem.Allocator, port: u16, echo: bool) !*TestPeer {
        var seed: [32]u8 = undefined;
        std.crypto.random.bytes(&seed);
        const kp = try Ed25519.KeyPair.generateDeterministic(seed);
        var id: NodeID = undefined;
        std.crypto.hash.Sha1.hash(&kp.public_key.bytes, &id, .{});

        var relay_storage: [1]proto.RelayAddr = .{
            .{ .host = "127.0.0.1", .port = port },
        };

        const cc = proto.ClientConfig{
            .relays = &relay_storage,
            .node_id = id,
            .secret_key = seed,
            .public_key = kp.public_key.bytes,
            .use_tcp = true,
            .timeout_ms = 3000,
        };
        const peer = try alloc.create(TestPeer);
        peer.* = .{
            .alloc = alloc,
            .client = try proto.RelayClient.init(alloc, cc),
            .id = id,
            .echo = echo,
            .calls = std.AutoHashMap(u32, *TestPending).init(alloc),
            .thread = undefined,
        };
        try peer.client.connectAndRegister();
        peer.thread = try std.Thread.spawn(.{}, peerLoop, .{peer});
        return peer;
    }

    fn shutdown(self: *TestPeer) void {
        self.running = false;
        self.thread.join();
        var it = self.calls.iterator();
        while (it.next()) |e| self.alloc.destroy(e.value_ptr.*);
        self.calls.deinit();
        self.client.deinit();
        self.alloc.destroy(self);
    }

    /// 同步请求：入队 DATA → 等待响应
    fn request(self: *TestPeer, target: NodeID, payload: []const u8) !usize {
        const pc = try self.alloc.create(TestPending);
        pc.* = .{};
        const req_id = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const id = self.next_req;
            self.next_req +%= 1;
            try self.calls.put(id, pc);
            break :blk id;
        };
        try self.client.sendData(target, req_id, 0, payload);

        pc.event.timedWait(5 * std.time.ns_per_s) catch {
            return error.Timeout;
        };
        const len = pc.len;
        self.mutex.lock();
        _ = self.calls.remove(req_id);
        self.mutex.unlock();
        self.alloc.destroy(pc);
        return len;
    }
};

fn peerLoop(peer: *TestPeer) void {
    setNonblocking(peer.client.fd) catch return;
    var rs = proto.ReadStream.init();
    var io: [16384]u8 = undefined;

    while (peer.running) {
        const want_out = peer.client.hasPendingWrites();
        var pfds = [_]posix.pollfd{.{
            .fd = peer.client.fd,
            .events = posix.POLL.IN | (if (want_out) posix.POLL.OUT else @as(i16, 0)),
            .revents = 0,
        }};
        _ = posix.poll(&pfds, 10) catch break;
        const rev = pfds[0].revents;
        if (rev == 0) continue;

        if ((rev & posix.POLL.IN) != 0) {
            while (true) {
                const n = posix.recv(peer.client.fd, &io, 0) catch break;
                if (n == 0) return;
                rs.append(io[0..n]) catch return;
            }
            while (rs.nextFrame()) |frame_const| {
                defer rs.consume(frame_const.len);
                if (frame_const[0] != proto.TYPE_DATA) continue;
                if (frame_const.len < proto.FRAME_HEADER_LEN + proto.DATA_BODY_HEADER) continue;

                const req_id = std.mem.readInt(u32, frame_const[3..7], .big);
                const flags = frame_const[7];
                var from: NodeID = undefined;
                @memcpy(&from, frame_const[8..28]);
                const payload = frame_const[28..];

                if (flags & proto.FLAG_RESPONSE != 0) {
                    peer.mutex.lock();
                    if (peer.calls.get(req_id)) |pc| {
                        pc.len = @min(payload.len, pc.data.len);
                        @memcpy(pc.data[0..pc.len], payload[0..pc.len]);
                        pc.event.set();
                    }
                    peer.mutex.unlock();
                } else if (peer.echo) {
                    peer.client.sendData(from, req_id, proto.FLAG_RESPONSE, payload) catch {};
                }
            }
        }

        if ((rev & posix.POLL.OUT) != 0) {
            peer.client.pumpWritable() catch return;
        }
    }
}

test "e2e: 经真实 TCP 中继 200 次请求/响应，跨连接转发无死锁" {
    const alloc = std.testing.allocator;

    var server = try RelayServer.init(alloc, .{
        .listen_host = "127.0.0.1",
        .listen_port = 21301,
        .heartbeat_timeout_ms = 10_000,
        .io_poll_ms = 10,
    });
    defer server.deinit();
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *RelayServer) void {
            s.run() catch {};
        }
    }.run, .{&server});
    std.time.sleep(200 * std.time.ns_per_ms);
    // 任一步骤失败都要先停服并 join，避免后台线程残留导致测试进程挂死
    errdefer {
        server.stop();
        srv_thread.join();
    }

    const peer_b = try TestPeer.spawn(alloc, 21301, true);
    defer peer_b.shutdown();
    const peer_a = try TestPeer.spawn(alloc, 21301, false);
    defer peer_a.shutdown();

    var payload: [64]u8 = undefined;
    var round: usize = 0;
    while (round < 200) : (round += 1) {
        std.crypto.random.bytes(&payload);
        const n = try peer_a.request(peer_b.id, &payload);
        try std.testing.expectEqual(payload.len, n);
    }

    server.stop();
    srv_thread.join();
}
