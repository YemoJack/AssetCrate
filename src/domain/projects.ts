export interface Project {
  id: string;
  name: string;
  archived: boolean;
  createdAt: number;
}

export interface ProjectCategory {
  id: string;
  projectId: string;
  parentId: string | null;
  name: string;
}

export type ProjectTarget = { projectId: string; categoryId: string | null };
export type ProjectScope = { projectId: string; categoryId?: string | null };
export type ProjectMembership = ProjectTarget & { assetId: string };
export type ProjectExportScope = ProjectScope & { assetIds?: string[]; includeShared?: boolean };

export interface ProjectLibrary {
  projects: Project[];
  categories: ProjectCategory[];
  memberships: ProjectMembership[];
}

export type ProjectCommand =
  | { type: 'createProject'; name: string; withDefaults: boolean }
  | { type: 'renameProject'; projectId: string; name: string }
  | { type: 'archiveProject'; projectId: string; archived: boolean }
  | { type: 'deleteProject'; projectId: string }
  | { type: 'createCategory'; projectId: string; parentId: string | null; name: string }
  | { type: 'editCategory'; projectId: string; categoryId: string; parentId: string | null; name: string }
  | { type: 'deleteCategory'; projectId: string; categoryId: string }
  | ({ type: 'assignAssets'; assetIds: string[] } & ProjectTarget)
  | { type: 'assignMultipleAssets'; assetIds: string[]; targets: ProjectTarget[] }
  | { type: 'removeAssets'; projectId: string; assetIds: string[] };

export type ProjectMutationResult = { library: ProjectLibrary; projectId?: string; categoryId?: string | null };
