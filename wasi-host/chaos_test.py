#!/usr/bin/env python3
"""网络健康 + 故障注入测试（真实集群）

可以独立跑: python chaos_test.py [--scenario A|B|all]
也可以被 deploy.py 调用: deploy.py verify 或 deploy.py deploy --verify

导出函数供 deploy.py / CI 调用:
  run_verify()          — 轻量健康检查（所有节点 ready + DHT 写入传播）
  run_scenario_A()      — 网络层 iptables 隔离 node59 30s
  run_scenario_B()      — kill node60 + 重启
"""

import argparse, json, socket, subprocess, sys, time
from pathlib import Path

# ── 让 deploy.py 可以 import 自己 ──────────────────────────────────────
DEPLOY_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(DEPLOY_DIR))
import deploy as d  # noqa: E402

# ── 工具 ────────────────────────────────────────────────────────────────
def _ssh(host, cmd, key=None, timeout=15):
    key_arg = ["-i", key] if key else []
    try:
        r = subprocess.run(
            ["ssh", "-o", "StrictHostKeyChecking=no", *key_arg, host, cmd],
            capture_output=True, text=True, timeout=timeout
        )
        return r.returncode, r.stdout.strip(), r.stderr.strip()
    except subprocess.TimeoutExpired:
        return -1, "", "timeout"

def _machine(name):
    for m in d.MACHINES:
        if m["name"] == name:
            return m
    return None

def _udp_remote(name, timeout=4):
    m = _machine(name)
    if not m:
        return {"ok": False, "error": f"unknown node {name}"}
    key = m.get("key_filename")
    cmd = (
        'python3 -c \''
        'import socket,json; '
        's=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); '
        's.settimeout(3); '
        's.sendto(json.dumps({"control":{"node_status":{}}}).encode(),("127.0.0.1",20810)); '
        'd,_=s.recvfrom(65535); print(d.decode())\''
    )
    try:
        rc, out, err = _ssh(f"{m['user']}@{m['host']}", cmd, key=key, timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": "ssh timeout"}
    try:
        return json.loads(out.split("\n")[-1])
    except Exception:
        return {"ok": False, "error": out or err}

def _udp_local(port=20810):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(3)
    s.sendto(json.dumps({"control": {"node_status": {}}}).encode(), ("127.0.0.1", port))
    data, _ = s.recvfrom(65535)
    return json.loads(data.decode())

def _udp_put_local(key, value, port=20810):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(3)
    s.sendto(json.dumps({"control": {"dht_put": {"key": key, "value": value}}}).encode(), ("127.0.0.1", port))
    data, _ = s.recvfrom(65535)
    return json.loads(data.decode())

def _udp_get_remote(name, key, timeout=4):
    m = _machine(name)
    if not m:
        return None
    keyfile = m.get("key_filename")
    cmd = (
        'python3 -c \''
        'import socket,json; '
        's=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); '
        's.settimeout(5); '
        f's.sendto(json.dumps({{"control":{{"dht_get":{{"key":"{key}"}}}}}}).encode(),("127.0.0.1",20810)); '
        'd,_=s.recvfrom(65535); print(d.decode())\''
    )
    rc, out, err = _ssh(f"{m['user']}@{m['host']}", cmd, key=keyfile, timeout=timeout)
    try:
        return json.loads(out.split("\n")[-1])
    except Exception:
        return None

def _summarize(name, st):
    peers = st.get("routing_peers", "?")
    conn = st.get("connected_peers", "?")
    relay = st.get("relay_enabled", "?")
    autonat = str(st.get("autonat_status", "?"))[:20]
    ready = st.get("sidecar_ready")
    mark = "✅" if ready else "❌"
    return f"  {mark} {name:<7} peers={peers:>3} conn={conn:>3} relay={relay} autonat={autonat}"


# ═══════════════════════════════════════════════════════════════════════
# 导出函数: run_verify()  — 轻量集成验证（deploy 后 + CI 可用）
# ═══════════════════════════════════════════════════════════════════════

def run_verify(names=None, duration_s=120, **_):
    """验证所有节点 ready + DHT 写入传播。

    返回 dict: {"ok": bool, "nodes": [...], "writes": [...], "summary": str}
    deploy.py 或 CI 脚本可以直接读 ok 字段判退出码。
    """
    results = {"ok": True, "nodes": [], "writes": [], "summary": ""}
    errors = []
    t = int(time.time())

    # 1. 所有节点 ready
    print("\n[verify] 阶段 1: 节点 ready 检查")
    if names is None:
        names = [m["name"] for m in d.MACHINES]
        names.append("seed")
    for name in names:
        st = _udp_local() if name == "seed" else _udp_remote(name)
        results["nodes"].append({"name": name, "status": st})
        print(_summarize(name, st))
        if not st.get("ok") or not st.get("sidecar_ready"):
            errors.append(f"{name} not ready: {st}")
        elif (st.get("routing_peers") or 0) < 2:
            errors.append(f"{name} routing_peers too low: {st.get('routing_peers')}")

    # 2. DHT 写入 + 传播验证
    print(f"\n[verify] 阶段 2: seed 写入 DHT + 全集群传播验证 (timeout {duration_s}s)")
    write_key = f"verify-{t}"
    start = time.time()
    put_resp = _udp_put_local(write_key, "verify-value")
    put_ok = put_resp.get("ok") and (put_resp.get("accepted") or put_resp.get("accepted_local"))
    results["writes"].append({"writer": "seed", "key": write_key, "put_ok": put_ok})
    print(f"  seed put {write_key}: ok={put_resp.get('ok')} accepted={put_resp.get('accepted') or put_resp.get('accepted_local')}")

    matched = 0
    tried = set()
    for name in names:
        tried.add(name)
        while time.time() - start < duration_s:
            g = _udp_local() if name == "seed" else _udp_get_remote(name, write_key)
            if g and g.get("ok") and g.get("found") and g.get("value") == "verify-value":
                print(f"  ✅ {name} read OK")
                matched += 1
                break
            time.sleep(2)
        else:
            print(f"  ❌ {name} read FAIL (timeout)")

    results["matched"] = matched
    results["total"] = len(names)

    if errors:
        results["ok"] = False
        results["summary"] = "FAIL: " + "; ".join(errors)
    elif matched < len(names):
        results["ok"] = False
        results["summary"] = f"FAIL: 只 {matched}/{len(names)} 节点能读到 DHT 写入"
    else:
        results["summary"] = f"OK: {matched}/{len(names)} 节点 ready + DHT 传播 OK"

    print(f"\n[verify] {results['summary']}")
    return results


# ═══════════════════════════════════════════════════════════════════════
# 导出函数: 故障注入场景
# ═══════════════════════════════════════════════════════════════════════

def run_scenario_a(target="node59", block_s=30, verify_recovery_s=45, **_):
    """iptables OUTPUT DROP 隔离 target TCP 20808，恢复后验证 bootstrap 保活。"""
    m = _machine(target)
    assert m, f"no such node: {target}"
    key = m.get("key_filename")

    print(f"\n{'='*60}")
    print(f"  场景 A: 网络隔离 {target} ({m['host']}) {block_s}s")
    print(f"{'='*60}")

    rc, _, err = _ssh(f"{m['user']}@{m['host']}",
                      "which iptables || echo NO_IPTABLES", key=key)
    if rc != 0 or "NO_IPTABLES" in err + _:
        print(f"[SKIP] {target} 无 iptables (容器/受限环境)")
        return {"ok": None, "summary": "skipped"}

    # 基线
    print("\n[t-1s] 基线")
    for n in ["seed", "外2", target]:
        print(_summarize(n, _udp_local() if n == "seed" else _udp_remote(n)))

    # 注入
    print(f"\n[t=0s] 注入: iptables -A OUTPUT -p tcp --dport 20808 -j DROP")
    _ssh(f"{m['user']}@{m['host']}",
         "iptables -A OUTPUT -p tcp --dport 20808 -j DROP", key=key)
    time.sleep(5)
    print(f"[t+5s] {target} connected={_udp_remote(target).get('connected_peers')}")

    # 等 block_s，然后恢复
    print(f"\n[t+{block_s}s] 恢复: iptables -D OUTPUT ... DROP 20808")
    time.sleep(block_s - 5)
    _ssh(f"{m['user']}@{m['host']}",
         "iptables -D OUTPUT -p tcp --dport 20808 -j DROP", key=key)
    time.sleep(2)

    # 采证: bootstrap 保活能不能拉起来
    print(f"\n[t+{block_s+2}s] 等待 bootstrap 保活 (最多 {verify_recovery_s}s)")
    start = time.time()
    recovered = False
    while time.time() - start < verify_recovery_s:
        st = _udp_remote(target)
        if (st.get("connected_peers") or 0) >= 3:
            elapsed = int(time.time() - start)
            print(f"  ✅ 恢复! {target} connected={st.get('connected_peers')} ({elapsed}s)")
            recovered = True
            break
        time.sleep(5)
    if not recovered:
        print(f"  ❌ {target} 恢复超时")

    # 清理
    _ssh(f"{m['user']}@{m['host']}",
         "iptables -D OUTPUT -p tcp --dport 20808 -j DROP 2>/dev/null; echo cleaned", key=key)

    result = {"ok": recovered, "summary": f"{'PASS' if recovered else 'FAIL'} bootstrap keepalive recovery"}
    print(f"\n[场景 A] {result['summary']}")
    return result


def run_scenario_b(target="node60", down_s=30, boot_timeout_s=60, **_):
    """kill target → 持续写入 → 重启 → 验证 DHT 数据恢复。"""
    m = _machine(target)
    assert m
    key = m.get("key_filename")

    print(f"\n{'='*60}")
    print(f"  场景 B: kill {target} + 持续写入 + 重启恢复")
    print(f"{'='*60}")

    # 基线
    print("\n[t-1s] 基线")
    for n in ["seed", "外2", target]:
        print(_summarize(n, _udp_local() if n == "seed" else _udp_remote(n)))

    # kill
    print(f"\n[t=0s] kill {target}")
    _ssh(f"{m['user']}@{m['host']}",
         "pkill -9 -f wasi-host-p2pd; pkill -9 -f 'wasi-host '; sleep 2; echo killed",
         key=key)

    # 持续写入
    print(f"\n[t+10s] seed 持续写入 5 条 (验证集群不因单点挂掉停摆)")
    all_accepted = True
    for i in range(5):
        key1 = f"chaos-b-{int(time.time())}-{i}"
        r = _udp_put_local(key1, f"v{i}")
        ok = r.get("ok") and (r.get("accepted") or r.get("accepted_local"))
        if not ok:
            all_accepted = False
        print(f"  put {key1}: ok={r.get('ok')} accepted={r.get('accepted') or r.get('accepted_local')}")

    # 等 down_s 然后重启
    print(f"\n[t+{down_s}s] 重启 {target}")
    time.sleep(down_s - 10)
    remote_bin = m["remote_bin"]
    remote_cfg = m["remote_config"]
    _ssh(f"{m['user']}@{m['host']}",
         f"cd {remote_bin.rsplit('/',1)[0]} && "
         f"setsid bash -c './wasi-host {remote_cfg} >> {m['remote_log']} 2>&1' &",
         key=key)

    # 等 ready
    print(f"\n[t+{down_s}s] 等待 {target} ready + DHT bootstrap (最多 {boot_timeout_s}s)")
    start = time.time()
    boot_ok = False
    while time.time() - start < boot_timeout_s:
        st = _udp_remote(target)
        if st.get("sidecar_ready") and (st.get("routing_peers") or 0) >= 3:
            elapsed = int(time.time() - start)
            print(f"  ✅ ready! routing={st.get('routing_peers')} ({elapsed}s)")
            boot_ok = True
            break
        time.sleep(5)

    # 写入 + 读回验证
    print("\n[写后验证] seed 写 → target 读")
    time.sleep(3)
    final_key = f"chaos-final-{int(time.time())}"
    r = _udp_put_local(final_key, "verify")
    put_ok = r.get("ok") and (r.get("accepted") or r.get("accepted_local"))
    print(f"  seed put {final_key}: ok={r.get('ok')}")
    g = _udp_get_remote(target, final_key)
    read_ok = g and g.get("ok") and g.get("found") and g.get("value") == "verify"
    print(f"  {target} get: found={g.get('found') if g else None} value={g.get('value') if g else None} {'✅' if read_ok else '❌'}")

    ok = boot_ok and read_ok and all_accepted
    result = {
        "ok": ok,
        "summary": f"{'PASS' if ok else 'FAIL'} boot={boot_ok} read={read_ok} cluster_writes={all_accepted}",
        "cluster_writes": all_accepted, "boot": boot_ok, "read": read_ok,
    }
    print(f"\n[场景 B] {result['summary']}")
    return result


# ── CLI main ────────────────────────────────────────────────────────────
def _cli_main():
    ap = argparse.ArgumentParser(description="真实集群故障注入 + 健康验证")
    ap.add_argument("--scenario", choices=["A", "B", "all", "verify"], default="all")
    ap.add_argument("--target", default=None, help="隔离/重启的节点名 (默认 node59/node60)")
    args = ap.parse_args()

    print("⚠️  真实集群测试!")
    input("   按 Enter 继续，Ctrl+C 取消...")

    results = {}
    if args.scenario in ("verify", "all"):
        results["verify"] = run_verify()
    if args.scenario in ("A", "all"):
        results["A"] = run_scenario_a(target=args.target or "node59")
    if args.scenario in ("B", "all"):
        results["B"] = run_scenario_b(target=args.target or "node60")

    print(f"\n{'='*60}")
    print("  总览")
    print(f"{'='*60}")
    overall = True
    for k, v in results.items():
        ok = v.get("ok")
        mark = "✅" if ok is True else "❌" if ok is False else "⏭️"
        print(f"  {mark} {k}: {v.get('summary', '')}")
        if ok is False:
            overall = False
    sys.exit(0 if overall else 1)


if __name__ == "__main__":
    _cli_main()
