//go:build !darwin

package main

import "net/http"

func screenRecordingGranted() bool {
	return false
}

func requestScreenRecordingAccess() {}

func (rs *RemoteServer) handleScreenWS(w http.ResponseWriter, r *http.Request) {
	http.Error(w, "屏幕共享串流仅支持 macOS", http.StatusNotImplemented)
}

func (rs *RemoteServer) handleAudioWS(w http.ResponseWriter, r *http.Request) {
	http.Error(w, "音频串流仅支持 macOS", http.StatusNotImplemented)
}

func screenStreamDebugInfo() map[string]any {
	return map[string]any{
		"screenRecordingGranted": false,
		"streamHelperFound":      false,
	}
}

func forceReleaseMacPrivateMute(*Controller) {}
