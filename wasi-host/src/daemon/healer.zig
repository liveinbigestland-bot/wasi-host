/// 自恢复模块
/// 检测到异常后触发 re-join 或 stabilize
const std = @import("std");
const time = std.time;

const config_mod = @import("config.zig");
const monitor_mod = @import("monitor.zig");
const supervisor_mod = @import("supervisor.zig");

pub const Healer = struct {
    alloc: std.mem.Allocator,
    config: config_mod.DaemonConfig,
    last_rejoin_time: i64 = 0,
    rejoin_in_progress: bool = false,

    pub fn init(alloc: std.mem.Allocator, cfg: config_mod.DaemonConfig) Healer {
        return Healer{
            .alloc = alloc,
            .config = cfg,
        };
    }

    /// 根据健康检查结果决定修复动作
    /// 返回是否触发了修复动作
    pub fn heal(
        self: *Healer,
        health: monitor_mod.HealthStatus,
        consecutive_failures: u32,
        _: *supervisor_mod.Supervisor,
    ) !bool {
        if (!self.config.auto_recovery) return false;

        switch (health) {
            .sidecar_unavailable, .invalid_response => {
                if (consecutive_failures >= self.config.max_mismatches) {
                    std.debug.print("[healer] 连续 {d} 次 sidecar 不可用，触发 supervisor 重启\n", .{consecutive_failures});
                    return try self.triggerRejoin();
                }
                return false;
            },
            .no_routing_peers => {
                std.debug.print("[healer] 无 routing peers，等待 bootstrap 或网络恢复\n", .{});
                return false;
            },
            .relay_unavailable => {
                std.debug.print("[healer] relay reservation 不可用，等待网络恢复\n", .{});
                return false;
            },
            .ready, .not_ready, .unknown => return false,
        }
    }

    /// 触发 re-join
    pub fn triggerRejoin(self: *Healer) !bool {
        const now = time.timestamp();

        // 检查冷却期
        const cooldown_s = self.config.rejoin_cooldown_ms / 1000;
        if (now - self.last_rejoin_time < @as(i64, @intCast(cooldown_s))) {
            std.debug.print("[healer] re-join 冷却中，跳过\n", .{});
            return false;
        }

        std.debug.print("[healer] 触发 re-join\n", .{});
        self.last_rejoin_time = now;
        self.rejoin_in_progress = true;

        // 实际 re-join 通过向 wasi-host 发送 join 命令实现
        // 通过 Unix Socket 调用 api 的 rejoin 命令
        // 或者在 main.zig 中实现 SIGUSR1 信号处理
        // 这里返回 true，由调用者执行具体操作

        return true;
    }

    /// 检查是否可以开始 stabilize
    pub fn shouldStabilize(self: *Healer) bool {
        _ = self;
        return true;
    }

    /// 获取 re-join 冷却剩余秒数
    pub fn rejoinCooldownRemaining(self: *Healer) i64 {
        const now = time.timestamp();
        const cooldown_s = self.config.rejoin_cooldown_ms / 1000;
        const elapsed = now - self.last_rejoin_time;
        if (elapsed >= @as(i64, @intCast(cooldown_s))) return 0;
        return @as(i64, @intCast(cooldown_s)) - elapsed;
    }
};
