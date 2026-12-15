//go:build darwin

package main

import (
	"bufio"
	"bytes"
	"crypto/subtle"
	"encoding/binary"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	usbmuxdSocketPath = "/var/run/usbmuxd"
	usbRemotePort     = 47835 // iPhone USBDirectBridge NWListener port

	// LRMUX framed binary tunnel protocol: [1B type][4B streamID BE][4B length BE][payload]
	lrmuxHello   byte = 0x01
	lrmuxOpen    byte = 0x02
	lrmuxData    byte = 0x03
	lrmuxClose   byte = 0x04
	lrmuxPointer byte = 0x05
	lrmuxPing    byte = 0x06
	lrmuxPong    byte = 0x07
)

// USBDirectBridge discovers USB-attached iPhones via macOS native /var/run/usbmuxd and
// establishes a zero-dependency multiplexed reverse tunnel to iPhone's USBDirectBridge listener.
// Provides <1ms 120Hz trackpad + full HTTP/WS/60fps Screen Sharing over USB with zero Wi-Fi/Hotspot!
type USBDirectBridge struct {
	controller *Controller

	mu        sync.RWMutex
	tokenTag  [8]byte
	closed    bool
	stopCh    chan struct{}
	sessions  map[int]*usbDeviceSession
	usbDevCnt int
}

var activeUSBBridge struct {
	mu sync.RWMutex
	b  *USBDirectBridge
}

func startUSBDirectBridge(controller *Controller) *USBDirectBridge {
	b := &USBDirectBridge{
		controller: controller,
		tokenTag:   tokenTag8(controller.Token()),
		stopCh:     make(chan struct{}),
		sessions:   make(map[int]*usbDeviceSession),
	}
	activeUSBBridge.mu.Lock()
	activeUSBBridge.b = b
	activeUSBBridge.mu.Unlock()
	go b.pollLoop()
	return b
}

func (b *USBDirectBridge) UpdateToken(token string) {
	tag := tokenTag8(token)
	b.mu.Lock()
	b.tokenTag = tag
	// Drop existing USB sessions so they re-authenticate with the new token
	for _, s := range b.sessions {
		s.close()
	}
	b.mu.Unlock()
}

func (b *USBDirectBridge) Close() {
	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		return
	}
	b.closed = true
	close(b.stopCh)
	for _, s := range b.sessions {
		s.close()
	}
	b.mu.Unlock()
}

func usbBridgeDebugInfo() map[string]any {
	activeUSBBridge.mu.RLock()
	b := activeUSBBridge.b
	activeUSBBridge.mu.RUnlock()
	if b == nil {
		return map[string]any{"enabled": false}
	}
	b.mu.RLock()
	devCnt := b.usbDevCnt
	activeCnt := 0
	for _, s := range b.sessions {
		if s.isAuthenticated() {
			activeCnt++
		}
	}
	b.mu.RUnlock()
	return map[string]any{
		"enabled":         true,
		"attachedUSBDevs": devCnt,
		"activeTunnels":   activeCnt,
	}
}

func (b *USBDirectBridge) getTokenTag() [8]byte {
	b.mu.RLock()
	defer b.mu.RUnlock()
	return b.tokenTag
}

func (b *USBDirectBridge) pollLoop() {
	ticker := time.NewTicker(1200 * time.Millisecond)
	defer ticker.Stop()

	b.scanOnce()
	for {
		select {
		case <-b.stopCh:
			return
		case <-ticker.C:
			b.scanOnce()
		}
	}
}

func (b *USBDirectBridge) scanOnce() {
	devs, err := listUSBMuxDevices()
	if err != nil {
		return
	}

	b.mu.Lock()
	b.usbDevCnt = len(devs)
	if b.closed {
		b.mu.Unlock()
		return
	}
	for _, devID := range devs {
		if _, exists := b.sessions[devID]; exists {
			continue
		}
		sess := newUSBDeviceSession(b, devID)
		b.sessions[devID] = sess
		go func(id int, s *usbDeviceSession) {
			s.run()
			b.mu.Lock()
			if b.sessions[id] == s {
				delete(b.sessions, id)
			}
			b.mu.Unlock()
		}(devID, sess)
	}
	b.mu.Unlock()
}

// --- Native macOS usbmuxd plist RPC (zero external dependencies) ---

func usbmuxSendPlist(conn net.Conn, tag uint32, plistXML string) error {
	body := []byte(plistXML)
	var hdr [16]byte
	binary.LittleEndian.PutUint32(hdr[0:4], uint32(16+len(body)))
	binary.LittleEndian.PutUint32(hdr[4:8], 1)  // version = 1 (plist)
	binary.LittleEndian.PutUint32(hdr[8:12], 8) // message = 8 (plist)
	binary.LittleEndian.PutUint32(hdr[12:16], tag)
	if _, err := conn.Write(hdr[:]); err != nil {
		return err
	}
	_, err := conn.Write(body)
	return err
}

func usbmuxReadPlist(conn net.Conn) ([]byte, error) {
	var hdr [16]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil {
		return nil, err
	}
	totalLen := binary.LittleEndian.Uint32(hdr[0:4])
	if totalLen < 16 || totalLen > 4*1024*1024 {
		return nil, errors.New("invalid usbmuxd packet length")
	}
	body := make([]byte, totalLen-16)
	if _, err := io.ReadFull(conn, body); err != nil {
		return nil, err
	}
	return body, nil
}

func listUSBMuxDevices() ([]int, error) {
	conn, err := net.DialTimeout("unix", usbmuxdSocketPath, 1500*time.Millisecond)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(2 * time.Second))

	req := `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>MessageType</key><string>ListDevices</string>
<key>ClientVersionString</key><string>livingroom</string>
<key>ProgName</key><string>Living Room</string>
</dict></plist>`
	if err := usbmuxSendPlist(conn, 1, req); err != nil {
		return nil, err
	}
	resp, err := usbmuxReadPlist(conn)
	if err != nil {
		return nil, err
	}
	return parseUSBMuxDeviceList(resp), nil
}

// parseUSBMuxDeviceList extracts all DeviceIDs with ConnectionType == "USB" from usbmuxd XML plist.
func parseUSBMuxDeviceList(xmlData []byte) []int {
	dec := xml.NewDecoder(bytes.NewReader(xmlData))
	var devIDs []int

	// Track per-device dict nesting cleanly
	type dictState struct {
		curKey   string
		devID    int
		connType string
	}
	var stack []dictState

	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		switch t := tok.(type) {
		case xml.StartElement:
			switch t.Name.Local {
			case "dict":
				stack = append(stack, dictState{})
			case "key":
				var k string
				if err := dec.DecodeElement(&k, &t); err == nil && len(stack) > 0 {
					stack[len(stack)-1].curKey = strings.TrimSpace(k)
				}
			case "string":
				var v string
				if err := dec.DecodeElement(&v, &t); err == nil && len(stack) > 0 {
					top := &stack[len(stack)-1]
					if top.curKey == "ConnectionType" {
						top.connType = strings.TrimSpace(v)
					}
					top.curKey = ""
				}
			case "integer":
				var v string
				if err := dec.DecodeElement(&v, &t); err == nil && len(stack) > 0 {
					top := &stack[len(stack)-1]
					if top.curKey == "DeviceID" {
						if id, err := strconv.Atoi(strings.TrimSpace(v)); err == nil {
							top.devID = id
						}
					}
					top.curKey = ""
				}
			}
		case xml.EndElement:
			if t.Name.Local == "dict" && len(stack) > 0 {
				done := stack[len(stack)-1]
				stack = stack[:len(stack)-1]
				if done.devID > 0 && strings.EqualFold(done.connType, "USB") {
					devIDs = append(devIDs, done.devID)
				}
			}
		}
	}
	return devIDs
}

func parseUSBMuxResultNumber(xmlData []byte) int {
	dec := xml.NewDecoder(bytes.NewReader(xmlData))
	curKey := ""
	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		if se, ok := tok.(xml.StartElement); ok {
			switch se.Name.Local {
			case "key":
				var k string
				if dec.DecodeElement(&k, &se) == nil {
					curKey = strings.TrimSpace(k)
				}
			case "integer":
				var v string
				if dec.DecodeElement(&v, &se) == nil && curKey == "Number" {
					if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil {
						return n
					}
				}
				curKey = ""
			}
		}
	}
	return -1
}

func dialUSBMuxDevice(deviceID int, port uint16) (net.Conn, error) {
	conn, err := net.DialTimeout("unix", usbmuxdSocketPath, 2*time.Second)
	if err != nil {
		return nil, err
	}
	_ = conn.SetDeadline(time.Now().Add(2500 * time.Millisecond))

	// Apple usbmuxd requires PortNumber in network byte order (big-endian uint16).
	portBE := ((port & 0xff) << 8) | ((port >> 8) & 0xff)
	req := fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>MessageType</key><string>Connect</string>
<key>ClientVersionString</key><string>livingroom</string>
<key>ProgName</key><string>Living Room</string>
<key>DeviceID</key><integer>%d</integer>
<key>PortNumber</key><integer>%d</integer>
</dict></plist>`, deviceID, portBE)

	if err := usbmuxSendPlist(conn, 2, req); err != nil {
		_ = conn.Close()
		return nil, err
	}
	resp, err := usbmuxReadPlist(conn)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	if code := parseUSBMuxResultNumber(resp); code != 0 {
		_ = conn.Close()
		return nil, fmt.Errorf("usbmuxd connect refused (code=%d)", code)
	}
	_ = conn.SetDeadline(time.Time{})
	return conn, nil
}

// --- Per-device LRMUX multiplexed tunnel session ---

type usbDeviceSession struct {
	bridge   *USBDirectBridge
	deviceID int

	mu        sync.Mutex
	conn      net.Conn
	writeMu   sync.Mutex
	streams       map[uint32]net.Conn
	streamTokens  map[uint32]uint64
	inputGen      uint64
	authed        bool
	closed        bool
	closeOnce     sync.Once
}

func newUSBDeviceSession(bridge *USBDirectBridge, deviceID int) *usbDeviceSession {
	return &usbDeviceSession{
		bridge:       bridge,
		deviceID:     deviceID,
		streams:      make(map[uint32]net.Conn),
		streamTokens: make(map[uint32]uint64),
	}
}

func (s *usbDeviceSession) isAuthenticated() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.authed && !s.closed
}

func (s *usbDeviceSession) close() {
	s.closeOnce.Do(func() {
		s.mu.Lock()
		s.closed = true
		c := s.conn
		streams := s.streams
		tokens := s.streamTokens
		s.streams = make(map[uint32]net.Conn)
		s.streamTokens = make(map[uint32]uint64)
		s.mu.Unlock()
		if c != nil {
			_ = c.Close()
		}
		for sid, st := range streams {
			unbindTunnelAddr(st.LocalAddr().String(), tokens[sid])
			_ = st.Close()
		}
	})
}

func (s *usbDeviceSession) writeFrame(frameType byte, streamID uint32, payload []byte) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	s.mu.Lock()
	c := s.conn
	closed := s.closed
	s.mu.Unlock()
	if closed || c == nil {
		return io.ErrClosedPipe
	}
	var hdr [9]byte
	hdr[0] = frameType
	binary.BigEndian.PutUint32(hdr[1:5], streamID)
	binary.BigEndian.PutUint32(hdr[5:9], uint32(len(payload)))
	_ = c.SetWriteDeadline(time.Now().Add(6 * time.Second))
	if _, err := c.Write(hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		if _, err := c.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

func (s *usbDeviceSession) run() {
	defer s.close()

	conn, err := dialUSBMuxDevice(s.deviceID, usbRemotePort)
	if err != nil {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		_ = conn.Close()
		return
	}
	s.conn = conn
	s.mu.Unlock()

	tag := s.bridge.getTokenTag()
	if err := s.writeFrame(lrmuxHello, 0, tag[:]); err != nil {
		return
	}

	reader := bufio.NewReaderSize(conn, 256*1024)
	_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	ftype, _, payload, err := readLRMuxFrame(reader)
	if err != nil || ftype != lrmuxHello || len(payload) < 8 {
		return
	}
	if subtle.ConstantTimeCompare(payload[:8], tag[:]) != 1 {
		return
	}

	usbInputGen := registerInputSession("")
	s.mu.Lock()
	s.authed = true
	s.inputGen = usbInputGen
	s.mu.Unlock()

	defer func() {
		unregisterInputSession(usbInputGen)
		releaseHeldPointerStateForSession(usbInputGen)
	}()

	// Heartbeat loop detects dead cables cleanly
	stopPing := make(chan struct{})
	defer close(stopPing)
	go func() {
		ticker := time.NewTicker(3 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-stopPing:
				return
			case <-ticker.C:
				if err := s.writeFrame(lrmuxPing, 0, nil); err != nil {
					s.close()
					return
				}
			}
		}
	}()

	for {
		_ = conn.SetReadDeadline(time.Now().Add(12 * time.Second))
		ft, sid, body, err := readLRMuxFrame(reader)
		if err != nil {
			return
		}
		switch ft {
		case lrmuxPointer:
			// Ultra-fast <0.5ms 120Hz binary pointer datagram over USB wire
			dispatchBinaryPointerPacketWithSession(s.bridge.controller, s.bridge.getTokenTag(), body, usbInputGen)
		case lrmuxOpen:
			s.handleOpen(sid)
		case lrmuxData:
			s.handleData(sid, body)
		case lrmuxClose:
			s.closeStream(sid)
		case lrmuxPing:
			_ = s.writeFrame(lrmuxPong, 0, nil)
		case lrmuxPong:
			// Keepalive OK
		}
	}
}

func (s *usbDeviceSession) handleOpen(streamID uint32) {
	local, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", remoteServerPort), 2*time.Second)
	if err != nil {
		_ = s.writeFrame(lrmuxClose, streamID, nil)
		return
	}
	if tcp, ok := local.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
		_ = tcp.SetWriteBuffer(384 * 1024)
		_ = tcp.SetReadBuffer(384 * 1024)
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		_ = local.Close()
		return
	}
	if prev, exists := s.streams[streamID]; exists {
		unbindTunnelAddr(prev.LocalAddr().String(), s.streamTokens[streamID])
		delete(s.streamTokens, streamID)
		_ = prev.Close()
	}
	if s.inputGen != 0 {
		s.streamTokens[streamID] = bindTunnelAddrToInputSession(local.LocalAddr().String(), s.inputGen)
	}
	s.streams[streamID] = local
	s.mu.Unlock()

	// Pump local Mac server -> USB tunnel -> iPhone loopback proxy
	go func() {
		defer func() {
			s.closeStream(streamID)
			_ = s.writeFrame(lrmuxClose, streamID, nil)
		}()
		buf := make([]byte, 64*1024)
		for {
			n, err := local.Read(buf)
			if n > 0 {
				if werr := s.writeFrame(lrmuxData, streamID, buf[:n]); werr != nil {
					s.close()
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()
}

func (s *usbDeviceSession) handleData(streamID uint32, body []byte) {
	s.mu.Lock()
	st := s.streams[streamID]
	s.mu.Unlock()
	if st == nil || len(body) == 0 {
		return
	}
	_ = st.SetWriteDeadline(time.Now().Add(5 * time.Second))
	if _, err := st.Write(body); err != nil {
		s.closeStream(streamID)
		_ = s.writeFrame(lrmuxClose, streamID, nil)
	}
}

func (s *usbDeviceSession) closeStream(streamID uint32) {
	s.mu.Lock()
	st := s.streams[streamID]
	tok := s.streamTokens[streamID]
	delete(s.streams, streamID)
	delete(s.streamTokens, streamID)
	s.mu.Unlock()
	if st != nil {
		unbindTunnelAddr(st.LocalAddr().String(), tok)
		_ = st.Close()
	}
}

func readLRMuxFrame(r *bufio.Reader) (byte, uint32, []byte, error) {
	var hdr [9]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, 0, nil, err
	}
	ftype := hdr[0]
	streamID := binary.BigEndian.Uint32(hdr[1:5])
	length := binary.BigEndian.Uint32(hdr[5:9])
	if length > 8*1024*1024 {
		return 0, 0, nil, errors.New("lrmux frame too large")
	}
	if length == 0 {
		return ftype, streamID, nil, nil
	}
	body := make([]byte, length)
	if _, err := io.ReadFull(r, body); err != nil {
		return 0, 0, nil, err
	}
	return ftype, streamID, body, nil
}
