#!/usr/bin/env python3
"""One-click read-only DHT network health check with optional write probes.

Remote credentials are loaded from deploy.py, never copied into this file.
"""

from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor, as_completed
import importlib.util
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time

PROBE_SCRIPT = r'''
import base64
import json
import re
import socket
import sys
import threading
import time

job = json.loads(base64.b64decode(sys.argv[1]).decode("utf-8"))


def udp(action, params, timeout):
    payload = json.dumps({"control": {action: params or {}}}).encode("utf-8")
    started = time.perf_counter()
    last_error = None
    for attempt in range(2):
        client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        client.settimeout(timeout)
        try:
            client.sendto(payload, ("127.0.0.1", job.get("control_port", 20810)))
            data, _ = client.recvfrom(65535)
            response = json.loads(data.decode("utf-8", "replace"))
            return response, round((time.perf_counter() - started) * 1000), None
        except ConnectionResetError as error:
            last_error = repr(error)
            time.sleep(0.15)
        except Exception as error:
            last_error = repr(error)
        finally:
            client.close()
        if last_error and attempt == 0 and "timed out" not in last_error:
            continue
        break
    return None, round((time.perf_counter() - started) * 1000), last_error


def appended_log(path, offset):
    if not path:
        return "", offset
    try:
        size = __import__("os").path.getsize(path)
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            handle.seek(offset if size >= offset else 0)
            text = handle.read()
        return text, size
    except OSError:
        return "", offset


if job.get("mode") == "call":
    response, ms, error = udp(
        job["action"], job.get("params"), job.get("timeout", 22)
    )
    print(json.dumps({"ms": ms, "response": response, "transport_error": error}))
    raise SystemExit(0)

result = {
    "initial_status": None,
    "initial_status_ms": None,
    "initial_status_error": None,
    "concurrent_status": None,
    "concurrent_status_ms": None,
    "gets": [],
    "new_fatal": 0,
    "new_inconclusive": 0,
}
log_path = job.get("log")
try:
    log_offset = __import__("os").path.getsize(log_path) if log_path else 0
except OSError:
    log_offset = 0

status, ms, error = udp("node_status", {}, job.get("status_timeout", 7))
result["initial_status"] = status
result["initial_status_ms"] = ms
result["initial_status_error"] = error
if not status or not status.get("ok") or not status.get("sidecar_ready"):
    text, _ = appended_log(log_path, log_offset)
    result["new_fatal"] = len(re.findall(
        r"panic|Illegal instruction|GLIBC_|SidecarUnavailable|No space left", text
    ))
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(0)

threads = []
lock = threading.Lock()
stamp = job["stamp"]


def run_get(index):
    key = "netcheck-health-missing-%s-%d-%d" % (stamp, job["node_index"], index)
    response, elapsed, transport_error = udp(
        "dht_get", {"key": key}, job.get("timeout", 22)
    )
    item = {
        "index": index,
        "key": key,
        "ms": elapsed,
        "response": response,
        "transport_error": transport_error,
    }
    with lock:
        result["gets"].append(item)


for index in range(3):
    thread = threading.Thread(target=run_get, args=(index,))
    thread.start()
    threads.append(thread)
time.sleep(0.15)
status, ms, error = udp("node_status", {}, job.get("status_timeout", 7))
result["concurrent_status"] = status
result["concurrent_status_ms"] = ms
result["concurrent_status_error"] = error
for thread in threads:
    thread.join()
result["gets"].sort(key=lambda item: item["index"])

text, _ = appended_log(log_path, log_offset)
result["new_fatal"] = len(re.findall(
    r"panic|Illegal instruction|GLIBC_|SidecarUnavailable|No space left", text
))
result["new_inconclusive"] = text.count("DHT get finished without a conclusive result")
print(json.dumps(result, ensure_ascii=False))
'''

DEFAULT_REMOTES = ("node59", "node60", "外2")


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--inventory-dir",
        help="Directory containing deploy.py; defaults to cwd or wasi-host/",
    )
    parser.add_argument(
        "--nodes",
        help="Comma-separated node names; defaults to node59,node60,外2,seed",
    )
    parser.add_argument("--no-seed", action="store_true", help="Exclude local seed")
    parser.add_argument(
        "--seed-host",
        default=os.environ.get("WASI_SEED_TCP_HOST", "192.168.2.210"),
        help="LAN/TCP address of the local seed; default 192.168.2.210",
    )
    parser.add_argument("--control-port", type=int, default=20810)
    parser.add_argument("--tcp-port", type=int, default=20808)
    parser.add_argument("--timeout", type=int, default=22, help="Get RPC timeout")
    parser.add_argument("--status-timeout", type=int, default=7)
    parser.add_argument("--ssh-timeout", type=int, default=60)
    parser.add_argument("--min-routing-peers", type=int, default=2)
    parser.add_argument("--skip-tcp", action="store_true")
    parser.add_argument("--write-test", action="store_true")
    parser.add_argument("--json", action="store_true", dest="as_json")
    parser.add_argument("--list-nodes", action="store_true")
    return parser.parse_args()


def load_inventory(explicit_dir):
    candidates = []
    if explicit_dir:
        candidates.append(Path(explicit_dir))
    else:
        cwd = Path.cwd()
        candidates.extend([cwd, cwd / "wasi-host"])
        candidates.append(Path(__file__).resolve().parents[4] / "wasi-host")
    for directory in candidates:
        path = directory / "deploy.py"
        if not path.is_file():
            continue
        spec = importlib.util.spec_from_file_location("wasi_health_deploy", path)
        module = importlib.util.module_from_spec(spec)
        assert spec.loader is not None
        spec.loader.exec_module(module)
        return module, path
    raise SystemExit("deploy.py not found; run from wasi-host or pass --inventory-dir")


def make_nodes(args, machines):
    inventory = {item["name"]: item for item in machines}
    if args.nodes is not None:
        names = [name.strip() for name in args.nodes.split(",") if name.strip()]
    else:
        names = list(DEFAULT_REMOTES) + ["seed"]
    if args.no_seed:
        names = [name for name in names if name != "seed"]
    nodes = []
    for index, name in enumerate(names):
        if name == "seed":
            nodes.append({
                "name": "seed",
                "host": args.seed_host,
                "local": True,
                "log": None,
                "index": index,
            })
        elif name in inventory:
            machine = inventory[name]
            nodes.append({
                "name": name,
                "host": machine["host"],
                "local": False,
                "log": machine.get("remote_log"),
                "machine": machine,
                "index": index,
            })
        else:
            raise SystemExit("unknown node %r; available: %s,seed" % (
                name, ",".join(inventory)
            ))
    if not nodes:
        raise SystemExit("no nodes selected; check --nodes or remove --no-seed")
    return nodes


def tcp_probe(node, port):
    started = time.perf_counter()
    client = socket.socket()
    client.settimeout(4)
    try:
        client.connect((node["host"], port))
        return {"ok": True, "ms": round((time.perf_counter() - started) * 1000)}
    except Exception as error:
        return {
            "ok": False,
            "ms": round((time.perf_counter() - started) * 1000),
            "error": repr(error),
        }
    finally:
        client.close()


class NodeClient:
    def __init__(self, node, deploy_module, args):
        self.node = node
        self.deploy_module = deploy_module
        self.args = args
        self.remote = None

    def ensure(self):
        if self.node["local"] or self.remote is not None:
            return
        self.remote = self.deploy_module.RemoteNode(self.node["machine"])
        self.remote.connect(timeout=10)

    def close(self):
        if self.remote is not None:
            self.remote.close()
            self.remote = None

    def call(self, job):
        payload = dict(job)
        payload.setdefault("control_port", self.args.control_port)
        encoded_job = base64.b64encode(
            json.dumps(payload, ensure_ascii=False).encode("utf-8")
        ).decode("ascii")
        if self.node["local"]:
            completed = subprocess.run(
                [sys.executable, "-c", PROBE_SCRIPT, encoded_job],
                capture_output=True,
                text=True,
                timeout=self.args.ssh_timeout,
            )
            if completed.returncode != 0:
                raise RuntimeError(completed.stderr[-1000:])
            return json.loads(completed.stdout.strip().splitlines()[-1])
        self.ensure()
        encoded_script = base64.b64encode(PROBE_SCRIPT.encode("utf-8")).decode("ascii")
        command = "echo %s | base64 -d | python3 - %s" % (
            encoded_script, encoded_job
        )
        assert self.remote is not None
        code, out, err = self.remote.exec(command, timeout=self.args.ssh_timeout)
        if code != 0:
            raise RuntimeError((out + "\n" + err)[-1500:])
        try:
            return json.loads(out.strip().splitlines()[-1])
        except (IndexError, json.JSONDecodeError):
            raise RuntimeError(("bad probe output: " + out + "\n" + err)[-1500:])


def status_summary(status):
    if not isinstance(status, dict):
        return None
    keys = (
        "ok", "peer_id", "sidecar_ready", "routing_peers",
        "connected_peers", "store_count",
    )
    return {key: status.get(key) for key in keys}


def classify_get(item):
    if item.get("transport_error"):
        return "transport_error"
    response = item.get("response")
    if not isinstance(response, dict):
        return "invalid_response"
    if response.get("ok") is True and response.get("found") is False:
        return "not_found"
    if response.get("ok") is True and response.get("found") is True:
        return "unexpected_found"
    if response.get("ok") is False:
        error = response.get("error") or "rpc_error"
        if error in ("Timeout", "RemoteUnavailable"):
            return "inconclusive:" + error
        return "rpc_error:" + str(error)
    return "invalid_response"


def check_node(client, args, stamp, min_routing_peers):
    node = client.node
    result = {
        "name": node["name"],
        "tcp": None,
        "status": None,
        "concurrent_status": None,
        "gets": [],
        "warnings": [],
        "failures": [],
    }
    if not args.skip_tcp:
        result["tcp"] = tcp_probe(node, args.tcp_port)
        if not result["tcp"]["ok"]:
            result["failures"].append("tcp_unreachable")
    try:
        probe = client.call({
            "mode": "check",
            "stamp": stamp,
            "node_index": node["index"],
            "log": node.get("log"),
            "timeout": args.timeout,
            "status_timeout": args.status_timeout,
        })
    except Exception as error:
        result["failures"].append("probe_failed: " + repr(error))
        return result

    status = probe.get("initial_status")
    result["status"] = status_summary(status)
    result["status_ms"] = probe.get("initial_status_ms")
    if not status or not status.get("ok") or not status.get("sidecar_ready"):
        result["failures"].append("control_plane_not_ready")
    else:
        routing = status.get("routing_peers") or 0
        if routing < min_routing_peers:
            result["warnings"].append("routing_peers=%d" % routing)
    if probe.get("initial_status_error"):
        result["failures"].append(
            "status_transport: " + probe["initial_status_error"]
        )

    concurrent = probe.get("concurrent_status")
    result["concurrent_status"] = status_summary(concurrent)
    result["concurrent_status_ms"] = probe.get("concurrent_status_ms")
    if concurrent and concurrent.get("ok") and concurrent.get("sidecar_ready"):
        if (probe.get("concurrent_status_ms") or 0) > 1000:
            result["warnings"].append("slow_concurrent_status")
    elif status and status.get("ok"):
        result["failures"].append("concurrent_status_failed")

    for item in probe.get("gets", []):
        outcome = classify_get(item)
        response = item.get("response")
        result["gets"].append({
            "ms": item.get("ms"),
            "outcome": outcome,
            "response": response,
            "transport_error": item.get("transport_error"),
        })
        if outcome == "not_found":
            if (item.get("ms") or 0) > 3000:
                result["warnings"].append("slow_get=%dms" % item["ms"])
            continue
        if outcome.startswith("inconclusive:"):
            result["warnings"].append(outcome)
        else:
            result["failures"].append(outcome)
    if len(result["gets"]) != 3 and status and status.get("ok"):
        result["failures"].append("missing_get_results")
    if probe.get("new_fatal", 0):
        result["failures"].append("new_fatal_log=%d" % probe["new_fatal"])
    result["new_inconclusive"] = probe.get("new_inconclusive", 0)
    return result


def call_udp(client, action, params, timeout):
    return client.call({
        "mode": "call",
        "action": action,
        "params": params,
        "timeout": timeout,
        "status_timeout": timeout,
    })


def run_write_tests(clients, stamp, timeout):
    by_name = {client.node["name"]: client for client in clients}
    preferred = [name for name in ("node60", "外2") if name in by_name]
    if not preferred and clients:
        preferred = [clients[0].node["name"]]
    writers = preferred[:2]
    write_results = []
    for writer in writers:
        writer_tag = "ext2" if writer == "外2" else writer
        key = "netcheck-health-write-%s-%s" % (stamp, writer_tag)
        value = "health-%s-%s" % (stamp, writer_tag)
        entry = {"writer": writer, "key": key, "value": value, "reads": []}
        try:
            put = call_udp(
                by_name[writer], "dht_put", {"key": key, "value": value}, timeout
            )
            entry["put"] = put
            response = put.get("response") or {}
            if not response.get("ok") or not (response.get("accepted") or response.get("accepted_local")):
                entry["failures"] = ["put_failed"]
                write_results.append(entry)
                continue
            for client in clients:
                name = client.node["name"]
                try:
                    read = call_udp(
                        client, "dht_get", {"key": key}, timeout
                    )
                    response = read.get("response") or {}
                    matched = (
                        response.get("ok") is True
                        and response.get("found") is True
                        and response.get("value") == value
                    )
                    item = {
                        "node": name,
                        "ms": read.get("ms"),
                        "matched": matched,
                        "response": response,
                        "transport_error": read.get("transport_error"),
                    }
                    if not matched:
                        item["failure"] = "value_mismatch_or_get_failed"
                except Exception as error:
                    item = {"node": name, "matched": False, "error": repr(error)}
                entry["reads"].append(item)
        except Exception as error:
            entry["failures"] = ["write_probe_failed: " + repr(error)]
        entry["ok"] = evaluate_write(entry, clients, writer)
        write_results.append(entry)
    return write_results


def evaluate_write(entry, clients, writer_name):
    """Write probe ok if writer's own node read succeeds and at least 1 other does.

    NAT loopback (RemoteUnavailable) on LAN nodes reading their own
    public IP through relay is expected — not fatal.
    """
    if entry.get("failures"):
        return False
    if len(entry.get("reads", [])) != len(clients):
        return False
    reads = entry["reads"]
    own = next((r for r in reads if r["node"] == writer_name), None)
    if not own or not own.get("matched"):
        return False
    ext = next((r for r in reads if r["node"] == "外2"), None)
    if ext and not ext.get("matched"):
        return False
    matched_count = sum(1 for r in reads if r.get("matched"))
    return matched_count >= 2


def render_human(report):
    lines = ["NETWORK_HEALTH " + report["overall"].upper()]
    for node in report["nodes"]:
        tcp = node.get("tcp")
        tcp_text = "skip" if tcp is None else "%s/%sms" % (
            "ok" if tcp["ok"] else "FAIL", tcp.get("ms")
        )
        status = node.get("status") or {}
        status_text = "ready" if status.get("sidecar_ready") else "NOT_READY"
        gets = ",".join(
            "%s/%sms" % (item["outcome"], item.get("ms"))
            for item in node.get("gets", [])
        ) or "none"
        lines.append(
            "%-7s tcp=%s status=%sms/%s peers=%s control=%sms gets=[%s]" % (
                node["name"], tcp_text, node.get("status_ms"), status_text,
                status.get("routing_peers"), node.get("concurrent_status_ms"), gets,
            )
        )
        if node.get("warnings"):
            lines.append("  WARNINGS " + "; ".join(node["warnings"]))
        if node.get("failures"):
            lines.append("  FAILURES " + "; ".join(node["failures"]))
    for write in report.get("write_tests", []):
        lines.append("WRITE %s key=%s ok=%s" % (
            write["writer"], write["key"], write.get("ok")
        ))
        for read in write.get("reads", []):
            lines.append(
                "  READ %-7s %s %sms" % (
                    read["node"], "OK" if read.get("matched") else "FAIL",
                    read.get("ms"),
                )
            )
        if write.get("failures"):
            lines.append("  FAILURES " + "; ".join(write["failures"]))
    return "\n".join(lines)


def main():
    args = parse_args()
    deploy_module, inventory_path = load_inventory(args.inventory_dir)
    nodes = make_nodes(args, deploy_module.MACHINES)
    if args.list_nodes:
        print("inventory:", inventory_path)
        for node in nodes:
            print("%s\t%s\t%s" % (
                node["name"], node["host"], "local" if node["local"] else "ssh"
            ))
        return 0

    stamp = str(int(time.time()))
    clients = [NodeClient(node, deploy_module, args) for node in nodes]
    results = []
    try:
        with ThreadPoolExecutor(max_workers=len(clients)) as pool:
            futures = {
                pool.submit(
                    check_node, client, args, stamp, args.min_routing_peers
                ): client
                for client in clients
            }
            for future in as_completed(futures):
                results.append(future.result())
        order = {node["name"]: index for index, node in enumerate(nodes)}
        results.sort(key=lambda item: order[item["name"]])
        report = {
            "overall": "pass",
            "timestamp": int(time.time()),
            "nodes": results,
        }
        if args.write_test:
            report["write_tests"] = run_write_tests(
                clients, stamp, args.timeout
            )
    finally:
        for client in clients:
            client.close()

    hard_failure = any(node["failures"] for node in results)
    degraded = any(node["warnings"] for node in results)
    if args.write_test:
        hard_failure = hard_failure or any(
            not write.get("ok") for write in report["write_tests"]
        )
    if hard_failure:
        report["overall"] = "fail"
    elif degraded:
        report["overall"] = "degraded"
    if args.as_json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print(render_human(report))
    return 1 if hard_failure else 2 if degraded else 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130)
