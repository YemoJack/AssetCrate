import type { AssetPatch, AssetRepository, ImportOptions } from '../domain/assets';
import type { ProjectCommand, ProjectTarget } from '../domain/projects';

function getApi() {
  if (!window.devAssetVault) throw new Error('Electron 主进程接口不可用');
  return window.devAssetVault;
}

export class ElectronAssetRepository implements AssetRepository {
  loadAssets() {
    return getApi().loadAssets();
  }

  importImages(options?: ImportOptions) {
    return getApi().importImages(options);
  }

  importPaths(files: File[], target?: ProjectTarget | null, shared?: boolean) {
    return getApi().importPaths(files, target, shared);
  }

  listProjects() { return getApi().listProjects(); }

  mutateProject(command: ProjectCommand) { return getApi().mutateProject(command); }

  migrateLegacyAssets() {
    return getApi().migrateLegacyAssets();
  }

  getVaultInfo() {
    return getApi().getVaultInfo();
  }

  changeVaultLocation() {
    return getApi().changeVaultLocation();
  }

  updateAsset(id: string, changes: AssetPatch) {
    return getApi().updateAsset(id, changes);
  }

  deleteAssets(ids: string[]) {
    return getApi().deleteAssets(ids);
  }
}
