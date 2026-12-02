/// Encrypted Relay Client / 协议层 (v3, TCP-only)
///
/// ## v3 帧格式（带长度前缀，支持 TCP 流切帧）
///
///   帧:   [type:1][len:2 BE][body:len]
///   DATA body: [req_id:4][flags:1][id:20][payload]
///   CTRL body: [ctrl_type:1][ctrl_payload]
///
/// 中继转发时仅把 DATA body 的 id 字段在 target/sender 间改写，
/// len/req_id/flags/payload 原样不动。
///
/// ## 线程模型
///
/// 同一 socket 的 send/recv 绝不能跨线程并发（Windows Winsock 会死锁）。
/// 所有写入统一走 outbox，由该连接自己的事件循环线程在 POLLOUT 时
/// pumpWritable() 发送；外部线程只调用 sendData/sendPing 入队。
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const crypto = std.crypto;

const Ed25519 = crypto.sign.Ed25519;
const NodeID = @import("registry.zig").NodeID;

/// 跨平台无效套接字值
const invalid_socket: posix.socket_t = if (builtin.os.tag == .windows)
    @ptrFromInt(@as(usize, std.math.maxInt(usize)))
else
    @as(posix.socket_t, -1);

// ── 协议常量 ──

pub const PROTO_VERSION: u8 = 3;

pub const TYPE_CTRL: u8 = 0x00;
pub const TYPE_DATA: u8 = 0x01;

/// 帧头：type + len
pub const FRAME_HEADER_LEN: usize = 3;
pub const MAX_BODY: usize = 65535;

// DATA body 布局
pub const DREQID_OFFSET: usize = 0;
pub const DFLAGS_OFFSET: usize = 4;
pub const DID_OFFSET: usize = 5;
pub const DPAYLOAD_OFFSET: usize = 25;
pub const DATA_BODY_HEADER: usize = 25;
pub const MAX_PAYLOAD: usize = MAX_BODY - DATA_BODY_HEADER;

/// DATA 帧中 id 字段相对帧首的偏移（转发改写用）
pub const FRAME_DID_OFFSET: usize = FRAME_HEADER_LEN + DID_OFFSET;

// CTRL 类型
pub const CTRL_REGISTER: u8 = 0x01;
pub const CTRL_CHALLENGE: u8 = 0x02;
pub const CTRL_AUTH: u8 = 0x03;
pub const CTRL_AUTH_OK: u8 = 0x04;
pub const CTRL_AUTH_FAIL: u8 = 0x05;
pub const CTRL_PING: u8 = 0x06;
pub const CTRL_PONG: u8 = 0x07;
pub const CTRL_ERROR: u8 = 0x08;

/// CTRL_ERROR 错误码
pub const ERR_BAD_IDENTITY: u8 = 1;
pub const ERR_ALREADY_PENDING: u8 = 2;
pub const ERR_BAD_VERSION: u8 = 3;
pub const ERR_SESSION_LIMIT: u8 = 4;

/// DATA 标志位
pub const FLAG_RESPONSE: u8 = 0x01;
pub const FLAG_ONEWAY: u8 = 0x02;

// ── 配置 ──

pub const RelayAddr = struct {
    host: []const u8,
    port: u16,
};

pub const ClientConfig = struct {
    relays: []const RelayAddr,
    node_id: NodeID,
    secret_key: [32]u8,
    public_key: [32]u8,
    /// 已废弃：v3 仅支持 TCP，字段保留避免破坏既有配置装配
    use_tcp: bool = true,
    timeout_ms: u64 = 5000,
    heartbeat_interval_ms: u64 = 25_000,
};

// ── TCP 流切帧缓冲 ──

pub const ReadStream = struct {
    buf: [MAX_BODY + FRAME_HEADER_LEN]u8 = undefined,
    len: usize = 0,

    pub fn init() ReadStream {
        return .{};
    }

    /// 追加 recv 到的字节
    pub fn append(self: *ReadStream, data: []const u8) !void {
        if (self.len + data.len > self.buf.len) return error.FrameTooLarge;
        @memcpy(self.buf[self.len .. self.len + data.len], data);
        self.len += data.len;
    }

    /// 若缓冲中有完整帧，返回帧切片（含帧头）；否则 null。
    pub fn nextFrame(self: *ReadStream) ?[]const u8 {
        if (self.len < FRAME_HEADER_LEN) return null;
        const body_len = std.mem.readInt(u16, self.buf[1..3], .big);
        const total = FRAME_HEADER_LEN + @as(usize, body_len);
        if (self.len < total) return null;
        return self.buf[0..total];
    }

    /// 消费一帧，剩余字节前移
    pub fn consume(self: *ReadStream, frame_len: usize) void {
        if (frame_len >= self.len) {
            self.len = 0;
            return;
        }
        std.mem.copyForwards(u8, self.buf[0 .. self.len - frame_len], self.buf[frame_len..self.len]);
        self.len -= frame_len;
    }
};

// ── 帧编码 ──

/// 构造 DATA 帧到 buf，返回帧总长。
pub fn encodeData(buf: []u8, req_id: u32, flags: u8, id: NodeID, payload: []const u8) !usize {
    const body_len = DATA_BODY_HEADER + payload.len;
    if (body_len > MAX_BODY) return error.PayloadTooLarge;
    if (buf.len < FRAME_HEADER_LEN + body_len) return error.BufferTooSmall;
    buf[0] = TYPE_DATA;
    std.mem.writeInt(u16, buf[1..3], @intCast(body_len), .big);
    std.mem.writeInt(u32, buf[FRAME_HEADER_LEN .. FRAME_HEADER_LEN + 4], req_id, .big);
    buf[FRAME_HEADER_LEN + DFLAGS_OFFSET] = flags;
    @memcpy(buf[FRAME_DID_OFFSET..][0..20], &id);
    @memcpy(buf[FRAME_HEADER_LEN + DPAYLOAD_OFFSET ..][0..payload.len], payload);
    return FRAME_HEADER_LEN + body_len;
}

/// 构造 CTRL 帧到 buf。
pub fn encodeCtrl(buf: []u8, ctrl_type: u8, ctrl_payload: []const u8) !usize {
    const body_len = 1 + ctrl_payload.len;
    if (body_len > MAX_BODY) return error.PayloadTooLarge;
    if (buf.len < FRAME_HEADER_LEN + body_len) return error.BufferTooSmall;
    buf[0] = TYPE_CTRL;
    std.mem.writeInt(u16, buf[1..3], @intCast(body_len), .big);
    buf[FRAME_HEADER_LEN] = ctrl_type;
    @memcpy(buf[FRAME_HEADER_LEN + 1 .. FRAME_HEADER_LEN + body_len], ctrl_payload);
    return FRAME_HEADER_LEN + body_len;
}

// ── Relay Client ──

pub const RelayClient = struct {
    alloc: std.mem.Allocator,
    config: ClientConfig,

    fd: posix.socket_t,
    relay_addr: std.net.Address,
    current_relay_index: usize,
    registered: bool,

    /// 待发帧队列（每帧独立堆分配）
    outbox: std.ArrayList([]u8),
    outbox_mutex: std.Thread.Mutex = .{},
    /// 队头帧已发送偏移（部分写）
    head_sent: usize = 0,

    pub fn init(alloc: std.mem.Allocator, config: ClientConfig) !RelayClient {
        if (config.relays.len == 0) return error.NoRelaysConfigured;
        return RelayClient{
            .alloc = alloc,
            .config = config,
            .fd = invalid_socket,
            .relay_addr = undefined,
            .current_relay_index = 0,
            .registered = false,
            .outbox = std.ArrayList([]u8).init(alloc),
        };
    }

    pub fn deinit(self: *RelayClient) void {
        for (self.outbox.items) |f| self.alloc.free(f);
        self.outbox.deinit();
        if (self.fd != invalid_socket) posix.close(self.fd);
    }

    /// 连接主中继，失败自动尝试备用
    pub fn connect(self: *RelayClient) !void {
        for (self.config.relays, 0..) |relay, i| {
            const addr = resolveRelay(self.alloc, relay) catch continue;
            const fd = connectTCP(addr, @intCast(self.config.timeout_ms)) catch continue;
            // 与 connectTo 一致：替换 fd 前必须关闭旧连接，否则竞态重连时
            // （ensureConnected 与 reader 的 handleDisconnect 并发）泄漏 fd，
            // 在对端 FIN 后堆积为 CLOSE-WAIT。
            if (self.fd != invalid_socket) {
                posix.close(self.fd);
                self.fd = invalid_socket;
            }
            self.fd = fd;
            self.relay_addr = addr;
            self.current_relay_index = i;
            return;
        }
        return error.AllRelaysFailed;
    }

    /// 连接到指定索引中继（重连用）
    pub fn connectTo(self: *RelayClient, index: usize) !void {
        if (index >= self.config.relays.len) return error.AllRelaysFailed;
        if (self.fd != invalid_socket) {
            posix.close(self.fd);
            self.fd = invalid_socket;
        }
        const relay = self.config.relays[index];
        const addr = resolveRelay(self.alloc, relay) catch return error.AllRelaysFailed;
        const fd = connectTCP(addr, @intCast(self.config.timeout_ms)) catch return error.AllRelaysFailed;
        self.fd = fd;
        self.relay_addr = addr;
        self.current_relay_index = index;
        self.registered = false;
    }

    // ── 握手（事件循环启动前，单线程阻塞执行）──

    pub fn register(self: *RelayClient) !void {
        try self.sendRegister();
        const challenge = try self.recvChallenge();
        try self.sendAuth(challenge);
        try self.waitAuthResult();
        self.registered = true;
    }

    pub fn connectAndRegister(self: *RelayClient) !void {
        try self.connect();
        try self.register();
    }

    fn sendRegister(self: *RelayClient) !void {
        var body: [1 + 1 + 20 + 32]u8 = undefined;
        body[0] = CTRL_REGISTER;
        body[1] = PROTO_VERSION;
        @memcpy(body[2..22], &self.config.node_id);
        @memcpy(body[22..54], &self.config.public_key);
        var frame: [FRAME_HEADER_LEN + body.len]u8 = undefined;
        const n = try encodeCtrl(&frame, CTRL_REGISTER, body[1..]);
        _ = n;
        try sendAll(self.fd, &frame);
    }

    fn recvChallenge(self: *RelayClient) ![32]u8 {
        const frame = try recvFrameBlocking(self.alloc, self.fd);
        defer self.alloc.free(frame);
        if (frame[0] != TYPE_CTRL) return error.UnexpectedResponse;
        const body = frame[FRAME_HEADER_LEN..];
        if (body[0] == CTRL_ERROR) return mapCtrlError(body[1]);
        if (body[0] != CTRL_CHALLENGE or body.len < 33) return error.UnexpectedResponse;
        var challenge: [32]u8 = undefined;
        @memcpy(&challenge, body[1..33]);
        return challenge;
    }

    fn sendAuth(self: *RelayClient, challenge: [32]u8) !void {
        const key_pair = try Ed25519.KeyPair.generateDeterministic(self.config.secret_key);
        const sig = try key_pair.sign(&challenge, null);
        var body: [1 + 20 + 64]u8 = undefined;
        body[0] = CTRL_AUTH;
        @memcpy(body[1..21], &self.config.node_id);
        @memcpy(body[21..85], &sig.toBytes());
        var frame: [FRAME_HEADER_LEN + body.len]u8 = undefined;
        _ = try encodeCtrl(&frame, CTRL_AUTH, body[1..]);
        try sendAll(self.fd, &frame);
    }

    fn waitAuthResult(self: *RelayClient) !void {
        const frame = try recvFrameBlocking(self.alloc, self.fd);
        defer self.alloc.free(frame);
        if (frame[0] != TYPE_CTRL) return error.UnexpectedResponse;
        const body = frame[FRAME_HEADER_LEN..];
        if (body[0] == CTRL_AUTH_OK) return;
        if (body[0] == CTRL_AUTH_FAIL) return error.AuthenticationFailed;
        if (body[0] == CTRL_ERROR) return mapCtrlError(body[1]);
        return error.UnexpectedResponse;
    }

    // ── 运行时写入（外部线程仅入队）──

    pub fn sendData(self: *RelayClient, target_id: NodeID, req_id: u32, flags: u8, payload: []const u8) !void {
        var frame_buf: [FRAME_HEADER_LEN + DATA_BODY_HEADER + MAX_PAYLOAD]u8 = undefined;
        const total = try encodeData(&frame_buf, req_id, flags, target_id, payload);
        try self.enqueueRaw(frame_buf[0..total]);
    }

    pub fn sendPing(self: *RelayClient) !void {
        var body: [1 + 20]u8 = undefined;
        body[0] = CTRL_PING;
        @memcpy(body[1..21], &self.config.node_id);
        var frame: [FRAME_HEADER_LEN + body.len]u8 = undefined;
        _ = try encodeCtrl(&frame, CTRL_PING, body[1..]);
        try self.enqueueRaw(&frame);
    }

    pub fn sendPong(self: *RelayClient) !void {
        var frame: [FRAME_HEADER_LEN + 1]u8 = undefined;
        _ = try encodeCtrl(&frame, CTRL_PONG, &.{});
        try self.enqueueRaw(&frame);
    }

    fn enqueueRaw(self: *RelayClient, frame: []const u8) !void {
        const copy = try self.alloc.dupe(u8, frame);
        errdefer self.alloc.free(copy);
        self.outbox_mutex.lock();
        defer self.outbox_mutex.unlock();
        try self.outbox.append(copy);
    }

    pub fn hasPendingWrites(self: *RelayClient) bool {
        self.outbox_mutex.lock();
        defer self.outbox_mutex.unlock();
        return self.outbox.items.len > 0;
    }

    /// 事件循环在 POLLOUT 时调用：尽量发送 outbox，非阻塞。
    pub fn pumpWritable(self: *RelayClient) !void {
        self.outbox_mutex.lock();
        defer self.outbox_mutex.unlock();
        while (self.outbox.items.len > 0) {
            const frame = self.outbox.items[0];
            const n = posix.send(self.fd, frame[self.head_sent..], 0) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return err,
            };
            if (n == 0) return error.ConnectionClosed;
            self.head_sent += n;
            if (self.head_sent >= frame.len) {
                self.alloc.free(frame);
                _ = self.outbox.orderedRemove(0);
                self.head_sent = 0;
            }
        }
    }

    /// 连接重置：清空 outbox（帧已无效）
    pub fn clearOutbox(self: *RelayClient) void {
        self.outbox_mutex.lock();
        defer self.outbox_mutex.unlock();
        for (self.outbox.items) |f| self.alloc.free(f);
        self.outbox.clearRetainingCapacity();
        self.head_sent = 0;
    }
};

// ── 错误映射 ──

fn mapCtrlError(code: u8) error{
    BadIdentity,
    AlreadyPending,
    BadVersion,
    SessionLimitReached,
    UnknownRelayError,
} {
    return switch (code) {
        ERR_BAD_IDENTITY => error.BadIdentity,
        ERR_ALREADY_PENDING => error.AlreadyPending,
        ERR_BAD_VERSION => error.BadVersion,
        ERR_SESSION_LIMIT => error.SessionLimitReached,
        else => error.UnknownRelayError,
    };
}

// ── 阻塞 IO helper（仅握手阶段使用）──

fn sendAll(fd: posix.socket_t, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const n = posix.send(fd, data[written..], 0) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        written += n;
    }
}

fn recvExact(fd: posix.socket_t, buf: []u8) !void {
    var total: usize = 0;
    while (total < buf.len) {
        const n = posix.recv(fd, buf[total..], 0) catch |err| switch (err) {
            error.WouldBlock, error.ConnectionTimedOut => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        total += n;
    }
}

/// 阻塞读一整帧（先读帧头，再按 len 读 body），返回需调用方释放。
fn recvFrameBlocking(alloc: std.mem.Allocator, fd: posix.socket_t) ![]u8 {
    var head: [FRAME_HEADER_LEN]u8 = undefined;
    try recvExact(fd, &head);
    const body_len = std.mem.readInt(u16, head[1..3], .big);
    const total = FRAME_HEADER_LEN + @as(usize, body_len);
    const frame = try alloc.alloc(u8, total);
    errdefer alloc.free(frame);
    @memcpy(frame[0..FRAME_HEADER_LEN], &head);
    try recvExact(fd, frame[FRAME_HEADER_LEN..total]);
    return frame;
}

// ── 连接辅助 ──

fn resolveRelay(alloc: std.mem.Allocator, relay: RelayAddr) !std.net.Address {
    const list = try std.net.getAddressList(alloc, relay.host, relay.port);
    defer list.deinit();
    if (list.addrs.len == 0) return error.HostNotFound;
    for (list.addrs) |a| {
        if (a.any.family == posix.AF.INET) return a;
    }
    return list.addrs[0];
}

fn connectTCP(addr: std.net.Address, timeout_ms: u32) !posix.socket_t {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    errdefer posix.close(fd);
    // 非阻塞 connect + poll 超时，避免不可达地址长时间挂住调用线程
    try setNonblocking(fd);
    posix.connect(fd, &addr.any, addr.getOsSockLen()) catch |err| switch (err) {
        error.WouldBlock => {},
        else => return err,
    };
    var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    const rc = try posix.poll(&pfd, @intCast(timeout_ms));
    if (rc == 0) return error.ConnectionTimedOut;
    // Zig 0.14 posix.getsockopt 有 len 断言（Windows/Linux 均可能触发 panic），
    // 统一用 raw 调用取 SO_ERROR，返回码直接丢弃。
    var soerr: c_int = 0;
    var optlen: c_int = @sizeOf(c_int);
    if (builtin.os.tag == .windows) {
        _ = std.os.windows.ws2_32.getsockopt(fd, std.os.windows.ws2_32.SOL.SOCKET, std.os.windows.ws2_32.SO.ERROR, @ptrCast(&soerr), &optlen);
    } else {
        _ = std.os.linux.getsockopt(fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.ERROR, @ptrCast(&soerr), @ptrCast(&optlen));
    }
    if (soerr != 0) return error.ConnectionRefused;
    return fd;
}

/// readerLoop 依赖非阻塞 fd（recv 遇 WouldBlock 退出），握手 recvExact 也容忍 WouldBlock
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
