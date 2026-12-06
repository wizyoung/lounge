//go:build darwin

package main

import (
	"encoding/base64"
	"errors"
	"os/exec"
	"runtime"
	"strings"
	"sync"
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
	for i := int64(0); i < count && i < 64; i++ {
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

// moveAppMainWindowToDisplay relocates an application's frontmost standard window cleanly onto targetDisplayID
// (fitting even narrow portrait Virtual Displays!) and activates the app.
func moveAppMainWindowToDisplay(pid int32, bundleID string, targetDisplayID uint32) error {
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

	attrFocused := makeCFStr("AXFocusedWindow")
	attrWins := makeCFStr("AXWindows")
	attrMain := makeCFStr("AXMain")
	attrFront := makeCFStr("AXFrontmost")
	actRaise := makeCFStr("AXRaise")
	defer axBridge.cfRelease(attrFocused)
	defer axBridge.cfRelease(attrWins)
	defer axBridge.cfRelease(attrMain)
	defer axBridge.cfRelease(attrFront)
	defer axBridge.cfRelease(actRaise)

	var winRef uintptr
	if axBridge.axCopyAttr(axApp, attrFocused, &winRef) != 0 || winRef == 0 {
		var arr uintptr
		if axBridge.axCopyAttr(axApp, attrWins, &arr) == 0 && arr != 0 {
			if axBridge.cfArrCount(arr) > 0 {
				first := axBridge.cfArrAt(arr, 0)
				if first != 0 {
					// Move directly while arr owns the ref
					moveAXWindowToFitDisplay(first, targetArea)
					axBridge.axSetAttr(first, attrMain, axBridge.cfBoolTrue)
					axBridge.axPerform(first, actRaise)
					axBridge.axSetAttr(axApp, attrFront, axBridge.cfBoolTrue)
				}
			}
			axBridge.cfRelease(arr)
			return nil
		}
		return errors.New("该应用当前没有可移动的窗口")
	}
	defer axBridge.cfRelease(winRef)

	moveAXWindowToFitDisplay(winRef, targetArea)
	axBridge.axSetAttr(winRef, attrMain, axBridge.cfBoolTrue)
	axBridge.axPerform(winRef, actRaise)
	axBridge.axSetAttr(axApp, attrFront, axBridge.cfBoolTrue)
	return nil
}

// moveAXWindowToFitDisplay fills narrow/portrait virtual displays neatly (~96% width)
// and centers cleanly on standard widescreen monitors.
func moveAXWindowToFitDisplay(axWin uintptr, targetArea mygo.Rectangle) bool {
	if axWin == 0 || targetArea.Width <= 0 || targetArea.Height <= 0 || !loadAXBridge() {
		return false
	}
	const (
		kAXValueCGPointType int32 = 1
		kAXValueCGSizeType  int32 = 2
	)
	var x, y, w, h int
	if targetArea.Width <= 900 || targetArea.Height > targetArea.Width {
		// Portrait / compact virtual display: fill edge-to-edge cleanly!
		margin := 4
		w = max(240, targetArea.Width-margin*2)
		h = max(240, targetArea.Height-margin*2)
		x = targetArea.X + margin
		y = targetArea.Y + margin
	} else {
		inset := insetRectForArea(targetArea)
		x, y, w, h = inset.X, inset.Y, inset.Width, inset.Height
	}

	pt := cursorPoint{X: float64(x), Y: float64(y)}
	sz := cgSize{W: float64(w), H: float64(h)}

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
	_ = axBridge.axSetAttr(axWin, attrPos, valPos1)
	_ = axBridge.axSetAttr(axWin, attrSize, valSize)
	_ = axBridge.axSetAttr(axWin, attrPos, valPos2)
	return true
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
