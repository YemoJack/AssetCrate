const assert = require('node:assert/strict');
const test = require('node:test');
const { createAssetApi } = require('../electron/api.cjs');

function createService() {
  const assets = [
    {
      id: 'forest', name: 'forest-spirit.png', notes: '角色候选', tags: ['角色', '森林'],
      reviewStatus: 'approved', rating: 5, favorite: true,
    },
    {
      id: 'orbital', name: 'orbital-interface.webp', notes: '', tags: ['界面'],
      reviewStatus: 'inbox', rating: 2, favorite: false,
    },
  ];
  return {
    async queryAssets({ query = '', reviewStatus, favorite, minRating = 0, limit = 100, offset = 0 }) {
      const normalized = query.toLowerCase();
      const filtered = assets.filter((asset) => {
        const searchable = [asset.name, asset.notes, ...asset.tags].join(' ').toLowerCase();
        return (!normalized || searchable.includes(normalized))
          && (!reviewStatus || asset.reviewStatus === reviewStatus)
          && (favorite === undefined || asset.favorite === favorite)
          && asset.rating >= minRating;
      });
      return { assets: filtered.slice(offset, offset + limit), total: filtered.length, limit, offset };
    },
    async getAsset(id) {
      return assets.find((asset) => asset.id === id) ?? null;
    },
    async updateAsset(id, changes) {
      const asset = assets.find((item) => item.id === id);
      if (!asset) return null;
      Object.assign(asset, changes);
      return asset;
    },
    async deleteAssets(ids) {
      for (const id of ids) {
        const index = assets.findIndex((asset) => asset.id === id);
        if (index >= 0) assets.splice(index, 1);
      }
    },
  };
}

test('asset API exposes health and filtered search', async () => {
  const app = createAssetApi(createService());
  const health = await app.request('http://localhost/api/health');
  assert.equal(health.status, 200);
  assert.deepEqual(await health.json(), { ok: true, service: 'dev-asset-vault' });

  const response = await app.request('http://localhost/api/assets?q=森林&status=approved');
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.total, 1);
  assert.equal(body.assets[0].id, 'forest');
});

test('asset API validates filters and supports updates and deletion', async () => {
  const app = createAssetApi(createService());
  const invalid = await app.request('http://localhost/api/assets?favorite=maybe');
  assert.equal(invalid.status, 400);

  const update = await app.request('http://localhost/api/assets/orbital', {
    method: 'PATCH',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ favorite: true }),
  });
  assert.equal(update.status, 200);
  assert.equal((await update.json()).favorite, true);

  const deletion = await app.request('http://localhost/api/assets/forest', { method: 'DELETE' });
  assert.equal(deletion.status, 200);
  assert.deepEqual(await deletion.json(), { deleted: 'forest' });
});
