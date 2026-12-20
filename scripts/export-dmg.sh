#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

OUT_DIR="${ROOT_DIR}/dist-dmg"
STAGE_ROOT="$(mktemp -d /tmp/lounge-dmg-stage.XXXXXX)"
trap 'rm -rf "${STAGE_ROOT}"' EXIT

mkdir -p "${OUT_DIR}"

echo "=================================================="
echo "📦 [1/2] Building Lounge Server (Mac 被控端 / 电视端)"
echo "=================================================="

APP_SRC="build/darwin-arm64/Living Room.app"
BUNDLE_ID="local.tvcontroller.livingroom"

bun run build

# Compile all 3 native Swift helpers into the app bundle BEFORE packaging DMG
if [ -f "osd/LivingRoomOSD.swift" ]; then
  echo "✨ Compiling LivingRoomOSD..."
  swiftc -O -framework AppKit -framework Carbon -framework SwiftUI -framework QuartzCore osd/LivingRoomOSD.swift -o "${APP_SRC}/Contents/MacOS/LivingRoomOSD"
fi
if [ -f "stream/LivingRoomStream.swift" ]; then
  echo "🎥 Compiling LivingRoomStream..."
  swiftc -O -framework AppKit -framework AVFoundation -framework IOKit -framework ScreenCaptureKit -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreGraphics stream/LivingRoomStream.swift -o "${APP_SRC}/Contents/MacOS/LivingRoomStream"
fi
if [ -f "p2p/LivingRoomP2P.swift" ]; then
  echo "📡 Compiling LivingRoomP2P..."
  swiftc -O -framework AppKit -framework Network p2p/LivingRoomP2P.swift -o "${APP_SRC}/Contents/MacOS/LivingRoomP2P"
fi

# Patch Info.plist for display name, Local Network, and Bonjour discovery
PLIST="${APP_SRC}/Contents/Info.plist"
if [ -f "${PLIST}" ]; then
  /usr/libexec/PlistBuddy -c "Delete :CFBundleDisplayName" "${PLIST}" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string Lounge" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Delete :NSLocalNetworkUsageDescription" "${PLIST}" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :NSLocalNetworkUsageDescription string Lounge 需要本地网络与隔空点对点（AWDL）权限，用于与手机及其他 Mac 直连控制。" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Delete :NSBonjourServices" "${PLIST}" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :NSBonjourServices array" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Add :NSBonjourServices:0 string _livingroom._tcp" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Add :NSBonjourServices:1 string _livingroom-p2p._tcp" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Delete :NSAppTransportSecurity" "${PLIST}" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity:NSAllowsArbitraryLoads bool true" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity:NSAllowsArbitraryLoadsInWebContent bool true" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Delete :NSAppSleepDisabled" "${PLIST}" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :NSAppSleepDisabled bool true" "${PLIST}"
fi

# Verify all 3 helpers exist inside the server bundle
for helper in LivingRoomOSD LivingRoomStream LivingRoomP2P; do
  if [ ! -x "${APP_SRC}/Contents/MacOS/${helper}" ]; then
    echo "❌ Missing required helper binary: ${helper}" >&2
    exit 1
  fi
done

# Stage server app with portable ad-hoc signature (works on any Apple Silicon Mac without local dev cert)
SERVER_STAGE="${STAGE_ROOT}/server"
mkdir -p "${SERVER_STAGE}"
ditto "${APP_SRC}" "${SERVER_STAGE}/Living Room.app"

# Remove build/ copy immediately so Spotlight never indexes a duplicate Living Room.app
rm -rf "${APP_SRC}"
rm -f build/darwin-arm64/*.dmg
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "${ROOT_DIR}/${APP_SRC}" 2>/dev/null || true

xattr -cr "${SERVER_STAGE}/Living Room.app"
codesign --force --deep --sign - --identifier "${BUNDLE_ID}" "${SERVER_STAGE}/Living Room.app"
codesign --verify --deep --strict "${SERVER_STAGE}/Living Room.app"

ln -s /Applications "${SERVER_STAGE}/Applications"
cat > "${SERVER_STAGE}/首次安装与权限说明.txt" <<'EOF'
Lounge（Mac 被控端 / 电视端）安装说明
====================================

1. 将「Living Room.app」拖入右侧的「Applications（应用程序）」文件夹。
2. 首次打开若 macOS 提示“无法验证开发者”：
   - 方法 A：打开「系统设置 → 隐私与安全性」，拉到最下方点「仍要打开」；
   - 方法 B：或在终端运行一次：
     xattr -dr com.apple.quarantine "/Applications/Living Room.app"
3. 打开后应用会自动弹出「设置与权限自检」面板，按提示开启 3 项系统权限即可全部生效：
   - 辅助功能（用于远程触控板指针、点击与实体键盘输入）
   - 录屏与系统录音（用于 60fps H.265 屏幕串流与音频投送）
   - 屏幕共享 5900 端口（仅远程解锁锁屏时需要，建议同时执行防回锁命令）
4. 打开顶部「连接与配对」二维码，在 iPhone 或另一台 Mac 的 Lounge Remote 中扫码或粘贴配对链接即可添加为新设备！
EOF

SERVER_DMG="${OUT_DIR}/Lounge-macOS-arm64.dmg"
rm -f "${SERVER_DMG}"
hdiutil create \
  -volname "Lounge" \
  -srcfolder "${SERVER_STAGE}" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "${SERVER_DMG}"

echo "✅ Exported Server DMG: ${SERVER_DMG}"

echo ""
echo "=================================================="
echo "🖥️  [2/2] Building Lounge Remote (Mac Catalyst 主控端)"
echo "=================================================="

CATALYST_DD="${STAGE_ROOT}/catalyst-dd"
xcodebuild \
  -project ios/LivingRoomRemote/LivingRoomRemote.xcodeproj \
  -scheme LivingRoomRemote \
  -configuration Release \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath "${CATALYST_DD}" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="-" \
  DEVELOPMENT_TEAM="" \
  build

REMOTE_BUILT="${CATALYST_DD}/Build/Products/Release-maccatalyst/LivingRoomRemote.app"
if [ ! -d "${REMOTE_BUILT}" ]; then
  echo "❌ Mac Catalyst build product not found at ${REMOTE_BUILT}" >&2
  exit 1
fi

REMOTE_STAGE="${STAGE_ROOT}/remote"
mkdir -p "${REMOTE_STAGE}"
ditto "${REMOTE_BUILT}" "${REMOTE_STAGE}/Lounge Remote.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "${REMOTE_BUILT}" 2>/dev/null || true

# Ensure portable ad-hoc bundle without machine-tied provisioning profile
rm -f "${REMOTE_STAGE}/Lounge Remote.app/Contents/embedded.provisionprofile"
REMOTE_PLIST="${REMOTE_STAGE}/Lounge Remote.app/Contents/Info.plist"
if [ -f "${REMOTE_PLIST}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName 'Lounge Remote'" "${REMOTE_PLIST}" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string 'Lounge Remote'" "${REMOTE_PLIST}"
fi

xattr -cr "${REMOTE_STAGE}/Lounge Remote.app"
codesign --force --deep --sign - "${REMOTE_STAGE}/Lounge Remote.app"
codesign --verify --deep --strict "${REMOTE_STAGE}/Lounge Remote.app"

ln -s /Applications "${REMOTE_STAGE}/Applications"
cat > "${REMOTE_STAGE}/使用说明.txt" <<'EOF'
Lounge Remote（Mac 远程主控端 · 支持 Mac A 控 Mac B）
====================================================

1. 将「Lounge Remote.app」拖入右侧的「Applications（应用程序）」文件夹。
2. 首次打开若 macOS 提示“无法验证开发者”，请在「系统设置 → 隐私与安全性」点「仍要打开」，
   或执行：xattr -dr com.apple.quarantine "/Applications/Lounge Remote.app"
3. 在被控端 Mac B 上安装并启动 Lounge（Living Room.app），复制配对链接
   （或局域网 Bonjour 自动发现 / 填写 Surge Ponte 地址 + 令牌）。
4. 连接后点击「进入控屏（实体键鼠）」，即可用 Mac A 的实体键盘、实体鼠标与触控板
   （悬停、单击/双击/三击、拖拽缩放窗口、右键、双指平滑滚动、⌘C/⌘V 等快捷键）直接控制 Mac B！
5. 支持多台 Mac 设备管理，点击顶部设备切换菜单即可在多台 Mac 之间一键切换。
EOF

REMOTE_DMG="${OUT_DIR}/Lounge-Remote-macOS-arm64.dmg"
rm -f "${REMOTE_DMG}"
hdiutil create \
  -volname "Lounge Remote" \
  -srcfolder "${REMOTE_STAGE}" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "${REMOTE_DMG}"

echo "✅ Exported Remote DMG: ${REMOTE_DMG}"
echo ""
ls -lh "${OUT_DIR}"
