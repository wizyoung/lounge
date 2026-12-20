//go:build darwin

package main

import (
	"encoding/base64"
	"errors"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/egoist/mygo"
)

// MacRunningApp represents a regular foreground-capable macOS GUI application.
type MacRunningApp struct {
	PID      int32  `json:"pid"`
	BundleID string `json:"bundleId"`
	Name     string `json:"name"`
	Active   bool   `json:"active"`
	Icon     string `json:"icon,omitempty"` // data:image/png;base64,... (48x48 cached)
}

var appBridge struct {
	once      sync.Once
	ok        bool
	getClass  func(string) uintptr
	selReg    func(string) uintptr
	poolPush  func() uintptr
	poolPop   func(uintptr)
	msg0      func(uintptr, uintptr) uintptr
	msg1      func(uintptr, uintptr, uintptr) uintptr
	msgInt    func(uintptr, uintptr) int64
	msgBool   func(uintptr, uintptr) uint8
	msgUTF8   func(uintptr, uintptr) *byte
	msgSize   func(uintptr, uintptr, cgSize)
	msgDraw   func(uintptr, uintptr, cgRect, cgRect, uint64, float64)
	msgRep    func(uintptr, uintptr, uint64, uintptr) uintptr
	msgBytes  func(uintptr, uintptr) unsafe.Pointer
	msgLen    func(uintptr, uintptr) uint64
	msgBitmap func(uintptr, uintptr, uintptr, int64, int64, int64, int64, uint8, uint8, uintptr, int64, int64) uintptr
}

var appIconCache struct {
	mu    sync.RWMutex
	icons map[string]string
}

func loadAppBridge() bool {
	appBridge.once.Do(func() {
		// Ensure AppKit is loaded so NSWorkspace / NSBitmapImageRep / NSGraphicsContext exist.
		_, _ = purego.Dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		objc, err := purego.Dlopen("/usr/lib/libobjc.A.dylib", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		syms := []struct {
			fn   any
			name string
		}{
			{&appBridge.getClass, "objc_getClass"},
			{&appBridge.selReg, "sel_registerName"},
			{&appBridge.poolPush, "objc_autoreleasePoolPush"},
			{&appBridge.poolPop, "objc_autoreleasePoolPop"},
			{&appBridge.msg0, "objc_msgSend"},
			{&appBridge.msg1, "objc_msgSend"},
			{&appBridge.msgInt, "objc_msgSend"},
			{&appBridge.msgBool, "objc_msgSend"},
			{&appBridge.msgUTF8, "objc_msgSend"},
			{&appBridge.msgSize, "objc_msgSend"},
			{&appBridge.msgDraw, "objc_msgSend"},
			{&appBridge.msgRep, "objc_msgSend"},
			{&appBridge.msgBytes, "objc_msgSend"},
			{&appBridge.msgLen, "objc_msgSend"},
			{&appBridge.msgBitmap, "objc_msgSend"},
		}
		for _, s := range syms {
			addr, err := purego.Dlsym(objc, s.name)
			if err != nil {
				return
			}
			purego.RegisterFunc(s.fn, addr)
		}
		appIconCache.icons = make(map[string]string)
		appBridge.ok = true
	})
	return appBridge.ok
}

func cStrToGo(p *byte) string {
	if p == nil {
		return ""
	}
	var buf []byte
	for i := 0; i < 1024; i++ {
		b := *(*byte)(unsafe.Add(unsafe.Pointer(p), i))
		if b == 0 {
			break
		}
		buf = append(buf, b)
	}
	return string(buf)
}

func nsStrToGo(ns uintptr) string {
	if ns == 0 {
		return ""
	}
	selUTF8 := appBridge.selReg("UTF8String")
	return cStrToGo(appBridge.msgUTF8(ns, selUTF8))
}

func renderNSImagePNGDataURI(nsImg uintptr) string {
	if nsImg == 0 {
		return ""
	}
	const dim = 64
	repCls := appBridge.getClass("NSBitmapImageRep")
	ctxCls := appBridge.getClass("NSGraphicsContext")
	strCls := appBridge.getClass("NSString")
	dictCls := appBridge.getClass("NSDictionary")
	if repCls == 0 || ctxCls == 0 || strCls == 0 || dictCls == 0 {
		return ""
	}

	selAlloc := appBridge.selReg("alloc")
	selAutorelease := appBridge.selReg("autorelease")
	selInitBitmap := appBridge.selReg("initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:colorSpaceName:bytesPerRow:bitsPerPixel:")
	selStrUTF8 := appBridge.selReg("stringWithUTF8String:")
	selSave := appBridge.selReg("saveGraphicsState")
	selRestore := appBridge.selReg("restoreGraphicsState")
	selCtxForRep := appBridge.selReg("graphicsContextWithBitmapImageRep:")
	selSetCurrent := appBridge.selReg("setCurrentContext:")
	selDraw := appBridge.selReg("drawInRect:fromRect:operation:fraction:")
	selRepUsing := appBridge.selReg("representationUsingType:properties:")
	selDict := appBridge.selReg("dictionary")
	selBytes := appBridge.selReg("bytes")
	selLength := appBridge.selReg("length")

	// NSDeviceRGBColorSpace = "NSDeviceRGBColorSpace"
	csNameBytes := append([]byte("NSDeviceRGBColorSpace"), 0)
	csNS := appBridge.msg1(strCls, selStrUTF8, uintptr(unsafe.Pointer(&csNameBytes[0])))
	if csNS == 0 {
		return ""
	}
	repAlloc := appBridge.msg0(repCls, selAlloc)
	rep := appBridge.msgBitmap(repAlloc, selInitBitmap, 0, dim, dim, 8, 4, 1, 0, csNS, 0, 0)
	if rep == 0 {
		return ""
	}
	appBridge.msg0(rep, selAutorelease)

	gfxCtx := appBridge.msg1(ctxCls, selCtxForRep, rep)
	if gfxCtx == 0 {
		return ""
	}
	appBridge.msg0(ctxCls, selSave)
	appBridge.msg1(ctxCls, selSetCurrent, gfxCtx)
	dst := cgRect{Origin: cursorPoint{0, 0}, Size: cgSize{dim, dim}}
	zero := cgRect{}
	// NSCompositingOperationSourceOver = 2
	appBridge.msgDraw(nsImg, selDraw, dst, zero, 2, 1.0)
	appBridge.msg0(ctxCls, selRestore)

	emptyDict := appBridge.msg0(dictCls, selDict)
	// NSBitmapImageFileTypePNG = 4
	pngData := appBridge.msgRep(rep, selRepUsing, 4, emptyDict)
	if pngData == 0 {
		return ""
	}
	length := appBridge.msgLen(pngData, selLength)
	if length == 0 || length > 64*1024 {
		return ""
	}
	ptr := appBridge.msgBytes(pngData, selBytes)
	if ptr == nil {
		return ""
	}
	raw := unsafe.Slice((*byte)(ptr), length)
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(raw)
}

// listRunningMacApps returns currently running regular GUI applications (Dock apps)
// with cached 64x64 PNG icons so the phone can show a live Yosemite/Yosei-style App Switcher!
func listRunningMacApps() []MacRunningApp {
	if !loadAppBridge() {
		return nil
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	pool := appBridge.poolPush()
	defer appBridge.poolPop(pool)

	wsCls := appBridge.getClass("NSWorkspace")
	if wsCls == 0 {
		return nil
	}
	ws := appBridge.msg0(wsCls, appBridge.selReg("sharedWorkspace"))
	if ws == 0 {
		return nil
	}
	arr := appBridge.msg0(ws, appBridge.selReg("runningApplications"))
	if arr == 0 {
		return nil
	}
	count := appBridge.msgInt(arr, appBridge.selReg("count"))
	selObjAt := appBridge.selReg("objectAtIndex:")
	selPolicy := appBridge.selReg("activationPolicy")
	selPID := appBridge.selReg("processIdentifier")
	selBundle := appBridge.selReg("bundleIdentifier")
	selName := appBridge.selReg("localizedName")
	selActive := appBridge.selReg("isActive")
	selIcon := appBridge.selReg("icon")

	var out []MacRunningApp
	for i := int64(0); i < count && len(out) < 64; i++ {
		appObj := appBridge.msg1(arr, selObjAt, uintptr(i))
		if appObj == 0 {
			continue
		}
		// NSApplicationActivationPolicyRegular == 0 (excludes menu bar agents & daemons)
		if appBridge.msgInt(appObj, selPolicy) != 0 {
			continue
		}
		pid := int32(appBridge.msgInt(appObj, selPID))
		bundleID := nsStrToGo(appBridge.msg0(appObj, selBundle))
		name := nsStrToGo(appBridge.msg0(appObj, selName))
		if pid <= 0 || name == "" {
			continue
		}
		// Exclude Lounge's own TV launcher window from the phone app switcher
		if strings.EqualFold(bundleID, "local.tvcontroller.livingroom") {
			continue
		}
		active := appBridge.msgBool(appObj, selActive) != 0

		cacheKey := bundleID
		if cacheKey == "" {
			cacheKey = name
		}
		appIconCache.mu.RLock()
		iconURI, cached := appIconCache.icons[cacheKey]
		appIconCache.mu.RUnlock()
		if !cached {
			iconObj := appBridge.msg0(appObj, selIcon)
			iconURI = renderNSImagePNGDataURI(iconObj)
			if iconURI != "" {
				appIconCache.mu.Lock()
				if len(appIconCache.icons) < 128 {
					appIconCache.icons[cacheKey] = iconURI
				}
				appIconCache.mu.Unlock()
			}
		}

		out = append(out, MacRunningApp{
			PID:      pid,
			BundleID: bundleID,
			Name:     name,
			Active:   active,
			Icon:     iconURI,
		})
	}
	return out
}

// activateRunningMacApp brings a running GUI application cleanly to the foreground.
func activateRunningMacApp(pid int32, bundleID string) error {
	if loadAppBridge() && pid > 0 {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		pool := appBridge.poolPush()
		defer appBridge.poolPop(pool)

		cls := appBridge.getClass("NSRunningApplication")
		if cls != 0 {
			appObj := appBridge.msg1(cls, appBridge.selReg("runningApplicationWithProcessIdentifier:"), uintptr(pid))
			if appObj != 0 {
				// NSApplicationActivateIgnoringOtherApps = 1 << 1 = 2
				if appBridge.msg1(appObj, appBridge.selReg("activateWithOptions:"), 2) != 0 {
					return nil
				}
			}
		}
	}
	if strings.TrimSpace(bundleID) != "" {
		return exec.Command("/usr/bin/open", "-b", strings.TrimSpace(bundleID)).Run()
	}
	return errors.New("无法激活目标应用")
}

type savedVirtualWin struct {
	pid   int32
	frame mygo.Rectangle
}

var savedVirtualWindows struct {
	mu     sync.Mutex
	frames map[uint32]savedVirtualWin
}

var loungeTVHooks struct {
	mu            sync.RWMutex
	shouldKeepTV  func() bool
	restoreOnTV   func(force bool) bool
}

func setLoungeTVRestoreHooks(shouldKeep func() bool, restore func(force bool) bool) {
	loungeTVHooks.mu.Lock()
	loungeTVHooks.shouldKeepTV = shouldKeep
	loungeTVHooks.restoreOnTV = restore
	loungeTVHooks.mu.Unlock()
}

func axWindowID(axWin uintptr) uint32 {
	if axWin == 0 || !loadAXBridge() || axBridge.axGetWindowID == nil {
		return 0
	}
	var wid uint32
	if axBridge.axGetWindowID(axWin, &wid) == 0 {
		return wid
	}
	return 0
}

func windowCenterInsideRect(frame mygo.Rectangle, bounds cgRect) bool {
	cx := float64(frame.X) + float64(frame.Width)*0.5
	cy := float64(frame.Y) + float64(frame.Height)*0.5
	return cx >= bounds.Origin.X && cx <= bounds.Origin.X+bounds.Size.W &&
		cy >= bounds.Origin.Y && cy <= bounds.Origin.Y+bounds.Size.H
}

// withAllStandardAXWindows iterates EVERY real standard AXWindow belonging to axApp
// (skipping Finder's AXScrollArea Desktop and tiny overlays) while safely holding CF refs alive.
func withAllStandardAXWindows(axApp uintptr, fn func(win uintptr, wid uint32)) int {
	if axApp == 0 || !loadAXBridge() {
		return 0
	}
	seen := make(map[uint32]bool)
	count := 0

	attrFocused := makeCFStr("AXFocusedWindow")
	attrWins := makeCFStr("AXWindows")
	defer axBridge.cfRelease(attrFocused)
	defer axBridge.cfRelease(attrWins)

	var focused uintptr
	if axBridge.axCopyAttr(axApp, attrFocused, &focused) == 0 && focused != 0 {
		if isRealStandardAXWindow(focused) {
			wid := axWindowID(focused)
			if wid != 0 {
				seen[wid] = true
			}
			fn(focused, wid)
			count++
		}
		axBridge.cfRelease(focused)
	}

	var arr uintptr
	if axBridge.axCopyAttr(axApp, attrWins, &arr) == 0 && arr != 0 {
		defer axBridge.cfRelease(arr)
		n := axBridge.cfArrCount(arr)
		for i := int64(0); i < n && i < 32; i++ {
			w := axBridge.cfArrAt(arr, i)
			if !isRealStandardAXWindow(w) {
				continue
			}
			wid := axWindowID(w)
			if wid != 0 && seen[wid] {
				continue
			}
			if wid != 0 {
				seen[wid] = true
			}
			fn(w, wid)
			count++
		}
	}
	return count
}

func getFocusedStandardAXWindowMeta(axApp uintptr) (uint32, mygo.Rectangle, bool) {
	if axApp == 0 || !loadAXBridge() {
		return 0, mygo.Rectangle{}, false
	}
	var wid uint32
	var rect mygo.Rectangle
	ok := false
	withBestStandardAXWindow(axApp, func(win uintptr) {
		if f, fok := readAXWindowFrame(win); fok {
			wid = axWindowID(win)
			rect = f
			ok = true
		}
	})
	return wid, rect, ok
}

// maybeRestoreLoungeOnTVKeepingFocus restores Lounge's fullscreen Space on the physical TV whenever a popup
// window (e.g. WeChat "在独立窗口显示") knocked the TV away from Lounge — and immediately returns keyboard
// focus to the user's app on the Phone Virtual Display so the TV stays on Lounge while the phone keeps working!
func maybeRestoreLoungeOnTVKeepingFocus(refocusPID int32, refocusBundle string, virtualDisplayID uint32, force bool) {
	loungeTVHooks.mu.RLock()
	shouldKeep := loungeTVHooks.shouldKeepTV
	restore := loungeTVHooks.restoreOnTV
	loungeTVHooks.mu.RUnlock()

	if !force {
		if shouldKeep == nil || !shouldKeep() {
			return
		}
		if isOwnMainWindowOnScreen() {
			return
		}
	}
	if restore != nil && !restore(force) {
		return
	}
	_ = activateRunningMacApp(int32(os.Getpid()), "local.tvcontroller.livingroom")
	time.Sleep(200 * time.Millisecond)

	// Re-focus the user's Virtual Display app cleanly (now that its windows live on Virtual Display,
	// activating it keeps the TV undisturbed on Lounge's Fullscreen Space!).
	if refocusPID > 0 && !strings.EqualFold(refocusBundle, "local.tvcontroller.livingroom") && virtualDisplayID > 0 {
		_ = activateRunningMacApp(refocusPID, refocusBundle)
	}
}

func readAXWindowFrame(axWin uintptr) (mygo.Rectangle, bool) {
	if axWin == 0 || !loadAXBridge() || axBridge.axValueGetVal == nil {
		return mygo.Rectangle{}, false
	}
	const (
		kAXValueCGPointType int32 = 1
		kAXValueCGSizeType  int32 = 2
	)
	attrPos := makeCFStr("AXPosition")
	attrSize := makeCFStr("AXSize")
	defer axBridge.cfRelease(attrPos)
	defer axBridge.cfRelease(attrSize)

	var posRef, sizeRef uintptr
	if axBridge.axCopyAttr(axWin, attrPos, &posRef) != 0 || posRef == 0 {
		return mygo.Rectangle{}, false
	}
	defer axBridge.cfRelease(posRef)
	if axBridge.axCopyAttr(axWin, attrSize, &sizeRef) != 0 || sizeRef == 0 {
		return mygo.Rectangle{}, false
	}
	defer axBridge.cfRelease(sizeRef)

	var pt cursorPoint
	var sz cgSize
	if !axBridge.axValueGetVal(posRef, kAXValueCGPointType, unsafe.Pointer(&pt)) {
		return mygo.Rectangle{}, false
	}
	if !axBridge.axValueGetVal(sizeRef, kAXValueCGSizeType, unsafe.Pointer(&sz)) {
		return mygo.Rectangle{}, false
	}
	if sz.W < 100 || sz.H < 100 {
		return mygo.Rectangle{}, false
	}
	return mygo.Rectangle{
		X:      int(pt.X),
		Y:      int(pt.Y),
		Width:  int(sz.W),
		Height: int(sz.H),
	}, true
}

func isRealStandardAXWindow(axWin uintptr) bool {
	if axWin == 0 {
		return false
	}
	role := readAXStringAttr(axWin, "AXRole")
	if role != "AXWindow" {
		// Excludes Finder's AXScrollArea desktop pseudo-window!
		return false
	}
	subrole := readAXStringAttr(axWin, "AXSubrole")
	if subrole == "AXDesktopWindow" || subrole == "AXSystemDialog" || subrole == "AXUnknown" {
		return false
	}
	if frame, ok := readAXWindowFrame(axWin); !ok || frame.Width < 180 || frame.Height < 120 {
		return false
	}
	return true
}

// withBestStandardAXWindow finds the app's best real AXWindow (skipping Finder's AXScrollArea Desktop)
// and invokes fn while safely holding the underlying CF reference alive.
func withBestStandardAXWindow(axApp uintptr, fn func(win uintptr)) bool {
	if axApp == 0 || !loadAXBridge() {
		return false
	}
	attrFocused := makeCFStr("AXFocusedWindow")
	attrWins := makeCFStr("AXWindows")
	defer axBridge.cfRelease(attrFocused)
	defer axBridge.cfRelease(attrWins)

	var focused uintptr
	if axBridge.axCopyAttr(axApp, attrFocused, &focused) == 0 && focused != 0 {
		if isRealStandardAXWindow(focused) {
			fn(focused)
			axBridge.cfRelease(focused)
			return true
		}
		axBridge.cfRelease(focused)
	}

	var arr uintptr
	if axBridge.axCopyAttr(axApp, attrWins, &arr) == 0 && arr != 0 {
		defer axBridge.cfRelease(arr)
		n := axBridge.cfArrCount(arr)
		// First pass: prefer explicit AXStandardWindow
		var fallback uintptr
		for i := int64(0); i < n && i < 32; i++ {
			w := axBridge.cfArrAt(arr, i)
			if !isRealStandardAXWindow(w) {
				continue
			}
			if readAXStringAttr(w, "AXSubrole") == "AXStandardWindow" {
				fn(w)
				return true
			}
			if fallback == 0 {
				fallback = w
			}
		}
		if fallback != 0 {
			fn(fallback)
			return true
		}
	}
	return false
}

func setAXWindowExactFrame(axWin uintptr, r mygo.Rectangle) {
	if axWin == 0 || r.Width < 100 || r.Height < 100 || !loadAXBridge() {
		return
	}
	const (
		kAXValueCGPointType int32 = 1
		kAXValueCGSizeType  int32 = 2
	)
	attrPos := makeCFStr("AXPosition")
	attrSize := makeCFStr("AXSize")
	defer axBridge.cfRelease(attrPos)
	defer axBridge.cfRelease(attrSize)

	applySize := func(w, h int) {
		sz := cgSize{W: float64(w), H: float64(h)}
		if v := axBridge.axValueCreate(kAXValueCGSizeType, unsafe.Pointer(&sz)); v != 0 {
			_ = axBridge.axSetAttr(axWin, attrSize, v)
			axBridge.cfRelease(v)
		}
	}
	applyPos := func(x, y int) {
		pt := cursorPoint{X: float64(x), Y: float64(y)}
		if v := axBridge.axValueCreate(kAXValueCGPointType, unsafe.Pointer(&pt)); v != 0 {
			_ = axBridge.axSetAttr(axWin, attrPos, v)
			axBridge.cfRelease(v)
		}
	}

	// Pre-shrink slightly if crossing back across displays so macOS separate-Spaces won't clamp the hop
	if cur, ok := readAXWindowFrame(axWin); ok && (absInt(cur.X-r.X) > 250 || absInt(cur.Y-r.Y) > 250) {
		applySize(min(cur.Width, min(r.Width, 640)), min(cur.Height, min(r.Height, 600)))
		for hop := 0; hop < 3; hop++ {
			applyPos(r.X, r.Y)
			time.Sleep(85 * time.Millisecond)
			if actual, ok := readAXWindowFrame(axWin); ok && absInt(actual.X-r.X) <= 32 && absInt(actual.Y-r.Y) <= 40 {
				break
			}
		}
	}

	applySize(r.Width, r.Height)
	time.Sleep(45 * time.Millisecond)
	applyPos(r.X, r.Y)
	// Verify & re-enforce after Chromium/Finder finishes display-change layout
	for attempt := 0; attempt < 2; attempt++ {
		time.Sleep(65 * time.Millisecond)
		if actual, ok := readAXWindowFrame(axWin); ok {
			if absInt(actual.X-r.X) <= 10 && absInt(actual.Width-r.Width) <= 14 && absInt(actual.Height-r.Height) <= 16 {
				return
			}
		}
		applySize(r.Width, r.Height)
		time.Sleep(40 * time.Millisecond)
		applyPos(r.X, r.Y)
	}
}

func rememberVirtualWindowFrame(pid int32, axWin uintptr) {
	if pid <= 0 || axWin == 0 {
		return
	}
	orig, ok := readAXWindowFrame(axWin)
	if !ok {
		return
	}
	key := axWindowID(axWin)
	if key == 0 {
		key = uint32(pid) | 0x80000000
	}
	savedVirtualWindows.mu.Lock()
	if savedVirtualWindows.frames == nil {
		savedVirtualWindows.frames = make(map[uint32]savedVirtualWin)
	}
	if _, exists := savedVirtualWindows.frames[key]; !exists {
		savedVirtualWindows.frames[key] = savedVirtualWin{pid: pid, frame: orig}
	}
	savedVirtualWindows.mu.Unlock()
}

// restoreMovedVirtualWindows returns EVERY app window that was moved onto a narrow Virtual Display
// back to its exact original display position and size when Virtual Display closes.
func restoreMovedVirtualWindows() {
	savedVirtualWindows.mu.Lock()
	if len(savedVirtualWindows.frames) == 0 {
		savedVirtualWindows.mu.Unlock()
		return
	}
	snapshot := savedVirtualWindows.frames
	savedVirtualWindows.frames = nil
	savedVirtualWindows.mu.Unlock()

	if !loadAXBridge() || !pointerPermissionFast() {
		return
	}

	byPID := make(map[int32]map[uint32]mygo.Rectangle)
	for key, entry := range snapshot {
		if byPID[entry.pid] == nil {
			byPID[entry.pid] = make(map[uint32]mygo.Rectangle)
		}
		byPID[entry.pid][key] = entry.frame
	}

	for pid, winFrames := range byPID {
		axApp := axBridge.axCreateApp(pid)
		if axApp == 0 {
			continue
		}
		restoredAny := false
		withAllStandardAXWindows(axApp, func(win uintptr, wid uint32) {
			if f, ok := winFrames[wid]; ok {
				setAXWindowExactFrame(win, f)
				restoredAny = true
			}
		})
		if !restoredAny {
			// Fallback if window ID changed or was synthetic
			for _, f := range winFrames {
				withBestStandardAXWindow(axApp, func(win uintptr) {
					setAXWindowExactFrame(win, f)
				})
				break
			}
		}
		axBridge.cfRelease(axApp)
	}
}

// moveAppMainWindowToDisplay relocates an application's frontmost standard window cleanly onto targetDisplayID
// (fitting even narrow portrait Virtual Displays!) and activates the app.
func moveAppMainWindowToDisplay(pid int32, bundleID string, targetDisplayID uint32) error {
	if strings.EqualFold(strings.TrimSpace(bundleID), "local.tvcontroller.livingroom") {
		virtualFollow.mu.Lock()
		vid := virtualFollow.displayID
		virtualFollow.mu.Unlock()
		maybeRestoreLoungeOnTVKeepingFocus(0, "", vid, true)
		return nil
	}
	if err := loadPointer(); err != nil {
		return err
	}
	if !loadAXBridge() || !pointerPermissionFast() {
		return errors.New("需要辅助功能权限才能跨屏移动窗口")
	}
	if quartz.displayBounds == nil || targetDisplayID == 0 {
		return errors.New("目标显示器不可用")
	}
	db := quartz.displayBounds(targetDisplayID)
	if db.Size.W < 100 || db.Size.H < 100 {
		return errors.New("目标显示器未在线")
	}
	// Leave 28pt for the macOS menu bar at top
	targetArea := mygo.Rectangle{
		X:      int(db.Origin.X),
		Y:      int(db.Origin.Y) + 28,
		Width:  int(db.Size.W),
		Height: max(120, int(db.Size.H)-28),
	}

	_ = activateRunningMacApp(pid, bundleID)
	if pid <= 0 {
		return nil
	}

	axApp := axBridge.axCreateApp(pid)
	if axApp == 0 {
		return errors.New("无法访问目标应用窗口")
	}
	defer axBridge.cfRelease(axApp)

	attrMain := makeCFStr("AXMain")
	attrFront := makeCFStr("AXFrontmost")
	actRaise := makeCFStr("AXRaise")
	defer axBridge.cfRelease(attrMain)
	defer axBridge.cfRelease(attrFront)
	defer axBridge.cfRelease(actRaise)

	isCompactTarget := targetArea.Width <= 960 || targetArea.Height > targetArea.Width
	movedOffDisplay := false
	moveOne := func(win uintptr) {
		if isCompactTarget {
			if cur, ok := readAXWindowFrame(win); ok && !windowCenterInsideRect(cur, db) {
				rememberVirtualWindowFrame(pid, win)
				movedOffDisplay = true
			}
		}
		moveAXWindowToFitDisplay(win, targetArea)
		axBridge.axSetAttr(win, attrMain, axBridge.cfBoolTrue)
		axBridge.axPerform(win, actRaise)
		axBridge.axSetAttr(axApp, attrFront, axBridge.cfBoolTrue)
	}

	// On Virtual Display, rescue ALL off-display standard windows of this app (e.g. WeChat main +
	// independent chat window "在独立窗口显示") so zero child windows stay stranded on the TV!
	if isCompactTarget {
		for attempt := 0; attempt < 4; attempt++ {
			var movedCount int
			var firstWin uintptr
			// First pull every off-display window, then refit/raise the focused window on top
			withAllStandardAXWindows(axApp, func(win uintptr, _ uint32) {
				if cur, ok := readAXWindowFrame(win); ok {
					if !windowCenterInsideRect(cur, db) {
						moveOne(win)
						movedCount++
					} else if firstWin == 0 {
						firstWin = win
					}
				}
			})
			if movedCount > 0 {
				maybeRestoreLoungeOnTVKeepingFocus(pid, bundleID, targetDisplayID, false)
				return nil
			}
			if firstWin != 0 {
				// All windows already on Virtual Display — ensure focused one fits cleanly and is raised
				if withBestStandardAXWindow(axApp, moveOne) {
					return nil
				}
			}
			time.Sleep(55 * time.Millisecond)
		}
	} else {
		// Give freshly activated apps a brief settle window so AXWindows reflects standard windows cleanly
		for attempt := 0; attempt < 4; attempt++ {
			if withBestStandardAXWindow(axApp, moveOne) {
				return nil
			}
			time.Sleep(55 * time.Millisecond)
		}
	}

	// Finder special case: if user has NO open Finder window (only Desktop AXScrollArea), open Home folder
	// via LaunchServices (`open $HOME` — instant, zero Automation TCC prompt) and move that new window cleanly!
	if strings.EqualFold(strings.TrimSpace(bundleID), "com.apple.finder") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			_ = exec.Command("/usr/bin/open", home).Run()
			for attempt := 0; attempt < 10; attempt++ {
				time.Sleep(60 * time.Millisecond)
				if withBestStandardAXWindow(axApp, moveOne) {
					if movedOffDisplay && isCompactTarget {
						maybeRestoreLoungeOnTVKeepingFocus(pid, bundleID, targetDisplayID, false)
					}
					return nil
				}
			}
		}
	}
	return errors.New("该应用当前没有可移动的窗口")
}

// moveAXWindowToFitDisplay fits windows cleanly inside narrow/portrait virtual displays
// AND widescreen monitors — handling Chrome/Electron async screen-change constraints by:
// 1. Exiting native macOS FullScreen first if active
// 2. Pre-shrinking to target width/height before moving across displays
// 3. Moving to target display, waiting for AppKit screen-change settle, then re-enforcing exact size & position!
func moveAXWindowToFitDisplay(axWin uintptr, targetArea mygo.Rectangle) bool {
	if axWin == 0 || targetArea.Width <= 0 || targetArea.Height <= 0 || !loadAXBridge() {
		return false
	}
	const (
		kAXValueCGPointType int32 = 1
		kAXValueCGSizeType  int32 = 2
	)

	// If window is currently in native macOS FullScreen, exit FullScreen first so AXSize/AXPosition can take effect!
	attrFS := makeCFStr("AXFullScreen")
	var fsVal uintptr
	if axBridge.axCopyAttr(axWin, attrFS, &fsVal) == 0 && fsVal != 0 {
		isFS := (fsVal == axBridge.cfBoolTrue)
		axBridge.cfRelease(fsVal)
		if isFS {
			_ = axBridge.axSetAttr(axWin, attrFS, axBridge.cfBoolFalse)
			time.Sleep(380 * time.Millisecond)
		}
	}
	axBridge.cfRelease(attrFS)

	var x, y, w, h int
	if targetArea.Width <= 960 || targetArea.Height > targetArea.Width {
		// Portrait / compact virtual display: sleek 8pt margin so left/right/bottom resize edges stay comfortably touchable!
		margin := 8
		w = max(320, targetArea.Width-margin*2)
		h = max(320, targetArea.Height-margin*2)
		x = targetArea.X + margin
		y = targetArea.Y + margin
	} else {
		inset := insetRectForArea(targetArea)
		x, y, w, h = inset.X, inset.Y, inset.Width, inset.Height
	}

	targetRect := mygo.Rectangle{X: x, Y: y, Width: w, Height: h}
	attrPos := makeCFStr("AXPosition")
	attrSize := makeCFStr("AXSize")
	defer axBridge.cfRelease(attrPos)
	defer axBridge.cfRelease(attrSize)

	applySize := func(sz cgSize) {
		if v := axBridge.axValueCreate(kAXValueCGSizeType, unsafe.Pointer(&sz)); v != 0 {
			_ = axBridge.axSetAttr(axWin, attrSize, v)
			axBridge.cfRelease(v)
		}
	}
	applyPos := func(pt cursorPoint) {
		if v := axBridge.axValueCreate(kAXValueCGPointType, unsafe.Pointer(&pt)); v != 0 {
			_ = axBridge.axSetAttr(axWin, attrPos, v)
			axBridge.cfRelease(v)
		}
	}

	pt := cursorPoint{X: float64(targetRect.X), Y: float64(targetRect.Y)}
	sz := cgSize{W: float64(targetRect.Width), H: float64(targetRect.Height)}

	insideTargetDisplay := func(r mygo.Rectangle) bool {
		return r.X >= targetArea.X-4 &&
			r.Y >= targetArea.Y-16 &&
			r.X < targetArea.X+targetArea.Width-40 &&
			r.Y < targetArea.Y+targetArea.Height-40
	}

	// Step 1: If crossing from another display/Space, pre-shrink and execute multi-hop AXPosition landing!
	// macOS "Displays have separate Spaces" clamps a single cross-display AXPosition call ~11-40pt inside the
	// source display edge (leaving Finder/AppKit windows stuck straddling halfway). A 2-hop landing with a
	// short WindowServer settle cleanly transfers Space ownership onto the target display!
	cur, hasCur := readAXWindowFrame(axWin)
	if !hasCur || !insideTargetDisplay(cur) {
		if hasCur && (cur.Width > min(targetRect.Width, 620) || cur.Height > min(targetRect.Height, 580)) {
			applySize(cgSize{
				W: float64(min(cur.Width, min(targetRect.Width, 620))),
				H: float64(min(cur.Height, min(targetRect.Height, 580))),
			})
			time.Sleep(35 * time.Millisecond)
		}
		for hop := 0; hop < 4; hop++ {
			hopPt := pt
			if hop == 0 {
				// Push past the display seam on hop 0 so the window's majority enters the target Space
				hopPt = cursorPoint{
					X: float64(targetRect.X + min(60, targetArea.Width/8)),
					Y: float64(targetRect.Y + min(60, targetArea.Height/8)),
				}
			}
			applyPos(hopPt)
			time.Sleep(95 * time.Millisecond)
			if actual, ok := readAXWindowFrame(axWin); ok && insideTargetDisplay(actual) {
				break
			}
		}
	}

	// Step 2: Now that the window belongs to the target display/Space, expand to full target size AND lock exact position
	// AFTER resize (so Finder/Chrome never shifts left across the display seam when growing!).
	applyPos(pt)
	time.Sleep(35 * time.Millisecond)
	applySize(sz)
	time.Sleep(45 * time.Millisecond)
	applyPos(pt)

	// Step 3: Wait for Chromium/Finder/Electron async screen-change settle and verify/re-enforce exact bounds
	for attempt := 0; attempt < 3; attempt++ {
		time.Sleep(60 * time.Millisecond)
		if actual, ok := readAXWindowFrame(axWin); ok {
			posOK := actual.X >= targetArea.X-4 &&
				actual.X+actual.Width <= targetArea.X+targetArea.Width+4 &&
				absInt(actual.X-targetRect.X) <= 10 &&
				absInt(actual.Y-targetRect.Y) <= 14
			sizeOK := actual.Width <= targetArea.Width &&
				absInt(actual.Width-targetRect.Width) <= 16 &&
				absInt(actual.Height-targetRect.Height) <= 28
			if posOK && sizeOK {
				return true
			}
		}
		applySize(sz)
		time.Sleep(40 * time.Millisecond)
		applyPos(pt)
	}
	return true
}

func absInt(v int) int {
	if v < 0 {
		return -v
	}
	return v
}

var lastRemoteInputNano atomic.Int64

func noteRemoteInteraction() {
	lastRemoteInputNano.Store(time.Now().UnixNano())
}

func timeSinceRemoteInteraction() time.Duration {
	ns := lastRemoteInputNano.Load()
	if ns == 0 {
		return 24 * time.Hour
	}
	return time.Since(time.Unix(0, ns))
}

func getFrontmostRegularApp() (int32, string) {
	if !loadAppBridge() {
		return 0, ""
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	pool := appBridge.poolPush()
	defer appBridge.poolPop(pool)

	wsCls := appBridge.getClass("NSWorkspace")
	if wsCls == 0 {
		return 0, ""
	}
	ws := appBridge.msg0(wsCls, appBridge.selReg("sharedWorkspace"))
	if ws == 0 {
		return 0, ""
	}
	front := appBridge.msg0(ws, appBridge.selReg("frontmostApplication"))
	if front == 0 {
		return 0, ""
	}
	if appBridge.msgInt(front, appBridge.selReg("activationPolicy")) != 0 {
		return 0, ""
	}
	pid := int32(appBridge.msgInt(front, appBridge.selReg("processIdentifier")))
	bundleID := nsStrToGo(appBridge.msg0(front, appBridge.selReg("bundleIdentifier")))
	return pid, bundleID
}

var virtualFollow struct {
	mu        sync.Mutex
	displayID uint32
	stopCh    chan struct{}
}

// setActiveVirtualDisplayForFollow watches frontmost regular app switches while a Phone Virtual Display is active.
// If the user opens a file from Finder (e.g. launching Sublime Text / Preview / Notes) or launches an app via
// Spotlight while actively interacting with the Virtual Display, the newly activated app's window is automatically
// brought onto the Virtual Display (and restored when Virtual Display closes)!
func setActiveVirtualDisplayForFollow(displayID uint32) {
	virtualFollow.mu.Lock()
	if virtualFollow.displayID == displayID {
		virtualFollow.mu.Unlock()
		return
	}
	if virtualFollow.stopCh != nil {
		close(virtualFollow.stopCh)
		virtualFollow.stopCh = nil
	}
	virtualFollow.displayID = displayID
	if displayID == 0 {
		virtualFollow.mu.Unlock()
		return
	}
	stopCh := make(chan struct{})
	virtualFollow.stopCh = stopCh
	virtualFollow.mu.Unlock()

	go func(targetID uint32, stop <-chan struct{}) {
		lastPID, _ := getFrontmostRegularApp()
		var lastFocusedWID uint32
		if lastPID > 0 && loadAXBridge() && pointerPermissionFast() {
			if axApp := axBridge.axCreateApp(lastPID); axApp != 0 {
				lastFocusedWID, _, _ = getFocusedStandardAXWindowMeta(axApp)
				axBridge.cfRelease(axApp)
			}
		}
		ticker := time.NewTicker(250 * time.Millisecond)
		defer ticker.Stop()

		for {
			select {
			case <-stop:
				return
			case <-ticker.C:
				pid, bundleID := getFrontmostRegularApp()
				if pid <= 0 {
					continue
				}
				if strings.EqualFold(bundleID, "local.tvcontroller.livingroom") {
					lastPID = pid
					lastFocusedWID = 0
					continue
				}
				// Only auto-pull windows while the user is actively interacting from their phone
				if timeSinceRemoteInteraction() > 15*time.Second {
					lastPID = pid
					continue
				}
				if !loadAXBridge() || !pointerPermissionFast() || loadPointer() != nil || quartz.displayBounds == nil {
					continue
				}

				// Inspect BOTH frontmost app AND its currently focused window ID (catches WeChat
				// "在独立窗口显示", Chrome Cmd+N, Finder Cmd+N, Preferences, and all child popup windows
				// even when the same app was already frontmost!).
				var curWID uint32
				var curRect mygo.Rectangle
				var hasWin bool
				if axApp := axBridge.axCreateApp(pid); axApp != 0 {
					curWID, curRect, hasWin = getFocusedStandardAXWindowMeta(axApp)
					axBridge.cfRelease(axApp)
				}

				appSwitched := (pid != lastPID)
				windowSwitched := hasWin && curWID != 0 && curWID != lastFocusedWID
				if !appSwitched && !windowSwitched {
					continue
				}
				lastPID = pid
				if curWID != 0 {
					lastFocusedWID = curWID
				}

				db := quartz.displayBounds(targetID)
				if db.Size.W < 100 || db.Size.H < 100 {
					continue
				}
				if hasWin && windowCenterInsideRect(curRect, db) {
					continue
				}

				// Wait briefly so newly opened windows (Sublime Text / WeChat chat popup / Preview) settle
				select {
				case <-stop:
					return
				case <-time.After(160 * time.Millisecond):
				}
				virtualFollow.mu.Lock()
				stillActive := (virtualFollow.displayID == targetID)
				virtualFollow.mu.Unlock()
				if !stillActive {
					return
				}

				// Re-check focused window after settle, then pull off-display window(s) onto Virtual Display
				// and immediately restore Lounge on the TV if this popup knocked the TV off Lounge's Space!
				_ = moveAppMainWindowToDisplay(pid, bundleID, targetID)
				if axApp := axBridge.axCreateApp(pid); axApp != 0 {
					if wAfter, _, ok := getFocusedStandardAXWindowMeta(axApp); ok && wAfter != 0 {
						lastFocusedWID = wAfter
					}
					axBridge.cfRelease(axApp)
				}
			}
		}
	}(displayID, stopCh)
}

// applyWindowLayoutPreset resizes, tiles, shrinks, minimizes, rescues all app windows,
// or restores Lounge on the TV cleanly with 1 tap from the phone!
func applyWindowLayoutPreset(preset string, targetDisplayID uint32) error {
	preset = strings.ToLower(strings.TrimSpace(preset))
	if preset == "" {
		return errors.New("无效的窗口排版参数")
	}
	if preset == "close" {
		return postKeyCombo("cmd+w")
	}
	if preset == "restore-lounge" {
		curPID, curBundle := getFrontmostRegularApp()
		virtualFollow.mu.Lock()
		vid := virtualFollow.displayID
		virtualFollow.mu.Unlock()
		maybeRestoreLoungeOnTVKeepingFocus(curPID, curBundle, vid, true)
		return nil
	}
	if err := loadPointer(); err != nil {
		return err
	}
	if !loadAXBridge() || !pointerPermissionFast() {
		return errors.New("需要辅助功能权限才能调整窗口")
	}

	pid, bundleID := getFrontmostRegularApp()
	if pid <= 0 || strings.EqualFold(bundleID, "local.tvcontroller.livingroom") {
		if preset == "minimize" {
			return postKeyCombo("cmd+m")
		}
		return errors.New("请先点击一个目标应用窗口")
	}

	if targetDisplayID == 0 {
		virtualFollow.mu.Lock()
		targetDisplayID = virtualFollow.displayID
		virtualFollow.mu.Unlock()
	}
	if targetDisplayID == 0 && quartz.mainDisplayID != nil {
		targetDisplayID = quartz.mainDisplayID()
	}
	if quartz.displayBounds == nil || targetDisplayID == 0 {
		return errors.New("无法获取当前显示器尺寸")
	}
	if preset == "pull-all" {
		return moveAppMainWindowToDisplay(pid, bundleID, targetDisplayID)
	}
	db := quartz.displayBounds(targetDisplayID)
	if db.Size.W < 100 || db.Size.H < 100 {
		return errors.New("当前显示器未在线")
	}

	workArea := mygo.Rectangle{
		X:      int(db.Origin.X),
		Y:      int(db.Origin.Y) + 28,
		Width:  int(db.Size.W),
		Height: max(120, int(db.Size.H)-28),
	}

	axApp := axBridge.axCreateApp(pid)
	if axApp == 0 {
		return errors.New("无法访问当前应用窗口")
	}
	defer axBridge.cfRelease(axApp)

	handled := false
	isCompactDisplay := workArea.Width <= 960 || workArea.Height > workArea.Width
	withBestStandardAXWindow(axApp, func(win uintptr) {
		handled = true
		if preset == "minimize" {
			attrMin := makeCFStr("AXMinimized")
			errCode := axBridge.axSetAttr(win, attrMin, axBridge.cfBoolTrue)
			axBridge.cfRelease(attrMin)
			if errCode != 0 {
				_ = postKeyCombo("cmd+m")
			}
			return
		}

		if isCompactDisplay {
			rememberVirtualWindowFrame(pid, win)
		}

		// Exit native macOS FullScreen first if active so AXPosition/AXSize take effect cleanly
		attrFS := makeCFStr("AXFullScreen")
		var fsVal uintptr
		if axBridge.axCopyAttr(win, attrFS, &fsVal) == 0 && fsVal != 0 {
			isFS := (fsVal == axBridge.cfBoolTrue)
			axBridge.cfRelease(fsVal)
			if isFS {
				_ = axBridge.axSetAttr(win, attrFS, axBridge.cfBoolFalse)
				time.Sleep(380 * time.Millisecond)
			}
		}
		axBridge.cfRelease(attrFS)

		const margin = 8
		const gap = 6
		innerX := workArea.X + margin
		innerY := workArea.Y + margin
		innerW := max(320, workArea.Width-margin*2)
		innerH := max(300, workArea.Height-margin*2)

		var target mygo.Rectangle
		switch preset {
		case "fill":
			target = mygo.Rectangle{X: innerX, Y: innerY, Width: innerW, Height: innerH}
		case "compact":
			var w, h int
			if workArea.Height > workArea.Width {
				w = max(360, int(float64(innerW)*0.86))
				h = max(320, int(float64(innerH)*0.54))
			} else {
				w = max(460, int(float64(innerW)*0.66))
				h = max(360, int(float64(innerH)*0.72))
			}
			target = mygo.Rectangle{
				X:      workArea.X + (workArea.Width-w)/2,
				Y:      workArea.Y + (workArea.Height-h)/2,
				Width:  w,
				Height: h,
			}
		case "shrink", "grow":
			cur, ok := readAXWindowFrame(win)
			if !ok {
				cur = mygo.Rectangle{X: innerX, Y: innerY, Width: innerW, Height: innerH}
			}
			scale := 0.85
			if preset == "grow" {
				scale = 1.18
			}
			w := int(float64(cur.Width) * scale)
			h := int(float64(cur.Height) * scale)
			w = max(360, min(innerW, w))
			h = max(300, min(innerH, h))
			cx := cur.X + cur.Width/2
			cy := cur.Y + cur.Height/2
			if cx < workArea.X || cx > workArea.X+workArea.Width || cy < workArea.Y || cy > workArea.Y+workArea.Height {
				cx = workArea.X + workArea.Width/2
				cy = workArea.Y + workArea.Height/2
			}
			nx := max(innerX, min(innerX+innerW-w, cx-w/2))
			ny := max(innerY, min(innerY+innerH-h, cy-h/2))
			target = mygo.Rectangle{X: nx, Y: ny, Width: w, Height: h}
		case "top":
			halfH := max(240, (innerH-gap)/2)
			target = mygo.Rectangle{X: innerX, Y: innerY, Width: innerW, Height: halfH}
		case "bottom":
			halfH := max(240, (innerH-gap)/2)
			target = mygo.Rectangle{X: innerX, Y: innerY + halfH + gap, Width: innerW, Height: max(240, innerH-halfH-gap)}
		case "left":
			halfW := max(300, (innerW-gap)/2)
			target = mygo.Rectangle{X: innerX, Y: innerY, Width: halfW, Height: innerH}
		case "right":
			halfW := max(300, (innerW-gap)/2)
			target = mygo.Rectangle{X: innerX + halfW + gap, Y: innerY, Width: max(300, innerW-halfW-gap), Height: innerH}
		default:
			return
		}

		setAXWindowExactFrame(win, target)
		actRaise := makeCFStr("AXRaise")
		axBridge.axPerform(win, actRaise)
		axBridge.cfRelease(actRaise)
	})

	if !handled {
		if preset == "minimize" {
			return postKeyCombo("cmd+m")
		}
		return errors.New("当前应用没有可调整的标准窗口")
	}
	return nil
}

// readSystemClipboardText reads plain UTF-8 text from macOS NSPasteboard.generalPasteboard
// safely without colliding with keyboard_darwin.go's transient paste-typing session.
func readSystemClipboardText() string {
	textSession.mu.Lock()
	defer textSession.mu.Unlock()

	if textSession.active {
		if textSession.timer != nil {
			textSession.timer.Stop()
			textSession.timer = nil
		}
		restorePasteboardLocked(textSession.saved, textSession.changeCount)
		textSession.saved = nil
		textSession.active = false
	}

	if !loadPasteboardBridge() {
		return ""
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	pool := pbBridge.poolPush()
	defer pbBridge.poolPop(pool)

	pb := pbBridge.msg0(pbBridge.clsPasteboard, pbBridge.selGeneralPasteboard)
	if pb == 0 {
		return ""
	}
	nsType := makeNSString("public.utf8-plain-text")
	nsData := pbBridge.msg1(pb, pbBridge.selDataForType, nsType)
	if nsData == 0 {
		return ""
	}
	length := pbBridge.msgInt(nsData, pbBridge.selLength)
	if length <= 0 {
		return ""
	}
	const maxBytes = 16384
	readLen := int(length)
	if readLen > maxBytes {
		readLen = maxBytes
	}
	ptr := pbBridge.msgPtr(nsData, pbBridge.selBytes)
	if ptr == nil {
		return ""
	}
	raw := append([]byte(nil), unsafe.Slice(ptr, readLen)...)
	return strings.ToValidUTF8(string(raw), "")
}

// writeSystemClipboardText writes plain UTF-8 text explicitly to macOS generalPasteboard.
func writeSystemClipboardText(text string) error {
	textSession.mu.Lock()
	defer textSession.mu.Unlock()

	if textSession.timer != nil {
		textSession.timer.Stop()
		textSession.timer = nil
	}
	textSession.saved = nil
	textSession.active = false

	if !loadPasteboardBridge() {
		return errors.New("无法访问 macOS 剪贴板")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	pool := pbBridge.poolPush()
	defer pbBridge.poolPop(pool)

	pb := pbBridge.msg0(pbBridge.clsPasteboard, pbBridge.selGeneralPasteboard)
	if pb == 0 {
		return errors.New("无法访问 macOS 剪贴板")
	}
	pbBridge.msg0(pb, pbBridge.selClearContents)

	item := pbBridge.msg0(pbBridge.msg0(pbBridge.msg0(pbBridge.clsPasteboardItem, pbBridge.selAlloc), pbBridge.selInit), pbBridge.selAutorelease)
	if item == 0 {
		return errors.New("创建剪贴板项失败")
	}
	nsText := makeNSString(text)
	nsUTF8Type := makeNSString("public.utf8-plain-text")
	pbBridge.msg2Bool(item, pbBridge.selSetStringForType, nsText, nsUTF8Type)

	arr := pbBridge.msg0(pbBridge.clsNSMutableArray, pbBridge.selArray)
	pbBridge.msg1(arr, pbBridge.selAddObject, item)
	pbBridge.msg1Bool(pb, pbBridge.selWriteObjects, arr)
	return nil
}
