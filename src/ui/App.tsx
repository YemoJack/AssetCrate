import { useEffect, useMemo, useRef, useState } from 'react';
import type { Asset, AssetPatch, ReviewStatus } from '../domain/assets';
import { ElectronAssetRepository } from '../adapters/electronAssetRepository';
import { ElectronSystemAdapter } from '../adapters/electronSystemAdapter';

type Filter = 'all' | 'image' | 'favorite' | ReviewStatus;
type SortOption = 'recent' | 'oldest' | 'name-asc' | 'name-desc' | 'rating' | 'size';
type ViewMode = 'grid' | 'list';

const reviewStatuses: ReviewStatus[] = ['inbox', 'approved', 'archived'];
const statusLabels: Record<ReviewStatus, string> = {
  inbox: '待筛选',
  approved: '已采纳',
  archived: '已归档',
};
const sortLabels: Record<SortOption, string> = {
  recent: '最近导入',
  oldest: '最早导入',
  'name-asc': '名称 A-Z',
  'name-desc': '名称 Z-A',
  rating: '评分最高',
  size: '文件最大',
};

function formatSize(bytes: number) {
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(0)} KB`;
  return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

function formatDimensions(asset: Asset) {
  return asset.width && asset.height ? `${asset.width} × ${asset.height}` : '规格读取中';
}

function parseTags(value: string) {
  return [...new Set(value.split(/[,，]/).map((tag) => tag.trim()).filter(Boolean))];
}

export function App() {
  const [assets, setAssets] = useState<Asset[]>([]);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [selectedIds, setSelectedIds] = useState<string[]>([]);
  const [filter, setFilter] = useState<Filter>('all');
  const [query, setQuery] = useState('');
  const [minRating, setMinRating] = useState(0);
  const [sort, setSort] = useState<SortOption>('recent');
  const [viewMode, setViewMode] = useState<ViewMode>('grid');
  const [notice, setNotice] = useState('');
  const [isImporting, setIsImporting] = useState(false);
  const [isRestoring, setIsRestoring] = useState(true);
  const searchInputRef = useRef<HTMLInputElement>(null);
  const noticeTimerRef = useRef<number | null>(null);
  const isElectron = Boolean(window.devAssetVault);
  const repository = useMemo(() => new ElectronAssetRepository(), []);
  const systemAdapter = useMemo(() => new ElectronSystemAdapter(), []);

  const visibleAssets = useMemo(() => {
    const normalizedQuery = query.trim().toLowerCase();
    const filtered = assets.filter((asset) => {
      const searchable = [asset.name, asset.notes, ...asset.tags].join(' ').toLowerCase();
      const matchesQuery = !normalizedQuery || searchable.includes(normalizedQuery);
      const matchesFilter = filter === 'all'
        || (filter === 'image' && asset.type === 'image')
        || (filter === 'favorite' && asset.favorite)
        || asset.reviewStatus === filter;
      return matchesQuery && matchesFilter && asset.rating >= minRating;
    });

    return [...filtered].sort((a, b) => {
      if (sort === 'oldest') return a.importedAt - b.importedAt;
      if (sort === 'name-asc') return a.name.localeCompare(b.name);
      if (sort === 'name-desc') return b.name.localeCompare(a.name);
      if (sort === 'rating') return b.rating - a.rating || b.importedAt - a.importedAt;
      if (sort === 'size') return b.size - a.size;
      return b.importedAt - a.importedAt;
    });
  }, [assets, filter, minRating, query, sort]);

  const selected = selectedId ? assets.find((asset) => asset.id === selectedId) : undefined;
  const allVisibleSelected = visibleAssets.length > 0 && visibleAssets.every((asset) => selectedIds.includes(asset.id));
  const selectedAssets = assets.filter((asset) => selectedIds.includes(asset.id));
  const currentTitle = filter === 'all' ? '全部资产' : filter === 'image' ? '图片资产' : filter === 'favorite' ? '我的收藏' : statusLabels[filter];

  function showNotice(message: string) {
    if (noticeTimerRef.current) window.clearTimeout(noticeTimerRef.current);
    setNotice(message);
    noticeTimerRef.current = window.setTimeout(() => {
      setNotice('');
      noticeTimerRef.current = null;
    }, 3200);
  }

  useEffect(() => {
    function handleSearchShortcut(event: KeyboardEvent) {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
        event.preventDefault();
        searchInputRef.current?.focus();
      }
    }
    window.addEventListener('keydown', handleSearchShortcut);
    return () => window.removeEventListener('keydown', handleSearchShortcut);
  }, []);

  useEffect(() => {
    let active = true;
    if (!isElectron) {
      setIsRestoring(false);
      showNotice('请通过 Electron 启动 DevAsset Vault');
      return () => { active = false; };
    }
    void repository.loadAssets().then((restored) => {
      if (!active) return;
      if (restored.length) {
        const restoredIds = new Set(restored.map((asset) => asset.id));
        setAssets((current) => [...restored, ...current.filter((asset) => !restoredIds.has(asset.id))]);
        setSelectedId(restored[0].id);
      }
      setIsRestoring(false);
    }).catch(() => {
      if (!active) return;
      setIsRestoring(false);
      showNotice('无法读取本地 SQLite 索引');
    });
    return () => { active = false; };
  }, [isElectron, repository]);

  function updateAsset(id: string, changes: AssetPatch) {
    setAssets((current) => current.map((asset) => asset.id === id ? { ...asset, ...changes } : asset));
    void repository.updateAsset(id, changes).then((persisted) => {
      if (!persisted) showNotice('资产已不存在，当前视图需要刷新');
    }).catch(() => showNotice('保存资产标注失败，请重试'));
  }

  function updateSelected(changes: AssetPatch) {
    if (selected) updateAsset(selected.id, changes);
  }

  async function revealSelected() {
    if (!selected || !isElectron) return;
    try {
      const revealed = await systemAdapter.revealInFileManager(selected.source);
      if (!revealed) showNotice('原始图片已不存在，请检查文件路径');
    } catch {
      showNotice('无法定位原始图片');
    }
  }

  async function importImages() {
    if (!isElectron) {
      showNotice('请通过 Electron 启动 DevAsset Vault');
      return;
    }
    setIsImporting(true);
    try {
      const result = await repository.importImages();
      const imported = result.assets;
      setAssets((current) => [...imported, ...current]);
      if (imported[0]) setSelectedId(imported[0].id);
      if (imported.length) {
        const skippedMessage = result.skipped ? `，跳过 ${result.skipped} 个重复或不支持的文件` : '';
        const failedMessage = result.failed ? `，${result.failed} 个文件读取失败` : '';
        showNotice(`已导入 ${imported.length} 个图片资产${skippedMessage}${failedMessage}`);
      } else if (result.skipped || result.failed) {
        showNotice(`没有新增图片${result.skipped ? `，跳过 ${result.skipped} 个重复或不支持的文件` : ''}${result.failed ? `，${result.failed} 个文件读取失败` : ''}`);
      } else {
        showNotice('没有选择图片文件');
      }
    } catch {
      showNotice('导入失败，请确认文件仍然可读');
    } finally {
      setIsImporting(false);
    }
  }

  function startImport() {
    void importImages();
  }

  function toggleSelected(id: string) {
    setSelectedIds((current) => current.includes(id) ? current.filter((item) => item !== id) : [...current, id]);
  }

  function toggleAllVisible() {
    setSelectedIds((current) => allVisibleSelected
      ? current.filter((id) => !visibleAssets.some((asset) => asset.id === id))
      : [...new Set([...current, ...visibleAssets.map((asset) => asset.id)])]);
  }

  function applyBulkStatus(status: ReviewStatus) {
    selectedAssets.forEach((asset) => updateAsset(asset.id, { reviewStatus: status }));
    showNotice(`已将 ${selectedAssets.length} 个资产标记为${statusLabels[status]}`);
  }

  function toggleBulkFavorite() {
    const shouldFavorite = selectedAssets.some((asset) => !asset.favorite);
    selectedAssets.forEach((asset) => updateAsset(asset.id, { favorite: shouldFavorite }));
    showNotice(shouldFavorite ? '已收藏所选资产' : '已取消所选资产收藏');
  }

  async function deleteSelected() {
    if (!selectedIds.length) return;
    const ids = new Set(selectedIds);
    const previousAssets = assets;
    const previousSelectedId = selectedId;
    setAssets((current) => current.filter((asset) => !ids.has(asset.id)));
    if (selectedId && ids.has(selectedId)) setSelectedId(null);
    setSelectedIds([]);
    try {
      await repository.deleteAssets([...ids]);
      showNotice(`已移除 ${ids.size} 个资产，原始图片仍保留在文件系统`);
    } catch {
      setAssets(previousAssets);
      setSelectedId(previousSelectedId);
      setSelectedIds([...ids]);
      showNotice('移除资产失败，已恢复当前视图');
    }
  }

  function resetFilters() {
    setFilter('all');
    setQuery('');
    setMinRating(0);
  }

  return <div className="app-shell">
    <header className="topbar">
      <div className="brand"><div className="brand-mark">DV</div><div><strong>DevAsset Vault</strong><span>本地素材工作台</span></div></div>
      <div className="search" role="search"><span aria-hidden="true">⌕</span><input ref={searchInputRef} value={query} onChange={(event) => setQuery(event.target.value)} placeholder="搜索文件名、备注或标签" aria-label="搜索资产" />{query && <button type="button" className="clear-search" onClick={() => setQuery('')} aria-label="清除搜索">×</button>}<kbd>⌘ K</kbd></div>
      <button type="button" className="import-button" onClick={startImport} disabled={isImporting || isRestoring}>{isRestoring ? '恢复中…' : isImporting ? '导入中…' : '＋ 导入图片'}</button>
    </header>
    <div className="workspace">
      <aside className="sidebar">
        <div className="side-section"><p className="eyebrow">WORKSPACE</p><button type="button" className={`nav-item ${filter === 'all' ? 'active' : ''}`} onClick={() => setFilter('all')}><span>▦</span> 全部资产 <b>{assets.length}</b></button><button type="button" className={`nav-item ${filter === 'image' ? 'active' : ''}`} onClick={() => setFilter('image')}><span>IMG</span> 图片资产 <b>{assets.filter((asset) => asset.type === 'image').length}</b></button><button type="button" className={`nav-item ${filter === 'favorite' ? 'active' : ''}`} onClick={() => setFilter('favorite')}><span>☆</span> 我的收藏 <b>{assets.filter((asset) => asset.favorite).length}</b></button></div>
        <div className="side-section"><p className="eyebrow">REVIEW</p>{reviewStatuses.map((status) => <button type="button" key={status} className={`nav-item ${filter === status ? 'selected' : ''}`} onClick={() => setFilter(status)}><span className={`status-dot ${status}`} />{statusLabels[status]}<b>{assets.filter((asset) => asset.reviewStatus === status).length}</b></button>)}</div>
        <div className="side-section"><p className="eyebrow">LIBRARY</p><div className="library-label"><span>⌂</span> 本地素材库</div><div className="library-label muted"><span>＋</span> 素材目录管理（即将支持）</div></div>
        <div className="storage-card"><div className="storage-title"><span>本地素材库</span><span>{assets.length} 项</span></div><div className="storage-bar"><i style={{ width: `${Math.min(100, Math.max(12, assets.length * 4))}%` }} /></div><small>SQLite 索引 · 原图保留在文件系统</small></div>
      </aside>
      <main className="main-content">
        <div className="content-head"><div><p className="eyebrow">ASSET LIBRARY</p><h1>{currentTitle}</h1><p className="subtle">{visibleAssets.length} / {assets.length} 个资产</p></div><div className="view-actions"><button type="button" className={`icon-button ${viewMode === 'grid' ? 'active' : ''}`} onClick={() => setViewMode('grid')} aria-label="网格视图">▦</button><button type="button" className={`icon-button ${viewMode === 'list' ? 'active' : ''}`} onClick={() => setViewMode('list')} aria-label="列表视图">☷</button><label className="select-control"><span>排序</span><select value={sort} onChange={(event) => setSort(event.target.value as SortOption)} aria-label="排序方式">{Object.entries(sortLabels).map(([value, label]) => <option key={value} value={value}>{label}</option>)}</select></label></div></div>
        <div className="filter-row"><span className="filter-caption">筛选</span><label className="select-control compact"><span>最低评分</span><select value={minRating} onChange={(event) => setMinRating(Number(event.target.value))} aria-label="最低评分"><option value={0}>全部</option><option value={3}>3 星以上</option><option value={4}>4 星以上</option><option value={5}>5 星</option></select></label>{(query || filter !== 'all' || minRating > 0) && <button type="button" className="reset-button" onClick={resetFilters}>清除筛选</button>}</div>
        {notice && <div className="notice" role="status">{notice}</div>}
        {selectedIds.length > 0 && <div className="bulk-toolbar"><strong>已选 {selectedIds.length} 项</strong><button type="button" onClick={toggleAllVisible}>{allVisibleSelected ? '取消全选' : '全选当前结果'}</button><span className="toolbar-divider" /><span className="toolbar-label">审核</span>{reviewStatuses.map((status) => <button type="button" key={status} onClick={() => applyBulkStatus(status)}>{statusLabels[status]}</button>)}<button type="button" onClick={toggleBulkFavorite}>★ 收藏</button><button type="button" className="danger-button" onClick={deleteSelected}>移除</button><button type="button" className="toolbar-close" onClick={() => setSelectedIds([])} aria-label="清除选择">×</button></div>}
        {visibleAssets.length ? <div className={`asset-grid ${viewMode === 'list' ? 'list-view' : ''}`}>{visibleAssets.map((asset) => <article className={`asset-card ${asset.id === selected?.id ? 'selected' : ''} ${selectedIds.includes(asset.id) ? 'checked' : ''}`} key={asset.id}><label className="selection-checkbox"><input type="checkbox" checked={selectedIds.includes(asset.id)} onChange={() => toggleSelected(asset.id)} aria-label={`选择 ${asset.name}`} /><span /></label><button type="button" className="asset-card-main" onClick={() => setSelectedId(asset.id)}><div className="thumb"><img src={asset.previewUrl} alt="" loading="lazy" /><span className="type-chip">IMG</span>{asset.favorite && <span className="favorite-chip">★</span>}</div><div className="card-meta"><strong title={asset.name}>{asset.name}</strong><span>{formatDimensions(asset)} · {formatSize(asset.size)}</span></div><div className="card-footer"><span className={`review-label ${asset.reviewStatus}`}>{statusLabels[asset.reviewStatus]}</span><span>{asset.rating ? `${'★'.repeat(asset.rating)}` : '未评分'}</span></div></button></article>)}</div> : <div className="empty-state"><div className="empty-icon">{assets.length ? '⌕' : '＋'}</div><h2>{assets.length ? '没有匹配的资产' : '还没有图片资产'}</h2><p>{assets.length ? '调整搜索词或筛选条件后再试。' : '导入本地图片，开始建立你的素材库。'}</p>{assets.length ? <button type="button" className="secondary-button" onClick={resetFilters}>清除筛选</button> : <button type="button" className="import-button" onClick={startImport}>＋ 导入第一张图片</button>}</div>}
      </main>
      <aside className="inspector">{selected ? <><div className="inspector-head"><div><p className="eyebrow">INSPECTOR</p><h2>资产详情</h2></div><button type="button" className="close-button" onClick={() => setSelectedId(null)} aria-label="关闭详情">×</button></div><div className="detail-preview"><img src={selected.previewUrl} alt={selected.name} /></div><div className="detail-title"><div><h3 title={selected.name}>{selected.name}</h3><p>{selected.source}</p></div><button type="button" className={`star-button ${selected.favorite ? 'on' : ''}`} onClick={() => updateSelected({ favorite: !selected.favorite })} aria-label={selected.favorite ? '取消收藏' : '收藏'}>★</button></div><div className="detail-section"><p className="eyebrow">REVIEW STATUS</p><div className="status-buttons">{reviewStatuses.map((status) => <button type="button" key={status} className={selected.reviewStatus === status ? 'chosen' : ''} onClick={() => updateSelected({ reviewStatus: status })}>{statusLabels[status]}</button>)}</div></div><div className="detail-section"><p className="eyebrow">RATING</p><div className="rating-picker">{[1, 2, 3, 4, 5].map((rating) => <button type="button" key={rating} className={rating <= selected.rating ? 'filled' : ''} onClick={() => updateSelected({ rating })} aria-label={`${rating} 星`}>★</button>)}</div></div><div className="detail-section specs"><p className="eyebrow">FILE INFO</p><div><span>尺寸</span><strong>{formatDimensions(selected)}</strong></div><div><span>大小</span><strong>{formatSize(selected.size)}</strong></div><div><span>类型</span><strong>{selected.mimeType.replace('image/', '').toUpperCase()}</strong></div></div><div className="detail-section"><p className="eyebrow">TAGS</p><input className="tag-input" value={selected.tags.join(', ')} onChange={(event) => updateSelected({ tags: parseTags(event.target.value) })} placeholder="输入标签，用逗号分隔" /></div><div className="detail-section"><p className="eyebrow">NOTES</p><textarea value={selected.notes} onChange={(event) => updateSelected({ notes: event.target.value })} placeholder="添加备注…" /></div><button type="button" className="reveal-button" disabled={!isElectron} onClick={() => void revealSelected()}>{isElectron ? '⌁ 在 Finder 中定位' : '⌁ Finder 定位仅限 Electron'}</button></> : <div className="inspector-empty"><div className="empty-icon">◌</div><strong>还没有选中的资产</strong><span>从左侧网格选择一张图片查看详情。</span>{!assets.length && <button type="button" className="secondary-button" onClick={startImport}>导入图片</button>}</div>}</aside>
    </div>
  </div>;
}
