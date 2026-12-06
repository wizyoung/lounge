import { useState } from 'react';
import type { Command, Source } from '../mygo';
import { fetchSiteMeta } from './api';
import { Icon, SiteMark } from './icons';

const COLOR_SWATCHES = [
  '#fb7299',
  '#ff3352',
  '#f59e0b',
  '#16e073',
  '#19c2f0',
  '#3b82f6',
  '#8b5cf6',
  '#a855f7',
];

type Props = {
  sources: Source[];
  presets: Source[];
  send: (cmd: Command) => Promise<boolean>;
  close: () => void;
  variant?: 'modal' | 'sheet';
};

export function SiteManager({ sources, presets, send, close, variant = 'modal' }: Props) {
  const [tab, setTab] = useState<'add' | 'presets' | 'manage'>('add');
  const [editingId, setEditingId] = useState<string | null>(null);
  const [url, setUrl] = useState('');
  const [name, setName] = useState('');
  const [search, setSearch] = useState('');
  const [description, setDescription] = useState('');
  const [color, setColor] = useState('#8b5cf6');
  const [icon, setIcon] = useState('globe');
  const [openInChrome, setOpenInChrome] = useState(false);
  const [detecting, setDetecting] = useState(false);
  const [saving, setSaving] = useState(false);
  const [localError, setLocalError] = useState('');

  const resetForm = () => {
    setEditingId(null);
    setUrl('');
    setName('');
    setSearch('');
    setDescription('');
    setColor('#8b5cf6');
    setIcon('globe');
    setOpenInChrome(false);
    setLocalError('');
  };

  const handleDetect = async () => {
    if (!url.trim()) {
      setLocalError('请先粘贴网站地址，例如 7movies.ws 或 https://ddys.pro');
      return;
    }
    setDetecting(true);
    setLocalError('');
    try {
      const meta = await fetchSiteMeta(url.trim());
      setUrl(meta.url);
      if (!name.trim()) setName(meta.name);
      if (!description.trim()) setDescription(meta.description);
      setColor(meta.color);
      setIcon(meta.icon);
    } catch (err) {
      setLocalError(err instanceof Error ? err.message : '自动识别失败，可手动填写名称');
    } finally {
      setDetecting(false);
    }
  };

  const handleSave = async () => {
    const trimmedUrl = url.trim();
    if (!trimmedUrl) {
      setLocalError('请输入网站地址');
      return;
    }
    setSaving(true);
    setLocalError('');
    try {
      let finalName = name.trim();
      let finalDesc = description.trim();
      let finalColor = color;
      let finalIcon = icon;
      let finalUrl = trimmedUrl;

      // Auto-fetch metadata on save if user only pasted a URL
      if (!editingId && !finalName) {
        try {
          const meta = await fetchSiteMeta(trimmedUrl);
          finalUrl = meta.url;
          finalName = meta.name;
          finalDesc = finalDesc || meta.description;
          finalColor = meta.color || finalColor;
          finalIcon = meta.icon || finalIcon;
        } catch {
          // Backend normalizeSource will still derive a clean fallback name
        }
      }

      const payload: Source = {
        id: editingId || '',
        name: finalName,
        url: finalUrl,
        search: search.trim(),
        color: finalColor,
        description: finalDesc,
        icon: finalIcon,
        openInChrome,
      };
      const ok = await send({
        kind: editingId ? 'source-update' : 'source-add',
        value: editingId || '',
        source: payload,
      });
      if (ok) {
        resetForm();
        setTab('manage');
      }
    } finally {
      setSaving(false);
    }
  };

  const startEdit = (src: Source) => {
    setEditingId(src.id);
    setUrl(src.url);
    setName(src.name);
    setSearch(src.search || '');
    setDescription(src.description || '');
    setColor(src.color || '#8b5cf6');
    setIcon(src.icon || 'globe');
    setOpenInChrome(Boolean(src.openInChrome));
    setLocalError('');
    setTab('add');
  };

  const moveSource = async (index: number, delta: number) => {
    const target = index + delta;
    if (target < 0 || target >= sources.length) return;
    const ids = sources.map((s) => s.id);
    const [moved] = ids.splice(index, 1);
    ids.splice(target, 0, moved!);
    await send({ kind: 'source-reorder', value: '', order: ids });
  };

  const isAdded = (preset: Source) => {
    const cleanHost = (u: string) => {
      try {
        return new URL(u).hostname.replace(/^www\./, '').toLowerCase();
      } catch {
        return u;
      }
    };
    const presetHost = cleanHost(preset.url);
    return sources.some((s) => s.id === preset.id || cleanHost(s.url) === presetHost);
  };

  const togglePreset = async (preset: Source) => {
    const existing = sources.find((s) => {
      if (s.id === preset.id) return true;
      try {
        return (
          new URL(s.url).hostname.replace(/^www\./, '').toLowerCase() ===
          new URL(preset.url).hostname.replace(/^www\./, '').toLowerCase()
        );
      } catch {
        return false;
      }
    });
    if (existing) {
      await send({ kind: 'source-delete', value: existing.id });
    } else {
      await send({ kind: 'source-add', value: '', source: preset });
    }
  };

  return (
    <div className={`site-manager ${variant}`}>
      <div className="sm-header">
        <div>
          <span className="eyebrow">SITE LIBRARY</span>
          <h2>{editingId ? '编辑网站' : '管理视频网站'}</h2>
        </div>
        <button className="circle-close" onClick={close} aria-label="关闭">
          <Icon name="close" size={18} />
        </button>
      </div>

      <div className="sm-tabs" role="tablist">
        <button
          role="tab"
          aria-selected={tab === 'add'}
          className={tab === 'add' ? 'active' : ''}
          onClick={() => setTab('add')}
        >
          <Icon name="plus" size={15} />
          {editingId ? '编辑信息' : '自由添加'}
        </button>
        <button
          role="tab"
          aria-selected={tab === 'presets'}
          className={tab === 'presets' ? 'active' : ''}
          onClick={() => setTab('presets')}
        >
          <Icon name="sparkle" size={15} />
          精选预设
        </button>
        <button
          role="tab"
          aria-selected={tab === 'manage'}
          className={tab === 'manage' ? 'active' : ''}
          onClick={() => setTab('manage')}
        >
          <Icon name="settings" size={15} />
          已添加 ({sources.length})
        </button>
      </div>

      <div className="sm-body">
        {tab === 'add' && (
          <div className="sm-form">
            <label className="sm-field">
              <span>网站地址（支持任意影视站及局域网 Emby / Jellyfin）</span>
              <div className="sm-url-row">
                <input
                  type="url"
                  placeholder="例如 https://7movies.ws/ 或 http://192.168.1.10:8096"
                  value={url}
                  onChange={(e) => setUrl(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter') void handleDetect();
                  }}
                />
                <button
                  type="button"
                  className="ghost-btn"
                  disabled={detecting || !url.trim()}
                  onClick={() => void handleDetect()}
                >
                  {detecting ? '识别中…' : '自动识别'}
                </button>
              </div>
            </label>

            <div className="sm-grid-2">
              <label className="sm-field">
                <span>显示名称（可留空自动获取）</span>
                <input
                  type="text"
                  placeholder="例如 7movies / 低端影视"
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  maxLength={32}
                />
              </label>

              <label className="sm-field">
                <span>简介 / 备注（可选）</span>
                <input
                  type="text"
                  placeholder="例如 高清电影点播"
                  value={description}
                  onChange={(e) => setDescription(e.target.value)}
                  maxLength={64}
                />
              </label>
            </div>

            <label className="sm-field">
              <span>搜索链接模板（可选，留空自动使用站内搜索）</span>
              <input
                type="url"
                placeholder="例如 https://7movies.ws/search?keyword="
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
            </label>

            <div className="sm-field">
              <span>主题光晕色</span>
              <div className="color-swatches">
                {COLOR_SWATCHES.map((swatch) => (
                  <button
                    key={swatch}
                    type="button"
                    className={`swatch ${color.toLowerCase() === swatch ? 'active' : ''}`}
                    style={{ background: swatch }}
                    onClick={() => setColor(swatch)}
                    aria-label={`选择颜色 ${swatch}`}
                  />
                ))}
              </div>
            </div>

            <div className="toggle-row compact-toggle">
              <div>
                <strong>使用 Chrome 应用模式打开</strong>
                <span>适合 7movies / 低端影视 / 第三方影视站，复用 Chrome 内核与去广告插件，手机仍可全程遥控</span>
              </div>
              <button
                type="button"
                className={`pill-toggle ${openInChrome ? 'on' : ''}`}
                onClick={() => setOpenInChrome((v) => !v)}
                aria-pressed={openInChrome}
              >
                <span />
              </button>
            </div>

            {localError && (
              <p className="error-text" role="alert">
                {localError}
              </p>
            )}

            <div className="sm-actions">
              {editingId && (
                <button type="button" className="ghost-btn" onClick={resetForm}>
                  取消编辑
                </button>
              )}
              <button
                type="button"
                className="primary-btn"
                disabled={saving || !url.trim()}
                onClick={() => void handleSave()}
              >
                {saving ? '正在保存…' : editingId ? '保存修改' : '添加到首页'}
              </button>
            </div>
          </div>
        )}

        {tab === 'presets' && (
          <div className="preset-grid">
            {presets.map((preset) => {
              const added = isAdded(preset);
              return (
                <button
                  key={preset.id}
                  type="button"
                  className={`preset-card ${added ? 'added' : ''}`}
                  style={{ '--card-accent': preset.color } as React.CSSProperties}
                  onClick={() => void togglePreset(preset)}
                >
                  <SiteMark source={preset} compact />
                  <div className="preset-info">
                    <strong>{preset.name}</strong>
                    <span>{preset.description}</span>
                  </div>
                  <span className="preset-badge">
                    {added ? <Icon name="check" size={15} /> : <Icon name="plus" size={15} />}
                  </span>
                </button>
              );
            })}
          </div>
        )}

        {tab === 'manage' && (
          <div className="manage-list">
            {sources.map((src, index) => (
              <div key={src.id} className="manage-row">
                <SiteMark source={src} compact />
                <div className="manage-info">
                  <strong>{src.name}</strong>
                  <span>{src.url}</span>
                </div>
                <div className="manage-ops">
                  <button
                    type="button"
                    className="mini-icon-btn"
                    disabled={index === 0}
                    onClick={() => void moveSource(index, -1)}
                    aria-label="上移"
                  >
                    <Icon name="chevronUp" size={16} />
                  </button>
                  <button
                    type="button"
                    className="mini-icon-btn"
                    disabled={index === sources.length - 1}
                    onClick={() => void moveSource(index, 1)}
                    aria-label="下移"
                  >
                    <Icon name="chevronDown" size={16} />
                  </button>
                  <button
                    type="button"
                    className="mini-icon-btn"
                    onClick={() => startEdit(src)}
                    aria-label="编辑"
                  >
                    <Icon name="edit" size={15} />
                  </button>
                  <button
                    type="button"
                    className="mini-icon-btn danger"
                    disabled={sources.length <= 1}
                    onClick={() => void send({ kind: 'source-delete', value: src.id })}
                    aria-label="删除"
                  >
                    <Icon name="trash" size={15} />
                  </button>
                </div>
              </div>
            ))}
          </div>
        )}
      </div>
    </div>
  );
}
