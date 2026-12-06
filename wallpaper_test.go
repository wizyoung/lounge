package main

import (
	"bytes"
	"context"
	"image"
	"image/color"
	"image/png"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func makeTestPNG(t *testing.T, w, h int, padBytes int) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.Set(x, y, color.RGBA{R: uint8((x * 7) % 255), G: uint8((y * 11) % 255), B: 180, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatalf("encode png: %v", err)
	}
	if padBytes > 0 && buf.Len() < padBytes {
		buf.Write(bytes.Repeat([]byte{0x00}, padBytes-buf.Len()))
	}
	return buf.Bytes()
}

func TestDownloadWallpaperDirectImage(t *testing.T) {
	pngBytes := makeTestPNG(t, 16, 16, 0)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/png")
		_, _ = w.Write(pngBytes)
	}))
	defer srv.Close()

	data, name, err := downloadWallpaperFromURL(context.Background(), srv.URL+"/starship-4k-launch.png")
	if err != nil {
		t.Fatalf("expected direct image download to succeed, got %v", err)
	}
	if !bytes.Equal(data, pngBytes) {
		t.Fatalf("downloaded bytes mismatch: got %d want %d", len(data), len(pngBytes))
	}
	if name != "starship 4k launch" {
		t.Fatalf("unexpected fallback name: got %q", name)
	}
}

func TestDownloadWallpaperFromHTMLOpenGraphWithReferer(t *testing.T) {
	heroPNG := makeTestPNG(t, 64, 36, minPreferredWallpaperBytes+128)
	var seenReferer string

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/w/sunset":
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			_, _ = w.Write([]byte(`<!doctype html><html><head>
				<title>Alpine Dusk 4K - Wallhaven</title>
				<meta content="/full/alpine-dusk.png?quality=raw&amp;v=1" property="og:image" />
			</head><body><img src="/icons/favicon.png"></body></html>`))
		case "/full/alpine-dusk.png":
			seenReferer = r.Header.Get("Referer")
			if r.URL.Query().Get("quality") != "raw" || r.URL.Query().Get("v") != "1" {
				http.Error(w, "bad query", http.StatusBadRequest)
				return
			}
			w.Header().Set("Content-Type", "image/png")
			_, _ = w.Write(heroPNG)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	data, name, err := downloadWallpaperFromURL(context.Background(), srv.URL+"/w/sunset")
	if err != nil {
		t.Fatalf("expected HTML OG extraction to succeed, got %v", err)
	}
	if !bytes.Equal(data, heroPNG) {
		t.Fatalf("expected hero PNG bytes")
	}
	if name != "Alpine Dusk 4K" {
		t.Fatalf("expected cleaned page title %q, got %q", "Alpine Dusk 4K", name)
	}
	if !strings.HasSuffix(seenReferer, "/w/sunset") {
		t.Fatalf("expected Referer header to point to webpage, got %q", seenReferer)
	}
}

func TestDownloadWallpaperWallhavenHeroPriorityOverSmallThumb(t *testing.T) {
	smallPNG := makeTestPNG(t, 8, 8, 0)
	fullPNG := makeTestPNG(t, 64, 36, minPreferredWallpaperBytes+256)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/w/abc123":
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			_, _ = w.Write([]byte(`<!doctype html><html><head>
				<title>Cyberpunk Tokyo | Wallpaper Hub</title>
				<meta property="og:image" content="/thumb/preview.png">
			</head><body>
				<img src="/full/wallhaven-abc123.png" id="wallpaper" alt="full">
			</body></html>`))
		case "/thumb/preview.png":
			w.Header().Set("Content-Type", "image/png")
			_, _ = w.Write(smallPNG)
		case "/full/wallhaven-abc123.png":
			w.Header().Set("Content-Type", "image/png")
			_, _ = w.Write(fullPNG)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	data, name, err := downloadWallpaperFromURL(context.Background(), srv.URL+"/w/abc123")
	if err != nil {
		t.Fatalf("expected Wallhaven hero extraction to succeed, got %v", err)
	}
	if !bytes.Equal(data, fullPNG) {
		t.Fatalf("expected full wallpaper image, got %d bytes", len(data))
	}
	if name != "Cyberpunk Tokyo" {
		t.Fatalf("expected title %q, got %q", "Cyberpunk Tokyo", name)
	}
}

func TestDownloadWallpaperHTMLWithoutImageFailsClearly(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write([]byte(`<!doctype html><html><head><title>Plain Page</title></head><body>Hello</body></html>`))
	}))
	defer srv.Close()

	_, _, err := downloadWallpaperFromURL(context.Background(), srv.URL+"/empty")
	if err == nil {
		t.Fatalf("expected error for HTML page without wallpaper image")
	}
	if !strings.Contains(err.Error(), "未能从该网页提取到高清原图") {
		t.Fatalf("unexpected error message: %v", err)
	}
}

func TestExtractWallpaperCandidatesUnsplash4KUpgrade(t *testing.T) {
	pageURL, _ := url.Parse("https://unsplash.com/photos/starry-sky-abc")
	htmlBody := `<!doctype html><html><head>
		<title>Starry Sky Photo | Unsplash</title>
		<meta property="og:image" content="https://images.unsplash.com/opengraph/1x1.png?mark=abc">
		<script type="application/ld+json">{"@type":"ImageObject","contentUrl":"https://images.unsplash.com/photo-1500530855697-b586d89ba3ee?auto=format&fit=crop&w=1080&q=80"}</script>
	</head><body></body></html>`

	candidates, title := extractWallpaperCandidates(pageURL, htmlBody)
	if title != "Starry Sky Photo" {
		t.Fatalf("unexpected title: %q", title)
	}
	if len(candidates) < 2 {
		t.Fatalf("expected upgraded + original candidates, got %v", candidates)
	}
	if !strings.Contains(candidates[0], "w=3840") || strings.Contains(candidates[0], "/opengraph/") {
		t.Fatalf("expected first candidate to be upgraded 4K Unsplash photo URL, got %q", candidates[0])
	}
}
