import type { ReactNode } from 'react';
import type { Source } from '../mygo';

const ICON_PATHS: Record<string, ReactNode> = {
  phone: (
    <>
      <rect x="7" y="2.5" width="10" height="19" rx="2.8" />
      <path d="M10.5 18h3" />
    </>
  ),
  plus: <path d="M12 5v14M5 12h14" />,
  expand: <path d="M8 3H4a1 1 0 0 0-1 1v4m13-5h4a1 1 0 0 1 1 1v4M3 16v4a1 1 0 0 0 1 1h4m13-5v4a1 1 0 0 1-1 1h-4" />,
  compress: <path d="M4 14h6v6M20 10h-6V4M14 10l7-7M3 21l7-7" />,
  home: (
    <>
      <path d="m3 10.5 9-7.5 9 7.5" />
      <path d="M5.5 9.5V20a1 1 0 0 0 1 1h11a1 1 0 0 0 1-1V9.5" />
    </>
  ),
  back: <path d="m15 5-7 7 7 7" />,
  chevronDown: <path d="m6 9 6 6 6-6" />,
  chevronRight: <path d="m9 6 6 6-6 6" />,
  chevronUp: <path d="m6 15 6-6 6 6" />,
  play: <path d="m6 4 14 8-14 8Z" fill="currentColor" stroke="none" />,
  playPause: (
    <>
      <path d="m4 5 9 7-9 7Z" fill="currentColor" stroke="none" />
      <rect x="15.5" y="5.5" width="2.4" height="13" rx="1" fill="currentColor" stroke="none" />
      <rect x="20" y="5.5" width="2.4" height="13" rx="1" fill="currentColor" stroke="none" />
    </>
  ),
  rewind: (
    <>
      <path d="M11 19 2 12l9-7v14Z" />
      <path d="M22 19l-9-7 9-7v14Z" />
    </>
  ),
  forward: (
    <>
      <path d="m13 19 9-7-9-7v14Z" />
      <path d="m2 19 9-7-9-7v14Z" />
    </>
  ),
  volDown: (
    <>
      <path d="M11 5 6 9H3v6h3l5 4V5Z" />
      <path d="M15.5 9.5a3.5 3.5 0 0 1 0 5" />
    </>
  ),
  volUp: (
    <>
      <path d="M11 5 6 9H3v6h3l5 4V5Z" />
      <path d="M15.5 9.5a3.5 3.5 0 0 1 0 5" />
      <path d="M18.5 7a7 7 0 0 1 0 10" />
    </>
  ),
  mute: (
    <>
      <path d="M11 5 6 9H3v6h3l5 4V5Z" />
      <path d="m22 9-6 6m0-6 6 6" />
    </>
  ),
  close: <path d="m6 6 12 12M6 18 18 6" />,
  reload: <path d="M20 8a8.5 8.5 0 1 0 1.2 6.2M20 3v5.5h-5.5" />,
  search: (
    <>
      <circle cx="10.5" cy="10.5" r="6.5" />
      <path d="m15.5 15.5 5 5" />
    </>
  ),
  keyboard: (
    <>
      <rect x="2.5" y="5" width="19" height="14" rx="2.5" />
      <path d="M6.5 9.5h.01M10 9.5h.01M13.5 9.5h.01M17 9.5h.01M7.5 14.5h9" />
    </>
  ),
  monitor: (
    <>
      <rect x="2.5" y="3.5" width="19" height="13" rx="2.5" />
      <path d="M8.5 20.5h7M12 16.5v4" />
    </>
  ),
  hide: (
    <>
      <path d="M4 12h16" />
      <path d="m8 16 4 4 4-4" />
    </>
  ),
  power: (
    <>
      <path d="M12 3v8" />
      <path d="M7 6.5a7.5 7.5 0 1 0 10 0" />
    </>
  ),
  more: (
    <>
      <circle cx="5.5" cy="12" r="1.5" fill="currentColor" stroke="none" />
      <circle cx="12" cy="12" r="1.5" fill="currentColor" stroke="none" />
      <circle cx="18.5" cy="12" r="1.5" fill="currentColor" stroke="none" />
    </>
  ),
  browser: (
    <>
      <circle cx="12" cy="12" r="9" />
      <path d="M3.5 12h17M12 3a13 13 0 0 1 0 18M12 3a13 13 0 0 0 0 18" />
    </>
  ),
  settings: (
    <>
      <circle cx="12" cy="12" r="3" />
      <path d="M12 3v2.5M12 18.5V21M4.9 4.9l1.8 1.8M17.3 17.3l1.8 1.8M3 12h2.5M18.5 12H21M4.9 19.1l1.8-1.8M17.3 6.7l1.8-1.8" />
    </>
  ),
  trash: (
    <>
      <path d="M4 7h16M9.5 7V4.5a1 1 0 0 1 1-1h3a1 1 0 0 1 1 1V7M6 7l1 13a1.5 1.5 0 0 0 1.5 1.5h7A1.5 1.5 0 0 0 17 20l1-13" />
    </>
  ),
  edit: <path d="M15.5 4.5 19.5 8.5 9 19H5v-4L15.5 4.5Z" />,
  sparkle: <path d="M12 3l1.8 5.2L19 10l-5.2 1.8L12 17l-1.8-5.2L5 10l5.2-1.8L12 3Z" />,
  check: <path d="m5 12.5 4.5 4.5L19 7.5" />,
  trackpad: (
    <>
      <rect x="3" y="4" width="18" height="16" rx="3" />
      <path d="M3 15h18M12 15v5" />
    </>
  ),
  dpad: (
    <>
      <circle cx="12" cy="12" r="9" />
      <circle cx="12" cy="12" r="2.5" />
    </>
  ),
  wallpaper: (
    <>
      <rect x="3" y="4.5" width="18" height="15" rx="3" />
      <circle cx="8.5" cy="9.5" r="1.5" fill="currentColor" stroke="none" />
      <path d="m21 15.5-5-5-6.5 6.5" />
      <path d="m11.5 15-2-2-6.5 5.5" />
    </>
  ),
  grid: (
    <>
      <rect x="3.5" y="3.5" width="7" height="7" rx="1.8" />
      <rect x="13.5" y="3.5" width="7" height="7" rx="1.8" />
      <rect x="3.5" y="13.5" width="7" height="7" rx="1.8" />
      <rect x="13.5" y="13.5" width="7" height="7" rx="1.8" />
    </>
  ),
  upload: (
    <>
      <path d="M12 16V4.5" />
      <path d="m7.5 9 4.5-4.5L16.5 9" />
      <path d="M4 15.5V18a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2.5" />
    </>
  ),
  link: (
    <>
      <path d="M10 14a4.5 4.5 0 0 0 6.36 0l2.83-2.83a4.5 4.5 0 1 0-6.36-6.36L11.5 6.14" />
      <path d="M14 10a4.5 4.5 0 0 0-6.36 0l-2.83 2.83a4.5 4.5 0 1 0 6.36 6.36l1.33-1.33" />
    </>
  ),
  sun: (
    <>
      <circle cx="12" cy="12" r="4" />
      <path d="M12 2.5v2M12 19.5v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2.5 12h2M19.5 12h2M4.93 19.07l1.41-1.41M17.66 6.34l1.41-1.41" />
    </>
  ),
};

export function Icon({ name, size = 20 }: { name: string; size?: number }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      {ICON_PATHS[name]}
    </svg>
  );
}

export function resolveBrandIcon(source: Source): string {
  const icon = source.icon || '';
  if (icon.startsWith('data:image/') || icon.startsWith('http://') || icon.startsWith('https://')) {
    return icon;
  }
  const known = new Set([
    'bilibili',
    'youtube',
    'tencent',
    'iqiyi',
    'douyin',
    'netflix',
    'disney',
    'youku',
    'mango',
    'douyu',
    'huya',
    'twitch',
    'cctv',
    '7movies',
    'ddys',
  ]);
  if (known.has(icon)) return icon;
  if (known.has(source.id)) return source.id;

  const url = (source.url || '').toLowerCase();
  if (url.includes('bilibili.com')) return 'bilibili';
  if (url.includes('youtube.com')) return 'youtube';
  if (url.includes('v.qq.com')) return 'tencent';
  if (url.includes('iqiyi.com')) return 'iqiyi';
  if (url.includes('douyin.com')) return 'douyin';
  if (url.includes('netflix.com')) return 'netflix';
  if (url.includes('disneyplus.com')) return 'disney';
  if (url.includes('youku.com')) return 'youku';
  if (url.includes('mgtv.com')) return 'mango';
  if (url.includes('douyu.com')) return 'douyu';
  if (url.includes('huya.com')) return 'huya';
  if (url.includes('twitch.tv')) return 'twitch';
  if (url.includes('cctv.com')) return 'cctv';
  if (url.includes('7movies.')) return '7movies';
  if (url.includes('ddys.')) return 'ddys';
  return icon || 'globe';
}

export function resolveBrandTheme(source: Source): string {
  const brand = resolveBrandIcon(source);
  if (brand.startsWith('data:image/') || brand.startsWith('http://') || brand.startsWith('https://')) {
    return 'generic';
  }
  const themed = new Set([
    'bilibili',
    'youtube',
    'tencent',
    'iqiyi',
    'douyin',
    'netflix',
    'disney',
    'youku',
    'mango',
    'douyu',
    'huya',
    'twitch',
    'cctv',
    '7movies',
    'ddys',
  ]);
  return themed.has(brand) ? brand : 'generic';
}

const OFFICIAL_BRAND_LABELS: Record<string, string> = {
  bilibili: 'bilibili',
  youtube: 'YouTube',
  tencent: '腾讯视频',
  iqiyi: '爱奇艺',
  douyin: '抖音',
  '7movies': '7movies',
  ddys: '低端影视',
  netflix: 'Netflix',
  disney: 'Disney+',
  youku: '优酷',
  mango: '芒果TV',
  douyu: '斗鱼',
  huya: '虎牙',
  twitch: 'Twitch',
  cctv: '央视网',
};

/**
 * Renders a crisp unified official brand mark for all 15 preset platforms, or a clean favicon / typographic
 * monogram badge for user-added websites (like Emby, Jellyfin, custom NAS, etc.).
 */
export function SiteMark({
  source,
  compact = false,
  poster = false,
}: {
  source: Source;
  compact?: boolean;
  poster?: boolean;
}) {
  const icon = resolveBrandIcon(source);
  const modeClass = `${compact ? 'compact' : ''} ${poster ? 'poster' : ''}`.trim();

  // Custom data URI or external image favicon
  if (icon.startsWith('data:image/') || icon.startsWith('http://') || icon.startsWith('https://')) {
    return (
      <div className={`site-mark custom-favicon ${modeClass}`}>
        <img src={icon} alt="" draggable={false} />
        {!compact && <span className="site-mark-word">{source.name}</span>}
      </div>
    );
  }

  if (icon === 'douyu') {
    return (
      <div className={`site-mark brand-douyu ${modeClass}`}>
        <div className="douyu-official-wrap" aria-hidden="true">
          <span className="douyu-official-bg" />
          <img src="/logos/douyu.png" alt="" draggable={false} className="douyu-official-img" />
        </div>
        {!compact && <span className="site-mark-word">{OFFICIAL_BRAND_LABELS.douyu}</span>}
      </div>
    );
  }

  if (icon in OFFICIAL_BRAND_LABELS) {
    return (
      <div className={`site-mark brand-${icon} official-brand ${modeClass}`}>
        <div className="official-logo-wrap" aria-hidden="true">
          <img src={`/logos/${icon}.png`} alt="" draggable={false} className="official-logo-img" />
        </div>
        {!compact && <span className="site-mark-word">{OFFICIAL_BRAND_LABELS[icon]}</span>}
      </div>
    );
  }

  switch (icon) {
    case 'movie':
      return (
        <div className={`site-mark brand-generic ${modeClass}`}>
          <span
            className="monogram-pill"
            style={{ background: poster ? 'rgba(255,255,255,0.2)' : source.color }}
          >
            <svg viewBox="0 0 24 24" width="22" height="22" fill="none" stroke="#fff" strokeWidth="1.9">
              <rect x="3" y="5" width="18" height="14" rx="2.5" />
              <path d="m10 9.5 5 2.5-5 2.5Z" fill="#fff" stroke="none" />
            </svg>
          </span>
          {!compact && <span className="site-mark-word">{source.name}</span>}
        </div>
      );

    case 'live':
      return (
        <div className={`site-mark brand-generic ${modeClass}`}>
          <span
            className="monogram-pill"
            style={{ background: poster ? 'rgba(255,255,255,0.2)' : source.color }}
          >
            <svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="#fff" strokeWidth="2">
              <circle cx="12" cy="12" r="3" fill="#fff" />
              <path d="M6.8 6.8a7.4 7.4 0 0 0 0 10.4M17.2 6.8a7.4 7.4 0 0 1 0 10.4" strokeLinecap="round" />
            </svg>
          </span>
          {!compact && <span className="site-mark-word">{source.name}</span>}
        </div>
      );

    default: {
      const initial = Array.from(source.name.trim())[0]?.toUpperCase() || 'W';
      return (
        <div className={`site-mark brand-generic ${modeClass}`}>
          <span
            className="monogram-pill"
            style={{ background: poster ? 'rgba(255,255,255,0.22)' : source.color }}
          >
            {initial}
          </span>
          {!compact && <span className="site-mark-word">{source.name}</span>}
        </div>
      );
    }
  }
}
