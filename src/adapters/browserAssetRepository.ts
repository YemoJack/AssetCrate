import type { Asset, AssetPatch, AssetRepository, MediaService } from '../domain/assets';

const supportedTypes = new Set(['image/png', 'image/jpeg', 'image/webp', 'image/gif']);

function createAssetId(file: File) {
  if (typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  return `${file.name}-${file.lastModified}-${Math.random().toString(36).slice(2)}`;
}

export class BrowserMediaService implements MediaService {
  readDimensions(file: File): Promise<{ width: number; height: number }> {
    return new Promise((resolve) => {
      const image = new Image();
      const url = URL.createObjectURL(file);
      image.onload = () => {
        resolve({ width: image.naturalWidth, height: image.naturalHeight });
        URL.revokeObjectURL(url);
      };
      image.onerror = () => {
        resolve({ width: 0, height: 0 });
        URL.revokeObjectURL(url);
      };
      image.src = url;
    });
  }

  createPreviewUrl(file: Blob) {
    return URL.createObjectURL(file);
  }

  revokePreviewUrl(url: string) {
    if (url.startsWith('blob:')) URL.revokeObjectURL(url);
  }
}

export class BrowserAssetRepository implements AssetRepository {
  private readonly media: MediaService;
  private readonly assets = new Map<string, Asset>();

  constructor(media: MediaService = new BrowserMediaService()) {
    this.media = media;
  }

  async loadAssets() {
    return [...this.assets.values()];
  }

  async importImages(files: File[] = []) {
    const imageFiles = files.filter((file) => supportedTypes.has(file.type));
    const imported = await Promise.all(imageFiles.map(async (file, index) => {
      const dimensions = await this.media.readDimensions(file);
      return {
        id: `${createAssetId(file)}-${index}`,
        name: file.name,
        type: 'image' as const,
        mimeType: file.type,
        size: file.size,
        ...dimensions,
        source: '当前浏览器会话',
        previewUrl: this.media.createPreviewUrl(file),
        reviewStatus: 'inbox' as const,
        rating: 0,
        favorite: false,
        notes: '',
        tags: [],
        importedAt: Date.now(),
      } satisfies Asset;
    }));
    imported.forEach((asset) => this.assets.set(asset.id, asset));
    return imported;
  }

  async updateAsset(id: string, changes: AssetPatch) {
    const asset = this.assets.get(id);
    if (!asset) return null;
    const updated = { ...asset, ...changes };
    this.assets.set(id, updated);
    return updated;
  }

  async deleteAssets(ids: string[]) {
    ids.forEach((id) => {
      const asset = this.assets.get(id);
      if (asset) this.media.revokePreviewUrl(asset.previewUrl);
      this.assets.delete(id);
    });
  }
}
