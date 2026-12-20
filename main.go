package main

import (
	"context"
	"embed"
	"errors"
	"io/fs"
	"log"
	"os"
	"path/filepath"

	"github.com/egoist/mygo"
)

//go:embed all:dist
var frontend embed.FS

//go:embed site-bridge.js
var siteBridgeScript string

var StateChanged = mygo.NewEvent[State]("stateChanged")
var OpenModal = mygo.NewEvent[string]("openModal")

// LivingRoom is the bound desktop IPC service exposed to the TV frontend.
type LivingRoom struct {
	controller          *Controller
	remote              *RemoteServer
	consumePendingModal func() string
	startupError        string
}

func (s *LivingRoom) ConsumePendingModal() string {
	if s.consumePendingModal == nil {
		return ""
	}
	return s.consumePendingModal()
}

func (s *LivingRoom) State() State {
	return s.controller.Snapshot()
}

func (s *LivingRoom) Interaction() Interaction {
	return s.controller.Interaction()
}

func (s *LivingRoom) Send(command Command) (State, error) {
	return s.controller.Send(command)
}

func (s *LivingRoom) FetchMeta(rawURL string) (SiteMeta, error) {
	return s.controller.FetchMeta(context.Background(), rawURL)
}

func (s *LivingRoom) UploadWallpaper(name, dataURL string) (State, error) {
	return s.controller.UploadWallpaper(name, dataURL)
}

func (s *LivingRoom) AddWallpaperURL(name, rawURL string) (State, error) {
	return s.controller.AddWallpaperURL(context.Background(), name, rawURL)
}

func (s *LivingRoom) Pair() (Pairing, error) {
	if s.startupError != "" {
		return Pairing{}, errors.New(s.startupError)
	}
	if s.remote == nil {
		return Pairing{}, errors.New("遥控服务尚未就绪")
	}
	return s.remote.Pairing(), nil
}

func resolveConfigPath() string {
	if dir, err := os.UserConfigDir(); err == nil && dir != "" {
		return filepath.Join(dir, "Living Room", "config.json")
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".living-room", "config.json")
	}
	return ""
}

func main() {
	web, err := fs.Sub(frontend, "dist")
	if err != nil {
		log.Fatal(err)
	}
	mygo.SetFrontend(web)

	controller := newController(resolveConfigPath())
	service := &LivingRoom{controller: controller}
	mygo.Bind(service)

	mygo.App.OnWindowAllClosed(func() {})
	if controller.Snapshot().HideDockIcon {
		mygo.App.SetActivationPolicy(mygo.ActivationPolicyAccessory)
	}

	mygo.App.WhenReady(func() {
		beginAppNapPrevention()

		d := newDesktop(controller)
		controller.execute = d.execute
		controller.fastExecute = d.executeFast
		controller.interaction = d.interaction
		service.consumePendingModal = d.consumePendingModal

		d.start()

		var udpSrv *UDPPointerServer
		var usbBridge *USBDirectBridge
		var p2pBridge *P2PDirectBridge

		remote, err := startRemote(controller, web)
		if err != nil {
			service.startupError = "手机遥控启动失败：" + err.Error()
		} else {
			service.remote = remote
			var udpErr error
			udpSrv, udpErr = startUDPPointer(controller)
			if udpErr != nil {
				log.Printf("UDP pointer server skipped: %v", udpErr)
			}
			usbBridge = startUSBDirectBridge(controller)
			p2pBridge = startP2PDirectBridge()
			controller.onToken = func(newToken string) {
				remote.UpdateToken(newToken)
				if udpSrv != nil {
					udpSrv.UpdateToken(newToken)
				}
				if usbBridge != nil {
					usbBridge.UpdateToken(newToken)
				}
			}
		}

		mygo.App.OnQuit(func() {
			if remote != nil {
				remote.Close()
			}
			if udpSrv != nil {
				udpSrv.Close()
			}
			if usbBridge != nil {
				usbBridge.Close()
			}
			if p2pBridge != nil {
				p2pBridge.Close()
			}
			endAppNapPrevention()
		})

		if err := mygo.GlobalShortcut.Register("CmdOrCtrl+Shift+H", func() {
			go controller.Send(Command{Kind: "home"})
		}); err != nil {
			log.Printf("Global home shortcut: %v", err)
		}
	})

	if err := mygo.App.Run(); err != nil {
		log.Fatal(err)
	}
}
