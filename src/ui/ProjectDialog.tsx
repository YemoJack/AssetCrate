import { useEffect, useRef, useState } from 'react';
import type { Asset, ImportOptions } from '../domain/assets';
import type { Project, ProjectCategory, ProjectCommand, ProjectExportScope, ProjectLibrary, ProjectTarget } from '../domain/projects';
import { categoryPath, descendants } from './project-view';
import { LibraryPicker } from './LibraryPicker';
import { ToastBanner } from './WorkspaceControls';
import type { Notice } from './asset-view';

export type ProjectDialogState =
  | { type: 'project'; project?: Project }
  | { type: 'category'; project: Project; category?: ProjectCategory; parentId: string | null }
  | { type: 'assign'; ids: string[]; target: ProjectTarget | null }
  | { type: 'import'; target: ProjectTarget | null }
  | { type: 'library'; target: ProjectTarget }
  | { type: 'export'; scope: ProjectExportScope }
  | { type: 'deleteAssets'; ids: string[]; title: string; text: string }
  | { type: 'confirm'; title: string; text: string; command: ProjectCommand };

export function ProjectDialog({ state, library, assets, assigned, busy, notice, onClose, onCommand, onImport, onExport, onDelete, onDismissNotice }: {
  state: ProjectDialogState;
  library: ProjectLibrary;
  assets: Asset[];
  assigned: Set<string>;
  busy: boolean;
  notice: Notice | null;
  onClose(): void;
  onCommand(command: ProjectCommand): void;
  onImport(options: ImportOptions): void;
  onExport(scope: ProjectExportScope): void;
  onDelete(ids: string[]): void;
  onDismissNotice(): void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [name, setName] = useState(state.type === 'project' ? state.project?.name ?? '' : state.type === 'category' ? state.category?.name ?? '' : '');
  const [defaults, setDefaults] = useState(false);
  const [projectId, setProjectId] = useState(state.type === 'import' ? state.target?.projectId ?? '' : '');
  const [categoryId, setCategoryId] = useState(state.type === 'category' ? state.parentId ?? ''
    : state.type === 'import' ? state.target?.categoryId ?? '' : '');
  const [targets, setTargets] = useState<Map<string, string | null>>(() => {
    const initial = new Map<string, string | null>();
    if (state.type === 'assign' && state.target) {
      const target = state.target;
      const selectedAssets = new Set(state.ids);
      if (!library.memberships.some((member) => member.projectId === target.projectId && selectedAssets.has(member.assetId))) {
        initial.set(target.projectId, target.categoryId);
      }
    }
    return initial;
  });
  const [picked, setPicked] = useState<Set<string>>(() => new Set());
  const [includeShared, setIncludeShared] = useState(true);
  const [mode, setMode] = useState('copy');
  const [folder, setFolder] = useState(false);
  const destinationPicker = state.type === 'import';
  const destructive = state.type === 'confirm' || state.type === 'deleteAssets';
  const named = state.type === 'project' || state.type === 'category';
  const targetProject = state.type === 'category' ? state.project.id : projectId;
  const invalidParents = state.type === 'category' && state.category ? descendants(library.categories, state.category.id) : null;
  const scope = state.type === 'library' ? state.target : state.type === 'export' ? state.scope : null;
  const destination = scope ? [library.projects.find((project) => project.id === scope.projectId)?.name,
    scope.categoryId === null ? '项目内未分类' : categoryPath(library.categories, scope.categoryId)].filter(Boolean).join(' / ') : '';
  const activeProjects = library.projects.filter((project) => !project.archived);
  function categoryOptions(id: string) {
    return library.categories.filter((category) => category.projectId === id && !invalidParents?.has(category.id))
      .map((category) => ({ id: category.id, label: categoryPath(library.categories, category.id) }))
      .sort((left, right) => left.label.localeCompare(right.label));
  }

  const existingByProject = new Map<string, { defaultCategoryId: string | null; label: string }>();
  if (state.type === 'assign') {
    const selectedIds = new Set(state.ids);
    for (const project of activeProjects) {
      const members = library.memberships.filter((member) => member.projectId === project.id && selectedIds.has(member.assetId));
      if (!members.length) continue;
      const categoryIds = new Set(members.map((member) => member.categoryId));
      const uniformCategoryId = categoryIds.size === 1 ? members[0].categoryId : null;
      const categoryLabel = uniformCategoryId ? (categoryPath(library.categories, uniformCategoryId) || '项目内未分类') : '项目内未分类';
      const label = members.length < state.ids.length
        ? `已有 ${members.length} 项`
        : categoryIds.size > 1 ? '当前：多个分类' : `当前：${categoryLabel}`;
      existingByProject.set(project.id, { defaultCategoryId: uniformCategoryId, label });
    }
  }

  function updateTarget(id: string, category: string | null | undefined) {
    setTargets((current) => {
      const next = new Map(current);
      if (category === undefined) next.delete(id);
      else next.set(id, category);
      return next;
    });
  }

  useEffect(() => {
    if (!dialog.current?.open) dialog.current?.showModal();
  }, []);

  function submit() {
    switch (state.type) {
      case 'project':
        onCommand(state.project ? { type: 'renameProject', projectId: state.project.id, name }
          : { type: 'createProject', name, withDefaults: defaults });
        break;
      case 'category':
        onCommand(state.category ? { type: 'editCategory', projectId: state.project.id, categoryId: state.category.id, parentId: categoryId || null, name }
          : { type: 'createCategory', projectId: state.project.id, parentId: categoryId || null, name });
        break;
      case 'assign':
        onCommand({ type: 'assignMultipleAssets', assetIds: state.ids,
          targets: [...targets].map(([id, category]) => ({ projectId: id, categoryId: category })) });
        break;
      case 'import':
        onImport({ mode: mode === 'move' ? 'move' : 'copy', folder, target: projectId ? { projectId, categoryId: categoryId || null } : null });
        break;
      case 'library':
        onCommand({ type: 'assignAssets', assetIds: [...picked], ...state.target });
        break;
      case 'export':
        onExport({ ...state.scope, includeShared });
        break;
      case 'deleteAssets':
        onDelete(state.ids);
        break;
      case 'confirm':
        onCommand(state.command);
        break;
    }
  }

  const title = state.type === 'project' ? (state.project ? '重命名项目' : '新建项目')
    : state.type === 'category' ? (state.category ? '编辑分类' : '新建分类')
    : state.type === 'assign' ? `整理 ${state.ids.length} 项素材`
    : state.type === 'import' ? '选择导入位置' : state.type === 'library' ? '从素材库添加'
    : state.type === 'export' ? '导出项目素材' : state.title;
  return <dialog ref={dialog} className={`vault-settings project-dialog ${state.type === 'library' ? 'library-dialog' : ''}`} aria-labelledby="project-dialog-title"
    onClose={onClose} onCancel={(event) => { if (busy) event.preventDefault(); }}>
    <form onSubmit={(event) => { event.preventDefault(); submit(); }}>
      <header className="vault-settings-header"><h2 id="project-dialog-title">{title}</h2></header>
      <div className="vault-settings-content">
        {destination && <p className="dialog-destination">{destination}</p>}
        {named && <label>名称<input value={name} required maxLength={80} autoFocus onChange={(event) => setName(event.target.value)} /></label>}
        {state.type === 'project' && !state.project && <label className="project-checkbox">
          <input type="checkbox" checked={defaults} onChange={(event) => setDefaults(event.target.checked)} />添加「角色、场景、UI、参考」分类
        </label>}
        {destinationPicker && <label>项目
          <select autoFocus value={projectId} onChange={(event) => { setProjectId(event.target.value); setCategoryId(''); }}>
            <option value="">全库 · 未归类</option>
            {activeProjects.map((project) => <option value={project.id} key={project.id}>{project.name}</option>)}
          </select>
        </label>}
        {(state.type === 'category' || (destinationPicker && projectId)) && <label>{state.type === 'category' ? '上级分类' : '分类'}
          <select value={categoryId} onChange={(event) => setCategoryId(event.target.value)}>
            <option value="">{state.type === 'category' ? '项目根目录' : '项目内未分类'}</option>
            {categoryOptions(targetProject).map((category) => <option value={category.id} key={category.id}>{category.label}</option>)}
          </select>
        </label>}
        {state.type === 'assign' && <>
          <div className="assignment-list" aria-label="目标项目">
            {activeProjects.map((project) => {
              const existing = existingByProject.get(project.id);
              const checked = targets.has(project.id);
              return <div className="assignment-row" key={project.id}>
                <label className="project-checkbox"><input type="checkbox" checked={checked}
                  onChange={(event) => updateTarget(project.id, event.target.checked ? (existing?.defaultCategoryId ?? null) : undefined)} />{project.name}</label>
                {checked ? <select aria-label={`${project.name}的分类`} value={targets.get(project.id) ?? ''}
                  onChange={(event) => updateTarget(project.id, event.target.value || null)}>
                  <option value="">项目内未分类</option>
                  {categoryOptions(project.id).map((category) => <option value={category.id} key={category.id}>{category.label}</option>)}
                </select> : existing && <span className="assignment-existing" title={existing.label}>{existing.label}</span>}
              </div>;
            })}
          </div>
          <p>素材在每个项目中可有一个分类。勾选已有归属的项目时默认保留原分类，可按需调整。</p>
        </>}
        {state.type === 'library' && <>
          <LibraryPicker assets={assets} assigned={assigned} selected={picked} onSelect={setPicked} />
          {library.memberships.some((member) => picked.has(member.assetId) && member.projectId === state.target.projectId
            && member.categoryId !== state.target.categoryId) && <p>已加入此项目的选中素材将移到当前分类。</p>}
        </>}
        {state.type === 'export' && <label className="project-checkbox">
          <input type="checkbox" checked={includeShared} onChange={(event) => setIncludeShared(event.target.checked)} />一并导出项目引用的共享素材
        </label>}
        {state.type === 'import' && <>
          <label>导入方式<select value={mode} onChange={(event) => setMode(event.target.value)}>
            <option value="copy">复制入库</option><option value="move">移入托管库</option>
          </select></label>
          <label className="project-checkbox"><input type="checkbox" checked={folder} onChange={(event) => setFolder(event.target.checked)} />选择文件夹导入</label>
        </>}
        {(state.type === 'confirm' || state.type === 'deleteAssets') && <p className="confirm-text">{state.text}</p>}
      </div>
      {notice && <ToastBanner notice={notice} onClose={onDismissNotice} />}
      <footer className="vault-settings-actions">
        <button type="button" autoFocus={destructive} disabled={busy} onClick={() => dialog.current?.close()}>取消</button>
        <button type="submit" className={destructive ? 'danger-button' : 'primary-button'}
          disabled={busy || (named && !name.trim()) || (state.type === 'assign' && !targets.size) || (state.type === 'library' && !picked.size)}>
          {state.type === 'import' ? '继续选择文件…' : destructive ? '确认删除' : state.type === 'library' ? '添加所选素材'
            : state.type === 'export' ? '选择导出目录…' : state.type === 'assign' ? '更新归属' : '保存'}
        </button>
      </footer>
    </form>
  </dialog>;
}
