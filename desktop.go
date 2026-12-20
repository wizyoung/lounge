package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"math"
	"net/url"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
)

const maxKeptTabs = 4

type siteTab struct {
	sourceID  string
	view      *mygo.WebView
	title     string
	url       string
	loadError string
	canGoBack bool
	audible   bool
	loading   bool
	lastUsed  time.Time
}

type chromeTab struct {
	sourceID string
	url      string
	winID    uint32
	lastUsed time.Time
}

type desktop struct {
	win             *mygo.Window
	homeView        *mygo.WebView
	tray            *mygo.Tray
	controller      *Controller
	userAgentSuffix string

	mu                 sync.Mutex
	homeViewMu         sync.Mutex
	displayMoveMu      sync.Mutex
	displayChangeTimer *time.Timer
	homeViewReady      bool
	pendingModal       string
	minimized          atomic.Bool
	hiding             atomic.Bool
	hideGen            atomic.Uint64
	tabs               map[string]*siteTab
	chromeTabs      map[string]*chromeTab
	activeSource    string
	screen          string // "home" | "site" | "external"
	hudVisible      bool
	hudHideTimer    *time.Timer
	volOSDVisible   bool
	volOSDValue     int
	volOSDMuted     bool
	volOSDTimer     *time.Timer
	wasFullScreen   bool
	quitting        bool
	keepAwakeRel    func()
	keepRunningRel  func()
	leaveFSWaiters  []chan struct{}
	cachedBounds    mygo.Rectangle
	lastTrayKey      string
	lastVideoCur     float64
	lastVideoDur     float64
	lastVolSync      time.Time
	seekGen          uint64
	volFallbackPend  int
	volFallbackBusy  bool
	hdmiVol          int
	hdmiMuted        bool
}

func newDesktop(controller *Controller) *desktop {
	d := &desktop{
		controller:      controller,
		userAgentSuffix: safariUserAgentSuffix(),
		tabs:            make(map[string]*siteTab),
		chromeTabs:      make(map[string]*chromeTab),
		screen:          "home",
		wasFullScreen:   true,
		hdmiVol:         100,
	}
	setLoungeTVRestoreHooks(
		func() bool {
			s := controller.Snapshot()
			return !d.isBackgroundSuppressed() && s.Screen != "external"
		},
		func(force bool) bool {
			s := controller.Snapshot()
			if s.HeadlessMode {
				return false
			}
			if !force {
				if d.isBackgroundSuppressed() || s.Screen == "external" {
					return false
				}
				mygo.App.Focus()
				return true
			}
			if s.Hidden {
				_, _ = controller.Send(Command{Kind: "wake"})
				return true
			}
			if d.win != nil && !d.win.IsDestroyed() && d.win.IsMinimized() {
				d.win.Restore()
				d.minimized.Store(false)
			}
			mygo.App.Focus()
			return true
		},
	)
	return d
}

// isWindowNotOnScreen reports whether the TV window is currently hidden or minimized.
// Unlike isBackgroundSuppressed, it returns false when a headless-mode user has temporarily
// opened the Pairing/Settings/TV window on screen.
func (d *desktop) isWindowNotOnScreen() bool {
	if d.hiding.Load() || d.controller.Snapshot().Hidden || d.minimized.Load() {
		return true
	}
	if d.win == nil || d.win.IsDestroyed() {
		return true
	}
	return d.win.IsMinimized() || !d.win.IsVisible()
}

func (d *desktop) registerLeaveFSWaiter() chan struct{} {
	ch := make(chan struct{})
	d.mu.Lock()
	d.leaveFSWaiters = append(d.leaveFSWaiters, ch)
	d.mu.Unlock()
	return ch
}

func (d *desktop) unregisterLeaveFSWaiter(target chan struct{}) {
	d.mu.Lock()
	for i, ch := range d.leaveFSWaiters {
		if ch == target {
			d.leaveFSWaiters = append(d.leaveFSWaiters[:i], d.leaveFSWaiters[i+1:]...)
			break
		}
	}
	d.mu.Unlock()
}

func (d *desktop) notifyLeaveFSWaiters() {
	d.mu.Lock()
	waiters := d.leaveFSWaiters
	d.leaveFSWaiters = nil
	d.mu.Unlock()
	for _, ch := range waiters {
		close(ch)
	}
}

func (d *desktop) waitForLeaveFullScreen(timeout time.Duration) {
	if d.win == nil || d.win.IsDestroyed() {
		return
	}
	ch := d.registerLeaveFSWaiter()
	defer d.unregisterLeaveFSWaiter(ch)
	if !d.win.IsFullScreen() {
		return
	}
	d.win.SetFullScreen(false)
	select {
	case <-ch:
	case <-time.After(timeout):
	}
}

// isBackgroundSuppressed reports whether background automation (display-change relocation,
// automatic TV-restore hooks) must leave the window untouched.
func (d *desktop) isBackgroundSuppressed() bool {
	return d.controller.Snapshot().HeadlessMode || d.isWindowNotOnScreen()
}

func (d *desktop) consumePendingModal() string {
	d.mu.Lock()
	d.homeViewReady = true
	pending := d.pendingModal
	d.pendingModal = ""
	d.mu.Unlock()
	return pending
}

func (d *desktop) getHomeView() *mygo.WebView {
	d.mu.Lock()
	hv := d.homeView
	d.mu.Unlock()
	if hv == nil || hv.IsDestroyed() {
		return nil
	}
	return hv
}

func (d *desktop) ensureHomeView(initialURL string) (*mygo.WebView, bool) {
	d.homeViewMu.Lock()
	defer d.homeViewMu.Unlock()
	if hv := d.getHomeView(); hv != nil {
		return hv, false
	}
	if d.win == nil || d.win.IsDestroyed() {
		return nil, false
	}
	if initialURL == "" {
		initialURL = "/"
	}
	hv, err := d.win.NewWebView(mygo.WebViewOptions{
		URL:             initialURL,
		BackgroundColor: "#07080d",
	})
	if err != nil {
		return nil, false
	}
	d.mu.Lock()
	d.homeView = hv
	d.homeViewReady = false
	d.mu.Unlock()

	d.win.Invalidate()
	return hv, true
}

func (d *desktop) syncActivationPolicy() {
	d.syncActivationPolicyFor(d.controller.Snapshot())
}

func (d *desktop) syncActivationPolicyFor(state State) {
	want := mygo.ActivationPolicyRegular
	if state.HideDockIcon {
		inFS := !state.Hidden && !d.minimized.Load() && d.win != nil && !d.win.IsDestroyed() &&
			d.win.IsVisible() && !d.win.IsMinimized() && d.win.IsFullScreen()
		if !inFS {
			want = mygo.ActivationPolicyAccessory
		}
	}
	if mygo.App.ActivationPolicy() != want {
		mygo.App.SetActivationPolicy(want)
		// mygo v0.9.1 activates the app when switching back to Regular policy;
		// if the window is currently hidden, yield focus right back to the active app.
		if want == mygo.ActivationPolicyRegular && state.Hidden {
			mygo.App.Hide()
		}
	}
}

// openSetupWindowFor opens the lightweight Pairing QR or Settings modal in a normal non-fullscreen
// window without disturbing macOS Spaces or disabling pure screen-control (headless) mode.
// Serialized through Controller.Send("open-setup") under navMu.
func (d *desktop) openSetupWindowFor(modal string, state State) {
	if d.win == nil || d.win.IsDestroyed() {
		return
	}
	d.mu.Lock()
	wasSite := d.screen == "site"
	d.mu.Unlock()
	if wasSite {
		d.leaveActiveSite(true)
	}

	initialURL := "/"
	if modal != "" {
		initialURL = "/?modal=" + url.QueryEscape(modal)
	}
	hv, created := d.ensureHomeView(initialURL)

	d.mu.Lock()
	d.screen = "home"
	d.hudVisible = false
	ready := d.homeViewReady
	if modal != "" {
		if ready && !created {
			d.pendingModal = ""
		} else {
			d.pendingModal = modal
		}
	}
	d.mu.Unlock()

	if hv != nil && !created && ready && modal != "" {
		_ = OpenModal.EmitPage(hv.Page(), modal)
	}

	if d.win.IsMinimized() {
		d.win.Restore()
		d.minimized.Store(false)
	}
	if mygo.App.IsHidden() {
		mygo.App.Show()
	}
	d.syncActivationPolicyFor(state)
	mygo.App.Focus()

	if !d.win.IsVisible() {
		target := d.preferredDisplay()
		if state.HeadlessMode && state.DisplayID == 0 {
			target = mygo.Screen.PrimaryDisplay()
		}
		d.win.Show()
		d.placeWindowOnDisplay(target, false, false)
	}
	d.win.Invalidate()
	d.win.Focus()
	if hv != nil && !hv.IsDestroyed() {
		hv.Focus()
	}
	d.syncKeepAwakeFor(state)
	d.syncActivationPolicyFor(state)
}

func (d *desktop) start() {
	d.syncDisplays()
	initialSnap := d.controller.Snapshot()
	startHidden := initialSnap.HeadlessMode
	wantInitialFS := !startHidden && !initialSnap.HideDockIcon
	d.mu.Lock()
	d.wasFullScreen = wantInitialFS
	d.mu.Unlock()

	targetDisplay := d.preferredDisplay()
	if startHidden && initialSnap.DisplayID == 0 {
		targetDisplay = mygo.Screen.PrimaryDisplay()
	}
	inset := insetRectForDisplay(targetDisplay)

	winOpts := mygo.WindowOptions{
		Title:           "Lounge",
		X:               inset.X,
		Y:               inset.Y,
		Width:           inset.Width,
		Height:          inset.Height,
		MinWidth:        960,
		MinHeight:       600,
		BackgroundColor: "#07080d",
		TitleBarStyle:   mygo.TitleBarDefault,
		Hidden:          startHidden,
		FullScreen:      wantInitialFS && targetDisplay.Primary,
		Content:         ui.View(d.render),
	}

	d.win = mygo.NewWindow(winOpts)

	// In pure screen-control (headless) mode, defer creating the TV home WKWebView until
	// the user explicitly opens Pairing, Settings, or TV UI (saves ~120MB idle WebKit RAM).
	if !startHidden {
		if hv, _ := d.ensureHomeView("/"); hv == nil {
			panic("failed to create home WebView")
		}
	}

	d.refreshCachedBounds()
	d.win.OnResize(func() { go d.refreshCachedBounds() })
	d.win.OnMove(func() { go d.refreshCachedBounds() })
	d.win.OnMinimize(func() {
		d.minimized.Store(true)
		go func() {
			d.releaseKeepAwake()
			d.syncActivationPolicy()
		}()
	})
	d.win.OnRestore(func() {
		d.minimized.Store(false)
		go func() {
			d.refreshCachedBounds()
			d.syncKeepAwake()
			d.syncActivationPolicy()
		}()
	})
	d.win.OnHide(func() {
		d.minimized.Store(false)
	})
	d.win.OnShow(func() {
		gen := d.hideGen.Load()
		go func() {
			if d.hiding.Load() || d.hideGen.Load() != gen {
				return
			}
			if d.win == nil || d.win.IsDestroyed() || !d.win.IsVisible() || d.win.IsMinimized() {
				return
			}
			d.minimized.Store(false)
			d.refreshCachedBounds()
			if d.hideGen.Load() == gen && !d.hiding.Load() && d.controller.Snapshot().Hidden && d.win.IsVisible() && !d.win.IsMinimized() {
				d.controller.UpdateRuntime(func(s *State) {
					if d.hideGen.Load() == gen && !d.hiding.Load() {
						s.Hidden = false
					}
				})
			}
			d.syncActivationPolicy()
		}()
	})

	mygo.App.OnDidBecomeActive(func() {
		gen := d.hideGen.Load()
		if !d.hiding.Load() && d.win != nil && !d.win.IsDestroyed() && d.win.IsVisible() && !d.win.IsMinimized() && !d.minimized.Load() {
			go func() {
				if d.hiding.Load() || d.hideGen.Load() != gen {
					return
				}
				if d.win == nil || d.win.IsDestroyed() || !d.win.IsVisible() || d.win.IsMinimized() || d.minimized.Load() {
					return
				}
				if d.controller.Snapshot().Hidden {
					d.controller.UpdateRuntime(func(s *State) {
						if d.hideGen.Load() == gen && !d.hiding.Load() {
							s.Hidden = false
						}
					})
				}
			}()
		}
	})

	d.win.OnEnterFullScreen(func() {
		go func() {
			d.refreshCachedBounds()
			d.controller.UpdateRuntime(func(s *State) {
				s.FullScreen = true
			})
			d.syncActivationPolicy()
		}()
	})
	d.win.OnLeaveFullScreen(func() {
		go func() {
			d.refreshCachedBounds()
			d.notifyLeaveFSWaiters()
			d.controller.UpdateRuntime(func(s *State) {
				s.FullScreen = false
			})
			d.syncActivationPolicy()
		}()
	})

	// Closing the window hides cleanly to the menu bar tray instead of abruptly exiting.
	d.win.OnClose(func(e *mygo.CloseEvent) {
		d.mu.Lock()
		quitting := d.quitting
		d.mu.Unlock()
		if !quitting {
			e.PreventDefault()
			go d.controller.Send(Command{Kind: "hide"})
		}
	})

	mygo.App.OnActivate(func(hasVisibleWindows bool) {
		go func() {
			snap := d.controller.Snapshot()
			if snap.HeadlessMode {
				if snap.Hidden || !hasVisibleWindows {
					_, _ = d.controller.Send(Command{Kind: "open-setup", Value: "settings"})
				}
				return
			}
			if snap.Hidden || !hasVisibleWindows {
				_, _ = d.controller.Send(Command{Kind: "wake"})
			}
		}()
	})

	mygo.App.OnBeforeQuit(func(*mygo.QuitEvent) {
		d.mu.Lock()
		d.quitting = true
		awakeRel := d.keepAwakeRel
		d.keepAwakeRel = nil
		runRel := d.keepRunningRel
		d.keepRunningRel = nil
		d.mu.Unlock()
		if awakeRel != nil {
			awakeRel()
		}
		if runRel != nil {
			runRel()
		}
		forceReleaseMacPrivateMute(d.controller)
		closeFloatingOSD()
	})
	mygo.App.OnQuitCanceled(func() {
		d.mu.Lock()
		d.quitting = false
		d.mu.Unlock()
	})

	mygo.Screen.OnDisplaysChanged(func() {
		go func() {
			d.syncDisplays()
			d.rebuildTray()
			d.mu.Lock()
			if d.displayChangeTimer != nil {
				d.displayChangeTimer.Stop()
			}
			d.displayChangeTimer = time.AfterFunc(650*time.Millisecond, func() {
				if !d.isBackgroundSuppressed() {
					d.ensureOnTargetDisplay()
				}
			})
			d.mu.Unlock()
		}()
	})

	d.setupAppMenu()
	d.setupTray()
	d.syncActivationPolicyFor(initialSnap)
	// Prevent macOS App Nap from throttling our pointer loop when Chrome is in front.
	keepRunRel := mygo.Power.KeepRunning("Living Room Remote Control")
	d.mu.Lock()
	d.keepRunningRel = keepRunRel
	d.mu.Unlock()
	d.syncKeepAwake()

	d.controller.Subscribe(func(state State) {
		if hv := d.getHomeView(); hv != nil {
			_ = StateChanged.EmitPage(hv.Page(), state)
		}
		trayKey := fmt.Sprintf("%v|%v|%v|%s|%d|%d", state.Hidden, state.HeadlessMode, state.HideDockIcon, state.Screen, state.DisplayID, len(state.Displays))
		d.mu.Lock()
		changed := trayKey != d.lastTrayKey
		if changed {
			d.lastTrayKey = trayKey
		}
		d.mu.Unlock()
		if changed {
			d.rebuildTray()
		}
	})

	isFS := d.win.IsFullScreen()
	d.controller.UpdateRuntime(func(s *State) {
		s.FullScreen = isFS
	})

	// Secondary / HDMI displays (e.g. negative-Y external TVs) must be placed cleanly inside WorkArea
	// after the window is ordered on screen before entering macOS FullScreen, otherwise AppKit's
	// constrainFrameRect:toScreen: clamps the window back onto the Mac's primary built-in screen.
	if startHidden && !initialSnap.HideDockIcon {
		// In headless mode with Dock visible, yield startup activation back to the user's active app.
		mygo.App.Hide()
	} else if !startHidden && !targetDisplay.Primary {
		go func() {
			time.Sleep(120 * time.Millisecond)
			if !d.isBackgroundSuppressed() {
				d.placeWindowOnDisplay(targetDisplay, wantInitialFS, true)
			}
		}()
	}
}

func (d *desktop) refreshCachedBounds() {
	displays := mygo.Screen.Displays()
	var b mygo.Rectangle
	if len(displays) > 0 {
		minX, minY := displays[0].Bounds.X, displays[0].Bounds.Y
		maxX := minX + displays[0].Bounds.Width
		maxY := minY + displays[0].Bounds.Height
		for _, disp := range displays[1:] {
			db := disp.Bounds
			if db.Width <= 1 || db.Height <= 1 {
				continue
			}
			if db.X < minX {
				minX = db.X
			}
			if db.Y < minY {
				minY = db.Y
			}
			if db.X+db.Width > maxX {
				maxX = db.X + db.Width
			}
			if db.Y+db.Height > maxY {
				maxY = db.Y + db.Height
			}
		}
		b = mygo.Rectangle{X: minX, Y: minY, Width: maxX - minX, Height: maxY - minY}
	}
	if b.Width <= 1 || b.Height <= 1 {
		b = mygo.Screen.PrimaryDisplay().Bounds
	}
	if b.Width > 1 && b.Height > 1 {
		d.mu.Lock()
		d.cachedBounds = b
		d.mu.Unlock()
	}
}

func (d *desktop) render(c *ui.Context) {
	d.mu.Lock()
	screen := d.screen
	activeID := d.activeSource
	hv := d.homeView
	var activeTab *siteTab
	if screen == "site" {
		activeTab = d.tabs[activeID]
	}
	hudVisible := d.hudVisible
	volVisible := d.volOSDVisible
	volVal := d.volOSDValue
	volMuted := d.volOSDMuted
	d.mu.Unlock()

	ui.Column(c).
		Fill().
		Background(ui.Hex("#07080d")).
		OnShortcut(0, ui.KeyEscape, func() {
			go d.controller.Send(Command{Kind: "exit-fullscreen"})
		}).
		Children(func() {
			if screen == "site" && activeTab != nil && activeTab.view != nil && !activeTab.view.IsDestroyed() {
				ui.WebView(c, activeTab.view).Fill().Grow(1)
			} else if hv != nil && !hv.IsDestroyed() {
				ui.WebView(c, hv).Fill().Grow(1)
			}
		})

	if screen == "site" && activeTab != nil {
		d.renderSiteHUD(c, activeTab, hudVisible)
		if activeTab.loadError != "" {
			d.renderLoadErrorOverlay(c, activeTab)
		}
	}
	if volVisible {
		d.renderVolumeOSD(c, volVal, volMuted)
	}
}

func (d *desktop) renderLoadErrorOverlay(c *ui.Context, tab *siteTab) {
	ui.Overlay(c, func() {
		ui.Row(c).
			Absolute().
			Top(92).
			Left(0).
			Right(0).
			Justify(ui.Center).
			Children(func() {
				ui.Column(c).
					Background(ui.RGBA(18, 20, 30, 0.94)).
					Border(1, ui.RGBA(251, 113, 133, 0.42)).
					Radius(22).
					Padding(22, 28).
					Gap(14).
					Shadow(0, 20, 48, 0, ui.RGBA(0, 0, 0, 0.65)).
					Children(func() {
						ui.Text(c, "无法加载该网站").FontSize(18).Bold().TextColor(ui.Hex("#ffe4e6"))
						ui.Text(c, tab.loadError).FontSize(13).TextColor(ui.RGBA(220, 226, 240, 0.78))
						ui.Row(c).Gap(10).Children(func() {
							d.hudButton(c, "⟳ 重试", true, func() {
								go d.controller.Send(Command{Kind: "reload"})
							})
							d.hudButton(c, "⌂ 返回首页", false, func() {
								go d.controller.Send(Command{Kind: "home"})
							})
							d.hudButton(c, "外部浏览器打开", false, func() {
								go d.controller.Send(Command{Kind: "browser"})
							})
						})
					})
			})
	})
}

func (d *desktop) renderVolumeOSD(c *ui.Context, vol int, muted bool) {
	ui.Overlay(c, func() {
		label := fmt.Sprintf("🔊  %d%%", vol)
		barFill := float32(max(0, min(100, vol)))
		if muted {
			label = "🔇  已静音"
			barFill = 0
		}
		ui.Row(c).
			Absolute().
			Top(28).
			Right(32).
			Background(ui.RGBA(14, 16, 24, 0.9)).
			Border(1, ui.RGBA(255, 255, 255, 0.16)).
			Radius(18).
			Padding(12, 18).
			Gap(14).
			AlignItems(ui.Center).
			Shadow(0, 14, 36, 0, ui.RGBA(0, 0, 0, 0.55)).
			Children(func() {
				ui.Text(c, label).FontSize(15).Bold().TextColor(ui.Hex("#f5f7fb"))
				ui.Row(c).
					Width(120).
					Height(6).
					Radius(999).
					Background(ui.RGBA(255, 255, 255, 0.16)).
					Children(func() {
						if barFill > 0 {
							ui.Box(c).
								Width(120 * barFill / 100).
								Height(6).
								Radius(999).
								Background(ui.Hex("#f5f7fb"))
						}
					})
			})
	})
}

// applyWebVideoVolume adjusts real HTML5 <video>/<audio> volume on HDMI passthrough TVs
// where macOS locks CoreAudio master volume (works in Lounge WebViews and Chrome active tab).
func (d *desktop) applyWebVideoVolume(pct int, muted bool) {
	if tab := d.getActiveTab(); tab != nil && tab.view != nil && !tab.view.IsDestroyed() {
		_, _ = d.evalBridge(tab.view.Page(), "set-volume", map[string]any{
			"volume": pct,
			"muted":  muted,
		}, 1200*time.Millisecond)
		return
	}
	// Fallback for Chrome fullscreen playback (Netflix / 7movies / YouTube in Chrome)
	volFloat := float64(pct) / 100.0
	mutedJS := "false"
	if muted || pct == 0 {
		mutedJS = "true"
	}
	js := fmt.Sprintf(`(function(){var yt=document.getElementById('movie_player');if(yt&&yt.setVolume){yt.setVolume(%d);if(%s&&yt.mute)yt.mute();else if(!%s&&yt.unMute)yt.unMute();}document.querySelectorAll('video,audio').forEach(function(m){try{m.volume=%.3f;m.muted=%s;}catch(e){}});})();`, pct, mutedJS, mutedJS, volFloat, mutedJS)
	script := fmt.Sprintf(`tell application "System Events"
if exists (process "Google Chrome") then
	tell application "Google Chrome"
		if (count of windows) > 0 then
			execute active tab of front window javascript %q
		end if
	end tell
end if
end tell`, js)
	ctx, cancel := context.WithTimeout(context.Background(), 900*time.Millisecond)
	defer cancel()
	_ = exec.CommandContext(ctx, "/usr/bin/osascript", "-e", script).Run()
}

func (d *desktop) showVolumeOSD(vol int, muted bool) {
	d.mu.Lock()
	bounds := d.cachedBounds
	d.mu.Unlock()
	// Prefer native macOS floating frosted-glass OSD (never show two volume bars at once!)
	if sendFloatingOSD(osdMessage{Kind: "volume", Value: vol, Muted: muted}, bounds) {
		return
	}
	d.mu.Lock()
	d.volOSDVisible = true
	d.volOSDValue = vol
	d.volOSDMuted = muted
	if d.volOSDTimer != nil {
		d.volOSDTimer.Stop()
	}
	d.volOSDTimer = time.AfterFunc(1600*time.Millisecond, func() {
		d.mu.Lock()
		d.volOSDVisible = false
		d.mu.Unlock()
		if d.win != nil && !d.win.IsDestroyed() {
			d.win.Invalidate()
		}
	})
	d.mu.Unlock()
	if d.win != nil && !d.win.IsDestroyed() {
		d.win.Invalidate()
	}
}

func (d *desktop) renderSiteHUD(c *ui.Context, tab *siteTab, forcedVisible bool) {
	ui.Overlay(c, func() {
		// Subtle top edge hover zone so moving cursor to top center reveals controls.
		hotZone := ui.Row(c).
			Absolute().
			Top(0).
			Left(0).
			Right(0).
			Height(18).
			Justify(ui.Center).
			AlignItems(ui.Center)

		hotZoneHovered := hotZone.Hovered()
		if hotZoneHovered && !forcedVisible {
			d.showHUD(3200 * time.Millisecond)
		}

		if forcedVisible || hotZoneHovered {
			bar := ui.Row(c).
				Absolute().
				Top(14).
				Left(0).
				Right(0).
				Justify(ui.Center).
				Children(func() {
					pill := ui.Row(c).
						Background(ui.RGBA(14, 16, 24, 0.88)).
						Border(1, ui.RGBA(255, 255, 255, 0.16)).
						Radius(999).
						Padding(8, 14).
						Gap(8).
						AlignItems(ui.Center).
						Shadow(0, 14, 36, 0, ui.RGBA(0, 0, 0, 0.55)).
						Children(func() {
							d.hudButton(c, "← 返回", false, func() {
								go d.controller.Send(Command{Kind: "back"})
							})
							d.hudButton(c, "⌂ 首页", true, func() {
								go d.controller.Send(Command{Kind: "home"})
							})
							d.hudButton(c, "⟳ 刷新", false, func() {
								go d.controller.Send(Command{Kind: "reload"})
							})
							d.hudButton(c, "⛶ 视频全屏", false, func() {
								go d.controller.Send(Command{Kind: "video-fullscreen"})
							})
							d.hudButton(c, "退出全屏", false, func() {
								go d.controller.Send(Command{Kind: "exit-fullscreen"})
							})
							d.hudButton(c, "▾ 退到后台", false, func() {
								go d.controller.Send(Command{Kind: "hide"})
							})
							d.hudButton(c, "✕ 关闭", false, func() {
								go d.controller.Send(Command{Kind: "close-tab", Value: tab.sourceID})
							})
						})
					if pill.Hovered() {
						d.showHUD(2600 * time.Millisecond)
					}
				})
			_ = bar
		}
	})
}

func (d *desktop) hudButton(c *ui.Context, label string, primary bool, onClick func()) {
	bg := ui.RGBA(255, 255, 255, 0.08)
	if primary {
		bg = ui.RGBA(255, 255, 255, 0.18)
	}
	btn := ui.Row(c).
		Background(bg).
		Radius(999).
		Padding(7, 14).
		Cursor(ui.CursorPointer).
		Children(func() {
			ui.Text(c, label).FontSize(13).TextColor(ui.Hex("#f5f7fb"))
		})
	if btn.Clicked() {
		onClick()
	}
}

func (d *desktop) showHUD(duration time.Duration) {
	d.mu.Lock()
	d.hudVisible = true
	if d.hudHideTimer != nil {
		d.hudHideTimer.Stop()
	}
	d.hudHideTimer = time.AfterFunc(duration, func() {
		d.mu.Lock()
		d.hudVisible = false
		d.mu.Unlock()
		if d.win != nil && !d.win.IsDestroyed() {
			d.win.Invalidate()
		}
	})
	d.mu.Unlock()
	if d.win != nil && !d.win.IsDestroyed() {
		d.win.Invalidate()
	}
}

func (d *desktop) setupAppMenu() {
	mygo.App.SetMenu(mygo.NewMenu([]*mygo.MenuItem{
		{Role: mygo.RoleAppMenu},
		{
			Label: "导航",
			Submenu: []*mygo.MenuItem{
				{
					Label:       "返回首页",
					Accelerator: "CmdOrCtrl+Shift+H",
					Click:       func(*mygo.MenuItem, *mygo.Window) { go d.controller.Send(Command{Kind: "home"}) },
				},
				{
					Label:       "退到后台（托盘）",
					Accelerator: "CmdOrCtrl+H",
					Click:       func(*mygo.MenuItem, *mygo.Window) { go d.controller.Send(Command{Kind: "hide"}) },
				},
				{
					Label: "在外部浏览器打开",
					Click: func(*mygo.MenuItem, *mygo.Window) { go d.controller.Send(Command{Kind: "browser"}) },
				},
				mygo.Separator(),
				{
					Label: "显示导航栏",
					Click: func(*mygo.MenuItem, *mygo.Window) { d.showHUD(5 * time.Second) },
				},
			},
		},
		{Role: mygo.RoleEditMenu},
		{Role: mygo.RoleViewMenu},
		{Role: mygo.RoleWindowMenu},
	}))
}

func (d *desktop) setupTray() {
	iconPNG := buildTrayIconPNG()
	tray, err := mygo.NewTray(mygo.TrayOptions{
		ID:             "local.tvcontroller.livingroom.tray",
		Icon:           iconPNG,
		IconIsTemplate: true,
		ToolTip:        "Lounge",
		Menu:           d.buildTrayMenu(),
	})
	if err == nil {
		d.tray = tray
	}
}

func (d *desktop) rebuildTray() {
	if d.tray == nil {
		return
	}
	d.tray.SetMenu(d.buildTrayMenu())
}

func (d *desktop) buildTrayMenu() *mygo.Menu {
	snap := d.controller.Snapshot()
	toggleLabel := "退到后台（暂停并隐藏）"
	toggleKind := "hide"
	if snap.Hidden {
		if snap.HeadlessMode {
			toggleLabel = "临时打开电视界面"
		} else {
			toggleLabel = "唤起 Lounge"
		}
		toggleKind = "wake"
	} else if snap.HeadlessMode {
		toggleLabel = "隐藏窗口到菜单栏"
	}

	items := []*mygo.MenuItem{
		{
			Label: toggleLabel,
			Click: func(*mygo.MenuItem, *mygo.Window) { go d.controller.Send(Command{Kind: toggleKind}) },
		},
		{
			Label: "显示配对二维码",
			Click: func(*mygo.MenuItem, *mygo.Window) { go d.controller.Send(Command{Kind: "open-setup", Value: "pair"}) },
		},
		{
			Label: "设置与权限自检",
			Click: func(*mygo.MenuItem, *mygo.Window) { go d.controller.Send(Command{Kind: "open-setup", Value: "settings"}) },
		},
	}

	if !snap.HeadlessMode || !snap.Hidden {
		items = append(items, &mygo.MenuItem{
			Label:       "返回首页",
			Accelerator: "CmdOrCtrl+Shift+H",
			Click:       func(*mygo.MenuItem, *mygo.Window) { go d.controller.Send(Command{Kind: "home"}) },
		})
	}

	if snap.Screen == "site" && !snap.Hidden {
		items = append(items, &mygo.MenuItem{
			Label: "播放 / 暂停",
			Click: func(*mygo.MenuItem, *mygo.Window) { go d.controller.Send(Command{Kind: "play"}) },
		})
	}

	items = append(items,
		mygo.Separator(),
		&mygo.MenuItem{
			Type:    mygo.MenuItemCheckbox,
			Label:   "纯控屏模式（隐藏电视界面）",
			Checked: snap.HeadlessMode,
			Click: func(item *mygo.MenuItem, _ *mygo.Window) {
				val := "false"
				if item.IsChecked() {
					val = "true"
				}
				go d.controller.Send(Command{Kind: "headless-mode", Value: val})
			},
		},
		&mygo.MenuItem{
			Type:    mygo.MenuItemCheckbox,
			Label:   "隐藏 Dock 图标（仅菜单栏）",
			Checked: snap.HideDockIcon,
			Click: func(item *mygo.MenuItem, _ *mygo.Window) {
				val := "false"
				if item.IsChecked() {
					val = "true"
				}
				go d.controller.Send(Command{Kind: "hide-dock", Value: val})
			},
		},
	)

	if !snap.HeadlessMode && len(snap.Displays) > 1 {
		dispItems := make([]*mygo.MenuItem, 0, len(snap.Displays)+1)
		dispItems = append(dispItems, &mygo.MenuItem{
			Label: "自动选择外接电视",
			Click: func(*mygo.MenuItem, *mygo.Window) {
				go d.controller.Send(Command{Kind: "display-select", Value: "0"})
			},
		})
		for _, disp := range snap.Displays {
			id := disp.ID
			label := disp.Label
			if disp.ID == snap.DisplayID {
				label = "✓ " + label
			}
			dispItems = append(dispItems, &mygo.MenuItem{
				Label: label,
				Click: func(*mygo.MenuItem, *mygo.Window) {
					go d.controller.Send(Command{Kind: "display-select", Value: strconv.FormatInt(id, 10)})
				},
			})
		}
		items = append(items, mygo.Separator(), &mygo.MenuItem{
			Label:   "切换显示器",
			Submenu: dispItems,
		})
	}

	items = append(items,
		mygo.Separator(),
		&mygo.MenuItem{
			Label: "退出 Lounge",
			Click: func(*mygo.MenuItem, *mygo.Window) { go d.controller.Send(Command{Kind: "quit"}) },
		},
	)
	return mygo.NewMenu(items)
}

func (d *desktop) executeFast(cmd Command, state State) error {
	switch cmd.Kind {
	case "pointer-start", "pointer-move", "pointer-abs", "pointer-click", "pointer-scroll", "pointer-scroll-end", "pointer-drag-start", "pointer-drag-end", "pointer-lock-display", "pointer-summon-dock":
		if cmd.Kind == "pointer-start" {
			// Only activate Living Room when it's visibly in the foreground (never un-minimize or steal focus
			// when hidden, minimized, in pure screen-control mode, or in Chrome).
			if !state.Hidden && !state.HeadlessMode && !d.hiding.Load() && !d.minimized.Load() && state.Screen != "external" && !mygo.App.IsActive() {
				if d.win != nil && !d.win.IsDestroyed() && d.win.IsVisible() && !d.win.IsMinimized() {
					mygo.App.Focus()
				}
			}
			d.refreshCachedBounds()
		}
		d.mu.Lock()
		bounds := d.cachedBounds
		d.mu.Unlock()
		if bounds.Width <= 1 || bounds.Height <= 1 {
			bounds = mygo.Screen.PrimaryDisplay().Bounds
			d.mu.Lock()
			d.cachedBounds = bounds
			d.mu.Unlock()
		}
		return postPointer(cmd, bounds)

	case "pointer-warp-display":
		snap := d.controller.Snapshot()
		label, targetRect, err := warpCursorToNextDisplay(snap.Displays)
		if err != nil {
			return err
		}
		sendFloatingOSD(osdMessage{Kind: "notice", Label: "光标已切至 " + label}, targetRect)
		return nil

	case "volume-scrub":
		target := int(math.Round(cmd.DX))
		if target < 0 {
			target = 0
		} else if target > 100 {
			target = 100
		}
		applied, passthrough := coreAudioSetVolume(target, false)
		if applied {
			volumeCache.mu.Lock()
			volumeCache.volume = target
			volumeCache.muted = false
			volumeCache.fetched = time.Now()
			volumeCache.mu.Unlock()
		} else if passthrough {
			// HDMI / DisplayPort TV passthrough locks macOS master volume: smoothly control
			// the active webpage/Chrome video player's real volume (0..100%) instead!
			d.mu.Lock()
			d.hdmiVol = target
			d.hdmiMuted = (target == 0)
			d.volFallbackPend = target
			startWorker := !d.volFallbackBusy
			if startWorker {
				d.volFallbackBusy = true
			}
			d.mu.Unlock()
			if startWorker {
				go func() {
					for {
						d.mu.Lock()
						v := d.volFallbackPend
						d.volFallbackPend = -1
						if v < 0 {
							d.volFallbackBusy = false
							d.mu.Unlock()
							return
						}
						d.mu.Unlock()
						d.applyWebVideoVolume(v, v == 0)
					}
				}()
			}
		} else {
			d.mu.Lock()
			d.volFallbackPend = target
			startWorker := !d.volFallbackBusy
			if startWorker {
				d.volFallbackBusy = true
			}
			d.mu.Unlock()
			if startWorker {
				go func() {
					for {
						d.mu.Lock()
						v := d.volFallbackPend
						d.volFallbackPend = -1
						if v < 0 {
							d.volFallbackBusy = false
							d.mu.Unlock()
							return
						}
						d.mu.Unlock()
						_ = applySystemVolume("volume-set", strconv.Itoa(v))
					}
				}()
			}
		}
		d.mu.Lock()
		bounds := d.cachedBounds
		needSync := time.Since(d.lastVolSync) > 120*time.Millisecond
		if needSync {
			d.lastVolSync = time.Now()
		}
		d.mu.Unlock()
		isMuted := target == 0 && passthrough
		sendFloatingOSD(osdMessage{Kind: "volume", Value: target, Muted: isMuted}, bounds)
		if needSync {
			go d.controller.UpdateRuntime(func(s *State) {
				s.Volume = target
				s.Muted = isMuted
			})
		}
		return nil

	case "seek-scrub":
		delta := cmd.DX
		mode := int(math.Round(cmd.DY)) // 0 = preview, 1 = commit, 2 = cancel
		d.mu.Lock()
		bounds := d.cachedBounds
		cur := d.lastVideoCur
		dur := d.lastVideoDur
		d.mu.Unlock()
		if state.Screen != "site" || state.Hidden || !isOwnMainWindowOnScreen() {
			cur = 0
			dur = 0
		}
		if mode == 2 {
			sendFloatingOSD(osdMessage{Kind: "hide"}, bounds)
			return nil
		}
		if mode == 0 {
			sendFloatingOSD(osdMessage{
				Kind:      "seek",
				Delta:     delta,
				Current:   cur,
				Duration:  dur,
				Committed: false,
			}, bounds)
			return nil
		}
		// mode == 1: commit seek!
		if math.Abs(delta) < 1 {
			sendFloatingOSD(osdMessage{Kind: "hide"}, bounds)
			return nil
		}
		sendFloatingOSD(osdMessage{
			Kind:      "seek",
			Delta:     delta,
			Current:   cur,
			Duration:  dur,
			Committed: true,
		}, bounds)
		go d.commitSeekDelta(state, delta)
		return nil

	case "dock-swipe":
		return handleDockSwipe(cmd.Value, cmd.DX, cmd.DY)

	case "pinch-zoom":
		return handlePinchZoom(cmd.DX, cmd.DY, cmd.sessionGen)

	case "window-layout":
		noteRemoteInteraction()
		return applyWindowLayoutPreset(cmd.Value, uint32(max(0, int(cmd.DX))))

	case "key":
		noteRemoteInteraction()
		return postKeyCombo(cmd.Value)

	case "type-text":
		noteRemoteInteraction()
		if len(cmd.Value) > 16000 {
			return errors.New("输入内容过长")
		}
		deleteBack := int(math.Round(cmd.DX))
		if deleteBack < 0 {
			deleteBack = 0
		}
		return typeSystemTextWithDelete(cmd.Value, cmd.Submit, deleteBack)

	case "type-keys":
		noteRemoteInteraction()
		if len(cmd.Value) > 4000 {
			return errors.New("输入内容过长")
		}
		if err := postUnicodeText(cmd.Value); err != nil {
			return err
		}
		if cmd.Submit {
			time.Sleep(40 * time.Millisecond)
			return postKeyCombo("return")
		}
		return nil
	}
	return nil
}

func (d *desktop) execute(cmd Command, state State) error {
	switch cmd.Kind {
	case "pointer-settings":
		return mygo.Shell.OpenExternal("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")

	case "screen-settings":
		requestScreenRecordingAccess()
		return mygo.Shell.OpenExternal("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")

	case "sharing-settings":
		return mygo.Shell.OpenExternal("x-apple.systempreferences:com.apple.Sharing-Settings.extension")

	case "permissions-refresh":
		return nil

	case "volume-up", "volume-down", "volume-mute", "volume-set":
		_, _, hasSoftVol, okVol := coreAudioGetVolume()
		if okVol && !hasSoftVol {
			// HDMI passthrough TV: adjust real web video player volume/mute seamlessly!
			d.mu.Lock()
			vol := d.hdmiVol
			muted := d.hdmiMuted
			switch cmd.Kind {
			case "volume-up":
				vol = min(100, vol+8)
				muted = false
			case "volume-down":
				vol = max(0, vol-8)
				muted = (vol == 0)
			case "volume-mute":
				muted = !muted
			case "volume-set":
				if parsed, err := strconv.Atoi(strings.TrimSpace(cmd.Value)); err == nil {
					vol = max(0, min(100, parsed))
					muted = (vol == 0)
				}
			}
			d.hdmiVol = vol
			d.hdmiMuted = muted
			d.mu.Unlock()
			d.applyWebVideoVolume(vol, muted)
			d.controller.UpdateRuntime(func(s *State) {
				s.Volume = vol
				s.Muted = muted
			})
			d.showVolumeOSD(vol, muted)
			return nil
		}
		if err := applySystemVolume(cmd.Kind, cmd.Value); err != nil {
			return err
		}
		vol, muted := getSystemVolume()
		d.showVolumeOSD(vol, muted)
		return nil

	case "text-send":
		return d.sendTextToActivePage(cmd)

	case "open", "search":
		source := activeOrSelectedSource(state)
		urlToLoad := targetURL(cmd, state)
		if source.OpenInChrome {
			d.leaveActiveSite(true)
			// Close any old built-in tab for this same source so openTabs never duplicates it
			d.mu.Lock()
			oldBuiltin := d.tabs[source.ID]
			delete(d.tabs, source.ID)
			existingChrome := d.chromeTabs[source.ID]
			d.screen = "external"
			d.activeSource = source.ID
			d.mu.Unlock()
			if oldBuiltin != nil && oldBuiltin.view != nil && !oldBuiltin.view.IsDestroyed() {
				oldBuiltin.view.Destroy()
			}
			// If this Chrome --app window is already open (and this isn't a new search query),
			// switch straight to its existing FullScreen window without spawning a duplicate!
			if cmd.Kind == "open" && existingChrome != nil && existingChrome.winID != 0 {
				if focusChromeWindowByID(existingChrome.winID) {
					d.mu.Lock()
					existingChrome.lastUsed = time.Now()
					winID := existingChrome.winID
					d.mu.Unlock()
					d.publishTabList()
					disp := d.preferredDisplay()
					go moveChromeWindowToDisplay(winID, disp.Bounds, displayWorkOrBounds(disp))
					return nil
				}
			}
			d.mu.Lock()
			d.chromeTabs[source.ID] = &chromeTab{
				sourceID: source.ID,
				url:      urlToLoad,
				lastUsed: time.Now(),
			}
			d.mu.Unlock()
			d.publishTabList()
			return d.openInChrome(source.ID, urlToLoad)
		}
		d.wakeIfHidden()
		forceNavigate := cmd.Kind == "search"
		err := d.openSiteTab(source, urlToLoad, forceNavigate)
		if err == nil && (!isOwnMainWindowOnScreen() || !mygo.App.IsActive()) {
			d.bringLivingRoomToFront()
		}
		return err

	case "home":
		wasHidden := d.controller.Snapshot().Hidden
		exitedNativeFS := d.leaveActiveSite(true)
		if exitedNativeFS {
			// Wait for WebKit's native WKFullScreenWindowController Space exit animation to finish
			// landing back on Living Room's Space before swapping WebViews (eliminates desktop flashes!).
			deadline := time.Now().Add(950 * time.Millisecond)
			for time.Now().Before(deadline) {
				if isOwnMainWindowOnScreen() {
					break
				}
				time.Sleep(40 * time.Millisecond)
			}
			time.Sleep(80 * time.Millisecond)
		}
		d.mu.Lock()
		d.screen = "home"
		d.hudVisible = false
		d.mu.Unlock()
		if state.HeadlessMode && state.Hidden {
			d.syncKeepAwakeFor(state)
			return nil
		}
		hv, _ := d.ensureHomeView("/")
		if wasHidden {
			d.wakeFromBackgroundFor(state)
			if d.win != nil && !d.win.IsDestroyed() {
				d.win.Invalidate()
			}
			if hv != nil && !hv.IsDestroyed() {
				hv.Focus()
			}
		} else {
			if d.win != nil && !d.win.IsDestroyed() && d.win.IsMinimized() {
				d.win.Restore()
				d.minimized.Store(false)
			}
			if d.win != nil && !d.win.IsDestroyed() {
				d.win.Invalidate()
			}
			if hv != nil && !hv.IsDestroyed() {
				hv.Focus()
			}
			// ONLY invoke cross-Space window activation when Living Room is NOT already frontmost on screen.
			// Calling Show/Focus/activateIgnoringOtherApps on an already-active FullScreen window causes
			// macOS Spaces to flash to the desktop and back!
			if !isOwnMainWindowOnScreen() || !mygo.App.IsActive() {
				d.bringLivingRoomToFront()
				if hv != nil && !hv.IsDestroyed() {
					hv.Focus()
				}
			}
		}
		d.syncKeepAwakeFor(state)

	case "hide":
		d.hideToBackgroundFor(state)

	case "wake":
		d.wakeFromBackgroundFor(state)

	case "open-setup":
		d.openSetupWindowFor(cmd.Value, state)

	case "headless-mode":
		if state.HeadlessMode && cmd.Target != "keep-window" {
			d.hideToBackgroundFor(state)
		} else {
			if state.HeadlessMode && d.win != nil && !d.win.IsDestroyed() && d.win.IsFullScreen() {
				d.mu.Lock()
				d.wasFullScreen = false
				d.mu.Unlock()
				d.win.SetFullScreen(false)
			}
			d.syncActivationPolicyFor(state)
		}

	case "hide-dock":
		d.syncActivationPolicyFor(state)

	case "quit":
		d.mu.Lock()
		d.quitting = true
		d.mu.Unlock()
		d.releaseKeepAwake()
		mygo.App.Quit()

	case "hud":
		d.showHUD(5 * time.Second)

	case "close-tab":
		d.closeTab(cmd.Value)

	case "back":
		if state.Screen == "external" || state.Hidden || !isOwnMainWindowOnScreen() {
			if state.InVideoFullscreen {
				_ = postKey("escape")
				d.controller.UpdateRuntime(func(s *State) { s.InVideoFullscreen = false })
				return nil
			}
			return postKeyFlags("leftbracket", cgFlagCommand)
		}
		if state.Screen != "site" {
			return nil
		}
		tab := d.getActiveTab()
		if tab == nil || tab.view == nil || tab.view.IsDestroyed() {
			return nil
		}
		// Smart Back: exit video fullscreen first instead of leaving the video page!
		if status := d.probePageStatus(tab.view.Page()); status.inFullscreen {
			_, _ = d.evalBridge(tab.view.Page(), "exit-fullscreen", nil, 1500*time.Millisecond)
			_ = postKey("escape")
			d.controller.UpdateRuntime(func(s *State) { s.InVideoFullscreen = false })
			return nil
		}
		if tab.view.Page().CanGoBack() {
			tab.view.Page().GoBack()
			return nil
		}
		// Already at first page of this site -> go home smoothly
		go d.controller.Send(Command{Kind: "home"})

	case "fullscreen":
		if state.Hidden || d.isWindowNotOnScreen() || !isOwnMainWindowOnScreen() || (state.Screen == "external" && !mygo.App.IsActive()) {
			return postKeyFlags("f", cgFlagControl|cgFlagCommand)
		}
		if d.win != nil && !d.win.IsDestroyed() {
			d.win.ToggleFullScreen()
		}

	case "exit-fullscreen":
		if state.Hidden || d.isWindowNotOnScreen() || !isOwnMainWindowOnScreen() || (state.Screen == "external" && !mygo.App.IsActive()) {
			_ = postKey("escape")
			d.controller.UpdateRuntime(func(s *State) { s.InVideoFullscreen = false })
			return nil
		}
		// If currently in HTML5 video fullscreen, exit video fullscreen first;
		// otherwise exit macOS window fullscreen so the native title bar appears.
		if state.Screen == "site" {
			if tab := d.getActiveTab(); tab != nil && tab.view != nil && !tab.view.IsDestroyed() {
				if status := d.probePageStatus(tab.view.Page()); status.inFullscreen {
					_, _ = d.evalBridge(tab.view.Page(), "exit-fullscreen", nil, 1500*time.Millisecond)
					_ = postKey("escape")
					d.controller.UpdateRuntime(func(s *State) { s.InVideoFullscreen = false })
					return nil
				}
			}
		}
		if d.win != nil && !d.win.IsDestroyed() && d.win.IsFullScreen() {
			d.win.SetFullScreen(false)
		}

	case "video-fullscreen":
		if state.Screen != "site" || state.Hidden || !isOwnMainWindowOnScreen() {
			_, _ = focusFrontmostChromeVideoPlayer()
			err := postKey("f")
			if err == nil {
				nextFS := !state.InVideoFullscreen
				d.controller.UpdateRuntime(func(s *State) { s.InVideoFullscreen = nextFS })
			}
			return err
		}
		tab := d.getActiveTab()
		if tab == nil || tab.view == nil || tab.view.IsDestroyed() {
			return postKey("f")
		}
		res, err := d.evalBridge(tab.view.Page(), "video-fullscreen", nil, 3*time.Second)
		if err != nil {
			return postKey("f")
		}
		if inFS, ok := res["inFullscreen"].(bool); ok {
			d.controller.UpdateRuntime(func(s *State) { s.InVideoFullscreen = inFS })
		}

	case "reload":
		if state.Screen != "site" || state.Hidden || !isOwnMainWindowOnScreen() {
			return postKeyFlags("r", cgFlagCommand)
		}
		if tab := d.getActiveTab(); tab != nil && tab.view != nil && !tab.view.IsDestroyed() {
			tab.view.Page().Reload()
		}

	case "browser":
		address := ""
		source := activeOrSelectedSource(state)
		if tab := d.getActiveTab(); tab != nil && tab.view != nil && !tab.view.IsDestroyed() {
			address = tab.view.Page().URL()
		}
		if address == "" {
			address = source.URL
		}
		if !allowedSiteURL(address, remoteServerPort) {
			return errors.New("当前页面不能在外部浏览器打开")
		}
		d.leaveActiveSite(true)
		d.mu.Lock()
		d.screen = "external"
		d.activeSource = source.ID
		d.chromeTabs[source.ID] = &chromeTab{
			sourceID: source.ID,
			url:      address,
			lastUsed: time.Now(),
		}
		d.mu.Unlock()
		d.publishTabList()
		return d.openInChrome(source.ID, address)

	case "play":
		if state.Screen != "site" || state.Hidden || !isOwnMainWindowOnScreen() {
			_, _ = focusFrontmostChromeVideoPlayer()
			return postKey("space")
		}
		tab := d.getActiveTab()
		if tab == nil || tab.view == nil || tab.view.IsDestroyed() {
			return postKey("space")
		}
		_, err := d.evalBridge(tab.view.Page(), "play", nil, 3*time.Second)
		if err != nil {
			return postKey("space")
		}
		return nil

	case "seek":
		delta, _ := strconv.ParseFloat(cmd.Value, 64)
		if delta == 0 {
			delta = 10
		}
		if state.Screen != "site" || state.Hidden || !isOwnMainWindowOnScreen() {
			d.commitSeekDelta(state, delta)
			return nil
		}
		tab := d.getActiveTab()
		if tab == nil || tab.view == nil || tab.view.IsDestroyed() {
			d.commitSeekDelta(state, delta)
			return nil
		}
		_, err := d.evalBridge(tab.view.Page(), "seek", delta, 3*time.Second)
		if err != nil {
			d.commitSeekDelta(state, delta)
			return nil
		}
		return nil

	case "left", "right", "up", "down", "select":
		if state.Screen == "site" {
			tab := d.getActiveTab()
			if tab != nil && tab.view != nil && !tab.view.IsDestroyed() {
				_, err := d.evalBridge(tab.view.Page(), cmd.Kind, nil, 3*time.Second)
				return err
			}
		}

	case "display-select":
		var id int64
		fmt.Sscanf(cmd.Value, "%d", &id)
		d.moveToDisplay(id)

	case "keep-awake":
		d.syncKeepAwakeFor(state)

	case "lock-screen":
		lockMacScreenNow()

	case "source-delete":
		d.closeTab(cmd.Value)
	}
	return nil
}

func (d *desktop) openSiteTab(source Source, urlToLoad string, forceNavigate bool) error {
	d.ensureOnTargetDisplay()
	// Pause previously active tab if switching directly to another site
	d.mu.Lock()
	prevID := d.activeSource
	prevScreen := d.screen
	d.mu.Unlock()
	if prevScreen == "site" && prevID != "" && prevID != source.ID {
		if d.leaveActiveSite(true) {
			deadline := time.Now().Add(950 * time.Millisecond)
			for time.Now().Before(deadline) {
				if isOwnMainWindowOnScreen() {
					break
				}
				time.Sleep(40 * time.Millisecond)
			}
			time.Sleep(80 * time.Millisecond)
		}
	}

	d.mu.Lock()
	tab, exists := d.tabs[source.ID]
	d.mu.Unlock()

	if !exists || tab.view == nil || tab.view.IsDestroyed() {
		d.evictOldestTabIfNeeded()
		view, err := d.win.NewWebView(mygo.WebViewOptions{
			URL:             urlToLoad,
			BackgroundColor: "#07080d",
			Page: mygo.PageOptions{
				Untrusted:        true,
				Autoplay:         mygo.AutoplayAllow,
				PictureInPicture: true,
				UserAgentSuffix:  d.userAgentSuffix,
			},
		})
		if err != nil {
			return fmt.Errorf("打开网页失败：%w", err)
		}

		tab = &siteTab{
			sourceID: source.ID,
			view:     view,
			title:    source.Name,
			url:      urlToLoad,
			loading:  true,
			lastUsed: time.Now(),
		}

		page := view.Page()
		page.OnWillNavigate(func(ev *mygo.NavigateEvent) {
			if !allowedSiteURL(ev.URL, remoteServerPort) {
				ev.PreventDefault()
			}
		})
		page.SetWindowOpenHandler(func(req mygo.WindowOpenRequest) *mygo.WindowOptions {
			// Allow same-site links (e.g. Bilibili video cards) to open in-tab,
			// while blocking cross-origin popunder ads on third-party movie sites.
			if allowedSiteURL(req.URL, remoteServerPort) && sameBaseDomain(page.URL(), req.URL) {
				_ = page.LoadURL(req.URL)
			}
			return nil
		})
		page.OnPageTitleUpdated(func(ev *mygo.TitleEvent) {
			title := strings.TrimSpace(ev.Title)
			go func() {
				d.mu.Lock()
				tab.title = title
				d.mu.Unlock()
				d.publishTabList()
			}()
		})
		page.OnDidNavigate(func(u string) {
			canBack := page.CanGoBack()
			go func() {
				d.mu.Lock()
				tab.url = u
				tab.loadError = ""
				tab.canGoBack = canBack
				tab.loading = true
				d.mu.Unlock()
				d.publishTabList()
				if d.win != nil && !d.win.IsDestroyed() {
					d.win.Invalidate()
				}
			}()
		})
		page.OnDidFinishLoad(func() {
			u := page.URL()
			canBack := page.CanGoBack()
			go func() {
				d.mu.Lock()
				tab.url = u
				tab.loadError = ""
				tab.canGoBack = canBack
				tab.loading = false
				d.mu.Unlock()
				d.publishTabList()
				if d.win != nil && !d.win.IsDestroyed() {
					d.win.Invalidate()
				}
			}()
		})
		page.OnDidFailLoad(func(loadErr *mygo.LoadError) {
			if loadErr == nil || loadErr.Code == -999 {
				return
			}
			msg := fmt.Sprintf("%s（%s）— 可在手机端「管理网站」更新网址", loadErr.Description, loadErr.URL)
			go func() {
				d.mu.Lock()
				tab.loading = false
				tab.loadError = msg
				d.mu.Unlock()
				d.publishTabList()
				if d.win != nil && !d.win.IsDestroyed() {
					d.win.Invalidate()
				}
			}()
		})
		page.OnAudibleChanged(func(audible bool) {
			go func() {
				d.mu.Lock()
				tab.audible = audible
				d.mu.Unlock()
				d.publishTabList()
			}()
		})

		d.mu.Lock()
		d.tabs[source.ID] = tab
		d.mu.Unlock()
	} else {
		tab.lastUsed = time.Now()
		if forceNavigate {
			_ = tab.view.Page().LoadURL(urlToLoad)
		}
	}

	d.mu.Lock()
	d.activeSource = source.ID
	d.screen = "site"
	d.mu.Unlock()

	d.win.Invalidate()
	tab.view.Focus()
	d.publishTabList()
	d.syncKeepAwake()
	return nil
}

func (d *desktop) evictOldestTabIfNeeded() {
	var evictedView *mygo.WebView
	d.mu.Lock()
	if len(d.tabs) >= maxKeptTabs {
		var oldestID string
		var oldestTime time.Time
		for id, t := range d.tabs {
			if id == d.activeSource {
				continue
			}
			if oldestID == "" || t.lastUsed.Before(oldestTime) {
				oldestID = id
				oldestTime = t.lastUsed
			}
		}
		if oldestID != "" {
			if t := d.tabs[oldestID]; t != nil {
				evictedView = t.view
			}
			delete(d.tabs, oldestID)
		}
	}
	d.mu.Unlock()

	// CRITICAL: Destroy WebView OUTSIDE d.mu.Lock() because Destroy() dispatches synchronously
	// onto macOS com.apple.main-thread, which can also read d.mu during render/callbacks!
	if evictedView != nil && !evictedView.IsDestroyed() {
		evictedView.Destroy()
	}
}

func (d *desktop) closeTab(sourceID string) {
	d.mu.Lock()
	if sourceID == "" {
		sourceID = d.activeSource
	}
	ct := d.chromeTabs[sourceID]
	isChromeTab := ct != nil
	tab := d.tabs[sourceID]
	wasActive := d.activeSource == sourceID
	wasExternalActive := wasActive && d.screen == "external"
	d.mu.Unlock()

	if isChromeTab {
		// Surgically close ONLY this tracked Chrome --app window via AXCloseButton (leaving other
		// Chrome --app tabs and the user's normal Chrome windows completely untouched!).
		d.mu.Lock()
		winID := ct.winID
		delete(d.chromeTabs, sourceID)
		if wasActive {
			d.activeSource = ""
			d.screen = "home"
			d.hudVisible = false
		}
		d.mu.Unlock()
		d.publishTabList()

		go func() {
			closed, switchedSpace := closeChromeWindowByID(winID)
			if !closed && wasExternalActive {
				_ = exec.Command("/usr/bin/open", "-a", "Google Chrome").Run()
				time.Sleep(350 * time.Millisecond)
				_ = postKeyFlags("w", cgFlagCommand)
			}
			if wasExternalActive || switchedSpace {
				// Wait for macOS fullscreen Space-close animation (~800ms) so activating Living Room isn't ignored.
				time.Sleep(850 * time.Millisecond)
				if !d.isBackgroundSuppressed() {
					if d.win != nil && !d.win.IsDestroyed() {
						d.win.Invalidate()
					}
					if !isOwnMainWindowOnScreen() || !mygo.App.IsActive() {
						d.bringLivingRoomToFront()
					}
					if wasExternalActive {
						if hv := d.getHomeView(); hv != nil {
							hv.Focus()
						}
					}
				}
			}
		}()
		return
	}

	// Exit HTML5 video fullscreen synchronously ONLY if this was the currently active tab.
	if wasActive && tab != nil && tab.view != nil && !tab.view.IsDestroyed() {
		_, _ = d.evalBridge(tab.view.Page(), "exit-fullscreen", nil, 450*time.Millisecond)
		_, _ = d.evalBridge(tab.view.Page(), "pause", nil, 350*time.Millisecond)
	}

	// Synchronously remove tab and switch state back to home BEFORE publishTabList so
	// the UI updates immediately on the very first click (never needing a second click).
	d.mu.Lock()
	delete(d.tabs, sourceID)
	if wasActive {
		d.activeSource = ""
		d.screen = "home"
		d.hudVisible = false
	}
	d.mu.Unlock()

	if d.win != nil && !d.win.IsDestroyed() {
		d.win.Invalidate()
	}
	if wasActive && !d.controller.Snapshot().Hidden {
		if hv, _ := d.ensureHomeView("/"); hv != nil && !hv.IsDestroyed() {
			hv.Focus()
		}
	}
	d.publishTabList()

	// Pause (if background) & destroy the detached WebView cleanly without blocking UI response.
	if tab != nil && tab.view != nil && !tab.view.IsDestroyed() {
		v := tab.view
		bg := !wasActive
		time.AfterFunc(120*time.Millisecond, func() {
			if !v.IsDestroyed() {
				if bg {
					_, _ = d.evalBridge(v.Page(), "pause", nil, 250*time.Millisecond)
				}
				v.Destroy()
			}
		})
	}
}

func (d *desktop) leaveActiveSite(pause bool) bool {
	tab := d.getActiveTab()
	if tab == nil || tab.view == nil || tab.view.IsDestroyed() {
		return false
	}
	page := tab.view.Page()
	// Smoothly exit HTML5 video fullscreen first so macOS never gets stuck in a fullscreen space.
	res, err := d.evalBridge(page, "exit-fullscreen", nil, 800*time.Millisecond)
	exitedNativeFS := false
	if err == nil {
		if v, ok := res["nativeFullscreen"].(bool); ok && v {
			exitedNativeFS = true
		}
	}
	if pause {
		_, _ = d.evalBridge(page, "pause", nil, 800*time.Millisecond)
	}
	return exitedNativeFS
}

func (d *desktop) hideToBackground() {
	d.hideToBackgroundFor(d.controller.Snapshot())
}

func (d *desktop) hideToBackgroundFor(state State) {
	d.hiding.Store(true)
	d.hideGen.Add(1)
	defer d.hiding.Store(false)

	d.mu.Lock()
	inExternal := d.screen == "external"
	d.mu.Unlock()
	if inExternal {
		// Hide Chrome cleanly as well when putting the TV to background.
		_ = exec.Command("/usr/bin/open", "-a", "Google Chrome").Run()
		time.Sleep(120 * time.Millisecond)
		_ = postKeyFlags("h", cgFlagCommand)
	}
	d.leaveActiveSite(true)
	d.releaseKeepAwake()
	d.mu.Lock()
	d.hudVisible = false
	d.mu.Unlock()

	if d.win == nil || d.win.IsDestroyed() {
		d.syncActivationPolicyFor(state)
		return
	}
	wasFS := d.win.IsFullScreen()
	d.mu.Lock()
	if state.HeadlessMode {
		d.wasFullScreen = false
	} else {
		d.wasFullScreen = wasFS
	}
	d.mu.Unlock()

	if wasFS {
		d.waitForLeaveFullScreen(850 * time.Millisecond)
	}

	d.minimized.Store(false)
	d.win.Hide()
	if !state.HideDockIcon {
		mygo.App.Hide()
	}
	d.syncActivationPolicyFor(state)
}

func (d *desktop) wakeIfHidden() {
	snap := d.controller.Snapshot()
	if snap.Hidden {
		snap.Hidden = false
		d.wakeFromBackgroundFor(snap)
	}
}

func (d *desktop) wakeFromBackground() {
	d.wakeFromBackgroundFor(d.controller.Snapshot())
}

func (d *desktop) wakeFromBackgroundFor(state State) {
	if d.win == nil || d.win.IsDestroyed() {
		return
	}
	d.mu.Lock()
	wantFS := d.wasFullScreen
	screen := d.screen
	activeTab := d.tabs[d.activeSource]
	d.mu.Unlock()

	if state.HeadlessMode || state.HideDockIcon {
		wantFS = false
	}
	if screen != "site" {
		_, _ = d.ensureHomeView("/")
	}

	if d.win.IsMinimized() {
		d.win.Restore()
		d.minimized.Store(false)
	}
	if mygo.App.IsHidden() {
		mygo.App.Show()
	}
	if !wantFS {
		d.syncActivationPolicyFor(state)
	}
	mygo.App.Focus()

	target := d.preferredDisplay()
	if state.HeadlessMode && state.DisplayID == 0 {
		target = mygo.Screen.PrimaryDisplay()
	}
	if !d.win.IsVisible() {
		d.win.Show()
	}
	d.placeWindowOnDisplay(target, wantFS, false)
	d.win.Focus()
	if screen == "site" && activeTab != nil && activeTab.view != nil && !activeTab.view.IsDestroyed() {
		activeTab.view.Focus()
	} else if hv := d.getHomeView(); hv != nil {
		hv.Focus()
	}
	d.syncKeepAwakeFor(state)
	d.syncActivationPolicyFor(state)
}

func rectCenterInside(r, outer mygo.Rectangle) bool {
	if r.Width <= 0 || r.Height <= 0 || outer.Width <= 0 || outer.Height <= 0 {
		return false
	}
	cx := r.X + r.Width/2
	cy := r.Y + r.Height/2
	return cx >= outer.X && cx < outer.X+outer.Width && cy >= outer.Y && cy < outer.Y+outer.Height
}

func displayWorkOrBounds(disp mygo.Display) mygo.Rectangle {
	if disp.WorkArea.Width > 0 && disp.WorkArea.Height > 0 {
		return disp.WorkArea
	}
	return disp.Bounds
}

// insetRectForArea returns a safe titled-window frame strictly inside area
// (leaving generous margin from menu bar / dock / display edges) so macOS AppKit's
// constrainFrameRect:toScreen: NEVER clamps the window back to the primary display.
func insetRectForArea(area mygo.Rectangle) mygo.Rectangle {
	if area.Width <= 0 || area.Height <= 0 {
		return mygo.Rectangle{X: 80, Y: 80, Width: 1120, Height: 680}
	}
	w := min(max(area.Width-120, 960), 1280)
	h := min(max(area.Height-120, 600), 740)
	if w > area.Width-24 {
		w = max(320, area.Width-24)
	}
	if h > area.Height-24 {
		h = max(240, area.Height-24)
	}
	x := area.X + (area.Width-w)/2
	y := area.Y + (area.Height-h)/2
	return mygo.Rectangle{X: x, Y: y, Width: w, Height: h}
}

func insetRectForDisplay(disp mygo.Display) mygo.Rectangle {
	return insetRectForArea(displayWorkOrBounds(disp))
}

func (d *desktop) preferredDisplay() mygo.Display {
	displays := mygo.Screen.Displays()
	prefID, prefLabel := d.controller.PreferredDisplay()
	target := d.pickDisplay(displays, prefID, prefLabel)
	// Backfill displayLabel for existing configs that only persisted displayId,
	// so future HDMI replugs match by display name even if CoreGraphics reassigns IDs.
	if prefID != 0 && prefLabel == "" && target.ID == prefID && strings.TrimSpace(target.Label) != "" {
		d.controller.SetDisplayLabel(target.Label)
	}
	return target
}

func (d *desktop) placeWindowOnDisplay(target mygo.Display, enterFS bool, abortIfSuppressed bool) {
	d.displayMoveMu.Lock()
	defer d.displayMoveMu.Unlock()

	if d.win == nil || d.win.IsDestroyed() || target.Bounds.Width <= 0 || target.Bounds.Height <= 0 {
		return
	}
	if abortIfSuppressed && d.isBackgroundSuppressed() {
		return
	}

	if rectCenterInside(d.win.Bounds(), target.Bounds) {
		if enterFS && !d.win.IsFullScreen() && !(abortIfSuppressed && d.isBackgroundSuppressed()) {
			d.win.SetFullScreen(true)
		}
		d.refreshCachedBounds()
		return
	}

	if d.win.IsFullScreen() {
		d.waitForLeaveFullScreen(950 * time.Millisecond)
		time.Sleep(100 * time.Millisecond)
		if d.win == nil || d.win.IsDestroyed() || (abortIfSuppressed && d.isBackgroundSuppressed()) {
			return
		}
	}

	inset := insetRectForDisplay(target)
	d.win.SetBounds(inset)
	if abortIfSuppressed && d.isBackgroundSuppressed() {
		return
	}
	d.win.Show()
	time.Sleep(70 * time.Millisecond)

	if d.win == nil || d.win.IsDestroyed() || (abortIfSuppressed && d.isBackgroundSuppressed()) {
		return
	}

	// Re-apply once if macOS shifted coordinates across a 2x Retina <-> 1x HDMI scale transition.
	if !rectCenterInside(d.win.Bounds(), target.Bounds) {
		d.win.SetBounds(inset)
		time.Sleep(90 * time.Millisecond)
	}

	if d.win == nil || d.win.IsDestroyed() || (abortIfSuppressed && d.isBackgroundSuppressed()) {
		return
	}

	d.win.Show()
	d.win.Focus()
	if enterFS {
		time.Sleep(160 * time.Millisecond)
		if d.win != nil && !d.win.IsDestroyed() && !d.win.IsFullScreen() &&
			!(abortIfSuppressed && d.isBackgroundSuppressed()) && !d.minimized.Load() {
			d.win.SetFullScreen(true)
		}
	}
	d.refreshCachedBounds()
}

func (d *desktop) ensureOnTargetDisplay() {
	if d.isBackgroundSuppressed() {
		return
	}
	target := d.preferredDisplay()
	if target.Bounds.Width <= 0 || target.Bounds.Height <= 0 {
		return
	}
	if rectCenterInside(d.win.Bounds(), target.Bounds) {
		return
	}
	d.mu.Lock()
	wantFS := d.wasFullScreen
	d.mu.Unlock()
	if d.win.IsFullScreen() {
		wantFS = true
	}
	if d.controller.Snapshot().HideDockIcon && !d.win.IsFullScreen() {
		wantFS = false
	}
	d.placeWindowOnDisplay(target, wantFS, true)
}

func (d *desktop) moveToDisplay(displayID int64) {
	if d.win == nil || d.win.IsDestroyed() {
		return
	}
	displays := mygo.Screen.Displays()
	target := d.pickDisplay(displays, displayID, "")
	if target.Bounds.Width <= 0 {
		return
	}

	d.mu.Lock()
	inExternal := d.screen == "external"
	var activeChromeWinID uint32
	if inExternal {
		if ct := d.chromeTabs[d.activeSource]; ct != nil {
			activeChromeWinID = ct.winID
		}
	}
	wantFS := d.wasFullScreen
	d.mu.Unlock()

	if !d.isBackgroundSuppressed() {
		if d.win.IsFullScreen() {
			wantFS = true
		}
		if d.controller.Snapshot().HideDockIcon && !d.win.IsFullScreen() {
			wantFS = false
		}
		d.placeWindowOnDisplay(target, wantFS, true)
	}

	if activeChromeWinID != 0 {
		go moveChromeWindowToDisplay(activeChromeWinID, target.Bounds, displayWorkOrBounds(target))
	}
}

func isLoungeVirtualDisplayLabel(label string) bool {
	return strings.Contains(strings.ToLower(label), "lounge virtual")
}

func (d *desktop) pickDisplay(displays []mygo.Display, preferredID int64, preferredLabel string) mygo.Display {
	if len(displays) == 0 {
		return mygo.Screen.PrimaryDisplay()
	}
	if preferredID != 0 {
		for _, disp := range displays {
			if disp.ID == preferredID && !isLoungeVirtualDisplayLabel(disp.Label) {
				return disp
			}
		}
	}
	if trimmed := strings.TrimSpace(preferredLabel); trimmed != "" {
		for _, disp := range displays {
			if strings.EqualFold(strings.TrimSpace(disp.Label), trimmed) && !isLoungeVirtualDisplayLabel(disp.Label) {
				return disp
			}
		}
	}
	// Prefer a real physical external display (TV) automatically if one is connected.
	// Never hijack the transient phone-only Lounge Virtual Display!
	for _, disp := range displays {
		if !disp.Internal && !isLoungeVirtualDisplayLabel(disp.Label) {
			return disp
		}
	}
	for _, disp := range displays {
		if disp.Primary && !isLoungeVirtualDisplayLabel(disp.Label) {
			return disp
		}
	}
	return displays[0]
}

func (d *desktop) syncDisplays() {
	raw := mygo.Screen.Displays()
	out := make([]DisplayInfo, 0, len(raw))
	for i, disp := range raw {
		label := strings.TrimSpace(disp.Label)
		if isLoungeVirtualDisplayLabel(label) {
			continue
		}
		if label == "" {
			if disp.Internal {
				label = "Mac 内置屏幕"
			} else {
				label = fmt.Sprintf("外接显示器 %d", i+1)
			}
		}
		out = append(out, DisplayInfo{
			ID:       disp.ID,
			Label:    label,
			Primary:  disp.Primary,
			Internal: disp.Internal,
			Width:    disp.Bounds.Width,
			Height:   disp.Bounds.Height,
		})
	}
	d.controller.UpdateRuntime(func(s *State) {
		s.Displays = out
	})
}

func (d *desktop) syncKeepAwake() {
	d.syncKeepAwakeFor(d.controller.Snapshot())
}

func (d *desktop) syncKeepAwakeFor(snap State) {
	wantAwake := snap.KeepAwake && !snap.Hidden && !d.minimized.Load()
	d.mu.Lock()
	hasRel := d.keepAwakeRel != nil
	var toRelease func()
	if !wantAwake && hasRel {
		toRelease = d.keepAwakeRel
		d.keepAwakeRel = nil
	}
	d.mu.Unlock()

	if toRelease != nil {
		toRelease()
		return
	}
	if wantAwake && !hasRel {
		rel := mygo.Power.KeepAwake("Living Room TV Playback", true)
		d.mu.Lock()
		if d.keepAwakeRel == nil && !d.quitting {
			d.keepAwakeRel = rel
			rel = nil
		}
		d.mu.Unlock()
		if rel != nil {
			rel()
		}
	}
}

func (d *desktop) releaseKeepAwake() {
	d.mu.Lock()
	rel := d.keepAwakeRel
	d.keepAwakeRel = nil
	d.mu.Unlock()
	if rel != nil {
		rel()
	}
}

func (d *desktop) getActiveTab() *siteTab {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.activeSource == "" {
		return nil
	}
	return d.tabs[d.activeSource]
}

func (d *desktop) publishTabList() {
	snap := d.controller.Snapshot()
	sourceByID := make(map[string]Source, len(snap.Sources))
	for _, s := range snap.Sources {
		sourceByID[s.ID] = s
	}

	d.mu.Lock()
	tabs := make([]TabInfo, 0, len(d.tabs)+len(d.chromeTabs))
	var currentTitle, currentURL string
	var canGoBack bool
	for id, ct := range d.chromeTabs {
		if src, ok := sourceByID[id]; ok {
			tabs = append(tabs, TabInfo{
				SourceID: src.ID,
				Name:     src.Name + "（Chrome）",
				Title:    "正在 Chrome 全屏运行",
				URL:      ct.url,
				Color:    src.Color,
				Icon:     src.Icon,
			})
		}
	}
	for id, t := range d.tabs {
		if _, isChrome := d.chromeTabs[id]; isChrome {
			continue
		}
		src, ok := sourceByID[id]
		if !ok {
			continue
		}
		title := t.title
		if title == "" {
			title = src.Name
		}
		tabs = append(tabs, TabInfo{
			SourceID:  id,
			Name:      src.Name,
			Title:     title,
			URL:       t.url,
			Color:     src.Color,
			Icon:      src.Icon,
			CanGoBack: t.canGoBack,
			Audible:   t.audible,
			Loading:   t.loading,
		})
		if id == d.activeSource {
			currentTitle = title
			currentURL = t.url
			canGoBack = t.canGoBack
		}
	}
	d.mu.Unlock()

	d.controller.UpdateRuntime(func(s *State) {
		s.OpenTabs = tabs
		if s.Screen == "site" {
			s.CurrentTitle = currentTitle
			s.CurrentURL = currentURL
			s.CanGoBack = canGoBack
		} else {
			s.CurrentTitle = ""
			s.CurrentURL = ""
			s.CanGoBack = false
		}
	})
}

type pageStatus struct {
	inFullscreen bool
	hasVideo     bool
	playing      bool
	currentTime  float64
	duration     float64
}

func (d *desktop) commitSeekDelta(state State, delta float64) {
	if state.Screen == "site" && !state.Hidden && isOwnMainWindowOnScreen() {
		if tab := d.getActiveTab(); tab != nil && tab.view != nil && !tab.view.IsDestroyed() {
			if _, err := d.evalBridge(tab.view.Page(), "seek", delta, 2*time.Second); err == nil {
				d.mu.Lock()
				if d.lastVideoDur > 0 {
					d.lastVideoCur = math.Max(0, math.Min(d.lastVideoDur, d.lastVideoCur+delta))
				}
				d.mu.Unlock()
				return
			}
		}
	}

	// Cancel any previous in-flight arrow-key seek burst if the user immediately scrubs again.
	d.mu.Lock()
	d.seekGen++
	myGen := d.seekGen
	var activeChromeURL string
	if ct := d.chromeTabs[d.activeSource]; ct != nil {
		activeChromeURL = ct.url
	}
	d.mu.Unlock()

	// Ensure Chrome's video player / cross-origin iframe (e.g. 7movies' embed.vidrift.net
	// where fs=parent steals keyboard focus to the parent page) has focus WITHOUT clicking/pausing!
	webURL, _ := focusFrontmostChromeVideoPlayer()

	// Determine per-arrow-tap step: 7movies (vidrift), Netflix, and Disney+ jump 10s per arrow tap;
	// YouTube, Bilibili, Douyin, and most native players jump 5s per arrow tap.
	stepSec := 5.0
	hint := strings.ToLower(webURL + " " + activeChromeURL)
	if strings.Contains(hint, "vidrift") ||
		strings.Contains(hint, "7movies") ||
		strings.Contains(hint, "netflix.com") ||
		strings.Contains(hint, "disneyplus.com") {
		stepSec = 10.0
	}

	key := "right"
	if delta < 0 {
		key = "left"
	}
	steps := int(math.Round(math.Abs(delta) / stepSec))
	if steps < 1 {
		steps = 1
	}
	if steps > 24 {
		steps = 24
	}
	for i := 0; i < steps; i++ {
		d.mu.Lock()
		stale := d.seekGen != myGen
		d.mu.Unlock()
		if stale {
			return
		}
		_ = postKey(key)
		if i+1 < steps {
			time.Sleep(45 * time.Millisecond)
		}
	}
}

func (d *desktop) probePageStatus(page *mygo.Page) pageStatus {
	res, err := d.evalBridge(page, "status", nil, 450*time.Millisecond)
	if err != nil {
		return pageStatus{}
	}
	st := pageStatus{}
	if v, ok := res["inFullscreen"].(bool); ok {
		st.inFullscreen = v
	}
	if v, ok := res["hasVideo"].(bool); ok {
		st.hasVideo = v
	}
	if v, ok := res["playing"].(bool); ok {
		st.playing = v
	}
	if v, ok := res["currentTime"].(float64); ok && !math.IsNaN(v) && !math.IsInf(v, 0) {
		st.currentTime = v
	}
	if v, ok := res["duration"].(float64); ok && !math.IsNaN(v) && !math.IsInf(v, 0) {
		st.duration = v
	}
	return st
}

func (d *desktop) interaction() Interaction {
	res := Interaction{PointerReady: pointerPermissionFast()}
	snap := d.controller.Snapshot()
	if snap.Screen != "site" || snap.Hidden {
		res.Input = probeSystemFocusedInput()
		return res
	}
	tab := d.getActiveTab()
	if tab == nil || tab.view == nil || tab.view.IsDestroyed() {
		res.Input = probeSystemFocusedInput()
		return res
	}
	// Sync live video fullscreen state + playback timestamp so iPhone auto-enables 2-finger Volume/Seek!
	st := d.probePageStatus(tab.view.Page())
	d.mu.Lock()
	d.lastVideoCur = st.currentTime
	d.lastVideoDur = st.duration
	d.mu.Unlock()
	if st.inFullscreen != snap.InVideoFullscreen ||
		math.Abs(st.duration-snap.VideoDuration) > 1.5 ||
		(st.inFullscreen && math.Abs(st.currentTime-snap.VideoCurrentTime) >= 2.0) {
		go d.controller.UpdateRuntime(func(s *State) {
			s.InVideoFullscreen = st.inFullscreen
			s.VideoCurrentTime = st.currentTime
			s.VideoDuration = st.duration
		})
	}
	out, err := d.evalBridge(tab.view.Page(), "text-inspect", nil, 350*time.Millisecond)
	if err == nil {
		if rawInput, ok := out["input"]; ok && rawInput != nil {
			b, err := json.Marshal(rawInput)
			if err == nil {
				var target TextTarget
				if json.Unmarshal(b, &target) == nil && target.ID != "" {
					res.Input = &target
				}
			}
		}
	}
	if res.Input == nil {
		res.Input = probeSystemFocusedInput()
	}
	return res
}

func (d *desktop) sendTextToActivePage(cmd Command) error {
	snap := d.controller.Snapshot()
	// If targeting a built-in Living Room WebView DOM input directly, use fast JS injection.
	if snap.Screen == "site" && !snap.Hidden && cmd.Target != "" && !strings.HasPrefix(cmd.Target, "sys:") {
		if tab := d.getActiveTab(); tab != nil && tab.view != nil && !tab.view.IsDestroyed() {
			payload := map[string]any{
				"target": cmd.Target,
				"value":  cmd.Value,
				"submit": cmd.Submit,
			}
			if _, err := d.evalBridge(tab.view.Page(), "text-send", payload, 2500*time.Millisecond); err == nil {
				return nil
			}
		}
	}
	// Otherwise inject universally into whichever macOS app currently has focus!
	return typeSystemText(cmd.Value, cmd.Submit)
}

func (d *desktop) evalBridge(page *mygo.Page, action string, payload any, timeout time.Duration) (map[string]any, error) {
	actionJSON, _ := json.Marshal(action)
	payloadJSON, _ := json.Marshal(payload)
	code := "(" + siteBridgeScript + ")(" + string(actionJSON) + "," + string(payloadJSON) + ")"

	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	value, err := page.EvalContext(ctx, code)
	if err != nil {
		return nil, errors.New("页面暂时无法响应，请稍后重试")
	}
	if value == nil {
		return map[string]any{}, nil
	}
	data, err := json.Marshal(value)
	if err != nil {
		return nil, err
	}
	var out map[string]any
	if err := json.Unmarshal(data, &out); err != nil {
		return map[string]any{}, nil
	}
	if msg, ok := out["error"].(string); ok && msg != "" {
		return out, errors.New(msg)
	}
	return out, nil
}

func (d *desktop) bringLivingRoomToFront() {
	if mygo.App.IsHidden() {
		mygo.App.Show()
	}
	// Primary path: target THIS exact PID's "Window -> Living Room" menu item via Accessibility.
	// This deterministically glides macOS back to Living Room's FullScreen Space across ALL Spaces
	// and NEVER collides with LivingRoomOSD (which inherits the app bundle ID!).
	if focusOwnMainWindowViaMenu() {
		if !mygo.App.IsActive() {
			mygo.App.Focus()
		}
		return
	}
	// Fallback when Accessibility isn't granted or window isn't in a FullScreen Space:
	mygo.App.Focus()
	if d.win != nil && !d.win.IsDestroyed() {
		if !d.win.IsVisible() {
			d.win.Show()
		}
		d.win.Focus()
	}
	time.Sleep(220 * time.Millisecond)
	if !isOwnMainWindowOnScreen() {
		_ = exec.Command("/usr/bin/open", "-a", "/Applications/Living Room.app").Run()
	}
}

// openInChrome launches the target URL in Google Chrome's clean frameless --app mode,
// waits until Chrome takes focus (zero AppleScript Automation permissions needed),
// and enters edge-to-edge macOS FullScreen via native Quartz Ctrl+Cmd+F.
func (d *desktop) openInChrome(sourceID, target string) error {
	chromeBin := "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
	if _, err := os.Stat(chromeBin); err == nil {
		// Snapshot existing Chrome windows BEFORE launching so we ONLY fullscreen the brand-new --app window
		// (never accidentally fullscreening the user's already-open regular Chrome browser window!).
		prevIDs := snapshotChromeWindowIDs()

		disp := d.preferredDisplay()
		targetArea := displayWorkOrBounds(disp)
		inset := insetRectForArea(targetArea)

		args := []string{"--app=" + target}
		if inset.Width > 0 && inset.Height > 0 {
			args = append(args,
				fmt.Sprintf("--window-position=%d,%d", inset.X, inset.Y),
				fmt.Sprintf("--window-size=%d,%d", inset.Width, inset.Height),
			)
		}

		cmd := exec.Command(chromeBin, args...)
		if err := cmd.Start(); err != nil {
			return mygo.Shell.OpenExternal(target)
		}
		go func() {
			_ = cmd.Wait()
		}()

		go func() {
			if winID, _ := fullscreenNewChromeAppWindow(prevIDs, targetArea); winID != 0 {
				d.mu.Lock()
				if ct := d.chromeTabs[sourceID]; ct != nil {
					ct.winID = winID
				}
				d.mu.Unlock()
			}
		}()
		return nil
	}
	return mygo.Shell.OpenExternal(target)
}

func sameBaseDomain(a, b string) bool {
	ua, err1 := url.Parse(a)
	ub, err2 := url.Parse(b)
	if err1 != nil || err2 != nil {
		return false
	}
	ha := strings.ToLower(ua.Hostname())
	hb := strings.ToLower(ub.Hostname())
	if ha == "" || hb == "" {
		return false
	}
	if ha == hb {
		return true
	}
	base := func(h string) string {
		parts := strings.Split(h, ".")
		if len(parts) >= 2 {
			return parts[len(parts)-2] + "." + parts[len(parts)-1]
		}
		return h
	}
	return base(ha) == base(hb)
}

// WKWebView omits Safari's version token; appending it avoids compatibility warnings on video sites.
func safariUserAgentSuffix() string {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	version, err := exec.CommandContext(ctx, "/usr/bin/defaults", "read", "/Applications/Safari.app/Contents/Info", "CFBundleShortVersionString").Output()
	if err != nil {
		return "Version/18.0 Safari/605.1.15"
	}
	value := strings.TrimSpace(string(version))
	if value == "" || strings.ContainsAny(value, " \r\n\t") {
		return "Version/18.0 Safari/605.1.15"
	}
	return "Version/" + value + " Safari/605.1.15"
}

// buildTrayIconPNG renders a crisp 32x32 monochrome template TV glyph for the macOS menu bar.
func sdRoundedBox(px, py, cx, cy, hx, hy, r float64) float64 {
	qx := math.Abs(px-cx) - (hx - r)
	qy := math.Abs(py-cy) - (hy - r)
	return math.Hypot(math.Max(qx, 0), math.Max(qy, 0)) + math.Min(math.Max(qx, qy), 0) - r
}

// buildTrayIconPNG renders a crisp Retina @4x (88x72 -> 22x18pt) SF Symbol-style Apple Continuity
// template icon (sleek rounded display + overlapping handheld remote/iPhone with transparent knockout).
func buildTrayIconPNG() []byte {
	const w, h = 88, 72 // Exact 22pt x 18pt aspect ratio matching macOS NSStatusItem 18pt height
	img := image.NewNRGBA(image.Rect(0, 0, w, h))

	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			cov := 0.0
			for sy := 0; sy < 4; sy++ {
				for sx := 0; sx < 4; sx++ {
					// Normalized coordinates in 44 x 36 design space
					px := (float64(x) + (float64(sx)+0.5)/4.0) * 0.5
					py := (float64(y) + (float64(sy)+0.5)/4.0) * 0.5

					// Sleek wide cinema display (continuous rounded bezel, ~1.5pt SF Symbol stroke)
					dDispOut := sdRoundedBox(px, py, 18.6, 15.2, 16.0, 11.4, 5.2)
					dDispIn := sdRoundedBox(px, py, 18.6, 15.2, 12.9, 8.3, 2.5)
					dDisp := math.Max(dDispOut, -dDispIn)

					// Clean transparent knockout moat around overlapping iPhone/remote
					dCut := sdRoundedBox(px, py, 34.4, 23.0, 9.1, 12.1, 5.4)
					dDispCut := math.Max(dDisp, -dCut)

					// Overlapping modern iPhone/remote silhouette + subtle bottom home-indicator bar
					dPhoneOut := sdRoundedBox(px, py, 34.4, 23.0, 6.9, 9.9, 3.6)
					dPhoneIn := sdRoundedBox(px, py, 34.4, 23.0, 4.1, 7.1, 1.4)
					dBar := sdRoundedBox(px, py, 34.4, 28.0, 2.1, 0.85, 0.85)
					dPhone := math.Min(math.Max(dPhoneOut, -dPhoneIn), dBar)

					if math.Min(dDispCut, dPhone) <= 0 {
						cov += 1.0
					}
				}
			}
			a := uint8(math.Round((cov / 16.0) * 255.0))
			if a > 0 {
				img.SetNRGBA(x, y, color.NRGBA{0, 0, 0, a})
			}
		}
	}

	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}
