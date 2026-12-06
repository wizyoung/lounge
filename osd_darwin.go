//go:build darwin

package main

import (
	"encoding/json"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/egoist/mygo"
)

// CoreAudio instant (<0.1ms) volume control for buttery 60fps 2-finger volume scrubbing.
type audioObjectPropertyAddress struct {
	Selector uint32
	Scope    uint32
	Element  uint32
}

var coreAudio struct {
	once        sync.Once
	ok          bool
	hasProp     func(uint32, *audioObjectPropertyAddress) uint8
	isSettable  func(uint32, *audioObjectPropertyAddress, *uint8) int32
	getPropSize func(uint32, *audioObjectPropertyAddress, uint32, uintptr, *uint32) int32
	getProp     func(uint32, *audioObjectPropertyAddress, uint32, uintptr, *uint32, uintptr) int32
	setProp     func(uint32, *audioObjectPropertyAddress, uint32, uintptr, uint32, uintptr) int32
}

const (
	caSystemObject            uint32 = 1
	caPropDevices             uint32 = 0x64657623 // 'dev#' kAudioHardwarePropertyDevices
	caPropDefaultOutput       uint32 = 0x644F7574 // 'dOut' kAudioHardwarePropertyDefaultOutputDevice
	caPropDefaultSystemOutput uint32 = 0x734F7574 // 'sOut' kAudioHardwarePropertyDefaultSystemOutputDevice
	caPropVirtualMainVol      uint32 = 0x766D7663 // 'vmvc' kAudioHardwareServiceDeviceProperty_VirtualMainVolume
	caPropMute                uint32 = 0x6D757465 // 'mute' kAudioDevicePropertyMute
	caPropTransportType       uint32 = 0x7472616E // 'tran' kAudioDevicePropertyTransportType
	caPropStreamConfig        uint32 = 0x736C6179 // 'slay' kAudioDevicePropertyStreamConfiguration
	caPropDeviceAlive         uint32 = 0x6C69766E // 'livn' kAudioDevicePropertyDeviceIsAlive
	caTransportBuiltIn        uint32 = 0x626C746E // 'bltn' kAudioDeviceTransportTypeBuiltIn
	caScopeGlobal             uint32 = 0x676C6F62 // 'glob'
	caScopeOutput             uint32 = 0x6F757470 // 'outp'
	caElementMain             uint32 = 0
)

func loadCoreAudio() bool {
	coreAudio.once.Do(func() {
		ca, err := purego.Dlopen("/System/Library/Frameworks/CoreAudio.framework/CoreAudio", purego.RTLD_LAZY)
		if err != nil {
			return
		}
		// AudioHardwareService virtual volume selector lives in AudioToolbox (loads automatically into CoreAudio)
		_, _ = purego.Dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", purego.RTLD_LAZY|purego.RTLD_GLOBAL)
		syms := []struct {
			fn   any
			name string
		}{
			{&coreAudio.hasProp, "AudioObjectHasProperty"},
			{&coreAudio.isSettable, "AudioObjectIsPropertySettable"},
			{&coreAudio.getPropSize, "AudioObjectGetPropertyDataSize"},
			{&coreAudio.getProp, "AudioObjectGetPropertyData"},
			{&coreAudio.setProp, "AudioObjectSetPropertyData"},
		}
		for _, s := range syms {
			addr, err := purego.Dlsym(ca, s.name)
			if err != nil {
				return
			}
			purego.RegisterFunc(s.fn, addr)
		}
		coreAudio.ok = true
	})
	return coreAudio.ok
}

func defaultOutputDeviceID() (uint32, bool) {
	if !loadCoreAudio() {
		return 0, false
	}
	var devID uint32
	size := uint32(unsafe.Sizeof(devID))
	addr := audioObjectPropertyAddress{
		Selector: caPropDefaultOutput,
		Scope:    caScopeGlobal,
		Element:  caElementMain,
	}
	if coreAudio.getProp(caSystemObject, &addr, 0, 0, &size, uintptr(unsafe.Pointer(&devID))) != 0 || devID == 0 {
		return 0, false
	}
	return devID, true
}

func defaultSystemOutputDeviceID() (uint32, bool) {
	if !loadCoreAudio() {
		return 0, false
	}
	var devID uint32
	size := uint32(unsafe.Sizeof(devID))
	addr := audioObjectPropertyAddress{
		Selector: caPropDefaultSystemOutput,
		Scope:    caScopeGlobal,
		Element:  caElementMain,
	}
	if coreAudio.getProp(caSystemObject, &addr, 0, 0, &size, uintptr(unsafe.Pointer(&devID))) != 0 || devID == 0 {
		return 0, false
	}
	return devID, true
}

func coreAudioSetDefaultOutput(devID uint32) bool {
	if !loadCoreAudio() || devID == 0 {
		return false
	}
	addr := audioObjectPropertyAddress{
		Selector: caPropDefaultOutput,
		Scope:    caScopeGlobal,
		Element:  caElementMain,
	}
	return coreAudio.setProp(caSystemObject, &addr, 0, 0, uint32(unsafe.Sizeof(devID)), uintptr(unsafe.Pointer(&devID))) == 0
}

func coreAudioSetDefaultSystemOutput(devID uint32) bool {
	if !loadCoreAudio() || devID == 0 {
		return false
	}
	addr := audioObjectPropertyAddress{
		Selector: caPropDefaultSystemOutput,
		Scope:    caScopeGlobal,
		Element:  caElementMain,
	}
	return coreAudio.setProp(caSystemObject, &addr, 0, 0, uint32(unsafe.Sizeof(devID)), uintptr(unsafe.Pointer(&devID))) == 0
}

func coreAudioDeviceAlive(devID uint32) bool {
	if !loadCoreAudio() || devID == 0 {
		return false
	}
	addr := audioObjectPropertyAddress{
		Selector: caPropDeviceAlive,
		Scope:    caScopeGlobal,
		Element:  caElementMain,
	}
	if coreAudio.hasProp(devID, &addr) == 0 {
		return false
	}
	var alive uint32
	sz := uint32(unsafe.Sizeof(alive))
	return coreAudio.getProp(devID, &addr, 0, 0, &sz, uintptr(unsafe.Pointer(&alive))) == 0 && alive != 0
}

func coreAudioDeviceHasOutput(devID uint32) bool {
	addr := audioObjectPropertyAddress{
		Selector: caPropStreamConfig,
		Scope:    caScopeOutput,
		Element:  caElementMain,
	}
	var sz uint32
	if coreAudio.getPropSize(devID, &addr, 0, 0, &sz) != 0 || sz < 8 {
		return false
	}
	buf := make([]byte, sz)
	if coreAudio.getProp(devID, &addr, 0, 0, &sz, uintptr(unsafe.Pointer(&buf[0]))) != 0 {
		return false
	}
	// AudioBufferList: uint32 mNumberBuffers (4B) + 4B padding on arm64 + AudioBuffer{uint32 mNumberChannels, ...}
	numBuffers := *(*uint32)(unsafe.Pointer(&buf[0]))
	if numBuffers == 0 || sz < 12 {
		return false
	}
	// First AudioBuffer starts at offset 8 on 64-bit Darwin
	firstChannels := *(*uint32)(unsafe.Pointer(&buf[8]))
	return firstChannels > 0
}

func coreAudioDeviceGetMute(devID uint32) (muted bool, settable bool) {
	if !loadCoreAudio() || devID == 0 {
		return false, false
	}
	for _, elem := range []uint32{0, 1, 2} {
		addr := audioObjectPropertyAddress{
			Selector: caPropMute,
			Scope:    caScopeOutput,
			Element:  elem,
		}
		if coreAudio.hasProp(devID, &addr) == 0 {
			continue
		}
		var canSet uint8
		if coreAudio.isSettable(devID, &addr, &canSet) == 0 && canSet != 0 {
			settable = true
		}
		var val uint32
		sz := uint32(unsafe.Sizeof(val))
		if coreAudio.getProp(devID, &addr, 0, 0, &sz, uintptr(unsafe.Pointer(&val))) == 0 {
			if val != 0 {
				muted = true
			}
			if elem == 0 {
				break
			}
		}
	}
	return muted, settable
}

func coreAudioDeviceSetMute(devID uint32, muted bool) bool {
	if !loadCoreAudio() || devID == 0 {
		return false
	}
	var mVal uint32
	if muted {
		mVal = 1
	}
	applied := false
	for _, elem := range []uint32{0, 1, 2} {
		addr := audioObjectPropertyAddress{
			Selector: caPropMute,
			Scope:    caScopeOutput,
			Element:  elem,
		}
		if coreAudio.hasProp(devID, &addr) == 0 {
			continue
		}
		var canSet uint8
		if coreAudio.isSettable(devID, &addr, &canSet) != 0 || canSet == 0 {
			continue
		}
		if coreAudio.setProp(devID, &addr, 0, 0, uint32(unsafe.Sizeof(mVal)), uintptr(unsafe.Pointer(&mVal))) == 0 {
			applied = true
		}
	}
	return applied
}

// coreAudioFindMuteableOutputDevice returns a muteable output device (preferring Built-In Mac speakers)
// used to silence HDMI / DisplayPort passthrough TVs that expose no CoreAudio mute control.
func coreAudioFindMuteableOutputDevice(excludeDevID uint32) (uint32, bool) {
	if !loadCoreAudio() {
		return 0, false
	}
	addr := audioObjectPropertyAddress{
		Selector: caPropDevices,
		Scope:    caScopeGlobal,
		Element:  caElementMain,
	}
	var sz uint32
	if coreAudio.getPropSize(caSystemObject, &addr, 0, 0, &sz) != 0 || sz < 4 {
		return 0, false
	}
	count := int(sz) / 4
	devs := make([]uint32, count)
	if coreAudio.getProp(caSystemObject, &addr, 0, 0, &sz, uintptr(unsafe.Pointer(&devs[0]))) != 0 {
		return 0, false
	}
	var fallback uint32
	for _, d := range devs {
		if d == 0 || d == excludeDevID || !coreAudioDeviceHasOutput(d) {
			continue
		}
		_, settable := coreAudioDeviceGetMute(d)
		if !settable {
			continue
		}
		var transport uint32
		tSz := uint32(unsafe.Sizeof(transport))
		tAddr := audioObjectPropertyAddress{
			Selector: caPropTransportType,
			Scope:    caScopeGlobal,
			Element:  caElementMain,
		}
		if coreAudio.getProp(d, &tAddr, 0, 0, &tSz, uintptr(unsafe.Pointer(&transport))) == 0 && transport == caTransportBuiltIn {
			return d, true
		}
		if fallback == 0 {
			fallback = d
		}
	}
	if fallback != 0 {
		return fallback, true
	}
	return 0, false
}

// coreAudioGetVolume queries the default CoreAudio output device in <0.05ms.
// Returns (vol, muted, hasSoftwareVol, ok):
//   - ok == true, hasSoftwareVol == true: standard device (Mac speakers, headphones, AirPods)
//   - ok == true, hasSoftwareVol == false: HDMI / DisplayPort / digital pass-through TV (NO osascript fallback!)
//   - ok == false: CoreAudio unavailable
func coreAudioGetVolume() (int, bool, bool, bool) {
	devID, ok := defaultOutputDeviceID()
	if !ok {
		return 0, false, false, false
	}
	var muted uint32
	for _, elem := range []uint32{0, 1, 2} {
		mAddr := audioObjectPropertyAddress{
			Selector: caPropMute,
			Scope:    caScopeOutput,
			Element:  elem,
		}
		if coreAudio.hasProp(devID, &mAddr) == 0 {
			continue
		}
		var mVal uint32
		mSize := uint32(unsafe.Sizeof(mVal))
		if coreAudio.getProp(devID, &mAddr, 0, 0, &mSize, uintptr(unsafe.Pointer(&mVal))) == 0 {
			if mVal != 0 {
				muted = 1
			}
			if elem == 0 {
				break
			}
		}
	}
	vAddr := audioObjectPropertyAddress{
		Selector: caPropVirtualMainVol,
		Scope:    caScopeOutput,
		Element:  caElementMain,
	}
	if coreAudio.hasProp(devID, &vAddr) == 0 {
		// HDMI / DisplayPort pass-through output (e.g. TV): do not spam osascript!
		return 100, muted != 0, false, true
	}
	var vol float32
	vSize := uint32(unsafe.Sizeof(vol))
	if coreAudio.getProp(devID, &vAddr, 0, 0, &vSize, uintptr(unsafe.Pointer(&vol))) != 0 {
		return 100, muted != 0, false, true
	}
	pct := int(math.Round(float64(vol) * 100.0))
	if pct < 0 {
		pct = 0
	} else if pct > 100 {
		pct = 100
	}
	return pct, muted != 0, true, true
}

// coreAudioSetVolume sets system volume/mute in <0.05ms.
// Returns (applied, unsupportedPassthrough).
func coreAudioSetVolume(pct int, muted bool) (bool, bool) {
	devID, ok := defaultOutputDeviceID()
	if !ok {
		return false, false
	}
	vAddr := audioObjectPropertyAddress{
		Selector: caPropVirtualMainVol,
		Scope:    caScopeOutput,
		Element:  caElementMain,
	}
	if coreAudio.hasProp(devID, &vAddr) == 0 {
		return false, true
	}
	if pct < 0 {
		pct = 0
	} else if pct > 100 {
		pct = 100
	}
	vol := float32(pct) / 100.0
	if coreAudio.setProp(devID, &vAddr, 0, 0, uint32(unsafe.Sizeof(vol)), uintptr(unsafe.Pointer(&vol))) != 0 {
		return false, false
	}
	var mVal uint32
	if muted {
		mVal = 1
	}
	for _, elem := range []uint32{0, 1, 2} {
		mAddr := audioObjectPropertyAddress{
			Selector: caPropMute,
			Scope:    caScopeOutput,
			Element:  elem,
		}
		if coreAudio.hasProp(devID, &mAddr) != 0 {
			_ = coreAudio.setProp(devID, &mAddr, 0, 0, uint32(unsafe.Sizeof(mVal)), uintptr(unsafe.Pointer(&mVal)))
		}
	}
	return true, false
}

// Floating native macOS NSPanel OSD sidecar (floats cleanly over Chrome FullScreen, AVKit FullScreen, and Desktop).
type osdMessage struct {
	Kind      string  `json:"kind"`
	Value     int     `json:"value,omitempty"`
	Muted     bool    `json:"muted,omitempty"`
	Label     string  `json:"label,omitempty"`
	Delta     float64 `json:"delta,omitempty"`
	Current   float64 `json:"current,omitempty"`
	Duration  float64 `json:"duration,omitempty"`
	Committed bool    `json:"committed,omitempty"`
	DisplayX  float64 `json:"displayX,omitempty"`
	DisplayY  float64 `json:"displayY,omitempty"`
	DisplayW  float64 `json:"displayW,omitempty"`
	DisplayH  float64 `json:"displayH,omitempty"`
}

var floatingOSD struct {
	mu    sync.Mutex
	cmd   *exec.Cmd
	stdin io.WriteCloser
}

func findOSDBinary() string {
	if exe, err := os.Executable(); err == nil {
		p := filepath.Join(filepath.Dir(exe), "LivingRoomOSD")
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			return p
		}
	}
	if st, err := os.Stat("./build/LivingRoomOSD"); err == nil && !st.IsDir() {
		return "./build/LivingRoomOSD"
	}
	return ""
}

func ensureOSDLocked() bool {
	if floatingOSD.stdin != nil && floatingOSD.cmd != nil && floatingOSD.cmd.ProcessState == nil {
		return true
	}
	bin := findOSDBinary()
	if bin == "" {
		return false
	}
	cmd := exec.Command(bin)
	pipe, err := cmd.StdinPipe()
	if err != nil {
		return false
	}
	if err := cmd.Start(); err != nil {
		_ = pipe.Close()
		return false
	}
	floatingOSD.cmd = cmd
	floatingOSD.stdin = pipe
	go func(c *exec.Cmd) {
		_ = c.Wait()
		floatingOSD.mu.Lock()
		if floatingOSD.cmd == c {
			floatingOSD.cmd = nil
			floatingOSD.stdin = nil
		}
		floatingOSD.mu.Unlock()
	}(cmd)
	return true
}

func sendFloatingOSD(msg osdMessage, bounds mygo.Rectangle) bool {
	if bounds.Width > 0 && bounds.Height > 0 {
		msg.DisplayX = float64(bounds.X)
		msg.DisplayY = float64(bounds.Y)
		msg.DisplayW = float64(bounds.Width)
		msg.DisplayH = float64(bounds.Height)
	}
	data, err := json.Marshal(msg)
	if err != nil {
		return false
	}
	data = append(data, '\n')

	floatingOSD.mu.Lock()
	defer floatingOSD.mu.Unlock()
	if !ensureOSDLocked() {
		return false
	}
	if _, err := floatingOSD.stdin.Write(data); err != nil {
		_ = floatingOSD.stdin.Close()
		floatingOSD.stdin = nil
		floatingOSD.cmd = nil
		return false
	}
	return true
}

func closeFloatingOSD() {
	floatingOSD.mu.Lock()
	stdin := floatingOSD.stdin
	cmd := floatingOSD.cmd
	floatingOSD.stdin = nil
	floatingOSD.cmd = nil
	floatingOSD.mu.Unlock()
	if stdin != nil {
		_ = stdin.Close()
	}
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}
