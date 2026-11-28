import { useRef } from 'react';
import type { ReactNode, RefObject } from 'react';
import { Archive, ChevronDown, Download, Ellipsis, Images, LayoutGrid, Library, List, PanelRight, Plus, Search, Settings, Share2, SlidersHorizontal, Star, X } from 'lucide-react';
import type { ImportOptions, ReviewStatus, VaultInfo } from '../domain/assets';
import { MoreButton } from './ActionMenu';
import type { MenuItem, OpenMenu } from './ActionMenu';
import { formatFilters, reviewStatuses, sortLabels, statusLabels } from './asset-view';
import type { Filter, FormatFilter, Notice, SortOption, ViewMode } from './asset-view';
import type { LibraryScope } from './project-view';

export function TopBar({ query, onQuery, searchRef, onImport, onSettings, onImportTarget, busy }: {
  query: string; onQuery(value: string): void; searchRef: RefObject<HTMLInputElement | null>;
  onImport(options?: ImportOptions): void; onSettings(): void; onImportTarget(): void; busy: boolean;
}) {
  const menu = useRef<HTMLDivElement>(null);
  function chooseImport(options: ImportOptions) {
    menu.current?.hidePopover();
    onImport(options);
  }
  return <header className="topbar">
    <div className="brand"><span className="brand-mark"><Images size={15} aria-hidden="true" /></span><strong>AssetCrate</strong></div>
    <div className="search" role="search">
      <Search size={15} aria-hidden="true" />
      <input ref={searchRef} value={query} onChange={(event) => onQuery(event.target.value)}
        placeholder="搜索文件名、标签或备注" aria-label="搜索资产" />
      {query && <button type="button" className="icon-button" onClick={() => { onQuery(''); searchRef.current?.focus(); }}
        aria-label="清除搜索"><X size={13} /></button>}
      <kbd>{/Mac/.test(navigator.platform) ? '⌘' : 'Ctrl'} K</kbd>
    </div>
    <div className="topbar-actions">
      <button type="button" className="icon-button settings-button" disabled={busy} onClick={onSettings} title="设置" aria-label="设置"><Settings size={16} /></button>
      <div className="import-group">
        <button type="button" className="primary-button" disabled={busy} onClick={() => onImport()}><Plus size={14} /> 导入</button>
        <button type="button" className="primary-button import-arrow" disabled={busy} aria-label="导入选项"
          popoverTarget="vault-import-options"><ChevronDown size={13} /></button>
        <div ref={menu} id="vault-import-options" popover="auto" className="import-menu">
          <button type="button" onClick={() => chooseImport({ mode: 'copy' })}>复制入库</button>
          <button type="button" onClick={() => chooseImport({ mode: 'move' })}>移入库</button>
          <button type="button" onClick={() => chooseImport({ folder: true })}>选择文件夹导入…</button>
          <button type="button" onClick={() => { menu.current?.hidePopover(); onImportTarget(); }}>选择归档位置…</button>
        </div>
      </div>
    </div>
  </header>;
}

export function Sidebar({ scope, total, unassignedCount, sharedCount, favoriteCount, onNavigate, projects, vault, onMigrate, busy }: {
  scope: LibraryScope; total: number; unassignedCount: number; sharedCount: number; favoriteCount: number;
  onNavigate(scope: LibraryScope): void;
  projects: ReactNode; vault: VaultInfo | null; onMigrate(): void; busy: boolean;
}) {
  return <aside className="sidebar" aria-label="素材导航">
    <nav className="side-nav" aria-label="素材库与项目">
      <div className="nav-group">
        <p className="section-label">素材库</p>
        <button type="button" className="nav-item" aria-pressed={!scope} onClick={() => onNavigate(null)}>
          <Images size={15} />全部资产<span className="nav-count">{total}</span>
        </button>
        <button type="button" className="nav-item" aria-pressed={scope === 'unassigned'} onClick={() => onNavigate('unassigned')}>
          <Archive size={15} />未归类<span className="nav-count">{unassignedCount}</span>
        </button>
        <button type="button" className="nav-item" aria-pressed={scope === 'shared'} onClick={() => onNavigate('shared')}>
          <Share2 size={15} />共享素材<span className="nav-count">{sharedCount}</span>
        </button>
        <button type="button" className="nav-item" aria-pressed={scope === 'favorites'} onClick={() => onNavigate('favorites')}>
          <Star size={15} />我的收藏<span className="nav-count">{favoriteCount}</span>
        </button>
      </div>
      {projects}
    </nav>
    <footer className="sidebar-footer">
      <div className="vault-status" title={vault?.vaultPath}><strong>{vault?.legacyCount ? '素材库' : '托管库'}</strong><span>{total} 项</span></div>
      {Boolean(vault?.legacyCount) && <button type="button" className="migrate-button" onClick={onMigrate} disabled={busy}>迁入托管库 <span>{vault?.legacyCount}</span></button>}
      <div className="api-status" title={vault?.apiPort ? `http://127.0.0.1:${vault.apiPort}` : '本地 API 当前未运行'}>
        <span className={`status-dot ${vault?.apiPort ? 'approved' : 'archived'}`} aria-hidden="true" />
        {vault?.apiPort ? `本地 API :${vault.apiPort}` : '本地 API 未运行'}
      </div>
    </footer>
  </aside>;
}

export function Toolbar({ title, visible, total, format, minRating, sort, viewMode, filter, onlyFavorites, showFavoriteFilter, tag, tags,
  gridSize, inspectorOpen, onFormat, onRating, onSort, onView, onTag, onFilter, onOnlyFavorites, onGridSize, onInspector, onReset, onAdd, onExport, busy }: {
  title: string; visible: number; total: number; format: FormatFilter; minRating: number; sort: SortOption; viewMode: ViewMode;
  filter: Filter; onlyFavorites: boolean; showFavoriteFilter: boolean; tag: string | null; tags: [string, number][]; gridSize: number; inspectorOpen: boolean; busy: boolean;
  onFormat(value: FormatFilter): void; onRating(value: number): void; onSort(value: SortOption): void;
  onView(value: ViewMode): void; onTag(value: string | null): void; onFilter(value: Filter): void; onOnlyFavorites(value: boolean): void;
  onGridSize(value: number): void; onInspector(): void; onReset(): void; onAdd?: () => void; onExport?: () => void;
}) {
  const filterButton = useRef<HTMLButtonElement>(null);
  const activeFilters = Number(format !== 'all') + Number(minRating > 0) + Number(!!tag)
    + Number(filter !== 'all') + Number(showFavoriteFilter && onlyFavorites);
  return <div className="workspace-toolbar">
    <div className="view-heading"><h1 title={title}>{title}</h1><span title="筛选结果 / 当前位置总数">{visible} / {total}</span></div>
    <div className="toolbar-controls">
      {onAdd && <button type="button" className="canvas-text-action" disabled={busy} onClick={onAdd} title="从素材库添加"><Plus size={14} /><span>从库添加</span></button>}
      {onExport && <button type="button" className="canvas-text-action" disabled={busy || !total} onClick={onExport} title="导出项目或分类"><Download size={14} /><span>导出</span></button>}
      <button ref={filterButton} type="button" className="icon-button filter-button" aria-label="筛选与排序" title="筛选与排序" popoverTarget="asset-filters">
        <SlidersHorizontal size={16} />{activeFilters > 0 && <span className="filter-count">{activeFilters}</span>}
      </button>
      <div id="asset-filters" className="filter-popover" popover="auto" onBeforeToggle={(event) => {
        if (event.newState !== 'open') return;
        const rect = filterButton.current?.getBoundingClientRect();
        if (!rect) return;
        event.currentTarget.style.left = `${Math.max(8, Math.min(rect.right - 228, innerWidth - 236))}px`;
        event.currentTarget.style.top = `${rect.bottom + 8}px`;
      }}>
        <label>审核状态<select aria-label="审核状态筛选" value={filter} onChange={(event) => onFilter(event.target.value as Filter)}>
          <option value="all">全部状态</option>
          {reviewStatuses.map((status) => <option key={status} value={status}>{statusLabels[status]}</option>)}
        </select></label>
        {showFavoriteFilter && <label className="filter-checkbox">
          <input type="checkbox" checked={onlyFavorites} onChange={(event) => onOnlyFavorites(event.target.checked)} />仅看收藏
        </label>}
        <label>标签<select value={tag ?? ''} onChange={(event) => onTag(event.target.value || null)}>
          <option value="">全部标签</option>
          {tag && !tags.some(([value]) => value === tag) && <option value={tag}>{tag}</option>}
          {tags.map(([value, count]) => <option key={value} value={value}>{value}（{count}）</option>)}
        </select></label>
        <label>文件格式<select aria-label="文件格式" value={format} onChange={(event) => onFormat(event.target.value as FormatFilter)}>
          {Object.entries(formatFilters).map(([value, label]) => <option key={value} value={value}>{value === 'all' ? '全部格式' : label}</option>)}
        </select></label>
        <label>最低评分<select aria-label="最低评分" value={minRating} onChange={(event) => onRating(Number(event.target.value))}>
          <option value={0}>不限</option>{[1, 2, 3, 4, 5].map((rating) => <option key={rating} value={rating}>{rating} 星以上</option>)}
        </select></label>
        <label>排序<select aria-label="排序方式" value={sort} onChange={(event) => onSort(event.target.value as SortOption)}>
          {Object.entries(sortLabels).map(([value, label]) => <option key={value} value={value}>{label}</option>)}
        </select></label>
        <button type="button" onClick={onReset}>清除筛选</button>
      </div>
      {viewMode === 'grid' && <input className="grid-size" type="range" min={105} max={310} step={5}
        aria-label="缩略图大小" title="缩略图大小" value={gridSize} onChange={(event) => onGridSize(Number(event.target.value))} />}
      <div className="view-toggle" aria-label="显示方式">
        <button type="button" className="icon-button" aria-pressed={viewMode === 'grid'} aria-label="网格视图" title="网格视图" onClick={() => onView('grid')}><LayoutGrid size={14} /></button>
        <button type="button" className="icon-button" aria-pressed={viewMode === 'list'} aria-label="列表视图" title="列表视图" onClick={() => onView('list')}><List size={15} /></button>
      </div>
      <button type="button" className="icon-button" aria-pressed={inspectorOpen} aria-label="切换详情栏" title="切换详情栏" onClick={onInspector}><PanelRight size={16} /></button>
    </div>
  </div>;
}

export function BulkToolbar({ count, favorite, busy, onReview, onFavorite, onAssign, onExport, onClear, more, openMenu }: {
  count: number; favorite: boolean; busy: boolean;
  onReview(status: ReviewStatus): void; onFavorite(): void; onAssign?: () => void;
  onExport(): void; onClear(): void; more: MenuItem[]; openMenu: OpenMenu;
}) {
  return <div className="floating-bulk" aria-label="批量操作">
    <strong>已选 {count} 项</strong>
    {onAssign && <button type="button" disabled={busy} onClick={onAssign}><Library size={14} />归类</button>}
    <button type="button" disabled={busy} onClick={onFavorite}><Star size={14} />{favorite ? '取消收藏' : '收藏'}</button>
    <select aria-label="批量审核" disabled={busy} value="" onChange={(event) => onReview(event.target.value as ReviewStatus)}>
      <option value="" disabled>审核</option>
      {reviewStatuses.map((status) => <option key={status} value={status}>{statusLabels[status]}</option>)}
    </select>
    <button type="button" disabled={busy} onClick={onExport}><Download size={14} />导出</button>
    {busy ? <button type="button" className="icon-button" aria-label="更多批量操作" disabled><Ellipsis size={16} /></button>
      : <MoreButton label="更多批量操作" items={more} open={openMenu} />}
    <button type="button" className="icon-button" onClick={onClear} aria-label="取消选择"><X size={15} /></button>
  </div>;
}

export function ToastBanner({ notice, onClose }: { notice: Notice; onClose(): void }) {
  return <div className={`toast toast-${notice.tone}`}>
    <div role={notice.tone === 'error' ? 'alert' : 'status'}>
      <strong>{notice.text}</strong>
      {notice.error?.actionHint && <p>{notice.error.actionHint}</p>}
      {notice.error?.detail && <details><summary>详情</summary><span>{notice.error.detail}</span></details>}
      {notice.action && <button type="button" className="toast-action" onClick={notice.action.onClick}>{notice.action.label}</button>}
    </div>
    <button type="button" className="icon-button" onClick={onClose} aria-label="关闭通知"><X size={14} /></button>
  </div>;
}
