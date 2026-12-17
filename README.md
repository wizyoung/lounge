# Lounge (Living Room)

> 集 **macOS 客厅影音启动器**、**超低延迟 60fps HEVC/H.265 屏幕串流** 与 **原生 iOS / Mac Catalyst 触控板遥控器** 于一体的 Mac 远程控制套件。

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform: macOS Apple Silicon](https://img.shields.io/badge/macOS-Apple%20Silicon-black)
![iOS 17+](https://img.shields.io/badge/iOS%20%2F%20Mac%20Catalyst-17%2B-007AFF)

---

## 核心特性

### 1. 超低延迟屏幕共享（ScreenCaptureKit + VideoToolbox）
- **60fps 硬件 HEVC (H.265) 串流**（自动回退 H.264）+ **48kHz Stereo AAC-LC** 系统音频同步投送。
- **静止画面渐进清晰化**：滚动或操作停止后自动放宽码率突发并降低目标帧率，将密集文字锐化至近无损清晰度，残差收敛后零空闲流量。
- **Beta 动态虚拟屏（`CGVirtualDisplay`）**：自动按手机屏幕比例创建 **2× HiDPI** 专属虚拟显示器，横竖屏原地无闪烁旋转、自动解镜像防干扰实体屏，断连自动销毁且固定 Display UUID（不堆积 ColorSync `.icc` 垃圾文件）。
- **隐私帘（Privacy Curtain）**：在 Mac 实体屏幕上叠加不触发应用休眠的防窥黑幕（手机画面自动排除黑幕），断连或异常退出时先锁屏再撤幕，防止桌面闪现给旁人。
- **电源与唤醒自恢复**：推流期间防 App Nap 与防空闲息屏，自动监听 macOS 休眠唤醒与显示器热插拔并重建捕获流。
- **AIMD 实时拥塞自适应**：在弱网 / 远程隧道下平滑动态调整码率，无重连卡顿。

### 2. 原生 iOS & Mac Catalyst 遥控端（Lounge Remote）
- **120Hz 触控板 & 实体键鼠控制**：支持单指移动、轻点左键、双指右键、双指平滑滚动、拖拽与双指缩放；支持用另一台 Mac 的实体键盘、鼠标和触控板远程控屏。
- **原生输入体验**：完整保留 macOS 原生 `CGEvent` 修饰键与功能键标志位（方向键 / Fn / NumericPad），支持中文剪贴板直输（自动备份并还原 Mac 原剪贴板）、听写增量同步、全局快捷键与粘滞修饰键。
- **多设备管理 & 远程锁屏解锁**：支持保存多台 Mac 配置并一键切换，支持合盖/锁屏状态下安全远程唤醒与解锁。

### 3. Mac 客厅影音启动器（TV Mode）
- **单窗口多 WebView 瞬切**：首页与视频网站在同一全屏窗口内无缝切换，最多保活 4 个网页；返回首页自动暂停并保留进度，一键 `⌘ H` 退回菜单栏托盘。
- **多屏固定输出**：支持将影音界面与全屏视频锁定在外接电视屏幕上，观影期间防熄屏。
- **自由网站管理**：内置常见影音平台预设，支持添加任意网址（含局域网 Emby / Jellyfin / Plex / NAS），手机端与电视端实时同步。

---

## 五级多通道自动连接与端口说明

Lounge Remote 会自动按延迟从低到高探测并切换最佳通道（**2.5 秒内自动无缝切换**）：

| 优先级 | 通道 | 协议 / 端口 | 说明 |
|---|---|---|---|
| **1** | **USB 有线直连** | `usbmuxd` → TCP `47835` | 手机插线直连 Mac，零无线干扰，支持 LRMUX 极速指针通道 |
| **2** | **局域网直连（LAN）** | TCP `47831` + UDP `47832` | Bonjour (`_livingroom._tcp`) 自动发现；UDP 120Hz 指针，不通自动回落 WS |
| **3** | **Apple AWDL P2P** | Bonjour `_livingroom-p2p._tcp` + UDP `47834` | 类隔空投送/随航点对点直连，无路由器或隔绝 Wi-Fi 也能直连 |
| **4** | **Tailscale 隧道** | TCP `47831` + UDP `47832` | 自动识别 `*.ts.net`、`100.64.0.0/10`、`fd7a:115c:a1e0::/48` |
| **5** | **Surge Ponte** | TCP `47831`（`*.sgponte`） | 经 Surge Ponte 远程回连，自动跳过 UDP 走 TCP WS + AIMD 拥塞控制 |

> 附：远程解锁 Mac 锁屏界面需开启 macOS 系统「屏幕共享」（本地 `5900` 端口，仅在检测到锁屏状态时触发）。
> 所有 UDP 指针通道均内置 **鉴权 `PING → PONG` 端到端回包验证**，未验通前自动走 TCP WebSocket，不会出现鼠标黑洞。

---

## 远程访问配置指南（Surge Ponte & Tailscale）

离开家（5G / 异地 Wi-Fi）时，推荐通过 **Surge Ponte** 或 **Tailscale** 安全回连家里的 Mac。**无需公网 IP，无需暴露路由器端口。**

### 方案一：Surge Ponte（Surge 用户首选，解决 iOS 单 VPN 槽位冲突）

> 为什么 Surge 用户最推荐 Ponte？  
> iOS 系统同一时间只允许开启**一个** VPN 槽位。如果你平时在 iPhone 上常驻 Surge iOS，就无法同时开启 Tailscale 官方 App。使用 **Surge Ponte** 可以完全在 Surge 内部完成穿透回连，**不需要切 VPN**。

1. **Mac 端（Surge for Mac 5+）**：
   - 打开 Surge for Mac → 侧边栏进入 **Ponte** → 开启 **Enable Ponte Server**，并设置设备名（例如 `my-mac`，实际域名即 `my-mac.sgponte`）。
   - 确保 Mac 端与 iOS 端登录同一 iCloud 账号（或手动配置 Ponte 转发代理节点），并允许局域网设备访问 `47831` 端口（默认 Lounge 监听全网卡 `0.0.0.0:47831`）。
2. **iOS 端（Surge for iOS）**：
   - 在 Surge 中确认能看到 Mac 的 Ponte 节点已在线。
   - 如启用了 Fake-IP，建议在 `[General]` 中确保 `*.sgponte` 不被污染（Surge 默认会自动处理 `.sgponte`，详见下方规则参考）。
3. **Lounge Remote 客户端**：
   - 打开设备编辑页 → 在「主机地址」列表中新增一行：`my-mac.sgponte`（默认端口 `47831`，也可写 `my-mac.sgponte:47831`）。
   - Lounge 会自动将其归类为 **Tier 5 · Surge Ponte**，到家时自动优先切回局域网 / AWDL / USB，出门自动回退到 Ponte。

---

### 方案二：Tailscale（通用免费方案，支持原生 UDP 47832 低延迟触控）

1. 在 Mac 端与远程设备（iPhone / 另一台 Mac）安装并登录同一 Tailscale 账号。
2. 在 Mac 上获取 Tailscale 分配的 IPv4（`100.x.y.z`）或 MagicDNS 域名（`my-mac.tailxxxxx.ts.net`）。
3. 在 **Lounge Remote** 的「主机地址」列表中新增该 `100.x.y.z` 或 `my-mac.tailxxxxx.ts.net`（支持与局域网 IP 并存，会自动按 `USB > LAN > AWDL > Tailscale > Ponte` 择优连接）。
4. 若两端打洞成功（Direct），TCP `47831`（控制 + 60fps 串流）与 UDP `47832`（120Hz 指针）均直连互通。

---

### ⚠️ 重点：Tailscale 与代理软件共存配置（Surge / Clash / Mihomo / Stash 等）

当 Mac 或手机上**同时运行 Tailscale 与代理软件**时，最常见的 3 个坑是：
1. **Fake-IP 污染 MagicDNS**：`*.ts.net` 被解析成 `198.18.x.x`，导致 Lounge 无法识别为 Tailscale 隧道且 UDP 47832 丢包；
2. **TUN / 增强模式劫持 Tailscale 网段**：代理软件接管了 `100.64.0.0/10` 或 `fd7a:115c:a1e0::/48`，把本应走 Tailscale `utun` 网卡的流量吸进代理黑洞；
3. **iOS 单 VPN 槽位冲突**：iOS 不能同时打开 Clash/Shadowrocket/Stash/Surge 和 Tailscale 官方 App。

按你使用的代理客户端照抄对应配置即可解决：

#### 1. Mac 端：Surge + Tailscale 共存

在 Surge Mac 配置文件中添加以下项（规则放在 `[Rule]` 最顶部）：

```ini
[General]
# 跳过代理与 Fake-IP，避免劫持 Tailscale 虚拟网段与 MagicDNS
skip-proxy = 127.0.0.1, 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 100.64.0.0/10, localhost, *.local, *.ts.net
always-real-ip = *.local, *.ts.net, *.sgponte
# 若开启了增强模式（Enhanced Mode），把 Tailscale 网段从 Surge utun 排除，交还给 Tailscale 网卡
tun-excluded-routes = 100.64.0.0/10

[Rule]
DOMAIN-SUFFIX,ts.net,DIRECT
IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
IP-CIDR6,fd7a:115c:a1e0::/48,DIRECT,no-resolve
```

#### 2. Mac 端：Clash / Mihomo（Clash Verge Rev / ClashX Pro / Clash Meta）+ Tailscale 共存

在 Clash / Mihomo 配置（或覆写脚本 Merge/Override）中加入以下内容：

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
  # 关键：将 Tailscale IPv4/IPv6 网段排除出 Clash TUN，避免路由冲突或回环
  route-exclude-address:
    - 100.64.0.0/10
    - fd7a:115c:a1e0::/48

rules:
  # 放在 rules 最前面，强制直连走 Tailscale 网卡
  - DOMAIN-SUFFIX,ts.net,DIRECT
  - IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
  - IP-CIDR6,fd7a:115c:a1e0::/48,DIRECT,no-resolve
```

> **提示**：如果你使用 **Clash Verge Rev**，直接在「订阅 → 右键编辑规则 / 全局扩展配置（Merge）」里写入上述 `dns`、`tun` 与 `prepend-rules` 即可，不用每次更新订阅重改。如果不想配置 MagicDNS 转发，直接在 Lounge Remote 里填 Tailscale IPv4（`100.x.y.z`）更省心。

#### 3. iOS 端：使用 Clash 系 / Stash / Shadowrocket / Loon 时如何解决单 VPN 槽位冲突？

因为 iOS 无法同时开启「代理 App」和「Tailscale App」，有三种实用方案：

- **方案 A（最省事，适合偶尔出门远控）**：
  需要远控家里的 Mac 时，临时在系统里切换到 **Tailscale 官方 iOS App**（TCP `47831` + UDP `47832` 全直连，延迟最低）。
- **方案 B（代理与回家双开共存，推荐给 Clash / Stash / Shadowrocket / Loon 用户）**：
  在家里的软路由（OpenWrt / OpenClash）、NAS 或 Mac 上开一个 **WireGuard**（或任意支持回内网的代理入口，如 VLESS / Trojan / Hysteria2），然后在 iOS 代理软件里配置一条回家策略组 `Home`：
  ```yaml
  # 以 Stash / Mihomo 语法为例（Shadowrocket / Loon 同理）
  proxies:
    - name: HomeWG
      type: wireguard
      server: your-home-ddns.example.com
      port: 51820
      ip: 10.66.66.2/32
      private-key: <CLIENT_PRIVATE_KEY>
      public-key: <SERVER_PUBLIC_KEY>
      udp: true # 开启 UDP 转发后即可使用 120Hz UDP 47832 指针；关闭也会自动回落 TCP 47831 WS

  rules:
    # 将家里 Mac 的内网 IP 或 Tailscale 网段分流到 HomeWG
    - IP-CIDR,192.168.1.50/32,HomeWG,no-resolve
    - IP-CIDR,100.64.0.0/10,HomeWG,no-resolve
  ```
  之后在 Lounge Remote 中填该地址，即可在不关闭日常代理的前提下随时连回家。
- **方案 C（Surge 用户）**：
  直接使用上面的 **Surge Ponte**，零自建服务器、零端口映射。

---

## 快速开始与从源码构建

### 环境要求
- **Mac 被控端**：macOS 13+（Apple Silicon 推荐）、Go `1.27+`、Bun、Xcode Command Line Tools
- **iOS / Mac Catalyst 主控端**：Xcode 15+、iOS `17.0+`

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

### 4. 开发与回归测试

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
| `⌘ Shift H` | 全局任意位置唤起并返回首页 |
| `⌘ H` | 暂停视频并退到顶部菜单栏托盘 |

---

## 项目结构

```text
.
├── main.go / controller.go / desktop.go   # Go 核心服务、窗口管理与影音启动器
├── remote.go / udp.go / usb_darwin.go     # HTTP/WS 控制服务、UDP 120Hz 指针与 usbmuxd 隧道
├── pointer_darwin.go / keyboard_darwin.go # 原生 CGEvent 指针平滑与键盘/剪贴板桥接
├── stream_darwin.go / stream/             # 60fps HEVC/AAC 串流、动态虚拟屏、隐私帘与唤醒恢复
├── p2p_darwin.go / p2p/                   # Apple AWDL Peer-to-Peer 桥接 Helper
├── osd_darwin.go / osd/                   # macOS 原生悬浮毛玻璃 HUD Helper
├── src/                                   # React + Vite 客厅大屏前端 & Web PWA 遥控器
├── ios/LivingRoomRemote/                  # 原生 SwiftUI iOS & Mac Catalyst 遥控客户端
└── scripts/                               # 构建安装、DMG 导出与全链路回归验收脚本
```

---

## License

本项目基于 [MIT License](LICENSE) 开源。
