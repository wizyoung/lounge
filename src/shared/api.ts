import {
  LivingRoom,
  events,
  type Command,
  type Interaction,
  type SiteMeta,
  type Source,
  type State,
  type Wallpaper,
} from '../mygo';

export const isRemote = location.pathname === '/remote' || location.pathname === '/remote/';
export const isDesktop = Boolean(window.mygo);

const DEFAULT_SOURCES: Source[] = [
  {
    id: 'bilibili',
    name: '哔哩哔哩',
    url: 'https://www.bilibili.com/',
    search: 'https://search.bilibili.com/all?keyword=',
    color: '#fb7299',
    description: '番剧、国创、科技与生活视频社区',
    icon: 'bilibili',
    builtin: true,
  },
  {
    id: 'youtube',
    name: 'YouTube',
    url: 'https://www.youtube.com/',
    search: 'https://www.youtube.com/results?search_query=',
    color: '#ff3352',
    description: '全球高清视频与创作者频道',
    icon: 'youtube',
    builtin: true,
  },
  {
    id: 'tencent',
    name: '腾讯视频',
    url: 'https://v.qq.com/',
    search: 'https://v.qq.com/x/search/?q=',
    color: '#19c2f0',
    description: '热播剧集、电影、动漫与体育赛事',
    icon: 'tencent',
    builtin: true,
  },
  {
    id: 'iqiyi',
    name: '爱奇艺',
    url: 'https://www.iqiyi.com/',
    search: 'https://so.iqiyi.com/so/q_',
    color: '#16e073',
    description: '院线电影、独播剧集与自制综艺',
    icon: 'iqiyi',
    builtin: true,
  },
];

const DEFAULT_WALLPAPERS: Wallpaper[] = [
  {
    id: 'liftoff-sunset',
    name: '星舰日落发射',
    subtitle: 'Starship 4K',
    url: '/wallpapers/liftoff-sunset.jpg',
    builtin: true,
  },
  {
    id: 'ambient',
    name: '影院动态光场',
    subtitle: '随当前频道流动',
    url: '',
    builtin: true,
  },
  {
    id: 'golden-liftoff',
    name: '银河星舰起航',
    subtitle: 'Milky Way 4K',
    url: '/wallpapers/golden-liftoff.jpg',
    builtin: true,
  },
  {
    id: 'alps-dusk',
    name: '阿尔卑斯暮色',
    subtitle: '瑞士雪山',
    url: '/wallpapers/alps-dusk.jpg',
    builtin: true,
  },
  {
    id: 'mount-baker',
    name: '贝克雪山云海',
    subtitle: '暮光山脊',
    url: '/wallpapers/mount-baker.jpg',
    builtin: true,
  },
  {
    id: 'aurora-orbit',
    name: '太空极光',
    subtitle: '国际空间站轨道',
    url: '/wallpapers/aurora-orbit.jpg',
    builtin: true,
  },
  {
    id: 'airglow-milkyway',
    name: '气辉银河',
    subtitle: '近地轨道星空',
    url: '/wallpapers/airglow-milkyway.jpg',
    builtin: true,
  },
];

export const initialState: State = {
  sources: DEFAULT_SOURCES,
  presets: DEFAULT_SOURCES,
  selected: 0,
  screen: 'home',
  activeSourceId: '',
  openTabs: [],
  currentTitle: '',
  currentUrl: '',
  canGoBack: false,
  inVideoFullscreen: false,
  videoCurrentTime: 0,
  videoDuration: 0,
  hidden: false,
  headlessMode: false,
  hideDockIcon: false,
  fullScreen: true,
  volume: 50,
  muted: false,
  displays: [],
  displayId: 0,
  pointerSmooth: 'auto',
  keepAwake: true,
  wallpaperId: 'liftoff-sunset',
  wallpaperDim: 22,
  wallpapers: DEFAULT_WALLPAPERS,
  remoteClients: 0,
  pointerReady: true,
  screenRecordingReady: true,
  screenSharingReady: true,
  hostName: '',
  macUsername: '',
  screenLocked: false,
  clamshellClosed: false,
  revision: 0,
};

const TOKEN_STORAGE_KEY = 'living-room-pairing-token';
let token = localStorage.getItem(TOKEN_STORAGE_KEY) || '';

function acceptPairingLink() {
  if (!isRemote || location.hash.length <= 1) return;
  token = location.hash.slice(1);
  try {
    localStorage.setItem(TOKEN_STORAGE_KEY, token);
  } catch {
    // Ignore private-browsing quota errors
  }
  history.replaceState(null, '', '/remote');
}
acceptPairingLink();
window.addEventListener('hashchange', acceptPairingLink);

let previewState: State = { ...initialState };

// --- Remote WebSocket Connection Manager ---

type RemoteListener = {
  onState: (state: State) => void;
  onInteraction: (info: Interaction) => void;
  onStatus: (connected: boolean, authError?: string) => void;
  onError: (message: string) => void;
};

let ws: WebSocket | null = null;
let wsConnected = false;

export function connectRemote(listener: RemoteListener): () => void {
  if (!isRemote) return () => {};

  let closed = false;
  let reconnectTimer: ReturnType<typeof setTimeout> | undefined;
  let pingTimer: ReturnType<typeof setInterval> | undefined;
  let backoff = 600;

  const scheduleReconnect = () => {
    if (closed) return;
    clearTimeout(reconnectTimer);
    reconnectTimer = setTimeout(() => {
      backoff = Math.min(4000, Math.round(backoff * 1.5));
      openSocket();
    }, backoff);
  };

  const openSocket = () => {
    if (closed) return;
    if (!token) {
      listener.onStatus(false, '请用手机扫描电视上的二维码进行配对');
      return;
    }

    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const url = `${proto}//${location.host}/ws?token=${encodeURIComponent(token)}`;

    try {
      ws?.close();
    } catch {
      // ignore
    }

    const socket = new WebSocket(url);
    ws = socket;

    socket.onopen = () => {
      if (closed) {
        socket.close();
        return;
      }
      wsConnected = true;
      backoff = 600;
      listener.onStatus(true);
      clearInterval(pingTimer);
      pingTimer = setInterval(() => {
        if (socket.readyState === WebSocket.OPEN) {
          socket.send(JSON.stringify({ type: 'ping' }));
        }
      }, 15000);
    };

    socket.onmessage = (event) => {
      try {
        const msg = JSON.parse(String(event.data));
        if (msg.type === 'state' && msg.state) {
          listener.onState(msg.state);
        } else if (msg.type === 'interaction' && msg.interaction) {
          listener.onInteraction(msg.interaction);
        } else if (msg.type === 'error' && msg.error) {
          listener.onError(msg.error);
        }
      } catch {
        // Ignore malformed frames
      }
    };

    socket.onclose = async () => {
      clearInterval(pingTimer);
      if (ws === socket) {
        ws = null;
        wsConnected = false;
      }
      if (closed) return;

      // Probe /api/state once to distinguish auth expiry (401) from network drop
      try {
        const res = await fetch('/api/state', {
          headers: { Authorization: `Bearer ${token}` },
          signal: AbortSignal.timeout(2500),
        });
        if (res.status === 401) {
          listener.onStatus(false, '配对码已更新，请重新扫描电视上的二维码');
          return;
        }
      } catch {
        // Offline / Mac sleeping — will keep retrying
      }

      listener.onStatus(false);
      scheduleReconnect();
    };

    socket.onerror = () => {
      // onclose will trigger reconnect
    };
  };

  const onVisible = () => {
    if (!document.hidden && (!ws || ws.readyState !== WebSocket.OPEN)) {
      backoff = 400;
      openSocket();
    }
  };
  document.addEventListener('visibilitychange', onVisible);
  window.addEventListener('focus', onVisible);

  openSocket();

  return () => {
    closed = true;
    clearTimeout(reconnectTimer);
    clearInterval(pingTimer);
    document.removeEventListener('visibilitychange', onVisible);
    window.removeEventListener('focus', onVisible);
    wsConnected = false;
    try {
      ws?.close();
    } catch {
      // ignore
    }
    ws = null;
  };
}

// Fast fire-and-forget over WebSocket for 120fps pointer/scroll/key commands
export function sendFastCommand(command: Command): boolean {
  if (isRemote && ws && wsConnected && ws.readyState === WebSocket.OPEN) {
    if (command.kind === 'pointer-move') {
      ws.send(JSON.stringify({ m: [Math.round((command.dx || 0) * 10) / 10, Math.round((command.dy || 0) * 10) / 10] }));
      return true;
    }
    if (command.kind === 'pointer-scroll') {
      ws.send(JSON.stringify({ s: [Math.round((command.dx || 0) * 10) / 10, Math.round((command.dy || 0) * 10) / 10] }));
      return true;
    }
    ws.send(JSON.stringify({ type: 'command', command }));
    return true;
  }
  return false;
}

async function httpRequest<T>(path: string, body?: unknown, timeoutMs = 8000): Promise<T> {
  const response = await fetch(path, {
    method: body !== undefined ? 'POST' : 'GET',
    headers: {
      Authorization: `Bearer ${token}`,
      'Content-Type': 'application/json',
    },
    body: body !== undefined ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!response.ok) {
    throw new Error((await response.text()).trim() || '请求失败');
  }
  return response.json();
}

export function getState(): Promise<State> {
  if (isRemote) return httpRequest<State>('/api/state');
  return isDesktop ? LivingRoom.state() : Promise.resolve(previewState);
}

export function getInteraction(): Promise<Interaction> {
  if (isRemote) return httpRequest<Interaction>('/api/interaction');
  return isDesktop ? LivingRoom.interaction() : Promise.resolve({ input: null, pointerReady: true });
}

export async function fetchSiteMeta(url: string): Promise<SiteMeta> {
  if (isRemote) return httpRequest<SiteMeta>('/api/meta', { url });
  if (isDesktop) return LivingRoom.fetchMeta(url);
  const clean = url.startsWith('http') ? url : `https://${url}`;
  const host = new URL(clean).hostname.replace(/^www\./, '');
  return { name: host, url: clean, color: '#8b5cf6', description: host, icon: 'globe' };
}

export function resolveWallpaperURL(url: string): string {
  if (!url) return '';
  if (isDesktop && url.startsWith('/wallpapers-custom/')) {
    return `http://127.0.0.1:47831${url}`;
  }
  return url;
}

export async function uploadWallpaper(name: string, dataUrl: string): Promise<State> {
  if (isRemote) return httpRequest<State>('/api/wallpaper/upload', { name, dataUrl }, 25000);
  if (isDesktop) return LivingRoom.uploadWallpaper(name, dataUrl);
  const wp: Wallpaper = {
    id: `wp-preview-${Date.now()}`,
    name: name || '自定义壁纸',
    subtitle: '本地图片',
    url: dataUrl,
    builtin: false,
  };
  previewState = {
    ...previewState,
    wallpapers: [...previewState.wallpapers, wp],
    wallpaperId: wp.id,
    revision: previewState.revision + 1,
  };
  return previewState;
}

export async function addWallpaperURL(name: string, url: string): Promise<State> {
  if (isRemote) return httpRequest<State>('/api/wallpaper/url', { name, url }, 25000);
  if (isDesktop) return LivingRoom.addWallpaperURL(name, url);
  const wp: Wallpaper = {
    id: `wp-preview-${Date.now()}`,
    name: name || '网络壁纸',
    subtitle: '网络壁纸',
    url,
    builtin: false,
  };
  previewState = {
    ...previewState,
    wallpapers: [...previewState.wallpapers, wp],
    wallpaperId: wp.id,
    revision: previewState.revision + 1,
  };
  return previewState;
}

export async function sendCommand(command: Command): Promise<State | null> {
  if (isRemote) {
    // High-frequency pointer/key commands use WebSocket directly for minimal latency
    if (
      ['pointer-move', 'pointer-scroll', 'pointer-click', 'pointer-start', 'key'].includes(
        command.kind,
      ) &&
      sendFastCommand(command)
    ) {
      return null;
    }
    return httpRequest<State>('/api/command', command);
  }
  if (isDesktop) {
    return LivingRoom.send(command);
  }

  // Browser preview mock behavior
  const next: State = {
    ...previewState,
    sources: [...previewState.sources],
    revision: previewState.revision + 1,
  };
  if (command.kind === 'focus') {
    const idx = next.sources.findIndex((s) => s.id === command.value);
    if (idx >= 0) next.selected = idx;
  } else if (command.kind === 'left') {
    next.selected = (next.selected + next.sources.length - 1) % next.sources.length;
  } else if (command.kind === 'right') {
    next.selected = (next.selected + 1) % next.sources.length;
  } else if (command.kind === 'open' || command.kind === 'select') {
    const src = next.sources.find((s) => s.id === command.value) || next.sources[next.selected];
    if (src) window.open(src.url, '_blank', 'noopener,noreferrer');
  } else if (command.kind === 'source-add' && command.source) {
    next.sources.push({ ...command.source, id: command.source.id || `site-${Date.now()}` });
  } else if (command.kind === 'source-delete') {
    next.sources = next.sources.filter((s) => s.id !== command.value);
    next.selected = Math.min(next.selected, Math.max(0, next.sources.length - 1));
  } else if (command.kind === 'wallpaper-select') {
    next.wallpaperId = command.value;
  } else if (command.kind === 'wallpaper-dim') {
    next.wallpaperDim = Math.max(0, Math.min(70, Number(command.value) || 0));
  } else if (command.kind === 'wallpaper-remove') {
    next.wallpapers = next.wallpapers.filter((w) => w.id !== command.value || w.builtin);
    if (next.wallpaperId === command.value) next.wallpaperId = 'liftoff-sunset';
  } else if (command.kind === 'headless-mode') {
    const enabled = command.value === 'true' || command.value === '1';
    next.headlessMode = enabled;
    if (enabled && command.target !== 'keep-window') next.hidden = true;
  } else if (command.kind === 'hide-dock') {
    next.hideDockIcon = command.value === 'true' || command.value === '1';
  }
  previewState = next;
  return next;
}

export function onDesktopState(callback: (state: State) => void): () => void {
  return isDesktop && !isRemote ? events.stateChanged.on(callback) : () => {};
}

export function onDesktopOpenModal(callback: (modal: string) => void): () => void {
  return isDesktop && !isRemote ? events.openModal.on(callback) : () => {};
}

export async function consumePendingModal(): Promise<string> {
  if (!isDesktop || isRemote) return '';
  try {
    return await LivingRoom.consumePendingModal();
  } catch {
    return '';
  }
}

export async function pairingURLs(): Promise<string[]> {
  if (!isDesktop) {
    return [`${location.origin}/remote#preview`];
  }
  return (await LivingRoom.pair()).urls;
}
