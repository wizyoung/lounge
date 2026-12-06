//go:build !darwin

package main

import "github.com/egoist/mygo"

type osdMessage struct {
	Kind      string
	Value     int
	Muted     bool
	Label     string
	Delta     float64
	Current   float64
	Duration  float64
	Committed bool
	DisplayX  float64
	DisplayY  float64
	DisplayW  float64
	DisplayH  float64
}

func coreAudioGetVolume() (int, bool, bool, bool) { return 0, false, false, false }
func coreAudioSetVolume(int, bool) (bool, bool)   { return false, false }
func sendFloatingOSD(osdMessage, mygo.Rectangle) bool { return false }
func closeFloatingOSD()                          {}
