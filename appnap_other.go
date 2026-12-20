//go:build !darwin

package main

func beginAppNapPrevention() bool { return false }
func endAppNapPrevention()        {}
func isAppNapPrevented() bool     { return false }
