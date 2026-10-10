# 编译 / 部署 / 调试流程问题与改进方案

> 整理自中继超时排查会话（2026-10-08），记录流程性踩坑与改进项，供后续迭代逐步落地。

## 一、编译环节

| # | 问题 | 根因 | 改进方案 | 优先级 |
|---|------|------|---------|--------|
| 1 | Windows 上 `zig build` 报 AccessDenied | `wasi-host.exe` 未退出，锁住产物 | 构建前自动检测并 kill：`build.ps1` 包装第一步 `Stop-Process -Name wasi-host -EA SilentlyContinue` | 高 |
| 2 | ARM 交叉编译用 `cortex_a7` 生成非法指令（Illegal instruction） | 参数错不报编译错，只在目标机运行时崩 | 在 build.zig 加命名 preset：`-Dpreset=arm` 内部绑定 target+cpu，杜绝手拼参数出错 | 高 |
| 3 | 四目标（native/x64-gnu/x64-musl/ARM）手工逐条构建+copy，易漏易错 | 无统一构建入口 | `deploy.py build-all`（或 build_all.ps1）一键构建四目标，自动落位 `zig-out/bin/*-{x86_64,arm-v5}` 并校验产物时间戳 | 高 |
| 4 | 远端二进制停留在旧版，新旧混跑排查困难 | 部署无版本校验 | 二进制嵌入 git hash+构建时间，启动日志首行打印；`deploy.py verify-version` 远端比对，不一致即告警 | 高 |
| 5 | `zig test 2>&1 \| Select-Object -First N` 永久卡死 | PowerShell 提前停读管道，写端阻塞 | 规范：长输出任务一律重定向文件再读（已两次踩坑，写入 AGENTS.md 坑点清单） | 高 |

## 二、部署环节

| # | 问题 | 根因 | 改进方案 | 优先级 |
|---|------|------|---------|--------|
| 6 | 外2 SSH 短连接触发 fail2ban 封禁 4-10 分钟 | 多条命令拆多次连接执行 | 强制单连接复合命令（deploy.py 已有 RemoteNode，需禁止循环逐条 exec）；或在本机 IP 加白名单 | 高 |
| 7 | ARM SFTP 直写 /root/ 失败 | 知识靠记忆，未固化进工具 | `upload_binary` 内置中转逻辑：ARM 统一走 `/tmp/wasi-host-deploy` → mv | 中 |
| 8 | 「部署了但跑的是旧进程」 | 部署后无强制验证 | deploy 流程末尾固定 verify 步骤：版本指纹 + 进程启动时间 + 日志首行三要素 | 高 |
| 9 | alwaysdata 托管服务与手动实例共享 NFS home+密钥，互相注册踢除（幽灵根因） | 一个 NodeID 多实例并存 | 节点启动时检测「同 NodeID 重复连接被踢」并告警；文档明确一个 NodeID 唯一实例；每实例独立密钥目录 | 高 |
| 10 | 平台保活服务重启后拉起旧进程 | 部署前未盘点进程来源 | 部署 checklist：列出 systemd/cron/平台面板/nohup 全部入口并确认关闭 | 中 |
| 11 | 配置漂移（node60 手工加引导、ext 配置手工改） | 配置无模板、无 diff | 配置按机器模板化进仓库，deploy.py 部署时 diff 远端配置并报告 | 中 |

## 三、调试环节

| # | 问题 | 根因 | 改进方案 | 优先级 |
|---|------|------|---------|--------|
| 12 | 本地 seed 进程管理混乱（Windows 静默崩溃→WSL musl 替代；docker-desktop 里 pkill 无效；sandbox 内 Start-Process 随 shell 回收） | 无统一进程管理 | deploy.py 增加本地节点管理：独立 spawn + PID 文件 + `status/stop/restart`；WSL 只是 workaround，静默崩溃 bug 应单独立 issue 修复 | 高 |
| 13 | `[relaydbg]` 诊断代码加了又删 | 无受控日志开关 | 配置化日志级别（如 `debug_levels: "relay=debug"`），避免为排查反复改代码重编译 | 高 |
| 14 | e2e 测试挂死（地址拼错、touch 缺失、线程未 join 三连因），失败时进程退不掉 | 测试失败路径无超时兜底 | 测试外层统一超时守护（超时即 kill 并报告挂点）；e2e 失败路径强制 join+清理；e2e 用例的地址构造收敛到单个 helper | 高 |
| 15 | dbg-*.txt、fout/ferr 等临时文件反复遗留根目录，删除遇权限问题 | 无临时文件规范落地 | 调试输出统一写已 gitignore 目录（zig-cache/）；`deploy.py tidy` 一键清理并检查 `git status --porcelain` | 中 |
| 16 | 排查超时只能 grep 各节点散日志，无指标 | 观测性缺失（三级阻塞链问题靠静态读码定位） | 结构化日志（时间+级别+模块）；关键计数器（relay errs/reap/route）经 wasi-hostd web API 暴露 /metrics；`deploy.py logs --grep` 汇总各节点错误计数 | 高 |

## 四、流程与协作

| # | 问题 | 根因 | 改进方案 | 优先级 |
|---|------|------|---------|--------|
| 17 | git push 遇 GitHub 5xx 失败后遗忘 | 无待推送提醒 | 每次会话开始先 `git status` 检查 ahead；收尾协议脚本化 | 中 |
| 18 | 多个修复混积在工作区，排查期间不敢提交 | 无小步提交纪律 | 一个修复一个 commit（测试通过即提交），排查性改动与修复性改动分离 | 高 |
| 19 | AGENTS.md 收尾协议（build→test→pull→push）执行不严 | 全靠人工记忆 | `scripts/close-session.ps1`：自动 build+test+汇总 git 状态，人工确认后 push | 中 |

## 落地优先级建议

**立即可做（工具化，半小时级）**
- #5 写入 AGENTS.md 坑点清单；#1/#3 合并为 `deploy.py build-all`；#7 内置中转；#15 `deploy.py tidy`

**短期（一次小迭代）**
- #4 版本指纹 + verify；#8 部署末尾强制 verify；#13 日志级别开关；#18 小步提交纪律

**中期（需要设计）**
- #16 结构化日志+/metrics；#12 本地进程统一管理 + Windows 崩溃 bug 修复；#9 NodeID 唯一实例检测
