import { McpServer } from '@modelcontextprotocol/server';
import { z } from 'zod';
import { batchInput, importProposalInput, libraryCommands, originalUpdateProposalInput, proposalInput, syncInput } from './commands.js';
import type { Library } from './library.js';
import { identifier, pageInput, searchInput } from './queries.js';

const readOnly = { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false };

function result(data: Record<string, unknown>) {
  return {
    structuredContent: data,
    content: [{ type: 'text' as const, text: JSON.stringify(data) }],
  };
}

export function createMcpServer(library: Library) {
  const server = new McpServer({ name: 'assetcrate', version: '0.10.1' });
  const changes = libraryCommands(library);

  server.registerTool('search_assets', {
    description: 'Search AssetCrate assets by project, category (including descendants by default), keyword or structured query syntax '
      + '(e.g. rating:>=4 -tag:draft has:versions width:>=1024 size:>2mb format:png kind:image is:favorite unassigned:true prompt:...), '
      + 'exact tags, review status, favorite flag, rating, MIME type or file extension. Returns paginated assets and local file paths.',
    annotations: readOnly,
    inputSchema: searchInput,
  }, input => result(library.search(input)));

  server.registerTool('get_asset', {
    description: 'Get one AssetCrate asset by ID, including metadata, version summary, project memberships, and usable original and preview paths when available.',
    annotations: readOnly,
    inputSchema: z.object({ id: identifier }),
  }, ({ id }) => {
    const asset = library.getAsset(id);
    return asset ? result({ asset }) : {
      isError: true,
      content: [{ type: 'text' as const, text: 'Asset not found.' }],
    };
  });

  server.registerTool('list_asset_versions', {
    description: 'List the full version timeline for a managed AssetCrate asset, including currentVersion, verified read-only snapshot paths, and deduplicated version storage summary.',
    annotations: readOnly,
    inputSchema: z.object({ assetId: identifier }),
  }, ({ assetId }) => {
    const history = library.assetVersions(assetId);
    return history ? result(history) : {
      isError: true,
      content: [{ type: 'text' as const, text: 'Asset not found.' }],
    };
  });

  server.registerTool('list_projects', {
    description: 'List the projects in the current AssetCrate library. Use their IDs to scope asset searches.',
    annotations: readOnly,
    inputSchema: z.object({ includeArchived: z.boolean().default(true) }),
  }, ({ includeArchived }) => result({ projects: library.projects(includeArchived) }));

  server.registerTool('list_categories', {
    description: 'List a project’s categories, including each parent ID for reconstructing the hierarchy.',
    annotations: readOnly,
    inputSchema: z.object({ projectId: identifier }),
  }, ({ projectId }) => result({ categories: library.categories(projectId) }));

  server.registerTool('list_sync_targets', {
    description: 'List saved engineering sync targets for a project (or a specific category), including destination paths, manifest formats, filter rules, layout, filename naming conventions, and image transform presets.',
    annotations: readOnly,
    inputSchema: z.object({ projectId: identifier, categoryId: identifier.optional() }),
  }, ({ projectId, categoryId }) => result({ targets: library.syncTargets(projectId, categoryId) }));

  server.registerTool('project_sync_status', {
    description: 'Inspect read-only sync status across all saved engineering sync targets for a project (or a specific targetId/categoryId), reporting added, updated, unchanged, conflict, and removed counts without modifying engineering directories.',
    annotations: readOnly,
    inputSchema: z.strictObject({
      projectId: identifier,
      categoryId: identifier.optional(),
      targetId: identifier.optional(),
    }),
  }, async ({ projectId, categoryId, targetId }) => {
    const saved = library.syncTargets(projectId, categoryId);
    const matched = targetId ? saved.filter(item => item.id === targetId) : saved;
    if (targetId && matched.length === 0) {
      return {
        isError: true,
        content: [{ type: 'text' as const, text: 'Sync target not found.' }],
      };
    }

    const targets: Array<Record<string, unknown>> = [];
    let upToDate = 0;
    let withChanges = 0;
    let withConflicts = 0;
    let withErrors = 0;

    if (matched.length > 0) {
      const requests = matched.map(target => ({
        projectId: target.projectId,
        categoryId: target.categoryId ?? undefined,
        targetId: target.id,
        mode: 'preview' as const,
      }));
      let batchResults: Array<{ preview: Record<string, unknown> | null; error: string | null }>;
      try {
        batchResults = await changes.syncStatusBatch(requests);
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        batchResults = matched.map(() => ({ preview: null, error: message }));
      }

      for (let i = 0; i < matched.length; i += 1) {
        const target = matched[i];
        const outcome = batchResults[i];
        const preview = outcome?.preview ?? null;
        if (!preview || outcome?.error) {
          withErrors += 1;
          targets.push({
            target,
            status: 'error',
            hasDeliveryRecords: false,
            counts: { added: 0, updated: 0, unchanged: 0, conflict: 0, removed: 0 },
            changes: [],
            error: outcome?.error ?? 'Sync preview failed.',
          });
          continue;
        }
        const entries = Array.isArray(preview.entries) ? preview.entries as Array<Record<string, unknown>> : [];
        const counts = { added: 0, updated: 0, unchanged: 0, conflict: 0, removed: 0 };
        const pendingChanges: Array<Record<string, unknown>> = [];
        for (const entry of entries) {
          const status = String(entry.status ?? '');
          if (status in counts) counts[status as keyof typeof counts] += 1;
          if (status !== 'unchanged') {
            pendingChanges.push({
              assetId: entry.assetId,
              name: entry.name,
              path: entry.path,
              status,
              variant: entry.variant ?? null,
              deliveryMode: entry.deliveryMode ?? null,
              sourceVersion: entry.sourceVersion ?? null,
              targetVersion: entry.targetVersion ?? null,
              deliveredVersion: entry.deliveredVersion ?? null,
              canOverwrite: Boolean(entry.canOverwrite),
              detail: entry.detail ?? null,
            });
          }
        }
        let status: 'up_to_date' | 'changes_pending' | 'conflicts' = 'up_to_date';
        if (counts.conflict > 0) {
          status = 'conflicts';
          withConflicts += 1;
        } else if (counts.added > 0 || counts.updated > 0 || counts.removed > 0) {
          status = 'changes_pending';
          withChanges += 1;
        } else {
          upToDate += 1;
        }
        targets.push({
          target,
          status,
          hasDeliveryRecords: Boolean(preview.hasDeliveryRecords),
          counts,
          changes: pendingChanges,
          error: null,
        });
      }
    }

    return result({
      projectId,
      targets,
      summary: {
        totalTargets: targets.length,
        upToDate,
        withChanges,
        withConflicts,
        withErrors,
      },
    });
  });

  server.registerTool('list_smart_views', {
    description: 'List saved Smart Views in the AssetCrate library, including each view’s structured query and filter rules.',
    annotations: readOnly,
    inputSchema: z.object({}),
  }, () => result({ smartViews: library.smartViews() }));

  server.registerTool('library_info', {
    description: 'Return the current AssetCrate index path, vault location and indexed asset count.',
    annotations: readOnly,
    inputSchema: z.object({}),
  }, () => result(library.info()));

  server.registerTool('find_duplicates', {
    description: 'Find groups of indexed assets that share a SHA-256 hash. Each group includes the total and up to 25 sample assets.',
    annotations: readOnly,
    inputSchema: pageInput.extend({ limit: z.number().int().min(1).max(20).default(10) }),
  }, input => result(library.duplicates(input)));

  const approval = 'Review the proposed changes under File → Agent 提案与撤销 in the native AssetCrate app.';
  server.registerTool('propose_changes', {
    description: 'Propose a batch of metadata edits or a project/category placement. ' + approval,
    annotations: { readOnlyHint: false, destructiveHint: false, openWorldHint: false },
    inputSchema: proposalInput,
  }, async input => result({ batch: await changes.propose(input), approval }));

  server.registerTool('propose_import_assets', {
    description: 'Propose importing 1–50 local files into the managed AssetCrate library (copying originals, deduplicating by SHA-256, and optionally placing them into a project/category with initial metadata). ' + approval,
    annotations: { readOnlyHint: false, destructiveHint: false, openWorldHint: false },
    inputSchema: importProposalInput,
  }, async input => result({ batch: await changes.proposeImport(input), approval }));

  server.registerTool('propose_update_original', {
    description: 'Propose updating a managed asset’s original file to a new compatible local file (registering the next version while preserving asset ID, metadata, project memberships, and full version history). ' + approval,
    annotations: { readOnlyHint: false, destructiveHint: false, openWorldHint: false },
    inputSchema: originalUpdateProposalInput,
  }, async input => result({ batch: await changes.proposeOriginalUpdate(input), approval }));

  server.registerTool('apply_changes', {
    description: 'Apply a previously proposed batch after a person approves it in AssetCrate. A conflicting edit aborts the whole batch.',
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false },
    inputSchema: batchInput,
  }, async ({ batchId }) => result({ batch: await changes.apply(batchId) }));

  server.registerTool('undo_changes', {
    description: 'Undo an applied batch after a person approves its reversal in AssetCrate. Unrelated edits are preserved.',
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false },
    inputSchema: batchInput,
  }, async ({ batchId }) => result({ batch: await changes.undo(batchId) }));

  server.registerTool('sync_project_assets', {
    description: 'Copy or transform assets in a project or category (including subcategories) into an existing local engineering directory, '
      + 'optionally generating a JSON, TypeScript, or Swift manifest. '
      + 'Pass targetId (from list_sync_targets) to reuse a saved target directory and its filter/layout/naming/transform rules, '
      + 'or pass destination with optional inline filters, layout, naming, and image transform rules. '
      + 'Set mode to preview for a read-only change list, or incremental to update files that still match their last '
      + 'delivery and skip conflicts. Omitting mode preserves the original copy behavior.',
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false },
    inputSchema: syncInput,
  }, async input => result(await changes.sync(input)));

  return server;
}
