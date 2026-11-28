import type { ProjectCommand, ProjectExportScope, ProjectLibrary, ProjectMutationResult, ProjectTarget } from './projects';

export type ReviewStatus = 'inbox' | 'approved' | 'archived';
export type AssetType = 'image';
export type StorageMode = 'managed' | 'legacy_external';
export type ImportMode = 'copy' | 'move';
export type AppErrorCode = 'PERMISSION_DENIED' | 'CROSS_DEVICE_ERROR' | 'TARGET_EXISTS'
  | 'FILE_NOT_FOUND' | 'UNSUPPORTED_FORMAT' | 'DB_ERROR' | 'UNKNOWN_ERROR';

export interface AppError {
  code: AppErrorCode;
  message: string;
  actionHint?: string;
  detail?: string;
}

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
  shared: boolean;
  notes: string;
  tags: string[];
  importedAt: number;
  sha256: string | null;
  storageMode: StorageMode;
  originalSourcePath: string | null;
  fileStatus: 'ok' | 'missing';
  libraryPath: string | null;
}

export type AssetPatch = Partial<Pick<Asset, 'reviewStatus' | 'rating' | 'favorite' | 'notes' | 'tags' | 'shared'>>;

export interface ImportResult {
  assets: Asset[];
  skipped: number;
  linked?: number;
  sharedAssets?: Asset[];
  failed: number;
  warnings: AppError[];
  errors: AppError[];
}

export type MigrationResult = ImportResult & { missing: number };
export type ExportResult = { paths: string[]; errors: AppError[]; directory?: string };
export type DeleteResult = { deletedIds: string[]; errors: AppError[] };
export type VaultInfo = {
  vaultPath: string;
  total: number;
  managedCount: number;
  legacyCount: number;
  apiPort: number | null;
};
export type VaultLocationResult = { vaultPath: string; copiedCount: number; changed: boolean; cleanupErrors: AppError[] };

export interface AssetRepository {
  loadAssets(): Promise<Asset[]>;
  importImages(options?: ImportOptions): Promise<ActionResult<ImportResult>>;
  importPaths(files: File[], target?: ProjectTarget | null, shared?: boolean): Promise<ActionResult<ImportResult>>;
  updateAsset(id: string, changes: AssetPatch): Promise<ActionResult<Asset>>;
  deleteAssets(ids: string[]): Promise<ActionResult<DeleteResult>>;
  migrateLegacyAssets(): Promise<ActionResult<MigrationResult>>;
  getVaultInfo(): Promise<VaultInfo>;
  changeVaultLocation(): Promise<ActionResult<VaultLocationResult>>;
  listProjects(): Promise<ProjectLibrary>;
  mutateProject(command: ProjectCommand): Promise<ActionResult<ProjectMutationResult>>;
}

export type ActionResult<T> = { data: T | null; error: null } | { data: null; error: AppError };
export type ImportOptions = { mode?: ImportMode; folder?: boolean; target?: ProjectTarget | null; shared?: boolean };

export interface SystemAdapter {
  revealInFileManager(assetId: string): Promise<ActionResult<Asset>>;
  openVaultFolder(): Promise<ActionResult<boolean>>;
  exportAssets(ids: string[]): Promise<ActionResult<ExportResult>>;
  exportProject(scope: ProjectExportScope): Promise<ActionResult<ExportResult>>;
  openExportFolder(): Promise<ActionResult<boolean>>;
  copyAssetImage(assetId: string): Promise<ActionResult<boolean>>;
  copyAssetPath(assetId: string): Promise<ActionResult<boolean>>;
  getAssetPreview(assetId: string): Promise<ActionResult<string>>;
  startAssetDrag(assetId: string): void;
  onAssetFileError(callback: (error: AppError) => void): () => void;
}
