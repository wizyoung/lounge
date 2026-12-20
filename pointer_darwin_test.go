package main

import (
	"net"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ebitengine/purego"
	"github.com/egoist/mygo"
	"github.com/gorilla/websocket"
)

func TestQuartzBindings(t *testing.T) {
	if err := loadPointer(); err != nil { t.Fatal(err) }
	// Read position and allocate events without posting input to the user's desktop.
	event := quartz.create(0)
	if event == 0 { t.Fatal("CGEventCreate failed") }
	point := quartz.location(event)
	quartz.release(event)
	event = quartz.mouse(0, 5, point, 0)
	if event == 0 { t.Fatal("CGEventCreateMouseEvent failed") }
	quartz.release(event)
	event = quartz.scroll(0, 0, 2, 12, 0, 0)
	if event == 0 { t.Fatal("CGEventCreateScrollWheelEvent2 failed") }
	quartz.setLocation(event, point)
	quartz.release(event)
}

func TestMouseEventButton(t *testing.T) {
	if err := loadPointer(); err != nil { t.Fatal(err) }
	cg, err := purego.Dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
	if err != nil { t.Fatal(err) }
	var eventType func(uintptr) uint32
	var integer func(uintptr, uint32) int64
	purego.RegisterLibFunc(&eventType, cg, "CGEventGetType")
	purego.RegisterLibFunc(&integer, cg, "CGEventGetIntegerValueField")
	for _, button := range []uint32{0, 1} {
		kind := uint32(1 + 2 * button)
		event := quartz.mouse(0, kind, cursorPoint{800, 65}, button)
		if event == 0 { t.Fatal("mouse event creation failed") }
		gotKind, gotButton, point := eventType(event), integer(event, 3), quartz.location(event)
		quartz.release(event)
		if gotKind != kind || gotButton != int64(button) || point != (cursorPoint{800, 65}) {
			t.Fatalf("mouse event: type=%d button=%d point=%+v; want type=%d button=%d", gotKind, gotButton, point, kind, button)
		}
	}
}

func TestOnlineDisplayBoundsAndMultiMonitorClamp(t *testing.T) {
	if err := loadPointer(); err != nil {
		t.Fatal(err)
	}
	rects := onlineDisplayBounds()
	if len(rects) == 0 {
		t.Fatal("expected at least 1 online CGDisplay rect")
	}
	for _, r := range rects {
		if r.Size.W <= 1 || r.Size.H <= 1 {
			t.Fatalf("invalid display rect: %+v", r)
		}
	}

	// Simulate mismatched dual-monitor layout: Built-in (0,0,1440x900) + TV (1440,0,1920x1080)
	dual := []cgRect{
		{Origin: cursorPoint{0, 0}, Size: cgSize{1440, 900}},
		{Origin: cursorPoint{1440, 0}, Size: cgSize{1920, 1080}},
	}
	// Point on TV stays untouched even if stale fallback only covers Built-in
	staleFallback := mygo.Rectangle{X: 0, Y: 0, Width: 1440, Height: 900}
	if got := clampToDisplayRects(cursorPoint{2200, 1000}, dual, staleFallback); got != (cursorPoint{2200, 1000}) {
		t.Fatalf("TV cursor snapped unexpectedly: got %+v", got)
	}
	// Point in the dead corner below Built-in (500, 950) clamps cleanly to Built-in bottom edge (500, 899)
	if got := clampToDisplayRects(cursorPoint{500, 950}, dual, staleFallback); got != (cursorPoint{500, 899}) {
		t.Fatalf("dead-corner clamp got %+v; want {500, 899}", got)
	}
}

func TestClampPointerAbsWithRects(t *testing.T) {
	phys := cgRect{Origin: cursorPoint{0, 0}, Size: cgSize{1512, 982}}
	virt := cgRect{Origin: cursorPoint{1512, 0}, Size: cgSize{720, 1440}}
	online := []cgRect{phys, virt}
	fallback := mygo.Rectangle{X: 0, Y: 0, Width: 1512, Height: 982}

	// 1. Click inside currently locked display passes through untouched.
	if got := clampPointerAbsWithRects(cursorPoint{400, 300}, phys, true, online, fallback); got != (cursorPoint{400, 300}) {
		t.Fatalf("locked display click mismatch: got %+v", got)
	}
	// 1b. Fractional right-edge click inside locked physical display (1511.8) clamps to physical maxX (1511)
	// so math.Round never overflows to 1512 on the adjacent virtual display.
	if got := clampPointerAbsWithRects(cursorPoint{1511.8, 400}, phys, true, online, fallback); got != (cursorPoint{1511, 400}) {
		t.Fatalf("locked right-edge fractional click leaked: got %+v want {1511, 400}", got)
	}
	// 2. Click on newly activated virtual display (including left edge x=1512/1513!) while lockedDisplayID
	// is still stale on physical display must stay on virtual display, NOT clamp back to 1511.
	for _, virtTap := range []cursorPoint{{1512, 400}, {1513, 400}, {1872, 1120}} {
		if got := clampPointerAbsWithRects(virtTap, phys, true, online, fallback); got != virtTap {
			t.Fatalf("virtual display click was wrongly clamped to stale physical lock: got %+v want %+v", got, virtTap)
		}
	}
	// 2b. Click at/past right edge of virtual display (2231.9 or 2232.0) clamps to virtual maxX (2231),
	// NOT back to the stale locked physical display (1511).
	for _, virtEdge := range []cursorPoint{{2231.9, 500}, {2232.0, 500}} {
		if got := clampPointerAbsWithRects(virtEdge, phys, true, online, fallback); got != (cursorPoint{2231, 500}) {
			t.Fatalf("virtual right-edge clamp mismatch for %+v: got %+v want {2231, 500}", virtEdge, got)
		}
	}
	// 3. Out-of-bounds jitter beyond all online displays still clamps cleanly to locked display edge.
	if got := clampPointerAbsWithRects(cursorPoint{300, 1200}, phys, true, online, fallback); got != (cursorPoint{300, 981}) {
		t.Fatalf("out-of-bounds clamp mismatch: got %+v want {300, 981}", got)
	}
}

func TestCoreAudioHDMIPassthroughPrivateMuteRoundTrip(t *testing.T) {
	origDev, ok := defaultOutputDeviceID()
	if !ok {
		t.Skip("CoreAudio default output unavailable")
	}
	_, _, hasSoftVol, okVol := coreAudioGetVolume()
	if !okVol {
		t.Skip("coreAudioGetVolume unavailable")
	}
	if !hasSoftVol {
		// Currently on HDMI passthrough TV: verify Built-In muteable fallback is discovered
		// and acquire/release cleanly silences HDMI via muted Built-In then restores HDMI!
		target, found := coreAudioFindMuteableOutputDevice(origDev)
		if !found || target == origDev {
			t.Fatalf("expected Built-In muteable fallback for passthrough dev %d, got found=%v target=%d", origDev, found, target)
		}
		origTargetMuted, _ := coreAudioDeviceGetMute(target)
		acquireMacPrivateMute(nil)
		curDev, _ := defaultOutputDeviceID()
		curMuted, _ := coreAudioDeviceGetMute(target)
		releaseMacPrivateMute(nil)
		restoredDev, _ := defaultOutputDeviceID()
		restoredTargetMuted, _ := coreAudioDeviceGetMute(target)

		if curDev != target || !curMuted {
			t.Fatalf("during private mute: curDev=%d (want %d), curMuted=%v (want true)", curDev, target, curMuted)
		}
		if restoredDev != origDev || restoredTargetMuted != origTargetMuted {
			t.Fatalf("after release: restoredDev=%d (want %d), targetMuted=%v (want %v)", restoredDev, origDev, restoredTargetMuted, origTargetMuted)
		}
	}
}

func TestComputeAdaptiveDrainDiv(t *testing.T) {
	// 1) Clean LAN Wi-Fi / USB / AWDL (~8.3-9.5ms steady, p95 ~16.8ms) -> 1.0 (0ms direct 1:1 passthrough!)
	lan := make([]float64, 24)
	for i := range lan {
		if i == 22 || i == 23 {
			lan[i] = 16.8
		} else {
			lan[i] = 8.4 + float64(i%3)*0.6
		}
	}
	if got := computeAdaptiveDrainDiv(lan); got != 1.0 {
		t.Fatalf("clean LAN/AWDL (avg~9.2, p95=16.8) expected drainDiv=1.0, got %.2f", got)
	}

	// 2) Mild home Wi-Fi beacon hiccup (avg ~10ms, p95 ~24ms) -> still 1.0 (zero viscous damping)
	mildWifi := make([]float64, 24)
	for i := range mildWifi {
		if i == 22 || i == 23 {
			mildWifi[i] = 24.0
		} else {
			mildWifi[i] = 9.0
		}
	}
	if got := computeAdaptiveDrainDiv(mildWifi); got != 1.0 {
		t.Fatalf("mild Wi-Fi hiccup (avg~10.2, p95=24) expected drainDiv=1.0, got %.2f", got)
	}

	// 3) 5G Tailscale bursty clumping (p95 = 31ms) -> gentle continuous ramp (~1.88)
	wan := make([]float64, 24)
	for i := range wan {
		if i%4 == 0 {
			wan[i] = 31.0
		} else {
			wan[i] = 0.4
		}
	}
	if got := computeAdaptiveDrainDiv(wan); got < 1.7 || got > 2.1 {
		t.Fatalf("5G Tailscale clumping expected drainDiv in [1.7, 2.1], got %.2f", got)
	}

	// 4) Extreme WAN jitter (80ms) -> capped at 2.6 so pointer stays snappy
	extreme := make([]float64, 20)
	for i := range extreme {
		extreme[i] = 80.0
	}
	if got := computeAdaptiveDrainDiv(extreme); got != 2.6 {
		t.Fatalf("extreme WAN expected capped drainDiv=2.6, got %.2f", got)
	}

	// 5) Explicit user overrides: "off" always 1.0, "on" always smooth in [1.6, 2.6]
	if got := computeAdaptiveDrainDivForMode(wan, "off"); got != 1.0 {
		t.Fatalf("mode=off expected drainDiv=1.0 even on WAN, got %.2f", got)
	}
	if got := computeAdaptiveDrainDivForMode(lan, "on"); got < 1.6 || got > 2.6 {
		t.Fatalf("mode=on expected drainDiv in [1.6, 2.6] on LAN, got %.2f", got)
	}

	// 6) Cross-Wi-Fi AWDL / TCP stall followed by clumped burst (<2.5ms): raw p95 is pulled down
	//    to 11ms, yet maxGap=53.2ms + heavy clumping MUST engage smoothing!
	awdlBurst := make([]float64, 32)
	for i := range awdlBurst {
		awdlBurst[i] = 0.5
	}
	awdlBurst[29] = 8.0
	awdlBurst[30] = 11.0
	awdlBurst[31] = 53.2
	if got := computeAdaptiveDrainDiv(awdlBurst); got < 2.2 {
		t.Fatalf("clumped AWDL burst (p95=11, max=53.2) expected smoothing drainDiv >= 2.2, got %.2f", got)
	}

	// 7) Large cross-Wi-Fi AWDL channel-hop stall (140ms) + clumped burst -> capped smooth
	awdlLargeStall := make([]float64, 17)
	for i := 0; i < 16; i++ {
		awdlLargeStall[i] = 0.3
	}
	awdlLargeStall[16] = 140.0
	if got := computeAdaptiveDrainDiv(awdlLargeStall); got != 2.6 {
		t.Fatalf("140ms AWDL stall + burst expected drainDiv=2.6, got %.2f", got)
	}

	// 8) Single isolated brief user finger-lift pause (180ms) on clean 120Hz LAN -> stays 1.0 (no false smoothing!)
	singlePause := make([]float64, 16)
	for i := 0; i < 15; i++ {
		singlePause[i] = 8.3
	}
	singlePause[15] = 180.0
	if got := computeAdaptiveDrainDiv(singlePause); got != 1.0 {
		t.Fatalf("single isolated finger pause on clean LAN expected drainDiv=1.0, got %.2f", got)
	}

	// 9) Cross-Wi-Fi AWDL 524ms superframe trace (96 samples ~0.8s: 1x 144ms blackout + 22 clumped <2.5ms packets + steady 8.3ms)
	//    Raw p95 is only 16.8ms and avg is 8.2ms, yet smoothing MUST stay engaged across the full 524ms cycle!
	awdlSuperframe := make([]float64, 96)
	for i := range awdlSuperframe {
		switch {
		case i == 0:
			awdlSuperframe[i] = 144.0
		case i <= 22:
			awdlSuperframe[i] = 0.6
		case i == 90 || i == 91:
			awdlSuperframe[i] = 16.8
		default:
			awdlSuperframe[i] = 8.3
		}
	}
	if got := computeAdaptiveDrainDiv(awdlSuperframe); got < 2.5 {
		t.Fatalf("96-sample AWDL superframe trace expected drainDiv >= 2.5, got %.2f", got)
	}

	// 10) Moderate cross-Wi-Fi jitter without heavy <2.5ms clumping (avg=9.4, p95=25.6, max=42.0) -> engages smoothing
	awdlMod := make([]float64, 32)
	for i := range awdlMod {
		awdlMod[i] = 8.0
	}
	awdlMod[29] = 25.6
	awdlMod[30] = 25.6
	awdlMod[31] = 42.0
	if got := computeAdaptiveDrainDiv(awdlMod); got < 1.35 {
		t.Fatalf("moderate AWDL jitter (p95=25.6, max=42.0) expected drainDiv >= 1.35, got %.2f", got)
	}
}

func TestAppNapPreventionLifecycle(t *testing.T) {
	if isAppNapPrevented() {
		t.Fatal("expected appNapPrevented=false before begin")
	}
	if !beginAppNapPrevention() {
		t.Fatal("beginAppNapPrevention() returned false on darwin")
	}
	if !isAppNapPrevented() {
		t.Fatal("expected appNapPrevented=true after begin")
	}
	// Idempotent second call must keep active without error
	if !beginAppNapPrevention() || !isAppNapPrevented() {
		t.Fatal("second beginAppNapPrevention() failed")
	}
	endAppNapPrevention()
	if isAppNapPrevented() {
		t.Fatal("expected appNapPrevented=false after end")
	}
}

func TestReleaseHeldPointerStateConcurrencyAndSessionIsolation(t *testing.T) {
	if err := loadPointer(); err != nil {
		t.Fatal(err)
	}

	origGetOnline := quartz.getOnlineDisplays
	origCreate := quartz.create
	origLocation := quartz.location
	origMouse := quartz.mouse
	origSetFlags := quartz.setFlags
	origSetInteger := quartz.setInteger
	origSetDouble := quartz.setDouble
	origSetType := quartz.setType
	origPost := quartz.post
	origRelease := quartz.release
	origPermAllowed := permCache.allowed.Load()
	origPermChecked := permCache.checkedUnixNano.Load()

	defer func() {
		releaseHeldPointerStateForSession(0)
		quartz.getOnlineDisplays = origGetOnline
		quartz.create = origCreate
		quartz.location = origLocation
		quartz.mouse = origMouse
		quartz.setFlags = origSetFlags
		quartz.setInteger = origSetInteger
		quartz.setDouble = origSetDouble
		quartz.setType = origSetType
		quartz.post = origPost
		quartz.release = origRelease
		permCache.allowed.Store(origPermAllowed)
		permCache.checkedUnixNano.Store(origPermChecked)
	}()

	var evMu sync.Mutex
	var events []uintptr
	var clickStates []int64
	var pinchPhases []int64
	moveStarted := make(chan struct{})
	resumeMove := make(chan struct{})
	blockFirstMove := true

	quartz.getOnlineDisplays = nil
	quartz.create = func(uintptr) uintptr { return 55 }
	quartz.location = func(uintptr) cursorPoint { return cursorPoint{X: 100, Y: 100} }
	quartz.mouse = func(_ uintptr, kind uint32, _ cursorPoint, _ uint32) uintptr { return uintptr(kind) }
	quartz.setFlags = func(uintptr, uint64) {}
	quartz.setDouble = func(uintptr, uint32, float64) {}
	quartz.setType = func(uintptr, uint32) {}
	quartz.setInteger = func(_ uintptr, field uint32, value int64) {
		evMu.Lock()
		switch field {
		case 1:
			clickStates = append(clickStates, value)
		case 132:
			pinchPhases = append(pinchPhases, value)
		}
		evMu.Unlock()
	}
	quartz.release = func(uintptr) {}
	quartz.post = func(_ uint32, ev uintptr) {
		evMu.Lock()
		events = append(events, ev)
		shouldBlock := blockFirstMove && ev == 5
		if shouldBlock {
			blockFirstMove = false
		}
		evMu.Unlock()
		if shouldBlock {
			close(moveStarted)
			<-resumeMove
		}
	}
	permCache.allowed.Store(true)
	permCache.checkedUnixNano.Store(time.Now().UnixNano())

	bounds := mygo.Rectangle{Width: 800, Height: 600}
	gen1 := registerInputSession("192.168.1.10:50001")
	defer unregisterInputSession(gen1)

	// 1) Concurrent disconnect while drag-start is between Move and LeftMouseDown MUST serialize as Move -> Down -> Up.
	dragDone := make(chan error, 1)
	go func() {
		dragDone <- postPointer(Command{Kind: "pointer-abs", Value: "drag-start", DX: 100, DY: 100, sessionGen: gen1}, bounds)
	}()
	select {
	case <-moveStarted:
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for drag-start initial move")
	}
	cleanupDone := make(chan struct{})
	go func() {
		releaseHeldPointerStateForSession(gen1)
		close(cleanupDone)
	}()
	time.Sleep(15 * time.Millisecond)
	close(resumeMove)
	if err := <-dragDone; err != nil {
		t.Fatalf("drag-start failed: %v", err)
	}
	<-cleanupDone

	evMu.Lock()
	gotEvents := append([]uintptr(nil), events...)
	evMu.Unlock()
	if len(gotEvents) != 3 || gotEvents[0] != 5 || gotEvents[1] != 1 || gotEvents[2] != 2 {
		t.Fatalf("expected serialized [Move(5), Down(1), Up(2)], got %v", gotEvents)
	}

	// 2) Overlapping reconnect BEFORE old session closes: gen2's first click/drag at same point must start at clickState=1.
	gen2 := registerInputSession("192.168.1.20:50002")
	defer unregisterInputSession(gen2)
	if err := postPointer(Command{Kind: "pointer-abs", Value: "left", DX: 100, DY: 100, sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("gen1 left click failed: %v", err)
	}
	if err := postPointer(Command{Kind: "pointer-abs", Value: "left", DX: 100, DY: 100, sessionGen: gen2}, bounds); err != nil {
		t.Fatalf("gen2 left click failed: %v", err)
	}
	evMu.Lock()
	lastClick := clickStates[len(clickStates)-1]
	evMu.Unlock()
	if lastClick != 1 {
		t.Fatalf("pointer-abs clickState leaked from gen1 to gen2 during overlap: got %d, want 1", lastClick)
	}

	// 3) Stale gen1 sending drag-start AFTER gen2 connected must stay owned by gen1 and release on gen1 disconnect.
	if err := postPointer(Command{Kind: "pointer-abs", Value: "drag-start", DX: 100, DY: 100, sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("stale gen1 drag-start failed: %v", err)
	}
	releaseHeldPointerStateForSession(gen1)
	smoothPointer.mu.Lock()
	afterGen1Release := smoothPointer.dragging
	smoothPointer.mu.Unlock()
	if afterGen1Release {
		t.Fatal("stale gen1 drag remained held after gen1 disconnect")
	}

	// 4) Stale gen1 disconnect must NOT cancel gen2's active drag or pinch!
	if err := postPointer(Command{Kind: "pointer-abs", Value: "drag-start", DX: 100, DY: 100, sessionGen: gen2}, bounds); err != nil {
		t.Fatalf("gen2 drag-start failed: %v", err)
	}
	if err := handlePinchZoom(0, 1, gen2); err != nil {
		t.Fatalf("gen2 pinch began failed: %v", err)
	}
	releaseHeldPointerStateForSession(gen1)
	smoothPointer.mu.Lock()
	stillDragging := smoothPointer.dragging
	smoothPointer.mu.Unlock()
	pinchZoomState.mu.Lock()
	stillPinching := pinchZoomState.active
	pinchZoomState.mu.Unlock()
	if !stillDragging || !stillPinching {
		t.Fatalf("stale gen1 disconnect clobbered gen2 state: dragging=%v pinching=%v", stillDragging, stillPinching)
	}
	releaseHeldPointerStateForSession(gen2)
	evMu.Lock()
	lastPinchPhase := pinchPhases[len(pinchPhases)-1]
	evMu.Unlock()
	if lastPinchPhase != 8 {
		t.Fatalf("expected pinch cancel phase 8 on gen2 disconnect, got %d", lastPinchPhase)
	}

	// 5) Bidirectional isolation: newer gen2 disconnect MUST NOT cancel live older gen1 drag/pinch!
	if err := postPointer(Command{Kind: "pointer-abs", Value: "drag-start", DX: 100, DY: 100, sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("gen1 drag-start failed: %v", err)
	}
	if err := handlePinchZoom(0, 1, gen1); err != nil {
		t.Fatalf("gen1 pinch began failed: %v", err)
	}
	// Late/foreign drag-end & pinch-end from gen2 must be ignored.
	if err := postPointer(Command{Kind: "pointer-abs", Value: "drag-end", DX: 100, DY: 100, sessionGen: gen2}, bounds); err != nil {
		t.Fatalf("foreign gen2 drag-end failed: %v", err)
	}
	if err := handlePinchZoom(0, 4, gen2); err != nil {
		t.Fatalf("foreign gen2 pinch end failed: %v", err)
	}
	releaseHeldPointerStateForSession(gen2)
	smoothPointer.mu.Lock()
	gen1StillDragging := smoothPointer.dragging
	smoothPointer.mu.Unlock()
	pinchZoomState.mu.Lock()
	gen1StillPinching := pinchZoomState.active
	pinchZoomState.mu.Unlock()
	if !gen1StillDragging || !gen1StillPinching {
		t.Fatalf("gen2 disconnect or foreign end clobbered gen1 state: dragging=%v pinching=%v", gen1StillDragging, gen1StillPinching)
	}

	// 6) pointer-abs right while dragging MUST emit LeftMouseUp(2) before RightMouseDown(3)/Up(4).
	evMu.Lock()
	events = events[:0]
	evMu.Unlock()
	if err := postPointer(Command{Kind: "pointer-abs", Value: "right", DX: 120, DY: 120, sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("gen1 pointer-abs right failed: %v", err)
	}
	evMu.Lock()
	rightSeq := append([]uintptr(nil), events...)
	evMu.Unlock()
	if len(rightSeq) < 4 || rightSeq[0] != 2 || rightSeq[len(rightSeq)-2] != 3 || rightSeq[len(rightSeq)-1] != 4 {
		t.Fatalf("expected LeftMouseUp(2) before RightDown(3)/Up(4), got %v", rightSeq)
	}
	releaseHeldPointerStateForSession(gen1)

	// 7) Regular click from gen2 after gen1 drag-start must NOT cause gen2's first drag-start to inherit lastAbsDownTime.
	if err := postPointer(Command{Kind: "pointer-abs", Value: "drag-start", DX: 100, DY: 100, sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("gen1 drag-start failed: %v", err)
	}
	if err := postPointer(Command{Kind: "pointer-abs", Value: "drag-end", DX: 100, DY: 100, sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("gen1 drag-end failed: %v", err)
	}
	if err := postPointer(Command{Kind: "pointer-abs", Value: "left", DX: 100, DY: 100, sessionGen: gen2}, bounds); err != nil {
		t.Fatalf("gen2 left click failed: %v", err)
	}
	if err := postPointer(Command{Kind: "pointer-abs", Value: "drag-start", DX: 100, DY: 100, sessionGen: gen2}, bounds); err != nil {
		t.Fatalf("gen2 drag-start after left failed: %v", err)
	}
	evMu.Lock()
	gen2FirstDragClick := clickStates[len(clickStates)-1]
	evMu.Unlock()
	if gen2FirstDragClick != 1 {
		t.Fatalf("gen2 first drag-start inherited gen1 absClick window: got %d, want 1", gen2FirstDragClick)
	}

	// 8) Move during drag + concurrent release MUST NOT emit Dragged(6) after LeftMouseUp(2).
	evMu.Lock()
	events = events[:0]
	evMu.Unlock()
	var moveWG sync.WaitGroup
	moveWG.Add(1)
	go func() {
		defer moveWG.Done()
		for i := 0; i < 40; i++ {
			_ = postPointer(Command{Kind: "pointer-abs", Value: "move", DX: 100 + float64(i), DY: 100, sessionGen: gen2}, bounds)
			_ = postPointer(Command{Kind: "pointer-move", DX: 1, DY: 0, sessionGen: gen2}, bounds)
		}
	}()
	time.Sleep(time.Millisecond)
	releaseHeldPointerStateForSession(gen2)
	moveWG.Wait()
	evMu.Lock()
	moveSeq := append([]uintptr(nil), events...)
	evMu.Unlock()
	seenUp := false
	for _, ev := range moveSeq {
		if ev == 2 {
			seenUp = true
		} else if seenUp && ev == 6 {
			t.Fatalf("emitted LeftMouseDragged(6) after LeftMouseUp(2): %v", moveSeq)
		}
	}

	// 9) UDP peer-IP session lookup matches exact peer IP only (never misattributes unmatched IP to USB or other peers).
	usbGen := registerInputSession("")
	defer unregisterInputSession(usbGen)
	if got := lookupInputSessionGenByPeer("192.168.1.10"); got != gen1 {
		t.Fatalf("UDP peer lookup for 192.168.1.10 got %d, want %d", got, gen1)
	}
	if got := lookupInputSessionGenByPeer("192.168.1.20"); got != gen2 {
		t.Fatalf("UDP peer lookup for 192.168.1.20 got %d, want %d", got, gen2)
	}
	if got := lookupInputSessionGenByPeer("10.0.0.99"); got != 0 {
		t.Fatalf("UDP unmatched IP should return 0, got %d", got)
	}

	// 10) Unattributed (sessionGen=0) drag-end / pinch-end must NOT terminate an owned gesture.
	if err := postPointer(Command{Kind: "pointer-drag-start", sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("gen1 relative drag-start failed: %v", err)
	}
	if err := handlePinchZoom(0, 1, gen1); err != nil {
		t.Fatalf("gen1 pinch began failed: %v", err)
	}
	_ = postPointer(Command{Kind: "pointer-drag-end", sessionGen: 0}, bounds)
	_ = handlePinchZoom(0, 4, 0)
	smoothPointer.mu.Lock()
	ownedStillDrag := smoothPointer.dragging
	smoothPointer.mu.Unlock()
	pinchZoomState.mu.Lock()
	ownedStillPinch := pinchZoomState.active
	pinchZoomState.mu.Unlock()
	if !ownedStillDrag || !ownedStillPinch {
		t.Fatalf("unattributed sessionGen=0 clobbered gen1 owned gesture: dragging=%v pinching=%v", ownedStillDrag, ownedStillPinch)
	}

	// 11) Duplicate relative drag-start with pending move must emit Up(2) -> Move(5) -> Down(1), never Dragged(6) after Up(2).
	evMu.Lock()
	events = events[:0]
	evMu.Unlock()
	smoothPointer.mu.Lock()
	smoothPointer.pendingDX = 5
	smoothPointer.pendingDY = 0
	smoothPointer.mu.Unlock()
	if err := postPointer(Command{Kind: "pointer-drag-start", sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("duplicate drag-start failed: %v", err)
	}
	evMu.Lock()
	dupSeq := append([]uintptr(nil), events...)
	evMu.Unlock()
	if len(dupSeq) < 3 || dupSeq[0] != 2 || dupSeq[1] != 5 || dupSeq[2] != 1 {
		t.Fatalf("expected Up(2) -> Move(5) -> Down(1) on duplicate drag-start with pending move, got %v", dupSeq)
	}

	// 12) Relative pointer-click "right" while dragging must release LeftMouseUp(2) AND execute RightDown(3)/RightUp(4).
	evMu.Lock()
	events = events[:0]
	evMu.Unlock()
	if err := postPointer(Command{Kind: "pointer-click", Value: "right", sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("relative right click during drag failed: %v", err)
	}
	evMu.Lock()
	relRightSeq := append([]uintptr(nil), events...)
	evMu.Unlock()
	if len(relRightSeq) != 3 || relRightSeq[0] != 2 || relRightSeq[1] != 3 || relRightSeq[2] != 4 {
		t.Fatalf("expected [Up(2), RightDown(3), RightUp(4)], got %v", relRightSeq)
	}
	releaseHeldPointerStateForSession(gen1)

	// 13) Late drag-start / pinch-began / click arriving AFTER session unregister must be ignored,
	// and foreign moves during another session's drag must not emit Dragged(6).
	if err := postPointer(Command{Kind: "pointer-drag-start", sessionGen: gen1}, bounds); err != nil {
		t.Fatalf("gen1 drag-start for foreign-move test failed: %v", err)
	}
	genDead := registerInputSession("192.168.1.99:50099")
	unregisterInputSession(genDead)
	releaseHeldPointerStateForSession(genDead)
	evMu.Lock()
	events = events[:0]
	evMu.Unlock()
	_ = postPointer(Command{Kind: "pointer-click", Value: "left", sessionGen: genDead}, bounds)
	_ = postPointer(Command{Kind: "pointer-abs", Value: "left", DX: 100, DY: 100, sessionGen: genDead}, bounds)
	_ = postPointer(Command{Kind: "pointer-move", DX: 5, DY: 5, sessionGen: gen2}, bounds)
	_ = postPointer(Command{Kind: "pointer-abs", Value: "move", DX: 150, DY: 150, sessionGen: gen2}, bounds)
	evMu.Lock()
	foreignEvs := append([]uintptr(nil), events...)
	evMu.Unlock()
	smoothPointer.mu.Lock()
	stillOwnedByGen1 := smoothPointer.dragging && smoothPointer.dragGen == gen1
	smoothPointer.mu.Unlock()
	if !stillOwnedByGen1 || len(foreignEvs) != 0 {
		t.Fatalf("dead click or foreign move disturbed gen1 drag: owned=%v events=%v", stillOwnedByGen1, foreignEvs)
	}
	// Same-IP reconnect (newer gen1b on 192.168.1.10) transfers drag ownership on move so old gen1 disconnect won't kill it!
	gen1b := registerInputSession("192.168.1.10:50011")
	defer unregisterInputSession(gen1b)
	if err := postPointer(Command{Kind: "pointer-move", DX: 4, DY: 0, sessionGen: gen1b}, bounds); err != nil {
		t.Fatalf("same-peer reconnect move failed: %v", err)
	}
	releaseHeldPointerStateForSession(gen1)
	smoothPointer.mu.Lock()
	transferredAlive := smoothPointer.dragging && smoothPointer.dragGen == gen1b
	smoothPointer.mu.Unlock()
	if !transferredAlive {
		t.Fatal("same-peer reconnect move did not transfer drag ownership before old gen1 disconnect")
	}
	if err := postPointer(Command{Kind: "pointer-drag-end", sessionGen: gen1b}, bounds); err != nil {
		t.Fatalf("same-peer reconnect drag-end failed: %v", err)
	}
	smoothPointer.mu.Lock()
	afterSamePeerEnd := smoothPointer.dragging
	smoothPointer.mu.Unlock()
	if afterSamePeerEnd {
		t.Fatal("same-peer reconnect drag-end failed to release drag")
	}

	// USB tunnel binding isolates USB tunneled WS/HTTP from loopback AWDL while sharing gen with USB pointer frames.
	bindTunnelAddrToInputSession("127.0.0.1:59999", usbGen)
	defer unbindTunnelAddrNow("127.0.0.1:59999")
	if got, ok := lookupInputSessionByTunnelAddr("127.0.0.1:59999"); !ok || got != usbGen {
		t.Fatalf("USB tunnel lookup got (%d, %v), want (%d, true)", got, ok, usbGen)
	}
	// Active session can adopt and finish an unowned (sessionGen=0, e.g. offline HTTP fallback) drag,
	// whereas a dead/unregistered session must NOT terminate an unowned drag.
	if err := postPointer(Command{Kind: "pointer-drag-start", sessionGen: 0}, bounds); err != nil {
		t.Fatalf("unowned drag-start failed: %v", err)
	}
	_ = postPointer(Command{Kind: "pointer-drag-end", sessionGen: genDead}, bounds)
	smoothPointer.mu.Lock()
	unownedStillDragging := smoothPointer.dragging
	smoothPointer.mu.Unlock()
	if !unownedStillDragging {
		t.Fatal("dead session unexpectedly terminated unowned drag")
	}
	if err := postPointer(Command{Kind: "pointer-move", DX: 2, DY: 0, sessionGen: gen2}, bounds); err != nil {
		t.Fatalf("gen2 move adopting unowned drag failed: %v", err)
	}
	if err := postPointer(Command{Kind: "pointer-drag-end", sessionGen: gen2}, bounds); err != nil {
		t.Fatalf("gen2 drag-end for unowned drag failed: %v", err)
	}
	smoothPointer.mu.Lock()
	afterUnownedEnd := smoothPointer.dragging
	smoothPointer.mu.Unlock()
	if afterUnownedEnd {
		t.Fatal("active session failed to end unowned HTTP-fallback drag")
	}
	// IPv6 link-local zone preservation across WS RemoteAddr and UDP AddrPort.
	v6Gen := registerInputSession("[fe80::1%en0]:51234")
	defer unregisterInputSession(v6Gen)
	v6UDP := &net.UDPAddr{IP: net.ParseIP("fe80::1"), Port: 51234, Zone: "en0"}
	if got := lookupInputSessionGenByPeer(v6UDP.AddrPort().Addr().Unmap().String()); got != v6Gen {
		t.Fatalf("IPv6 zoned UDP lookup got %d, want %d", got, v6Gen)
	}
	_ = postPointer(Command{Kind: "pointer-drag-start", sessionGen: genDead}, bounds)
	_ = handlePinchZoom(0, 1, genDead)
	smoothPointer.mu.Lock()
	deadDrag := smoothPointer.dragging
	smoothPointer.mu.Unlock()
	pinchZoomState.mu.Lock()
	deadPinch := pinchZoomState.active
	pinchZoomState.mu.Unlock()
	if deadDrag || deadPinch {
		t.Fatalf("unregistered session re-armed held state: dragging=%v pinching=%v", deadDrag, deadPinch)
	}

	// 14) Permission denied during cleanup still clears dragging state.
	if err := postPointer(Command{Kind: "pointer-abs", Value: "drag-start", DX: 100, DY: 100, sessionGen: gen2}, bounds); err != nil {
		t.Fatalf("gen2 second drag-start failed: %v", err)
	}
	permCache.allowed.Store(false)
	releaseHeldPointerStateForSession(gen2)
	smoothPointer.mu.Lock()
	afterDenied := smoothPointer.dragging
	smoothPointer.mu.Unlock()
	if afterDenied {
		t.Fatal("dragging remained true after cleanup with denied permission")
	}
}

func TestDisconnectAllConcurrentWithInitNoPanic(t *testing.T) {
	c := newTestController(t)
	rs := &RemoteServer{controller: c, token: "test-token", clients: make(map[*wsClient]struct{})}
	defer rs.Close()
	entered, resume := make(chan struct{}), make(chan struct{})
	var once sync.Once
	c.interaction = func() Interaction {
		once.Do(func() { close(entered) })
		<-resume
		return Interaction{}
	}
	srv := httptest.NewServer(rs.handler())
	defer srv.Close()

	conn, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http")+"/ws?token=test-token", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	<-entered
	rs.disconnectAll()
	close(resume)
	time.Sleep(80 * time.Millisecond)
}

func TestRemoteWSDisplayLockAndCountOnReconnect(t *testing.T) {
	c := newTestController(t)
	rs := &RemoteServer{controller: c, token: "test-token", clients: make(map[*wsClient]struct{})}
	defer rs.Close()
	srv := httptest.NewServer(rs.handler())
	defer srv.Close()

	dial := func() *websocket.Conn {
		conn, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http")+"/ws?token=test-token", nil)
		if err != nil {
			t.Fatal(err)
		}
		conn.SetReadDeadline(time.Now().Add(2 * time.Second))
		var env wsEnvelope
		if err := conn.ReadJSON(&env); err != nil {
			t.Fatal(err)
		}
		return conn
	}

	first := dial()
	pointerButtonMu.Lock()
	held := true
	defer func() {
		if held {
			pointerButtonMu.Unlock()
		}
		clearLockedPointerDisplay()
	}()
	_ = first.Close()

	deadline := time.Now().Add(time.Second)
	for {
		rs.mu.RLock()
		n := len(rs.clients)
		rs.mu.RUnlock()
		if n == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("timeout waiting for first client removal")
		}
		time.Sleep(time.Millisecond)
	}

	second := dial()
	defer second.Close()
	smoothPointer.mu.Lock()
	smoothPointer.lockedDisplayID = 123
	smoothPointer.mu.Unlock()

	held = false
	pointerButtonMu.Unlock()

	time.Sleep(60 * time.Millisecond)
	smoothPointer.mu.Lock()
	id := smoothPointer.lockedDisplayID
	smoothPointer.mu.Unlock()
	if id != 123 || c.Snapshot().RemoteClients != 1 {
		t.Fatalf("live second WS after first cleanup: lock=%d clients=%d (want lock=123 clients=1)", id, c.Snapshot().RemoteClients)
	}
}

func TestPointerAbsSeqOrderingWrapAndMouseButtons(t *testing.T) {
	// 1) Verify mouse button mappings for left/right/middle/back/forward
	cases := []struct {
		btn      string
		wantDown uint32
		wantUp   uint32
		wantNum  uint32
		wantOK   bool
	}{
		{"left", 1, 2, 0, true},
		{"", 1, 2, 0, true},
		{"right", 3, 4, 1, true},
		{"middle", 25, 26, 2, true},
		{"back", 25, 26, 3, true},
		{"forward", 25, 26, 4, true},
		{"unknown", 0, 0, 0, false},
	}
	for _, tc := range cases {
		d, u, num, ok := resolveMouseClickEventTypes(tc.btn)
		if d != tc.wantDown || u != tc.wantUp || num != tc.wantNum || ok != tc.wantOK {
			t.Fatalf("resolveMouseClickEventTypes(%q) = (%d,%d,%d,%v), want (%d,%d,%d,%v)",
				tc.btn, d, u, num, ok, tc.wantDown, tc.wantUp, tc.wantNum, tc.wantOK)
		}
	}

	// 2) Verify monotonic uint32 seq ordering, wrap-around, staleness reset, and click watermark advance
	smoothPointer.mu.Lock()
	smoothPointer.absSeqBySession = nil
	t0 := time.Now()
	const sess uint64 = 9001

	if !acceptPointerAbsSeqLocked(sess, 0, true, t0) {
		t.Fatal("legacy seq=0 move must always be accepted")
	}
	if !acceptPointerAbsSeqLocked(sess, 10, true, t0) {
		t.Fatal("first sequenced move (seq=10) should be accepted")
	}
	if acceptPointerAbsSeqLocked(sess, 10, true, t0.Add(5*time.Millisecond)) {
		t.Fatal("duplicate seq=10 move should be dropped")
	}
	if acceptPointerAbsSeqLocked(sess, 9, true, t0.Add(10*time.Millisecond)) {
		t.Fatal("out-of-order seq=9 move should be dropped")
	}
	if !acceptPointerAbsSeqLocked(sess, 12, false, t0.Add(15*time.Millisecond)) {
		t.Fatal("click with seq=12 should be accepted")
	}
	if acceptPointerAbsSeqLocked(sess, 11, true, t0.Add(20*time.Millisecond)) {
		t.Fatal("delayed move seq=11 after click seq=12 should be dropped")
	}
	// Click arriving slightly out of order must STILL be accepted (never drop clicks!) without regressing watermark.
	if !acceptPointerAbsSeqLocked(sess, 11, false, t0.Add(25*time.Millisecond)) {
		t.Fatal("non-move click must never be dropped even if seq < lastSeq")
	}
	if smoothPointer.absSeqBySession[sess].seq != 12 {
		t.Fatalf("out-of-order click regressed watermark to %d, want 12", smoothPointer.absSeqBySession[sess].seq)
	}
	// uint32 wrap-around across 0xFFFFFFFF -> 1
	smoothPointer.absSeqBySession[sess] = absSeqEntry{seq: 0xFFFFFFFF, at: t0.Add(30 * time.Millisecond)}
	if !acceptPointerAbsSeqLocked(sess, 1, true, t0.Add(35*time.Millisecond)) {
		t.Fatal("wrap-around seq=1 after 0xFFFFFFFF should be accepted")
	}
	if acceptPointerAbsSeqLocked(sess, 0xFFFFFFFF, true, t0.Add(40*time.Millisecond)) {
		t.Fatal("pre-wrap seq=0xFFFFFFFF after wrap to 1 should be dropped")
	}
	// Freshness window (>2s) resets sequence cleanly after client restart
	if !acceptPointerAbsSeqLocked(sess, 1, true, t0.Add(3*time.Second)) {
		t.Fatal("seq=1 after >2s idle should be accepted")
	}
	smoothPointer.mu.Unlock()

	// Session disconnect cleanup removes the entry cleanly
	releaseHeldPointerStateForSession(sess)
	smoothPointer.mu.Lock()
	_, stillThere := smoothPointer.absSeqBySession[sess]
	smoothPointer.mu.Unlock()
	if stillThere {
		t.Fatal("releaseHeldPointerStateForSession did not clean up absSeqBySession entry")
	}
}

func TestPointerAbsConcurrentSeqNoBackwardPost(t *testing.T) {
	if err := loadPointer(); err != nil {
		t.Fatal(err)
	}
	origPost := quartz.post
	origWarp := quartz.warpCursor
	origAllowed := permCache.allowed.Load()
	origChecked := permCache.checkedUnixNano.Load()
	t.Cleanup(func() {
		quartz.post = origPost
		quartz.warpCursor = origWarp
		permCache.allowed.Store(origAllowed)
		permCache.checkedUnixNano.Store(origChecked)
	})

	permCache.allowed.Store(true)
	permCache.checkedUnixNano.Store(time.Now().Add(time.Minute).UnixNano())
	quartz.warpCursor = func(cursorPoint) int32 { return 0 }

	bounds := mygo.Rectangle{X: 0, Y: 0, Width: 1920, Height: 1080}
	for iter := 0; iter < 30; iter++ {
		var mu sync.Mutex
		var postedX []float64
		startGate := make(chan struct{})
		entered100 := make(chan struct{}, 1)

		quartz.post = func(_ uint32, ev uintptr) {
			pt := quartz.location(ev)
			if pt.X == 100 {
				select {
				case entered100 <- struct{}{}:
				default:
				}
				// Slow down seq=100 posting to aggressively expose any unlock-before-post race.
				time.Sleep(4 * time.Millisecond)
			}
			mu.Lock()
			postedX = append(postedX, pt.X)
			mu.Unlock()
		}

		sess := uint64(0) // sessionGen=0 bypasses active input session lookup
		smoothPointer.mu.Lock()
		smoothPointer.absSeqBySession = nil
		smoothPointer.dragging = false
		smoothPointer.dragGen = 0
		smoothPointer.lockedDisplayID = 0
		smoothPointer.mu.Unlock()

		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			<-startGate
			if err := postPointer(Command{Kind: "pointer-abs", Value: "move", DX: 100, DY: 100, Seq: 100, sessionGen: sess}, bounds); err != nil {
				t.Errorf("seq=100 failed: %v", err)
			}
		}()
		go func() {
			defer wg.Done()
			<-startGate
			// Alternate tight overlap and post-entry overlap across iterations
			if iter%2 == 0 {
				select {
				case <-entered100:
				case <-time.After(2 * time.Millisecond):
				}
			}
			if err := postPointer(Command{Kind: "pointer-abs", Value: "move", DX: 200, DY: 200, Seq: 101, sessionGen: sess}, bounds); err != nil {
				t.Errorf("seq=101 failed: %v", err)
			}
		}()
		close(startGate)
		wg.Wait()

		mu.Lock()
		seen200 := false
		for _, x := range postedX {
			if x == 200 {
				seen200 = true
			} else if x == 100 && seen200 {
				mu.Unlock()
				t.Fatalf("iter %d: backward Quartz post detected! postedX=%v (seq=100 posted after seq=101)", iter, postedX)
			}
		}
		if len(postedX) == 0 || postedX[len(postedX)-1] != 200 {
			mu.Unlock()
			t.Fatalf("iter %d: final cursor X must be 200 (seq=101), got postedX=%v", iter, postedX)
		}
		mu.Unlock()
	}
}
