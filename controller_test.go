package main

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"math"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"testing/fstest"
	"time"

	"github.com/egoist/mygo"
	"github.com/gorilla/websocket"
)

func newTestController(t *testing.T) *Controller {
	t.Helper()
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	return newController(cfgPath)
}

func TestNavigationAndBackgroundLifecycle(t *testing.T) {
	c := newTestController(t)
	var opened string
	c.execute = func(cmd Command, state State) error {
		if cmd.Kind == "open" || cmd.Kind == "search" {
			opened = targetURL(cmd, state)
		}
		return nil
	}

	steps := []struct {
		cmd      Command
		selected int
		screen   string
		hidden   bool
	}{
		{Command{Kind: "left"}, 3, "home", false},
		{Command{Kind: "right"}, 0, "home", false},
		{Command{Kind: "right"}, 1, "home", false},
		{Command{Kind: "select"}, 1, "site", false},
		{Command{Kind: "hide"}, 1, "site", true},
		{Command{Kind: "wake"}, 1, "site", false},
		{Command{Kind: "home"}, 1, "home", false},
	}

	for _, step := range steps {
		state, err := c.Send(step.cmd)
		if err != nil {
			t.Fatalf("%+v failed: %v", step.cmd, err)
		}
		if state.Selected != step.selected || state.Screen != step.screen || state.Hidden != step.hidden {
			t.Fatalf("%+v: got selected=%d screen=%s hidden=%v", step.cmd, state.Selected, state.Screen, state.Hidden)
		}
	}

	if opened != "https://www.youtube.com/" {
		t.Fatalf("expected youtube URL, got %q", opened)
	}

	state, err := c.Send(Command{Kind: "search", Value: "猫 & dog"})
	if err != nil || state.Screen != "site" || !strings.HasSuffix(opened, "%E7%8C%AB+%26+dog") {
		t.Fatalf("search failed: url=%q err=%v", opened, err)
	}

	if _, err := c.Send(Command{Kind: "browser"}); err != nil {
		t.Fatalf("browser failed: %v", err)
	}
	if _, err := c.Send(Command{Kind: "play"}); err != nil {
		t.Fatalf("external Chrome mode should allow playback control: %v", err)
	}
}

func TestCustomSourcesCRUDAndPersistence(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	c := newController(cfgPath)

	// Add 7movies.ws without scheme and a LAN Emby server
	state, err := c.Send(Command{
		Kind: "source-add",
		Source: &Source{
			Name: "7movies",
			URL:  "7movies.ws",
			Color: "#a855f7",
		},
	})
	if err != nil {
		t.Fatalf("add 7movies failed: %v", err)
	}
	if len(state.Sources) != 5 {
		t.Fatalf("expected 5 sources, got %d", len(state.Sources))
	}
	added := state.Sources[4]
	if added.URL != "https://7movies.ws/" || added.Color != "#a855f7" {
		t.Fatalf("unexpected normalized source: %+v", added)
	}

	state, err = c.Send(Command{
		Kind: "source-add",
		Source: &Source{
			Name: "客厅 Emby",
			URL:  "http://192.168.1.50:8096",
		},
	})
	if err != nil {
		t.Fatalf("add LAN Emby failed: %v", err)
	}
	if len(state.Sources) != 6 {
		t.Fatalf("expected 6 sources, got %d", len(state.Sources))
	}

	// Update custom source
	updated := added
	updated.Name = "7movies 影院"
	state, err = c.Send(Command{Kind: "source-update", Source: &updated})
	if err != nil || state.Sources[4].Name != "7movies 影院" {
		t.Fatalf("update failed: err=%v sources=%+v", err, state.Sources)
	}

	// Reorder: move 7movies to front
	order := []string{added.ID}
	for _, s := range state.Sources {
		if s.ID != added.ID {
			order = append(order, s.ID)
		}
	}
	state, err = c.Send(Command{Kind: "source-reorder", Order: order})
	if err != nil || state.Sources[0].ID != added.ID {
		t.Fatalf("reorder failed: err=%v first=%s", err, state.Sources[0].ID)
	}

	// Reload from disk and verify persistence (including token)
	tokenBefore := c.Token()
	reloaded := newController(cfgPath)
	snap := reloaded.Snapshot()
	if len(snap.Sources) != 6 || snap.Sources[0].Name != "7movies 影院" {
		t.Fatalf("reloaded sources mismatch: %+v", snap.Sources)
	}
	if reloaded.Token() != tokenBefore {
		t.Fatalf("token not persisted across reload")
	}

	// Delete custom source
	state, err = reloaded.Send(Command{Kind: "source-delete", Value: added.ID})
	if err != nil || len(state.Sources) != 5 {
		t.Fatalf("delete failed: err=%v len=%d", err, len(state.Sources))
	}
}

func TestAllowedSiteURLBoundary(t *testing.T) {
	allowed := []string{
		"https://www.bilibili.com/",
		"https://7movies.ws/",
		"http://192.168.1.100:8096/web/index.html",
		"http://nas.local:32400/",
	}
	for _, u := range allowed {
		if !allowedSiteURL(u, remoteServerPort) {
			t.Errorf("expected URL to be allowed: %s", u)
		}
	}

	blocked := []string{
		"mygo://localhost/",
		"file:///etc/passwd",
		"javascript:alert(1)",
		"about:blank",
		"http://localhost:47831/remote",
		"http://127.0.0.1:47831/api/state",
		"http://192.168.1.5:47831/remote",
		"http://0.0.0.0:8080/",
	}
	for _, u := range blocked {
		if allowedSiteURL(u, remoteServerPort) {
			t.Errorf("expected URL to be blocked: %s", u)
		}
	}
}

func TestFastPointerAndHiddenGuard(t *testing.T) {
	c := newTestController(t)
	var received Command
	c.fastExecute = func(cmd Command, state State) error {
		received = cmd
		return nil
	}

	for _, cmd := range []Command{
		{Kind: "pointer-move", DX: 24, DY: -12},
		{Kind: "pointer-click", Value: "double"},
		{Kind: "pointer-scroll", DY: 180},
		{Kind: "key", Value: "escape"},
	} {
		state, err := c.Send(cmd)
		if err != nil || state.Revision != 0 || received.Kind != cmd.Kind {
			t.Fatalf("fast command %+v failed: rev=%d err=%v", cmd, state.Revision, err)
		}
	}

	// Background/hidden mode still allows controlling the Mac desktop pointer, drag, and click!
	if _, err := c.Send(Command{Kind: "hide"}); err != nil {
		t.Fatal(err)
	}
	for _, cmd := range []Command{
		{Kind: "pointer-move", DX: 10, DY: 5},
		{Kind: "pointer-drag-start"},
		{Kind: "pointer-move", DX: 40, DY: 0},
		{Kind: "pointer-drag-end"},
		{Kind: "pointer-click", Value: "double"},
	} {
		if _, err := c.Send(cmd); err != nil {
			t.Fatalf("expected %+v to work while TV is hidden in background: %v", cmd, err)
		}
	}
}

func TestRemoteRESTAndWebSocket(t *testing.T) {
	c := newTestController(t)
	rs := &RemoteServer{
		controller: c,
		files:      fstest.MapFS{"index.html": {Data: []byte("<html>remote</html>")}},
		token:      "test-secret-token",
		clients:    make(map[*wsClient]struct{}),
	}
	rs.unsub = c.Subscribe(func(state State) {
		rs.broadcast(wsEnvelope{Type: "state", State: &state})
	})
	defer rs.Close()

	srv := httptest.NewServer(rs.handler())
	defer srv.Close()

	// Unauthorized REST check
	resp, err := http.Get(srv.URL + "/api/state")
	if err != nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got %v %v", resp, err)
	}
	resp.Body.Close()

	// Authorized WebSocket check
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws?token=test-secret-token"
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("ws dial failed: %v", err)
	}
	defer conn.Close()

	_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	var env wsEnvelope
	if err := conn.ReadJSON(&env); err != nil {
		t.Fatalf("read initial ws state failed: %v", err)
	}
	if env.Type != "state" || env.State == nil || len(env.State.Sources) != 4 {
		t.Fatalf("unexpected initial ws envelope: %+v", env)
	}

	// Send command over WebSocket and verify controller updates
	if err := conn.WriteJSON(wsInbound{
		Type:    "command",
		Command: &Command{Kind: "open", Value: "youtube"},
	}); err != nil {
		t.Fatalf("ws send command failed: %v", err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if c.Snapshot().ActiveSourceID == "youtube" {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("expected youtube active via WS, got %+v", c.Snapshot())
}

func TestConcurrentNavigation(t *testing.T) {
	c := newTestController(t)
	var wg sync.WaitGroup
	for range 100 {
		wg.Go(func() {
			_, _ = c.Send(Command{Kind: "right"})
			_ = c.Snapshot()
		})
	}
	wg.Wait()
	if c.Snapshot().Revision != 100 {
		t.Fatalf("expected revision 100, got %d", c.Snapshot().Revision)
	}
}

func TestUDPPointerBinaryProtocol(t *testing.T) {
	c := newTestController(t)
	if !c.Snapshot().ExtendedMouseButtons {
		t.Fatal("expected server State.ExtendedMouseButtons to advertise true")
	}
	var mu sync.Mutex
	var got []Command
	c.fastExecute = func(cmd Command, state State) error {
		mu.Lock()
		got = append(got, cmd)
		mu.Unlock()
		return nil
	}

	addr, err := net.ResolveUDPAddr("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	conn, err := net.ListenUDP("udp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	srv := &UDPPointerServer{
		controller: c,
		conn:       conn,
		tokenTag:   tokenTag8("secret-token"),
	}
	go srv.serve()
	defer srv.Close()

	client, err := net.DialUDP("udp4", nil, conn.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	makePkt := func(tok string, op byte, v1, v2 float32) []byte {
		pkt := make([]byte, 17)
		tag := tokenTag8(tok)
		copy(pkt[:8], tag[:])
		pkt[8] = op
		binary.BigEndian.PutUint32(pkt[9:13], math.Float32bits(v1))
		binary.BigEndian.PutUint32(pkt[13:17], math.Float32bits(v2))
		return pkt
	}

	// Wrong-token PING must NOT receive a PONG
	wrongPing := makePkt("wrong-token", 0, 1.25, 2.5)
	_, _ = client.Write(wrongPing)
	_ = client.SetReadDeadline(time.Now().Add(120 * time.Millisecond))
	pongBuf := make([]byte, 32)
	if n, err := client.Read(pongBuf); err == nil && n > 0 {
		t.Fatalf("expected no PONG for wrong token, got %d bytes", n)
	}

	// Authenticated PING (opcode 0) MUST echo exact 17-byte PONG without dispatching a command
	validPing := makePkt("secret-token", 0, 42.0, 99.5)
	_, _ = client.Write(validPing)
	_ = client.SetReadDeadline(time.Now().Add(1 * time.Second))
	n, err := client.Read(pongBuf)
	if err != nil || n != 17 || string(pongBuf[:17]) != string(validPing) {
		t.Fatalf("expected exact 17-byte PONG echo, got n=%d err=%v", n, err)
	}

	// Wrong token must be ignored
	_, _ = client.Write(makePkt("wrong-token", 1, 99, 99))
	// Valid move + right/middle/back/forward clicks + sequenced & legacy pointer-abs hover
	_, _ = client.Write(makePkt("secret-token", 1, 12.5, -4.25))
	_, _ = client.Write(makePkt("secret-token", 3, 1, 0))
	_, _ = client.Write(makePkt("secret-token", 3, 3, 0))
	_, _ = client.Write(makePkt("secret-token", 3, 4, 0))
	_, _ = client.Write(makePkt("secret-token", 3, 5, 0))
	absSeqPkt := make([]byte, 21)
	copy(absSeqPkt[:17], makePkt("secret-token", 12, 320.5, 180.25))
	binary.BigEndian.PutUint32(absSeqPkt[17:21], 42)
	_, _ = client.Write(absSeqPkt)
	_, _ = client.Write(makePkt("secret-token", 12, 100.0, 200.0)) // legacy 17-byte packet (seq=0)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(got)
		mu.Unlock()
		if n >= 7 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(got) != 7 {
		t.Fatalf("expected 7 valid UDP commands, got %+v", got)
	}
	if got[0].Kind != "pointer-move" || got[0].DX != 12.5 || got[0].DY != -4.25 {
		t.Fatalf("unexpected move cmd: %+v", got[0])
	}
	if got[1].Kind != "pointer-click" || got[1].Value != "right" {
		t.Fatalf("unexpected right click cmd: %+v", got[1])
	}
	if got[2].Kind != "pointer-click" || got[2].Value != "middle" {
		t.Fatalf("unexpected middle click cmd: %+v", got[2])
	}
	if got[3].Kind != "pointer-click" || got[3].Value != "back" {
		t.Fatalf("unexpected back click cmd: %+v", got[3])
	}
	if got[4].Kind != "pointer-click" || got[4].Value != "forward" {
		t.Fatalf("unexpected forward click cmd: %+v", got[4])
	}
	if got[5].Kind != "pointer-abs" || got[5].Value != "move" || got[5].DX != 320.5 || got[5].DY != 180.25 || got[5].Seq != 42 {
		t.Fatalf("unexpected sequenced abs cmd: %+v", got[5])
	}
	if got[6].Kind != "pointer-abs" || got[6].Value != "move" || got[6].DX != 100.0 || got[6].DY != 200.0 || got[6].Seq != 0 {
		t.Fatalf("unexpected legacy abs cmd: %+v", got[6])
	}
}

func TestWallpapersAndCustomUpload(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	c := newController(cfgPath)

	snap := c.Snapshot()
	if snap.WallpaperID != "liftoff-sunset" {
		t.Fatalf("expected default wallpaper liftoff-sunset, got %q", snap.WallpaperID)
	}
	if len(snap.Wallpapers) != 7 {
		t.Fatalf("expected 7 builtin wallpapers, got %d", len(snap.Wallpapers))
	}

	// Minimal valid 1x1 PNG bytes
	pngBytes := []byte{
		0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
		0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
		0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
		0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
		0xDE,
	}
	dataURL := "data:image/png;base64," + base64.StdEncoding.EncodeToString(pngBytes)

	state, err := c.UploadWallpaper("我的星舰", dataURL)
	if err != nil {
		t.Fatalf("upload wallpaper failed: %v", err)
	}
	if len(state.Wallpapers) != 8 {
		t.Fatalf("expected 8 wallpapers after upload, got %d", len(state.Wallpapers))
	}
	custom := state.Wallpapers[7]
	if state.WallpaperID != custom.ID || custom.Builtin || custom.Name != "我的星舰" {
		t.Fatalf("unexpected custom wallpaper state: id=%s wp=%+v", state.WallpaperID, custom)
	}

	// Adjust dim to 0 (pure bright) and ensure 0 persists cleanly across reload
	state, err = c.Send(Command{Kind: "wallpaper-dim", Value: "0"})
	if err != nil || state.WallpaperDim != 0 {
		t.Fatalf("expected dim 0, got %d err=%v", state.WallpaperDim, err)
	}

	// Verify HTTP serving of custom wallpaper and path traversal rejection
	rs := &RemoteServer{controller: c, files: fstest.MapFS{}, token: c.Token()}
	h := rs.handler()

	req := httptest.NewRequest(http.MethodGet, custom.URL, nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "image/png" {
		t.Fatalf("custom wallpaper GET failed: code=%d ct=%q", rec.Code, rec.Header().Get("Content-Type"))
	}

	badReq := httptest.NewRequest(http.MethodGet, "/wallpapers-custom/..%2Fconfig.json", nil)
	badRec := httptest.NewRecorder()
	h.ServeHTTP(badRec, badReq)
	if badRec.Code != http.StatusNotFound {
		t.Fatalf("expected 404 for traversal filename, got %d", badRec.Code)
	}

	// Reload from disk and verify persistence
	reloaded := newController(cfgPath)
	rSnap := reloaded.Snapshot()
	if rSnap.WallpaperID != custom.ID || rSnap.WallpaperDim != 0 || len(rSnap.Wallpapers) != 8 {
		t.Fatalf("reloaded wallpaper mismatch: id=%s dim=%d len=%d", rSnap.WallpaperID, rSnap.WallpaperDim, len(rSnap.Wallpapers))
	}

	// Removing built-in wallpaper must fail
	if _, err := reloaded.Send(Command{Kind: "wallpaper-remove", Value: "liftoff-sunset"}); err == nil {
		t.Fatalf("expected error deleting builtin wallpaper")
	}

	// Removing active custom wallpaper deletes file and reverts to default
	fileOnDisk := filepath.Join(wallpaperDir(cfgPath), custom.Filename)
	state, err = reloaded.Send(Command{Kind: "wallpaper-remove", Value: custom.ID})
	if err != nil {
		t.Fatalf("remove custom wallpaper failed: %v", err)
	}
	if state.WallpaperID != "liftoff-sunset" || len(state.Wallpapers) != 7 {
		t.Fatalf("unexpected state after remove: id=%s len=%d", state.WallpaperID, len(state.Wallpapers))
	}
	if _, err := os.Stat(fileOnDisk); !os.IsNotExist(err) {
		t.Fatalf("expected custom wallpaper file removed from disk, stat err=%v", err)
	}
}

func TestPointerSmoothAndDisplayLockPersistence(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	c := newController(cfgPath)

	// Default pointer smooth mode is "auto"
	if got := c.Snapshot().PointerSmooth; got != "auto" {
		t.Fatalf("expected default pointerSmooth=auto, got %q", got)
	}

	// Switch to "off", verify persistence across reload
	st, err := c.Send(Command{Kind: "pointer-smooth", Value: "off"})
	if err != nil || st.PointerSmooth != "off" {
		t.Fatalf("pointer-smooth off failed: state=%q err=%v", st.PointerSmooth, err)
	}
	reloaded := newController(cfgPath)
	if got := reloaded.Snapshot().PointerSmooth; got != "off" {
		t.Fatalf("expected persisted pointerSmooth=off, got %q", got)
	}

	// Reset back to "auto" (invalid value falls back safely to "auto")
	st, err = reloaded.Send(Command{Kind: "pointer-smooth", Value: "invalid"})
	if err != nil || st.PointerSmooth != "auto" {
		t.Fatalf("expected fallback pointerSmooth=auto, got %q err=%v", st.PointerSmooth, err)
	}

	// Populate displays and select Display 2 -> persists BOTH displayId and displayLabel
	reloaded.UpdateRuntime(func(s *State) {
		s.Displays = []DisplayInfo{
			{ID: 1, Label: "Color LCD", Primary: true, Internal: true, Width: 1440, Height: 900},
			{ID: 2, Label: "External TV", Primary: false, Internal: false, Width: 1920, Height: 1080},
		}
	})
	if _, err := reloaded.Send(Command{Kind: "display-select", Value: "2"}); err != nil {
		t.Fatalf("display-select failed: %v", err)
	}
	reloaded2 := newController(cfgPath)
	prefID, prefLabel := reloaded2.PreferredDisplay()
	if prefID != 2 || prefLabel != "External TV" {
		t.Fatalf("expected persisted display (2, External TV), got (%d, %q)", prefID, prefLabel)
	}

	// Verify pickDisplay matches by label when HDMI replug changes CoreGraphics Display ID (2 -> 9)
	d := newDesktop(reloaded2)
	replugged := []mygo.Display{
		{ID: 1, Label: "Color LCD", Primary: true, Internal: true, Bounds: mygo.Rectangle{X: 0, Y: 0, Width: 1440, Height: 900}, WorkArea: mygo.Rectangle{X: 0, Y: 25, Width: 1440, Height: 875}},
		{ID: 9, Label: "External TV", Primary: false, Internal: false, Bounds: mygo.Rectangle{X: -274, Y: -1080, Width: 1920, Height: 1080}, WorkArea: mygo.Rectangle{X: -274, Y: -1055, Width: 1920, Height: 1055}},
	}
	picked := d.pickDisplay(replugged, prefID, prefLabel)
	if picked.ID != 9 {
		t.Fatalf("expected label fallback to pick replugged TV id=9, got id=%d (%s)", picked.ID, picked.Label)
	}

	// Verify insetRectForDisplay stays strictly inside negative-Y HDMI TV WorkArea (never touching Display 1!)
	inset := insetRectForDisplay(picked)
	if !rectCenterInside(inset, picked.Bounds) {
		t.Fatalf("inset %+v center not inside TV bounds %+v", inset, picked.Bounds)
	}
	if inset.Y < picked.WorkArea.Y || inset.Y+inset.Height > picked.WorkArea.Y+picked.WorkArea.Height {
		t.Fatalf("inset %+v exceeds TV WorkArea %+v", inset, picked.WorkArea)
	}
	if inset.Y+inset.Height >= 0 {
		t.Fatalf("inset %+v overlaps primary display Y>=0!", inset)
	}

	// Verify pickDisplay NEVER selects transient "Lounge Virtual Display" when auto-picking external TV
	withVirtualOnly := []mygo.Display{
		{ID: 1, Label: "Color LCD", Primary: true, Internal: true, Bounds: mygo.Rectangle{X: 0, Y: 0, Width: 1440, Height: 900}},
		{ID: 5, Label: "Lounge Virtual Display", Primary: false, Internal: false, Bounds: mygo.Rectangle{X: -540, Y: 0, Width: 540, Height: 1080}},
	}
	pickedAuto := d.pickDisplay(withVirtualOnly, 0, "")
	if pickedAuto.ID != 1 {
		t.Fatalf("expected auto pickDisplay to ignore Lounge Virtual Display and pick built-in id=1, got id=%d (%s)", pickedAuto.ID, pickedAuto.Label)
	}
}

func TestRunningAppsAndClipboardAPI(t *testing.T) {
	c := newTestController(t)
	rs := &RemoteServer{
		controller: c,
		files:      fstest.MapFS{},
		token:      "test-secret-token",
		clients:    make(map[*wsClient]struct{}),
	}
	h := rs.handler()

	// GET /api/apps must return 200 JSON with an apps array
	req := httptest.NewRequest(http.MethodGet, "/api/apps", nil)
	req.Header.Set("Authorization", "Bearer test-secret-token")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/apps returned %d: %s", rec.Code, rec.Body.String())
	}
	var appsResp struct {
		Apps []MacRunningApp `json:"apps"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &appsResp); err != nil {
		t.Fatalf("decode /api/apps failed: %v", err)
	}

	// Preserve user's real macOS clipboard while testing GET & POST /api/clipboard round-trip
	origClip := readSystemClipboardText()
	defer func() {
		if origClip != "" {
			_ = writeSystemClipboardText(origClip)
		}
	}()

	const testPayload = "Lounge-Clipboard-测试-2026"
	postReq := httptest.NewRequest(http.MethodPost, "/api/clipboard", strings.NewReader(`{"text":"`+testPayload+`"}`))
	postReq.Header.Set("Authorization", "Bearer test-secret-token")
	postRec := httptest.NewRecorder()
	h.ServeHTTP(postRec, postReq)
	if postRec.Code != http.StatusOK {
		t.Fatalf("POST /api/clipboard returned %d: %s", postRec.Code, postRec.Body.String())
	}

	getReq := httptest.NewRequest(http.MethodGet, "/api/clipboard", nil)
	getReq.Header.Set("Authorization", "Bearer test-secret-token")
	getRec := httptest.NewRecorder()
	h.ServeHTTP(getRec, getReq)
	if getRec.Code != http.StatusOK {
		t.Fatalf("GET /api/clipboard returned %d: %s", getRec.Code, getRec.Body.String())
	}
	var clipResp struct {
		Text string `json:"text"`
	}
	if err := json.Unmarshal(getRec.Body.Bytes(), &clipResp); err != nil {
		t.Fatalf("decode /api/clipboard failed: %v", err)
	}
	if clipResp.Text != testPayload {
		t.Fatalf("clipboard round-trip mismatch: got %q want %q", clipResp.Text, testPayload)
	}
}

func TestPointerDisplayLockClamping(t *testing.T) {
	builtIn := cgRect{Origin: cursorPoint{X: 0, Y: 0}, Size: cgSize{W: 1440, H: 900}}
	tvAbove := cgRect{Origin: cursorPoint{X: -274, Y: -1080}, Size: cgSize{W: 1920, H: 1080}}

	// Cursor currently on overhead HDMI TV must be detected as outside Built-in display
	onTV := cursorPoint{X: -274, Y: -113}
	if pointInsideRect(onTV, builtIn) {
		t.Fatalf("expected HDMI TV point %+v to be outside built-in rect %+v", onTV, builtIn)
	}
	if !pointInsideRect(onTV, tvAbove) {
		t.Fatalf("expected HDMI TV point %+v to be inside TV rect %+v", onTV, tvAbove)
	}

	// Swiping upward past y=0 while locked to Built-in display MUST clamp strictly inside Built-in (y >= 0),
	// never leaking across y=0 onto the overhead HDMI TV!
	clampedUp := clampPointToRect(cursorPoint{X: 720, Y: -200}, builtIn)
	if clampedUp.Y < 0 || !pointInsideRect(clampedUp, builtIn) {
		t.Fatalf("expected upward swipe clamped strictly inside built-in display, got %+v", clampedUp)
	}

	// Swiping downward past y=0 while locked to overhead HDMI TV MUST clamp strictly inside HDMI TV (y <= -1)!
	clampedDown := clampPointToRect(cursorPoint{X: 686, Y: 300}, tvAbove)
	if clampedDown.Y >= 0 || !pointInsideRect(clampedDown, tvAbove) {
		t.Fatalf("expected downward swipe clamped strictly inside TV display, got %+v", clampedDown)
	}
}

func TestPointerSummonDockIsFastCommand(t *testing.T) {
	if !isFastCommand("pointer-summon-dock") {
		t.Fatalf("expected pointer-summon-dock to be dispatched as a fast command")
	}
	if !isFastCommand("window-layout") {
		t.Fatalf("expected window-layout to be dispatched as a fast command")
	}
}

func TestHeadlessModeAndHideDockPersistence(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	c := newController(cfgPath)

	snap := c.Snapshot()
	if snap.HeadlessMode || snap.HideDockIcon || snap.Hidden {
		t.Fatalf("expected defaults headless=false hideDock=false hidden=false, got %+v", snap)
	}

	// Enabling headless mode from Settings modal (keep-window) preserves visibility until closed.
	st, err := c.Send(Command{Kind: "headless-mode", Value: "true", Target: "keep-window"})
	if err != nil || !st.HeadlessMode || st.Hidden {
		t.Fatalf("headless-mode keep-window failed: headless=%v hidden=%v err=%v", st.HeadlessMode, st.Hidden, err)
	}

	// Enabling headless mode normally immediately hides the TV window and clears InVideoFullscreen.
	c.UpdateRuntime(func(s *State) { s.InVideoFullscreen = true })
	st, err = c.Send(Command{Kind: "headless-mode", Value: "true"})
	if err != nil || !st.HeadlessMode || !st.Hidden || st.InVideoFullscreen {
		t.Fatalf("headless-mode enable failed: headless=%v hidden=%v inVideoFS=%v err=%v",
			st.HeadlessMode, st.Hidden, st.InVideoFullscreen, err)
	}

	// Opening setup window serializes cleanly through Controller.Send without disabling headlessMode.
	st, err = c.Send(Command{Kind: "open-setup", Value: "pair"})
	if err != nil || !st.HeadlessMode || st.Hidden || st.Screen != "home" || st.InVideoFullscreen {
		t.Fatalf("open-setup failed: headless=%v hidden=%v screen=%q inVideoFS=%v err=%v",
			st.HeadlessMode, st.Hidden, st.Screen, st.InVideoFullscreen, err)
	}
	st, err = c.Send(Command{Kind: "hide"})
	if err != nil || !st.Hidden || !st.HeadlessMode {
		t.Fatalf("hide after open-setup failed: hidden=%v headless=%v err=%v", st.Hidden, st.HeadlessMode, err)
	}

	// Stray "home" command while headless & hidden must NOT wake the TV window.
	st, err = c.Send(Command{Kind: "home"})
	if err != nil || !st.Hidden || !st.HeadlessMode {
		t.Fatalf("expected home while headless to keep hidden=true, got hidden=%v headless=%v err=%v", st.Hidden, st.HeadlessMode, err)
	}

	// Toggle Dock icon hiding independently.
	st, err = c.Send(Command{Kind: "hide-dock", Value: "true"})
	if err != nil || !st.HideDockIcon || !st.HeadlessMode {
		t.Fatalf("hide-dock enable failed: hideDock=%v headless=%v err=%v", st.HideDockIcon, st.HeadlessMode, err)
	}

	// Reload from disk: headlessMode starts Hidden=true and preserves hideDockIcon=true.
	reloaded := newController(cfgPath)
	rSnap := reloaded.Snapshot()
	if !rSnap.HeadlessMode || !rSnap.HideDockIcon || !rSnap.Hidden {
		t.Fatalf("expected reloaded headless=true hideDock=true hidden=true, got headless=%v hideDock=%v hidden=%v",
			rSnap.HeadlessMode, rSnap.HideDockIcon, rSnap.Hidden)
	}

	// Fast path must propagate headlessMode without allocations.
	var fastSeen State
	reloaded.fastExecute = func(cmd Command, state State) error {
		fastSeen = state
		return nil
	}
	if _, err := reloaded.Send(Command{Kind: "pointer-start"}); err != nil {
		t.Fatalf("pointer-start failed: %v", err)
	}
	if !fastSeen.HeadlessMode || !fastSeen.Hidden {
		t.Fatalf("expected fastExecute to see headless=true hidden=true, got %+v", fastSeen)
	}

	// Disabling both flags persists cleanly across reload.
	if _, err := reloaded.Send(Command{Kind: "headless-mode", Value: "false"}); err != nil {
		t.Fatalf("headless-mode disable failed: %v", err)
	}
	if _, err := reloaded.Send(Command{Kind: "hide-dock", Value: "false"}); err != nil {
		t.Fatalf("hide-dock disable failed: %v", err)
	}
	reloaded2 := newController(cfgPath)
	r2 := reloaded2.Snapshot()
	if r2.HeadlessMode || r2.HideDockIcon || r2.Hidden {
		t.Fatalf("expected reloaded2 all false, got headless=%v hideDock=%v hidden=%v",
			r2.HeadlessMode, r2.HideDockIcon, r2.Hidden)
	}
}
