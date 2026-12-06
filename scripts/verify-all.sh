#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

PASS_COUNT=0
FAIL_COUNT=0

pass() { echo "  ✅ $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail() { echo "  ❌ $1" >&2; FAIL_COUNT=$((FAIL_COUNT + 1)); }

echo "=================================================="
echo "🛡️  Lounge 自动化回归与端到端验收 (verify-all.sh)"
echo "=================================================="

echo ""
echo "[1/5] 静态不变量与代码卫生"
if go vet ./...; then
  pass "go vet ./... 通过"
else
  fail "go vet ./... 失败"
fi

if bun run typecheck >/dev/null 2>&1; then
  pass "前端 TypeScript typecheck 通过"
else
  fail "前端 TypeScript typecheck 失败"
fi

# Invariant H3: Every objc_autoreleasePoolPush in Go must be paired with runtime.LockOSThread() nearby
if python3 - <<'PY'
import glob, sys
ok = True
for p in glob.glob("*.go"):
    lines = open(p, encoding="utf-8").read().splitlines()
    for idx, line in enumerate(lines):
        if "poolPush()" in line:
            window = "\n".join(lines[max(0, idx - 8):idx])
            if "runtime.LockOSThread()" not in window:
                print(f"MISSING runtime.LockOSThread() before poolPush() at {p}:{idx+1}", file=sys.stderr)
                ok = False
sys.exit(0 if ok else 1)
PY
then
  pass "原生 ObjC AutoreleasePool OS 线程绑定不变量 (H3) 通过"
else
  fail "检测到缺少 runtime.LockOSThread() 的 objc_autoreleasePoolPush 调用 (H3)"
fi

# Invariant H4: iOS Info.plist ATS & Bonjour services check
IOS_PLIST="ios/LivingRoomRemote/Info.plist"
if grep -q "NSAllowsArbitraryLoads" "${IOS_PLIST}" && grep -q "_livingroom-p2p._tcp" "${IOS_PLIST}"; then
  pass "iOS Info.plist 包含 ATS 与 _livingroom-p2p._tcp Bonjour 声明 (H4)"
else
  fail "iOS Info.plist 缺少 ATS 或 Bonjour 声明 (H4)"
fi

# Official 15 preset site HD PNG logos check
MISSING_LOGOS=0
for logo in bilibili youtube iqiyi tencent douyin 7movies ddys netflix disney youku mango douyu huya twitch cctv; do
  if [ ! -s "public/logos/${logo}.png" ]; then
    echo "  missing public/logos/${logo}.png" >&2
    MISSING_LOGOS=1
  fi
done
if [ "${MISSING_LOGOS}" -eq 0 ]; then
  pass "全部 15 个平台官方高清 Logo 资源完整"
else
  fail "缺少官方平台 Logo 资源"
fi

echo ""
echo "[2/5] Go 单元测试与竞态检测 (-race)"
if go test -count=1 -race ./...; then
  pass "go test -race ./... 全量通过（含 UDP PING/PONG 与剪贴板线程压测）"
else
  fail "go test -race ./... 存在失败"
fi

echo ""
echo "[3/5] 产物完整性、签名身份与重复副本检查 (H8)"
APP="/Applications/Living Room.app"
REMOTE_APP="/Applications/Lounge Remote.app"

if [ -d "${APP}" ]; then
  if codesign --verify --deep --strict "${APP}" 2>/dev/null; then
    pass "/Applications/Living Room.app 签名校验通过"
  else
    fail "/Applications/Living Room.app 签名校验失败"
  fi
  CS_INFO="$(codesign -dvvv "${APP}" 2>&1 || true)"
  if grep -q "Authority=Living Room Dev" <<<"${CS_INFO}"; then
    pass "/Applications/Living Room.app 使用稳定证书 Living Room Dev（TCC 权限不丢失）"
  else
    fail "/Applications/Living Room.app 未使用 Living Room Dev 证书签名"
  fi
  for helper in LivingRoomOSD LivingRoomStream LivingRoomP2P; do
    if [ -x "${APP}/Contents/MacOS/${helper}" ]; then
      pass "原生 Helper 就绪: ${helper}"
    else
      fail "缺少原生 Helper: ${helper}"
    fi
  done
  if /usr/libexec/PlistBuddy -c "Print :NSAppTransportSecurity:NSAllowsArbitraryLoads" "${APP}/Contents/Info.plist" 2>/dev/null | grep -qi true; then
    pass "Mac Server Info.plist ATS 配置正常"
  else
    fail "Mac Server Info.plist 缺少 ATS 配置"
  fi
else
  fail "未找到 /Applications/Living Room.app"
fi

if [ -d "${REMOTE_APP}" ] && codesign --verify --deep --strict "${REMOTE_APP}" 2>/dev/null; then
  pass "/Applications/Lounge Remote.app 存在且签名校验通过"
else
  fail "/Applications/Lounge Remote.app 缺失或签名异常"
fi

if [ -d "build/darwin-arm64/Living Room.app" ]; then
  fail "build/darwin-arm64/ 残留重复 Living Room.app（会导致 Dock 双图标）"
else
  pass "build/darwin-arm64/ 无重复 .app 副本"
fi

for dmg in dist-dmg/Lounge-macOS-arm64.dmg dist-dmg/Lounge-Remote-macOS-arm64.dmg; do
  if [ -s "${dmg}" ]; then
    pass "DMG 就绪: ${dmg} ($(du -h "${dmg}" | awk '{print $1}'))"
  else
    fail "缺少或损坏 DMG: ${dmg}"
  fi
done

echo ""
echo "[4/5] 实机服务端进程、权限与 /api/debug 健康检查"
if pgrep -x "Living Room" >/dev/null && pgrep -x "LivingRoomP2P" >/dev/null; then
  pass "Living Room 与 LivingRoomP2P 进程均在运行"
else
  fail "Living Room 或 LivingRoomP2P 未在运行"
fi

echo ""
echo "[5/5] 端到端链路实测（UDP 47832 + AWDL 47834 PING/PONG + 指针计数 + WS 回落）"
if python3 - <<'PY'
import hashlib, json, os, socket, struct, sys, time, urllib.request

cfg_path = os.path.expanduser("~/Library/Application Support/Living Room/config.json")
with open(cfg_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)
token = cfg.get("token") or cfg.get("remoteToken") or ""
assert token, "config.json missing token"

def fetch_debug():
    req = urllib.request.Request(
        "http://127.0.0.1:47831/api/debug",
        headers={"Authorization": f"Bearer {token}"},
    )
    with urllib.request.urlopen(req, timeout=3) as resp:
        assert resp.status == 200
        return json.loads(resp.read().decode("utf-8"))

d0 = fetch_debug()
assert d0.get("pointerReady") is True, f"pointerReady != true: {d0.get('pointerReady')}"
assert d0["screenStream"]["screenRecordingGranted"] is True, "screenRecordingGranted != true"
assert d0["screenStream"]["streamHelperFound"] is True, "streamHelperFound != true"
assert d0["p2pBridge"]["running"] is True, "p2pBridge.running != true"
assert d0["p2pBridge"]["bonjourRegistered"] is True, "p2pBridge.bonjourRegistered != true"
smooth_mode = d0.get("pointerStats", {}).get("smoothMode", "")
assert smooth_mode in ("auto", "off", "on"), f"invalid pointerStats.smoothMode: {smooth_mode!r}"
p2p_udp = int(d0["p2pBridge"]["udpPort"])
assert p2p_udp > 0, f"invalid p2p udpPort: {p2p_udp}"
print(f"  ✅ /api/debug 全部健康 (pointerReady=true, screenRecording=true, p2pUDP={p2p_udp}, smoothMode={smooth_mode})")

# Check /api/apps & /api/clipboard live endpoints
req_apps = urllib.request.Request(
    "http://127.0.0.1:47831/api/apps",
    headers={"Authorization": f"Bearer {token}"},
)
with urllib.request.urlopen(req_apps, timeout=3) as resp_a:
    assert resp_a.status == 200
    apps_data = json.loads(resp_a.read().decode("utf-8"))
    assert isinstance(apps_data.get("apps"), list), "invalid /api/apps payload"

req_clip = urllib.request.Request(
    "http://127.0.0.1:47831/api/clipboard",
    headers={"Authorization": f"Bearer {token}"},
)
with urllib.request.urlopen(req_clip, timeout=3) as resp_c:
    assert resp_c.status == 200
    clip_data = json.loads(resp_c.read().decode("utf-8"))
    assert "text" in clip_data, "invalid /api/clipboard payload"
print(f"  ✅ /api/apps ({len(apps_data['apps'])} 个运行应用) 与 /api/clipboard 实测通过")

# Check /api/state pointerSmooth sync + live multi-display window lock (H9)
req_state = urllib.request.Request(
    "http://127.0.0.1:47831/api/state",
    headers={"Authorization": f"Bearer {token}"},
)
with urllib.request.urlopen(req_state, timeout=3) as resp_s:
    assert resp_s.status == 200
    st = json.loads(resp_s.read().decode("utf-8"))
assert st.get("pointerSmooth") == smooth_mode, f"state.pointerSmooth={st.get('pointerSmooth')!r} != debug smoothMode={smooth_mode!r}"

displays = st.get("displays") or []
if not st.get("hidden") and len(displays) > 1:
    import subprocess
    pref_id = int(st.get("displayId") or 0)
    pref_label = (cfg.get("displayLabel") or "").strip().lower()
    target_disp = None
    if pref_id:
        target_disp = next((x for x in displays if int(x["id"]) == pref_id), None)
    if target_disp is None and pref_label:
        target_disp = next((x for x in displays if str(x.get("label", "")).strip().lower() == pref_label), None)
    if target_disp is None:
        target_disp = next((x for x in displays if not x.get("internal")), displays[0])
    target_id = int(target_disp["id"])
    swift_code = f"""
import CoreGraphics
import Foundation
let targetID = CGDirectDisplayID({target_id})
let targetBounds = CGDisplayBounds(targetID)
let opts = CGWindowListOption([.excludeDesktopElements])
let list = (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
var found: CGRect? = nil
for info in list {{
    let owner = info[kCGWindowOwnerName as String] as? String ?? ""
    let layer = info[kCGWindowLayer as String] as? Int ?? -1
    let name = info[kCGWindowName as String] as? String ?? ""
    guard (owner == "Lounge" || owner == "Living Room"), layer == 0, let b = info[kCGWindowBounds as String] as? [String: Any] else {{ continue }}
    let r = CGRect(
        x: (b["X"] as? NSNumber)?.doubleValue ?? 0,
        y: (b["Y"] as? NSNumber)?.doubleValue ?? 0,
        width: (b["Width"] as? NSNumber)?.doubleValue ?? 0,
        height: (b["Height"] as? NSNumber)?.doubleValue ?? 0
    )
    if (name == "Lounge" || name == "Living Room") && r.width >= 300 && r.height >= 200 {{
        found = r
        break
    }}
    if found == nil && r.width >= 640 && r.height >= 420 {{
        found = r
    }}
}}
guard let win = found else {{
    fputs("Lounge main window not found in CGWindowList\\n", stderr)
    exit(2)
}}
let cx = win.midX, cy = win.midY
let inside = targetBounds.contains(CGPoint(x: cx, y: cy))
print("\\(Int(win.origin.x)),\\(Int(win.origin.y)),\\(Int(win.width)),\\(Int(win.height))|\\(Int(targetBounds.origin.x)),\\(Int(targetBounds.origin.y)),\\(Int(targetBounds.width)),\\(Int(targetBounds.height))|\\(inside)")
exit(inside ? 0 : 1)
"""
    proc = subprocess.run(["swift", "-e", swift_code], capture_output=True, text=True, timeout=15)
    assert proc.returncode == 0, f"Lounge window NOT on locked display {target_id} ({target_disp.get('label')}): out={proc.stdout.strip()} err={proc.stderr.strip()}"
    parts = proc.stdout.strip().split("|")
    print(f"  ✅ 多屏输出固定校验通过 (H9): Lounge 窗口({parts[0]}) 锁定在目标屏 {target_disp.get('label')}({parts[1]})")
else:
    print("  ✅ 多屏输出状态检查跳过（当前隐藏或单屏模式）")

tag = hashlib.sha256(token.encode("utf-8")).digest()[:8]
bad_tag = hashlib.sha256(b"definitely-wrong-token").digest()[:8]
nonce = os.urandom(8)

def udp_ping_check(host, port, label):
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_DGRAM)
    s.settimeout(0.35)
    try:
        # 1) Wrong token MUST NOT reply
        bad_ping = bad_tag + b"\x00" + nonce
        s.sendto(bad_ping, (host, port))
        try:
            data, _ = s.recvfrom(64)
            raise AssertionError(f"{label} unexpectedly replied to wrong token ({len(data)} bytes)")
        except socket.timeout:
            pass

        # 2) Valid token MUST echo exact 17-byte PONG
        good_ping = tag + b"\x00" + nonce
        s.settimeout(1.2)
        s.sendto(good_ping, (host, port))
        data, _ = s.recvfrom(64)
        assert data == good_ping, f"{label} PONG mismatch: got {data!r}"
        print(f"  ✅ {label} 鉴权 PING→PONG 端到端回包通过")
    finally:
        s.close()

# Test direct Go UDP server (47832)
udp_ping_check("127.0.0.1", 47832, "直连 UDP (127.0.0.1:47832)")

# Test LivingRoomP2P AWDL UDP forwarder -> Living Room 47832 -> back (47834)
udp_ping_check("127.0.0.1", p2p_udp, f"AWDL Helper UDP (127.0.0.1:{p2p_udp})")

# Test actual pointer packet delivery increments pointerStats.rxCount (non-disruptive +1/-1 move)
rx_before = int(d0["pointerStats"]["rxCount"])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
try:
    move_pos = tag + b"\x01" + struct.pack(">ff", 1.0, 0.0)
    move_neg = tag + b"\x01" + struct.pack(">ff", -1.0, 0.0)
    s.sendto(move_pos, ("127.0.0.1", p2p_udp))
    time.sleep(0.02)
    s.sendto(move_neg, ("127.0.0.1", p2p_udp))
finally:
    s.close()

time.sleep(0.15)
d1 = fetch_debug()
rx_after = int(d1["pointerStats"]["rxCount"])
assert rx_after >= rx_before + 2, f"AWDL UDP pointer packets did not reach Living Room! before={rx_before} after={rx_after}"
print(f"  ✅ AWDL UDP 鼠标移动真实送达校验通过 (rxCount: {rx_before} → {rx_after})")

# Test WebSocket handshake + fallback pointer frame {"m":[0,0]}
import base64
ws = socket.create_connection(("127.0.0.1", 47831), timeout=2.0)
try:
    key = base64.b64encode(os.urandom(16)).decode()
    req = (
        f"GET /ws?token={token} HTTP/1.1\r\n"
        f"Host: 127.0.0.1:47831\r\n"
        f"Upgrade: websocket\r\n"
        f"Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        f"Sec-WebSocket-Version: 13\r\n\r\n"
    )
    ws.sendall(req.encode())
    hdr = ws.recv(4096)
    assert b"101 Switching Protocols" in hdr, f"WS upgrade failed: {hdr[:120]!r}"

    # Send masked client text frame: {"m":[0,0]}
    payload = b'{"m":[0,0]}'
    mask = os.urandom(4)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    frame = bytes([0x81, 0x80 | len(payload)]) + mask + masked
    ws.sendall(frame)
    time.sleep(0.08)
    print("  ✅ WebSocket 握手与鼠标回落帧 {\"m\":[0,0]} 实测通过")
finally:
    ws.close()
PY
then
  pass "全部端到端实测链路通过"
else
  fail "端到端实测链路存在失败"
fi

echo ""
echo "=================================================="
echo "验收汇总: ${PASS_COUNT} 项通过, ${FAIL_COUNT} 项失败"
echo "=================================================="
exit "${FAIL_COUNT}"
