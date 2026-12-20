#!/usr/bin/env bash
set -euo pipefail

APP_SRC="build/darwin-arm64/Living Room.app"
APP_DST="/Applications/Living Room.app"
BUNDLE_ID="local.tvcontroller.livingroom"
CERT_NAME="${LIVING_ROOM_SIGN_CERT:-Living Room Dev}"

bun run build

# Compile the native macOS floating frosted-glass HUD helper (floats over Chrome & AVKit FullScreen)
if [ -f "osd/LivingRoomOSD.swift" ]; then
  echo "✨ Compiling native floating OSD helper..."
  swiftc -O -framework AppKit -framework Carbon -framework SwiftUI -framework QuartzCore osd/LivingRoomOSD.swift -o "${APP_SRC}/Contents/MacOS/LivingRoomOSD"
fi

# Compile the native macOS ScreenCaptureKit + VideoToolbox 60fps H.265 + AAC screen streaming helper
if [ -f "stream/LivingRoomStream.swift" ]; then
  echo "🎥 Compiling native 60fps H.265 + AAC screen streamer..."
  swiftc -O -framework AppKit -framework AVFoundation -framework IOKit -framework ScreenCaptureKit -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreGraphics stream/LivingRoomStream.swift -o "${APP_SRC}/Contents/MacOS/LivingRoomStream"
fi

# Compile the native macOS Apple AWDL Peer-to-Peer (includePeerToPeer=true) bridge helper
if [ -f "p2p/LivingRoomP2P.swift" ]; then
  echo "📡 Compiling native AWDL Peer-to-Peer bridge..."
  swiftc -O -framework AppKit -framework Network p2p/LivingRoomP2P.swift -o "${APP_SRC}/Contents/MacOS/LivingRoomP2P"
fi

# Declare macOS Local Network & Bonjour services in Info.plist before signing
PLIST="${APP_SRC}/Contents/Info.plist"
if [ -f "${PLIST}" ]; then
  /usr/libexec/PlistBuddy -c "Delete :CFBundleDisplayName" "${PLIST}" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string Lounge" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Delete :NSLocalNetworkUsageDescription" "${PLIST}" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :NSLocalNetworkUsageDescription string Lounge 需要本地网络与隔空点对点（AWDL）权限，用于与 iPhone 直连控制。" "${PLIST}"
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

# If the user created a local Code Signing certificate in Keychain Access,
# sign with a stable designated requirement (Bundle ID + Cert CN) so macOS TCC
# preserves Accessibility permission across every rebuild.
if security find-identity -p codesigning | grep -Fq "\"${CERT_NAME}\""; then
  echo "🔐 Signing with local certificate: ${CERT_NAME}"
  REQ="designated => identifier \"${BUNDLE_ID}\" and certificate leaf[subject.CN] = \"${CERT_NAME}\""
  codesign --force --deep --sign "${CERT_NAME}" --identifier "${BUNDLE_ID}" -r="${REQ}" "${APP_SRC}"
  codesign --verify --deep --strict "${APP_SRC}"
  echo "✅ Signed with stable identity (${CERT_NAME})"
else
  echo "⚠️  未找到本地签名证书 \"${CERT_NAME}\"，本次继续使用临时 ad-hoc 签名。"
  echo "   按说明在「钥匙串访问」创建同名代码签名证书后，再运行 bun run install:app 即可永久保留辅助功能权限。"
fi

pkill -x "LivingRoomOSD" 2>/dev/null || true
pkill -x "LivingRoomStream" 2>/dev/null || true
pkill -x "LivingRoomP2P" 2>/dev/null || true
pkill -f "dns-sd -R Living Room" 2>/dev/null || true
pkill -x "Living Room" 2>/dev/null || true
sleep 0.4
rm -rf "${APP_DST}"
ditto "${APP_SRC}" "${APP_DST}"
rm -rf "${APP_SRC}"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$(pwd)/${APP_SRC}" 2>/dev/null || true
echo "🚀 Installed to ${APP_DST}"
open "${APP_DST}"
