//go:build darwin

package main

import (
	"runtime"
	"sync"

	"github.com/ebitengine/purego"
)

// NSActivityUserInitiatedAllowingIdleSystemSleep (0x00EFFFFF) | NSActivityLatencyCritical (0xFF00000000):
// Disables macOS App Nap (PRI 28T throttling) and aggressive timer coalescing even when the TV
// window is hidden/minimized (headless mode), while STILL allowing normal idle display/system sleep.
const nsActivityLowLatencyAllowingIdleSleep uint64 = 0x000000FF00EFFFFF

var appNapState struct {
	mu       sync.Mutex
	once     sync.Once
	ok       bool
	getClass func(string) uintptr
	selReg   func(string) uintptr
	poolPush func() uintptr
	poolPop  func(uintptr)
	msg0     func(uintptr, uintptr) uintptr
	msg1     func(uintptr, uintptr, uintptr) uintptr
	msg1CStr func(uintptr, uintptr, *byte) uintptr
	msgBegin func(uintptr, uintptr, uint64, uintptr) uintptr
	token    uintptr
}

func loadAppNapRuntime() bool {
	appNapState.once.Do(func() {
		_, _ = purego.Dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		objc, err := purego.Dlopen("/usr/lib/libobjc.A.dylib", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		syms := []struct {
			fn   any
			name string
		}{
			{&appNapState.getClass, "objc_getClass"},
			{&appNapState.selReg, "sel_registerName"},
			{&appNapState.poolPush, "objc_autoreleasePoolPush"},
			{&appNapState.poolPop, "objc_autoreleasePoolPop"},
			{&appNapState.msg0, "objc_msgSend"},
			{&appNapState.msg1, "objc_msgSend"},
			{&appNapState.msg1CStr, "objc_msgSend"},
			{&appNapState.msgBegin, "objc_msgSend"},
		}
		for _, s := range syms {
			addr, err := purego.Dlsym(objc, s.name)
			if err != nil {
				return
			}
			purego.RegisterFunc(s.fn, addr)
		}
		appNapState.ok = true
	})
	return appNapState.ok
}

// beginAppNapPrevention registers a Foundation NSProcessInfo activity assertion so macOS
// never puts Living Room into App Nap / timer coalescing when running headless/hidden.
func beginAppNapPrevention() bool {
	if !loadAppNapRuntime() {
		return false
	}
	appNapState.mu.Lock()
	defer appNapState.mu.Unlock()
	if appNapState.token != 0 {
		return true
	}

	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	pool := appNapState.poolPush()
	defer appNapState.poolPop(pool)

	clsProcessInfo := appNapState.getClass("NSProcessInfo")
	clsNSString := appNapState.getClass("NSString")
	if clsProcessInfo == 0 || clsNSString == 0 {
		return false
	}
	procInfo := appNapState.msg0(clsProcessInfo, appNapState.selReg("processInfo"))
	if procInfo == 0 {
		return false
	}
	reasonBytes := append([]byte("Low-latency 120Hz remote pointer and media server"), 0)
	nsReason := appNapState.msg1CStr(clsNSString, appNapState.selReg("stringWithUTF8String:"), &reasonBytes[0])
	if nsReason == 0 {
		return false
	}
	tok := appNapState.msgBegin(
		procInfo,
		appNapState.selReg("beginActivityWithOptions:reason:"),
		nsActivityLowLatencyAllowingIdleSleep,
		nsReason,
	)
	if tok == 0 {
		return false
	}
	// Retain the autoreleased assertion token before popping the autorelease pool.
	appNapState.token = appNapState.msg0(tok, appNapState.selReg("retain"))
	return appNapState.token != 0
}

func endAppNapPrevention() {
	if !loadAppNapRuntime() {
		return
	}
	appNapState.mu.Lock()
	tok := appNapState.token
	appNapState.token = 0
	appNapState.mu.Unlock()
	if tok == 0 {
		return
	}

	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	pool := appNapState.poolPush()
	defer appNapState.poolPop(pool)

	clsProcessInfo := appNapState.getClass("NSProcessInfo")
	if clsProcessInfo != 0 {
		if procInfo := appNapState.msg0(clsProcessInfo, appNapState.selReg("processInfo")); procInfo != 0 {
			_ = appNapState.msg1(procInfo, appNapState.selReg("endActivity:"), tok)
		}
	}
	_ = appNapState.msg0(tok, appNapState.selReg("release"))
}

func isAppNapPrevented() bool {
	appNapState.mu.Lock()
	defer appNapState.mu.Unlock()
	return appNapState.token != 0
}
