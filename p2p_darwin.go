//go:build darwin

package main

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
)

// P2PDirectBridge manages the background LivingRoomP2P Apple AWDL (includePeerToPeer=true)
// bridge helper so iPhone can connect directly to Mac even over isolated hotel Wi-Fi.
type P2PDirectBridge struct {
	mu                sync.Mutex
	cmd               *exec.Cmd
	stdin             io.WriteCloser
	running           bool
	tcpPort           int
	udpPort           int
	bonjourRegistered bool
	binPath           string
}

var activeP2PBridge struct {
	mu sync.RWMutex
	b  *P2PDirectBridge
}

func findP2PHelperPath() string {
	if exe, err := os.Executable(); err == nil {
		sibling := filepath.Join(filepath.Dir(exe), "LivingRoomP2P")
		if info, err := os.Stat(sibling); err == nil && !info.IsDir() {
			return sibling
		}
	}
	candidates := []string{
		"p2p/LivingRoomP2P",
		"build/darwin-arm64/Living Room.app/Contents/MacOS/LivingRoomP2P",
		"/Applications/Living Room.app/Contents/MacOS/LivingRoomP2P",
	}
	for _, p := range candidates {
		if info, err := os.Stat(p); err == nil && !info.IsDir() {
			return p
		}
	}
	return ""
}

func startP2PDirectBridge() *P2PDirectBridge {
	bin := findP2PHelperPath()
	b := &P2PDirectBridge{binPath: bin}
	activeP2PBridge.mu.Lock()
	activeP2PBridge.b = b
	activeP2PBridge.mu.Unlock()
	if bin == "" {
		return b
	}

	cmd := exec.Command(bin)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return b
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return b
	}
	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		return b
	}

	b.mu.Lock()
	b.cmd = cmd
	b.stdin = stdin
	b.running = true
	b.mu.Unlock()

	go func() {
		scanner := bufio.NewScanner(stdout)
		for scanner.Scan() {
			var msg struct {
				Type    string `json:"type"`
				TCPPort int    `json:"tcpPort"`
				UDPPort int    `json:"udpPort"`
			}
			if json.Unmarshal(scanner.Bytes(), &msg) == nil {
				b.mu.Lock()
				switch msg.Type {
				case "ready":
					b.tcpPort = msg.TCPPort
					b.udpPort = msg.UDPPort
				case "registered":
					b.bonjourRegistered = true
				case "unregistered":
					b.bonjourRegistered = false
				}
				b.mu.Unlock()
			}
		}
	}()

	go func() {
		_ = cmd.Wait()
		b.mu.Lock()
		b.running = false
		b.cmd = nil
		b.stdin = nil
		b.mu.Unlock()
	}()

	return b
}

func (b *P2PDirectBridge) Close() {
	if b == nil {
		return
	}
	b.mu.Lock()
	stdin := b.stdin
	cmd := b.cmd
	b.stdin = nil
	b.cmd = nil
	b.running = false
	b.mu.Unlock()

	if stdin != nil {
		_ = stdin.Close()
	}
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}

func p2pBridgeDebugInfo() map[string]any {
	activeP2PBridge.mu.RLock()
	b := activeP2PBridge.b
	activeP2PBridge.mu.RUnlock()
	if b == nil {
		return map[string]any{"running": false}
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	return map[string]any{
		"running":           b.running,
		"helperPath":        b.binPath,
		"tcpPort":           b.tcpPort,
		"udpPort":           b.udpPort,
		"bonjourRegistered": b.bonjourRegistered,
	}
}
