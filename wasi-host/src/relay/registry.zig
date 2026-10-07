/// Node registry (v2, TCP-only) — 纯内存会话表管理
///
/// 两类表：
///   sessions: NodeID → *Session   已鉴权的在环会话（路由只查此表）
///   pending:  fd-key → *Session   握手中（REGISTER→CHALLENGE→AUTH，未鉴权）
///
/// 相同 NodeID 的重复连接：新会话先停留在 pending，鉴权通过后才在锁内
/// 原子替换旧会话——未鉴权的 REGISTER 无法踢掉在线节点。
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const NodeID = [20]u8;

pub const SessionState = enum(u8) {
    pending_challenge = 0,
    active = 1,
};

pub const Session = struct {
    node_id: NodeID,
    state: SessionState,

    addr: std.net.Address,

    /// TCP 连接 fd
    tcp_fd: ?std.posix.socket_t = null,

    /// 最近入站活动（任意帧刷新）
    last_seen_ms: i64,
    registered_at_ms: i64,

    /// ED25519 公钥（注册时提交）
    public_key: [32]u8 = undefined,

    /// 挑战 nonce（pending_challenge 状态时有效）
    challenge: ?[32]u8 = null,

    /// 速率限制：每秒发包计数
    packet_count_this_second: u32 = 0,
    rate_limit_reset_ms: i64 = 0,

    /// 出站帧队列：其他连接的转发帧只入队，由本连接自己的线程发送。
    outbox: std.ArrayList([]u8),
    /// 队头帧已发送偏移
    outbox_head: usize = 0,
};

pub const RegistryOptions = struct {
    max_sessions: u32 = 1000,
    heartbeat_timeout_ms: u64 = 60_000,
    max_packets_per_second: u32 = 1000,
};

/// fd → u64 键（pending 表用）
fn fdKey(fd: std.posix.socket_t) u64 {
    if (builtin.os.tag == .windows) return @intFromPtr(fd);
    // Linux: socket_t = i32，活动 fd 非负
    return @intCast(fd);
}

/// 测试辅助：整数 → socket_t（Windows 上 socket_t 为指针）
pub fn testFd(comptime v: comptime_int) std.posix.socket_t {
    if (builtin.os.tag == .windows) return @ptrFromInt(v);
    return @intCast(v);
}

/// 安全 close：Zig 0.14 posix.close 对意外 errno（如测试假 fd 的 EBADF）
/// 会 unreachable，用 raw syscall 容错。
fn safeClose(fd: std.posix.socket_t) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.syscall1(.close, @intCast(@as(isize, @intCast(fd))));
    } else if (builtin.os.tag == .windows) {
        // 直接调用 ws2_32：std.os.windows.closesocket 会把 WSAENOTSOCK/
        // WSANOTINITIALISED 映射为 error.Unexpected
        _ = std.os.windows.ws2_32.closesocket(fd);
    } else {
        std.posix.close(fd);
    }
}

/// 容错 shutdown：std.posix.shutdown 在 Windows 上对 WSAENOTSOCK 直接
/// unreachable（catch 不到），旧连接可能已被自己的线程关闭，必须容错。
fn safeShutdown(fd: std.posix.socket_t) void {
    if (builtin.os.tag == .windows) {
        _ = std.os.windows.ws2_32.shutdown(fd, std.os.windows.ws2_32.SD_BOTH);
    } else if (builtin.os.tag == .linux) {
        _ = std.os.linux.shutdown(fd, 2); // SHUT_RDWR
    } else {
        std.posix.shutdown(fd, .both) catch {};
    }
}

pub const Registry = struct {
    alloc: std.mem.Allocator,
    sessions: std.AutoHashMap(NodeID, *Session),
    pending: std.AutoHashMap(u64, *Session),
    mutex: std.Thread.Mutex = .{},

    max_sessions: u32,
    heartbeat_timeout_ms: u64,
    max_packets_per_second: u32,

    pub fn init(alloc: std.mem.Allocator, opts: RegistryOptions) Registry {
        return Registry{
            .alloc = alloc,
            .sessions = std.AutoHashMap(NodeID, *Session).init(alloc),
            .pending = std.AutoHashMap(u64, *Session).init(alloc),
            .max_sessions = opts.max_sessions,
            .heartbeat_timeout_ms = opts.heartbeat_timeout_ms,
            .max_packets_per_second = opts.max_packets_per_second,
        };
    }

    pub fn deinit(self: *Registry) void {
        // 进程关停场景：关闭全部 fd 并释放
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.tcp_fd) |fd| safeClose(fd);
            self.freeSession(entry.value_ptr.*);
        }
        self.sessions.deinit();

        var pit = self.pending.iterator();
        while (pit.next()) |entry| {
            if (entry.value_ptr.*.tcp_fd) |fd| safeClose(fd);
            self.freeSession(entry.value_ptr.*);
        }
        self.pending.deinit();
    }

    /// 校验 NodeID == SHA1(ED25519 公钥)：身份与密钥必须绑定，
    /// 杜绝「任意 NodeID + 自己公钥」的冒名注册。
    pub fn identityMatches(node_id: NodeID, public_key: [32]u8) bool {
        var h = std.crypto.hash.Sha1.init(.{});
        h.update(&public_key);
        var derived: NodeID = undefined;
        h.final(&derived);
        return std.mem.eql(u8, &derived, &node_id);
    }

    /// 开始注册（REGISTER 帧）：
    ///   1. NodeID↔公钥绑定校验
    ///   2. 同 fd 重复 / 同 NodeID 已有 pending → 拒绝
    ///   3. 总会话数容量
    /// 创建 pending 会话，不触碰主表与既有会话。
    pub fn beginRegister(
        self: *Registry,
        node_id: NodeID,
        addr: std.net.Address,
        public_key: [32]u8,
        fd: std.posix.socket_t,
    ) !*Session {
        if (!identityMatches(node_id, public_key)) return error.BadIdentity;

        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.pending.get(fdKey(fd)) != null) return error.UnexpectedState;
        // 同 NodeID 正在握手：拒绝第三个连接（先完成 AUTH 或超时）
        var pit = self.pending.iterator();
        while (pit.next()) |entry| {
            if (std.mem.eql(u8, &entry.value_ptr.*.node_id, &node_id)) return error.AlreadyPending;
        }

        if (self.sessions.count() + self.pending.count() >= self.max_sessions) {
            return error.SessionLimitReached;
        }

        const now = std.time.milliTimestamp();
        var challenge: [32]u8 = undefined;
        std.crypto.random.bytes(&challenge);
        const session = try self.alloc.create(Session);
        session.* = .{
            .node_id = node_id,
            .state = .pending_challenge,
            .addr = addr,
            .tcp_fd = fd,
            .last_seen_ms = now,
            .registered_at_ms = now,
            .public_key = public_key,
            .challenge = challenge,
            .outbox = std.ArrayList([]u8).init(self.alloc),
        };
        try self.pending.put(fdKey(fd), session);
        return session;
    }

    /// 释放会话：outbox 帧、队列、结构
    fn freeSession(self: *Registry, session: *Session) void {
        for (session.outbox.items) |f| self.alloc.free(f);
        session.outbox.deinit();
        self.alloc.destroy(session);
    }

    /// 转发帧入队到目标会话（调用方已完成 id 改写）。
    pub fn enqueueFrame(self: *Registry, target_id: NodeID, frame: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const s = self.sessions.get(target_id) orelse return error.TargetOffline;
        const copy = try self.alloc.dupe(u8, frame);
        errdefer self.alloc.free(copy);
        try s.outbox.append(copy);
    }

    /// 本连接线程在 POLLOUT 时调用：尽量发送自己的 outbox（非阻塞）。
    pub fn pumpOutbox(self: *Registry, fd: std.posix.socket_t) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const s = blk: {
            var it = self.sessions.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.*.tcp_fd) |f| {
                    if (f == fd) break :blk e.value_ptr.*;
                }
            }
            return;
        };
        while (s.outbox.items.len > 0) {
            const frame = s.outbox.items[0];
            const n = posix.send(fd, frame[s.outbox_head..], 0) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return err,
            };
            if (n == 0) return error.ConnectionClosed;
            s.outbox_head += n;
            if (s.outbox_head >= frame.len) {
                self.alloc.free(frame);
                _ = s.outbox.orderedRemove(0);
                s.outbox_head = 0;
            }
        }
    }

    /// 本连接是否有等待发送的帧（事件循环据此决定 poll 事件掩码）
    pub fn sessionHasOutbox(self: *Registry, fd: std.posix.socket_t) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.*.tcp_fd) |f| {
                if (f == fd) return e.value_ptr.*.outbox.items.len > 0;
            }
        }
        return false;
    }

    /// 取 pending 会话（发挑战/读 AUTH 期间使用）
    pub fn getPending(self: *Registry, fd: std.posix.socket_t) ?*Session {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.pending.get(fdKey(fd));
    }

    /// 握手失败/连接断开：销毁 pending（不 close fd——由连接线程 defer 统一关闭）
    pub fn dropPending(self: *Registry, fd: std.posix.socket_t) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.pending.fetchRemove(fdKey(fd))) |kv| {
            self.freeSession(kv.value);
        }
    }

    /// 鉴权通过：pending → active，锁内原子替换。
    /// 若同 NodeID 已有 active 旧会话：shutdown 旧 fd（旧线程因此退出并
    /// 自行 close），销毁旧结构；新会话进主表。返回旧 fd（仅供日志）。
    pub fn commitPending(self: *Registry, fd: std.posix.socket_t) !?std.posix.socket_t {
        self.mutex.lock();
        defer self.mutex.unlock();

        const kv = self.pending.fetchRemove(fdKey(fd)) orelse return error.SessionNotFound;
        const session = kv.value;

        var replaced_fd: ?std.posix.socket_t = null;
        if (self.sessions.fetchRemove(session.node_id)) |old_kv| {
            const old = old_kv.value;
            if (old.tcp_fd) |ofd| {
                // shutdown 而非 close：fd 的最终关闭归旧连接线程，避免双关/复用误伤
                safeShutdown(ofd);
                replaced_fd = ofd;
            }
            self.freeSession(old);
        }

        session.state = .active;
        session.challenge = null;
        session.last_seen_ms = std.time.milliTimestamp();
        try self.sessions.put(session.node_id, session);
        return replaced_fd;
    }

    /// 刷新入站活动时间（任何来自该节点的帧都证明其存活）
    pub fn touch(self: *Registry, node_id: NodeID) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.sessions.get(node_id)) |session| {
            session.last_seen_ms = std.time.milliTimestamp();
        }
    }

    /// 获取在环会话（路由用，线程安全）
    pub fn get(self: *Registry, node_id: NodeID) ?*Session {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sessions.get(node_id);
    }

    /// 按 TCP fd 查找在环会话（forwardTCP 查 sender）
    pub fn getByTcpFd(self: *Registry, fd: std.posix.socket_t) ?*Session {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.tcp_fd) |f| {
                if (f == fd) return entry.value_ptr.*;
            }
        }
        return null;
    }

    /// 连接线程退出：仅当主表会话的 fd 仍是自己时移除（被替换则不动作）。
    /// 不 close fd——由连接线程 defer 统一关闭。
    pub fn unregisterIfFdMatches(self: *Registry, node_id: NodeID, expected_fd: std.posix.socket_t) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.sessions.get(node_id)) |session| {
            const fd = session.tcp_fd orelse return;
            if (fd != expected_fd) return;
            _ = self.sessions.remove(node_id);
            self.freeSession(session);
        }
    }

    /// 回收超时会话：shutdown fd 让连接线程退出（fd 由其 close），主表移除。
    pub fn reapExpired(self: *Registry) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();

        const now = std.time.milliTimestamp();
        var reaped: u32 = 0;

        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            const session = entry.value_ptr.*;
            if (now - session.last_seen_ms <= @as(i64, @intCast(self.heartbeat_timeout_ms))) continue;

            if (session.tcp_fd) |fd| safeShutdown(fd);
            // 复制 key 后移除（entry.key_ptr 在 destroy 后不可引用）
            const key = session.node_id;
            _ = self.sessions.remove(key);
            self.freeSession(session);
            reaped += 1;
        }
        return reaped;
    }

    /// 检查并消耗速率限制配额。true=允许, false=超限丢弃
    pub fn checkRateLimit(self: *Registry, node_id: NodeID) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const session = self.sessions.get(node_id) orelse return false;
        const now = std.time.milliTimestamp();
        if (now - session.rate_limit_reset_ms > 1000) {
            session.packet_count_this_second = 0;
            session.rate_limit_reset_ms = now;
        }
        if (session.packet_count_this_second >= self.max_packets_per_second) {
            return false;
        }
        session.packet_count_this_second += 1;
        return true;
    }

    pub fn count(self: *Registry) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return @intCast(self.sessions.count());
    }

    pub fn pendingCount(self: *Registry) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return @intCast(self.pending.count());
    }
};

// ── 单元测试 ──

test "identityMatches: NodeID 必须是公钥的 SHA1" {
    var seed: [32]u8 = undefined;
    std.crypto.random.bytes(&seed);
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const pk = kp.public_key.toBytes();

    var h = std.crypto.hash.Sha1.init(.{});
    h.update(&pk);
    var id: NodeID = undefined;
    h.final(&id);

    try std.testing.expect(Registry.identityMatches(id, pk));

    var wrong_id = id;
    wrong_id[0] ^= 0x01;
    try std.testing.expect(!Registry.identityMatches(wrong_id, pk));
}

test "beginRegister: 未鉴权重复 NodeID 被 AlreadyPending 拒绝，不影响既有 pending" {
    const alloc = std.testing.allocator;
    var reg = Registry.init(alloc, .{ .max_sessions = 10 });
    defer reg.deinit();

    var seed: [32]u8 = undefined;
    std.crypto.random.bytes(&seed);
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const pk = kp.public_key.toBytes();
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(&pk);
    var id: NodeID = undefined;
    h.final(&id);

    const addr = std.net.Address.initIp4(.{ 10, 0, 0, 1 }, 12345);
    const s1 = try reg.beginRegister(id, addr, pk, testFd(100));
    try std.testing.expectEqual(@as(u32, 1), reg.pendingCount());

    // 伪造的 fd + 同一 NodeID
    try std.testing.expectError(error.AlreadyPending, reg.beginRegister(id, addr, pk, testFd(101)));
    try std.testing.expectEqual(@as(u32, 1), reg.pendingCount());

    // 绑定不符
    var wrong = id;
    wrong[10] ^= 0xff;
    try std.testing.expectError(error.BadIdentity, reg.beginRegister(wrong, addr, pk, testFd(102)));

    // 丢弃后可重新注册
    reg.dropPending(testFd(100));
    try std.testing.expectEqual(@as(u32, 0), reg.pendingCount());
    _ = try reg.beginRegister(id, addr, pk, testFd(103));
    _ = s1;
}

test "commitPending: 鉴权后原子替换，旧会话关闭后新会话可路由" {
    const alloc = std.testing.allocator;
    var reg = Registry.init(alloc, .{ .max_sessions = 10 });
    defer reg.deinit();

    var seed: [32]u8 = undefined;
    std.crypto.random.bytes(&seed);
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const pk = kp.public_key.toBytes();
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(&pk);
    var id: NodeID = undefined;
    h.final(&id);

    const addr = std.net.Address.initIp4(.{ 10, 0, 0, 1 }, 12345);
    _ = try reg.beginRegister(id, addr, pk, testFd(200));
    _ = try reg.commitPending(testFd(200));
    try std.testing.expectEqual(@as(u32, 1), reg.count());
    try std.testing.expect(reg.get(id) != null);

    // 新连接同 NodeID，pending 期间旧会话仍可路由
    _ = try reg.beginRegister(id, addr, pk, testFd(201));
    try std.testing.expect(reg.get(id) != null);
    try std.testing.expectEqual(@as(u32, 1), reg.count());

    _ = try reg.commitPending(testFd(201));
    const cur = reg.get(id).?;
    try std.testing.expect(cur.tcp_fd.? == testFd(201));
}
