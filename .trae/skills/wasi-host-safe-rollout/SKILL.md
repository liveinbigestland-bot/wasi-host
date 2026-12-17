---
name: wasi-host-safe-rollout
description: Deploy wasi-host, run one-click DHT network health checks, and roll back safely. Use for staged Linux rollout, real Get verification, or full-ring connectivity tests. Do not use for unrelated SSH tasks.
---

# WASI Host Safe Rollout

Deploy one node at a time with verified artifacts, a timestamped backup, detached startup, UDP health checks, and automatic rollback. Treat this as a production operation: obtain user approval before restarting remote nodes unless the current request already authorizes it.

## Prerequisites

- Work from `D:\claudework\wasi-host` when using the existing `deploy.py` machine inventory.
- Use Python 3 and `paramiko`. Read connection settings from `WASI_DEPLOY_HOST`, `WASI_DEPLOY_USER`, `WASI_DEPLOY_PASSWORD`, and optionally `WASI_DEPLOY_PORT`. Never persist passwords, tokens, or private keys in this skill or its scripts.
- Do not run `deploy.py cleanup` or `deploy.py deploy` blindly. Those older paths can stop the whole ring and replace configuration files.
- Keep unrelated working-tree changes out of the operation. Do not commit, push, or pull unless explicitly requested.
- Stop the local `wasi-host.exe` before native Windows builds. Do not stop the local seed for Linux-only cross builds.

## Build the correct ABI

Inspect the remote with `uname -m`, `ldd --version`, and `file` on the current host. The node59/node60 systems observed on 2026-12-17 run glibc 2.31 and the loader `/lib/ld-linux-armhf.so.3`; use `gnueabihf`, not musl, unless the actual remote binary and loader say otherwise.

PowerShell quoting is required for a target query containing a glibc version:

```powershell
zig build '-Dtarget=arm-linux-gnueabihf.2.31' -Dcpu=cortex_a5 -Doptimize=ReleaseSafe -p /d/tmp/zig-out-arm-release
zig build '-Dtarget=x86_64-linux-gnu.2.31' -Doptimize=ReleaseSafe -p /d/tmp/zig-out-x64-release
```

`cortex_a5` is required for node59/node60; `cortex_a7` can produce illegal instructions. A failed ARM musl host build caused by a missing `armv7-linux-musleabihf/libwasmtime.a` means the ABI/package mismatch must be resolved, not bypassed by mixing libraries.

Publish all three artifacts as one compatibility set:

- `bin/wasi-host`
- `bin/wasi-host-p2pd`
- `plugins/core.wasm`

`main.zig` loads Core from `zig-out/plugins/core.wasm` at runtime. Replacing only the two binaries leaves stale Core behavior.

## Remote paths

| Node | Base directory | Config | Log |
|---|---|---|---|
| node59 | `/root` | `config-lan-node59.json` | `/root/test-remote-node59.log` |
| node60 | `/root` | `config-lan-node60.json` | `/root/test-remote-node60.log` |
| 外2 | `/home/ubuntu` | `config-ext-node2.json` | `/home/ubuntu/test-ext-node2.log` |

Confirm these paths and the process command line before changing anything. Preserve the existing config and PeerId key files.

## Staged rollout

1. Build and test locally. Record SHA256 and byte size of all three artifacts.
2. Check disk space, current process IDs, current hashes, and recent fatal logs.
3. Upload to `/tmp`; never install directly from an unverified SFTP destination.
4. Verify uploaded hashes. Abort before stopping the service if any mismatch.
5. Back up host, sidecar, and Core beside their originals with `.bak-getdeep-YYYYmmdd-HHMMSS`.
6. Stop `wasi-host` and `wasi-host-p2pd` by exact process name, wait for exit, then force-kill only if necessary.
7. Atomically replace all three files and verify installed hashes.
8. Start with `subprocess.Popen(..., start_new_session=True, stdin=DEVNULL, stdout=log, stderr=STDOUT)` from a remote Python script. Do not use a long SSH shell command ending in `&`; its inherited channel handles can make Paramiko hang and trigger a false rollback.
9. Poll `node_status` on `127.0.0.1:20810` until `ok=true` and `sidecar_ready=true`. Require the original PeerId.
10. Run a timed `dht_get` and inspect the result. Proceed to the next node only after the current one is healthy.
11. On failure, capture recent logs, stop the new processes, restore all three backups, start the previous version, and verify its status. Do not continue to another node.

Use `scripts/remote_rollout.py` for the remote stop/install/start/health/rollback sequence. Run it once per node with explicit artifact paths and expected hashes. The helper defaults to a dry run; `--apply` authorizes replacement and restart.

## One-click network health check

Run from `D:\claudework\wasi-host` so the script can reuse `deploy.py` without copying credentials:

```powershell
python D:\claudework\.trae\skills\wasi-host-safe-rollout\scripts\network_health.py
```

The default check is read-only and covers node59, node60, 外2, and the local seed: TCP 20808, UDP `node_status`, routing count, three concurrent missing-key Gets, and a status request 150 ms later. It also reports new fatal log lines and new inconclusive Get warnings. Use `--json` for machine-readable output, `--nodes "node59,node60"` to limit scope, or `--no-seed` to exclude the local process. Fewer than two routing peers is a warning by default; adjust this with `--min-routing-peers`.

For real bidirectional content verification, add `--write-test`. This writes two fresh `netcheck-health-write-*` records through node60 and 外2 when available, then reads each record from every selected node and requires the exact value. These records cannot currently be deleted through a control command; warn the user before running this mode and retain the keys in the report.

Exit codes: `0` pass, `2` degraded such as `RemoteUnavailable`, slow Gets, or low routing count, and `1` hard failure such as unreachable TCP, sidecar not ready, RPC/transport failure, value mismatch, or new fatal logs. Do not interpret exit 2 as a conclusive missing record. The seed is reached through a local UDP control socket and `--seed-host` only for its external TCP probe.

## Real Get verification

Use bound UDP sockets and a timeout longer than the configured sidecar deadline. Windows may report `WSAECONNRESET 10054` after a local listener exits; retry only during startup and distinguish that from an RPC timeout.

Record latency and exact JSON for:

- `node_status`
- `dht_get` for a nonexistent key
- A temporary key written through one node and read from the others
- Three concurrent `dht_get` calls followed 150 ms later by `node_status`

Interpret results precisely:

- `found:true` with the expected value proves cross-node retrieval.
- Fast `found:true` while other peers remain pending exercises the short version-aggregation window.
- `found:false` is conclusive only after all queried peers explicitly return NotFound.
- `RemoteUnavailable` or `Timeout` with `pending>0` is an inconclusive result, not a missing record.
- A pending peer can still consume the full configured deadline. Do not claim that all long-tail waits were removed.
- A responsive `node_status` proves control-plane isolation, not that DHT storage or routing is healthy.

Inspect sidecar logs for `sent`, `completed`, `not_found`, `failed`, `pending`, and `deadline_hit`. Avoid deleting temporary verification keys unless a supported delete operation exists.

## Completion report

Report per-node artifact hashes, backup tags, PeerId preservation, Get latency/result, concurrent-status latency, and any remaining pending-peer deadline. State clearly that unit/fault-injection tests and real-network verification are different. Mention whether code was committed or pushed; neither is implied by deployment.
