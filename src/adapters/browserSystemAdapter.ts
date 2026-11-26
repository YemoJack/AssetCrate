import type { SystemAdapter } from '../domain/assets';

export class BrowserSystemAdapter implements SystemAdapter {
  async revealInFileManager(_path: string) {
    // Browser sessions cannot open Finder or another native file manager.
  }
}
