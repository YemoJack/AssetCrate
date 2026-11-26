const { app, BrowserWindow, dialog, ipcMain, nativeImage, shell } = require('electron');
const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const initSqlJs = require('sql.js');
const {
  getMimeType,
  isSupportedImage,
  normalizeAssetPatch,
  parseTagsJson,
} = require('./asset-utils.cjs');
const { startAssetApi } = require('./api.cjs');

let databasePromise;
let mainWindow;
let apiServer;

function getDatabasePath() {
  return path.join(app.getPath('userData'), 'dev-asset-vault.sqlite');
}

function getWasmPath(fileName) {
  const candidates = [
    path.join(__dirname, '..', 'node_modules', 'sql.js', 'dist', fileName),
    path.join(process.resourcesPath, 'node_modules', 'sql.js', 'dist', fileName),
  ];
  return candidates.find((candidate) => fs.existsSync(candidate)) ?? candidates[0];
}

async function getDatabase() {
  if (!databasePromise) {
    databasePromise = initSqlJs({ locateFile: getWasmPath }).then((SQL) => {
      const databasePath = getDatabasePath();
      const database = fs.existsSync(databasePath)
        ? new SQL.Database(fs.readFileSync(databasePath))
        : new SQL.Database();
      database.run(`CREATE TABLE IF NOT EXISTS assets (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        file_path TEXT NOT NULL,
        mime_type TEXT NOT NULL,
        size INTEGER NOT NULL,
        width INTEGER NOT NULL,
        height INTEGER NOT NULL,
        thumbnail_path TEXT NOT NULL,
        review_status TEXT NOT NULL,
        rating INTEGER NOT NULL DEFAULT 0,
        favorite INTEGER NOT NULL DEFAULT 0,
        notes TEXT NOT NULL DEFAULT '',
        tags_json TEXT NOT NULL DEFAULT '[]',
        imported_at INTEGER NOT NULL
      )`);
      saveDatabase(database);
      return database;
    });
  }
  return databasePromise;
}

function saveDatabase(database) {
  fs.mkdirSync(app.getPath('userData'), { recursive: true });
  const databasePath = getDatabasePath();
  const temporaryPath = `${databasePath}.tmp`;
  try {
    fs.writeFileSync(temporaryPath, Buffer.from(database.export()));
    fs.renameSync(temporaryPath, databasePath);
  } catch (error) {
    if (fs.existsSync(temporaryPath)) fs.unlinkSync(temporaryPath);
    throw error;
  }
}

function getRows(database) {
  const result = database.exec('SELECT * FROM assets ORDER BY imported_at DESC');
  if (!result.length) return [];
  const { columns, values } = result[0];
  return values.map((value) => Object.fromEntries(columns.map((column, index) => [column, value[index]])));
}

function getRow(database, id) {
  const statement = database.prepare('SELECT * FROM assets WHERE id = ?');
  statement.bind([id]);
  const row = statement.step() ? statement.getAsObject() : null;
  statement.free();
  return row;
}

function getRowByFilePath(database, filePath) {
  const statement = database.prepare('SELECT * FROM assets WHERE file_path = ?');
  statement.bind([filePath]);
  const row = statement.step() ? statement.getAsObject() : null;
  statement.free();
  return row;
}

function writeAssetRow(database, row) {
  database.run(`INSERT OR REPLACE INTO assets (
    id, name, file_path, mime_type, size, width, height, thumbnail_path,
    review_status, rating, favorite, notes, tags_json, imported_at
  ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, [
    row.id, row.name, row.file_path, row.mime_type, row.size, row.width, row.height,
    row.thumbnail_path, row.review_status, row.rating, row.favorite, row.notes,
    row.tags_json, row.imported_at,
  ]);
}

function getPreviewUrl(thumbnailPath) {
  if (!thumbnailPath || !fs.existsSync(thumbnailPath)) return '';
  return `data:image/png;base64,${fs.readFileSync(thumbnailPath).toString('base64')}`;
}

function toAsset(row) {
  if (!row) return null;
  return {
    id: row.id,
    name: row.name,
    type: 'image',
    mimeType: row.mime_type,
    size: Number(row.size),
    width: Number(row.width),
    height: Number(row.height),
    source: row.file_path,
    previewUrl: getPreviewUrl(row.thumbnail_path),
    reviewStatus: row.review_status,
    rating: Number(row.rating),
    favorite: Boolean(row.favorite),
    notes: row.notes,
    tags: parseTagsJson(row.tags_json),
    importedAt: Number(row.imported_at),
  };
}

function createThumbnail(filePath, thumbnailPath) {
  const image = nativeImage.createFromPath(filePath);
  if (image.isEmpty()) return null;
  const size = image.getSize();
  const thumbnailWidth = Math.min(640, Math.max(1, size.width));
  const thumbnail = image.resize({ width: thumbnailWidth });
  fs.writeFileSync(thumbnailPath, thumbnail.toPNG());
  return size;
}

async function importImages() {
  const result = await dialog.showOpenDialog(mainWindow, {
    title: '导入图片资产',
    properties: ['openFile', 'multiSelections'],
    filters: [{ name: '图片', extensions: ['png', 'jpg', 'jpeg', 'webp', 'gif'] }],
  });
  if (result.canceled) return { assets: [], skipped: 0, failed: 0 };

  const database = await getDatabase();
  const thumbnailDirectory = path.join(app.getPath('userData'), 'thumbnails');
  fs.mkdirSync(thumbnailDirectory, { recursive: true });
  const imported = [];
  const createdThumbnailPaths = [];
  const insertedIds = [];
  let skipped = 0;
  let failed = 0;

  for (const filePath of result.filePaths) {
    const normalizedPath = path.resolve(filePath);
    if (!isSupportedImage(normalizedPath) || getRowByFilePath(database, normalizedPath)) {
      skipped += 1;
      continue;
    }

    let thumbnailPath = '';
    let insertedId = '';
    try {
      const fileStats = fs.statSync(normalizedPath);
      const id = randomUUID();
      insertedId = id;
      thumbnailPath = path.join(thumbnailDirectory, `${id}.png`);
      const dimensions = createThumbnail(normalizedPath, thumbnailPath);
      if (!dimensions) {
        failed += 1;
        continue;
      }
      const importedAt = Date.now();
      database.run(`INSERT INTO assets (
        id, name, file_path, mime_type, size, width, height, thumbnail_path,
        review_status, rating, favorite, notes, tags_json, imported_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, [
        id, path.basename(normalizedPath), normalizedPath, getMimeType(normalizedPath), fileStats.size,
        dimensions.width, dimensions.height, thumbnailPath, 'inbox', 0, 0, '', '[]', importedAt,
      ]);
      insertedIds.push(id);
      createdThumbnailPaths.push(thumbnailPath);
      imported.push(toAsset(getRow(database, id)));
    } catch {
      failed += 1;
      if (insertedId) database.run('DELETE FROM assets WHERE id = ?', [insertedId]);
      if (thumbnailPath && fs.existsSync(thumbnailPath)) fs.unlinkSync(thumbnailPath);
    }
  }

  try {
    saveDatabase(database);
  } catch (error) {
    for (const id of insertedIds) database.run('DELETE FROM assets WHERE id = ?', [id]);
    for (const thumbnailPath of createdThumbnailPaths) {
      if (fs.existsSync(thumbnailPath)) fs.unlinkSync(thumbnailPath);
    }
    throw error;
  }
  return { assets: imported, skipped, failed };
}

async function loadAssets() {
  const database = await getDatabase();
  return getRows(database).map(toAsset);
}

async function getAsset(id) {
  const database = await getDatabase();
  return toAsset(getRow(database, id));
}

async function queryAssets({ query = '', reviewStatus, favorite, minRating = 0, limit = 100, offset = 0 }) {
  const normalizedQuery = query.toLowerCase();
  const assets = (await loadAssets()).filter((asset) => {
    const searchable = [asset.name, asset.notes, ...asset.tags].join(' ').toLowerCase();
    const matchesQuery = !normalizedQuery || searchable.includes(normalizedQuery);
    const matchesStatus = !reviewStatus || asset.reviewStatus === reviewStatus;
    const matchesFavorite = favorite === undefined || asset.favorite === favorite;
    return matchesQuery && matchesStatus && matchesFavorite && asset.rating >= minRating;
  });
  return {
    assets: assets.slice(offset, offset + limit),
    total: assets.length,
    limit,
    offset,
  };
}

async function updateAsset(id, changes) {
  const database = await getDatabase();
  const current = getRow(database, id);
  if (!current) return null;
  const { reviewStatus, rating, favorite, notes, tags } = normalizeAssetPatch(changes, current);
  database.run(`UPDATE assets SET review_status = ?, rating = ?, favorite = ?, notes = ?, tags_json = ? WHERE id = ?`, [reviewStatus, rating, favorite, notes, JSON.stringify(tags), id]);
  try {
    saveDatabase(database);
  } catch (error) {
    writeAssetRow(database, current);
    throw error;
  }
  return toAsset(getRow(database, id));
}

async function deleteAssets(ids) {
  const database = await getDatabase();
  const validIds = Array.isArray(ids) ? [...new Set(ids.filter((id) => typeof id === 'string' && id))] : [];
  const rows = validIds.map((id) => getRow(database, id)).filter(Boolean);
  for (const row of rows) {
    database.run('DELETE FROM assets WHERE id = ?', [row.id]);
  }
  try {
    saveDatabase(database);
  } catch (error) {
    rows.forEach((row) => writeAssetRow(database, row));
    throw error;
  }
  for (const row of rows) {
    if (row.thumbnail_path && fs.existsSync(row.thumbnail_path)) fs.unlinkSync(row.thumbnail_path);
  }
}

const assetService = { deleteAssets, getAsset, loadAssets, queryAssets, updateAsset };

function registerIpcHandlers() {
  ipcMain.handle('assets:load', async () => {
    return loadAssets();
  });

  ipcMain.handle('assets:import', () => importImages());

  ipcMain.handle('assets:update', async (_event, id, changes) => {
    return updateAsset(id, changes);
  });

  ipcMain.handle('assets:delete', async (_event, ids) => {
    return deleteAssets(ids);
  });

  ipcMain.handle('system:reveal', async (_event, filePath) => {
    if (typeof filePath !== 'string' || !filePath || !fs.existsSync(filePath)) {
      await dialog.showMessageBox(mainWindow, {
        type: 'warning',
        title: '无法定位原始文件',
        message: '原始图片文件不存在，可能已经被移动或删除。',
        detail: typeof filePath === 'string' ? filePath : '',
      });
      return false;
    }
    shell.showItemInFolder(filePath);
    return true;
  });
}

function createWindow() {
  mainWindow = new BrowserWindow({
    width: 1440,
    height: 900,
    minWidth: 960,
    minHeight: 640,
    backgroundColor: '#0c0d0f',
    webPreferences: {
      contextIsolation: true,
      nodeIntegration: false,
      preload: path.join(__dirname, 'preload.cjs'),
    },
  });

  if (process.env.ELECTRON_RENDERER_URL) {
    mainWindow.loadURL(process.env.ELECTRON_RENDERER_URL);
  } else {
    mainWindow.loadFile(path.join(__dirname, '..', 'dist', 'index.html'));
  }
}

app.whenReady().then(async () => {
  await getDatabase();
  registerIpcHandlers();
  createWindow();
  const port = Number.parseInt(process.env.DEV_ASSET_VAULT_API_PORT ?? '4317', 10);
  try {
    ({ server: apiServer } = startAssetApi(assetService, Number.isFinite(port) ? port : 4317));
    console.log(`DevAsset Vault API listening on http://127.0.0.1:${Number.isFinite(port) ? port : 4317}`);
  } catch (error) {
    console.error('Unable to start local asset API', error);
  }
  app.on('activate', () => {
    if (BrowserWindow.getAllWindows().length === 0) createWindow();
  });
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') app.quit();
});

app.on('before-quit', () => {
  apiServer?.close();
});
