import { useState } from 'react';
import { Copy, Download, Ellipsis, Image, Maximize2, Plus, Share2, Star, X } from 'lucide-react';
import type { ProjectTarget } from '../domain/projects';
import { MoreButton } from './ActionMenu';
import type { MenuItem, OpenMenu } from './ActionMenu';
import type { Asset, AssetPatch } from '../domain/assets';
import { AssetImage } from './AssetGrid';
import { formatDimensions, formatSize, formatType, reviewStatuses, statusLabels } from './asset-view';

export type FileAction = 'copyAssetImage' | 'copyAssetPath' | 'revealInFileManager';

function TagEditor({ tags, onChange }: { tags: string[]; onChange(tags: string[]): void }) {
  const [draft, setDraft] = useState('');
  function addTags(value: string) {
    const next = [...new Set([...tags, ...value.split(/[,，]/).map((tag) => tag.trim()).filter(Boolean)])];
    if (next.length !== tags.length) onChange(next);
    setDraft('');
  }

  return <div className="tags-editor">
    {tags.map((tag) => <span className="tag-chip" key={tag}>{tag}
      <button type="button" aria-label={`移除标签 ${tag}`} onClick={() => onChange(tags.filter((item) => item !== tag))}><X size={12} /></button>
    </span>)}
    <input aria-label="添加标签" placeholder="添加标签…" value={draft} onChange={(event) => setDraft(event.target.value)}
      onKeyDown={(event) => {
        if (event.nativeEvent.isComposing || !['Enter', ',', '，'].includes(event.key)) return;
        event.preventDefault();
        addTags(draft);
      }}
      onBlur={() => { if (draft.trim()) addTags(draft); }} />
  </div>;
}

function NotesEditor({ notes, onSave }: { notes: string; onSave(notes: string): void }) {
  const [draft, setDraft] = useState(notes);
  return <textarea aria-label="备注" className="notes-input" placeholder="添加备注…" rows={2} value={draft}
    onChange={(event) => setDraft(event.target.value)} onBlur={() => { if (draft !== notes) onSave(draft); }} />;
}

export type InspectorMembership = ProjectTarget & { path: string; archived: boolean };

export function Inspector({ asset, busy, memberships, onAssign, onNavigate, onDetach, onClose, onPreview, onUpdate, onCopy, onExport, more, openMenu }: {
  asset?: Asset;
  busy: boolean;
  memberships: InspectorMembership[];
  onAssign?: () => void;
  onNavigate(target: ProjectTarget): void;
  onDetach(projectId: string, id: string): void;
  onClose(): void;
  onPreview(id: string): void;
  onUpdate(id: string, changes: AssetPatch): void;
  onCopy(id: string): void;
  onExport(ids: string[]): void;
  more: MenuItem[];
  openMenu: OpenMenu;
}) {
  if (!asset) return <aside className="inspector inspector-empty" aria-label="素材详情">
    <Image size={26} aria-hidden="true" /><p>选择素材查看详情</p>
  </aside>;

  const available = asset.fileStatus === 'ok';
  const visiblePath = asset.libraryPath ?? asset.name;
  return <aside className="inspector" aria-label="素材详情">
    <header className="inspector-header">
      <div className="inspector-heading"><p className="section-label">素材详情</p>
        <button type="button" className="icon-button" onClick={onClose} aria-label="关闭详情"><X size={15} /></button>
      </div>
      <button type="button" className="detail-preview checkerboard-bg" onClick={() => onPreview(asset.id)} aria-label="打开快速预览">
        <AssetImage asset={asset} />
        <span className="preview-zoom-icon" aria-hidden="true"><Maximize2 size={14} /></span>
      </button>
      <div className="detail-title">
        <h2 title={asset.name}>{asset.name}</h2>
        <button type="button" className="star-button" aria-label="收藏素材" aria-pressed={asset.favorite}
          onClick={() => onUpdate(asset.id, { favorite: !asset.favorite })}><Star size={15} /></button>
      </div>
      <div className="detail-path">
        <span title={asset.source}>{visiblePath}</span>
      </div>
    </header>
    <div className="inspector-body">
      {asset.originalSourcePath && <p className="source-path" title={asset.originalSourcePath}>
        来源 · {asset.originalSourcePath}
      </p>}
      {!available && <p className="missing-label">{asset.storageMode === 'legacy_external' ? '原图缺失，可在 Finder 操作中重新关联。' : '托管文件缺失。'}</p>}
      <div className="metadata" aria-label="文件规格">
        <span>{formatDimensions(asset)}</span><span>{formatSize(asset.size)}</span><span>{formatType(asset)}</span>
      </div>
      <section className="detail-section project-memberships" aria-label="所属项目">
        <div className="membership-heading"><p className="section-label">所属项目</p>
          {onAssign && <button className="icon-button" type="button" disabled={busy} onClick={onAssign}
            aria-label="添加项目归属" title="添加项目归属"><Plus size={15} /></button>}
        </div>
        {memberships.length ? <ul>{memberships.map((membership) => <li key={membership.projectId}>
          <button type="button" className="membership-link" title={membership.path} onClick={() => onNavigate(membership)}>{membership.path}</button>
          {!membership.archived && <button type="button" className="membership-remove" disabled={busy}
            aria-label={`解除 ${membership.path} 的归属`} onClick={() => onDetach(membership.projectId, asset.id)}><X size={12} /></button>}
        </li>)}</ul> : <p className="unassigned-label">未归类</p>}
        <button type="button" className="share-toggle" disabled={busy} aria-pressed={asset.shared}
          onClick={() => onUpdate(asset.id, { shared: !asset.shared })}><Share2 size={13} />{asset.shared ? '已加入共享素材' : '加入共享素材'}</button>
      </section>
      <section className="detail-section" aria-label="审核状态">
        <p className="section-label">审核状态</p>
        <div className="status-buttons">
          {reviewStatuses.map((status) => <button type="button" className={status} key={status}
            aria-pressed={asset.reviewStatus === status} onClick={() => onUpdate(asset.id, { reviewStatus: status })}>
            {statusLabels[status]}
          </button>)}
        </div>
      </section>
      <section className="detail-section" aria-label="评分">
        <p className="section-label">评分</p>
        <div className="rating-picker">
          {[1, 2, 3, 4, 5].map((rating) => <button type="button" key={rating} aria-label={`${rating} 星`}
            aria-pressed={rating === asset.rating} className={rating <= asset.rating ? 'filled' : ''}
            onClick={() => onUpdate(asset.id, { rating: rating === asset.rating ? 0 : rating })}><Star size={15} /></button>)}
        </div>
      </section>
      <section className="detail-section" aria-label="标签">
        <p className="section-label">标签</p>
        <TagEditor key={asset.id} tags={asset.tags} onChange={(tags) => onUpdate(asset.id, { tags })} />
      </section>
      <section className="detail-section" aria-label="素材备注">
        <p className="section-label">备注</p>
        <NotesEditor key={asset.id} notes={asset.notes} onSave={(notes) => onUpdate(asset.id, { notes })} />
      </section>
    </div>
    <footer className="inspector-footer">
      <button type="button" className="primary-button" disabled={busy || !available} onClick={() => onExport([asset.id])}><Download size={14} />导出…</button>
      <button type="button" disabled={busy || !available} onClick={() => onCopy(asset.id)}><Copy size={14} />复制图片</button>
      {busy ? <button type="button" aria-label="更多素材操作" disabled><Ellipsis size={16} /></button>
        : <MoreButton label="更多素材操作" items={more} open={openMenu} />}
    </footer>
  </aside>;
}
