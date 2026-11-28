import { useLayoutEffect, useRef, useState } from 'react';
import type { KeyboardEvent, MouseEvent } from 'react';
import { GripVertical, Image, Plus, Search, Share2, Star } from 'lucide-react';
import type { Asset } from '../domain/assets';
import { MoreButton } from './ActionMenu';
import type { MenuItem, OpenMenu } from './ActionMenu';
import { formatDimensions, formatSize, formatType, statusLabels } from './asset-view';
import type { ViewMode } from './asset-view';
import { assetDragType } from './project-view';
import { useMarquee } from './useMarquee';
import { useVirtualAssetGrid } from './useVirtualAssetGrid';

function cardControls(card: HTMLElement) {
  return Array.from(card.querySelectorAll<HTMLElement>('button:not(:disabled), input:not(:disabled)'));
}

export function AssetImage({ asset, lazy = false }: { asset: Asset; lazy?: boolean }) {
  return asset.previewUrl ? <img src={asset.previewUrl} alt="" draggable={false} decoding="async" loading={lazy ? 'lazy' : undefined} />
    : <Image className="image-placeholder" size={29} aria-hidden="true" />;
}

export function AssetGrid({ assets, total, selectedId, checkedIds, viewMode, loading, onSelect, onCheck, onPreview, onDrag, onImport, onReset,
  onAdd, disabled, projectScope, gridSize, memberships, onMarquee, onClearSelection, menuItems, openMenu }: {
  assets: Asset[]; total: number; selectedId: string | null; checkedIds: Set<string>; viewMode: ViewMode; loading: boolean;
  onSelect(id: string, event: MouseEvent<HTMLElement>): void;
  onCheck(id: string, event: MouseEvent<HTMLElement>): void;
  onPreview(id: string): void; onDrag(id: string): void; onImport(): void; onReset(): void; onAdd?: () => void;
  disabled: boolean; projectScope: boolean; gridSize: number; memberships: Map<string, number>;
  onMarquee(ids: string[], previous: Set<string>): void;
  onClearSelection(): void;
  menuItems(asset: Asset): MenuItem[]; openMenu: OpenMenu;
}) {
  const grid = useVirtualAssetGrid(assets.length, viewMode === 'list', gridSize);
  const marquee = useMarquee(checkedIds, (area) => grid.intersectingIndices(area).map((index) => assets[index].id),
    onMarquee, onClearSelection);
  const [focusedId, setFocusedId] = useState<string>();
  const [draggedId, setDraggedId] = useState<string>();
  const pendingFocus = useRef<{ id: string; reverse: boolean } | null>(null);
  const pinnedIndices = new Set([focusedId, draggedId].flatMap((id) => {
    if (!id) return [];
    const index = assets.findIndex((asset) => asset.id === id);
    return index >= 0 && (index < grid.firstIndex || index >= grid.endIndex) ? [index] : [];
  }));
  const mountedIndices = [
    ...Array.from({ length: Math.max(0, grid.endIndex - grid.firstIndex) }, (_, index) => index + grid.firstIndex),
    ...pinnedIndices,
  ].sort((a, b) => a - b);

  function continueTabbing(event: KeyboardEvent<HTMLDivElement>) {
    if (event.key !== 'Tab' || event.defaultPrevented || event.altKey || event.metaKey || event.ctrlKey
        || !(event.target instanceof HTMLElement)) return;
    const card = event.target.closest<HTMLElement>('article[data-asset-id]');
    if (!card) return;
    const controls = cardControls(card);
    if (event.target !== controls.at(event.shiftKey ? 0 : -1)) return;
    const index = assets.findIndex((asset) => asset.id === card.dataset.assetId) + (event.shiftKey ? -1 : 1);
    if (!assets[index] || mountedIndices.includes(index)) return;
    event.preventDefault();
    pendingFocus.current = { id: assets[index].id, reverse: event.shiftKey };
    grid.reveal(index);
  }

  useLayoutEffect(() => {
    const target = pendingFocus.current;
    if (!target) return;
    const card = grid.gridRef.current?.querySelector<HTMLElement>(`[data-asset-id="${CSS.escape(target.id)}"]`);
    if (!card) return;
    pendingFocus.current = null;
    cardControls(card).at(target.reverse ? -1 : 0)?.focus();
  });

  return <div ref={grid.viewportRef} className={`results-scroll ${checkedIds.size ? 'has-bulk' : ''}`} aria-label="素材列表" aria-busy={loading}
    onScroll={(event) => { grid.scroll(); marquee.scroll(event.currentTarget); }}
    onKeyDown={continueTabbing}
    onPointerDown={marquee.start} onPointerMove={marquee.move} onPointerUp={marquee.end} onPointerCancel={marquee.end} onLostPointerCapture={marquee.end}>
    {assets.length > 0 ? <div ref={grid.gridRef} className={`asset-grid ${viewMode === 'list' ? 'list-view' : ''}`} style={{ height: grid.height }}>
      {mountedIndices.map((index) => {
        const asset = assets[index];
        const count = memberships.get(asset.id) ?? 0;
        const menu = disabled ? [] : menuItems(asset);
        const details = [asset.name, formatDimensions(asset), formatSize(asset.size), formatType(asset)].join(' · ');
        return <article key={asset.id} data-asset-id={asset.id} style={grid.cardStyle(index)}
          onFocus={() => setFocusedId(asset.id)}
          onBlur={(event) => { if (!event.currentTarget.contains(event.relatedTarget)) setFocusedId(undefined); }}
          onDragEnd={() => setDraggedId(undefined)}
          onContextMenu={(event) => openMenu(event, menu)}
          className={`asset-card ${asset.id === selectedId ? 'selected' : ''} ${checkedIds.has(asset.id) ? 'checked' : ''}`}>
          <label className={`selection-checkbox ${checkedIds.size ? 'is-visible' : ''}`}>
            <input type="checkbox" checked={checkedIds.has(asset.id)} aria-label={`选择 ${asset.name}`}
              onClick={(event) => onCheck(asset.id, event)} onChange={() => {}} />
          </label>
          <button type="button" className="asset-card-main" draggable={!disabled}
            aria-pressed={asset.id === selectedId} title={details} onClick={(event) => onSelect(asset.id, event)}
            onDoubleClick={() => onPreview(asset.id)}
            onDragStart={(event) => {
              if (event.altKey && asset.fileStatus === 'ok') {
                event.preventDefault();
                onDrag(asset.id);
                return;
              }
              setDraggedId(asset.id);
              const ids = checkedIds.has(asset.id) ? [...checkedIds] : [asset.id];
              event.dataTransfer.setData(assetDragType, JSON.stringify(ids));
              event.dataTransfer.effectAllowed = 'copy';
            }}>
            <span className="thumb checkerboard-bg">
              <AssetImage asset={asset} lazy />
              <span className="card-badges">
                {asset.favorite && <span className="favorite-chip" title="已收藏"><Star size={11} fill="currentColor" /></span>}
                {(asset.shared || count > 1) && <span className="shared-chip" title={asset.shared ? '共享素材' : `在 ${count} 个项目中使用`}>
                  <Share2 size={11} />{count > 1 ? `${count} 项目` : '共享'}
                </span>}
              </span>
            </span>
            <span className="card-meta">
              <strong>{asset.name}</strong>
              <span className={`status-dot ${asset.fileStatus === 'missing' ? 'missing' : asset.reviewStatus}`}
                title={asset.fileStatus === 'missing' ? '原图缺失' : statusLabels[asset.reviewStatus]} />
            </span>
            {viewMode === 'list' && <span className="list-fields">
              <span>{formatDimensions(asset)}</span><span>{formatSize(asset.size)}</span><span>{formatType(asset)}</span>
              <span className="list-tags" title={asset.tags.join('、')}>{asset.tags.join('、') || '—'}</span>
            </span>}
          </button>
          {!!menu.length && <MoreButton label={`${asset.name}的更多操作`} items={menu} open={openMenu} className="card-more" />}
          {!disabled && asset.fileStatus === 'ok' && <button type="button" className="icon-button native-drag-handle" draggable
            aria-label={`拖出 ${asset.name}`} title="拖到 Finder 或编辑器（也可按住 Alt 拖动卡片）"
            onDragStart={(event) => { event.preventDefault(); onDrag(asset.id); }}><GripVertical size={15} /></button>}
        </article>;
      })}
    </div> : <div className="empty-state">
      <span aria-hidden="true">{total ? <Search size={25} /> : <Image size={25} />}</span>
      <h2>{loading ? '正在读取素材库' : total ? '没有匹配的素材' : projectScope ? '这里还没有素材' : '还没有图片素材'}</h2>
      {!loading && <div className="empty-actions">
        {onAdd && !total && <button type="button" className="primary-button" disabled={disabled} onClick={onAdd}><Plus size={14} />从素材库添加</button>}
        <button type="button" className={total || onAdd ? '' : 'primary-button'} disabled={disabled && !total} onClick={total ? onReset : onImport}>
          {total ? '清除筛选' : '导入图片'}
        </button>
      </div>}
    </div>}
    {marquee.rectangle && <div className="marquee-rectangle" aria-hidden="true" style={{
      left: marquee.rectangle.x, top: marquee.rectangle.y, width: marquee.rectangle.width, height: marquee.rectangle.height,
    }} />}
  </div>;
}
