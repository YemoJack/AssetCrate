const assert = require('node:assert/strict');
const fs = require('node:fs');
const { createRequire } = require('node:module');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { compileFunction } = require('node:vm');

const mainPath = require.resolve('../electron/main.cjs');
const runMain = compileFunction(fs.readFileSync(mainPath, 'utf8'), ['require', '__dirname', 'process'], { filename: mainPath });
const requireFromMain = createRequire(mainPath);

async function openLibrary(userData, appData = path.dirname(userData)) {
  const handlers = new Map();
  const listeners = new Map();
  const sender = { mainFrame: {}, setWindowOpenHandler() {}, on() {} };
  const event = { sender, senderFrame: sender.mainFrame };
  const revealed = [];
  const clipboard = { writeText(text) { clipboard.path = text; }, writeImage() {} };
  const dialog = { showOpenDialog: async () => ({ canceled: true, filePaths: [] }) };
  const image = (filename) => ({
    isEmpty: () => !fs.existsSync(filename),
    getSize: () => ({ width: 32, height: 16 }),
    toPNG: () => fs.readFileSync(filename),
    resize: () => image(filename),
  });
  let startup;
  let appName;
  const electron = {
    app: {
      getPath: (name) => name === 'appData' ? appData : userData,
      setName: (name) => { appName = name; },
      whenReady: () => ({ then(callback) { startup = callback(); return startup; } }),
      on() {},
    },
    BrowserWindow: class {
      webContents = sender;
      loadFile() {}
      on() {}
    },
    clipboard,
    dialog,
    ipcMain: {
      handle: (channel, handler) => handlers.set(channel, handler),
      on: (channel, handler) => listeners.set(channel, handler),
    },
    nativeImage: { createFromPath: image, createEmpty: () => ({ isEmpty: () => true }) },
    protocol: { registerSchemesAsPrivileged() {}, handle() {} },
    shell: {
      showItemInFolder: (filename) => revealed.push(filename),
      trashItem: async (filename) => fs.promises.unlink(filename),
    },
  };
  const mockRequire = (id) => {
    if (id === 'electron') return electron;
    if (id === './api.cjs') return { startAssetApi: () => ({ server: { on() {} } }) };
    return requireFromMain(id);
  };
  mockRequire.resolve = requireFromMain.resolve;
  runMain(mockRequire, path.dirname(mainPath), { env: {} });
  await startup;
  return {
    appName, clipboard, dialog, revealed,
    invoke: (channel, ...args) => handlers.get(channel)(event, ...args),
    drag: (id) => {
      let file;
      sender.startDrag = (item) => { file = item.file; };
      listeners.get('assets:startDrag')(event, id);
      return file;
    },
  };
}

test('Electron routes export and reveal through the managed library and drags an expendable copy', async (t) => {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'devasset-ipc-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const userData = path.join(root, 'user-data');
  const library = await openLibrary(userData);
  const external = path.join(root, 'original.png');
  fs.writeFileSync(external, 'image fixture');
  library.dialog.showOpenDialog = async () => ({ canceled: false, filePaths: [external] });
  const imported = await library.invoke('assets:import');
  assert.equal(imported.error, null);
  const [asset] = imported.data.assets;
  assert.equal(asset.storageMode, 'managed');
  assert.ok(fs.existsSync(external));
  fs.unlinkSync(external);

  assert.deepEqual(await library.invoke('assets:revealInFinder', asset.id), { data: null, error: null });
  assert.deepEqual(library.revealed, [asset.source]);
  assert.deepEqual(await library.invoke('assets:copyPath', asset.id), { data: true, error: null });
  assert.equal(library.clipboard.path, asset.source);

  const preview = await library.invoke('assets:preview', asset.id);
  assert.match(preview.data, new RegExp('^devasset://preview/' + asset.id + '\\?token='));
  const dragPath = library.drag(asset.id);
  assert.notEqual(dragPath, asset.source);
  assert.equal(path.basename(dragPath), asset.name);
  fs.unlinkSync(dragPath);
  assert.ok(fs.existsSync(asset.source));

  const target = path.join(root, 'project');
  fs.mkdirSync(target);
  library.dialog.showOpenDialog = async () => ({ canceled: false, filePaths: [target] });
  const exported = await library.invoke('assets:export', [asset.id]);
  assert.equal(exported.error, null);
  assert.equal(fs.readFileSync(path.join(target, asset.name), 'utf8'), 'image fixture');
  fs.rmSync(target, { recursive: true });
  const unavailable = await library.invoke('assets:export', [asset.id]);
  assert.equal(unavailable.data.errors[0].code, 'FILE_NOT_FOUND');
  const restarted = await openLibrary(userData);
  assert.deepEqual(await restarted.invoke('assets:load'), [asset]);
});

test('AssetCrate keeps opening the previous profile and prefers a populated current profile', async (t) => {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'assetcrate-rename-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const previousPath = path.join(root, 'Electron');
  const currentPath = path.join(root, 'AssetCrate');
  const external = path.join(root, 'original.png');
  fs.writeFileSync(external, 'image fixture');
  const previous = await openLibrary(previousPath);
  previous.dialog.showOpenDialog = async () => ({ canceled: false, filePaths: [external] });
  const { data } = await previous.invoke('assets:import');

  const renamed = await openLibrary(currentPath);
  assert.equal(renamed.appName, 'AssetCrate');
  assert.deepEqual(await renamed.invoke('assets:load'), data.assets);
  assert.equal(fs.existsSync(currentPath), false);

  const separate = await openLibrary(currentPath, path.join(root, 'other-app-data'));
  assert.deepEqual(await separate.invoke('assets:load'), []);
  const current = await openLibrary(currentPath);
  assert.deepEqual(await current.invoke('assets:load'), []);
});
