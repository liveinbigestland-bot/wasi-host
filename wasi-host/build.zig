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

    inline for (.{ "ai_plugin", "api_plugin", "phase6_test" }) |name| {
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

    // ── Core WASM（可热更新的核心） ──
    // src/core/core.zig 编译为 wasm32-wasi Executable（有 pub fn main()）
    // Executable 模式自动 export memory/table，不需要原生壳注入
    const core_wasm = b.addExecutable(.{
        .name = "core",
        .root_source_file = b.path("src/core/core.zig"),
        .target = wasm_target,
        .optimize = optimize,
        .link_libc = false,
    });
    core_wasm.rdynamic = true;
    const core_install = b.addInstallArtifact(core_wasm, .{
        .dest_dir = .{ .override = .{ .custom = "plugins" } },
    });
    plugin_step.dependOn(&core_install.step);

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

    // ── wasmtime C API 链接（import lib + DLL） ──
    // 用官方 artifact 的 import lib 链接，避免静态库符号冲突
    exe.addIncludePath(b.path("third_party/wasmtime/include"));
    exe.root_module.addCMacro("WASM_API_EXTERN", "");
    exe.root_module.addCMacro("WASI_API_EXTERN", "");
    exe.root_module.addCMacro("WASMTIME_API_EXTERN", "");

    // lib 路径按 target 选择；ARM 的 libc ABI 必须与 wasmtime 包一致。
    const arm_abi = switch (host_target.result.cpu.arch) {
        .arm => switch (host_target.result.abi) {
            .gnueabihf => "gnueabihf",
            .musleabihf => "musleabihf",
            else => @panic("unsupported ARM ABI for wasmtime; use gnueabihf or musleabihf"),
        },
        else => "",
    };
    const wasmtime_lib_dir = switch (host_target.result.os.tag) {
        .windows => switch (host_target.result.cpu.arch) {
            .x86_64 => "third_party/wasmtime/lib/x86_64-windows-msvc",
            else => @panic("unsupported Windows arch for wasmtime"),
        },
        .linux => switch (host_target.result.cpu.arch) {
            .x86_64 => "third_party/wasmtime/lib/x86_64-linux-musl",
            .arm => b.fmt("third_party/wasmtime/lib/armv7-linux-{s}", .{arm_abi}),
            else => @panic("unsupported Linux arch for wasmtime"),
        },
        else => @panic("unsupported OS for wasmtime"),
    };
    exe.addLibraryPath(b.path(wasmtime_lib_dir));
    exe.linkSystemLibrary("wasmtime");
    if (host_target.result.os.tag == .linux) {
        // 官方 Linux wasmtime 静态库包含 Rust std backtrace/unwind 引用。
        exe.linkSystemLibrary("unwind");
    }
    if (host_target.result.os.tag == .windows) {
        exe.linkSystemLibrary("kernel32"); // wasmtime 需要
    }

    std.debug.print("[build] Platform: {s}, Arch: {s}\n", .{
        @tagName(host_target.result.os.tag),
        @tagName(host_target.result.cpu.arch),
    });

    // Add logging module
    const logging_module = b.createModule(.{
        .root_source_file = b.path("src/logging/index.zig"),
    });
    exe.root_module.addImport("logging", logging_module);

    // Add wasmtime runtime module
    const wasmtime_module = b.createModule(.{
        .root_source_file = b.path("src/wasmtime/runtime.zig"),
    });
    wasmtime_module.addIncludePath(b.path("third_party/wasmtime/include"));
    wasmtime_module.addCMacro("WASM_API_EXTERN", "");
    wasmtime_module.addCMacro("WASI_API_EXTERN", "");
    wasmtime_module.addCMacro("WASMTIME_API_EXTERN", "");
    exe.root_module.addImport("wasmtime", wasmtime_module);

    // core_instance.zig 通过 runtime.zig 的 @import("core_instance.zig") 加载
    // 不需要额外 build.zig 配置（同目录相对路径）

    exe.step.dependOn(plugin_step);

    b.installArtifact(exe);

    // host+sidecar 必须作为同一 ABI 的一对产物安装。
    const rust_triple: []const u8 = switch (host_target.result.os.tag) {
        .windows => if (host_target.result.cpu.arch == .x86_64)
            "x86_64-pc-windows-msvc"
        else
            @panic("unsupported Windows Rust target"),
        .linux => switch (host_target.result.cpu.arch) {
            .x86_64 => "x86_64-unknown-linux-musl",
            .arm => switch (host_target.result.abi) {
                .gnueabihf => "armv7-unknown-linux-gnueabihf",
                .musleabihf => "armv7-unknown-linux-musleabihf",
                else => @panic("unsupported ARM ABI for Rust sidecar"),
            },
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
        "src/plugin/content.zig",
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

    // crypto / plugin 独立模块
    inline for (.{
        "src/p2p/crypto/hash.zig",
        "src/p2p/crypto/identity.zig",
        "src/plugin/content.zig",
    }) |path| {
        const test_obj = b.addTest(.{
            .root_source_file = b.path(path),
            .target = host_target,
            .optimize = optimize,
        });
        const run_test = b.addRunArtifact(test_obj);
        test_step.dependOn(&run_test.step);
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
