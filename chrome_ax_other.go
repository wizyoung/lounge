//go:build !darwin

package main

import "github.com/egoist/mygo"

func snapshotChromeWindowIDs() map[uint32]bool { return nil }

func fullscreenNewChromeAppWindow(prevIDs map[uint32]bool, targetArea mygo.Rectangle) (uint32, bool) {
	return 0, false
}

func moveChromeWindowToDisplay(targetWinID uint32, targetBounds, targetArea mygo.Rectangle) bool {
	return false
}

func focusChromeWindowByID(targetWinID uint32) bool { return false }

func closeChromeWindowByID(targetWinID uint32) (bool, bool) { return false, false }

func isOwnMainWindowOnScreen() bool { return true }

func focusOwnMainWindowViaMenu() bool { return false }

func focusFrontmostChromeVideoPlayer() (string, bool) { return "", false }
