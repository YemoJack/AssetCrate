import type { AppError, Asset, ReviewStatus } from '../domain/assets';

export const statusLabels: Record<ReviewStatus, string> = {
  inbox: '待筛选',
  approved: '已采纳',
  archived: '已归档',
};
export const reviewStatuses = Object.keys(statusLabels) as ReviewStatus[];
export const sortLabels = {
  recent: '最近导入', oldest: '最早导入', 'name-asc': '名称 A–Z', 'name-desc': '名称 Z–A',
  rating: '评分最高', size: '文件最大',
};
export type SortOption = keyof typeof sortLabels;
export type Filter = 'all' | ReviewStatus;
export type ViewMode = 'grid' | 'list';
export const formatFilters = { all: '格式', png: 'PNG', jpeg: 'JPG', webp: 'WebP', gif: 'GIF' };
export type FormatFilter = keyof typeof formatFilters;
export type Notice = {
  tone: 'success' | 'warning' | 'error'; text: string; error?: AppError;
  action?: { label: string; onClick(): void };
};

export function formatSize(bytes: number) {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(0)} KB`;
  return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

export function formatDimensions(asset: Asset) {
  return `${asset.width} × ${asset.height}`;
}

export function formatType(asset: Asset) {
  return formatFilters[asset.mimeType.replace('image/', '') as FormatFilter] ?? asset.mimeType;
}

export function sortedAssets(assets: Asset[], sort: SortOption) {
  return [...assets].sort((a, b) => {
    if (sort === 'oldest') return a.importedAt - b.importedAt;
    if (sort === 'name-asc') return a.name.localeCompare(b.name);
    if (sort === 'name-desc') return b.name.localeCompare(a.name);
    if (sort === 'rating') return b.rating - a.rating || b.importedAt - a.importedAt;
    if (sort === 'size') return b.size - a.size;
    return b.importedAt - a.importedAt;
  });
}
