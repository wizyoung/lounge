//go:build !darwin

package main

type P2PDirectBridge struct{}

func startP2PDirectBridge() *P2PDirectBridge { return nil }
func (*P2PDirectBridge) Close()              {}
func p2pBridgeDebugInfo() map[string]any     { return map[string]any{"running": false} }
