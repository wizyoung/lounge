//go:build !darwin

package main

import (
	"errors"

	"github.com/egoist/mygo"
)

type cursorPoint struct{ X, Y float64 }

type PointerTelemetry struct {
	RxCount    int     `json:"rxCount"`
	AvgRxGapMs float64 `json:"avgRxGapMs"`
	P95RxGapMs float64 `json:"p95RxGapMs"`
	MaxRxGapMs float64 `json:"maxRxGapMs"`
	EmaRxGapMs float64 `json:"emaRxGapMs"`
	TxCount    int     `json:"txCount"`
	AvgTxGapMs float64 `json:"avgTxGapMs"`
	MaxTxGapMs float64 `json:"maxTxGapMs"`
	AvgEmitUs  float64 `json:"avgEmitUs"`
	DrainDiv        float64 `json:"drainDiv"`
	SmoothMode      string  `json:"smoothMode"`
	LockedDisplayID uint32  `json:"lockedDisplayId"`
}

const (
	cgFlagControl uint64 = 1 << 18
	cgFlagCommand uint64 = 1 << 20
)

func pointerPermission() bool { return false }

func currentCursorPoint() cursorPoint { return cursorPoint{} }

func getPointerTelemetry() PointerTelemetry { return PointerTelemetry{SmoothMode: "auto"} }

func setPointerSmoothMode(mode string) string { return normalizePointerSmoothMode(mode) }

func clearLockedPointerDisplay() {}

func releaseHeldPointerStateForSession(uint64) {}

func postPointer(Command, mygo.Rectangle) error {
	return errors.New("触控板遥控仅在 macOS 上可用")
}

func warpCursorToNextDisplay([]DisplayInfo) (string, mygo.Rectangle, error) {
	return "", mygo.Rectangle{}, errors.New("切屏定位仅在 macOS 上可用")
}

func postKey(string) error {
	return errors.New("系统按键注入仅在 macOS 上可用")
}

func postKeyFlags(string, uint64) error {
	return errors.New("系统按键注入仅在 macOS 上可用")
}

func getSystemVolume() (int, bool) {
	return 50, false
}

func readSystemVolumeFresh() (int, bool) {
	return 50, false
}

func applySystemVolume(string, string) error {
	return errors.New("系统音量控制仅在 macOS 上可用")
}
