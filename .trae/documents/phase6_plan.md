# Phase 6 — plugin_spawn 完整闭环 + DHT 真实路由验证

## Repository Research

### PluginManager 接口（已就绪）

`Manager.startFromBytes(name, bytes, cfg)!u64` — 已存在，**零改造**。需要：
1. `setLauncher(fn, ctx)` 注册 launcher 回调（当前已注册）
2. `ConfigSnapshot`（结构体，含 mem_kb/timeout_ms/network/write/allow_host_info）

### PluginVTable.spawn 签名 gap（核心问题）

当前 vtable `spawn: fn(name: []const u8, cfg: []const u8) i32` — **没有 wasm bytes 参数**。但要完整闭环，需要 wasm bytes 来源：
- **路径 A**（简化）：vtable 新增 `fetch_and_spawn(fn(name, cfg) i32)` — spawn 内部自己调 content.fetch 拿 bytes（Core 已经有 content_fetch action）
- **路径 B**（完整）：vtable 扩展签名 `fn(name, cfg, bytes) i32` — 但 Core.zig plugin_spawn extern fn 也需要加 bytes 参数

**决策：Phase 6 走路径 A**（fetch_and_spawn 模式）。Phase 5 已经把 Core.zig plugin_spawn 简化为 name + cfg，Phase 6 保持不变。spawn 实现里用固定 key 策略：`key = "wasm/v1/" + sha256hex(name)`，先查 content_cache_check（本地缓存），再 content_fetch（DHT）。

### content.publish 真实链路

main.zig 里 `.publish = disc.dhtPut(...)` — **已接通**，但需要 key/value 格式约定。当前 Core.zig content_publish dispatch 传的是 `key|value` 分开的字符串。

### Discovery 接口（已就绪）

- `dhtPut(alloc, key, value, owner, perm)!bool` — ready 前会阻塞等
- `dhtGet(alloc, key)!?DhtEntry` — 同上，返回 DhtEntry{found, value}

### sidecar ready 检测

`SidecarDiscovery.init()` 同步阻塞到 ready。事件循环里轮询 `g_disc != null`，首次 false→true 触发 `core.onEvent(1, "sidecar_ready")`。

### PluginManager 看门狗

已有独立线程（20ms 扫 records，超时代 control.timeoutCancel）。`ConfigSnapshot.timeout_ms` 默认 5000ms。

## Scope Decision

**Phase 6 聚焦两条验证链**：

### Chain 1: plugin_spawn stub → content.publish + content.fetch + PM.startFromBytes
1. 先 `zig build` 编译一个小测试 wasm（直接用 zig cc 生成一个空的 wasi plugin 字节码，或者用现成 plugins/ 目录下的）
2. 算 sha256hex → `key = "wasm/v1/<hex>"`
3. `content_publish(key, wasm_bytes)` → 存到 DHT（需要 sidecar ready）
4. `content_cache_check(key)` → 1/0
5. `content_fetch(key)` → 拿到 wasm bytes
6. **plugin.spawn stub 实现** — 从固定路径 `plug/<name>.wasm` 或 DHT key 读 bytes，调 `PM.startFromBytes(name, bytes, default_cfg)`

### Chain 2: DHT 真实路由（sidecar ready 后）
- `dht_put("test/phase6", "hello phase6")` → 存到 sidecar 的 libp2p Kademlia
- `dht_get("test/phase6")` → 取回 "hello phase6"
- `dht_node_info` → 节点 ID / predecessor / successor / finger table

**依赖 sidecar 运行**：这些测试需要真实 sidecar 进程。如果 sidecar 没启动，`Discovery.dhtGet` 会在 ready 前阻塞超时。Phase 6 先做 **main.zig --help 内无 sidecar 的 dry-run 验证** + **有 sidecar 的真实验证**。

## Files and Modules

| 文件 | 变更 |
|------|------|
| `src/wasmtime/host_context.zig` | 可能不需要改（PluginVTable.spawn 签名不变） |
| `src/wasmtime/host_bridge.zig` | `corePluginSpawn` callback 改成真实调用 spawn vtable（当前已实现但 vtable 是 stub） |
| `main.zig` | ① plugin.spawn vtable 填充真实实现（PM.startFromBytes + 本地文件 fallback）② 加 DHT 真实路由 e2e 验证 ③ 加 content_publish → content_fetch → plugin_spawn 闭环验证 |
| `src/core/core.zig` | Core.zig plugin_spawn dispatch 当前传 name + cfg 给 host_bridge，不改 |
| 可能新增 `plugins/phase6-test.wasm` | 最小 wasi plugin（zig build-exe -target wasm32-wasi），用于 Phase 6 测试 |

## Implementation Steps

### Step 1: plugin.spawn vtable 真实实现（main.zig）
```
spawn: fn(name, cfg) i32 {
    // 1. 先查本地文件 plug/<name>.wasm
    // 2. 文件不存在 → 返回 -1（Phase 6 先不做 DHT fetch，留 Phase 7）
    // 3. 读 bytes → PM.startFromBytes(name, bytes, default_cfg)
    // 4. 返回 handle（>0）
}
```

ConfigSnapshot 从 cfg JSON 字符串解析（mem_kb/timeout_ms 可选，其余默认）。

### Step 2: 最小 WASI 测试插件 + 构建
写一个 `plugins/phase6_test.zig`（wasm32-wasi 编译目标），只用 pub fn main() void {} 占位。通过 build.zig 加入编译。

### Step 3: main.zig e2e 验证（无 sidecar）
在 --help 验证段加：
- 确保 `plug/phase6_test.wasm` 存在（Step 2 编译生成）
- `plugin_spawn("phase6_test","")` → 返回 handle（PM 空 launcher 时返回 -1 属正常，但 spawn 流程走通）
- `dht_node_info`（无 sidecar → 返回 -1 或 timeout，确认不 crash）

### Step 4: DHT 真实路由验证（有 sidecar）
需要 `deploy.py deploy` 启动 sidecar。Phase 6 文档里给出手动验证步骤，不阻塞 main.zig --help 流程。

### Step 5: 构建 + 测试
- `zig build` 编译通过
- `zig build test` 105/107
- `wasi-host.exe --help` 新增 action 全部通过（无 sidecar 情况下 dht_* 返回 -1 属预期）

## Dependencies and Considerations

1. **PM launcher 注册**：`setLauncher` 必须在 spawn 调用前完成。main.zig 启动流程要确认 launcher 已设置（否则 `startFromBytes` 返回 `error.NoLauncher`）
2. **sidecar 运行状态**：main.zig --help 内的验证不能假设 sidecar 正在跑。dht_* 操作需要 graceful fallback（返回 -1 而不是超时阻塞）
3. **Phase 6 scope boundary**：Phase 6 做 spawn 流程走通 + 真实 vtable 实现，不做 DHT 真实 publish/fetch 闭环（需要 sidecar，留 Phase 7 或部署验证）
4. **ConfigSnapshot JSON 解析**：spawn 的 cfg 参数是 JSON 字符串（如 `{"timeout_ms":10000}`），需要用 std.json.parseFromSlice 解析

## Validation

1. **zig build** → 零错误
2. **zig build test** → 105/107（基线一致）
3. **wasi-host.exe --help** → plugin_spawn 流程不 crash，其他 action 继续正常
4. **手动 sidecar 验证**（deploy.py）→ DHT put/get 返回正确值

## Risks

| Risk | Handling |
|------|----------|
| PM launcher 未注册导致 spawn 返回 NoLauncher | main.zig 启动时 log 确认 launcher 设置；spawn 里 catch error.NoLauncher 返回 -1 |
| sidecar 未启动时 dhtGet 阻塞超时 | main.zig --help 验证段把 dht_* 放在单独 try/catch + 超时缩短（1s）或 skip |
| Phase 6 test plugin 编译失败 | 最简单的 wasm32-wasi 空壳 + 零 imports，几乎不可能失败。Phase 7 再用复杂插件 |

## Scope Boundary

**Phase 6 做**:
- ✅ plugin.spawn vtable 真实实现（PM.startFromBytes + 本地文件 fallback）
- ✅ 最小 WASI 测试插件编译
- ✅ spawn 流程不 crash（无 sidecar 情况下）
- ✅ main.zig 启动时 setLauncher 确认
- ✅ ConfigSnapshot JSON 解析

**Phase 6 不做**（留 Phase 7 + 需要部署）:
- ❌ DHT 真实 publish → fetch → spawn 闭环（需要 sidecar + 网络）
- ❌ Core WASM 内完整插件热加载（content.fetch wasm bytes 传 Core → Core 自己 spawn）
- ❌ PluginManager 看门狗集成到 Core.tick（已有独立线程，暂不需要 Core 介入）
- ❌ sidecar ready 触发自动 spawn 逻辑
