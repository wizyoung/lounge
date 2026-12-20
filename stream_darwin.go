//go:build darwin

package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ebitengine/purego"
	"github.com/gorilla/websocket"
)

var screenCapPerm struct {
	once      sync.Once
	preflight func() bool
	request   func() bool
}

func loadScreenCapPerm() {
	screenCapPerm.once.Do(func() {
		cg, err := purego.Dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		if addr, err := purego.Dlsym(cg, "CGPreflightScreenCaptureAccess"); err == nil {
			purego.RegisterFunc(&screenCapPerm.preflight, addr)
		}
		if addr, err := purego.Dlsym(cg, "CGRequestScreenCaptureAccess"); err == nil {
			purego.RegisterFunc(&screenCapPerm.request, addr)
		}
	})
}

func screenRecordingGranted() bool {
	loadScreenCapPerm()
	if screenCapPerm.preflight == nil {
		return true
	}
	return screenCapPerm.preflight()
}

func requestScreenRecordingAccess() {
	loadScreenCapPerm()
	if screenCapPerm.request != nil {
		go screenCapPerm.request()
	}
}

// Refcounted safe Mac + HDMI TV mute for "声音投到手机（电脑/电视全静音，仅手机发声）".
// - Standard output (Mac speakers / AirPods / headphones): mutes the device directly.
// - HDMI / DisplayPort passthrough TV (no CoreAudio mute control): mutes the Built-In Mac speaker
//   FIRST (0ms leak), then temporarily switches macOS Default Output away from HDMI so BOTH the TV
//   and Mac speaker stay 100% silent while ScreenCaptureKit captures full-volume system audio.
// Guarantees original output device, mute state, and volume are ALWAYS restored on stop/disconnect!
var privateAudioMute struct {
	mu                 sync.Mutex
	refCount           int
	savedVol           int
	savedMuted         bool
	switchedOutput     bool
	savedOutputDevID   uint32
	savedSysOutputID   uint32
	switchedSysOutput  bool
	muteTargetDevID    uint32
	savedTargetMuted   bool
}

func acquireMacPrivateMute(controller *Controller) {
	privateAudioMute.mu.Lock()
	defer privateAudioMute.mu.Unlock()
	if privateAudioMute.refCount == 0 {
		vol, muted := readSystemVolumeFresh()
		privateAudioMute.savedVol = vol
		privateAudioMute.savedMuted = muted
		privateAudioMute.switchedOutput = false
		privateAudioMute.savedOutputDevID = 0
		privateAudioMute.savedSysOutputID = 0
		privateAudioMute.switchedSysOutput = false
		privateAudioMute.muteTargetDevID = 0
		privateAudioMute.savedTargetMuted = false

		origDev, hasOrig := defaultOutputDeviceID()
		if applied, passthrough := coreAudioSetVolume(vol, true); applied {
			// Standard software-controlled output muted cleanly in <0.1ms
		} else if passthrough && hasOrig {
			// HDMI / DP passthrough TV has no CoreAudio mute control:
			// mute Built-In speaker FIRST (zero audio leak), then route default output to it so TV goes 100% silent!
			if targetDev, ok := coreAudioFindMuteableOutputDevice(origDev); ok {
				origTargetMuted, _ := coreAudioDeviceGetMute(targetDev)
				if !origTargetMuted {
					_ = coreAudioDeviceSetMute(targetDev, true)
				}
				if coreAudioSetDefaultOutput(targetDev) {
					privateAudioMute.switchedOutput = true
					privateAudioMute.savedOutputDevID = origDev
					privateAudioMute.muteTargetDevID = targetDev
					privateAudioMute.savedTargetMuted = origTargetMuted
					if sysDev, okSys := defaultSystemOutputDeviceID(); okSys && sysDev == origDev {
						if coreAudioSetDefaultSystemOutput(targetDev) {
							privateAudioMute.switchedSysOutput = true
							privateAudioMute.savedSysOutputID = sysDev
						}
					}
				} else if !origTargetMuted {
					_ = coreAudioDeviceSetMute(targetDev, false)
				}
			}
		} else if !muted {
			_ = applySystemVolume("volume-mute", "")
		}
		if controller != nil {
			controller.UpdateRuntime(func(s *State) {
				s.Volume = vol
				s.Muted = true
			})
		}
	}
	privateAudioMute.refCount++
}

func releaseMacPrivateMute(controller *Controller) {
	privateAudioMute.mu.Lock()
	defer privateAudioMute.mu.Unlock()
	if privateAudioMute.refCount <= 0 {
		return
	}
	privateAudioMute.refCount--
	if privateAudioMute.refCount > 0 {
		return
	}
	restorePrivateAudioMuteLocked(controller)
}

func forceReleaseMacPrivateMute(controller *Controller) {
	privateAudioMute.mu.Lock()
	defer privateAudioMute.mu.Unlock()
	if privateAudioMute.refCount <= 0 {
		return
	}
	privateAudioMute.refCount = 0
	restorePrivateAudioMuteLocked(controller)
}

func restorePrivateAudioMuteLocked(controller *Controller) {
	if privateAudioMute.switchedOutput {
		origDev := privateAudioMute.savedOutputDevID
		targetDev := privateAudioMute.muteTargetDevID
		origTargetMuted := privateAudioMute.savedTargetMuted
		if origDev != 0 && coreAudioDeviceAlive(origDev) {
			_ = coreAudioSetDefaultOutput(origDev)
			if privateAudioMute.switchedSysOutput && privateAudioMute.savedSysOutputID != 0 {
				_ = coreAudioSetDefaultSystemOutput(privateAudioMute.savedSysOutputID)
			}
		}
		// Restore Built-In speaker mute AFTER switching back to HDMI (zero sound leak!)
		if targetDev != 0 && !origTargetMuted {
			_ = coreAudioDeviceSetMute(targetDev, false)
		}
		privateAudioMute.switchedOutput = false
		privateAudioMute.savedOutputDevID = 0
		privateAudioMute.savedSysOutputID = 0
		privateAudioMute.switchedSysOutput = false
		privateAudioMute.muteTargetDevID = 0
		privateAudioMute.savedTargetMuted = false
		if controller != nil {
			vol, muted := readSystemVolumeFresh()
			controller.UpdateRuntime(func(s *State) {
				s.Volume = vol
				s.Muted = muted
			})
		}
		return
	}

	if !privateAudioMute.savedMuted {
		vol := privateAudioMute.savedVol
		if applied, passthrough := coreAudioSetVolume(vol, false); !applied && !passthrough {
			_ = applySystemVolume("volume-mute", "")
		}
		if controller != nil {
			controller.UpdateRuntime(func(s *State) {
				s.Volume = vol
				s.Muted = false
			})
		}
	}
}

func findStreamHelperPath() string {
	if exe, err := os.Executable(); err == nil {
		sibling := filepath.Join(filepath.Dir(exe), "LivingRoomStream")
		if info, err := os.Stat(sibling); err == nil && !info.IsDir() {
			return sibling
		}
	}
	candidates := []string{
		"stream/LivingRoomStream",
		"build/darwin-arm64/Living Room.app/Contents/MacOS/LivingRoomStream",
		"/Applications/Living Room.app/Contents/MacOS/LivingRoomStream",
	}
	for _, p := range candidates {
		if info, err := os.Stat(p); err == nil && !info.IsDir() {
			return p
		}
	}
	return ""
}

var screenWSUpgrader = websocket.Upgrader{
	ReadBufferSize:  4096,
	WriteBufferSize: 131072,
	CheckOrigin:     func(r *http.Request) bool { return true },
}

// Serializes non-audio screen stream ownership and virtual-display transitions so an
// overlapping disconnect or rapid virtual OFF->ON toggle never clobbers the live stream.
var screenStreamState struct {
	mu                 sync.Mutex
	activeGen          uint64
	virtualEpoch       uint64
	lastConfigSeq      uint64
	wantVirtual        bool
	explicitVirtualOff bool
	closing            bool
}

func restoreMovedVirtualWindowsIfEpoch(epoch uint64) {
	screenStreamState.mu.Lock()
	defer screenStreamState.mu.Unlock()
	if screenStreamState.virtualEpoch != epoch || screenStreamState.wantVirtual {
		return
	}
	restoreMovedVirtualWindows()
}

var audioWSUpgrader = websocket.Upgrader{
	ReadBufferSize:  4096,
	WriteBufferSize: 32768,
	CheckOrigin:     func(r *http.Request) bool { return true },
}

// Paired dedicated TCP/WebSocket lane for 48kHz AAC audio so 340-byte audio frames
// NEVER suffer TCP head-of-line blocking behind 60fps H.265 keyframes on /ws/screen!
type dedicatedAudioLane struct {
	ch     chan []byte
	active atomic.Bool
	done   chan struct{}
}

var audioLaneRegistry struct {
	mu    sync.Mutex
	lanes map[string]*dedicatedAudioLane
}

func registerAudioLane(sid string, done chan struct{}) *dedicatedAudioLane {
	if sid == "" {
		return nil
	}
	lane := &dedicatedAudioLane{
		ch:   make(chan []byte, 64),
		done: done,
	}
	audioLaneRegistry.mu.Lock()
	if audioLaneRegistry.lanes == nil {
		audioLaneRegistry.lanes = make(map[string]*dedicatedAudioLane)
	}
	audioLaneRegistry.lanes[sid] = lane
	audioLaneRegistry.mu.Unlock()
	return lane
}

func unregisterAudioLane(sid string, lane *dedicatedAudioLane) {
	if sid == "" || lane == nil {
		return
	}
	lane.active.Store(false)
	audioLaneRegistry.mu.Lock()
	if cur, ok := audioLaneRegistry.lanes[sid]; ok && cur == lane {
		delete(audioLaneRegistry.lanes, sid)
	}
	audioLaneRegistry.mu.Unlock()
}

func lookupAudioLane(sid string) *dedicatedAudioLane {
	audioLaneRegistry.mu.Lock()
	defer audioLaneRegistry.mu.Unlock()
	if audioLaneRegistry.lanes == nil {
		return nil
	}
	return audioLaneRegistry.lanes[sid]
}

// handleAudioWS serves the dedicated low-latency audio WebSocket paired with /ws/screen?sid=<id>.
// Works seamlessly over USB, AWDL P2P, LAN Wi-Fi, and Surge Ponte with independent TCP_NODELAY framing.
func (rs *RemoteServer) handleAudioWS(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if token == "" {
		token = strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	}
	if !rs.validToken(token) {
		http.Error(w, "配对码已过期，请重新扫描电视上的二维码", http.StatusUnauthorized)
		return
	}
	sid := strings.TrimSpace(r.URL.Query().Get("sid"))
	if sid == "" {
		http.Error(w, "缺少音频会话标识", http.StatusBadRequest)
		return
	}

	conn, err := audioWSUpgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer conn.Close()
	if tcpConn, ok := conn.UnderlyingConn().(*net.TCPConn); ok {
		_ = tcpConn.SetNoDelay(true)
		_ = tcpConn.SetWriteBuffer(64 * 1024)
	}

	// Wait up to 4s for the sibling /ws/screen session to finish upgrading
	var lane *dedicatedAudioLane
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if l := lookupAudioLane(sid); l != nil {
			lane = l
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if lane == nil {
		return
	}

	// Flush any stale packets before attaching so audio starts strictly live
	for {
		select {
		case <-lane.ch:
		default:
			goto drained
		}
	}
drained:
	lane.active.Store(true)
	defer lane.active.Store(false)

	clientClosed := make(chan struct{})
	go func() {
		defer close(clientClosed)
		conn.SetReadLimit(4096)
		_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
		conn.SetPongHandler(func(string) error {
			_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
			return nil
		})
		for {
			if _, _, err := conn.ReadMessage(); err != nil {
				return
			}
			_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
		}
	}()

	pingTicker := time.NewTicker(12 * time.Second)
	defer pingTicker.Stop()

	for {
		select {
		case <-lane.done:
			return
		case <-clientClosed:
			return
		case <-pingTicker.C:
			_ = conn.SetWriteDeadline(time.Now().Add(8 * time.Second))
			if err := conn.WriteMessage(websocket.PingMessage, nil); err != nil {
				return
			}
		case payload := <-lane.ch:
			_ = conn.SetWriteDeadline(time.Now().Add(8 * time.Second))
			if err := conn.WriteMessage(websocket.BinaryMessage, payload); err != nil {
				return
			}
		}
	}
}

func makeStreamErrorFrame(code, message string) []byte {
	body, _ := json.Marshal(map[string]any{
		"type":    "error",
		"code":    code,
		"message": message,
	})
	out := make([]byte, 1+len(body))
	out[0] = 0x01
	copy(out[1:], body)
	return out
}

func (rs *RemoteServer) handleScreenWS(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if token == "" {
		token = strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	}
	if !rs.validToken(token) {
		http.Error(w, "配对码已过期，请重新扫描电视上的二维码", http.StatusUnauthorized)
		return
	}

	conn, err := screenWSUpgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer conn.Close()
	tcpConn, isTCP := conn.UnderlyingConn().(*net.TCPConn)
	if isTCP {
		_ = tcpConn.SetNoDelay(true)
	}

	q := r.URL.Query()
	sid := strings.TrimSpace(q.Get("sid"))
	audioOnly := q.Get("audioOnly") == "1" || strings.EqualFold(q.Get("audioOnly"), "true")
	audioEnabled := audioOnly || q.Get("audio") == "1" || strings.EqualFold(q.Get("audio"), "true")
	muteMac := q.Get("muteMac") != "0" && !strings.EqualFold(q.Get("muteMac"), "false")
	privacyEnabled := !audioOnly && (q.Get("privacy") == "1" || strings.EqualFold(q.Get("privacy"), "true"))
	hideCursorEnabled := !audioOnly && (q.Get("hideCursor") == "1" || strings.EqualFold(q.Get("hideCursor"), "true"))
	virtualEnabled := !audioOnly && (q.Get("virtual") == "1" || strings.EqualFold(q.Get("virtual"), "true"))
	virtualW := parseIntClamp(q.Get("vw"), 540, 320, 2560)
	virtualH := parseIntClamp(q.Get("vh"), 1080, 320, 2560)
	virtualScale := parseIntClamp(q.Get("vs"), 2, 1, 2)

	if !audioOnly && isMacScreenLocked() {
		_ = conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
		_ = conn.WriteMessage(websocket.BinaryMessage, makeStreamErrorFrame(
			"screen_locked",
			"Mac 当前处于锁屏状态，请先使用面容 ID 解锁后即可实时查看桌面画面。",
		))
		return
	}

	helperPath := findStreamHelperPath()
	if helperPath == "" {
		_ = conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
		_ = conn.WriteMessage(websocket.BinaryMessage, makeStreamErrorFrame(
			"helper_missing",
			"未找到屏幕共享编码组件 LivingRoomStream，请重新安装 Mac 端应用。",
		))
		return
	}

	if !screenRecordingGranted() {
		requestScreenRecordingAccess()
		_ = conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
		_ = conn.WriteMessage(websocket.BinaryMessage, makeStreamErrorFrame(
			"permission_denied",
			"请在 Mac「系统设置 → 隐私与安全性 → 录屏与系统录音」中勾选 Living Room，然后点重新连接。",
		))
		return
	}

	displayID := parseIntClamp(q.Get("display"), 0, 0, 1<<31-1)
	maxWidth := (parseIntClamp(q.Get("maxWidth"), 1920, 640, 3840) / 2) * 2
	fps := parseIntClamp(q.Get("fps"), 60, 15, 60)
	bitrate := parseIntClamp(q.Get("bitrate"), 4500000, 500000, 25000000)
	if virtualEnabled && maxWidth >= 1920 && bitrate >= 4500000 && bitrate < 9000000 {
		bitrate = 9000000
	}

	// Scale kernel TCP send buffer by target bitrate (256KB..512KB): prevents multi-MB macOS
	// bufferbloat while leaving ample headroom for 2K60 (8.5Mbps) IDR frames + WAN RTT.
	if isTCP {
		_ = tcpConn.SetWriteBuffer(clampInt(bitrate/24, 256*1024, 512*1024))
	}

	args := []string{
		"--display", strconv.Itoa(displayID),
		"--max-width", strconv.Itoa(maxWidth),
		"--fps", strconv.Itoa(fps),
		"--bitrate", strconv.Itoa(bitrate),
	}
	if audioOnly {
		args = append(args, "--audio-only")
	} else if audioEnabled {
		args = append(args, "--audio")
	}
	if privacyEnabled {
		args = append(args, "--privacy")
	}
	if hideCursorEnabled {
		args = append(args, "--hide-cursor")
	}
	if virtualEnabled {
		args = append(args,
			"--virtual-display",
			"--virtual-width", strconv.Itoa(virtualW),
			"--virtual-height", strconv.Itoa(virtualH),
			"--virtual-scale", strconv.Itoa(virtualScale),
		)
	}

	// Acquire Mac/HDMI-TV mute BEFORE starting LivingRoomStream so SCStream binds directly
	// to the silent muted output route with 0ms of TV sound leak!
	var muteMu sync.Mutex
	holdsMute := false
	setHoldsMute := func(want bool) {
		muteMu.Lock()
		defer muteMu.Unlock()
		if want && !holdsMute {
			holdsMute = true
			acquireMacPrivateMute(rs.controller)
		} else if !want && holdsMute {
			holdsMute = false
			releaseMacPrivateMute(rs.controller)
		}
	}
	defer setHoldsMute(false)
	if audioEnabled && muteMac {
		setHoldsMute(true)
	}

	cmd := exec.Command(helperPath, args...)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		_ = conn.WriteMessage(websocket.BinaryMessage, makeStreamErrorFrame("spawn_failed", err.Error()))
		return
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = conn.WriteMessage(websocket.BinaryMessage, makeStreamErrorFrame("spawn_failed", err.Error()))
		return
	}
	if err := cmd.Start(); err != nil {
		_ = conn.WriteMessage(websocket.BinaryMessage, makeStreamErrorFrame("spawn_failed", err.Error()))
		return
	}

	var stdinMu sync.Mutex
	sendHelperCmd := func(raw []byte) {
		stdinMu.Lock()
		defer stdinMu.Unlock()
		_, _ = stdin.Write(raw)
		if len(raw) == 0 || raw[len(raw)-1] != '\n' {
			_, _ = stdin.Write([]byte{'\n'})
		}
	}

	done := make(chan struct{})
	var myLastConfigSeq atomic.Uint64
	var myStreamGen uint64
	if !audioOnly {
		screenStreamState.mu.Lock()
		screenStreamState.activeGen++
		myStreamGen = screenStreamState.activeGen
		screenStreamState.closing = false
		screenStreamState.wantVirtual = virtualEnabled
		screenStreamState.explicitVirtualOff = !virtualEnabled
		screenStreamState.lastConfigSeq = 0
		if virtualEnabled {
			screenStreamState.virtualEpoch++
		} else {
			setActiveVirtualDisplayForFollow(0)
		}
		screenStreamState.mu.Unlock()
	}
	var audioLane *dedicatedAudioLane
	if !audioOnly && sid != "" {
		audioLane = registerAudioLane(sid, done)
		defer unregisterAudioLane(sid, audioLane)
	}
	var closeOnce sync.Once
	shutdown := func() {
		closeOnce.Do(func() {
			close(done)
			setHoldsMute(false)
			var shutdownEpoch uint64
			if !audioOnly {
				screenStreamState.mu.Lock()
				if screenStreamState.activeGen == myStreamGen {
					screenStreamState.closing = true
					screenStreamState.wantVirtual = false
					screenStreamState.explicitVirtualOff = true
					screenStreamState.virtualEpoch++
					shutdownEpoch = screenStreamState.virtualEpoch
					setActiveVirtualDisplayForFollow(0)
					clearLockedPointerDisplay()
				} else if !screenStreamState.wantVirtual {
					// A newer stream took over on a physical display: still restore any windows
					// previously moved onto this stream's virtual display once our helper exits.
					shutdownEpoch = screenStreamState.virtualEpoch
				}
				screenStreamState.mu.Unlock()
			}
			stdinMu.Lock()
			_, _ = stdin.Write([]byte("{\"cmd\":\"stop\"}\n"))
			_ = stdin.Close()
			stdinMu.Unlock()
			go func(epoch uint64) {
				// Allow 1200ms so Privacy Curtain can safely lock Mac screen before restoring display gamma.
				timer := time.AfterFunc(1200*time.Millisecond, func() {
					if cmd.Process != nil {
						_ = cmd.Process.Kill()
					}
				})
				_ = cmd.Wait()
				timer.Stop()
				if epoch != 0 {
					// Wait briefly for macOS WindowServer to finish virtual display removal before restoring window frames.
					time.Sleep(260 * time.Millisecond)
					restoreMovedVirtualWindowsIfEpoch(epoch)
				}
			}(shutdownEpoch)
		})
	}
	defer shutdown()

	// 4-lane strict-priority outbound queues:
	//   ctrlCh   (0x01/0x02/0x04): highest priority, never dropped
	//   cursorCh (0x01 cursor):    coalesced 1-slot latest cursor shape (never blocks stdout or ctrlCh)
	//   audioCh  (0x05):           strictly prioritized ahead of video; NEVER dropped by video keyframes!
	//   videoCh  (0x03):           bounded low-latency queue with AIMD congestion control
	ctrlCh := make(chan []byte, 24)
	cursorCh := make(chan []byte, 1)
	audioCh := make(chan []byte, 48)
	videoCh := make(chan []byte, 12)
	readerDone := make(chan struct{})

	// AIMD adaptive bitrate controller + End-to-End Frame ACK queueing delay & in-flight byte cap.
	// Penetrates local proxy buffers (e.g. Surge Ponte) where local TCP writes succeed quickly
	// even while the WAN link behind the proxy is congested!
	type inFlightFrame struct {
		ptsUs  uint64
		sentAt time.Time
		size   int
	}
	type offsetSample struct {
		at       time.Time
		offsetMs int64
	}

	var aimdMu sync.Mutex
	targetBitrate := bitrate
	currentBitrate := bitrate
	var lastCongestion time.Time
	var lastRecovery time.Time

	var flowMu sync.Mutex
	var inFlight []inFlightFrame
	inFlightBytes := 0
	ackActive := false
	var lastAckAt time.Time
	var baseOffsetSamples []offsetSample
	var lastQueueDelayMs int64
	highQueueStreak := 0

	maxInFlightCap := func(curBR int) int {
		// ~350ms of current bitrate, clamped 240KB..1.4MB so a single IDR over 35-60ms Tailscale/Ponte
		// doesn't immediately saturate in-flight tracking while still capping proxy bufferbloat.
		return clampInt((curBR/8)*350/1000, 240*1024, 1400*1024)
	}

	onCongestion := func(severe bool) {
		if audioOnly {
			return
		}
		aimdMu.Lock()
		now := time.Now()
		if now.Sub(lastCongestion) < 1200*time.Millisecond {
			aimdMu.Unlock()
			return
		}
		lastCongestion = now
		floor := targetBitrate * 25 / 100
		if floor < 550_000 {
			floor = 550_000
		}
		factor := 82
		if severe {
			factor = 72
		}
		next := (currentBitrate * factor) / 100
		if next < floor {
			next = floor
		}
		changed := next != currentBitrate
		if changed {
			currentBitrate = next
			msg, _ := json.Marshal(map[string]any{"cmd": "bitrate", "bitrate": next})
			sendHelperCmd(msg)
		}
		aimdMu.Unlock()
	}

	recordFrameSent := func(ptsUs uint64, sentAt time.Time, size int) {
		flowMu.Lock()
		defer flowMu.Unlock()
		// Prune stale unacked frames older than 4s or beyond 64 entries so memory stays strictly bounded
		cutoff := sentAt.Add(-4 * time.Second)
		drop := 0
		for drop < len(inFlight) && (inFlight[drop].sentAt.Before(cutoff) || len(inFlight)-drop >= 64) {
			inFlightBytes -= inFlight[drop].size
			drop++
		}
		if drop > 0 {
			inFlight = append(inFlight[:0], inFlight[drop:]...)
			if inFlightBytes < 0 {
				inFlightBytes = 0
			}
		}
		inFlight = append(inFlight, inFlightFrame{ptsUs: ptsUs, sentAt: sentAt, size: size})
		inFlightBytes += size
	}

	handleFrameAck := func(ackPts uint64, clientAtMs int64) {
		now := time.Now()
		var matchedSentAt time.Time
		matched := false

		flowMu.Lock()
		keep := 0
		for i, f := range inFlight {
			if f.ptsUs <= ackPts {
				inFlightBytes -= f.size
				matchedSentAt = f.sentAt
				matched = true
			} else {
				inFlight[keep] = inFlight[i]
				keep++
			}
		}
		inFlight = inFlight[:keep]
		if inFlightBytes < 0 {
			inFlightBytes = 0
		}
		ackActive = true
		lastAckAt = now

		var trigMild, trigSevere bool
		if matched && clientAtMs > 0 {
			sampleOffset := clientAtMs - matchedSentAt.UnixMilli()
			baseOffsetSamples = append(baseOffsetSamples, offsetSample{at: now, offsetMs: sampleOffset})
			winCutoff := now.Add(-15 * time.Second)
			k := 0
			minOffset := sampleOffset
			for _, s := range baseOffsetSamples {
				if !s.at.Before(winCutoff) {
					baseOffsetSamples[k] = s
					k++
					if s.offsetMs < minOffset {
						minOffset = s.offsetMs
					}
				}
			}
			baseOffsetSamples = baseOffsetSamples[:k]

			qDelay := sampleOffset - minOffset
			if qDelay < 0 {
				qDelay = 0
			}
			lastQueueDelayMs = qDelay
			if qDelay > 130 {
				highQueueStreak = 0
				trigSevere = true
			} else if qDelay > 65 {
				highQueueStreak++
				if highQueueStreak >= 2 {
					highQueueStreak = 0
					trigMild = true
				}
			} else if qDelay < 40 {
				highQueueStreak = 0
			}
		}
		flowMu.Unlock()

		if trigSevere {
			onCongestion(true)
		} else if trigMild {
			onCongestion(false)
		}
	}

	isInFlightSaturated := func() bool {
		aimdMu.Lock()
		curBR := currentBitrate
		aimdMu.Unlock()
		capBytes := maxInFlightCap(curBR)

		now := time.Now()
		flowMu.Lock()
		defer flowMu.Unlock()
		// Prune stale unacked entries even while video frames are paused/dropping so
		// inFlightBytes can never get permanently pinned above capBytes.
		cutoff := now.Add(-3 * time.Second)
		drop := 0
		for drop < len(inFlight) && inFlight[drop].sentAt.Before(cutoff) {
			inFlightBytes -= inFlight[drop].size
			drop++
		}
		if drop > 0 {
			inFlight = append(inFlight[:0], inFlight[drop:]...)
			if inFlightBytes < 0 {
				inFlightBytes = 0
			}
		}
		if !ackActive || now.Sub(lastAckAt) > 2500*time.Millisecond {
			return false
		}
		return len(inFlight) > 0 && inFlightBytes > capBytes
	}

	maybeRecoverBitrate := func() {
		if audioOnly || len(videoCh) > 1 {
			return
		}
		aimdMu.Lock()
		curBR := currentBitrate
		aimdMu.Unlock()

		flowMu.Lock()
		if ackActive && time.Since(lastAckAt) < 2500*time.Millisecond {
			qDelay := lastQueueDelayMs
			inflight := inFlightBytes
			flowMu.Unlock()
			if qDelay > 25 || inflight > maxInFlightCap(curBR)/2 {
				return
			}
		} else {
			flowMu.Unlock()
		}

		aimdMu.Lock()
		now := time.Now()
		if currentBitrate >= targetBitrate ||
			now.Sub(lastCongestion) < 4500*time.Millisecond ||
			now.Sub(lastRecovery) < 3000*time.Millisecond {
			aimdMu.Unlock()
			return
		}
		step := targetBitrate / 10
		if step < 150_000 {
			step = 150_000
		}
		next := currentBitrate + step
		if next > targetBitrate {
			next = targetBitrate
		}
		currentBitrate = next
		lastRecovery = now
		msg, _ := json.Marshal(map[string]any{"cmd": "bitrate", "bitrate": next})
		sendHelperCmd(msg)
		aimdMu.Unlock()
	}

	// 1) Read binary framed packets from LivingRoomStream stdout
	go func() {
		defer close(readerDone)
		reader := bufio.NewReaderSize(stdout, 256*1024)
		var lenBuf [4]byte
		var lastKeyReq time.Time
		var lastKeySentAt time.Time
		droppingUntilKey := false

		for {
			if _, err := io.ReadFull(reader, lenBuf[:]); err != nil {
				return
			}
			payloadLen := binary.BigEndian.Uint32(lenBuf[:])
			if payloadLen == 0 || payloadLen > 8*1024*1024 {
				return
			}
			payload := make([]byte, payloadLen)
			if _, err := io.ReadFull(reader, payload); err != nil {
				return
			}

			msgType := payload[0]
			if msgType == 0x01 || msgType == 0x02 || msgType == 0x04 {
				staleCtrl := false
				isCursorShape := false
				if msgType == 0x01 && len(payload) > 2 {
					var ctrlMeta struct {
						Type                 string `json:"type"`
						Ok                   bool   `json:"ok"`
						ConfigSeq            uint64 `json:"configSeq"`
						VirtualDisplayActive bool   `json:"virtualDisplayActive"`
						VirtualDisplayID     uint32 `json:"virtualDisplayId"`
					}
					if json.Unmarshal(payload[1:], &ctrlMeta) == nil {
						if ctrlMeta.Type == "cursor" {
							isCursorShape = true
						} else if !audioOnly {
							switch ctrlMeta.Type {
							case "ready":
								if ctrlMeta.ConfigSeq < myLastConfigSeq.Load() {
									staleCtrl = true
									break
								}
								screenStreamState.mu.Lock()
								if screenStreamState.activeGen == myStreamGen && !screenStreamState.closing {
									if ctrlMeta.ConfigSeq < screenStreamState.lastConfigSeq {
										staleCtrl = true
										screenStreamState.mu.Unlock()
										break
									}
									if ctrlMeta.VirtualDisplayActive && ctrlMeta.VirtualDisplayID > 0 {
										if !screenStreamState.explicitVirtualOff {
											screenStreamState.wantVirtual = true
											screenStreamState.virtualEpoch++
											setActiveVirtualDisplayForFollow(ctrlMeta.VirtualDisplayID)
										}
									} else {
										screenStreamState.wantVirtual = false
										screenStreamState.virtualEpoch++
										setActiveVirtualDisplayForFollow(0)
										restoreMovedVirtualWindows()
									}
								}
								screenStreamState.mu.Unlock()
							case "virtual_notice":
								if !ctrlMeta.Ok {
									if ctrlMeta.ConfigSeq < myLastConfigSeq.Load() {
										staleCtrl = true
										break
									}
									screenStreamState.mu.Lock()
									if screenStreamState.activeGen == myStreamGen && !screenStreamState.closing {
										if ctrlMeta.ConfigSeq < screenStreamState.lastConfigSeq {
											staleCtrl = true
											screenStreamState.mu.Unlock()
											break
										}
										screenStreamState.wantVirtual = false
										screenStreamState.virtualEpoch++
										setActiveVirtualDisplayForFollow(0)
										restoreMovedVirtualWindows()
									}
									screenStreamState.mu.Unlock()
								}
							}
						}
					}
				}
				if staleCtrl {
					continue
				}
				if isCursorShape {
					// Always coalesce to the latest cursor shape without ever blocking stdout or ctrlCh.
					select {
					case cursorCh <- payload:
					default:
						select {
						case <-cursorCh:
						default:
						}
						select {
						case cursorCh <- payload:
						default:
						}
					}
					continue
				}
				select {
				case ctrlCh <- payload:
				case <-done:
					return
				}
				continue
			}

			if msgType == 0x05 {
				// Route 21ms AAC audio frames to the dedicated /ws/audio TCP lane whenever attached
				// (zero head-of-line blocking behind H.265 video frames!), falling back seamlessly
				// to the shared audioCh for audioOnly mode or legacy clients.
				targetCh := audioCh
				if audioLane != nil && audioLane.active.Load() {
					targetCh = audioLane.ch
				}
				select {
				case targetCh <- payload:
				default:
					select {
					case <-targetCh:
					default:
					}
					select {
					case targetCh <- payload:
					default:
					}
				}
				continue
			}

			if msgType == 0x03 {
				isKey := len(payload) > 1 && (payload[1]&0x01) != 0
				if droppingUntilKey && !isKey {
					// Always re-request a keyframe once throttle expires so we can NEVER
					// deadlock dropping P-frames indefinitely!
					if time.Since(lastKeyReq) > 900*time.Millisecond {
						lastKeyReq = time.Now()
						sendHelperCmd([]byte(`{"cmd":"keyframe"}`))
					}
					continue
				}
				if isKey {
					droppingUntilKey = false
					lastKeySentAt = time.Now()
					// Drain stale queued video frames ONLY (never touches audioCh or ctrlCh!)
					for len(videoCh) >= 3 {
						select {
						case <-videoCh:
						default:
							goto enqueueVideo
						}
					}
				} else {
					// Give a freshly emitted IDR 500ms to clear the WAN/Tailscale flight window
					// so its own large size doesn't immediately thrash back into drop mode.
					queueBacklogged := len(videoCh) >= 6
					inFlightBlocked := time.Since(lastKeySentAt) > 500*time.Millisecond && isInFlightSaturated()
					if queueBacklogged || inFlightBlocked {
						droppingUntilKey = true
						onCongestion(queueBacklogged)
						if time.Since(lastKeyReq) > 900*time.Millisecond {
							lastKeyReq = time.Now()
							sendHelperCmd([]byte(`{"cmd":"keyframe"}`))
						}
						continue
					}
				}
			enqueueVideo:
				select {
				case videoCh <- payload:
				case <-done:
					return
				}
			}
		}
	}()

	// 2) Read client control JSON (display switch, quality/bitrate change, audio toggle, keyframe, ping)
	var clientConfigSeq uint64
	curMaxW := maxWidth
	curFPS := fps
	curVirtual := virtualEnabled
	go func() {
		defer shutdown()
		conn.SetReadLimit(16 * 1024)
		_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
		conn.SetPongHandler(func(string) error {
			_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
			return nil
		})
		for {
			msgType, data, err := conn.ReadMessage()
			if err != nil {
				return
			}
			_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
			if msgType != websocket.TextMessage {
				continue
			}
			var req struct {
				Cmd           string `json:"cmd"`
				DisplayID     int    `json:"displayId"`
				MaxWidth      int    `json:"maxWidth"`
				FPS           int    `json:"fps"`
				Bitrate       int    `json:"bitrate"`
				Enabled       bool   `json:"enabled"`
				MuteMac       *bool  `json:"muteMac"`
				Audio         *bool  `json:"audio"`
				Privacy       *bool  `json:"privacy"`
				HideCursor    *bool  `json:"hideCursor"`
				Hide          *bool  `json:"hide"`
				Virtual       *bool  `json:"virtual"`
				VirtualWidth  int    `json:"virtualWidth"`
				VirtualHeight int    `json:"virtualHeight"`
				VirtualScale  int    `json:"virtualScale"`
				Pts           uint64 `json:"pts"`
				At            int64  `json:"at"`
			}
			if err := json.Unmarshal(data, &req); err != nil {
				continue
			}
			switch req.Cmd {
			case "ping":
				// ReadDeadline already refreshed above; keeps WAN/Ponte uplink alive
			case "ack":
				handleFrameAck(req.Pts, req.At)
			case "keyframe":
				sendHelperCmd([]byte(`{"cmd":"keyframe"}`))
			case "privacy":
				clean, _ := json.Marshal(map[string]any{
					"cmd":     "privacy",
					"enabled": req.Enabled,
				})
				sendHelperCmd(clean)
			case "cursor":
				if !audioOnly {
					hideVal := req.Enabled
					if req.Hide != nil {
						hideVal = *req.Hide
					} else if req.HideCursor != nil {
						hideVal = *req.HideCursor
					}
					clean, _ := json.Marshal(map[string]any{
						"cmd":  "cursor",
						"hide": hideVal,
					})
					sendHelperCmd(clean)
				}
			case "audio":
				wantMute := req.Enabled
				if req.MuteMac != nil {
					wantMute = req.Enabled && *req.MuteMac
				}
				setHoldsMute(wantMute)
				clean, _ := json.Marshal(map[string]any{
					"cmd":     "audio",
					"enabled": req.Enabled,
				})
				sendHelperCmd(clean)
			case "config":
				clientConfigSeq++
				myLastConfigSeq.Store(clientConfigSeq)
				newMaxW := (clampInt(req.MaxWidth, 640, 3840) / 2) * 2
				newFPS := clampInt(req.FPS, 15, 60)
				newBitrate := clampInt(req.Bitrate, 500000, 25000000)
				nextVirtual := curVirtual
				if req.Virtual != nil {
					nextVirtual = *req.Virtual
				}
				if nextVirtual && newMaxW >= 1920 && newBitrate >= 4500000 && newBitrate < 9000000 {
					newBitrate = 9000000
				}
				if isTCP {
					_ = tcpConn.SetWriteBuffer(clampInt(newBitrate/24, 256*1024, 512*1024))
				}
				m := map[string]any{
					"cmd":       "config",
					"configSeq": clientConfigSeq,
					"displayId": req.DisplayID,
					"maxWidth":  newMaxW,
					"fps":       newFPS,
					"bitrate":   newBitrate,
				}
				if req.Audio != nil {
					m["audio"] = *req.Audio
					wantMute := *req.Audio
					if req.MuteMac != nil {
						wantMute = *req.Audio && *req.MuteMac
					}
					setHoldsMute(wantMute)
				}
				if req.Privacy != nil {
					m["privacy"] = *req.Privacy
				}
				if req.HideCursor != nil && !audioOnly {
					m["hideCursor"] = *req.HideCursor
				}
				if !audioOnly {
					screenStreamState.mu.Lock()
					if screenStreamState.activeGen == myStreamGen && !screenStreamState.closing {
						screenStreamState.lastConfigSeq = clientConfigSeq
					}
					screenStreamState.mu.Unlock()
				}
				if req.Virtual != nil {
					m["virtual"] = *req.Virtual
					if !audioOnly {
						var restoreEpoch uint64
						screenStreamState.mu.Lock()
						if screenStreamState.activeGen == myStreamGen && !screenStreamState.closing {
							screenStreamState.wantVirtual = *req.Virtual
							screenStreamState.explicitVirtualOff = !*req.Virtual
							screenStreamState.virtualEpoch++
							if !*req.Virtual {
								restoreEpoch = screenStreamState.virtualEpoch
								setActiveVirtualDisplayForFollow(0)
							}
						}
						screenStreamState.mu.Unlock()
						if restoreEpoch != 0 {
							go func(epoch uint64) {
								time.Sleep(420 * time.Millisecond)
								restoreMovedVirtualWindowsIfEpoch(epoch)
							}(restoreEpoch)
						}
					}
				}
				if req.VirtualWidth > 0 {
					m["virtualWidth"] = clampInt(req.VirtualWidth, 320, 2560)
				}
				if req.VirtualHeight > 0 {
					m["virtualHeight"] = clampInt(req.VirtualHeight, 320, 2560)
				}
				if req.VirtualScale > 0 {
					m["virtualScale"] = clampInt(req.VirtualScale, 1, 2)
				}
				flowMu.Lock()
				inFlight = inFlight[:0]
				inFlightBytes = 0
				baseOffsetSamples = baseOffsetSamples[:0]
				highQueueStreak = 0
				flowMu.Unlock()
				clean, _ := json.Marshal(m)
				// Hold aimdMu across updating AIMD state + writing config to helper stdin so
				// concurrent AIMD bitrate commands and config resets arrive at Swift in exact lock order.
				aimdMu.Lock()
				qualityChanged := newBitrate != targetBitrate || newMaxW != curMaxW || newFPS != curFPS || nextVirtual != curVirtual
				if qualityChanged {
					targetBitrate = newBitrate
					currentBitrate = newBitrate
					lastCongestion = time.Time{}
					lastRecovery = time.Time{}
				}
				curMaxW = newMaxW
				curFPS = newFPS
				curVirtual = nextVirtual
				sendHelperCmd(clean)
				aimdMu.Unlock()
			case "stop":
				return
			}
		}
	}()

	// 3) Dedicated strict-priority WebSocket binary writer (ping/aimd > ctrl > audio > video)
	// Checking pingTicker & aimdTicker at Priority 0 guarantees sustained 47fps audio + 60fps video
	// over WAN/Ponte can NEVER starve WebSocket Pings or trigger a spurious 60s ReadDeadline drop!
	pingTicker := time.NewTicker(12 * time.Second)
	defer pingTicker.Stop()
	aimdTicker := time.NewTicker(2 * time.Second)
	defer aimdTicker.Stop()

	isStaleCtrlPayload := func(payload []byte) bool {
		if audioOnly || len(payload) <= 2 || payload[0] != 0x01 {
			return false
		}
		var meta struct {
			Type      string `json:"type"`
			ConfigSeq uint64 `json:"configSeq"`
		}
		if json.Unmarshal(payload[1:], &meta) != nil {
			return false
		}
		if meta.Type != "ready" && meta.Type != "virtual_notice" {
			return false
		}
		return meta.ConfigSeq < myLastConfigSeq.Load()
	}

	writePacket := func(payload []byte) bool {
		if isStaleCtrlPayload(payload) {
			return true
		}
		t0 := time.Now()
		_ = conn.SetWriteDeadline(t0.Add(10 * time.Second))
		if err := conn.WriteMessage(websocket.BinaryMessage, payload); err != nil {
			return false
		}
		if len(payload) >= 10 && payload[0] == 0x03 {
			ptsUs := binary.BigEndian.Uint64(payload[2:10])
			recordFrameSent(ptsUs, t0, len(payload))
			if dur := time.Since(t0); dur > 55*time.Millisecond {
				onCongestion(dur > 140*time.Millisecond)
			}
		}
		return true
	}

	writePing := func() bool {
		_ = conn.SetWriteDeadline(time.Now().Add(8 * time.Second))
		return conn.WriteMessage(websocket.PingMessage, nil) == nil
	}

	for {
		// Priority 0: Shutdown, WebSocket keepalive Ping, and AIMD recovery (NEVER starved by audio/video!)
		select {
		case <-done:
			return
		case <-pingTicker.C:
			if !writePing() {
				return
			}
			continue
		case <-aimdTicker.C:
			maybeRecoverBitrate()
		default:
		}

		// Priority 1: Control / codec parameter sets (0x01 / 0x02 / 0x04)
		select {
		case payload := <-ctrlCh:
			if !writePacket(payload) {
				return
			}
			continue
		default:
		}

		// Priority 1.5: Coalesced latest cursor shape (tiny ~35B JSON, 0ms responsiveness)
		select {
		case payload := <-cursorCh:
			if !writePacket(payload) {
				return
			}
			continue
		default:
		}

		// Priority 2: Tiny 21ms AAC audio frames (0x05) ALWAYS jump ahead of queued video frames!
		select {
		case payload := <-audioCh:
			if !writePacket(payload) {
				return
			}
			continue
		default:
		}

		// Priority 3: Block waiting for any channel (or video frame when ctrl+cursor+audio are clear)
		select {
		case payload := <-ctrlCh:
			if !writePacket(payload) {
				return
			}
		case payload := <-cursorCh:
			if !writePacket(payload) {
				return
			}
		case payload := <-audioCh:
			if !writePacket(payload) {
				return
			}
		case payload := <-videoCh:
			if !writePacket(payload) {
				return
			}
		case <-aimdTicker.C:
			maybeRecoverBitrate()
		case <-pingTicker.C:
			if !writePing() {
				return
			}
		case <-readerDone:
			// Flush any final control/error JSON emitted by LivingRoomStream before exiting
			for {
				select {
				case payload := <-ctrlCh:
					_ = writePacket(payload)
				default:
					return
				}
			}
		case <-done:
			return
		}
	}
}

func parseIntClamp(raw string, def, minVal, maxVal int) int {
	if raw == "" {
		return def
	}
	v, err := strconv.Atoi(raw)
	if err != nil {
		return def
	}
	return clampInt(v, minVal, maxVal)
}

func clampInt(v, minVal, maxVal int) int {
	if v < minVal {
		return minVal
	}
	if v > maxVal {
		return maxVal
	}
	return v
}

func screenStreamDebugInfo() map[string]any {
	helper := findStreamHelperPath()
	return map[string]any{
		"screenRecordingGranted": screenRecordingGranted(),
		"streamHelperFound":      helper != "",
		"streamHelperPath":       fmt.Sprintf("%s", helper),
	}
}
