const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const initSqlJs = require('sql.js');
const { getMimeType, isSupportedImage, normalizeAssetPatch, parseTagsJson } = require('./asset-utils.cjs');
const { fileIdentity, readFileStats, findMovedImage } = require('./asset-files.cjs');
const { appError, computeFileSha256, mapFsError, safeCopyToDirectory, safeMoveFile, sanitizeFilename } = require('./fs-utils.cjs');
const { createProjectStore, userError } = require('./project-store.cjs');

const DB_NAME = 'dev-asset-vault.sqlite';
const storeColumns = {
  file_identity: 'TEXT',
  sha256: 'TEXT',
  storage_mode: "TEXT NOT NULL DEFAULT 'legacy_external'",
  original_source_path: 'TEXT',
  file_status: "TEXT NOT NULL DEFAULT 'ok'",
  shared: 'INTEGER NOT NULL DEFAULT 0',
};

function within(directory, filename) {
  const relative = path.relative(directory, filename);
  return relative !== '' && relative !== '..' && !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative);
}

function removeDerived(filename, options = {}) {
  try {
    fs.rmSync(filename, { force: true, ...options });
  } catch (error) {
    console.warn('Unable to clean up a derived asset file', error);
  }
}

function removeEmptyDirectory(directory) {
  try {
    fs.rmdirSync(directory);
  } catch (error) {
    if (!['ENOENT', 'ENOTEMPTY', 'EEXIST'].includes(error.code)) console.warn('Unable to remove an empty vault folder', error);
  }
}

function sameFileState(before, after) {
  return after.isFile() && fileIdentity(before) === fileIdentity(after)
    && before.size === after.size && before.mtimeNs === after.mtimeNs && before.ctimeNs === after.ctimeNs;
}

function matchesFileSnapshot(filename, snapshot) {
  const actual = fs.lstatSync(filename, { bigint: true, throwIfNoEntry: false });
  return actual && sameFileState(snapshot, actual) && fs.realpathSync(filename) === filename;
}

function readVaultConfig(configPath) {
  try {
    return JSON.parse(fs.readFileSync(configPath, 'utf8'));
  } catch (error) {
    if (error.code === 'ENOENT') return {};
    throw error;
  }
}

function configureVault(userData, configPath) {
  const { vaultPath = path.join(userData, 'vault') } = readVaultConfig(configPath);
  if (typeof vaultPath !== 'string' || !path.isAbsolute(vaultPath)) throw new Error('config.json vaultPath must be an absolute path');
  fs.mkdirSync(path.join(vaultPath, 'assets'), { recursive: true });
  const resolvedVaultPath = fs.realpathSync(vaultPath);
  const assetsPath = fs.realpathSync(path.join(resolvedVaultPath, 'assets'));
  if (!within(resolvedVaultPath, assetsPath)) throw new Error('The assets directory must be inside the configured vault');
  return { vaultPath: resolvedVaultPath, assetsPath };
}

async function createAssetService({ userData, locateFile, createThumbnail, trashItem, thumbnailUrl }) {
  const configPath = path.join(userData, 'config.json');
  const databasePath = path.join(userData, DB_NAME);
  const thumbnailsPath = path.join(userData, 'thumbnails');
  fs.mkdirSync(thumbnailsPath, { recursive: true });
  const defaultVaultRoot = path.join(fs.realpathSync(userData), 'vault');
  const SQL = await initSqlJs({ locateFile });
  let database = fs.existsSync(databasePath)
    ? new SQL.Database(fs.readFileSync(databasePath)) : new SQL.Database();
  let pendingMutation = Promise.resolve();
  database.run(`CREATE TABLE IF NOT EXISTS assets (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, file_path TEXT NOT NULL, mime_type TEXT NOT NULL,
    size INTEGER NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL, thumbnail_path TEXT NOT NULL,
    review_status TEXT NOT NULL, rating INTEGER NOT NULL DEFAULT 0, favorite INTEGER NOT NULL DEFAULT 0,
    notes TEXT NOT NULL DEFAULT '', tags_json TEXT NOT NULL DEFAULT '[]', imported_at INTEGER NOT NULL
  )`);
  const columns = new Set(database.exec('PRAGMA table_info(assets)')[0].values.map((column) => column[1]));
  for (const [column, definition] of Object.entries(storeColumns)) {
    if (!columns.has(column)) database.run(`ALTER TABLE assets ADD COLUMN ${column} ${definition}`);
  }
  database.run('CREATE INDEX IF NOT EXISTS assets_sha256 ON assets(sha256)');
  const projectStore = createProjectStore({ rows, run: (sql, parameters) => database.run(sql, parameters), persist, enqueue });
  database.run(`CREATE TABLE IF NOT EXISTS vault_location (
    id INTEGER PRIMARY KEY CHECK (id = 1), root_path TEXT NOT NULL, assets_path TEXT NOT NULL
  )`);
  const recordedLocation = rows('SELECT root_path, assets_path FROM vault_location WHERE id = 1')[0];
  let { vaultPath, assetsPath } = recordedLocation
    ? { vaultPath: recordedLocation.root_path, assetsPath: recordedLocation.assets_path }
    : configureVault(userData, configPath);
  if (!recordedLocation) database.run('INSERT INTO vault_location VALUES (1, ?, ?)', [vaultPath, assetsPath]);
  database.run("UPDATE assets SET original_source_path = file_path WHERE storage_mode = 'legacy_external' AND original_source_path IS NULL");
  for (const row of rows("SELECT id, file_path FROM assets WHERE storage_mode = 'legacy_external' AND file_identity IS NULL")) {
    const stats = readFileStats(row.file_path);
    if (stats) database.run('UPDATE assets SET file_identity = ? WHERE id = ?', [fileIdentity(stats), row.id]);
  }
  saveDatabase();
  syncVaultConfig();

  function syncVaultConfig() {
    const temporaryPath = `${configPath}.${randomUUID()}.tmp`;
    try {
      const config = readVaultConfig(configPath);
      if (config.vaultPath === vaultPath) return;
      fs.writeFileSync(temporaryPath, `${JSON.stringify({ ...config, vaultPath }, null, 2)}\n`);
      fs.renameSync(temporaryPath, configPath);
    } catch (error) {
      // SQLite commits the active folder and all indexed paths together.
      removeDerived(temporaryPath);
      console.warn('Unable to mirror the active vault location to config.json', error);
    }
  }

  function saveDatabase() {
    const temporaryPath = `${databasePath}.${randomUUID()}.tmp`;
    try {
      fs.writeFileSync(temporaryPath, database.export());
      fs.renameSync(temporaryPath, databasePath);
    } catch (error) {
      removeDerived(temporaryPath);
      throw Object.assign(new Error('无法保存素材库索引', { cause: error }), { code: 'DB_ERROR', systemCode: error.code });
    }
  }

  function persist(change) {
    const previous = database.export();
    try {
      database.run('PRAGMA foreign_keys = ON');
      change();
      saveDatabase();
    } catch (error) {
      database.close();
      database = new SQL.Database(previous);
      throw error;
    }
  }

  function enqueue(operation) {
    const current = pendingMutation.then(operation);
    pendingMutation = current.catch(() => {});
    return current;
  }

  function rows(sql, params = []) {
    const statement = database.prepare(sql);
    try {
      statement.bind(params);
      const results = [];
      while (statement.step()) results.push(statement.getAsObject());
      return results;
    } finally {
      statement.free();
    }
  }

  function getRow(id) {
    return typeof id === 'string' ? rows('SELECT * FROM assets WHERE id = ?', [id])[0] : undefined;
  }

  function managedFile(row) {
    if (!within(assetsPath, row.file_path)) return null;
    const relative = path.relative(assetsPath, row.file_path);
    if (relative.split(path.sep).length !== 2 || path.dirname(relative) !== row.id) return null;
    let resolved;
    try {
      resolved = fs.realpathSync(row.file_path);
    } catch (error) {
      if (error.code === 'ENOENT' || error.code === 'ENOTDIR') return null;
      throw error;
    }
    return resolved === row.file_path && readFileStats(resolved) ? resolved : null;
  }

  function currentFile(row) {
    if (row.storage_mode === 'managed') return managedFile(row);
    const stats = readFileStats(row.file_path);
    return stats && (!row.file_identity || fileIdentity(stats) === row.file_identity) ? row.file_path : null;
  }

  function checkedFile(row) {
    try {
      return currentFile(row);
    } catch {
      return null;
    }
  }

  function thumbnailExtension(filename) {
    return getMimeType(filename) === 'image/jpeg' ? '.jpg' : '.png';
  }

  function previewUrl(row) {
    if (typeof thumbnailUrl !== 'function' || !within(thumbnailsPath, row.thumbnail_path)) return '';
    return fs.existsSync(row.thumbnail_path) ? thumbnailUrl(row) : '';
  }

  function getThumbnailFile(id) {
    const row = getRow(id);
    if (!row || !within(thumbnailsPath, row.thumbnail_path) || !fs.existsSync(row.thumbnail_path)) {
      throw Object.assign(new Error('Thumbnail not found'), { code: 'ENOENT' });
    }
    return row.thumbnail_path;
  }

  function toAsset(row) {
    const managed = row.storage_mode === 'managed';
    return {
      id: row.id, name: row.name, type: 'image', mimeType: row.mime_type, size: Number(row.size),
      width: Number(row.width), height: Number(row.height), source: row.file_path, previewUrl: previewUrl(row),
      reviewStatus: row.review_status, rating: Number(row.rating), favorite: Boolean(row.favorite), shared: Boolean(row.shared),
      notes: row.notes, tags: parseTagsJson(row.tags_json), importedAt: Number(row.imported_at),
      sha256: row.sha256, storageMode: row.storage_mode, originalSourcePath: row.original_source_path,
      fileStatus: checkedFile(row) ? 'ok' : 'missing',
      libraryPath: managed ? path.relative(vaultPath, row.file_path) : null,
    };
  }

  function loadAssets() {
    return rows('SELECT * FROM assets ORDER BY imported_at DESC, id DESC').map(toAsset);
  }

  function getAsset(id) {
    const row = getRow(id);
    return row ? toAsset(row) : null;
  }

  function queryAssets({ query = '', reviewStatus, favorite, minRating = 0, limit = 100, offset = 0, mimeType, sort = 'recent' } = {}) {
    const clauses = ['rating >= ?'];
    const params = [minRating];
    for (const [column, value] of [['review_status', reviewStatus], ['favorite', favorite === undefined ? undefined : Number(favorite)], ['mime_type', mimeType]]) {
      if (value === undefined) continue;
      clauses.push(`${column} = ?`);
      params.push(value);
    }
    const orders = new Map([
      ['recent', 'imported_at DESC'], ['oldest', 'imported_at ASC'], ['rating', 'rating DESC, imported_at DESC'],
      ['size', 'size DESC'], ['name-asc', 'name COLLATE NOCASE ASC'], ['name-desc', 'name COLLATE NOCASE DESC'],
    ]);
    const candidates = rows(`SELECT * FROM assets WHERE ${clauses.join(' AND ')} ORDER BY ${orders.get(sort) ?? orders.get('recent')}, id DESC`, params);
    const term = query.trim().toLowerCase();
    const matches = term ? candidates.filter((row) =>
      [row.name, row.notes, ...parseTagsJson(row.tags_json)].join(' ').toLowerCase().includes(term)) : candidates;
    return { assets: matches.slice(offset, offset + limit).map(toAsset), total: matches.length, limit, offset };
  }

  function updateAsset(id, changes) {
    return enqueue(() => {
      const row = getRow(id);
      if (!row) return null;
      const patch = normalizeAssetPatch(changes, row);
      const shared = typeof changes?.shared === 'boolean' ? Number(changes.shared) : row.shared;
      persist(() => database.run('UPDATE assets SET review_status = ?, rating = ?, favorite = ?, notes = ?, tags_json = ?, shared = ? WHERE id = ?',
        [patch.reviewStatus, patch.rating, patch.favorite, patch.notes, JSON.stringify(patch.tags), shared, id]));
      return getAsset(id);
    });
  }

  async function makeManagedCopy(id, source, sha256, size) {
    const directory = path.join(assetsPath, id);
    if (path.dirname(directory) !== assetsPath) throw new Error('Invalid asset directory');
    await fs.promises.mkdir(directory);
    const stagingPath = path.join(directory, `.${randomUUID()}.incoming`);
    const destination = path.join(directory, sanitizeFilename(path.basename(source)));
    try {
      await fs.promises.copyFile(source, stagingPath, fs.constants.COPYFILE_EXCL);
      const stat = await fs.promises.stat(stagingPath, { bigint: true });
      if (stat.size !== size || await computeFileSha256(stagingPath) !== sha256) {
        throw new Error('Source changed during import');
      }
      await safeMoveFile(stagingPath, destination);
      return { destination, identity: fileIdentity(stat) };
    } catch (error) {
      removeDerived(directory, { recursive: true });
      throw error;
    }
  }

  async function* collectImages(filename, result, seen) {
    try {
      if ((await fs.promises.lstat(filename)).isSymbolicLink()) return;
      const filePath = await fs.promises.realpath(filename);
      if (filePath === vaultPath || within(vaultPath, filePath) || seen.has(filePath)) return;
      seen.add(filePath);
      const stats = await fs.promises.stat(filePath, { bigint: true });
      if (stats.isDirectory()) {
        for await (const entry of await fs.promises.opendir(filePath)) {
          if (entry.isDirectory() || (entry.isFile() && isSupportedImage(entry.name))) {
            yield* collectImages(path.join(filePath, entry.name), result, seen);
          }
        }
        return;
      }
      if (!stats.isFile() || !isSupportedImage(filePath)) {
        result.skipped += 1;
        result.warnings.push(appError('UNSUPPORTED_FORMAT', undefined, path.basename(filePath)));
        return;
      }
      yield { filePath, stats };
    } catch (error) {
      result.failed += 1;
      result.errors.push(mapFsError(error));
    }
  }

  const newImportResult = () => ({ assets: [], skipped: 0, failed: 0, warnings: [], errors: [] });
  function importPaths(paths, mode = 'copy', projectTarget, share = false) {
    return enqueue(async () => {
      const result = newImportResult();
      const target = projectStore.checkImportTarget(projectTarget);
      if (target) result.linked = 0;
      const seen = new Set();
      for (const source of paths) {
        for await (const { filePath, stats } of collectImages(source, result, seen)) {
          const id = randomUUID();
          const thumbnailPath = path.join(thumbnailsPath, `${id}${thumbnailExtension(filePath)}`);
          let copy;
          try {
            const sha256 = await computeFileSha256(filePath);
            const duplicates = rows("SELECT * FROM assets WHERE sha256 = ? AND storage_mode = 'managed' ORDER BY imported_at, id", [sha256]).filter(checkedFile);
            if (duplicates.length) {
              const alreadyLinked = target && duplicates.find((asset) => projectStore.hasAsset(target.projectId, asset.id));
              const existing = alreadyLinked || duplicates[0];
              const link = target && !alreadyLinked;
              const markShared = share && !existing.shared;
              if (!link && !markShared) {
                result.skipped += 1;
                continue;
              }
              persist(() => {
                if (link) projectStore.attachNewAsset(target, existing.id);
                if (markShared) database.run('UPDATE assets SET shared = 1 WHERE id = ?', [existing.id]);
              });
              if (link) result.linked += 1;
              if (markShared) (result.sharedAssets ??= []).push(getAsset(existing.id));
              continue;
            }
            copy = await makeManagedCopy(id, filePath, sha256, stats.size);
            const dimensions = await createThumbnail(copy.destination, thumbnailPath);
            if (!dimensions) throw Object.assign(new Error('Unable to decode image'), { code: 'UNSUPPORTED_FORMAT' });
            persist(() => {
              database.run(`INSERT INTO assets (
                id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status, imported_at,
                file_identity, sha256, storage_mode, original_source_path, file_status, shared
              ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'inbox', ?, ?, ?, 'managed', ?, 'ok', ?)`, [
                id, path.basename(filePath), copy.destination, getMimeType(filePath), Number(stats.size),
                dimensions.width, dimensions.height, thumbnailPath, Date.now(), copy.identity, sha256, filePath, Number(share),
              ]);
              if (target) projectStore.attachNewAsset(target, id);
            });
            result.assets.push(getAsset(id));
          } catch (error) {
            if (copy) removeDerived(path.dirname(copy.destination), { recursive: true });
            removeDerived(thumbnailPath);
            if (error.code === 'UNSUPPORTED_FORMAT') result.skipped += 1;
            else result.failed += 1;
            (error.code === 'UNSUPPORTED_FORMAT' ? result.warnings : result.errors).push(mapFsError(error));
            continue;
          }
          if (mode === 'move') {
            try {
              const current = fs.lstatSync(filePath, { bigint: true });
              if (!current.isFile() || fileIdentity(current) !== fileIdentity(stats)
                  || current.mtimeNs !== stats.mtimeNs || current.size !== stats.size) {
                throw new Error('Source changed during import');
              }
              fs.unlinkSync(filePath);
            } catch (error) {
              result.warnings.push(mapFsError(error, '已成功入库，原文件未移除。'));
            }
          }
        }
      }
      return result;
    });
  }

  async function findLegacyFile(row) {
    const current = currentFile(row);
    if (current || !row.file_identity) return current;
    const directory = path.dirname(row.file_path);
    const directories = new Map([[directory, 2]]);
    const occupied = new Set(rows("SELECT file_path FROM assets WHERE id != ? AND storage_mode = 'legacy_external'", [row.id]).map((other) => other.file_path));
    for (const filename of occupied) {
      const parent = path.dirname(filename);
      if (!directories.has(parent)) directories.set(parent, 0);
    }
    return findMovedImage(row.file_identity, directories, (candidate) => !within(vaultPath, candidate) && !occupied.has(candidate));
  }

  function migrateLegacyAssets() {
    return enqueue(async () => {
      const result = { ...newImportResult(), missing: 0 };
      for (const row of rows("SELECT * FROM assets WHERE storage_mode = 'legacy_external' ORDER BY imported_at DESC")) {
        let copy;
        let thumbnailPath;
        try {
          const source = await findLegacyFile(row);
          if (!source) {
            if (row.file_status !== 'missing') {
              persist(() => database.run("UPDATE assets SET file_status = 'missing' WHERE id = ?", [row.id]));
            }
            result.missing += 1;
            continue;
          }
          const stats = fs.statSync(source, { bigint: true });
          if (!isSupportedImage(source)) throw Object.assign(new Error('Unsupported format'), { code: 'UNSUPPORTED_FORMAT' });
          const sha256 = await computeFileSha256(source);
          copy = await makeManagedCopy(row.id, source, sha256, stats.size);
          thumbnailPath = path.join(thumbnailsPath, `${randomUUID()}${thumbnailExtension(source)}`);
          const dimensions = await createThumbnail(copy.destination, thumbnailPath);
          if (!dimensions) throw Object.assign(new Error('Unable to decode image'), { code: 'UNSUPPORTED_FORMAT' });
          persist(() => database.run(`UPDATE assets SET name = ?, file_path = ?, mime_type = ?, size = ?,
            width = ?, height = ?, thumbnail_path = ?, file_identity = ?, sha256 = ?, storage_mode = 'managed',
            file_status = 'ok' WHERE id = ?`, [
            path.basename(source), copy.destination, getMimeType(source), Number(stats.size), dimensions.width,
            dimensions.height, thumbnailPath, copy.identity, sha256, row.id,
          ]));
          if (within(thumbnailsPath, row.thumbnail_path)) removeDerived(row.thumbnail_path);
          result.assets.push(getAsset(row.id));
        } catch (error) {
          if (copy) removeDerived(path.dirname(copy.destination), { recursive: true });
          if (thumbnailPath) removeDerived(thumbnailPath);
          result.failed += 1;
          result.errors.push(mapFsError(error));
        }
      }
      return result;
    });
  }

  function relinkLegacyAsset(id, filePath) {
    return enqueue(async () => {
      const row = getRow(id);
      if (!row || row.storage_mode !== 'legacy_external') return null;
      const source = path.resolve(filePath);
      const stats = readFileStats(source);
      if (!stats) throw Object.assign(new Error('Image no longer exists'), { code: 'ENOENT' });
      if (!isSupportedImage(source)) throw Object.assign(new Error('Unsupported format'), { code: 'UNSUPPORTED_FORMAT' });
      if (rows('SELECT id FROM assets WHERE file_path = ? AND id != ?', [source, id]).length) {
        throw Object.assign(new Error('Image already indexed'), { code: 'EEXIST' });
      }
      const thumbnailPath = path.join(thumbnailsPath, `${randomUUID()}${thumbnailExtension(source)}`);
      try {
        const dimensions = await createThumbnail(source, thumbnailPath);
        if (!dimensions) throw Object.assign(new Error('Unable to decode image'), { code: 'UNSUPPORTED_FORMAT' });
        persist(() => database.run(`UPDATE assets SET name = ?, file_path = ?, mime_type = ?, size = ?, width = ?,
          height = ?, thumbnail_path = ?, file_identity = ?, file_status = 'ok' WHERE id = ?`, [
          path.basename(source), source, getMimeType(source), Number(stats.size), dimensions.width,
          dimensions.height, thumbnailPath, fileIdentity(stats), id,
        ]));
      } catch (error) {
        removeDerived(thumbnailPath);
        throw error;
      }
      if (within(thumbnailsPath, row.thumbnail_path)) removeDerived(row.thumbnail_path);
      return getAsset(id);
    });
  }

  function getAssetFile(id) {
    const row = getRow(id);
    const filePath = row && currentFile(row);
    if (!filePath) throw Object.assign(new Error('Image no longer exists'), { code: 'ENOENT' });
    return { filePath, name: row.name, thumbnailPath: within(thumbnailsPath, row.thumbnail_path) ? row.thumbnail_path : null };
  }

  async function locateAsset(id) {
    const row = getRow(id);
    if (!row) throw Object.assign(new Error('Asset not found'), { code: 'ENOENT' });
    const filePath = row.storage_mode === 'managed' ? currentFile(row) : await findLegacyFile(row);
    if (!filePath) return null;
    const asset = filePath !== row.file_path ? await relinkLegacyAsset(id, filePath) : null;
    return { ...getAssetFile(id), asset };
  }

  function exportAssets(ids, targetDirectory) {
    return enqueue(async () => {
      const result = { paths: [], errors: [] };
      for (const id of new Set(ids)) {
        try {
          const { filePath, name } = getAssetFile(id);
          result.paths.push(await safeCopyToDirectory(filePath, targetDirectory, name));
        } catch (error) {
          result.errors.push(mapFsError(error));
        }
      }
      return result;
    });
  }

  function exportProject(scope, targetDirectory) {
    return enqueue(async () => {
      const { name, entries: scopedEntries } = projectStore.exportEntries(scope);
      const entries = scope.includeShared === false && !scope.assetIds
        ? scopedEntries.filter((entry) => !getRow(entry.id)?.shared) : scopedEntries;
      if (!entries.length) throw userError('当前项目范围没有可导出的素材。');
      const root = await fs.promises.realpath(targetDirectory);
      const directoryCache = new Map();
      async function getDirectory(segments) {
        let directory = root;
        for (const segment of segments) {
          directory = path.join(directory, sanitizeFilename(segment));
          if (directoryCache.has(directory)) continue;
          try {
            await fs.promises.mkdir(directory);
          } catch (error) {
            if (error.code !== 'EEXIST') throw error;
          }
          if (!(await fs.promises.lstat(directory)).isDirectory() || await fs.promises.realpath(directory) !== directory) {
            throw userError('导出目录被文件或链接占用。', 'TARGET_EXISTS');
          }
          directoryCache.set(directory, true);
        }
        return directory;
      }

      const directory = await getDirectory([name]);
      const result = { directory, paths: [], errors: [] };
      for (const entry of entries) {
        try {
          const file = getAssetFile(entry.id);
          const target = await getDirectory([name, ...entry.segments]);
          result.paths.push(await safeCopyToDirectory(file.filePath, target, file.name));
        } catch (error) {
          const failure = mapFsError(error, error.messageForUser ? error.message : undefined);
          const label = getRow(entry.id)?.name ?? entry.id;
          result.errors.push({ ...failure, message: `「${label}」${failure.message}` });
        }
      }
      return result;
    });
  }

  function deleteAssets(ids) {
    return enqueue(async () => {
      const result = { deletedIds: [], errors: [] };
      for (const id of new Set(Array.isArray(ids) ? ids : [])) {
        const row = getRow(id);
        if (!row) continue;
        try {
          const original = row.storage_mode === 'managed' ? managedFile(row) : null;
          const snapshot = database.export();
          // Commit the index removal before trashing. A disk-write failure leaves the file untouched.
          persist(() => database.run('DELETE FROM assets WHERE id = ?', [id]));
          try {
            if (original) await trashItem(original);
          } catch (error) {
            const removedSnapshot = database.export();
            database.close();
            database = new SQL.Database(snapshot);
            try {
              saveDatabase();
            } catch (rollbackError) {
              database.close();
              database = new SQL.Database(removedSnapshot);
              throw rollbackError;
            }
            throw error;
          }
          if (original) {
            try {
              fs.rmdirSync(path.dirname(original));
            } catch (error) {
              if (error.code !== 'ENOTEMPTY' && error.code !== 'ENOENT') console.warn('Unable to remove empty asset directory', error);
            }
          }
          if (within(thumbnailsPath, row.thumbnail_path)) removeDerived(row.thumbnail_path);
          result.deletedIds.push(id);
        } catch (error) {
          result.errors.push(mapFsError(error));
        }
      }
      return result;
    });
  }

  function getVaultInfo() {
    const counts = rows(`SELECT COUNT(*) AS total,
      COALESCE(SUM(storage_mode = 'legacy_external'), 0) AS legacyCount FROM assets`)[0];
    return { vaultPath, ...counts, managedCount: counts.total - counts.legacyCount };
  }

  function changeVaultLocation(directory) {
    return enqueue(async () => {
      const nextRoot = await fs.promises.realpath(directory);
      if (nextRoot === vaultPath) return { vaultPath, copiedCount: 0, changed: false, cleanupErrors: [] };
      const nextAssets = path.join(nextRoot, 'assets');
      if (within(vaultPath, nextRoot) || nextAssets === vaultPath || within(nextAssets, vaultPath)) {
        throw Object.assign(new Error('请选择当前托管库之外的文件夹。'), { code: 'TARGET_EXISTS', messageForUser: true });
      }

      const sources = rows("SELECT * FROM assets WHERE storage_mode = 'managed'").map((row) => {
        const source = managedFile(row);
        if (!source) throw Object.assign(new Error(`找不到托管文件「${row.name}」，请恢复该文件后再更改位置。`), {
          code: 'ENOENT', messageForUser: true,
        });
        return { row, source };
      });
      const createdDirectories = [];
      const copied = [];
      const externalPaths = new Set(rows("SELECT file_path FROM assets WHERE storage_mode = 'legacy_external'")
        .map((row) => row.file_path));
      try {
        try {
          await fs.promises.mkdir(nextAssets);
          createdDirectories.push(nextAssets);
        } catch (error) {
          if (error.code !== 'EEXIST') throw error;
          const stats = await fs.promises.lstat(nextAssets);
          if (!stats.isDirectory() || (await fs.promises.readdir(nextAssets)).length) {
            throw Object.assign(new Error('目标文件夹已有素材，请选择新的文件夹或空文件夹。'), { code: 'TARGET_EXISTS', messageForUser: true });
          }
        }

        for (const { row, source } of sources) {
          const targetDirectory = path.join(nextAssets, row.id);
          const destination = path.join(targetDirectory, path.basename(source));
          await fs.promises.mkdir(targetDirectory);
          createdDirectories.push(targetDirectory);
          const before = await fs.promises.stat(source, { bigint: true });
          await fs.promises.copyFile(source, destination, fs.constants.COPYFILE_EXCL);
          const targetBefore = await fs.promises.stat(destination, { bigint: true });
          const entry = { row, source, destination, targetStats: targetBefore };
          copied.push(entry);
          const [sourceHash, destinationHash] = await Promise.all([
            computeFileSha256(source), computeFileSha256(destination),
          ]);
          const [after, targetStats] = await Promise.all([
            fs.promises.stat(source, { bigint: true }), fs.promises.stat(destination, { bigint: true }),
          ]);
          if (!sameFileState(before, after) || !sameFileState(targetBefore, targetStats)
            || targetStats.size !== after.size || sourceHash !== destinationHash) {
            throw Object.assign(new Error(`无法校验「${row.name}」，请重试。`), { messageForUser: true });
          }
          Object.assign(entry, { sha256: destinationHash, sourceStats: after, targetStats });
        }

        persist(() => {
          for (const entry of copied) {
            if (!matchesFileSnapshot(entry.destination, entry.targetStats)) {
              throw Object.assign(new Error(`目标文件「${entry.row.name}」已变化，请重试。`), { messageForUser: true });
            }
            database.run('UPDATE assets SET file_path = ?, file_identity = ?, sha256 = ?, size = ? WHERE id = ?', [
              entry.destination, fileIdentity(entry.targetStats), entry.sha256, Number(entry.targetStats.size), entry.row.id,
            ]);
          }
          database.run('UPDATE vault_location SET root_path = ?, assets_path = ? WHERE id = 1', [nextRoot, nextAssets]);
        });
      } catch (error) {
        for (const entry of copied) {
          try {
            if (matchesFileSnapshot(entry.destination, entry.targetStats)) removeDerived(entry.destination);
          } catch (cleanupError) {
            console.warn('Unable to clean up a staged vault file', cleanupError);
          }
        }
        for (const created of createdDirectories.reverse()) removeEmptyDirectory(created);
        throw error;
      }

      const previousRoot = vaultPath;
      const previousAssets = assetsPath;
      vaultPath = nextRoot;
      assetsPath = nextAssets;
      syncVaultConfig();
      const cleanupErrors = [];
      for (const entry of copied) {
        try {
          const oldStats = fs.lstatSync(entry.source, { bigint: true, throwIfNoEntry: false });
          if (!oldStats) continue;
          if (externalPaths.has(entry.source) || fs.realpathSync(entry.source) !== entry.source
            || !sameFileState(entry.sourceStats, oldStats) || !matchesFileSnapshot(entry.destination, entry.targetStats)) {
            cleanupErrors.push(appError('UNKNOWN_ERROR', `「${entry.row.name}」需要保留旧文件或重新校验。`, entry.source));
            continue;
          }
          fs.unlinkSync(entry.source);
          removeEmptyDirectory(path.dirname(entry.source));
        } catch (error) {
          cleanupErrors.push(mapFsError(error, `无法清理旧文件「${entry.row.name}」。`));
        }
      }
      removeEmptyDirectory(previousAssets);
      if (previousRoot === defaultVaultRoot) removeEmptyDirectory(previousRoot);
      return { vaultPath, copiedCount: copied.length, changed: true, cleanupErrors };
    });
  }

  return {
    loadAssets, getAsset, queryAssets, updateAsset, importPaths, migrateLegacyAssets, exportAssets,
    deleteAssets, getAssetFile, getThumbnailFile, locateAsset, relinkLegacyAsset, getVaultInfo, changeVaultLocation,
    listProjects: projectStore.listProjects, mutateProject: projectStore.mutateProject, exportProject,
  };
}

module.exports = { createAssetService, DB_NAME };
