# Phase 7 — DHT NodeInfo 真实化 + PM Info 详情补全 + 完整 DHT 闭环

## Repository Research

### Phase 6 结束时的真实缺口（审计发现）

| # | 组件 | 当前状态 | Phase 7 目标 |
|---|------|----------|-------------|
| 1 | **`.info` vtable** | 纯 stub，硬编码 `{"state":"stub"}` | 补 PM.snapshot 详情字段（duration_ms, exit_code 等） |
| 2 | **`.node_info` vtable** | 占位实现，硬编码 `"local"/ring_size=1` | 真实调 `Discovery.state()` 拿到 NodeState（peer_id, routing_peers, store_count, connected_peers 等） |
| 3 | **DHT 完整闭环** | content.publish/fetch 的 vtable 已接通真实 dhtPut/dhtGet，但 core_control 里 publish/fetch 无 main.zig e2e 验证 | 加 dry-run + 手动 sidecar 验证链 |

### Discovery.state() — 已存在的完整接口

`Discovery.state(allocator)!NodeState` 返回：
- `peer_id` (Ed25519 base58)
- `management_id` (UUID)  
- `public_key_hex`
- `listen_addrs` / `external_addrs`
- `connected_peers` / `routing_peers` (u32 计数)
- `store_count` (DHT 存储条目数)
- `epoch`, `relay_enabled`, `autonat_status`

**有 sidecar 时**：真实 RPC 调用 sidecar 返回完整节点状态
**无 sidecar 时**：Discovery.init() 会阻塞等 ready，如果没 ready → `error.Timeout`

### PM.snapshot(handle) — 已有但 info callback 未用

`PM.snapshot(allocator, handle)!?Info` 返回 `Info` 结构体（manager.zig L5-26）：
- `handle: u64`, `name: []u8`, `wasm_path: []u8`
- `state: State` (running/paused/completed/failed/cancelled/timeout)
- `started_ns`, `duration_ms`, `exit_code: ?u32`
- `cfg: ConfigSnapshot`
- `owner_tid: std.Thread.Id`

### NodeState JSON 序列化

NodeState 字段都是基本类型 + [][]u8 字符串数组。直接用 `std.fmt.bufPrint` 拼 JSON：
```json
{"peer_id":"...","management_id":"...","ring_size":3,"store_count":42,"connected_peers":5,"routing_peers":3,"relay_enabled":true}
```

## Files and Modules

| 文件 | 变更 |
|------|------|
| `main.zig` | ① `.info` vtable 真实 PM.snapshot JSON ② `.node_info` vtable 真实 Discovery.state() JSON ③ --help e2e 加 dht_put/get dry-run |
| 可能新增 `dht-node.json` 输出 | sidecar ready 时把真实 NodeState 写入文件供手动检查 |

## Implementation Steps

### Step 1: `.info` vtable 真实 PM.snapshot
替换 stub → `pm.snapshot(handle)` → 拼 JSON：
```json
{"handle":42,"name":"phase6_test","state":"completed","duration_ms":1234,"exit_code":0}
```

### Step 2: `.node_info` vtable 真实 Discovery.state
```zig
fn node_info(a_: Allocator, resp_buf: []u8) i32 {
    const disc = g_disc orelse return writeJson(resp_buf, "{\"node_id\":null,\"sidecar\":false}");
    const state = disc.state(a_) catch return writeJson(resp_buf, "{\"error\":\"sidecar timeout\"}");
    defer a_.free(state.management_id); // 以及其他 allocated strings
    // 拼完整 JSON
}
```
**关键**：state() 在 sidecar 未 ready 时会阻塞超时（默认 timeout_ms）。需要缩短超时或用 try/catch graceful fallback。

### Step 3: main.zig --help e2e 扩展
- `dht_node_info` → 无 sidecar → graceful fallback；有 sidecar → 真实 NodeState JSON
- `content_publish("test/phase7", "hello")` → 成功返回 ok/失败返回 -1
- `content_fetch("test/phase7")` → 有值返回 / 无值返回 -1

所有 dht_* 操作无 sidecar 时不能 crash（graceful catch return -1）。

### Step 4: 构建 + 测试
zig build → 零错误
zig build test → 105/107

## Dependencies and Considerations

1. **state() 阻塞超时**: Discovery.state() 底层是 sidecar RPC call，有 request_timeout_ms（默认可能 15s）。如果 main.zig --help 时 sidecar 没启动，会等很久。需要：
   - `.node_info` 里先快速检查 `g_disc != null`（Discovery 对象存在）
   - 再调 `disc.state()`，但用 try/catch 包裹超时 → graceful fallback
2. **NodeState 字符串内存管理**: state() 返回的字符串都由传入 allocator 分配。用完需要逐个 free（defer 数组）
3. **PM.Info 同理**: snapshot() 返回的 Info 结构体需要 Manager.freeInfo(g_alloc, rec) 释放

## Validation

1. **zig build** → 零错误
2. **zig build test** → 105/107（基线一致）
3. **wasi-host.exe --help** → 所有 action 正常，无 sidecar 时 dht_* graceful fallback 返回 -1
4. **有 sidecar 手动验证**（deploy.py）→ dht_node_info 返回真实 peer_id / store_count / routing_peers

## Risks

| Risk | Handling |
|------|----------|
| state() 阻塞太长导致 main.zig --help 卡住 | `.node_info` 里设短超时或直接 `catch return -1` |
| NodeState 字符串泄漏 | defer 数组 + 逐个 free（sidecar_discovery.zig 里有 freeStrings 模式参考） |
| PM.snapshot 在无 PM 时 | `g_plugin_manager orelse return -1` |

## Scope Boundary

**Phase 7 做**:
- ✅ `.info` vtable 真实 PM.snapshot 详情字段
- ✅ `.node_info` vtable 真实 Discovery.state() + graceful fallback
- ✅ DHT dry-run（无 sidecar graceful） + 手动 sidecar 验证链

**Phase 7 不做**:
- ❌ Core WASM 内完整热加载（需要 Core 自己 load wasm → PM.spawn）
- ❌ sidecar ready 自动 publish
- ❌ PM 看门狗反馈到 Core.tick

这三个是 Phase 8+ 的方向。Phase 7 聚焦 **让所有 vtable 都是真实现 + graceful fallback**。
