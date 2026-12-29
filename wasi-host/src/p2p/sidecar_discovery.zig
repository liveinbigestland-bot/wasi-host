const std = @import("std");
const builtin = @import("builtin");
const discovery_mod = @import("discovery.zig");

const NodeState = discovery_mod.NodeState;
const DhtEntry = discovery_mod.DhtEntry;
const posix = std.posix;

pub const protocol_version = 1;
pub const network_protocol = "/wasi-host/1.0.0";
/// 给 sidecar 到期轮询和 IPC 回传预留时间（最多 250ms），避免两端同期限竞态。
const sidecar_deadline_grace_ms: u64 = 250;

pub const Options = struct {
    sidecar_path: []const u8,
    config_path: []const u8,
    request_timeout_ms: u64 = 10000,
    max_frame_bytes: u32 = 1048576,
};

const RequestKey = struct {
    epoch: u64,
    id: u64,
};

const Outcome = enum {
    waiting,
    response,
    remote_error,
    remote_timeout,
    remote_unavailable,
    unavailable,
};

const Pending = struct {
    outcome: Outcome = .waiting,
    payload: ?[]u8 = null,
    error_message: ?[]u8 = null,
};

const Hello = struct {
    v: u32,
    type: []const u8,
    token: []const u8,
    sidecar_version: []const u8,
    network_protocol: []const u8,
};

const HelloOk = struct {
    v: u32,
    type: []const u8,
    epoch: u64,
};

const Ready = struct {
    v: u32,
    type: []const u8,
    epoch: u64,
    peer_id: []const u8,
    listen_addrs: []const []const u8,
};

const StateWire = struct {
    management_id: []const u8,
    peer_id: []const u8,
    public_key: []const u8,
    listen_addrs: []const []const u8,
    external_addrs: []const []const u8,
    connected_peers: u32,
    routing_peers: u32,
    store_count: usize,
    autonat_status: []const u8,
    relay_enabled: bool,
    epoch: u64,
};

const EntryWire = struct {
    found: bool,
    key: []const u8,
    value: []const u8,
    owner: []const u8,
    permission: u8,
    version: u64,
};

const GetResult = struct {
    // 旧版 sidecar 的 not-found 响应可能只有 {"found":false}。
    entry: ?EntryWire = null,
};

const AcceptedResult = struct {
    accepted: bool = false,
    accepted_local: bool = false,
    /// 最终本地落盘状态：优先 accepted_local（新版 sidecar），fallback 旧版 accepted 字段
    pub fn localOk(self: @This()) bool {
        return self.accepted_local or self.accepted;
    }
};

const OkResult = struct {
    ok: bool,
};

/// 大端 u32 长度前缀编解码器。next() 返回的帧由调用方 allocator 拥有。
pub const FrameDecoder = struct {
    allocator: std.mem.Allocator,
    max_frame_bytes: u32,
    buffered: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator, max_frame_bytes: u32) FrameDecoder {
        return .{
            .allocator = allocator,
            .max_frame_bytes = max_frame_bytes,
            .buffered = std.ArrayList(u8).init(allocator),
        };
    }

    pub fn deinit(self: *FrameDecoder) void {
        self.buffered.deinit();
    }

    pub fn push(self: *FrameDecoder, bytes: []const u8) !void {
        try self.buffered.appendSlice(bytes);
        if (self.buffered.items.len >= 4) {
            const len = std.mem.readInt(u32, self.buffered.items[0..4], .big);
            if (len > self.max_frame_bytes) return error.FrameTooLarge;
        }
    }

    pub fn next(self: *FrameDecoder, allocator: std.mem.Allocator) !?[]u8 {
        if (self.buffered.items.len < 4) return null;
        const len: usize = std.mem.readInt(u32, self.buffered.items[0..4], .big);
        if (len > self.max_frame_bytes) return error.FrameTooLarge;
        if (self.buffered.items.len - 4 < len) return null;
        const frame = try allocator.dupe(u8, self.buffered.items[4 .. 4 + len]);
        const consumed = 4 + len;
        const remaining = self.buffered.items.len - consumed;
        std.mem.copyForwards(u8, self.buffered.items[0..remaining], self.buffered.items[consumed..]);
        self.buffered.shrinkRetainingCapacity(remaining);
        return frame;
    }
};

pub fn encodeFrame(allocator: std.mem.Allocator, payload: []const u8, max_frame_bytes: u32) ![]u8 {
    if (payload.len > max_frame_bytes or payload.len > std.math.maxInt(u32)) return error.FrameTooLarge;
    const result = try allocator.alloc(u8, payload.len + 4);
    std.mem.writeInt(u32, result[0..4], @intCast(payload.len), .big);
    @memcpy(result[4..], payload);
    return result;
}

const Process = struct {
    child: std.process.Child,
    argv: []const []const u8,
    job: if (builtin.os.tag == .windows) ?std.os.windows.HANDLE else void = if (builtin.os.tag == .windows) null else {},
    reaped: bool = false,

    fn init(allocator: std.mem.Allocator, path: []const u8) !Process {
        const argv = try allocator.alloc([]const u8, 1);
        argv[0] = path;
        return .{ .child = std.process.Child.init(argv, allocator), .argv = argv };
    }

    fn deinit(self: *Process, allocator: std.mem.Allocator) void {
        allocator.free(self.argv);
    }

    fn spawn(self: *Process, env: *const std.process.EnvMap, cwd: ?[]const u8) !void {
        self.child.stdin_behavior = .Ignore;
        self.child.stdout_behavior = .Ignore;
        self.child.stderr_behavior = .Pipe;
        self.child.env_map = env;
        self.child.cwd = cwd orelse std.fs.path.dirname(self.argv[0]);

        if (builtin.os.tag == .linux) {
            try spawnLinuxWithPdeathsig(&self.child);
        } else {
            try self.child.spawn();
        }

        if (builtin.os.tag == .windows) {
            const job = try createWindowsJob();
            errdefer std.os.windows.CloseHandle(job);
            if (windows_job.AssignProcessToJobObject(job, self.child.id) == 0) {
                return error.ProcessProtectionFailed;
            }
            self.job = job;
        }
    }

    /// 只检查退出状态；POSIX 下若已退出会同时 reap，finish() 不会再次 wait。
    fn pollExit(self: *Process) bool {
        if (self.reaped or self.child.term != null) return true;
        if (builtin.os.tag == .windows) {
            const result = std.os.windows.WaitForSingleObjectEx(self.child.id, 0, false);
            if (result == error.WaitTimeOut) return false;
            return true;
        } else {
            const result = posix.waitpid(self.child.id, posix.W.NOHANG);
            if (result.pid == 0) return false;
            if (result.pid != self.child.id) return false;
            self.child.term = statusToTerm(result.status);
            self.reaped = true;
            return true;
        }
    }

    fn terminate(self: *Process) void {
        if (self.pollExit()) return;
        if (builtin.os.tag == .windows) {
            if (self.job) |job| {
                _ = windows_job.TerminateJobObject(job, 1);
            } else {
                std.os.windows.TerminateProcess(self.child.id, 1) catch {};
            }
        } else {
            posix.kill(self.child.id, posix.SIG.KILL) catch {};
        }
    }

    fn finish(self: *Process) void {
        if (!self.reaped) {
            _ = self.child.wait() catch null;
            self.reaped = true;
        } else if (builtin.os.tag != .windows) {
            if (self.child.stdin) |*file| {
                file.close();
                self.child.stdin = null;
            }
            if (self.child.stdout) |*file| {
                file.close();
                self.child.stdout = null;
            }
            if (self.child.stderr) |*file| {
                file.close();
                self.child.stderr = null;
            }
        }
        if (builtin.os.tag == .windows) {
            if (self.job) |job| std.os.windows.CloseHandle(job);
            self.job = null;
        }
    }
};

fn statusToTerm(status: u32) std.process.Child.Term {
    return if (posix.W.IFEXITED(status))
        .{ .Exited = posix.W.EXITSTATUS(status) }
    else if (posix.W.IFSIGNALED(status))
        .{ .Signal = posix.W.TERMSIG(status) }
    else if (posix.W.IFSTOPPED(status))
        .{ .Stopped = posix.W.STOPSIG(status) }
    else
        .{ .Unknown = status };
}

/// std.process.Child 没有 pre-exec hook；这里仅实现本模块需要的 stdio/env，
/// 并在 exec 前设置 PDEATHSIG。所有分配均在 fork 前完成。
fn spawnLinuxWithPdeathsig(child: *std.process.Child) !void {
    if (builtin.os.tag != .linux) unreachable;
    var arena_state = std.heap.ArenaAllocator.init(child.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv_buf = try arena.allocSentinel(?[*:0]const u8, child.argv.len, null);
    for (child.argv, 0..) |arg, i| argv_buf[i] = (try arena.dupeZ(u8, arg)).ptr;
    const envp = try std.process.createEnvironFromMap(arena, child.env_map.?, .{});
    const dev_null = try posix.openZ("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    errdefer posix.close(dev_null);
    const parent_pid = std.os.linux.getpid();

    // 如果要求 capture stderr，创建 pipe
    var stderr_pipe: ?[2]posix.fd_t = null;
    if (child.stderr_behavior == .Pipe) {
        stderr_pipe = posix.pipe() catch |e| {
            std.log.err("posix.pipe() failed: {!}", .{e});
            return error.SpawnFailed;
        };
    } else {
        std.debug.print("[PROCESS] stderr_behavior is not .Pipe, got {}\n", .{child.stderr_behavior});
    }

    const pid = try posix.fork();
    if (pid == 0) {
        _ = posix.prctl(.SET_PDEATHSIG, .{posix.SIG.KILL}) catch posix.exit(126);
        if (std.os.linux.getppid() != parent_pid) posix.exit(126);
        posix.dup2(dev_null, posix.STDIN_FILENO) catch posix.exit(126);
        posix.dup2(dev_null, posix.STDOUT_FILENO) catch posix.exit(126);
        if (stderr_pipe) |pipe| {
            posix.close(pipe[0]); // 关闭读端（子进程不需要）
            posix.dup2(pipe[1], posix.STDERR_FILENO) catch posix.exit(126);
            posix.close(pipe[1]);
        } else {
            posix.dup2(dev_null, posix.STDERR_FILENO) catch posix.exit(126);
        }
        posix.execvpeZ(argv_buf[0].?, argv_buf.ptr, envp.ptr) catch posix.exit(127);
    }

    posix.close(dev_null);
    if (stderr_pipe) |pipe| {
        posix.close(pipe[1]); // 关闭写端（父进程只需要读端）
        child.stderr = .{ .handle = pipe[0] };
    }
    child.id = pid;
    child.term = null;
    child.err_pipe = null;
    child.stdin = null;
    child.stdout = null;
}

const windows_job = struct {
    const BasicLimit = extern struct {
        PerProcessUserTimeLimit: i64 = 0,
        PerJobUserTimeLimit: i64 = 0,
        LimitFlags: u32 = 0,
        MinimumWorkingSetSize: usize = 0,
        MaximumWorkingSetSize: usize = 0,
        ActiveProcessLimit: u32 = 0,
        Affinity: usize = 0,
        PriorityClass: u32 = 0,
        SchedulingClass: u32 = 0,
    };
    const IoCounters = extern struct {
        ReadOperationCount: u64 = 0,
        WriteOperationCount: u64 = 0,
        OtherOperationCount: u64 = 0,
        ReadTransferCount: u64 = 0,
        WriteTransferCount: u64 = 0,
        OtherTransferCount: u64 = 0,
    };
    const ExtendedLimit = extern struct {
        BasicLimitInformation: BasicLimit = .{},
        IoInfo: IoCounters = .{},
        ProcessMemoryLimit: usize = 0,
        JobMemoryLimit: usize = 0,
        PeakProcessMemoryUsed: usize = 0,
        PeakJobMemoryUsed: usize = 0,
    };

    extern "kernel32" fn CreateJobObjectW(?*const anyopaque, ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(std.os.windows.HANDLE, c_int, *const anyopaque, u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(std.os.windows.HANDLE, std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn TerminateJobObject(std.os.windows.HANDLE, u32) callconv(.winapi) std.os.windows.BOOL;
};

fn createWindowsJob() !std.os.windows.HANDLE {
    if (builtin.os.tag != .windows) unreachable;
    const job = windows_job.CreateJobObjectW(null, null) orelse return error.ProcessProtectionFailed;
    errdefer std.os.windows.CloseHandle(job);
    var info: windows_job.ExtendedLimit = .{};
    info.BasicLimitInformation.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if (windows_job.SetInformationJobObject(job, 9, &info, @sizeOf(windows_job.ExtendedLimit)) == 0) {
        return error.ProcessProtectionFailed;
    }
    return job;
}

const Core = struct {
    allocator: std.mem.Allocator,
    sidecar_path: []u8,
    config_path: []u8,
    request_timeout_ms: u64,
    /// core_tick 路径的短超时（默认 2s）。避免 discover/publish 周期 sidecar 卡死时
    /// 主循环阻塞 10s。control handler 路径仍用 request_timeout_ms（10s）。
    tick_timeout_ms: u64 = 2000,
    /// 主线程 coreTick() 期间置 true，dhtGetFn/dhtPutFn 据此选短超时。
    /// 副作用：core_tick 期间并发的 control handler dht_get 也会用短超时，可接受。
    in_tick: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    max_frame_bytes: u32,

    mutex: std.Thread.Mutex = .{},
    condition: std.Thread.Condition = .{},
    writer_mutex: std.Thread.Mutex = .{},
    pending: std.AutoHashMap(RequestKey, *Pending),
    next_id: u64 = 1,
    refs: usize = 1,
    stopping: bool = false,
    ready: bool = false,
    disconnected: bool = false,
    epoch: u64 = 0,
    stream: ?std.net.Stream = null,
    listener: ?std.net.Server = null,
    process: ?*Process = null,
    reader_thread: ?std.Thread = null,
    stderr_thread: ?std.Thread = null,
    monitor_thread: ?std.Thread = null,
    last_recv_ms: i64 = 0,
    current_token: [64]u8 = [_]u8{0} ** 64,

    restart_times: [6]i64 = [_]i64{0} ** 6,
    restart_count: usize = 0,
    restart_index: usize = 0,
    restart_delay_ms: u64 = 250,

    stderr_window_ms: i64 = 0,
    stderr_lines: u32 = 0,
    stderr_suppressed: u32 = 0,

    /// IPC 分片响应累积缓冲（reader 线程单写，routeFrame 单线程消费，无需额外锁）。
    /// Rust 对超大响应（fetch_parallel 全量 wasm）先发 `topic=ipc_chunk` 事件流，
    /// 最后发只带 `{chunked:true,total:N}` 元数据的响应帧。reader 把 chunk 按 offset
    /// 拼进 chunk_buf；收到最终帧时若识别 chunked:true，就用 chunk_buf 拼成的完整
    /// JSON 字节替代元数据作为该请求的 payload。
    chunk_buf: std.ArrayList(u8) = std.ArrayList(u8).init(std.heap.page_allocator),
    chunk_id: ?u64 = null,
    chunk_total: u64 = 0,

    /// P1: 事件回调 — Rust sidecar 主动推送事件时调用。
    /// main.zig 注册这个回调 → 写 inbox/ 文件 → Core drainInbox 处理。
    /// ctx 由注册方提供（main.zig 传 g_alloc 或 null）。
    on_event: ?*const fn (ctx: ?*anyopaque, topic: []const u8, payload_json: []const u8) void = null,
    on_event_ctx: ?*anyopaque = null,

    fn create(allocator: std.mem.Allocator, options: Options) !*Core {
        if (options.max_frame_bytes == 0) return error.InvalidFrameLimit;
        if (options.request_timeout_ms == 0) return error.InvalidTimeout;
        const path = if (options.sidecar_path.len == 0)
            try defaultSidecarPath(allocator)
        else
            try allocator.dupe(u8, options.sidecar_path);
        errdefer allocator.free(path);
        const config = try std.fs.cwd().realpathAlloc(allocator, options.config_path);
        errdefer allocator.free(config);
        const self = try allocator.create(Core);
        self.* = .{
            .allocator = allocator,
            .sidecar_path = path,
            .config_path = config,
            .request_timeout_ms = options.request_timeout_ms,
            .max_frame_bytes = options.max_frame_bytes,
            .pending = std.AutoHashMap(RequestKey, *Pending).init(allocator),
            .next_id = 1,
        };
        return self;
    }

    fn acquire(self: *Core) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return error.SidecarUnavailable;
        self.refs += 1;
    }

    fn release(self: *Core) void {
        self.mutex.lock();
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        const destroy = self.refs == 0;
        self.mutex.unlock();
        if (!destroy) return;
        std.debug.assert(self.pending.count() == 0);
        self.pending.deinit();
        self.allocator.free(self.sidecar_path);
        self.allocator.free(self.config_path);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn isStopping(self: *Core) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.stopping;
    }

    fn stop(self: *Core) void {
        self.mutex.lock();
        if (!self.stopping) {
            self.stopping = true;
            self.failAllPendingLocked();
        }
        const stream = self.stream;
        self.condition.broadcast();
        self.mutex.unlock();

        if (self.monitor_thread == null) {
            if (stream) |s| posix.shutdown(s.handle, .both) catch {};
        }
        if (self.monitor_thread) |thread| {
            thread.join();
            self.monitor_thread = null;
        } else {
            self.cleanupSession(null);
        }
        self.release();
    }

    fn startThreadsInitial(self: *Core) !void {
        if (self.process.?.child.stderr) |stderr| {
            self.stderr_thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, stderrMain, .{ self, stderr });
            errdefer {
                self.process.?.terminate();
                self.stderr_thread.?.join();
                self.stderr_thread = null;
            }
        }
        self.reader_thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, readerMain, .{ self, self.stream.?, self.epoch });
        errdefer {
            posix.shutdown(self.stream.?.handle, .both) catch {};
            self.reader_thread.?.join();
            self.reader_thread = null;
        }
        self.monitor_thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, monitorMain, .{self});
    }

    fn startIoThreads(self: *Core) !void {
        if (self.process.?.child.stderr) |stderr| {
            self.stderr_thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, stderrMain, .{ self, stderr });
            std.log.info("stderr reader thread spawned", .{});
            errdefer {
                self.process.?.terminate();
                self.stderr_thread.?.join();
                self.stderr_thread = null;
            }
        } else {
            std.debug.print("[MONITOR] no stderr pipe available for sidecar\n", .{});
        }
        self.reader_thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, readerMain, .{ self, self.stream.?, self.epoch });
    }

    fn nextIdLocked(self: *Core) RequestKey {
        while (true) {
            const id = self.next_id;
            self.next_id +%= 1;
            if (self.next_id == 0) self.next_id = 1;
            const key = RequestKey{ .epoch = self.epoch, .id = id };
            if (!self.pending.contains(key)) return key;
        }
    }

    fn markDisconnected(self: *Core, epoch: u64) void {
        self.mutex.lock();
        const now = std.time.milliTimestamp();
        const since_last_recv = now - self.last_recv_ms;
        std.debug.print("[DISCONNECT] markDisconnected(epoch={d}, core.epoch={d}, ready={}, disconnected_before={}, since_last_recv={d}ms)\n", .{ epoch, self.epoch, self.ready, self.disconnected, since_last_recv });
        if (self.epoch == epoch) {
            // Fresh start grace period: 15s 内的 IPC 抖动不触发 disconnect
            const grace = 15 * std.time.ms_per_s;
            if (since_last_recv < grace) {
                std.debug.print("[DISCONNECT] grace period ({d}ms < {d}ms), DEFER disconnected\n", .{ since_last_recv, grace });
                self.condition.broadcast();
                self.mutex.unlock();
                return;
            }
            self.disconnected = true;
            self.ready = false;
            self.failAllPendingLocked();
        }
        self.condition.broadcast();
        self.mutex.unlock();
    }

    fn recordRestart(self: *Core, now: i64) void {
        self.restart_times[self.restart_index] = now;
        self.restart_index = (self.restart_index + 1) % self.restart_times.len;
        self.restart_count = @min(self.restart_count + 1, self.restart_times.len);
    }

    fn restartThrottleMs(self: *Core, now: i64) u64 {
        if (self.restart_count < self.restart_times.len) return 0;
        const until = self.restart_times[self.restart_index] + 60 * std.time.ms_per_s;
        return if (until > now) @intCast(until - now) else 0;
    }

    fn waitInterruptible(self: *Core, duration_ms: u64) bool {
        const deadline = std.time.milliTimestamp() + @as(i64, @intCast(duration_ms));
        while (!self.isStopping()) {
            const now = std.time.milliTimestamp();
            if (now >= deadline) return true;
            const wait_ms: i64 = @min(@as(i64, 50), deadline - now);
            std.time.sleep(@intCast(wait_ms * std.time.ns_per_ms));
        }
        return false;
    }

    fn startSession(self: *Core) !void {
        if (self.isStopping()) return error.SidecarUnavailable;
        self.epoch +%= 1;
        if (self.epoch == 0) self.epoch = 1;
        const epoch = self.epoch;
        self.disconnected = false;

        var random_token: [32]u8 = undefined;
        std.crypto.random.bytes(&random_token);
        const token = std.fmt.bytesToHex(random_token, .lower);
        defer {
            @memset(&random_token, 0);
            @memset(@constCast(&token), 0);
        }
        self.mutex.lock();
        self.current_token = token;
        self.mutex.unlock();

        var server = try std.net.Address.listen(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0), .{ .kernel_backlog = 1 });
        self.listener = server;
        const address_text = try std.fmt.allocPrint(self.allocator, "127.0.0.1:{d}", .{server.listen_address.getPort()});
        defer self.allocator.free(address_text);

        var env = try std.process.getEnvMap(self.allocator);
        defer {
            var it = env.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, "WASI_HOST_P2P_IPC_TOKEN")) {
                    @memset(@constCast(entry.value_ptr.*), 0);
                }
            }
            env.deinit();
        }
        try env.put("WASI_HOST_P2P_IPC_ADDR", address_text);
        try env.put("WASI_HOST_P2P_IPC_TOKEN", &token);
        try env.put("WASI_HOST_P2P_CONFIG", self.config_path);
        const process = try self.allocator.create(Process);
        process.* = try Process.init(self.allocator, self.sidecar_path);
        self.process = process;
        self.recordRestart(std.time.milliTimestamp());
        // 用 config 文件所在目录作为 sidecar cwd（key_file、data_dir 都是相对路径）
        const cfg_dir = std.fs.path.dirname(self.config_path);
        try process.spawn(&env, cfg_dir);
        std.debug.print("[START] sidecar spawned\n", .{});

        const deadline = std.time.milliTimestamp() + @as(i64, @intCast(self.request_timeout_ms));
        const connection = self.acceptWithDeadline(deadline) catch |err| {
            std.debug.print("[START] acceptWithDeadline failed {!}\n", .{err});
            if (process.pollExit()) {
                if (process.child.stderr) |stderr| {
                    var buffer: [8192]u8 = undefined;
                    const count = stderr.read(&buffer) catch 0;
                    if (count > 0) std.debug.print("[START] sidecar stderr before exit: {s}\n", .{buffer[0..count]});
                }
            }
            return err;
        };
        server.deinit();
        self.listener = null;
        const stream = connection.stream;
        self.stream = stream;
        try setNonblocking(stream.handle);
        std.debug.print("[START] accept OK, doing handshake...\n", .{});
        try self.handshake(stream, epoch, &token, deadline);
        std.debug.print("[START] handshake OK! marking ready\n", .{});

        self.mutex.lock();
        self.ready = true;
        self.last_recv_ms = std.time.milliTimestamp();
        self.condition.broadcast();
        self.mutex.unlock();
    }

    fn acceptWithDeadline(self: *Core, deadline: i64) !std.net.Server.Connection {
        while (true) {
            if (self.isStopping()) return error.SidecarUnavailable;
            if (self.process) |process| {
                if (process.pollExit()) return error.SidecarUnavailable;
            }
            const now = std.time.milliTimestamp();
            if (now >= deadline) return error.Timeout;
            var fds = [_]posix.pollfd{.{
                .fd = self.listener.?.stream.handle,
                .events = posix.POLL.IN,
                .revents = 0,
            }};
            const wait_ms: i32 = @intCast(@min(@as(i64, 50), deadline - now));
            _ = try posix.poll(&fds, wait_ms);
            if ((fds[0].revents & posix.POLL.IN) != 0) return self.listener.?.accept();
            if ((fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0) return error.SidecarUnavailable;
        }
    }

    fn handshake(self: *Core, stream: std.net.Stream, epoch: u64, token: *const [64]u8, deadline: i64) !void {
        const hello_frame = try readFrameDeadline(self.allocator, stream, self.max_frame_bytes, deadline);
        defer self.allocator.free(hello_frame);
        var hello_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer hello_arena.deinit();
        const hello = std.json.parseFromSlice(Hello, hello_arena.allocator(), hello_frame, .{ .ignore_unknown_fields = true }) catch return error.ProtocolError;
        if (hello.value.v != protocol_version or
            !std.mem.eql(u8, hello.value.type, "hello") or
            !std.mem.eql(u8, hello.value.network_protocol, network_protocol) or
            hello.value.sidecar_version.len == 0 or
            hello.value.token.len != token.len)
        {
            return error.ProtocolError;
        }
        const supplied: *const [64]u8 = hello.value.token[0..64];
        if (!std.crypto.timing_safe.eql([64]u8, supplied.*, token.*)) return error.InvalidToken;

        const hello_ok = try std.json.stringifyAlloc(self.allocator, HelloOk{ .v = 1, .type = "hello_ok", .epoch = epoch }, .{});
        defer self.allocator.free(hello_ok);
        try writeFrameDeadline(stream, hello_ok, self.max_frame_bytes, deadline);

        const ready_frame = try readFrameDeadline(self.allocator, stream, self.max_frame_bytes, deadline);
        defer self.allocator.free(ready_frame);
        var ready_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer ready_arena.deinit();
        const ready = std.json.parseFromSlice(Ready, ready_arena.allocator(), ready_frame, .{ .ignore_unknown_fields = true }) catch return error.ProtocolError;
        if (ready.value.v != protocol_version or
            ready.value.epoch != epoch or
            !std.mem.eql(u8, ready.value.type, "ready") or
            ready.value.peer_id.len == 0)
        {
            return error.ProtocolError;
        }
    }

    fn cleanupSession(self: *Core, graceful_deadline: ?i64) void {
        self.mutex.lock();
        self.ready = false;
        self.disconnected = true;
        self.failAllPendingLocked();
        self.writer_mutex.lock();
        const stream = self.stream;
        self.stream = null;
        self.mutex.unlock();
        if (stream) |s| posix.shutdown(s.handle, .both) catch {};
        self.writer_mutex.unlock();
        self.condition.broadcast();

        if (self.reader_thread) |thread| {
            thread.join();
            self.reader_thread = null;
        }
        if (stream) |s| s.close();

        if (self.process) |process| {
            // 无论是否有 graceful_deadline，都必须等旧 sidecar 完全退出
            // 否则旧进程还占着 20808 等端口，新 sidecar bind 会 EADDRINUSE
            if (graceful_deadline) |deadline| {
                while (!process.pollExit() and std.time.milliTimestamp() < deadline) {
                    std.time.sleep(25 * std.time.ns_per_ms);
                }
            }
            if (!process.pollExit()) process.terminate();
            // terminate 后再等最多 2s 让 sidecar 完全退出并释放资源
            const force_deadline = std.time.milliTimestamp() + 2000;
            while (!process.pollExit() and std.time.milliTimestamp() < force_deadline) {
                std.time.sleep(25 * std.time.ns_per_ms);
            }
            std.debug.print("[CLEANUP] old sidecar exited={} graceful={}\n", .{ process.pollExit(), graceful_deadline != null });
            if (self.stderr_thread) |thread| {
                thread.join();
                self.stderr_thread = null;
            }
            process.finish();
            process.deinit(self.allocator);
            self.allocator.destroy(process);
            self.process = null;
        }
        if (self.listener) |*listener| {
            listener.deinit();
            self.listener = null;
        }
        self.mutex.lock();
        @memset(&self.current_token, 0);
        self.condition.broadcast();
        self.mutex.unlock();
    }

    fn failAllPendingLocked(self: *Core) void {
        var it = self.pending.iterator();
        while (it.next()) |entry| {
            const pending = entry.value_ptr.*;
            if (pending.outcome == .waiting) pending.outcome = .unavailable;
        }
    }
};

fn defaultSidecarPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try std.fs.selfExeDirPathAlloc(allocator);
    defer allocator.free(dir);
    const name = if (builtin.os.tag == .windows) "wasi-host-p2pd.exe" else "wasi-host-p2pd";
    return std.fs.path.join(allocator, &.{ dir, name });
}

fn setNonblocking(handle: posix.socket_t) !void {
    if (builtin.os.tag == .windows) {
        var mode: c_ulong = 1;
        if (std.os.windows.ws2_32.ioctlsocket(handle, std.os.windows.ws2_32.FIONBIO, &mode) == std.os.windows.ws2_32.SOCKET_ERROR) {
            return error.SidecarUnavailable;
        }
    } else {
        const flags = try posix.fcntl(handle, posix.F.GETFL, 0);
        // O_NONBLOCK = 0x800 on x86_64 Linux
        _ = try posix.fcntl(handle, posix.F.SETFL, flags | @as(usize, 0x800));
    }
}

fn remainingMs(deadline: i64) !u64 {
    const remaining = deadline - std.time.milliTimestamp();
    if (remaining <= 0) return error.Timeout;
    return @intCast(remaining);
}

fn waitSocket(handle: posix.socket_t, events: i16, deadline: i64) !void {
    var fds = [_]posix.pollfd{.{ .fd = handle, .events = events, .revents = 0 }};
    const remaining = try remainingMs(deadline);
    const wait_ms: i32 = @intCast(@min(remaining, std.math.maxInt(i32)));
    _ = try posix.poll(&fds, wait_ms);
    if ((fds[0].revents & (posix.POLL.ERR | posix.POLL.NVAL)) != 0) return error.SidecarUnavailable;
    if ((fds[0].revents & events) == 0) {
        if ((fds[0].revents & posix.POLL.HUP) != 0 and events == posix.POLL.IN) return;
        return error.Timeout;
    }
}

fn readSome(stream: std.net.Stream, buffer: []u8) !usize {
    return posix.recv(stream.handle, buffer, 0) catch |err| switch (err) {
        error.WouldBlock => error.WouldBlock,
        else => error.SidecarUnavailable,
    };
}

fn readExactDeadline(stream: std.net.Stream, output: []u8, deadline: i64) !void {
    var offset: usize = 0;
    while (offset < output.len) {
        waitSocket(stream.handle, posix.POLL.IN, deadline) catch |err| return err;
        const count = readSome(stream, output[offset..]) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => |e| return e,
        };
        if (count == 0) return error.SidecarUnavailable;
        offset += count;
    }
}

fn readFrameDeadline(allocator: std.mem.Allocator, stream: std.net.Stream, max_frame_bytes: u32, deadline: i64) ![]u8 {
    var header: [4]u8 = undefined;
    try readExactDeadline(stream, &header, deadline);
    const len = std.mem.readInt(u32, &header, .big);
    if (len > max_frame_bytes) return error.FrameTooLarge;
    const frame = try allocator.alloc(u8, len);
    errdefer allocator.free(frame);
    try readExactDeadline(stream, frame, deadline);
    return frame;
}

fn writeFrameDeadline(stream: std.net.Stream, payload: []const u8, max_frame_bytes: u32, deadline: i64) !void {
    var header: [4]u8 = undefined;
    if (payload.len > max_frame_bytes or payload.len > std.math.maxInt(u32)) return error.FrameTooLarge;
    std.mem.writeInt(u32, &header, @intCast(payload.len), .big);
    var header_offset: usize = 0;
    var payload_offset: usize = 0;
    while (header_offset < 4 or payload_offset < payload.len) {
        waitSocket(stream.handle, posix.POLL.OUT, deadline) catch |err| return err;
        if (header_offset < 4) {
            const count = posix.send(stream.handle, header[header_offset..], 0) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return error.SidecarUnavailable,
            };
            header_offset += count;
        } else {
            const count = posix.send(stream.handle, payload[payload_offset..], 0) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return error.SidecarUnavailable,
            };
            payload_offset += count;
        }
    }
}

fn jsonU64(value: std.json.Value) ?u64 {
    return switch (value) {
        .integer => |signed| if (signed >= 0) @as(u64, @intCast(signed)) else null,
        // std.json.Value 将超出 i64 的整数保留为 number_string；Rust 端 ID 是 u64。
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch null,
        else => null,
    };
}

/// 处理分片响应的 chunk 事件：把 base64 chunk 按 offset 累积到 core.chunk_buf。
/// reader 线程单写，与 takeChunkedPayload（也在 reader 线程）严格串行，无需锁。
fn handleChunkEvent(core: *Core, payload: std.json.Value) !void {
    if (payload != .object) return;
    const obj = payload.object;
    const id_v = obj.get("id") orelse return;
    const offset_v = obj.get("offset") orelse return;
    const total_v = obj.get("total") orelse return;
    const data_v = obj.get("data") orelse return;
    if (id_v != .integer or offset_v != .integer or total_v != .integer or data_v != .string) return;
    if (id_v.integer < 0 or offset_v.integer < 0 or total_v.integer < 0) return;

    const id: u64 = @intCast(id_v.integer);
    const offset: usize = @intCast(offset_v.integer);
    const total: usize = @intCast(total_v.integer);
    const data_b64 = data_v.string;

    // 新的一组分片：重置缓冲
    if (core.chunk_id != id) {
        core.chunk_buf.clearRetainingCapacity();
        core.chunk_id = id;
        core.chunk_total = @intCast(total);
    }

    // 解码 base64
    const dec = std.base64.standard.Decoder;
    const decoded_len = dec.calcSizeForSlice(data_b64) catch return;
    var decoded: [256 * 1024]u8 = undefined;
    if (decoded_len > decoded.len) return;
    dec.decode(decoded[0..decoded_len], data_b64) catch return;

    // 按 offset 写入（允许乱序：offset 之前已有数据时直接覆盖写入）
    if (offset + decoded_len > core.chunk_buf.items.len) {
        core.chunk_buf.resize(offset + decoded_len) catch return;
    }
    @memcpy(core.chunk_buf.items[offset .. offset + decoded_len], decoded[0..decoded_len]);
}

/// 收到分片响应的最终帧后，把累积的 chunk_buf 重组为完整 JSON 字节并返回。
/// 调用后缓冲清空，供下一组分片复用。
fn takeChunkedPayload(core: *Core, response_id: u64) ![]u8 {
    if (core.chunk_id != response_id) return error.ProtocolError;
    // 完整性校验：累积字节数应等于 total
    if (core.chunk_buf.items.len != core.chunk_total) return error.ProtocolError;
    const payload = try core.allocator.dupe(u8, core.chunk_buf.items);
    core.chunk_buf.clearRetainingCapacity();
    core.chunk_id = null;
    core.chunk_total = 0;
    return payload;
}

fn routeFrame(core: *Core, connection_epoch: u64, frame: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(core.allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), frame, .{}) catch return error.ProtocolError;
    if (parsed.value != .object) return error.ProtocolError;
    const object = parsed.value.object;
    const version = object.get("v") orelse return error.ProtocolError;
    if (version != .integer or version.integer != protocol_version) return error.ProtocolError;

    const epoch_value = object.get("epoch");
    if (epoch_value) |value| {
        if (value != .integer or value.integer < 0) return error.ProtocolError;
        if (@as(u64, @intCast(value.integer)) != connection_epoch) return; // 旧 epoch 或迟到响应
    }

    const id_value = object.get("id") orelse {
        // state/log/event 等异步通知没有 id，只分流，不关联任何 pending。
        if (object.get("type")) |kind| {
            if (kind == .string and std.mem.eql(u8, kind.string, "event")) {
                const topic = object.get("topic") orelse return;
                const payload = object.get("payload") orelse return;
                if (topic != .string) return;
                // 分片响应 chunk：累积到 core.chunk_buf，不转发给 on_event
                if (std.mem.eql(u8, topic.string, "ipc_chunk")) {
                    return handleChunkEvent(core, payload);
                }
                // P1: 拓扑变化事件推送 — 转发给注册的 on_event 回调
                var payload_buf = std.ArrayList(u8).init(core.allocator);
                defer payload_buf.deinit();
                std.json.stringify(payload, .{}, payload_buf.writer()) catch return;
                if (core.on_event) |cb| {
                    cb(core.on_event_ctx, topic.string, payload_buf.items);
                }
                return;
            }
            if (kind == .string and (std.mem.eql(u8, kind.string, "state") or std.mem.eql(u8, kind.string, "log"))) return;
        }
        return;
    };
    const response_id = jsonU64(id_value) orelse return error.ProtocolError;
    if (epoch_value == null) return error.ProtocolError;
    const key = RequestKey{ .epoch = connection_epoch, .id = response_id };

    core.mutex.lock();
    const pending = core.pending.get(key) orelse {
        core.mutex.unlock();
        return; // 超时后或从未识别的 id
    };
    if (pending.outcome != .waiting) {
        core.mutex.unlock();
        return;
    }
    core.mutex.unlock();

    if (object.get("result")) |result| {
        // 分片响应的最终帧：result = {chunked:true,total:N}，真实数据在 core.chunk_buf。
        // 用重组的完整 JSON 字节替代元数据作为 payload。
        const is_chunked = result == .object and result.object.get("chunked") != null;
        const payload = if (is_chunked)
            try takeChunkedPayload(core, response_id)
        else
            try std.json.stringifyAlloc(core.allocator, result, .{});
        core.mutex.lock();
        if (core.pending.get(key)) |current| {
            if (current == pending and current.outcome == .waiting) {
                current.payload = payload;
                current.outcome = .response;
            } else {
                core.allocator.free(payload);
            }
        } else {
            core.allocator.free(payload);
        }
        core.condition.broadcast();
        core.mutex.unlock();
        return;
    }
    if (object.get("error")) |rpc_error| {
        if (rpc_error != .object) return error.ProtocolError;
        const code = rpc_error.object.get("code") orelse return error.ProtocolError;
        const message = rpc_error.object.get("message") orelse return error.ProtocolError;
        if ((code != .string and code != .integer) or message != .string) return error.ProtocolError;
        const outcome: Outcome = if (code == .string and std.mem.eql(u8, code.string, "timeout"))
            .remote_timeout
        else if (code == .string and std.mem.eql(u8, code.string, "unavailable"))
            .remote_unavailable
        else
            .remote_error;
        const message_copy = core.allocator.dupe(u8, message.string) catch null;
        core.mutex.lock();
        if (core.pending.get(key)) |current| {
            if (current == pending and current.outcome == .waiting) {
                current.outcome = outcome;
                current.error_message = message_copy;
            } else if (message_copy) |text| {
                core.allocator.free(text);
            }
        } else if (message_copy) |text| {
            core.allocator.free(text);
        }
        core.condition.broadcast();
        core.mutex.unlock();
        return;
    }
    return error.ProtocolError;
}

fn readerMain(core: *Core, stream: std.net.Stream, epoch: u64) void {
    var decoder = FrameDecoder.init(core.allocator, core.max_frame_bytes);
    defer decoder.deinit();
    var buffer: [16 * 1024]u8 = undefined;
    while (!core.isStopping()) {
        var fds = [_]posix.pollfd{.{ .fd = stream.handle, .events = posix.POLL.IN, .revents = 0 }};
        const count = posix.poll(&fds, 100) catch |err| {
            std.debug.print("[READER] poll error {!}\n", .{err});
            break;
        };
        if (count == 0) continue;
        if ((fds[0].revents & (posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
            std.debug.print("[READER] poll revent ERR/NVAL revents={x}\n", .{fds[0].revents});
            break;
        }
        if ((fds[0].revents & posix.POLL.IN) == 0) {
            if ((fds[0].revents & posix.POLL.HUP) != 0) {
                std.debug.print("[READER] poll HUP revents={x}\n", .{fds[0].revents});
                break;
            }
            continue;
        }
        const read_count = readSome(stream, &buffer) catch |err| {
            std.debug.print("[READER] readSome error {!}\n", .{err});
            break;
        };
        if (read_count == 0) {
            std.debug.print("[READER] EOF (sidecar closed IPC)\n", .{});
            break;
        }
        core.last_recv_ms = std.time.milliTimestamp();
        decoder.push(buffer[0..read_count]) catch |err| {
            std.debug.print("[READER] decoder.push error {!} (read_count={d})\n", .{ err, read_count });
            break;
        };
        while (true) {
            const maybe_frame = decoder.next(core.allocator) catch |err| {
                std.debug.print("[READER] decoder.next error {!}\n", .{err});
                return core.markDisconnected(epoch);
            };
            const frame = maybe_frame orelse break;
            defer core.allocator.free(frame);
            routeFrame(core, epoch, frame) catch |err| {
                std.debug.print("[READER] routeFrame error {!} frame={s}\n", .{ err, frame[0..@min(frame.len, 200)] });
                return core.markDisconnected(epoch);
            };
        }
    }
    core.markDisconnected(epoch);
}

fn stderrMain(core: *Core, file: std.fs.File) void {
    var read_buffer: [4096]u8 = undefined;
    var line: [4096]u8 = undefined;
    var line_len: usize = 0;
    var discarding = false;
    while (true) {
        const count = file.read(&read_buffer) catch break;
        if (count == 0) break;
        for (read_buffer[0..count]) |byte| {
            if (byte == '\n') {
                if (!discarding and line_len > 0) emitStderrLine(core, line[0..line_len]);
                line_len = 0;
                discarding = false;
            } else if (!discarding) {
                if (line_len == line.len) {
                    emitStderrLine(core, line[0..]);
                    line_len = 0;
                    discarding = true;
                } else {
                    line[line_len] = byte;
                    line_len += 1;
                }
            }
        }
    }
    if (!discarding and line_len > 0) emitStderrLine(core, line[0..line_len]);
}

fn emitStderrLine(core: *Core, raw_line: []const u8) void {
    core.mutex.lock();
    const now = std.time.milliTimestamp();
    if (now - core.stderr_window_ms >= 1000) {
        core.stderr_window_ms = now;
        core.stderr_lines = 0;
        if (core.stderr_suppressed > 0) {
            std.debug.print("[STDERR] suppressed {d} lines\n", .{core.stderr_suppressed});
            core.stderr_suppressed = 0;
        }
    }
    if (core.stderr_lines >= 8) {
        core.stderr_suppressed += 1;
        core.mutex.unlock();
        return;
    }
    core.stderr_lines += 1;
    const token = core.current_token;
    core.mutex.unlock();

    const line = std.mem.trimRight(u8, raw_line, "\r");
    if (std.mem.indexOf(u8, line, &token)) |index| {
        std.debug.print("[STDERR] {s}[redacted]{s}\n", .{ line[0..index], line[index + token.len ..] });
    } else {
        std.debug.print("[STDERR] {s}\n", .{line});
    }
}

fn monitorMain(core: *Core) void {
    // 第一次 grace period 基于 ready 时间（handshake 时 last_recv_ms 被更新）
    var consecutive_crashes: u32 = 0;
    while (true) {
        if (core.isStopping()) {
            const deadline = std.time.milliTimestamp() + 1000;
            if (core.ready) {
                const result = call(core, "shutdown", "{}", 1000, true) catch null;
                if (result) |payload| core.allocator.free(payload);
            }
            core.cleanupSession(deadline);
            return;
        }

        // grace period: 从 ready 时 (last_recv_ms) 开始算 30s
        core.mutex.lock();
        const ready = core.ready;
        const last_recv = core.last_recv_ms;
        core.mutex.unlock();

        var should_restart = core.disconnected;
        var poll_exit = false;
        if (!should_restart and core.process != null and core.process.?.pollExit()) {
            std.debug.print("[MONITOR] sidecar pollExit detected, restarting\n", .{});
            poll_exit = true;
            should_restart = true;
        }
        const now = std.time.milliTimestamp();
        // Fresh start grace period: 15s 内不要因为 IPC 抖动重启
        // sidecar 刚起来可能需要几秒稳定，如果 reader 收到意外 frame
        // 短暂 markDisconnected，也等 15s 让它自然恢复
        // 但 pollExit（进程真死了）必须立刻重启！
        if (should_restart and !poll_exit and now - last_recv < 15 * std.time.ms_per_s) {
            std.debug.print("[MONITOR] grace period (fresh start), ignore disconnected for now\n", .{});
            std.time.sleep(250 * std.time.ns_per_ms);
            continue;
        }
        if (!should_restart and ready and now >= last_recv + 30 * std.time.ms_per_s) {
            // 超过 30s 没收到任何消息 → 发 heartbeat ping
            const ping_timeout: u64 = if (consecutive_crashes == 0) 10000 else core.request_timeout_ms;
            const ping_result = call(core, "ping", "{}", ping_timeout, true) catch null;
            if (ping_result) |payload| {
                defer core.allocator.free(payload);
                consecutive_crashes = 0;
                var arena = std.heap.ArenaAllocator.init(core.allocator);
                defer arena.deinit();
                const parsed = std.json.parseFromSlice(OkResult, arena.allocator(), payload, .{}) catch null;
                if (parsed == null or !parsed.?.value.ok) {
                    std.debug.print("[MONITOR] sidecar heartbeat ping response invalid, restarting\n", .{});
                    core.markDisconnected(core.epoch);
                    should_restart = true;
                } else {
                    // ping OK → reset grace period
                    core.mutex.lock();
                    core.last_recv_ms = std.time.milliTimestamp();
                    core.mutex.unlock();
                }
            } else {
                consecutive_crashes += 1;
                std.debug.print("[MONITOR] sidecar heartbeat ping timeout ({d}ms), restarting (crash_streak={d})\n", .{ ping_timeout, consecutive_crashes });
                core.markDisconnected(core.epoch);
                should_restart = true;
            }
        }
        if (!should_restart) {
            std.time.sleep(50 * std.time.ns_per_ms);
            continue;
        }

        std.debug.print("[MONITOR] sidecar restarting (disconnected={}, ready={}, crash_streak={}, restart_delay={d}ms)\n", .{ core.disconnected, ready, consecutive_crashes, core.restart_delay_ms });

        // 连续 crash 退避: 1s → 2s → 4s → ... → 最多 15s
        const shift_amount: u6 = @min(consecutive_crashes, 4);
        const backoff: u64 = @min(@as(u64, 1) << shift_amount, @as(u64, 15));
        if (consecutive_crashes >= 3) {
            std.debug.print("[MONITOR] sidecar restart backoff: {d}s (crash_streak={d})\n", .{ backoff, consecutive_crashes });
        }

        core.cleanupSession(null);
        if (core.isStopping()) return;

        // 退避等待
        if (consecutive_crashes > 0) {
            const wait_ns: u64 = backoff * std.time.ns_per_s;
            const completed = core.waitInterruptible(wait_ns / std.time.ns_per_ms);
            if (!completed) return; // stopping
        }

        if (!core.waitInterruptible(core.restart_delay_ms)) return;
        const throttle = core.restartThrottleMs(std.time.milliTimestamp());
        if (throttle > 0 and !core.waitInterruptible(throttle)) return;
        core.restart_delay_ms = @min(core.restart_delay_ms * 2, 5000);

        core.startSession() catch {
            core.cleanupSession(null);
            continue;
        };
        core.startIoThreads() catch {
            core.cleanupSession(null);
            continue;
        };
    }
}

fn call(core: *Core, method: []const u8, params_json: []const u8, timeout_ms: u64, internal: bool) anyerror![]u8 {
    if (!internal) try core.acquire();
    defer if (!internal) core.release();
    const deadline = std.time.milliTimestamp() + @as(i64, @intCast(timeout_ms));
    var pending = Pending{};
    var key: ?RequestKey = null;
    defer {
        if (key) |request_key| {
            core.mutex.lock();
            if (core.pending.get(request_key)) |current| {
                if (current == &pending) _ = core.pending.remove(request_key);
            }
            core.mutex.unlock();
        }
        if (pending.payload) |payload| core.allocator.free(payload);
        if (pending.error_message) |message| core.allocator.free(message);
    }

    while (true) {
        core.mutex.lock();
        if (core.stopping and !internal) {
            core.mutex.unlock();
            return error.SidecarUnavailable;
        }
        if (!core.ready) {
            const remaining = remainingMs(deadline) catch {
                core.mutex.unlock();
                return error.Timeout;
            };
            const wait_ms: u64 = @min(remaining, @as(u64, 100));
            const wait_ns: u64 = wait_ms * std.time.ns_per_ms;
            core.condition.timedWait(&core.mutex, wait_ns) catch {};
            core.mutex.unlock();
            continue;
        }

        const request_key = core.nextIdLocked();
        key = request_key;
        core.pending.put(request_key, &pending) catch {
            core.mutex.unlock();
            return error.OutOfMemory;
        };
        const stream = core.stream.?;
        core.writer_mutex.lock();

        var request = std.ArrayList(u8).init(core.allocator);
        defer request.deinit();
        const writer = request.writer();
        writer.print("{{\"v\":1,\"epoch\":{d},\"id\":{d},\"method\":", .{ request_key.epoch, request_key.id }) catch {
            core.writer_mutex.unlock();
            core.mutex.unlock();
            return error.OutOfMemory;
        };
        std.json.stringify(method, .{}, writer) catch {
            core.writer_mutex.unlock();
            core.mutex.unlock();
            return error.OutOfMemory;
        };
        // 线上 deadline_ms 是相对超时；deadline 仅用于本地 socket/poll。
        const remaining_ms = remainingMs(deadline) catch {
            core.writer_mutex.unlock();
            _ = core.pending.remove(request_key);
            key = null;
            core.mutex.unlock();
            return error.Timeout;
        };
        const grace_ms = @min(sidecar_deadline_grace_ms, @max(1, remaining_ms / 10));
        const sidecar_budget_ms = if (remaining_ms > grace_ms) remaining_ms - grace_ms else 1;
        writer.print(",\"params\":{s},\"deadline_ms\":{d}}}", .{ params_json, sidecar_budget_ms }) catch {
            core.writer_mutex.unlock();
            core.mutex.unlock();
            return error.OutOfMemory;
        };
        writeFrameDeadline(stream, request.items, core.max_frame_bytes, deadline) catch |err| {
            std.debug.print("[CALL] writeFrame({s}) failed {!}\n", .{ method, err });
            core.writer_mutex.unlock();
            _ = core.pending.remove(request_key);
            key = null;
            core.ready = false;
            core.disconnected = true;
            core.failAllPendingLocked();
            core.condition.broadcast();
            core.mutex.unlock();
            return if (err == error.Timeout) error.Timeout else error.SidecarUnavailable;
        };
        core.writer_mutex.unlock();
        core.mutex.unlock();
        break;
    }

    while (true) {
        core.mutex.lock();
        switch (pending.outcome) {
            .response => {
                const payload = pending.payload.?;
                pending.payload = null;
                if (key) |request_key| _ = core.pending.remove(request_key);
                key = null;
                core.mutex.unlock();
                return payload;
            },
            .remote_error, .remote_timeout, .remote_unavailable => {
                const message = pending.error_message orelse "sidecar RPC failed";
                std.debug.print("[CALL] {s} remote {s}: {s}\n", .{ method, @tagName(pending.outcome), message });
                if (pending.error_message) |owned| {
                    pending.error_message = null;
                    core.allocator.free(owned);
                }
                const outcome = pending.outcome;
                core.mutex.unlock();
                return switch (outcome) {
                    .remote_timeout => error.Timeout,
                    .remote_unavailable => error.RemoteUnavailable,
                    else => error.RemoteError,
                };
            },
            .unavailable => {
                core.mutex.unlock();
                return error.SidecarUnavailable;
            },
            .waiting => {
                const remaining = remainingMs(deadline) catch {
                    if (key) |request_key| _ = core.pending.remove(request_key);
                    key = null;
                    core.mutex.unlock();
                    return error.Timeout;
                };
                const wait_ms: u64 = @min(remaining, @as(u64, 100));
                const wait_ns: u64 = wait_ms * std.time.ns_per_ms;
                core.condition.timedWait(&core.mutex, wait_ns) catch {};
                core.mutex.unlock();
            },
        }
    }
}

fn stateFn(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!NodeState {
    const core: *Core = @ptrCast(@alignCast(ctx));
    const timeout = if (core.in_tick.load(.acquire)) core.tick_timeout_ms else core.request_timeout_ms;
    const payload = try call(core, "state", "{}", timeout, false);
    defer core.allocator.free(payload);
    var arena = std.heap.ArenaAllocator.init(core.allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(StateWire, arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch return error.ProtocolError;
    const wire = parsed.value;
    const management_id = try allocator.dupe(u8, wire.management_id);
    errdefer allocator.free(management_id);
    const peer_id = try allocator.dupe(u8, wire.peer_id);
    errdefer allocator.free(peer_id);
    const public_key = try allocator.dupe(u8, wire.public_key);
    errdefer allocator.free(public_key);
    const listen_addrs = try dupeStrings(allocator, wire.listen_addrs);
    errdefer freeStrings(allocator, listen_addrs);
    const external_addrs = try dupeStrings(allocator, wire.external_addrs);
    errdefer freeStrings(allocator, external_addrs);
    const autonat_status = try allocator.dupe(u8, wire.autonat_status);
    errdefer allocator.free(autonat_status);
    return .{
        .management_id = management_id,
        .peer_id = peer_id,
        .public_key_hex = public_key,
        .listen_addrs = listen_addrs,
        .external_addrs = external_addrs,
        .connected_peers = wire.connected_peers,
        .routing_peers = wire.routing_peers,
        .store_count = wire.store_count,
        .autonat_status = autonat_status,
        .relay_enabled = wire.relay_enabled,
        .epoch = wire.epoch,
    };
}

fn dupeStrings(allocator: std.mem.Allocator, values: []const []const u8) ![][]u8 {
    const result = try allocator.alloc([]u8, values.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |value| allocator.free(value);
        allocator.free(result);
    }
    for (values, 0..) |value, i| {
        result[i] = try allocator.dupe(u8, value);
        initialized += 1;
    }
    return result;
}

fn freeStrings(allocator: std.mem.Allocator, values: [][]u8) void {
    for (values) |value| allocator.free(value);
    allocator.free(values);
}

fn dhtGetFn(ctx: *anyopaque, allocator: std.mem.Allocator, key: []const u8) anyerror!?DhtEntry {
    const core: *Core = @ptrCast(@alignCast(ctx));
    const params = try std.json.stringifyAlloc(core.allocator, .{ .key = key }, .{});
    defer core.allocator.free(params);
    // core_tick 期间用短超时（2s），避免主循环被 sidecar 卡死拖慢；
    // control handler 路径用完整超时（10s）。
    const timeout = if (core.in_tick.load(.acquire)) core.tick_timeout_ms else core.request_timeout_ms;
    const payload = try call(core, "get", params, timeout, false);
    defer core.allocator.free(payload);
    var arena = std.heap.ArenaAllocator.init(core.allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(GetResult, arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch return error.ProtocolError;
    const maybe_entry = parsed.value.entry orelse return null;
    if (!maybe_entry.found) return null;
    const entry_key = try allocator.dupe(u8, maybe_entry.key);
    errdefer allocator.free(entry_key);
    const value = try allocator.dupe(u8, maybe_entry.value);
    errdefer allocator.free(value);
    const owner = try allocator.dupe(u8, maybe_entry.owner);
    errdefer allocator.free(owner);
    return DhtEntry{
        .found = true,
        .key = entry_key,
        .value = value,
        .owner = owner,
        .permission = maybe_entry.permission,
        .version = maybe_entry.version,
    };
}

fn dhtPutFn(ctx: *anyopaque, key: []const u8, value: []const u8, owner: []const u8, permission: u8) anyerror!bool {
    const core: *Core = @ptrCast(@alignCast(ctx));
    const params = try std.json.stringifyAlloc(core.allocator, .{
        .key = key,
        .value = value,
        .owner = owner,
        .permission = permission,
    }, .{});
    defer core.allocator.free(params);
    const timeout = if (core.in_tick.load(.acquire)) core.tick_timeout_ms else core.request_timeout_ms;
    const payload = try call(core, "put", params, timeout, false);
    defer core.allocator.free(payload);
    var arena = std.heap.ArenaAllocator.init(core.allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(AcceptedResult, arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch return error.ProtocolError;
    return parsed.value.localOk();
}

fn deinitFn(ctx: *anyopaque) void {
    const core: *Core = @ptrCast(@alignCast(ctx));
    core.stop();
}

fn diagnoseFn(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
    const core: *Core = @ptrCast(@alignCast(ctx));
    const payload = try call(core, "diagnose", "{}", core.request_timeout_ms, false);
    defer core.allocator.free(payload);
    return try allocator.dupe(u8, payload);
}

fn provideFn(ctx: *anyopaque, _: std.mem.Allocator, hash_hex: []const u8, cache_path: []const u8) anyerror!bool {
    // 真实 RPC：通知 sidecar 注册本地 bin 文件路径
    const core: *Core = @ptrCast(@alignCast(ctx));
    const params = try std.json.stringifyAlloc(core.allocator, .{
        .hash = hash_hex,
        .path = cache_path,
    }, .{});
    defer core.allocator.free(params);
    const payload = try call(core, "provide", params, core.request_timeout_ms, false);
    defer core.allocator.free(payload);
    var arena = std.heap.ArenaAllocator.init(core.allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(ProvideResult, arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch return error.ProtocolError;
    return parsed.value.ok;
}

fn fetchStreamFn(ctx: *anyopaque, alloc: std.mem.Allocator, hash_hex: []const u8, peer_id: []const u8) anyerror![]u8 {
    const core: *Core = @ptrCast(@alignCast(ctx));

    // 1. 准备 partial 目录路径
    var partial_buf: [256]u8 = undefined;
    const partial_dir = try std.fmt.bufPrint(&partial_buf, "wasm-cache/{s}.partial", .{hash_hex});

    // 2. 扫 partial 目录，收集已拉过的 offsets
    var skip_offsets = std.ArrayList(u64).init(core.allocator);
    defer skip_offsets.deinit();

    var dir = std.fs.cwd().openDir(partial_dir, .{ .iterate = true }) catch null;
    if (dir) |*d| {
        var it = d.iterate();
        while (it.next() catch null) |entry| {
            const offset = std.fmt.parseInt(u64, entry.name, 10) catch continue;
            skip_offsets.append(offset) catch {};
        }
    }

    // 3. 调 fetch_parallel，传 skip_offsets
    const params = try std.json.stringifyAlloc(core.allocator, .{
        .peer = peer_id,
        .hash = hash_hex,
        .skip_offsets = skip_offsets.items,
    }, .{});
    defer core.allocator.free(params);
    const payload = try call(core, "fetch_parallel", params, core.request_timeout_ms * 4, false);
    defer core.allocator.free(payload);

    // 4. 解析返回的分块数组 { chunks: [ {offset, data}, ... ] }
    var arena = std.heap.ArenaAllocator.init(core.allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch return error.ProtocolError;

    const chunks_arr = parsed.value.object.get("chunks") orelse return error.ProtocolError;

    // 5. 把每个新 chunk 写入 partial 目录（文件名 = offset）
    try std.fs.cwd().makePath(partial_dir);
    for (chunks_arr.array.items) |chunk| {
        const offset = chunk.object.get("offset").?.integer;
        const data_b64 = chunk.object.get("data").?.string;

        // 解码 base64（用 std 自带，避免跨模块 import）
        const dec = std.base64.standard.Decoder;
        const decoded_len = try dec.calcSizeForSlice(data_b64);
        const content = try alloc.alloc(u8, decoded_len);
        errdefer alloc.free(content);
        try dec.decode(content, data_b64);
        defer alloc.free(content);

        // 写 partial/<offset>
        var file_buf: [300]u8 = undefined;
        const file_path = try std.fmt.bufPrint(&file_buf, "{s}/{d}", .{ partial_dir, offset });
        const f = try std.fs.cwd().createFile(file_path, .{});
        defer f.close();
        try f.writeAll(content);
    }

    // 6. 读 partial 目录所有 chunk，按 offset 排序拼接
    if (dir) |*d| d.close(); // 关掉旧目录句柄，重新打开
    var new_dir = try std.fs.cwd().openDir(partial_dir, .{ .iterate = true });
    defer new_dir.close();

    // 收集所有 chunk 文件的 offset
    var offsets = std.ArrayList(u64).init(alloc);
    defer offsets.deinit();
    var it = new_dir.iterate();
    while (it.next() catch null) |entry| {
        const offset = std.fmt.parseInt(u64, entry.name, 10) catch continue;
        try offsets.append(offset);
    }
    // 按 offset 升序排序
    std.mem.sort(u64, offsets.items, {}, std.sort.asc(u64));

    // 7. 按顺序读每个 chunk 拼接成完整 bin
    var result = std.ArrayList(u8).init(alloc);
    errdefer result.deinit();
    for (offsets.items) |offset| {
        var file_buf: [300]u8 = undefined;
        const file_path = try std.fmt.bufPrint(&file_buf, "{s}/{d}", .{ partial_dir, offset });
        const content = try std.fs.cwd().readFileAlloc(alloc, file_path, 256 * 1024 * 1024);
        defer alloc.free(content);
        try result.appendSlice(content);
    }
    return try result.toOwnedSlice();
}

const ProvideResult = struct {
    ok: bool,
};

const vtable: discovery_mod.Discovery.VTable = .{
    .deinit = deinitFn,
    .state = stateFn,
    .dhtGet = dhtGetFn,
    .dhtPut = dhtPutFn,
    .diagnoseRaw = diagnoseFn,
    .provide = provideFn,
    .fetchStream = fetchStreamFn,
};

pub const SidecarDiscovery = struct {
    core: *Core,

    pub fn init(alloc: std.mem.Allocator, options: Options) !SidecarDiscovery {
        const core = try Core.create(alloc, options);
        errdefer core.stop();
        try core.startSession();
        errdefer core.cleanupSession(null);
        try core.startThreadsInitial();
        return .{ .core = core };
    }

    pub fn discovery(self: *SidecarDiscovery) discovery_mod.Discovery {
        return .{ .ctx = @ptrCast(self.core), .vtable = &vtable };
    }

    /// 主线程 coreTick() 前后调用，切换 dht_get/put 的超时档位。
    /// tick 期间用 2s 短超时，避免 discover/publish 周期 sidecar 卡死时主循环阻塞 10s。
    pub fn setTickMode(self: *SidecarDiscovery, in_tick: bool) void {
        self.core.in_tick.store(in_tick, .release);
    }

    pub fn deinit(self: *SidecarDiscovery) void {
        self.core.stop();
        self.* = undefined;
    }
};

test "frame codec handles split and coalesced frames" {
    const allocator = std.testing.allocator;
    var decoder = FrameDecoder.init(allocator, 1024);
    defer decoder.deinit();
    const first = try encodeFrame(allocator, "{\"id\":1}", 1024);
    defer allocator.free(first);
    const second = try encodeFrame(allocator, "two", 1024);
    defer allocator.free(second);
    const joined = try std.mem.concat(allocator, u8, &.{ first, second });
    defer allocator.free(joined);

    try decoder.push(joined[0..2]);
    try std.testing.expect((try decoder.next(allocator)) == null);
    try decoder.push(joined[2..7]);
    try std.testing.expect((try decoder.next(allocator)) == null);
    try decoder.push(joined[7..]);
    const decoded_first = (try decoder.next(allocator)).?;
    defer allocator.free(decoded_first);
    const decoded_second = (try decoder.next(allocator)).?;
    defer allocator.free(decoded_second);
    try std.testing.expectEqualStrings("{\"id\":1}", decoded_first);
    try std.testing.expectEqualStrings("two", decoded_second);
    try std.testing.expect((try decoder.next(allocator)) == null);

    var oversized: [4]u8 = undefined;
    std.mem.writeInt(u32, &oversized, 1025, .big);
    try std.testing.expectError(error.FrameTooLarge, decoder.push(&oversized));
}

test "pending correlation ignores stale epoch and late responses" {
    const allocator = std.testing.allocator;
    const core = try Core.create(allocator, .{ .sidecar_path = "unused", .config_path = "" });
    var owner = SidecarDiscovery{ .core = core };
    defer owner.deinit();

    var first = Pending{};
    var second = Pending{};
    const first_key = RequestKey{ .epoch = 7, .id = 11 };
    const second_key = RequestKey{ .epoch = 7, .id = 12 };
    try core.pending.put(first_key, &first);
    try core.pending.put(second_key, &second);
    defer {
        core.mutex.lock();
        _ = core.pending.remove(first_key);
        _ = core.pending.remove(second_key);
        core.mutex.unlock();
        if (first.payload) |payload| allocator.free(payload);
        if (second.payload) |payload| allocator.free(payload);
    }

    try routeFrame(core, 7, "{\"v\":1,\"epoch\":6,\"id\":11,\"result\":{\"ok\":true}}");
    try routeFrame(core, 7, "{\"v\":1,\"epoch\":7,\"id\":999,\"result\":{\"ok\":true}}");
    try routeFrame(core, 7, "{\"v\":1,\"epoch\":7,\"type\":\"state\",\"connected_peers\":2}");
    try std.testing.expect(first.outcome == .waiting);
    try routeFrame(core, 7, "{\"v\":1,\"epoch\":7,\"id\":12,\"result\":{\"n\":2}}");
    try routeFrame(core, 7, "{\"v\":1,\"epoch\":7,\"id\":11,\"result\":{\"n\":1}}");
    try std.testing.expect(second.outcome == .response);
    try std.testing.expect(first.outcome == .response);
    try std.testing.expectEqualStrings("{\"n\":1}", first.payload.?);
    try std.testing.expectEqualStrings("{\"n\":2}", second.payload.?);

    _ = core.pending.remove(first_key);
    try routeFrame(core, 7, "{\"v\":1,\"epoch\":7,\"id\":11,\"result\":{\"n\":3}}");
    try std.testing.expectEqualStrings("{\"n\":1}", first.payload.?);
}

const TestPid = if (builtin.os.tag == .windows) u32 else posix.pid_t;
const test_windows = struct {
    extern "kernel32" fn GetProcessId(std.os.windows.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn OpenProcess(u32, std.os.windows.BOOL, u32) callconv(.winapi) ?std.os.windows.HANDLE;
};

fn testPid(process: *Process) TestPid {
    if (builtin.os.tag == .windows) return test_windows.GetProcessId(process.child.id);
    return process.child.id;
}

fn expectProcessStopped(pid: TestPid) !void {
    if (builtin.os.tag == .windows) {
        const handle = test_windows.OpenProcess(std.os.windows.SYNCHRONIZE, 0, pid) orelse return;
        defer std.os.windows.CloseHandle(handle);
        try std.os.windows.WaitForSingleObjectEx(handle, 0, false);
    } else {
        const result = posix.kill(pid, 0);
        if (result) |_| return error.ProcessStillRunning else |err| switch (err) {
            error.ProcessNotFound => {},
            else => return err,
        }
    }
}

fn testConfig(allocator: std.mem.Allocator, directory: []const u8, name: []const u8, mode: []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ directory, name });
    errdefer allocator.free(path);
    const file = try std.fs.cwd().createFile(path, .{});
    defer file.close();
    try file.writeAll(mode);
    return path;
}

fn buildMockSidecar(allocator: std.mem.Allocator, directory: []const u8) ![]u8 {
    // 相对项目根目录 tests/mock_sidecar.zig（zig build test 从项目根运行）
    const source = try std.fs.path.resolve(allocator, &.{ ".", "tests", "mock_sidecar.zig" });
    defer allocator.free(source);
    const executable_name = if (builtin.os.tag == .windows) "mock-sidecar.exe" else "mock-sidecar";
    const executable = try std.fs.path.join(allocator, &.{ directory, executable_name });
    errdefer allocator.free(executable);
    const emit = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{executable});
    defer allocator.free(emit);
    const result = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &.{ "zig", "build-exe", source, "-lc", emit },
        .max_output_bytes = 1024 * 1024,
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .Exited => |code| if (code != 0) {
            std.debug.print("mock build failed: {s}\n", .{result.stderr});
            return error.MockBuildFailed;
        },
        else => return error.MockBuildFailed,
    }
    return executable;
}

const SlowWorker = struct {
    iface: discovery_mod.Discovery,
    entry: ?DhtEntry = null,
    failure: ?anyerror = null,

    fn run(self: *SlowWorker) void {
        self.entry = self.iface.dhtGet(std.testing.allocator, "slow") catch |err| {
            self.failure = err;
            return;
        };
    }
};

fn testBasicMock(executable: []const u8, config: []const u8) !void {
    var sidecar = try SidecarDiscovery.init(std.testing.allocator, .{
        .sidecar_path = executable,
        .config_path = config,
        .request_timeout_ms = 2000,
    });
    var running = true;
    defer if (running) sidecar.deinit();
    const pid = testPid(sidecar.core.process.?);
    var iface = sidecar.discovery();

    var snapshot = try iface.state(std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 1), snapshot.epoch);
    try std.testing.expectEqualStrings("12D3KooWMock", snapshot.peer_id);
    try std.testing.expectEqual(@as(usize, 2), snapshot.listen_addrs.len);
    try std.testing.expectEqualStrings("/ip4/192.0.2.1/tcp/4001", snapshot.external_addrs[0]);
    try std.testing.expect(snapshot.relay_enabled);

    var worker = SlowWorker{ .iface = iface };
    const thread = try std.Thread.spawn(.{}, SlowWorker.run, .{&worker});
    std.time.sleep(100 * std.time.ns_per_ms);
    var fast = (try iface.dhtGet(std.testing.allocator, "fast")).?;
    defer fast.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("value:fast", fast.value);
    thread.join();
    try std.testing.expect(worker.failure == null);
    var slow = worker.entry.?;
    defer slow.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("value:slow", slow.value);
    try std.testing.expect(try iface.dhtPut("key", "value", "owner", 2));
    try std.testing.expectError(error.RemoteError, iface.dhtGet(std.testing.allocator, "reject"));
    try std.testing.expectError(error.RemoteUnavailable, iface.dhtGet(std.testing.allocator, "unavailable"));
    try std.testing.expectError(error.Timeout, iface.dhtGet(std.testing.allocator, "rpc-timeout"));

    sidecar.deinit();
    running = false;
    try expectProcessStopped(pid);
}

fn testBadTokenMock(executable: []const u8, config: []const u8) !void {
    try std.testing.expectError(error.InvalidToken, SidecarDiscovery.init(std.testing.allocator, .{
        .sidecar_path = executable,
        .config_path = config,
        .request_timeout_ms = 2000,
    }));
}

fn testLateMock(executable: []const u8, config: []const u8) !void {
    var sidecar = try SidecarDiscovery.init(std.testing.allocator, .{
        .sidecar_path = executable,
        .config_path = config,
        .request_timeout_ms = 80,
    });
    defer sidecar.deinit();
    var iface = sidecar.discovery();
    try std.testing.expectError(error.Timeout, iface.dhtGet(std.testing.allocator, "late"));
    std.time.sleep(300 * std.time.ns_per_ms);
    // 本用例验证迟到响应后的连接恢复；80ms 仅用于制造首次超时。
    sidecar.core.request_timeout_ms = 2000;
    var snapshot = try iface.state(std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 1), snapshot.epoch);
    try std.testing.expectEqual(@as(u32, 3), snapshot.connected_peers);
}

fn testCrashRestartMock(executable: []const u8, config: []const u8) !void {
    var sidecar = try SidecarDiscovery.init(std.testing.allocator, .{
        .sidecar_path = executable,
        .config_path = config,
        .request_timeout_ms = 1500,
    });
    var running = true;
    defer if (running) sidecar.deinit();
    var iface = sidecar.discovery();
    const old_pid = testPid(sidecar.core.process.?);
    try std.testing.expectError(error.SidecarUnavailable, iface.dhtGet(std.testing.allocator, "crash"));
    var snapshot = try iface.state(std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 2), snapshot.epoch);
    const new_pid = testPid(sidecar.core.process.?);
    try std.testing.expect(old_pid != new_pid);
    sidecar.deinit();
    running = false;
    try expectProcessStopped(old_pid);
    try expectProcessStopped(new_pid);
}

fn testForcedShutdownMock(executable: []const u8, config: []const u8) !void {
    var sidecar = try SidecarDiscovery.init(std.testing.allocator, .{
        .sidecar_path = executable,
        .config_path = config,
        .request_timeout_ms = 1000,
    });
    var running = true;
    defer if (running) sidecar.deinit();
    const pid = testPid(sidecar.core.process.?);
    const started = std.time.milliTimestamp();
    sidecar.deinit();
    running = false;
    try std.testing.expect(std.time.milliTimestamp() - started < 5000);
    try expectProcessStopped(pid);
}

test "sidecar config path is absolute before changing child cwd" {
    const allocator = std.testing.allocator;
    const cwd = try std.fs.cwd().realpathAlloc(allocator, ".");
    defer allocator.free(cwd);
    const relative = "build.zig";

    const core = try Core.create(allocator, .{
        .sidecar_path = "unused-sidecar",
        .config_path = relative,
    });
    defer {
        allocator.free(core.sidecar_path);
        allocator.free(core.config_path);
        allocator.destroy(core);
    }
    try std.testing.expect(std.fs.path.isAbsolute(core.config_path));
    try std.testing.expect(std.mem.startsWith(u8, core.config_path, cwd));
}

test "real mock sidecar lifecycle and IPC" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realpathAlloc(allocator, ".");
    defer allocator.free(directory);
    const executable = try buildMockSidecar(allocator, directory);
    defer allocator.free(executable);

    const basic = try testConfig(allocator, directory, "basic.cfg", "concurrent");
    defer allocator.free(basic);
    try testBasicMock(executable, basic);

    const bad_token = try testConfig(allocator, directory, "bad-token.cfg", "bad_token");
    defer allocator.free(bad_token);
    try testBadTokenMock(executable, bad_token);

    const late = try testConfig(allocator, directory, "late.cfg", "late");
    defer allocator.free(late);
    try testLateMock(executable, late);

    const crash = try testConfig(allocator, directory, "crash.cfg", "crash");
    defer allocator.free(crash);
    try testCrashRestartMock(executable, crash);

    const ignore_shutdown = try testConfig(allocator, directory, "ignore-shutdown.cfg", "ignore_shutdown");
    defer allocator.free(ignore_shutdown);
    try testForcedShutdownMock(executable, ignore_shutdown);
}

test "JSON u64 request IDs cover full Rust protocol range" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        text: []const u8,
        expected: ?u64,
    }{
        .{ .text = "1", .expected = 1 },
        .{ .text = "9223372036854775807", .expected = std.math.maxInt(i64) },
        .{ .text = "12719889201586097578", .expected = 12719889201586097578 },
        .{ .text = "18446744073709551615", .expected = std.math.maxInt(u64) },
        .{ .text = "18446744073709551616", .expected = null },
        .{ .text = "-1", .expected = null },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, case.text, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, jsonU64(parsed.value));
    }
}

test "default sidecar path is beside the host executable" {
    const path = try defaultSidecarPath(std.testing.allocator);
    defer std.testing.allocator.free(path);
    const expected = if (builtin.os.tag == .windows) "wasi-host-p2pd.exe" else "wasi-host-p2pd";
    try std.testing.expect(std.mem.endsWith(u8, path, expected));
    try std.testing.expect(std.fs.path.isAbsolute(path));
}

test "real sidecar: ping + state + put + get end-to-end" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir_path = try temporary.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    // 写 sidecar 配置（固定端口，bootstrap 空）
    const cfg_path = try std.fs.path.join(allocator, &.{ dir_path, "real.cfg" });
    defer allocator.free(cfg_path);
    const cfg_content =
        \\{
        \\  "p2p": {
        \\    "enabled": true,
        \\    "data_dir": "p2p_data",
        \\    "listen_addrs": ["/ip4/127.0.0.1/tcp/15300"],
        \\    "bootstrap": [],
        \\    "control_host": "127.0.0.1",
        \\    "control_port": 20811,
        \\    "request_timeout_ms": 5000
        \\  }
        \\}
    ;
    try temporary.dir.writeFile(.{ .sub_path = "real.cfg", .data = cfg_content });

    // 写固定 seed key（确定性 PeerId，不依赖外部文件）
    const key_path = try std.fs.path.join(allocator, &.{ dir_path, "real.key" });
    defer allocator.free(key_path);
    const key_bytes = [_]u8{0x01} ** 32;
    try temporary.dir.writeFile(.{ .sub_path = "real.key", .data = &key_bytes });

    // 写最终 cfg，加上 key_file 引用
    const final_cfg_path = try std.fs.path.join(allocator, &.{ dir_path, "final.cfg" });
    defer allocator.free(final_cfg_path);
    const final_content =
        \\{
        \\  "p2p": {
        \\    "enabled": true,
        \\    "key_file": "real.key",
        \\    "data_dir": "p2p_data",
        \\    "listen_addrs": ["/ip4/127.0.0.1/tcp/15300"],
        \\    "bootstrap": [],
        \\    "control_host": "127.0.0.1",
        \\    "control_port": 20811,
        \\    "request_timeout_ms": 5000
        \\  }
        \\}
    ;
    try temporary.dir.writeFile(.{ .sub_path = "final.cfg", .data = final_content });

    // sidecar 二进制路径（zig test 从项目根运行，zig-out/bin 是构建产物位置）
    const sidecar_name = if (builtin.os.tag == .windows) "wasi-host-p2pd.exe" else "wasi-host-p2pd";
    const sidecar_rel = try std.fs.path.join(allocator, &.{ "zig-out", "bin", sidecar_name });
    defer allocator.free(sidecar_rel);
    const cwd = std.process.getCwdAlloc(allocator) catch ".";
    defer allocator.free(cwd);
    const sidecar_path = try std.fs.path.resolve(allocator, &.{ cwd, sidecar_rel });
    defer allocator.free(sidecar_path);
    const ok = (std.fs.accessAbsolute(sidecar_path, .{}) catch null) != null;
    if (!ok) {
        std.debug.print("SKIP: real sidecar binary not found at {s}\n", .{sidecar_path});
        return error.SkipZigTest;
    }

    // 写 cfg + key 用绝对路径

    // 启动 sidecar
    var sd = try SidecarDiscovery.init(allocator, .{
        .sidecar_path = sidecar_path,
        .config_path = cfg_path,
        .request_timeout_ms = 5000,
    });
    defer sd.deinit();

    // 获取 discovery vtable 接口（需要可变引用）
    const disc = sd.discovery();
    const disc_mut: *discovery_mod.Discovery = @constCast(&disc);

    // 1) state — 验证连接正常
    var state = try disc_mut.state(allocator);
    defer state.deinit(allocator);
    try std.testing.expect(state.connected_peers == 0);
    try std.testing.expect(state.store_count == 0);
    std.debug.print("  sidecar state ok: peer_id={s} store_count=0\n", .{state.peer_id});

    // 2) put
    const put_ok = try disc_mut.dhtPut("greeting", "hello world", state.management_id, 2);
    try std.testing.expect(put_ok);
    std.debug.print("  put ok\n", .{});

    // 3) get（本地，应当立即命中）
    const maybe_entry = try disc_mut.dhtGet(allocator, "greeting");
    try std.testing.expect(maybe_entry != null);
    var entry = maybe_entry.?;
    defer entry.deinit(allocator);
    try std.testing.expectEqualStrings("greeting", entry.key);
    try std.testing.expectEqualStrings("hello world", entry.value);
    try std.testing.expectEqualStrings(state.management_id, entry.owner);
    try std.testing.expect(entry.version == 1);
    std.debug.print("  get ok: found={s} version={d}\n", .{ entry.value, entry.version });

    // 4) get 不存在的 key
    const missing = try disc_mut.dhtGet(allocator, "no_such_key_xyz");
    try std.testing.expect(missing == null);
    std.debug.print("  get missing ok (null)\n", .{});
}
