#!/usr/bin/env python3
"""Staged wasi-host rollout with verified artifacts and automatic rollback.

No credentials are embedded. Use WASI_DEPLOY_* environment variables or
--machine NAME to reuse deploy.py's existing inventory from the project cwd.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import posixpath
import sys
import time
import uuid

REMOTE_SCRIPT = r'''
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import time

job = json.load(open(sys.argv[1], encoding="utf-8"))
base = job["base"]
host = os.path.join(base, "wasi-host")
sidecar = os.path.join(base, "wasi-host-p2pd")
core = os.path.join(base, "zig-out", "plugins", "core.wasm")
items = [
    (host, job["host_tmp"], job["host_sha"], 0o755),
    (sidecar, job["sidecar_tmp"], job["sidecar_sha"], 0o755),
    (core, job["core_tmp"], job["core_sha"], 0o644),
]


def log(message):
    print(message, flush=True)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def run(args, timeout=25):
    return subprocess.run(
        args,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=timeout,
    )


def pgrep(name):
    return run(["pgrep", "-x", name]).stdout.strip()


def stop_processes():
    for name in ("wasi-host", "wasi-host-p2pd"):
        run(["pkill", "-TERM", "-x", name])
    for _ in range(50):
        if not pgrep("wasi-host") and not pgrep("wasi-host-p2pd"):
            break
        time.sleep(0.2)
    for name in ("wasi-host", "wasi-host-p2pd"):
        run(["pkill", "-KILL", "-x", name])
    time.sleep(1)


def start_process():
    log_handle = open(job["log"], "ab", buffering=0)
    process = subprocess.Popen(
        [host, job["config"]],
        cwd=base,
        stdin=subprocess.DEVNULL,
        stdout=log_handle,
        stderr=subprocess.STDOUT,
        start_new_session=True,
        close_fds=True,
    )
    log_handle.close()
    return process.pid


def request(action, params=None, timeout=4):
    payload = json.dumps({"control": {action: params or {}}}).encode()
    client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    client.settimeout(timeout)
    try:
        for attempt in range(3):
            try:
                client.sendto(payload, ("127.0.0.1", job["control_port"]))
                data, _ = client.recvfrom(65535)
                return json.loads(data.decode("utf-8", "replace"))
            except ConnectionResetError:
                time.sleep(0.2)
            except Exception:
                if attempt == 2:
                    return None
        return None
    finally:
        client.close()


def healthy():
    status = request("node_status")
    if not status or not status.get("ok") or not status.get("sidecar_ready"):
        return False, status
    expected = job.get("expected_peer_id")
    if expected and status.get("peer_id") != expected:
        return False, status
    return True, status


def backup(tag):
    for destination, _, _, _ in items:
        shutil.copy2(destination, destination + ".bak-getdeep-" + tag)


def restore(tag):
    for destination, _, _, mode in items:
        shutil.copy2(destination + ".bak-getdeep-" + tag, destination)
        os.chmod(destination, mode)


for destination, temporary, expected, _ in items:
    actual = sha256(temporary)
    log("UPLOAD_SHA %s %s" % (destination, actual))
    if actual != expected:
        raise SystemExit("upload hash mismatch: " + destination)

tag = time.strftime("%Y%m%d-%H%M%S")
backup(tag)
log("BACKUP_TAG " + tag)
stop_processes()
try:
    for destination, temporary, expected, mode in items:
        staging = destination + ".getdeep-new"
        shutil.copyfile(temporary, staging)
        os.chmod(staging, mode)
        os.replace(staging, destination)
        if sha256(destination) != expected:
            raise RuntimeError("installed hash mismatch: " + destination)

    pid = start_process()
    log("STARTED_PID %d" % pid)
    status = None
    deadline = time.time() + job["startup_timeout"]
    while time.time() < deadline:
        time.sleep(2)
        ok, status = healthy()
        if ok:
            break
        if not pgrep("wasi-host"):
            break
    else:
        ok = False
    if not ok:
        raise RuntimeError("health check failed: " + repr(status))

    log("STATUS " + json.dumps({
        key: status.get(key)
        for key in ("ok", "peer_id", "sidecar_ready", "routing_peers", "store_count")
    }, ensure_ascii=False))
    if job.get("get_key"):
        result = request("dht_get", {"key": job["get_key"]}, timeout=job["get_timeout"])
        log("GET_RESULT " + json.dumps(result, ensure_ascii=False)[:4000])
    log("DEPLOY_SUCCESS " + tag)
except Exception as error:
    log("DEPLOY_FAILURE " + repr(error))
    try:
        lines = Path(job["log"]).read_text(encoding="utf-8", errors="replace").splitlines()
        log("\n".join(lines[-60:]))
    except Exception:
        pass
    stop_processes()
    restore(tag)
    pid = start_process()
    log("ROLLBACK_STARTED %d %s" % (pid, tag))
    time.sleep(8)
    ok, status = healthy()
    log("ROLLBACK_STATUS ok=%s %s" % (ok, json.dumps(status)[:1200] if status else "null"))
    raise SystemExit(1)
finally:
    for _, temporary, _, _ in items:
        try:
            os.remove(temporary)
        except FileNotFoundError:
            pass
'''


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--machine", help="Machine name in deploy.py inventory")
    parser.add_argument("--host", default=os.environ.get("WASI_DEPLOY_HOST"))
    parser.add_argument("--user", default=os.environ.get("WASI_DEPLOY_USER"))
    parser.add_argument("--password", default=os.environ.get("WASI_DEPLOY_PASSWORD"))
    parser.add_argument("--port", type=int, default=int(os.environ.get("WASI_DEPLOY_PORT", "22")))
    parser.add_argument("--base", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--host-artifact", required=True)
    parser.add_argument("--sidecar-artifact", required=True)
    parser.add_argument("--core-artifact", required=True)
    parser.add_argument("--host-sha", required=True)
    parser.add_argument("--sidecar-sha", required=True)
    parser.add_argument("--core-sha", required=True)
    parser.add_argument("--expected-peer-id")
    parser.add_argument("--control-port", type=int, default=20810)
    parser.add_argument("--startup-timeout", type=int, default=75)
    parser.add_argument("--get-key", default="registry/plugins")
    parser.add_argument("--get-timeout", type=int, default=20)
    parser.add_argument("--apply", action="store_true")
    return parser.parse_args()


def resolve_connection(args):
    if args.machine:
        sys.path.insert(0, os.getcwd())
        import deploy  # noqa: WPS433

        machine = next((item for item in deploy.MACHINES if item["name"] == args.machine), None)
        if machine is None:
            raise SystemExit("unknown machine: " + args.machine)
        args.host = machine["host"]
        args.user = machine["user"]
        args.password = machine["password"]
        args.port = machine.get("port", 22)
    if not args.host or not args.user or args.password is None:
        raise SystemExit("provide --machine or WASI_DEPLOY_HOST/USER/PASSWORD")


def local_hash(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def main():
    args = parse_args()
    resolve_connection(args)
    artifacts = [
        (args.host_artifact, args.host_sha),
        (args.sidecar_artifact, args.sidecar_sha),
        (args.core_artifact, args.core_sha),
    ]
    for path, expected in artifacts:
        actual = local_hash(path)
        if actual != expected:
            raise SystemExit("local hash mismatch: %s %s" % (path, actual))
    if not args.apply:
        print("DRY_RUN host=%s user=%s base=%s apply=false" % (args.host, args.user, args.base))
        for path, expected in artifacts:
            print("ARTIFACT %s sha256=%s bytes=%d" % (path, expected, os.path.getsize(path)))
        print("No files will be changed; pass --apply to upload, restart, and verify.")
        return 0

    import paramiko

    client = paramiko.SSHClient()
    client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    client.connect(
        args.host,
        port=args.port,
        username=args.user,
        password=args.password,
        timeout=15,
    )
    suffix = uuid.uuid4().hex[:10]
    remote_script = "/tmp/wasi_host_safe_rollout.py"
    job_path = "/tmp/wasi_host_rollout_job_%s.json" % suffix
    host_tmp = "/tmp/wasi-host-rollout-%s" % suffix
    sidecar_tmp = "/tmp/wasi-host-p2pd-rollout-%s" % suffix
    core_tmp = "/tmp/wasi-host-core-rollout-%s.wasm" % suffix
    job = {
        "base": args.base,
        "config": args.config,
        "log": args.log,
        "host_tmp": host_tmp,
        "sidecar_tmp": sidecar_tmp,
        "core_tmp": core_tmp,
        "host_sha": args.host_sha,
        "sidecar_sha": args.sidecar_sha,
        "core_sha": args.core_sha,
        "expected_peer_id": args.expected_peer_id,
        "control_port": args.control_port,
        "startup_timeout": args.startup_timeout,
        "get_key": args.get_key,
        "get_timeout": args.get_timeout,
    }
    try:
        sftp = client.open_sftp()
        for local, remote in (
            (args.host_artifact, host_tmp),
            (args.sidecar_artifact, sidecar_tmp),
            (args.core_artifact, core_tmp),
        ):
            print("UPLOAD " + local, flush=True)
            sftp.put(local, remote)
        with sftp.file(remote_script, "w") as handle:
            handle.write(REMOTE_SCRIPT)
        with sftp.file(job_path, "w") as handle:
            handle.write(json.dumps(job))
        sftp.close()

        command = "python3 %s %s" % (remote_script, job_path)
        _, stdout, stderr = client.exec_command(command, timeout=args.startup_timeout + 180)
        exit_code = stdout.channel.recv_exit_status()
        print(stdout.read().decode("utf-8", "replace"), end="")
        error_text = stderr.read().decode("utf-8", "replace")
        if error_text:
            print(error_text, file=sys.stderr, end="")
        return exit_code
    finally:
        try:
            client.exec_command("rm -f %s %s" % (remote_script, job_path), timeout=5)
        except Exception:
            pass
        client.close()


if __name__ == "__main__":
    raise SystemExit(main())
