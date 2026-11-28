import type { AppError, SystemAdapter } from '../domain/assets';
import type { ProjectExportScope } from '../domain/projects';

function getApi() {
  if (!window.devAssetVault) throw new Error('Electron 主进程接口不可用');
  return window.devAssetVault;
}

export class ElectronSystemAdapter implements SystemAdapter {
  openVaultFolder() {
    return getApi().openVaultFolder();
  }

  revealInFileManager(assetId: string) {
    return getApi().revealInFileManager(assetId);
  }

  exportAssets(ids: string[]) {
    return getApi().exportAssets(ids);
  }

  exportProject(scope: ProjectExportScope) { return getApi().exportProject(scope); }

  openExportFolder() { return getApi().openExportFolder(); }

  copyAssetImage(assetId: string) {
    return getApi().copyAssetImage(assetId);
  }

  copyAssetPath(assetId: string) {
    return getApi().copyAssetPath(assetId);
  }

  getAssetPreview(assetId: string) {
    return getApi().getAssetPreview(assetId);
  }

  startAssetDrag(assetId: string) {
    getApi().startAssetDrag(assetId);
  }

  onAssetFileError(callback: (error: AppError) => void) {
    return getApi().onAssetFileError(callback);
  }
}
