# Lounge (Living Room)

> 集 **macOS 客厅影音启动器 / 纯控屏菜单栏守护模式**、**超低延迟 60fps HEVC/H.265 屏幕串流** 与 **原生 iOS / Android / Mac Catalyst 触控板遥控器** 于一体的 Mac 远程控制套件。

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform: macOS Apple Silicon](https://img.shields.io/badge/macOS-Apple%20Silicon-black)
![iOS 17+](https://img.shields.io/badge/iOS%20%2F%20Mac%20Catalyst-17%2B-007AFF)
![Android 9+](https://img.shields.io/badge/Android-9%2B-3DDC84)

---

## 核心特性

### 1. 超低延迟屏幕共享（ScreenCaptureKit + VideoToolbox）
- **60fps 硬件 HEVC (H.265) 串流**（自动回退 H.264）+ **48kHz Stereo AAC-LC** 系统音频同步投送。
- **静止画面渐进清晰化**：滚动或操作停止后自动放宽码率突发并降低目标帧率，将密集文字锐化至近无损清晰度，残差收敛后零空闲流量。
- **Beta 动态虚拟屏（`CGVirtualDisplay`）**：自动按手机（含大折叠屏展开态）屏幕比例创建 **2× HiDPI** 专属虚拟显示器，横竖屏原地无闪烁旋转、自动解镜像防干扰实体屏，断连自动销毁且固定 Display UUID（不堆积 ColorSync `.icc` 垃圾文件）。
- **隐私帘（Privacy Curtain）**：在 Mac 实体屏幕上叠加不触发应用休眠的防窥黑幕（手机画面自动排除黑幕），断连或异常退出时先锁屏再撤幕，防止桌面闪现给旁人。
- **电源与唤醒自恢复**：推流期间防 App Nap 与防空闲息屏，自动监听 macOS 休眠唤醒与显示器热插拔并重建捕获流。
- **AIMD 实时拥塞自适应**：在弱网 / 远程隧道下平滑动态调整码率，无重连卡顿。

### 2. 原生 iOS、Android & Mac Catalyst 遥控端（Lounge Remote）
- **全平台原生客户端**：
  - **iOS / Mac Catalyst（SwiftUI，iOS 17+）**：120Hz 原生触控板、双指滚动/缩放、三指切桌面、USB `usbmuxd` 隧道、AWDL 点对点直连、另一台 Mac 实体键鼠直通远控。
  - **Android（Kotlin + Jetpack Compose，Android 9+ / `minSdk 28`）**：全面适配直板机与大折叠屏，内置 NSD 局域网自动发现与 CameraX + ZXing 离线扫码配对（零 GMS 依赖）；硬件 `MediaCodec` 零拷贝 AVCC/HVCC 解码 + RFC 3550 抖动估算与 VSync 锁相平滑渲染 + LTPO 60Hz 帧率提示，支持单手悬浮鼠标坞与缩放边缘自动平移。
- **桌面级远程控屏体验**：120Hz UDP 指针（含 Apple Magic Trackpad 加速曲线）、0.38s 智能长按拖拽/选字/右键、零延迟本地矢量光标、带真实应用图标的竖向可滚动 Mac 应用切换器、11 种窗口分屏与排版预设。
- **原生输入与双向剪贴板**：完整保留 macOS `CGEvent` 修饰键与功能键标志位（方向键 / Fn / NumericPad），支持内联实时键盘、中文直输（自动备份并还原 Mac 原剪贴板）、听写增量同步、粘滞修饰键与双向剪贴板（含发送并直接粘贴 `⌘V`）。
- **多设备管理 & 全平台远程锁屏解锁**：支持保存多台 Mac 配置与多地址自动故障转移；**iOS / Mac Catalyst 与 Android 均已原生支持**通过 Apple 屏幕共享（ARD / RFB `5900`）安全远程唤醒并解锁 Mac 锁屏，凭据由系统钥匙串 / Android Keystore（Face ID / Touch ID / 指纹或系统锁屏认证）硬件隔离保护，并支持合盖零流量防重锁保活。

### 3. Mac 客厅影音启动器 & 纯控屏模式（TV Mode / Headless Mode）
- **纯控屏模式（隐藏电视界面）**：适合只把 Mac 当被控主机、不需要客厅电视界面的场景。开启后启动即静默驻留顶部菜单栏，不弹出电视窗口也不惰性加载电视 WebView（节省闲置内存），顶部菜单栏随时窗口化直达「显示配对二维码」与「设置与权限自检」；可选独立开关 **隐藏 Dock 图标（仅菜单栏）**，并修复最小化电视窗口被远程控屏误弹回的问题。
- **单窗口多 WebView 瞬切（TV Mode）**：首页与视频网站在同一全屏窗口内无缝切换，最多保活 4 个网页；返回首页自动暂停并保留进度，一键 `⌘ H` 退回菜单栏托盘。
- **多屏固定输出 & 自由网站管理**：支持将影音界面与全屏视频锁定在外接电视屏幕上（观影期间防熄屏）；内置常见影音平台预设，支持添加任意网址（含局域网 Emby / Jellyfin / Plex / NAS）与 4K 壁纸库，多端实时同步。

---

## 五级多通道自动连接与端口说明

Lounge Remote 会自动按延迟从低到高探测并切换最佳通道（**2.5 秒内自动无缝切换**）：

| 优先级 | 通道 | 适用端 | 协议 / 端口 | 说明 |
|---|---|---|---|---|
| **1** | **USB 有线直连** | iOS / Android | iOS: `usbmuxd` → TCP `47835`<br>Android: `adb reverse` 或 USB 网络共享 | iOS 插线即自动隧道直连（Apple 专属）；Android 可通过 `adb reverse tcp:47831 tcp:47831`（App 内添加 `127.0.0.1` 备用地址）或系统「USB 网络共享 (CDC NCM)」实现 `<1ms` 有线直连 |
| **2** | **局域网直连（LAN）** | 全平台 | TCP `47831` + UDP `47832` | Bonjour / Android NSD (`_livingroom._tcp`) 自动发现；UDP 120Hz 指针，不通自动回落 WS |
| **3** | **Apple AWDL P2P** | iOS / Mac | Bonjour `_livingroom-p2p._tcp` + UDP `47834` | 类隔空投送/随航点对点直连，无路由器或隔绝 Wi-Fi 也能直连 |
| **4** | **Tailscale 隧道** | 全平台 | TCP `47831` + UDP `47832` | 自动识别 `*.ts.net`、`100.64.0.0/10`、`fd7a:115c:a1e0::/48` |
| **5** | **Surge Ponte** | iOS / Mac | TCP `47831`（`*.sgponte`） | 经 Surge Ponte 远程回连，自动跳过 UDP 走 TCP WS + AIMD 拥塞控制 |

> 附：远程解锁 Mac 锁屏界面需开启 macOS 系统「屏幕共享」（本地 `5900` 端口，仅在检测到锁屏状态时触发）。  
> 所有 UDP 指针通道均内置 **鉴权 `PING → PONG` 端到端回包验证**，未验通前自动走 TCP WebSocket，不会出现鼠标黑洞。

---

## 远程访问配置指南（Tailscale / Surge / FlClash 代理共存）

离开家（5G / 异地 Wi-Fi）时，推荐通过 **Tailscale**（全平台直连 P2P，延迟最低）或 **Surge Ponte** 安全回连家里的 Mac。**无需公网 IP，无需暴露路由器端口。**

### 方案一：Surge 用户（推荐：Surge 6+ 原生内置 Tailscale 策略，或 Surge Ponte）

> 移动端（iOS / Android）同一时间只允许开启**一个**系统 VPN 槽位。如果你平时常驻 Surge，**不需要额外安装 Tailscale 官方 App**，直接用 Surge 原生内置能力即可在单 VPN 槽位下同时跑日常代理 + 回家直连。

#### 1A. Surge Mac / Surge iOS（6+）原生内置 `tailscale` 策略（推荐，P2P 直连）
新版 Surge for Mac 与 Surge for iOS 已原生内置 Tailscale 协议，无需经 Ponte 中转即可与家庭 Mac 建立 P2P 直连（支持 TCP `47831` 与 UDP `47832`）：
1. 在 Surge Mac / Surge iOS 中进入 **Tailscale** 配置并绑定同一 Tailscale 账号，或添加 `tailscale` 类型策略（例如命名为 `HomeTS`）。
2. 在 `[General]` 中防止 Fake-IP 污染 MagicDNS，并在 `[Rule]` 顶部将 Tailscale 网段分流至该内置策略：
   ```ini
   [General]
   always-real-ip = *.local, *.ts.net, *.sgponte

   [Rule]
   DOMAIN-SUFFIX,ts.net,HomeTS
   IP-CIDR,100.64.0.0/10,HomeTS,no-resolve
   IP-CIDR6,fd7a:115c:a1e0::/48,HomeTS,no-resolve
   ```
3. 在 **Lounge Remote** 的「主机地址」列表保留 Mac 局域网 IP，并追加 Mac 的 Tailscale IPv4（`100.x.y.z`）或 MagicDNS（`my-mac.tailxxxxx.ts.net`），在家自动走局域网、出门自动切 Tailscale。

#### 1B. Surge Ponte（零 Tailscale 账号方案）
如果你没有 Tailscale 账号、只使用 Surge：
1. **Mac 端（Surge for Mac 5+）**：进入侧边栏 **Ponte** → 开启 **Enable Ponte Server**，设置设备名（例如 `my-mac`，域名即 `my-mac.sgponte`），保持 Mac 与 iOS 登录同一 iCloud 账号并允许局域网访问 `47831`。
2. **iOS 端（Surge for iOS）**：确认 Mac 的 Ponte 节点在线。
3. **Lounge Remote**：在「主机地址」列表中新增 `my-mac.sgponte`（默认端口 `47831`）。Lounge 会将其归类为 **Tier 5 · Surge Ponte**，到家自动切回局域网 / AWDL / USB，出门自动回退到 Ponte。

---

### 方案二：Android 端 Tailscale 配置（支持单 VPN 代理共存）

#### 方式 A（推荐 · 代理与回家双开共存，以 FlClash 0.9.5+ / Mihomo 为例）
新版带 `with_tailscale` 编译特性的 Mihomo 客户端（如 **FlClash 0.9.5+**，以及支持原生 `tailscale` 端点的 **sing-box / SFA**）可直接内置 `type: tailscale` 节点，单 VPN 槽位同时运行日常代理 + Tailscale P2P 直连：

```yaml
proxies:
  - name: 🏠Tailscale
    type: tailscale
    hostname: lounge-android
    # auth-key 可选：
    # - 留空：首次启动后可在客户端日志中查看交互登录 URL 完成授权
    # - 填写 Reusable Key（tskey-auth-xxxxxxxx）：自动静默上线；
    #   上线后在 Tailscale 后台对该设备开启 "Disable key expiry" 即永久有效，不受 auth-key 90 天有效期影响
    # auth-key: tskey-auth-xxxxxxxx
    state-dir: tailscale-state
    ephemeral: false
    accept-routes: true
    udp: true
    # 注意：不要填写 dialer-proxy，确保国内直连 UDP P2P 打洞成功（延迟可低至 ~10ms）

dns:
  fake-ip-filter:
    - "+.lan"
    - "+.local"
    - "+.ts.net"

tun:
  enable: true
  auto-route: true
  # 重要：使用内置 tailscale 节点时，不要把 100.64.0.0/10 写进 route-exclude-address！
  # 保留内网段即可，否则 Tailscale 流量无法进入内核节点
  route-exclude-address:
    - 192.168.0.0/16

rules:
  # 置顶分流规则
  - IP-CIDR,100.64.0.0/10,🏠Tailscale,no-resolve
  - DOMAIN-SUFFIX,ts.net,🏠Tailscale
```

> **免配 Wi-Fi SSID 规则技巧**：在 Android 版 Lounge 中，把家里 Mac 的**局域网 IP 设为主地址**、**Tailscale IP（`100.x.y.z`）设为备用地址**。Lounge 会在家中自动直连局域网，出门自动故障转移到 Tailscale，全程无感切换。

#### 方式 B（最简单零配置）
如果不需要同时运行其他代理软件，直接在 Google Play / 官网安装 **Tailscale 官方 Android App**，出门远控时临时切到 Tailscale VPN 即可（TCP `47831` + UDP `47832` 全直连）。

---

### 方案三：桌面端 / iOS 使用独立 Tailscale App 与代理软件共存

当 Mac（或手机）上运行**独立 Tailscale 官方 App** 且同时开着代理软件时，最常见的 3 个坑是：
1. **Fake-IP 污染 MagicDNS**：`*.ts.net` 被解析成 `198.18.x.x`，导致 Lounge 无法识别为 Tailscale 隧道且 UDP 47832 丢包；
2. **TUN / 增强模式劫持 Tailscale 网段**：代理软件接管了 `100.64.0.0/10` 或 `fd7a:115c:a1e0::/48`，把本应走外部 Tailscale `utun` 网卡的流量吸进代理黑洞；
3. **iOS 单 VPN 槽位冲突**：iOS 无法同时打开 Clash/Shadowrocket/Stash 和独立 Tailscale App。

按你使用的代理客户端参考以下配置：

#### 1. Mac 端：Surge + 独立 Tailscale App 共存

```ini
[General]
skip-proxy = 127.0.0.1, 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 100.64.0.0/10, localhost, *.local, *.ts.net
always-real-ip = *.local, *.ts.net, *.sgponte
# 若开启了增强模式（Enhanced Mode）且使用独立 Tailscale App，将 100.64.0.0/10 交还给 Tailscale 网卡
tun-excluded-routes = 100.64.0.0/10

[Rule]
DOMAIN-SUFFIX,ts.net,DIRECT
IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
IP-CIDR6,fd7a:115c:a1e0::/48,DIRECT,no-resolve
```

#### 2. Mac 端：Clash / Mihomo（Clash Verge Rev / ClashX Pro / Clash Meta）+ 独立 Tailscale App 共存

```yaml
dns:
  enable: true
  enhanced-mode: fake-ip
  fake-ip-filter:
    - "*.lan"
    - "*.local"
    - "*.ts.net"
  # 若使用 Tailscale MagicDNS 域名（如 my-mac.tailnet.ts.net），将 .ts.net 定向回 Tailscale 本地 DNS
  nameserver-policy:
    "+.ts.net": 100.100.100.100

tun:
  enable: true
  stack: system # 或 mixed
  auto-route: true
  # 使用外部独立 Tailscale App 时：将 Tailscale 网段排除出 Clash TUN，避免路由冲突或回环
  route-exclude-address:
    - 100.64.0.0/10
    - fd7a:115c:a1e0::/48

rules:
  - DOMAIN-SUFFIX,ts.net,DIRECT
  - IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
  - IP-CIDR6,fd7a:115c:a1e0::/48,DIRECT,no-resolve
```

> **提示**：如果你使用 **Clash Verge Rev**，直接在「订阅 → 右键编辑规则 / 全局扩展配置（Merge）」里写入上述 `dns`、`tun` 与 `prepend-rules` 即可；如果不想配置 MagicDNS 转发，在客户端直接填 Tailscale IPv4（`100.x.y.z`）更省心。

#### 3. iOS 端：使用 Stash / Shadowrocket / Loon / Clash 系时如何解决单 VPN 冲突？
- **最省事（偶尔出门远控）**：需要远控时临时切到 **Tailscale 官方 iOS App**（TCP `47831` + UDP `47832` 全直连）。
- **代理与回家双开共存**：在家里的软路由 / NAS / Mac 上部署一个 **WireGuard** 回家节点，在 iOS 代理软件中配置 `HomeWG` 并分流家里内网 IP / Tailscale 网段：
  ```yaml
  proxies:
    - name: HomeWG
      type: wireguard
      server: your-home-ddns.example.com
      port: 51820
      ip: 10.66.66.2/32
      private-key: <CLIENT_PRIVATE_KEY>
      public-key: <SERVER_PUBLIC_KEY>
      udp: true # 开启 UDP 转发即可使用 120Hz UDP 47832 指针；关闭也会自动回落 TCP 47831 WS

  rules:
    - IP-CIDR,192.168.1.50/32,HomeWG,no-resolve
    - IP-CIDR,100.64.0.0/10,HomeWG,no-resolve
  ```
- **Surge 6+ 用户**：直接采用上方 **方案一（Surge 原生 `tailscale` 策略或 Ponte）**，零自建服务器。

---

## 快速开始与从源码构建

### 环境要求
- **Mac 被控端**：macOS 13+（Apple Silicon 推荐）、Go `1.27+`、Bun、Xcode Command Line Tools
- **iOS / Mac Catalyst 主控端**：Xcode 15+、iOS `17.0+`
- **Android 主控端**：JDK 17、Android SDK（`compileSdk 36`，支持 Android `9+` / `minSdk 28`）

### 1. 构建并安装 Mac 被控端（`Living Room.app`）

```bash
bun install
bun run install:app
```

`bun run install:app` 会自动完成：
1. 编译前端 React + TypeScript 与 Go 主程序；
2. 编译 3 个原生 Swift Helper 并打入 App Bundle：
   - `LivingRoomOSD`（悬浮毛玻璃提示层）
   - `LivingRoomStream`（ScreenCaptureKit + VideoToolbox 60fps H.265/AAC 推流与虚拟屏/隐私帘）
   - `LivingRoomP2P`（Apple AWDL 点对点桥接）
3. 自动写入本地网络 / Bonjour / ATS 的 `Info.plist` 声明并安装到 `/Applications/Living Room.app`。

> **保留 TCC 权限技巧（强烈建议）**：  
> 每次用临时 ad-hoc 签名重编译会导致 macOS 重置「辅助功能」和「录屏」权限。打开系统「钥匙串访问 → 证书助理 → 创建证书」，创建一个名为 **`Living Room Dev`**、证书类型为 **代码签名（Code Signing）** 的本地自签证书（或通过环境变量 `LIVING_ROOM_SIGN_CERT` 指定自定义名称）。之后每次 `bun run install:app` 都会使用稳定的 Designated Requirement 签名，**重编无数次权限都不会掉**。

### 2. 首次运行需要开启的 macOS 权限

启动 `/Applications/Living Room.app` 后，按应用内自检面板在「系统设置 → 隐私与安全性」中开启：
- **辅助功能（Accessibility）**：用于远程触控板移动、点击、拖拽与键盘输入；
- **录屏与系统录音（Screen & System Audio Recording）**：用于 60fps H.265 屏幕共享与音频投送；
- **本地网络（Local Network）**：用于局域网 Bonjour 与 AWDL 自动发现；
- **屏幕共享（可选，端口 `5900`）**：仅当需要远程解锁已锁屏的 Mac 时开启。

> 如果这台 Mac 仅用于被远程控屏、不需要客厅电视界面，可在顶部菜单栏或「设置与权限自检」中勾选 **纯控屏模式（隐藏电视界面）**，并按需勾选 **隐藏 Dock 图标（仅菜单栏）**。

### 3. 构建 iOS / Mac Catalyst 客户端（`Lounge Remote`）

```bash
# 1) 复制签名模板（LocalSigning.xcconfig 已在 .gitignore 中，不会提交个人 Team ID）
cp ios/LivingRoomRemote/LocalSigning.xcconfig.example ios/LivingRoomRemote/LocalSigning.xcconfig

# 2) 编辑 ios/LivingRoomRemote/LocalSigning.xcconfig，填入你的 Apple Team ID 与唯一 Bundle ID
```

然后用 Xcode 打开 `ios/LivingRoomRemote/LivingRoomRemote.xcodeproj`：
- 选择你的真机 iPhone 运行安装（免费 Apple ID 即可签 7 天，付费开发者账号签 1 年）；
- 或直接一键导出 **Mac 被控端 + Mac Catalyst 主控端** 两份安装包：

```bash
bun run export:dmg
# 产物位于 dist-dmg/：
#   dist-dmg/Lounge-macOS-arm64.dmg
#   dist-dmg/Lounge-Remote-macOS-arm64.dmg
```

### 4. 构建 Android 原生客户端（`android/`）

```bash
cd android
./gradlew testDebugUnitTest assembleDebug

# APK 产物位于：
#   android/app/build/outputs/apk/debug/app-debug.apk

# 安装到已开启 USB 调试的 Android 手机：
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

> **Android USB 有线直连（`<1ms` 延迟）**：
> - **ADB 转发**：插上数据线后在 Mac 执行 `adb reverse tcp:47831 tcp:47831`，在 Android 版 Lounge 的备用地址中添加 `127.0.0.1` 即可走 USB 有线通道；
> - **USB 网络共享（CDC NCM）**：也可开启系统「USB 网络共享」，直接填入 Mac 在 USB 虚拟网卡上的局域网 IP 实现全端口直连（含 UDP `47832`）。

### 5. 开发与回归测试

```bash
bun run dev        # 启动本地开发模式
bun run typecheck  # 前端 TypeScript 类型检查
bun run test       # 前端构建 + Go 竞态测试 (-race) + go vet
bun run verify     # 运行全套 18 项端到端实机回归验收 (scripts/verify-all.sh)
```

---

## 快捷键（Mac 影音启动器模式）

| 快捷键 | 功能 |
|---|---|
| `↑ ↓ ← →` | 首页二维导航（工具栏与网站网格无缝切换） |
| `↵` | 打开选中网站 |
| `⌘ Shift H` | 全局任意位置唤起并返回首页（纯控屏隐藏状态下不误唤起） |
| `⌘ H` | 暂停视频并退到顶部菜单栏托盘 |

---

## 项目结构

```text
.
├── main.go / controller.go / desktop.go   # Go 核心服务、窗口管理、纯控屏模式与影音启动器
├── remote.go / udp.go / usb_darwin.go     # HTTP/WS 控制服务、UDP 120Hz 指针与 usbmuxd 隧道
├── pointer_darwin.go / keyboard_darwin.go # 原生 CGEvent 指针平滑与键盘/剪贴板桥接
├── stream_darwin.go / stream/             # 60fps HEVC/AAC 串流、动态虚拟屏、隐私帘与唤醒恢复
├── p2p_darwin.go / p2p/                   # Apple AWDL Peer-to-Peer 桥接 Helper
├── osd_darwin.go / osd/                   # macOS 原生悬浮毛玻璃 HUD Helper
├── src/                                   # React + Vite 客厅大屏前端 & Web PWA 遥控器
├── ios/LivingRoomRemote/                  # 原生 SwiftUI iOS & Mac Catalyst 遥控客户端
├── android/                               # 原生 Kotlin + Jetpack Compose Android 客户端（Android 9+）
└── scripts/                               # 构建安装、DMG 导出与全链路回归验收脚本
```

---

## License

本项目基于 [MIT License](LICENSE) 开源。
