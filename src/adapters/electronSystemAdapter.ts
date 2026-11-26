import type { SystemAdapter } from '../domain/assets';

export class ElectronSystemAdapter implements SystemAdapter {
  revealInFileManager(filePath: string) {
    return window.devAssetVault?.revealInFileManager(filePath) ?? Promise.resolve();
  }
}
