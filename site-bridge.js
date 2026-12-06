// Living Room external website bridge — evaluated safely inside site WebViews.
(function (action, payload) {
  const isVisible = (el) => {
    if (!el || typeof el.getBoundingClientRect !== 'function') return false;
    const rect = el.getBoundingClientRect();
    if (rect.width < 12 || rect.height < 12) return false;
    if (rect.bottom <= 0 || rect.top >= window.innerHeight || rect.right <= 0 || rect.left >= window.innerWidth) {
      return false;
    }
    const style = window.getComputedStyle(el);
    return style.visibility !== 'hidden' && style.display !== 'none' && parseFloat(style.opacity || '1') > 0.05;
  };

  const findMainVideo = () => {
    const videos = [];
    const seen = new Set();
    const collect = (root) => {
      if (!root || seen.has(root)) return;
      seen.add(root);
      try {
        root.querySelectorAll('video').forEach((v) => videos.push(v));
        root.querySelectorAll('*').forEach((node) => {
          if (node.shadowRoot) collect(node.shadowRoot);
        });
        root.querySelectorAll('iframe').forEach((frame) => {
          try {
            if (frame.contentDocument) collect(frame.contentDocument);
          } catch {}
        });
      } catch {}
    };
    collect(document);
    const visible = videos.filter((v) => {
      const r = v.getBoundingClientRect();
      return r.width > 40 && r.height > 40;
    });
    const list = visible.length ? visible : videos;
    list.sort((a, b) => (b.clientWidth * b.clientHeight) - (a.clientWidth * a.clientHeight));
    return list[0] || null;
  };

  const getFullscreenElement = () => {
    const direct =
      document.fullscreenElement ||
      document.webkitFullscreenElement ||
      document.mozFullScreenElement ||
      null;
    if (direct) return direct;
    // Check accessible same-origin iframes (common on third-party movie sites & CCTV)
    try {
      for (const frame of document.querySelectorAll('iframe')) {
        try {
          const doc = frame.contentDocument;
          if (!doc) continue;
          const inner = doc.fullscreenElement || doc.webkitFullscreenElement || doc.mozFullScreenElement;
          if (inner) return inner;
        } catch {}
      }
    } catch {}
    return null;
  };

  const isVideoFullscreen = () => {
    if (getFullscreenElement() || document.webkitIsFullScreen) return true;
    const v = findMainVideo();
    if (v && v.webkitDisplayingFullscreen) return true;

    // 1. YouTube (handles HTML5 fullscreen even if WKWebView omits fullscreenElement or user scrolled)
    const ytFlexy = document.querySelector('ytd-watch-flexy');
    if (
      document.querySelector(
        'ytd-watch-flexy[fullscreen], #movie_player.ytp-fullscreen, .html5-video-player.ytp-fullscreen, ' +
        'button.ytp-fullscreen-button[aria-label*="退出全屏"], button.ytp-fullscreen-button[aria-label*="Exit full screen" i], ' +
        'button.ytp-fullscreen-button[data-title-no-tooltip*="退出"], button.ytp-fullscreen-button[data-title-no-tooltip*="Exit" i]'
      )
    ) {
      return true;
    }

    // 2. Bilibili (avoid bare .bpx-state-entered so Wide-screen mode does NOT false-trigger!)
    const biliPlayer = document.querySelector('.bpx-player-container');
    if (
      document.querySelector(
        '.bpx-player-container[data-screen="full"], .bpx-player-container[data-screen="web"], ' +
        '.bpx-player-ctrl-full.bpx-state-entered, .bpx-player-ctrl-web.bpx-state-entered, ' +
        '.mode-webfullscreen, .player-mode-webfullscreen, .player-mode-full'
      )
    ) {
      return true;
    }

    // 3. Other major Chinese & global web video players (Tencent, iQIYI, Youku, MangoTV, Douyu, Huya, DPlayer, ArtPlayer, Video.js, Plyr, XGPlayer, etc.)
    if (
      document.querySelector(
        '.txp_fullscreen, .txp_browser_fullscreen, .txp_player_fullscreen, ' +
        '.iqp-player-fullscreen, .iqp-player-webfullscreen, .iqp-fullscreen, ' +
        '.youku-layer-fullscreen, .h5-ext-layer-fullscreen, .spv-fullscreen, ' +
        '.mango-layer-fullscreen, .mgtv-player-fullscreen, .mgtv-webfullscreen, ' +
        '.dplayer-fulled, .art-fullscreen, .art-fullscreen-web, .vjs-fullscreen, ' +
        '.plyr--fullscreen-active, .jw-flag-fullscreen, .xgplayer-is-fullscreen, ' +
        '.xgplayer-is-cssfullscreen, .prism-fullscreen, .is-fullScreenPage, ' +
        '.is-webfullscreen, .player-fullscreen, .video-fullscreen'
      )
    ) {
      return true;
    }

    // 4. Universal geometric fallback for ALL other sites (CCTV, indie movie sites, custom HTML5 / iframe players).
    // Skip on YouTube/Bilibili watch pages because their explicit DOM attributes above distinguish Fullscreen from Theater/Wide mode.
    if (!ytFlexy && !biliPlayer) {
      const vw = window.innerWidth || 0;
      const vh = window.innerHeight || 0;
      if (vw >= 640 && vh >= 400) {
        if (v && (v.videoWidth > 0 || v.readyState >= 1 || !v.paused)) {
          let vr = v.getBoundingClientRect();
          // Translate coordinates if video lives inside a same-origin iframe
          try {
            if (v.ownerDocument && v.ownerDocument !== document && v.ownerDocument.defaultView && v.ownerDocument.defaultView.frameElement) {
              const fr = v.ownerDocument.defaultView.frameElement.getBoundingClientRect();
              vr = {
                left: fr.left + vr.left,
                top: fr.top + vr.top,
                right: fr.left + vr.right,
                bottom: fr.top + vr.bottom,
                width: vr.width,
                height: vr.height,
              };
            }
          } catch {}
          // Handles 16:9 fullscreen, 2.39:1 letterboxed cinema movies, and 4:3 pillarboxed videos
          const fullW = vr.width >= vw * 0.94 && vr.height >= vh * 0.65 && vr.left <= 48 && vr.top >= -48 && vr.bottom <= vh + 48 && vr.top <= 180 && vr.bottom >= vh - 180;
          const fullH = vr.height >= vh * 0.94 && vr.width >= vw * 0.50 && vr.top <= 48 && vr.bottom >= vh - 48;
          if (fullW || fullH) return true;

          const container = v.closest('[class*="player" i], [id*="player" i], [class*="video" i]');
          if (container) {
            const cr = container.getBoundingClientRect();
            if (cr.width >= vw * 0.96 && cr.height >= vh * 0.94 && cr.top <= 16 && cr.left <= 16) {
              return true;
            }
          }
        }
        // Cross-origin fullscreen player iframe fallback
        for (const frame of document.querySelectorAll('iframe')) {
          const fr = frame.getBoundingClientRect();
          if (fr.width >= vw * 0.96 && fr.height >= vh * 0.94 && fr.top <= 16 && fr.left <= 16) {
            const st = window.getComputedStyle(frame);
            if (st.position === 'fixed' || fr.height >= vh - 8) return true;
          }
        }
      }
    }
    return false;
  };

  const exitAnyFullscreen = async () => {
    if (document.fullscreenElement && document.exitFullscreen) {
      try { await document.exitFullscreen(); return { exited: true, native: true }; } catch {}
    }
    if (document.webkitFullscreenElement && document.webkitExitFullscreen) {
      try { document.webkitExitFullscreen(); return { exited: true, native: true }; } catch {}
    }
    const innerFS = getFullscreenElement();
    if (innerFS && innerFS.ownerDocument && innerFS.ownerDocument !== document) {
      const idoc = innerFS.ownerDocument;
      if (idoc.exitFullscreen) {
        try { await idoc.exitFullscreen(); return { exited: true, native: true }; } catch {}
      }
      if (idoc.webkitExitFullscreen) {
        try { idoc.webkitExitFullscreen(); return { exited: true, native: true }; } catch {}
      }
    }
    const v = findMainVideo();
    if (v && v.webkitDisplayingFullscreen && v.webkitExitFullscreen) {
      try { v.webkitExitFullscreen(); return { exited: true, native: true }; } catch {}
    }
    // YouTube HTML5 fullscreen exit button
    if (document.querySelector('ytd-watch-flexy[fullscreen], #movie_player.ytp-fullscreen, .html5-video-player.ytp-fullscreen')) {
      const ytBtn = document.querySelector('.ytp-fullscreen-button');
      if (ytBtn) {
        const hadNative = Boolean(document.fullscreenElement || document.webkitFullscreenElement || document.webkitIsFullScreen);
        ytBtn.click();
        return { exited: true, native: hadNative };
      }
    }
    // Bilibili web-fullscreen vs full-screen exit
    const webBtn = document.querySelector('.bpx-player-ctrl-web.bpx-state-entered, .mode-webfullscreen .bpx-player-ctrl-web, .bpx-player-container[data-screen="web"] .bpx-player-ctrl-web');
    if (webBtn) {
      webBtn.click();
      return { exited: true, native: false };
    }
    const fullBtn = document.querySelector('.bpx-player-ctrl-full.bpx-state-entered, .bpx-player-container[data-screen="full"] .bpx-player-ctrl-full');
    if (fullBtn) {
      const hadNative = Boolean(document.fullscreenElement || document.webkitFullscreenElement || document.webkitIsFullScreen);
      fullBtn.click();
      return { exited: true, native: hadNative };
    }
    // Generic player exit-fullscreen buttons (Tencent, iQIYI, Youku, MangoTV, DPlayer, ArtPlayer, Video.js)
    const exitBtn = document.querySelector(
      '.txp_fullscreen .txp_btn_fullscreen, .txp_browser_fullscreen .txp_btn_fullscreen, ' +
      '.iqp-player-fullscreen .iqp-btn-fullscreen, .iqp-player-webfullscreen .iqp-btn-fullscreen, ' +
      '.dplayer-fulled .dplayer-full-icon, .art-fullscreen .art-icon-fullscreen, ' +
      '.art-fullscreen-web .art-icon-fullscreenWeb, .vjs-fullscreen .vjs-fullscreen-control'
    );
    if (exitBtn) {
      const hadNative = Boolean(document.fullscreenElement || document.webkitFullscreenElement || document.webkitIsFullScreen);
      exitBtn.click();
      return { exited: true, native: hadNative };
    }
    return { exited: false, native: false };
  };

  const toggleVideoFullscreen = async () => {
    if (isVideoFullscreen()) {
      await exitAnyFullscreen();
      return { ok: true, inFullscreen: false };
    }

    // Try site-native player fullscreen button first so site HUD/danmaku & native fullscreen stay consistent
    // with clicking the player's fullscreen button directly on the locked TV display.
    const playerBtnSelectors = [
      '.bpx-player-ctrl-full',
      '.bpx-player-ctrl-web',
      '.squirtle-video-fullscreen',
      '.ytp-fullscreen-button',
      '.txp_btn_fullscreen',
      '.iqp-btn-fullscreen',
      'button[aria-label*="Full screen" i]',
      'button[aria-label*="全屏"]',
      'button[title*="全屏"]',
      '[class*="fullscreen" i][role="button"]',
      'button[class*="fullscreen" i]',
    ];
    for (const sel of playerBtnSelectors) {
      const btn = document.querySelector(sel);
      if (btn) {
        btn.click();
        return { ok: true, inFullscreen: true };
      }
    }

    const v = findMainVideo();
    if (!v) return { error: '当前页面未找到视频播放器' };

    const container = v.closest('[class*="player" i], [id*="player" i]') || v;
    try {
      if (container.requestFullscreen) {
        await container.requestFullscreen();
        return { ok: true, inFullscreen: true };
      }
      if (container.webkitRequestFullscreen) {
        container.webkitRequestFullscreen();
        return { ok: true, inFullscreen: true };
      }
      if (v.webkitEnterFullscreen) {
        v.webkitEnterFullscreen();
        return { ok: true, inFullscreen: true };
      }
    } catch {
      // Fallback below
    }
    return { error: '未能切换视频全屏，可在触控板上双击视频画面' };
  };

  if (action === 'status') {
    const v = findMainVideo();
    const cur = v && Number.isFinite(v.currentTime) ? v.currentTime : 0;
    const dur = v && Number.isFinite(v.duration) && v.duration > 0 ? v.duration : 0;
    return {
      inFullscreen: isVideoFullscreen(),
      hasVideo: Boolean(v),
      playing: Boolean(v && !v.paused && !v.ended),
      currentTime: cur,
      duration: dur,
    };
  }

  if (action === 'pause') {
    let paused = false;
    document.querySelectorAll('video, audio').forEach((media) => {
      if (!media.paused) {
        try { media.pause(); paused = true; } catch {}
      }
    });
    return { ok: true, paused };
  }

  if (action === 'set-volume') {
    const rawPct = typeof payload === 'number' ? payload : Number(payload && payload.volume);
    const pct = Number.isFinite(rawPct) ? Math.max(0, Math.min(100, Math.round(rawPct))) : 100;
    const muted = Boolean(payload && payload.muted) || pct === 0;
    const vol = pct / 100;
    let found = 0;

    // Sync YouTube player API if present so its native volume bar reflects the exact level
    try {
      const yt = document.getElementById('movie_player');
      if (yt && typeof yt.setVolume === 'function') {
        yt.setVolume(pct);
        if (muted && typeof yt.mute === 'function') yt.mute();
        else if (!muted && typeof yt.unMute === 'function') yt.unMute();
        found++;
      }
    } catch {}

    const seen = new Set();
    const applyRoot = (root) => {
      if (!root || seen.has(root)) return;
      seen.add(root);
      try {
        root.querySelectorAll('video, audio').forEach((media) => {
          try {
            media.volume = vol;
            media.muted = muted;
            found++;
          } catch {}
        });
        root.querySelectorAll('*').forEach((node) => {
          if (node.shadowRoot) applyRoot(node.shadowRoot);
        });
        root.querySelectorAll('iframe').forEach((frame) => {
          try {
            if (frame.contentDocument) applyRoot(frame.contentDocument);
          } catch {}
        });
      } catch {}
    };
    applyRoot(document);
    return { ok: true, found: found > 0, volume: pct, muted };
  }

  if (action === 'exit-fullscreen') {
    return exitAnyFullscreen().then((res) => ({
      ok: true,
      exited: Boolean(res && res.exited),
      nativeFullscreen: Boolean(res && res.native),
    }));
  }

  if (action === 'video-fullscreen') {
    return toggleVideoFullscreen();
  }

  if (action === 'play') {
    const v = findMainVideo();
    if (!v) return { error: '当前页面没有可播放的视频' };
    if (v.paused) {
      return v.play().then(() => ({ ok: true, playing: true })).catch(() => ({
        error: '网站暂未允许自动播放，请用触控板点击画面',
      }));
    }
    v.pause();
    return { ok: true, playing: false };
  }

  if (action === 'seek') {
    const delta = Number(payload) || 0;
    const v = findMainVideo();
    if (!v || !Number.isFinite(v.currentTime)) {
      return { error: '当前页面没有可控制进度的视频' };
    }
    const maxTime = Number.isFinite(v.duration) ? v.duration : v.currentTime + Math.max(delta, 0);
    v.currentTime = Math.max(0, Math.min(maxTime, v.currentTime + delta));
    return { ok: true, time: v.currentTime };
  }

  // --- Text input inspection & writing ---
  const isEditable = (el) =>
    el instanceof HTMLTextAreaElement ||
    (el instanceof HTMLInputElement &&
      ['text', 'search', 'email', 'url', 'tel', 'password', 'number'].includes(el.type)) ||
    (el instanceof HTMLElement && el.isContentEditable);

  const deepActiveElement = () => {
    let el = document.activeElement;
    while (el && el.shadowRoot && el.shadowRoot.activeElement) {
      el = el.shadowRoot.activeElement;
    }
    return el;
  };

  if (action === 'text-inspect' || action === 'text-send') {
    let tracker = window.__livingRoomTextInput;
    if (!tracker) {
      tracker = {
        document: (crypto && crypto.randomUUID) ? crypto.randomUUID() : String(Math.random()),
        sequence: 0,
        element: null,
        id: '',
      };
      window.__livingRoomTextInput = tracker;
      document.addEventListener('focusin', () => { tracker.element = null; }, true);
      document.addEventListener('focusout', () => { tracker.element = null; }, true);
    }

    const el = deepActiveElement();
    const editable = isEditable(el) && !el.disabled && !el.readOnly;
    if (!editable) {
      tracker.element = null;
      if (action === 'text-send') return { error: '请先在电视页面点选一个输入框' };
      return { input: null };
    }

    if (tracker.element !== el) {
      tracker.element = el;
      tracker.id = `${tracker.document}:${++tracker.sequence}`;
    }

    if (action === 'text-send') {
      const target = payload?.target || '';
      const text = String(payload?.value ?? '');
      const submit = Boolean(payload?.submit);
      if (target && target !== tracker.id) {
        return { error: '电视上的输入框已变化，请重新打开输入面板' };
      }
      if (el.isContentEditable) {
        const selection = window.getSelection();
        const range = document.createRange();
        range.selectNodeContents(el);
        selection.removeAllRanges();
        selection.addRange(range);
        if (!document.execCommand('insertText', false, text)) {
          return { error: '此编辑器不支持远程写入，请使用 Mac 键盘' };
        }
      } else {
        const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
        const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
        if (setter) setter.call(el, text);
        else el.value = text;
        el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: text }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }
      if (submit) {
        const form = el.closest('form');
        const keyOpts = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true };
        const downNotCanceled = el.dispatchEvent(new KeyboardEvent('keydown', keyOpts));
        el.dispatchEvent(new KeyboardEvent('keypress', keyOpts));
        el.dispatchEvent(new KeyboardEvent('keyup', keyOpts));
        if (downNotCanceled && form) {
          if (typeof form.requestSubmit === 'function') {
            try { form.requestSubmit(); } catch {}
          } else {
            form.submit();
          }
        }
      }
      return { ok: true, input: null };
    }

    const password = el instanceof HTMLInputElement && el.type === 'password';
    const label =
      el.getAttribute('aria-label') ||
      el.getAttribute('placeholder') ||
      el.labels?.[0]?.textContent?.trim() ||
      '电视上的输入框';
    const rawValue = password ? '' : (el.isContentEditable ? el.innerText : el.value);
    return {
      input: {
        id: tracker.id,
        label,
        value: String(rawValue || '').slice(0, 4000),
        password,
        multiline: el instanceof HTMLTextAreaElement || el.isContentEditable,
      },
    };
  }

  // --- Spatial D-pad Navigation ---
  if (['left', 'right', 'up', 'down', 'select'].includes(action)) {
    const selector = 'a[href], button, input:not([type=hidden]), select, textarea, [role="button"], [tabindex="0"], [onclick]';
    const elements = [...document.querySelectorAll(selector)].filter((el) => isVisible(el) && !el.disabled);

    if (action === 'select') {
      const active = document.activeElement;
      if (!active || active === document.body) {
        return { error: '请先用方向键选择页面内容，或切到触控板直接点击' };
      }
      active.click();
      return { ok: true };
    }

    const current = document.activeElement;
    const currentRect = current && current !== document.body && isVisible(current)
      ? current.getBoundingClientRect()
      : null;

    let chosen = null;
    if (!currentRect) {
      chosen = elements[0] || null;
    } else {
      const horizontal = action === 'left' || action === 'right';
      const sign = (action === 'left' || action === 'up') ? -1 : 1;
      const cx = currentRect.left + currentRect.width / 2;
      const cy = currentRect.top + currentRect.height / 2;
      let best = Infinity;
      for (const el of elements) {
        if (el === current) continue;
        const r = el.getBoundingClientRect();
        const dx = r.left + r.width / 2 - cx;
        const dy = r.top + r.height / 2 - cy;
        const primary = (horizontal ? dx : dy) * sign;
        if (primary <= 8) continue;
        const secondary = Math.abs(horizontal ? dy : dx);
        const score = primary + secondary * 2.8;
        if (score < best) {
          best = score;
          chosen = el;
        }
      }
    }

    document.querySelectorAll('[data-living-room-focus]').forEach((el) => {
      el.style.outline = el.dataset.livingRoomOutline || '';
      el.style.outlineOffset = el.dataset.livingRoomOffset || '';
      el.removeAttribute('data-living-room-focus');
    });

    if (chosen) {
      chosen.dataset.livingRoomOutline = chosen.style.outline;
      chosen.dataset.livingRoomOffset = chosen.style.outlineOffset;
      chosen.dataset.livingRoomFocus = 'true';
      chosen.style.outline = '3px solid #7dd3fc';
      chosen.style.outlineOffset = '4px';
      chosen.focus({ preventScroll: true });
      chosen.scrollIntoView({ block: 'nearest', inline: 'nearest', behavior: 'smooth' });
    } else if (action === 'down' || action === 'up') {
      window.scrollBy({
        top: (action === 'down' ? 1 : -1) * window.innerHeight * 0.6,
        behavior: 'smooth',
      });
    }
    return { ok: true };
  }

  return { ok: true };
})
