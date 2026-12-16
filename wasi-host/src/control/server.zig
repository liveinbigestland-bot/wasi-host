const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const MAX_PACKET_SIZE: usize = 64 * 1024;

const BAD_REQUEST = "{\"ok\":false,\"error\":\"bad request\"}";
const UNAUTHORIZED = "{\"ok\":false,\"error\":\"unauthorized\"}";
const HANDLER_FAILED = "{\"ok\":false,\"error\":\"handler failed\"}";
const REQUEST_TOO_LARGE = "{\"ok\":false,\"error\":\"request too large\"}";
const RESPONSE_TOO_LARGE = "{\"ok\":false,\"error\":\"response too large\"}";
const CONTROL_BUSY = "{\"ok\":false,\"error\":\"control read queue full\"}";
const READ_WORKER_COUNT = 3;
const MAX_READ_QUEUE = 64;
const MAX_RESPONSE_QUEUE = 2 * MAX_READ_QUEUE;

pub const ControlHandlerFn = *const fn (
    action: []const u8,
    params: std.json.Value,
    arena: std.mem.Allocator,
) ?[]u8;

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 20810,
    token: ?[]const u8 = null,
};

const ReadTask = struct {
    action: []u8,
    request_json: []u8,
    from: std.net.Address,
};

const OutboundResponse = struct {
    bytes: []u8,
    to: std.net.Address,
};

const ReadQueue = struct {
    mutex: std.Thread.Mutex = .{},
    condition: std.Thread.Condition = .{},
    tasks: [MAX_READ_QUEUE]?ReadTask = [_]?ReadTask{null} ** MAX_READ_QUEUE,
    head: usize = 0,
    tail: usize = 0,
    len: usize = 0,
    accepting: bool = true,

    fn push(self: *ReadQueue, task: ReadTask) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.accepting or self.len == self.tasks.len) return false;
        self.tasks[self.tail] = task;
        self.tail = (self.tail + 1) % self.tasks.len;
        self.len += 1;
        self.condition.signal();
        return true;
    }

    fn pop(self: *ReadQueue) ?ReadTask {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.len == 0 and self.accepting) self.condition.wait(&self.mutex);
        if (!self.accepting or self.len == 0) return null;
        const task = self.tasks[self.head].?;
        self.tasks[self.head] = null;
        self.head = (self.head + 1) % self.tasks.len;
        self.len -= 1;
        return task;
    }

    fn close(self: *ReadQueue) void {
        self.mutex.lock();
        self.accepting = false;
        self.mutex.unlock();
        self.condition.broadcast();
    }
};

/// 独立 UDP 控制通道。慢只读 DHT 请求由有界 worker 池处理，其余命令串行执行。
pub const Server = struct {
    alloc: std.mem.Allocator,
    config: Config,
    handler: ControlHandlerFn,
    socket: posix.socket_t,
    bind_addr: std.net.Address,
    actual_port: u16,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    read_queue: ReadQueue = .{},
    status_queue: ReadQueue = .{},
    response_mutex: std.Thread.Mutex = .{},
    response_queue: std.ArrayList(OutboundResponse),
    read_threads: [READ_WORKER_COUNT]?std.Thread = [_]?std.Thread{null} ** READ_WORKER_COUNT,
    status_thread: ?std.Thread = null,
    closed: bool = false,

    pub fn init(alloc: std.mem.Allocator, cfg: Config, handler: ControlHandlerFn) !Server {
        const requested_addr = try std.net.Address.parseIp(cfg.host, cfg.port);
        if (!isLoopback(requested_addr)) return error.NonLoopbackHost;

        const fd = try posix.socket(requested_addr.any.family, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
        errdefer safeClose(fd);

        try posix.bind(fd, &requested_addr.any, requested_addr.getOsSockLen());
        // 自唤醒失败时也有限时返回，避免 stop 永久卡在 recvfrom。
        setRecvTimeout(fd, 250) catch {};

        var bound_addr: std.net.Address = undefined;
        var addr_len: posix.socklen_t = @sizeOf(std.net.Address);
        try posix.getsockname(fd, &bound_addr.any, &addr_len);

        var response_queue = std.ArrayList(OutboundResponse).init(alloc);
        errdefer response_queue.deinit();
        try response_queue.ensureTotalCapacity(MAX_RESPONSE_QUEUE);

        return .{
            .alloc = alloc,
            .config = cfg,
            .handler = handler,
            .socket = fd,
            .response_queue = response_queue,
            .bind_addr = bound_addr,
            .actual_port = bound_addr.getPort(),
        };
    }

    pub fn start(self: *Server) !void {
        if (self.closed) return error.ServerClosed;
        if (self.thread != null) return error.AlreadyStarted;

        self.running.store(true, .release);
        errdefer {
            self.running.store(false, .release);
            self.read_queue.close();
            self.status_queue.close();
            for (&self.read_threads) |*maybe_thread| {
                if (maybe_thread.*) |thread| thread.join();
                maybe_thread.* = null;
            }
            if (self.status_thread) |thread| {
                thread.join();
                self.status_thread = null;
            }
        }
        for (&self.read_threads) |*maybe_thread| {
            maybe_thread.* = try std.Thread.spawn(.{}, readWorker, .{self});
        }
        self.status_thread = try std.Thread.spawn(.{}, statusWorker, .{self});
        self.thread = std.Thread.spawn(.{}, receiveLoop, .{self}) catch |err| {
            self.running.store(false, .release);
            self.read_queue.close();
            self.status_queue.close();
            return err;
        };
    }

    /// port=0 时返回操作系统实际分配的端口。
    pub fn port(self: *const Server) u16 {
        return self.actual_port;
    }

    pub fn stop(self: *Server) void {
        if (self.closed) return;

        self.running.store(false, .release);
        if (self.thread) |thread| {
            // 向自身发送空数据报，唤醒另一线程里阻塞的 recvfrom；socket 在
            // join 后才关闭，避免跨线程 close 导致 fd 复用或 Zig 0.14 panic。
            self.wakeReceive();
            thread.join();
            self.thread = null;
        }
        self.read_queue.close();
        self.status_queue.close();
        for (&self.read_threads) |*maybe_thread| {
            if (maybe_thread.*) |thread| {
                thread.join();
                maybe_thread.* = null;
            }
        }
        if (self.status_thread) |thread| {
            thread.join();
            self.status_thread = null;
        }
        self.discardQueuedReads(&self.read_queue);
        self.discardQueuedReads(&self.status_queue);
        self.discardResponses();
        safeClose(self.socket);
        self.closed = true;
    }

    pub fn deinit(self: *Server) void {
        self.stop();
        self.response_queue.deinit();
    }

    fn discardQueuedReads(self: *Server, queue: *ReadQueue) void {
        while (true) {
            queue.mutex.lock();
            if (queue.len == 0) {
                queue.mutex.unlock();
                break;
            }
            const task = queue.tasks[queue.head].?;
            queue.tasks[queue.head] = null;
            queue.head = (queue.head + 1) % queue.tasks.len;
            queue.len -= 1;
            queue.mutex.unlock();
            self.freeReadTask(task);
        }
    }

    fn freeReadTask(self: *Server, task: ReadTask) void {
        self.alloc.free(task.action);
        self.alloc.free(task.request_json);
    }

    fn sendReadResponse(self: *Server, to: std.net.Address, response: []const u8) void {
        const owned = self.alloc.dupe(u8, response) catch return;
        self.response_mutex.lock();
        if (self.response_queue.items.len == MAX_RESPONSE_QUEUE) {
            self.response_mutex.unlock();
            self.alloc.free(owned);
            std.debug.print("[control] read response queue full; dropping response\n", .{});
            return;
        }
        self.response_queue.appendAssumeCapacity(.{ .bytes = owned, .to = to });
        self.response_mutex.unlock();
        self.wakeReceive();
    }

    fn flushResponses(self: *Server) void {
        while (true) {
            self.response_mutex.lock();
            if (self.response_queue.items.len == 0) {
                self.response_mutex.unlock();
                return;
            }
            const response = self.response_queue.orderedRemove(0);
            self.response_mutex.unlock();
            defer self.alloc.free(response.bytes);
            self.sendNow(response.to, response.bytes);
        }
    }

    fn discardResponses(self: *Server) void {
        while (true) {
            self.response_mutex.lock();
            if (self.response_queue.items.len == 0) {
                self.response_mutex.unlock();
                return;
            }
            const response = self.response_queue.orderedRemove(0);
            self.response_mutex.unlock();
            self.alloc.free(response.bytes);
        }
    }

    fn wakeReceive(self: *Server) void {
        const fd = posix.socket(self.bind_addr.any.family, posix.SOCK.DGRAM, posix.IPPROTO.UDP) catch return;
        defer safeClose(fd);
        _ = posix.sendto(fd, "", 0, &self.bind_addr.any, self.bind_addr.getOsSockLen()) catch {};
    }

    fn receiveLoop(self: *Server) void {
        var buf: [MAX_PACKET_SIZE + 1]u8 = undefined;

        while (self.running.load(.acquire)) {
            self.flushResponses();
            var from: std.net.Address = undefined;
            var from_len: posix.socklen_t = @sizeOf(std.net.Address);
            const n = posix.recvfrom(self.socket, &buf, 0, &from.any, &from_len) catch |err| {
                if (!self.running.load(.acquire)) break;
                switch (err) {
                    error.WouldBlock,
                    error.ConnectionTimedOut,
                    error.ConnectionRefused,
                    error.ConnectionResetByPeer,
                    error.MessageTooBig,
                    => continue,
                    else => {
                        std.debug.print("[control] UDP recv 失败: {}\n", .{err});
                        continue;
                    },
                }
            };

            if (!self.running.load(.acquire)) break;
            if (n == 0) continue; // worker 入队后的自唤醒包；下一轮 flush 响应。
            if (!isLoopback(from)) continue;
            if (n > MAX_PACKET_SIZE) {
                self.sendTo(from, REQUEST_TOO_LARGE);
                continue;
            }
            self.processDatagram(buf[0..n], from);
        }
    }

    fn statusWorker(self: *Server) void {
        while (self.status_queue.pop()) |task| self.runReadTask(task);
    }

    fn readWorker(self: *Server) void {
        while (self.read_queue.pop()) |task| self.runReadTask(task);
    }

    fn runReadTask(self: *Server, task: ReadTask) void {
        defer self.freeReadTask(task);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const root = std.json.parseFromSliceLeaky(std.json.Value, a, task.request_json, .{}) catch {
            self.sendReadResponse(task.from, BAD_REQUEST);
            return;
        };
        const control_value = root.object.get("control") orelse {
            self.sendReadResponse(task.from, BAD_REQUEST);
            return;
        };
        var it = control_value.object.iterator();
        const entry = it.next() orelse {
            self.sendReadResponse(task.from, BAD_REQUEST);
            return;
        };
        const maybe_response = self.handler(task.action, entry.value_ptr.*, a);
        if (maybe_response) |response| {
            if (response.len == 0) {
                self.sendReadResponse(task.from, HANDLER_FAILED);
            } else if (response.len > MAX_PACKET_SIZE) {
                self.sendReadResponse(task.from, RESPONSE_TOO_LARGE);
            } else {
                self.sendReadResponse(task.from, response);
            }
        } else {
            self.sendReadResponse(task.from, HANDLER_FAILED);
        }
    }

    fn processDatagram(self: *Server, data: []const u8, from: std.net.Address) void {
        // 与 main.zig pluginControlHandler 的约定一致：解析树和 handler 响应
        // 都从同一 arena 分配，响应发送完成后由 arena.deinit 统一释放。
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const root = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{}) catch {
            self.sendTo(from, BAD_REQUEST);
            return;
        };
        if (root != .object) {
            self.sendTo(from, BAD_REQUEST);
            return;
        }

        if (self.config.token) |expected| {
            if (expected.len != 0) {
                const token_value = root.object.get("token");
                const provided = if (token_value) |value|
                    (if (value == .string) value.string else null)
                else
                    null;
                if (provided == null or !std.mem.eql(u8, provided.?, expected)) {
                    self.sendTo(from, UNAUTHORIZED);
                    return;
                }
            }
        }

        const control_value = root.object.get("control") orelse {
            self.sendTo(from, BAD_REQUEST);
            return;
        };
        if (control_value != .object) {
            self.sendTo(from, BAD_REQUEST);
            return;
        }

        var it = control_value.object.iterator();
        const entry = it.next() orelse {
            self.sendTo(from, BAD_REQUEST);
            return;
        };
        if (it.next() != null or entry.key_ptr.*.len == 0 or entry.value_ptr.* != .object) {
            self.sendTo(from, BAD_REQUEST);
            return;
        }

        const action = entry.key_ptr.*;
        if (std.mem.eql(u8, action, "node_status") or std.mem.eql(u8, action, "dht_get")) {
            const queue = if (std.mem.eql(u8, action, "node_status")) &self.status_queue else &self.read_queue;
            const owned_action = self.alloc.dupe(u8, action) catch {
                self.sendTo(from, HANDLER_FAILED);
                return;
            };
            const owned_json = self.alloc.dupe(u8, data) catch {
                self.alloc.free(owned_action);
                self.sendTo(from, HANDLER_FAILED);
                return;
            };
            if (queue.push(.{ .action = owned_action, .request_json = owned_json, .from = from })) return;
            self.alloc.free(owned_json);
            self.alloc.free(owned_action);
            self.sendTo(from, CONTROL_BUSY);
            return;
        }

        // 未知 action 由 handler（例如 main.zig）返回结构化 unknown action。
        if (self.handler(action, entry.value_ptr.*, a)) |response| {
            if (response.len == 0) {
                self.sendTo(from, HANDLER_FAILED);
            } else if (response.len > MAX_PACKET_SIZE) {
                self.sendTo(from, RESPONSE_TOO_LARGE);
            } else {
                self.sendTo(from, response);
            }
        } else {
            self.sendTo(from, HANDLER_FAILED);
        }
    }

    fn sendTo(self: *Server, to: std.net.Address, response: []const u8) void {
        self.sendNow(to, response);
    }

    fn sendNow(self: *Server, to: std.net.Address, response: []const u8) void {
        _ = posix.sendto(self.socket, response, 0, &to.any, to.getOsSockLen()) catch |err| {
            std.debug.print("[control] UDP 响应发送失败: {}\n", .{err});
        };
    }
};

fn isLoopback(addr: std.net.Address) bool {
    return switch (addr.any.family) {
        posix.AF.INET => (std.mem.bigToNative(u32, addr.in.sa.addr) >> 24) == 127,
        posix.AF.INET6 => blk: {
            const loopback = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
            break :blk std.mem.eql(u8, &addr.in6.sa.addr, &loopback);
        },
        else => false,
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

var test_handler_calls = std.atomic.Value(u32).init(0);
var test_active_writes = std.atomic.Value(u32).init(0);
var test_max_active_writes = std.atomic.Value(u32).init(0);
var test_write_calls = std.atomic.Value(u32).init(0);
var test_active_gets = std.atomic.Value(u32).init(0);

fn testHandler(action: []const u8, params: std.json.Value, arena: std.mem.Allocator) ?[]u8 {
    _ = test_handler_calls.fetchAdd(1, .monotonic);
    if (std.mem.eql(u8, action, "ping")) {
        return std.json.stringifyAlloc(arena, .{
            .ok = true,
            .action = action,
            .param_count = params.object.count(),
        }, .{}) catch null;
    }
    if (std.mem.eql(u8, action, "dht_get") and params.object.get("key") != null and
        std.mem.startsWith(u8, params.object.get("key").?.string, "slow"))
    {
        _ = test_active_gets.fetchAdd(1, .monotonic);
        defer _ = test_active_gets.fetchSub(1, .monotonic);
        std.time.sleep(1200 * std.time.ns_per_ms);
        return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "Timeout" }, .{}) catch null;
    }
    if (std.mem.eql(u8, action, "node_status")) {
        return std.json.stringifyAlloc(arena, .{ .ok = true, .status = "alive" }, .{}) catch null;
    }
    if (std.mem.eql(u8, action, "plugin_update")) {
        const previous = test_active_writes.fetchAdd(1, .monotonic);
        _ = test_max_active_writes.fetchMax(previous + 1, .monotonic);
        std.time.sleep(250 * std.time.ns_per_ms);
        _ = test_active_writes.fetchSub(1, .monotonic);
        _ = test_write_calls.fetchAdd(1, .monotonic);
        return std.json.stringifyAlloc(arena, .{ .ok = true }, .{}) catch null;
    }
    if (std.mem.eql(u8, action, "null_response")) return null;
    return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "unknown action" }, .{}) catch null;
}

fn roundTrip(server_port: u16, request: []const u8, response_buf: []u8) ![]const u8 {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
    defer safeClose(fd);
    const client_addr = try std.net.Address.parseIp("127.0.0.1", 0);
    try posix.bind(fd, &client_addr.any, client_addr.getOsSockLen());
    try setRecvTimeout(fd, 2000);

    const server_addr = try std.net.Address.parseIp("127.0.0.1", server_port);
    _ = try posix.sendto(fd, request, 0, &server_addr.any, server_addr.getOsSockLen());
    const n = try posix.recvfrom(fd, response_buf, 0, null, null);
    return response_buf[0..n];
}

fn expectErrorResponse(response: []const u8, expected: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);

    const ok = parsed.value.object.get("ok") orelse return error.MissingOk;
    try std.testing.expect(ok == .bool and !ok.bool);
    const error_value = parsed.value.object.get("error") orelse return error.MissingError;
    try std.testing.expect(error_value == .string);
    try std.testing.expectEqualStrings(expected, error_value.string);
}

test "control server rejects non-loopback bind hosts" {
    try std.testing.expectError(error.NonLoopbackHost, Server.init(std.testing.allocator, .{
        .host = "0.0.0.0",
        .port = 0,
    }, testHandler));
    try std.testing.expectError(error.NonLoopbackHost, Server.init(std.testing.allocator, .{
        .host = "192.168.1.10",
        .port = 0,
    }, testHandler));
}

test "control server handles a valid action on an ephemeral port" {
    test_handler_calls.store(0, .monotonic);
    var server = try Server.init(std.testing.allocator, .{ .port = 0 }, testHandler);
    defer server.deinit();
    try server.start();
    try std.testing.expect(server.port() != 0);

    var response_buf: [1024]u8 = undefined;
    const response = try roundTrip(server.port(), "{\"control\":{\"ping\":{\"value\":1}}}", &response_buf);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed.deinit();

    const ok = parsed.value.object.get("ok") orelse return error.MissingOk;
    try std.testing.expect(ok == .bool and ok.bool);
    const action = parsed.value.object.get("action") orelse return error.MissingAction;
    try std.testing.expectEqualStrings("ping", action.string);
    const count = parsed.value.object.get("param_count") orelse return error.MissingParamCount;
    try std.testing.expectEqual(@as(i64, 1), count.integer);
    try std.testing.expectEqual(@as(u32, 1), test_handler_calls.load(.monotonic));
}

test "control server rejects a bad token without calling the handler" {
    test_handler_calls.store(0, .monotonic);
    var server = try Server.init(std.testing.allocator, .{
        .port = 0,
        .token = "secret",
    }, testHandler);
    defer server.deinit();
    try server.start();

    var response_buf: [1024]u8 = undefined;
    var response = try roundTrip(server.port(), "{\"token\":\"wrong\",\"control\":{\"ping\":{}}}", &response_buf);
    try expectErrorResponse(response, "unauthorized");
    response = try roundTrip(server.port(), "{\"control\":{\"ping\":{}}}", &response_buf);
    try expectErrorResponse(response, "unauthorized");
    try std.testing.expectEqual(@as(u32, 0), test_handler_calls.load(.monotonic));

    response = try roundTrip(server.port(), "{\"token\":\"secret\",\"control\":{\"ping\":{}}}", &response_buf);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("ok").?.bool);
    try std.testing.expectEqual(@as(u32, 1), test_handler_calls.load(.monotonic));
}

test "control server returns structured errors for malformed requests and empty responses" {
    test_handler_calls.store(0, .monotonic);
    var server = try Server.init(std.testing.allocator, .{ .port = 0 }, testHandler);
    defer server.deinit();
    try server.start();

    var response_buf: [1024]u8 = undefined;
    var response = try roundTrip(server.port(), "{not-json", &response_buf);
    try expectErrorResponse(response, "bad request");
    response = try roundTrip(server.port(), "{\"control\":{}}", &response_buf);
    try expectErrorResponse(response, "bad request");
    response = try roundTrip(server.port(), "{\"control\":{\"unknown\":{}}}", &response_buf);
    try expectErrorResponse(response, "unknown action");
    response = try roundTrip(server.port(), "{\"control\":{\"null_response\":{}}}", &response_buf);
    try expectErrorResponse(response, "handler failed");
}

test "three slow dht gets do not block node status" {
    test_active_gets.store(0, .monotonic);
    var server = try Server.init(std.testing.allocator, .{ .port = 0 }, testHandler);
    defer server.deinit();
    try server.start();

    const port = server.port();
    var slow_threads: [READ_WORKER_COUNT]std.Thread = undefined;
    for (&slow_threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, struct {
            fn run(p: u16, index: usize) void {
                var request_buf: [128]u8 = undefined;
                const request = std.fmt.bufPrint(&request_buf, "{{\"control\":{{\"dht_get\":{{\"key\":\"slow-{d}\"}}}}}}", .{index}) catch return;
                var buf: [256]u8 = undefined;
                _ = roundTrip(p, request, &buf) catch {};
            }
        }.run, .{ port, i });
    }
    while (test_active_gets.load(.acquire) < READ_WORKER_COUNT) std.time.sleep(10 * std.time.ns_per_ms);

    var timer = try std.time.Timer.start();
    var response_buf: [256]u8 = undefined;
    const response = try roundTrip(port, "{\"control\":{\"node_status\":{}}}", &response_buf);
    const elapsed_ms = timer.read() / std.time.ns_per_ms;
    try std.testing.expect(elapsed_ms < 500);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"status\":\"alive\"") != null);
    for (slow_threads) |thread| thread.join();
}

test "plugin write commands remain serial while reads run on worker pool" {
    test_max_active_writes.store(0, .monotonic);
    test_write_calls.store(0, .monotonic);
    var server = try Server.init(std.testing.allocator, .{ .port = 0 }, testHandler);
    defer server.deinit();
    try server.start();

    const port = server.port();
    const first = try std.Thread.spawn(.{}, struct {
        fn run(p: u16) void {
            var buf: [256]u8 = undefined;
            _ = roundTrip(p, "{\"control\":{\"plugin_update\":{}}}", &buf) catch {};
        }
    }.run, .{port});
    const second = try std.Thread.spawn(.{}, struct {
        fn run(p: u16) void {
            var buf: [256]u8 = undefined;
            _ = roundTrip(p, "{\"control\":{\"plugin_update\":{}}}", &buf) catch {};
        }
    }.run, .{port});
    first.join();
    second.join();
    try std.testing.expectEqual(@as(u32, 2), test_write_calls.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), test_max_active_writes.load(.monotonic));
}

test "control server stop wakes an idle receive loop and is idempotent" {
    var server = try Server.init(std.testing.allocator, .{ .port = 0 }, testHandler);
    defer server.deinit();
    try server.start();
    server.stop();
    server.stop();
}
