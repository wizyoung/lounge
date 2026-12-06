//go:build darwin

package main

import (
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/egoist/mygo"
)

var axBridge struct {
	once          sync.Once
	ok            bool
	cfStrCreate   func(uintptr, string, uint32) uintptr
	cfStrGet      func(uintptr, *byte, int64, uint32) bool
	cfStrTypeID   func() uintptr
	cfURLTypeID   func() uintptr
	cfURLGetStr   func(uintptr) uintptr
	cfGetTypeID   func(uintptr) uintptr
	cfEqual       func(uintptr, uintptr) bool
	cfArrCount    func(uintptr) int64
	cfArrAt       func(uintptr, int64) uintptr
	cfDictGetVal  func(uintptr, uintptr) uintptr
	cfNumGetVal   func(uintptr, int32, uintptr) bool
	cfRelease     func(uintptr)
	cfBoolTrue    uintptr
	cfBoolFalse   uintptr
	cgWinListCopy func(uint32, uint32) uintptr
	axCreateApp   func(int32) uintptr
	axCopyAttr    func(uintptr, uintptr, *uintptr) int32
	axSetAttr     func(uintptr, uintptr, uintptr) int32
	axIsSettable  func(uintptr, uintptr, *uint8) int32
	axElemAtPos   func(uintptr, float32, float32, *uintptr) int32
	axPerform     func(uintptr, uintptr) int32
	axGetWindowID func(uintptr, *uint32) int32
	axValueCreate func(int32, unsafe.Pointer) uintptr
	axValueGetVal func(uintptr, int32, unsafe.Pointer) bool
}

var chromeAXManualMu sync.Mutex
var chromeAXManualPIDs = map[int32]bool{}

func loadAXBridge() bool {
	axBridge.once.Do(func() {
		cf, err := purego.Dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		cg, err := purego.Dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		ax, err := purego.Dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		syms := []struct {
			fn   any
			lib  uintptr
			name string
		}{
			{&axBridge.cfStrCreate, cf, "CFStringCreateWithCString"},
			{&axBridge.cfStrGet, cf, "CFStringGetCString"},
			{&axBridge.cfStrTypeID, cf, "CFStringGetTypeID"},
			{&axBridge.cfURLTypeID, cf, "CFURLGetTypeID"},
			{&axBridge.cfURLGetStr, cf, "CFURLGetString"},
			{&axBridge.cfGetTypeID, cf, "CFGetTypeID"},
			{&axBridge.cfEqual, cf, "CFEqual"},
			{&axBridge.cfArrCount, cf, "CFArrayGetCount"},
			{&axBridge.cfArrAt, cf, "CFArrayGetValueAtIndex"},
			{&axBridge.cfDictGetVal, cf, "CFDictionaryGetValue"},
			{&axBridge.cfNumGetVal, cf, "CFNumberGetValue"},
			{&axBridge.cfRelease, cf, "CFRelease"},
			{&axBridge.cgWinListCopy, cg, "CGWindowListCopyWindowInfo"},
			{&axBridge.axCreateApp, ax, "AXUIElementCreateApplication"},
			{&axBridge.axCopyAttr, ax, "AXUIElementCopyAttributeValue"},
			{&axBridge.axSetAttr, ax, "AXUIElementSetAttributeValue"},
			{&axBridge.axIsSettable, ax, "AXUIElementIsAttributeSettable"},
			{&axBridge.axElemAtPos, ax, "AXUIElementCopyElementAtPosition"},
			{&axBridge.axPerform, ax, "AXUIElementPerformAction"},
			{&axBridge.axGetWindowID, ax, "_AXUIElementGetWindow"},
			{&axBridge.axValueCreate, ax, "AXValueCreate"},
			{&axBridge.axValueGetVal, ax, "AXValueGetValue"},
		}
		for _, s := range syms {
			addr, err := purego.Dlsym(s.lib, s.name)
			if err != nil {
				return
			}
			purego.RegisterFunc(s.fn, addr)
		}
		objc, err := purego.Dlopen("/usr/lib/libobjc.A.dylib", purego.RTLD_LAZY)
		if err != nil {
			return
		}
		var objcGetClass func(string) uintptr
		var selRegister func(string) uintptr
		var msgSendBool func(uintptr, uintptr, uint8) uintptr
		for _, s := range []struct {
			fn   any
			name string
		}{
			{&objcGetClass, "objc_getClass"},
			{&selRegister, "sel_registerName"},
			{&msgSendBool, "objc_msgSend"},
		} {
			addr, err := purego.Dlsym(objc, s.name)
			if err != nil {
				return
			}
			purego.RegisterFunc(s.fn, addr)
		}
		// [NSNumber numberWithBool:YES] is toll-free bridged to kCFBooleanTrue on macOS (go vet clean!).
		nsNumCls := objcGetClass("NSNumber")
		selNumBool := selRegister("numberWithBool:")
		if nsNumCls == 0 || selNumBool == 0 {
			return
		}
		axBridge.cfBoolTrue = msgSendBool(nsNumCls, selNumBool, 1)
		axBridge.cfBoolFalse = msgSendBool(nsNumCls, selNumBool, 0)
		if axBridge.cfBoolTrue == 0 || axBridge.cfBoolFalse == 0 {
			return
		}
		axBridge.ok = true
	})
	return axBridge.ok
}

func makeCFStr(s string) uintptr {
	const kCFStringEncodingUTF8 uint32 = 0x08000100
	return axBridge.cfStrCreate(0, s, kCFStringEncodingUTF8)
}

func readCFStr(ref uintptr) string {
	if ref == 0 {
		return ""
	}
	var buf [512]byte
	const kCFStringEncodingUTF8 uint32 = 0x08000100
	if axBridge.cfStrGet(ref, &buf[0], int64(len(buf)), kCFStringEncodingUTF8) {
		for i, b := range buf {
			if b == 0 {
				return string(buf[:i])
			}
		}
	}
	return ""
}

func readCFInt64(ref uintptr) (int64, bool) {
	if ref == 0 {
		return 0, false
	}
	const kCFNumberSInt64Type int32 = 4
	var val int64
	if axBridge.cfNumGetVal(ref, kCFNumberSInt64Type, uintptr(unsafe.Pointer(&val))) {
		return val, true
	}
	return 0, false
}

func readCFFloat64(ref uintptr) (float64, bool) {
	if ref == 0 {
		return 0, false
	}
	const kCFNumberFloat64Type int32 = 6
	var val float64
	if axBridge.cfNumGetVal(ref, kCFNumberFloat64Type, uintptr(unsafe.Pointer(&val))) {
		return val, true
	}
	return 0, false
}

func chromePIDs() []int32 {
	out, err := exec.Command("/usr/bin/pgrep", "-x", "Google Chrome").Output()
	if err != nil {
		return nil
	}
	var pids []int32
	for _, line := range strings.Fields(string(out)) {
		if v, err := strconv.Atoi(line); err == nil && v > 0 {
			pids = append(pids, int32(v))
		}
	}
	return pids
}

type chromeWinInfo struct {
	pid    int32
	winID  uint32
	title  string
	bounds mygo.Rectangle
}

// listAllChromeCGWindows returns EVERY real Google Chrome window across ALL macOS Spaces
// (including FullScreen Chrome --app windows on other Spaces that AXWindows hides!).
func listAllChromeCGWindows() []chromeWinInfo {
	if !loadAXBridge() {
		return nil
	}
	const kCGWindowListExcludeDesktopElements uint32 = 1 << 4
	arr := axBridge.cgWinListCopy(kCGWindowListExcludeDesktopElements, 0)
	if arr == 0 {
		return nil
	}
	defer axBridge.cfRelease(arr)

	kOwner := makeCFStr("kCGWindowOwnerName")
	kPID := makeCFStr("kCGWindowOwnerPID")
	kNum := makeCFStr("kCGWindowNumber")
	kLayer := makeCFStr("kCGWindowLayer")
	kName := makeCFStr("kCGWindowName")
	kBounds := makeCFStr("kCGWindowBounds")
	kX := makeCFStr("X")
	kY := makeCFStr("Y")
	kW := makeCFStr("Width")
	kH := makeCFStr("Height")
	defer axBridge.cfRelease(kOwner)
	defer axBridge.cfRelease(kPID)
	defer axBridge.cfRelease(kNum)
	defer axBridge.cfRelease(kLayer)
	defer axBridge.cfRelease(kName)
	defer axBridge.cfRelease(kBounds)
	defer axBridge.cfRelease(kX)
	defer axBridge.cfRelease(kY)
	defer axBridge.cfRelease(kW)
	defer axBridge.cfRelease(kH)

	var result []chromeWinInfo
	count := axBridge.cfArrCount(arr)
	for i := int64(0); i < count; i++ {
		dict := axBridge.cfArrAt(arr, i)
		if dict == 0 {
			continue
		}
		owner := readCFStr(axBridge.cfDictGetVal(dict, kOwner))
		if owner != "Google Chrome" {
			continue
		}
		layer, ok := readCFInt64(axBridge.cfDictGetVal(dict, kLayer))
		if !ok || layer != 0 {
			continue
		}
		// Skip tiny 1x1 helper windows and 24-44px macOS FullScreen toolbar overlay strips
		var winBounds mygo.Rectangle
		boundsDict := axBridge.cfDictGetVal(dict, kBounds)
		if boundsDict != 0 {
			x, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kX))
			y, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kY))
			w, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kW))
			h, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kH))
			if w < 180 || h < 120 {
				continue
			}
			winBounds = mygo.Rectangle{
				X:      int(x),
				Y:      int(y),
				Width:  int(w),
				Height: int(h),
			}
		}
		wid, ok1 := readCFInt64(axBridge.cfDictGetVal(dict, kNum))
		pid, ok2 := readCFInt64(axBridge.cfDictGetVal(dict, kPID))
		if !ok1 || !ok2 || wid <= 0 || pid <= 0 {
			continue
		}
		title := strings.TrimSpace(readCFStr(axBridge.cfDictGetVal(dict, kName)))
		result = append(result, chromeWinInfo{
			pid:    int32(pid),
			winID:  uint32(wid),
			title:  title,
			bounds: winBounds,
		})
	}
	return result
}

func findChromeCGWindow(winID uint32) (chromeWinInfo, bool) {
	for _, w := range listAllChromeCGWindows() {
		if w.winID == winID {
			return w, true
		}
	}
	return chromeWinInfo{}, false
}

// listChromeWindows lists Chrome windows visible on the CURRENT macOS Space via Accessibility.
func listChromeWindows() []chromeWinInfo {
	if !loadAXBridge() || !pointerPermissionFast() {
		return nil
	}
	attrWins := makeCFStr("AXWindows")
	attrTitle := makeCFStr("AXTitle")
	defer axBridge.cfRelease(attrWins)
	defer axBridge.cfRelease(attrTitle)

	var result []chromeWinInfo
	for _, pid := range chromePIDs() {
		axApp := axBridge.axCreateApp(pid)
		if axApp == 0 {
			continue
		}
		var arr uintptr
		if axBridge.axCopyAttr(axApp, attrWins, &arr) == 0 && arr != 0 {
			count := axBridge.cfArrCount(arr)
			for i := int64(0); i < count; i++ {
				w := axBridge.cfArrAt(arr, i)
				if w == 0 {
					continue
				}
				var wid uint32
				if axBridge.axGetWindowID(w, &wid) != 0 || wid == 0 {
					continue
				}
				var titleRef uintptr
				title := ""
				if axBridge.axCopyAttr(w, attrTitle, &titleRef) == 0 && titleRef != 0 {
					title = readCFStr(titleRef)
					axBridge.cfRelease(titleRef)
				}
				result = append(result, chromeWinInfo{pid: pid, winID: wid, title: title})
			}
			axBridge.cfRelease(arr)
		}
		axBridge.cfRelease(axApp)
	}
	return result
}

func snapshotChromeWindowIDs() map[uint32]bool {
	m := make(map[uint32]bool)
	for _, w := range listAllChromeCGWindows() {
		m[w.winID] = true
	}
	for _, w := range listChromeWindows() {
		m[w.winID] = true
	}
	return m
}

func isRegularChromeWindowTitle(title string) bool {
	t := strings.TrimSpace(title)
	if t == "" {
		return false
	}
	// Normal Chrome tabbed windows end with "- Google Chrome"; Chrome --app windows never have this suffix!
	return strings.HasSuffix(t, "Google Chrome") || t == "新标签页" || t == "New Tab"
}

func performOnChromeWindow(pid int32, targetWinID uint32, action func(axApp, axWin uintptr) bool) bool {
	if !loadAXBridge() || !pointerPermissionFast() || pid <= 0 || targetWinID == 0 {
		return false
	}
	axApp := axBridge.axCreateApp(pid)
	if axApp == 0 {
		return false
	}
	defer axBridge.cfRelease(axApp)

	attrWins := makeCFStr("AXWindows")
	defer axBridge.cfRelease(attrWins)

	var arr uintptr
	if axBridge.axCopyAttr(axApp, attrWins, &arr) != 0 || arr == 0 {
		return false
	}
	defer axBridge.cfRelease(arr)

	count := axBridge.cfArrCount(arr)
	for i := int64(0); i < count; i++ {
		w := axBridge.cfArrAt(arr, i)
		if w == 0 {
			continue
		}
		var wid uint32
		if axBridge.axGetWindowID(w, &wid) == 0 && wid == targetWinID {
			return action(axApp, w)
		}
	}
	return false
}

// pressChromeWindowMenuItem clicks the matchIdx-th window matching targetTitle inside Chrome's
// native macOS "Window"/"窗口" menu. Because Chrome's Window menu lists EVERY open window across
// ALL macOS Spaces, this reliably switches macOS to any FullScreen Chrome --app Space without
// AppleScript permissions! Returns (pressed, totalMatches).
func pressChromeWindowMenuItem(pid int32, targetTitle string, matchIdx int) (bool, int) {
	if pid <= 0 || targetTitle == "" || !loadAXBridge() || !pointerPermissionFast() {
		return false, 0
	}
	axApp := axBridge.axCreateApp(pid)
	if axApp == 0 {
		return false, 0
	}
	defer axBridge.cfRelease(axApp)

	attrMenuBar := makeCFStr("AXMenuBar")
	attrChildren := makeCFStr("AXChildren")
	attrTitle := makeCFStr("AXTitle")
	attrFront := makeCFStr("AXFrontmost")
	actPress := makeCFStr("AXPress")
	defer axBridge.cfRelease(attrMenuBar)
	defer axBridge.cfRelease(attrChildren)
	defer axBridge.cfRelease(attrTitle)
	defer axBridge.cfRelease(attrFront)
	defer axBridge.cfRelease(actPress)

	var menuBar uintptr
	if axBridge.axCopyAttr(axApp, attrMenuBar, &menuBar) != 0 || menuBar == 0 {
		return false, 0
	}
	defer axBridge.cfRelease(menuBar)

	var topItems uintptr
	if axBridge.axCopyAttr(menuBar, attrChildren, &topItems) != 0 || topItems == 0 {
		return false, 0
	}
	defer axBridge.cfRelease(topItems)

	want := strings.TrimSpace(targetTitle)

	topCount := axBridge.cfArrCount(topItems)
	for i := int64(0); i < topCount; i++ {
		barItem := axBridge.cfArrAt(topItems, i)
		if barItem == 0 {
			continue
		}
		var btRef uintptr
		if axBridge.axCopyAttr(barItem, attrTitle, &btRef) != 0 || btRef == 0 {
			continue
		}
		bt := strings.TrimSpace(readCFStr(btRef))
		axBridge.cfRelease(btRef)
		if bt != "Window" && bt != "窗口" {
			continue
		}

		var submenus uintptr
		if axBridge.axCopyAttr(barItem, attrChildren, &submenus) != 0 || submenus == 0 {
			continue
		}
		subCount := axBridge.cfArrCount(submenus)
		for j := int64(0); j < subCount; j++ {
			sm := axBridge.cfArrAt(submenus, j)
			if sm == 0 {
				continue
			}
			var mitems uintptr
			if axBridge.axCopyAttr(sm, attrChildren, &mitems) != 0 || mitems == 0 {
				continue
			}
			var exactMatches []uintptr
			var fuzzyMatches []uintptr
			mCount := axBridge.cfArrCount(mitems)
			for k := int64(0); k < mCount; k++ {
				mi := axBridge.cfArrAt(mitems, k)
				if mi == 0 {
					continue
				}
				var mtRef uintptr
				if axBridge.axCopyAttr(mi, attrTitle, &mtRef) != 0 || mtRef == 0 {
					continue
				}
				mt := strings.TrimSpace(readCFStr(mtRef))
				axBridge.cfRelease(mtRef)
				if mt == "" {
					continue
				}
				if mt == want {
					exactMatches = append(exactMatches, mi)
				} else if (strings.Contains(mt, want) || strings.Contains(want, mt)) && len(mt) >= 3 {
					fuzzyMatches = append(fuzzyMatches, mi)
				}
			}
			candidates := exactMatches
			if len(candidates) == 0 {
				candidates = fuzzyMatches
			}
			if matchIdx >= 0 && matchIdx < len(candidates) {
				_ = axBridge.axSetAttr(axApp, attrFront, axBridge.cfBoolTrue)
				ok := axBridge.axPerform(candidates[matchIdx], actPress) == 0
				n := len(candidates)
				axBridge.cfRelease(mitems)
				axBridge.cfRelease(submenus)
				return ok, n
			}
			axBridge.cfRelease(mitems)
		}
		axBridge.cfRelease(submenus)
	}
	return false, 0
}

func switchSpaceToChromeWindow(cgWin chromeWinInfo) bool {
	for attempt := 0; attempt < 8; attempt++ {
		pressed, total := pressChromeWindowMenuItem(cgWin.pid, cgWin.title, attempt)
		if !pressed {
			return false
		}
		deadline := time.Now().Add(1100 * time.Millisecond)
		for time.Now().Before(deadline) {
			for _, w := range listChromeWindows() {
				if w.winID == cgWin.winID {
					return true
				}
			}
			time.Sleep(70 * time.Millisecond)
		}
		if attempt+1 >= total {
			break
		}
	}
	return false
}

// moveAXWindowToRect deterministically places an AXWindow onto targetArea using a 2-step
// AXPosition -> AXSize -> AXPosition sequence so macOS cleanly handles Retina 2x <-> 1x HDMI
// scale factor transitions even when Chrome ignores --window-position.
func moveAXWindowToRect(axWin uintptr, targetArea mygo.Rectangle) bool {
	if axWin == 0 || targetArea.Width <= 0 || targetArea.Height <= 0 || !loadAXBridge() {
		return false
	}
	const (
		kAXValueCGPointType int32 = 1
		kAXValueCGSizeType  int32 = 2
	)
	inset := insetRectForArea(targetArea)
	pt := cursorPoint{X: float64(inset.X), Y: float64(inset.Y)}
	sz := cgSize{W: float64(inset.Width), H: float64(inset.Height)}

	attrPos := makeCFStr("AXPosition")
	attrSize := makeCFStr("AXSize")
	defer axBridge.cfRelease(attrPos)
	defer axBridge.cfRelease(attrSize)

	valPos1 := axBridge.axValueCreate(kAXValueCGPointType, unsafe.Pointer(&pt))
	valSize := axBridge.axValueCreate(kAXValueCGSizeType, unsafe.Pointer(&sz))
	valPos2 := axBridge.axValueCreate(kAXValueCGPointType, unsafe.Pointer(&pt))
	if valPos1 != 0 {
		defer axBridge.cfRelease(valPos1)
	}
	if valSize != 0 {
		defer axBridge.cfRelease(valSize)
	}
	if valPos2 != 0 {
		defer axBridge.cfRelease(valPos2)
	}
	if valPos1 == 0 || valSize == 0 || valPos2 == 0 {
		return false
	}

	ok1 := axBridge.axSetAttr(axWin, attrPos, valPos1) == 0
	time.Sleep(55 * time.Millisecond)
	_ = axBridge.axSetAttr(axWin, attrSize, valSize)
	time.Sleep(55 * time.Millisecond)
	ok2 := axBridge.axSetAttr(axWin, attrPos, valPos2) == 0
	time.Sleep(130 * time.Millisecond)
	return ok1 || ok2
}

// enterAXFullScreen reliably transitions axWin into macOS FullScreen on its current display,
// retrying across macOS Space-switch animations (e.g. when moving a window onto a TV display
// that was showing Lounge's FullScreen Space and needs ~500ms to glide to Desktop Space first).
func enterAXFullScreen(axApp, axWin uintptr) bool {
	if axApp == 0 || axWin == 0 || !loadAXBridge() {
		return false
	}
	attrMain := makeCFStr("AXMain")
	attrFront := makeCFStr("AXFrontmost")
	attrFS := makeCFStr("AXFullScreen")
	actRaise := makeCFStr("AXRaise")
	defer axBridge.cfRelease(attrMain)
	defer axBridge.cfRelease(attrFront)
	defer axBridge.cfRelease(attrFS)
	defer axBridge.cfRelease(actRaise)

	isFS := func() bool {
		var fsRef uintptr
		if axBridge.axCopyAttr(axWin, attrFS, &fsRef) == 0 && fsRef != 0 {
			yes := axBridge.cfEqual(fsRef, axBridge.cfBoolTrue)
			axBridge.cfRelease(fsRef)
			return yes
		}
		return false
	}

	delays := []time.Duration{
		180 * time.Millisecond,
		420 * time.Millisecond,
		500 * time.Millisecond,
		550 * time.Millisecond,
	}
	for _, waitBeforeSet := range delays {
		axBridge.axSetAttr(axWin, attrMain, axBridge.cfBoolTrue)
		axBridge.axPerform(axWin, actRaise)
		axBridge.axSetAttr(axApp, attrFront, axBridge.cfBoolTrue)
		time.Sleep(waitBeforeSet)
		if isFS() {
			return true
		}
		_ = axBridge.axSetAttr(axWin, attrFS, axBridge.cfBoolTrue)
		// Give macOS a moment to register the fullscreen state transition
		checkDeadline := time.Now().Add(450 * time.Millisecond)
		for time.Now().Before(checkDeadline) {
			time.Sleep(90 * time.Millisecond)
			if isFS() {
				return true
			}
		}
	}
	return isFS()
}

// fullscreenNewChromeAppWindow waits for the newly spawned Chrome --app window to appear,
// relocates it strictly onto targetArea (even if Chrome was already running on another display),
// and sets AXFullScreen=true directly on THAT EXACT window (never touching existing Chrome windows!).
func fullscreenNewChromeAppWindow(prevIDs map[uint32]bool, targetArea mygo.Rectangle) (uint32, bool) {
	if !loadAXBridge() || !pointerPermissionFast() {
		return 0, false
	}

	deadline := time.Now().Add(4500 * time.Millisecond)
	var chosen *chromeWinInfo

	for time.Now().Before(deadline) {
		wins := listChromeWindows()
		var candidates []chromeWinInfo
		for _, w := range wins {
			if !prevIDs[w.winID] {
				candidates = append(candidates, w)
			}
		}
		if len(candidates) > 0 {
			// Strongly prefer a Chrome --app window (no "Google Chrome" suffix)
			for i := range candidates {
				if !isRegularChromeWindowTitle(candidates[i].title) {
					c := candidates[i]
					chosen = &c
					break
				}
			}
			// If Chrome was cold-launched and restored old tabs alongside --app, keep waiting briefly for --app window
			if chosen == nil && time.Until(deadline) < 2500*time.Millisecond {
				best := candidates[0]
				for _, c := range candidates[1:] {
					if c.winID > best.winID {
						best = c
					}
				}
				chosen = &best
			}
			if chosen != nil {
				break
			}
		}
		time.Sleep(80 * time.Millisecond)
	}

	if chosen == nil {
		return 0, false
	}

	// Let Chrome finish initializing the new --app window's compositor before moving & fullscreening.
	time.Sleep(240 * time.Millisecond)

	ok := performOnChromeWindow(chosen.pid, chosen.winID, func(axApp, axWin uintptr) bool {
		if targetArea.Width > 0 && targetArea.Height > 0 {
			moveAXWindowToRect(axWin, targetArea)
		}
		return enterAXFullScreen(axApp, axWin)
	})
	return chosen.winID, ok
}

// moveChromeWindowToDisplay migrates a tracked Chrome --app window onto targetBounds/targetArea
// if it currently sits on another display (exiting FullScreen, moving via AXPosition/AXSize, and re-entering FullScreen).
func moveChromeWindowToDisplay(targetWinID uint32, targetBounds, targetArea mygo.Rectangle) bool {
	if targetWinID == 0 || targetBounds.Width <= 0 || targetBounds.Height <= 0 || !loadAXBridge() || !pointerPermissionFast() {
		return false
	}
	cgWin, alive := findChromeCGWindow(targetWinID)
	if !alive {
		return false
	}
	if rectCenterInside(cgWin.bounds, targetBounds) {
		return true
	}

	onCurrentSpace := false
	for _, w := range listChromeWindows() {
		if w.winID == targetWinID {
			onCurrentSpace = true
			break
		}
	}
	if !onCurrentSpace {
		if !switchSpaceToChromeWindow(cgWin) {
			return false
		}
	}

	attrFS := makeCFStr("AXFullScreen")
	defer axBridge.cfRelease(attrFS)

	return performOnChromeWindow(cgWin.pid, targetWinID, func(axApp, axWin uintptr) bool {
		wasFS := false
		var fsRef uintptr
		if axBridge.axCopyAttr(axWin, attrFS, &fsRef) == 0 && fsRef != 0 {
			wasFS = axBridge.cfEqual(fsRef, axBridge.cfBoolTrue)
			axBridge.cfRelease(fsRef)
		}
		if wasFS {
			_ = axBridge.axSetAttr(axWin, attrFS, axBridge.cfBoolFalse)
			deadline := time.Now().Add(950 * time.Millisecond)
			for time.Now().Before(deadline) {
				time.Sleep(70 * time.Millisecond)
				var curFS uintptr
				if axBridge.axCopyAttr(axWin, attrFS, &curFS) == 0 && curFS != 0 {
					still := axBridge.cfEqual(curFS, axBridge.cfBoolTrue)
					axBridge.cfRelease(curFS)
					if !still {
						break
					}
				}
			}
			time.Sleep(120 * time.Millisecond)
		}
		area := targetArea
		if area.Width <= 0 || area.Height <= 0 {
			area = targetBounds
		}
		moveAXWindowToRect(axWin, area)
		if wasFS {
			return enterAXFullScreen(axApp, axWin)
		}
		return true
	})
}

// focusChromeWindowByID brings an already-open tracked Chrome --app window to the front,
// working reliably across ALL macOS FullScreen Spaces via CGWindowList + Chrome's Window menu!
func focusChromeWindowByID(targetWinID uint32) bool {
	if targetWinID == 0 || !loadAXBridge() || !pointerPermissionFast() {
		return false
	}
	cgWin, alive := findChromeCGWindow(targetWinID)
	if !alive {
		return false
	}

	// Fast path: already on the current macOS Space
	attrMain := makeCFStr("AXMain")
	attrFront := makeCFStr("AXFrontmost")
	actRaise := makeCFStr("AXRaise")
	defer axBridge.cfRelease(attrMain)
	defer axBridge.cfRelease(attrFront)
	defer axBridge.cfRelease(actRaise)

	if performOnChromeWindow(cgWin.pid, targetWinID, func(axApp, axWin uintptr) bool {
		axBridge.axSetAttr(axWin, attrMain, axBridge.cfBoolTrue)
		axBridge.axPerform(axWin, actRaise)
		return axBridge.axSetAttr(axApp, attrFront, axBridge.cfBoolTrue) == 0
	}) {
		return true
	}

	// Cross-Space path: click this exact window in Chrome's "Window"/"窗口" menu!
	return switchSpaceToChromeWindow(cgWin)
}

// closeChromeWindowByID closes ONLY the tracked Chrome --app window across ANY macOS Space,
// verifying via CGWindowList that it actually closed (falling back from AXCloseButton to Cmd+W
// on FullScreen Spaces where macOS disables AXCloseButton). Returns (closed, switchedSpace).
func closeChromeWindowByID(targetWinID uint32) (bool, bool) {
	if targetWinID == 0 || !loadAXBridge() || !pointerPermissionFast() {
		return false, false
	}
	cgWin, alive := findChromeCGWindow(targetWinID)
	if !alive {
		return true, false
	}

	switchedSpace := false
	onCurrentSpace := false
	for _, w := range listChromeWindows() {
		if w.winID == targetWinID {
			onCurrentSpace = true
			break
		}
	}

	// If the window lives on another FullScreen Space, glide to it via Chrome's Window menu first!
	if !onCurrentSpace {
		if !switchSpaceToChromeWindow(cgWin) {
			return false, false
		}
		switchedSpace = true
		onCurrentSpace = true
	}

	// 1. Try surgical AXCloseButton press on the exact target window
	attrClose := makeCFStr("AXCloseButton")
	attrMain := makeCFStr("AXMain")
	attrFront := makeCFStr("AXFrontmost")
	actPress := makeCFStr("AXPress")
	actRaise := makeCFStr("AXRaise")
	defer axBridge.cfRelease(attrClose)
	defer axBridge.cfRelease(attrMain)
	defer axBridge.cfRelease(attrFront)
	defer axBridge.cfRelease(actPress)
	defer axBridge.cfRelease(actRaise)

	_ = performOnChromeWindow(cgWin.pid, targetWinID, func(axApp, axWin uintptr) bool {
		axBridge.axSetAttr(axWin, attrMain, axBridge.cfBoolTrue)
		axBridge.axPerform(axWin, actRaise)
		axBridge.axSetAttr(axApp, attrFront, axBridge.cfBoolTrue)
		var btn uintptr
		if axBridge.axCopyAttr(axWin, attrClose, &btn) == 0 && btn != 0 {
			defer axBridge.cfRelease(btn)
			return axBridge.axPerform(btn, actPress) == 0
		}
		return false
	})

	// Wait briefly to see if AXCloseButton closed the window
	for i := 0; i < 6; i++ {
		time.Sleep(70 * time.Millisecond)
		if _, stillAlive := findChromeCGWindow(targetWinID); !stillAlive {
			return true, switchedSpace
		}
	}

	// 2. FullScreen Chrome windows often hide/ignore AXCloseButton -> send Cmd+W directly to this focused window!
	if onCurrentSpace {
		_ = performOnChromeWindow(cgWin.pid, targetWinID, func(axApp, axWin uintptr) bool {
			axBridge.axSetAttr(axWin, attrMain, axBridge.cfBoolTrue)
			axBridge.axPerform(axWin, actRaise)
			axBridge.axSetAttr(axApp, attrFront, axBridge.cfBoolTrue)
			return true
		})
		time.Sleep(100 * time.Millisecond)
		_ = postKeyCodeFlags(13, cgFlagCommand) // Cmd+W
		for i := 0; i < 10; i++ {
			time.Sleep(80 * time.Millisecond)
			if _, stillAlive := findChromeCGWindow(targetWinID); !stillAlive {
				return true, switchedSpace
			}
		}
	}

	_, stillAlive := findChromeCGWindow(targetWinID)
	return !stillAlive, switchedSpace
}

func readChromeAXTextAttr(el uintptr, attr uintptr) string {
	if el == 0 {
		return ""
	}
	var ref uintptr
	if axBridge.axCopyAttr(el, attr, &ref) != 0 || ref == 0 {
		return ""
	}
	defer axBridge.cfRelease(ref)
	tid := axBridge.cfGetTypeID(ref)
	if tid == axBridge.cfStrTypeID() {
		return readCFStr(ref)
	}
	if tid == axBridge.cfURLTypeID() {
		sRef := axBridge.cfURLGetStr(ref)
		return readCFStr(sRef)
	}
	return ""
}

func isAXAttrSettable(el uintptr, attr uintptr) bool {
	if el == 0 {
		return false
	}
	var settable uint8
	return axBridge.axIsSettable(el, attr, &settable) == 0 && settable != 0
}

// isOwnMainWindowOnScreen reports whether THIS Living Room process's main window
// (never LivingRoomOSD's separate PID!) is currently visible on the active macOS Space.
func isOwnMainWindowOnScreen() bool {
	if !loadAXBridge() {
		return false
	}
	const kCGWindowListOptionOnScreenOnly uint32 = 1 << 0
	const kCGWindowListExcludeDesktopElements uint32 = 1 << 4
	arr := axBridge.cgWinListCopy(kCGWindowListOptionOnScreenOnly|kCGWindowListExcludeDesktopElements, 0)
	if arr == 0 {
		return false
	}
	defer axBridge.cfRelease(arr)

	myPID := int64(os.Getpid())
	kPID := makeCFStr("kCGWindowOwnerPID")
	kLayer := makeCFStr("kCGWindowLayer")
	kName := makeCFStr("kCGWindowName")
	kBounds := makeCFStr("kCGWindowBounds")
	kW := makeCFStr("Width")
	kH := makeCFStr("Height")
	defer axBridge.cfRelease(kPID)
	defer axBridge.cfRelease(kLayer)
	defer axBridge.cfRelease(kName)
	defer axBridge.cfRelease(kBounds)
	defer axBridge.cfRelease(kW)
	defer axBridge.cfRelease(kH)

	count := axBridge.cfArrCount(arr)
	for i := int64(0); i < count; i++ {
		dict := axBridge.cfArrAt(arr, i)
		if dict == 0 {
			continue
		}
		pid, ok1 := readCFInt64(axBridge.cfDictGetVal(dict, kPID))
		if !ok1 || pid != myPID {
			continue
		}
		layer, ok2 := readCFInt64(axBridge.cfDictGetVal(dict, kLayer))
		if !ok2 || layer != 0 {
			continue
		}
		boundsDict := axBridge.cfDictGetVal(dict, kBounds)
		if boundsDict == 0 {
			continue
		}
		w, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kW))
		h, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kH))
		name := strings.TrimSpace(readCFStr(axBridge.cfDictGetVal(dict, kName)))
		if ((name == "Lounge" || name == "Living Room") && w >= 300 && h >= 200) || (w >= 640 && h >= 420) {
			return true
		}
	}
	return false
}

// focusOwnMainWindowViaMenu glides macOS deterministically back to THIS Living Room
// process's FullScreen Space by targeting os.Getpid()'s own Window/"Living Room" menu item
// (never colliding with LivingRoomOSD, which shares the bundle ID!).
func focusOwnMainWindowViaMenu() bool {
	if !loadAXBridge() || !pointerPermissionFast() {
		return false
	}
	pid := int32(os.Getpid())
	pressed, _ := pressChromeWindowMenuItem(pid, "Lounge", 0)
	if !pressed {
		pressed, _ = pressChromeWindowMenuItem(pid, "Living Room", 0)
	}
	if !pressed {
		return false
	}
	deadline := time.Now().Add(800 * time.Millisecond)
	for time.Now().Before(deadline) {
		if isOwnMainWindowOnScreen() {
			return true
		}
		time.Sleep(45 * time.Millisecond)
	}
	return isOwnMainWindowOnScreen()
}

type frontChromeRect struct {
	pid int32
	x   float64
	y   float64
	w   float64
	h   float64
}

// findFrontmostChromeWindow returns the topmost layer-0 on-screen window ONLY if it belongs
// to Google Chrome (ignoring floating overlays like LivingRoomOSD at layer 1000).
func findFrontmostChromeWindow() (frontChromeRect, bool) {
	if !loadAXBridge() {
		return frontChromeRect{}, false
	}
	const kCGWindowListOptionOnScreenOnly uint32 = 1 << 0
	const kCGWindowListExcludeDesktopElements uint32 = 1 << 4
	arr := axBridge.cgWinListCopy(kCGWindowListOptionOnScreenOnly|kCGWindowListExcludeDesktopElements, 0)
	if arr == 0 {
		return frontChromeRect{}, false
	}
	defer axBridge.cfRelease(arr)

	kOwner := makeCFStr("kCGWindowOwnerName")
	kPID := makeCFStr("kCGWindowOwnerPID")
	kLayer := makeCFStr("kCGWindowLayer")
	kBounds := makeCFStr("kCGWindowBounds")
	kX := makeCFStr("X")
	kY := makeCFStr("Y")
	kW := makeCFStr("Width")
	kH := makeCFStr("Height")
	defer axBridge.cfRelease(kOwner)
	defer axBridge.cfRelease(kPID)
	defer axBridge.cfRelease(kLayer)
	defer axBridge.cfRelease(kBounds)
	defer axBridge.cfRelease(kX)
	defer axBridge.cfRelease(kY)
	defer axBridge.cfRelease(kW)
	defer axBridge.cfRelease(kH)

	count := axBridge.cfArrCount(arr)
	for i := int64(0); i < count; i++ {
		dict := axBridge.cfArrAt(arr, i)
		if dict == 0 {
			continue
		}
		layer, ok := readCFInt64(axBridge.cfDictGetVal(dict, kLayer))
		if !ok || layer != 0 {
			continue
		}
		boundsDict := axBridge.cfDictGetVal(dict, kBounds)
		if boundsDict == 0 {
			continue
		}
		w, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kW))
		h, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kH))
		if w < 300 || h < 200 {
			continue
		}
		owner := readCFStr(axBridge.cfDictGetVal(dict, kOwner))
		if owner != "Google Chrome" {
			// A non-Chrome app window is on top -> do not focus Chrome.
			return frontChromeRect{}, false
		}
		pid, okPID := readCFInt64(axBridge.cfDictGetVal(dict, kPID))
		if !okPID || pid <= 0 {
			return frontChromeRect{}, false
		}
		x, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kX))
		y, _ := readCFFloat64(axBridge.cfDictGetVal(boundsDict, kY))
		return frontChromeRect{pid: int32(pid), x: x, y: y, w: w, h: h}, true
	}
	return frontChromeRect{}, false
}

// focusFrontmostChromeVideoPlayer ensures Chrome's video player (including cross-origin iframes
// like 7movies' embed.vidrift.net when fs=parent steals focus back to the parent document!) has
// keyboard focus via macOS Accessibility WITHOUT clicking/pausing the video.
// Returns (activeWebAreaURL, didMoveFocus).
func focusFrontmostChromeVideoPlayer() (string, bool) {
	if !loadAXBridge() || !pointerPermissionFast() {
		return "", false
	}
	win, ok := findFrontmostChromeWindow()
	if !ok {
		return "", false
	}

	axApp := axBridge.axCreateApp(win.pid)
	if axApp == 0 {
		return "", false
	}
	defer axBridge.cfRelease(axApp)

	// Enable Chromium's on-demand Accessibility tree so nested cross-origin iframe AXWebAreas are visible.
	chromeAXManualMu.Lock()
	alreadyEnabled := chromeAXManualPIDs[win.pid]
	if !alreadyEnabled {
		chromeAXManualPIDs[win.pid] = true
	}
	chromeAXManualMu.Unlock()

	attrManual := makeCFStr("AXManualAccessibility")
	attrFocusedUI := makeCFStr("AXFocusedUIElement")
	attrFocused := makeCFStr("AXFocused")
	attrRole := makeCFStr("AXRole")
	attrParent := makeCFStr("AXParent")
	attrURL := makeCFStr("AXURL")
	defer axBridge.cfRelease(attrManual)
	defer axBridge.cfRelease(attrFocusedUI)
	defer axBridge.cfRelease(attrFocused)
	defer axBridge.cfRelease(attrRole)
	defer axBridge.cfRelease(attrParent)
	defer axBridge.cfRelease(attrURL)

	_ = axBridge.axSetAttr(axApp, attrManual, axBridge.cfBoolTrue)
	if !alreadyEnabled {
		time.Sleep(110 * time.Millisecond)
	}

	// Inspect currently focused element & its owning AXWebArea
	var focusedWebArea uintptr
	inTextInput := false
	var focusedEl uintptr
	if axBridge.axCopyAttr(axApp, attrFocusedUI, &focusedEl) == 0 && focusedEl != 0 {
		role := readChromeAXTextAttr(focusedEl, attrRole)
		if role == "AXTextField" || role == "AXTextArea" || role == "AXComboBox" || role == "AXSearchField" {
			inTextInput = true
		}
		cur := focusedEl
		for depth := 0; depth < 28 && cur != 0; depth++ {
			r := readChromeAXTextAttr(cur, attrRole)
			if r == "AXWebArea" {
				focusedWebArea = cur // owns ref; released below
				cur = 0
				break
			}
			if r == "AXWindow" {
				break
			}
			var parent uintptr
			if axBridge.axCopyAttr(cur, attrParent, &parent) != 0 || parent == 0 {
				break
			}
			axBridge.cfRelease(cur)
			cur = parent
		}
		if cur != 0 {
			axBridge.cfRelease(cur)
		}
	}
	if focusedWebArea != 0 {
		defer axBridge.cfRelease(focusedWebArea)
	}

	type probeCandidate struct {
		webArea        uintptr
		webAreaURL     string
		playerGroup    uintptr
		isNestedIframe bool
	}
	releaseCandidate := func(c *probeCandidate) {
		if c.webArea != 0 {
			axBridge.cfRelease(c.webArea)
			c.webArea = 0
		}
		if c.playerGroup != 0 {
			axBridge.cfRelease(c.playerGroup)
			c.playerGroup = 0
		}
	}

	probeAt := func(px, py float64) probeCandidate {
		var cand probeCandidate
		var hit uintptr
		if axBridge.axElemAtPos(axApp, float32(px), float32(py), &hit) != 0 || hit == 0 {
			return cand
		}
		cur := hit
		for depth := 0; depth < 32 && cur != 0; depth++ {
			r := readChromeAXTextAttr(cur, attrRole)
			if r == "AXWebArea" {
				if cand.webArea == 0 {
					cand.webArea = cur
					cand.webAreaURL = readChromeAXTextAttr(cur, attrURL)
					var parent uintptr
					if axBridge.axCopyAttr(cur, attrParent, &parent) == 0 && parent != 0 {
						cur = parent
					} else {
						cur = 0
					}
					continue
				} else {
					cand.isNestedIframe = true
					break
				}
			}
			if cand.webArea == 0 && cand.playerGroup == 0 &&
				(r == "AXGroup" || r == "AXGenericContainer" || r == "AXUnknown") &&
				isAXAttrSettable(cur, attrFocused) {
				cand.playerGroup = cur
				var parent uintptr
				if axBridge.axCopyAttr(cur, attrParent, &parent) == 0 && parent != 0 {
					cur = parent
				} else {
					cur = 0
				}
				continue
			}
			if r == "AXWindow" {
				break
			}
			var parent uintptr
			if axBridge.axCopyAttr(cur, attrParent, &parent) != 0 || parent == 0 {
				break
			}
			axBridge.cfRelease(cur)
			cur = parent
		}
		if cur != 0 {
			axBridge.cfRelease(cur)
		}
		return cand
	}

	// Probe center (fullscreen/cinema player) first, then upper-center (windowed watch page player).
	best := probeAt(win.x+win.w*0.50, win.y+win.h*0.50)
	if !best.isNestedIframe {
		alt := probeAt(win.x+win.w*0.50, win.y+win.h*0.36)
		if alt.isNestedIframe || (best.webArea == 0 && alt.webArea != 0) {
			releaseCandidate(&best)
			best = alt
		} else {
			releaseCandidate(&alt)
		}
	}
	defer releaseCandidate(&best)

	if best.webArea == 0 {
		return "", false
	}

	sameWebArea := focusedWebArea != 0 && axBridge.cfEqual(focusedWebArea, best.webArea)
	if sameWebArea && !inTextInput {
		return best.webAreaURL, false
	}

	// Move keyboard focus directly into the video player iframe / container without clicking (never pauses!).
	moved := false
	if best.isNestedIframe {
		if axBridge.axSetAttr(best.webArea, attrFocused, axBridge.cfBoolTrue) == 0 {
			moved = true
		} else if best.playerGroup != 0 && axBridge.axSetAttr(best.playerGroup, attrFocused, axBridge.cfBoolTrue) == 0 {
			moved = true
		}
	} else {
		if best.playerGroup != 0 && axBridge.axSetAttr(best.playerGroup, attrFocused, axBridge.cfBoolTrue) == 0 {
			moved = true
		} else if axBridge.axSetAttr(best.webArea, attrFocused, axBridge.cfBoolTrue) == 0 {
			moved = true
		}
	}
	if moved {
		time.Sleep(25 * time.Millisecond)
	}
	return best.webAreaURL, moved
}
