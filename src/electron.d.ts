import type { Asset, AssetPatch, ImportResult } from './domain/assets';

interface ElectronAssetVaultApi {
  loadAssets(): Promise<Asset[]>;
  importImages(): Promise<ImportResult>;
  updateAsset(id: string, changes: AssetPatch): Promise<Asset | null>;
  deleteAssets(ids: string[]): Promise<void>;
  revealInFileManager(filePath: string): Promise<boolean>;
}

declare global {
  interface Window {
    devAssetVault?: ElectronAssetVaultApi;
  }
}

export {};
