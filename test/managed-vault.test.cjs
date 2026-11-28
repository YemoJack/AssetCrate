const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const initSqlJs = require('sql.js');
const { createAssetService } = require('../electron/asset-service.cjs');
const { computeFileSha256, mapFsError, safeMoveFile, safeCopyToDirectory } = require('../electron/fs-utils.cjs');

function temporaryLibrary(t) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'devasset-managed-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const userData = path.join(root, 'profile');
  const files = path.join(root, 'files');
  fs.mkdirSync(files);
  const trashed = [];
  const options = {
    userData,
    createThumbnail(source, destination) {
      const contents = fs.readFileSync(source);
      if (contents.length === 0) return null;
      fs.writeFileSync(destination, contents);
      return { width: 32, height: 16 };
    },
    async trashItem(filename) {
      trashed.push(filename);
      fs.unlinkSync(filename);
    },
  };
  return { root, files, userData, options, trashed };
}

test('managed copy import recursively ingests images, deduplicates content and survives external removal', async (t) => {
  const { files, root, options, trashed } = temporaryLibrary(t);
  const subfolder = path.join(files, 'project');
  fs.mkdirSync(subfolder);
  const first = path.join(files, 'original.png');
  const duplicate = path.join(subfolder, '同一素材.png');
  fs.writeFileSync(first, 'image fixture');
  fs.copyFileSync(first, duplicate);
  fs.writeFileSync(path.join(subfolder, 'ignore.txt'), 'not an image');
  const service = await createAssetService(options);
  const { assets, skipped, failed } = await service.importPaths([files]);
  assert.equal(assets.length, 1);
  assert.equal(skipped, 1);
  assert.equal(failed, 0);
  const [asset] = assets;
  assert.equal(asset.storageMode, 'managed');
  assert.ok(asset.source.startsWith(path.join(options.userData, 'vault', 'assets') + path.sep));
  assert.equal(asset.sha256, await computeFileSha256(first));
  assert.ok(fs.existsSync(first) && fs.existsSync(duplicate));
  fs.unlinkSync(asset.originalSourcePath);
  const target = path.join(root, 'export');
  fs.mkdirSync(target);
  fs.writeFileSync(path.join(target, asset.name), 'keep');
  const exported = await service.exportAssets([asset.id], target);
  assert.equal(exported.errors.length, 0);
  assert.match(path.basename(exported.paths[0]), / \(1\)\.png$/);
  assert.equal(fs.readFileSync(exported.paths[0], 'utf8'), 'image fixture');
  assert.equal(await service.updateAsset(asset.id, { notes: 'persisted', tags: ['角色'], rating: 4 }).then((item) => item.rating), 4);
  const restarted = await createAssetService(options);
  assert.equal(restarted.getAsset(asset.id).fileStatus, 'ok');
  assert.equal(restarted.queryAssets({ query: '角色', minRating: 4 }).assets[0].id, asset.id);
  assert.equal(restarted.getAssetFile(asset.id).filePath, asset.source);
  assert.deepEqual(await restarted.deleteAssets([asset.id]), { deletedIds: [asset.id], errors: [] });
  assert.deepEqual(trashed, [asset.source]);
  assert.equal(restarted.getAsset(asset.id), null);
});

test('move import preserves a verified managed copy when deleting the source is denied', async (t) => {
  const { files, options } = temporaryLibrary(t);
  const removable = path.join(files, 'removable.png');
  const protectedSource = path.join(files, 'protected.png');
  fs.writeFileSync(removable, 'first image');
  fs.writeFileSync(protectedSource, 'second image');
  const realUnlink = fs.unlinkSync;
  t.mock.method(fs, 'unlinkSync', (filename) => {
    if (filename === protectedSource) throw Object.assign(new Error('denied'), { code: 'EPERM' });
    return realUnlink(filename);
  });
  const service = await createAssetService(options);
  const result = await service.importPaths([removable, protectedSource], 'move');
  assert.equal(result.assets.length, 2);
  assert.equal(result.failed, 0);
  assert.equal(result.warnings[0].code, 'PERMISSION_DENIED');
  assert.equal(fs.existsSync(removable), false);
  assert.equal(fs.readFileSync(protectedSource, 'utf8'), 'second image');
  assert.equal(fs.readFileSync(result.assets[1].source, 'utf8'), 'second image');
});

test('legacy schema migrates available records in place and retains missing and external records', async (t) => {
  const { files, userData, options, trashed } = temporaryLibrary(t);
  const source = path.join(files, 'legacy.png');
  const missing = path.join(files, 'missing.png');
  const external = path.join(files, 'leave.png');
  fs.writeFileSync(source, 'legacy');
  fs.writeFileSync(external, 'will stay external');
  fs.mkdirSync(userData);
  const SQL = await initSqlJs();
  const database = new SQL.Database();
  database.run(`CREATE TABLE assets (id TEXT PRIMARY KEY, name TEXT, file_path TEXT, mime_type TEXT,
    size INTEGER, width INTEGER, height INTEGER, thumbnail_path TEXT, review_status TEXT,
    rating INTEGER, favorite INTEGER, notes TEXT, tags_json TEXT, imported_at INTEGER)`);
  for (const [id, file] of [['legacy', source], ['missing', missing], ['external', external]]) {
    database.run("INSERT INTO assets VALUES (?, ?, ?, 'image/png', 6, 32, 16, '', 'approved', 5, 1, 'keep', '[\"角色\"]', 42)", [id, path.basename(file), file]);
  }
  fs.writeFileSync(path.join(userData, 'dev-asset-vault.sqlite'), database.export());
  database.close();
  const service = await createAssetService(options);
  assert.deepEqual(await service.deleteAssets(['external']), { deletedIds: ['external'], errors: [] });
  assert.ok(fs.existsSync(external));
  assert.equal(service.getAsset('legacy').storageMode, 'legacy_external');
  const result = await service.migrateLegacyAssets();
  assert.equal(result.missing, 1);
  assert.equal(result.failed, 0);
  assert.equal(result.assets[0].id, 'legacy');
  assert.equal(result.assets[0].rating, 5);
  assert.equal(result.assets[0].favorite, true);
  assert.equal(result.assets[0].notes, 'keep');
  assert.deepEqual(result.assets[0].tags, ['角色']);
  assert.equal(result.assets[0].originalSourcePath, source);
  assert.ok(fs.existsSync(source));
  assert.deepEqual(trashed, []);
  const reopened = await createAssetService(options);
  assert.equal(reopened.getAsset('missing').fileStatus, 'missing');
  assert.equal(reopened.getAsset('legacy').storageMode, 'managed');
  assert.equal((await reopened.migrateLegacyAssets()).assets.length, 0);
});

test('safe move falls back across volumes and copies exports without overwriting', async (t) => {
  const { files, root } = temporaryLibrary(t);
  const source = path.join(files, 'image.png');
  const destination = path.join(root, 'image.png');
  fs.writeFileSync(source, 'source');
  const rename = fs.promises.rename;
  const simulated = t.mock.method(fs.promises, 'rename', (from, to) => {
    if (from === source) throw Object.assign(new Error('different disk'), { code: 'EXDEV' });
    return rename(from, to);
  });
  await safeMoveFile(source, destination);
  assert.equal(simulated.mock.callCount(), 2);
  assert.equal(fs.existsSync(source), false);
  assert.equal(fs.readFileSync(destination, 'utf8'), 'source');
  fs.writeFileSync(source, 'new source');
  await assert.rejects(safeMoveFile(source, destination), { code: 'EEXIST' });
  await assert.rejects(safeCopyToDirectory(source, root, 'image.png', { renameOnConflict: false }), { code: 'EEXIST' });
  assert.equal(await safeCopyToDirectory(source, root), path.join(root, 'image (1).png'));
  assert.equal(fs.readFileSync(destination, 'utf8'), 'source');
  assert.equal(mapFsError({ code: 'EACCES' }).code, 'PERMISSION_DENIED');
});

test('a trash permission failure restores the index and keeps the managed file', async (t) => {
  const { files, options } = temporaryLibrary(t);
  options.trashItem = async () => { throw Object.assign(new Error('denied'), { code: 'EPERM' }); };
  const original = path.join(files, 'asset.png');
  fs.writeFileSync(original, 'fixture');
  const library = await createAssetService(options);
  const { assets: [asset] } = await library.importPaths([original]);
  const result = await library.deleteAssets([asset.id]);
  assert.deepEqual(result.deletedIds, []);
  assert.equal(result.errors[0].code, 'PERMISSION_DENIED');
  assert.ok(fs.existsSync(asset.source));
  assert.ok(fs.existsSync(original));
  const restarted = await createAssetService(options);
  assert.deepEqual(restarted.getAsset(asset.id), asset);
});

test('changing the vault folder moves existing originals and persists its selection across restarts', async (t) => {
  const { root, files, userData, options } = temporaryLibrary(t);
  const source = path.join(files, 'asset.png');
  const target = path.join(root, 'new-vault');
  fs.writeFileSync(source, 'managed fixture');
  fs.mkdirSync(path.join(target, 'assets'), { recursive: true });
  const library = await createAssetService(options);
  const originalRoot = library.getVaultInfo().vaultPath;
  const configPath = path.join(userData, 'config.json');
  const { assets: [asset] } = await library.importPaths([source]);
  const annotated = await library.updateAsset(asset.id, { rating: 4, tags: ['保留'] });

  assert.deepEqual(await library.changeVaultLocation(target), { vaultPath: target, copiedCount: 1, changed: true, cleanupErrors: [] });
  const relocated = library.getAsset(asset.id);
  assert.deepEqual(relocated, { ...annotated, source: path.join(target, annotated.libraryPath) });
  assert.equal(fs.readFileSync(relocated.source, 'utf8'), 'managed fixture');
  assert.equal(fs.existsSync(asset.source), false);
  assert.equal(fs.existsSync(originalRoot), false);
  assert.equal(fs.readFileSync(source, 'utf8'), 'managed fixture');
  assert.equal(JSON.parse(fs.readFileSync(configPath, 'utf8')).vaultPath, target);

  fs.writeFileSync(configPath, JSON.stringify({ vaultPath: originalRoot }));
  const restarted = await createAssetService(options);
  assert.equal(restarted.getVaultInfo().vaultPath, target);
  assert.deepEqual(restarted.getAsset(asset.id), relocated);
  assert.deepEqual(await restarted.changeVaultLocation(target), { vaultPath: target, copiedCount: 0, changed: false, cleanupErrors: [] });
  assert.equal((await restarted.importPaths([source])).skipped, 1);
  const later = path.join(files, 'later.png');
  fs.writeFileSync(later, 'new fixture');
  const { assets: [added] } = await restarted.importPaths([later]);
  assert.equal(added.source, path.join(target, added.libraryPath));
});

test('failed vault relocation leaves existing data active and cleans up its partial copy', async (t) => {
  const { root, files, userData, options } = temporaryLibrary(t);
  const first = path.join(files, 'first.png');
  const second = path.join(files, 'second.png');
  const target = path.join(root, 'new-vault');
  fs.writeFileSync(first, 'first fixture');
  fs.writeFileSync(second, 'second fixture');
  fs.mkdirSync(path.join(target, 'assets'), { recursive: true });
  const occupied = path.join(target, 'assets', 'keep.png');
  fs.writeFileSync(occupied, 'unrelated file');
  const library = await createAssetService(options);
  await library.importPaths([first, second]);
  const previous = library.loadAssets();
  const previousRoot = library.getVaultInfo().vaultPath;

  await assert.rejects(library.changeVaultLocation(target), { code: 'TARGET_EXISTS' });
  assert.equal(fs.readFileSync(occupied, 'utf8'), 'unrelated file');
  fs.unlinkSync(occupied);

  const rename = fs.renameSync;
  const failure = t.mock.method(fs, 'renameSync', (from, to) => {
    if (to === path.join(userData, 'dev-asset-vault.sqlite')) throw Object.assign(new Error('write denied'), { code: 'EACCES' });
    return rename(from, to);
  });
  await assert.rejects(library.changeVaultLocation(target), { code: 'DB_ERROR' });
  failure.mock.restore();
  assert.deepEqual(fs.readdirSync(path.join(target, 'assets')), []);
  assert.equal(library.getVaultInfo().vaultPath, previousRoot);
  assert.deepEqual(library.loadAssets(), previous);
  assert.deepEqual((await createAssetService(options)).loadAssets(), previous);
  assert.equal((await library.changeVaultLocation(target)).copiedCount, 2);
});

test('relocation retains edited old files and unrelated directories while deleting unchanged copies', async (t) => {
  const { root, files, userData, options } = temporaryLibrary(t);
  const oldRoot = path.join(root, 'Resources');
  const separateFolder = path.join(oldRoot, 'Sound');
  const target = path.join(root, 'new-vault');
  fs.mkdirSync(separateFolder, { recursive: true });
  fs.mkdirSync(target);
  fs.mkdirSync(userData);
  fs.writeFileSync(path.join(userData, 'config.json'), JSON.stringify({ vaultPath: oldRoot }));
  const first = path.join(files, 'first.png');
  const second = path.join(files, 'second.png');
  fs.writeFileSync(first, 'first fixture');
  fs.writeFileSync(second, 'second fixture');
  const library = await createAssetService(options);
  const { assets: [unchanged, edited] } = await library.importPaths([first, second]);
  const unrelated = path.join(path.dirname(unchanged.source), 'personal.txt');
  fs.writeFileSync(unrelated, 'not owned by the library');
  const rename = fs.renameSync;
  t.mock.method(fs, 'renameSync', (from, to) => {
    rename(from, to);
    if (to === path.join(userData, 'dev-asset-vault.sqlite')) fs.writeFileSync(edited.source, 'edited after copying');
  });

  const result = await library.changeVaultLocation(target);
  assert.equal(result.copiedCount, 2);
  assert.equal(result.cleanupErrors.length, 1);
  assert.equal(result.cleanupErrors[0].detail, edited.source);
  assert.equal(fs.existsSync(unchanged.source), false);
  assert.equal(fs.readFileSync(edited.source, 'utf8'), 'edited after copying');
  assert.equal(fs.readFileSync(library.getAsset(edited.id).source, 'utf8'), 'second fixture');
  assert.equal(fs.readFileSync(unrelated, 'utf8'), 'not owned by the library');
  assert.ok(fs.existsSync(separateFolder));
});

test('project import reuses a managed original and exports nested categories with collision protection', async (t) => {
  const { root, files, options } = temporaryLibrary(t);
  const service = await createAssetService(options);
  const { projectId: first } = await service.mutateProject({ type: 'createProject', name: '三国', withDefaults: true });
  const { projectId: second } = await service.mutateProject({ type: 'createProject', name: '宣传站' });
  const role = service.listProjects().categories.find((category) => category.projectId === first && category.name === '角色');
  const { categoryId: general } = await service.mutateProject({ type: 'createCategory', projectId: first, parentId: role.id, name: '武将' });
  const original = path.join(files, '关羽.png');
  const sameContent = path.join(files, '复制图.png');
  fs.writeFileSync(original, 'source image');
  fs.copyFileSync(original, sameContent);

  const firstTarget = { projectId: first, categoryId: general };
  const secondTarget = { projectId: second, categoryId: null };
  const { assets: [asset] } = await service.importPaths([original], 'copy', firstTarget);
  const reused = await service.importPaths([sameContent], 'move', secondTarget);
  assert.equal(reused.linked, 1);
  assert.equal(reused.assets.length, 0);
  assert.ok(fs.existsSync(sameContent));
  assert.equal((await service.importPaths([original], 'copy', { projectId: first, categoryId: null })).skipped, 1);
  assert.equal(service.loadAssets().length, 1);
  assert.equal(fs.readdirSync(path.join(options.userData, 'vault', 'assets')).length, 1);
  assert.equal(service.listProjects().memberships.find((member) => member.projectId === first).categoryId, general);
  await assert.rejects(service.importPaths([sameContent], 'copy', { projectId: second, categoryId: general }), /找不到该项目中的分类/);

  const exported = path.join(root, 'export');
  const nested = path.join(exported, '三国', '角色', '武将');
  fs.mkdirSync(nested, { recursive: true });
  fs.writeFileSync(path.join(nested, '关羽.png'), 'existing file');
  const result = await service.exportProject({ projectId: first, categoryId: role.id }, exported);
  assert.deepEqual(result.paths, [path.join(nested, '关羽 (1).png')]);
  assert.deepEqual(result.errors, []);
  assert.equal(fs.readFileSync(path.join(nested, '关羽.png'), 'utf8'), 'existing file');
  assert.equal(fs.readFileSync(result.paths[0], 'utf8'), 'source image');

  const movedVault = path.join(root, 'relocated');
  fs.mkdirSync(movedVault);
  await service.changeVaultLocation(movedVault);
  const restarted = await createAssetService(options);
  assert.equal(restarted.listProjects().memberships.length, 2);
  assert.ok(restarted.getAssetFile(asset.id).filePath.startsWith(movedVault));
  await restarted.mutateProject({ type: 'removeAssets', projectId: first, assetIds: [asset.id] });
  assert.deepEqual(restarted.listProjects().memberships, [{ ...secondTarget, assetId: asset.id }]);
  assert.ok(restarted.getAsset(asset.id));
  await restarted.deleteAssets([asset.id]);
  assert.deepEqual(restarted.listProjects().memberships, []);
});

test('project changes validate tree ownership and preserve assets when categories or projects are removed', async (t) => {
  const { files, options } = temporaryLibrary(t);
  const service = await createAssetService(options);
  const { projectId } = await service.mutateProject({ type: 'createProject', name: 'Project' });
  await assert.rejects(service.mutateProject({ type: 'createProject', name: 'project' }), /同名项目/);
  const { categoryId: parent } = await service.mutateProject({ type: 'createCategory', projectId, name: '角色', parentId: null });
  const { categoryId: child } = await service.mutateProject({ type: 'createCategory', projectId, name: '武将', parentId: parent });
  await assert.rejects(service.mutateProject({ type: 'editCategory', projectId, categoryId: parent, parentId: child, name: '角色' }), /子分类/);
  await assert.rejects(service.mutateProject({ type: 'createCategory', projectId, name: '角色', parentId: null }), /同名分类/);
  const image = path.join(files, 'sample.png');
  fs.writeFileSync(image, 'source image');
  const { assets: [asset] } = await service.importPaths([image]);
  await service.mutateProject({ type: 'assignAssets', projectId, categoryId: child, assetIds: [asset.id] });
  await service.mutateProject({ type: 'archiveProject', projectId, archived: true });
  await assert.rejects(service.mutateProject({ type: 'assignAssets', projectId, categoryId: null, assetIds: [asset.id] }), /已归档/);
  await service.mutateProject({ type: 'archiveProject', projectId, archived: false });
  await service.mutateProject({ type: 'deleteCategory', projectId, categoryId: parent });
  assert.deepEqual(service.listProjects().categories, []);
  assert.deepEqual(service.listProjects().memberships, [{ projectId, categoryId: null, assetId: asset.id }]);
  await service.mutateProject({ type: 'deleteProject', projectId });
  assert.deepEqual(service.listProjects(), { projects: [], categories: [], memberships: [] });
  assert.equal(service.getAsset(asset.id).id, asset.id);
});

test('shared assets reuse one original and keep independent project categories and export choices', async (t) => {
  const { root, files, options } = temporaryLibrary(t);
  const logo = path.join(files, 'logo.png');
  const map = path.join(files, 'map.png');
  fs.writeFileSync(logo, 'shared logo fixture');
  fs.writeFileSync(map, 'project map fixture');
  const service = await createAssetService(options);
  const { assets: [logoAsset, mapAsset] } = await service.importPaths([logo, map]);
  assert.equal(logoAsset.shared, false);
  const promoted = await service.importPaths([logo], 'copy', null, true);
  assert.equal(promoted.assets.length, 0);
  assert.deepEqual(promoted.sharedAssets.map(({ id, shared }) => ({ id, shared })), [{ id: logoAsset.id, shared: true }]);

  const { projectId: game } = await service.mutateProject({ type: 'createProject', name: '游戏' });
  const { projectId: site } = await service.mutateProject({ type: 'createProject', name: '网站' });
  const { categoryId: gameUI } = await service.mutateProject({ type: 'createCategory', projectId: game, name: '界面' });
  const { categoryId: siteLogo } = await service.mutateProject({ type: 'createCategory', projectId: site, name: '品牌' });
  const targets = [{ projectId: game, categoryId: gameUI }, { projectId: site, categoryId: siteLogo }];
  const assignment = { type: 'assignMultipleAssets', assetIds: [logoAsset.id], targets };
  const before = service.listProjects();
  await assert.rejects(service.mutateProject({ ...assignment, assetIds: [logoAsset.id, 'missing'] }), { code: 'FILE_NOT_FOUND' });
  assert.deepEqual(service.listProjects(), before);
  await assert.rejects(service.mutateProject({ ...assignment, targets: [targets[0], targets[0]] }), /每个项目只能/);
  await service.mutateProject(assignment);
  await service.mutateProject({ type: 'assignAssets', assetIds: [mapAsset.id], projectId: game, categoryId: gameUI });
  const reopened = await createAssetService(options);
  assert.equal(reopened.getAsset(logoAsset.id).shared, true);
  assert.equal(reopened.getAsset(logoAsset.id).source, logoAsset.source);
  assert.deepEqual(reopened.listProjects().memberships.filter(({ assetId }) => assetId === logoAsset.id)
    .map(({ projectId, categoryId }) => ({ projectId, categoryId })).sort((a, b) => a.projectId.localeCompare(b.projectId)),
  [...targets].sort((a, b) => a.projectId.localeCompare(b.projectId)));

  const output = path.join(root, 'exports');
  fs.mkdirSync(output);
  const excluded = await reopened.exportProject({ projectId: game, categoryId: gameUI, includeShared: false }, output);
  assert.deepEqual(excluded.paths.map((file) => path.relative(output, file)), [path.join('游戏', '界面', 'map.png')]);
  const included = await reopened.exportProject({ projectId: site, includeShared: true }, output);
  assert.deepEqual(included.paths.map((file) => path.relative(output, file)), [path.join('网站', '品牌', 'logo.png')]);
  await reopened.mutateProject({ type: 'removeAssets', assetIds: [logoAsset.id], projectId: game });
  assert.equal(reopened.listProjects().memberships.find(({ assetId }) => assetId === logoAsset.id).projectId, site);
  assert.equal((await reopened.updateAsset(logoAsset.id, { shared: false })).shared, false);
  assert.ok(fs.existsSync(logoAsset.source));
});
