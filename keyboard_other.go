//go:build !darwin

package main

import "errors"

func isValidKeyCombo(spec string) bool {
	return spec != ""
}

func postKeyCombo(string) error {
	return errors.New("系统按键注入仅在 macOS 上可用")
}

func postUnicodeText(string) error {
	return errors.New("系统文字输入仅在 macOS 上可用")
}

func typeSystemText(string, bool) error {
	return errors.New("系统文字输入仅在 macOS 上可用")
}

func typeSystemTextWithDelete(string, bool, int) error {
	return errors.New("系统文字输入仅在 macOS 上可用")
}

func probeSystemFocusedInput() *TextTarget {
	return nil
}

func handleDockSwipe(string, float64, float64) error {
	return errors.New("桌面切换仅在 macOS 上可用")
}

func handlePinchZoom(float64, float64, uint64) error {
	return errors.New("双指缩放仅在 macOS 上可用")
}

func isMacScreenLocked() bool {
	return false
}

func isMacClamshellClosedNoExternal() bool {
	return false
}

func lockMacScreenNow() {}
