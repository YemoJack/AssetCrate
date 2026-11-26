import type { SystemAdapter } from '../domain/assets';

export class ElectronSystemAdapter implements SystemAdapter {
  revealInFileManager(filePath: string) {
    if (!window.devAssetVault) return Promise.reject(new Error('Electron 主进程接口不可用'));
    return window.devAssetVault.revealInFileManager(filePath);
  }
}
