const assert = require('node:assert/strict');
const test = require('node:test');
const {
  getMimeType,
  isSupportedImage,
  normalizeAssetPatch,
  normalizeTags,
  parseTagsJson,
} = require('../electron/asset-utils.cjs');

test('recognizes supported image extensions case-insensitively', () => {
  assert.equal(isSupportedImage('/tmp/cover.PNG'), true);
  assert.equal(getMimeType('/tmp/cover.JpEg'), 'image/jpeg');
  assert.equal(isSupportedImage('/tmp/cover.svg'), false);
  assert.equal(getMimeType('/tmp/cover.svg'), null);
});

test('normalizes tags and removes exact duplicates', () => {
  assert.deepEqual(normalizeTags([' UI ', 'ui', '', 42, '素材']), ['UI', 'ui', '素材']);
  assert.deepEqual(parseTagsJson('{invalid'), []);
  assert.deepEqual(parseTagsJson('["角色", "角色", ""]'), ['角色']);
});

test('normalizes persisted asset patches', () => {
  const current = {
    review_status: 'inbox',
    rating: 2,
    favorite: 0,
    notes: '原备注',
    tags_json: '["旧标签"]',
  };
  assert.deepEqual(normalizeAssetPatch({
    reviewStatus: 'approved',
    rating: 9,
    favorite: true,
    notes: '新备注',
    tags: [' 新标签 ', '新标签'],
  }, current), {
    reviewStatus: 'approved',
    rating: 5,
    favorite: 1,
    notes: '新备注',
    tags: ['新标签'],
  });
  assert.deepEqual(normalizeAssetPatch({ reviewStatus: 'invalid' }, current), {
    reviewStatus: 'inbox',
    rating: 2,
    favorite: 0,
    notes: '原备注',
    tags: ['旧标签'],
  });
});
