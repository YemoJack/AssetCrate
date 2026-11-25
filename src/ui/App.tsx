import { useMemo, useRef, useState } from 'react';
import type { Asset, ReviewStatus } from '../domain/assets';
import { BrowserAssetRepository } from '../adapters/browserAssetRepository';

type Filter = 'all' | 'image' | 'favorite' | ReviewStatus;

const sampleAssets: Asset[] = [
  { id: 'sample-1', name: 'forest-spirit.png', type: 'image', mimeType: 'image/png', size: 2400000, width: 2048, height: 2048, source: 'Sample Library', previewUrl: 'data:image/svg+xml,%3Csvg xmlns="http://www.w3.org/2000/svg" width="800" height="800" viewBox="0 0 800 800"%3E%3Cdefs%3E%3CradialGradient id="g"%3E%3Cstop stop-color="%23d6f5a8"/%3E%3Cstop offset="1" stop-color="%23536b4a"/%3E%3C/radialGradient%3E%3C/defs%3E%3Crect width="800" height="800" fill="url(%23g)"/%3E%3Cpath d="M100 700Q240 300 400 560Q580 250 710 700" fill="none" stroke="%231a3026" stroke-width="34"/%3E%3Ccircle cx="400" cy="250" r="80" fill="%23f6cf78" opacity=".85"/%3E%3C/svg%3E', reviewStatus: 'approved', rating: 5, favorite: true, notes: '森林主题角色候选', importedAt: Date.now() },
  { id: 'sample-2', name: 'orbital-interface.webp', type: 'image', mimeType: 'image/webp', size: 980000, width: 1600, height: 900, source: 'Sample Library', previewUrl: 'data:image/svg+xml,%3Csvg xmlns="http://www.w3.org/2000/svg" width="800" height="450"%3E%3Crect width="800" height="450" fill="%23131825"/%3E%3Ccircle cx="600" cy="160" r="180" fill="%236c5ce7" opacity=".7"/%3E%3Ccircle cx="600" cy="160" r="110" fill="%23f6cf78" opacity=".8"/%3E%3Cpath d="M0 380C190 310 280 430 480 330S690 270 800 320" fill="none" stroke="%237ce5d2" stroke-width="12"/%3E%3C/svg%3E', reviewStatus: 'inbox', rating: 3, favorite: false, notes: '', importedAt: Date.now() },
  { id: 'sample-3', name: 'stone-mask.jpg', type: 'image', mimeType: 'image/jpeg', size: 3400000, width: 1200, height: 1400, source: 'Sample Library', previewUrl: 'data:image/svg+xml,%3Csvg xmlns="http://www.w3.org/2000/svg" width="600" height="700"%3E%3Crect width="600" height="700" fill="%23d1b99a"/%3E%3Cpath d="M130 600Q100 190 300 90Q500 190 470 600Q300 670 130 600" fill="%236b5848"/%3E%3Cellipse cx="220" cy="330" rx="35" ry="18" fill="%23e9dfc7"/%3E%3Cellipse cx="380" cy="330" rx="35" ry="18" fill="%23e9dfc7"/%3E%3Cpath d="M230 470Q300 510 370 470" fill="none" stroke="%23e9dfc7" stroke-width="18"/%3E%3C/svg%3E', reviewStatus: 'archived', rating: 2, favorite: false, notes: '风格偏硬朗，暂存', importedAt: Date.now() },
];

function formatSize(bytes: number) {
  return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

function formatDimensions(asset: Asset) {
  return asset.width && asset.height ? `${asset.width} × ${asset.height}` : '规格读取中';
}

export function App() {
  const [assets, setAssets] = useState<Asset[]>(sampleAssets);
  const [selectedId, setSelectedId] = useState(sampleAssets[0].id);
  const [filter, setFilter] = useState<Filter>('all');
  const [query, setQuery] = useState('');
  const [notice, setNotice] = useState('');
  const fileInput = useRef<HTMLInputElement>(null);
  const repository = useMemo(() => new BrowserAssetRepository(), []);

  const visibleAssets = useMemo(() => assets.filter((asset) => {
    const matchesQuery = asset.name.toLowerCase().includes(query.toLowerCase());
    const matchesFilter = filter === 'all' || (filter === 'image' && asset.type === 'image') || (filter === 'favorite' && asset.favorite) || asset.reviewStatus === filter;
    return matchesQuery && matchesFilter;
  }), [assets, filter, query]);

  const selected = assets.find((asset) => asset.id === selectedId) ?? visibleAssets[0];

  function updateSelected(changes: Partial<Asset>) {
    if (!selected) return;
    setAssets((current) => current.map((asset) => asset.id === selected.id ? { ...asset, ...changes } : asset));
  }

  async function importImages(files: File[]) {
    const imported = await repository.importImages(files);
    setAssets((current) => [...imported, ...current]);
    if (imported[0]) setSelectedId(imported[0].id);
    setNotice(imported.length ? `已导入 ${imported.length} 个图片资产` : '没有找到可导入的图片文件');
    window.setTimeout(() => setNotice(''), 3000);
  }

  return <div className="app-shell">
    <header className="topbar">
      <div className="brand"><div className="brand-mark">DV</div><div><strong>DevAsset Vault</strong><span>本地素材工作台</span></div></div>
      <label className="search"><span>⌕</span><input value={query} onChange={(event) => setQuery(event.target.value)} placeholder="搜索文件名、备注或标签" /><kbd>⌘ K</kbd></label>
      <button className="import-button" onClick={() => fileInput.current?.click()}>＋ 导入图片</button>
      <input ref={fileInput} className="visually-hidden" type="file" accept="image/png,image/jpeg,image/webp,image/gif" multiple onChange={(event) => { if (event.target.files) void importImages(Array.from(event.target.files)); event.target.value = ''; }} />
    </header>
    <div className="workspace">
      <aside className="sidebar">
        <div className="side-section"><p className="eyebrow">WORKSPACE</p><button className="nav-item active"><span>▦</span> 全部资产 <b>{assets.length}</b></button><button className="nav-item" onClick={() => setFilter('favorite')}><span>☆</span> 我的收藏 <b>{assets.filter((asset) => asset.favorite).length}</b></button></div>
        <div className="side-section"><p className="eyebrow">REVIEW</p>{(['inbox', 'approved', 'archived'] as ReviewStatus[]).map((status) => <button key={status} className={`nav-item ${filter === status ? 'selected' : ''}`} onClick={() => setFilter(status)}><span className={`status-dot ${status}`} />{status === 'inbox' ? '待筛选' : status === 'approved' ? '已采纳' : '已归档'}<b>{assets.filter((asset) => asset.reviewStatus === status).length}</b></button>)}</div>
        <div className="side-section"><p className="eyebrow">LIBRARY</p><button className="nav-item"><span>⌂</span> Sample Library</button><button className="nav-item muted"><span>＋</span> 添加素材目录</button></div>
        <div className="storage-card"><div className="storage-title"><span>本地索引</span><span>12%</span></div><div className="storage-bar"><i /></div><small>图片索引已就绪 · 当前会话</small></div>
      </aside>
      <main className="main-content">
        <div className="content-head"><div><p className="eyebrow">ASSET LIBRARY</p><h1>{filter === 'all' ? '全部资产' : filter === 'favorite' ? '我的收藏' : filter === 'inbox' ? '待筛选' : filter === 'approved' ? '已采纳' : '已归档'}</h1><p className="subtle">{visibleAssets.length} 个资产 · 最近导入</p></div><div className="view-actions"><button className="icon-button active">▦</button><button className="icon-button">☷</button><button className="sort-button">最近更新　⌄</button></div></div>
        {notice && <div className="notice">{notice}</div>}
        {visibleAssets.length ? <div className="asset-grid">{visibleAssets.map((asset) => <button className={`asset-card ${asset.id === selected?.id ? 'selected' : ''}`} key={asset.id} onClick={() => setSelectedId(asset.id)}><div className="thumb"><img src={asset.previewUrl} alt="" loading="lazy" /><span className="type-chip">IMG</span>{asset.favorite && <span className="favorite-chip">★</span>}</div><div className="card-meta"><strong title={asset.name}>{asset.name}</strong><span>{formatDimensions(asset)}</span></div><div className="card-footer"><span className={`review-label ${asset.reviewStatus}`}>{asset.reviewStatus === 'approved' ? '已采纳' : asset.reviewStatus === 'archived' ? '已归档' : '待筛选'}</span><span>{asset.rating ? `${'★'.repeat(asset.rating)}` : '未评分'}</span></div></button>)}</div> : <div className="empty-state"><div className="empty-icon">⌕</div><h2>没有匹配的资产</h2><p>调整搜索词或筛选条件后再试。</p></div>}
      </main>
      <aside className="inspector">{selected ? <><div className="inspector-head"><div><p className="eyebrow">INSPECTOR</p><h2>资产详情</h2></div><button className="close-button">···</button></div><div className="detail-preview"><img src={selected.previewUrl} alt={selected.name} /></div><div className="detail-title"><div><h3>{selected.name}</h3><p>{selected.source}</p></div><button className={`star-button ${selected.favorite ? 'on' : ''}`} onClick={() => updateSelected({ favorite: !selected.favorite })}>★</button></div><div className="detail-section"><p className="eyebrow">REVIEW STATUS</p><div className="status-buttons">{(['inbox', 'approved', 'archived'] as ReviewStatus[]).map((status) => <button key={status} className={selected.reviewStatus === status ? 'chosen' : ''} onClick={() => updateSelected({ reviewStatus: status })}>{status === 'inbox' ? '待筛选' : status === 'approved' ? '已采纳' : '已归档'}</button>)}</div></div><div className="detail-section"><p className="eyebrow">RATING</p><div className="rating-picker">{[1, 2, 3, 4, 5].map((rating) => <button key={rating} className={rating <= selected.rating ? 'filled' : ''} onClick={() => updateSelected({ rating })}>★</button>)}</div></div><div className="detail-section specs"><p className="eyebrow">FILE INFO</p><div><span>尺寸</span><strong>{formatDimensions(selected)}</strong></div><div><span>大小</span><strong>{formatSize(selected.size)}</strong></div><div><span>类型</span><strong>{selected.mimeType.replace('image/', '').toUpperCase()}</strong></div></div><div className="detail-section"><p className="eyebrow">NOTES</p><textarea value={selected.notes} onChange={(event) => updateSelected({ notes: event.target.value })} placeholder="添加备注…" /></div><button className="reveal-button">⌁ 在 Finder 中定位</button></> : <div className="inspector-empty">选择一个资产查看详情</div>}</aside>
    </div>
  </div>;
}
