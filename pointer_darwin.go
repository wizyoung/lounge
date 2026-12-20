//go:build darwin

package main

import (
	"context"
	"errors"
	"fmt"
	"math"
	"os/exec"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/egoist/mygo"
)

type cursorPoint struct {
	X, Y float64
}

type cgSize struct {
	W, H float64
}

type cgRect struct {
	Origin cursorPoint
	Size   cgSize
}

// PointerTelemetry reports live Wi-Fi arrival cadence vs Quartz emission timing.
type PointerTelemetry struct {
	RxCount      int     `json:"rxCount"`
	AvgRxGapMs   float64 `json:"avgRxGapMs"`
	P95RxGapMs   float64 `json:"p95RxGapMs"`
	MaxRxGapMs   float64 `json:"maxRxGapMs"`
	EmaRxGapMs   float64 `json:"emaRxGapMs"`
	TxCount      int     `json:"txCount"`
	AvgTxGapMs   float64 `json:"avgTxGapMs"`
	MaxTxGapMs   float64 `json:"maxTxGapMs"`
	AvgEmitUs    float64 `json:"avgEmitUs"`
	DrainDiv        float64 `json:"drainDiv"`
	SmoothMode      string  `json:"smoothMode"`
	LockedDisplayID uint32  `json:"lockedDisplayId"`
}

var quartz struct {
	once           sync.Once
	err            error
	source         uintptr
	allowed        func() bool
	sourceCreate   func(int32) uintptr
	setSuppression func(uintptr, float64)
	create         func(uintptr) uintptr
	location       func(uintptr) cursorPoint
	mouse          func(uintptr, uint32, cursorPoint, uint32) uintptr
	keyboard       func(uintptr, uint16, bool) uintptr
	scroll         func(uintptr, uint32, uint32, int32, int32, int32) uintptr
	setLocation    func(uintptr, cursorPoint)
	setType        func(uintptr, uint32)
	setInteger     func(uintptr, uint32, int64)
	setDouble      func(uintptr, uint32, float64)
	getFlags       func(uintptr) uint64
	setFlags       func(uintptr, uint64)
	post           func(uint32, uintptr)
	mainDisplayID     func() uint32
	getOnlineDisplays func(uint32, *uint32, *uint32) int32
	displayBounds     func(uint32) cgRect
	showCursor        func(uint32) int32
	warpCursor        func(cursorPoint) int32
	postPreflight  func() bool
	release        func(uintptr)
	setThreadQoS   func(uint32, int32) int32
	machAbsTime    func() uint64
	machWaitUntil  func(uint64) int32
	machTimebase   func(uintptr) int32
	machNumer      uint64
	machDenom      uint64
}

type machTimebaseInfo struct {
	Numer uint32
	Denom uint32
}

type absSeqEntry struct {
	seq uint32
	at  time.Time
}

const absSeqFreshWindow = 2 * time.Second

func isNewerSeq32(seq, last uint32) bool {
	return int32(seq-last) > 0
}

func resolveMouseClickEventTypes(btn string) (downType, upType, button uint32, ok bool) {
	switch btn {
	case "", "left":
		return 1, 2, 0, true // kCGEventLeftMouseDown / Up
	case "right":
		return 3, 4, 1, true // kCGEventRightMouseDown / Up
	case "middle":
		return 25, 26, 2, true // kCGEventOtherMouseDown / Up (center)
	case "back":
		return 25, 26, 3, true // kCGEventOtherMouseDown / Up (side button 4 / XButton1)
	case "forward":
		return 25, 26, 4, true // kCGEventOtherMouseDown / Up (side button 5 / XButton2)
	default:
		return 0, 0, 0, false
	}
}

var pointerButtonMu sync.RWMutex

// smoothPointer maintains an authoritative virtual cursor with ZERO-LAG direct 1:1 120Hz passthrough
// on clean LAN/USB/AWDL, and automatically engages a gentle 120Hz mach_wait_until de-jitter smoother
// only when genuine WAN/5G Tailscale bursts clump packets (configurable via smoothMode: auto/off/on),
// plus native Magic Trackpad scroll momentum.
var smoothPointer struct {
	mu              sync.Mutex
	smoothMode      string
	lockedDisplayID uint32
	curX            float64
	curY            float64
	pendingDX       float64
	pendingDY       float64
	lastRoundX      float64
	lastRoundY      float64
	dragging        bool
	dragGen         uint64
	absClickGen     uint64
	absClickState   int64
	lastAbsDownTime time.Time
	lastAbsDownPt   cursorPoint
	absSeqBySession map[uint64]absSeqEntry
	lastActive      time.Time
	scrollX     float64
	scrollY     float64
	scrollSteps int
	scrollVelX  float64
	scrollVelY  float64
	lastScroll  time.Time
	// Authentic macOS gesture phase state machine:
	//   scrollState: 0=idle, 1=active (began emitted), 2=momentum active
	scrollState     int
	scrollEndedFlag bool
	bounds          mygo.Rectangle
	running         bool
	initialized     bool

	// Rolling telemetry (last 96 active samples ~0.8s so periodic 524ms AWDL superframe hops stay visible)
	rxCount    int
	lastRxTime time.Time
	rxGapsMs   []float64
	emaRxGapMs float64

	txCount    int
	lastTxTime time.Time
	txGapsMs   []float64
	emitUsSum  float64
	emitCount  int
}

var displayBoundsCache struct {
	mu      sync.Mutex
	rects   []cgRect
	fetched time.Time
}

var permCache struct {
	checkedUnixNano atomic.Int64
	allowed         atomic.Bool
}

var clickTracker struct {
	mu         sync.Mutex
	lastTime   time.Time
	lastPt     cursorPoint
	lastBtn    string
	count      int64
	sessionGen uint64
}

var volumeCache struct {
	mu      sync.Mutex
	volume  int
	muted   bool
	fetched time.Time
}

func loadPointer() error {
	quartz.once.Do(func() {
		cg, err := purego.Dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			quartz.err = err
			return
		}
		cf, err := purego.Dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			quartz.err = err
			return
		}
		ax, err := purego.Dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		if err != nil {
			quartz.err = err
			return
		}
		symbols := []struct {
			fn   any
			lib  uintptr
			name string
		}{
			{&quartz.allowed, ax, "AXIsProcessTrusted"},
			{&quartz.sourceCreate, cg, "CGEventSourceCreate"},
			{&quartz.setSuppression, cg, "CGEventSourceSetLocalEventsSuppressionInterval"},
			{&quartz.create, cg, "CGEventCreate"},
			{&quartz.location, cg, "CGEventGetLocation"},
			{&quartz.mouse, cg, "CGEventCreateMouseEvent"},
			{&quartz.keyboard, cg, "CGEventCreateKeyboardEvent"},
			{&quartz.scroll, cg, "CGEventCreateScrollWheelEvent2"},
			{&quartz.setLocation, cg, "CGEventSetLocation"},
			{&quartz.setType, cg, "CGEventSetType"},
			{&quartz.setInteger, cg, "CGEventSetIntegerValueField"},
			{&quartz.setDouble, cg, "CGEventSetDoubleValueField"},
			{&quartz.getFlags, cg, "CGEventGetFlags"},
			{&quartz.setFlags, cg, "CGEventSetFlags"},
			{&quartz.post, cg, "CGEventPost"},
			{&quartz.mainDisplayID, cg, "CGMainDisplayID"},
			{&quartz.showCursor, cg, "CGDisplayShowCursor"},
			{&quartz.release, cf, "CFRelease"},
		}
		for _, sym := range symbols {
			addr, err := purego.Dlsym(sym.lib, sym.name)
			if err != nil {
				quartz.err = err
				return
			}
			purego.RegisterFunc(sym.fn, addr)
		}
		if addr, err := purego.Dlsym(cg, "CGPreflightPostEventAccess"); err == nil {
			purego.RegisterFunc(&quartz.postPreflight, addr)
		}
		if addr, err := purego.Dlsym(cg, "CGGetOnlineDisplayList"); err == nil {
			purego.RegisterFunc(&quartz.getOnlineDisplays, addr)
		}
		if addr, err := purego.Dlsym(cg, "CGDisplayBounds"); err == nil {
			purego.RegisterFunc(&quartz.displayBounds, addr)
		}
		if addr, err := purego.Dlsym(cg, "CGWarpMouseCursorPosition"); err == nil {
			purego.RegisterFunc(&quartz.warpCursor, addr)
		}
		if libSys, err := purego.Dlopen("/usr/lib/libSystem.B.dylib", purego.RTLD_LAZY); err == nil {
			if addr, err := purego.Dlsym(libSys, "pthread_set_qos_class_self_np"); err == nil {
				purego.RegisterFunc(&quartz.setThreadQoS, addr)
			}
			if addr, err := purego.Dlsym(libSys, "mach_absolute_time"); err == nil {
				purego.RegisterFunc(&quartz.machAbsTime, addr)
			}
			if addr, err := purego.Dlsym(libSys, "mach_wait_until"); err == nil {
				purego.RegisterFunc(&quartz.machWaitUntil, addr)
			}
			if addr, err := purego.Dlsym(libSys, "mach_timebase_info"); err == nil {
				purego.RegisterFunc(&quartz.machTimebase, addr)
				var tb machTimebaseInfo
				if quartz.machTimebase(uintptr(unsafe.Pointer(&tb))) == 0 && tb.Numer > 0 && tb.Denom > 0 {
					quartz.machNumer = uint64(tb.Numer)
					quartz.machDenom = uint64(tb.Denom)
				}
			}
		}
		quartz.source = quartz.sourceCreate(1) // kCGEventSourceStateHIDSystemState
		if quartz.source != 0 {
			quartz.setSuppression(quartz.source, 0.0)
		}
	})
	return quartz.err
}

func pointerPermission() bool {
	if loadPointer() != nil {
		return false
	}
	ok := quartz.allowed() && (quartz.postPreflight == nil || quartz.postPreflight())
	permCache.allowed.Store(ok)
	permCache.checkedUnixNano.Store(time.Now().UnixNano())
	return ok
}

// pointerPermissionFast avoids 2 synchronous Mach IPCs to tccd/WindowServer on every 120Hz UDP packet.
func pointerPermissionFast() bool {
	now := time.Now().UnixNano()
	last := permCache.checkedUnixNano.Load()
	if last > 0 && now-last < int64(2*time.Second) {
		return permCache.allowed.Load()
	}
	return pointerPermission()
}

func currentCursorPoint() cursorPoint {
	if loadPointer() != nil {
		return cursorPoint{}
	}
	ev := quartz.create(0)
	if ev == 0 {
		return cursorPoint{}
	}
	pt := quartz.location(ev)
	quartz.release(ev)
	return pt
}

func setPointerSmoothMode(mode string) string {
	norm := normalizePointerSmoothMode(mode)
	smoothPointer.mu.Lock()
	smoothPointer.smoothMode = norm
	smoothPointer.mu.Unlock()
	return norm
}

func getPointerSmoothModeLocked() string {
	if smoothPointer.smoothMode == "" {
		return "auto"
	}
	return smoothPointer.smoothMode
}

func computeAdaptiveDrainParams(gapsMs []float64, mode string) (div float64, p95 float64) {
	norm := normalizePointerSmoothMode(mode)
	var maxGap float64
	var secondMaxGap float64
	var clumpCount int
	var stall45Count int
	var sum float64
	if len(gapsMs) > 0 {
		sorted := append([]float64(nil), gapsMs...)
		sort.Float64s(sorted)
		p95Idx := min(len(sorted)-1, int(float64(len(sorted))*0.95))
		// Guard against a single isolated user finger-lift pause (at sorted[len-1]) on small windows.
		if len(sorted) >= 8 && p95Idx >= len(sorted)-1 {
			p95Idx = len(sorted) - 2
		}
		p95 = sorted[p95Idx]
		maxGap = sorted[len(sorted)-1]
		if len(sorted) >= 2 {
			secondMaxGap = sorted[len(sorted)-2]
		}
		for _, v := range sorted {
			sum += v
			if v < 2.5 {
				clumpCount++
			}
			if v >= 45.0 {
				stall45Count++
			}
		}
	}
	switch norm {
	case "off":
		return 1.0, p95
	case "on":
		if len(gapsMs) < 8 {
			return 1.6, p95
		}
		effGap := p95
		if clumpCount >= 6 && clumpCount*5 >= len(gapsMs) && maxGap*0.75 > effGap {
			effGap = maxGap * 0.75
		}
		if stall45Count >= 2 && secondMaxGap*0.75 > effGap {
			effGap = secondMaxGap * 0.75
		}
		d := 1.0 + math.Max(0, effGap-14.0)*0.08
		if d < 1.6 {
			d = 1.6
		}
		if d > 2.6 {
			d = 2.6
		}
		return d, effGap
	default: // "auto"
		if len(gapsMs) < 8 {
			return 1.0, p95 // Zero-lag direct 1:1 passthrough until enough samples show genuine clumping
		}
		avg := sum / float64(len(gapsMs))
		// Burst-clumping detector: on cross-Wi-Fi AWDL (524ms superframe) / WAN stalls, a 40-150ms
		// blackout dumps 15-25 queued packets back-to-back (<2.5ms apart), pulling raw p95 and avg low.
		clumpedBurst := clumpCount >= 6 && clumpCount*5 >= len(gapsMs) && maxGap >= 25.0
		// Repeated >=45ms stalls within the 96-sample (~0.8s) window indicate periodic channel-hopping
		// or WAN stalls (a single isolated user finger pause has stall45Count == 1 and clumpCount == 0).
		periodicStalls := stall45Count >= 2
		effGap := p95
		if clumpedBurst && maxGap*0.75 > effGap {
			effGap = maxGap * 0.75
		}
		if periodicStalls && secondMaxGap*0.75 > effGap {
			effGap = secondMaxGap * 0.75
		}
		// Healthy Wi-Fi / USB / same-channel AWDL (~8-11ms steady cadence, occasional 16-24ms hiccup
		// with no >28ms stalls or burst clumping): stay on 0ms raw 1:1 passthrough.
		mildSingleHiccup := avg <= 12.0 && effGap <= 25.0 && maxGap <= 28.0
		if !clumpedBurst && !periodicStalls && (effGap <= 22.0 || mildSingleHiccup) {
			return 1.0, effGap
		}
		// Genuine WAN / 5G Tailscale / Ponte / cross-Wi-Fi AWDL packet clumping: continuous smooth ramp
		d := 1.0 + math.Max(0, effGap-20.0)*0.08
		if d < 1.15 {
			d = 1.15
		}
		if d > 2.6 {
			d = 2.6
		}
		return d, effGap
	}
}

func computeAdaptiveDrainDiv(gapsMs []float64) float64 {
	div, _ := computeAdaptiveDrainParams(gapsMs, "auto")
	return div
}

func computeAdaptiveDrainDivForMode(gapsMs []float64, mode string) float64 {
	div, _ := computeAdaptiveDrainParams(gapsMs, mode)
	return div
}

func currentDrainDivLocked() float64 {
	div, _ := computeAdaptiveDrainParams(smoothPointer.rxGapsMs, getPointerSmoothModeLocked())
	return div
}

func flushPendingMoveLocked(bounds mygo.Rectangle) (cursorPoint, uint32, int64, int64, bool) {
	if math.Abs(smoothPointer.pendingDX) <= 0.01 && math.Abs(smoothPointer.pendingDY) <= 0.01 {
		return cursorPoint{}, 0, 0, 0, false
	}
	nextPt := clampForPointerLocked(cursorPoint{
		X: smoothPointer.curX + smoothPointer.pendingDX,
		Y: smoothPointer.curY + smoothPointer.pendingDY,
	}, bounds)
	smoothPointer.curX = nextPt.X
	smoothPointer.curY = nextPt.Y
	smoothPointer.pendingDX = 0
	smoothPointer.pendingDY = 0
	newRoundX := math.Round(nextPt.X)
	newRoundY := math.Round(nextPt.Y)
	moveDX := int64(newRoundX - smoothPointer.lastRoundX)
	moveDY := int64(newRoundY - smoothPointer.lastRoundY)
	smoothPointer.lastRoundX = newRoundX
	smoothPointer.lastRoundY = newRoundY
	evType := uint32(5)
	if smoothPointer.dragging {
		evType = 6
	}
	return nextPt, evType, moveDX, moveDY, true
}

func getPointerTelemetry() PointerTelemetry {
	smoothPointer.mu.Lock()
	defer smoothPointer.mu.Unlock()

	t := PointerTelemetry{
		RxCount:    smoothPointer.rxCount,
		EmaRxGapMs: round1(smoothPointer.emaRxGapMs),
		TxCount:    smoothPointer.txCount,
		DrainDiv:        round1(currentDrainDivLocked()),
		SmoothMode:      getPointerSmoothModeLocked(),
		LockedDisplayID: smoothPointer.lockedDisplayID,
	}
	if len(smoothPointer.rxGapsMs) > 0 {
		sorted := append([]float64(nil), smoothPointer.rxGapsMs...)
		sort.Float64s(sorted)
		var sum float64
		for _, v := range sorted {
			sum += v
		}
		t.AvgRxGapMs = round1(sum / float64(len(sorted)))
		t.MaxRxGapMs = round1(sorted[len(sorted)-1])
		p95Idx := min(len(sorted)-1, int(float64(len(sorted))*0.95))
		t.P95RxGapMs = round1(sorted[p95Idx])
	}
	if len(smoothPointer.txGapsMs) > 0 {
		var sum, mx float64
		for _, v := range smoothPointer.txGapsMs {
			sum += v
			if v > mx {
				mx = v
			}
		}
		t.AvgTxGapMs = round1(sum / float64(len(smoothPointer.txGapsMs)))
		t.MaxTxGapMs = round1(mx)
	}
	if smoothPointer.emitCount > 0 {
		t.AvgEmitUs = round1(smoothPointer.emitUsSum / float64(smoothPointer.emitCount))
	}
	return t
}

func round1(v float64) float64 {
	return math.Round(v*10) / 10
}

func clampToBounds(pt cursorPoint, bounds mygo.Rectangle) cursorPoint {
	minX := float64(bounds.X)
	maxX := float64(bounds.X + bounds.Width - 1)
	minY := float64(bounds.Y)
	maxY := float64(bounds.Y + bounds.Height - 1)
	pt.X = math.Max(minX, math.Min(maxX, pt.X))
	pt.Y = math.Max(minY, math.Min(maxY, pt.Y))
	return pt
}

// onlineDisplayBounds returns live Quartz rectangles for all currently online displays (cached 1s).
// Eliminates stale-bounds cursor snapping after plugging/unplugging a TV or opening/closing the lid,
// and handles mismatched multi-monitor heights without dead-zone bounding-box drift.
func onlineDisplayBounds() []cgRect {
	displayBoundsCache.mu.Lock()
	if len(displayBoundsCache.rects) > 0 && time.Since(displayBoundsCache.fetched) < time.Second {
		rects := displayBoundsCache.rects
		displayBoundsCache.mu.Unlock()
		return rects
	}
	displayBoundsCache.mu.Unlock()

	if quartz.getOnlineDisplays == nil || quartz.displayBounds == nil {
		return nil
	}
	var ids [16]uint32
	var count uint32
	if quartz.getOnlineDisplays(uint32(len(ids)), &ids[0], &count) != 0 || count == 0 {
		return nil
	}
	if count > uint32(len(ids)) {
		count = uint32(len(ids))
	}
	rects := make([]cgRect, 0, count)
	for i := uint32(0); i < count; i++ {
		r := quartz.displayBounds(ids[i])
		if r.Size.W > 1 && r.Size.H > 1 {
			rects = append(rects, r)
		}
	}
	if len(rects) > 0 {
		displayBoundsCache.mu.Lock()
		displayBoundsCache.rects = rects
		displayBoundsCache.fetched = time.Now()
		displayBoundsCache.mu.Unlock()
	}
	return rects
}

func clampToDisplayRects(pt cursorPoint, rects []cgRect, fallback mygo.Rectangle) cursorPoint {
	if len(rects) == 0 {
		return clampToBounds(pt, fallback)
	}
	best := pt
	bestDistSq := math.Inf(1)
	for _, r := range rects {
		minX := r.Origin.X
		maxX := r.Origin.X + r.Size.W - 1
		minY := r.Origin.Y
		maxY := r.Origin.Y + r.Size.H - 1
		if pt.X >= minX && pt.X <= maxX && pt.Y >= minY && pt.Y <= maxY {
			return pt
		}
		cx := math.Max(minX, math.Min(maxX, pt.X))
		cy := math.Max(minY, math.Min(maxY, pt.Y))
		dx := pt.X - cx
		dy := pt.Y - cy
		d2 := dx*dx + dy*dy
		if d2 < bestDistSq {
			bestDistSq = d2
			best = cursorPoint{X: cx, Y: cy}
		}
	}
	return best
}

func clampToOnlineDisplays(pt cursorPoint, fallback mygo.Rectangle) cursorPoint {
	return clampToDisplayRects(pt, onlineDisplayBounds(), fallback)
}

func invalidateDisplayBoundsCache() {
	displayBoundsCache.mu.Lock()
	displayBoundsCache.fetched = time.Time{}
	displayBoundsCache.mu.Unlock()
}

func pointInsideRect(pt cursorPoint, r cgRect) bool {
	return r.Size.W > 1 && r.Size.H > 1 &&
		pt.X >= r.Origin.X && pt.X < r.Origin.X+r.Size.W &&
		pt.Y >= r.Origin.Y && pt.Y < r.Origin.Y+r.Size.H
}

func clampPointToRect(pt cursorPoint, r cgRect) cursorPoint {
	minX := r.Origin.X
	maxX := r.Origin.X + r.Size.W - 1
	minY := r.Origin.Y
	maxY := r.Origin.Y + r.Size.H - 1
	return cursorPoint{
		X: math.Max(minX, math.Min(maxX, pt.X)),
		Y: math.Max(minY, math.Min(maxY, pt.Y)),
	}
}

func lockedDisplayRectLocked() (cgRect, bool) {
	id := smoothPointer.lockedDisplayID
	if id == 0 || quartz.displayBounds == nil {
		return cgRect{}, false
	}
	r := quartz.displayBounds(id)
	if r.Size.W > 1 && r.Size.H > 1 {
		return r, true
	}
	// Locked display went offline (e.g. unplugged HDMI or closed virtual display): auto-unlock cleanly.
	smoothPointer.lockedDisplayID = 0
	return cgRect{}, false
}

// clampForPointerLocked confines cursor movement strictly inside the currently viewed Screen Share
// display whenever lockedDisplayID != 0, preventing trackpad swipes from accidentally leaking onto
// another monitor (e.g. crossing y=0 into an overhead HDMI TV).
func clampForPointerLocked(pt cursorPoint, fallback mygo.Rectangle) cursorPoint {
	if r, ok := lockedDisplayRectLocked(); ok {
		return clampPointToRect(pt, r)
	}
	return clampToOnlineDisplays(pt, fallback)
}

func clampPointerAbsWithRects(rawPt cursorPoint, lockedRect cgRect, hasLocked bool, onlineRects []cgRect, fallback mygo.Rectangle) cursorPoint {
	// Fast path: point already lies strictly inside the currently locked display; clamp via
	// clampPointToRect so fractional coordinates near origin+size (e.g. 1511.8) never round
	// up to 1512 into an adjacent display.
	if hasLocked && pointInsideRect(rawPt, lockedRect) {
		return clampPointToRect(rawPt, lockedRect)
	}
	// Honor absolute targets across all online displays (and clamp any boundary point like
	// virtual maxX=2232 to the nearest online display rather than snapping back to a stale lock).
	if len(onlineRects) > 0 {
		return clampToDisplayRects(rawPt, onlineRects, fallback)
	}
	if hasLocked {
		return clampPointToRect(rawPt, lockedRect)
	}
	return clampToBounds(rawPt, fallback)
}

func clampForPointerAbsLocked(rawPt cursorPoint, fallback mygo.Rectangle) cursorPoint {
	lockedRect, hasLocked := lockedDisplayRectLocked()
	if hasLocked && pointInsideRect(rawPt, lockedRect) {
		return clampPointToRect(rawPt, lockedRect)
	}
	rects := onlineDisplayBounds()
	for _, r := range rects {
		if pointInsideRect(rawPt, r) {
			return clampPointToRect(rawPt, r)
		}
	}
	// Refresh display bounds cache once in case a virtual display was just created or resized.
	invalidateDisplayBoundsCache()
	rects = onlineDisplayBounds()
	return clampPointerAbsWithRects(rawPt, lockedRect, hasLocked, rects, fallback)
}

// snapCursorIntoLockedDisplayLocked guarantees that if the OS cursor is still sitting on another
// monitor when an action targets the locked Screen Share display, it immediately relocates inside
// the locked display before moving, clicking, or scrolling.
func snapCursorIntoLockedDisplayLocked() (cursorPoint, bool) {
	r, ok := lockedDisplayRectLocked()
	if !ok {
		return cursorPoint{X: smoothPointer.curX, Y: smoothPointer.curY}, false
	}
	cur := cursorPoint{X: smoothPointer.curX, Y: smoothPointer.curY}
	if pointInsideRect(cur, r) {
		return cur, false
	}
	center := cursorPoint{
		X: math.Round(r.Origin.X + r.Size.W/2),
		Y: math.Round(r.Origin.Y + r.Size.H/2),
	}
	smoothPointer.curX = center.X
	smoothPointer.curY = center.Y
	smoothPointer.lastRoundX = center.X
	smoothPointer.lastRoundY = center.Y
	smoothPointer.pendingDX = 0
	smoothPointer.pendingDY = 0
	smoothPointer.initialized = true
	return center, true
}

func acceptPointerAbsSeqLocked(ownerGen uint64, seq uint32, isMoveOnly bool, now time.Time) bool {
	if seq == 0 {
		// Legacy unsequenced client (17-byte UDP or older WS JSON without seq): always accept.
		return true
	}
	if smoothPointer.absSeqBySession == nil {
		smoothPointer.absSeqBySession = make(map[uint64]absSeqEntry)
	}
	prev, exists := smoothPointer.absSeqBySession[ownerGen]
	stale := !exists || now.Sub(prev.at) > absSeqFreshWindow
	if isMoveOnly {
		if !stale && !isNewerSeq32(seq, prev.seq) {
			return false
		}
		smoothPointer.absSeqBySession[ownerGen] = absSeqEntry{seq: seq, at: now}
	} else {
		// Never drop clicks or drag transitions; still advance the watermark so older delayed
		// UDP hover packets cannot yank the cursor backward after a click/drag-start!
		if stale || isNewerSeq32(seq, prev.seq) {
			smoothPointer.absSeqBySession[ownerGen] = absSeqEntry{seq: seq, at: now}
		}
	}
	if len(smoothPointer.absSeqBySession) > 32 {
		for k, v := range smoothPointer.absSeqBySession {
			if k != ownerGen && now.Sub(v.at) > 5*time.Second {
				delete(smoothPointer.absSeqBySession, k)
			}
		}
	}
	return true
}

func clearLockedPointerDisplay() {
	smoothPointer.mu.Lock()
	smoothPointer.lockedDisplayID = 0
	smoothPointer.mu.Unlock()
}

// releaseHeldPointerStateForSession cleanly releases any stuck left-mouse drag, click streak,
// or active pinch gesture owned by sessionGen when a client disconnects mid-gesture.
// Passing sessionGen == 0 unconditionally releases all held pointer/pinch state.
func releaseHeldPointerStateForSession(sessionGen uint64) {
	cancelActivePinchZoomForSession(sessionGen)

	pointerButtonMu.Lock()
	defer pointerButtonMu.Unlock()

	smoothPointer.mu.Lock()
	var wasDragging bool
	var pt cursorPoint
	var initialized bool
	if shouldReleaseOnDisconnect(smoothPointer.dragGen, sessionGen) {
		wasDragging = smoothPointer.dragging
		smoothPointer.dragging = false
		smoothPointer.dragGen = 0
		pt = cursorPoint{X: smoothPointer.curX, Y: smoothPointer.curY}
		initialized = smoothPointer.initialized
	}
	if shouldReleaseOnDisconnect(smoothPointer.absClickGen, sessionGen) {
		smoothPointer.absClickGen = 0
		smoothPointer.absClickState = 0
		smoothPointer.lastAbsDownTime = time.Time{}
		smoothPointer.lastAbsDownPt = cursorPoint{}
	}
	if sessionGen == 0 {
		smoothPointer.absSeqBySession = nil
	} else if smoothPointer.absSeqBySession != nil {
		delete(smoothPointer.absSeqBySession, sessionGen)
	}
	smoothPointer.mu.Unlock()

	clickTracker.mu.Lock()
	if shouldReleaseOnDisconnect(clickTracker.sessionGen, sessionGen) {
		clickTracker.lastTime = time.Time{}
		clickTracker.lastPt = cursorPoint{}
		clickTracker.lastBtn = ""
		clickTracker.count = 0
		clickTracker.sessionGen = 0
	}
	clickTracker.mu.Unlock()

	if !wasDragging {
		return
	}
	if loadPointer() != nil || !pointerPermissionFast() {
		return
	}
	if !initialized {
		pt = currentCursorPoint()
	}
	_ = emitMouseEvent(cursorPoint{X: math.Round(pt.X), Y: math.Round(pt.Y)}, 2, 0, 1, 0, 0) // kCGEventLeftMouseUp
}

func warpCursorHard(pt cursorPoint, displayID uint32) {
	if quartz.warpCursor != nil {
		_ = quartz.warpCursor(pt)
	}
	if displayID != 0 && quartz.showCursor != nil {
		quartz.showCursor(displayID)
	}
}

func pointsOnDifferentDisplays(a, b cursorPoint) bool {
	rects := onlineDisplayBounds()
	if len(rects) < 2 {
		return false
	}
	idxA, idxB := -1, -1
	for i, r := range rects {
		if idxA == -1 && pointInsideRect(a, r) {
			idxA = i
		}
		if idxB == -1 && pointInsideRect(b, r) {
			idxB = i
		}
	}
	return idxA != -1 && idxB != -1 && idxA != idxB
}

func emitMouseEvent(pt cursorPoint, eventType uint32, button uint32, clickState int64, dx, dy int64) error {
	t0 := time.Now()
	mouseEv := quartz.mouse(quartz.source, eventType, pt, button)
	if mouseEv == 0 {
		return errors.New("无法创建鼠标事件")
	}
	// Explicitly clear modifier flags so left-clicks can NEVER turn into Control+Click (right-click).
	quartz.setFlags(mouseEv, 0)
	if eventType == 25 || eventType == 26 || eventType == 27 {
		// Explicitly populate kCGMouseEventButtonNumber (field 3) so macOS apps/browsers
		// accurately distinguish middle (2), back/XButton1 (3), and forward/XButton2 (4).
		quartz.setInteger(mouseEv, 3, int64(button))
	}
	if clickState > 0 {
		quartz.setInteger(mouseEv, 1, clickState) // kCGMouseEventClickState
	}
	if dx != 0 {
		quartz.setInteger(mouseEv, 4, dx) // kCGMouseEventDeltaX
	}
	if dy != 0 {
		quartz.setInteger(mouseEv, 5, dy) // kCGMouseEventDeltaY
	}
	quartz.post(0, mouseEv) // kCGHIDEventTap
	quartz.release(mouseEv)

	if eventType == 5 || eventType == 6 {
		emitUs := float64(time.Since(t0).Microseconds())
		now := time.Now()
		smoothPointer.mu.Lock()
		smoothPointer.txCount++
		smoothPointer.emitUsSum += emitUs
		smoothPointer.emitCount++
		if !smoothPointer.lastTxTime.IsZero() {
			gap := float64(now.Sub(smoothPointer.lastTxTime).Microseconds()) / 1000.0
			if gap < 250 {
				if len(smoothPointer.txGapsMs) >= 120 {
					smoothPointer.txGapsMs = smoothPointer.txGapsMs[1:]
				}
				smoothPointer.txGapsMs = append(smoothPointer.txGapsMs, gap)
			}
		}
		smoothPointer.lastTxTime = now
		smoothPointer.mu.Unlock()
	}
	return nil
}

func emitTrackpadScroll(pt cursorPoint, dx, dy float64, scrollPhase, momentumPhase int64) {
	intY := int32(math.Round(dy))
	intX := int32(math.Round(dx))
	scrollEv := quartz.scroll(quartz.source, 0, 2, intY, intX, 0)
	if scrollEv == 0 {
		return
	}
	// Clear modifier flags so scroll never becomes Ctrl+Scroll (macOS zoom) or Cmd+Scroll.
	quartz.setFlags(scrollEv, 0)
	// Authentic Apple Magic Trackpad continuous + sub-pixel 16.16 fixed-point + gesture phase fields:
	//   88  = kCGScrollWheelEventIsContinuous
	//   93  = kCGScrollWheelEventFixedPtDeltaAxis1 (Y, 16.16 fixed-point)
	//   94  = kCGScrollWheelEventFixedPtDeltaAxis2 (X, 16.16 fixed-point)
	//   96  = kCGScrollWheelEventPointDeltaAxis1 (Y)
	//   97  = kCGScrollWheelEventPointDeltaAxis2 (X)
	//   99  = kCGScrollWheelEventScrollPhase (1=Began, 2=Changed, 4=Ended)
	//   123 = kCGScrollWheelEventMomentumPhase (1=Begin, 2=Continue, 3=End)
	quartz.setInteger(scrollEv, 88, 1)
	quartz.setInteger(scrollEv, 93, int64(math.Round(dy*65536.0)))
	quartz.setInteger(scrollEv, 94, int64(math.Round(dx*65536.0)))
	quartz.setInteger(scrollEv, 96, int64(intY))
	quartz.setInteger(scrollEv, 97, int64(intX))
	if scrollPhase != 0 {
		quartz.setInteger(scrollEv, 99, scrollPhase)
	}
	if momentumPhase != 0 {
		quartz.setInteger(scrollEv, 123, momentumPhase)
	}
	quartz.setLocation(scrollEv, pt)
	quartz.post(0, scrollEv)
	quartz.release(scrollEv)
}

// runSmoothLoop runs at exact 120.000 Hz via mach_wait_until whenever adaptive WAN pointer
// de-jittering or two-finger scroll momentum coasting is active, exiting cleanly when idle.
func runSmoothLoop() {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if quartz.setThreadQoS != nil {
		quartz.setThreadQoS(0x21, 0) // QOS_CLASS_USER_INTERACTIVE
	}

	const tickNs uint64 = 8_333_333 // Exact 120.000 Hz (2x 60Hz) for buttery Magic Trackpad motion & scroll
	useMach := quartz.machAbsTime != nil && quartz.machWaitUntil != nil && quartz.machNumer > 0 && quartz.machDenom > 0
	var stepTicks uint64
	var nextDeadline uint64
	if useMach {
		stepTicks = (tickNs * quartz.machDenom) / quartz.machNumer
		nextDeadline = quartz.machAbsTime() + stepTicks
	}

	idleTicks := 0
	for {
		if useMach {
			quartz.machWaitUntil(nextDeadline)
			nowMach := quartz.machAbsTime()
			nextDeadline += stepTicks
			if nextDeadline < nowMach {
				nextDeadline = nowMach + stepTicks
			}
		} else {
			time.Sleep(time.Duration(tickNs))
		}
		now := time.Now()

		pointerButtonMu.RLock()
		smoothPointer.mu.Lock()
		hasPendingMove := math.Abs(smoothPointer.pendingDX) > 0.01 || math.Abs(smoothPointer.pendingDY) > 0.01
		hasPendingScroll := math.Abs(smoothPointer.scrollX) > 0.03 || math.Abs(smoothPointer.scrollY) > 0.03
		hasScrollState := smoothPointer.scrollState != 0 || smoothPointer.scrollEndedFlag

		if !hasPendingMove && !hasPendingScroll && !hasScrollState {
			idleTicks++
			if idleTicks >= 120 {
				smoothPointer.running = false
				smoothPointer.mu.Unlock()
				pointerButtonMu.RUnlock()
				return
			}
			smoothPointer.mu.Unlock()
			pointerButtonMu.RUnlock()
			continue
		}
		idleTicks = 0

		// Adaptive 120Hz Pointer De-Jitter (active when smoothMode="on" or WAN bursts clump packets in "auto")
		var emitMove bool
		var movePt cursorPoint
		var moveEvType uint32
		var moveDX, moveDY int64
		if hasPendingMove {
			div, p95 := computeAdaptiveDrainParams(smoothPointer.rxGapsMs, getPointerSmoothModeLocked())
			if div < 1.0 {
				div = 1.0
			}
			// Crisp braking: once arrival pauses beyond the active burst cadence (22..45ms),
			// snap any remaining sub-tick delta immediately so stopping never feels mushy!
			brakeCutoffMs := math.Max(22.0, math.Min(45.0, p95*1.15))
			idleSinceRx := !smoothPointer.lastRxTime.IsZero() &&
				now.Sub(smoothPointer.lastRxTime) >= time.Duration(brakeCutoffMs*float64(time.Millisecond))
			var stepX, stepY float64
			if math.Hypot(smoothPointer.pendingDX, smoothPointer.pendingDY) <= 0.75 || div <= 1.01 || idleSinceRx {
				stepX = smoothPointer.pendingDX
				stepY = smoothPointer.pendingDY
				smoothPointer.pendingDX = 0
				smoothPointer.pendingDY = 0
			} else {
				stepX = smoothPointer.pendingDX / div
				stepY = smoothPointer.pendingDY / div
				smoothPointer.pendingDX -= stepX
				smoothPointer.pendingDY -= stepY
			}
			nextPt := clampForPointerLocked(cursorPoint{
				X: smoothPointer.curX + stepX,
				Y: smoothPointer.curY + stepY,
			}, smoothPointer.bounds)
			smoothPointer.curX = nextPt.X
			smoothPointer.curY = nextPt.Y
			newRoundX := math.Round(nextPt.X)
			newRoundY := math.Round(nextPt.Y)
			moveDX = int64(newRoundX - smoothPointer.lastRoundX)
			moveDY = int64(newRoundY - smoothPointer.lastRoundY)
			smoothPointer.lastRoundX = newRoundX
			smoothPointer.lastRoundY = newRoundY
			movePt = nextPt
			moveEvType = 5 // kCGEventMouseMoved
			if smoothPointer.dragging {
				moveEvType = 6 // kCGEventLeftMouseDragged
			}
			smoothPointer.lastActive = now
			emitMove = true
		}

		// Authentic Apple Magic Trackpad Scroll (120Hz, real Gesture & Momentum Phases)
		type scrollEmit struct {
			pt            cursorPoint
			dx, dy        float64
			scrollPhase   int64
			momentumPhase int64
		}
		var scrolls []scrollEmit
		pt := cursorPoint{X: smoothPointer.curX, Y: smoothPointer.curY}

		if hasPendingScroll {
			steps := smoothPointer.scrollSteps
			if steps < 1 {
				steps = 1
			}
			sx := smoothPointer.scrollX / float64(steps)
			sy := smoothPointer.scrollY / float64(steps)
			smoothPointer.scrollX -= sx
			smoothPointer.scrollY -= sy
			if smoothPointer.scrollSteps > 1 {
				smoothPointer.scrollSteps--
			} else {
				smoothPointer.scrollX = 0
				smoothPointer.scrollY = 0
			}

			if smoothPointer.scrollState == 2 {
				scrolls = append(scrolls, scrollEmit{pt: pt, momentumPhase: 3})
				smoothPointer.scrollState = 0
			}

			phase := int64(2) // kCGScrollPhaseChanged
			if smoothPointer.scrollState == 0 {
				phase = 1 // kCGScrollPhaseBegan
				smoothPointer.scrollState = 1
			}
			smoothPointer.scrollVelX = smoothPointer.scrollVelX*0.55 + sx*0.45
			smoothPointer.scrollVelY = smoothPointer.scrollVelY*0.55 + sy*0.45
			scrolls = append(scrolls, scrollEmit{pt: pt, dx: sx, dy: sy, scrollPhase: phase})
		} else if smoothPointer.scrollState == 1 {
			if smoothPointer.scrollEndedFlag || now.Sub(smoothPointer.lastScroll) > 36*time.Millisecond {
				smoothPointer.scrollEndedFlag = false
				scrolls = append(scrolls, scrollEmit{pt: pt, scrollPhase: 4}) // kCGScrollPhaseEnded
				if math.Abs(smoothPointer.scrollVelX) > 0.6 || math.Abs(smoothPointer.scrollVelY) > 0.6 {
					smoothPointer.scrollState = 2
					scrolls = append(scrolls, scrollEmit{
						pt:            pt,
						dx:            smoothPointer.scrollVelX,
						dy:            smoothPointer.scrollVelY,
						momentumPhase: 1, // kCGMomentumScrollPhaseBegin
					})
				} else {
					smoothPointer.scrollVelX = 0
					smoothPointer.scrollVelY = 0
					smoothPointer.scrollState = 0
				}
			}
		} else if smoothPointer.scrollState == 2 {
			smoothPointer.scrollVelX *= 0.948
			smoothPointer.scrollVelY *= 0.948
			if math.Abs(smoothPointer.scrollVelX) < 0.25 && math.Abs(smoothPointer.scrollVelY) < 0.25 {
				smoothPointer.scrollVelX = 0
				smoothPointer.scrollVelY = 0
				smoothPointer.scrollState = 0
				scrolls = append(scrolls, scrollEmit{pt: pt, momentumPhase: 3}) // kCGMomentumScrollPhaseEnd
			} else {
				scrolls = append(scrolls, scrollEmit{
					pt:            pt,
					dx:            smoothPointer.scrollVelX,
					dy:            smoothPointer.scrollVelY,
					momentumPhase: 2, // kCGMomentumScrollPhaseContinue
				})
			}
		} else {
			smoothPointer.scrollEndedFlag = false
		}
		smoothPointer.mu.Unlock()

		if emitMove {
			_ = emitMouseEvent(movePt, moveEvType, 0, 0, moveDX, moveDY)
		}
		pointerButtonMu.RUnlock()
		for _, sc := range scrolls {
			emitTrackpadScroll(sc.pt, sc.dx, sc.dy, sc.scrollPhase, sc.momentumPhase)
		}
	}
}

func syncCursorFromOSLocked() {
	if !smoothPointer.initialized || time.Since(smoothPointer.lastActive) > 250*time.Millisecond {
		pt := currentCursorPoint()
		smoothPointer.curX = pt.X
		smoothPointer.curY = pt.Y
		smoothPointer.lastRoundX = math.Round(pt.X)
		smoothPointer.lastRoundY = math.Round(pt.Y)
		smoothPointer.initialized = true
	}
}

type onlineDisplayEntry struct {
	ID   uint32
	Rect cgRect
}

func onlineDisplayEntries() []onlineDisplayEntry {
	if quartz.getOnlineDisplays == nil || quartz.displayBounds == nil {
		return nil
	}
	var ids [16]uint32
	var count uint32
	if quartz.getOnlineDisplays(uint32(len(ids)), &ids[0], &count) != 0 || count == 0 {
		return nil
	}
	if count > uint32(len(ids)) {
		count = uint32(len(ids))
	}
	out := make([]onlineDisplayEntry, 0, count)
	for i := uint32(0); i < count; i++ {
		r := quartz.displayBounds(ids[i])
		if r.Size.W > 1 && r.Size.H > 1 {
			out = append(out, onlineDisplayEntry{ID: ids[i], Rect: r})
		}
	}
	return out
}

// warpCursorToNextDisplay moves the macOS cursor immediately to the exact center of the next
// online display (toggling Built-in Mac <-> External TV in dual-monitor setups, or centering on single display).
func warpCursorToNextDisplay(displays []DisplayInfo) (string, mygo.Rectangle, error) {
	if err := loadPointer(); err != nil {
		return "", mygo.Rectangle{}, err
	}
	if !pointerPermissionFast() {
		return "", mygo.Rectangle{}, errors.New("请在 Mac 系统设置 → 隐私与安全性 → 辅助功能中允许 Lounge")
	}
	entries := onlineDisplayEntries()
	if len(entries) == 0 {
		return "", mygo.Rectangle{}, errors.New("未检测到在线显示器")
	}

	cur := currentCursorPoint()
	curIdx := 0
	found := false
	bestDistSq := math.Inf(1)
	for i, e := range entries {
		r := e.Rect
		if cur.X >= r.Origin.X && cur.X < r.Origin.X+r.Size.W && cur.Y >= r.Origin.Y && cur.Y < r.Origin.Y+r.Size.H {
			curIdx = i
			found = true
			break
		}
		cx := r.Origin.X + r.Size.W/2
		cy := r.Origin.Y + r.Size.H/2
		d2 := (cur.X-cx)*(cur.X-cx) + (cur.Y-cy)*(cur.Y-cy)
		if !found && d2 < bestDistSq {
			bestDistSq = d2
			curIdx = i
		}
	}

	nextIdx := 0
	if len(entries) > 1 {
		nextIdx = (curIdx + 1) % len(entries)
	}
	target := entries[nextIdx]
	center := cursorPoint{
		X: target.Rect.Origin.X + target.Rect.Size.W/2,
		Y: target.Rect.Origin.Y + target.Rect.Size.H/2,
	}

	smoothPointer.mu.Lock()
	smoothPointer.lockedDisplayID = 0
	smoothPointer.curX = center.X
	smoothPointer.curY = center.Y
	smoothPointer.lastRoundX = math.Round(center.X)
	smoothPointer.lastRoundY = math.Round(center.Y)
	smoothPointer.scrollX = 0
	smoothPointer.scrollY = 0
	smoothPointer.scrollSteps = 0
	smoothPointer.scrollVelX = 0
	smoothPointer.scrollVelY = 0
	smoothPointer.scrollState = 0
	smoothPointer.scrollEndedFlag = false
	smoothPointer.initialized = true
	smoothPointer.lastActive = time.Now()
	smoothPointer.mu.Unlock()

	quartz.showCursor(target.ID)
	_ = emitMouseEvent(cursorPoint{X: center.X + 1, Y: center.Y}, 5, 0, 0, 1, 0)
	if err := emitMouseEvent(center, 5, 0, 0, -1, 0); err != nil {
		return "", mygo.Rectangle{}, err
	}

	label := fmt.Sprintf("显示器 %d", nextIdx+1)
	for _, d := range displays {
		if uint32(d.ID) == target.ID {
			if d.Internal {
				label = "Mac 内置屏"
			} else if strings.TrimSpace(d.Label) != "" {
				label = strings.TrimSpace(d.Label)
			}
			break
		}
	}
	rect := mygo.Rectangle{
		X:      int(math.Round(target.Rect.Origin.X)),
		Y:      int(math.Round(target.Rect.Origin.Y)),
		Width:  int(math.Round(target.Rect.Size.W)),
		Height: int(math.Round(target.Rect.Size.H)),
	}
	return label, rect, nil
}

func postPointer(command Command, bounds mygo.Rectangle) error {
	if err := loadPointer(); err != nil {
		return err
	}
	if !pointerPermissionFast() {
		return errors.New("请在 Mac 系统设置 → 隐私与安全性 → 辅助功能中允许 Living Room")
	}
	if command.Kind != "pointer-lock-display" {
		noteRemoteInteraction()
	}
	if bounds.Width <= 1 || bounds.Height <= 1 {
		return errors.New("电视窗口尚未准备好")
	}

	switch command.Kind {
	case "pointer-summon-dock":
		var targetRect cgRect
		var targetID uint32
		rawID := strings.TrimSpace(command.Value)
		if rawID != "" && rawID != "0" {
			if parsedID, err := strconv.ParseUint(rawID, 10, 32); err == nil && quartz.displayBounds != nil {
				r := quartz.displayBounds(uint32(parsedID))
				if r.Size.W > 1 && r.Size.H > 1 {
					targetRect = r
					targetID = uint32(parsedID)
				}
			}
		}
		if targetRect.Size.W <= 1 {
			smoothPointer.mu.Lock()
			if r, ok := lockedDisplayRectLocked(); ok {
				targetRect = r
				targetID = smoothPointer.lockedDisplayID
			}
			smoothPointer.mu.Unlock()
		}
		if targetRect.Size.W <= 1 && quartz.displayBounds != nil && quartz.mainDisplayID != nil {
			targetID = quartz.mainDisplayID()
			targetRect = quartz.displayBounds(targetID)
		}
		if targetRect.Size.W <= 1 || targetRect.Size.H <= 1 {
			return nil
		}

		// Authentic macOS multi-monitor Dock summon: place cursor at bottom-center of target display
		// and apply sustained downward delta pressure (moveDY > 0) against the bottom edge!
		bottomX := math.Round(targetRect.Origin.X + targetRect.Size.W/2)
		bottomY := math.Round(targetRect.Origin.Y + targetRect.Size.H - 1)
		approachPt := cursorPoint{X: bottomX, Y: bottomY - 12}
		edgePt := cursorPoint{X: bottomX, Y: bottomY}

		smoothPointer.mu.Lock()
		smoothPointer.curX = edgePt.X
		smoothPointer.curY = edgePt.Y
		smoothPointer.lastRoundX = edgePt.X
		smoothPointer.lastRoundY = edgePt.Y
		smoothPointer.pendingDX = 0
		smoothPointer.pendingDY = 0
		smoothPointer.initialized = true
		smoothPointer.lastActive = time.Now()
		smoothPointer.mu.Unlock()

		warpCursorHard(approachPt, targetID)
		_ = emitMouseEvent(approachPt, 5, 0, 0, 0, 6)
		time.Sleep(25 * time.Millisecond)
		warpCursorHard(edgePt, targetID)
		for i := 0; i < 7; i++ {
			_ = emitMouseEvent(edgePt, 5, 0, 0, 0, 24)
			time.Sleep(42 * time.Millisecond)
		}
		restPt := cursorPoint{X: bottomX, Y: math.Max(targetRect.Origin.Y+40, bottomY-40)}
		smoothPointer.mu.Lock()
		smoothPointer.curX = restPt.X
		smoothPointer.curY = restPt.Y
		smoothPointer.lastRoundX = restPt.X
		smoothPointer.lastRoundY = restPt.Y
		smoothPointer.lastActive = time.Now()
		smoothPointer.mu.Unlock()
		_ = emitMouseEvent(restPt, 5, 0, 0, 0, -40)
		return nil

	case "pointer-lock-display":
		rawID := strings.TrimSpace(command.Value)
		invalidateDisplayBoundsCache()
		if rawID == "" || rawID == "0" {
			smoothPointer.mu.Lock()
			smoothPointer.lockedDisplayID = 0
			smoothPointer.mu.Unlock()
			return nil
		}
		parsedID, err := strconv.ParseUint(rawID, 10, 32)
		if err != nil {
			return nil
		}
		targetID := uint32(parsedID)
		if quartz.displayBounds == nil {
			return nil
		}
		targetRect := quartz.displayBounds(targetID)
		if targetRect.Size.W <= 1 || targetRect.Size.H <= 1 {
			return nil
		}
		liveCur := currentCursorPoint()
		needWarp := !pointInsideRect(liveCur, targetRect)
		targetPt := liveCur
		if needWarp {
			targetPt = cursorPoint{
				X: math.Round(targetRect.Origin.X + targetRect.Size.W/2),
				Y: math.Round(targetRect.Origin.Y + targetRect.Size.H/2),
			}
		}
		smoothPointer.mu.Lock()
		smoothPointer.lockedDisplayID = targetID
		if needWarp {
			smoothPointer.curX = targetPt.X
			smoothPointer.curY = targetPt.Y
			smoothPointer.lastRoundX = targetPt.X
			smoothPointer.lastRoundY = targetPt.Y
			smoothPointer.pendingDX = 0
			smoothPointer.pendingDY = 0
			smoothPointer.scrollX = 0
			smoothPointer.scrollY = 0
			smoothPointer.scrollSteps = 0
			smoothPointer.scrollVelX = 0
			smoothPointer.scrollVelY = 0
			smoothPointer.scrollState = 0
			smoothPointer.scrollEndedFlag = false
			smoothPointer.initialized = true
			smoothPointer.lastActive = time.Now()
		}
		smoothPointer.mu.Unlock()
		if needWarp {
			warpCursorHard(targetPt, targetID)
			_ = emitMouseEvent(targetPt, 5, 0, 0, 0, 0)
		}
		return nil

	case "pointer-start":
		center := cursorPoint{
			X: float64(bounds.X) + float64(bounds.Width)/2,
			Y: float64(bounds.Y) + float64(bounds.Height)/2,
		}
		smoothPointer.mu.Lock()
		orig := currentCursorPoint()
		smoothPointer.curX = center.X
		smoothPointer.curY = center.Y
		smoothPointer.pendingDX = 0
		smoothPointer.pendingDY = 0
		smoothPointer.lastRoundX = math.Round(center.X)
		smoothPointer.lastRoundY = math.Round(center.Y)
		smoothPointer.scrollX = 0
		smoothPointer.scrollY = 0
		smoothPointer.scrollSteps = 0
		smoothPointer.scrollVelX = 0
		smoothPointer.scrollVelY = 0
		smoothPointer.scrollState = 0
		smoothPointer.scrollEndedFlag = false
		smoothPointer.bounds = bounds
		smoothPointer.initialized = true
		smoothPointer.lastActive = time.Now()
		smoothPointer.mu.Unlock()

		quartz.showCursor(quartz.mainDisplayID())
		return emitMouseEvent(center, 5, 0, 0, int64(math.Round(center.X-orig.X)), int64(math.Round(center.Y-orig.Y)))

	case "pointer-move":
		pointerButtonMu.RLock()
		defer pointerButtonMu.RUnlock()
		ownerGen := command.sessionGen
		if ownerGen != 0 && !isInputSessionActive(ownerGen) {
			return nil
		}
		now := time.Now()
		smoothPointer.mu.Lock()
		if smoothPointer.dragging && smoothPointer.dragGen != ownerGen {
			if smoothPointer.dragGen == 0 || isNewerSessionFromSamePeer(smoothPointer.dragGen, ownerGen) {
				smoothPointer.dragGen = ownerGen
			} else {
				smoothPointer.mu.Unlock()
				return nil
			}
		}
		syncCursorFromOSLocked()
		warpPt, didSnap := snapCursorIntoLockedDisplayLocked()
		lockedID := smoothPointer.lockedDisplayID
		smoothPointer.rxCount++
		if !smoothPointer.lastRxTime.IsZero() {
			if now.Sub(smoothPointer.lastRxTime) > 3*time.Second {
				// Clear stale WAN/LAN jitter samples after brief pause so route switches adapt immediately
				smoothPointer.rxGapsMs = smoothPointer.rxGapsMs[:0]
				smoothPointer.emaRxGapMs = 0
			} else {
				gap := float64(now.Sub(smoothPointer.lastRxTime).Microseconds()) / 1000.0
				if gap < 220 {
					if len(smoothPointer.rxGapsMs) >= 96 {
						copy(smoothPointer.rxGapsMs, smoothPointer.rxGapsMs[1:])
						smoothPointer.rxGapsMs[len(smoothPointer.rxGapsMs)-1] = gap
					} else {
						smoothPointer.rxGapsMs = append(smoothPointer.rxGapsMs, gap)
					}
					if smoothPointer.emaRxGapMs <= 0 {
						smoothPointer.emaRxGapMs = gap
					} else {
						smoothPointer.emaRxGapMs = smoothPointer.emaRxGapMs*0.85 + gap*0.15
					}
				}
			}
		}
		smoothPointer.lastRxTime = now
		smoothPointer.bounds = bounds
		if smoothPointer.scrollState == 2 {
			smoothPointer.scrollVelX = 0
			smoothPointer.scrollVelY = 0
		}

		div := currentDrainDivLocked()
		hasPending := math.Abs(smoothPointer.pendingDX) > 0.01 || math.Abs(smoothPointer.pendingDY) > 0.01
		if div > 1.01 || hasPending {
			// Adaptive 120Hz De-Jitter Mode (active on 5G Tailscale / Ponte / clumped Wi-Fi):
			// spreads 30-45ms burst clumps smoothly across 8.33ms ticks instead of freeze-then-teleport!
			smoothPointer.pendingDX += command.DX
			smoothPointer.pendingDY += command.DY
			smoothPointer.lastActive = now
			needStart := !smoothPointer.running
			if needStart {
				smoothPointer.running = true
			}
			smoothPointer.mu.Unlock()
			if needStart {
				go runSmoothLoop()
			}
			if didSnap {
				warpCursorHard(warpPt, lockedID)
			}
			return nil
		}

		// Clean LAN / USB / AWDL: ZERO-LAG direct 1:1 passthrough (~2ms total latency)
		rawTargetY := smoothPointer.curY + command.DY
		nextPt := clampForPointerLocked(cursorPoint{
			X: smoothPointer.curX + command.DX,
			Y: rawTargetY,
		}, bounds)
		smoothPointer.curX = nextPt.X
		smoothPointer.curY = nextPt.Y
		newRoundX := math.Round(nextPt.X)
		newRoundY := math.Round(nextPt.Y)
		moveDX := int64(newRoundX - smoothPointer.lastRoundX)
		moveDY := int64(newRoundY - smoothPointer.lastRoundY)
		// Preserve downward edge pressure (moveDY > 0) when pushing against bottom screen edge
		// so macOS naturally lets users summon / pull the System Dock to the current monitor!
		if command.DY > 0.5 && rawTargetY > nextPt.Y+0.25 && moveDY <= 0 {
			moveDY = max(int64(1), int64(math.Round(command.DY)))
		}
		smoothPointer.lastRoundX = newRoundX
		smoothPointer.lastRoundY = newRoundY
		isDragging := smoothPointer.dragging
		smoothPointer.lastActive = now
		smoothPointer.mu.Unlock()

		if didSnap {
			warpCursorHard(nextPt, lockedID)
		}
		evType := uint32(5) // kCGEventMouseMoved
		if isDragging {
			evType = 6 // kCGEventLeftMouseDragged
		}
		return emitMouseEvent(nextPt, evType, 0, 0, moveDX, moveDY)

	case "pointer-scroll":
		now := time.Now()
		smoothPointer.mu.Lock()
		syncCursorFromOSLocked()
		warpPt, didSnap := snapCursorIntoLockedDisplayLocked()
		lockedID := smoothPointer.lockedDisplayID
		smoothPointer.bounds = bounds
		smoothPointer.scrollX += command.DX
		smoothPointer.scrollY += command.DY
		smoothPointer.scrollSteps = 1
		smoothPointer.scrollEndedFlag = false
		smoothPointer.lastScroll = now
		smoothPointer.lastActive = now
		needStart := !smoothPointer.running
		if needStart {
			smoothPointer.running = true
		}
		smoothPointer.mu.Unlock()

		if didSnap {
			warpCursorHard(warpPt, lockedID)
			_ = emitMouseEvent(warpPt, 5, 0, 0, 0, 0)
		}
		if needStart {
			go runSmoothLoop()
		}
		return nil

	case "pointer-scroll-end":
		smoothPointer.mu.Lock()
		if smoothPointer.scrollState == 1 {
			smoothPointer.scrollEndedFlag = true
		}
		smoothPointer.mu.Unlock()
		return nil

	case "pointer-drag-start":
		pointerButtonMu.Lock()
		defer pointerButtonMu.Unlock()
		ownerGen := command.sessionGen
		if ownerGen != 0 && !isInputSessionActive(ownerGen) {
			return nil
		}
		smoothPointer.mu.Lock()
		if smoothPointer.dragging && smoothPointer.dragGen > ownerGen {
			smoothPointer.mu.Unlock()
			return nil
		}
		var releasePrevDrag bool
		var prevDragPt cursorPoint
		if smoothPointer.dragging {
			releasePrevDrag = true
			prevDragPt = cursorPoint{X: math.Round(smoothPointer.curX), Y: math.Round(smoothPointer.curY)}
			// Clear dragging before flushPendingMoveLocked so any flushed move emits Move(5) after Up(2), never Dragged(6).
			smoothPointer.dragging = false
		}
		syncCursorFromOSLocked()
		_, didSnap := snapCursorIntoLockedDisplayLocked()
		lockedID := smoothPointer.lockedDisplayID
		fPt, fType, fDX, fDY, flushed := flushPendingMoveLocked(bounds)
		pt := clampForPointerLocked(cursorPoint{X: smoothPointer.curX, Y: smoothPointer.curY}, bounds)
		smoothPointer.curX = pt.X
		smoothPointer.curY = pt.Y
		smoothPointer.lastRoundX = math.Round(pt.X)
		smoothPointer.lastRoundY = math.Round(pt.Y)
		smoothPointer.dragging = true
		smoothPointer.dragGen = ownerGen
		smoothPointer.bounds = bounds
		smoothPointer.lastActive = time.Now()
		smoothPointer.mu.Unlock()
		if releasePrevDrag {
			_ = emitMouseEvent(prevDragPt, 2, 0, 1, 0, 0)
		}
		if didSnap {
			warpCursorHard(pt, lockedID)
			_ = emitMouseEvent(pt, 5, 0, 0, 0, 0)
			time.Sleep(12 * time.Millisecond)
		} else if flushed {
			_ = emitMouseEvent(fPt, fType, 0, 0, fDX, fDY)
		}
		return emitMouseEvent(pt, 1, 0, 1, 0, 0) // kCGEventLeftMouseDown

	case "pointer-drag-end":
		pointerButtonMu.Lock()
		defer pointerButtonMu.Unlock()
		ownerGen := command.sessionGen
		smoothPointer.mu.Lock()
		canEndUnowned := smoothPointer.dragGen == 0 && (ownerGen == 0 || isInputSessionActive(ownerGen))
		if !smoothPointer.dragging || (!canEndUnowned && smoothPointer.dragGen != ownerGen && !isNewerSessionFromSamePeer(smoothPointer.dragGen, ownerGen)) {
			smoothPointer.mu.Unlock()
			return nil
		}
		fPt, fType, fDX, fDY, flushed := flushPendingMoveLocked(bounds)
		pt := clampForPointerLocked(cursorPoint{X: smoothPointer.curX, Y: smoothPointer.curY}, bounds)
		smoothPointer.curX = pt.X
		smoothPointer.curY = pt.Y
		smoothPointer.dragging = false
		smoothPointer.dragGen = 0
		smoothPointer.lastActive = time.Now()
		smoothPointer.mu.Unlock()
		if flushed {
			_ = emitMouseEvent(fPt, fType, 0, 0, fDX, fDY)
		}
		return emitMouseEvent(pt, 2, 0, 1, 0, 0) // kCGEventLeftMouseUp

	case "pointer-abs":
		if math.IsNaN(command.DX) || math.IsNaN(command.DY) || math.IsInf(command.DX, 0) || math.IsInf(command.DY, 0) {
			return nil
		}
		isMoveOnly := command.Value == "" || command.Value == "move"
		// Always serialize pointer-abs with exclusive lock so seq validation and Quartz
		// CGEventPost happen atomically; prevents concurrent UDP/WS moves from posting
		// an older seq after a newer seq already moved the cursor.
		pointerButtonMu.Lock()
		defer pointerButtonMu.Unlock()
		rawPt := cursorPoint{X: command.DX, Y: command.DY}
		now := time.Now()
		ownerGen := command.sessionGen
		if ownerGen != 0 && command.Value != "drag-end" && !isInputSessionActive(ownerGen) {
			return nil
		}
		smoothPointer.mu.Lock()
		switch command.Value {
		case "", "move":
			if smoothPointer.dragging && smoothPointer.dragGen != ownerGen {
				if smoothPointer.dragGen == 0 || isNewerSessionFromSamePeer(smoothPointer.dragGen, ownerGen) {
					smoothPointer.dragGen = ownerGen
				} else {
					smoothPointer.mu.Unlock()
					return nil
				}
			}
		case "drag-start":
			if smoothPointer.dragging && smoothPointer.dragGen > ownerGen {
				smoothPointer.mu.Unlock()
				return nil
			}
		case "drag-end":
			canEndUnowned := smoothPointer.dragGen == 0 && (ownerGen == 0 || isInputSessionActive(ownerGen))
			if !smoothPointer.dragging || (!canEndUnowned && smoothPointer.dragGen != ownerGen && !isNewerSessionFromSamePeer(smoothPointer.dragGen, ownerGen)) {
				smoothPointer.mu.Unlock()
				return nil
			}
		case "left", "right", "double", "middle", "back", "forward":
			if smoothPointer.dragging && smoothPointer.dragGen > ownerGen {
				smoothPointer.mu.Unlock()
				return nil
			}
		default:
			smoothPointer.mu.Unlock()
			return errors.New("无效的鼠标操作")
		}
		if !acceptPointerAbsSeqLocked(ownerGen, command.Seq, isMoveOnly, now) {
			smoothPointer.mu.Unlock()
			return nil
		}
		liveCur := currentCursorPoint()
		pt := clampForPointerAbsLocked(rawPt, bounds)
		lockedID := smoothPointer.lockedDisplayID
		origX, origY := smoothPointer.curX, smoothPointer.curY
		smoothPointer.curX = pt.X
		smoothPointer.curY = pt.Y
		smoothPointer.pendingDX = 0
		smoothPointer.pendingDY = 0
		newRoundX := math.Round(pt.X)
		newRoundY := math.Round(pt.Y)
		moveDX := int64(newRoundX - math.Round(origX))
		moveDY := int64(newRoundY - math.Round(origY))
		smoothPointer.lastRoundX = newRoundX
		smoothPointer.lastRoundY = newRoundY
		smoothPointer.initialized = true
		smoothPointer.lastActive = now
		isDragging := smoothPointer.dragging
		var releasePrevDrag bool
		var prevDragPt cursorPoint
		var clickState int64 = 1
		switch command.Value {
		case "", "move":
		case "drag-start":
			if smoothPointer.dragging {
				releasePrevDrag = true
				prevDragPt = cursorPoint{X: math.Round(origX), Y: math.Round(origY)}
			}
			smoothPointer.dragging = true
			smoothPointer.dragGen = ownerGen
			sameSession := smoothPointer.absClickGen == ownerGen
			smoothPointer.absClickGen = ownerGen
			if sameSession && !smoothPointer.lastAbsDownTime.IsZero() &&
				now.Sub(smoothPointer.lastAbsDownTime) <= 420*time.Millisecond &&
				math.Hypot(newRoundX-smoothPointer.lastAbsDownPt.X, newRoundY-smoothPointer.lastAbsDownPt.Y) <= 10 {
				smoothPointer.absClickState++
				if smoothPointer.absClickState > 3 {
					smoothPointer.absClickState = 1
				}
			} else {
				smoothPointer.absClickState = 1
			}
			smoothPointer.lastAbsDownTime = now
			smoothPointer.lastAbsDownPt = cursorPoint{X: newRoundX, Y: newRoundY}
			clickState = smoothPointer.absClickState
		case "drag-end":
			smoothPointer.dragging = false
			smoothPointer.dragGen = 0
			if smoothPointer.absClickGen == ownerGen && smoothPointer.absClickState >= 1 {
				clickState = smoothPointer.absClickState
			}
		default: // "left", "right", "double", "middle", "back", "forward"
			if smoothPointer.dragging {
				releasePrevDrag = true
				prevDragPt = cursorPoint{X: math.Round(origX), Y: math.Round(origY)}
			}
			smoothPointer.dragging = false
			smoothPointer.dragGen = 0
			if smoothPointer.absClickGen == ownerGen {
				smoothPointer.absClickState = 0
				smoothPointer.lastAbsDownTime = time.Time{}
				smoothPointer.lastAbsDownPt = cursorPoint{}
			}
		}
		smoothPointer.mu.Unlock()

		if releasePrevDrag {
			_ = emitMouseEvent(prevDragPt, 2, 0, 1, 0, 0)
		}

		pt = cursorPoint{X: newRoundX, Y: newRoundY}
		crossDisplay := pointsOnDifferentDisplays(liveCur, pt)
		switch command.Value {
		case "", "move":
			if crossDisplay {
				warpCursorHard(pt, lockedID)
			}
			evType := uint32(5) // kCGEventMouseMoved
			if isDragging {
				evType = 6 // kCGEventLeftMouseDragged
			}
			return emitMouseEvent(pt, evType, 0, 0, moveDX, moveDY)
		case "drag-start":
			if crossDisplay {
				warpCursorHard(pt, lockedID)
			}
			_ = emitMouseEvent(pt, 5, 0, 0, moveDX, moveDY)
			// Let macOS WindowServer register border resize / titlebar hover hitboxes before mouse-down!
			if crossDisplay || math.Hypot(float64(moveDX), float64(moveDY)) > 3.0 {
				time.Sleep(14 * time.Millisecond)
			}
			return emitMouseEvent(pt, 1, 0, clickState, 0, 0)
		case "drag-end":
			_ = emitMouseEvent(pt, 6, 0, 0, moveDX, moveDY)
			return emitMouseEvent(pt, 2, 0, clickState, 0, 0)
		case "double":
			if crossDisplay {
				warpCursorHard(pt, lockedID)
			}
			_ = emitMouseEvent(pt, 5, 0, 0, moveDX, moveDY)
			if crossDisplay {
				time.Sleep(12 * time.Millisecond)
			}
			if err := emitMouseEvent(pt, 1, 0, 1, 0, 0); err != nil {
				return err
			}
			time.Sleep(18 * time.Millisecond)
			if err := emitMouseEvent(pt, 2, 0, 1, 0, 0); err != nil {
				return err
			}
			time.Sleep(32 * time.Millisecond)
			if err := emitMouseEvent(pt, 1, 0, 2, 0, 0); err != nil {
				return err
			}
			time.Sleep(18 * time.Millisecond)
			return emitMouseEvent(pt, 2, 0, 2, 0, 0)
		case "right":
			if crossDisplay {
				warpCursorHard(pt, lockedID)
			}
			_ = emitMouseEvent(pt, 5, 0, 0, moveDX, moveDY)
			if crossDisplay {
				time.Sleep(12 * time.Millisecond)
			}
			if err := emitMouseEvent(pt, 3, 1, 1, 0, 0); err != nil {
				return err
			}
			time.Sleep(24 * time.Millisecond)
			return emitMouseEvent(pt, 4, 1, 1, 0, 0)
		case "middle", "back", "forward":
			downType, upType, btnNum, _ := resolveMouseClickEventTypes(command.Value)
			if crossDisplay {
				warpCursorHard(pt, lockedID)
			}
			_ = emitMouseEvent(pt, 5, 0, 0, moveDX, moveDY)
			if crossDisplay {
				time.Sleep(12 * time.Millisecond)
			}
			if err := emitMouseEvent(pt, downType, btnNum, 1, 0, 0); err != nil {
				return err
			}
			time.Sleep(24 * time.Millisecond)
			return emitMouseEvent(pt, upType, btnNum, 1, 0, 0)
		case "left":
			if crossDisplay {
				warpCursorHard(pt, lockedID)
			}
			_ = emitMouseEvent(pt, 5, 0, 0, moveDX, moveDY)
			if crossDisplay {
				time.Sleep(12 * time.Millisecond)
			}
			clickTracker.mu.Lock()
			dist := math.Hypot(pt.X-clickTracker.lastPt.X, pt.Y-clickTracker.lastPt.Y)
			if clickTracker.sessionGen == ownerGen && clickTracker.lastBtn == "left" && now.Sub(clickTracker.lastTime) < 420*time.Millisecond && dist < 24 {
				clickTracker.count++
				if clickTracker.count > 3 {
					clickTracker.count = 1
				}
			} else {
				clickTracker.count = 1
			}
			clickState := clickTracker.count
			clickTracker.lastTime = now
			clickTracker.lastPt = pt
			clickTracker.lastBtn = "left"
			clickTracker.sessionGen = ownerGen
			clickTracker.mu.Unlock()
			if err := emitMouseEvent(pt, 1, 0, clickState, 0, 0); err != nil {
				return err
			}
			time.Sleep(22 * time.Millisecond)
			return emitMouseEvent(pt, 2, 0, clickState, 0, 0)
		}

	case "pointer-click":
		pointerButtonMu.Lock()
		defer pointerButtonMu.Unlock()
		ownerGen := command.sessionGen
		if ownerGen != 0 && !isInputSessionActive(ownerGen) {
			return nil
		}
		smoothPointer.mu.Lock()
		if smoothPointer.dragging && smoothPointer.dragGen > ownerGen {
			smoothPointer.mu.Unlock()
			return nil
		}
		wasDragging := smoothPointer.dragging
		prevDragGen := smoothPointer.dragGen
		prevDragPt := cursorPoint{X: math.Round(smoothPointer.curX), Y: math.Round(smoothPointer.curY)}
		syncCursorFromOSLocked()
		_, didSnap := snapCursorIntoLockedDisplayLocked()
		lockedID := smoothPointer.lockedDisplayID
		// If we'll release drag before moving/snapping, flush pending move with dragging=false so
		// no Dragged(6) event can ever follow LeftMouseUp(2).
		if wasDragging && didSnap {
			smoothPointer.dragging = false
		}
		fPt, fType, fDX, fDY, flushed := flushPendingMoveLocked(bounds)
		smoothPointer.dragging = false
		smoothPointer.dragGen = 0
		if smoothPointer.absClickGen == ownerGen {
			smoothPointer.absClickState = 0
			smoothPointer.lastAbsDownTime = time.Time{}
			smoothPointer.lastAbsDownPt = cursorPoint{}
		}
		pt := clampForPointerLocked(cursorPoint{X: smoothPointer.curX, Y: smoothPointer.curY}, bounds)
		smoothPointer.curX = pt.X
		smoothPointer.curY = pt.Y
		smoothPointer.scrollVelX = 0
		smoothPointer.scrollVelY = 0
		smoothPointer.lastActive = time.Now()
		smoothPointer.mu.Unlock()
		if wasDragging {
			if !didSnap && flushed {
				_ = emitMouseEvent(fPt, fType, 0, 0, fDX, fDY)
				flushed = false
				prevDragPt = cursorPoint{X: math.Round(pt.X), Y: math.Round(pt.Y)}
			}
			_ = emitMouseEvent(prevDragPt, 2, 0, 1, 0, 0)
			if command.Value == "left" && prevDragGen == ownerGen {
				return nil
			}
		}
		if didSnap {
			warpCursorHard(pt, lockedID)
			_ = emitMouseEvent(pt, 5, 0, 0, 0, 0)
			time.Sleep(12 * time.Millisecond)
		} else if flushed {
			_ = emitMouseEvent(fPt, fType, 0, 0, fDX, fDY)
		}

		pt = cursorPoint{X: math.Round(pt.X), Y: math.Round(pt.Y)}

		if command.Value == "double" {
			if err := emitMouseEvent(pt, 1, 0, 1, 0, 0); err != nil {
				return err
			}
			time.Sleep(18 * time.Millisecond)
			if err := emitMouseEvent(pt, 2, 0, 1, 0, 0); err != nil {
				return err
			}
			time.Sleep(35 * time.Millisecond)
			if err := emitMouseEvent(pt, 1, 0, 2, 0, 0); err != nil {
				return err
			}
			time.Sleep(18 * time.Millisecond)
			return emitMouseEvent(pt, 2, 0, 2, 0, 0)
		}

		downType, upType, button, ok := resolveMouseClickEventTypes(command.Value)
		if !ok {
			return errors.New("无效的鼠标按键")
		}

		clickTracker.mu.Lock()
		now := time.Now()
		dist := math.Hypot(pt.X-clickTracker.lastPt.X, pt.Y-clickTracker.lastPt.Y)
		if clickTracker.sessionGen == ownerGen && command.Value == "left" && clickTracker.lastBtn == "left" && now.Sub(clickTracker.lastTime) < 420*time.Millisecond && dist < 18 {
			clickTracker.count++
			if clickTracker.count > 3 {
				clickTracker.count = 1
			}
		} else {
			clickTracker.count = 1
		}
		clickState := clickTracker.count
		clickTracker.lastTime = now
		clickTracker.lastPt = pt
		clickTracker.lastBtn = command.Value
		clickTracker.sessionGen = ownerGen
		clickTracker.mu.Unlock()

		if err := emitMouseEvent(pt, downType, button, clickState, 0, 0); err != nil {
			return err
		}
		time.Sleep(24 * time.Millisecond)
		return emitMouseEvent(pt, upType, button, clickState, 0, 0)
	}

	return errors.New("未知的鼠标操作")
}

// macOS virtual key codes (HIToolbox/Events.h)
var macKeyCodes = map[string]uint16{
	"escape":      53,
	"return":      36,
	"space":       49,
	"f":           3,
	"h":           4,
	"m":           46,
	"r":           15,
	"w":           13,
	"leftbracket": 33,
	"left":        123,
	"right":       124,
	"down":        125,
	"up":          126,
}

const (
	cgFlagControl     uint64 = 1 << 18
	cgFlagCommand     uint64 = 1 << 20
	cgFlagNumericPad  uint64 = 1 << 21
	cgFlagHelp        uint64 = 1 << 22
	cgFlagSecondaryFn uint64 = 1 << 23

	cgNativeKeyClassMask uint64 = cgFlagNumericPad | cgFlagHelp | cgFlagSecondaryFn

	macKeyControl uint16 = 59
	macKeyCommand uint16 = 55
)

// mergeNativeKeyFlags preserves CoreGraphics key classification flags (e.g. maskNumericPad +
// maskSecondaryFn on arrow/function/navigation keys) so overwriting CGEvent flags never breaks
// macOS system hotkeys like Ctrl+Left/Right (Spaces) or Ctrl+Up (Mission Control).
func mergeNativeKeyFlags(ev uintptr, explicitFlags uint64) uint64 {
	if ev == 0 || quartz.getFlags == nil {
		return explicitFlags
	}
	return explicitFlags | (quartz.getFlags(ev) & cgNativeKeyClassMask)
}

func postKey(name string) error {
	return postKeyFlags(name, 0)
}

func postKeyFlags(name string, flags uint64) error {
	if err := loadPointer(); err != nil {
		return err
	}
	if !pointerPermission() {
		return errors.New("需要辅助功能权限才能发送系统按键")
	}
	code, ok := macKeyCodes[strings.ToLower(name)]
	if !ok {
		return errors.New("不支持的按键")
	}

	// Use an isolated Private event source (kCGEventSourceStatePrivate = -1) so modifier flags
	// NEVER leak into our persistent mouse quartz.source or stick in macOS HID state!
	keySrc := quartz.sourceCreate(-1)
	if keySrc != 0 {
		defer quartz.release(keySrc)
	}

	down := quartz.keyboard(keySrc, code, true)
	if down == 0 {
		return errors.New("无法创建键盘事件")
	}
	quartz.setFlags(down, mergeNativeKeyFlags(down, flags))
	quartz.post(0, down)
	quartz.release(down)

	time.Sleep(18 * time.Millisecond)

	up := quartz.keyboard(keySrc, code, false)
	if up == 0 {
		return errors.New("无法创建键盘释放事件")
	}
	quartz.setFlags(up, mergeNativeKeyFlags(up, 0))
	quartz.post(0, up)
	quartz.release(up)

	// Explicitly post modifier key-up releases if any modifier flags were used,
	// guaranteeing macOS never leaves Control/Command logically held down.
	if flags&cgFlagControl != 0 {
		if rel := quartz.keyboard(keySrc, macKeyControl, false); rel != 0 {
			quartz.setFlags(rel, 0)
			quartz.post(0, rel)
			quartz.release(rel)
		}
	}
	if flags&cgFlagCommand != 0 {
		if rel := quartz.keyboard(keySrc, macKeyCommand, false); rel != 0 {
			quartz.setFlags(rel, 0)
			quartz.post(0, rel)
			quartz.release(rel)
		}
	}
	return nil
}

func readSystemVolumeFresh() (int, bool) {
	if vol, muted, _, ok := coreAudioGetVolume(); ok {
		volumeCache.mu.Lock()
		volumeCache.volume = vol
		volumeCache.muted = muted
		volumeCache.fetched = time.Now()
		volumeCache.mu.Unlock()
		return vol, muted
	}
	ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/usr/bin/osascript", "-e",
		`set s to get volume settings
return (output volume of s as string) & "," & (output muted of s as string)`).Output()
	if err != nil {
		volumeCache.mu.Lock()
		v, m := volumeCache.volume, volumeCache.muted
		volumeCache.mu.Unlock()
		return v, m
	}
	parts := strings.Split(strings.TrimSpace(string(out)), ",")
	if len(parts) != 2 {
		return 50, false
	}
	vol, err := strconv.Atoi(strings.TrimSpace(parts[0]))
	if err != nil {
		vol = 50
	}
	muted := strings.EqualFold(strings.TrimSpace(parts[1]), "true")

	volumeCache.mu.Lock()
	volumeCache.volume = vol
	volumeCache.muted = muted
	volumeCache.fetched = time.Now()
	volumeCache.mu.Unlock()
	return vol, muted
}

func getSystemVolume() (int, bool) {
	volumeCache.mu.Lock()
	if time.Since(volumeCache.fetched) < 2*time.Second && !volumeCache.fetched.IsZero() {
		v, m := volumeCache.volume, volumeCache.muted
		volumeCache.mu.Unlock()
		return v, m
	}
	volumeCache.mu.Unlock()
	return readSystemVolumeFresh()
}

func applySystemVolume(kind string, value string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()

	vol, muted := readSystemVolumeFresh()
	var script string
	switch kind {
	case "volume-up":
		vol = min(100, vol+8)
		muted = false
		script = fmt.Sprintf("set volume output volume %d without output muted", vol)
	case "volume-down":
		vol = max(0, vol-8)
		muted = false
		script = fmt.Sprintf("set volume output volume %d without output muted", vol)
	case "volume-mute":
		muted = !muted
		if muted {
			script = "set volume with output muted"
		} else {
			script = "set volume without output muted"
		}
	case "volume-set":
		target, err := strconv.Atoi(strings.TrimSpace(value))
		if err != nil {
			return errors.New("音量值无效")
		}
		vol = max(0, min(100, target))
		muted = false
		script = fmt.Sprintf("set volume output volume %d without output muted", vol)
	default:
		return errors.New("不支持的音量操作")
	}

	// Fast CoreAudio path (<0.1ms) for silky 60fps 2-finger volume scrubbing!
	if applied, passthrough := coreAudioSetVolume(vol, muted); applied {
		volumeCache.mu.Lock()
		volumeCache.volume = vol
		volumeCache.muted = muted
		volumeCache.fetched = time.Now()
		volumeCache.mu.Unlock()
		return nil
	} else if passthrough {
		return errors.New("当前为 HDMI 电视音频直通，请使用电视遥控器调节音量")
	}

	if err := exec.CommandContext(ctx, "/usr/bin/osascript", "-e", script).Run(); err != nil {
		return errors.New("调节系统音量失败（外接 HDMI 电视若由电视接管音量，请用电视遥控调节）")
	}

	volumeCache.mu.Lock()
	volumeCache.volume = vol
	volumeCache.muted = muted
	volumeCache.fetched = time.Now()
	volumeCache.mu.Unlock()
	return nil
}
