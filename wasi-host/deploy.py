#!/usr/bin/env python3
"""libp2p / Kademlia DHT 统一部署管理脚本

整合了 deploy-remote.py / deploy_tcp.py / deploy-relay-fix.py 的所有功能。

用法:
  python deploy.py deploy              # 完整部署流程
  python deploy.py test                # 验证路由状态 + 环一致性
  python deploy.py status              # 查看各节点进程状态
  python deploy.py cleanup             # 停止所有节点
  python deploy.py logs                # 查看各节点最新日志
  python deploy.py check-stale         # 检查残留旧进程
  python deploy.py inspect             # 完整巡检

选项:
  --quick      跳过资源使用检查（仅影响 inspect 模式）
  --json       JSON 格式输出（仅影响 inspect 模式）
"""

import argparse
import json
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

import paramiko

import json

PROJECT_DIR = os.path.dirname(os.path.abspath(__file__))

# ── 敏感凭据：从 deploy_secrets.json 加载（gitignored） ────────────────
def _load_secrets():
    """外部注入凭据，避免明文进 git。找不到就静默跳过（CI/只读环境）。"""
    secrets_path = os.path.join(PROJECT_DIR, "deploy_secrets.json")
    try:
        with open(secrets_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except (FileNotFoundError, json.JSONDecodeError):
        return {}
    return {k: v for k, v in data.items() if not k.startswith("_")}

_SECRETS = _load_secrets()

BINARIES = {
    "arm": os.path.join(PROJECT_DIR, "zig-out-arm", "bin", "wasi-host"),
    "x86_64": os.path.join(PROJECT_DIR, "zig-out-x64", "bin", "wasi-host"),
}

# libp2p sidecar binary (per-arch, alongside host)
SIDECAR_BINARIES = {
    "arm": os.path.join(PROJECT_DIR, "zig-out-arm", "bin", "wasi-host-p2pd"),
    "x86_64": os.path.join(PROJECT_DIR, "zig-out-x64", "bin", "wasi-host-p2pd"),
}

RELAY_BINARY = os.path.join(PROJECT_DIR, "zig-out", "bin", "relay-server-x86_64")
RELAY_CONFIG = os.path.join(PROJECT_DIR, "config-relay-server.json")

MACHINES = [
    {
        "name": "外2",
        "host": "170.106.170.85",
        "port": 22,
        "user": "ubuntu",
        "key_filename": r"C:\Users\yello\.ssh\id_ed25519_ext",
        "arch": "x86_64",
        "remote_bin": "/home/ubuntu/wasi-host",
        "config": os.path.join(PROJECT_DIR, "config-ext-node2.json"),
        "remote_config": "/home/ubuntu/config-ext-node2.json",
        "remote_log": "/home/ubuntu/test-ext-node2.log",
    },
    {
        "name": "ext",
        "host": "ssh-metaai.alwaysdata.net",
        "port": 22,
        "user": "metaai",
        "password": _SECRETS.get("ext"),
        "arch": "x86_64",
        "remote_bin": "/home/metaai/wasi-host",
        "config": os.path.join(PROJECT_DIR, "config-ext-server.json"),
        "remote_config": "/home/metaai/config-ext-server.json",
        "remote_log": "/home/metaai/test-ext-server.log",
    },
    {
        "name": "node59",
        "host": "192.168.2.57",
        "port": 22,
        "user": "root",
        "password": _SECRETS.get("node59"),
        "arch": "arm",
        "remote_bin": "/root/wasi-host",
        "config": os.path.join(PROJECT_DIR, "config-lan-node59.json"),
        "remote_config": "/root/config-lan-node59.json",
        "remote_log": "/root/test-remote-node59.log",
    },
    {
        "name": "node60",
        "host": "192.168.2.58",
        "port": 22,
        "user": "root",
        "password": _SECRETS.get("node60"),
        "arch": "arm",
        "remote_bin": "/root/wasi-host",
        "config": os.path.join(PROJECT_DIR, "config-lan-node60.json"),
        "remote_config": "/root/config-lan-node60.json",
        "remote_log": "/root/test-remote-node60.log",
    },
    {
        "name": "node36",
        "host": "36.139.203.108",
        "port": 22,
        "user": "root",
        "key_filename": r"C:\Users\yello\.ssh\id_ed25519_36_139_203_108",
        "arch": "x86_64",
        "remote_bin": "/root/wasi-host",
        "config": os.path.join(PROJECT_DIR, "config-lan-node36.json"),
        "remote_config": "/root/config-lan-node36.json",
        "remote_log": "/root/test-node36.log",
    },
]


# ── 机器名 -> 索引映射（用于排序） ──────────────────────────────────
NAME_ORDER = {m["name"]: i for i, m in enumerate(MACHINES)}


# ── SSH 包装器 ───────────────────────────────────────────────────────
class RemoteNode:
    """单个远程节点的 SSH 操作封装"""

    def __init__(self, machine):
        self.m = machine
        self.client = None

    def connect(self, timeout=10):
        self.client = paramiko.SSHClient()
        self.client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
        connect_kwargs = dict(
            hostname=self.m["host"],
            port=self.m["port"],
            username=self.m["user"],
            timeout=timeout,
        )
        if self.m.get("password"):
            connect_kwargs["password"] = self.m["password"]
        if self.m.get("key_filename"):
            connect_kwargs["key_filename"] = self.m["key_filename"]
        self.client.connect(**connect_kwargs)

    def close(self):
        if self.client:
            try:
                self.client.close()
            except Exception:
                pass

    def __enter__(self):
        self.connect()
        return self

    def __exit__(self, *args):
        self.close()

    def exec(self, cmd, timeout=10):
        _, stdout, stderr = self.client.exec_command(cmd, timeout=timeout)
        exit_code = stdout.channel.recv_exit_status()
        out = stdout.read().decode("utf-8", errors="replace").strip()
        err = stderr.read().decode("utf-8", errors="replace").strip()
        return exit_code, out, err

    def pgrep(self, name="wasi-host"):
        """精确匹配进程名（使用 comm 精确匹配，避免 -f 子串误匹配 deploy.py 自身的 bash 命令）"""
        _, out, _ = self.exec(f"pgrep -x {name} || echo NOT_RUNNING", timeout=5)
        if "NOT_RUNNING" in out:
            return None
        return [p.strip() for p in out.split("\n") if p.strip()]

    # ── 操作 ──────────────────────────────────────────────

    def kill_all(self):
        """彻底停止 wasi-host + sidecar + relay-server，等待端口释放"""
        hosts = ["wasi-host-p2pd", "wasi-host"]
        for t in hosts:
            self.exec(f"pkill -9 -x {t} 2>/dev/null || true", timeout=5)
        # relay-server 名不固定（可能有 -x relay-server 也可能有其他变体）
        self.exec("pkill -f relay-server 2>/dev/null || true", timeout=5)
        # 旧 web 服务残留（已废弃但保留清理）
        self.exec("pkill -f 'index.js' 2>/dev/null || true", timeout=5)
        self.exec("pkill -f 'ws-bridge' 2>/dev/null || true", timeout=5)

        # 轮询等待进程完全退出（最多 5s）
        for _ in range(10):
            time.sleep(0.5)
            alive = sum(1 for t in hosts if self.pgrep(t))
            if alive == 0:
                break

        # 兜底：强杀占用关键端口的残留
        for port in [20808, 20810, 8356, 20809]:
            self.exec(f"fuser -k {port}/tcp 2>/dev/null || true", timeout=5)
        time.sleep(1)

    def upload_binary(self):
        """上传并安装 wasi-host binary（经 /tmp 中转避免 SFTP 直接写 /root/ 失败）"""
        remote_tmp = "/tmp/wasi-host-deploy"
        sftp = self.client.open_sftp()
        sftp.put(BINARIES[self.m["arch"]], remote_tmp)
        sftp.close()
        self.exec(
            f"rm -f {self.m['remote_bin']} && cp {remote_tmp} {self.m['remote_bin']}"
            f" && chmod +x {self.m['remote_bin']} && rm -f {remote_tmp}",
            timeout=10,
        )

    def upload_sidecar(self):
        """上传 libp2p sidecar binary（与 host 同目录）"""
        local_sidecar = SIDECAR_BINARIES.get(self.m["arch"])
        if not local_sidecar or not os.path.exists(local_sidecar):
            print(f"    [WARN] sidecar binary not found for {self.m['name']} ({self.m['arch']})")
            return
        remote_dir = os.path.dirname(self.m["remote_bin"])
        remote_sidecar = f"{remote_dir}/wasi-host-p2pd"
        remote_tmp = "/tmp/wasi-host-p2pd-deploy"
        sftp = self.client.open_sftp()
        sftp.put(local_sidecar, remote_tmp)
        sftp.close()
        self.exec(
            f"cp {remote_tmp} {remote_sidecar}"
            f" && chmod +x {remote_sidecar} && rm -f {remote_tmp}",
            timeout=10,
        )
        print(f"    [OK] sidecar uploaded → {remote_sidecar}")

    def upload_config(self):
        """上传配置文件"""
        remote_tmp = "/tmp/config-deploy.json"
        sftp = self.client.open_sftp()
        sftp.put(self.m["config"], remote_tmp)
        sftp.close()
        self.exec(
            f"rm -f {self.m['remote_config']} && cp {remote_tmp} {self.m['remote_config']}"
            f" && rm -f {remote_tmp}",
            timeout=10,
        )

    def start(self):
        """启动 wasi-host + 等 sidecar UDP control 真的 Ready (最多 30s)"""
        self.kill_all()

        # Create log directory if it doesn't exist
        log_dir = os.path.dirname(self.m["remote_log"])
        if log_dir:
            self.exec(f"mkdir -p {log_dir}", timeout=5)

        cmd = f"nohup {self.m['remote_bin']} {self.m['remote_config']} > {self.m['remote_log']} 2>&1 &"
        self.exec(cmd, timeout=5)

        # 轮询等待: 进程存在 → sidecar PID 存在 → UDP control ok:true
        pid = None
        for _ in range(30):
            time.sleep(1)
            pids = self.pgrep()
            if pids and not pid:
                pid = pids[0]
            if pid and self._sidecar_ready():
                return pid

        # 超时返回（虽然可能不稳定，让后续 deploy.py test 来验证）
        return pid or (self.pgrep()[0] if self.pgrep() else None)

    def _sidecar_ready(self):
        """通过 UDP control port 检查 sidecar 是否真的 ready"""
        try:
            config_str = self.exec(
                f"python3 -c \"import sys,json; d=json.load(open('{self.m['remote_config']}')); print(d.get('control_port', 20810))\"",
                timeout=5,
            )[1].read().decode().strip()
            port = int(config_str) if config_str else 20810
        except Exception:
            port = 20810
        try:
            result = self.exec(
                f"python3 -c \"import socket,json; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.settimeout(2); s.sendto(json.dumps({{'control':{{'node_status':{{}}}}}}).encode(),('127.0.0.1',{port})); r=s.recvfrom(65536)[0].decode(); print(r[:200])\"",
                timeout=5,
            )
            resp = result[1].read().decode()
            return '"ok":true' in resp or '"ok": true' in resp
        except Exception:
            return False

    def upload_relay(self):
        """上传 relay-server 二进制（部署到 home 目录，兼容非 root 用户）"""
        remote_tmp = "/tmp/relay-server-deploy"
        home = "~"
        sftp = self.client.open_sftp()
        sftp.put(RELAY_BINARY, remote_tmp)
        sftp.close()
        self.exec(
            f"rm -f {home}/relay-server && cp {remote_tmp} {home}/relay-server"
            f" && chmod +x {home}/relay-server && rm -f {remote_tmp}",
            timeout=10,
        )

    def upload_relay_config(self):
        """上传 relay-server 配置"""
        remote_tmp = "/tmp/relay-config-deploy.json"
        home = "~"
        sftp = self.client.open_sftp()
        sftp.put(RELAY_CONFIG, remote_tmp)
        sftp.close()
        self.exec(
            f"rm -f {home}/config-relay-server.json && cp {remote_tmp} {home}/config-relay-server.json"
            f" && rm -f {remote_tmp}",
            timeout=10,
        )

    def start_relay(self):
        """启动 relay-server（后台运行）"""
        self.exec("pkill -9 -f relay-server 2>/dev/null || true", timeout=5)
        time.sleep(2)

        cmd = "nohup ~/relay-server --config ~/config-relay-server.json > ~/relay-server.log 2>&1 &"
        self.exec(cmd, timeout=5)
        time.sleep(2)
        _, out, _ = self.exec("pgrep -x relay-server || echo NOT_RUNNING", timeout=5)
        if "NOT_RUNNING" in out:
            return None
        return out.strip()

    def stop_relay(self):
        """停止 relay-server"""
        self.exec("pkill -9 -f relay-server 2>/dev/null || true", timeout=5)
        time.sleep(1)

    def stop(self):
        self.kill_all()

    def grep_log(self, pattern, tail=20):
        """从远程日志中 grep"""
        _, out, _ = self.exec(
            f"grep -aE '{pattern}' {self.m['remote_log']} 2>/dev/null | tail -{tail}",
            timeout=5,
        )
        return out

    def tail_log(self, n=20):
        _, out, _ = self.exec(f"tail -{n} {self.m['remote_log']}", timeout=5)
        return out

    def check_port(self, port):
        _, out, _ = self.exec(
            f"ss -tlnp | grep {port} || echo NO_LISTENER", timeout=5
        )
        return "NO_LISTENER" not in out

    def get_p2p_state(self):
        """通过 UDP control API 查询 libp2p sidecar 状态（Kademlia）"""
        import io
        query = '''python3 -c "
import socket, json
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(5)
req = json.dumps({'control': {'node_status': {}}})
s.sendto(req.encode(), ('127.0.0.1', 20810))
try:
    data, _ = s.recvfrom(65536)
    print(data.decode())
except Exception as e:
    print(json.dumps({'ok': False, 'error': str(e)}))
"'''
        try:
            stdin, stdout, stderr = self.client.exec_command(query, timeout=10)
            raw = stdout.read().decode().strip()
            return json.loads(raw)
        except Exception as e:
            return {"ok": False, "error": str(e)}


# ── 命令: 部署 ───────────────────────────────────────────────────────
def cmd_deploy():
    """完整部署流程"""
    print("=" * 55)
    print("  libp2p / Kademlia 集群部署")
    print("=" * 55)

    for arch, path in BINARIES.items():
        if not os.path.exists(path):
            print(f"[ERR] 未找到: {path}")
            print("请先编译: zig build -Dtarget=...")
            sys.exit(1)

    # 阶段 1: 清理所有旧进程
    print("\n── 阶段 1: 清理旧进程 ──")
    for m in MACHINES:
        try:
            with RemoteNode(m) as n:
                print(f"  {m['name']}: ", end="", flush=True)
                n.kill_all()
                print("已清理")
        except Exception as e:
            print(f"  {m['name']}: [跳过] {e}")

    # 阶段 2: 上传 binary + config
    print("\n── 阶段 2: 上传 binary + config ──")
    for m in MACHINES:
        try:
            with RemoteNode(m) as n:
                print(f"  {m['name']}: ", end="", flush=True)
                n.upload_binary()
                n.upload_sidecar()
                n.upload_config()
                print("binary + sidecar + config 已上传")
        except Exception as e:
            print(f"  {m['name']}: [跳过] {e}")

    # 上传 relay-server binary + config 到 外2
    if os.path.exists(RELAY_BINARY):
        print("\n── relay-server 上传 ──")
        ext2 = MACHINES[0]
        try:
            with RemoteNode(ext2) as n:
                n.upload_relay()
                n.upload_relay_config()
                print(f"  {ext2['name']}: relay-server + config 已上传")
        except Exception as e:
            print(f"  {ext2['name']}: [跳过] {e}")

    # 阶段 3: 启动 外2（中继服务器 + relay-server）
    print("\n── 阶段 3: 启动 外2（中继服务器 + relay-server）──")
    ext2 = MACHINES[0]
    try:
        with RemoteNode(ext2) as n:
            pid = n.start()
            if pid:
                print(f"  [OK] {ext2['name']} wasi-host PID={pid}")
            else:
                print(f"  [ERR] {ext2['name']} wasi-host 启动失败!")
                print(f"  {n.tail_log(10)}")
                sys.exit(1)
            if n.check_port(8356):
                print(f"  [OK] port 8356 (relay) listening")
            if n.check_port(443) or n.check_port(8443):
                print(f"  [OK] WSS listening")

            # 启动新 relay-server
            if os.path.exists(RELAY_BINARY):
                n.upload_relay()
                n.upload_relay_config()
                relay_pid = n.start_relay()
                if relay_pid:
                    print(f"  [OK] relay-server PID={relay_pid}")
                    if n.check_port(20809):
                        print(f"  [OK] port 20809 (relay-server) listening")
                else:
                    print(f"  [..] relay-server 跳过（未找到 binary 或启动失败）")
            else:
                print(f"  [..] relay-server binary 未找到，跳过（编译: zig build -Dtarget=x86_64-linux-gnu）")

        print("  等待 外2 就绪 (5s)...")
        time.sleep(5)
    except Exception as e:
        print(f"  {ext2['name']}: [跳过] {e}")

    # 阶段 4: 启动其他节点
    print("\n── 阶段 4: 启动其余节点 ──")
    for m in MACHINES[1:]:
        print(f"  {m['name']} ({m['host']}): ", end="", flush=True)
        try:
            with RemoteNode(m) as n:
                pid = n.start()
                if pid:
                    print(f"[OK] PID={pid}")
                else:
                    print("[ERR] start failed")
        except Exception as e:
            print(f"[ERR] {e}")

    print("\n  等待 stabilize (30s)...")
    time.sleep(30)

    # 验证
    cmd_status(verbose=True)
    print("\n[OK] 部署完成。验证路由状态: python deploy.py test")


# ── 命令: 状态 ───────────────────────────────────────────────────────
def cmd_status(verbose=False):
    """查看各节点进程状态"""
    if not verbose:
        print("=" * 55)
        print("  节点状态")
        print("=" * 55)
    for m in MACHINES:
        try:
            with RemoteNode(m) as n:
                pids = n.pgrep()
                status = pids[0] if pids else "stopped"
                ports = []
                for p in [8356, 443, 8443, 20808]:
                    if n.check_port(p):
                        ports.append(str(p))
                port_str = f" [port: {','.join(ports)}]" if ports else ""
                if status != "stopped":
                    print(f"  {m['name']:<10} ({m['host']}): [OK] PID={status}{port_str}")
                else:
                    print(f"  {m['name']:<10} ({m['host']}): [--] stopped")

                # relay-server 状态（仅 外2）
                if m["name"] == "外2":
                    _, relay_out, _ = n.exec("pgrep -x relay-server || echo NOT_RUNNING", timeout=5)
                    if "NOT_RUNNING" not in relay_out:
                        relay_ok = n.check_port(20809)
                        relay_mark = "[OK]" if relay_ok else "[ERR]"
                        print(f"  {'':10}  relay-server: {relay_mark} PID={relay_out.strip()}")
                    else:
                        print(f"  {'':10}  relay-server: [--] stopped")
        except Exception as e:
            print(f"  {m['name']:<10} ({m['host']}): [ERR] {e}")


# ── 命令: 测试（路由验证）────────────────────────────────────────────
def cmd_test():
    """验证所有节点的 libp2p + Kademlia 状态"""
    print("=" * 55)
    print("  libp2p / Kademlia DHT 验证")
    print("=" * 55)
    print()

    results = []
    for m in MACHINES:
        print(f"  [{m['name']}] ({m['host']})")
        try:
            with RemoteNode(m) as n:
                st = n.get_p2p_state()
                results.append({"name": m["name"], "ok": st.get("ok", False), "routing_peers": st.get("routing_peers", 0)})

                if st.get("ok"):
                    print(f"    ✅ Ready!")
                    print(f"    PeerId:       {st.get('peer_id', '?')[:40]}...")
                    listens = st.get('listen_addrs', [])
                    print(f"    Listen:       {listens}")
                    print(f"    Kademlia:     {st.get('routing_peers', 0)} routing entries, {st.get('connected_peers', 0)} connected")
                    print(f"    DHT Store:    {st.get('store_count', 0)} records")
                    print(f"    Relay:        {'enabled' if st.get('relay_enabled') else 'disabled'}")
                else:
                    print(f"    ❌ {st.get('error', 'unknown')}")
        except Exception as e:
            print(f"    ❌ {e}")
            results.append({"name": m["name"], "ok": False, "routing_peers": 0})
        print()

    online = [r for r in results if r["ok"]]
    print("── Kademlia 集群状态 ──")
    print(f"  在线节点: {len(online)}/{len(results)}")
    for r in results:
        flag = "✅" if r["ok"] else "❌"
        print(f"  {flag} {r['name']:8s} routing={r['routing_peers']}")
    if len(online) >= 2 and all(r["routing_peers"] > 0 for r in online):
        print("\n  🎉 所有在线节点 Kademlia routing table 非空 — DHT 集群 LIVE!")
    elif len(online) >= 2:
        print("\n  ⚠️  部分节点 routing table 为空，可能需要更多 bootstrap 时间")
    else:
        print("\n  需要 ≥2 节点在线才能验证")


# ── 命令: 清理 ───────────────────────────────────────────────────────
def cmd_cleanup():
    print("=" * 55)
    print("  清理所有节点")
    print("=" * 55)
    for m in MACHINES:
        try:
            with RemoteNode(m) as n:
                n.kill_all()
                print(f"  [OK] {m['name']}: 已清理")
                if m["name"] == "外2":
                    n.stop_relay()
                    print(f"  [OK] {m['name']}: relay-server 已停止")
        except Exception as e:
            print(f"  [ERR] {m['name']}: {e}")


# ── 命令: 日志 ───────────────────────────────────────────────────────
def cmd_logs(tail=20):
    print("=" * 55)
    print("  各节点日志")
    print("=" * 55)
    for m in MACHINES:
        try:
            with RemoteNode(m) as n:
                print(f"\n── {m['name']} ({m['host']}) ──")
                print(n.tail_log(tail))
                if m["name"] == "外2":
                    _, relay_log, _ = n.exec(f"tail -{tail} ~/relay-server.log 2>/dev/null || echo '(no relay-server log)'", timeout=5)
                    if relay_log and "(no relay-server log)" not in relay_log:
                        print(f"  relay-server 日志:")
                        print(relay_log)
        except Exception as e:
            print(f"\n── {m['name']}: [ERR] {e}")


# ── 命令: 检查旧进程 ─────────────────────────────────────────────────
def cmd_check_stale():
    print("=" * 55)
    print("  检查残留旧进程")
    print("=" * 55)
    for m in MACHINES:
        try:
            with RemoteNode(m) as n:
                print(f"\n── {m['name']} ({m['host']}) ──")
                _, idx_out, _ = n.exec("pgrep -af 'index.js' 2>/dev/null || echo 'none'", timeout=5)
                _, bridge_out, _ = n.exec("pgrep -af 'bridge' 2>/dev/null || echo 'none'", timeout=5)
                _, relay_out, _ = n.exec("pgrep -af relay-server 2>/dev/null || echo 'none'", timeout=5)
                port_8356 = n.check_port(8356)
                print(f"  index.js:       {'[YES]' if idx_out != 'none' else '[--]'}")
                print(f"  bridge:         {'[YES]' if bridge_out != 'none' else '[--]'}")
                print(f"  relay-server:   {'[YES]' if relay_out != 'none' else '[--]'}")
                print(f"  port 8356:      {'[OK]  listening' if port_8356 else '[--]  not listening'}")
        except Exception as e:
            print(f"\n── {m['name']}: [ERR] {e}")


# ── 命令: 巡检 ────────────────────────────────────────────────────
def cmd_inspect(quick=False, json_mode=False):
    """完整巡检：进程、资源、Kademlia 路由、异常"""
    results = []

    def _inspect(m):
        r = {
            "name": m["name"], "host": m["host"],
            "reachable": False, "proc_count": 0, "port": False,
            "p2p_ok": False, "peer_id": "?", "kad_peers": 0, "store": 0,
            "sidecar_pid": "?", "error": None,
        }
        try:
            with RemoteNode(m) as n:
                r["reachable"] = True
                r["proc_count"] = len(n.pgrep("wasi-host"))
                r["port"] = n.check_port(20808)
                _, out, _ = n.exec("ps -C wasi-host-p2pd -o pid= 2>/dev/null || echo NO_SIDECAR", timeout=5)
                r["sidecar_pid"] = out.strip() or "NO_SIDECAR"
                st = n.get_p2p_state()
                if st.get("ok"):
                    r["p2p_ok"] = True
                    r["peer_id"] = st.get("peer_id", "?")[:30] + "..."
                    r["kad_peers"] = st.get("routing_peers", 0)
                    r["store"] = st.get("store_count", 0)
                else:
                    r["error"] = st.get("error", "p2p api fail")[:40]
        except Exception as e:
            r["error"] = str(e)[:60]
        return r

    with ThreadPoolExecutor(max_workers=8) as pool:
        futures = {pool.submit(_inspect, m): m["name"] for m in MACHINES}
        for future in as_completed(futures):
            results.append(future.result())

    results.sort(key=lambda r: NAME_ORDER.get(r["name"], ""))

    if json_mode:
        print(json.dumps(results, indent=2, ensure_ascii=False))
        return

    print("=" * 65)
    print("  libp2p / Kademlia 集群巡检")
    print("=" * 65)
    online = sum(1 for r in results if r["p2p_ok"])
    print(f"  在线: {online}/{len(results)}  存活: {sum(1 for r in results if r['reachable'])}/{len(results)}")
    print()

    for r in results:
        reach = "✅" if r["reachable"] else "❌"
        port = "🎯" if r["port"] else "—"
        p2p = "🟢" if r["p2p_ok"] else ("🔴" if r["reachable"] else "⚫")
        print(f"  {reach} [{r['name']:7s}] {r['host']:20s}  proc={r['proc_count']}  port={port} p2p={p2p}")
        if r["p2p_ok"]:
            print(f"       PeerId: {r['peer_id']}")
            print(f"       Kademlia routing={r['kad_peers']}  store={r['store']}  sidecar={r['sidecar_pid']}")
        elif r.get("error"):
            print(f"       ❌ {r['error']}")

    # 集群健康度
    print()
    if online >= 2:
        print(f"  🎉 Kademlia 集群正常（{online} 节点在线）")
    elif online == 1:
        print(f"  ⚠️  单节点模式（seed 自举，无其他 peer）")
    else:
        print(f"  ❌ 集群无在线节点")

    has_error = any(not r["p2p_ok"] for r in results)
    sys.exit(1 if has_error and online < 2 else 0)


# ── 主入口 ────────────────────────────────────────────────────────────
def main():
    parser = argparse.ArgumentParser(
        description="libp2p / Kademlia DHT 统一部署管理",
        epilog=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "command", nargs="?",
        choices=["deploy", "test", "cleanup", "status", "logs", "check-stale", "inspect"],
        default="status",
        help="操作（默认: status）",
    )
    parser.add_argument("--quick", action="store_true", help="快速模式（仅 inspect）")
    parser.add_argument("--json", action="store_true", help="JSON 输出（仅 inspect）")
    parser.add_argument("--tail", type=int, default=20, help="日志行数（默认 20）")
    args = parser.parse_args()

    cmds = {
        "deploy": cmd_deploy,
        "test": cmd_test,
        "cleanup": cmd_cleanup,
        "status": cmd_status,
        "logs": lambda: cmd_logs(tail=args.tail),
        "check-stale": cmd_check_stale,
        "inspect": lambda: cmd_inspect(quick=args.quick, json_mode=args.json),
    }

    cmds[args.command]()


if __name__ == "__main__":
    main()
