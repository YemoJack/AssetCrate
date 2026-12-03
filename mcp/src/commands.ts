import { execFile } from 'node:child_process';
import { accessSync, constants } from 'node:fs';
import { isAbsolute } from 'node:path';
import { fileURLToPath } from 'node:url';
import { z } from 'zod';
import type { Library } from './library.js';
import { identifier, mediaKind, reviewStatus } from './queries.js';

const tags = z.array(z.string().trim().min(1).max(100)).max(100);
export const metadataPatch = z.strictObject({
  reviewStatus: reviewStatus.optional(),
  favorite: z.boolean().optional(),
  rating: z.number().int().min(0).max(5).optional(),
  notes: z.string().max(5000).optional(),
  tags: tags.optional(),
});

export const proposalInput = metadataPatch.extend({
  assetIds: z.array(identifier).min(1).max(200),
  addTags: tags.min(1).optional(),
  placement: z.strictObject({
    projectId: identifier,
    categoryId: identifier.nullable().optional(),
  }).optional(),
});

export const importProposalInput = metadataPatch.extend({
  files: z.array(z.string().startsWith('/').max(4096)).min(1).max(50),
  placement: z.strictObject({
    projectId: identifier,
    categoryId: identifier.nullable().optional(),
  }).optional(),
});

export const originalUpdateProposalInput = z.strictObject({
  assetId: identifier,
  sourcePath: z.string().startsWith('/').max(4096),
  note: z.string().max(2000).optional(),
});

const formatList = z.array(z.string().regex(/^\.?[a-z\d]+$/i).max(16)).max(50);

export const syncFiltersInput = z.strictObject({
  includeTags: tags.optional(),
  excludeTags: tags.optional(),
  mediaKinds: z.array(mediaKind).max(10).optional(),
  includeFormats: formatList.optional(),
  excludeFormats: formatList.optional(),
  favoritesOnly: z.boolean().optional(),
  minRating: z.number().int().min(0).max(5).optional(),
});

export const syncTransformInput = z.strictObject({
  imageFormat: z.enum(['original', 'png', 'jpeg', 'heic', 'avif']).optional(),
  quality: z.number().min(0.1).max(1).optional(),
  maxDimension: z.number().int().min(1).max(32768).nullable().optional(),
  shrinkOnly: z.boolean().optional(),
  stripMetadata: z.boolean().optional(),
  alphaBackground: z.enum(['white', 'black']).optional(),
  scaleSet: z.enum(['single', 'retina2x', 'retina3x']).optional(),
});

export const batchInput = z.object({ batchId: z.uuid() });
export const syncInput = z.strictObject({
  projectId: identifier,
  categoryId: identifier.optional(),
  targetId: identifier.optional(),
  destination: z.string().startsWith('/').max(4096).optional(),
  manifest: z.enum(['json', 'typescript', 'swift']).optional(),
  mode: z.enum(['preview', 'incremental']).optional(),
  filters: syncFiltersInput.optional(),
  layout: z.enum(['projectTree', 'categoryTree', 'flat']).optional(),
  naming: z.enum(['preserve', 'kebabCase', 'snakeCase', 'lowerASCII']).optional(),
  transform: syncTransformInput.optional(),
}).refine(input => Boolean(input.targetId || input.destination), {
  message: 'Either destination or targetId is required.',
});

function executable() {
  const configured = process.env.ASSETCRATE_LIBRARY_CLI;
  const paths = configured === undefined ? [
    '/Applications/AssetCrate.app/Contents/Helpers/assetcrate-library',
    fileURLToPath(new URL('../../build/AssetCrate.app/Contents/Helpers/assetcrate-library', import.meta.url)),
    fileURLToPath(new URL('../../build/debug/assetcrate-library', import.meta.url)),
  ] : [configured];
  for (const path of paths) {
    if (!isAbsolute(path)) continue;
    try {
      accessSync(path, constants.X_OK);
      return path;
    } catch {
      continue;
    }
  }
  throw new Error('Build the AssetCrate macOS app or set ASSETCRATE_LIBRARY_CLI to its assetcrate-library helper.');
}

function callHelper<T = Record<string, unknown>>(
  index: string,
  command: 'propose' | 'propose-import' | 'propose-update-original' | 'apply' | 'undo' | 'sync' | 'sync-status-batch',
  batchId?: string,
  input?: unknown,
) {
  const args = batchId ? [command, index, batchId] : [command, index];
  return new Promise<T>((resolve, reject) => {
    const child = execFile(executable(), args, { timeout: 300_000, maxBuffer: 16 * 1024 * 1024 }, (error, stdout, stderr) => {
      if (error) {
        reject(new Error(stderr.trim() || 'The AssetCrate library command failed.'));
        return;
      }
      try {
        resolve(JSON.parse(stdout) as T);
      } catch {
        reject(new Error('The AssetCrate library helper returned invalid JSON.'));
      }
    });
    child.stdin?.on('error', () => {}); // The completion callback reports process and input errors.
    child.stdin?.end(input === undefined ? undefined : JSON.stringify(input));
  });
}

export type BatchSyncPreviewItem = {
  preview: Record<string, unknown> | null;
  error: string | null;
};

export function libraryCommands(library: Library) {
  return {
    propose: (input: z.infer<typeof proposalInput>) => callHelper(library.indexPath(), 'propose', undefined, input),
    proposeImport: (input: z.infer<typeof importProposalInput>) => callHelper(library.indexPath(), 'propose-import', undefined, input),
    proposeOriginalUpdate: (input: z.infer<typeof originalUpdateProposalInput>) => callHelper(library.indexPath(), 'propose-update-original', undefined, input),
    apply: (batchId: string) => callHelper(library.indexPath(), 'apply', batchId),
    undo: (batchId: string) => callHelper(library.indexPath(), 'undo', batchId),
    sync: (input: z.infer<typeof syncInput>) => callHelper(library.indexPath(), 'sync', undefined, input),
    syncStatusBatch: (inputs: Array<z.infer<typeof syncInput>>) => (
      callHelper<BatchSyncPreviewItem[]>(library.indexPath(), 'sync-status-batch', undefined, inputs)
    ),
  };
}
