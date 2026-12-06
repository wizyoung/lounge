# Lounge 回归防线与发布前强制验收框架

> **铁律**：任何代码修改在回复用户「已完成」之前，**必须**先执行 `bun run verify`（运行 [scripts/verify-all.sh](scripts/verify-all.sh)）并按本清单核对受影响模块，严禁未经实测直接交付。

---

## 一、历史故障与回归档案（从真实踩坑中沉淀）

以下 8 类问题均在本项目中真实发生过，每次改动涉及相关模块时必须重点回归：

| 编号 | 模块 | 历史真实故障 | 根本原因 | 永久防线 |
|---|---|---|---|---|
| **H1** | 指针 / 触控板 / UDP | **AWDL 下鼠标完全不动**（以及 LAN/VPN 潜在 UDP 黑洞） | 1) 拔掉 USB 后 Bonjour TCP 切到 `awdl0`，但 UDP 仍绑在旧接口 `fe80::...%en10`；2) UDP `NWConnection` 无握手即 `.ready`，未收到服务端回包就设为 `udpReady=true`，把鼠标包吞进黑洞且不回落 WebSocket | **双保险**：1) 全链路（AWDL + LAN/Tailscale）强制鉴权 `PING(op=0) → PONG` 端到端回包验证，未验通前自动走 WebSocket TCP；2) `LocalToP2PPair` 每次连上同步刷新目标 host/interface，`viabilityUpdateHandler` 失效立即回落 |
| **H2** | 指针平滑与 120Hz | **鼠标移动卡顿、掉帧、抬手瞬移、单击变右键、双指音量松手继续滑、局域网/AWDL 误触粘滞阻尼** | 1) 旧阈值 `p95 > 14.5ms` 过低且阶跃跳到 `1.8`，把正常 Wi-Fi/AWDL (`p95 ~16.8ms`) 误判成弱网；2) 每次发包同步查 TCC / App Nap 限频；3) `CGEvent` 残留 modifier flags；4) 过时显示器边界缓存；5) WS 音量队列未及时合并 flush | 保留 `pointer_darwin.go` 智能无写死自适应平滑（`auto` 默认：`p95<=22ms` 或 `avg<=12ms && p95<=26ms` 严格 0ms 1:1 直通；真 5G/外网聚包才连续平滑且松手急刹；支持 `auto/off/on` 设置）、`pointerPermissionFast()`、`setFlags(0)`、`onlineDisplayBounds()` 缓存与 WS 音量合并；每次改动跑 `TestComputeAdaptiveDrainDiv` |
| **H3** | 原生 Bridge / 进程崩溃 | **输入文字后 App 静默退出（`exitStatus=2`，无 `.ips` 崩溃报告）** | `keyboard_darwin.go` 调用 `objc_autoreleasePoolPush/Pop` 未加 `runtime.LockOSThread()`，Go 调度器在 XPC 期间跨线程迁移，触发 `libobjc` 致命异常 | **静态不变量**：所有含 `objc_autoreleasePoolPush` 的函数首行必须 `runtime.LockOSThread(); defer runtime.UnlockOSThread()`；`verify-all.sh` 自动扫描 + `TestPasteboardAutoreleaseThreadPinningStress` 并发压测 |
| **H4** | 多通道切换与发现 | **AWDL 3.5s 冷启动超时后永不重试；ATS 拦截 `.sgponte`；Tailscale 误显示局域网** | 1) 探测超时短且失败后 `NWBrowser` 不重触发；2) `Info.plist` 缺 `NSAllowsArbitraryLoads`；3) 未对比 `en*` 物理子网掩码 | 6s 异步后台探测 + 最多 2 次有界重试 + 切回前台重探；校验 `Info.plist` ATS 与 Bonjour 配置；保持 `USB > 真局域网 > AWDL > Tailscale > Surge Ponte` 顺位与 2.5s 自动切换 |
| **H5** | 60fps 屏幕共享 & 音频 | **Tailscale 串流 ~10 分钟画面永久定格；手机听声毛刺；外接 HDMI 电视未同步静音；选 4K 仍显示 2K** | 1) `droppingUntilKey` 丢帧循环跳过重试 `keyframe` 活锁 + IDR 600s 过长；2) 音频未互斥静音全部输出设备；3) 状态角标未按实际分辨率更新 | 保留 900ms keyframe 重试、15s 最大 IDR 间隔、解码器 `requiresFlushToResumeDecoding` 恢复；检查 `streamHelperFound` 与 `screenRecordingGranted` |
| **H6** | 远程解锁与合盖保活 | **解锁后将明文密码粘贴进桌面；合盖解锁 15 秒后重复回锁** | 1) 未先检测 `CGSSessionScreenIsLocked`；2) 合盖无外接屏触发 DarkWake 回锁 | 解锁前强制校验 `isMacScreenLocked()`，绝不在已解锁桌面键入密码；保留合盖 5900 零流量保活并在开盖/锁屏/退后台 30s 后自动释放 |
| **H7** | Chrome 模式 & UI 细节 | **关后台标签关不掉/黑屏；WKWebView 双指滑动露黑边；悬浮条丑陋黑框；顶部标签截断；Mac 控本机鬼畜** | 1) 跨 Space Chrome 窗口未用 `CGWindowList` 定位关闭；2) 未锁 `overscroll-behavior: none`；3) 未拦截自环控制 | 保留跨 Space 窗口枚举、防回弹锁、自环保护（Mac Catalyst）、顶部双行状态与二次确认退出弹窗 |
| **H8** | 打包、签名、权限与发布 | **漏更本机 App 或漏更其中一份 DMG；TCC 权限失效；Dock 冒出双图标** | 1) 只打了 DMG 未装 `/Applications/` 或只装服务端未更 `Lounge Remote.app`；2) 未用 `Living Room Dev` 签名；3) `build/` 残留重复 `.app` | `verify-all.sh` 强制校验：本机双 App + 3 个原生 helper + `Living Room Dev` 签名 + 两份 DMG 齐备 + `build/` 无残留 `.app` |
| **H9** | 多屏输出固定 | **选了外接电视后，Lounge 启动、B 站视频原生全屏或 Chrome `--app` 窗口仍跑到 Mac 内屏** | 1) `mygo.NewWindow` 未显示前直接以整屏 `Bounds` + `FullScreen:true` 创建，AppKit `constrainFrameRect:toScreen:` 将负坐标外接屏窗口夹回主屏（内屏）；2) Chrome 已在内屏运行时忽略 `--window-position` | 启动/唤醒/切屏统一使用 `WorkArea` 内缩安全矩形 `insetRectForDisplay` + 二次坐标校正后再 `SetFullScreen(true)`，同时持久化 `displayLabel` 抵抗 HDMI 重插；Chrome `--app` 通过 AX `AXPosition → AXSize → AXPosition` 强制搬移到目标屏后再 `AXFullScreen=true`；`verify-all.sh` 实测校验窗口实际坐标落在锁定屏幕上 |

---

## 二、每次改动的 6 步强制验收流水线

### Step 1：静态不变量与代码卫生（自动）
- `go vet ./...` 零警告
- `bun run typecheck`（前端 TypeScript 零报错）
- 扫描所有 `objc_autoreleasePoolPush` 调用点必须紧邻 `runtime.LockOSThread()`
- 检查 `Info.plist`（Mac 端 + iOS 端）包含 `NSAllowsArbitraryLoads` 与 `_livingroom._tcp` / `_livingroom-p2p._tcp`

### Step 2：单元测试与并发竞态测试（自动）
- `go test -race ./...` 全绿，覆盖：
  - `TestUDPPointerBinaryProtocol`（含鉴权 `PING→PONG` 回包与错误令牌拦截）
  - `TestPasteboardSnapshotAndRestore` & `TestPasteboardAutoreleaseThreadPinningStress`
  - `TestComputeAdaptiveDrainDiv`
  - `TestPointerSmoothAndDisplayLockPersistence`
  - `TestWallpapersAndCustomUpload`

### Step 3：产物、签名与双端完整性校验（自动）
- `/Applications/Living Room.app` 签名证书为 `Living Room Dev`（保护 macOS 辅助功能/录屏 TCC 权限不重置）且 `codesign --verify --deep --strict` 通过
- 内置 3 个原生 helper 全部存在且可执行：`LivingRoomOSD`、`LivingRoomStream`、`LivingRoomP2P`
- `/Applications/Lounge Remote.app` 已同步更新且签名有效
- `build/darwin-arm64/` 下无残留 `.app` 副本（防 Spotlight/Dock 双图标）
- `dist-dmg/` 下同时存在最新两份 DMG：
  - `dist-dmg/Lounge-macOS-arm64.dmg`
  - `dist-dmg/Lounge-Remote-macOS-arm64.dmg`
- 如改动了 `ios/` 代码：**必须同步编译并安装到已连接的真机 iPhone**，不得只更 Mac 端

### Step 4：本机实跑端到端冒烟测试（自动）
- 进程全部存活：`Living Room`、`LivingRoomP2P`、`dns-sd`
- `GET /api/debug` 返回 200 且满足：
  - `pointerReady == true`
  - `screenStream.screenRecordingGranted == true` & `streamHelperFound == true`
  - `p2pBridge.running == true` & `bonjourRegistered == true` & `udpPort > 0`
- **直连 UDP 47832 鉴权 `PING→PONG` 实测**：错 token 不回包，正确 token 精确回传 17 字节 PONG
- **AWDL Helper UDP（47834）全链路转发 `PING→PONG` 实测**：发向 `LivingRoomP2P` 端口，验证经 `LivingRoomP2P → Living Room:47832 → LivingRoomP2P` 精确回传 17 字节 PONG
- **真实鼠标移动计数实测**：发送微移 UDP 包，验证 `/api/debug` 的 `pointerStats.rxCount` 真实增长（杜绝黑洞）
- **WebSocket 回落通道实测**：连接 `/ws?token=...` 发送 `{"m":[0,0]}` 正常收发不断开
- **多屏固定输出实测**：当配置了外接电视（如 `displayId: 2`）且 Lounge 处于显示状态时，通过 `CGWindowList` 校验 `Lounge` 实际窗口中心坐标落在目标显示器的 `CGDisplayBounds` 内（杜绝被夹回 Mac 内屏）
- **`hide` 后台存活 + 崩溃零容忍检查**：确认本次测试期间系统日志中无 `Living Room` `LSExitStatus=2` 或异常退出

### Step 5：按改动范围定向人工核对（改动触发）
| 本次改了什么 | 必须额外实测 |
|---|---|
| `DirectTransports.swift` / `p2p/` / `udp.go` | **插线→拔线切换测试**（USB `en10` 拔掉后切 AWDL，立刻滑触控板确认光标可动）；Wi-Fi 灰掉时 AWDL 探测切换；空地址纯 AWDL 模式保存与连接 |
| `pointer_darwin.go` / `Trackpad` | 单指滑屏、轻点左键（非右键）、双指滚动方向、拖拽窗口、5G Tailscale 下无明显卡顿 |
| `keyboard_darwin.go` | 手机输入中文长句（>200 字），等待 1 秒确认原剪贴板已恢复且 Mac 端进程未退出 |
| `stream_darwin.go` / `stream/` / `ScreenShareView.swift` | 开屏共享看视频，检查角标分辨率/帧率、音频同步与手机听声静音互斥 |
| `src/tv/` / `src/style.css` | 确认首页无白屏/黑屏，双指上下左右滑不露出黑边 |
| `Sheets.swift` / `RemoteClient.swift` | 确认多设备切换、多地址编辑、空地址保存、退出二次确认弹窗正常 |

### Step 6：交付前终检
- 确认本机 `/Applications/Living Room.app` 处于干净运行状态（按用户预期后台或前台）
- 汇报改动、测试结果与受影响的本地/手机安装状态；如导出 DMG，以纯文本绝对路径列出两份 DMG。
