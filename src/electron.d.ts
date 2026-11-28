import type { AssetRepository, SystemAdapter } from './domain/assets';

type ElectronAssetVaultApi = AssetRepository & SystemAdapter;

declare global {
  interface Window {
    devAssetVault?: ElectronAssetVaultApi;
  }
}

export {};
