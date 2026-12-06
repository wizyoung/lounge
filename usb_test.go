//go:build darwin

package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"testing"
)

func TestUSBMuxPlistParsingAndLRMuxFraming(t *testing.T) {
	sample := `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>DeviceList</key>
  <array>
    <dict>
      <key>DeviceID</key><integer>6</integer>
      <key>MessageType</key><string>Attached</string>
      <key>Properties</key>
      <dict>
        <key>ConnectionType</key><string>USB</string>
        <key>DeviceID</key><integer>6</integer>
      </dict>
    </dict>
    <dict>
      <key>DeviceID</key><integer>9</integer>
      <key>MessageType</key><string>Attached</string>
      <key>Properties</key>
      <dict>
        <key>ConnectionType</key><string>Network</string>
        <key>DeviceID</key><integer>9</integer>
      </dict>
    </dict>
  </array>
</dict></plist>`

	ids := parseUSBMuxDeviceList([]byte(sample))
	if len(ids) != 1 || ids[0] != 6 {
		t.Fatalf("expected [6] USB device only, got %v", ids)
	}

	resOK := `<plist version="1.0"><dict><key>MessageType</key><string>Result</string><key>Number</key><integer>0</integer></dict></plist>`
	if got := parseUSBMuxResultNumber([]byte(resOK)); got != 0 {
		t.Fatalf("expected result 0, got %d", got)
	}

	// Verify LRMUX binary frame roundtrip
	var buf bytes.Buffer
	var hdr [9]byte
	hdr[0] = lrmuxData
	binary.BigEndian.PutUint32(hdr[1:5], 42)
	payload := []byte("hello-usb-tunnel")
	binary.BigEndian.PutUint32(hdr[5:9], uint32(len(payload)))
	buf.Write(hdr[:])
	buf.Write(payload)

	ft, sid, body, err := readLRMuxFrame(bufio.NewReader(&buf))
	if err != nil {
		t.Fatalf("readLRMuxFrame failed: %v", err)
	}
	if ft != lrmuxData || sid != 42 || string(body) != "hello-usb-tunnel" {
		t.Fatalf("unexpected frame: type=%d sid=%d body=%q", ft, sid, string(body))
	}
}
