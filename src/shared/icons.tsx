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

/**
 * Renders a crisp unified brand mark for built-in & preset platforms, or a clean favicon / typographic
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

  switch (icon) {
    case 'bilibili':
      return (
        <div className={`site-mark brand-bilibili ${modeClass}`}>
          <svg viewBox="0 0 48 48" aria-hidden="true">
            <path
              d="M15 8.5 20.5 14M33 8.5 27.5 14"
              stroke={poster ? '#ffffff' : '#fb7299'}
              strokeWidth="3.4"
              strokeLinecap="round"
            />
            <rect
              x="6"
              y="14"
              width="36"
              height="25"
              rx="7.5"
              fill={poster ? 'rgba(255,255,255,0.12)' : 'none'}
              stroke={poster ? '#ffffff' : '#fb7299'}
              strokeWidth="3.4"
            />
            <path
              d="M16 24v4M32 24v4"
              stroke="#ffffff"
              strokeWidth="3.4"
              strokeLinecap="round"
            />
          </svg>
          {!compact && <span className="site-mark-word">bilibili</span>}
        </div>
      );

    case 'youtube':
      return (
        <div className={`site-mark brand-youtube ${modeClass}`}>
          <svg viewBox="0 0 56 40" aria-hidden="true">
            <rect width="56" height="40" rx="11" fill="#ff0033" />
            <path d="m23 12 14 8-14 8Z" fill="#fff" />
          </svg>
          {!compact && <span className="site-mark-word">YouTube</span>}
        </div>
      );

    case 'tencent':
      return (
        <div className={`site-mark brand-tencent ${modeClass}`}>
          <svg viewBox="0 0 48 48" aria-hidden="true">
            <path d="M9 9.5C9 6.6 12.2 4.8 14.8 6.2L39.5 19.7C42.2 21.2 42.2 25 39.5 26.5L14.8 40C12.2 41.4 9 39.6 9 36.7Z" fill="#19c2f0" />
            <path d="M13 13.5 34.5 23.1 13 33.5Z" fill="#ffbe3b" />
            <path d="M15 18 27 23.2 15 28.8Z" fill="#67e856" />
          </svg>
          {!compact && <span className="site-mark-word">腾讯视频</span>}
        </div>
      );

    case 'iqiyi':
      return (
        <div className={`site-mark brand-iqiyi ${modeClass}`}>
          <span className="iqiyi-glyph">iQIYI</span>
        </div>
      );

    case 'netflix':
      return (
        <div className={`site-mark brand-netflix ${modeClass}`}>
          <span className="netflix-glyph">{compact ? 'N' : 'NETFLIX'}</span>
        </div>
      );

    case 'disney':
      return (
        <div className={`site-mark brand-disney ${modeClass}`}>
          <svg viewBox="0 0 112 58" aria-hidden="true">
            <defs>
              <linearGradient id="disneyArc" x1="0%" y1="100%" x2="100%" y2="0%">
                <stop offset="0%" stopColor="#38bdf8" />
                <stop offset="55%" stopColor="#60a5fa" />
                <stop offset="100%" stopColor="#e0f2fe" />
              </linearGradient>
            </defs>
            <path
              d="M14 27C28 6 72 4 95 21"
              fill="none"
              stroke="url(#disneyArc)"
              strokeWidth="4.2"
              strokeLinecap="round"
            />
            <circle cx="96" cy="22" r="2.8" fill="#e0f2fe" />
            <text
              x="48"
              y="47"
              textAnchor="middle"
              fill="#ffffff"
              fontSize="28"
              fontWeight="800"
              fontFamily="Georgia, 'Times New Roman', serif"
              fontStyle="italic"
              letterSpacing="-0.6"
            >
              Disney
            </text>
            <path d="M97 31v13M90.5 37.5h13" stroke="#38bdf8" strokeWidth="3.8" strokeLinecap="round" />
          </svg>
        </div>
      );

    case 'youku':
      return (
        <div className={`site-mark brand-youku ${modeClass}`}>
          <svg viewBox="0 0 48 48" aria-hidden="true">
            <defs>
              <linearGradient id="ykBlue" x1="0%" y1="0%" x2="100%" y2="100%">
                <stop offset="0%" stopColor="#38bdf8" />
                <stop offset="100%" stopColor="#2563eb" />
              </linearGradient>
              <linearGradient id="ykPink" x1="0%" y1="100%" x2="100%" y2="0%">
                <stop offset="0%" stopColor="#ff3b6b" />
                <stop offset="100%" stopColor="#ff7aa2" />
              </linearGradient>
            </defs>
            {/* Iconic Youku overlapping blue/pink play chevron */}
            <path
              d="M14 13.5 34.5 24"
              stroke="url(#ykBlue)"
              strokeWidth="8.5"
              strokeLinecap="round"
            />
            <path
              d="M14 34.5 34.5 24"
              stroke="url(#ykPink)"
              strokeWidth="8.5"
              strokeLinecap="round"
            />
            <circle cx="14" cy="24" r="4.2" fill="#22d3ee" />
          </svg>
          {!compact && <span className="site-mark-word">优酷</span>}
        </div>
      );

    case 'mango':
      return (
        <div className={`site-mark brand-mango ${modeClass}`}>
          <svg viewBox="0 0 48 48" aria-hidden="true">
            <defs>
              <linearGradient id="mgGrad" x1="15%" y1="10%" x2="85%" y2="95%">
                <stop offset="0%" stopColor="#ffb703" />
                <stop offset="55%" stopColor="#ff7a00" />
                <stop offset="100%" stopColor="#ff4800" />
              </linearGradient>
            </defs>
            {/* Stylized Mango TV vibrant orange fruit + curved notch */}
            <path
              d="M27.5 8.5C35.5 11 40 19 38.5 27.5 36.8 36.8 27.2 42 18.2 40.2 11.5 38.8 8.2 33.4 9.5 26.8 10.8 20.5 18 17.5 22 12.2 23.6 10 25.4 8 27.5 8.5Z"
              fill={poster ? '#ffffff' : 'url(#mgGrad)'}
            />
            <path
              d="M21.5 20.5 31 25.8 21.5 31.2Z"
              fill={poster ? '#ff6200' : '#ffffff'}
              opacity="0.96"
            />
            <path
              d="M26 7.5C29.5 4.8 34.5 5 36.5 7.5 33.5 9.5 29.2 9.8 26 7.5Z"
              fill={poster ? '#bbf7d0' : '#4ade80'}
            />
          </svg>
          {!compact && <span className="site-mark-word">芒果TV</span>}
        </div>
      );

    case 'douyu':
      return (
        <div className={`site-mark brand-douyu ${modeClass}`}>
          <div className="douyu-official-wrap" aria-hidden="true">
            {!poster && <span className="douyu-official-bg" />}
            <img src="/logos/douyu.png" alt="" draggable={false} className="douyu-official-img" />
          </div>
          {!compact && <span className="site-mark-word">斗鱼</span>}
        </div>
      );

    case 'huya':
      return (
        <div className={`site-mark brand-huya ${modeClass}`}>
          <svg viewBox="0 0 48 48" aria-hidden="true">
            <defs>
              <linearGradient id="hyGrad" x1="0%" y1="0%" x2="100%" y2="100%">
                <stop offset="0%" stopColor="#ffc300" />
                <stop offset="100%" stopColor="#ff7b00" />
              </linearGradient>
            </defs>
            {!poster && <rect x="4" y="4" width="40" height="40" rx="12" fill="url(#hyGrad)" />}
            {/* Iconic Huya stylized tiger face with ears & fangs */}
            <path
              d="M13 15.5 19.5 19.5A12 12 0 0 1 28.5 19.5L35 15.5 34 25.5C34 32 29.5 36.5 24 36.5S14 32 14 25.5Z"
              fill="#ffffff"
            />
            <circle cx="19.5" cy="25.5" r="2.2" fill="#1e1b24" />
            <circle cx="28.5" cy="25.5" r="2.2" fill="#1e1b24" />
            <path d="M21.5 30.5 24 32.5 26.5 30.5" fill="none" stroke="#ff7b00" strokeWidth="2.2" strokeLinecap="round" strokeLinejoin="round" />
          </svg>
          {!compact && <span className="site-mark-word">虎牙</span>}
        </div>
      );

    case 'twitch':
      return (
        <div className={`site-mark brand-twitch ${modeClass}`}>
          <svg viewBox="0 0 48 48" aria-hidden="true">
            {/* Iconic Twitch purple Glitch speech-bubble logo */}
            <path
              d="M11 6 7 12.5V37h9v6.5L22.5 37H29l12-12V6H11Z"
              fill={poster ? 'rgba(255,255,255,0.22)' : '#9146ff'}
            />
            <path
              d="M36.5 23.5 30.5 29.5H23l-5 5v-5h-6V10.5h24.5v13Z"
              fill="#ffffff"
            />
            <rect x="27.5" y="15" width="3.4" height="9.5" rx="0.8" fill="#7c3aed" />
            <rect x="19.5" y="15" width="3.4" height="9.5" rx="0.8" fill="#7c3aed" />
          </svg>
          {!compact && <span className="site-mark-word">Twitch</span>}
        </div>
      );

    case 'cctv':
      return (
        <div className={`site-mark brand-cctv ${modeClass}`}>
          <svg viewBox="0 0 64 40" aria-hidden="true">
            <rect
              x="2"
              y="4"
              width="60"
              height="32"
              rx="9"
              fill={poster ? 'rgba(255,255,255,0.18)' : '#dc2626'}
              stroke={poster ? 'rgba(255,255,255,0.42)' : 'none'}
              strokeWidth="1.5"
            />
            <text
              x="32"
              y="26.5"
              textAnchor="middle"
              fill="#ffffff"
              fontSize="17"
              fontWeight="900"
              fontStyle="italic"
              fontFamily="-apple-system, BlinkMacSystemFont, sans-serif"
              letterSpacing="0.5"
            >
              CCTV
            </text>
          </svg>
          {!compact && <span className="site-mark-word">央视网</span>}
        </div>
      );

    case 'douyin':
      return (
        <div className={`site-mark brand-douyin ${modeClass}`}>
          <svg viewBox="0 0 48 48" aria-hidden="true">
            <rect
              x="4"
              y="4"
              width="40"
              height="40"
              rx="12"
              fill={poster ? 'rgba(255,255,255,0.06)' : '#12131a'}
              stroke="rgba(255,255,255,0.16)"
              strokeWidth="1.2"
            />
            <g transform="translate(-1.3, -1.0)">
              <path
                d="M27.5 13v14.8a5.6 5.6 0 1 1-4-5.35v3.35a2.35 2.35 0 1 0 1.4 2.15V13h2.6c.45 2.7 2.55 4.9 5.3 5.25v2.85c-2-.15-3.85-.85-5.3-2.1Z"
                fill="#25f4ee"
              />
            </g>
            <g transform="translate(1.3, 1.0)">
              <path
                d="M27.5 13v14.8a5.6 5.6 0 1 1-4-5.35v3.35a2.35 2.35 0 1 0 1.4 2.15V13h2.6c.45 2.7 2.55 4.9 5.3 5.25v2.85c-2-.15-3.85-.85-5.3-2.1Z"
                fill="#fe2c55"
              />
            </g>
            <path
              d="M27.5 13v14.8a5.6 5.6 0 1 1-4-5.35v3.35a2.35 2.35 0 1 0 1.4 2.15V13h2.6c.45 2.7 2.55 4.9 5.3 5.25v2.85c-2-.15-3.85-.85-5.3-2.1Z"
              fill="#ffffff"
            />
          </svg>
          {!compact && <span className="site-mark-word">抖音</span>}
        </div>
      );

    case '7movies':
      return (
        <div className={`site-mark brand-7movies ${modeClass}`}>
          <svg viewBox="0 0 48 48" aria-hidden="true">
            <defs>
              <linearGradient id="m7Grad" x1="0%" y1="0%" x2="100%" y2="100%">
                <stop offset="0%" stopColor="#c084fc" />
                <stop offset="100%" stopColor="#7c3aed" />
              </linearGradient>
            </defs>
            <rect
              x="4"
              y="4"
              width="40"
              height="40"
              rx="12"
              fill={poster ? 'rgba(255,255,255,0.16)' : 'url(#m7Grad)'}
              stroke={poster ? 'rgba(255,255,255,0.28)' : 'none'}
              strokeWidth="1.2"
            />
            <path d="M15 15h18l-10 19" fill="none" stroke="#ffffff" strokeWidth="4.6" strokeLinecap="round" strokeLinejoin="round" />
            <circle cx="32.5" cy="31.5" r="3.4" fill="#fde047" />
          </svg>
          {!compact && <span className="site-mark-word">7movies</span>}
        </div>
      );

    case 'ddys':
      return (
        <div className={`site-mark brand-ddys ${modeClass}`}>
          <svg viewBox="0 0 48 48" aria-hidden="true">
            <defs>
              <linearGradient id="ddGrad" x1="0%" y1="0%" x2="100%" y2="100%">
                <stop offset="0%" stopColor="#fbbf24" />
                <stop offset="100%" stopColor="#d97706" />
              </linearGradient>
            </defs>
            <rect
              x="4"
              y="4"
              width="40"
              height="40"
              rx="12"
              fill={poster ? 'rgba(18,14,10,0.88)' : 'url(#ddGrad)'}
            />
            <text
              x="24"
              y="30.5"
              textAnchor="middle"
              fill={poster ? '#fbbf24' : '#14110b'}
              fontSize="19"
              fontWeight="900"
              fontFamily="-apple-system, BlinkMacSystemFont, sans-serif"
              letterSpacing="-0.5"
            >
              DD
            </text>
          </svg>
          {!compact && <span className="site-mark-word">低端影视</span>}
        </div>
      );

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
