import { useEffect, useState } from 'react';
import type { DragEvent, MouseEvent } from 'react';
import { ChevronDown, ChevronRight, Folder, FolderOpen, Plus } from 'lucide-react';
import type { Project, ProjectCategory, ProjectLibrary, ProjectMembership, ProjectScope, ProjectTarget } from '../domain/projects';
import { assetDragType, draggedAssetIds } from './project-view';
import type { LibraryScope } from './project-view';
import { MoreButton } from './ActionMenu';
import type { MenuItem, OpenMenu } from './ActionMenu';

type NavigatorActions = {
  select(scope: ProjectScope): void;
  openMenu: OpenMenu;
  items(project: Project, category?: ProjectCategory): MenuItem[];
  assign(ids: string[], target: ProjectTarget): void;
  busy: boolean;
};

function dropHandlers(actions: NavigatorActions, project: Project, categoryId: string | null) {
  if (actions.busy || project.archived) return {};
  const target = { projectId: project.id, categoryId };
  return {
    onDragOver(event: DragEvent<HTMLDivElement>) {
      if (!event.dataTransfer.types.includes(assetDragType)) return;
      event.preventDefault();
      event.stopPropagation();
      event.dataTransfer.dropEffect = 'copy';
      event.currentTarget.classList.add('drop-target');
    },
    onDragLeave(event: DragEvent<HTMLDivElement>) {
      if (!(event.relatedTarget instanceof Node) || !event.currentTarget.contains(event.relatedTarget)) {
        event.currentTarget.classList.remove('drop-target');
      }
    },
    onDrop(event: DragEvent<HTMLDivElement>) {
      event.currentTarget.classList.remove('drop-target');
      if (!event.dataTransfer.types.includes(assetDragType)) return;
      event.preventDefault();
      event.stopPropagation();
      const ids = draggedAssetIds(event.dataTransfer);
      if (ids.length) actions.assign(ids, target);
    },
  };
}

function CategoryNav({ project, category, childrenByParent, counts, scope, actions }: {
  project: Project; category: ProjectCategory; childrenByParent: Map<string | null, ProjectCategory[]>;
  counts: Map<string | null, number>; scope: ProjectScope | null; actions: NavigatorActions;
}) {
  const children = childrenByParent.get(category.id) ?? [];
  const [collapsed, setCollapsed] = useState(false);
  const items = actions.items(project, category);
  const opened = !collapsed && children.length > 0;
  return <li>
    <div className="project-nav-row" {...dropHandlers(actions, project, category.id)}
      onContextMenu={(event) => actions.openMenu(event, items)}>
      {children.length > 0
        ? <button type="button" className="project-disclosure icon-button" aria-expanded={opened}
          aria-label={`${collapsed ? '展开' : '收起'} ${category.name}`} onClick={() => setCollapsed(!collapsed)}>
          {collapsed ? <ChevronRight size={13} /> : <ChevronDown size={13} />}
        </button> : <span className="project-disclosure-spacer" />}
      <button type="button" className="nav-item" aria-pressed={scope?.categoryId === category.id}
        onClick={() => actions.select({ projectId: category.projectId, categoryId: category.id })} title={category.name}>
        {opened ? <FolderOpen size={14} /> : <Folder size={14} />}
        <span className="project-nav-name">{category.name}</span><span className="nav-count">{counts.get(category.id) ?? 0}</span>
      </button>
      {!!items.length && <MoreButton label={`${category.name}的更多操作`} items={items} open={actions.openMenu} className="nav-more" />}
    </div>
    {opened && <ul>{children.map((child) =>
      <CategoryNav key={child.id} project={project} category={child} childrenByParent={childrenByParent} counts={counts} scope={scope} actions={actions} />)}</ul>}
  </li>;
}

function ProjectNav({ project, categories, memberships, scope, actions }: {
  project: Project; categories: ProjectCategory[]; memberships: ProjectMembership[];
  scope: ProjectScope | null; actions: NavigatorActions;
}) {
  const active = scope?.projectId === project.id;
  const [open, setOpen] = useState(active);
  useEffect(() => {
    if (active) setOpen(true);
  }, [active]);
  const childrenByParent = new Map<string | null, ProjectCategory[]>();
  const parentById = new Map(categories.map((category) => [category.id, category.parentId]));
  const counts = new Map<string | null, number>();
  for (const category of categories) {
    const siblings = childrenByParent.get(category.parentId) ?? [];
    siblings.push(category);
    childrenByParent.set(category.parentId, siblings);
  }
  for (const { categoryId } of memberships) {
    if (categoryId === null) counts.set(null, (counts.get(null) ?? 0) + 1);
    for (let id = categoryId; id != null; id = parentById.get(id) ?? null) counts.set(id, (counts.get(id) ?? 0) + 1);
  }
  const items = actions.items(project);
  function context(event: MouseEvent<HTMLDivElement>) { actions.openMenu(event, items); }
  return <li className="project-nav-entry">
    <div className="project-nav-row" {...dropHandlers(actions, project, null)} onContextMenu={context}>
      <button type="button" className="icon-button project-disclosure" aria-expanded={open}
        aria-label={`${open ? '收起' : '展开'} ${project.name}`} onClick={() => setOpen(!open)}>{open ? <ChevronDown size={13} /> : <ChevronRight size={13} />}</button>
      <button type="button" className="nav-item project-nav-title" title={project.name}
        aria-pressed={scope?.projectId === project.id && scope.categoryId === undefined}
        onClick={() => { setOpen(true); actions.select({ projectId: project.id }); }}>
        {open ? <FolderOpen size={15} /> : <Folder size={15} />}
        <span className="project-nav-name">{project.name}</span><span className="nav-count">{memberships.length}</span>
      </button>
      {!!items.length && <MoreButton label={`${project.name}的更多操作`} items={items} open={actions.openMenu} className="nav-more" />}
    </div>
    {open && <ul>
      <li><div className="project-nav-row" {...dropHandlers(actions, project, null)}>
        <button type="button" className="nav-item" aria-pressed={scope?.projectId === project.id && scope.categoryId === null}
          onClick={() => actions.select({ projectId: project.id, categoryId: null })}>项目内未分类<span className="nav-count">{counts.get(null) ?? 0}</span></button>
      </div></li>
      {(childrenByParent.get(null) ?? []).map((category) =>
        <CategoryNav key={category.id} project={project} category={category} childrenByParent={childrenByParent} counts={counts} scope={scope} actions={actions} />)}
    </ul>}
  </li>;
}

export function ProjectNavigator({ library, scope, actions, onCreate }: {
  library: ProjectLibrary; scope: LibraryScope; actions: NavigatorActions; onCreate(): void;
}) {
  const active = library.projects.filter((project) => !project.archived);
  const archived = library.projects.filter((project) => project.archived);
  const projectScope = typeof scope === 'object' ? scope : null;
  function projectItem(project: Project) {
    return <ProjectNav key={project.id} project={project}
      categories={library.categories.filter((category) => category.projectId === project.id)}
      memberships={library.memberships.filter((membership) => membership.projectId === project.id)}
      scope={projectScope} actions={actions} />;
  }

  return <section className="nav-group projects-nav" aria-label="项目">
    <div className="projects-nav-header">
      <p className="section-label">项目</p>
      <button type="button" className="icon-button" disabled={actions.busy} aria-label="新建项目" title="新建项目" onClick={onCreate}><Plus size={15} /></button>
    </div>
    {active.length ? <ul className="project-nav-list">{active.map(projectItem)}</ul>
      : <button type="button" className="nav-item project-empty" disabled={actions.busy} onClick={onCreate}>新建第一个项目</button>}
    {archived.length > 0 && <details className="archived-projects" open={archived.some((project) => project.id === projectScope?.projectId) || undefined}>
      <summary>已归档项目 · {archived.length}</summary>
      <ul className="project-nav-list">{archived.map(projectItem)}</ul>
    </details>}
  </section>;
}
