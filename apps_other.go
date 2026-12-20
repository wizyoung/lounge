//go:build !darwin

package main

import "errors"

type MacRunningApp struct {
	PID      int32  `json:"pid"`
	BundleID string `json:"bundleId"`
	Name     string `json:"name"`
	Active   bool   `json:"active"`
	Icon     string `json:"icon,omitempty"`
}

func listRunningMacApps() []MacRunningApp { return nil }

func activateRunningMacApp(int32, string) error {
	return errors.New("仅在 macOS 上可用")
}

func moveAppMainWindowToDisplay(int32, string, uint32) error {
	return errors.New("仅在 macOS 上可用")
}

func restoreMovedVirtualWindows() {}

func setActiveVirtualDisplayForFollow(_ uint32) {}

func noteRemoteInteraction() {}

func applyWindowLayoutPreset(_ string, _ uint32) error {
	return errors.New("仅 macOS 支持窗口排版")
}

func setLoungeTVRestoreHooks(_ func() bool, _ func(bool) bool) {}

func readSystemClipboardText() string { return "" }

func writeSystemClipboardText(string) error {
	return errors.New("仅在 macOS 上可用")
}
