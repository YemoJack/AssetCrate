import type { ProjectCategory, ProjectScope } from '../domain/projects';

export type LibraryScope = ProjectScope | 'unassigned' | 'shared' | 'favorites' | null;

export const assetDragType = 'application/x-devasset-ids';

export function draggedAssetIds(data: DataTransfer): string[] {
  try {
    const ids: unknown = JSON.parse(data.getData(assetDragType));
    return Array.isArray(ids) ? ids.filter((id): id is string => typeof id === 'string') : [];
  } catch {
    return [];
  }
}

export function descendants(categories: ProjectCategory[], categoryId: string) {
  const found = new Set([categoryId]);
  const pending = [categoryId];
  while (pending.length) {
    const parent = pending.pop();
    for (const category of categories) {
      if (category.parentId !== parent || found.has(category.id)) continue;
      found.add(category.id);
      pending.push(category.id);
    }
  }
  return found;
}

export function categoryPath(categories: ProjectCategory[], categoryId: string | null | undefined) {
  const byId = new Map(categories.map((category) => [category.id, category]));
  const segments: string[] = [];
  const seen = new Set<string>();
  let current = categoryId ? byId.get(categoryId) : undefined;
  while (current && !seen.has(current.id)) {
    seen.add(current.id);
    segments.unshift(current.name);
    current = current.parentId ? byId.get(current.parentId) : undefined;
  }
  return segments.join(' / ');
}
