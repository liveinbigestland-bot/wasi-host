/// Host Snapshot — 跨平台宿主资源快照采集
///
/// 设计目标：
///   - 1 个 host func 拿全部（host_snapshot(buf, cap) → JSON 长度）
///   - 零 Discovery 依赖、零新外部依赖（Linux 读 /proc、/sys；Windows 走 std/Win32）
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

// ============================================================================
// Windows FFI（仅本平台编译期引入）
// ============================================================================
const windows = if (@import("builtin").os.tag == .windows) struct {
    const WIN = std.os.windows;
    // 声明 kernel32 未导出的 GetDiskFreeSpaceExW
    extern "kernel32" fn GetDiskFreeSpaceExW(
        lpDirectoryName: ?[*:0]const u16,
        lpFreeBytesAvailable: ?*u64,
        lpTotalNumberOfBytes: ?*u64,
        lpTotalNumberOfFreeBytes: ?*u64,
    ) callconv(.winapi) i32;
    // 声明 kernel32 未导出的 GetSystemTimes（算 CPU 使用率）
    extern "kernel32" fn GetSystemTimes(
        lpIdleTime: ?*WIN.FILETIME,
        lpKernelTime: ?*WIN.FILETIME,
        lpUserTime: ?*WIN.FILETIME,
    ) callconv(.winapi) i32;
} else struct {};

/// 采样窗口（壳自持上次 /proc/stat 快照算 cpu 使用率）
var prev_cpu_ticks: u64 = 0;
var prev_cpu_idle: u64 = 0;

/// Windows 采样窗口（GetSystemTimes 的上次快照）
var win_prev_idle: u64 = 0;
var win_prev_total: u64 = 0;

/// FILETIME 转 u64（100ns 间隔）
fn filetimeToU64(ft: anytype) u64 {
    return (@as(u64, ft.dwHighDateTime) << 32) | @as(u64, ft.dwLowDateTime);
}

/// 读 /proc 文件全部内容到 buf，返回实际读取长度（失败返回 0）
fn readProcFile(path: []const u8, buf: []u8) usize {
    var f = std.fs.cwd().openFile(path, .{}) catch return 0;
    defer f.close();
    return f.readAll(buf) catch 0;
}

/// 在 /proc/meminfo 文本里找 key 对应的 KB 数值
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

/// 在 /proc/cpuinfo 里找 "model name" 行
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

/// 采样 /proc/stat 算 CPU 使用率百分比（0-100）
fn sampleCpuUsagePct(buf: []u8) u32 {
    var f = std.fs.cwd().openFile("/proc/stat", .{}) catch return 0;
    defer f.close();
    const n = f.readAll(buf) catch return 0;
    const text = buf[0..n];
    const line_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    var tokens = std.mem.tokenizeAny(u8, text[0..line_end], " \t");
    _ = tokens.next() orelse return 0;
    var sum: u64 = 0;
    var idle: u64 = 0;
    var idx: usize = 0;
    while (tokens.next()) |t| : (idx += 1) {
        const v = std.fmt.parseInt(u64, t, 10) catch continue;
        sum += v;
        if (idx == 3) idle = v;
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

/// Linux 网络 rx/tx MB（读 /sys/class/net/<iface>/statistics/）
/// 简单累加所有非 lo 网卡
fn linuxNetMb() struct { rx: u64, tx: u64 } {
    var rx_total: u64 = 0;
    var tx_total: u64 = 0;
    var dir = std.fs.cwd().openDir("/sys/class/net", .{ .iterate = true }) catch return .{ .rx = 0, .tx = 0 };
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        if (std.mem.eql(u8, entry.name, "lo")) continue;
        const rx_path = std.fmt.allocPrint(std.heap.page_allocator, "/sys/class/net/{s}/statistics/rx_bytes", .{entry.name}) catch continue;
        defer std.heap.page_allocator.free(rx_path);
        const tx_path = std.fmt.allocPrint(std.heap.page_allocator, "/sys/class/net/{s}/statistics/tx_bytes", .{entry.name}) catch continue;
        defer std.heap.page_allocator.free(tx_path);
        var buf: [32]u8 = undefined;
        if (readNumberFile(rx_path, &buf)) |rx| rx_total += rx;
        if (readNumberFile(tx_path, &buf)) |tx| tx_total += tx;
    }
    return .{ .rx = rx_total / (1024 * 1024), .tx = tx_total / (1024 * 1024) };
}

/// 读一个纯数字文件（如 /sys/.../rx_bytes），返回 u64
fn readNumberFile(path: []const u8, buf: *[32]u8) ?u64 {
    var f = std.fs.cwd().openFile(path, .{}) catch return null;
    defer f.close();
    const n = f.readAll(buf) catch return null;
    const txt = std.mem.trim(u8, buf[0..n], " \r\n");
    return std.fmt.parseInt(u64, txt, 10) catch null;
}

/// Linux GPU 探测：扫 /sys/class/drm/card*/device/uevent 的 DRIVER 行
/// 返回 count，把驱动名拼进 out（如 "i915,nouveau"）
fn linuxGpuCount() u32 {
    var count: u32 = 0;
    var dir = std.fs.cwd().openDir("/sys/class/drm", .{ .iterate = true }) catch return 0;
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        // 只统计 card*（不包括 card*-HDMI 等 connector）
        if (!std.mem.startsWith(u8, entry.name, "card")) continue;
        if (std.mem.indexOfScalar(u8, entry.name, '-') != null) continue; // connector
        const uevent_path = std.fmt.allocPrint(std.heap.page_allocator, "/sys/class/drm/{s}/device/uevent", .{entry.name}) catch continue;
        defer std.heap.page_allocator.free(uevent_path);
        var buf: [512]u8 = undefined;
        const n = readProcFile(uevent_path, &buf);
        const txt = buf[0..n];
        // 有 DRIVER= 行就算一块 GPU
        if (std.mem.indexOf(u8, txt, "DRIVER=") != null) count += 1;
    }
    return count;
}

/// Windows disk_free：GetDiskFreeSpaceExW（cwd 所在盘）
fn windowsDiskFreeBytes() u64 {
    if (comptime @import("builtin").os.tag != .windows) return 0;
    var free: u64 = 0;
    const ok = windows.GetDiskFreeSpaceExW(null, &free, null, null);
    if (ok == 0) return 0;
    return free;
}

/// Windows cpu 使用率：GetSystemTimes 差值（0-100）
fn windowsCpuUsagePct() u32 {
    if (comptime @import("builtin").os.tag != .windows) return 0;
    var idle: windows.WIN.FILETIME = undefined;
    var kernel: windows.WIN.FILETIME = undefined;
    var user: windows.WIN.FILETIME = undefined;
    const ok = windows.GetSystemTimes(&idle, &kernel, &user);
    if (ok == 0) return 0;
    const idle_t = filetimeToU64(idle);
    const total_t = filetimeToU64(kernel) + filetimeToU64(user);
    if (win_prev_total == 0) {
        win_prev_idle = idle_t;
        win_prev_total = total_t;
        return 0;
    }
    const dt = total_t - win_prev_total;
    const didle = idle_t -| win_prev_idle;
    win_prev_idle = idle_t;
    win_prev_total = total_t;
    if (dt == 0) return 0;
    const busy = dt - didle;
    return @intCast(busy * 100 / dt);
}

/// Windows GPU 探测：spawn `nvidia-smi -L`，数输出行数
/// 无 nvidia-smi（AMD/Intel 集显或无 GPU）返回 0
fn windowsGpuCount() u32 {
    if (comptime @import("builtin").os.tag != .windows) return 0;
    const Child = std.process.Child;
    var child = Child.init(&.{ "nvidia-smi", "-L" }, std.heap.page_allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;
    child.spawn() catch return 0;
    var buf: [512]u8 = undefined;
    var count: u32 = 0;
    if (child.stdout) |stdout| {
        while (true) {
            const n = stdout.read(&buf) catch break;
            if (n == 0) break;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                if (buf[i] == '\n') count += 1;
            }
        }
    }
    _ = child.wait() catch {};
    return count;
}

// ── Linux disk_free：raw statfs syscall ──────────────────────────
// Zig 0.14 无 statvfs 封装，自定 Statfs 结构 + 直接 syscall。
// 结构与 glibc statfs 对齐（f_bsize * f_bavail = 可用字节）。
const Statfs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64, // ← 普通用户可用字节
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i64,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

/// Linux disk_free（字节）：statfs 拿 cwd 所在分区可用空间
fn linuxDiskFreeBytes() u64 {
    if (comptime @import("builtin").os.tag != .linux) return 0;
    var buf: Statfs = undefined;
    // 用 cwd 相对路径 ""，statfs 接受空路径代表 cwd
    const path_z: [*:0]const u8 = "";
    // SYS_statfs: x86_64=99, arm=137。用 std.os.linux.SYS 常量。
    const SYS_statfs = std.os.linux.SYS.statfs;
    const rc = std.os.linux.syscall2(SYS_statfs, @intFromPtr(path_z), @intFromPtr(&buf));
    if (rc != 0) return 0;
    return @as(u64, @intCast(buf.f_bsize)) * buf.f_bavail;
}

/// 当前 CPU 架构标签名
fn archTagName() []const u8 {
    return @tagName(@import("builtin").target.cpu.arch);
}

/// 外网探活：spawn curl 测 TCP 握手延迟（ms），超时 3s
/// 返回 -1 = 失败/无外网；0 = 未知（首次）
/// 用 time_connect 字段（纯 TCP 握手，不含 HTTP 响应）
fn netProbeLatencyMs() i32 {
    const Child = std.process.Child;
    var child = Child.init(&.{ "curl", "-s", "-o", "/dev/null", "--max-time", "3", "-w", "%{time_connect}", "https://www.baidu.com" }, std.heap.page_allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;
    child.spawn() catch return -1;
    var buf: [64]u8 = undefined;
    var total: usize = 0;
    if (child.stdout) |stdout| {
        while (total < buf.len) {
            const n = stdout.read(buf[total..]) catch break;
            if (n == 0) break;
            total += n;
        }
    }
    _ = child.wait() catch {};
    if (total == 0) return -1;
    // 解析 "0.264351" → 264 ms
    const s = buf[0..total];
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return -1;
    // 整数部分（秒）
    const sec = std.fmt.parseInt(i32, s[0..dot], 10) catch return -1;
    // 小数部分（6 位微秒）
    const usec_str = s[dot + 1 .. @min(s.len, dot + 7)];
    const usec = std.fmt.parseInt(i32, usec_str, 10) catch return -1;
    return sec * 1000 + @divTrunc(usec, 1000);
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

    const cpu_cores: u32 = @intCast(std.Thread.getCpuCount() catch 4);

    if (comptime @import("builtin").os.tag == .linux) {
        // ── hw ──
        var cpu_model: [96]u8 = undefined;
        const n = readProcFile("/proc/cpuinfo", &scratch);
        const model = parseCpuModel(scratch[0..n], &cpu_model);

        const mn = readProcFile("/proc/meminfo", &scratch);
        const mem_total_kb = parseMemKb(scratch[0..mn], "MemTotal");
        const mem_total_mb = mem_total_kb / 1024;

        // disk_free：raw statfs syscall（cwd 所在分区可用字节）
        const disk_free_mb = linuxDiskFreeBytes() / (1024 * 1024);

        // ── sw ──
        var kernel: [64]u8 = undefined;
        const kn = readProcFile("/proc/sys/kernel/osrelease", &scratch);
        const ktxt = std.mem.trim(u8, scratch[0..kn], " \r\n");
        const km = @min(ktxt.len, kernel.len);
        @memcpy(kernel[0..km], ktxt[0..km]);

        // ── compute ──
        const cpu_pct = sampleCpuUsagePct(&scratch);
        var load_1: f64 = 0;
        var load_5: f64 = 0;
        const ln = readProcFile("/proc/loadavg", &scratch);
        var it = std.mem.tokenizeAny(u8, scratch[0..ln], " \t");
        if (it.next()) |a| load_1 = std.fmt.parseFloat(f64, a) catch 0;
        if (it.next()) |b| load_5 = std.fmt.parseFloat(f64, b) catch 0;

        // ── net ──
        const net = linuxNetMb();
        const probe_ms = netProbeLatencyMs();

        // ── gpu ──
        const gpu_count = linuxGpuCount();
        const tier = computeTier(cpu_cores, mem_total_mb, gpu_count);

        const written = std.fmt.bufPrint(buf,
            "{{\"hw\":{{\"arch\":\"{s}\",\"cpu_model\":\"{s}\",\"cpu_cores\":{d},\"mem_total_mb\":{d},\"disk_free_mb\":{d}}},\"sw\":{{\"os\":\"linux\",\"kernel\":\"{s}\",\"runtime\":\"wasmtime\"}},\"compute\":{{\"load_1\":{d:.2},\"load_5\":{d:.2},\"cpu_usage_pct\":{d},\"tier\":\"{s}\"}},\"net\":{{\"rx_mb\":{d},\"tx_mb\":{d},\"probe_ms\":{d}}},\"gpu\":{{\"count\":{d},\"devices\":[]}}}}",
            .{ archTagName(), model, cpu_cores, mem_total_mb, disk_free_mb, kernel[0..km], load_1, load_5, cpu_pct, tier, net.rx, net.tx, probe_ms, gpu_count },
        ) catch return 0;
        return written.len;
    } else if (comptime @import("builtin").os.tag == .windows) {
        // ── hw ──
        const mem_total_bytes = std.process.totalSystemMemory() catch 0;
        const mem_total_mb = mem_total_bytes / (1024 * 1024);
        const disk_free_mb = windowsDiskFreeBytes() / (1024 * 1024);

        // ── sw kernel：RtlGetVersion 拿 Windows 版本号
        var ver: std.os.windows.RTL_OSVERSIONINFOW = undefined;
        ver.dwOSVersionInfoSize = @sizeOf(@TypeOf(ver));
        _ = std.os.windows.ntdll.RtlGetVersion(&ver);
        var kernel: [32]u8 = undefined;
        const kver = std.fmt.bufPrint(&kernel, "{d}.{d}.{d}", .{ ver.dwMajorVersion, ver.dwMinorVersion, ver.dwBuildNumber }) catch "";

        // ── compute ──
        const cpu_pct = windowsCpuUsagePct();
        const gpu_count = windowsGpuCount();
        const tier = computeTier(cpu_cores, mem_total_mb, gpu_count);

        // ── net：Windows rx/tx 暂占位（需 iphlpapi FFI）；probe_ms 已探测
        const probe_ms = netProbeLatencyMs();
        const written = std.fmt.bufPrint(buf,
            "{{\"hw\":{{\"arch\":\"{s}\",\"cpu_model\":\"generic\",\"cpu_cores\":{d},\"mem_total_mb\":{d},\"disk_free_mb\":{d}}},\"sw\":{{\"os\":\"windows\",\"kernel\":\"{s}\",\"runtime\":\"wasmtime\"}},\"compute\":{{\"load_1\":0,\"load_5\":0,\"cpu_usage_pct\":{d},\"tier\":\"{s}\"}},\"net\":{{\"rx_mb\":0,\"tx_mb\":0,\"probe_ms\":{d}}},\"gpu\":{{\"count\":{d},\"devices\":[]}}}}",
            .{ archTagName(), cpu_cores, mem_total_mb, disk_free_mb, kver, cpu_pct, tier, probe_ms, gpu_count },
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
