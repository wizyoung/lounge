import {
  useEffect,
  useRef,
  useState,
  type CSSProperties,
} from 'react';
import type { Command, Interaction, State, TextTarget } from '../mygo';
import { Icon, SiteMark } from '../shared/icons';
import { sendFastCommand } from '../shared/api';
import { SiteManager } from '../shared/SiteManager';

type Props = {
  state: State;
  interaction: Interaction;
  connected: boolean;
  authError: string;
  send: (cmd: Command) => Promise<boolean>;
};

type SheetKind = 'sites' | 'manage' | 'search' | 'more' | null;

function haptic(ms = 10) {
  try {
    if (typeof navigator.vibrate === 'function') {
      navigator.vibrate(ms);
    }
  } catch {
    // Ignore unsupported platforms
  }
  // iOS 17.4+ Safari native Taptic Engine trigger via hidden switch input
  try {
    const label = document.getElementById('lr-haptic-label');
    if (label) label.click();
  } catch {
    // Ignore
  }
}

function TextInputSheet({
  target,
  current,
  send,
  onClose,
}: {
  target: TextTarget;
  current: TextTarget | null;
  send: (cmd: Command) => Promise<boolean>;
  onClose: () => void;
}) {
  const [text, setText] = useState(target.value);
  const [sending, setSending] = useState(false);
  const stale = current !== null && current.id !== target.id;

  const submit = async (andSubmit: boolean) => {
    if (stale || sending) return;
    setSending(true);
    const ok = await send({
      kind: 'text-send',
      value: text,
      target: target.id,
      submit: andSubmit,
    });
    setSending(false);
    if (ok) onClose();
  };

  return (
    <div className="sheet-backdrop" onClick={onClose}>
      <div className="remote-sheet" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-handle" />
        <div className="sm-header">
          <div>
            <span className="eyebrow">TV KEYBOARD</span>
            <h2>{target.label || '电视输入框'}</h2>
          </div>
          <button className="circle-close" onClick={onClose} aria-label="关闭">
            <Icon name="close" size={18} />
          </button>
        </div>

        <p className="sheet-desc">
          {stale
            ? '电视上的焦点输入框已切换，请关闭后重新点选。'
            : '使用手机输入法编辑，可直接填入或一键发送并回车搜索。'}
        </p>

        {target.multiline ? (
          <textarea
            autoFocus
            rows={4}
            maxLength={4000}
            value={text}
            onChange={(e) => setText(e.target.value)}
            placeholder="输入文字…"
          />
        ) : (
          <input
            autoFocus
            type={target.password ? 'password' : 'text'}
            autoComplete="off"
            maxLength={4000}
            value={text}
            onChange={(e) => setText(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter') {
                e.preventDefault();
                void submit(true);
              }
            }}
            placeholder={target.password ? '输入密码（不会读取电视已有密码）' : '输入文字…'}
          />
        )}

        <div className="text-sheet-actions">
          <button
            type="button"
            className="ghost-btn"
            disabled={stale || sending}
            onClick={() => void submit(false)}
          >
            {text ? '仅填入' : '清空'}
          </button>
          <button
            type="button"
            className="primary-btn"
            disabled={stale || sending}
            onClick={() => void submit(true)}
          >
            {sending ? '发送中…' : '填入并回车'}
          </button>
        </div>
      </div>
    </div>
  );
}

function TrackpadSurface({
  ready,
  needPermission,
  send,
  onOpenKeyboard,
  hasInput,
}: {
  ready: boolean;
  needPermission: boolean;
  send: (cmd: Command) => Promise<boolean>;
  onOpenKeyboard: () => void;
  hasInput: boolean;
}) {
  const padRef = useRef<HTMLDivElement>(null);
  const rippleRef = useRef<HTMLDivElement>(null);
  const readyRef = useRef(ready);
  const sendRef = useRef(send);
  readyRef.current = ready;
  sendRef.current = send;

  const gesture = useRef({
    active: false,
    x: 0,
    y: 0,
    distance: 0,
    maxFingers: 0,
    started: 0,
    lastTs: 0,
    smoothSpeed: 0,
    rectLeft: 0,
    rectTop: 0,
  });

  useEffect(() => {
    const el = padRef.current;
    if (!el) return;

    // Direct zero-allocation fast send over WebSocket (no React state/Promise per frame)
    const emitFast = (cmd: Command) => {
      if (!sendFastCommand(cmd)) {
        void sendRef.current(cmd);
      }
    };

    // Send directly on touchmove (zero setTimeout aliasing — Safari already paces touchmove at 60Hz!)
    const sendMoveNow = (dx: number, dy: number) => {
      if (Math.abs(dx) > 0.05 || Math.abs(dy) > 0.05) {
        emitFast({ kind: 'pointer-move', value: '', dx, dy });
      }
    };
    const sendScrollNow = (dx: number, dy: number) => {
      if (Math.abs(dx) > 0.05 || Math.abs(dy) > 0.05) {
        emitFast({ kind: 'pointer-scroll', value: '', dx, dy });
      }
    };

    // Pure GPU transform update directly on DOM ref — ZERO React re-renders, ZERO layout reflow!
    const setTouchVisual = (clientX: number, clientY: number, active: boolean) => {
      const node = rippleRef.current;
      if (!node) return;
      if (active) {
        const x = clientX - gesture.current.rectLeft;
        const y = clientY - gesture.current.rectTop;
        node.style.transform = `translate3d(${x}px, ${y}px, 0) translate(-50%, -50%)`;
        node.style.opacity = '1';
      } else {
        node.style.opacity = '0';
      }
    };

    const touchCenter = (touches: TouchList) => {
      let sx = 0;
      let sy = 0;
      for (let i = 0; i < touches.length; i++) {
        sx += touches[i]!.clientX;
        sy += touches[i]!.clientY;
      }
      const n = Math.max(1, touches.length);
      return { x: sx / n, y: sy / n };
    };

    const onTouchStart = (e: TouchEvent) => {
      if (!readyRef.current) return;
      e.preventDefault();
      const c = touchCenter(e.touches);
      const now = performance.now();
      if (!gesture.current.active) {
        const rect = el.getBoundingClientRect();
        gesture.current = {
          active: true,
          x: c.x,
          y: c.y,
          distance: 0,
          maxFingers: e.touches.length,
          started: now,
          lastTs: now,
          smoothSpeed: 0,
          rectLeft: rect.left,
          rectTop: rect.top,
        };
        el.classList.add('touching');
      } else {
        gesture.current.x = c.x;
        gesture.current.y = c.y;
        gesture.current.maxFingers = Math.max(gesture.current.maxFingers, e.touches.length);
      }
      setTouchVisual(c.x, c.y, true);
    };

    const onTouchMove = (e: TouchEvent) => {
      if (!gesture.current.active || !readyRef.current || e.touches.length === 0) return;
      e.preventDefault();
      const c = touchCenter(e.touches);
      const rawDx = c.x - gesture.current.x;
      const rawDy = c.y - gesture.current.y;
      const now = performance.now();
      const dt = Math.max(4, now - gesture.current.lastTs);
      const dist = Math.hypot(rawDx, rawDy);
      gesture.current.distance += dist;
      gesture.current.x = c.x;
      gesture.current.y = c.y;
      gesture.current.lastTs = now;
      gesture.current.maxFingers = Math.max(gesture.current.maxFingers, e.touches.length);
      setTouchVisual(c.x, c.y, true);

      if (e.touches.length >= 2) {
        sendScrollNow(rawDx * 2.8, rawDy * 2.8);
      } else if (gesture.current.maxFingers === 1) {
        // Smoothed EMA speed curve so gain transitions feel like a native Magic Trackpad
        const instSpeed = Math.min(4.0, dist / dt);
        gesture.current.smoothSpeed = gesture.current.smoothSpeed * 0.65 + instSpeed * 0.35;
        const gain = Math.min(4.8, 1.85 + Math.pow(gesture.current.smoothSpeed, 1.15) * 2.1);
        sendMoveNow(rawDx * gain, rawDy * gain);
      }
    };

    const onTouchEnd = (e: TouchEvent) => {
      if (!gesture.current.active) return;
      e.preventDefault();
      if (e.touches.length > 0) {
        const c = touchCenter(e.touches);
        gesture.current.x = c.x;
        gesture.current.y = c.y;
        return;
      }
      gesture.current.active = false;
      el.classList.remove('touching');
      setTouchVisual(0, 0, false);

      const elapsed = performance.now() - gesture.current.started;
      if (e.type !== 'touchcancel' && gesture.current.distance < 11 && elapsed < 320) {
        if (gesture.current.maxFingers === 1) {
          haptic(8);
          emitFast({ kind: 'pointer-click', value: 'left' });
        } else if (gesture.current.maxFingers === 2 && elapsed < 260) {
          haptic(10);
          emitFast({ kind: 'pointer-click', value: 'right' });
        }
      }
    };

    // Desktop Mouse fallback (when testing remote in a Mac browser)
    let mouseDown = false;
    const onMouseDown = (e: MouseEvent) => {
      if (!readyRef.current || e.button !== 0) return;
      e.preventDefault();
      mouseDown = true;
      const rect = el.getBoundingClientRect();
      const now = performance.now();
      gesture.current = {
        active: true,
        x: e.clientX,
        y: e.clientY,
        distance: 0,
        maxFingers: 1,
        started: now,
        lastTs: now,
        smoothSpeed: 0,
        rectLeft: rect.left,
        rectTop: rect.top,
      };
      el.classList.add('touching');
      setTouchVisual(e.clientX, e.clientY, true);
    };

    const onMouseMove = (e: MouseEvent) => {
      if (!mouseDown || !readyRef.current) return;
      const rawDx = e.clientX - gesture.current.x;
      const rawDy = e.clientY - gesture.current.y;
      const now = performance.now();
      const dt = Math.max(4, now - gesture.current.lastTs);
      const dist = Math.hypot(rawDx, rawDy);
      gesture.current.distance += dist;
      gesture.current.x = e.clientX;
      gesture.current.y = e.clientY;
      gesture.current.lastTs = now;
      setTouchVisual(e.clientX, e.clientY, true);

      const speed = dist / dt;
      const gain = Math.min(5.0, 2.35 + speed * 1.8);
      sendMoveNow(rawDx * gain, rawDy * gain);
    };

    const onMouseUp = () => {
      if (!mouseDown) return;
      mouseDown = false;
      gesture.current.active = false;
      el.classList.remove('touching');
      setTouchVisual(0, 0, false);

      const elapsed = performance.now() - gesture.current.started;
      if (gesture.current.distance < 10 && elapsed < 360) {
        emitFast({ kind: 'pointer-click', value: 'left' });
      }
    };

    el.addEventListener('touchstart', onTouchStart, { passive: false });
    el.addEventListener('touchmove', onTouchMove, { passive: false });
    el.addEventListener('touchend', onTouchEnd, { passive: false });
    el.addEventListener('touchcancel', onTouchEnd, { passive: false });
    el.addEventListener('mousedown', onMouseDown);
    window.addEventListener('mousemove', onMouseMove);
    window.addEventListener('mouseup', onMouseUp);

    return () => {
      el.removeEventListener('touchstart', onTouchStart);
      el.removeEventListener('touchmove', onTouchMove);
      el.removeEventListener('touchend', onTouchEnd);
      el.removeEventListener('touchcancel', onTouchEnd);
      el.removeEventListener('mousedown', onMouseDown);
      window.removeEventListener('mousemove', onMouseMove);
      window.removeEventListener('mouseup', onMouseUp);
    };
  }, []);

  return (
    <div className="trackpad-shell">
      {needPermission && (
        <div className="perm-banner">
          <div>
            <strong>开启 Mac 辅助功能以启用触控板</strong>
            <span>系统设置 → 隐私与安全性 → 辅助功能 → 允许 Living Room</span>
          </div>
          <button onClick={() => void send({ kind: 'pointer-settings', value: '' })}>
            打开设置
          </button>
        </div>
      )}

      <div
        ref={padRef}
        className={`glass-trackpad ${!ready ? 'locked' : ''}`}
        role="application"
        aria-label="电视触控板"
        onContextMenu={(e) => e.preventDefault()}
      >
        <div ref={rippleRef} className="trackpad-ripple" />
        <div className="trackpad-hint">
          <span className="pad-subtitle">单指移动 · 轻点左键 · 双击视频全屏</span>
          <span className="pad-subtitle">双指滑动滚动 · 双指轻点右键</span>
        </div>
      </div>

      <div className="pad-micro-bar">
        <button
          type="button"
          disabled={!ready}
          onClick={() => {
            haptic(6);
            void send({ kind: 'pointer-start', value: '' });
          }}
        >
          居中光标
        </button>
        <button
          type="button"
          disabled={!ready}
          onClick={() => {
            haptic(8);
            void send({ kind: 'pointer-click', value: 'left' });
          }}
        >
          左键
        </button>
        <button
          type="button"
          disabled={!ready}
          onClick={() => {
            haptic(10);
            void send({ kind: 'pointer-click', value: 'double' });
          }}
        >
          双击
        </button>
        <button
          type="button"
          disabled={!ready}
          onClick={() => {
            haptic(8);
            void send({ kind: 'pointer-click', value: 'right' });
          }}
        >
          右键
        </button>
        <button
          type="button"
          className={hasInput ? 'input-ready' : ''}
          onClick={() => {
            haptic(8);
            onOpenKeyboard();
          }}
        >
          <Icon name="keyboard" size={15} />
          输入
        </button>
      </div>
    </div>
  );
}

export function RemoteApp({ state, interaction, connected, authError, send }: Props) {
  const [sheet, setSheet] = useState<SheetKind>(null);
  const [query, setQuery] = useState('');
  const [editingInput, setEditingInput] = useState<TextTarget | null>(null);
  const [volToast, setVolToast] = useState(false);
  const volTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const dismissedInputId = useRef('');

  // Completely prevent iOS Safari pull-to-refresh and page bounce outside scrollable sheets.
  useEffect(() => {
    document.documentElement.classList.add('remote-locked');
    document.body.classList.add('remote-locked');

    const blockPullRefresh = (e: TouchEvent) => {
      const target = e.target as HTMLElement | null;
      if (target && target.closest('.remote-sheet, .sm-body, textarea, input')) {
        return;
      }
      e.preventDefault();
    };
    document.addEventListener('touchmove', blockPullRefresh, { passive: false });
    return () => {
      document.documentElement.classList.remove('remote-locked');
      document.body.classList.remove('remote-locked');
      document.removeEventListener('touchmove', blockPullRefresh);
    };
  }, []);

  const sources = state.sources ?? [];
  const presets = state.presets ?? [];
  const openTabs = state.openTabs ?? [];
  const displays = state.displays ?? [];

  const selected =
    sources.find((s) => s.id === state.activeSourceId) ||
    sources[state.selected] ||
    sources[0];
  const accent = selected?.color || '#fb7299';
  const liveInput = interaction.input;

  useEffect(() => {
    if (liveInput && liveInput.id !== dismissedInputId.current && !editingInput) {
      setEditingInput(liveInput);
    }
  }, [liveInput?.id, editingInput]);

  const openKeyboard = () => {
    if (liveInput) {
      setEditingInput(liveInput);
    } else {
      setSheet('search');
    }
  };

  const closeKeyboard = () => {
    dismissedInputId.current = liveInput?.id || '';
    setEditingInput(null);
  };

  const runAction = (cmd: Command) => {
    haptic(8);
    if (cmd.kind.startsWith('volume-')) {
      setVolToast(true);
      clearTimeout(volTimer.current);
      volTimer.current = setTimeout(() => setVolToast(false), 1600);
    }
    void send(cmd);
  };

  useEffect(() => () => clearTimeout(volTimer.current), []);

  return (
    <main className="remote-app" style={{ '--accent': accent } as CSSProperties}>
      <div className="remote-glow" aria-hidden="true" />
      <div className="haptic-trap" aria-hidden="true">
        <input id="lr-haptic-switch" type="checkbox" {...({ switch: '' } as Record<string, string>)} />
        <label id="lr-haptic-label" htmlFor="lr-haptic-switch" />
      </div>

      <header className="remote-topbar">
        <button
          className="site-switcher-pill"
          onClick={() => {
            haptic(8);
            setSheet('sites');
          }}
        >
          <span className="switcher-dot" style={{ background: accent }} />
          <span className="switcher-text">
            <strong>
              {state.screen === 'home'
                ? '电视首页'
                : state.screen === 'external'
                  ? `Chrome · ${selected?.name || '外部页面'}`
                  : selected?.name || 'Living Room'}
            </strong>
            {state.screen === 'site' && state.currentTitle && (
              <small>{state.currentTitle}</small>
            )}
            {state.screen === 'external' && (
              <small>手机触控板与媒体键已接管控制</small>
            )}
          </span>
          <Icon name="chevronDown" size={16} />
        </button>

        <div className="remote-top-actions">
          {state.screen === 'external' ? (
            <button
              className="add-site-chip compact danger-chip"
              onClick={() => runAction({ kind: 'close-tab', value: state.activeSourceId })}
              aria-label="关闭 Chrome 窗口并返回首页"
            >
              <Icon name="close" size={14} />
              关闭页
            </button>
          ) : (
            <button
              className="add-site-chip compact"
              onClick={() => {
                haptic(8);
                setSheet('manage');
              }}
              aria-label="管理网站"
            >
              <Icon name="plus" size={15} />
              网站
            </button>
          )}
          <span className={`conn-badge ${connected ? 'online' : ''}`}>
            <i />
            {connected ? '已连' : '重连'}
          </span>
          <button
            className="circle-icon-btn"
            onClick={() => {
              haptic(8);
              setSheet('more');
            }}
            aria-label="更多操作"
          >
            <Icon name="more" size={19} />
          </button>
        </div>
      </header>

      {authError && (
        <div className="remote-banner error">
          <span>{authError}</span>
        </div>
      )}

      {volToast && (
        <div className="remote-vol-hud" role="status">
          <Icon name={state.muted ? 'mute' : 'volUp'} size={16} />
          <div className="remote-vol-track">
            <div
              className="remote-vol-fill"
              style={{ width: `${state.muted ? 0 : state.volume}%` }}
            />
          </div>
          <span>{state.muted ? '已静音' : `${state.volume}%`}</span>
        </div>
      )}

      {state.hidden && connected && (
        <button
          className="wake-tv-banner"
          onClick={() => runAction({ kind: 'wake', value: '' })}
        >
          <div>
            <strong>电视已退到后台</strong>
            <span>点此一键唤起全屏电视界面</span>
          </div>
          <span className="wake-cta">唤起 ↗</span>
        </button>
      )}

      <section className={`control-hero ${!connected || state.hidden ? 'dimmed' : ''}`}>
        <TrackpadSurface
          ready={connected && interaction.pointerReady && !state.hidden}
          needPermission={connected && !interaction.pointerReady}
          send={send}
          onOpenKeyboard={openKeyboard}
          hasInput={Boolean(liveInput)}
        />
      </section>

      <section className="remote-deck">
        <div className="media-row">
          <button
            disabled={!connected}
            onClick={() => runAction({ kind: 'seek', value: '-10' })}
            aria-label="快退 10 秒"
          >
            <Icon name="rewind" size={18} />
            <span>-10s</span>
          </button>
          <button
            className="primary-media"
            disabled={!connected}
            onClick={() => runAction({ kind: 'play', value: '' })}
            aria-label="播放或暂停"
          >
            <Icon name="playPause" size={20} />
            <span>播放 / 暂停</span>
          </button>
          <button
            disabled={!connected}
            onClick={() => runAction({ kind: 'seek', value: '10' })}
            aria-label="快进 10 秒"
          >
            <Icon name="forward" size={18} />
            <span>+10s</span>
          </button>
          <button
            className={state.inVideoFullscreen ? 'active-pill' : ''}
            disabled={!connected}
            onClick={() => runAction({ kind: 'video-fullscreen', value: '' })}
            aria-label="视频全屏"
          >
            <Icon name={state.inVideoFullscreen ? 'compress' : 'expand'} size={18} />
            <span>视频全屏</span>
          </button>
        </div>

        <div className="nav-vol-row">
          <button
            disabled={!connected}
            onClick={() => runAction({ kind: 'back', value: '' })}
            aria-label="返回"
          >
            <Icon name="back" size={20} />
            <span>返回</span>
          </button>
          <button
            className={state.screen === 'home' ? 'active-pill' : ''}
            disabled={!connected}
            onClick={() => runAction({ kind: 'home', value: '' })}
            aria-label="电视首页"
          >
            <Icon name="home" size={20} />
            <span>首页</span>
          </button>
          <button
            disabled={!connected}
            onClick={() => runAction({ kind: 'volume-down', value: '' })}
            aria-label="降低音量"
          >
            <Icon name="volDown" size={19} />
            <span>音量 -</span>
          </button>
          <button
            className={state.muted ? 'active-pill' : ''}
            disabled={!connected}
            onClick={() => runAction({ kind: 'volume-mute', value: '' })}
            aria-label="静音"
          >
            <Icon name="mute" size={19} />
            <span>{state.muted ? '已静音' : `${state.volume}%`}</span>
          </button>
          <button
            disabled={!connected}
            onClick={() => runAction({ kind: 'volume-up', value: '' })}
            aria-label="提高音量"
          >
            <Icon name="volUp" size={19} />
            <span>音量 +</span>
          </button>
        </div>

        <div className="utility-strip">
          <button
            disabled={!connected}
            onClick={() => {
              haptic(8);
              setSheet('search');
            }}
          >
            <Icon name="search" size={15} />
            搜索
          </button>
          <button
            disabled={!connected}
            onClick={() => runAction({ kind: 'key', value: 'escape' })}
          >
            Esc 退出全屏
          </button>
          <button
            disabled={!connected}
            onClick={() => runAction({ kind: 'reload', value: '' })}
          >
            <Icon name="reload" size={15} />
            刷新
          </button>
          <button
            disabled={!connected}
            onClick={() =>
              runAction({ kind: state.hidden ? 'wake' : 'hide', value: '' })
            }
          >
            <Icon name="hide" size={15} />
            {state.hidden ? '唤起电视' : '退到后台'}
          </button>
        </div>
      </section>

      {sheet === 'sites' && (
        <div className="sheet-backdrop" onClick={() => setSheet(null)}>
          <div className="remote-sheet" onClick={(e) => e.stopPropagation()}>
            <div className="sheet-handle" />
            <div className="sm-header">
              <div>
                <span className="eyebrow">CHANNELS</span>
                <h2>切换视频网站</h2>
              </div>
              <button className="circle-close" onClick={() => setSheet(null)} aria-label="关闭">
                <Icon name="close" size={18} />
              </button>
            </div>

            {openTabs.length > 0 && (
              <div className="sheet-section">
                <span className="sheet-label">正在运行（保留播放进度）</span>
                <div className="sheet-tab-list">
                  {openTabs.map((tab) => (
                    <div key={tab.sourceId} className="sheet-tab-row">
                      <button
                        className="sheet-tab-open"
                        onClick={() => {
                          runAction({ kind: 'open', value: tab.sourceId });
                          setSheet(null);
                        }}
                      >
                        <span className="switcher-dot" style={{ background: tab.color }} />
                        <div>
                          <strong>{tab.name}</strong>
                          <small>{tab.title}</small>
                        </div>
                      </button>
                      <button
                        className="sheet-tab-close-btn"
                        aria-label={`关闭 ${tab.name}`}
                        onClick={() => {
                          runAction({ kind: 'close-tab', value: tab.sourceId });
                          setSheet(null);
                        }}
                      >
                        <Icon name="close" size={16} />
                        <span>关闭</span>
                      </button>
                    </div>
                  ))}
                </div>
              </div>
            )}

            <div className="sheet-section">
              <span className="sheet-label">全部网站</span>
              <div className="remote-site-grid">
                {sources.map((src) => (
                  <button
                    key={src.id}
                    className={`remote-site-card ${src.id === state.activeSourceId && state.screen === 'site' ? 'active' : ''}`}
                    style={{ '--card-accent': src.color } as CSSProperties}
                    onClick={() => {
                      runAction({ kind: 'open', value: src.id });
                      setSheet(null);
                    }}
                  >
                    <SiteMark source={src} compact />
                    <span>{src.name}</span>
                  </button>
                ))}
                <button
                  className="remote-site-card add-card"
                  onClick={() => setSheet('manage')}
                >
                  <Icon name="plus" size={20} />
                  <span>添加 / 管理</span>
                </button>
              </div>
            </div>
          </div>
        </div>
      )}

      {sheet === 'manage' && (
        <div className="sheet-backdrop" onClick={() => setSheet(null)}>
          <div className="remote-sheet tall" onClick={(e) => e.stopPropagation()}>
            <div className="sheet-handle" />
            <SiteManager
              sources={sources}
              presets={presets}
              send={send}
              close={() => setSheet(null)}
              variant="sheet"
            />
          </div>
        </div>
      )}

      {sheet === 'search' && (
        <div className="sheet-backdrop" onClick={() => setSheet(null)}>
          <div className="remote-sheet" onClick={(e) => e.stopPropagation()}>
            <div className="sheet-handle" />
            <div className="sm-header">
              <div>
                <span className="eyebrow">SEARCH</span>
                <h2>在 {selected?.name || '当前站点'} 搜索</h2>
              </div>
              <button className="circle-close" onClick={() => setSheet(null)} aria-label="关闭">
                <Icon name="close" size={18} />
              </button>
            </div>

            <form
              className="remote-search-box"
              onSubmit={(e) => {
                e.preventDefault();
                if (!query.trim()) return;
                runAction({ kind: 'search', value: query.trim() });
                setQuery('');
                setSheet(null);
              }}
            >
              <Icon name="search" size={18} />
              <input
                autoFocus
                type="search"
                placeholder="输入片名、UP 主或关键词…"
                value={query}
                onChange={(e) => setQuery(e.target.value)}
                maxLength={256}
              />
              <button type="submit" className="primary-btn compact">
                搜索
              </button>
            </form>
          </div>
        </div>
      )}

      {sheet === 'more' && (
        <div className="sheet-backdrop" onClick={() => setSheet(null)}>
          <div className="remote-sheet" onClick={(e) => e.stopPropagation()}>
            <div className="sheet-handle" />
            <div className="sm-header">
              <div>
                <span className="eyebrow">TV CONTROLS</span>
                <h2>更多电视控制</h2>
              </div>
              <button className="circle-close" onClick={() => setSheet(null)} aria-label="关闭">
                <Icon name="close" size={18} />
              </button>
            </div>

            <div className="more-grid">
              <button
                onClick={() => {
                  runAction({ kind: 'hud', value: '' });
                  setSheet(null);
                }}
              >
                <Icon name="monitor" size={18} />
                <span>显示电视悬浮栏</span>
              </button>
              <button
                onClick={() => {
                  runAction({ kind: 'fullscreen', value: '' });
                  setSheet(null);
                }}
              >
                <Icon name="expand" size={18} />
                <span>切换窗口全屏</span>
              </button>
              <button
                onClick={() => {
                  runAction({ kind: 'browser', value: '' });
                  setSheet(null);
                }}
              >
                <Icon name="browser" size={18} />
                <span>外部浏览器打开</span>
              </button>
              <button
                onClick={() => {
                  runAction({ kind: 'keep-awake', value: state.keepAwake ? 'false' : 'true' });
                }}
              >
                <Icon name="sparkle" size={18} />
                <span>防熄屏：{state.keepAwake ? '开' : '关'}</span>
              </button>
              <button
                onClick={() => {
                  runAction({ kind: state.hidden ? 'wake' : 'hide', value: '' });
                  setSheet(null);
                }}
              >
                <Icon name="hide" size={18} />
                <span>{state.hidden ? '唤起电视窗口' : '退到后台（托盘）'}</span>
              </button>
              <button
                className="danger"
                onClick={() => {
                  runAction({ kind: 'quit', value: '' });
                  setSheet(null);
                }}
              >
                <Icon name="power" size={18} />
                <span>彻底退出电视端</span>
              </button>
            </div>

            {displays.length > 1 && (
              <div className="sheet-section">
                <span className="sheet-label">投影屏幕</span>
                <div className="display-chip-row">
                  <button
                    className={state.displayId === 0 ? 'active' : ''}
                    onClick={() => runAction({ kind: 'display-select', value: '0' })}
                  >
                    自动外接屏
                  </button>
                  {displays.map((d) => (
                    <button
                      key={d.id}
                      className={state.displayId === d.id ? 'active' : ''}
                      onClick={() => runAction({ kind: 'display-select', value: String(d.id) })}
                    >
                      {d.label}
                    </button>
                  ))}
                </div>
              </div>
            )}
          </div>
        </div>
      )}

      {editingInput && (
        <TextInputSheet
          target={editingInput}
          current={liveInput}
          send={send}
          onClose={closeKeyboard}
        />
      )}
    </main>
  );
}
