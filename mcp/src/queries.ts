import { z } from 'zod';

export const identifier = z.string().min(1).max(256);
export const reviewStatus = z.enum(['inbox', 'approved', 'archived']);
export const assetSort = z.enum(['recent', 'oldest', 'rating', 'size', 'name-asc', 'name-desc']);
export const pageInput = z.object({
  limit: z.number().int().min(1).max(200).default(100),
  offset: z.number().int().nonnegative().default(0),
});

export const mediaKind = z.enum(['image', 'audio', 'model', 'video', 'document', 'font']);

export const searchInput = pageInput.extend({
  query: z.string().trim().max(1000).optional(),
  projectId: identifier.optional(),
  categoryId: identifier.optional(),
  includeSubcategories: z.boolean().default(true),
  favorite: z.boolean().optional(),
  reviewStatus: reviewStatus.optional(),
  tags: z.array(z.string().trim().min(1).max(100)).max(50).optional(),
  minRating: z.number().int().min(0).max(5).default(0),
  mediaKind: mediaKind.optional(),
  mimeType: z.string().trim().min(1).max(256).optional(),
  format: z.string().regex(/^\.?[a-z\d]+$/i).max(16).optional(),
  sort: assetSort.default('recent'),
}).strict();

export type SearchInput = z.infer<typeof searchInput>;
export type PageInput = z.infer<typeof pageInput>;
