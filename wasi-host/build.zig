const std = @import("std");
const builtin = @import("builtin");

/// 获取 git describe 版本字符串
fn getGitDescribe(b: *std.Build) ?[]const u8 {
    const result = b.run(&.{ "git", "describe", "--tags", "--dirty", "--always" });
    return std.mem.trim(u8, result, " \n\r");
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });

    const plugin_step = b.step("plugins", "Compile WASM plugins (wasm32-wasi)");

    inline for (.{ "ai_plugin", "api_plugin" }) |name| {
        const plugin = b.addExecutable(.{
            .name = name,
            .root_source_file = b.path(b.fmt("plugins/{s}.zig", .{name})),
            .target = wasm_target,
            .optimize = optimize,
        });
        plugin.rdynamic = true;
        plugin_step.dependOn(&b.addInstallArtifact(plugin, .{
            .dest_dir = .{ .override = .{ .custom = "plugins" } },
        }).step);
    }

    const host_target = b.standardTargetOptions(.{});
    const exe = b.addExecutable(.{
        .name = "wasi-host",
        .root_source_file = b.path("main.zig"),
        .target = host_target,
        .optimize = optimize,
        .strip = optimize != .Debug,
    });
    exe.linkLibC();
    if (host_target.result.os.tag == .windows) {
        exe.linkSystemLibrary("ws2_32"); // UDP sockets（Winsock，仅 Windows 需要）
    }

    // Link wasm3 static library (built from wasm3/build.zig)
    const wasm3_lib = b.addStaticLibrary(.{
        .name = "m3",
        .target = host_target,
        .optimize = optimize,
    });
    wasm3_lib.root_module.addCMacro("d_m3HasWASI", "");
    // ARM 的 LLVM 后端无法满足 wasm3 解释器分发处的 musttail 要求
    // （ICE: failed to perform tail call elimination），禁用 tail call
    if (host_target.result.cpu.arch == .arm) {
        wasm3_lib.root_module.addCMacro("M3_HAS_TAIL_CALL", "0");
    }
    wasm3_lib.addIncludePath(b.path("wasm3/source"));
    wasm3_lib.addCSourceFiles(.{
        .root = b.path("wasm3/source"),
        .files = &.{
            "m3_api_libc.c",
            "extensions/m3_extensions.c",
            "m3_api_meta_wasi.c",
            "m3_api_tracer.c",
            "m3_api_uvwasi.c",
            "m3_api_wasi.c",
            "m3_bind.c",
            "m3_code.c",
            "m3_compile.c",
            "m3_core.c",
            "m3_env.c",
            "m3_exec.c",
            "m3_function.c",
            "m3_info.c",
            "m3_module.c",
            "m3_parse.c",
        },
        .flags = &.{"-std=c11"},
    });
    wasm3_lib.linkLibC();
    exe.linkLibrary(wasm3_lib);
    // 显式暴露 wasm3 头文件给 main.zig 的 @cImport（不依赖 linkLibrary 的传递暂存，
    // 其暂存目录可能在构建其他目标（如 test）时被缓存清理清空）
    exe.addIncludePath(b.path("wasm3/source"));

    std.debug.print("[build] Platform: {s}, Arch: {s}\n", .{
        @tagName(host_target.result.os.tag),
        @tagName(host_target.result.cpu.arch),
    });

    // Add logging module
    const logging_module = b.createModule(.{
        .root_source_file = b.path("src/logging/index.zig"),
    });
    exe.root_module.addImport("logging", logging_module);

    exe.step.dependOn(plugin_step);

    b.installArtifact(exe);

    // host+sidecar 必须作为同一目标的一对产物安装。
    const rust_triple: []const u8 = switch (host_target.result.os.tag) {
        .windows => if (host_target.result.cpu.arch == .x86_64)
            "x86_64-pc-windows-msvc"
        else
            @panic("unsupported Windows Rust target"),
        .linux => switch (host_target.result.cpu.arch) {
            .x86_64 => "x86_64-unknown-linux-musl",
            .arm => "armv7-unknown-linux-musleabihf",
            else => @panic("unsupported Linux Rust target"),
        },
        else => @panic("unsupported sidecar target"),
    };
    const native_windows = host_target.result.os.tag == .windows and builtin.os.tag == .windows;
    const cargo_build = b.addSystemCommand(&.{"cargo"});
    cargo_build.addArg(if (native_windows) "build" else "zigbuild");
    cargo_build.addArgs(&.{ "--manifest-path", "sidecar/Cargo.toml", "--locked", "--release", "--target", rust_triple });
    const rust_bin_name = if (host_target.result.os.tag == .windows) "wasi-host-p2pd.exe" else "wasi-host-p2pd";
    const rust_bin_path = b.fmt("sidecar/target/{s}/release/{s}", .{ rust_triple, rust_bin_name });
    const install_sidecar = b.addInstallBinFile(b.path(rust_bin_path), rust_bin_name);
    install_sidecar.step.dependOn(&cargo_build.step);
    b.getInstallStep().dependOn(&install_sidecar.step);

    // ── wasi-hostd 守护进程 ──
    const daemon = b.addExecutable(.{
        .name = "wasi-hostd",
        .root_source_file = b.path("src/daemon/main.zig"),
        .target = host_target,
        .optimize = optimize,
        .strip = optimize != .Debug,
    });
    daemon.linkLibC();
    daemon.root_module.addImport("logging", logging_module);

    const version_str = getGitDescribe(b) orelse "0.0.0";
    const daemon_opts = b.addOptions();
    daemon_opts.addOption([]const u8, "version", version_str);
    daemon.root_module.addOptions("build_options", daemon_opts);

    b.installArtifact(daemon);

    // ── 单元测试 ──
    const test_step = b.step("test", "Run unit tests");

    // metadata 模块（自带 logging import）
    inline for (.{
        "src/p2p/metadata/types.zig",
        "src/p2p/metadata/store.zig",
        "src/p2p/metadata/permission.zig",
        "src/p2p/metadata/replication.zig",
    }) |path| {
        const test_obj = b.addTest(.{
            .root_source_file = b.path(path),
            .target = host_target,
            .optimize = optimize,
        });
        test_obj.root_module.addImport("logging", logging_module);
        const run_test = b.addRunArtifact(test_obj);
        test_step.dependOn(&run_test.step);
    }

    // Discovery、配置和独立控制面契约。
    inline for (.{
        "src/p2p/discovery.zig",
        "src/p2p/config.zig",
        "src/p2p/sidecar_discovery.zig",
        "src/control/server.zig",
    }) |path| {
        const test_obj = b.addTest(.{
            .root_source_file = b.path(path),
            .target = host_target,
            .optimize = optimize,
        });
        test_obj.linkLibC();
        if (host_target.result.os.tag == .windows) test_obj.linkSystemLibrary("ws2_32");
        const run_test = b.addRunArtifact(test_obj);
        test_step.dependOn(&run_test.step);
    }

    // transport（tcp/udp 需要 linkLibC）
    inline for (.{
        "src/p2p/transport/tcp.zig",
        "src/p2p/transport/udp.zig",
    }) |path| {
        const test_obj = b.addTest(.{
            .root_source_file = b.path(path),
            .target = host_target,
            .optimize = optimize,
        });
        test_obj.linkLibC();
        const run_test = b.addRunArtifact(test_obj);
        test_step.dependOn(&run_test.step);
    }

    // crypto / plugin / relay 独立模块
    inline for (.{
        "src/p2p/crypto/hash.zig",
        "src/p2p/crypto/identity.zig",
        "src/plugin/content.zig",
        "src/relay/registry.zig",
        "src/relay/forwarder.zig",
    }) |path| {
        const test_obj = b.addTest(.{
            .root_source_file = b.path(path),
            .target = host_target,
            .optimize = optimize,
        });
        const run_test = b.addRunArtifact(test_obj);
        test_step.dependOn(&run_test.step);
    }

    // relay-server 测试需要 linkLibC（posix.recvfrom 需要 libc）
    {
        const relay_test = b.addTest(.{
            .root_source_file = b.path("src/relay/main.zig"),
            .target = host_target,
            .optimize = optimize,
        });
        relay_test.linkLibC();
        const run_relay_test = b.addRunArtifact(relay_test);
        test_step.dependOn(&run_relay_test.step);
    }

    const daemon_test = b.addTest(.{
        .root_source_file = b.path("src/daemon/test.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    daemon_test.linkLibC();
    const run_daemon_test = b.addRunArtifact(daemon_test);
    test_step.dependOn(&run_daemon_test.step);

    const cargo_test = b.addSystemCommand(&.{ "cargo", "test", "--manifest-path", "sidecar/Cargo.toml", "--locked" });
    test_step.dependOn(&cargo_test.step);
}
