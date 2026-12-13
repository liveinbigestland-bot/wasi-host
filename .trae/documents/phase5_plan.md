# Phase 5 — Core 全 Action Dispatch + Host Func 参数对齐

## Repository Research

### 当前状态（Phase 4 结束）

**Core WASM 已跑通**: 11 个 action dispatch 正常工作（ping, status, content_hash, dht_get/put/node_info, plugin_cancel/pause/resume/unload/list_active）。content_hash('hello') → SHA256 正确。

**已知参数不匹配**（关键 bug）:
| # | 函数 | Core.zig extern fn | host_bridge callback | 状态 |
|---|------|---------------------|----------------------|------|
| 1 | `plugin_spawn` | 6 args (wasm_off, wasm_len, name_off, name_len, cfg_off, cfg_len) | 只读 4 args (name, cfg) | ❌ mismatch |
| 2 | `plugin_spawn` vtable | `fn(name, cfg) i32` | host_bridge 从 Core 读了 wasm_off，但 vtable 签名没有 wasm bytes | ❌ 设计 gap |
| 3 | `fs_*` | Core.zig 有 extern fn 声明，host_bridge 有完整 callback 实现 | core_control dispatch 里**没有 case** | ❌ 未接通 |
| 4 | `content_publish/fetch/cache_check` | 同上 | core_control dispatch 里**没有 case** | ❌ 未接通 |
| 5 | `plugin_state/info` | Core.zig 有 extern fn + dispatch case | main.zig 里 vtable 是硬编码 stub | ⚠️ 假实现 |

**HostBridgeContext PluginVTable.spawn 设计 gap**: vtable 签名是 `fn(name, cfg) i32`，没有 wasm bytes 参数。但 Core.zig 的 plugin_spawn 有 wasm_off/wasm_len（指向 Core 自己的 WASM memory）。要让 plugin_spawn 闭环，需要：
- Core WASM memory 里有插件 wasm bytes（通过 fs_read / content_fetch 加载）
- 或者 plugin_spawn vtable 扩展：native shell 直接从 filesystem / DHT 加载

**决策**: Phase 5 简化 plugin_spawn 签名——从 Core.zig 侧去掉 wasm_off/wasm_len 参数（plugin_spawn 变成 name + cfg），让 Phase 5 聚焦参数对齐和 dispatch 接通。完整 wasm bytes 加载留给 Phase 6。

### Import Section 现状（Phase 4 dump）

只有 14 个函数出现在 Core WASM import table（被 Core 实际 call 的 extern fn）：
- 环境: env_now_ms, env_log, dht_sidecar_ready, content_hash
- DHT: dht_get, dht_put, dht_node_info
- Plugin: plugin_list_active, plugin_cancel, plugin_pause, plugin_resume, plugin_unload
- WASI: fd_write, proc_exit

fs_*/content_publish/fetch/cache_check/plugin_spawn/plugin_state/plugin_info **不在 import table** — Core.zig 声明了 extern fn 但没 call。Phase 5 一旦在 core_control 里加 case 并让 Core 真正调这些函数，**import table 会自动扩展**，需要同时在 host_bridge registerCoreHostFuncs 里确保这些函数已注册（它们**已经注册了**——registerCoreHostFuncs 一次性注册所有 17+ 个 host func，linker define 多余函数不会报错）。

### PluginManager 真实接口

main.zig 已经有 g_plugin_manager 变量和真实的 PM 方法调用（cancel/pause/resume/unload）。state/info/list_active 当前是硬编码 stub，可以直接替换成真实 PM snapshot。

## Files and Modules

| 文件 | 变更 |
|------|------|
| `src/core/core.zig` | ① plugin_spawn extern fn 简化为 4 args (name, cfg) ② 加 fs_read/write/exists/list_dir dispatch ③ 加 content_publish/fetch/cache_check dispatch ④ 加 plugin_state/info dispatch |
| `src/wasmtime/host_bridge.zig` | ① corePluginSpawn args 从 4 改成 4（已对齐，但参数映射确认） ② fsPathSafe 路径检查白名单 |
| `src/wasmtime/host_context.zig` | 可能不需要改（PluginVTable.spawn 签名不变） |
| `main.zig` | ① plugin.spawn stub 填真实 PM 调用（先返回 stub，wasm bytes 留 Phase 6） ② plugin.state/info/list_active 替换成真实 PM snapshot ③ 加 dht_node_info / fs_* / content_* e2e 验证 |

## Implementation Steps

### Step 1: 修正 Core.zig plugin_spawn 签名（6 args → 4 args）
```
extern fn plugin_spawn(name_off: i32, name_len: i32, cfg_off: i32, cfg_len: i32) i32;
```
去掉 wasm_off / wasm_len（Phase 6 完整热加载时再加）。

### Step 2: host_bridge corePluginSpawn 参数映射对齐
当前 host_bridge 只读 4 args（对应 name+cfg），和 Step 1 后 Core.zig 的 4 args 一致。**但需要确认 register 时的函数签名**：Core.zig 改完后 import table 会显示 plugin_spawn 的 type_idx 变化（5 args → 4 args），register1R 的 param_kinds 也要从 6 个 i32 改成 4 个 i32。

### Step 3: Core.zig core_control 加 fs_* dispatch
```
action "fs_read": params = "path|buf_cap", 调 env::fs_read, 返回读取字节数
action "fs_write": params = "path|data",    调 env::fs_write, 返回写入字节数
action "fs_exists": params = path,          调 env::fs_exists, 返回 1/0
action "fs_list_dir": params = path,        调 env::fs_list_dir, 返回 JSON 数组
```
fs 路径检查已在 host_bridge 的 fsPathSafe 里实现（白名单 wasm-cache/ + p2p_data/，禁 `..`）。

### Step 4: Core.zig core_control 加 content_* dispatch
```
action "content_publish": params = "key|value", 调 env::content_publish
action "content_fetch":   params = key,         调 env::content_fetch → resp_buf
action "content_cache_check": params = hex,      调 env::content_cache_check → 1/0
```

### Step 5: Core.zig core_control 加 plugin_state/info dispatch
```
action "plugin_state": params = handle, 调 env::plugin_state → JSON
action "plugin_info":  params = handle, 调 env::plugin_info → JSON
```
已声明 extern fn plugin_state(handle, state_out) 和 plugin_info(handle, buf_off, buf_cap)。

### Step 6: host_bridge register 签名对齐
重新 dump import section，确认所有新加入 import 的函数的 type_idx 和 register1R/register0R 的 param_kinds/result_kind 匹配。关键：**编译 Core.zig 后 import table 会变**——需要重跑 Node.js WASM dump 脚本验证。

### Step 7: main.zig vtable 填充真实化
- plugin.spawn: 暂时返回 -1（wasm bytes 加载留 Phase 6），但签名对齐
- plugin.state: pm.snapshot(g_alloc, handle) 真实 JSON
- plugin.info: pm.snapshot 详情字段
- plugin.list_active: pm.listHandles() 真实 JSON 数组
- content.publish/fetch/cache_check: 已在 Phase 4 填充（Discovery.dhtPut/DhtGet + 文件读）

### Step 8: main.zig e2e 验证
在 --help 验证段加 4 个新 action 测试：
- fs_exists("wasm-cache") → 1
- content_cache_check(<some hex>) → 0（空缓存）
- dht_node_info → JSON（如果 Discovery ready）
- plugin_list_active → "[]"

### Step 9: 构建 + 测试
- `zig build` 编译通过
- `zig build test` 105/107（基线一致）
- `wasi-host.exe --help` 所有 action 通过

## Dependencies and Considerations

1. **Core WASM import table 自动扩展**: Zig wasm32 按需生成 import——Step 3/4/5 加完 dispatch case 后，fs_*/content_*/plugin_spawn/state/info 会出现在 import table，需要重跑 WASM dump 验证 type_idx 对齐
2. **register 签名必须和 Core.zig extern fn 完全一致**: register1R(..., param_kinds, result_kind) 的 param 数量和类型必须和 Core.zig extern fn 编译后的 type_idx 完全匹配，否则 wasmtime 报 `incompatible import type`
3. **fs 路径白名单**: host_bridge.fsPathSafe 只允许 wasm-cache/ 和 p2p_data/ 前缀 + 禁 `..`。需要 Core.zig dispatch 里给合理示例路径
4. **PluginVTable.spawn 签名 gap**: 当前签名 `fn(name, cfg) i32` 无 wasm bytes。Phase 6 实现完整插件加载时需要改签名或加 content.fetch 组合路径

## Validation

1. **zig build** → 零错误
2. **zig build test** → 105/107（2 failed 为预先存在 sidecar 端口问题）
3. **wasi-host.exe --help** → 新增 action 测试全通过
4. **WASM import dump** → 所有新 import 的 type_idx 和 register 完全匹配
5. **手动 verify**: 用 Node.js 脚本 dump core.wasm binary 确认 import section

## Risks

| Risk | Handling |
|------|----------|
| 改 Core.zig extern fn 后 import table 变化导致 register 不匹配 | 每改一次 Core.zig，重跑 WASM dump 验证 type_idx，然后对齐 host_bridge register |
| fs_* 调真实文件系统时 bridge_ctx.mem_base 可能未初始化 | coreFsRead 等 callback 里已有 `bridge = getBridgeCtx(caller) orelse return null`，mem_base 在 CoreInstance.init 时写入 |
| plugin_spawn 简化签名破坏 Phase 6 设计 | Phase 5 只接 dispatch，不实现 spawn 逻辑。Phase 6 扩展签名时只需改 Core.zig extern fn + host_bridge callback + PluginVTable 签名 |
| Core WASM 变大导致编译变慢或内存超限 | Phase 4 已经 947KB，加几个 dispatch case 增加可忽略。wasm32 default memory 限制 4GB，当前 17MB 远低于 |

## Scope Boundary

**Phase 5 做**:
- ✅ 所有 core_control action dispatch 接通（fs_*/content_*/plugin_state/info/plugin_spawn）
- ✅ 所有 host_bridge args 数量和 Core.zig extern fn 对齐
- ✅ main.zig vtable 真实化（plugin.state/info/list_active 替换 PM snapshot）
- ✅ e2e 验证全 action

**Phase 5 不做**（留 Phase 6）:
- ❌ 完整 plugin_spawn（wasm bytes 加载 → PM.spawn → 插件运行）
- ❌ plugin_manager 看门狗实现
- ❌ DHT 真实路由验证
- ❌ 持久化热更新完整链路
