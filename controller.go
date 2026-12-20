package main

import (
	"context"
	"errors"
	"fmt"
	"math"
	"net"
	"net/url"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

const remoteServerPort = 47831

// TabInfo describes a kept-alive website tab inside the TV window.
type TabInfo struct {
	SourceID  string `json:"sourceId"`
	Name      string `json:"name"`
	Title     string `json:"title"`
	URL       string `json:"url"`
	Color     string `json:"color"`
	Icon      string `json:"icon"`
	CanGoBack bool   `json:"canGoBack"`
	Audible   bool   `json:"audible"`
	Loading   bool   `json:"loading"`
}

// DisplayInfo describes a connected monitor or external TV.
type DisplayInfo struct {
	ID       int64  `json:"id"`
	Label    string `json:"label"`
	Primary  bool   `json:"primary"`
	Internal bool   `json:"internal"`
	Width    int    `json:"width"`
	Height   int    `json:"height"`
}

// State is the complete synchronized snapshot shared between TV UI and phone remotes.
type State struct {
	Sources           []Source      `json:"sources"`
	Presets           []Source      `json:"presets"`
	Selected          int           `json:"selected"`
	Screen            string        `json:"screen"` // "home" | "site" | "external"
	ActiveSourceID    string        `json:"activeSourceId"`
	OpenTabs          []TabInfo     `json:"openTabs"`
	CurrentTitle      string        `json:"currentTitle"`
	CurrentURL        string        `json:"currentUrl"`
	CanGoBack         bool          `json:"canGoBack"`
	InVideoFullscreen bool          `json:"inVideoFullscreen"`
	VideoCurrentTime  float64       `json:"videoCurrentTime"`
	VideoDuration     float64       `json:"videoDuration"`
	Hidden            bool          `json:"hidden"`
	HeadlessMode      bool          `json:"headlessMode"`
	HideDockIcon      bool          `json:"hideDockIcon"`
	ScreenLocked      bool          `json:"screenLocked"`
	ClamshellClosed   bool          `json:"clamshellClosed"`
	FullScreen        bool          `json:"fullScreen"`
	Volume            int           `json:"volume"`
	Muted             bool          `json:"muted"`
	Displays          []DisplayInfo `json:"displays"`
	DisplayID         int64         `json:"displayId"`
	PointerSmooth     string        `json:"pointerSmooth"`
	KeepAwake         bool          `json:"keepAwake"`
	WallpaperID       string        `json:"wallpaperId"`
	WallpaperDim      int           `json:"wallpaperDim"`
	Wallpapers        []Wallpaper   `json:"wallpapers"`
	RemoteClients        int           `json:"remoteClients"`
	PointerReady         bool          `json:"pointerReady"`
	ExtendedMouseButtons bool          `json:"extendedMouseButtons,omitempty"`
	ScreenRecordingReady bool          `json:"screenRecordingReady"`
	ScreenSharingReady   bool          `json:"screenSharingReady"`
	HostName             string        `json:"hostName"`
	MacUsername          string        `json:"macUsername"`
	Revision             int           `json:"revision"`
}

func detectHostIdentity() (string, string) {
	host, _ := os.Hostname()
	host = strings.TrimSuffix(strings.TrimSpace(host), ".local")
	if host == "" {
		host = "Mac"
	}
	uname := ""
	if u, err := user.Current(); err == nil && u != nil {
		uname = strings.TrimSpace(u.Username)
	}
	return host, uname
}

func screenSharingPortReady() bool {
	c, err := net.DialTimeout("tcp", "127.0.0.1:5900", 120*time.Millisecond)
	if err != nil {
		return false
	}
	_ = c.Close()
	return true
}

// Command is an action issued by either the TV UI, keyboard shortcut, tray menu, or phone remote.
type Command struct {
	Kind       string   `json:"kind"`
	Value      string   `json:"value"`
	DX         float64  `json:"dx,omitempty"`
	DY         float64  `json:"dy,omitempty"`
	Target     string   `json:"target,omitempty"`
	Submit     bool     `json:"submit,omitempty"`
	Source     *Source  `json:"source,omitempty"`
	Order      []string `json:"order,omitempty"`
	Seq        uint32   `json:"seq,omitempty"`
	sessionGen uint64
}

// TextTarget describes the currently focused text input inside an external webpage.
type TextTarget struct {
	ID        string `json:"id"`
	Label     string `json:"label"`
	Value     string `json:"value"`
	Password  bool   `json:"password"`
	Multiline bool   `json:"multiline"`
}

// Interaction holds live interaction probe details for the phone remote.
type Interaction struct {
	Input        *TextTarget `json:"input"`
	PointerReady bool        `json:"pointerReady"`
}

// Controller coordinates app state, persistence, and execution hooks.
// High-frequency pointer/key commands bypass navMu so polling or navigation never stutters the cursor.
type Controller struct {
	navMu    sync.Mutex
	mu       sync.RWMutex
	cfgPath  string
	cfg      AppConfig
	state    State
	watchers map[int]func(State)
	nextSub  int

	execute     func(Command, State) error
	fastExecute func(Command, State) error
	interaction func() Interaction
	onToken     func(string)
}

func newController(cfgPath string) *Controller {
	cfg := loadConfig(cfgPath)
	vol, muted := getSystemVolume()
	wallpapers := mergeWallpapers(cfg.CustomWallpapers, cfgPath)
	wallpaperID := cfg.WallpaperID
	if !hasWallpaperID(wallpapers, wallpaperID) {
		wallpaperID = defaultWallpaperID
	}
	wallpaperDim := defaultWallpaperDim
	if cfg.WallpaperDim != nil {
		wallpaperDim = clampWallpaperDim(*cfg.WallpaperDim)
	}
	hostName, macUser := detectHostIdentity()
	smoothMode := setPointerSmoothMode(cfg.PointerSmooth)
	return &Controller{
		cfgPath:  cfgPath,
		cfg:      cfg,
		watchers: make(map[int]func(State)),
		state: State{
			Sources:              append([]Source(nil), cfg.Sources...),
			Presets:              presetCatalog(),
			Selected:             0,
			Screen:               "home",
			Hidden:               cfg.HeadlessMode,
			HeadlessMode:         cfg.HeadlessMode,
			HideDockIcon:         cfg.HideDockIcon,
			OpenTabs:             []TabInfo{},
			Displays:             []DisplayInfo{},
			DisplayID:            cfg.DisplayID,
			PointerSmooth:        smoothMode,
			KeepAwake:            cfg.KeepAwake,
			WallpaperID:          wallpaperID,
			WallpaperDim:         wallpaperDim,
			Wallpapers:           wallpapers,
			Volume:               vol,
			Muted:                muted,
			PointerReady:         pointerPermission(),
			ExtendedMouseButtons: true,
			ScreenRecordingReady: screenRecordingGranted(),
			ScreenSharingReady:   screenSharingPortReady(),
			HostName:             hostName,
			MacUsername:          macUser,
		},
	}
}

func (c *Controller) Token() string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.cfg.Token
}

func (c *Controller) PreferredDisplay() (int64, string) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.cfg.DisplayID, c.cfg.DisplayLabel
}

func (c *Controller) SetDisplayLabel(label string) {
	trimmed := strings.TrimSpace(label)
	c.mu.Lock()
	if c.cfg.DisplayLabel != trimmed {
		c.cfg.DisplayLabel = trimmed
		_ = saveConfig(c.cfgPath, c.cfg)
	}
	c.mu.Unlock()
}

func (c *Controller) Subscribe(fn func(State)) func() {
	c.mu.Lock()
	id := c.nextSub
	c.nextSub++
	c.watchers[id] = fn
	c.mu.Unlock()
	return func() {
		c.mu.Lock()
		delete(c.watchers, id)
		c.mu.Unlock()
	}
}

func (c *Controller) notify(s State) {
	c.mu.RLock()
	subs := make([]func(State), 0, len(c.watchers))
	for _, fn := range c.watchers {
		subs = append(subs, fn)
	}
	c.mu.RUnlock()
	for _, fn := range subs {
		fn(s)
	}
}

func (c *Controller) Snapshot() State {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return cloneState(c.state)
}

func cloneState(s State) State {
	sources := make([]Source, len(s.Sources))
	copy(sources, s.Sources)
	presets := make([]Source, len(s.Presets))
	copy(presets, s.Presets)
	tabs := make([]TabInfo, len(s.OpenTabs))
	copy(tabs, s.OpenTabs)
	displays := make([]DisplayInfo, len(s.Displays))
	copy(displays, s.Displays)
	wallpapers := make([]Wallpaper, len(s.Wallpapers))
	copy(wallpapers, s.Wallpapers)
	s.Sources = sources
	s.Presets = presets
	s.OpenTabs = tabs
	s.Displays = displays
	s.Wallpapers = wallpapers
	return s
}

// UpdateRuntime mutates runtime telemetry fields (tab metadata, displays, volume, hidden state)
// and notifies subscribers.
func (c *Controller) UpdateRuntime(mutate func(*State)) State {
	c.mu.Lock()
	mutate(&c.state)
	c.state.Revision++
	snap := cloneState(c.state)
	c.mu.Unlock()
	c.notify(snap)
	return snap
}

func (c *Controller) SetRemoteClients(count int) {
	c.UpdateRuntime(func(s *State) {
		s.RemoteClients = count
	})
}

func (c *Controller) Interaction() Interaction {
	if c.interaction == nil {
		return Interaction{PointerReady: pointerPermission()}
	}
	return c.interaction()
}

func (c *Controller) FetchMeta(ctx context.Context, rawURL string) (SiteMeta, error) {
	return fetchSiteMetadata(ctx, rawURL)
}

func isFastCommand(kind string) bool {
	switch kind {
	case "pointer-move", "pointer-abs", "pointer-scroll", "pointer-scroll-end", "pointer-drag-start", "pointer-drag-end", "pointer-click", "pointer-start", "pointer-warp-display", "pointer-lock-display", "pointer-summon-dock", "window-layout", "volume-scrub", "seek-scrub", "dock-swipe", "pinch-zoom", "key", "type-text", "type-keys":
		return true
	}
	return false
}

func (c *Controller) Send(cmd Command) (State, error) {
	if isFastCommand(cmd.Kind) {
		return c.sendFast(cmd)
	}

	c.navMu.Lock()
	defer c.navMu.Unlock()

	next := c.Snapshot()
	limit := 1024
	if cmd.Kind == "text-send" {
		limit = 16000
	}
	if len(cmd.Value) > limit {
		return next, errors.New("输入内容过长")
	}

	var persistConfig bool

	switch cmd.Kind {
	case "pointer-settings", "screen-settings", "sharing-settings":
		// Opens macOS Accessibility, Screen Recording, or Screen Sharing settings
	case "permissions-refresh":
		// Re-probes live Accessibility, Screen Recording, and Screen Sharing (5900) status
	case "text-send":
		if len(cmd.Target) > 200 {
			return next, errors.New("目标输入框标识无效")
		}
	case "focus", "open":
		idx := indexOfSource(next.Sources, cmd.Value)
		if idx < 0 {
			return next, errors.New("未知的视频入口")
		}
		if cmd.Kind == "focus" && next.Screen != "home" {
			return next, nil
		}
		next.Selected = idx
		if cmd.Kind == "open" {
			if next.Sources[idx].OpenInChrome {
				next.Screen = "external"
				next.CurrentTitle = next.Sources[idx].Name + "（Chrome）"
				next.CurrentURL = next.Sources[idx].URL
			} else {
				next.Screen = "site"
			}
			next.ActiveSourceID = next.Sources[idx].ID
			next.InVideoFullscreen = false
			next.Hidden = false
		}
	case "left", "right", "up", "down":
		if next.Screen == "home" && len(next.Sources) > 0 {
			switch cmd.Kind {
			case "left":
				next.Selected = (next.Selected + len(next.Sources) - 1) % len(next.Sources)
			case "right":
				next.Selected = (next.Selected + 1) % len(next.Sources)
			}
		}
	case "select":
		if next.Screen == "home" && len(next.Sources) > 0 {
			cmd.Kind = "open"
			cmd.Value = next.Sources[next.Selected].ID
			if next.Sources[next.Selected].OpenInChrome {
				next.Screen = "external"
				next.CurrentTitle = next.Sources[next.Selected].Name + "（Chrome）"
				next.CurrentURL = next.Sources[next.Selected].URL
			} else {
				next.Screen = "site"
			}
			next.ActiveSourceID = next.Sources[next.Selected].ID
			next.InVideoFullscreen = false
			next.Hidden = false
		}
	case "home":
		next.Screen = "home"
		next.InVideoFullscreen = false
		if !next.HeadlessMode {
			next.Hidden = false
		}
	case "hide":
		next.Hidden = true
		next.InVideoFullscreen = false
	case "wake":
		next.Hidden = false
	case "open-setup":
		next.Screen = "home"
		next.Hidden = false
		next.InVideoFullscreen = false
	case "headless-mode":
		enabled := strings.EqualFold(strings.TrimSpace(cmd.Value), "true") || strings.TrimSpace(cmd.Value) == "1"
		next.HeadlessMode = enabled
		if enabled && cmd.Target != "keep-window" {
			next.Hidden = true
			next.InVideoFullscreen = false
		}
		persistConfig = true
	case "hide-dock":
		next.HideDockIcon = strings.EqualFold(strings.TrimSpace(cmd.Value), "true") || strings.TrimSpace(cmd.Value) == "1"
		persistConfig = true
	case "quit", "lock-screen":
		// Handled by desktop executor
	case "back", "fullscreen", "exit-fullscreen", "video-fullscreen", "hud", "reload":
		// Always allowed: in built-in site mode controls WKWebView, otherwise sends keyboard shortcut to frontmost Mac app.
	case "close-tab":
		targetID := cmd.Value
		if targetID == "" {
			targetID = next.ActiveSourceID
		}
		if targetID == "" {
			return next, nil
		}
		cmd.Value = targetID
		if (next.Screen == "site" || next.Screen == "external") && (next.ActiveSourceID == targetID || targetID == "") {
			next.Screen = "home"
			next.ActiveSourceID = ""
			next.InVideoFullscreen = false
		}
	case "search":
		cmd.Value = strings.TrimSpace(cmd.Value)
		if cmd.Value == "" {
			return next, errors.New("请输入搜索内容")
		}
		if len(next.Sources) == 0 {
			return next, errors.New("请先添加一个网站")
		}
		source := activeOrSelectedSource(next)
		next.Selected = indexOfSource(next.Sources, source.ID)
		next.ActiveSourceID = source.ID
		if source.OpenInChrome {
			next.Screen = "external"
			next.CurrentTitle = source.Name + "（Chrome）"
		} else {
			next.Screen = "site"
		}
		next.Hidden = false
	case "browser":
		if next.Screen == "home" && len(next.Sources) > 0 {
			source := activeOrSelectedSource(next)
			next.ActiveSourceID = source.ID
			next.CurrentTitle = source.Name + "（Chrome）"
			next.CurrentURL = source.URL
		} else if next.Screen != "site" && next.Screen != "external" {
			return next, errors.New("请先打开一个视频网站")
		}
		next.Screen = "external"
	case "play", "seek":
		// Always allowed: in built-in site mode uses site-bridge.js, otherwise sends Space / Left / Right to frontmost Mac window.
	case "volume-up", "volume-down", "volume-mute", "volume-set":
		// Executed below and state updated with actual system volume
	case "display-select":
		// Handled by desktop executor; persists displayId + displayLabel
		persistConfig = true
	case "pointer-smooth":
		next.PointerSmooth = setPointerSmoothMode(cmd.Value)
		persistConfig = true
	case "keep-awake":
		next.KeepAwake = cmd.Value == "true" || cmd.Value == "1"
		persistConfig = true
	case "wallpaper-select":
		if !hasWallpaperID(next.Wallpapers, cmd.Value) {
			return next, errors.New("未找到该壁纸")
		}
		next.WallpaperID = cmd.Value
		persistConfig = true
	case "wallpaper-dim":
		parsed, err := strconv.Atoi(strings.TrimSpace(cmd.Value))
		if err != nil {
			return next, errors.New("壁纸暗度参数无效")
		}
		next.WallpaperDim = clampWallpaperDim(parsed)
		persistConfig = true
	case "wallpaper-remove":
		idx := -1
		for i, w := range next.Wallpapers {
			if w.ID == cmd.Value {
				idx = i
				break
			}
		}
		if idx < 0 {
			return next, errors.New("未找到该壁纸")
		}
		if next.Wallpapers[idx].Builtin {
			return next, errors.New("内置壁纸不可删除")
		}
		removedFile := next.Wallpapers[idx].Filename
		next.Wallpapers = append(next.Wallpapers[:idx], next.Wallpapers[idx+1:]...)
		if next.WallpaperID == cmd.Value {
			next.WallpaperID = defaultWallpaperID
		}
		if dir := wallpaperDir(c.cfgPath); dir != "" && validWallpaperFilename(removedFile) {
			_ = os.Remove(filepath.Join(dir, removedFile))
		}
		persistConfig = true
	case "source-add":
		if cmd.Source == nil {
			return next, errors.New("缺少网站信息")
		}
		normalized, err := normalizeSource(*cmd.Source, remoteServerPort)
		if err != nil {
			return next, err
		}
		// Ensure unique ID
		baseID := normalized.ID
		suffix := 2
		for indexOfSource(next.Sources, normalized.ID) >= 0 {
			normalized.ID = fmt.Sprintf("%s-%d", baseID, suffix)
			suffix++
		}
		next.Sources = append(next.Sources, normalized)
		next.Selected = len(next.Sources) - 1
		persistConfig = true
	case "source-update":
		if cmd.Source == nil || cmd.Source.ID == "" {
			return next, errors.New("缺少网站标识")
		}
		idx := indexOfSource(next.Sources, cmd.Source.ID)
		if idx < 0 {
			return next, errors.New("未找到该网站")
		}
		normalized, err := normalizeSource(*cmd.Source, remoteServerPort)
		if err != nil {
			return next, err
		}
		normalized.ID = next.Sources[idx].ID
		normalized.Builtin = next.Sources[idx].Builtin
		next.Sources[idx] = normalized
		persistConfig = true
	case "source-delete":
		idx := indexOfSource(next.Sources, cmd.Value)
		if idx < 0 {
			return next, errors.New("未找到该网站")
		}
		if len(next.Sources) <= 1 {
			return next, errors.New("至少保留一个视频入口")
		}
		next.Sources = append(next.Sources[:idx], next.Sources[idx+1:]...)
		if next.Selected >= len(next.Sources) {
			next.Selected = len(next.Sources) - 1
		}
		if next.ActiveSourceID == cmd.Value {
			next.Screen = "home"
			next.ActiveSourceID = ""
		}
		persistConfig = true
	case "source-reorder":
		if len(cmd.Order) != len(next.Sources) {
			return next, errors.New("排序列表无效")
		}
		byID := make(map[string]Source, len(next.Sources))
		for _, s := range next.Sources {
			byID[s.ID] = s
		}
		reordered := make([]Source, 0, len(cmd.Order))
		seen := make(map[string]bool, len(cmd.Order))
		for _, id := range cmd.Order {
			s, ok := byID[id]
			if !ok || seen[id] {
				return next, errors.New("排序列表包含无效项")
			}
			seen[id] = true
			reordered = append(reordered, s)
		}
		selectedID := ""
		if next.Selected >= 0 && next.Selected < len(next.Sources) {
			selectedID = next.Sources[next.Selected].ID
		}
		next.Sources = reordered
		if idx := indexOfSource(next.Sources, selectedID); idx >= 0 {
			next.Selected = idx
		}
		persistConfig = true
	case "token-reset":
		newToken := generateToken()
		c.mu.Lock()
		c.cfg.Token = newToken
		_ = saveConfig(c.cfgPath, c.cfg)
		onToken := c.onToken
		c.mu.Unlock()
		if onToken != nil {
			onToken(newToken)
		}
		return c.Snapshot(), nil
	default:
		return next, fmt.Errorf("不支持的操作：%s", cmd.Kind)
	}

	if c.execute != nil {
		if err := c.execute(cmd, next); err != nil {
			return c.Snapshot(), err
		}
	}

	if cmd.Kind == "text-send" || cmd.Kind == "pointer-settings" || cmd.Kind == "screen-settings" || cmd.Kind == "sharing-settings" {
		return c.Snapshot(), nil
	}

	// Sync system volume state after volume commands (skip on HDMI passthrough so web-video volume persists).
	if strings.HasPrefix(cmd.Kind, "volume-") {
		if vol, muted, hasSoftVol, okVol := coreAudioGetVolume(); okVol && hasSoftVol {
			next.Volume = vol
			next.Muted = muted
		} else if !okVol {
			vol, muted := getSystemVolume()
			next.Volume = vol
			next.Muted = muted
		} else {
			c.mu.RLock()
			next.Volume = c.state.Volume
			next.Muted = c.state.Muted
			c.mu.RUnlock()
		}
	}

	c.mu.Lock()
	// Merge authoritative runtime fields that execute may have updated concurrently.
	next.OpenTabs = append([]TabInfo(nil), c.state.OpenTabs...)
	next.Displays = append([]DisplayInfo(nil), c.state.Displays...)
	next.FullScreen = c.state.FullScreen
	next.ScreenLocked = c.state.ScreenLocked
	next.ClamshellClosed = c.state.ClamshellClosed
	next.RemoteClients = c.state.RemoteClients
	next.PointerReady = pointerPermission()
	next.ScreenRecordingReady = screenRecordingGranted()
	next.ScreenSharingReady = screenSharingPortReady()
	next.HostName = c.state.HostName
	next.MacUsername = c.state.MacUsername
	if cmd.Kind != "home" && cmd.Kind != "open" && cmd.Kind != "select" && cmd.Kind != "close-tab" &&
		cmd.Kind != "hide" && cmd.Kind != "open-setup" && cmd.Kind != "headless-mode" {
		next.InVideoFullscreen = c.state.InVideoFullscreen
	}
	next.VideoCurrentTime = c.state.VideoCurrentTime
	next.VideoDuration = c.state.VideoDuration
	if cmd.Kind != "display-select" {
		next.DisplayID = c.state.DisplayID
	} else {
		var parsedID int64
		fmt.Sscanf(cmd.Value, "%d", &parsedID)
		next.DisplayID = parsedID
		if parsedID == 0 {
			c.cfg.DisplayLabel = ""
		} else {
			for _, disp := range next.Displays {
				if disp.ID == parsedID {
					c.cfg.DisplayLabel = strings.TrimSpace(disp.Label)
					break
				}
			}
		}
	}
	if cmd.Kind != "pointer-smooth" {
		next.PointerSmooth = c.state.PointerSmooth
	}
	if cmd.Kind != "headless-mode" {
		next.HeadlessMode = c.state.HeadlessMode
	}
	if cmd.Kind != "hide-dock" {
		next.HideDockIcon = c.state.HideDockIcon
	}
	next.Revision = c.state.Revision + 1
	c.state = next

	if persistConfig {
		c.cfg.Sources = append([]Source(nil), next.Sources...)
		c.cfg.DisplayID = next.DisplayID
		c.cfg.PointerSmooth = normalizePointerSmoothMode(next.PointerSmooth)
		c.cfg.KeepAwake = next.KeepAwake
		c.cfg.HeadlessMode = next.HeadlessMode
		c.cfg.HideDockIcon = next.HideDockIcon
		c.cfg.WallpaperID = next.WallpaperID
		dim := next.WallpaperDim
		c.cfg.WallpaperDim = &dim
		c.cfg.CustomWallpapers = customOnlyWallpapers(next.Wallpapers)
		_ = saveConfig(c.cfgPath, c.cfg)
	}
	snap := cloneState(c.state)
	c.mu.Unlock()

	c.notify(snap)
	return snap, nil
}

// UploadWallpaper stores a user-selected local image (data URL) into the wallpaper library and activates it.
func (c *Controller) UploadWallpaper(name, dataURL string) (State, error) {
	data, err := decodeWallpaperDataURL(dataURL)
	if err != nil {
		return c.Snapshot(), err
	}
	return c.commitCustomWallpaper(name, "本地图片", data)
}

// AddWallpaperURL downloads an image from a remote URL into the local wallpaper library and activates it.
func (c *Controller) AddWallpaperURL(ctx context.Context, name, rawURL string) (State, error) {
	data, suggestedName, err := downloadWallpaperFromURL(ctx, rawURL)
	if err != nil {
		return c.Snapshot(), err
	}
	if strings.TrimSpace(name) == "" {
		name = suggestedName
	}
	return c.commitCustomWallpaper(name, "网络壁纸", data)
}

func (c *Controller) commitCustomWallpaper(name, subtitle string, data []byte) (State, error) {
	c.navMu.Lock()
	defer c.navMu.Unlock()

	c.mu.RLock()
	customCount := len(customOnlyWallpapers(c.state.Wallpapers))
	c.mu.RUnlock()
	if customCount >= maxCustomWallpapers {
		return c.Snapshot(), fmt.Errorf("最多可保存 %d 张自定义壁纸，请先删除不需要的壁纸", maxCustomWallpapers)
	}

	wp, err := saveWallpaperFile(c.cfgPath, name, subtitle, data)
	if err != nil {
		return c.Snapshot(), err
	}

	c.mu.Lock()
	c.state.Wallpapers = append(c.state.Wallpapers, wp)
	c.state.WallpaperID = wp.ID
	c.state.Revision++
	c.cfg.WallpaperID = wp.ID
	c.cfg.CustomWallpapers = customOnlyWallpapers(c.state.Wallpapers)
	_ = saveConfig(c.cfgPath, c.cfg)
	snap := cloneState(c.state)
	c.mu.Unlock()

	c.notify(snap)
	return snap, nil
}

func (c *Controller) sendFast(cmd Command) (State, error) {
	// Zero-allocation read of only the guard fields needed on the 120Hz pointer path.
	c.mu.RLock()
	hidden := c.state.Hidden
	headlessMode := c.state.HeadlessMode
	screen := c.state.Screen
	fn := c.fastExecute
	if fn == nil {
		fn = c.execute
	}
	c.mu.RUnlock()

	switch cmd.Kind {
	case "pointer-start", "pointer-move", "pointer-click", "pointer-scroll", "pointer-scroll-end", "pointer-drag-start", "pointer-drag-end":
		if math.IsNaN(cmd.DX) || math.IsNaN(cmd.DY) || math.IsInf(cmd.DX, 0) || math.IsInf(cmd.DY, 0) ||
			math.Abs(cmd.DX) > 2400 || math.Abs(cmd.DY) > 2400 {
			return State{}, errors.New("无效的移动距离")
		}
		if cmd.Kind == "pointer-click" &&
			cmd.Value != "left" && cmd.Value != "right" && cmd.Value != "double" &&
			cmd.Value != "middle" && cmd.Value != "back" && cmd.Value != "forward" {
			return State{}, errors.New("无效的鼠标按键")
		}
	case "key":
		if !isValidKeyCombo(cmd.Value) {
			return State{}, errors.New("不支持的按键")
		}
	case "type-text":
		if len(cmd.Value) > 16000 {
			return State{}, errors.New("输入内容过长")
		}
	case "type-keys":
		if len(cmd.Value) > 4000 {
			return State{}, errors.New("输入内容过长")
		}
	}

	if fn != nil {
		if err := fn(cmd, State{Screen: screen, Hidden: hidden, HeadlessMode: headlessMode}); err != nil {
			return State{}, err
		}
	}
	return State{}, nil
}

func indexOfSource(sources []Source, id string) int {
	for i, s := range sources {
		if s.ID == id {
			return i
		}
	}
	return -1
}

func activeOrSelectedSource(state State) Source {
	if state.ActiveSourceID != "" {
		if idx := indexOfSource(state.Sources, state.ActiveSourceID); idx >= 0 {
			return state.Sources[idx]
		}
	}
	if state.Selected >= 0 && state.Selected < len(state.Sources) {
		return state.Sources[state.Selected]
	}
	return state.Sources[0]
}

func targetURL(cmd Command, state State) string {
	source := activeOrSelectedSource(state)
	if cmd.Kind == "search" {
		if source.Search != "" {
			return source.Search + url.QueryEscape(cmd.Value)
		}
		// Fallback to Google site-scoped search if the custom site has no search template
		if parsed, err := url.Parse(source.URL); err == nil && parsed.Hostname() != "" {
			return "https://www.google.com/search?q=" + url.QueryEscape("site:"+parsed.Hostname()+" "+cmd.Value)
		}
	}
	return source.URL
}
