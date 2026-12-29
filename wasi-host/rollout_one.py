#!/usr/bin/env python3
"""最小逐节点部署：backup -> stop -> upload -> install -> start -> health
用法: python rollout_one.py <machine_name> <arch_dir>
arch_dir: arm-release 或 x64-release
"""
import sys, os, time, hashlib, paramiko

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deploy

ARTIFACTS = {
    "arm-release": {
        "host":  r"D:\tmp\zig-out-arm-release\bin\wasi-host",
        "sidecar": r"D:\tmp\zig-out-arm-release\bin\wasi-host-p2pd",
        "core":  r"D:\tmp\zig-out-arm-release\plugins\core.wasm",
    },
    "x64-release": {
        "host":  r"D:\tmp\zig-out-x64-release\bin\wasi-host",
        "sidecar": r"D:\tmp\zig-out-x64-release\bin\wasi-host-p2pd",
        "core":  r"D:\tmp\zig-out-arm-release\plugins\core.wasm",  # core.wasm 与架构无关
    },
}

def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def main():
    machine_name = sys.argv[1]
    arch = sys.argv[2]
    art = ARTIFACTS[arch]

    m = next(item for item in deploy.MACHINES if item["name"] == machine_name)
    base = os.path.dirname(m["remote_bin"])  # /root or /home/ubuntu
    ts = time.strftime("%Y%m%d-%H%M%S")

    print(f"=== 部署 {machine_name} ({m['host']}) ===")
    print(f"  base={base}  ts={ts}")

    c = paramiko.SSHClient()
    c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    kw = dict(hostname=m["host"], port=m.get("port", 22), username=m["user"], timeout=15)
    if m.get("password"):
        kw["password"] = m["password"]
    if m.get("key_filename"):
        kw["key_filename"] = m["key_filename"]
    c.connect(**kw)
    print("  SSH 连接成功")

    def run(cmd, timeout=30):
        stdin, stdout, stderr = c.exec_command(cmd, timeout=timeout)
        out = stdout.read().decode(errors="replace").strip()
        err = stderr.read().decode(errors="replace").strip()
        rc = stdout.channel.recv_exit_status()
        return rc, out, err

    # 1. 检查磁盘空间 + 当前 PID
    rc, out, _ = run(f"df -h {base} | tail -1")
    print(f"  磁盘: {out}")
    rc, out, _ = run(f"pgrep -f {m['remote_bin']} || echo none")
    print(f"  当前 PID: {out}")

    # 2. 上传到 /tmp
    remote_tmp = "/tmp/wasi-host-deploy"
    run(f"mkdir -p {remote_tmp}")
    sftp = c.open_sftp()
    print(f"  上传 wasi-host -> {remote_tmp}/wasi-host ...")
    sftp.put(art["host"], f"{remote_tmp}/wasi-host")
    print(f"  上传 wasi-host-p2pd -> {remote_tmp}/wasi-host-p2pd ...")
    sftp.put(art["sidecar"], f"{remote_tmp}/wasi-host-p2pd")
    print(f"  上传 core.wasm -> {remote_tmp}/core.wasm ...")
    sftp.put(art["core"], f"{remote_tmp}/core.wasm")
    sftp.close()

    # 3. 校验上传 SHA256
    local_host = sha256(art["host"])
    local_sidecar = sha256(art["sidecar"])
    local_core = sha256(art["core"])
    rc, r_host, _ = run(f"sha256sum {remote_tmp}/wasi-host | awk '{{print $1}}'")
    rc, r_sidecar, _ = run(f"sha256sum {remote_tmp}/wasi-host-p2pd | awk '{{print $1}}'")
    rc, r_core, _ = run(f"sha256sum {remote_tmp}/core.wasm | awk '{{print $1}}'")
    print(f"  host SHA 本地={local_host[:16]}.. 远程={r_host[:16]}..")
    print(f"  sidecar SHA 本地={local_sidecar[:16]}.. 远程={r_sidecar[:16]}..")
    print(f"  core SHA 本地={local_core[:16]}.. 远程={r_core[:16]}..")
    if local_host != r_host or local_sidecar != r_sidecar or local_core != r_core:
        print("!!! SHA 不匹配，中止 !!!")
        c.close()
        sys.exit(1)
    print("  SHA 校验通过")

    # 4. 备份现有
    for fname in ["wasi-host", "wasi-host-p2pd", "core.wasm"]:
        src = f"{base}/{fname}"
        bak = f"{src}.bak-{ts}"
        run(f"cp -p {src} {bak} 2>/dev/null; echo done")
    print(f"  备份完成 (.bak-{ts})")

    # 5. 停止进程
    run(f"pkill -f {m['remote_bin']} 2>/dev/null; sleep 2; echo stopped")
    rc, out, _ = run(f"pgrep -f {m['remote_bin']} || echo none")
    if out != "none":
        run(f"kill -9 {out} 2>/dev/null; sleep 1")
    print(f"  进程已停止")

    # 6. 安装新二进制
    run(f"cp {remote_tmp}/wasi-host {m['remote_bin']} && chmod +x {m['remote_bin']}")
    sidecar_bin = f"{base}/wasi-host-p2pd"
    run(f"cp {remote_tmp}/wasi-host-p2pd {sidecar_bin} && chmod +x {sidecar_bin}")
    # core.wasm 路径: 程序读 zig-out/plugins/core.wasm（相对 cwd）
    core_remote = f"{base}/zig-out/plugins/core.wasm"
    run(f"mkdir -p {base}/zig-out/plugins")
    run(f"cp {remote_tmp}/core.wasm {core_remote}")
    run(f"rm -rf {remote_tmp}")
    print(f"  安装完成 (core.wasm -> {core_remote})")

    # 7. 启动
    config = m["remote_config"]
    log = m["remote_log"]
    run(f"nohup {m['remote_bin']} {config} > {log} 2>&1 &", timeout=5)
    print(f"  启动命令已发出，等待健康检查...")

    # 8. 健康检查: 等 5s 后看进程 + 日志
    time.sleep(5)
    rc, pid_out, _ = run(f"pgrep -f {m['remote_bin']} || echo none")
    if pid_out == "none":
        print("!!! 健康检查失败：进程不存在 !!!")
        rc, log_tail, _ = run(f"tail -30 {log}")
        print(f"  日志:\n{log_tail}")
        c.close()
        sys.exit(1)
    print(f"  进程存活 PID={pid_out.split()[0]}")

    rc, log_tail, _ = run(f"tail -10 {log}")
    print(f"  最近日志:\n{log_tail}")

    c.close()
    print(f"=== {machine_name} 部署完成 ===\n")

if __name__ == "__main__":
    main()
