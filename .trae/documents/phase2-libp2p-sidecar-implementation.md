# Phase 2：Rust libp2p sidecar 整网替换实施方案

## Context

Phase 1（commit `13bfeb2`）已通过 `Discovery` vtable 将 WASM 插件、内容寻址和状态上报与 Chord 数据面分离。Phase 2 的目标不是再包一层 Chord，而是让 Rust libp2p sidecar 独立承担节点身份、发现、路由、DHT、公网中继和 NAT 穿透，并从最终交付中删除 Chord 数据面。

本方案基于已确认的三项决策：

1. **独立新网络**：不与现有 Chord 节点互通，不实现协议桥、双写或混合环。
2. **直接移除 Chord**：最终版本没有双后端配置或 Chord 回退路径。
3. **首版覆盖公网 + Relay/NAT**：必须在外2、ext、LAN/ARM 节点组成的真实拓扑中验证，而非仅完成本机 demo。

## 一、兼容边界与非目标

### 必须保留

- WASM ABI：`dht_get(key_ptr, key_len)`、`dht_put(key_ptr, key_len, value_ptr, value_len, permission)` 的签名和返回约定不变。
- `DhtEntry` JSON 字段：`found/key/value/owner/permission/version` 不变。
- 插件内容身份：`SHA256(bytes)`、`wasm/v1/<hex>`、Base64 值、`sha256/<hex>` owner 不变。
- 本地缓存格式 `wasm-cache/<hex>.wasm`、缓存优先、下载后二次哈希校验不变。
- 热更新顺序：取消旧实例 → 等待退出 → 缓存/DHT 获取 → 校验 → 原配置重载。
- 控制动作（plugin load/update/cancel 等）和 `control_token` 鉴权语义不变。
- 现有权限语义：读取时仅 `public_read/group` 可见，`private` 不返回；put 前仍进行 permission 归一化。

### 明确 breaking changes

- Chord 的 `successor/predecessor/finger` 不再是节点状态；libp2p 使用 PeerId、Kademlia routing peers 和 multiaddr。
- 原 Chord DHT 数据不自动导入。WASM 内容从本地缓存重新发布；旧可变 KV 不做导出迁移。
- `node_status` 与 WASM `node_info` 的环字段由 libp2p 状态替代；仓库内 daemon、controller、reporter、deploy.py 同步修改。
- 旧 `relay-server` 由 sidecar 的 Circuit Relay v2 server 角色替代。

### 非目标

- 不实现 Chord ↔ libp2p 协议转换或滚动混跑。
- 不在本期重新设计 group 成员体系、CAS 或新的公网权限模型；保持现有记录语义，内容完整性继续由 SHA256 保证。
- 不把 DCUtR 成功当作业务可用的前提；relay 数据路径必须独立可用。

## 二、目标架构

```text
main.zig / content.zig / p2p_bindings.zig
                  │
             Discovery vtable
                  │
        SidecarDiscovery（Zig）
        请求关联、超时、状态缓存、进程监管
                  │  127.0.0.1 单次认证 TCP + 长度帧 JSON
                  ▼
          wasi-host-p2pd（Rust）
        identity / Kademlia / DHT RPC / store
        AutoNAT / Circuit Relay v2 / DCUtR
                  │
             TCP + QUIC 网络

独立本地控制面：wasi-host 自己监听 127.0.0.1:<control_port> UDP，
继续处理原有 {"control": ...} 消息；不再经过 P2P socket 或 sidecar。
```

sidecar 由 wasi-host 独占创建和回收；wasi-hostd 只监管 wasi-host，不分别监管两个进程，避免出现版本或生命周期错位。

## 三、收敛 Discovery 契约

修改 `src/p2p/discovery.zig`，最终只保留四个数据面/快照方法：

| 方法 | 新契约 |
|---|---|
| `dhtGet` | `dhtGet(alloc, key) !?DhtEntry`；后端自行从原始 key 构造 Kademlia key |
| `dhtPut` | `dhtPut(key, value, owner, permission) !bool`；保留现有 owner/version 语义 |
| `state` | `state(alloc) !NodeState`；返回调用方 allocator 拥有的快照，并提供统一 `deinit` |
| `deinit` | 停止接收新请求、失败 pending、关闭 sidecar 并释放资源 |

删除以下 Chord 泄漏：

- `NodeId` 作为路由参数、`NodeAddr{host,port}`、`locateKey`。
- `tick`：Rust Tokio 独立驱动 Swarm，Zig 不再周期驱动网络。
- `startTcpListener`：listen multiaddr 由 sidecar 配置和持有。
- `setControlHandler/setControlToken`：控制面移回 wasi-host。

`content.zig` 删除 `keyToId` 和 Chord ring import；`p2p_bindings.zig` 删除 SHA-1 路由计算。节点仍保留由原 Ed25519 公钥派生的稳定 160-bit 管理指纹供 controller/reporter 使用，但它不再参与 DHT 路由。

`NodeState` 改为：管理指纹、PeerId、公钥、listen/external multiaddrs、connected/routing peer 数、本地记录数、AutoNAT 状态、relay PeerId/reservation 状态、sidecar epoch。`node_info` 保留稳定 `id` 与 `store_count`，新增上述字段，移除无意义的 successor/predecessor。

错误语义必须区分：`NotFound` 只表示有效查询未找到；sidecar 离线、握手失败、协议错误和超时返回明确错误，不能伪装成空记录。

## 四、sidecar 进程与 IPC 协议

### 启动与握手

1. Zig 在 `127.0.0.1:0` 创建一次性 TCP listener，并生成每次启动不同的 256-bit IPC token。
2. 通过子进程环境传入 IPC 地址、token 和配置路径；token 不写命令行或日志，也不复用 `control_token`。
3. sidecar 默认位于 wasi-host 同目录，可由配置覆盖；连接后发送包含 IPC 协议版本、sidecar 版本和网络协议版本的 `hello`。
4. Zig 校验 token/版本并等待 `ready`（包含 PeerId 和实际监听地址）。握手超时或版本不匹配则启动失败，不运行半个可用节点。

### 帧与并发

- 单个全双工 TCP 连接；每帧为 **4 字节大端长度 + UTF-8 JSON**，首版上限 1 MiB。
- 请求：`{v, epoch, id, method, params, deadline_ms}`；响应携带相同 `epoch/id` 和 `result` 或结构化 error。
- 支持 `get/put/state/ping/shutdown`；日志和异步状态通知不占用响应 ID。
- Zig 单 reader 线程解帧并投递 pending 表，writer mutex 防止帧交叉；worker 用条件变量等待，支持并发 GET/PUT、乱序响应、超时和迟到响应丢弃。
- cancel 为 best-effort，不承诺回滚已被远端接受的 PUT。
- sidecar stderr 必须由独立线程持续消费，防止管道写满。

### 故障与关闭

- EOF、协议错误、心跳失败或子进程退出时，当前 epoch 的所有 pending 以 `SidecarUnavailable` 失败。
- 后台按 250 ms 至 5 s 指数退避重启并递增 epoch；限制重启风暴。缓存读取在 sidecar 重启期间仍可用。
- Windows 使用 Job Object `KILL_ON_JOB_CLOSE`，Linux 设置 `PR_SET_PDEATHSIG`；IPC EOF 作为共同退出兜底。
- 关闭顺序：拒绝新控制请求 → 停插件/控制 worker → 失败 pending → sidecar flush/shutdown → 限时等待后强制终止 → join reader/monitor → 释放 Discovery。

## 五、Rust libp2p 网络与记录语义

### Behaviour 与传输

新增独立 Cargo crate `sidecar/`，二进制名 `wasi-host-p2pd`，提交 `Cargo.lock` 和固定 Rust toolchain。Behaviour 组合：

- `identify`、`ping`：身份、地址和能力交换。
- `kad`：自定义协议名 `/wasi-host/kad/1.0.0`，负责 PeerId 路由和 closest-peers 查询。
- `request-response`：自定义 `/wasi-host/dht/1.0.0`，承载带元数据的 GET/PUT/复制请求。
- `autonat`：公网节点提供 server，所有节点运行 client。
- Circuit Relay v2 client/server；外2启用 server。
- `dcutr`：在 relay 基础上尝试直连升级，失败只记录并继续使用 relay。
- TCP + DNS + Noise + Yamux 为必备基线；同时提供 QUIC direct。QUIC 使用自身 TLS/多路复用，不叠加 Noise/Yamux。

只有已确认公可达，或持有有效 relay reservation 且已通告 relay external address 的节点进入可路由存储集合。alwaysdata 禁止 inbound UDP 时必须自动走 TCP/relay，不能导致整个节点失效。

### DHT 记录路径

不直接使用 Kademlia 公共 record API 代替现有记录语义，避免 private/group 记录被无差别读取。统一流程：

1. sidecar 从原始 key 生成 256-bit Kademlia key，经 `get_closest_peers` 找到最近节点，并将本机纳入候选。
2. PUT 写入主副本；异步向最多另外 2 个最近节点复制完整 `{key,value,owner,permission,version,timestamp}`，复制时不重新编号。
3. GET 先查主副本，不可用时依次查副本；冲突时采用最高 `version`。远端响应前执行与当前本地读取相同的权限检查。
4. 内容发布仍在 Zig 侧计算并校验 SHA256；sidecar 可提前拒绝 key/hash 不匹配的内容，Zig 下载后必须再次校验。
5. sidecar 持久化记录到 `data_dir`，采用临时文件 + flush + 原子替换；重启后恢复，并周期检查当前 closest peers、重复制/重发布，避免成员变化后记录只留在离线发布者。

小网络允许副本数等于实际可用节点数；不引入比现有 Chord 更强的写入 quorum。发布者离线测试必须先等待复制完成，再停止发布者验证 fetch。

外2配置为固定 PeerId 的 bootstrap、Kademlia/AutoNAT server 和 Relay v2 server，显式配置 external multiaddrs，并限制 reservation 数、单节点连接数、电路时长与字节配额。bootstrap/relay 一律使用带 `/p2p/<PeerId>` 的 multiaddr；loopback/私网地址不得加入 external addresses。

## 六、应用、配置与 daemon 改造

### main 与应用层

- `main.zig` 删除 Chord 初始化、joinMulti、stabilize tick、旧 relay/proxy/WSS 编排，改为创建 `SidecarDiscovery`、启动独立本地控制 UDP server、运行插件、等待退出并统一关闭。
- wasm3 userdata 仍注入 `*Discovery`；content/p2p_bindings 只适配新接口参数和快照释放。
- 控制 server 单线程顺序处理请求，保持与当前主循环相同的串行语义；不再由 P2P 协议解析控制消息。

### 配置

保留 `p2p.enabled/key_file/data_dir/run_duration_s`；新增或替换为：

- `listen_addrs`、`external_addrs`、`bootstrap[]`（multiaddr + PeerId）。
- `relay`：client reservation 或 server 开关及限额。
- `control_host/control_port`：默认 loopback，独立于 P2P 端口。
- `sidecar_path`、请求超时和记录/帧大小限制。

删除 `transport_mode/tcp_port/external_tcp_port/advertise_host/stabilize_interval_ms` 及旧 SOCKS/encrypted relay 配置。所有 `config-*.json` 和部署映射同步更新。

### daemon 与运维

- `monitor.zig` 的 node_status 改查 `control_port`；删除 UDP Chord ping、find_successor、ringWalk 和 successor 一致性判断。
- 健康条件改为 sidecar ready、listener 正常、配置了 bootstrap 时有 routing peer、NAT 节点 relay reservation 有效。
- healer 改为 rebootstrap/重建 reservation；持续失败后交 supervisor 重启。
- `/api/ring` 改为 peers/relay 视图；`deploy.py` 改查结构化 node_status，不再解析 successor/finger 日志。
- 远程升级从单个 wasi-host 改为包含 host+sidecar、IPC 协议版本和 SHA256 的原子包，由 supervisor 成对切换，防止升级后永久失联。

## 七、构建与交叉编译

当前机器已有 Rust/Cargo 1.95.0，但只安装 `x86_64-pc-windows-msvc` target；Linux/ARM Rust targets 尚未安装，这是首个前置检查项。

- `zig build` 调用锁定依赖的 Cargo release 构建，并将 `wasi-host-p2pd` 与 Zig 产物一起安装；取消旧 relay-server 产物。
- `zig build test` 运行 Zig 测试和 native `cargo test --locked`。
- Linux 目标优先使用 `x86_64-unknown-linux-musl`、`armv7-unknown-linux-musleabihf`，通过 cargo-zigbuild/Zig linker 统一交叉链接；ARM 明确 Cortex-A5 基线。
- 在编写完整网络逻辑前先做依赖探针：TCP/QUIC/Noise/AutoNAT/Relay/DCUtR 全特性必须能在 Windows、x86_64 Linux、ARMv7 编译。交叉构建只编译不运行；ARM QUIC/crypto 若无法构建是发布阻断项，不静默删功能。

## 八、实施顺序与质量门

1. **冻结协议与构建探针**：固定 IPC JSON schema、DHT RPC、配置 schema、identity 复用测试向量；验证三目标完整依赖构建。
2. **进程与 IPC**：用 mock sidecar 完成握手、并发、乱序、半帧/粘帧、错误 token、超时取消、迟到响应、崩溃重启和无孤儿验证。
3. **Discovery 与本地控制切换**：实现 SidecarDiscovery、新状态快照和独立控制 server；先编译应用，再删除旧接口方法。
4. **直连 DHT 数据面**：三节点 Kademlia + 自定义记录 RPC、权限、版本、持久化和复制；验证内容发布/拉取与 WASM DHT ABI。
5. **公网 Relay/NAT**：接入 AutoNAT、Relay v2、DCUtR、TCP/QUIC；完成外2/ext/LAN 真实链路。
6. **daemon、部署和成对升级**：更新 monitor/controller/reporter/deploy.py/config，验证 sidecar 重启与远程升级。
7. **最终删除 Chord**：上述验收全部通过后，在同一最终交付中删除 Chord 数据面与旧 relay/proxy 路径，不留下双后端开关。

这些是实施质量门，不是向用户暴露一个可长期运行的 Chord 回退版本；Phase 2 完成时只存在 libp2p 后端。

## 九、关键文件与删除边界

### 新增

- `sidecar/Cargo.toml`、`Cargo.lock`、`rust-toolchain.toml`、`sidecar/src/*`。
- `src/p2p/sidecar_discovery.zig`：vtable 适配、IPC、pending/epoch、子进程监管。
- `src/control/`：本地 UDP 控制 server（从 Chord node 中迁出，复用 `pluginControlHandler`）。
- 永久性的 IPC/集成测试配置放入 `tests/`，不留一次性根目录脚本。

### 修改

- `src/p2p/discovery.zig`、`src/plugin/content.zig`、`src/host/p2p_bindings.zig`、`main.zig`。
- `src/p2p/config.zig`、`src/daemon/{monitor,controller,reporter,supervisor}.zig`、`deploy.py`、`build.zig` 和现有 config 文件。
- 复用现有 4 字节大端帧经验（`transport/tcp.zig`）、supervisor 重启策略和 content/hash/cache 实现，不重复造工具。

### 最终删除

- `src/p2p/chord/`、`src/p2p/chord/chord_discovery.zig` 及只服务 Chord 的 transport/bootstrap/ring 测试。
- 在引用归零后删除旧 encrypted relay、SOCKS/WSS proxy、`src/relay/` 和 relay-server 构建入口。
- 未被其他模块使用的 Zig KV replication/metadata 实现。

保留 plugin manager/content、WASM ABI、identity/hash、logging、daemon 通用监管与控制动作。删除前必须通过引用搜索证明无活引用，避免误删通用模块。

## 十、验证矩阵与上线验收

| 层级 | 必过验证 |
|---|---|
| 单元/契约 | Zig 全量测试、Rust store/权限/版本/帧测试、IPC golden vectors、identity 稳定指纹 |
| IPC 故障 | 并发乱序、超大帧、半帧、错误 token、超时/取消、迟到响应、挂起、反复崩溃、宿主退出无孤儿 |
| 本机网络 | 三节点发现、双向 KV、public/group/private、发布者离线 fetch、错误 hash 拒绝、sidecar 重启后持久化 |
| NAT/公网 | 外2 relay reservation；ext UDP 禁用时 TCP relay 成功；双向 publish/fetch；relay 重连；DCUtR 失败仍可用 |
| 节点恢复 | relay 重启、reservation 丢失、网络分区恢复、磁盘只读/损坏、旧副本响应 |
| 插件业务 | 缓存优先、DHT 拉取、插件加载/取消/暂停/超时、内容热更新原顺序不变 |
| 构建部署 | Windows native、Linux x86_64、ARMv7 Cortex-A5；成对原子升级；deploy.py 状态与 peers 视图 |
| 收尾 | `zig build`、`zig build test`、`cargo test --locked` 全绿；真实 ARM/x86_64 公网验收；工作区无临时文件 |

上线采用整网停机切换：停止旧节点 → 部署成对二进制和新配置 → 先启动外2 relay/bootstrap → 启动其他节点 → 验证 peers/DHT/relay/热更新。旧 Chord 与新 libp2p 不做滚动混跑。

## 十一、主要风险及关闭条件

1. **记录可用性**：成员变化或发布者离线导致内容丢失；由持久化、三副本、重复制和离线测试关闭。
2. **host/sidecar 生命周期或版本错位**：由 epoch、版本握手、无孤儿测试和成对原子升级关闭。
3. **NAT 路径误判**：把 DCUtR 当必备会导致 ext 失效；由 relay 必通、QUIC 禁用回退测试关闭。
4. **ARM 依赖构建**：QUIC/crypto 可能阻塞交叉编译；通过第一阶段全依赖探针提前暴露。
5. **权限语义被 Kademlia 默认行为绕过**：使用自定义 DHT RPC 和远端读取检查，而非公共 record API，保留 private/group 行为。
