package main

import (
	"testing"

	"github.com/ebitengine/purego"
	"github.com/egoist/mygo"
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
}
