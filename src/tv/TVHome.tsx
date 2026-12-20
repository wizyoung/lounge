import {
  useEffect,
  useMemo,
  useRef,
  useState,
  type ChangeEvent,
  type CSSProperties,
  type FormEvent,
  type ReactNode,
} from 'react';
import QRCode from 'qrcode';
import type { Command, State, Wallpaper } from '../mygo';
import {
  addWallpaperURL,
  consumePendingModal,
  onDesktopOpenModal,
  pairingURLs,
  resolveWallpaperURL,
  uploadWallpaper,
} from '../shared/api';
import { Icon, SiteMark, resolveBrandTheme } from '../shared/icons';
import { SiteManager } from '../shared/SiteManager';

type Props = {
  state: State;
  send: (cmd: Command) => Promise<boolean>;
};

function computeDockCols(width: number): number {
  if (width >= 1160) return 6;
  if (width >= 860) return 5;
  return 4;
}

function fileToWallpaperDataURL(file: File): Promise<string> {
  const directTypes = new Set(['image/jpeg', 'image/png', 'image/webp']);
  const readAsDataURL = (blob: Blob) =>
    new Promise<string>((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(String(reader.result || ''));
      reader.onerror = () => reject(new Error('读取本地图片失败'));
      reader.readAsDataURL(blob);
    });

  if (directTypes.has(file.type) && file.size <= 20 * 1024 * 1024) {
    return readAsDataURL(file);
  }

  return new Promise<string>((resolve, reject) => {
    const objectURL = URL.createObjectURL(file);
    const img = new Image();
    img.onload = () => {
      try {
        const maxW = 3840;
        const maxH = 2160;
        const scale = Math.min(1, maxW / img.naturalWidth, maxH / img.naturalHeight);
        const w = Math.max(1, Math.round(img.naturalWidth * scale));
        const h = Math.max(1, Math.round(img.naturalHeight * scale));
        const canvas = document.createElement('canvas');
        canvas.width = w;
        canvas.height = h;
        const ctx = canvas.getContext('2d');
        if (!ctx) {
          reject(new Error('无法处理图片格式'));
          return;
        }
        ctx.drawImage(img, 0, 0, w, h);
        resolve(canvas.toDataURL('image/jpeg', 0.92));
      } catch {
        reject(new Error('图片转换失败，请尝试 JPG / PNG / WebP 格式'));
      } finally {
        URL.revokeObjectURL(objectURL);
      }
    };
    img.onerror = () => {
      URL.revokeObjectURL(objectURL);
      reject(new Error('无法解码该图片，请选择 JPG / PNG / WebP 图片'));
    };
    img.src = objectURL;
  });
}

/** Isolated clock so minute ticks never re-render the TV home grid or backdrop. */
function TVClock() {
  const [now, setNow] = useState(() => new Date());

  useEffect(() => {
    const timer = window.setInterval(() => {
      const next = new Date();
      setNow((prev) =>
        prev.getMinutes() === next.getMinutes() && prev.getHours() === next.getHours() ? prev : next,
      );
    }, 5000);
    return () => window.clearInterval(timer);
  }, []);

  const hour = now.getHours();
  const greeting =
    hour < 6 ? '夜深了' : hour < 12 ? '早上好' : hour < 18 ? '下午好' : '晚上好';

  return (
    <div className="tv-clock-block">
      <span className="tv-greeting-eyebrow">{greeting}</span>
      <div className="tv-clock-row">
        <time className="tv-time">
          {now.toLocaleTimeString('zh-CN', {
            hour: '2-digit',
            minute: '2-digit',
            hour12: false,
          })}
        </time>
        <span className="tv-clock-divider" aria-hidden="true" />
        <span className="tv-date">
          {now.toLocaleDateString('zh-CN', {
            month: 'long',
            day: 'numeric',
            weekday: 'long',
          })}
        </span>
      </div>
    </div>
  );
}

function ModalShell({
  onClose,
  wide = false,
  children,
}: {
  onClose: () => void;
  wide?: boolean;
  children: ReactNode;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const dialog = ref.current;
    if (dialog && !dialog.open) dialog.showModal();
  }, []);
  return (
    <dialog
      ref={ref}
      className={`tv-modal ${wide ? 'wide' : ''}`}
      onCancel={(e) => {
        e.preventDefault();
        onClose();
      }}
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      {children}
    </dialog>
  );
}

function PairModal({
  remoteClients,
  send,
  onClose,
}: {
  remoteClients: number;
  send: (cmd: Command) => Promise<boolean>;
  onClose: () => void;
}) {
  const [urls, setURLs] = useState<string[]>([]);
  const [selectedUrl, setSelectedUrl] = useState('');
  const [qr, setQR] = useState('');
  const [error, setError] = useState('');
  const [resetting, setResetting] = useState(false);
  const [copiedKey, setCopiedKey] = useState(false);
  const [justConnected, setJustConnected] = useState(false);
  const minClientsRef = useRef(remoteClients);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;

  useEffect(() => {
    if (remoteClients < minClientsRef.current) {
      minClientsRef.current = remoteClients;
    } else if (remoteClients > minClientsRef.current && !justConnected) {
      setJustConnected(true);
    }
  }, [remoteClients, justConnected]);

  useEffect(() => {
    if (!justConnected) return;
    const timer = window.setTimeout(() => {
      onCloseRef.current();
    }, 900);
    return () => window.clearTimeout(timer);
  }, [justConnected]);

  const pairingToken = useMemo(() => {
    if (!selectedUrl) return '';
    try {
      return new URL(selectedUrl).hash.replace(/^#/, '');
    } catch {
      return '';
    }
  }, [selectedUrl]);

  const copyToken = async () => {
    if (!pairingToken) return;
    try {
      await navigator.clipboard.writeText(pairingToken);
      setCopiedKey(true);
      window.setTimeout(() => setCopiedKey(false), 1800);
    } catch {
      // Ignore if clipboard API unavailable
    }
  };

  const loadUrls = async () => {
    try {
      const list = await pairingURLs();
      setURLs(list);
      setSelectedUrl(list[0] || '');
      if (!list.length) {
        setError('请先将 Mac 连接到家庭 Wi-Fi 或局域网');
      } else {
        setError('');
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : '无法获取连接地址');
    }
  };

  useEffect(() => {
    void loadUrls();
  }, []);

  useEffect(() => {
    if (!selectedUrl) return;
    QRCode.toDataURL(selectedUrl, {
      width: 360,
      margin: 2,
      color: { dark: '#0b0d14', light: '#ffffff' },
    })
      .then(setQR)
      .catch(() => setError('二维码生成失败'));
  }, [selectedUrl]);

  const resetToken = async () => {
    setResetting(true);
    try {
      if (await send({ kind: 'token-reset', value: '' })) {
        minClientsRef.current = 0;
        setJustConnected(false);
        await loadUrls();
      }
    } finally {
      setResetting(false);
    }
  };

  return (
    <ModalShell onClose={onClose}>
      <div className="pair-dialog">
        <div className="sm-header">
          <div>
            <span className="eyebrow">PHONE REMOTE</span>
            <h2>手机变成客厅遥控器</h2>
          </div>
          <button className="circle-close" onClick={onClose} aria-label="关闭">
            <Icon name="close" size={18} />
          </button>
        </div>

        <p className="modal-lead">
          用 iPhone「Lounge」App 直接扫码配对（120Hz 极速直连），也支持系统相机扫码网页使用或手动填写下方密钥。
        </p>

        {error ? (
          <p className="error-text" role="alert">
            {error}
          </p>
        ) : (
          <div className="pair-content">
            <div className="qr-card">
              {qr ? <img src={qr} alt="扫码连接手机遥控器" /> : <span>正在生成二维码…</span>}
            </div>
            <div className="pair-meta">
              {justConnected ? (
                <div className="pair-success-banner">
                  <span>✓</span> 手机已连接成功，正在自动关闭…
                </div>
              ) : (
                <div className={`pair-status-pill ${remoteClients > 0 ? 'online' : ''}`}>
                  <i />
                  {remoteClients > 0 ? `已连接 ${remoteClients} 台手机` : '等待手机连接…'}
                </div>
              )}

              {urls.length > 1 && (
                <label className="pair-select-wrap">
                  <span>选择局域网地址</span>
                  <select value={selectedUrl} onChange={(e) => setSelectedUrl(e.target.value)}>
                    {urls.map((u) => (
                      <option key={u} value={u}>
                        {new URL(u).host}
                      </option>
                    ))}
                  </select>
                </label>
              )}

              {selectedUrl && (
                <div className="pair-link-row">
                  <span className="pair-host">{new URL(selectedUrl).host}</span>
                  <a href={selectedUrl} target="_blank" rel="noreferrer">
                    本机打开测试 ↗
                  </a>
                </div>
              )}

              {pairingToken && (
                <div className="pair-key-box">
                  <div className="pair-key-header">
                    <span>配对密钥（Key / Token）</span>
                    <button type="button" className="pair-copy-btn" onClick={() => void copyToken()}>
                      {copiedKey ? '✓ 已复制' : '复制密钥'}
                    </button>
                  </div>
                  <code className="pair-key-value">{pairingToken}</code>
                </div>
              )}

              <button
                type="button"
                className="ghost-btn small-btn"
                disabled={resetting}
                onClick={() => void resetToken()}
              >
                {resetting ? '正在重置…' : '重置配对密钥（踢出已配对设备）'}
              </button>
            </div>
          </div>
        )}
      </div>
    </ModalShell>
  );
}

function WallpaperModal({
  state,
  accent,
  previewDim,
  onPreviewDim,
  send,
  onClose,
}: {
  state: State;
  accent: string;
  previewDim: number | null;
  onPreviewDim: (dim: number | null) => void;
  send: (cmd: Command) => Promise<boolean>;
  onClose: () => void;
}) {
  const fileInputRef = useRef<HTMLInputElement>(null);
  const [showUrlForm, setShowUrlForm] = useState(false);
  const [urlInput, setUrlInput] = useState('');
  const [nameInput, setNameInput] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');

  const wallpapers = state.wallpapers ?? [];
  const activeDim = previewDim ?? state.wallpaperDim ?? 22;

  useEffect(() => {
    return () => onPreviewDim(null);
  }, [onPreviewDim]);

  const handleFileChange = async (event: ChangeEvent<HTMLInputElement>) => {
    const file = event.target.files?.[0];
    event.target.value = '';
    if (!file) return;
    setBusy(true);
    setError('');
    try {
      const dataUrl = await fileToWallpaperDataURL(file);
      const baseName = file.name.replace(/\.[^/.]+$/, '').replace(/[_-]+/g, ' ').trim();
      await uploadWallpaper(baseName || '自定义壁纸', dataUrl);
    } catch (err) {
      setError(err instanceof Error ? err.message : '上传壁纸失败');
    } finally {
      setBusy(false);
    }
  };

  const handleUrlSubmit = async (event: FormEvent) => {
    event.preventDefault();
    const raw = urlInput.trim();
    if (!raw) {
      setError('请粘贴壁纸网页链接或图片直链');
      return;
    }
    setBusy(true);
    setError('');
    try {
      await addWallpaperURL(nameInput.trim(), raw);
      setUrlInput('');
      setNameInput('');
      setShowUrlForm(false);
    } catch (err) {
      setError(err instanceof Error ? err.message : '添加网络壁纸失败');
    } finally {
      setBusy(false);
    }
  };

  const commitDim = (value: number) => {
    onPreviewDim(value);
    void send({ kind: 'wallpaper-dim', value: String(value) }).then(() => {
      onPreviewDim(null);
    });
  };

  return (
    <ModalShell wide onClose={onClose}>
      <div className="wp-dialog">
        <div className="sm-header">
          <div>
            <span className="eyebrow">WALLPAPER & ATMOSPHERE</span>
            <h2>壁纸库与影院氛围</h2>
          </div>
          <button className="circle-close" onClick={onClose} aria-label="关闭">
            <Icon name="close" size={18} />
          </button>
        </div>

        <div className="wp-toolbar">
          <div className="wp-actions">
            <input
              ref={fileInputRef}
              type="file"
              accept="image/*"
              className="sr-only"
              onChange={(e) => void handleFileChange(e)}
            />
            <button
              type="button"
              className="primary-btn compact"
              disabled={busy}
              onClick={() => fileInputRef.current?.click()}
            >
              <Icon name="upload" size={16} />
              <span>{busy ? '正在导入…' : '从本地选择图片'}</span>
            </button>

            <button
              type="button"
              className={`ghost-btn small-btn ${showUrlForm ? 'active' : ''}`}
              disabled={busy}
              onClick={() => {
                setError('');
                setShowUrlForm((v) => !v);
              }}
            >
              <Icon name="link" size={15} />
              <span>链接导入</span>
            </button>
          </div>

          <label className="wp-dim-control">
            <Icon name="sun" size={15} />
            <span className="wp-dim-label">背景压暗</span>
            <input
              type="range"
              min={0}
              max={68}
              step={2}
              value={activeDim}
              onChange={(e) => onPreviewDim(Number(e.target.value))}
              onMouseUp={(e) => commitDim(Number((e.target as HTMLInputElement).value))}
              onTouchEnd={(e) => commitDim(Number((e.target as HTMLInputElement).value))}
              onKeyUp={(e) => commitDim(Number((e.target as HTMLInputElement).value))}
            />
            <span className="wp-dim-value">{activeDim}%</span>
          </label>
        </div>

        {showUrlForm && (
          <div className="wp-url-box">
            <form className="wp-url-form" onSubmit={(e) => void handleUrlSubmit(e)}>
              <input
                type="text"
                inputMode="url"
                placeholder="粘贴图片直链或壁纸网页链接（如 Wallhaven / Unsplash / Pexels）"
                value={urlInput}
                onChange={(e) => setUrlInput(e.target.value)}
                disabled={busy}
                autoFocus
              />
              <input
                type="text"
                placeholder="壁纸名称（可选）"
                value={nameInput}
                onChange={(e) => setNameInput(e.target.value)}
                disabled={busy}
                className="wp-name-input"
              />
              <button type="submit" className="primary-btn compact" disabled={busy}>
                {busy ? '提取下载中…' : '提取并设为壁纸'}
              </button>
            </form>
            <p className="wp-url-hint">
              支持直接粘贴原图链接，或壁纸站点页面链接（自动提取高清原图并永久保存到本地）。
            </p>
          </div>
        )}

        {error && (
          <p className="error-text" role="alert">
            {error}
          </p>
        )}

        <div className="wp-grid">
          {wallpapers.map((wp) => {
            const isActive = state.wallpaperId === wp.id;
            const isAmbient = wp.id === 'ambient' || !wp.url;
            const imgUrl = resolveWallpaperURL(wp.url);
            return (
              <div key={wp.id} className={`wp-card ${isActive ? 'active' : ''}`}>
                <button
                  type="button"
                  className="wp-card-btn"
                  onClick={() => void send({ kind: 'wallpaper-select', value: wp.id })}
                >
                  {isAmbient ? (
                    <div
                      className="wp-thumb wp-thumb-ambient"
                      style={{ '--preview-accent': accent } as CSSProperties}
                    >
                      <Icon name="sparkle" size={26} />
                    </div>
                  ) : (
                    <div className="wp-thumb">
                      <img src={imgUrl} alt={wp.name} loading="lazy" draggable={false} />
                    </div>
                  )}

                  <div className="wp-card-scrim" />

                  <div className="wp-card-badges">
                    {wp.subtitle.includes('4K') && <span className="wp-badge-4k">4K</span>}
                    {!wp.builtin && <span className="wp-badge-custom">自定义</span>}
                  </div>

                  {isActive && (
                    <span className="wp-check-badge" aria-label="当前使用">
                      <Icon name="check" size={14} />
                    </span>
                  )}

                  <div className="wp-card-meta">
                    <strong>{wp.name}</strong>
                    <span>{wp.subtitle}</span>
                  </div>
                </button>

                {!wp.builtin && (
                  <button
                    type="button"
                    className="wp-delete-btn"
                    title="删除自定义壁纸"
                    aria-label={`删除壁纸 ${wp.name}`}
                    onClick={(e) => {
                      e.stopPropagation();
                      void send({ kind: 'wallpaper-remove', value: wp.id });
                    }}
                  >
                    <Icon name="trash" size={14} />
                  </button>
                )}
              </div>
            );
          })}
        </div>
      </div>
    </ModalShell>
  );
}

function SettingsModal({
  state,
  send,
  onOpenSites,
  onOpenQuit,
  onClose,
}: {
  state: State;
  send: (cmd: Command) => Promise<boolean>;
  onOpenSites: () => void;
  onOpenQuit: () => void;
  onClose: () => void;
}) {
  useEffect(() => {
    void send({ kind: 'permissions-refresh', value: '' });
  }, [send]);

  const allPermsReady = state.pointerReady && state.screenRecordingReady && state.screenSharingReady;

  return (
    <ModalShell wide onClose={onClose}>
      <div className="settings-dialog">
        <div className="sm-header">
          <div>
            <span className="eyebrow">SYSTEM & PERMISSIONS</span>
            <h2>Lounge 设置与权限自检</h2>
          </div>
          <button className="circle-close" onClick={onClose} aria-label="关闭">
            <Icon name="close" size={18} />
          </button>
        </div>

        <div className="perm-header-row">
          <div className="settings-section-label">
            系统权限检测 {allPermsReady ? '· 已全部就绪' : '· 新设备请开启以下权限'}
          </div>
          <button
            type="button"
            className="perm-refresh-btn"
            onClick={() => void send({ kind: 'permissions-refresh', value: '' })}
          >
            重新检测
          </button>
        </div>

        <div className="perm-list">
          <div className={`perm-item ${state.pointerReady ? 'ok' : 'warn'}`}>
            <div className="perm-meta">
              <span className="perm-dot" />
              <div>
                <strong>辅助功能权限</strong>
                <span>触控板移动、键盘输入、快捷键与双屏切屏必选</span>
              </div>
            </div>
            {state.pointerReady ? (
              <span className="perm-tag ok">已开启</span>
            ) : (
              <button
                type="button"
                className="perm-action-btn"
                onClick={() => void send({ kind: 'pointer-settings', value: '' })}
              >
                去开启
              </button>
            )}
          </div>

          <div className={`perm-item ${state.screenRecordingReady ? 'ok' : 'warn'}`}>
            <div className="perm-meta">
              <span className="perm-dot" />
              <div>
                <strong>录屏与系统录音</strong>
                <span>2K60 低延迟投屏、手机听声与 Mac 互控画面必选</span>
              </div>
            </div>
            {state.screenRecordingReady ? (
              <span className="perm-tag ok">已开启</span>
            ) : (
              <button
                type="button"
                className="perm-action-btn"
                onClick={() => void send({ kind: 'screen-settings', value: '' })}
              >
                去开启
              </button>
            )}
          </div>

          <div className={`perm-item ${state.screenSharingReady ? 'ok' : 'warn'}`}>
            <div className="perm-meta">
              <span className="perm-dot" />
              <div>
                <strong>屏幕共享（端口 5900）</strong>
                <span>手机/另一台 Mac 远程输入密码解锁与合盖保活必选</span>
              </div>
            </div>
            {state.screenSharingReady ? (
              <span className="perm-tag ok">已开启</span>
            ) : (
              <button
                type="button"
                className="perm-action-btn"
                onClick={() => void send({ kind: 'sharing-settings', value: '' })}
              >
                打开共享设置
              </button>
            )}
          </div>
        </div>

        {(state.hostName || state.macUsername) && (
          <div className="perm-device-foot">
            本机名称：<strong>{state.hostName || 'Mac'}</strong>
            {state.macUsername && (
              <>
                {' · '}登录用户名：<strong>{state.macUsername}</strong>（远程解锁时自动填入）
              </>
            )}
          </div>
        )}

        <div className="settings-section-label">显示输出</div>
        <div className="display-list">
          <button
            className={`display-option ${state.displayId === 0 ? 'active' : ''}`}
            onClick={() => void send({ kind: 'display-select', value: '0' })}
          >
            <div>
              <strong>自动优先外接电视</strong>
              <span>检测到 HDMI / 外接屏时自动全屏投影到电视</span>
            </div>
            {state.displayId === 0 && <Icon name="check" size={18} />}
          </button>

          {state.displays.map((d) => (
            <button
              key={d.id}
              className={`display-option ${state.displayId === d.id ? 'active' : ''}`}
              onClick={() => void send({ kind: 'display-select', value: String(d.id) })}
            >
              <div>
                <strong>
                  {d.label} {d.internal ? '（内置）' : '（外接）'}
                </strong>
                <span>
                  {d.width} × {d.height}
                  {d.primary ? ' · 主显示器' : ''}
                </span>
              </div>
              {state.displayId === d.id && <Icon name="check" size={18} />}
            </button>
          ))}
        </div>

        <div className="settings-section-label">运行模式</div>

        <div className="toggle-row">
          <div>
            <strong>纯控屏模式（隐藏电视界面）</strong>
            <span>
              {state.headlessMode
                ? '已开启：启动时静默驻留顶部菜单栏，不弹出电视界面；关闭此窗口后即隐藏至菜单栏'
                : '适合仅用于远程控屏的 Mac：启动时不弹出电视主屏，也无需加载电视界面内存'}
            </span>
          </div>
          <button
            type="button"
            className={`pill-toggle ${state.headlessMode ? 'on' : ''}`}
            onClick={() =>
              void send({
                kind: 'headless-mode',
                value: state.headlessMode ? 'false' : 'true',
                target: 'keep-window',
              })
            }
            aria-pressed={state.headlessMode}
          >
            <span />
          </button>
        </div>

        <div className="toggle-row">
          <div>
            <strong>隐藏程序坞（Dock）图标</strong>
            <span>仅保留顶部菜单栏图标，不占用程序坞空间（进入全屏观影时将自动临时显示）</span>
          </div>
          <button
            type="button"
            className={`pill-toggle ${state.hideDockIcon ? 'on' : ''}`}
            onClick={() => void send({ kind: 'hide-dock', value: state.hideDockIcon ? 'false' : 'true' })}
            aria-pressed={state.hideDockIcon}
          >
            <span />
          </button>
        </div>

        <div className="toggle-row">
          <div>
            <strong>观影期间防止屏幕休眠</strong>
            <span>仅在 Lounge 前台显示时保持常亮，退到后台自动恢复休眠</span>
          </div>
          <button
            type="button"
            className={`pill-toggle ${state.keepAwake ? 'on' : ''}`}
            onClick={() => void send({ kind: 'keep-awake', value: state.keepAwake ? 'false' : 'true' })}
            aria-pressed={state.keepAwake}
          >
            <span />
          </button>
        </div>

        <div className="toggle-row">
          <div>
            <strong>全屏沉浸模式</strong>
            <span>按 Esc 也可随时切换全屏与窗口</span>
          </div>
          <button
            type="button"
            className={`pill-toggle ${state.fullScreen ? 'on' : ''}`}
            onClick={() => void send({ kind: 'fullscreen', value: '' })}
            aria-pressed={state.fullScreen}
          >
            <span />
          </button>
        </div>

        <div className="settings-quick-actions">
          <button
            type="button"
            className="ghost-btn"
            onClick={() => {
              onClose();
              onOpenSites();
            }}
          >
            <Icon name="grid" size={16} />
            <span>管理网站与排序</span>
          </button>

          <button
            type="button"
            className="ghost-btn"
            onClick={() => {
              onClose();
              void send({ kind: 'hide', value: '' });
            }}
          >
            <Icon name="hide" size={16} />
            <span>{state.headlessMode ? '隐藏到菜单栏' : '退到后台'}</span>
          </button>

          <button
            type="button"
            className="danger-btn"
            onClick={() => {
              onClose();
              onOpenQuit();
            }}
          >
            <Icon name="power" size={16} />
            <span>退出应用</span>
          </button>
        </div>
      </div>
    </ModalShell>
  );
}

type TVModal = 'pair' | 'wallpaper' | 'sites' | 'settings' | 'quit';

function parseModalParam(raw: string | null): TVModal | null {
  if (raw === 'pair' || raw === 'wallpaper' || raw === 'sites' || raw === 'settings' || raw === 'quit') {
    return raw;
  }
  return null;
}

export function TVHome({ state, send }: Props) {
  const [modal, setModal] = useState<TVModal | null>(() =>
    parseModalParam(new URLSearchParams(window.location.search).get('modal')),
  );
  const autoGuidedRef = useRef(false);
  const missingCorePerms = !state.pointerReady || !state.screenRecordingReady;
  const missingAnyPerm = missingCorePerms || !state.screenSharingReady;

  useEffect(() => {
    if (window.location.search.includes('modal=')) {
      window.history.replaceState(null, '', '/');
    }
    let active = true;
    let receivedEvent = false;
    const unsub = onDesktopOpenModal((raw) => {
      const next = parseModalParam(raw);
      if (next) {
        receivedEvent = true;
        autoGuidedRef.current = true;
        setModal(next);
      }
    });
    void consumePendingModal().then((raw) => {
      if (!active || receivedEvent) return;
      const next = parseModalParam(raw);
      if (next) {
        autoGuidedRef.current = true;
        setModal(next);
      }
    });
    return () => {
      active = false;
      unsub();
    };
  }, []);

  useEffect(() => {
    if (!autoGuidedRef.current && missingCorePerms && modal === null) {
      autoGuidedRef.current = true;
      setModal('settings');
    }
  }, [missingCorePerms, modal]);
  const [zone, setZone] = useState<'toolbar' | 'grid'>('grid');
  const [toolbarIndex, setToolbarIndex] = useState(0);
  const [highlightedIndex, setHighlightedIndex] = useState(() => Math.max(0, state.selected));
  const [dockCols, setDockCols] = useState(() => computeDockCols(window.innerWidth));
  const [previewDim, setPreviewDim] = useState<number | null>(null);

  const scrollRef = useRef<HTMLDivElement>(null);
  const tileRefs = useRef<(HTMLButtonElement | null)[]>([]);
  const toolbarRefs = useRef<(HTMLButtonElement | null)[]>([]);

  const sources = state.sources ?? [];
  const openTabs = state.openTabs ?? [];
  const wallpapers = state.wallpapers ?? [];

  const selectedIndex = Math.max(0, Math.min(state.selected, Math.max(0, sources.length - 1)));

  // Sync local highlight whenever keyboard or phone remote updates authoritative state.selected
  useEffect(() => {
    setHighlightedIndex(selectedIndex);
  }, [selectedIndex]);

  const activeIndex = Math.max(0, Math.min(highlightedIndex, Math.max(0, sources.length - 1)));
  const focusedSource = sources[activeIndex] || sources[0];
  const accent = focusedSource?.color || '#fb7299';

  const activeWallpaper: Wallpaper | undefined = useMemo(() => {
    return wallpapers.find((w) => w.id === state.wallpaperId) || wallpapers[0];
  }, [wallpapers, state.wallpaperId]);

  const isAmbientMode = !activeWallpaper || activeWallpaper.id === 'ambient' || !activeWallpaper.url;
  const currentWallpaperURL = useMemo(
    () => (isAmbientMode ? '' : resolveWallpaperURL(activeWallpaper.url)),
    [isAmbientMode, activeWallpaper],
  );

  // Smooth crossfade only when switching wallpapers
  const [shownBgURL, setShownBgURL] = useState(currentWallpaperURL);
  const [prevBgURL, setPrevBgURL] = useState('');
  useEffect(() => {
    if (currentWallpaperURL === shownBgURL) return;
    setPrevBgURL(shownBgURL);
    setShownBgURL(currentWallpaperURL);
    const timer = window.setTimeout(() => setPrevBgURL(''), 550);
    return () => window.clearTimeout(timer);
  }, [currentWallpaperURL, shownBgURL]);

  const dockCapacity = Math.min(dockCols, Math.max(1, sources.length));
  const dockSources = sources.slice(0, dockCapacity);
  const extraSources = sources.slice(dockCapacity);
  const hasExtraRows = extraSources.length > 0;
  const effectiveCols = sources.length < dockCols ? Math.max(4, sources.length) : dockCols;

  useEffect(() => {
    const onResize = () => setDockCols(computeDockCols(window.innerWidth));
    window.addEventListener('resize', onResize);
    return () => window.removeEventListener('resize', onResize);
  }, []);

  // Prevent macOS WKWebView trackpad overscroll / horizontal rubber-band black bars
  useEffect(() => {
    const el = scrollRef.current;
    if (!el || modal) return;

    const onWheel = (event: WheelEvent) => {
      if (!hasExtraRows) {
        event.preventDefault();
        return;
      }
      // Block horizontal two-finger swipes so the home canvas never jitters left/right
      if (Math.abs(event.deltaX) > Math.abs(event.deltaY) && Math.abs(event.deltaX) > 0) {
        event.preventDefault();
        return;
      }
      const maxScroll = el.scrollHeight - el.clientHeight;
      if (maxScroll <= 1) {
        event.preventDefault();
        return;
      }
      if ((el.scrollTop <= 0 && event.deltaY < 0) || (el.scrollTop >= maxScroll - 1 && event.deltaY > 0)) {
        event.preventDefault();
      }
    };

    el.addEventListener('wheel', onWheel, { passive: false });
    return () => el.removeEventListener('wheel', onWheel);
  }, [hasExtraRows, modal]);

  // Keep DOM focus aligned with active keyboard zone
  useEffect(() => {
    if (modal) return;
    if (zone === 'grid') {
      const target = tileRefs.current[selectedIndex];
      target?.focus({ preventScroll: true });
      if (selectedIndex < dockCapacity) {
        scrollRef.current?.scrollTo({ top: 0, behavior: 'smooth' });
      } else {
        target?.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
      }
    } else if (zone === 'toolbar') {
      toolbarRefs.current[toolbarIndex]?.focus({ preventScroll: true });
    }
  }, [zone, selectedIndex, toolbarIndex, modal, sources.length, dockCapacity]);

  // 10-foot 2D keyboard navigation across Topbar <-> 6-Column Dock <-> Overflow Rows
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (modal) return;
      if ((event.target as HTMLElement)?.matches('input,textarea,select')) return;
      if (event.metaKey || event.ctrlKey || event.altKey) return;

      if (event.key === 'Escape') {
        event.preventDefault();
        if (state.fullScreen) {
          void send({ kind: 'exit-fullscreen', value: '' });
        }
        return;
      }

      const toolbarCount = toolbarRefs.current.filter(Boolean).length;

      if (zone === 'toolbar') {
        if (event.key === 'ArrowLeft') {
          event.preventDefault();
          setToolbarIndex((i) => (i + toolbarCount - 1) % toolbarCount);
        } else if (event.key === 'ArrowRight') {
          event.preventDefault();
          setToolbarIndex((i) => (i + 1) % toolbarCount);
        } else if (event.key === 'ArrowDown') {
          event.preventDefault();
          setZone('grid');
        }
        return;
      }

      if (sources.length === 0) return;

      const curr = selectedIndex;
      const cols = dockCapacity;

      if (event.key === 'ArrowRight') {
        event.preventDefault();
        const next = (curr + 1) % sources.length;
        void send({ kind: 'focus', value: sources[next]!.id });
      } else if (event.key === 'ArrowLeft') {
        event.preventDefault();
        const next = (curr + sources.length - 1) % sources.length;
        void send({ kind: 'focus', value: sources[next]!.id });
      } else if (event.key === 'ArrowDown') {
        event.preventDefault();
        const currentRow = Math.floor(curr / cols);
        const lastRow = Math.floor((sources.length - 1) / cols);
        if (currentRow < lastRow) {
          const next = Math.min(curr + cols, sources.length - 1);
          void send({ kind: 'focus', value: sources[next]!.id });
        }
      } else if (event.key === 'ArrowUp') {
        event.preventDefault();
        if (curr - cols >= 0) {
          const next = curr - cols;
          void send({ kind: 'focus', value: sources[next]!.id });
        } else {
          setZone('toolbar');
        }
      }
    };

    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [modal, zone, sources, selectedIndex, dockCapacity, state.fullScreen, send]);

  const toolbarItems = [
    {
      id: 'pair',
      label: state.remoteClients > 0 ? `手机已连 · ${state.remoteClients}` : '手机遥控',
      icon: 'phone',
      online: state.remoteClients > 0,
      onClick: () => setModal('pair'),
    },
    {
      id: 'sites',
      label: '网站管理',
      icon: 'grid',
      online: false,
      onClick: () => setModal('sites'),
    },
    {
      id: 'wallpaper',
      label: '壁纸',
      icon: 'wallpaper',
      online: false,
      onClick: () => setModal('wallpaper'),
    },
    {
      id: 'settings',
      label: missingAnyPerm ? '需开权限' : '设置',
      icon: 'settings',
      online: false,
      warn: missingAnyPerm,
      onClick: () => setModal('settings'),
    },
  ];

  const effectiveDim = (previewDim ?? state.wallpaperDim ?? 22) / 100;

  const renderTile = (source: (typeof sources)[number], index: number) => {
    const isFocused = zone === 'grid' && activeIndex === index;
    const isRunning = openTabs.some((t) => t.sourceId === source.id);
    const brandTheme = resolveBrandTheme(source);

    return (
      <button
        key={source.id}
        ref={(el) => {
          tileRefs.current[index] = el;
        }}
        className={`tv-tile tile-brand-${brandTheme} ${isFocused ? 'selected' : ''}`}
        style={{ '--tile-accent': source.color } as CSSProperties}
        onMouseEnter={() => {
          if (zone !== 'grid') setZone('grid');
          if (highlightedIndex !== index) setHighlightedIndex(index);
        }}
        onFocus={() => {
          setZone('grid');
          setHighlightedIndex(index);
          if (state.selected !== index) {
            void send({ kind: 'focus', value: source.id });
          }
        }}
        onClick={() => void send({ kind: 'open', value: source.id })}
      >
        <div className="tv-tile-surface" aria-hidden="true" />
        {isRunning && <span className="tile-live-dot" title="后台保活中" />}
        <SiteMark source={source} poster />
      </button>
    );
  };

  return (
    <main
      className={`tv-screen ${isAmbientMode ? 'ambient-mode' : 'wallpaper-mode'}`}
      style={
        {
          '--accent': accent,
          '--wp-dim': effectiveDim,
          '--dock-cols': effectiveCols,
        } as CSSProperties
      }
      onContextMenu={(e) => e.preventDefault()}
    >
      {/* Full-Bleed 4K Wallpaper & Cinema Ambient Backdrop (Zero per-frame GPU blur!) */}
      <div className="tv-backdrop" aria-hidden="true">
        {prevBgURL && (
          <img
            key={`prev-${prevBgURL}`}
            src={prevBgURL}
            alt=""
            className="tv-wallpaper-img fading-out"
            draggable={false}
          />
        )}
        {shownBgURL && (
          <img
            key={`curr-${shownBgURL}`}
            src={shownBgURL}
            alt=""
            className="tv-wallpaper-img active"
            draggable={false}
          />
        )}
        {isAmbientMode && (
          <div className="tv-ambient-stage">
            <div className="ambient-spot primary" />
            <div className="ambient-spot secondary" />
          </div>
        )}
        <div className="tv-backdrop-dim" />
        <div className="tv-backdrop-scrim" />
      </div>

      {/* Smooth Apple TV Scroll Canvas (Zero rubber-band bounce) */}
      <div ref={scrollRef} className={`tv-scroll ${hasExtraRows ? 'has-more' : 'no-scroll'}`}>
        <div className={`tv-first-fold ${hasExtraRows ? 'has-more' : 'single-fold'}`}>
          <header className="tv-topbar">
            <TVClock />

            <nav className="tv-toolbar" aria-label="系统操作">
              {toolbarItems.map((item, idx) => (
                <button
                  key={item.id}
                  ref={(el) => {
                    toolbarRefs.current[idx] = el;
                  }}
                  className={`tv-pill-btn ${item.online ? 'online' : ''} ${'warn' in item && item.warn ? 'warn' : ''}`}
                  onFocus={() => {
                    setZone('toolbar');
                    setToolbarIndex(idx);
                  }}
                  onClick={item.onClick}
                >
                  {item.online && <span className="live-dot" />}
                  <Icon name={item.icon} size={17} />
                  <span>{item.label}</span>
                </button>
              ))}
            </nav>
          </header>

          {/* Generous Open Cinema Sky Stage showcasing the 4K Wallpaper */}
          <div className="tv-sky-spacer" />

          {/* Shelf Title & Background Resume Tray */}
          <div className="tv-shelf-header">
            <div className="tv-hero-text">
              <div className="tv-hero-title-row">
                <h1>{focusedSource?.name || 'Lounge'}</h1>
                {focusedSource?.openInChrome && <span className="hero-chrome-tag">Chrome</span>}
              </div>
              <p>{focusedSource?.description || '自由添加你喜欢的影音网站'}</p>
            </div>

            {openTabs.length > 0 && (
              <div className="resume-tray" aria-label="后台保活页面">
                <span className="resume-label">继续观看</span>
                <div className="resume-pills">
                  {openTabs.map((tab) => (
                    <div
                      key={tab.sourceId}
                      className="resume-pill"
                      style={{ '--card-accent': tab.color } as CSSProperties}
                    >
                      <button
                        className="resume-pill-open"
                        onClick={() => void send({ kind: 'open', value: tab.sourceId })}
                      >
                        <span className="resume-dot" />
                        <strong>{tab.name}</strong>
                        <span className="resume-title">{tab.title}</span>
                      </button>
                      <button
                        className="resume-pill-close"
                        aria-label={`关闭 ${tab.name}`}
                        onClick={() => void send({ kind: 'close-tab', value: tab.sourceId })}
                      >
                        <Icon name="close" size={14} />
                      </button>
                    </div>
                  ))}
                </div>
              </div>
            )}
          </div>

          {/* tvOS Concentric 6-Column Floating Dock */}
          <div className="tv-dock">
            <div className="tv-row-grid">
              {dockSources.map((source, index) => renderTile(source, index))}
            </div>
          </div>
        </div>

        {/* Below-the-Fold Overflow Rows: top edge peeks cleanly at bottom of screen */}
        {hasExtraRows && (
          <section className="tv-extra-section" aria-label="更多网站">
            <div className="tv-extra-grid">
              <div className="tv-row-grid">
                {extraSources.map((source, offset) => renderTile(source, dockCapacity + offset))}
              </div>
            </div>
          </section>
        )}
      </div>

      {modal === 'pair' && (
        <PairModal
          remoteClients={state.remoteClients}
          send={send}
          onClose={() => setModal(null)}
        />
      )}

      {modal === 'wallpaper' && (
        <WallpaperModal
          state={state}
          accent={accent}
          previewDim={previewDim}
          onPreviewDim={setPreviewDim}
          send={send}
          onClose={() => setModal(null)}
        />
      )}

      {modal === 'sites' && (
        <ModalShell wide onClose={() => setModal(null)}>
          <SiteManager
            sources={state.sources}
            presets={state.presets}
            send={send}
            close={() => setModal(null)}
            variant="modal"
          />
        </ModalShell>
      )}

      {modal === 'settings' && (
        <SettingsModal
          state={state}
          send={send}
          onOpenSites={() => setModal('sites')}
          onOpenQuit={() => setModal('quit')}
          onClose={() => setModal(null)}
        />
      )}

      {modal === 'quit' && (
        <ModalShell onClose={() => setModal(null)}>
          <div className="quit-dialog">
            <h2>要退到后台，还是彻底退出？</h2>
            <p className="modal-lead">
              选择「退到后台」会暂停视频并隐藏到顶部菜单栏，随时可点图标或用手机一键唤起；选择「彻底退出」会关闭应用和遥控服务。
            </p>
            <div className="quit-actions">
              <button className="ghost-btn" onClick={() => setModal(null)}>
                取消
              </button>
              <button
                className="secondary-btn"
                onClick={() => {
                  setModal(null);
                  void send({ kind: 'hide', value: '' });
                }}
              >
                退到后台（推荐）
              </button>
              <button
                className="danger-btn"
                onClick={() => void send({ kind: 'quit', value: '' })}
              >
                彻底退出应用
              </button>
            </div>
          </div>
        </ModalShell>
      )}
    </main>
  );
}
