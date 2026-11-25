import type { Asset, AssetRepository } from '../domain/assets';

const supportedTypes = new Set(['image/png', 'image/jpeg', 'image/webp', 'image/gif']);

function readDimensions(file: File): Promise<{ width: number; height: number }> {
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

export class BrowserAssetRepository implements AssetRepository {
  async importImages(files: File[]): Promise<Asset[]> {
    const imageFiles = files.filter((file) => supportedTypes.has(file.type));
    return Promise.all(imageFiles.map(async (file, index) => {
      const dimensions = await readDimensions(file);
      return {
        id: `${file.name}-${file.lastModified}-${index}`,
        name: file.name,
        type: 'image' as const,
        mimeType: file.type,
        size: file.size,
        ...dimensions,
        source: '当前会话导入',
        previewUrl: URL.createObjectURL(file),
        reviewStatus: 'inbox' as const,
        rating: 0,
        favorite: false,
        notes: '',
        importedAt: Date.now(),
      } satisfies Asset;
    }));
  }
}
