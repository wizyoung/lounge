package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"fmt"
	"log"
	"math"
	"net"
	"os"
	"os/exec"
	"sync"
)

const remoteUDPPort = 47832

// Binary UDP pointer protocol (17-byte base datagram, optional 4-byte BE uint32 seq for opcode 12):
//   [0..7]   8-byte token digest prefix = sha256(token)[:8]
//   [8]      opcode: 1=move, 2=scroll, 3=click, 4=center, ..., 12=pointer-abs move
//   [9..12]  float32 big-endian dx (or click button: 0=left, 1=right, 2=double, 3=middle, 4=back, 5=forward)
//   [13..16] float32 big-endian dy
//   [17..20] optional uint32 big-endian monotonic seq (opcode 12 out-of-order drop)
type UDPPointerServer struct {
	controller *Controller
	conn       *net.UDPConn
	mu         sync.RWMutex
	tokenTag   [8]byte
	bonjourCmd *exec.Cmd
}

func tokenTag8(token string) [8]byte {
	sum := sha256.Sum256([]byte(token))
	var tag [8]byte
	copy(tag[:], sum[:8])
	return tag
}

func startUDPPointer(controller *Controller) (*UDPPointerServer, error) {
	addr, err := net.ResolveUDPAddr("udp", fmt.Sprintf(":%d", remoteUDPPort))
	if err != nil {
		return nil, err
	}
	conn, err := net.ListenUDP("udp", addr)
	if err != nil {
		return nil, err
	}
	_ = conn.SetReadBuffer(256 * 1024)

	srv := &UDPPointerServer{
		controller: controller,
		conn:       conn,
		tokenTag:   tokenTag8(controller.Token()),
	}
	srv.startBonjour()
	go srv.serve()
	return srv, nil
}

func (u *UDPPointerServer) UpdateToken(token string) {
	u.mu.Lock()
	u.tokenTag = tokenTag8(token)
	u.mu.Unlock()
}

func (u *UDPPointerServer) Close() {
	if u.conn != nil {
		_ = u.conn.Close()
	}
	if u.bonjourCmd != nil && u.bonjourCmd.Process != nil {
		_ = u.bonjourCmd.Process.Kill()
	}
}

func (u *UDPPointerServer) startBonjour() {
	host, _ := os.Hostname()
	name := "Living Room"
	if host != "" {
		name = "Living Room (" + host + ")"
	}
	cmd := exec.Command("/usr/bin/dns-sd", "-R", name, "_livingroom._tcp", "local",
		fmt.Sprintf("%d", remoteServerPort),
		fmt.Sprintf("udp=%d", remoteUDPPort),
		"v=2",
	)
	if err := cmd.Start(); err != nil {
		log.Printf("Bonjour register skipped: %v", err)
		return
	}
	u.bonjourCmd = cmd
	go func() { _ = cmd.Wait() }()
}

func (u *UDPPointerServer) serve() {
	buf := make([]byte, 64)
	for {
		n, remoteAddr, err := u.conn.ReadFromUDP(buf)
		if err != nil {
			return
		}
		if n < 17 {
			continue
		}
		u.mu.RLock()
		expected := u.tokenTag
		u.mu.RUnlock()
		// Opcode 0: authenticated end-to-end UDP liveness probe (PING -> echo 17-byte PONG).
		// Clients only activate UDP fast-lane after receiving a verified PONG, preventing silent UDP blackholes.
		if buf[8] == 0 {
			if subtle.ConstantTimeCompare(buf[:8], expected[:]) == 1 && remoteAddr != nil {
				_, _ = u.conn.WriteToUDP(buf[:17], remoteAddr)
			}
			continue
		}
		peerIP := ""
		if remoteAddr != nil {
			if ap := remoteAddr.AddrPort(); ap.Addr().IsValid() {
				peerIP = ap.Addr().Unmap().String()
			}
		}
		sessionGen := lookupInputSessionGenByPeer(peerIP)
		// Never let a trailing UDP packet from a disconnected/unregistered peer start or terminate a
		// stateful drag or pinch gesture that belongs to another/unowned session.
		if sessionGen == 0 && (buf[8] == 6 || buf[8] == 7 || buf[8] == 11) {
			continue
		}
		dispatchBinaryPointerPacketWithSession(u.controller, expected, buf[:n], sessionGen)
	}
}

// dispatchBinaryPointerPacket decodes and executes a fixed 17-byte authenticated binary pointer datagram.
// Shared identically by LAN UDP (47832), Apple AWDL P2P UDP, and native USB usbmuxd fast-lane frames.
func dispatchBinaryPointerPacket(controller *Controller, expected [8]byte, buf []byte) bool {
	return dispatchBinaryPointerPacketWithSession(controller, expected, buf, 0)
}

func dispatchBinaryPointerPacketWithSession(controller *Controller, expected [8]byte, buf []byte, sessionGen uint64) bool {
	if len(buf) < 17 {
		return false
	}
	if subtle.ConstantTimeCompare(buf[:8], expected[:]) != 1 {
		return false
	}

	opcode := buf[8]
	v1 := math.Float32frombits(binary.BigEndian.Uint32(buf[9:13]))
	v2 := math.Float32frombits(binary.BigEndian.Uint32(buf[13:17]))

	switch opcode {
	case 1: // move
		_, _ = controller.Send(Command{Kind: "pointer-move", DX: float64(v1), DY: float64(v2), sessionGen: sessionGen})
	case 2: // scroll
		_, _ = controller.Send(Command{Kind: "pointer-scroll", DX: float64(v1), DY: float64(v2), sessionGen: sessionGen})
	case 3: // click
		btn := "left"
		switch int(v1) {
		case 1:
			btn = "right"
		case 2:
			btn = "double"
		case 3:
			btn = "middle"
		case 4:
			btn = "back"
		case 5:
			btn = "forward"
		}
		_, _ = controller.Send(Command{Kind: "pointer-click", Value: btn, sessionGen: sessionGen})
	case 4: // center
		_, _ = controller.Send(Command{Kind: "pointer-start", sessionGen: sessionGen})
	case 5: // scroll-end (2 fingers lifted -> authentic macOS Magic Trackpad momentum phase)
		_, _ = controller.Send(Command{Kind: "pointer-scroll-end", sessionGen: sessionGen})
	case 6: // drag-start (left mouse down for file/window dragging)
		_, _ = controller.Send(Command{Kind: "pointer-drag-start", sessionGen: sessionGen})
	case 7: // drag-end (left mouse up to drop)
		_, _ = controller.Send(Command{Kind: "pointer-drag-end", sessionGen: sessionGen})
	case 8: // volume-scrub (2-finger vertical slide in fullscreen: v1 = target volume 0..100)
		_, _ = controller.Send(Command{Kind: "volume-scrub", DX: float64(v1), sessionGen: sessionGen})
	case 9: // seek-scrub (2-finger horizontal slide in fullscreen: v1 = delta sec, v2 = 0:preview 1:commit 2:cancel)
		_, _ = controller.Send(Command{Kind: "seek-scrub", DX: float64(v1), DY: float64(v2), sessionGen: sessionGen})
	case 10: // dock-swipe (3-finger Space switch / Mission Control: v1 = originOffset, v2 = axis*10 + phase)
		_, _ = controller.Send(Command{Kind: "dock-swipe", DX: float64(v1), DY: float64(v2), sessionGen: sessionGen})
	case 11: // pinch-zoom (2-finger native macOS Magnify gesture: v1 = deltaMag, v2 = phase 1/2/4/8)
		_, _ = controller.Send(Command{Kind: "pinch-zoom", DX: float64(v1), DY: float64(v2), sessionGen: sessionGen})
	case 12: // pointer-abs hover move (120Hz absolute cursor move; optional 4-byte trailing uint32 BE seq)
		var seq uint32
		if len(buf) >= 21 {
			seq = binary.BigEndian.Uint32(buf[17:21])
		}
		_, _ = controller.Send(Command{Kind: "pointer-abs", Value: "move", DX: float64(v1), DY: float64(v2), Seq: seq, sessionGen: sessionGen})
	default:
		return false
	}
	return true
}
