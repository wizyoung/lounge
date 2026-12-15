//go:build darwin

package main

import (
	"errors"
	"fmt"
	"math"
	"runtime"
	"strings"
	"sync"
	"time"
	"unicode/utf16"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/egoist/mygo"
)

// Complete macOS virtual key codes (HIToolbox/Events.h) for universal Mac keyboard control.
var universalMacKeyCodes = map[string]uint16{
	// Letters
	"a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
	"b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
	"o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
	// Digits
	"1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
	// Punctuation
	"equal": 24, "minus": 27, "rightbracket": 30, "leftbracket": 33,
	"quote": 39, "semicolon": 41, "backslash": 42, "comma": 43,
	"slash": 44, "period": 47, "grave": 50,
	// Control & navigation
	"return": 36, "enter": 36,
	"tab": 48,
	"space": 49,
	"backspace": 51, "delete": 51,
	"escape": 53, "esc": 53,
	"forwarddelete": 117, "del": 117,
	"home": 115, "end": 119, "pageup": 116, "pagedown": 121,
	"left": 123, "right": 124, "down": 125, "up": 126,
	// Function keys (Mac-to-Mac physical keyboard passthrough)
	"f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
	"f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
	// Input source switch / Caps Lock
	"capslock": 57, "switch-input": 57,
}

const (
	cgFlagShift     uint64 = 1 << 17
	cgFlagAlternate uint64 = 1 << 19

	macKeyShift  uint16 = 56
	macKeyOption uint16 = 58
)

var unicodeKeyFunc struct {
	once sync.Once
	fn   func(uintptr, uintptr, uintptr)
}

func loadUnicodeKeyFunc() bool {
	unicodeKeyFunc.once.Do(func() {
		cg, err := purego.Dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		if addr, err := purego.Dlsym(cg, "CGEventKeyboardSetUnicodeString"); err == nil {
			purego.RegisterFunc(&unicodeKeyFunc.fn, addr)
		}
	})
	return unicodeKeyFunc.fn != nil
}

// parseKeyCombo parses strings like "backspace", "cmd+space", "cmd+shift+z", "ctrl+left".
func parseKeyCombo(spec string) (uint16, uint64, bool) {
	raw := strings.ToLower(strings.TrimSpace(spec))
	if raw == "" {
		return 0, 0, false
	}
	parts := strings.Split(raw, "+")
	var flags uint64
	keyName := parts[len(parts)-1]
	for _, mod := range parts[:len(parts)-1] {
		switch strings.TrimSpace(mod) {
		case "cmd", "command", "meta", "super":
			flags |= cgFlagCommand
		case "ctrl", "control":
			flags |= cgFlagControl
		case "opt", "option", "alt":
			flags |= cgFlagAlternate
		case "shift":
			flags |= cgFlagShift
		default:
			return 0, 0, false
		}
	}
	code, ok := universalMacKeyCodes[strings.TrimSpace(keyName)]
	if !ok {
		return 0, 0, false
	}
	return code, flags, true
}

func isValidKeyCombo(spec string) bool {
	_, _, ok := parseKeyCombo(spec)
	return ok
}

// postKeyCombo injects any Mac key or modifier shortcut cleanly on an isolated Private CGEventSource.
func postKeyCombo(spec string) error {
	raw := strings.ToLower(strings.TrimSpace(spec))
	// Synthetic CGEvent keycode 57 (Caps Lock) is ignored by macOS input-source switching ("Use Caps Lock to switch ABC");
	// handle bare capslock / switch-input via native Carbon TISSelectInputSource on LivingRoomOSD's main runloop!
	if raw == "capslock" || raw == "switch-input" {
		if sendFloatingOSD(osdMessage{Kind: "switch-input"}, mygo.Rectangle{}) {
			return nil
		}
	}
	code, flags, ok := parseKeyCombo(spec)
	if !ok {
		return fmt.Errorf("不支持的按键：%s", spec)
	}
	return postKeyCodeFlags(code, flags)
}

func postKeyCodeFlags(code uint16, flags uint64) error {
	if err := loadPointer(); err != nil {
		return err
	}
	if !pointerPermissionFast() && !pointerPermission() {
		return errors.New("需要辅助功能权限才能发送系统按键")
	}

	keySrc := quartz.sourceCreate(-1) // kCGEventSourceStatePrivate
	if keySrc != 0 {
		defer quartz.release(keySrc)
	}

	type modSpec struct {
		flag uint64
		code uint16
	}
	mods := []modSpec{
		{cgFlagControl, macKeyControl},
		{cgFlagAlternate, macKeyOption},
		{cgFlagShift, macKeyShift},
		{cgFlagCommand, macKeyCommand},
	}

	// Emit real modifier key-down events first so macOS system hotkeys (Spotlight, Spaces, Cmd+Tab) trigger reliably.
	var activeFlags uint64
	if flags != 0 {
		for _, m := range mods {
			if flags&m.flag != 0 {
				activeFlags |= m.flag
				if ev := quartz.keyboard(keySrc, m.code, true); ev != 0 {
					quartz.setFlags(ev, activeFlags)
					quartz.post(0, ev)
					quartz.release(ev)
				}
			}
		}
		time.Sleep(8 * time.Millisecond)
	}

	down := quartz.keyboard(keySrc, code, true)
	if down == 0 {
		return errors.New("无法创建键盘事件")
	}
	quartz.setFlags(down, mergeNativeKeyFlags(down, flags))
	quartz.post(0, down)
	quartz.release(down)

	holdDuration := 18 * time.Millisecond
	if flags == 0 {
		holdDuration = 10 * time.Millisecond
	}
	time.Sleep(holdDuration)

	up := quartz.keyboard(keySrc, code, false)
	if up == 0 {
		return errors.New("无法创建键盘释放事件")
	}
	quartz.setFlags(up, mergeNativeKeyFlags(up, flags))
	quartz.post(0, up)
	quartz.release(up)

	if flags != 0 {
		time.Sleep(6 * time.Millisecond)
		for i := len(mods) - 1; i >= 0; i-- {
			m := mods[i]
			if flags&m.flag != 0 {
				activeFlags &^= m.flag
				if ev := quartz.keyboard(keySrc, m.code, false); ev != 0 {
					quartz.setFlags(ev, activeFlags)
					quartz.post(0, ev)
					quartz.release(ev)
				}
			}
		}
	}
	return nil
}

// postUnicodeText injects raw Unicode characters via CGEventKeyboardSetUnicodeString (fallback / direct key mode).
func postUnicodeText(text string) error {
	if err := loadPointer(); err != nil {
		return err
	}
	if !pointerPermissionFast() && !pointerPermission() {
		return errors.New("需要辅助功能权限才能输入文字")
	}
	if !loadUnicodeKeyFunc() {
		return errors.New("无法初始化系统键盘文字接口")
	}

	keySrc := quartz.sourceCreate(-1)
	if keySrc != 0 {
		defer quartz.release(keySrc)
	}

	text = strings.ReplaceAll(text, "\r\n", "\n")
	for _, r := range text {
		switch r {
		case '\n':
			if err := postKeyCodeFlags(36, 0); err != nil {
				return err
			}
			continue
		case '\t':
			if err := postKeyCodeFlags(48, 0); err != nil {
				return err
			}
			continue
		}
		u16 := utf16.Encode([]rune{r})
		if len(u16) == 0 {
			continue
		}
		down := quartz.keyboard(keySrc, 0, true)
		if down != 0 {
			quartz.setFlags(down, 0)
			unicodeKeyFunc.fn(down, uintptr(len(u16)), uintptr(unsafe.Pointer(&u16[0])))
			runtime.KeepAlive(u16)
			quartz.post(0, down)
			quartz.release(down)
		}
		up := quartz.keyboard(keySrc, 0, false)
		if up != 0 {
			quartz.setFlags(up, 0)
			quartz.post(0, up)
			quartz.release(up)
		}
		time.Sleep(4 * time.Millisecond)
	}
	return nil
}

// --- Transient Clipboard-Preserving Paste Bridge (NSPasteboard via libobjc) ---
// Bypasses macOS Chinese IME (WeType / Apple Pinyin) completely so both English and Chinese
// type cleanly into ANY frontmost macOS app, while tagging writes as org.nspasteboard.TransientType
// (ignored by clipboard managers) and restoring the user's original clipboard right after typing pauses.

type savedPBItem struct {
	entries []savedPBEntry
}

type savedPBEntry struct {
	uti  string
	data []byte
}

var pbBridge struct {
	once          sync.Once
	ok            bool
	getClass      func(string) uintptr
	selReg        func(string) uintptr
	poolPush      func() uintptr
	poolPop       func(uintptr)
	msg0          func(uintptr, uintptr) uintptr
	msgInt        func(uintptr, uintptr) int64
	msg1          func(uintptr, uintptr, uintptr) uintptr
	msg1Bool      func(uintptr, uintptr, uintptr) bool
	msg2          func(uintptr, uintptr, uintptr, uintptr) uintptr
	msg2Bool      func(uintptr, uintptr, uintptr, uintptr) bool
	msgCStr       func(uintptr, uintptr, string) uintptr
	msgPtr        func(uintptr, uintptr) *byte
	msgBytesLen   func(uintptr, uintptr, uintptr, uintptr) uintptr
	msgAtIdx      func(uintptr, uintptr, uintptr) uintptr

	clsPasteboard     uintptr
	clsPasteboardItem uintptr
	clsNSString       uintptr
	clsNSData         uintptr
	clsNSMutableArray uintptr

	selGeneralPasteboard     uintptr
	selChangeCount           uintptr
	selClearContents         uintptr
	selPrepareForNewContents uintptr
	selPasteboardItems       uintptr
	selTypes             uintptr
	selDataForType       uintptr
	selSetStringForType  uintptr
	selSetDataForType    uintptr
	selWriteObjects      uintptr
	selAlloc             uintptr
	selInit              uintptr
	selAutorelease       uintptr
	selCount             uintptr
	selObjectAtIndex     uintptr
	selAddObject         uintptr
	selArray             uintptr
	selStringWithUTF8    uintptr
	selUTF8String        uintptr
	selDataWithBytesLen  uintptr
	selData              uintptr
	selBytes             uintptr
	selLength            uintptr
}

func loadPasteboardBridge() bool {
	pbBridge.once.Do(func() {
		_, _ = purego.Dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		_, _ = purego.Dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		objc, err := purego.Dlopen("/usr/lib/libobjc.A.dylib", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		for _, s := range []struct {
			fn   any
			name string
		}{
			{&pbBridge.getClass, "objc_getClass"},
			{&pbBridge.selReg, "sel_registerName"},
			{&pbBridge.poolPush, "objc_autoreleasePoolPush"},
			{&pbBridge.poolPop, "objc_autoreleasePoolPop"},
			{&pbBridge.msg0, "objc_msgSend"},
			{&pbBridge.msgInt, "objc_msgSend"},
			{&pbBridge.msg1, "objc_msgSend"},
			{&pbBridge.msg1Bool, "objc_msgSend"},
			{&pbBridge.msg2, "objc_msgSend"},
			{&pbBridge.msg2Bool, "objc_msgSend"},
			{&pbBridge.msgCStr, "objc_msgSend"},
			{&pbBridge.msgPtr, "objc_msgSend"},
			{&pbBridge.msgBytesLen, "objc_msgSend"},
			{&pbBridge.msgAtIdx, "objc_msgSend"},
		} {
			addr, err := purego.Dlsym(objc, s.name)
			if err != nil {
				return
			}
			purego.RegisterFunc(s.fn, addr)
		}

		pbBridge.clsPasteboard = pbBridge.getClass("NSPasteboard")
		pbBridge.clsPasteboardItem = pbBridge.getClass("NSPasteboardItem")
		pbBridge.clsNSString = pbBridge.getClass("NSString")
		pbBridge.clsNSData = pbBridge.getClass("NSData")
		pbBridge.clsNSMutableArray = pbBridge.getClass("NSMutableArray")
		if pbBridge.clsPasteboard == 0 || pbBridge.clsPasteboardItem == 0 || pbBridge.clsNSString == 0 || pbBridge.clsNSData == 0 || pbBridge.clsNSMutableArray == 0 {
			return
		}

		pbBridge.selGeneralPasteboard = pbBridge.selReg("generalPasteboard")
		pbBridge.selChangeCount = pbBridge.selReg("changeCount")
		pbBridge.selClearContents = pbBridge.selReg("clearContents")
		pbBridge.selPrepareForNewContents = pbBridge.selReg("prepareForNewContentsWithOptions:")
		pbBridge.selPasteboardItems = pbBridge.selReg("pasteboardItems")
		pbBridge.selTypes = pbBridge.selReg("types")
		pbBridge.selDataForType = pbBridge.selReg("dataForType:")
		pbBridge.selSetStringForType = pbBridge.selReg("setString:forType:")
		pbBridge.selSetDataForType = pbBridge.selReg("setData:forType:")
		pbBridge.selWriteObjects = pbBridge.selReg("writeObjects:")
		pbBridge.selAlloc = pbBridge.selReg("alloc")
		pbBridge.selInit = pbBridge.selReg("init")
		pbBridge.selAutorelease = pbBridge.selReg("autorelease")
		pbBridge.selCount = pbBridge.selReg("count")
		pbBridge.selObjectAtIndex = pbBridge.selReg("objectAtIndex:")
		pbBridge.selAddObject = pbBridge.selReg("addObject:")
		pbBridge.selArray = pbBridge.selReg("array")
		pbBridge.selStringWithUTF8 = pbBridge.selReg("stringWithUTF8String:")
		pbBridge.selUTF8String = pbBridge.selReg("UTF8String")
		pbBridge.selDataWithBytesLen = pbBridge.selReg("dataWithBytes:length:")
		pbBridge.selData = pbBridge.selReg("data")
		pbBridge.selBytes = pbBridge.selReg("bytes")
		pbBridge.selLength = pbBridge.selReg("length")
		pbBridge.ok = true
	})
	return pbBridge.ok
}

func makeNSString(s string) uintptr {
	return pbBridge.msgCStr(pbBridge.clsNSString, pbBridge.selStringWithUTF8, s)
}

func readNSString(ns uintptr) string {
	if ns == 0 {
		return ""
	}
	cptr := pbBridge.msgPtr(ns, pbBridge.selUTF8String)
	if cptr == nil {
		return ""
	}
	slice := unsafe.Slice(cptr, 4096)
	for i, b := range slice {
		if b == 0 {
			return string(slice[:i])
		}
	}
	return string(slice)
}

func snapshotPasteboardLocked() ([]savedPBItem, bool) {
	if !loadPasteboardBridge() {
		return nil, false
	}
	// Pin goroutine to a single OS thread so objc_autoreleasePoolPush/Pop always run on the same thread!
	// Without LockOSThread, Go scheduler migration during XPC pasteboard IPC causes libobjc fatal abort (exit 2).
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	pool := pbBridge.poolPush()
	defer pbBridge.poolPop(pool)

	pb := pbBridge.msg0(pbBridge.clsPasteboard, pbBridge.selGeneralPasteboard)
	if pb == 0 {
		return nil, false
	}
	itemsArr := pbBridge.msg0(pb, pbBridge.selPasteboardItems)
	if itemsArr == 0 {
		return nil, true
	}
	nItems := pbBridge.msgInt(itemsArr, pbBridge.selCount)
	if nItems <= 0 {
		return nil, true
	}
	out := make([]savedPBItem, 0, nItems)
	for i := int64(0); i < nItems; i++ {
		item := pbBridge.msgAtIdx(itemsArr, pbBridge.selObjectAtIndex, uintptr(i))
		if item == 0 {
			continue
		}
		typesArr := pbBridge.msg0(item, pbBridge.selTypes)
		if typesArr == 0 {
			continue
		}
		nTypes := pbBridge.msgInt(typesArr, pbBridge.selCount)
		var saved savedPBItem
		for j := int64(0); j < nTypes; j++ {
			tObj := pbBridge.msgAtIdx(typesArr, pbBridge.selObjectAtIndex, uintptr(j))
			if tObj == 0 {
				continue
			}
			uti := readNSString(tObj)
			if uti == "" || uti == "org.nspasteboard.TransientType" || uti == "org.nspasteboard.AutoGeneratedType" {
				continue
			}
			nsData := pbBridge.msg1(item, pbBridge.selDataForType, tObj)
			if nsData == 0 {
				continue
			}
			length := pbBridge.msgInt(nsData, pbBridge.selLength)
			if length < 0 || length > 32*1024*1024 {
				continue
			}
			cp := make([]byte, length)
			if length > 0 {
				ptr := pbBridge.msgPtr(nsData, pbBridge.selBytes)
				if ptr == nil {
					continue
				}
				copy(cp, unsafe.Slice(ptr, length))
			}
			saved.entries = append(saved.entries, savedPBEntry{uti: uti, data: cp})
		}
		if len(saved.entries) > 0 {
			out = append(out, saved)
		}
	}
	return out, true
}

// NSPasteboardContentsCurrentHostOnly (1 << 0, macOS 10.12+): keeps transient pasteboard
// writes strictly local to this Mac so Continuity / Universal Clipboard NEVER broadcasts
// typed text back to the user's iPhone or iPad.
const nsPasteboardContentsCurrentHostOnly uintptr = 1

func clearPasteboardLocalOnlyLocked(pb uintptr) {
	if pbBridge.selPrepareForNewContents != 0 {
		pbBridge.msg1(pb, pbBridge.selPrepareForNewContents, nsPasteboardContentsCurrentHostOnly)
		return
	}
	pbBridge.msg0(pb, pbBridge.selClearContents)
}

func setTransientPasteboardTextLocked(text string) (int64, bool) {
	if !loadPasteboardBridge() {
		return 0, false
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	pool := pbBridge.poolPush()
	defer pbBridge.poolPop(pool)

	pb := pbBridge.msg0(pbBridge.clsPasteboard, pbBridge.selGeneralPasteboard)
	if pb == 0 {
		return 0, false
	}
	clearPasteboardLocalOnlyLocked(pb)

	item := pbBridge.msg0(pbBridge.msg0(pbBridge.msg0(pbBridge.clsPasteboardItem, pbBridge.selAlloc), pbBridge.selInit), pbBridge.selAutorelease)
	if item == 0 {
		return 0, false
	}

	nsText := makeNSString(text)
	nsUTF8Type := makeNSString("public.utf8-plain-text")
	pbBridge.msg2Bool(item, pbBridge.selSetStringForType, nsText, nsUTF8Type)

	// Mark as transient & auto-generated so clipboard history tools (Paste, Raycast, Maccy, Alfred) ignore it.
	emptyData := pbBridge.msg0(pbBridge.clsNSData, pbBridge.selData)
	pbBridge.msg2Bool(item, pbBridge.selSetDataForType, emptyData, makeNSString("org.nspasteboard.TransientType"))
	pbBridge.msg2Bool(item, pbBridge.selSetDataForType, emptyData, makeNSString("org.nspasteboard.AutoGeneratedType"))

	arr := pbBridge.msg0(pbBridge.clsNSMutableArray, pbBridge.selArray)
	pbBridge.msg1(arr, pbBridge.selAddObject, item)
	pbBridge.msg1Bool(pb, pbBridge.selWriteObjects, arr)

	return pbBridge.msgInt(pb, pbBridge.selChangeCount), true
}

func restorePasteboardLocked(items []savedPBItem, expectedChangeCount int64) {
	if !loadPasteboardBridge() {
		return
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	pool := pbBridge.poolPush()
	defer pbBridge.poolPop(pool)

	pb := pbBridge.msg0(pbBridge.clsPasteboard, pbBridge.selGeneralPasteboard)
	if pb == 0 {
		return
	}
	// If the user copied something new on Mac while typing, NEVER overwrite their new clipboard!
	if pbBridge.msgInt(pb, pbBridge.selChangeCount) != expectedChangeCount {
		return
	}
	clearPasteboardLocalOnlyLocked(pb)
	if len(items) == 0 {
		return
	}
	arr := pbBridge.msg0(pbBridge.clsNSMutableArray, pbBridge.selArray)
	for _, saved := range items {
		item := pbBridge.msg0(pbBridge.msg0(pbBridge.msg0(pbBridge.clsPasteboardItem, pbBridge.selAlloc), pbBridge.selInit), pbBridge.selAutorelease)
		if item == 0 {
			continue
		}
		for _, entry := range saved.entries {
			var nsData uintptr
			if len(entry.data) == 0 {
				nsData = pbBridge.msg0(pbBridge.clsNSData, pbBridge.selData)
			} else {
				nsData = pbBridge.msgBytesLen(
					pbBridge.clsNSData,
					pbBridge.selDataWithBytesLen,
					uintptr(unsafe.Pointer(&entry.data[0])),
					uintptr(len(entry.data)),
				)
				runtime.KeepAlive(entry.data)
			}
			pbBridge.msg2Bool(item, pbBridge.selSetDataForType, nsData, makeNSString(entry.uti))
		}
		pbBridge.msg1(arr, pbBridge.selAddObject, item)
	}
	pbBridge.msg1Bool(pb, pbBridge.selWriteObjects, arr)
}

var textSession struct {
	mu          sync.Mutex
	active      bool
	saved       []savedPBItem
	changeCount int64
	timer       *time.Timer
}

// postBackspacesFastLocked sends N consecutive Backspace keys on an isolated private CGEventSource.
func postBackspacesFastLocked(count int) error {
	if count <= 0 {
		return nil
	}
	if count > 120 {
		count = 120
	}
	keySrc := quartz.sourceCreate(-1) // kCGEventSourceStatePrivate
	if keySrc != 0 {
		defer quartz.release(keySrc)
	}
	for i := 0; i < count; i++ {
		down := quartz.keyboard(keySrc, 51, true)
		if down == 0 {
			return errors.New("无法创建退格键事件")
		}
		quartz.setFlags(down, 0)
		quartz.post(0, down)
		quartz.release(down)

		time.Sleep(6 * time.Millisecond)

		up := quartz.keyboard(keySrc, 51, false)
		if up == 0 {
			return errors.New("无法创建退格键释放事件")
		}
		quartz.setFlags(up, 0)
		quartz.post(0, up)
		quartz.release(up)

		if i+1 < count {
			time.Sleep(6 * time.Millisecond)
		}
	}
	return nil
}

// typeSystemText types arbitrary Unicode text (Chinese, English, Emoji, URLs, multiline) into
// ANY frontmost macOS app reliably — bypassing Chinese IME (WeType / Pinyin) hijacking while
// preserving the user's real clipboard and blocking Universal Clipboard sync.
func typeSystemText(text string, submit bool) error {
	return typeSystemTextWithDelete(text, submit, 0)
}

// typeSystemTextWithDelete atomically sends deleteBack backspaces (for iOS voice dictation &
// autocorrect diff revisions) followed by pasting text, strictly local-host-only (never firing
// macOS Universal Clipboard).
func typeSystemTextWithDelete(text string, submit bool, deleteBack int) error {
	if err := loadPointer(); err != nil {
		return err
	}
	if !pointerPermissionFast() && !pointerPermission() {
		return errors.New("需要辅助功能权限才能在电脑任意位置输入文字")
	}
	if deleteBack < 0 {
		deleteBack = 0
	}
	if text == "" && deleteBack == 0 {
		if submit {
			return postKeyCodeFlags(36, 0)
		}
		return nil
	}

	textSession.mu.Lock()
	defer textSession.mu.Unlock()

	if deleteBack > 0 {
		if err := postBackspacesFastLocked(deleteBack); err != nil {
			return err
		}
		if text != "" || submit {
			// Give Electron/WebKit/AppKit a brief beat to process deletions before paste/return.
			time.Sleep(18 * time.Millisecond)
		}
	}

	if text == "" {
		if submit {
			return postKeyCodeFlags(36, 0)
		}
		return nil
	}

	if textSession.timer != nil {
		textSession.timer.Stop()
		textSession.timer = nil
	}
	if !textSession.active {
		if snap, ok := snapshotPasteboardLocked(); ok {
			textSession.saved = snap
			textSession.active = true
		}
	}

	if cc, ok := setTransientPasteboardTextLocked(text); ok {
		textSession.changeCount = cc
		if err := postKeyCodeFlags(9, cgFlagCommand); err != nil { // Cmd+V
			return err
		}
		// Give the frontmost app a brief beat to read NSPasteboard before any subsequent chunk or restore.
		time.Sleep(38 * time.Millisecond)
		if submit {
			time.Sleep(40 * time.Millisecond)
			_ = postKeyCodeFlags(36, 0)
		}
		textSession.timer = time.AfterFunc(1200*time.Millisecond, func() {
			textSession.mu.Lock()
			defer textSession.mu.Unlock()
			if !textSession.active {
				return
			}
			restorePasteboardLocked(textSession.saved, textSession.changeCount)
			textSession.saved = nil
			textSession.active = false
			textSession.timer = nil
		})
		return nil
	}

	// Fallback if NSPasteboard wasn't reachable
	if err := postUnicodeText(text); err != nil {
		return err
	}
	if submit {
		time.Sleep(40 * time.Millisecond)
		return postKeyCodeFlags(36, 0)
	}
	return nil
}

// --- System-Wide Focused Text Input Detection via macOS Accessibility ---

var sysAX struct {
	once        sync.Once
	ok          bool
	createSys   func() uintptr
}

func loadSysAX() bool {
	if !loadAXBridge() {
		return false
	}
	sysAX.once.Do(func() {
		ax, err := purego.Dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		if addr, err := purego.Dlsym(ax, "AXUIElementCreateSystemWide"); err == nil {
			purego.RegisterFunc(&sysAX.createSys, addr)
			sysAX.ok = true
		}
	})
	return sysAX.ok
}

func readAXStringAttr(elem uintptr, attrName string) string {
	if elem == 0 {
		return ""
	}
	attr := makeCFStr(attrName)
	defer axBridge.cfRelease(attr)
	var ref uintptr
	if axBridge.axCopyAttr(elem, attr, &ref) != 0 || ref == 0 {
		return ""
	}
	defer axBridge.cfRelease(ref)
	return readCFStr(ref)
}

// probeSystemFocusedInput checks whether ANY frontmost macOS app (Chrome, WeChat, Spotlight,
// Terminal, VS Code, Finder, Notes, etc.) currently has keyboard focus inside a text input field.
func probeSystemFocusedInput() *TextTarget {
	if !pointerPermissionFast() || !loadSysAX() {
		return nil
	}
	sys := sysAX.createSys()
	if sys == 0 {
		return nil
	}
	defer axBridge.cfRelease(sys)

	attrApp := makeCFStr("AXFocusedApplication")
	attrElem := makeCFStr("AXFocusedUIElement")
	defer axBridge.cfRelease(attrApp)
	defer axBridge.cfRelease(attrElem)

	var appRef uintptr
	appName := ""
	if axBridge.axCopyAttr(sys, attrApp, &appRef) == 0 && appRef != 0 {
		appName = strings.TrimSpace(readAXStringAttr(appRef, "AXTitle"))
		axBridge.cfRelease(appRef)
	}

	var elemRef uintptr
	if axBridge.axCopyAttr(sys, attrElem, &elemRef) != 0 || elemRef == 0 {
		return nil
	}
	defer axBridge.cfRelease(elemRef)

	role := readAXStringAttr(elemRef, "AXRole")
	subrole := readAXStringAttr(elemRef, "AXSubrole")
	isEditable := false
	switch role {
	case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox":
		isEditable = true
	}
	if subrole == "AXSearchField" || subrole == "AXSecureTextField" {
		isEditable = true
	}
	if !isEditable {
		return nil
	}

	placeholder := strings.TrimSpace(readAXStringAttr(elemRef, "AXPlaceholderValue"))
	if placeholder == "" {
		placeholder = strings.TrimSpace(readAXStringAttr(elemRef, "AXDescription"))
	}
	label := "Mac 输入框"
	if appName != "" && placeholder != "" {
		label = fmt.Sprintf("%s · %s", appName, placeholder)
	} else if appName != "" {
		label = fmt.Sprintf("%s 输入框", appName)
	} else if placeholder != "" {
		label = placeholder
	}

	return &TextTarget{
		ID:        fmt.Sprintf("sys:%s:%s", appName, role),
		Label:     label,
		Password:  subrole == "AXSecureTextField",
		Multiline: role == "AXTextArea",
	}
}

// --- Native macOS 3-Finger DockSwipe (Real-Time Finger-Following Spaces & Mission Control!) ---
// Works natively via Quartz DockControl (type 30) + Gesture (type 29) events even when
// Ctrl+Left / Ctrl+Right / Ctrl+Up keyboard shortcuts are disabled in macOS System Settings!

var dockSwipeState struct {
	mu         sync.Mutex
	active     bool
	gen        uint64
	lastOffset float64
	lastDelta  float64
	endTimer   *time.Timer
}

func postDockSwipeRaw(axis int64, phase int64, originOffset float64, exitSpeed float64) {
	if loadPointer() != nil {
		return
	}
	weird := 1.401298464324817e-45 // Horizontal (Space switch)
	if axis == 2 {
		weird = 2.802596928649634e-45 // Vertical (Mission Control / App Expose)
	}

	e30 := quartz.create(0)
	e29 := quartz.create(0)
	if e30 == 0 || e29 == 0 {
		if e30 != 0 {
			quartz.release(e30)
		}
		if e29 != 0 {
			quartz.release(e29)
		}
		return
	}
	defer quartz.release(e30)
	defer quartz.release(e29)

	// Companion NSEventTypeGesture (29)
	quartz.setDouble(e29, 55, 29)
	quartz.setDouble(e29, 41, 33231)

	// DockControl (30) carrying kIOHIDEventTypeDockSwipe (23)
	quartz.setDouble(e30, 55, 30)
	quartz.setDouble(e30, 110, 23)
	quartz.setDouble(e30, 132, float64(phase))
	quartz.setDouble(e30, 134, float64(phase))
	quartz.setDouble(e30, 124, originOffset)
	quartz.setInteger(e30, 135, int64(math.Float32bits(float32(originOffset))))
	quartz.setDouble(e30, 41, 33231)
	quartz.setDouble(e30, 119, weird)
	quartz.setDouble(e30, 139, weird)
	quartz.setDouble(e30, 123, float64(axis))
	quartz.setDouble(e30, 165, float64(axis))
	quartz.setInteger(e30, 136, 1) // natural direction flag
	if phase == 4 || phase == 8 {
		quartz.setDouble(e30, 129, exitSpeed)
		quartz.setDouble(e30, 130, exitSpeed)
	}

	// kCGSessionEventTap = 1
	quartz.post(1, e30)
	quartz.post(1, e29)
}

func triggerDockSwipeAnimated(dir string) {
	var axis int64 = 1
	var sign float64 = 1.0
	switch strings.ToLower(strings.TrimSpace(dir)) {
	case "left":
		axis, sign = 1, -1.0 // glide to Space on the left
	case "right":
		axis, sign = 1, 1.0 // glide to Space on the right
	case "up", "mission-control":
		axis, sign = 2, 1.0 // open Mission Control
	case "down", "expose":
		axis, sign = 2, -1.0 // App Expose / exit Mission Control
	default:
		return
	}

	dockSwipeState.mu.Lock()
	if dockSwipeState.endTimer != nil {
		dockSwipeState.endTimer.Stop()
		dockSwipeState.endTimer = nil
	}
	dockSwipeState.gen++
	dockSwipeState.active = false
	dockSwipeState.mu.Unlock()

	postDockSwipeRaw(axis, 1, 0, 0)
	time.Sleep(11 * time.Millisecond)
	for step := 1; step <= 8; step++ {
		postDockSwipeRaw(axis, 2, sign*float64(step)*0.08, 0)
		time.Sleep(11 * time.Millisecond)
	}
	postDockSwipeRaw(axis, 4, sign*0.64, sign*8.0)
}

func handleDockSwipe(action string, originOffset float64, packed float64) error {
	if err := loadPointer(); err != nil {
		return err
	}
	if !pointerPermissionFast() && !pointerPermission() {
		return errors.New("需要辅助功能权限才能切换桌面空间")
	}
	if action != "" {
		go triggerDockSwipeAnimated(action)
		return nil
	}

	code := int(math.Round(packed))
	axis := int64(code / 10)
	phase := int64(code % 10)
	if (axis != 1 && axis != 2) || (phase != 1 && phase != 2 && phase != 4 && phase != 8) {
		return nil
	}
	if math.IsNaN(originOffset) || math.IsInf(originOffset, 0) {
		originOffset = 0
	}
	originOffset = math.Max(-2.0, math.Min(2.0, originOffset))

	dockSwipeState.mu.Lock()
	defer dockSwipeState.mu.Unlock()

	if dockSwipeState.endTimer != nil {
		dockSwipeState.endTimer.Stop()
		dockSwipeState.endTimer = nil
	}

	switch phase {
	case 1: // Began
		dockSwipeState.gen++
		dockSwipeState.active = true
		dockSwipeState.lastOffset = 0
		dockSwipeState.lastDelta = 0
		postDockSwipeRaw(axis, 1, 0, 0)

	case 2: // Changed (live 120Hz finger tracking!)
		if !dockSwipeState.active {
			dockSwipeState.gen++
			dockSwipeState.active = true
			dockSwipeState.lastOffset = 0
			dockSwipeState.lastDelta = 0
			postDockSwipeRaw(axis, 1, 0, 0)
		}
		dockSwipeState.lastDelta = originOffset - dockSwipeState.lastOffset
		dockSwipeState.lastOffset = originOffset
		postDockSwipeRaw(axis, 2, originOffset, 0)

	case 4, 8: // Ended or Cancelled
		if !dockSwipeState.active {
			return nil
		}
		dockSwipeState.active = false
		exitSpeed := 0.0
		if phase == 4 {
			exitSpeed = dockSwipeState.lastDelta * 110.0
			if math.Abs(originOffset) >= 0.16 && math.Abs(exitSpeed) < 6.0 {
				if originOffset >= 0 {
					exitSpeed = 7.5
				} else {
					exitSpeed = -7.5
				}
			}
		}
		postDockSwipeRaw(axis, phase, originOffset, exitSpeed)

		// Safety double-end (Mac Mouse Fix pattern): ensures WindowServer never stalls mid-Space under load.
		myGen := dockSwipeState.gen
		dockSwipeState.endTimer = time.AfterFunc(150*time.Millisecond, func() {
			dockSwipeState.mu.Lock()
			defer dockSwipeState.mu.Unlock()
			if dockSwipeState.gen == myGen && !dockSwipeState.active {
				postDockSwipeRaw(axis, phase, originOffset, exitSpeed)
			}
		})
	}
	return nil
}

// --- Real-Time Continuous macOS 2-Finger Pinch-to-Zoom (Mac Mouse Fix TouchSimulator Pattern) ---
// Synthesizes authentic NSEventTypeGesture (29) + kIOHIDEventTypeZoom (8) on kCGSessionEventTap (1)
// (matching Mac Mouse Fix's exact TouchSimulator.m implementation — NEVER posting sub=61/62 or
// kCGHIDEventTap=0, and rate-limited to <=60Hz with smooth delta accumulation).

var pinchZoomState struct {
	mu       sync.Mutex
	active   bool
	gen      uint64
	ownerGen uint64
	accum    float64
	lastSent time.Time
	endTimer *time.Timer
}

func postMagnifyRaw(phase int64, mag float64) {
	ev := quartz.create(0)
	if ev == 0 {
		return
	}
	defer quartz.release(ev)
	if quartz.setType != nil {
		quartz.setType(ev, 29) // kCGEventGesture
	} else {
		quartz.setInteger(ev, 55, 29)
	}
	quartz.setInteger(ev, 110, 8)     // kIOHIDEventTypeZoom
	quartz.setInteger(ev, 132, phase) // CGSGesturePhase: 1=Began, 2=Changed, 4=Ended, 8=Cancelled
	quartz.setDouble(ev, 113, mag)    // incremental magnification delta
	quartz.post(1, ev)                // kCGSessionEventTap (safe session tap, same as DockSwipe)
}

func handlePinchZoom(deltaMag float64, phaseVal float64, sessionGen uint64) error {
	if err := loadPointer(); err != nil {
		return err
	}
	if !pointerPermissionFast() && !pointerPermission() {
		return errors.New("需要辅助功能权限才能缩放画面")
	}
	phase := int64(math.Round(phaseVal))
	if phase != 1 && phase != 2 && phase != 4 && phase != 8 {
		return nil
	}
	if math.IsNaN(deltaMag) || math.IsInf(deltaMag, 0) {
		deltaMag = 0
	}
	deltaMag = math.Max(-0.30, math.Min(0.30, deltaMag))

	pinchZoomState.mu.Lock()
	defer pinchZoomState.mu.Unlock()

	stopWatchdog := func() {
		if pinchZoomState.endTimer != nil {
			pinchZoomState.endTimer.Stop()
			pinchZoomState.endTimer = nil
		}
	}

	armWatchdog := func(gen uint64) {
		pinchZoomState.endTimer = time.AfterFunc(480*time.Millisecond, func() {
			pinchZoomState.mu.Lock()
			defer pinchZoomState.mu.Unlock()
			if pinchZoomState.gen == gen && pinchZoomState.active {
				pinchZoomState.active = false
				pinchZoomState.ownerGen = 0
				pinchZoomState.accum = 0
				postMagnifyRaw(4, 0)
			}
		})
	}

	ownerGen := sessionGen
	switch phase {
	case 1: // Began
		if ownerGen != 0 && !isInputSessionActive(ownerGen) {
			return nil
		}
		if pinchZoomState.active {
			if pinchZoomState.ownerGen > ownerGen {
				return nil
			}
			stopWatchdog()
			postMagnifyRaw(4, 0)
		} else {
			stopWatchdog()
		}
		pinchZoomState.gen++
		pinchZoomState.ownerGen = ownerGen
		pinchZoomState.active = true
		pinchZoomState.accum = 0
		pinchZoomState.lastSent = time.Time{}
		postMagnifyRaw(1, 0)
		armWatchdog(pinchZoomState.gen)

	case 2: // Changed (continuous finger-following, capped cleanly at ~60Hz)
		if ownerGen != 0 && !isInputSessionActive(ownerGen) {
			return nil
		}
		if pinchZoomState.active {
			if pinchZoomState.ownerGen != ownerGen {
				if pinchZoomState.ownerGen == 0 || isNewerSessionFromSamePeer(pinchZoomState.ownerGen, ownerGen) {
					pinchZoomState.ownerGen = ownerGen
				} else {
					return nil
				}
			}
			stopWatchdog()
		} else {
			stopWatchdog()
			pinchZoomState.gen++
			pinchZoomState.ownerGen = ownerGen
			pinchZoomState.active = true
			pinchZoomState.accum = 0
			pinchZoomState.lastSent = time.Time{}
			postMagnifyRaw(1, 0)
		}
		pinchZoomState.accum += deltaMag
		now := time.Now()
		if pinchZoomState.lastSent.IsZero() || now.Sub(pinchZoomState.lastSent) >= 14*time.Millisecond {
			if math.Abs(pinchZoomState.accum) > 0.0005 {
				sendDelta := math.Max(-0.35, math.Min(0.35, pinchZoomState.accum))
				pinchZoomState.accum = 0
				pinchZoomState.lastSent = now
				postMagnifyRaw(2, sendDelta)
			}
		}
		armWatchdog(pinchZoomState.gen)

	case 4, 8: // Ended or Cancelled
		canEndUnowned := pinchZoomState.ownerGen == 0 && (ownerGen == 0 || isInputSessionActive(ownerGen))
		if !pinchZoomState.active || (!canEndUnowned && pinchZoomState.ownerGen != ownerGen && !isNewerSessionFromSamePeer(pinchZoomState.ownerGen, ownerGen)) {
			return nil
		}
		stopWatchdog()
		if phase == 4 && math.Abs(pinchZoomState.accum) > 0.0005 {
			postMagnifyRaw(2, math.Max(-0.35, math.Min(0.35, pinchZoomState.accum)))
		}
		pinchZoomState.accum = 0
		pinchZoomState.active = false
		pinchZoomState.ownerGen = 0
		postMagnifyRaw(phase, 0)
	}
	return nil
}

func cancelActivePinchZoomForSession(sessionGen uint64) {
	pinchZoomState.mu.Lock()
	defer pinchZoomState.mu.Unlock()
	if !pinchZoomState.active || !shouldReleaseOnDisconnect(pinchZoomState.ownerGen, sessionGen) {
		return
	}
	if pinchZoomState.endTimer != nil {
		pinchZoomState.endTimer.Stop()
		pinchZoomState.endTimer = nil
	}
	pinchZoomState.active = false
	pinchZoomState.ownerGen = 0
	pinchZoomState.accum = 0
	pinchZoomState.gen++
	if loadPointer() == nil && pointerPermissionFast() {
		postMagnifyRaw(8, 0) // CGSGesturePhase Cancelled
	}
}

// --- Real-Time macOS Lock Screen Detection (CGSessionCopyCurrentDictionary) ---
// Prevents MacUnlocker from EVER typing plaintext passwords onto an already-unlocked desktop!

var sessionLockBridge struct {
	once          sync.Once
	ok            bool
	copyDict      func() uintptr
	cfGetTypeID   func(uintptr) uint64
	cfBoolTypeID  func() uint64
	cfBoolGetVal  func(uintptr) bool
}

func loadSessionLockBridge() bool {
	if !loadAXBridge() {
		return false
	}
	sessionLockBridge.once.Do(func() {
		cf, err := purego.Dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		cg, err := purego.Dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		for _, s := range []struct {
			fn   any
			lib  uintptr
			name string
		}{
			{&sessionLockBridge.copyDict, cg, "CGSessionCopyCurrentDictionary"},
			{&sessionLockBridge.cfGetTypeID, cf, "CFGetTypeID"},
			{&sessionLockBridge.cfBoolTypeID, cf, "CFBooleanGetTypeID"},
			{&sessionLockBridge.cfBoolGetVal, cf, "CFBooleanGetValue"},
		} {
			addr, err := purego.Dlsym(s.lib, s.name)
			if err != nil {
				return
			}
			purego.RegisterFunc(s.fn, addr)
		}
		sessionLockBridge.ok = true
	})
	return sessionLockBridge.ok
}

func isMacScreenLocked() bool {
	if !loadSessionLockBridge() {
		return false
	}
	dict := sessionLockBridge.copyDict()
	if dict == 0 {
		return false
	}
	defer axBridge.cfRelease(dict)

	key := makeCFStr("CGSSessionScreenIsLocked")
	defer axBridge.cfRelease(key)

	val := axBridge.cfDictGetVal(dict, key)
	if val == 0 {
		return false
	}
	if sessionLockBridge.cfGetTypeID(val) == sessionLockBridge.cfBoolTypeID() {
		return sessionLockBridge.cfBoolGetVal(val)
	}
	if n, ok := readCFInt64(val); ok {
		return n != 0
	}
	return false
}

// --- Real-Time macOS Clamshell (Lid Closed + No External Display) Detection ---
// Tells the iOS remote whether Mac is closed-lid without an external display, so the
// zero-traffic Apple Screen Sharing (5900) keepalive is ONLY held when needed to prevent
// macOS Clamshell Sleep from turning off the display & re-locking 15s after unlock.

var clamshellBridge struct {
	once                   sync.Once
	ok                     bool
	ioServiceMatching      func(string) uintptr
	ioServiceGetMatching   func(uint32, uintptr) uint32
	ioRegistryCreateCFProp func(uint32, uintptr, uintptr, uint32) uintptr
	ioObjectRelease        func(uint32) int32
	cgGetOnlineDisplays    func(uint32, *uint32, *uint32) int32
	cgDisplayIsBuiltin     func(uint32) uint32
}

func loadClamshellBridge() bool {
	if !loadSessionLockBridge() {
		return false
	}
	clamshellBridge.once.Do(func() {
		iokit, err := purego.Dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		cg, err := purego.Dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		for _, s := range []struct {
			fn   any
			lib  uintptr
			name string
		}{
			{&clamshellBridge.ioServiceMatching, iokit, "IOServiceMatching"},
			{&clamshellBridge.ioServiceGetMatching, iokit, "IOServiceGetMatchingService"},
			{&clamshellBridge.ioRegistryCreateCFProp, iokit, "IORegistryEntryCreateCFProperty"},
			{&clamshellBridge.ioObjectRelease, iokit, "IOObjectRelease"},
			{&clamshellBridge.cgGetOnlineDisplays, cg, "CGGetOnlineDisplayList"},
			{&clamshellBridge.cgDisplayIsBuiltin, cg, "CGDisplayIsBuiltin"},
		} {
			addr, err := purego.Dlsym(s.lib, s.name)
			if err != nil {
				return
			}
			purego.RegisterFunc(s.fn, addr)
		}
		clamshellBridge.ok = true
	})
	return clamshellBridge.ok
}

// isMacClamshellClosedNoExternal returns true ONLY on a MacBook whose physical lid is
// shut (AppleClamshellState == true) AND no external physical display is online.
// Note: we deliberately check AppleClamshellState + online non-builtin displays rather than
// AppleClamshellCausesSleep, because screensharingd temporarily flips CausesSleep to false
// while connected — checking physical lid + external monitor stays stable throughout!
func isMacClamshellClosedNoExternal() bool {
	if !loadClamshellBridge() {
		return false
	}
	matching := clamshellBridge.ioServiceMatching("IOPMrootDomain")
	if matching == 0 {
		return false
	}
	// IOServiceGetMatchingService consumes one reference to matching.
	rootDomain := clamshellBridge.ioServiceGetMatching(0, matching)
	if rootDomain == 0 {
		return false
	}
	defer clamshellBridge.ioObjectRelease(rootDomain)

	key := makeCFStr("AppleClamshellState")
	defer axBridge.cfRelease(key)

	val := clamshellBridge.ioRegistryCreateCFProp(rootDomain, key, 0, 0)
	if val == 0 {
		// Desktop Macs (Mac mini / Studio / iMac) do not expose AppleClamshellState.
		return false
	}
	defer axBridge.cfRelease(val)

	lidClosed := false
	if sessionLockBridge.cfGetTypeID(val) == sessionLockBridge.cfBoolTypeID() {
		lidClosed = sessionLockBridge.cfBoolGetVal(val)
	} else if n, ok := readCFInt64(val); ok {
		lidClosed = n != 0
	}
	if !lidClosed {
		return false
	}

	// If an external display (TV / monitor) is online, macOS Desktop Mode keeps the Mac awake on its own.
	var displays [16]uint32
	var count uint32
	if clamshellBridge.cgGetOnlineDisplays(uint32(len(displays)), &displays[0], &count) == 0 {
		for i := uint32(0); i < count && i < uint32(len(displays)); i++ {
			if clamshellBridge.cgDisplayIsBuiltin(displays[i]) == 0 {
				return false
			}
		}
	}
	return true
}

var sacLockBridge struct {
	once sync.Once
	fn   func()
}

func lockMacScreenNow() {
	sacLockBridge.once.Do(func() {
		lib, err := purego.Dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", purego.RTLD_LAZY)
		if err != nil {
			return
		}
		if sym, err := purego.Dlsym(lib, "SACLockScreenImmediate"); err == nil {
			purego.RegisterFunc(&sacLockBridge.fn, sym)
		}
	})
	if sacLockBridge.fn != nil {
		sacLockBridge.fn()
	}
}
