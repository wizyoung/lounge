//go:build !darwin

package main

type USBDirectBridge struct{}

func startUSBDirectBridge(*Controller) *USBDirectBridge { return nil }
func (*USBDirectBridge) UpdateToken(string)             {}
func (*USBDirectBridge) Close()                         {}
func usbBridgeDebugInfo() map[string]any                { return map[string]any{"enabled": false} }
