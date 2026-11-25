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
  importedAt: number;
}

export interface AssetRepository {
  importImages(files: File[]): Promise<Asset[]>;
}
