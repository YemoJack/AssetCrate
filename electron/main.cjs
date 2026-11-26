const { app, BrowserWindow, dialog, ipcMain, nativeImage, shell } = require('electron');
const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const initSqlJs = require('sql.js');

const supportedExtensions = new Set(['.png', '.jpg', '.jpeg', '.webp', '.gif']);
const mimeTypes = {
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.webp': 'image/webp',
  '.gif': 'image/gif',
};

let databasePromise;
let mainWindow;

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
  fs.writeFileSync(getDatabasePath(), Buffer.from(database.export()));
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

function getPreviewUrl(thumbnailPath) {
  if (!thumbnailPath || !fs.existsSync(thumbnailPath)) return '';
  return `data:image/png;base64,${fs.readFileSync(thumbnailPath).toString('base64')}`;
}

function toAsset(row) {
  if (!row) return null;
  let tags = [];
  try {
    tags = JSON.parse(row.tags_json || '[]');
  } catch {
    tags = [];
  }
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
    tags,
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
  if (result.canceled) return [];

  const database = await getDatabase();
  const thumbnailDirectory = path.join(app.getPath('userData'), 'thumbnails');
  fs.mkdirSync(thumbnailDirectory, { recursive: true });
  const imported = [];

  for (const filePath of result.filePaths) {
    const extension = path.extname(filePath).toLowerCase();
    if (!supportedExtensions.has(extension)) continue;
    const fileStats = fs.statSync(filePath);
    const id = randomUUID();
    const thumbnailPath = path.join(thumbnailDirectory, `${id}.png`);
    const dimensions = createThumbnail(filePath, thumbnailPath);
    if (!dimensions) continue;
    const importedAt = Date.now();
    database.run(`INSERT INTO assets (
      id, name, file_path, mime_type, size, width, height, thumbnail_path,
      review_status, rating, favorite, notes, tags_json, imported_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, [
      id, path.basename(filePath), filePath, mimeTypes[extension], fileStats.size,
      dimensions.width, dimensions.height, thumbnailPath, 'inbox', 0, 0, '', '[]', importedAt,
    ]);
    imported.push(toAsset(getRow(database, id)));
  }
  saveDatabase(database);
  return imported;
}

function registerIpcHandlers() {
  ipcMain.handle('assets:load', async () => {
    const database = await getDatabase();
    return getRows(database).map(toAsset);
  });

  ipcMain.handle('assets:import', () => importImages());

  ipcMain.handle('assets:update', async (_event, id, changes) => {
    const database = await getDatabase();
    const current = getRow(database, id);
    if (!current) return null;
    const reviewStatus = ['inbox', 'approved', 'archived'].includes(changes.reviewStatus) ? changes.reviewStatus : current.review_status;
    const rating = Number.isInteger(changes.rating) ? Math.max(0, Math.min(5, changes.rating)) : Number(current.rating);
    const favorite = changes.favorite === undefined ? Number(current.favorite) : (changes.favorite ? 1 : 0);
    const notes = typeof changes.notes === 'string' ? changes.notes : current.notes;
    const tags = Array.isArray(changes.tags) ? [...new Set(changes.tags.filter((tag) => typeof tag === 'string' && tag.trim()).map((tag) => tag.trim()))] : JSON.parse(current.tags_json || '[]');
    database.run(`UPDATE assets SET review_status = ?, rating = ?, favorite = ?, notes = ?, tags_json = ? WHERE id = ?`, [reviewStatus, rating, favorite, notes, JSON.stringify(tags), id]);
    saveDatabase(database);
    return toAsset(getRow(database, id));
  });

  ipcMain.handle('assets:delete', async (_event, ids) => {
    const database = await getDatabase();
    for (const id of ids) {
      const row = getRow(database, id);
      if (row?.thumbnail_path && fs.existsSync(row.thumbnail_path)) fs.unlinkSync(row.thumbnail_path);
      database.run('DELETE FROM assets WHERE id = ?', [id]);
    }
    saveDatabase(database);
  });

  ipcMain.handle('system:reveal', async (_event, filePath) => {
    if (typeof filePath === 'string' && filePath) shell.showItemInFolder(filePath);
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
  app.on('activate', () => {
    if (BrowserWindow.getAllWindows().length === 0) createWindow();
  });
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') app.quit();
});
