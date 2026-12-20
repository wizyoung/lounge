package main

import (
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

// Pairing holds reachable local network URLs for the phone remote.
type Pairing struct {
	URLs []string `json:"urls"`
}

type wsClient struct {
	conn         *websocket.Conn
	send         chan []byte
	inputGen     uint64
	ownsInputGen bool
}

type wsEnvelope struct {
	Type        string       `json:"type"`
	State       *State       `json:"state,omitempty"`
	Interaction *Interaction `json:"interaction,omitempty"`
	Error       string       `json:"error,omitempty"`
	RequestID   string       `json:"requestId,omitempty"`
}

type wsInbound struct {
	Type      string     `json:"type,omitempty"`
	Command   *Command   `json:"command,omitempty"`
	RequestID string     `json:"requestId,omitempty"`
	Move      *[2]float64 `json:"m,omitempty"` // Ultra-compact pointer move [dx, dy]
	Scroll    *[2]float64 `json:"s,omitempty"` // Ultra-compact scroll [dx, dy]
}

// RemoteServer serves the phone remote web UI, REST API, and real-time WebSocket hub.
type RemoteServer struct {
	controller *Controller
	files      fs.FS
	server     *http.Server
	port       string

	mu      sync.RWMutex
	token   string
	clients map[*wsClient]struct{}
	unsub   func()
}

var wsUpgrader = websocket.Upgrader{
	ReadBufferSize:  4096,
	WriteBufferSize: 8192,
	CheckOrigin: func(r *http.Request) bool {
		// Same-LAN phone browsers connect by IP or .local hostname; auth is enforced by bearer token.
		return true
	},
}

func startRemote(controller *Controller, files fs.FS) (*RemoteServer, error) {
	listener, err := net.Listen("tcp", fmt.Sprintf(":%d", remoteServerPort))
	if err != nil {
		return nil, err
	}

	rs := &RemoteServer{
		controller: controller,
		files:      files,
		port:       strconv.Itoa(listener.Addr().(*net.TCPAddr).Port),
		token:      controller.Token(),
		clients:    make(map[*wsClient]struct{}),
	}

	rs.server = &http.Server{
		Handler:           rs.handler(),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
		ConnState: func(c net.Conn, st http.ConnState) {
			if st == http.StateClosed && c != nil && c.RemoteAddr() != nil {
				unbindTunnelAddrNow(c.RemoteAddr().String())
			}
		},
	}

	rs.unsub = controller.Subscribe(func(state State) {
		rs.broadcast(wsEnvelope{Type: "state", State: &state})
	})

	go rs.interactionLoop()
	go rs.server.Serve(listener)
	return rs, nil
}

func (rs *RemoteServer) Close() {
	if rs.unsub != nil {
		rs.unsub()
	}
	rs.disconnectAll()
	if rs.server != nil {
		_ = rs.server.Close()
	}
}

func (rs *RemoteServer) UpdateToken(token string) {
	rs.mu.Lock()
	rs.token = token
	rs.mu.Unlock()
	rs.disconnectAll()
}

func (rs *RemoteServer) syncRemoteClientCount() {
	rs.controller.UpdateRuntime(func(s *State) {
		rs.mu.RLock()
		s.RemoteClients = len(rs.clients)
		rs.mu.RUnlock()
	})
}

func (rs *RemoteServer) disconnectAll() {
	rs.mu.Lock()
	list := make([]*wsClient, 0, len(rs.clients))
	for c := range rs.clients {
		list = append(list, c)
	}
	rs.clients = make(map[*wsClient]struct{})
	clearLockedPointerDisplay()
	rs.mu.Unlock()

	for _, c := range list {
		if c.ownsInputGen {
			unregisterInputSession(c.inputGen)
		}
		close(c.send)
		_ = c.conn.Close()
		releaseHeldPointerStateForSession(c.inputGen)
	}
	rs.syncRemoteClientCount()
}

func (rs *RemoteServer) Pairing() Pairing {
	rs.mu.RLock()
	token := rs.token
	rs.mu.RUnlock()
	return Pairing{URLs: discoverPairingURLs(rs.port, token)}
}

func (rs *RemoteServer) validToken(provided string) bool {
	rs.mu.RLock()
	expected := rs.token
	rs.mu.RUnlock()
	return len(provided) > 0 && subtle.ConstantTimeCompare([]byte(provided), []byte(expected)) == 1
}

func (rs *RemoteServer) broadcast(msg wsEnvelope) {
	data, err := json.Marshal(msg)
	if err != nil {
		return
	}
	rs.mu.RLock()
	for c := range rs.clients {
		select {
		case c.send <- data:
		default:
			// Drop stale frame if client is temporarily slow
		}
	}
	rs.mu.RUnlock()
}

// interactionLoop gently probes focused text inputs and live macOS volume while at least
// one phone is connected — completely off the 120Hz pointer fast path.
func (rs *RemoteServer) interactionLoop() {
	ticker := time.NewTicker(550 * time.Millisecond)
	defer ticker.Stop()
	var lastID string
	var lastReady bool
	var tick int
	for range ticker.C {
		rs.mu.RLock()
		count := len(rs.clients)
		rs.mu.RUnlock()
		if count == 0 {
			continue
		}
		info := rs.controller.Interaction()
		currID := ""
		if info.Input != nil {
			currID = info.Input.ID
		}
		if currID != lastID || info.PointerReady != lastReady {
			lastID = currID
			lastReady = info.PointerReady
			rs.broadcast(wsEnvelope{Type: "interaction", Interaction: &info})
		}

		// Sync live macOS system volume/mute, lock screen & clamshell state every ~1.65s.
		// On HDMI/DisplayPort passthrough TVs (hasSoftVol == false), preserve web-video volume
		// instead of snapping the slider back to 100% / 50%!
		tick++
		if tick%3 == 0 {
			vol, muted, hasSoftVol, okVol := coreAudioGetVolume()
			if !okVol {
				vol, muted = readSystemVolumeFresh()
				hasSoftVol = true
			}
			locked := isMacScreenLocked()
			clamshell := isMacClamshellClosedNoExternal()
			snap := rs.controller.Snapshot()
			volChanged := hasSoftVol && (vol != snap.Volume || muted != snap.Muted)
			if volChanged || locked != snap.ScreenLocked || clamshell != snap.ClamshellClosed {
				rs.controller.UpdateRuntime(func(s *State) {
					if hasSoftVol {
						s.Volume = vol
						s.Muted = muted
					}
					s.ScreenLocked = locked
					s.ClamshellClosed = clamshell
				})
			}
		}
	}
}

func (rs *RemoteServer) handler() http.Handler {
	mux := http.NewServeMux()

	mux.HandleFunc("GET /ws", rs.handleWS)
	mux.HandleFunc("GET /ws/screen", rs.handleScreenWS)
	mux.HandleFunc("GET /ws/audio", rs.handleAudioWS)

	mux.HandleFunc("GET /api/state", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, rs.controller.Snapshot())
	})

	mux.HandleFunc("GET /api/interaction", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, rs.controller.Interaction())
	})

	mux.HandleFunc("GET /api/apps", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, map[string]any{
			"apps": listRunningMacApps(),
		})
	})

	mux.HandleFunc("POST /api/apps/activate", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			PID       int32  `json:"pid"`
			BundleID  string `json:"bundleId"`
			DisplayID uint32 `json:"displayId"`
		}
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096))
		if err := dec.Decode(&body); err != nil {
			http.Error(w, "请求参数无效", http.StatusBadRequest)
			return
		}
		var err error
		if body.DisplayID > 0 {
			err = moveAppMainWindowToDisplay(body.PID, body.BundleID, body.DisplayID)
		} else {
			err = activateRunningMacApp(body.PID, body.BundleID)
		}
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		writeJSON(w, map[string]any{"ok": true})
	})

	mux.HandleFunc("GET /api/clipboard", func(w http.ResponseWriter, r *http.Request) {
		text := readSystemClipboardText()
		writeJSON(w, map[string]any{"text": text})
	})

	mux.HandleFunc("POST /api/clipboard", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Text string `json:"text"`
		}
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32768))
		if err := dec.Decode(&body); err != nil {
			http.Error(w, "剪贴板数据无效", http.StatusBadRequest)
			return
		}
		if len(body.Text) > 16384 {
			http.Error(w, "剪贴板内容过长", http.StatusBadRequest)
			return
		}
		if err := writeSystemClipboardText(body.Text); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		writeJSON(w, map[string]any{"ok": true})
	})

	mux.HandleFunc("GET /api/debug", func(w http.ResponseWriter, r *http.Request) {
		pt := currentCursorPoint()
		snap := rs.controller.Snapshot()
		writeJSON(w, map[string]any{
			"pointerReady":    pointerPermission(),
			"appNapPrevented": isAppNapPrevented(),
			"screenLocked":    isMacScreenLocked(),
			"clamshellClosed": isMacClamshellClosedNoExternal(),
			"screenStream":    screenStreamDebugInfo(),
			"usbBridge":    usbBridgeDebugInfo(),
			"p2pBridge":    p2pBridgeDebugInfo(),
			"cursor":       pt,
			"pointerStats": getPointerTelemetry(),
			"hidden":       snap.Hidden,
			"fullScreen":   snap.FullScreen,
			"screen":       snap.Screen,
			"clients":      snap.RemoteClients,
		})
	})

	mux.HandleFunc("POST /api/meta", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			URL string `json:"url"`
		}
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&body); err != nil {
			http.Error(w, "无效的网址请求", http.StatusBadRequest)
			return
		}
		meta, err := rs.controller.FetchMeta(r.Context(), body.URL)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		writeJSON(w, meta)
	})

	mux.HandleFunc("POST /api/command", func(w http.ResponseWriter, r *http.Request) {
		tunnelGen, isTunnel := lookupInputSessionByTunnelAddr(r.RemoteAddr)
		peerGen := uint64(0)
		if !isTunnel {
			peerGen = lookupInputSessionGenByPeer(r.RemoteAddr)
		}
		var command Command
		decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 65536))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&command); err != nil {
			http.Error(w, "无效的操作", http.StatusBadRequest)
			return
		}
		if decoder.Decode(new(any)) != io.EOF {
			http.Error(w, "无效的操作", http.StatusBadRequest)
			return
		}
		if isTunnel {
			if tunnelGen == 0 {
				http.Error(w, "USB 会话已断开", http.StatusGone)
				return
			}
			command.sessionGen = tunnelGen
		} else {
			command.sessionGen = peerGen
		}
		state, err := rs.controller.Send(command)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		writeJSON(w, state)
	})

	mux.HandleFunc("POST /api/wallpaper/upload", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Name    string `json:"name"`
			DataURL string `json:"dataUrl"`
		}
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 36*1024*1024))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&body); err != nil {
			http.Error(w, "无效的壁纸上传请求", http.StatusBadRequest)
			return
		}
		state, err := rs.controller.UploadWallpaper(body.Name, body.DataURL)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		writeJSON(w, state)
	})

	mux.HandleFunc("POST /api/wallpaper/url", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Name string `json:"name"`
			URL  string `json:"url"`
		}
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&body); err != nil {
			http.Error(w, "无效的图片链接请求", http.StatusBadRequest)
			return
		}
		state, err := rs.controller.AddWallpaperURL(r.Context(), body.Name, body.URL)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		writeJSON(w, state)
	})

	mux.HandleFunc("GET /wallpapers-custom/{filename}", func(w http.ResponseWriter, r *http.Request) {
		filename := r.PathValue("filename")
		if !validWallpaperFilename(filename) {
			http.NotFound(w, r)
			return
		}
		dir := wallpaperDir(rs.controller.cfgPath)
		if dir == "" {
			http.NotFound(w, r)
			return
		}
		fullPath := filepath.Join(dir, filename)
		data, err := os.ReadFile(fullPath)
		if err != nil {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Content-Type", wallpaperContentType(filename))
		w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
		_, _ = w.Write(data)
	})

	mux.HandleFunc("GET /manifest.webmanifest", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/manifest+json; charset=utf-8")
		_, _ = w.Write([]byte(`{
  "name": "Lounge",
  "short_name": "Lounge",
  "start_url": "/remote",
  "display": "standalone",
  "background_color": "#07080d",
  "theme_color": "#07080d",
  "orientation": "portrait"
}`))
	})

	assets := http.FileServer(http.FS(rs.files))
	mux.HandleFunc("GET /", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/remote" || r.URL.Path == "/remote/" {
			data, err := fs.ReadFile(rs.files, "index.html")
			if err != nil {
				http.Error(w, "请先运行 bun run build:web", http.StatusServiceUnavailable)
				return
			}
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			w.Header().Set("Cache-Control", "no-store, no-cache, must-revalidate")
			_, _ = w.Write(data)
			return
		}
		assets.ServeHTTP(w, r)
	})

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		if strings.HasPrefix(r.URL.Path, "/api/") {
			w.Header().Set("Cache-Control", "no-store")
			provided := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
			if !rs.validToken(provided) {
				http.Error(w, "配对码已过期，请重新扫描电视上的二维码", http.StatusUnauthorized)
				return
			}
		}
		mux.ServeHTTP(w, r)
	})
}

func (rs *RemoteServer) handleWS(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if token == "" {
		token = strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	}
	if !rs.validToken(token) {
		http.Error(w, "配对码已过期，请重新扫描电视上的二维码", http.StatusUnauthorized)
		return
	}

	conn, err := wsUpgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	if tcp, ok := conn.UnderlyingConn().(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
	}

	var myInputGen uint64
	ownsInputGen := true
	if tunnelGen, isTunnel := lookupInputSessionByTunnelAddr(r.RemoteAddr); isTunnel {
		if tunnelGen == 0 {
			_ = conn.Close()
			return
		}
		myInputGen = tunnelGen
		ownsInputGen = false
	} else {
		myInputGen = registerInputSession(r.RemoteAddr)
	}
	client := &wsClient{
		conn:         conn,
		send:         make(chan []byte, 64),
		inputGen:     myInputGen,
		ownsInputGen: ownsInputGen,
	}

	rs.mu.Lock()
	rs.clients[client] = struct{}{}
	rs.mu.Unlock()
	rs.syncRemoteClientCount()

	// Refresh live macOS volume & lock screen state on connect.
	vol, muted := readSystemVolumeFresh()
	locked := isMacScreenLocked()
	clamshell := isMacClamshellClosedNoExternal()
	snap := rs.controller.Snapshot()
	if vol != snap.Volume || muted != snap.Muted || locked != snap.ScreenLocked || clamshell != snap.ClamshellClosed {
		rs.controller.UpdateRuntime(func(s *State) {
			s.Volume = vol
			s.Muted = muted
			s.ScreenLocked = locked
			s.ClamshellClosed = clamshell
		})
	}

	// Push initial state and interaction immediately.
	initialState := rs.controller.Snapshot()
	if data, err := json.Marshal(wsEnvelope{Type: "state", State: &initialState}); err == nil {
		rs.sendToClient(client, data)
	}
	initialInteraction := rs.controller.Interaction()
	if data, err := json.Marshal(wsEnvelope{Type: "interaction", Interaction: &initialInteraction}); err == nil {
		rs.sendToClient(client, data)
	}

	// Writer goroutine
	go func() {
		ping := time.NewTicker(12 * time.Second)
		defer ping.Stop()
		for {
			select {
			case msg, ok := <-client.send:
				_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
				if !ok {
					_ = conn.WriteMessage(websocket.CloseMessage, []byte{})
					return
				}
				if err := conn.WriteMessage(websocket.TextMessage, msg); err != nil {
					return
				}
			case <-ping.C:
				_ = conn.SetWriteDeadline(time.Now().Add(8 * time.Second))
				if err := conn.WriteMessage(websocket.PingMessage, nil); err != nil {
					return
				}
			}
		}
	}()

	// Reader loop
	defer func() {
		if ownsInputGen {
			unregisterInputSession(myInputGen)
		}
		rs.mu.Lock()
		if _, exists := rs.clients[client]; exists {
			delete(rs.clients, client)
			close(client.send)
			if len(rs.clients) == 0 {
				clearLockedPointerDisplay()
			}
		}
		rs.mu.Unlock()
		// For USB-tunneled WS connections (ownsInputGen==false), usbDeviceSession owns the
		// shared inputGen lifecycle so closing/reconnecting WS never interrupts active lrmuxPointer drags.
		if ownsInputGen {
			releaseHeldPointerStateForSession(myInputGen)
		}
		_ = conn.Close()
		rs.syncRemoteClientCount()
	}()

	conn.SetReadLimit(65536)
	_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
	conn.SetPongHandler(func(string) error {
		_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
		return nil
	})

	for {
		_, payload, err := conn.ReadMessage()
		if err != nil {
			return
		}
		_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))

		var msg wsInbound
		if err := json.Unmarshal(payload, &msg); err != nil {
			continue
		}
		if msg.Move != nil {
			_, _ = rs.controller.Send(Command{Kind: "pointer-move", DX: msg.Move[0], DY: msg.Move[1], sessionGen: myInputGen})
			continue
		}
		if msg.Scroll != nil {
			_, _ = rs.controller.Send(Command{Kind: "pointer-scroll", DX: msg.Scroll[0], DY: msg.Scroll[1], sessionGen: myInputGen})
			continue
		}
		if msg.Type == "ping" {
			if data, err := json.Marshal(wsEnvelope{Type: "pong"}); err == nil {
				rs.sendToClient(client, data)
			}
			continue
		}
		if msg.Type == "command" && msg.Command != nil {
			cmd := *msg.Command
			cmd.sessionGen = myInputGen
			reqID := msg.RequestID
			if isFastCommand(cmd.Kind) {
				// Execute pointer/key commands immediately with zero overhead
				if _, err := rs.controller.Send(cmd); err != nil {
					rs.sendError(client, reqID, err.Error())
				}
			} else {
				// Run slower navigation/metadata commands without blocking subsequent pointer moves
				go func() {
					if _, err := rs.controller.Send(cmd); err != nil {
						rs.sendError(client, reqID, err.Error())
					}
				}()
			}
		}
	}
}

func (rs *RemoteServer) sendToClient(client *wsClient, data []byte) {
	rs.mu.RLock()
	_, alive := rs.clients[client]
	if alive {
		select {
		case client.send <- data:
		default:
		}
	}
	rs.mu.RUnlock()
}

func (rs *RemoteServer) sendError(client *wsClient, reqID, errMsg string) {
	data, err := json.Marshal(wsEnvelope{Type: "error", Error: errMsg, RequestID: reqID})
	if err != nil {
		return
	}
	rs.sendToClient(client, data)
}

type scoredAddress struct {
	url   string
	score int
}

// discoverPairingURLs ranks real Wi-Fi / Ethernet LAN interfaces above virtual tunnels/bridges.
func discoverPairingURLs(port, token string) []string {
	interfaces, err := net.Interfaces()
	if err != nil {
		return []string{}
	}

	var candidates []scoredAddress
	seen := make(map[string]bool)

	for _, iface := range interfaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		name := strings.ToLower(iface.Name)
		if isVirtualInterface(name) {
			continue
		}
		addrs, _ := iface.Addrs()
		for _, addr := range addrs {
			ip, _, err := net.ParseCIDR(addr.String())
			if err != nil {
				continue
			}
			v4 := ip.To4()
			// IsPrivate strictly allows RFC 1918 LAN addresses (10/8, 172.16/12, 192.168/16),
			// automatically excluding CGNAT 100.64.0.0/10 (Tailscale) and RFC 2544 198.18.0.0/15 (Surge/Clash Fake-IP).
			if v4 == nil || !v4.IsPrivate() || v4.IsLinkLocalUnicast() {
				continue
			}
			ipStr := v4.String()
			if seen[ipStr] {
				continue
			}
			seen[ipStr] = true

			score := 50
			switch {
			case name == "en0":
				score = 100
			case strings.HasPrefix(name, "en"):
				score = 90
			case strings.HasPrefix(name, "eth") || strings.HasPrefix(name, "wlan"):
				score = 80
			}
			if strings.HasPrefix(ipStr, "192.168.") {
				score += 10
			} else if strings.HasPrefix(ipStr, "10.") {
				score += 5
			}

			candidates = append(candidates, scoredAddress{
				url:   "http://" + net.JoinHostPort(ipStr, port) + "/remote#" + token,
				score: score,
			})
		}
	}

	sort.Slice(candidates, func(i, j int) bool {
		if candidates[i].score != candidates[j].score {
			return candidates[i].score > candidates[j].score
		}
		return candidates[i].url < candidates[j].url
	})

	urls := make([]string, 0, len(candidates)+1)
	for _, c := range candidates {
		urls = append(urls, c.url)
	}

	// Offer mDNS .local URL as an extra resilient fallback when DHCP changes IP
	if host, err := os.Hostname(); err == nil && host != "" {
		cleanHost := strings.TrimSuffix(host, ".local")
		if cleanHost != "" && !strings.ContainsAny(cleanHost, " /:\\") && len(urls) > 0 {
			localURL := "http://" + net.JoinHostPort(cleanHost+".local", port) + "/remote#" + token
			urls = append(urls, localURL)
		}
	}
	return urls
}

func isVirtualInterface(name string) bool {
	prefixes := []string{"utun", "awdl", "llw", "bridge", "docker", "veth", "anpi", "ap", "lo", "gif", "stf", "vmnet", "feth", "tailscale", "wg"}
	for _, p := range prefixes {
		if strings.HasPrefix(name, p) {
			return true
		}
	}
	return false
}

func writeJSON(w http.ResponseWriter, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(value)
}

// inputSessionRegistry assigns strictly monotonic session IDs to active WS and USB remote clients
// and maps LAN peer IPs to their newest active session so stateless UDP pointer packets are
// attributed to the right client on disconnect.
type tunnelBinding struct {
	gen   uint64
	token uint64
}

var inputSessionRegistry struct {
	mu              sync.Mutex
	nextGen         uint64
	nextTunnelToken uint64
	allActive       map[uint64]string        // gen -> normalized peer IP ("" for non-IP transports like USB)
	byPeer          map[string][]uint64      // normalized peer IP -> active gens oldest..newest
	tunnelAddrs     map[string]tunnelBinding // exact local loopback host:port dialed by USB tunnel -> usb inputGen
}

func bindTunnelAddrToInputSession(localAddr string, gen uint64) uint64 {
	if localAddr == "" || gen == 0 {
		return 0
	}
	inputSessionRegistry.mu.Lock()
	if inputSessionRegistry.tunnelAddrs == nil {
		inputSessionRegistry.tunnelAddrs = make(map[string]tunnelBinding)
	}
	inputSessionRegistry.nextTunnelToken++
	tok := inputSessionRegistry.nextTunnelToken
	inputSessionRegistry.tunnelAddrs[localAddr] = tunnelBinding{gen: gen, token: tok}
	inputSessionRegistry.mu.Unlock()
	return tok
}

func unbindTunnelAddr(localAddr string, token uint64) {
	if localAddr == "" {
		return
	}
	// Production http.Server.ConnState removes this entry immediately on StateClosed.
	// Keep a 35s (> ReadTimeout 30s) safety fallback keyed by unique binding token so a reused
	// ephemeral port on the same USB session is never unbound by an older timer.
	time.AfterFunc(35*time.Second, func() {
		inputSessionRegistry.mu.Lock()
		if cur, ok := inputSessionRegistry.tunnelAddrs[localAddr]; ok && (token == 0 || cur.token == token) {
			delete(inputSessionRegistry.tunnelAddrs, localAddr)
		}
		inputSessionRegistry.mu.Unlock()
	})
}

func unbindTunnelAddrNow(localAddr string) {
	if localAddr == "" {
		return
	}
	inputSessionRegistry.mu.Lock()
	delete(inputSessionRegistry.tunnelAddrs, localAddr)
	inputSessionRegistry.mu.Unlock()
}

func lookupInputSessionByTunnelAddr(remoteAddr string) (uint64, bool) {
	if remoteAddr == "" {
		return 0, false
	}
	inputSessionRegistry.mu.Lock()
	binding, isTunnel := inputSessionRegistry.tunnelAddrs[remoteAddr]
	gen := binding.gen
	if isTunnel && gen != 0 {
		if _, alive := inputSessionRegistry.allActive[gen]; !alive {
			gen = 0
		}
	}
	inputSessionRegistry.mu.Unlock()
	return gen, isTunnel
}

func normalizePeerIP(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	if host, _, err := net.SplitHostPort(raw); err == nil {
		raw = host
	}
	if addr, err := netip.ParseAddr(raw); err == nil {
		return addr.Unmap().String()
	}
	return ""
}

func nextInputSessionGen() uint64 {
	inputSessionRegistry.mu.Lock()
	inputSessionRegistry.nextGen++
	gen := inputSessionRegistry.nextGen
	inputSessionRegistry.mu.Unlock()
	return gen
}

func registerInputSession(remoteAddr string) uint64 {
	normIP := normalizePeerIP(remoteAddr)
	inputSessionRegistry.mu.Lock()
	inputSessionRegistry.nextGen++
	gen := inputSessionRegistry.nextGen
	if inputSessionRegistry.allActive == nil {
		inputSessionRegistry.allActive = make(map[uint64]string)
	}
	inputSessionRegistry.allActive[gen] = normIP
	if normIP != "" {
		if inputSessionRegistry.byPeer == nil {
			inputSessionRegistry.byPeer = make(map[string][]uint64)
		}
		inputSessionRegistry.byPeer[normIP] = append(inputSessionRegistry.byPeer[normIP], gen)
	}
	inputSessionRegistry.mu.Unlock()
	return gen
}

func unregisterInputSession(gen uint64) int {
	if gen == 0 {
		return activeInputSessionCount()
	}
	inputSessionRegistry.mu.Lock()
	if normIP, ok := inputSessionRegistry.allActive[gen]; ok {
		delete(inputSessionRegistry.allActive, gen)
		if normIP != "" {
			gens := inputSessionRegistry.byPeer[normIP]
			for i, g := range gens {
				if g == gen {
					gens = append(gens[:i], gens[i+1:]...)
					break
				}
			}
			if len(gens) == 0 {
				delete(inputSessionRegistry.byPeer, normIP)
			} else {
				inputSessionRegistry.byPeer[normIP] = gens
			}
		}
	}
	remaining := len(inputSessionRegistry.allActive)
	inputSessionRegistry.mu.Unlock()
	return remaining
}

func isInputSessionActive(gen uint64) bool {
	if gen == 0 {
		return false
	}
	inputSessionRegistry.mu.Lock()
	_, ok := inputSessionRegistry.allActive[gen]
	inputSessionRegistry.mu.Unlock()
	return ok
}

// isNewerSessionFromSamePeer returns true when candidateGen is a newer active session
// sharing the exact same non-empty remote IP as ownerGen (e.g., same phone reconnecting
// over Wi-Fi while a UDP drag-end arrives during the brief WS overlap).
func isNewerSessionFromSamePeer(ownerGen, candidateGen uint64) bool {
	if ownerGen == 0 || candidateGen <= ownerGen {
		return false
	}
	inputSessionRegistry.mu.Lock()
	defer inputSessionRegistry.mu.Unlock()
	ownerIP, ok1 := inputSessionRegistry.allActive[ownerGen]
	candIP, ok2 := inputSessionRegistry.allActive[candidateGen]
	return ok1 && ok2 && ownerIP != "" && ownerIP == candIP
}

func activeInputSessionCount() int {
	inputSessionRegistry.mu.Lock()
	n := len(inputSessionRegistry.allActive)
	inputSessionRegistry.mu.Unlock()
	return n
}

func lookupInputSessionGenByPeer(peerAddr string) uint64 {
	normIP := normalizePeerIP(peerAddr)
	if normIP == "" {
		return 0
	}
	inputSessionRegistry.mu.Lock()
	defer inputSessionRegistry.mu.Unlock()
	if gens := inputSessionRegistry.byPeer[normIP]; len(gens) > 0 {
		return gens[len(gens)-1]
	}
	return 0
}

// shouldReleaseOnDisconnect returns true iff state owned by ownerGen should be cleaned up
// when sessionGen disconnects. sessionGen==0 forces unconditional cleanup; otherwise only
// exact ownership matches (or unattributed ownerGen==0 once zero active sessions remain).
func shouldReleaseOnDisconnect(ownerGen, sessionGen uint64) bool {
	if sessionGen == 0 {
		return true
	}
	if ownerGen == sessionGen {
		return true
	}
	return ownerGen == 0 && activeInputSessionCount() == 0
}
