import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { Client } from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';
import { startHttpApi } from '../dist/http.js';
import { discoverIndex, openLibrary } from '../dist/library.js';
import { searchInput } from '../dist/queries.js';

function temporaryDirectory(testContext) {
  const directory = realpathSync(mkdtempSync(join(tmpdir(), 'assetcrate-mcp-')));
  testContext.after(() => rmSync(directory, { recursive: true, force: true }));
  return directory;
}

function createLibrary(testContext, { legacy = false } = {}) {
  const profile = temporaryDirectory(testContext);
  const index = join(profile, 'dev-asset-vault.sqlite');
  const db = new DatabaseSync(index);
  testContext.after(() => db.close());
  db.exec(`
    CREATE TABLE assets (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, file_path TEXT NOT NULL, mime_type TEXT NOT NULL,
      size INTEGER NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL, thumbnail_path TEXT NOT NULL,
      review_status TEXT NOT NULL, rating INTEGER NOT NULL DEFAULT 0, favorite INTEGER NOT NULL DEFAULT 0,
      notes TEXT NOT NULL DEFAULT '', tags_json TEXT NOT NULL DEFAULT '[]', imported_at INTEGER NOT NULL
    );
  `);
  if (legacy) return { db, index, profile };

  const vault = join(profile, 'custom vault');
  const original = join(vault, 'assets', 'forest', 'forest.png');
  const thumbnail = join(profile, 'thumbnails', 'forest.png');
  mkdirSync(join(vault, 'assets', 'forest'), { recursive: true });
  mkdirSync(join(profile, 'thumbnails'));
  writeFileSync(original, 'original image');
  writeFileSync(thumbnail, 'thumbnail');
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA wal_autocheckpoint = 0;
    ALTER TABLE assets ADD COLUMN storage_mode TEXT NOT NULL DEFAULT 'legacy_external';
    ALTER TABLE assets ADD COLUMN shared INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE assets ADD COLUMN sha256 TEXT;
    CREATE TABLE vault_location (id INTEGER PRIMARY KEY, root_path TEXT, assets_path TEXT);
    CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT, name_key TEXT, archived INTEGER, created_at INTEGER);
    CREATE TABLE project_categories (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, name TEXT, name_key TEXT);
    CREATE TABLE project_assets (project_id TEXT, asset_id TEXT, category_id TEXT, added_at INTEGER,
      PRIMARY KEY (project_id, asset_id));
    INSERT INTO projects VALUES ('game', 'Game', 'game', 0, 100), ('archive', 'Archive', 'archive', 1, 50);
    INSERT INTO project_categories VALUES
      ('scenes', 'game', NULL, 'Scenes', 'scenes'),
      ('woodland', 'game', 'scenes', 'Woodland', 'woodland');
    INSERT INTO project_assets VALUES ('game', 'forest', 'woodland', 100), ('game', 'cave', 'scenes', 100);
  `);
  db.prepare('INSERT INTO vault_location VALUES (1, ?, ?)').run(vault, join(vault, 'assets'));
  const insert = db.prepare('INSERT INTO assets VALUES (?, ?, ?, ?, 10, 20, 30, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)');
  insert.run('forest', 'forest.png', original, 'image/png', thumbnail, 'approved', 5, 1, '森林素材',
    '["Écorce","场景"]', 100, 'managed', 1, 'identical');
  insert.run('cave', 'cave.png', join(profile, 'missing.png'), 'image/png', '', 'inbox', 2, 0, '',
    '["场景"]', 200, 'legacy_external', 0, 'identical');
  insert.run('sky', 'sky.jpeg', join(profile, 'missing.jpeg'), 'image/jpeg', '', 'approved', 4, 0, '',
    'malformed', 300, 'legacy_external', 0, null);
  db.exec("ALTER TABLE assets ADD COLUMN generation_json TEXT");
  db.prepare("UPDATE assets SET generation_json = ? WHERE id = 'forest'").run(JSON.stringify({ model: '青色水墨', seed: '1844674' }));
  return { db, index, profile, original, thumbnail, vault };
}

test('discovers the same three profiles in order as the native app', t => {
  const support = temporaryDirectory(t);
  assert.throws(() => discoverIndex(support), /not found/);
  for (const profile of ['Electron', 'dev-asset-vault', 'AssetCrate']) {
    mkdirSync(join(support, profile));
    const index = join(support, profile, 'dev-asset-vault.sqlite');
    writeFileSync(index, '');
    assert.equal(discoverIndex(support), index);
  }
});

test('searches the current WAL snapshot with combined filters and returns usable paths', t => {
  const { db, index, original, thumbnail, vault } = createLibrary(t);
  const library = openLibrary(index);
  const filters = searchInput.parse({
    projectId: 'game', categoryId: 'scenes', favorite: true, reviewStatus: 'approved',
    tags: ['E\u0301CORCE', '场景'], minRating: 5, format: '.PNG', query: '森林',
  });
  const { assets, total } = library.search(filters);
  assert.equal(total, 1);
  assert.equal(assets[0].id, 'forest');
  assert.equal('shared' in assets[0], false);
  assert.equal(assets[0].filePath, original);
  assert.equal(assets[0].previewPath, thumbnail);
  assert.equal(assets[0].libraryPath, 'assets/forest/forest.png');
  assert.deepEqual(assets[0].memberships, [{ projectId: 'game', categoryId: 'woodland' }]);
  assert.equal(library.search({ ...filters, includeSubcategories: false }).total, 0);
  assert.equal(library.search(searchInput.parse({ format: 'jpg' })).assets[0].id, 'sky');
  assert.equal(library.search(searchInput.parse({ query: '青色水墨' })).assets[0].generation.seed, '1844674');
  const page = library.search(searchInput.parse({ limit: 1, offset: 1 }));
  assert.equal(page.total, 3);
  assert.equal(page.assets[0].id, 'cave');
  assert.equal(page.assets[0].filePath, null);
  assert.equal(library.getAsset('absent'), null);
  assert.equal(library.info().vaultPath, vault);
  assert.deepEqual(library.projects(false).map(project => project.id), ['game']);
  assert.deepEqual(library.categories('game').map(category => category.id), ['scenes', 'woodland']);
  assert.equal(library.duplicates({ limit: 5, offset: 0 }).groups[0].count, 2);

  db.exec("BEGIN IMMEDIATE; UPDATE assets SET rating = 3 WHERE id = 'forest'");
  assert.equal(library.getAsset('forest').rating, 5);
  db.exec('COMMIT');
  assert.equal(library.getAsset('forest').rating, 3);
  assert.equal(db.prepare('PRAGMA journal_mode').get().journal_mode, 'wal');
});

test('queries new media kinds over the library and local HTTP API', async t => {
  const { db, index, profile } = createLibrary(t, { legacy: true });
  const insert = db.prepare("INSERT INTO assets VALUES (?, ?, ?, ?, 10, 20, 30, '', 'inbox', 0, 0, '', '[]', 100)");
  for (const [id, filename, mime] of [
    ['camera', 'camera.heif', 'image/heif'], ['guide', 'guide.pdf', 'application/pdf'],
    ['clip', 'clip.mov', 'video/quicktime'], ['sample', 'sample.ttf', 'font/ttf'],
  ]) {
    const path = join(profile, filename);
    writeFileSync(path, 'original');
    insert.run(id, filename, path, mime);
  }
  const library = openLibrary(index);
  const document = library.getAsset('guide');
  assert.equal(document.type, 'application');
  assert.equal(document.mediaKind, 'document');
  assert.equal(document.previewPath, null);
  assert.equal(document.filePath, join(profile, 'guide.pdf'));
  assert.equal(library.search(searchInput.parse({ mediaKind: 'image', format: 'heif' })).total, 1);
  assert.equal(library.search(searchInput.parse({ mediaKind: 'video', mimeType: 'application/pdf' })).total, 0);
  assert.equal(library.getAsset('sample').mediaKind, 'font');
  const server = startHttpApi(library, { port: 0, token: 'local-fixture-token' });
  if (!server.listening) await once(server, 'listening');
  t.after(() => server.close());
  const response = await fetch(`http://127.0.0.1:${server.address().port}/api/assets?mediaKind=video&format=mov`, {
    headers: { Authorization: 'Bearer local-fixture-token' },
  });
  assert.equal(response.status, 200);
  const result = await response.json();
  assert.equal(result.total, 1);
  assert.equal(result.assets[0].mediaKind, 'video');
});

test('opens a legacy index with no project tables or managed columns', t => {
  const { db, index, profile } = createLibrary(t, { legacy: true });
  const original = join(profile, 'legacy.png');
  writeFileSync(original, 'legacy original');
  db.prepare("INSERT INTO assets VALUES ('legacy', 'legacy.png', ?, 'image/png', 1, 1, 1, '', 'inbox', 0, 0, '', '[]', 10)")
    .run(original);
  writeFileSync(join(profile, 'config.json'), JSON.stringify({ vaultPath: original + '-vault' }));
  const library = openLibrary(index);
  assert.equal(library.getAsset('legacy').filePath, original);
  assert.equal(library.getAsset('legacy').storageMode, 'legacy_external');
  assert.equal(library.getAsset('legacy').currentVersion, null);
  assert.equal(library.getAsset('legacy').versionCount, 0);
  assert.deepEqual(library.assetVersions('legacy'), {
    assetId: 'legacy',
    name: 'legacy.png',
    storageMode: 'legacy_external',
    currentVersion: null,
    versions: [],
    storage: {
      totalVersions: 0,
      historyVersions: 0,
      uniqueObjects: 0,
      totalBytes: 0,
      currentBytes: 0,
      reclaimableBytes: 0,
    },
  });
  assert.equal(library.info().vaultPath, original + '-vault');
  assert.equal(library.search(searchInput.parse({})).total, 1);
  assert.equal(library.search(searchInput.parse({ projectId: 'game' })).total, 0);
  assert.deepEqual(library.projects(true), []);
  assert.deepEqual(library.categories('game'), []);
  assert.equal(library.duplicates({ limit: 5, offset: 0 }).total, 0);
});

test('does not present managed originals or previews redirected outside their directories', t => {
  const { index, original, thumbnail, profile } = createLibrary(t);
  const outside = join(profile, 'outside.png');
  writeFileSync(outside, 'outside the managed directory');
  rmSync(original);
  rmSync(thumbnail);
  symlinkSync(outside, original);
  symlinkSync(outside, thumbnail);
  const asset = openLibrary(index).getAsset('forest');
  assert.equal(asset.filePath, null);
  assert.equal(asset.fileStatus, 'missing');
  assert.equal(asset.previewPath, null);
});

test('exposes asset version fields, version timelines, deduplicated storage, and blocks escaped snapshot paths', async t => {
  const { db, index, profile, vault } = createLibrary(t);
  db.exec(`
    ALTER TABLE assets ADD COLUMN current_version INTEGER;
    CREATE TABLE asset_versions (
      asset_id TEXT NOT NULL,
      version INTEGER NOT NULL,
      object_path TEXT NOT NULL,
      sha256 TEXT NOT NULL,
      size INTEGER NOT NULL,
      width INTEGER NOT NULL,
      height INTEGER NOT NULL,
      duration_ms INTEGER,
      source TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      note TEXT,
      restored_from INTEGER,
      PRIMARY KEY (asset_id, version)
    );
  `);

  const objectsDir = join(vault, 'assets', 'forest', 'versions', 'objects');
  mkdirSync(objectsDir, { recursive: true });
  const v1Body = 'original image';
  const v2Body = 'updated forest image';
  const h1 = createHash('sha256').update(v1Body).digest('hex');
  const h2 = createHash('sha256').update(v2Body).digest('hex');
  const snap1 = join(objectsDir, `${h1}.png`);
  const snap2 = join(objectsDir, `${h2}.png`);
  writeFileSync(snap1, v1Body);
  writeFileSync(snap2, v2Body);

  const insertVersion = db.prepare(`INSERT INTO asset_versions
    (asset_id, version, object_path, sha256, size, width, height, duration_ms, source, created_at, note, restored_from)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`);
  insertVersion.run('forest', 1, `objects/${h1}.png`, h1, Buffer.byteLength(v1Body), 20, 30, null, 'imported', 1000, null, null);
  insertVersion.run('forest', 2, `objects/${h2}.png`, h2, Buffer.byteLength(v2Body), 40, 60, null, 'file', 2000, 'darker palette', null);
  insertVersion.run('forest', 3, `objects/${h1}.png`, h1, Buffer.byteLength(v1Body), 20, 30, null, 'restored', 3000, 'revert to v1', 1);
  db.prepare("UPDATE assets SET current_version = 3 WHERE id = 'forest'").run();

  const library = openLibrary(index);
  const forest = library.getAsset('forest');
  assert.equal(forest.currentVersion, 3);
  assert.equal(forest.versionCount, 3);
  assert.equal(library.search(searchInput.parse({ query: 'forest' })).assets[0].currentVersion, 3);
  assert.equal(library.search(searchInput.parse({ query: 'forest' })).assets[0].versionCount, 3);
  assert.equal(library.getAsset('cave').currentVersion, null);
  assert.equal(library.getAsset('cave').versionCount, 0);

  const history = library.assetVersions('forest');
  assert.equal(history.currentVersion, 3);
  assert.equal(history.versions.length, 3);
  assert.equal(history.versions[0].snapshotPath, snap1);
  assert.equal(history.versions[1].snapshotPath, snap2);
  assert.equal(history.versions[1].note, 'darker palette');
  assert.equal(history.versions[2].restoredFrom, 1);
  assert.equal(history.versions[2].snapshotPath, snap1);
  assert.deepEqual(history.storage, {
    totalVersions: 3,
    historyVersions: 2,
    uniqueObjects: 2,
    totalBytes: Buffer.byteLength(v1Body) + Buffer.byteLength(v2Body),
    currentBytes: Buffer.byteLength(v1Body),
    reclaimableBytes: Buffer.byteLength(v2Body),
  });
  assert.equal(library.assetVersions('absent'), null);

  // HTTP API exposes currentVersion and versionCount on both list and detail routes.
  const api = startHttpApi(library, { port: 0, token: 'version-token' });
  t.after(() => new Promise((resolve, reject) => api.close(error => error ? reject(error) : resolve())));
  await once(api, 'listening');
  const base = `http://127.0.0.1:${api.address().port}/api`;
  const headers = { Authorization: 'Bearer version-token' };
  const listRes = await (await fetch(`${base}/assets?q=forest`, { headers })).json();
  assert.equal(listRes.assets[0].currentVersion, 3);
  assert.equal(listRes.assets[0].versionCount, 3);
  const detailRes = await (await fetch(`${base}/assets/forest`, { headers })).json();
  assert.equal(detailRes.currentVersion, 3);
  assert.equal(detailRes.versionCount, 3);

  // Security: reject symlink escape, path traversal, and size mismatch snapshot objects.
  const outside = join(profile, 'outside-secret.png');
  writeFileSync(outside, 'secret payload');
  const hEscaped = createHash('sha256').update('secret payload').digest('hex');
  symlinkSync(outside, join(objectsDir, `${hEscaped}.png`));
  const hMismatch = createHash('sha256').update('size mismatch').digest('hex');
  writeFileSync(join(objectsDir, `${hMismatch}.png`), 'size mismatch');
  insertVersion.run('forest', 4, `objects/${hEscaped}.png`, hEscaped, Buffer.byteLength('secret payload'), 20, 30, null, 'file', 4000, null, null);
  insertVersion.run('forest', 5, '../forest.png', h1, Buffer.byteLength(v1Body), 20, 30, null, 'file', 5000, null, null);
  insertVersion.run('forest', 6, `objects/${hMismatch}.png`, hMismatch, 9999, 20, 30, null, 'file', 6000, null, null);

  const guarded = library.assetVersions('forest');
  assert.equal(guarded.versions[3].snapshotPath, null);
  assert.equal(guarded.versions[4].snapshotPath, null);
  assert.equal(guarded.versions[5].snapshotPath, null);
});

test('runs the executable as a stdio MCP server and calls all six read tools', { timeout: 10_000 }, async t => {
  const { index, original, thumbnail, vault } = createLibrary(t);
  const client = new Client({ name: 'assetcrate-integration-test', version: '1.0.0' });
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [fileURLToPath(new URL('../dist/index.js', import.meta.url))],
    env: { ASSETCRATE_INDEX: index },
  });
  t.after(() => client.close());
  await client.connect(transport);
  const { tools } = await client.listTools();
  assert.deepEqual(tools.filter(tool => tool.annotations?.readOnlyHint).map(tool => tool.name).sort(),
    ['find_duplicates', 'get_asset', 'library_info', 'list_asset_versions', 'list_categories', 'list_projects', 'list_smart_views', 'list_sync_targets', 'project_sync_status', 'search_assets']);
  assert.deepEqual(tools.filter(tool => !tool.annotations?.readOnlyHint).map(tool => tool.name).sort(),
    ['apply_changes', 'propose_changes', 'propose_import_assets', 'propose_update_original', 'sync_project_assets', 'undo_changes']);
  for (const [name, key] of [['search_assets', 'shared'], ['propose_changes', 'shared'], ['sync_project_assets', 'includeShared']]) {
    const tool = tools.find(tool => tool.name === name);
    assert.equal(key in tool.inputSchema.properties, false);
  }

  const call = async (name, args) => {
    const result = await client.callTool({ name, arguments: args });
    assert.ok(!result.isError, JSON.stringify(result.content));
    assert.deepEqual(JSON.parse(result.content[0].text), result.structuredContent);
    return result.structuredContent;
  };
  const found = await call('search_assets', {
    projectId: 'game', categoryId: 'scenes', reviewStatus: 'approved', tags: ['场景'], mediaKind: 'image',
  });
  assert.equal(found.total, 1);
  assert.equal(found.assets[0].mediaKind, 'image');
  assert.equal(found.assets[0].filePath, original);
  assert.equal((await call('get_asset', { id: 'forest' })).asset.previewPath, thumbnail);
  assert.equal((await call('get_asset', { id: 'forest' })).asset.versionCount, 0);
  const forestVersions = await call('list_asset_versions', { assetId: 'forest' });
  assert.equal(forestVersions.assetId, 'forest');
  assert.deepEqual(forestVersions.versions, []);
  assert.equal((await client.callTool({ name: 'list_asset_versions', arguments: { assetId: 'absent' } })).isError, true);
  assert.equal((await call('list_projects', {})).projects.length, 2);
  assert.equal((await call('list_categories', { projectId: 'game' })).categories.length, 2);
  assert.deepEqual((await call('list_sync_targets', { projectId: 'game' })).targets, []);
  const emptySyncStatus = await call('project_sync_status', { projectId: 'game' });
  assert.deepEqual(emptySyncStatus.targets, []);
  assert.equal(emptySyncStatus.summary.totalTargets, 0);
  assert.equal((await client.callTool({ name: 'project_sync_status', arguments: { projectId: 'game', targetId: 'missing' } })).isError, true);
  assert.deepEqual((await call('list_smart_views', {})).smartViews, []);
  // Phase 9.2 structured query syntax via MCP search_assets.
  const structured = await call('search_assets', { query: 'rating:>=4 is:favorite format:png model:青色水墨 -tag:draft' });
  assert.deepEqual(structured.assets.map(asset => asset.id), ['forest']);
  const unassigned = await call('search_assets', { query: 'unassigned:true format:jpg' });
  assert.deepEqual(unassigned.assets.map(asset => asset.id), ['sky']);
  const excluded = await call('search_assets', { query: 'kind:image -森林 format:png' });
  assert.deepEqual(excluded.assets.map(asset => asset.id), ['cave']);
  assert.equal((await call('library_info', {})).vaultPath, vault);
  assert.equal((await call('find_duplicates', {})).total, 1);
});

test('binds the HTTP API to loopback and requires a token for every route', async t => {
  const { index, original } = createLibrary(t);
  const api = startHttpApi(openLibrary(index), { port: 0, token: 'integration-test-token' });
  t.after(() => new Promise((resolve, reject) => api.close(error => error ? reject(error) : resolve())));
  await once(api, 'listening');
  const { address, port } = api.address();
  assert.equal(address, '127.0.0.1');
  const base = `http://${address}:${port}/api`;
  const headers = { Authorization: 'Bearer integration-test-token' };
  assert.equal((await fetch(`${base}/health`)).status, 401);
  assert.equal((await fetch(`${base}/assets`, { headers: { Authorization: 'Bearer wrong' } })).status, 401);
  assert.deepEqual(await (await fetch(`${base}/health`, { headers })).json(), { ok: true, service: 'dev-asset-vault' });
  const result = await fetch(`${base}/assets?${new URLSearchParams({
    q: '森林', status: 'approved', favorite: '1', minRating: '5', tag: '场景', projectId: 'game', categoryId: 'scenes',
  })}`, { headers });
  const body = await result.json();
  assert.equal(body.total, 1);
  assert.equal(body.assets[0].source, original);
  assert.equal((await fetch(`${base}/assets/forest`, { headers })).status, 200);
  assert.equal((await fetch(`${base}/assets/absent`, { headers })).status, 404);
  assert.equal((await fetch(`${base}/assets?favorite=maybe`, { headers })).status, 400);
  assert.equal((await fetch(`${base}/assets?shared=false`, { headers })).status, 400);
  assert.equal((await fetch(`${base}/assets/forest`, { method: 'PATCH', headers })).status, 400);
  assert.equal((await fetch(`${base}/assets/forest`, {
    method: 'PATCH', headers, body: JSON.stringify({ shared: true }),
  })).status, 400);
  assert.equal((await fetch(`${base}/assets/forest`, { method: 'DELETE', headers })).status, 405);
});

test('MCP and HTTP writes respect the native process lock and require an approved batch', { timeout: 10_000 }, async t => {
  const helper = process.env.ASSETCRATE_LIBRARY_CLI;
  if (!helper) return t.skip('Set ASSETCRATE_LIBRARY_CLI to a built macOS library helper.');
  const { db, index, profile } = createLibrary(t);
  const client = new Client({ name: 'assetcrate-writer-test', version: '1.0.0' });
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [fileURLToPath(new URL('../dist/index.js', import.meta.url))],
    env: { ASSETCRATE_INDEX: index, ASSETCRATE_LIBRARY_CLI: helper },
  });
  t.after(() => client.close());
  await client.connect(transport);
  const lock = new DatabaseSync(join(profile, '.assetcrate-writer.sqlite'));
  t.after(() => lock.close());
  lock.exec('BEGIN EXCLUSIVE');
  const call = (name, args) => client.callTool({ name, arguments: args });
  const request = { assetIds: ['forest'], addTags: ['new tag'], placement: { projectId: 'game', categoryId: 'scenes' } };
  const blocked = await call('propose_changes', request);
  assert.ok(blocked.isError);
  assert.match(blocked.content[0].text, /素材库正在使用/);
  lock.exec('ROLLBACK');

  const proposed = await call('propose_changes', request);
  assert.ok(!proposed.isError, JSON.stringify(proposed.content));
  const batch = proposed.structuredContent.batch;
  assert.equal(batch.status, 'proposed');
  assert.equal(batch.projects[0].id, 'game');
  assert.equal(batch.entries.length, 1);
  const applied = await call('apply_changes', { batchId: batch.id });
  assert.ok(applied.isError);
  assert.match(applied.content[0].text, /approve this batch/);
  const indexed = openLibrary(index).getAsset('forest');
  assert.deepEqual(indexed.tags, ['Écorce', '场景']);
  assert.equal(indexed.memberships[0].categoryId, 'woodland');

  const destination = join(profile, 'game assets');
  mkdirSync(destination);
  const cave = join(profile, 'cave.png');
  writeFileSync(cave, 'inbox asset');
  db.prepare("UPDATE assets SET file_path = ? WHERE id = 'cave'").run(cave);
  db.prepare("UPDATE assets SET sha256 = ? WHERE id = 'forest'").run(createHash('sha256').update('original image').digest('hex'));
  const sync = await call('sync_project_assets', { projectId: 'game', destination, manifest: 'json' });
  assert.ok(!sync.isError, JSON.stringify(sync.content));
  assert.equal(sync.structuredContent.copied, 2);
  assert.deepEqual(sync.structuredContent.resources.map(asset => asset.assetId).sort(), ['cave', 'forest']);
  assert.equal(sync.structuredContent.manifestPath, 'Game/assetcrate-assets.json');

  const incrementalDestination = join(profile, 'incremental assets');
  mkdirSync(incrementalDestination);
  const incrementalRequest = { projectId: 'game', destination: incrementalDestination, manifest: 'json' };
  const preview = await call('sync_project_assets', { ...incrementalRequest, mode: 'preview' });
  assert.ok(!preview.isError, JSON.stringify(preview.content));
  assert.deepEqual(preview.structuredContent.entries.map(asset => asset.status), ['added', 'added']);
  assert.deepEqual(readdirSync(incrementalDestination), []);

  const added = await call('sync_project_assets', { ...incrementalRequest, mode: 'incremental' });
  assert.ok(!added.isError, JSON.stringify(added.content));
  assert.equal(added.structuredContent.added, 2, JSON.stringify(added.structuredContent.problems));
  const paths = Object.fromEntries(added.structuredContent.resources.map(asset => [
    asset.assetId, join(incrementalDestination, asset.path),
  ]));
  writeFileSync(paths.forest, 'engineering edit');
  writeFileSync(cave, 'new source revision');
  const checked = await call('sync_project_assets', { ...incrementalRequest, mode: 'preview' });
  assert.deepEqual(Object.fromEntries(checked.structuredContent.entries.map(asset => [asset.assetId, asset.status])), {
    cave: 'updated', forest: 'conflict',
  });
  const appliedSync = await call('sync_project_assets', { ...incrementalRequest, mode: 'incremental' });
  assert.ok(!appliedSync.isError, JSON.stringify(appliedSync.content));
  assert.equal(appliedSync.structuredContent.updated, 1);
  assert.equal(appliedSync.structuredContent.skipped, 1);
  assert.equal(readFileSync(paths.cave, 'utf8'), 'new source revision');
  assert.equal(readFileSync(paths.forest, 'utf8'), 'engineering edit');

  // Phase 8.1: list_sync_targets, targetId resolution without destination, and inline filter/layout/naming rules.
  const listedTargets = await call('list_sync_targets', { projectId: 'game' });
  assert.ok(!listedTargets.isError, JSON.stringify(listedTargets.content));
  assert.equal(listedTargets.structuredContent.targets.length, 1);
  const savedTarget = listedTargets.structuredContent.targets[0];
  assert.equal(savedTarget.destination, incrementalDestination);
  assert.equal(savedTarget.manifest, 'json');

  const targetPreview = await call('sync_project_assets', { projectId: 'game', targetId: savedTarget.id, mode: 'preview' });
  assert.ok(!targetPreview.isError, JSON.stringify(targetPreview.content));
  assert.deepEqual(Object.fromEntries(targetPreview.structuredContent.entries.map(asset => [asset.assetId, asset.status])), {
    cave: 'unchanged', forest: 'conflict',
  });

  const filteredDestination = join(profile, 'filtered assets');
  mkdirSync(filteredDestination);
  const filteredSync = await call('sync_project_assets', {
    projectId: 'game',
    destination: filteredDestination,
    manifest: 'json',
    mode: 'incremental',
    filters: { excludeTags: ['Écorce'] },
    layout: 'flat',
    naming: 'kebabCase',
  });
  assert.ok(!filteredSync.isError, JSON.stringify(filteredSync.content));
  assert.equal(filteredSync.structuredContent.added, 1);
  assert.equal(filteredSync.structuredContent.resources[0].assetId, 'cave');
  assert.equal(filteredSync.structuredContent.resources[0].path, 'cave.png');
  assert.equal(filteredSync.structuredContent.manifestPath, 'assetcrate-assets.json');

  const updatedTargets = await call('list_sync_targets', { projectId: 'game' });
  assert.equal(updatedTargets.structuredContent.targets.length, 2);
  const flatTarget = updatedTargets.structuredContent.targets.find(item => item.destination === filteredDestination);
  assert.equal(flatTarget.layout, 'flat');
  assert.equal(flatTarget.naming, 'kebabCase');
  assert.deepEqual(flatTarget.filters.excludeTags, ['Écorce']);

  const invalidSync = await call('sync_project_assets', { projectId: 'game', mode: 'preview' });
  assert.ok(invalidSync.isError);

  // Phase 8.2: transform preset (JPEG + retina2x + stripMetadata) via MCP and list_sync_targets round-trip.
  const validPng = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAADklEQVR4nGNgGAWjAAQAAAEAAAG/0K3MAAAAAElFTkSuQmCC',
    'base64',
  );
  writeFileSync(cave, validPng);
  const transformDestination = join(profile, 'transformed assets');
  mkdirSync(transformDestination);
  const transformedSync = await call('sync_project_assets', {
    projectId: 'game',
    destination: transformDestination,
    manifest: 'json',
    mode: 'incremental',
    filters: { excludeTags: ['Écorce'] },
    layout: 'flat',
    naming: 'kebabCase',
    transform: { imageFormat: 'jpeg', quality: 0.8, maxDimension: 4, stripMetadata: true, scaleSet: 'retina2x' },
  });
  assert.ok(!transformedSync.isError, JSON.stringify(transformedSync.content));
  assert.equal(transformedSync.structuredContent.added, 2, JSON.stringify(transformedSync.structuredContent.problems));
  assert.deepEqual(transformedSync.structuredContent.resources.map(asset => asset.path).sort(), ['cave.jpg', 'cave@2x.jpg']);
  const allTargets = await call('list_sync_targets', { projectId: 'game' });
  const transformTarget = allTargets.structuredContent.targets.find(item => item.destination === transformDestination);
  assert.equal(transformTarget.transform.imageFormat, 'jpeg');
  assert.equal(transformTarget.transform.scaleSet, 'retina2x');
  assert.equal(transformTarget.transform.stripMetadata, true);
  const repeatTransformPreview = await call('sync_project_assets', {
    projectId: 'game',
    targetId: transformTarget.id,
    mode: 'preview',
  });
  assert.ok(!repeatTransformPreview.isError, JSON.stringify(repeatTransformPreview.content));
  assert.deepEqual(repeatTransformPreview.structuredContent.entries.map(entry => entry.status), ['unchanged', 'unchanged']);

  // Phase 10.1: project_sync_status aggregates read-only preview across all saved targets and isolates target errors.
  const syncStatus = await call('project_sync_status', { projectId: 'game' });
  assert.ok(!syncStatus.isError, JSON.stringify(syncStatus.content));
  assert.deepEqual(syncStatus.structuredContent.summary, {
    totalTargets: 3,
    upToDate: 1,
    withChanges: 1,
    withConflicts: 1,
    withErrors: 0,
  });
  const byDest = Object.fromEntries(syncStatus.structuredContent.targets.map(item => [item.target.destination, item]));
  assert.equal(byDest[transformDestination].status, 'up_to_date');
  assert.deepEqual(byDest[transformDestination].counts, { added: 0, updated: 0, unchanged: 2, conflict: 0, removed: 0 });
  assert.deepEqual(byDest[transformDestination].changes, []);
  assert.equal(byDest[filteredDestination].status, 'changes_pending');
  assert.equal(byDest[filteredDestination].counts.updated, 1);
  assert.equal(byDest[filteredDestination].changes.length, 1);
  assert.equal(byDest[filteredDestination].changes[0].assetId, 'cave');
  assert.equal(byDest[filteredDestination].changes[0].status, 'updated');
  assert.equal(byDest[incrementalDestination].status, 'conflicts');
  assert.equal(byDest[incrementalDestination].counts.conflict, 1);
  assert.equal(byDest[incrementalDestination].counts.updated, 1);
  assert.equal(byDest[incrementalDestination].changes.length, 2);
  // Engineering directories remain untouched after read-only sync status inspection.
  assert.equal(readFileSync(paths.forest, 'utf8'), 'engineering edit');
  assert.equal(readFileSync(join(filteredDestination, 'cave.png'), 'utf8'), 'new source revision');

  const singleTargetStatus = await call('project_sync_status', { projectId: 'game', targetId: transformTarget.id });
  assert.ok(!singleTargetStatus.isError, JSON.stringify(singleTargetStatus.content));
  assert.deepEqual(singleTargetStatus.structuredContent.summary, {
    totalTargets: 1,
    upToDate: 1,
    withChanges: 0,
    withConflicts: 0,
    withErrors: 0,
  });

  // Missing target directory is reported as per-target error without aborting other targets.
  rmSync(filteredDestination, { recursive: true, force: true });
  const partialErrorStatus = await call('project_sync_status', { projectId: 'game' });
  assert.ok(!partialErrorStatus.isError, JSON.stringify(partialErrorStatus.content));
  assert.deepEqual(partialErrorStatus.structuredContent.summary, {
    totalTargets: 3,
    upToDate: 1,
    withChanges: 0,
    withConflicts: 1,
    withErrors: 1,
  });
  const byDestAfter = Object.fromEntries(partialErrorStatus.structuredContent.targets.map(item => [item.target.destination, item]));
  assert.equal(byDestAfter[filteredDestination].status, 'error');
  assert.ok(typeof byDestAfter[filteredDestination].error === 'string' && byDestAfter[filteredDestination].error.length > 0);
  assert.equal(byDestAfter[transformDestination].status, 'up_to_date');
  assert.equal(byDestAfter[incrementalDestination].status, 'conflicts');

  const api = startHttpApi(openLibrary(index), { port: 0, token: 'integration-test-token' });
  t.after(() => new Promise((resolve, reject) => api.close(error => error ? reject(error) : resolve())));
  await once(api, 'listening');
  const base = `http://127.0.0.1:${api.address().port}`;
  const headers = { Authorization: 'Bearer integration-test-token', 'Content-Type': 'application/json' };
  const patch = await fetch(`${base}/api/assets/forest`, { method: 'PATCH', headers, body: JSON.stringify({ notes: 'review me' }) });
  assert.equal(patch.status, 202);
  const patchResult = await patch.json();
  assert.equal(patch.headers.get('location'), `/api/changes/${patchResult.batch.id}/apply`);
  assert.equal((await fetch(`${base}${patch.headers.get('location')}`, { method: 'POST', headers })).status, 409);
  assert.equal(openLibrary(index).getAsset('forest').notes, '森林素材');
});

test('Phase 10.2 end-to-end MCP import and original-update proposals enforce approval, sync awareness, and safe undo', { timeout: 20_000 }, async t => {
  const helper = process.env.ASSETCRATE_LIBRARY_CLI;
  if (!helper) return t.skip('Set ASSETCRATE_LIBRARY_CLI to a built macOS library helper.');
  const { db, index, profile } = createLibrary(t);
  const client = new Client({ name: 'assetcrate-phase10-test', version: '1.0.0' });
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [fileURLToPath(new URL('../dist/index.js', import.meta.url))],
    env: { ASSETCRATE_INDEX: index, ASSETCRATE_LIBRARY_CLI: helper },
  });
  t.after(() => client.close());
  await client.connect(transport);
  const call = (name, args) => client.callTool({ name, arguments: args });

  const pngBase = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAADklEQVR4nGNgGAWjAAQAAAEAAAG/0K3MAAAAAElFTkSuQmCC',
    'base64',
  );
  const pngRed = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzEcQCukw/x0F8jngAAAABJRU5ErkJggg==',
    'base64',
  );
  const heroV1 = join(profile, 'ai_hero.png');
  const heroV2 = join(profile, 'ai_hero_v2.png');
  const seedFile = join(profile, 'ai_seed.png');
  const seedDup = join(profile, 'ai_seed_copy.png');
  const invalidTxt = join(profile, 'readme.txt');
  const symlinkPng = join(profile, 'link_hero.png');
  writeFileSync(seedFile, Buffer.concat([pngBase, Buffer.from([1])]));
  writeFileSync(seedDup, Buffer.concat([pngBase, Buffer.from([1])]));
  writeFileSync(heroV1, Buffer.concat([pngBase, Buffer.from([2])]));
  writeFileSync(heroV2, pngRed);
  writeFileSync(invalidTxt, 'unsupported');
  symlinkSync(heroV1, symlinkPng);

  // Write-lock contention is honored by propose_import_assets.
  const lock = new DatabaseSync(join(profile, '.assetcrate-writer.sqlite'));
  t.after(() => lock.close());
  lock.exec('BEGIN EXCLUSIVE');
  const locked = await call('propose_import_assets', { files: [seedFile] });
  assert.ok(locked.isError);
  assert.match(locked.content[0].text, /素材库正在使用/);
  lock.exec('ROLLBACK');

  // Unsupported format and symlink are rejected.
  assert.ok((await call('propose_import_assets', { files: [invalidTxt] })).isError);
  assert.ok((await call('propose_import_assets', { files: [symlinkPng] })).isError);

  // 1. Propose importing seedFile (no project yet), verify approval gate, approve, and apply.
  const seedProposal = await call('propose_import_assets', { files: [seedFile], tags: ['AI'] });
  assert.ok(!seedProposal.isError, JSON.stringify(seedProposal.content));
  const seedBatch = seedProposal.structuredContent.batch;
  assert.equal(seedBatch.kind, 'importAssets');
  assert.equal(seedBatch.status, 'proposed');
  const unapprovedApply = await call('apply_changes', { batchId: seedBatch.id });
  assert.ok(unapprovedApply.isError);
  assert.match(unapprovedApply.content[0].text, /approve this batch/);

  db.prepare("UPDATE assetcrate_agent_batches SET status = 'approved' WHERE id = ?").run(seedBatch.id);
  const seedApplied = await call('apply_changes', { batchId: seedBatch.id });
  assert.ok(!seedApplied.isError, JSON.stringify(seedApplied.content));
  const seedAssetId = seedApplied.structuredContent.batch.imports[0].appliedAssetId;
  assert.ok(seedAssetId);

  // 2. Propose importing heroV1 (new) + seedDup (duplicate of seedFile) into project 'game' / 'scenes'.
  const batchProposal = await call('propose_import_assets', {
    files: [heroV1, seedDup],
    placement: { projectId: 'game', categoryId: 'scenes' },
    tags: ['AI', '主角'],
    rating: 4,
    favorite: true,
    notes: 'MCP 提案入库',
  });
  assert.ok(!batchProposal.isError, JSON.stringify(batchProposal.content));
  const importBatch = batchProposal.structuredContent.batch;
  assert.equal(importBatch.imports.length, 2);
  assert.equal(importBatch.imports[0].duplicateAssetId, undefined);
  assert.equal(importBatch.imports[1].duplicateAssetId, seedAssetId);

  db.prepare("UPDATE assetcrate_agent_batches SET status = 'approved' WHERE id = ?").run(importBatch.id);
  const importApplied = await call('apply_changes', { batchId: importBatch.id });
  assert.ok(!importApplied.isError, JSON.stringify(importApplied.content));
  const heroAssetId = importApplied.structuredContent.batch.imports[0].appliedAssetId;
  assert.equal(importApplied.structuredContent.batch.imports[0].appliedAction, 'imported');
  assert.equal(importApplied.structuredContent.batch.imports[1].appliedAction, 'linked');
  assert.equal(importApplied.structuredContent.batch.imports[1].appliedAssetId, seedAssetId);

  const heroAsset = await call('get_asset', { id: heroAssetId });
  assert.ok(!heroAsset.isError, JSON.stringify(heroAsset.content));
  assert.equal(heroAsset.structuredContent.asset.currentVersion, 1);
  assert.equal(heroAsset.structuredContent.asset.versionCount, 1);
  assert.deepEqual(heroAsset.structuredContent.asset.tags, ['AI', '主角']);
  assert.equal(heroAsset.structuredContent.asset.rating, 4);

  // 3. Deliver 'AI'-tagged assets to an engineering directory with Phase 8 transform preset.
  const engDir = join(profile, 'phase10-eng');
  mkdirSync(engDir);
  const firstSync = await call('sync_project_assets', {
    projectId: 'game',
    destination: engDir,
    manifest: 'json',
    mode: 'incremental',
    filters: { includeTags: ['主角'] },
    layout: 'flat',
    naming: 'kebabCase',
    transform: { imageFormat: 'jpeg', quality: 0.85, stripMetadata: true, scaleSet: 'retina2x' },
  });
  assert.ok(!firstSync.isError, JSON.stringify(firstSync.content));
  assert.equal(firstSync.structuredContent.added, 2);
  const targetId = (await call('list_sync_targets', { projectId: 'game' })).structuredContent.targets[0].id;
  const beforeUpdateStatus = await call('project_sync_status', { projectId: 'game', targetId });
  assert.equal(beforeUpdateStatus.structuredContent.summary.upToDate, 1);

  // 4. Propose updating hero original -> tamper source before apply -> must fail cleanly.
  const tamperedProposal = await call('propose_update_original', {
    assetId: heroAssetId,
    sourcePath: heroV2,
    note: '篡改测试',
  });
  assert.ok(!tamperedProposal.isError, JSON.stringify(tamperedProposal.content));
  const tamperedId = tamperedProposal.structuredContent.batch.id;
  db.prepare("UPDATE assetcrate_agent_batches SET status = 'approved' WHERE id = ?").run(tamperedId);
  writeFileSync(heroV2, Buffer.concat([pngBase, Buffer.from([9, 9, 9])]));
  const tamperedApply = await call('apply_changes', { batchId: tamperedId });
  assert.ok(tamperedApply.isError);
  assert.equal((await call('get_asset', { id: heroAssetId })).structuredContent.asset.currentVersion, 1);

  // 5. Re-propose update, approve, apply -> verify v2, list_asset_versions, and project_sync_status drift detection.
  writeFileSync(heroV2, pngRed);
  const updateProposal = await call('propose_update_original', {
    assetId: heroAssetId,
    sourcePath: heroV2,
    note: 'AI 迭代高光版',
  });
  assert.ok(!updateProposal.isError, JSON.stringify(updateProposal.content));
  const updateBatchId = updateProposal.structuredContent.batch.id;
  db.prepare("UPDATE assetcrate_agent_batches SET status = 'approved' WHERE id = ?").run(updateBatchId);
  const updateApplied = await call('apply_changes', { batchId: updateBatchId });
  assert.ok(!updateApplied.isError, JSON.stringify(updateApplied.content));
  assert.equal(updateApplied.structuredContent.batch.originalUpdate.appliedVersion, 2);

  const versions = await call('list_asset_versions', { assetId: heroAssetId });
  assert.ok(!versions.isError, JSON.stringify(versions.content));
  assert.equal(versions.structuredContent.currentVersion, 2);
  assert.equal(versions.structuredContent.versions.length, 2);
  assert.equal(versions.structuredContent.versions[1].note, 'AI 迭代高光版');
  assert.ok(versions.structuredContent.versions[0].snapshotPath);
  assert.ok(versions.structuredContent.versions[1].snapshotPath);

  const driftStatus = await call('project_sync_status', { projectId: 'game', targetId });
  assert.ok(!driftStatus.isError, JSON.stringify(driftStatus.content));
  assert.equal(driftStatus.structuredContent.summary.withChanges, 1);
  assert.equal(driftStatus.structuredContent.targets[0].counts.updated, 2);
  assert.equal(driftStatus.structuredContent.targets[0].changes[0].sourceVersion, 2);
  assert.equal(driftStatus.structuredContent.targets[0].changes[0].deliveredVersion, 1);

  // Incremental delivery brings engineering target back up to date.
  const secondSync = await call('sync_project_assets', { projectId: 'game', targetId, mode: 'incremental' });
  assert.ok(!secondSync.isError, JSON.stringify(secondSync.content));
  assert.equal(secondSync.structuredContent.updated, 2);
  const syncedStatus = await call('project_sync_status', { projectId: 'game', targetId });
  assert.equal(syncedStatus.structuredContent.summary.upToDate, 1);

  // 6. Approve undo for original update -> restores v1 as v3 preserving audit history.
  db.prepare("UPDATE assetcrate_agent_batches SET status = 'undoApproved' WHERE id = ?").run(updateBatchId);
  const updateUndone = await call('undo_changes', { batchId: updateBatchId });
  assert.ok(!updateUndone.isError, JSON.stringify(updateUndone.content));
  assert.equal(updateUndone.structuredContent.batch.status, 'undone');
  assert.equal(updateUndone.structuredContent.batch.originalUpdate.restoredVersion, 3);
  const afterUndoVersions = await call('list_asset_versions', { assetId: heroAssetId });
  assert.equal(afterUndoVersions.structuredContent.currentVersion, 3);
  assert.equal(afterUndoVersions.structuredContent.versions[2].restoredFrom, 1);

  // 7. Import undo refuses when asset was later versioned, and succeeds cleanly on an unedited import.
  db.prepare("UPDATE assetcrate_agent_batches SET status = 'undoApproved' WHERE id = ?").run(importBatch.id);
  const blockedImportUndo = await call('undo_changes', { batchId: importBatch.id });
  assert.ok(blockedImportUndo.isError);

  const tempIcon = join(profile, 'temp_icon.png');
  writeFileSync(tempIcon, Buffer.concat([pngRed, Buffer.from([7])]));
  const tempProposal = await call('propose_import_assets', { files: [tempIcon], tags: ['临时'] });
  assert.ok(!tempProposal.isError, JSON.stringify(tempProposal.content));
  const tempBatchId = tempProposal.structuredContent.batch.id;
  db.prepare("UPDATE assetcrate_agent_batches SET status = 'approved' WHERE id = ?").run(tempBatchId);
  const tempApplied = await call('apply_changes', { batchId: tempBatchId });
  assert.ok(!tempApplied.isError, JSON.stringify(tempApplied.content));
  const tempAssetId = tempApplied.structuredContent.batch.imports[0].appliedAssetId;
  assert.equal((await call('get_asset', { id: tempAssetId })).structuredContent.asset.id, tempAssetId);

  db.prepare("UPDATE assetcrate_agent_batches SET status = 'undoApproved' WHERE id = ?").run(tempBatchId);
  const tempUndone = await call('undo_changes', { batchId: tempBatchId });
  assert.ok(!tempUndone.isError, JSON.stringify(tempUndone.content));
  assert.equal(tempUndone.structuredContent.batch.status, 'undone');
  assert.equal((await call('get_asset', { id: tempAssetId })).isError, true);
});
