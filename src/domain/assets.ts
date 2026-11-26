export type ReviewStatus = 'inbox' | 'approved' | 'archived';
export type AssetType = 'image';

export interface Asset {
  id: string;
  name: string;
  type: AssetType;
  mimeType: string;
  size: number;
  width: number;
  height: number;
  source: string;
  previewUrl: string;
  reviewStatus: ReviewStatus;
  rating: number;
  favorite: boolean;
  notes: string;
  tags: string[];
  importedAt: number;
}

export type AssetPatch = Partial<Pick<Asset, 'reviewStatus' | 'rating' | 'favorite' | 'notes' | 'tags'>>;

export interface AssetRepository {
  loadAssets(): Promise<Asset[]>;
  importImages(files?: File[]): Promise<Asset[]>;
  updateAsset(id: string, changes: AssetPatch): Promise<Asset | null>;
  deleteAssets(ids: string[]): Promise<void>;
}

export interface SystemAdapter {
  revealInFileManager(path: string): Promise<void>;
}

export interface MediaService {
  readDimensions(file: File): Promise<{ width: number; height: number }>;
  createPreviewUrl(file: Blob): string;
  revokePreviewUrl(url: string): void;
}
