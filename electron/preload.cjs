const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('devAssetVault', {
  loadAssets: () => ipcRenderer.invoke('assets:load'),
  importImages: () => ipcRenderer.invoke('assets:import'),
  updateAsset: (id, changes) => ipcRenderer.invoke('assets:update', id, changes),
  deleteAssets: (ids) => ipcRenderer.invoke('assets:delete', ids),
  revealInFileManager: (filePath) => ipcRenderer.invoke('system:reveal', filePath),
});
