const { Hono } = require('hono');
const { serve } = require('@hono/node-server');
const { mapFsError } = require('./fs-utils.cjs');

const reviewStatuses = new Set(['inbox', 'approved', 'archived']);

function parseLimit(value) {
  const parsed = Number.parseInt(value ?? '100', 10);
  return Number.isFinite(parsed) ? Math.min(200, Math.max(1, parsed)) : 100;
}

function parseOffset(value) {
  const parsed = Number.parseInt(value ?? '0', 10);
  return Number.isFinite(parsed) ? Math.max(0, parsed) : 0;
}

function parseMinimumRating(value) {
  const parsed = Number.parseInt(value ?? '0', 10);
  return Number.isFinite(parsed) ? Math.min(5, Math.max(0, parsed)) : 0;
}

function parseFavorite(value) {
  if (value === undefined) return undefined;
  if (value === 'true' || value === '1') return true;
  if (value === 'false' || value === '0') return false;
  return null;
}

function createAssetApi(service) {
  const app = new Hono().basePath('/api');
  app.onError((error, context) => {
    const failure = mapFsError(error);
    return context.json({ error: failure.message, code: failure.code }, 500);
  });

  app.get('/health', (context) => context.json({ ok: true, service: 'dev-asset-vault' }));

  app.get('/assets', async (context) => {
    const query = context.req.query();
    const favorite = parseFavorite(query.favorite);
    if (favorite === null) return context.json({ error: 'favorite must be true or false' }, 400);
    if (query.status && !reviewStatuses.has(query.status)) {
      return context.json({ error: 'status must be inbox, approved, or archived' }, 400);
    }

    const result = await service.queryAssets({
      query: query.q?.trim() ?? '',
      reviewStatus: query.status,
      favorite,
      minRating: parseMinimumRating(query.minRating),
      limit: parseLimit(query.limit),
      offset: parseOffset(query.offset),
      mimeType: query.mimeType || undefined,
      sort: query.sort,
    });
    return context.json(result);
  });

  app.get('/assets/:id', async (context) => {
    const asset = await service.getAsset(context.req.param('id'));
    return asset ? context.json(asset) : context.json({ error: 'asset not found' }, 404);
  });

  app.patch('/assets/:id', async (context) => {
    let changes;
    try {
      changes = await context.req.json();
    } catch {
      return context.json({ error: 'request body must be valid JSON' }, 400);
    }
    const asset = await service.updateAsset(context.req.param('id'), changes);
    return asset ? context.json(asset) : context.json({ error: 'asset not found' }, 404);
  });

  app.delete('/assets/:id', async (context) => {
    const asset = await service.getAsset(context.req.param('id'));
    if (!asset) return context.json({ error: 'asset not found' }, 404);
    const result = await service.deleteAssets([asset.id]);
    const failure = result?.errors?.[0];
    if (failure) return context.json({ error: failure.message, code: failure.code }, 500);
    return context.json({ deleted: asset.id });
  });

  return app;
}

function startAssetApi(service, port = 4317) {
  const app = createAssetApi(service);
  const server = serve({
    fetch: app.fetch,
    hostname: '127.0.0.1',
    port,
  });
  return { app, server };
}

module.exports = { createAssetApi, startAssetApi };
