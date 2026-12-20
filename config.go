package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// Source represents a video website or streaming app shown on the TV home screen.
type Source struct {
	ID           string `json:"id"`
	Name         string `json:"name"`
	URL          string `json:"url"`
	Search       string `json:"search"`
	Color        string `json:"color"`
	Description  string `json:"description"`
	Icon         string `json:"icon"`
	Builtin      bool   `json:"builtin,omitempty"`
	OpenInChrome bool   `json:"openInChrome,omitempty"`
}

// SiteMeta is auto-discovered metadata returned when a user adds a custom URL.
type SiteMeta struct {
	Name        string `json:"name"`
	URL         string `json:"url"`
	Color       string `json:"color"`
	Description string `json:"description"`
	Icon        string `json:"icon"`
}

// AppConfig holds persistent user settings stored in Application Support.
type AppConfig struct {
	Sources          []Source    `json:"sources"`
	Token            string      `json:"token"`
	DisplayID        int64       `json:"displayId"`
	DisplayLabel     string      `json:"displayLabel,omitempty"`
	PointerSmooth    string      `json:"pointerSmooth,omitempty"`
	KeepAwake        bool        `json:"keepAwake"`
	AutoPauseOnHide  bool        `json:"autoPauseOnHide"`
	HeadlessMode     bool        `json:"headlessMode,omitempty"`
	HideDockIcon     bool        `json:"hideDockIcon,omitempty"`
	WallpaperID      string      `json:"wallpaperId,omitempty"`
	WallpaperDim     *int        `json:"wallpaperDim,omitempty"`
	CustomWallpapers []Wallpaper `json:"customWallpapers,omitempty"`
}

func normalizePointerSmoothMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "off", "false", "0":
		return "off"
	case "on", "true", "1":
		return "on"
	default:
		return "auto"
	}
}

func defaultSources() []Source {
	return []Source{
		{
			ID:          "bilibili",
			Name:        "哔哩哔哩",
			URL:         "https://www.bilibili.com/",
			Search:      "https://search.bilibili.com/all?keyword=",
			Color:       "#fb7299",
			Description: "番剧、国创、科技与生活视频社区",
			Icon:        "bilibili",
			Builtin:     true,
		},
		{
			ID:          "youtube",
			Name:        "YouTube",
			URL:         "https://www.youtube.com/",
			Search:      "https://www.youtube.com/results?search_query=",
			Color:       "#ff3352",
			Description: "全球高清视频与创作者频道",
			Icon:        "youtube",
			Builtin:     true,
		},
		{
			ID:          "tencent",
			Name:        "腾讯视频",
			URL:         "https://v.qq.com/",
			Search:      "https://v.qq.com/x/search/?q=",
			Color:       "#19c2f0",
			Description: "热播剧集、电影、动漫与体育赛事",
			Icon:        "tencent",
			Builtin:     true,
		},
		{
			ID:          "iqiyi",
			Name:        "爱奇艺",
			URL:         "https://www.iqiyi.com/",
			Search:      "https://so.iqiyi.com/so/q_",
			Color:       "#16e073",
			Description: "院线电影、独播剧集与自制综艺",
			Icon:        "iqiyi",
			Builtin:     true,
		},
	}
}

func presetCatalog() []Source {
	return []Source{
		{
			ID:          "bilibili",
			Name:        "哔哩哔哩",
			URL:         "https://www.bilibili.com/",
			Search:      "https://search.bilibili.com/all?keyword=",
			Color:       "#fb7299",
			Description: "番剧、国创、科技与生活视频社区",
			Icon:        "bilibili",
			Builtin:     true,
		},
		{
			ID:          "youtube",
			Name:        "YouTube",
			URL:         "https://www.youtube.com/",
			Search:      "https://www.youtube.com/results?search_query=",
			Color:       "#ff3352",
			Description: "全球高清视频与创作者频道",
			Icon:        "youtube",
			Builtin:     true,
		},
		{
			ID:          "tencent",
			Name:        "腾讯视频",
			URL:         "https://v.qq.com/",
			Search:      "https://v.qq.com/x/search/?q=",
			Color:       "#19c2f0",
			Description: "热播剧集、电影、动漫与体育赛事",
			Icon:        "tencent",
			Builtin:     true,
		},
		{
			ID:          "iqiyi",
			Name:        "爱奇艺",
			URL:         "https://www.iqiyi.com/",
			Search:      "https://so.iqiyi.com/so/q_",
			Color:       "#16e073",
			Description: "院线电影、独播剧集与自制综艺",
			Icon:        "iqiyi",
			Builtin:     true,
		},
		{
			ID:          "douyin",
			Name:        "抖音",
			URL:         "https://www.douyin.com/",
			Search:      "https://www.douyin.com/search/",
			Color:       "#fe2c55",
			Description: "短视频、精选横屏长视频与直播",
			Icon:        "douyin",
		},
		{
			ID:           "7movies",
			Name:         "7movies",
			URL:          "https://7movies.ws/",
			Search:       "https://7movies.ws/search?keyword=",
			Color:        "#e11d48",
			Description:  "在线电影与剧集点播（Chrome 播放）",
			Icon:         "7movies",
			OpenInChrome: true,
		},
		{
			ID:           "ddys",
			Name:         "低端影视",
			URL:          "https://ddys.one/",
			Search:       "https://ddys.one/?s=",
			Color:        "#0ea5e9",
			Description:  "超清外剧与精选电影在线看（Chrome 播放）",
			Icon:         "ddys",
			OpenInChrome: true,
		},
		{
			ID:           "netflix",
			Name:         "Netflix",
			URL:          "https://www.netflix.com/",
			Search:       "https://www.netflix.com/search?q=",
			Color:        "#e50914",
			Description:  "全球原创剧集与 4K 电影（Chrome 播放）",
			Icon:         "netflix",
			OpenInChrome: true,
		},
		{
			ID:           "disney",
			Name:         "Disney+",
			URL:          "https://www.disneyplus.com/",
			Search:       "",
			Color:        "#1d4ed8",
			Description:  "迪士尼、皮克斯、漫威与星球大战（Chrome 播放）",
			Icon:         "disney",
			OpenInChrome: true,
		},
		{
			ID:          "youku",
			Name:        "优酷",
			URL:         "https://www.youku.com/",
			Search:      "https://so.youku.com/search_video/q_",
			Color:       "#1b9cff",
			Description: "剧集、港剧、综艺与纪录片",
			Icon:        "youku",
		},
		{
			ID:          "mango",
			Name:        "芒果TV",
			URL:         "https://www.mgtv.com/",
			Search:      "https://so.mgtv.com/so?k=",
			Color:       "#ff6d1f",
			Description: "热门综艺、音乐与影视剧",
			Icon:        "mango",
		},
		{
			ID:          "douyu",
			Name:        "斗鱼直播",
			URL:         "https://www.douyu.com/",
			Search:      "https://www.douyu.com/search/?kw=",
			Color:       "#ff6a00",
			Description: "游戏直播、电竞赛事与娱乐频道",
			Icon:        "douyu",
		},
		{
			ID:          "huya",
			Name:        "虎牙直播",
			URL:         "https://www.huya.com/",
			Search:      "https://www.huya.com/search?hsk=",
			Color:       "#ff8c00",
			Description: "蓝光画质游戏与赛事直播",
			Icon:        "huya",
		},
		{
			ID:          "twitch",
			Name:        "Twitch",
			URL:         "https://www.twitch.tv/",
			Search:      "https://www.twitch.tv/search?term=",
			Color:       "#9146ff",
			Description: "全球直播、电竞与创作者频道",
			Icon:        "twitch",
		},
		{
			ID:          "cctv",
			Name:        "央视网直播",
			URL:         "https://tv.cctv.com/live/",
			Search:      "https://search.cctv.com/search.php?qtext=",
			Color:       "#dc2626",
			Description: "CCTV 全频道高清直播与晚会",
			Icon:        "cctv",
		},
	}
}

func generateToken() string {
	buf := make([]byte, 24)
	if _, err := rand.Read(buf); err != nil {
		return fmt.Sprintf("lr-%d", time.Now().UnixNano())
	}
	return hex.EncodeToString(buf)
}

func defaultConfig() AppConfig {
	dim := defaultWallpaperDim
	return AppConfig{
		Sources:          defaultSources(),
		Token:            generateToken(),
		PointerSmooth:    "auto",
		KeepAwake:        true,
		AutoPauseOnHide:  true,
		WallpaperID:      defaultWallpaperID,
		WallpaperDim:     &dim,
		CustomWallpapers: []Wallpaper{},
	}
}

func loadConfig(path string) AppConfig {
	cfg := defaultConfig()
	if path == "" {
		return cfg
	}
	data, err := os.ReadFile(path)
	if err != nil {
		_ = saveConfig(path, cfg)
		return cfg
	}
	var loaded AppConfig
	if err := json.Unmarshal(data, &loaded); err != nil {
		return cfg
	}
	if len(loaded.Sources) > 0 {
		valid := make([]Source, 0, len(loaded.Sources))
		migrated := false
		for _, s := range loaded.Sources {
			// Migrate deprecated ddys.pro domain to active ddys.one
			if strings.Contains(s.URL, "ddys.pro") {
				s.URL = strings.ReplaceAll(s.URL, "ddys.pro", "ddys.one")
				s.Search = strings.ReplaceAll(s.Search, "ddys.pro", "ddys.one")
				migrated = true
			}
			// One-time upgrade for earlier 7movies/ddys preset entries to use Chrome mode
			if !s.OpenInChrome && (s.Description == "在线电影与剧集点播" || s.Description == "超清外剧与精选电影在线看") {
				s.OpenInChrome = true
				s.Description += "（Chrome 播放）"
				migrated = true
			}
			if normalized, err := normalizeSource(s, 0); err == nil {
				valid = append(valid, normalized)
			}
		}
		if len(valid) > 0 {
			cfg.Sources = valid
		}
		if migrated {
			defer func() { _ = saveConfig(path, cfg) }()
		}
	}
	if len(loaded.Token) >= 16 {
		cfg.Token = loaded.Token
	}
	cfg.DisplayID = loaded.DisplayID
	cfg.DisplayLabel = strings.TrimSpace(loaded.DisplayLabel)
	cfg.PointerSmooth = normalizePointerSmoothMode(loaded.PointerSmooth)
	cfg.KeepAwake = loaded.KeepAwake
	cfg.AutoPauseOnHide = loaded.AutoPauseOnHide
	cfg.HeadlessMode = loaded.HeadlessMode
	cfg.HideDockIcon = loaded.HideDockIcon
	mergedWallpapers := mergeWallpapers(loaded.CustomWallpapers, path)
	cfg.CustomWallpapers = customOnlyWallpapers(mergedWallpapers)
	if loaded.WallpaperID != "" && hasWallpaperID(mergedWallpapers, loaded.WallpaperID) {
		cfg.WallpaperID = loaded.WallpaperID
	}
	if loaded.WallpaperDim != nil {
		dim := clampWallpaperDim(*loaded.WallpaperDim)
		cfg.WallpaperDim = &dim
	}
	return cfg
}

func saveConfig(path string, cfg AppConfig) error {
	if path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

var accentPalette = []string{
	"#8b5cf6", "#3b82f6", "#06b6d4", "#10b981",
	"#f59e0b", "#f43f5e", "#ec4899", "#6366f1",
}

func pickColorForKey(key string) string {
	var sum int
	for _, ch := range key {
		sum += int(ch)
	}
	return accentPalette[sum%len(accentPalette)]
}

var hexColorPattern = regexp.MustCompile(`^#[0-9a-fA-F]{6}$`)

// allowedSiteURL permits standard http/https websites including LAN media servers
// (such as Jellyfin/Emby/Plex on 192.168.x.x or *.local), while blocking local
// dangerous schemes and the app's own remote server port.
func allowedSiteURL(address string, remotePort int) bool {
	u, err := url.Parse(strings.TrimSpace(address))
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Hostname() == "" {
		return false
	}
	host := strings.ToLower(u.Hostname())
	port := u.Port()
	if remotePort > 0 && port == fmt.Sprintf("%d", remotePort) {
		if host == "localhost" || strings.HasSuffix(host, ".localhost") {
			return false
		}
		if ip := net.ParseIP(host); ip != nil && (ip.IsLoopback() || ip.IsPrivate() || ip.IsUnspecified()) {
			return false
		}
	}
	if ip := net.ParseIP(host); ip != nil && ip.IsUnspecified() {
		return false
	}
	return true
}

func normalizeRawURL(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("请输入网站地址")
	}
	if !strings.Contains(trimmed, "://") {
		trimmed = "https://" + trimmed
	}
	u, err := url.Parse(trimmed)
	if err != nil || u.Hostname() == "" {
		return "", errors.New("网站地址格式无效")
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return "", errors.New("仅支持 http 或 https 网站")
	}
	if !allowedSiteURL(u.String(), remoteServerPort) {
		return "", errors.New("不允许打开此本地地址")
	}
	if u.Path == "" && u.RawQuery == "" && u.Fragment == "" {
		u.Path = "/"
	}
	return u.String(), nil
}

func slugifyID(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(raw) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		} else if r == '-' || r == '_' || r == '.' || r == ' ' {
			if b.Len() > 0 && b.String()[b.Len()-1] != '-' {
				b.WriteByte('-')
			}
		}
	}
	out := strings.Trim(b.String(), "-")
	if len(out) > 28 {
		out = out[:28]
	}
	if out == "" {
		out = fmt.Sprintf("site-%d", time.Now().UnixNano()%100000)
	}
	return out
}

func normalizeSource(input Source, remotePort int) (Source, error) {
	normalizedURL, err := normalizeRawURL(input.URL)
	if err != nil {
		return Source{}, err
	}
	if remotePort > 0 && !allowedSiteURL(normalizedURL, remotePort) {
		return Source{}, errors.New("不允许打开此地址")
	}
	parsed, _ := url.Parse(normalizedURL)
	name := strings.TrimSpace(input.Name)
	if name == "" {
		name = strings.TrimPrefix(parsed.Hostname(), "www.")
	}
	if len([]rune(name)) > 32 {
		name = string([]rune(name)[:32])
	}
	id := strings.TrimSpace(input.ID)
	if id == "" {
		id = slugifyID(strings.TrimPrefix(parsed.Hostname(), "www."))
	}
	search := strings.TrimSpace(input.Search)
	if search != "" {
		if normalizedSearch, err := normalizeRawURL(search); err == nil {
			search = normalizedSearch
		} else {
			return Source{}, errors.New("搜索模板地址无效")
		}
	}
	color := strings.TrimSpace(input.Color)
	if !hexColorPattern.MatchString(color) {
		color = pickColorForKey(parsed.Hostname())
	}
	desc := strings.TrimSpace(input.Description)
	if desc == "" {
		desc = parsed.Hostname()
	}
	if len([]rune(desc)) > 64 {
		desc = string([]rune(desc)[:64])
	}
	icon := strings.TrimSpace(input.Icon)
	if icon == "" {
		icon = "globe"
	}
	return Source{
		ID:           id,
		Name:         name,
		URL:          normalizedURL,
		Search:       search,
		Color:        color,
		Description:  desc,
		Icon:         icon,
		Builtin:      input.Builtin,
		OpenInChrome: input.OpenInChrome,
	}, nil
}

var (
	titleTagRe  = regexp.MustCompile(`(?is)<title[^>]*>(.*?)</title>`)
	metaColorRe = regexp.MustCompile(`(?is)<meta[^>]+name=["']theme-color["'][^>]+content=["'](#[0-9a-fA-F]{6})["']`)
	metaColor2  = regexp.MustCompile(`(?is)<meta[^>]+content=["'](#[0-9a-fA-F]{6})["'][^>]+name=["']theme-color["']`)
	linkIconRe  = regexp.MustCompile(`(?is)<link[^>]+rel=["'][^"']*icon[^"']*["'][^>]*>`)
	hrefAttrRe  = regexp.MustCompile(`(?is)href=["']([^"']+)["']`)
)

// fetchSiteMetadata retrieves title, theme color, and favicon for a custom URL.
func fetchSiteMetadata(ctx context.Context, rawURL string) (SiteMeta, error) {
	normalized, err := normalizeRawURL(rawURL)
	if err != nil {
		return SiteMeta{}, err
	}
	parsed, _ := url.Parse(normalized)
	host := strings.TrimPrefix(parsed.Hostname(), "www.")
	meta := SiteMeta{
		Name:        host,
		URL:         normalized,
		Color:       pickColorForKey(host),
		Description: parsed.Hostname(),
		Icon:        "globe",
	}

	// Check if URL matches a known preset first.
	for _, preset := range presetCatalog() {
		if pu, err := url.Parse(preset.URL); err == nil && strings.EqualFold(strings.TrimPrefix(pu.Hostname(), "www."), host) {
			meta.Name = preset.Name
			meta.Color = preset.Color
			meta.Description = preset.Description
			meta.Icon = preset.Icon
			return meta, nil
		}
	}

	reqCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()

	client := &http.Client{Timeout: 4 * time.Second}
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, normalized, nil)
	if err != nil {
		return meta, nil
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15")
	req.Header.Set("Accept", "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8")

	resp, err := client.Do(req)
	if err != nil {
		return meta, nil
	}
	defer resp.Body.Close()

	bodyBytes, err := io.ReadAll(io.LimitReader(resp.Body, 128*1024))
	if err != nil {
		return meta, nil
	}
	body := string(bodyBytes)

	if match := titleTagRe.FindStringSubmatch(body); len(match) > 1 {
		title := strings.TrimSpace(html.UnescapeString(match[1]))
		title = strings.Join(strings.Fields(title), " ")
		if sep := strings.IndexAny(title, "|-_—·"); sep > 1 {
			candidate := strings.TrimSpace(title[:sep])
			if len([]rune(candidate)) >= 2 {
				title = candidate
			}
		}
		if title != "" {
			if len([]rune(title)) > 24 {
				title = string([]rune(title)[:24])
			}
			meta.Name = title
		}
	}

	if match := metaColorRe.FindStringSubmatch(body); len(match) > 1 {
		meta.Color = match[1]
	} else if match := metaColor2.FindStringSubmatch(body); len(match) > 1 {
		meta.Color = match[1]
	}

	var iconURL string
	if linkTag := linkIconRe.FindString(body); linkTag != "" {
		if hrefMatch := hrefAttrRe.FindStringSubmatch(linkTag); len(hrefMatch) > 1 {
			if ref, err := url.Parse(strings.TrimSpace(hrefMatch[1])); err == nil {
				iconURL = parsed.ResolveReference(ref).String()
			}
		}
	}
	if iconURL == "" {
		iconURL = fmt.Sprintf("%s://%s/favicon.ico", parsed.Scheme, parsed.Host)
	}
	if dataURI := fetchFaviconDataURI(reqCtx, client, iconURL); dataURI != "" {
		meta.Icon = dataURI
	}

	return meta, nil
}

func fetchFaviconDataURI(ctx context.Context, client *http.Client, iconURL string) string {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, iconURL, nil)
	if err != nil {
		return ""
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15")
	resp, err := client.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		if resp != nil {
			resp.Body.Close()
		}
		return ""
	}
	defer resp.Body.Close()

	data, err := io.ReadAll(io.LimitReader(resp.Body, 48*1024))
	if err != nil || len(data) < 32 {
		return ""
	}
	contentType := resp.Header.Get("Content-Type")
	if idx := strings.IndexByte(contentType, ';'); idx > 0 {
		contentType = strings.TrimSpace(contentType[:idx])
	}
	if !strings.HasPrefix(contentType, "image/") {
		contentType = http.DetectContentType(data)
		if !strings.HasPrefix(contentType, "image/") {
			if strings.Contains(string(data[:min(len(data), 120)]), "<svg") {
				contentType = "image/svg+xml"
			} else {
				return ""
			}
		}
	}
	return "data:" + contentType + ";base64," + base64.StdEncoding.EncodeToString(data)
}
