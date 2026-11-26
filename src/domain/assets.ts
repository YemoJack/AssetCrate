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

export interface ImportResult {
  assets: Asset[];
  skipped: number;
  failed: number;
}

export interface AssetRepository {
  loadAssets(): Promise<Asset[]>;
  importImages(): Promise<ImportResult>;
  updateAsset(id: string, changes: AssetPatch): Promise<Asset | null>;
  deleteAssets(ids: string[]): Promise<void>;
}

export interface SystemAdapter {
  revealInFileManager(path: string): Promise<boolean>;
}
