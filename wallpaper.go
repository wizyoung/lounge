package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const (
	defaultWallpaperID         = "liftoff-sunset"
	defaultWallpaperDim        = 22
	maxWallpaperBytes          = 25 * 1024 * 1024 // 25 MB for high-bitrate 4K/8K photos
	maxWallpaperHTMLBytes      = 2 * 1024 * 1024  // 2 MB HTML cap when extracting original image from webpage
	minPreferredWallpaperBytes = 16 * 1024        // Prefer real photos over tiny icons when multiple candidates exist
	maxCustomWallpapers        = 40
	customWallpaperRoute       = "/wallpapers-custom/"
	wallpaperUserAgent         = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
)

// Wallpaper represents a built-in or user-added home screen background.
type Wallpaper struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Subtitle string `json:"subtitle"`
	URL      string `json:"url"`
	Filename string `json:"filename,omitempty"`
	Builtin  bool   `json:"builtin,omitempty"`
}

func builtinWallpapers() []Wallpaper {
	return []Wallpaper{
		{
			ID:       "liftoff-sunset",
			Name:     "星舰日落发射",
			Subtitle: "Starship 4K",
			URL:      "/wallpapers/liftoff-sunset.jpg",
			Builtin:  true,
		},
		{
			ID:       "ambient",
			Name:     "影院动态光场",
			Subtitle: "随当前频道流动",
			URL:      "",
			Builtin:  true,
		},
		{
			ID:       "golden-liftoff",
			Name:     "银河星舰起航",
			Subtitle: "Milky Way 4K",
			URL:      "/wallpapers/golden-liftoff.jpg",
			Builtin:  true,
		},
		{
			ID:       "alps-dusk",
			Name:     "阿尔卑斯暮色",
			Subtitle: "瑞士雪山",
			URL:      "/wallpapers/alps-dusk.jpg",
			Builtin:  true,
		},
		{
			ID:       "mount-baker",
			Name:     "贝克雪山云海",
			Subtitle: "暮光山脊",
			URL:      "/wallpapers/mount-baker.jpg",
			Builtin:  true,
		},
		{
			ID:       "aurora-orbit",
			Name:     "太空极光",
			Subtitle: "国际空间站轨道",
			URL:      "/wallpapers/aurora-orbit.jpg",
			Builtin:  true,
		},
		{
			ID:       "airglow-milkyway",
			Name:     "气辉银河",
			Subtitle: "近地轨道星空",
			URL:      "/wallpapers/airglow-milkyway.jpg",
			Builtin:  true,
		},
	}
}

var wallpaperFilenamePattern = regexp.MustCompile(`^[a-zA-Z0-9_-]{4,64}\.(jpg|jpeg|png|webp)$`)

func validWallpaperFilename(name string) bool {
	if name == "" || filepath.Base(name) != name {
		return false
	}
	return wallpaperFilenamePattern.MatchString(name)
}

func wallpaperDir(cfgPath string) string {
	if cfgPath == "" {
		return ""
	}
	return filepath.Join(filepath.Dir(cfgPath), "wallpapers")
}

func mergeWallpapers(custom []Wallpaper, cfgPath string) []Wallpaper {
	builtins := builtinWallpapers()
	out := make([]Wallpaper, 0, len(builtins)+len(custom))
	out = append(out, builtins...)

	seen := make(map[string]bool, len(builtins)+len(custom))
	for _, b := range builtins {
		seen[b.ID] = true
	}

	dir := wallpaperDir(cfgPath)
	for _, item := range custom {
		if item.ID == "" || seen[item.ID] || !validWallpaperFilename(item.Filename) {
			continue
		}
		if dir != "" {
			if _, err := os.Stat(filepath.Join(dir, item.Filename)); err != nil {
				continue
			}
		}
		name := strings.TrimSpace(item.Name)
		if name == "" {
			name = "自定义壁纸"
		}
		subtitle := strings.TrimSpace(item.Subtitle)
		if subtitle == "" {
			subtitle = "自定义"
		}
		out = append(out, Wallpaper{
			ID:       item.ID,
			Name:     name,
			Subtitle: subtitle,
			URL:      customWallpaperRoute + item.Filename,
			Filename: item.Filename,
			Builtin:  false,
		})
		seen[item.ID] = true
	}
	return out
}

func customOnlyWallpapers(list []Wallpaper) []Wallpaper {
	out := make([]Wallpaper, 0)
	for _, w := range list {
		if !w.Builtin && validWallpaperFilename(w.Filename) {
			out = append(out, Wallpaper{
				ID:       w.ID,
				Name:     w.Name,
				Subtitle: w.Subtitle,
				URL:      customWallpaperRoute + w.Filename,
				Filename: w.Filename,
				Builtin:  false,
			})
		}
	}
	return out
}

func hasWallpaperID(list []Wallpaper, id string) bool {
	for _, w := range list {
		if w.ID == id {
			return true
		}
	}
	return false
}

func clampWallpaperDim(dim int) int {
	if dim < 0 {
		return 0
	}
	if dim > 70 {
		return 70
	}
	return dim
}

func detectWallpaperExt(data []byte) (string, bool) {
	if len(data) < 12 {
		return "", false
	}
	// JPEG magic bytes
	if data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return ".jpg", true
	}
	// PNG magic bytes
	if data[0] == 0x89 && data[1] == 'P' && data[2] == 'N' && data[3] == 'G' {
		return ".png", true
	}
	// WebP magic bytes: RIFF....WEBP
	if string(data[0:4]) == "RIFF" && string(data[8:12]) == "WEBP" {
		return ".webp", true
	}
	switch http.DetectContentType(data) {
	case "image/jpeg":
		return ".jpg", true
	case "image/png":
		return ".png", true
	case "image/webp":
		return ".webp", true
	}
	return "", false
}

func wallpaperContentType(filename string) string {
	switch strings.ToLower(filepath.Ext(filename)) {
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".png":
		return "image/png"
	case ".webp":
		return "image/webp"
	default:
		return "application/octet-stream"
	}
}

func sanitizeWallpaperName(raw string, fallback string) string {
	name := strings.TrimSpace(raw)
	if name == "" {
		name = strings.TrimSpace(fallback)
	}
	if name == "" {
		name = "自定义壁纸"
	}
	runes := []rune(name)
	if len(runes) > 24 {
		name = string(runes[:24])
	}
	return name
}

func generateWallpaperID() string {
	buf := make([]byte, 6)
	if _, err := rand.Read(buf); err != nil {
		return fmt.Sprintf("wp-%d", time.Now().UnixNano())
	}
	return "wp-" + hex.EncodeToString(buf)
}

func decodeWallpaperDataURL(dataURL string) ([]byte, error) {
	trimmed := strings.TrimSpace(dataURL)
	if !strings.HasPrefix(trimmed, "data:image/") {
		return nil, errors.New("仅支持 JPG / PNG / WebP 格式图片")
	}
	comma := strings.IndexByte(trimmed, ',')
	if comma < 0 {
		return nil, errors.New("图片数据格式无效")
	}
	header := strings.ToLower(trimmed[:comma])
	if !strings.Contains(header, ";base64") {
		return nil, errors.New("图片编码格式不受支持")
	}
	encoded := trimmed[comma+1:]
	if len(encoded) > maxWallpaperBytes*4/3+1024 {
		return nil, errors.New("图片体积不能超过 25 MB")
	}
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return nil, errors.New("图片解析失败，请重新选择")
	}
	if len(raw) == 0 || len(raw) > maxWallpaperBytes {
		return nil, errors.New("图片体积不能超过 25 MB")
	}
	return raw, nil
}

func saveWallpaperFile(cfgPath, name, subtitle string, data []byte) (Wallpaper, error) {
	if len(data) == 0 {
		return Wallpaper{}, errors.New("图片内容为空")
	}
	if len(data) > maxWallpaperBytes {
		return Wallpaper{}, errors.New("图片体积不能超过 25 MB")
	}
	ext, ok := detectWallpaperExt(data)
	if !ok {
		return Wallpaper{}, errors.New("仅支持 JPG、PNG 或 WebP 格式图片")
	}
	dir := wallpaperDir(cfgPath)
	if dir == "" {
		return Wallpaper{}, errors.New("壁纸存储目录未配置")
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return Wallpaper{}, fmt.Errorf("无法创建壁纸目录：%w", err)
	}

	id := generateWallpaperID()
	filename := id + ext
	dst := filepath.Join(dir, filename)
	tmp := dst + ".tmp"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return Wallpaper{}, fmt.Errorf("保存壁纸失败：%w", err)
	}
	if err := os.Rename(tmp, dst); err != nil {
		_ = os.Remove(tmp)
		return Wallpaper{}, fmt.Errorf("保存壁纸失败：%w", err)
	}

	return Wallpaper{
		ID:       id,
		Name:     sanitizeWallpaperName(name, "自定义壁纸"),
		Subtitle: sanitizeWallpaperName(subtitle, "自定义"),
		URL:      customWallpaperRoute + filename,
		Filename: filename,
		Builtin:  false,
	}, nil
}

var (
	htmlTitleTagRe     = regexp.MustCompile(`(?is)<title\b[^>]*>(.*?)</title>`)
	htmlMetaTagRe      = regexp.MustCompile(`(?is)<meta\b[^>]*>`)
	htmlLinkTagRe      = regexp.MustCompile(`(?is)<link\b[^>]*>`)
	htmlImgTagRe       = regexp.MustCompile(`(?is)<img\b[^>]*>`)
	htmlSourceTagRe    = regexp.MustCompile(`(?is)<source\b[^>]*>`)
	htmlAnchorTagRe    = regexp.MustCompile(`(?is)<a\b[^>]*>`)
	htmlJSONLDRe       = regexp.MustCompile(`(?is)<script\b[^>]*type=["']application/ld\+json["'][^>]*>(.*?)</script>`)
	htmlAttrRe         = regexp.MustCompile(`(?is)([a-zA-Z0-9_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>` + "`" + `]+))`)
	wallhavenFullURLRe = regexp.MustCompile(`(?i)https?://w\.wallhaven\.cc/full/[a-z0-9]{2}/wallhaven-[a-z0-9]+\.(?:jpg|jpeg|png|webp)`)
	unsplashPhotoURLRe = regexp.MustCompile(`(?i)https?://images\.unsplash\.com/photo-[a-z0-9._-]+(?:\?[^"'\s<>\\]+)?`)
	pexelsPhotoURLRe   = regexp.MustCompile(`(?i)https?://images\.pexels\.com/photos/\d+/pexels-photo-\d+\.(?:jpeg|jpg|png|webp)(?:\?[^"'\s<>\\]+)?`)
	srcsetWidthRe      = regexp.MustCompile(`(?i)(\d+)w$`)
)

func newWallpaperHTTPClient() *http.Client {
	return &http.Client{
		Timeout: 25 * time.Second,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 8 {
				return errors.New("重定向次数过多")
			}
			if !allowedSiteURL(req.URL.String(), remoteServerPort) {
				return errors.New("不允许跳转到该地址")
			}
			return nil
		},
	}
}

func fetchWallpaperResponse(ctx context.Context, client *http.Client, targetURL, referer string, allowHTML bool) ([]byte, string, *url.URL, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		return nil, "", nil, errors.New("链接格式无效")
	}
	req.Header.Set("User-Agent", wallpaperUserAgent)
	req.Header.Set("Accept-Language", "zh-CN,zh;q=0.9,en;q=0.8")
	if allowHTML {
		req.Header.Set("Accept", "image/webp,image/png,image/jpeg,image/*;q=0.9,text/html,application/xhtml+xml;q=0.8,*/*;q=0.5")
	} else {
		req.Header.Set("Accept", "image/webp,image/png,image/jpeg,image/*;q=0.9,*/*;q=0.5")
	}
	if referer != "" {
		req.Header.Set("Referer", referer)
	}

	resp, err := client.Do(req)
	if err != nil {
		return nil, "", nil, fmt.Errorf("下载失败：%v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, "", resp.Request.URL, fmt.Errorf("下载失败（HTTP %d）", resp.StatusCode)
	}

	contentType := strings.ToLower(strings.TrimSpace(resp.Header.Get("Content-Type")))
	limit := int64(maxWallpaperBytes)
	if allowHTML && (strings.Contains(contentType, "text/html") || strings.Contains(contentType, "application/xhtml")) {
		limit = maxWallpaperHTMLBytes
	}
	if resp.ContentLength > limit {
		if limit == maxWallpaperBytes {
			return nil, contentType, resp.Request.URL, errors.New("图片体积不能超过 25 MB")
		}
	}

	data, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return nil, contentType, resp.Request.URL, errors.New("读取内容失败")
	}
	if int64(len(data)) > limit {
		if limit == maxWallpaperBytes {
			return nil, contentType, resp.Request.URL, errors.New("图片体积不能超过 25 MB")
		}
		// Truncating huge HTML documents at 2 MB still keeps <head>, meta tags, and main hero markup intact.
		data = data[:limit]
	}
	return data, contentType, resp.Request.URL, nil
}

func isHTMLPayload(contentType string, data []byte) bool {
	if strings.Contains(contentType, "text/html") || strings.Contains(contentType, "application/xhtml") {
		return true
	}
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) > 512 {
		trimmed = trimmed[:512]
	}
	lower := strings.ToLower(string(trimmed))
	return strings.HasPrefix(lower, "<!doctype html") ||
		strings.HasPrefix(lower, "<html") ||
		strings.Contains(lower, "<head") ||
		strings.Contains(lower, "<meta ")
}

func parseHTMLAttrs(tag string) map[string]string {
	attrs := make(map[string]string)
	for _, m := range htmlAttrRe.FindAllStringSubmatch(tag, -1) {
		key := strings.ToLower(strings.TrimSpace(m[1]))
		val := m[2]
		if val == "" {
			val = m[3]
		}
		if val == "" {
			val = m[4]
		}
		if key != "" && val != "" {
			attrs[key] = html.UnescapeString(strings.TrimSpace(val))
		}
	}
	return attrs
}

func cleanWallpaperPageTitle(raw string) string {
	s := html.UnescapeString(strings.TrimSpace(raw))
	s = strings.Join(strings.Fields(s), " ")
	if s == "" {
		return ""
	}
	// Strip common wallpaper site branding suffixes
	for _, sep := range []string{" | ", " - ", " — ", " · ", " – "} {
		if idx := strings.Index(s, sep); idx > 0 {
			left := strings.TrimSpace(s[:idx])
			right := strings.ToLower(strings.TrimSpace(s[idx+len(sep):]))
			if strings.Contains(right, "wallhaven") ||
				strings.Contains(right, "unsplash") ||
				strings.Contains(right, "pexels") ||
				strings.Contains(right, "pixabay") ||
				strings.Contains(right, "wallpaper") ||
				strings.Contains(right, "free stock") ||
				strings.Contains(right, "hd photo") {
				s = left
				break
			}
		}
	}
	return strings.TrimSpace(s)
}

func fallbackWallpaperName(u *url.URL, pageTitle string) string {
	if title := cleanWallpaperPageTitle(pageTitle); title != "" {
		return title
	}
	if u == nil {
		return "网络壁纸"
	}
	base := strings.TrimSuffix(path.Base(u.Path), path.Ext(u.Path))
	base = strings.NewReplacer("-", " ", "_", " ").Replace(base)
	base = strings.TrimSpace(base)
	if base == "" || base == "/" || base == "." {
		base = strings.TrimPrefix(u.Hostname(), "www.")
	}
	return base
}

func pickLargestSrcsetURL(srcset string) string {
	bestURL := ""
	bestScore := -1
	for _, part := range strings.Split(srcset, ",") {
		fields := strings.Fields(strings.TrimSpace(part))
		if len(fields) == 0 {
			continue
		}
		candidate := fields[0]
		score := 0
		if len(fields) > 1 {
			desc := strings.ToLower(fields[1])
			if m := srcsetWidthRe.FindStringSubmatch(desc); len(m) == 2 {
				if n, err := strconv.Atoi(m[1]); err == nil {
					score = n
				}
			} else if strings.HasSuffix(desc, "x") {
				if f, err := strconv.ParseFloat(strings.TrimSuffix(desc, "x"), 64); err == nil {
					score = int(f * 1000)
				}
			}
		}
		if bestURL == "" || score > bestScore {
			bestURL = candidate
			bestScore = score
		}
	}
	return bestURL
}

func looksLikeWallpaperImageURL(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil {
		return false
	}
	ext := strings.ToLower(path.Ext(u.Path))
	switch ext {
	case ".jpg", ".jpeg", ".png", ".webp":
		return true
	}
	host := strings.ToLower(u.Hostname())
	return strings.Contains(host, "images.unsplash.com") ||
		strings.Contains(host, "images.pexels.com") ||
		strings.Contains(host, "w.wallhaven.cc") ||
		strings.Contains(host, "cdn.pixabay.com")
}

func isLikelySmallAssetURL(raw string) bool {
	lower := strings.ToLower(raw)
	for _, bad := range []string{
		".svg", ".ico", ".gif", "favicon", "apple-touch-icon",
		"/avatar", "avatars.", "logo", "sprite", "emoji", "/icon",
		"16x16", "32x32", "48x48", "64x64", "badge",
	} {
		if strings.Contains(lower, bad) {
			return true
		}
	}
	return false
}

func expandHighResWallpaperVariants(u *url.URL) []string {
	if u == nil {
		return nil
	}
	host := strings.ToLower(u.Hostname())
	orig := u.String()

	// Upgrade Unsplash preview query strings (e.g. w=1080&fit=crop) to true 4K original
	if host == "images.unsplash.com" && strings.HasPrefix(u.Path, "/photo-") {
		hi := *u
		q := hi.Query()
		q.Set("w", "3840")
		q.Set("q", "90")
		q.Set("auto", "format")
		q.Set("fit", "max")
		q.Del("h")
		q.Del("crop")
		q.Del("dpr")
		hi.RawQuery = q.Encode()
		if hi.String() != orig {
			return []string{hi.String(), orig}
		}
	}

	// Upgrade Pexels preview query strings to full-res 4K
	if host == "images.pexels.com" && strings.HasPrefix(u.Path, "/photos/") {
		hi := *u
		q := hi.Query()
		q.Set("auto", "compress")
		q.Set("cs", "tinysrgb")
		q.Set("w", "3840")
		q.Del("h")
		q.Del("dpr")
		hi.RawQuery = q.Encode()
		rawNoQuery := *u
		rawNoQuery.RawQuery = ""
		out := make([]string, 0, 3)
		if hi.String() != orig {
			out = append(out, hi.String())
		}
		if rawNoQuery.String() != orig && rawNoQuery.String() != hi.String() {
			out = append(out, rawNoQuery.String())
		}
		out = append(out, orig)
		return out
	}

	return []string{orig}
}

func collectJSONLDImageURLs(v any, out *[]string) {
	switch val := v.(type) {
	case map[string]any:
		for _, key := range []string{"contentUrl", "image", "thumbnailUrl"} {
			raw, ok := val[key]
			if !ok {
				continue
			}
			switch inner := raw.(type) {
			case string:
				if strings.TrimSpace(inner) != "" {
					*out = append(*out, strings.TrimSpace(inner))
				}
			case []any, map[string]any:
				collectJSONLDImageURLs(inner, out)
			}
		}
		if u, ok := val["url"].(string); ok {
			typeStr, _ := val["@type"].(string)
			if strings.EqualFold(typeStr, "ImageObject") || looksLikeWallpaperImageURL(u) {
				*out = append(*out, strings.TrimSpace(u))
			}
		}
		if graph, ok := val["@graph"]; ok {
			collectJSONLDImageURLs(graph, out)
		}
	case []any:
		for _, item := range val {
			collectJSONLDImageURLs(item, out)
		}
	}
}

func extractWallpaperCandidates(pageURL *url.URL, htmlBody string) ([]string, string) {
	var pageTitle string
	if m := htmlTitleTagRe.FindStringSubmatch(htmlBody); len(m) == 2 {
		pageTitle = cleanWallpaperPageTitle(m[1])
	}

	var tier1, tier2, tier3, fallbackOpengraph []string
	pageHost := ""
	if pageURL != nil {
		pageHost = strings.ToLower(pageURL.Hostname())
	}

	// Tier 1: Direct full-resolution wallpaper patterns (Wallhaven, Unsplash, Pexels, JSON-LD)
	for _, match := range wallhavenFullURLRe.FindAllString(htmlBody, 4) {
		tier1 = append(tier1, html.UnescapeString(match))
	}
	if strings.Contains(pageHost, "unsplash.com") {
		for _, match := range unsplashPhotoURLRe.FindAllString(htmlBody, 6) {
			u := html.UnescapeString(strings.ReplaceAll(match, `\u0026`, "&"))
			if !strings.Contains(strings.ToLower(u), "/profile-") {
				tier1 = append(tier1, u)
			}
		}
	}
	if strings.Contains(pageHost, "pexels.com") {
		for _, match := range pexelsPhotoURLRe.FindAllString(htmlBody, 6) {
			tier1 = append(tier1, html.UnescapeString(strings.ReplaceAll(match, `\u0026`, "&")))
		}
	}
	for _, m := range htmlJSONLDRe.FindAllStringSubmatch(htmlBody, 6) {
		var parsed any
		if err := json.Unmarshal([]byte(strings.TrimSpace(m[1])), &parsed); err == nil {
			collectJSONLDImageURLs(parsed, &tier1)
		}
	}

	// Scan <img> tags for dedicated wallpaper hero images (e.g. Wallhaven id="wallpaper", data-original)
	for _, tag := range htmlImgTagRe.FindAllString(htmlBody, 120) {
		attrs := parseHTMLAttrs(tag)
		idLower := strings.ToLower(attrs["id"])
		classLower := strings.ToLower(attrs["class"])
		isHeroImg := idLower == "wallpaper" ||
			strings.Contains(idLower, "wallpaper") ||
			strings.Contains(classLower, "wallpaper") ||
			attrs["data-full"] != "" ||
			attrs["data-original"] != ""

		for _, key := range []string{"data-full", "data-original", "src", "data-src", "data-lazy"} {
			if v := attrs[key]; v != "" {
				if isHeroImg {
					tier1 = append(tier1, v)
				} else if !isLikelySmallAssetURL(v) && looksLikeWallpaperImageURL(v) {
					tier3 = append(tier3, v)
				}
			}
		}
		if ss := attrs["srcset"]; ss != "" {
			if best := pickLargestSrcsetURL(ss); best != "" {
				if isHeroImg {
					tier1 = append(tier1, best)
				} else if !isLikelySmallAssetURL(best) {
					tier3 = append(tier3, best)
				}
			}
		}
	}

	// Tier 2: Standard OpenGraph, Twitter Card, and <link> image metadata (attribute-order independent)
	for _, tag := range htmlMetaTagRe.FindAllString(htmlBody, 120) {
		attrs := parseHTMLAttrs(tag)
		key := strings.ToLower(attrs["property"])
		if key == "" {
			key = strings.ToLower(attrs["name"])
		}
		content := attrs["content"]
		if content == "" {
			continue
		}
		switch key {
		case "og:image:secure_url", "og:image:url", "og:image", "twitter:image:src", "twitter:image", "image":
			if strings.Contains(strings.ToLower(content), "images.unsplash.com/opengraph/") {
				fallbackOpengraph = append(fallbackOpengraph, content)
			} else {
				tier2 = append(tier2, content)
			}
		}
	}

	for _, tag := range htmlLinkTagRe.FindAllString(htmlBody, 120) {
		attrs := parseHTMLAttrs(tag)
		rel := strings.ToLower(attrs["rel"])
		href := attrs["href"]
		if rel == "image_src" && href != "" {
			tier2 = append(tier2, href)
		} else if rel == "preload" && strings.ToLower(attrs["as"]) == "image" {
			if ss := attrs["imagesrcset"]; ss != "" {
				if best := pickLargestSrcsetURL(ss); best != "" {
					tier2 = append(tier2, best)
				}
			}
			if href != "" {
				tier2 = append(tier2, href)
			}
		}
	}

	// Tier 3: Direct image download links and <source srcset>
	for _, tag := range htmlAnchorTagRe.FindAllString(htmlBody, 200) {
		attrs := parseHTMLAttrs(tag)
		href := attrs["href"]
		if href != "" && looksLikeWallpaperImageURL(href) && !isLikelySmallAssetURL(href) {
			tier3 = append(tier3, href)
		}
	}
	for _, tag := range htmlSourceTagRe.FindAllString(htmlBody, 60) {
		attrs := parseHTMLAttrs(tag)
		if ss := attrs["srcset"]; ss != "" {
			if best := pickLargestSrcsetURL(ss); best != "" && !isLikelySmallAssetURL(best) {
				tier3 = append(tier3, best)
			}
		}
	}

	// Merge tiers in priority order, normalize relative URLs, expand high-res CDN variants, deduplicate
	ordered := make([]string, 0, len(tier1)+len(tier2)+len(tier3)+len(fallbackOpengraph))
	ordered = append(ordered, tier1...)
	ordered = append(ordered, tier2...)
	ordered = append(ordered, tier3...)
	ordered = append(ordered, fallbackOpengraph...)

	seen := make(map[string]bool, len(ordered))
	candidates := make([]string, 0, 10)
	for _, raw := range ordered {
		cleaned := strings.TrimSpace(html.UnescapeString(raw))
		if cleaned == "" || strings.HasPrefix(strings.ToLower(cleaned), "data:") {
			continue
		}
		u, err := url.Parse(cleaned)
		if err != nil {
			continue
		}
		if pageURL != nil {
			u = pageURL.ResolveReference(u)
		}
		if u.Scheme != "http" && u.Scheme != "https" {
			continue
		}
		if isLikelySmallAssetURL(u.String()) {
			continue
		}
		for _, variant := range expandHighResWallpaperVariants(u) {
			if seen[variant] {
				continue
			}
			seen[variant] = true
			candidates = append(candidates, variant)
			if len(candidates) >= 8 {
				return candidates, pageTitle
			}
		}
	}
	return candidates, pageTitle
}

func downloadWallpaperFromURL(ctx context.Context, rawURL string) ([]byte, string, error) {
	normalized, err := normalizeRawURL(rawURL)
	if err != nil {
		return nil, "", err
	}
	if !allowedSiteURL(normalized, remoteServerPort) {
		return nil, "", errors.New("不允许下载该地址")
	}

	reqCtx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()

	client := newWallpaperHTTPClient()
	data, contentType, finalURL, err := fetchWallpaperResponse(reqCtx, client, normalized, "", true)
	if err != nil {
		return nil, "", err
	}

	// Fast path: direct raw image URL (JPG / PNG / WebP)
	if _, ok := detectWallpaperExt(data); ok {
		return data, fallbackWallpaperName(finalURL, ""), nil
	}

	// Smart path: webpage URL -> extract highest-resolution original wallpaper image
	if !isHTMLPayload(contentType, data) {
		return nil, "", errors.New("该链接不是有效的图片或壁纸网页")
	}

	candidates, pageTitle := extractWallpaperCandidates(finalURL, string(data))
	if len(candidates) == 0 {
		return nil, "", errors.New("未能从该网页提取到高清原图，请尝试右键图片复制原图直链")
	}

	referer := ""
	if finalURL != nil {
		referer = finalURL.String()
	}

	var smallFallback []byte
	var smallFallbackURL *url.URL
	for _, candidate := range candidates {
		if !allowedSiteURL(candidate, remoteServerPort) {
			continue
		}
		imgData, _, imgFinalURL, fetchErr := fetchWallpaperResponse(reqCtx, client, candidate, referer, false)
		if fetchErr != nil {
			continue
		}
		if _, ok := detectWallpaperExt(imgData); !ok {
			continue
		}
		if len(imgData) >= minPreferredWallpaperBytes {
			return imgData, fallbackWallpaperName(imgFinalURL, pageTitle), nil
		}
		if smallFallback == nil {
			smallFallback = imgData
			smallFallbackURL = imgFinalURL
		}
	}

	if smallFallback != nil {
		return smallFallback, fallbackWallpaperName(smallFallbackURL, pageTitle), nil
	}
	return nil, "", errors.New("未能从该网页提取到高清原图，请尝试右键图片复制原图直链")
}
