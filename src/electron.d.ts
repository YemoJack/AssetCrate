import type { Asset, AssetPatch } from './domain/assets';

interface ElectronAssetVaultApi {
  loadAssets(): Promise<Asset[]>;
  importImages(): Promise<Asset[]>;
  updateAsset(id: string, changes: AssetPatch): Promise<Asset | null>;
  deleteAssets(ids: string[]): Promise<void>;
  revealInFileManager(filePath: string): Promise<void>;
}

declare global {
  interface Window {
    devAssetVault?: ElectronAssetVaultApi;
  }
}

export {};
