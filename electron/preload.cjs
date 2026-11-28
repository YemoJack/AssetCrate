const { contextBridge, ipcRenderer, webUtils } = require('electron');

contextBridge.exposeInMainWorld('devAssetVault', {
  loadAssets: () => ipcRenderer.invoke('assets:load'),
  listProjects: () => ipcRenderer.invoke('projects:list'),
  mutateProject: (command) => ipcRenderer.invoke('projects:mutate', command),
  importImages: (options) => ipcRenderer.invoke('assets:import', options),
  importPaths: (files, target, shared) => ipcRenderer.invoke('assets:importPaths', files.map((file) => webUtils.getPathForFile(file)).filter(Boolean), target, shared),
  updateAsset: (id, changes) => ipcRenderer.invoke('assets:update', id, changes),
  deleteAssets: (ids) => ipcRenderer.invoke('assets:delete', ids),
  exportAssets: (ids) => ipcRenderer.invoke('assets:export', ids),
  exportProject: (scope) => ipcRenderer.invoke('projects:export', scope),
  openExportFolder: () => ipcRenderer.invoke('assets:openExportFolder'),
  migrateLegacyAssets: () => ipcRenderer.invoke('assets:migrateLegacy'),
  getVaultInfo: () => ipcRenderer.invoke('assets:vaultInfo'),
  changeVaultLocation: () => ipcRenderer.invoke('assets:changeVaultLocation'),
  openVaultFolder: () => ipcRenderer.invoke('assets:openVaultFolder'),
  getAssetPreview: (id) => ipcRenderer.invoke('assets:preview', id),
  copyAssetImage: (id) => ipcRenderer.invoke('assets:copyImage', id),
  copyAssetPath: (id) => ipcRenderer.invoke('assets:copyPath', id),
  revealInFileManager: (id) => ipcRenderer.invoke('assets:revealInFinder', id),
  startAssetDrag: (id) => ipcRenderer.send('assets:startDrag', id),
  onAssetFileError(callback) {
    const listener = (_event, error) => callback(error);
    ipcRenderer.on('assets:fileError', listener);
    return () => ipcRenderer.removeListener('assets:fileError', listener);
  },
});
