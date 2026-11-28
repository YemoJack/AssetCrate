import { useMemo, useState } from 'react';
import type { Asset } from '../domain/assets';
import type { ProjectLibrary, ProjectTarget } from '../domain/projects';
import { sortedAssets, statusLabels } from './asset-view';
import type { Filter, FormatFilter, SortOption, ViewMode } from './asset-view';
import { categoryPath, descendants } from './project-view';
import type { LibraryScope } from './project-view';

export function useLibraryView(assets: Asset[], projectLibrary: ProjectLibrary, selectedId: string | null) {
  const [scope, setScope] = useState<LibraryScope>(null);
  const [filter, setFilter] = useState<Filter>('all');
  const [onlyFavorites, setOnlyFavorites] = useState(false);
  const [query, setQuery] = useState('');
  const [tag, setTag] = useState<string | null>(null);
  const [format, setFormat] = useState<FormatFilter>('all');
  const [minRating, setMinRating] = useState(0);
  const [sort, setSort] = useState<SortOption>('recent');
  const [viewMode, setViewMode] = useState<ViewMode>('grid');
  const [gridSize, setGridSize] = useState(185);
  const [inspectorOpen, setInspectorOpen] = useState(true);

  const projectScope = typeof scope === 'object' ? scope : null;
  const activeProject = projectLibrary.projects.find((project) => project.id === projectScope?.projectId);
  const activeCategory = projectLibrary.categories.find((category) => category.id === projectScope?.categoryId);
  const importTarget: ProjectTarget | null = activeProject && !activeProject.archived
    ? { projectId: activeProject.id, categoryId: activeCategory?.id ?? null } : null;

  const assignedIds = useMemo(() => new Set(projectLibrary.memberships.map((membership) => membership.assetId)), [projectLibrary.memberships]);
  const scopedAssets = useMemo(() => {
    if (!scope) return assets;
    if (scope === 'favorites') return assets.filter((asset) => asset.favorite);
    if (scope === 'shared') return assets.filter((asset) => asset.shared);
    if (scope === 'unassigned') return assets.filter((asset) => !assignedIds.has(asset.id));
    const categories = scope.categoryId ? descendants(projectLibrary.categories, scope.categoryId) : null;
    const ids = new Set(projectLibrary.memberships.filter((membership) => membership.projectId === scope.projectId
      && (scope.categoryId === undefined || scope.categoryId === membership.categoryId
        || (membership.categoryId !== null && categories?.has(membership.categoryId))))
      .map((membership) => membership.assetId));
    return assets.filter((asset) => ids.has(asset.id));
  }, [assets, assignedIds, projectLibrary, scope]);

  const { tagCounts, legacyCount, sharedCount, favoriteCount } = useMemo(() => {
    const byTag = new Map<string, number>();
    for (const asset of scopedAssets) {
      for (const name of asset.tags) byTag.set(name, (byTag.get(name) ?? 0) + 1);
    }
    return {
      tagCounts: [...byTag].sort(([a, countA], [b, countB]) => countB - countA || a.localeCompare(b)),
      legacyCount: assets.filter((asset) => asset.storageMode === 'legacy_external').length,
      sharedCount: assets.filter((asset) => asset.shared).length,
      favoriteCount: assets.filter((asset) => asset.favorite).length,
    };
  }, [assets, scopedAssets]);

  const visibleAssets = useMemo(() => {
    const term = query.trim().toLowerCase();
    return sortedAssets(scopedAssets.filter((asset) => {
      const matchesFilter = filter === 'all' || asset.reviewStatus === filter;
      const matchesFavorite = !onlyFavorites || scope === 'favorites' || asset.favorite;
      return matchesFilter && matchesFavorite && (!tag || asset.tags.includes(tag))
        && (format === 'all' || asset.mimeType === `image/${format}`)
        && asset.rating >= minRating
        && (!term || [asset.name, asset.notes, ...asset.tags].join(' ').toLowerCase().includes(term));
    }), sort);
  }, [scopedAssets, scope, filter, onlyFavorites, tag, format, minRating, query, sort]);

  const selected = scopedAssets.find((asset) => asset.id === selectedId);
  const scopeTitle = activeProject ? [activeProject.name, projectScope?.categoryId === null ? '项目内未分类'
    : categoryPath(projectLibrary.categories, activeCategory?.id)].filter(Boolean).join(' / ')
    : scope === 'unassigned' ? '未归类' : scope === 'shared' ? '共享素材' : scope === 'favorites' ? '我的收藏' : '全部资产';
  const filterTitle = [filter !== 'all' ? statusLabels[filter] : '', onlyFavorites && scope !== 'favorites' ? '已收藏' : '']
    .filter(Boolean).join(' · ');
  const currentTitle = filterTitle ? `${scopeTitle} · ${filterTitle}` : scopeTitle;
  const hasActiveProjects = projectLibrary.projects.some((project) => !project.archived);
  const selectedMemberships = projectLibrary.memberships.filter((membership) => membership.assetId === selected?.id).flatMap((membership) => {
    const project = projectLibrary.projects.find((item) => item.id === membership.projectId);
    return project ? [{ projectId: project.id, categoryId: membership.categoryId, archived: project.archived, path: `${project.name} / ${categoryPath(projectLibrary.categories, membership.categoryId) || '未分类'}` }] : [];
  });

  const membershipCounts = useMemo(() => {
    const counts = new Map<string, number>();
    for (const { assetId } of projectLibrary.memberships) counts.set(assetId, (counts.get(assetId) ?? 0) + 1);
    return counts;
  }, [projectLibrary.memberships]);

  function resetFilters() {
    setFilter('all');
    setOnlyFavorites(false);
    setQuery('');
    setTag(null);
    setFormat('all');
    setMinRating(0);
  }

  return {
    scope, setScope, filter, setFilter, onlyFavorites, setOnlyFavorites, query, setQuery, tag, setTag, format, setFormat, minRating, setMinRating, sort, setSort,
    viewMode, setViewMode, gridSize, setGridSize, inspectorOpen, setInspectorOpen, resetFilters,
    projectScope, activeProject, importTarget, assignedIds, scopedAssets, visibleAssets, tagCounts, legacyCount, sharedCount,
    favoriteCount, selected, hasActiveProjects, currentTitle, selectedMemberships, membershipCounts,
  };
}
