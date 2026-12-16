const std = @import("std");

const Request = struct {
    v: u32,
    epoch: u64,
    id: u64,
    method: []const u8,
    params: std.json.Value,
    deadline_ms: u64,
};

const HelloOk = struct {
    v: u32,
    type: []const u8,
    epoch: u64,
};

const Entry = struct {
    found: bool = true,
    key: []const u8,
    value: []const u8,
    owner: []const u8 = "mock-owner",
    permission: u8 = 2,
    version: u64 = 9,
};

fn readExact(stream: std.net.Stream, output: []u8) !void {
    try stream.reader().readNoEof(output);
}

fn readFrame(allocator: std.mem.Allocator, stream: std.net.Stream) ![]u8 {
    var header: [4]u8 = undefined;
    try readExact(stream, &header);
    const len = std.mem.readInt(u32, &header, .big);
    if (len > 1024 * 1024) return error.FrameTooLarge;
    const result = try allocator.alloc(u8, len);
    errdefer allocator.free(result);
    try readExact(stream, result);
    return result;
}

fn writeAll(stream: std.net.Stream, bytes: []const u8) !void {
    try stream.writer().writeAll(bytes);
}

fn writeFrame(allocator: std.mem.Allocator, stream: std.net.Stream, json: []const u8, fragmented: bool) !void {
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(json.len), .big);
    const bytes = try std.mem.concat(allocator, u8, &.{ &header, json });
    defer allocator.free(bytes);
    if (!fragmented) return writeAll(stream, bytes);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = @min(@as(usize, 3), bytes.len - offset);
        try writeAll(stream, bytes[offset .. offset + count]);
        offset += count;
    }
}

fn responseJson(allocator: std.mem.Allocator, request: Request, result: anytype) ![]u8 {
    return std.json.stringifyAlloc(allocator, .{
        .v = 1,
        .epoch = request.epoch,
        .id = request.id,
        .result = result,
    }, .{});
}

fn sendResult(allocator: std.mem.Allocator, stream: std.net.Stream, request: Request, result: anytype, fragmented: bool) !void {
    const json = try responseJson(allocator, request, result);
    defer allocator.free(json);
    try writeFrame(allocator, stream, json, fragmented);
}

fn makeStateResult(allocator: std.mem.Allocator, epoch: u64) ![]u8 {
    const listen = [_][]const u8{ "/ip4/127.0.0.1/tcp/4001", "/ip6/::1/tcp/4001" };
    const external = [_][]const u8{"/ip4/192.0.2.1/tcp/4001"};
    return std.json.stringifyAlloc(allocator, .{
        .management_id = "0123456789012345678901234567890123456789",
        .peer_id = "12D3KooWMock",
        .public_key = "a1b2c3",
        .listen_addrs = listen,
        .external_addrs = external,
        .connected_peers = 3,
        .routing_peers = 2,
        .store_count = 7,
        .autonat_status = "public",
        .relay_enabled = true,
        .epoch = epoch,
    }, .{});
}

fn shouldCrashFirstRun(allocator: std.mem.Allocator, config_path: []const u8, mode: []const u8) !bool {
    if (!std.mem.eql(u8, mode, "crash")) return false;
    const marker = try std.fmt.allocPrint(allocator, "{s}.started", .{config_path});
    defer allocator.free(marker);
    if (std.fs.cwd().access(marker, .{})) |_| {
        return false;
    } else |_| {}
    const file = try std.fs.cwd().createFile(marker, .{});
    file.close();
    return true;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const address_text = try std.process.getEnvVarOwned(allocator, "WASI_HOST_P2P_IPC_ADDR");
    defer allocator.free(address_text);
    const token = try std.process.getEnvVarOwned(allocator, "WASI_HOST_P2P_IPC_TOKEN");
    defer allocator.free(token);
    const config_path = try std.process.getEnvVarOwned(allocator, "WASI_HOST_P2P_CONFIG");
    defer allocator.free(config_path);
    const config_file = try std.fs.cwd().openFile(config_path, .{});
    defer config_file.close();
    const mode_text = try config_file.readToEndAlloc(allocator, 1024);
    defer allocator.free(mode_text);
    const trimmed_mode = std.mem.trim(u8, mode_text, " \r\n\t");
    const mode = if (std.mem.startsWith(u8, trimmed_mode, "{")) "normal" else trimmed_mode;
    const fragmented = std.mem.eql(u8, mode, "concurrent") or std.mem.eql(u8, mode, "late");
    const crash_first = try shouldCrashFirstRun(allocator, config_path, mode);

    const colon = std.mem.lastIndexOfScalar(u8, address_text, ':') orelse return error.InvalidAddress;
    const port = try std.fmt.parseInt(u16, address_text[colon + 1 ..], 10);
    const stream = try std.net.tcpConnectToHost(allocator, address_text[0..colon], port);
    defer stream.close();

    var hello_token = try allocator.dupe(u8, token);
    defer allocator.free(hello_token);
    if (std.mem.eql(u8, mode, "bad_token") and hello_token.len > 0) {
        hello_token[0] = if (hello_token[0] == '0') '1' else '0';
    }
    const hello = try std.json.stringifyAlloc(allocator, .{
        .v = 1,
        .type = "hello",
        .token = hello_token,
        .sidecar_version = "mock-1.0.0",
        .network_protocol = "/wasi-host/1.0.0",
    }, .{});
    defer allocator.free(hello);
    try writeFrame(allocator, stream, hello, fragmented);

    const hello_ok_frame = try readFrame(allocator, stream);
    defer allocator.free(hello_ok_frame);
    var handshake_arena = std.heap.ArenaAllocator.init(allocator);
    defer handshake_arena.deinit();
    const hello_ok = try std.json.parseFromSlice(HelloOk, handshake_arena.allocator(), hello_ok_frame, .{});
    if (hello_ok.value.v != 1 or !std.mem.eql(u8, hello_ok.value.type, "hello_ok")) return error.BadHandshake;
    const epoch = hello_ok.value.epoch;

    const listen = [_][]const u8{"/ip4/127.0.0.1/tcp/4001"};
    const ready = try std.json.stringifyAlloc(allocator, .{
        .v = 1,
        .type = "ready",
        .epoch = epoch,
        .peer_id = "12D3KooWMock",
        .listen_addrs = listen,
    }, .{});
    defer allocator.free(ready);
    try writeFrame(allocator, stream, ready, fragmented);

    var request_arena = std.heap.ArenaAllocator.init(allocator);
    defer request_arena.deinit();
    var delayed_slow: ?[]u8 = null;
    defer if (delayed_slow) |json| allocator.free(json);

    while (true) {
        const frame = try readFrame(allocator, stream);
        defer allocator.free(frame);
        _ = request_arena.reset(.retain_capacity);
        const request = try std.json.parseFromSlice(Request, request_arena.allocator(), frame, .{});
        if (request.value.v != 1 or request.value.epoch != epoch) return error.BadRequest;
        const method = request.value.method;

        if (std.mem.eql(u8, method, "ping")) {
            try sendResult(allocator, stream, request.value, .{ .ok = true }, fragmented);
            continue;
        }
        if (std.mem.eql(u8, method, "state")) {
            const state = try makeStateResult(allocator, epoch);
            defer allocator.free(state);
            const wrapped = try std.fmt.allocPrint(allocator, "{{\"v\":1,\"epoch\":{d},\"id\":{d},\"result\":{s}}}", .{ epoch, request.value.id, state });
            defer allocator.free(wrapped);
            try writeFrame(allocator, stream, wrapped, fragmented);
            continue;
        }
        if (std.mem.eql(u8, method, "put")) {
            try sendResult(allocator, stream, request.value, .{ .accepted = true }, fragmented);
            continue;
        }
        if (std.mem.eql(u8, method, "shutdown")) {
            if (std.mem.eql(u8, mode, "ignore_shutdown")) {
                std.time.sleep(60 * std.time.ns_per_s);
                return;
            }
            try sendResult(allocator, stream, request.value, .{ .ok = true }, fragmented);
            return;
        }
        if (!std.mem.eql(u8, method, "get")) return error.UnknownMethod;
        const key_value = request.value.params.object.get("key") orelse return error.MissingKey;
        if (key_value != .string) return error.MissingKey;
        const key = key_value.string;

        if (crash_first) {
            std.process.exit(23);
        }
        if (std.mem.eql(u8, mode, "late")) std.time.sleep(250 * std.time.ns_per_ms);
        if (std.mem.eql(u8, key, "reject") or std.mem.eql(u8, key, "unavailable") or std.mem.eql(u8, key, "rpc-timeout")) {
            const code = if (std.mem.eql(u8, key, "unavailable")) "unavailable" else if (std.mem.eql(u8, key, "rpc-timeout")) "timeout" else "denied";
            const json = try std.json.stringifyAlloc(allocator, .{
                .v = 1,
                .epoch = epoch,
                .id = request.value.id,
                .@"error" = .{ .code = code, .message = "mock RPC failure" },
            }, .{});
            defer allocator.free(json);
            try writeFrame(allocator, stream, json, fragmented);
            continue;
        }
        const value = try std.fmt.allocPrint(request_arena.allocator(), "value:{s}", .{key});
        const result_json = try responseJson(allocator, request.value, .{ .entry = @as(?Entry, .{ .key = key, .value = value }) });

        if (std.mem.eql(u8, mode, "concurrent") and std.mem.eql(u8, key, "slow")) {
            delayed_slow = result_json;
            continue;
        }
        defer allocator.free(result_json);
        if (delayed_slow) |slow_json| {
            const async_json = try std.json.stringifyAlloc(allocator, .{
                .v = 1,
                .epoch = epoch,
                .type = "state",
                .connected_peers = 4,
            }, .{});
            defer allocator.free(async_json);
            var frames = std.ArrayList(u8).init(allocator);
            defer frames.deinit();
            for ([_][]const u8{ async_json, result_json, slow_json }) |json| {
                var header: [4]u8 = undefined;
                std.mem.writeInt(u32, &header, @intCast(json.len), .big);
                try frames.appendSlice(&header);
                try frames.appendSlice(json);
            }
            var offset: usize = 0;
            while (offset < frames.items.len) {
                const count = @min(@as(usize, 5), frames.items.len - offset);
                try writeAll(stream, frames.items[offset .. offset + count]);
                offset += count;
            }
            allocator.free(slow_json);
            delayed_slow = null;
            continue;
        }
        try writeFrame(allocator, stream, result_json, fragmented);
    }
}
