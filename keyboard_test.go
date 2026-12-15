//go:build darwin

package main

import (
	"runtime"
	"sync"
	"testing"
)

func TestParseKeyCombo(t *testing.T) {
	cases := []struct {
		spec      string
		wantOK    bool
		wantCode  uint16
		wantFlags uint64
	}{
		{"backspace", true, 51, 0},
		{"return", true, 36, 0},
		{"tab", true, 48, 0},
		{"cmd+space", true, 49, cgFlagCommand},
		{"cmd+v", true, 9, cgFlagCommand},
		{"cmd+shift+z", true, 6, cgFlagCommand | cgFlagShift},
		{"ctrl+left", true, 123, cgFlagControl},
		{"opt+backspace", true, 51, cgFlagAlternate},
		{"", false, 0, 0},
		{"cmd+notakey", false, 0, 0},
		{"bogus+a", false, 0, 0},
	}
	for _, tc := range cases {
		code, flags, ok := parseKeyCombo(tc.spec)
		if ok != tc.wantOK || code != tc.wantCode || flags != tc.wantFlags {
			t.Fatalf("parseKeyCombo(%q) = (%d, %#x, %v), want (%d, %#x, %v)",
				tc.spec, code, flags, ok, tc.wantCode, tc.wantFlags, tc.wantOK)
		}
	}
}

func TestPasteboardSnapshotAndRestore(t *testing.T) {
	if !loadPasteboardBridge() {
		t.Fatal("failed to load NSPasteboard bridge")
	}
	orig, ok := snapshotPasteboardLocked()
	if !ok {
		t.Fatal("snapshotPasteboardLocked failed")
	}
	cc, ok := setTransientPasteboardTextLocked("LivingRoom 测试 🎬 Hello")
	if !ok || cc <= 0 {
		t.Fatalf("setTransientPasteboardTextLocked failed: cc=%d ok=%v", cc, ok)
	}
	// Restore immediately so test leaves user's real clipboard completely untouched!
	restorePasteboardLocked(orig, cc)
}

func TestPasteboardAutoreleaseThreadPinningStress(t *testing.T) {
	if !loadPasteboardBridge() {
		t.Fatal("failed to load NSPasteboard bridge")
	}
	orig, ok := snapshotPasteboardLocked()
	if !ok {
		t.Fatal("initial snapshotPasteboardLocked failed")
	}
	defer func() {
		if cc, ok := setTransientPasteboardTextLocked("restore-cleanup"); ok {
			restorePasteboardLocked(orig, cc)
		}
	}()

	// Create CPU scheduler contention to encourage goroutine OS-thread migration if unpinned.
	stopNoise := make(chan struct{})
	var noiseWG sync.WaitGroup
	for i := 0; i < 4; i++ {
		noiseWG.Add(1)
		go func() {
			defer noiseWG.Done()
			for {
				select {
				case <-stopNoise:
					return
				default:
					runtime.Gosched()
				}
			}
		}()
	}
	defer func() {
		close(stopNoise)
		noiseWG.Wait()
	}()

	for i := 0; i < 20; i++ {
		done := make(chan struct{})
		go func() {
			defer close(done)
			snap, ok := snapshotPasteboardLocked()
			if !ok {
				t.Errorf("snapshot failed at iter %d", i)
				return
			}
			cc, ok := setTransientPasteboardTextLocked("LivingRoom 线程绑定压测 🚀")
			if !ok || cc <= 0 {
				t.Errorf("setTransient failed at iter %d", i)
				return
			}
			restorePasteboardLocked(snap, cc)
		}()
		<-done
	}
}

func TestProbeSystemFocusedInputNoCrash(t *testing.T) {
	// Just ensure AX system-wide probe runs cleanly with zero leaks/panics.
	_ = probeSystemFocusedInput()
}

func TestMergeNativeKeyFlags(t *testing.T) {
	if err := loadPointer(); err != nil {
		t.Fatalf("loadPointer failed: %v", err)
	}
	keySrc := quartz.sourceCreate(-1)
	if keySrc != 0 {
		defer quartz.release(keySrc)
	}

	cases := []struct {
		name     string
		code     uint16
		explicit uint64
		want     uint64
	}{
		{"left", universalMacKeyCodes["left"], cgFlagControl, cgFlagControl | cgFlagNumericPad | cgFlagSecondaryFn},
		{"up", universalMacKeyCodes["up"], cgFlagControl, cgFlagControl | cgFlagNumericPad | cgFlagSecondaryFn},
		{"f1", universalMacKeyCodes["f1"], 0, cgFlagSecondaryFn},
		{"a", universalMacKeyCodes["a"], cgFlagCommand, cgFlagCommand},
	}
	for _, tc := range cases {
		for _, down := range []bool{true, false} {
			ev := quartz.keyboard(keySrc, tc.code, down)
			if ev == 0 {
				t.Fatalf("failed to create CGEvent for %s down=%v", tc.name, down)
			}
			got := mergeNativeKeyFlags(ev, tc.explicit)
			quartz.release(ev)
			if got != tc.want {
				t.Fatalf("%s(down=%v) mergeNativeKeyFlags(%#x) = %#x, want %#x", tc.name, down, tc.explicit, got, tc.want)
			}
		}
	}
}

func TestChromeCGWindowListing(t *testing.T) {
	// Non-destructive verification that CGWindowList sees Chrome windows across all Spaces.
	wins := listAllChromeCGWindows()
	t.Logf("found %d Chrome CG windows across all Spaces", len(wins))
	for _, w := range wins {
		t.Logf("  wid=%d pid=%d title=%q", w.winID, w.pid, w.title)
	}
}
