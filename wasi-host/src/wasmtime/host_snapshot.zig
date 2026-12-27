/// Host Snapshot — 跨平台宿主资源快照采集
///
/// 设计目标：
///   - 1 个 host func 拿全部（host_snapshot(buf, cap) → JSON 长度）
///   - 零 Discovery 依赖、零新外部依赖（Linux 读 /proc，Windows 走 std helper）
///   - 采集失败的字段给默认值，绝不 panic
///
/// 输出 JSON（单一快照）：
/// {
///   "hw":  {"arch":"...","cpu_model":"...","cpu_cores":N,"mem_total_mb":N,"disk_free_mb":N},
///   "sw":  {"os":"...","kernel":"...","runtime":"wasmtime"},
///   "compute":{"load_1":f,"load_5":f,"cpu_usage_pct":N,"tier":"edge-sbc|mid|server|gpu"},
///   "net": {"rx_mb":N,"tx_mb":N},
///   "gpu": {"count":N,"devices":["..."]}
/// }
const std = @import("std");

/// 采样窗口（壳自持上次 /proc/stat 快照算 cpu 使用率）
var prev_cpu_ticks: u64 = 0;
var prev_cpu_idle: u64 = 0;

/// 读 /proc 文件全部内容到 buf，返回实际读取长度（失败返回 0）
fn readProcFile(path: []const u8, buf: []u8) usize {
    var f = std.fs.cwd().openFile(path, .{}) catch return 0;
    defer f.close();
    return f.readAll(buf) catch 0;
}

/// 在 /proc/meminfo 文本里找 "MemTotal:" / "MemAvailable:" 对应的 KB 数值
fn parseMemKb(text: []const u8, key: []const u8) u64 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, key)) {
            var num: u64 = 0;
            var seen_digit = false;
            for (line[key.len..]) |c| {
                if (c >= '0' and c <= '9') {
                    num = num * 10 + (c - '0');
                    seen_digit = true;
                } else if (seen_digit) break;
            }
            return num;
        }
    }
    return 0;
}

/// 在 /proc/cpuinfo 里找 "model name" 行，返回冒号后去空白的值（写到 out）
fn parseCpuModel(text: []const u8, out: []u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "model name") or std.mem.startsWith(u8, line, "Hardware")) {
            if (std.mem.indexOfScalar(u8, line, ':')) |ci| {
                var v = line[ci + 1 ..];
                v = std.mem.trim(u8, v, " \t\r\n");
                const n = @min(v.len, out.len);
                @memcpy(out[0..n], v[0..n]);
                return out[0..n];
            }
        }
    }
    return "";
}

/// 采样 /proc/stat 的总 CPU ticks 和 idle ticks，算百分比（0-100）
fn sampleCpuUsagePct(buf: []u8) u32 {
    var f = std.fs.cwd().openFile("/proc/stat", .{}) catch return 0;
    defer f.close();
    const n = f.readAll(buf) catch return 0;
    const text = buf[0..n];
    const line_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    var tokens = std.mem.tokenizeAny(u8, text[0..line_end], " \t");
    _ = tokens.next() orelse return 0; // 跳过 "cpu"
    var sum: u64 = 0;
    var idle: u64 = 0;
    var idx: usize = 0;
    while (tokens.next()) |t| : (idx += 1) {
        const v = std.fmt.parseInt(u64, t, 10) catch continue;
        sum += v;
        if (idx == 3) idle = v; // 第 4 列是 idle
    }
    if (prev_cpu_ticks == 0) {
        prev_cpu_ticks = sum;
        prev_cpu_idle = idle;
        return 0;
    }
    const dt = sum - prev_cpu_ticks;
    const didle = idle -| prev_cpu_idle;
    prev_cpu_ticks = sum;
    prev_cpu_idle = idle;
    if (dt == 0) return 0;
    const busy = dt - didle;
    return @intCast(busy * 100 / dt);
}

/// 磁盘可用字节占位（Zig 0.14 无跨平台 statvfs，后续迭代补）
fn diskFreeBytes() u64 {
    return 0;
}

/// 当前 CPU 架构标签名（Zig 0.14：@import("builtin").target.cpu.arch）
fn archTagName() []const u8 {
    return @tagName(@import("builtin").target.cpu.arch);
}

/// 按 (cores, mem_mb, gpu_count) 算 tier 标签
fn computeTier(cores: u32, mem_mb: u64, gpu_count: u32) []const u8 {
    if (gpu_count > 0) return "gpu";
    if (cores >= 8 or mem_mb >= 8192) return "server";
    if (cores >= 4 and mem_mb >= 2048) return "mid";
    return "edge-sbc";
}

/// 公共入口：采集宿主快照 JSON，写入 buf，返回写入长度（0 = 失败/溢出）
pub fn snapshot(buf: []u8) usize {
    var scratch: [4096]u8 = undefined;

    // ── hw ──
    const cpu_cores: u32 = @intCast(std.Thread.getCpuCount() catch 4);

    var cpu_model: [96]u8 = undefined;
    var mem_total_kb: u64 = 0;
    var kernel: [64]u8 = undefined;
    var cpu_pct: u32 = 0;
    var load_1: f64 = 0;
    var load_5: f64 = 0;

    if (comptime @import("builtin").os.tag == .linux) {
        // CPU model
        const n = readProcFile("/proc/cpuinfo", &scratch);
        const model = parseCpuModel(scratch[0..n], &cpu_model);

        // mem
        const mn = readProcFile("/proc/meminfo", &scratch);
        mem_total_kb = parseMemKb(scratch[0..mn], "MemTotal");

        // kernel
        const kn = readProcFile("/proc/sys/kernel/osrelease", &scratch);
        const ktxt = std.mem.trim(u8, scratch[0..kn], " \r\n");
        const km = @min(ktxt.len, kernel.len);
        @memcpy(kernel[0..km], ktxt[0..km]);

        // cpu usage + loadavg
        cpu_pct = sampleCpuUsagePct(&scratch);
        const ln = readProcFile("/proc/loadavg", &scratch);
        var it = std.mem.tokenizeAny(u8, scratch[0..ln], " \t");
        if (it.next()) |a| load_1 = std.fmt.parseFloat(f64, a) catch 0;
        if (it.next()) |b| load_5 = std.fmt.parseFloat(f64, b) catch 0;

        const mem_total_mb = mem_total_kb / 1024;
        const disk_free_mb = diskFreeBytes() / (1024 * 1024);
        const tier = computeTier(cpu_cores, mem_total_mb, 0);

        const written = std.fmt.bufPrint(buf,
            "{{\"hw\":{{\"arch\":\"{s}\",\"cpu_model\":\"{s}\",\"cpu_cores\":{d},\"mem_total_mb\":{d},\"disk_free_mb\":{d}}},\"sw\":{{\"os\":\"linux\",\"kernel\":\"{s}\",\"runtime\":\"wasmtime\"}},\"compute\":{{\"load_1\":{d:.2},\"load_5\":{d:.2},\"cpu_usage_pct\":{d},\"tier\":\"{s}\"}},\"net\":{{\"rx_mb\":0,\"tx_mb\":0}},\"gpu\":{{\"count\":0,\"devices\":[]}}}}",
            .{ archTagName(), model, cpu_cores, mem_total_mb, disk_free_mb, kernel[0..km], load_1, load_5, cpu_pct, tier },
        ) catch return 0;
        return written.len;
    } else if (comptime @import("builtin").os.tag == .windows) {
        const mem_total_bytes = std.process.totalSystemMemory() catch 0;
        const mem_total_mb = mem_total_bytes / (1024 * 1024);
        const disk_free_mb = diskFreeBytes() / (1024 * 1024);
        const tier = computeTier(cpu_cores, mem_total_mb, 0);

        const written = std.fmt.bufPrint(buf,
            "{{\"hw\":{{\"arch\":\"{s}\",\"cpu_model\":\"generic\",\"cpu_cores\":{d},\"mem_total_mb\":{d},\"disk_free_mb\":{d}}},\"sw\":{{\"os\":\"windows\",\"kernel\":\"\",\"runtime\":\"wasmtime\"}},\"compute\":{{\"load_1\":0,\"load_5\":0,\"cpu_usage_pct\":{d},\"tier\":\"{s}\"}},\"net\":{{\"rx_mb\":0,\"tx_mb\":0}},\"gpu\":{{\"count\":0,\"devices\":[]}}}}",
            .{ archTagName(), cpu_cores, mem_total_mb, disk_free_mb, cpu_pct, tier },
        ) catch return 0;
        return written.len;
    } else {
        const written = std.fmt.bufPrint(buf,
            "{{\"hw\":{{\"arch\":\"{s}\",\"cpu_cores\":0,\"mem_total_mb\":0,\"disk_free_mb\":0}},\"sw\":{{\"os\":\"other\"}},\"compute\":{{\"cpu_usage_pct\":0,\"tier\":\"edge-sbc\"}},\"net\":{{\"rx_mb\":0,\"tx_mb\":0}},\"gpu\":{{\"count\":0,\"devices\":[]}}}}",
            .{archTagName()},
        ) catch return 0;
        return written.len;
    }
}
