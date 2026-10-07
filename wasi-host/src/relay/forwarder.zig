/// 密文透传路由器 (v3, TCP-only)
///
/// 帧布局：
///   [type][len:2][req_id:4][flags:1][id:20][payload]
///
/// 路由动作（全部在接收连接自己的线程内完成）：
///   1. 从帧取 target_id，速率限制、自发帧校验；
///   2. 把帧的 id 字段改写为 sender_id；
///   3. 帧入队目标会话的 outbox——绝不直接写目标 fd（跨线程写同 socket
///      在 Windows 上死锁），由目标连接自己的线程在 POLLOUT 时发出。
/// req_id/flags/len/payload 原样不动，零 payload 解析。
const std = @import("std");

const proto = @import("client.zig");
const Registry = @import("registry.zig").Registry;
const NodeID = @import("registry.zig").NodeID;

pub const ForwarderOptions = struct {
    /// 最大帧长（type+len+body 上限）
    max_frame_size: usize = 65538,
};

pub const Forwarder = struct {
    alloc: std.mem.Allocator,
    max_frame_size: usize,

    pub fn init(alloc: std.mem.Allocator, opts: ForwarderOptions) Forwarder {
        return .{
            .alloc = alloc,
            .max_frame_size = opts.max_frame_size,
        };
    }

    pub fn deinit(_: *Forwarder) void {}

    /// 路由一个完整 DATA 帧。
    /// sender_id: 接收该帧的连接身份；frame: 完整帧（含帧头），将被原地改写。
    pub fn route(
        self: *Forwarder,
        registry: *Registry,
        sender_id: NodeID,
        frame: []u8,
    ) !void {
        if (frame.len < proto.FRAME_HEADER_LEN + proto.DATA_BODY_HEADER) return error.PacketTooShort;
        if (frame.len > self.max_frame_size) return error.PacketTooLarge;
        if (frame[0] != proto.TYPE_DATA) return error.NotDataFrame;

        const body_len = std.mem.readInt(u16, frame[1..3], .big);
        if (frame.len != proto.FRAME_HEADER_LEN + @as(usize, body_len)) return error.LengthMismatch;

        var target_id: NodeID = undefined;
        @memcpy(&target_id, frame[proto.FRAME_DID_OFFSET..][0..20]);

        if (std.mem.eql(u8, &target_id, &sender_id)) return error.CannotSelfRoute;
        // 先判目标在离线：不可投递的帧不消耗速率配额
        if (registry.get(target_id) == null) return error.TargetOffline;
        if (!registry.checkRateLimit(sender_id)) return error.RateLimited;

        // 原地改写 id：target_id → sender_id
        @memcpy(frame[proto.FRAME_DID_OFFSET..][0..20], &sender_id);

        // get 与 enqueue 之间目标可能刚好被回收，竞态下仍以 TargetOffline 返回
        try registry.enqueueFrame(target_id, frame);
    }
};

// ── 单元测试 ──

test "route: 目标离线/自发帧/帧过短/长度不符均被拒绝" {
    const alloc = std.testing.allocator;
    var reg = Registry.init(alloc, .{ .max_sessions = 10 });
    defer reg.deinit();
    var fwd = Forwarder.init(alloc, .{});
    defer fwd.deinit();

    var sender: NodeID = undefined;
    @memset(&sender, 0x11);
    var target: NodeID = undefined;
    @memset(&target, 0x22);

    // 构造合法帧
    var frame_buf: [128]u8 = undefined;
    const total = try proto.encodeData(&frame_buf, 0x42, 0, target, "x");
    const frame = frame_buf[0..total];

    // 目标不在线
    try std.testing.expectError(error.TargetOffline, fwd.route(&reg, sender, frame));

    // 帧过短
    try std.testing.expectError(error.PacketTooShort, fwd.route(&reg, sender, frame[0..10]));

    // 自发帧
    const self_total = try proto.encodeData(&frame_buf, 0x42, 0, sender, "x");
    try std.testing.expectError(error.CannotSelfRoute, fwd.route(&reg, sender, frame_buf[0..self_total]));

    // 长度字段被篡改
    const bad_total = try proto.encodeData(&frame_buf, 0x42, 0, target, "x");
    std.mem.writeInt(u16, frame_buf[1..3], @as(u16, 99), .big);
    try std.testing.expectError(error.LengthMismatch, fwd.route(&reg, sender, frame_buf[0..bad_total]));
}
