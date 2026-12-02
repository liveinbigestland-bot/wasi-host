const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const MAX_PACKET_SIZE: usize = 64 * 1024;

const BAD_REQUEST = "{\"ok\":false,\"error\":\"bad request\"}";
const UNAUTHORIZED = "{\"ok\":false,\"error\":\"unauthorized\"}";
const HANDLER_FAILED = "{\"ok\":false,\"error\":\"handler failed\"}";
const REQUEST_TOO_LARGE = "{\"ok\":false,\"error\":\"request too large\"}";
const RESPONSE_TOO_LARGE = "{\"ok\":false,\"error\":\"response too large\"}";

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

/// 独立 UDP 控制通道。所有请求由同一个后台线程串行处理。
pub const Server = struct {
    alloc: std.mem.Allocator,
    config: Config,
    handler: ControlHandlerFn,
    socket: posix.socket_t,
    bind_addr: std.net.Address,
    actual_port: u16,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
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

        return .{
            .alloc = alloc,
            .config = cfg,
            .handler = handler,
            .socket = fd,
            .bind_addr = bound_addr,
            .actual_port = bound_addr.getPort(),
        };
    }

    pub fn start(self: *Server) !void {
        if (self.closed) return error.ServerClosed;
        if (self.thread != null) return error.AlreadyStarted;

        self.running.store(true, .release);
        self.thread = std.Thread.spawn(.{}, receiveLoop, .{self}) catch |err| {
            self.running.store(false, .release);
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
        safeClose(self.socket);
        self.closed = true;
    }

    pub fn deinit(self: *Server) void {
        self.stop();
    }

    fn wakeReceive(self: *Server) void {
        const fd = posix.socket(self.bind_addr.any.family, posix.SOCK.DGRAM, posix.IPPROTO.UDP) catch return;
        defer safeClose(fd);
        _ = posix.sendto(fd, "", 0, &self.bind_addr.any, self.bind_addr.getOsSockLen()) catch {};
    }

    fn receiveLoop(self: *Server) void {
        var buf: [MAX_PACKET_SIZE + 1]u8 = undefined;

        while (self.running.load(.acquire)) {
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
            if (!isLoopback(from)) continue;
            if (n > MAX_PACKET_SIZE) {
                self.sendTo(from, REQUEST_TOO_LARGE);
                continue;
            }
            self.processDatagram(buf[0..n], from);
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

        // 未知 action 由 handler（例如 main.zig）返回结构化 unknown action。
        if (self.handler(entry.key_ptr.*, entry.value_ptr.*, a)) |response| {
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

fn testHandler(action: []const u8, params: std.json.Value, arena: std.mem.Allocator) ?[]u8 {
    _ = test_handler_calls.fetchAdd(1, .monotonic);
    if (std.mem.eql(u8, action, "ping")) {
        return std.json.stringifyAlloc(arena, .{
            .ok = true,
            .action = action,
            .param_count = params.object.count(),
        }, .{}) catch null;
    }
    if (std.mem.eql(u8, action, "null_response")) return null;
    return std.json.stringifyAlloc(arena, .{ .ok = false, .@"error" = "unknown action" }, .{}) catch null;
}

fn roundTrip(server_port: u16, request: []const u8, response_buf: []u8) ![]const u8 {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
    defer safeClose(fd);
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

test "control server stop wakes an idle receive loop and is idempotent" {
    var server = try Server.init(std.testing.allocator, .{ .port = 0 }, testHandler);
    defer server.deinit();
    try server.start();
    server.stop();
    server.stop();
}
