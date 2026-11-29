const { app, BrowserWindow, clipboard, dialog, ipcMain, nativeImage, net, protocol, shell } = require('electron');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { randomUUID } = require('node:crypto');
const { startAssetApi } = require('./api.cjs');
const { createAssetService, DB_NAME } = require('./asset-service.cjs');
const { productName } = require('../package.json');
const { createImageDecoder } = require('./image-decoder.cjs');
const { takeLibraryWriter } = require('./library-writer.cjs');
const { appError, mapFsError, sanitizeFilename } = require('./fs-utils.cjs');

const rendererHtml = path.join(__dirname, '..', 'dist', 'index.html');
const imageFilters = [{ name: '图片', extensions: ['png', 'jpg', 'jpeg', 'webp', 'gif'] }];
let mainWindow;
let apiServer;
let apiPort = null;
let dragCache;
let lastExportDirectory;

protocol.registerSchemesAsPrivileged([{ scheme: 'devasset', privileges: { standard: true, secure: true, stream: true } }]);

function getWasmPath(filename) {
  return require.resolve(`sql.js/dist/${filename}`);
}

const imageDecoder = createImageDecoder({ BrowserWindow, nativeImage });

function isMainFrame(event) {
  return event.sender === mainWindow?.webContents && event.senderFrame === event.sender.mainFrame;
}

function handle(channel, handler) {
  ipcMain.handle(channel, (event, ...args) => {
    if (!isMainFrame(event)) throw new Error('Unexpected Electron IPC sender');
    return handler(event, ...args);
  });
}

function handleAction(channel, handler) {
  handle(channel, async (event, ...args) => {
    try {
      return { data: await handler(event, ...args), error: null };
    } catch (error) {
      console.error(channel, error);
      return { data: null, error: mapFsError(error, error.messageForUser ? error.message : undefined) };
    }
  });
}

async function revealInFinder(service, id) {
  const located = await service.locateAsset(id);
  if (located) {
    shell.showItemInFolder(located.filePath);
    return located.asset;
  }
  const original = service.getAsset(id);
  if (original?.storageMode !== 'legacy_external') {
    throw Object.assign(new Error('Managed image is missing'), { code: 'ENOENT' });
  }
  const { response } = await dialog.showMessageBox(mainWindow, {
    type: 'warning',
    title: '找不到外链原图',
    message: '可以选择图片的新位置，再把它迁入托管库。',
    detail: original.source,
    buttons: ['重新定位…', '取消'],
    defaultId: 0,
    cancelId: 1,
  });
  if (response !== 0) return null;
  const { canceled, filePaths } = await dialog.showOpenDialog(mainWindow, {
    title: '选择移动后的原始图片',
    buttonLabel: '重新关联',
    properties: ['openFile'],
    filters: imageFilters,
  });
  if (canceled || !filePaths.length) return null;
  const asset = await service.relinkLegacyAsset(id, filePaths[0]);
  if (asset) shell.showItemInFolder(asset.source);
  return asset;
}

function registerDragHandler(service) {
  ipcMain.on('assets:startDrag', (event, id) => {
    if (!isMainFrame(event)) return;
    try {
      const { filePath, name, thumbnailPath } = service.getAssetFile(id);
      const directory = fs.mkdtempSync(path.join(dragCache, 'asset-'));
      const copy = path.join(directory, sanitizeFilename(name));
      // A Finder drop can move this copy. It must never move the vault's original.
      fs.copyFileSync(filePath, copy, fs.constants.COPYFILE_EXCL);
      const thumbnail = thumbnailPath ? nativeImage.createFromPath(thumbnailPath) : nativeImage.createEmpty();
      const icon = thumbnail.isEmpty() ? nativeImage.createFromPath(filePath) : thumbnail;
      if (icon.isEmpty()) throw Object.assign(new Error('Missing drag icon'), { code: 'UNSUPPORTED_FORMAT' });
      event.sender.startDrag({ file: copy, icon: icon.resize({ width: 64 }) });
    } catch (error) {
      event.sender.send('assets:fileError', mapFsError(error));
    }
  });
}

function registerIpc(service) {
  handle('assets:load', () => service.loadAssets());
  handle('projects:list', () => service.listProjects());
  handleAction('projects:mutate', (_event, command) => service.mutateProject(command));
  handleAction('assets:update', (_event, id, changes) => service.updateAsset(id, changes));
  handleAction('assets:delete', (_event, ids) => service.deleteAssets(Array.isArray(ids) ? ids : []));
  handleAction('assets:import', async (_event, options = {}) => {
    const mode = options.mode === 'move' ? 'move' : 'copy';
    const folder = options.folder === true;
    const result = await dialog.showOpenDialog(mainWindow, {
      title: mode === 'move' ? '移入托管库（成功后移除原文件）' : '复制到托管库',
      buttonLabel: mode === 'move' ? '移入托管库' : '复制入库',
      properties: [folder ? 'openDirectory' : 'openFile', 'multiSelections'],
      ...(folder ? {} : { filters: imageFilters }),
    });
    return result.canceled ? null : service.importPaths(result.filePaths, mode, options.target, options.shared === true);
  });
  handleAction('assets:importPaths', (_event, paths, target, shared) =>
    service.importPaths(Array.isArray(paths) ? paths.filter((filename) => typeof filename === 'string' && path.isAbsolute(filename)) : [], 'copy', target, shared === true));
  handleAction('assets:migrateLegacy', () => service.migrateLegacyAssets());
  handle('assets:vaultInfo', () => ({ ...service.getVaultInfo(), apiPort }));
  handleAction('assets:changeVaultLocation', async () => {
    const { vaultPath } = service.getVaultInfo();
    const { canceled, filePaths } = await dialog.showOpenDialog(mainWindow, {
      title: '选择托管库位置',
      buttonLabel: '使用此文件夹',
      defaultPath: vaultPath,
      properties: ['openDirectory', 'createDirectory'],
    });
    if (canceled || !filePaths.length) return null;
    return service.changeVaultLocation(filePaths[0]);
  });
  handleAction('assets:openVaultFolder', async () => {
    const { vaultPath } = service.getVaultInfo();
    await fs.promises.access(vaultPath);
    const failure = await shell.openPath(vaultPath);
    if (failure) throw new Error(failure);
    return true;
  });
  async function selectExportDirectory() {
    const { canceled, filePaths } = await dialog.showOpenDialog(mainWindow, {
      title: '导出到项目',
      buttonLabel: '导出到这里',
      properties: ['openDirectory', 'createDirectory'],
    });
    return canceled || !filePaths.length ? null : filePaths[0];
  }
  handleAction('assets:export', async (_event, ids) => {
    if (!Array.isArray(ids) || !ids.length) return null;
    const folder = await selectExportDirectory();
    if (!folder) return null;
    const result = await service.exportAssets(ids, folder);
    if (result.paths.length) lastExportDirectory = folder;
    return result;
  });
  handleAction('projects:export', async (_event, scope) => {
    const folder = await selectExportDirectory();
    if (!folder) return null;
    const result = await service.exportProject(scope, folder);
    if (result.paths.length) lastExportDirectory = result.directory;
    return result;
  });
  handleAction('assets:openExportFolder', async () => {
    if (!lastExportDirectory) return false;
    const failure = await shell.openPath(lastExportDirectory);
    if (failure) throw Object.assign(new Error(failure), { messageForUser: true });
    return true;
  });
  handleAction('assets:copyImage', async (_event, id) => {
    const decoded = await imageDecoder.readImage(service.getAssetFile(id).filePath);
    if (!decoded) throw Object.assign(new Error('Unable to decode image'), { code: 'UNSUPPORTED_FORMAT' });
    clipboard.writeImage(decoded.image);
    return true;
  });
  handleAction('assets:copyPath', (_event, id) => {
    clipboard.writeText(service.getAssetFile(id).filePath);
    return true;
  });
  handleAction('assets:revealInFinder', (_event, id) => revealInFinder(service, id));
  registerDragHandler(service);
}

function createWindow() {
  mainWindow = new BrowserWindow({
    title: productName,
    width: 1440,
    height: 900,
    minWidth: 960,
    minHeight: 640,
    backgroundColor: '#111214',
    webPreferences: {
      contextIsolation: true,
      nodeIntegration: false,
      preload: path.join(__dirname, 'preload.cjs'),
    },
  });
  mainWindow.on('closed', () => imageDecoder.close());
  mainWindow.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  mainWindow.webContents.on('will-navigate', (event, url) => {
    if (url !== (process.env.ELECTRON_RENDERER_URL || pathToFileURL(rendererHtml).href)) event.preventDefault();
  });
  if (process.env.ELECTRON_RENDERER_URL) mainWindow.loadURL(process.env.ELECTRON_RENDERER_URL);
  else mainWindow.loadFile(rendererHtml);
}

function startLocalApi(service) {
  const configuredPort = Number(process.env.DEV_ASSET_VAULT_API_PORT ?? 4317);
  const port = Number.isInteger(configuredPort) && configuredPort >= 0 && configuredPort <= 65535 ? configuredPort : 4317;
  try {
    ({ server: apiServer } = startAssetApi(service, port));
    apiServer.on('listening', () => { apiPort = apiServer.address().port; });
    apiServer.on('close', () => { apiPort = null; });
    apiServer.on('error', (error) => {
      apiPort = null;
      console.error('Unable to start local asset API', error);
    });
  } catch (error) {
    console.error('Unable to start local asset API', error);
  }
}

function getLibraryProfile() {
  const userData = app.getPath('userData');
  const appData = app.getPath('appData');
  if (userData !== path.join(appData, productName) || fs.existsSync(path.join(userData, DB_NAME))) return userData;

  // Opening the project through package.json can change Electron's default profile name.
  const legacyProfiles = ['dev-asset-vault', 'Electron'].map((name) => path.join(appData, name));
  return legacyProfiles.find((profile) => fs.existsSync(path.join(profile, DB_NAME))) ?? userData;
}

app.whenReady().then(async () => {
  const userData = getLibraryProfile();
  const releaseLibraryWriter = takeLibraryWriter(userData, DB_NAME);
  process.once('exit', releaseLibraryWriter);
  app.setName(productName);
  const previewToken = randomUUID();
  const service = await createAssetService({
    userData,
    locateFile: getWasmPath,
    createThumbnail: imageDecoder.createThumbnail,
    trashItem: (file) => shell.trashItem(file),
    thumbnailUrl: (row) => `devasset://thumb/${encodeURIComponent(row.id)}?v=${encodeURIComponent(path.basename(row.thumbnail_path))}&token=${previewToken}`,
  });
  const cacheRoot = path.join(userData, 'drag-cache');
  fs.mkdirSync(cacheRoot, { recursive: true });
  dragCache = fs.mkdtempSync(path.join(cacheRoot, 'session-'));
  for (const entry of fs.readdirSync(cacheRoot, { withFileTypes: true })) {
    const directory = path.join(cacheRoot, entry.name);
    if (entry.isDirectory() && entry.name.startsWith('session-') && Date.now() - fs.statSync(directory).mtimeMs > 86400000) {
      fs.rmSync(directory, { recursive: true, force: true });
    }
  }
  protocol.handle('devasset', (request) => {
    const { host, pathname, searchParams } = new URL(request.url);
    if (request.method !== 'GET' || (host !== 'preview' && host !== 'thumb') || searchParams.get('token') !== previewToken) {
      return new Response(null, { status: 403 });
    }
    try {
      const id = decodeURIComponent(pathname.slice(1));
      const targetPath = host === 'thumb' ? service.getThumbnailFile(id) : service.getAssetFile(id).filePath;
      return net.fetch(pathToFileURL(targetPath).href);
    } catch {
      return new Response(null, { status: 404 });
    }
  });
  handleAction('assets:preview', (_event, id) => {
    service.getAssetFile(id);
    return `devasset://preview/${encodeURIComponent(id)}?token=${previewToken}`;
  });
  registerIpc(service);
  startLocalApi(service);
  createWindow();
  app.on('activate', () => {
    if (BrowserWindow.getAllWindows().length === 0) createWindow();
  });
}).catch((error) => {
  console.error('Unable to open the asset vault', error);
  dialog.showErrorBox('无法打开素材库', error.messageForUser ? error.message : appError('DB_ERROR').message);
  app.quit();
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') app.quit();
});

app.on('before-quit', () => apiServer?.close());
