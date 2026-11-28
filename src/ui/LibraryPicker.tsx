import { useState } from 'react';
import type { Asset } from '../domain/assets';
import { AssetImage } from './AssetGrid';
import { sortedAssets } from './asset-view';

export function LibraryPicker({ assets, assigned, selected, onSelect }: {
  assets: Asset[]; assigned: Set<string>; selected: Set<string>; onSelect(ids: Set<string>): void;
}) {
  const [scope, setScope] = useState('unassigned');
  const [tag, setTag] = useState('');
  const [query, setQuery] = useState('');
  const tags = [...new Set(assets.flatMap((asset) => asset.tags))].sort((a, b) => a.localeCompare(b));
  const term = query.trim().toLowerCase();
  const visible = sortedAssets(assets.filter((asset) => (scope === 'all' || (scope === 'shared' ? asset.shared : !assigned.has(asset.id)))
    && (!tag || asset.tags.includes(tag)) && (!term || [asset.name, ...asset.tags].join(' ').toLowerCase().includes(term))), 'recent');
  const all = visible.length > 0 && visible.every((asset) => selected.has(asset.id));

  function toggle(ids: string[], checked: boolean) {
    const next = new Set(selected);
    for (const id of ids) {
      if (checked) next.add(id);
      else next.delete(id);
    }
    onSelect(next);
  }

  return <>
    <input aria-label="搜索库内素材" placeholder="搜索文件名或标签" autoFocus value={query} onChange={(event) => setQuery(event.target.value)} />
    <div className="picker-filters">
      <select aria-label="素材范围" value={scope} onChange={(event) => setScope(event.target.value)}>
        <option value="unassigned">未归类</option><option value="all">全部资产</option><option value="shared">共享素材</option>
      </select>
      <select aria-label="素材标签" value={tag} onChange={(event) => setTag(event.target.value)}>
        <option value="">全部标签</option>
        {tags.map((item) => <option key={item}>{item}</option>)}
      </select>
    </div>
    <div className="picker-summary">
      <label className="project-checkbox"><input type="checkbox" checked={all} disabled={!visible.length}
        onChange={(event) => toggle(visible.map((asset) => asset.id), event.target.checked)} />选择当前结果</label>
      <span>已选 {selected.size} 项</span>
    </div>
    {visible.length ? <div className="picker-results" aria-label="可添加的素材">
      {visible.map((asset) => <label key={asset.id} className="picker-item">
        <input type="checkbox" checked={selected.has(asset.id)} onChange={(event) => toggle([asset.id], event.target.checked)} />
        <span className="picker-thumb checkerboard-bg"><AssetImage asset={asset} lazy /></span>
        <span className="picker-name" title={asset.name}>{asset.name}</span>
        {asset.shared && <span className="picker-shared">共享</span>}
      </label>)}
    </div> : <p className="picker-empty">{scope === 'unassigned' && !term && !tag ? '没有未归类素材，可切换到「全部资产」。' : '没有匹配的素材。'}</p>}
  </>;
}
