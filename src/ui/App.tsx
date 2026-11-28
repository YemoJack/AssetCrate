import { useEffect, useRef, useState } from 'react';
import { Archive, Copy, Download, FolderOpen, FolderPlus, Image, Library, Pencil, Plus, Share2, Trash2, Unlink } from 'lucide-react';
import type { AppError, Asset, AssetPatch, ImportOptions, ImportResult, VaultInfo } from '../domain/assets';
import type { Project, ProjectCategory, ProjectCommand, ProjectExportScope, ProjectLibrary, ProjectTarget } from '../domain/projects';
import { ElectronAssetRepository } from '../adapters/electronAssetRepository';
import { ElectronSystemAdapter } from '../adapters/electronSystemAdapter';
import { AssetGrid } from './AssetGrid';
import { Inspector } from './Inspector';
import type { FileAction } from './Inspector';
import { Lightbox } from './Lightbox';
import { ProjectDialog } from './ProjectDialog';
import type { ProjectDialogState } from './ProjectDialog';
import { ActionMenu, useActionMenu } from './ActionMenu';
import type { MenuItem } from './ActionMenu';
import { useAssetSelection } from './useAssetSelection';
import { useLibraryView } from './useLibraryView';
import { ProjectNavigator } from './Projects';
import { categoryPath, descendants } from './project-view';
import type { LibraryScope } from './project-view';
import { VaultSettings } from './VaultSettings';
import { BulkToolbar, Sidebar, ToastBanner, Toolbar, TopBar } from './WorkspaceControls';
import { statusLabels } from './asset-view';
import type { Notice } from './asset-view';

const repository = new ElectronAssetRepository();
const system = new ElectronSystemAdapter();

function errorNotice(error: AppError, text = error.message): Notice {
  return { tone: 'error', text, error };
}

export function App() {
  const [assets, setAssets] = useState<Asset[]>([]);
  const [selectedId, setSelected] = useState<string | null>(null);
  const [projectLibrary, setProjectLibrary] = useState<ProjectLibrary>({ projects: [], categories: [], memberships: [] });
  const [projectDialog, setProjectDialog] = useState<ProjectDialogState | null>(null);
  const [projectNotice, setProjectNotice] = useState<Notice | null>(null);
  const [notice, setNotice] = useState<Notice | null>(null);
  const [isLoading, setLoading] = useState(Boolean(window.devAssetVault));
  const [busy, setBusy] = useState(false);
  const [isDropActive, setDropActive] = useState(false);
  const [vault, setVault] = useState<VaultInfo | null>(null);
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [settingsNotice, setSettingsNotice] = useState<Notice | null>(null);
  const [previewId, setPreviewId] = useState<string | null>(null);
  const [fullPreview, setFullPreview] = useState<{ id: string; url: string } | null>(null);
  const searchRef = useRef<HTMLInputElement>(null);
  const operation = useRef(false);
  const dragDepth = useRef(0);
  const isElectron = Boolean(window.devAssetVault);
  const canUseProjects = typeof window.devAssetVault?.listProjects === 'function';
  const {
    scope, setScope, filter, setFilter, onlyFavorites, setOnlyFavorites, query, setQuery, tag, setTag, format, setFormat, minRating, setMinRating, sort, setSort,
    viewMode, setViewMode, gridSize, setGridSize, inspectorOpen, setInspectorOpen, resetFilters,
    projectScope, activeProject, importTarget, assignedIds, scopedAssets, visibleAssets, tagCounts, legacyCount,
    sharedCount, favoriteCount, selected, hasActiveProjects, currentTitle, selectedMemberships, membershipCounts,
  } = useLibraryView(assets, projectLibrary, selectedId);
  const selection = useAssetSelection(visibleAssets.map((asset) => asset.id));
  const { checkedIds } = selection;
  const actionMenu = useActionMenu();
  const preview = assets.find((asset) => asset.id === previewId);
  const previewList = preview && !visibleAssets.some((asset) => asset.id === previewId)
    ? [preview, ...visibleAssets] : visibleAssets;
  const checkedAssets = assets.filter((asset) => checkedIds.has(asset.id));
  const allCheckedFavorite = checkedAssets.every((asset) => asset.favorite);
  const allCheckedShared = checkedAssets.every((asset) => asset.shared);

  useEffect(() => {
    if (!isElectron) return;
    let active = true;
    void repository.loadAssets().then((stored) => {
      if (!active) return;
      setAssets(stored);
      setSelected(stored[0]?.id ?? null);
    }).catch(() => {
      if (active) setNotice({ tone: 'error', text: '无法读取本地素材库' });
    }).finally(() => { if (active) setLoading(false); });
    const refreshStatus = () => void repository.getVaultInfo().then((info) => {
      if (active) setVault(info);
    }).catch(() => {});
    refreshStatus();
    const timer = window.setInterval(refreshStatus, 5000);
    const unsubscribe = system.onAssetFileError((error) => setNotice(errorNotice(error)));
    return () => { active = false; window.clearInterval(timer); unsubscribe(); };
  }, [isElectron]);

  useEffect(() => {
    if (!canUseProjects) return;
    let active = true;
    void repository.listProjects().then((library) => { if (active) setProjectLibrary(library); }).catch(() => {
      if (active) setNotice({ tone: 'error', text: '无法读取项目分类，请完全退出应用后重新启动。' });
    });
    return () => { active = false; };
  }, [canUseProjects]);

  useEffect(() => {
    if (!notice || notice.tone !== 'success' || notice.action) return;
    const timer = window.setTimeout(() => setNotice(null), 4200);
    return () => window.clearTimeout(timer);
  }, [notice]);

  useEffect(() => {
    if (!previewId || !isElectron) return;
    let active = true;
    void system.getAssetPreview(previewId).then(({ data, error }) => {
      if (!active) return;
      if (data) setFullPreview({ id: previewId, url: data });
      if (error) setNotice(errorNotice(error));
    }).catch(() => {
      if (active) setNotice({ tone: 'error', text: '无法读取原图' });
    });
    return () => { active = false; };
  }, [previewId, isElectron]);

  function applyAssets(items: Asset[]) {
    if (!items.length) return;
    const updatedIds = new Set(items.map((asset) => asset.id));
    setAssets((current) => [...items, ...current.filter((asset) => !updatedIds.has(asset.id))]);
  }

  async function runTask(task: () => Promise<void>) {
    if (!isElectron || operation.current) return;
    operation.current = true;
    setBusy(true);
    try {
      await task();
    } catch {
      setNotice({ tone: 'error', text: '操作失败，请重试。' });
    } finally {
      operation.current = false;
      setBusy(false);
    }
  }

  function runSettingsTask(method: 'openVaultFolder' | 'changeVaultLocation', task: () => Promise<void>) {
    const restartNotice: Notice = { tone: 'warning', text: '当前 Electron 进程还未加载托管库设置。请完全退出应用，再重新启动。' };
    return runTask(async () => {
      setSettingsNotice(null);
      if (typeof window.devAssetVault?.[method] !== 'function') {
        setSettingsNotice(restartNotice);
        return;
      }
      try {
        await task();
      } catch (error) {
        const detail = error instanceof Error ? error.message : undefined;
        setSettingsNotice(detail?.includes('No handler registered') ? restartNotice : errorNotice({
          code: 'UNKNOWN_ERROR', message: '无法访问托管库设置，请重试。', detail,
        }));
      }
    });
  }

  function openVaultFolder() {
    return runSettingsTask('openVaultFolder', async () => {
      const result = await system.openVaultFolder();
      if (result.error) setSettingsNotice(errorNotice(result.error));
    });
  }

  function changeVaultLocation() {
    return runSettingsTask('changeVaultLocation', async () => {
      const { data, error } = await repository.changeVaultLocation();
      if (error) setSettingsNotice(errorNotice(error));
      if (!data) return;
      if (!data.changed) {
        setSettingsNotice({ tone: 'warning', text: '所选文件夹是当前托管库位置。' });
        return;
      }
      setVault((current) => current && { ...current, vaultPath: data.vaultPath });
      const cleanupErrors = data.cleanupErrors ?? [];
      const status = data.copiedCount ? `已迁移 ${data.copiedCount} 项素材。` : '已切换托管库位置。';
      const cleanupNotice = cleanupErrors.length
        ? `旧目录有 ${cleanupErrors.length} 项待清理。${cleanupErrors[0].message}` : '';
      try {
        const [stored, info] = await Promise.all([repository.loadAssets(), repository.getVaultInfo()]);
        setAssets(stored);
        setVault(info);
        setSettingsNotice({ tone: cleanupNotice ? 'warning' : 'success', text: status + cleanupNotice, error: cleanupErrors[0] });
      } catch {
        setSettingsNotice({ tone: 'warning', text: status + cleanupNotice + '重新打开应用后可刷新素材列表。', error: cleanupErrors[0] });
      }
    });
  }

  function showImport(result: ImportResult, migration = false, missing = 0) {
    applyAssets([...result.assets, ...(result.sharedAssets ?? [])]);
    if (!migration && result.assets[0]) setSelected(result.assets[0].id);
    const parts = [migration ? `已迁入 ${result.assets.length} 项` : `已导入 ${result.assets.length} 项`];
    if (result.sharedAssets?.length) parts.push(`已共享 ${result.sharedAssets.length} 项已有素材`);
    if (result.linked) parts.push(`已归类 ${result.linked} 项已有素材`);
    if (result.skipped) parts.push(`跳过 ${result.skipped} 项`);
    if (missing) parts.push(`${missing} 项原图缺失`);
    if (result.failed) parts.push(`${result.failed} 项失败`);
    const issue = result.errors[0] ?? result.warnings[0];
    if (issue) parts.push(issue.message);
    setNotice({
      tone: result.errors.length ? 'error' : issue || missing || result.skipped ? 'warning' : 'success',
      text: parts.join(' · '),
      error: issue,
    });
  }

  function importImages(options?: ImportOptions, files?: File[]) {
    if (activeProject?.archived && options?.target === undefined) {
      if (files) setNotice({ tone: 'warning', text: '此项目已归档，请选择其他项目或先恢复。' });
      else openProjectDialog({ type: 'import', target: null });
      return;
    }
    return runTask(async () => {
      const target = options?.target === undefined ? importTarget : options.target;
      const result = files ? await repository.importPaths(files, target, scope === 'shared')
        : await repository.importImages({ shared: scope === 'shared', ...options, target });
      if (result.error) setNotice(errorNotice(result.error));
      if (result.data) {
        if (target) setProjectLibrary(await repository.listProjects());
        if (options?.target !== undefined) selectScope(target ?? (scope === 'shared' ? 'shared' : 'unassigned'));
        showImport(result.data);
      }
    });
  }

  function selectScope(next: LibraryScope, focus: string | null = null) {
    setScope(next);
    setSelected(focus);
    selection.clear();
    resetFilters();
  }

  function openProjectDialog(dialog: ProjectDialogState) {
    if (!canUseProjects) {
      setNotice({ tone: 'warning', text: '请完全退出应用后重新启动，以加载项目管理。' });
      return;
    }
    setProjectNotice(null);
    setProjectDialog(dialog);
  }

  function saveProject(command: ProjectCommand) {
    return runTask(async () => {
      const showError = projectDialog ? setProjectNotice : setNotice;
      try {
        const { data, error } = await repository.mutateProject(command);
        if (error) showError(errorNotice(error));
        if (!data) return;
        setProjectLibrary(data.library);
        setProjectDialog(null);
        if (command.type === 'createProject' && data.projectId) selectScope({ projectId: data.projectId });
        else if (command.type === 'createCategory' && data.projectId && data.categoryId) {
          selectScope({ projectId: data.projectId, categoryId: data.categoryId });
        } else if (command.type === 'deleteCategory' && projectScope?.categoryId
            && descendants(projectLibrary.categories, command.categoryId).has(projectScope.categoryId)) {
          selectScope({ projectId: command.projectId, categoryId: null });
        } else if (command.type === 'deleteProject' && projectScope?.projectId === command.projectId) {
          selectScope(null);
        }
        const assigned = command.type === 'assignAssets' || command.type === 'assignMultipleAssets';
        setNotice({ tone: 'success', text: command.type === 'removeAssets' ? '已解除项目归属。'
          : assigned ? `已更新 ${command.assetIds.length} 项素材的项目归属。` : '项目分类已更新。' });
      } catch {
        showError({ tone: 'error', text: '无法更新项目，请重试。' });
      }
    });
  }

  function confirmProjectDeletion(project: Project, category?: ProjectCategory) {
    const projectId = project.id;
    const projectCategories = projectLibrary.categories.filter((category) => category.projectId === projectId);
    const projectMembers = projectLibrary.memberships.filter((member) => member.projectId === projectId);
    if (category) {
      const branch = descendants(projectCategories, category.id);
      const count = projectMembers.filter((member) => member.categoryId !== null && branch.has(member.categoryId)).length;
      openProjectDialog({ type: 'confirm', title: '删除分类',
        text: `删除「${category.name}」及其 ${branch.size - 1} 个子分类？其中 ${count} 项素材会移到项目内未分类。`,
        command: { type: 'deleteCategory', projectId, categoryId: category.id } });
    } else {
      openProjectDialog({ type: 'confirm', title: '删除项目',
        text: `删除「${project.name}」及其 ${projectCategories.length} 个分类和 ${projectMembers.length} 项素材归属？原图仍可在素材库中访问。`,
        command: { type: 'deleteProject', projectId } });
    }
  }

  function migrate() {
    return runTask(async () => {
      const result = await repository.migrateLegacyAssets();
      if (result.error) setNotice(errorNotice(result.error));
      if (result.data) {
        showImport(result.data, true, result.data.missing);
        if (result.data.missing) {
          const refreshed = await repository.loadAssets();
          setAssets(refreshed);
        }
      }
    });
  }

  async function updateAssets(ids: string[], changes: AssetPatch, success?: string) {
    try {
      const results = await Promise.all(ids.map((id) => repository.updateAsset(id, changes)));
      applyAssets(results.flatMap(({ data }) => data ? [data] : []));
      const failure = results.find(({ error }) => error)?.error;
      if (failure) setNotice(errorNotice(failure));
      else if (results.some(({ data }) => !data)) setNotice({ tone: 'error', text: '部分素材已不存在' });
      else if (success) setNotice({ tone: 'success', text: success });
    } catch {
      setNotice({ tone: 'error', text: '无法保存素材标注' });
    }
  }

  function exportAssets(ids?: string[], fromScope: ProjectExportScope | null =
    ids?.every((id) => scopedAssets.some((asset) => asset.id === id)) ? projectScope : null) {
    return runTask(async () => {
      const { data, error } = fromScope
        ? await system.exportProject({ ...fromScope, assetIds: ids })
        : await system.exportAssets(ids ?? []);
      if (error) setNotice(errorNotice(error));
      if (!data) return;
      const failure = data.errors[0];
      const result = `已导出 ${data.paths.length} 项`;
      const completion = failure ? errorNotice(failure, `${result} · ${data.errors.length} 项失败 · ${failure.message}`) : { tone: 'success' as const, text: result };
      setNotice({ ...completion, action: data.paths.length ? {
        label: '打开导出文件夹',
        onClick: () => void runTask(async () => {
          const opened = await system.openExportFolder();
          if (opened.error) setNotice(errorNotice(opened.error));
        }),
      } : undefined });
    });
  }

  function fileAction(action: FileAction, id: string) {
    return runTask(async () => {
      if (action === 'revealInFileManager') {
        const { data, error } = await system.revealInFileManager(id);
        if (error) setNotice(errorNotice(error));
        if (data) applyAssets([data]);
        return;
      }
      const { data, error } = await system[action](id);
      if (error) setNotice(errorNotice(error));
      if (data) setNotice({ tone: 'success', text: action === 'copyAssetPath' ? '已复制绝对路径' : '已复制图片' });
    });
  }

  function confirmAssetDeletion(ids: string[]) {
    if (!ids.length) return;
    const idsToDelete = new Set(ids);
    const projectIds = new Set(projectLibrary.memberships.filter((member) => idsToDelete.has(member.assetId)).map((member) => member.projectId));
    const projectNames = projectLibrary.projects.filter((project) => projectIds.has(project.id)).map((project) => project.name);
    const related = projectNames.length ? `受影响的项目：${projectNames.join('、')}。\n` : '';
    setProjectNotice(null);
    setProjectDialog({ type: 'deleteAssets', ids, title: `从素材库删除 ${ids.length} 项素材`,
      text: `${related}托管文件将移到废纸篓，旧外链的原文件会保留。` });
  }

  function deleteAssets(ids: string[]) {
    return runTask(async () => {
      const { data, error } = await repository.deleteAssets(ids);
      if (error) setProjectNotice(errorNotice(error));
      if (!data) return;
      const deleted = new Set(data.deletedIds);
      setAssets((current) => current.filter((asset) => !deleted.has(asset.id)));
      setProjectLibrary((current) => ({ ...current, memberships: current.memberships.filter((member) => !deleted.has(member.assetId)) }));
      selection.remove(deleted);
      if (selectedId && deleted.has(selectedId)) setSelected(null);
      setProjectDialog(null);
      const failure = data.errors[0];
      const label = `已删除 ${deleted.size} 项素材`;
      setNotice(failure ? errorNotice(failure, `${label} · ${failure.message}`) : { tone: 'success', text: label });
    });
  }

  function stepPreview(direction: -1 | 1) {
    const index = previewList.findIndex((asset) => asset.id === previewId);
    const next = previewList[(index + direction + previewList.length) % previewList.length];
    if (next) {
      setPreviewId(next.id);
      setSelected(next.id);
      setNotice(null);
    }
  }

  const disabled = busy || isLoading || !isElectron;
  const addFromLibrary = importTarget ? () => openProjectDialog({ type: 'library', target: importTarget }) : undefined;
  const projectExport = projectScope ? () => openProjectDialog({ type: 'export', scope: projectScope }) : undefined;
  const checkedArray = [...checkedIds];
  const currentProjectChecked = projectLibrary.memberships
    .filter((member) => member.projectId === activeProject?.id && checkedIds.has(member.assetId)).map((member) => member.assetId);

  function assign(ids: string[], target: ProjectTarget) {
    void saveProject({ type: 'assignAssets', assetIds: ids, ...target });
  }

  function projectMenu(project: Project, category?: ProjectCategory): MenuItem[] {
    if (disabled) return [];
    const target = { projectId: project.id, categoryId: category?.id ?? null };
    const manageItems: MenuItem[] = project.archived ? [] : [
      { label: '从素材库添加', icon: <Library size={15} />, run: () => openProjectDialog({ type: 'library', target }) },
      { label: category ? '新建子分类…' : '新建分类…', icon: <FolderPlus size={15} />,
        run: () => openProjectDialog({ type: 'category', project, parentId: target.categoryId }) },
      { label: category ? '编辑分类…' : '重命名项目…', icon: <Pencil size={15} />,
        run: () => openProjectDialog(category ? { type: 'category', project, category, parentId: category.parentId } : { type: 'project', project }) },
    ];
    return [
      ...manageItems,
      { label: category ? '导出分类…' : '导出项目…', icon: <Download size={15} />,
        run: () => openProjectDialog({ type: 'export', scope: { projectId: project.id, categoryId: category?.id } }) },
      ...(!category ? [
        { label: project.archived ? '恢复项目' : '归档项目', icon: <Archive size={15} />,
          run: () => void saveProject({ type: 'archiveProject', projectId: project.id, archived: !project.archived }) },
      ] : []),
      ...(!category || !project.archived ? [
        { label: category ? '删除分类…' : '删除项目…', icon: <Trash2 size={15} />, danger: true, run: () => confirmProjectDeletion(project, category) },
      ] : []),
    ];
  }

  function assetFileMenu(asset: Asset): MenuItem[] {
    const entries: MenuItem[] = [
      { label: '在 Finder 显示', icon: <FolderOpen size={15} />, run: () => void fileAction('revealInFileManager', asset.id) },
    ];
    if (asset.fileStatus === 'ok') entries.push(
      { label: '复制路径', icon: <Copy size={15} />, run: () => void fileAction('copyAssetPath', asset.id) },
    );
    entries.push({ label: '从素材库删除…', icon: <Trash2 size={15} />, danger: true, run: () => confirmAssetDeletion([asset.id]) });
    return entries;
  }

  function assetMenu(asset: Asset): MenuItem[] {
    return [
      { label: '快速预览', icon: <Image size={15} />, run: () => setPreviewId(asset.id) },
      ...(hasActiveProjects ? [{ label: '归类到项目…', icon: <Plus size={15} />,
        run: () => openProjectDialog({ type: 'assign', ids: [asset.id], target: importTarget }) }] : []),
      { label: asset.shared ? '移出共享素材' : '加入共享素材', icon: <Share2 size={15} />,
        run: () => void updateAssets([asset.id], { shared: !asset.shared }) },
      ...(asset.fileStatus === 'ok' ? [{ label: '导出素材…', icon: <Download size={15} />, run: () => void exportAssets([asset.id]) }] : []),
      ...assetFileMenu(asset),
    ];
  }

  const bulkMenu: MenuItem[] = [
    { label: selection.allVisibleChecked ? '取消选择当前结果' : '选择当前结果', run: () => selection.selectVisible(true) },
    { label: allCheckedShared ? '移出共享素材' : '加入共享素材', icon: <Share2 size={15} />,
      run: () => void updateAssets(checkedArray, { shared: !allCheckedShared }, allCheckedShared ? '已移出共享素材' : '已加入共享素材') },
    ...(activeProject && !activeProject.archived && currentProjectChecked.length ? [
      { label: '从当前项目移除', icon: <Unlink size={15} />,
        run: () => void saveProject({ type: 'removeAssets', projectId: activeProject.id, assetIds: currentProjectChecked }) },
    ] : []),
    { label: '从素材库删除…', icon: <Trash2 size={15} />, danger: true, run: () => confirmAssetDeletion(checkedArray) },
  ];

  const shortcutHandler = useRef<(event: KeyboardEvent) => void>(null);
  shortcutHandler.current = (event: KeyboardEvent) => {
    if (previewId || settingsOpen || projectDialog || event.defaultPrevented || event.isComposing
        || document.querySelector(':popover-open')) return;
    const command = event.metaKey || event.ctrlKey;
    if (command && event.key.toLowerCase() === 'k') {
      event.preventDefault();
      searchRef.current?.focus();
      return;
    }
    const target = event.target;
    if (target instanceof HTMLElement && (target.isContentEditable || target.matches('input:not([type="checkbox"]), textarea, select'))) return;
    const ids = checkedArray.length ? checkedArray : selected ? [selected.id] : [];
    if (command && event.key.toLowerCase() === 'a') {
      event.preventDefault();
      selection.selectVisible();
    } else if (!command && !event.altKey && !event.repeat) {
      if (event.key === 'Escape' && checkedArray.length) selection.clear();
      else if (!disabled && ids.length && ['Backspace', 'Delete'].includes(event.key)) {
        event.preventDefault();
        confirmAssetDeletion(ids);
      } else if (!disabled && ids.length && /^[1-5]$/.test(event.key)) {
        event.preventDefault();
        void updateAssets(ids, { rating: Number(event.key) });
      } else if (selected && event.code === 'Space'
          && !(target instanceof HTMLElement && target.matches('button:not(.asset-card-main), input'))) {
        event.preventDefault();
        setPreviewId(selected.id);
      }
    }
  };

  useEffect(() => {
    const listener = (event: KeyboardEvent) => shortcutHandler.current?.(event);
    window.addEventListener('keydown', listener);
    return () => window.removeEventListener('keydown', listener);
  }, []);

  return <div className="app-shell"
    onDragEnter={(event) => {
      if (!event.dataTransfer.types.includes('Files')) return;
      event.preventDefault();
      dragDepth.current += 1;
      setDropActive(isElectron);
    }}
    onDragOver={(event) => {
      if (!event.dataTransfer.types.includes('Files')) return;
      event.preventDefault();
      event.dataTransfer.dropEffect = disabled ? 'none' : 'copy';
    }}
    onDragLeave={(event) => {
      if (!event.dataTransfer.types.includes('Files')) return;
      dragDepth.current = Math.max(0, dragDepth.current - 1);
      if (!dragDepth.current) setDropActive(false);
    }}
    onDrop={(event) => {
      event.preventDefault();
      dragDepth.current = 0;
      setDropActive(false);
      const files = Array.from(event.dataTransfer.files);
      if (!disabled && files.length) void importImages(undefined, files);
    }}>
    <TopBar query={query} onQuery={setQuery} searchRef={searchRef} busy={disabled}
      onSettings={() => { setSettingsNotice(null); setSettingsOpen(true); }}
      onImportTarget={() => openProjectDialog({ type: 'import', target: importTarget })}
      onImport={(options) => void importImages(options)} />
    <div className={`workspace ${inspectorOpen ? '' : 'inspector-hidden'}`}>
      <Sidebar scope={scope} total={assets.length} vault={vault ? { ...vault, legacyCount } : null}
        onNavigate={selectScope} sharedCount={sharedCount} favoriteCount={favoriteCount}
        unassignedCount={assets.filter((asset) => !assignedIds.has(asset.id)).length}
        projects={<ProjectNavigator library={projectLibrary} scope={scope} onCreate={() => openProjectDialog({ type: 'project' })}
          actions={{ select: selectScope, openMenu: actionMenu.open, items: projectMenu, assign, busy: disabled }} />}
        busy={disabled} onMigrate={() => void migrate()} />
      <main className="main-content">
        <Toolbar title={currentTitle} visible={visibleAssets.length} total={scopedAssets.length}
          format={format} minRating={minRating} sort={sort} viewMode={viewMode}
          onFormat={setFormat} onRating={setMinRating} onSort={setSort} onView={setViewMode}
          filter={filter} onlyFavorites={onlyFavorites} showFavoriteFilter={scope !== 'favorites'}
          tag={tag} tags={tagCounts} onFilter={setFilter} onOnlyFavorites={setOnlyFavorites} onTag={setTag} onReset={resetFilters}
          gridSize={gridSize} onGridSize={setGridSize} inspectorOpen={inspectorOpen} onInspector={() => setInspectorOpen(!inspectorOpen)}
          onAdd={addFromLibrary} onExport={projectExport} busy={disabled} />
        {!isElectron && <p className="browser-note">请通过 Electron 启动 AssetCrate。</p>}
        <AssetGrid assets={visibleAssets} total={scopedAssets.length} selectedId={selectedId} checkedIds={checkedIds}
          projectScope={Boolean(activeProject)} gridSize={gridSize} memberships={membershipCounts}
          viewMode={viewMode} loading={isLoading} disabled={disabled}
          onSelect={(id, event) => {
            setSelected(id);
            if (event.shiftKey || event.metaKey || event.ctrlKey) selection.check(id, event);
            else selection.setFocus(id);
          }}
          onCheck={selection.check} onMarquee={selection.marquee} onClearSelection={selection.clear} menuItems={assetMenu} openMenu={actionMenu.open}
          onPreview={setPreviewId} onDrag={(id) => system.startAssetDrag(id)}
          onReset={resetFilters} onImport={() => void importImages()} onAdd={addFromLibrary} />
        {notice && !preview && <div className="canvas-toast"><ToastBanner notice={notice} onClose={() => setNotice(null)} /></div>}
        {checkedIds.size > 0 && <BulkToolbar count={checkedIds.size} favorite={allCheckedFavorite} busy={disabled} onClear={selection.clear}
          onReview={(status) => void updateAssets(checkedArray, { reviewStatus: status }, `已标记为${statusLabels[status]}`)}
          onFavorite={() => void updateAssets(checkedArray, { favorite: !allCheckedFavorite }, allCheckedFavorite ? '已取消收藏' : '已收藏所选素材')}
          onAssign={hasActiveProjects ? () => openProjectDialog({ type: 'assign', ids: checkedArray, target: importTarget }) : undefined}
          onExport={() => void exportAssets(checkedArray)} more={bulkMenu} openMenu={actionMenu.open} />}
      </main>
      {inspectorOpen && <Inspector asset={selected} busy={disabled} memberships={selectedMemberships}
        onAssign={selected && hasActiveProjects ? () => openProjectDialog({ type: 'assign', ids: [selected.id], target: null }) : undefined}
        onClose={() => setInspectorOpen(false)} onPreview={setPreviewId}
        onNavigate={(target) => selectScope({ projectId: target.projectId, categoryId: target.categoryId }, selectedId)}
        onDetach={(projectId, id) => void saveProject({ type: 'removeAssets', projectId, assetIds: [id] })}
        onUpdate={(id, changes) => void updateAssets([id], changes)} onCopy={(id) => void fileAction('copyAssetImage', id)}
        onExport={(ids) => void exportAssets(ids)} more={selected ? assetFileMenu(selected) : []} openMenu={actionMenu.open} />}
    </div>
    {actionMenu.menu && <ActionMenu menu={actionMenu.menu} onClose={actionMenu.close} />}
    {isDropActive && <div className="drop-overlay"><strong>{disabled ? '当前操作完成后可导入' : '松开鼠标以导入素材库'}</strong></div>}
    {settingsOpen && <VaultSettings vault={vault} busy={busy} notice={settingsNotice}
      onOpenFolder={() => void openVaultFolder()} onChangeLocation={() => void changeVaultLocation()}
      onClose={() => setSettingsOpen(false)} onDismissNotice={() => setSettingsNotice(null)} />}
    {projectDialog && <ProjectDialog state={projectDialog} library={projectLibrary} assets={assets} assigned={assignedIds} busy={busy} notice={projectNotice}
      onClose={() => setProjectDialog(null)} onDismissNotice={() => setProjectNotice(null)}
      onCommand={(command) => void saveProject(command)}
      onDelete={(ids) => void deleteAssets(ids)}
      onExport={(exportScope) => { setProjectDialog(null); void exportAssets(undefined, exportScope); }}
      onImport={(options) => { setProjectDialog(null); void importImages(options); }} />}
    {preview && <Lightbox asset={preview} previewUrl={fullPreview?.id === preview.id ? fullPreview.url : ''}
      notice={notice} busy={disabled} canNavigate={previewList.length > 1} onStep={stepPreview} onClose={() => { setPreviewId(null); setFullPreview(null); }}
      onExport={() => void exportAssets([preview.id])} onCopy={() => void fileAction('copyAssetImage', preview.id)}
      onDismissNotice={() => setNotice(null)} />}
  </div>;
}
