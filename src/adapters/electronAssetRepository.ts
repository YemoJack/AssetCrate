import type { Asset, AssetPatch, AssetRepository } from '../domain/assets';

function getApi() {
  if (!window.devAssetVault) throw new Error('Electron 主进程接口不可用');
  return window.devAssetVault;
}

export class ElectronAssetRepository implements AssetRepository {
  loadAssets() {
    return getApi().loadAssets();
  }

  importImages(_files: File[] = []) {
    return getApi().importImages();
  }

  updateAsset(id: string, changes: AssetPatch) {
    return getApi().updateAsset(id, changes);
  }

  deleteAssets(ids: string[]) {
    return getApi().deleteAssets(ids);
  }
}
