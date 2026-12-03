import { lstatSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, dirname, extname, isAbsolute, join, normalize, relative, sep } from 'node:path';
import { DatabaseSync, type SQLInputValue, type SQLOutputValue, type StatementSync } from 'node:sqlite';
import { pathToFileURL } from 'node:url';
import type { PageInput, SearchInput } from './queries.js';
import { matchesSearchClauses, parseSearchQuery, type SearchClause } from './searchQuery.js';

const indexName = 'dev-asset-vault.sqlite';
const profileNames = ['AssetCrate', 'dev-asset-vault', 'Electron'];
const assetOrder = {
  recent: 'imported_at DESC',
  oldest: 'imported_at ASC',
  rating: 'rating DESC, imported_at DESC',
  size: 'size DESC',
  'name-asc': 'name COLLATE NOCASE ASC',
  'name-desc': 'name COLLATE NOCASE DESC',
};

const safeFtsTermPattern = /^[a-z0-9_.\-\u4e00-\u9fff]{3,}$/;
const safeAsciiTermPattern = /^[a-z0-9_.-]+$/;
const safeAsciiTagPattern = /^[a-z0-9 _.-]+$/;
const safeFormatPattern = /^[a-z0-9]+$/;

function assetMediaKind(mimeType: string) {
  const value = mimeType.toLowerCase();
  if (value === 'application/pdf') return 'document';
  for (const kind of ['audio', 'model', 'video', 'font'] as const) {
    if (value.startsWith(kind + '/')) return kind;
  }
  return 'image';
}

function sqlMediaKindCondition(kind: string): string | null {
  switch (kind) {
    case 'document':
      return "LOWER(a.mime_type) = 'application/pdf'";
    case 'audio':
      return "LOWER(a.mime_type) LIKE 'audio/%'";
    case 'model':
      return "LOWER(a.mime_type) LIKE 'model/%'";
    case 'video':
      return "LOWER(a.mime_type) LIKE 'video/%'";
    case 'font':
      return "LOWER(a.mime_type) LIKE 'font/%'";
    case 'image':
      return "(LOWER(a.mime_type) <> 'application/pdf' AND LOWER(a.mime_type) NOT LIKE 'audio/%' AND LOWER(a.mime_type) NOT LIKE 'model/%' AND LOWER(a.mime_type) NOT LIKE 'video/%' AND LOWER(a.mime_type) NOT LIKE 'font/%')";
    default:
      return null;
  }
}

function sqlFormatCondition(canonicalExt: string, includeTiffAiffAliases: boolean): { sql: string; params: string[] } | null {
  if (!safeFormatPattern.test(canonicalExt)) return null;
  let suffixes: string[];
  if (canonicalExt === 'jpg') {
    suffixes = ['.jpg', '.jpeg'];
  } else if (includeTiffAiffAliases && canonicalExt === 'tiff') {
    suffixes = ['.tiff', '.tif'];
  } else if (includeTiffAiffAliases && canonicalExt === 'aiff') {
    suffixes = ['.aiff', '.aif'];
  } else {
    suffixes = ['.' + canonicalExt];
  }
  const parts = suffixes.map(suf => {
    const n = suf.length;
    return `(LENGTH(a.name) > ${n} AND LOWER(SUBSTR(a.name, -${n})) = ? AND SUBSTR(a.name, LENGTH(a.name) - ${n}, 1) <> '/')`;
  });
  return {
    sql: parts.length === 1 ? parts[0] : `(${parts.join(' OR ')})`,
    params: suffixes,
  };
}

type AssetRow = {
  id: string;
  name: string;
  file_path: string;
  thumbnail_path: string;
  mime_type: string;
  width: number;
  height: number;
  size: number;
  imported_at: number;
  rating: number;
  review_status: string;
  favorite: number;
  notes: string;
  tags_json: string;
  storage_mode: string;
  sha256: string | null;
  file_identity: string | null;
  original_source_path: string | null;
  generation_json: string | null;
  duration_ms: number | null;
  current_version: number | null;
  version_count: number;
};

type Membership = { projectId: string; categoryId: string | null };
type DirValidationCache = { vaultAssetsOK?: boolean; thumbnailsOK?: boolean };

export function discoverIndex(supportDirectory = join(homedir(), 'Library', 'Application Support')) {
  for (const profile of profileNames) {
    const index = join(supportDirectory, profile, indexName);
    if (statSync(index, { throwIfNoEntry: false })?.isFile()) return index;
  }
  throw new Error('AssetCrate index not found. Set ASSETCRATE_INDEX to an existing SQLite index.');
}

function resolveIndex(configuredIndex?: string) {
  const index = configuredIndex ?? discoverIndex();
  if (!isAbsolute(index) || !statSync(index, { throwIfNoEntry: false })?.isFile()) {
    throw new Error('ASSETCRATE_INDEX must be the absolute path to an existing SQLite index.');
  }
  return realpathSync(index);
}

function within(directory: string, filename: string) {
  const name = relative(directory, filename);
  return name !== '' && name !== '..' && !name.startsWith(`..${sep}`) && !isAbsolute(name);
}

function isCanonicalDir(path: string): boolean {
  try {
    return realpathSync(path) === path;
  } catch {
    return false;
  }
}

function isSafeSegment(segment: string): boolean {
  return segment.length > 0 && segment !== '.' && segment !== '..' && !segment.includes('/') && !segment.includes('\0');
}

function fileInfo(filename: string) {
  if (!isAbsolute(filename) || filename.includes('\0')) return null;
  try {
    const resolved = realpathSync(filename);
    const stats = statSync(resolved, { bigint: true });
    return stats.isFile() ? { resolved, identity: `${stats.dev}:${stats.ino}:${stats.birthtimeNs}`, size: Number(stats.size) } : null;
  } catch (error) {
    if (error instanceof Error && 'code' in error && typeof error.code === 'string'
      && ['ENOENT', 'ENOTDIR', 'EACCES', 'EPERM', 'ELOOP'].includes(error.code)) return null;
    throw error;
  }
}

function lstatIsDir(path: string): boolean {
  const st = lstatSync(path, { throwIfNoEntry: false });
  return Boolean(st && st.isDirectory());
}

function lstatIsRegFile(path: string): boolean {
  const st = lstatSync(path, { throwIfNoEntry: false });
  return Boolean(st && st.isFile());
}

function tags(value: string) {
  if (!value || value === '[]') return [];
  try {
    const parsed: unknown = JSON.parse(value);
    if (Array.isArray(parsed)) {
      return [...new Set(parsed.filter((tag): tag is string => typeof tag === 'string').map(tag => tag.trim()).filter(Boolean))];
    }
  } catch (error) {
    if (!(error instanceof SyntaxError)) throw error;
  }
  return [];
}

const nonAsciiPattern = /[^\x00-\x7f]/;

function folded(value: string) {
  return nonAsciiPattern.test(value) ? value.normalize('NFC').toLowerCase() : value.toLowerCase();
}

function imageGeneration(json: string | null) {
  if (!json) return null;
  try {
    const value: unknown = JSON.parse(json);
    if (value && typeof value === 'object' && !Array.isArray(value)) {
      const fields = Object.fromEntries(Object.entries(value).filter(([, content]) => typeof content === 'string'));
      return Object.keys(fields).length ? fields : null;
    }
  } catch (error) {
    if (!(error instanceof SyntaxError)) throw error;
  }
  return null;
}

function vaultLocation(db: DatabaseSync, profile: string, tables: Set<string>) {
  const recorded = tables.has('vault_location')
    ? db.prepare('SELECT root_path, assets_path FROM vault_location WHERE id = 1').get()
    : undefined;
  if (recorded) {
    const root = String(recorded.root_path);
    const assets = String(recorded.assets_path);
    if (!isAbsolute(root) || !isAbsolute(assets) || !within(root, assets)) {
      throw new Error('Invalid vault location in the AssetCrate index.');
    }
    return { root: normalize(root), assets: normalize(assets) };
  }

  let root = join(profile, 'vault');
  try {
    const config: unknown = JSON.parse(readFileSync(join(profile, 'config.json'), 'utf8'));
    if (config === null || typeof config !== 'object' || Array.isArray(config)) {
      throw new Error('Invalid AssetCrate config.json.');
    }
    if ('vaultPath' in config && config.vaultPath != null) {
      if (typeof config.vaultPath !== 'string' || !isAbsolute(config.vaultPath)) {
        throw new Error('config.json vaultPath must be an absolute path.');
      }
      root = config.vaultPath;
    }
  } catch (error) {
    if (!(error instanceof Error && 'code' in error && error.code === 'ENOENT')) throw error;
  }
  root = statSync(root, { throwIfNoEntry: false }) ? realpathSync(root) : normalize(root);
  return { root, assets: join(root, 'assets') };
}

type TextMatcherFn = (name: SQLOutputValue, notes: SQLOutputValue, rawTags: SQLOutputValue, generation: SQLOutputValue) => number;

class LibraryReader {
  private readonly tables: Set<string>;
  private readonly columns: Set<string>;
  private readonly profile: string;
  private readonly thumbnailsDir: string;
  private readonly thumbnailsCanonical: boolean;
  private vault: ReturnType<typeof vaultLocation>;
  private vaultAssetsCanonical: boolean;
  private readonly assetSelectColumns: string;
  private readonly getAssetStmt: StatementSync;
  private readonly countAssetsStmt: StatementSync;
  private readonly membershipsSingleStmt: StatementSync | null;
  private readonly hasProjectsCreatedAt: boolean;
  private activeTextMatcher: TextMatcherFn | null = null;

  constructor(private readonly db: DatabaseSync, private readonly index: string) {
    this.profile = dirname(index);
    this.thumbnailsDir = join(this.profile, 'thumbnails');
    this.thumbnailsCanonical = isCanonicalDir(this.thumbnailsDir);
    this.tables = new Set(db.prepare("SELECT name FROM sqlite_schema WHERE type = 'table'").all().map(row => String(row.name)));
    if (!this.tables.has('assets')) throw new Error('The selected file is not an AssetCrate index.');
    this.columns = new Set(db.prepare('PRAGMA table_info(assets)').all().map(row => String(row.name)));
    this.vault = vaultLocation(db, this.profile, this.tables);
    this.vaultAssetsCanonical = isCanonicalDir(this.vault.assets);
    this.assetSelectColumns = this.buildAssetColumns();
    this.getAssetStmt = db.prepare(`SELECT ${this.assetSelectColumns} FROM assets a WHERE a.id = ?`);
    this.countAssetsStmt = db.prepare('SELECT COUNT(*) AS count FROM assets');
    this.membershipsSingleStmt = this.tables.has('project_assets')
      ? db.prepare('SELECT project_id AS projectId, category_id AS categoryId FROM project_assets WHERE asset_id = ? ORDER BY project_id')
      : null;
    this.hasProjectsCreatedAt = this.tables.has('projects')
      ? db.prepare('PRAGMA table_info(projects)').all().some(row => row.name === 'created_at')
      : false;

    db.function('asset_text_matches', { deterministic: false }, (name, notes, rawTags, generation) => (
      this.activeTextMatcher ? this.activeTextMatcher(name, notes, rawTags, generation) : 1
    ));
  }

  refreshVault() {
    this.vault = vaultLocation(this.db, this.profile, this.tables);
    this.vaultAssetsCanonical = isCanonicalDir(this.vault.assets);
  }

  private field(name: string, fallback: string) {
    return this.columns.has(name) ? `a.${name}` : fallback;
  }

  private buildAssetColumns() {
    const versionCountExpr = this.tables.has('asset_versions')
      ? '(SELECT COUNT(*) FROM asset_versions av WHERE av.asset_id = a.id)'
      : '0';
    return `a.id, a.name, a.file_path, a.thumbnail_path, a.mime_type, a.width, a.height, a.size, a.imported_at,
      a.rating, a.review_status, a.favorite, a.notes, a.tags_json,
      ${this.field('storage_mode', "'legacy_external'")} AS storage_mode,
      ${this.field('sha256', 'NULL')} AS sha256,
      ${this.field('file_identity', 'NULL')} AS file_identity,
      ${this.field('original_source_path', 'NULL')} AS original_source_path,
      ${this.field('generation_json', 'NULL')} AS generation_json,
      ${this.field('duration_ms', 'NULL')} AS duration_ms,
      ${this.field('current_version', 'NULL')} AS current_version,
      ${versionCountExpr} AS version_count`;
  }

  private resolveManagedOriginalFast(id: string, filePath: string, dirCache: DirValidationCache): string | null {
    if (!isSafeSegment(id) || !filePath.startsWith('/') || filePath.includes('\0')) return null;
    const assetsRoot = this.vault.assets;
    const assetDir = `${assetsRoot}/${id}`;
    if (!filePath.startsWith(`${assetDir}/`)) return null;
    const filename = filePath.slice(assetDir.length + 1);
    if (!isSafeSegment(filename)) return null;

    if (this.vaultAssetsCanonical) {
      if (dirCache.vaultAssetsOK === undefined) {
        dirCache.vaultAssetsOK = lstatIsDir(assetsRoot);
      }
      if (!dirCache.vaultAssetsOK) return null;
      if (!lstatIsDir(assetDir)) return null;
      return lstatIsRegFile(filePath) ? filePath : null;
    }

    const original = fileInfo(filePath);
    if (original && dirname(filePath) === assetDir && dirname(assetDir) === assetsRoot && original.resolved === filePath) {
      return original.resolved;
    }
    return null;
  }

  private resolveThumbnailFast(thumbPath: string, dirCache: DirValidationCache): string | null {
    if (!thumbPath || !thumbPath.startsWith('/') || thumbPath.includes('\0')) return null;
    const thumbsRoot = this.thumbnailsDir;
    if (this.thumbnailsCanonical && thumbPath.startsWith(`${thumbsRoot}/`)) {
      const child = thumbPath.slice(thumbsRoot.length + 1);
      if (isSafeSegment(child)) {
        if (dirCache.thumbnailsOK === undefined) {
          dirCache.thumbnailsOK = lstatIsDir(thumbsRoot);
        }
        if (!dirCache.thumbnailsOK) return null;
        return lstatIsRegFile(thumbPath) ? thumbPath : null;
      }
    }
    const thumbnail = within(thumbsRoot, thumbPath) ? fileInfo(thumbPath) : null;
    return thumbnail && within(thumbsRoot, thumbnail.resolved) ? thumbnail.resolved : null;
  }

  private batchMemberships(assetIds: string[]): Map<string, Membership[]> {
    const map = new Map<string, Membership[]>();
    if (!this.tables.has('project_assets') || assetIds.length === 0) return map;
    const chunkSize = 500;
    for (let offset = 0; offset < assetIds.length; offset += chunkSize) {
      const slice = assetIds.slice(offset, offset + chunkSize);
      const placeholders = slice.map(() => '?').join(', ');
      const rows = this.db.prepare(
        `SELECT asset_id, project_id AS projectId, category_id AS categoryId
         FROM project_assets WHERE asset_id IN (${placeholders}) ORDER BY asset_id, project_id`,
      ).all(...slice);
      for (const row of rows) {
        const aid = String(row.asset_id);
        let list = map.get(aid);
        if (!list) {
          list = [];
          map.set(aid, list);
        }
        list.push({
          projectId: String(row.projectId),
          categoryId: row.categoryId == null ? null : String(row.categoryId),
        });
      }
    }
    return map;
  }

  private asset(row: Record<string, SQLOutputValue>, preloadedMemberships?: Membership[], dirCache: DirValidationCache = {}) {
    const asset = row as AssetRow;
    const managed = asset.storage_mode === 'managed';
    let filePath: string | null = null;
    if (managed) {
      filePath = this.resolveManagedOriginalFast(asset.id, asset.file_path, dirCache);
    } else {
      const original = fileInfo(asset.file_path);
      if (original && (!asset.file_identity || original.identity === asset.file_identity)) {
        filePath = original.resolved;
      }
    }

    const previewPath = this.resolveThumbnailFast(asset.thumbnail_path, dirCache);
    const memberships = preloadedMemberships !== undefined
      ? preloadedMemberships
      : (this.membershipsSingleStmt
        ? this.membershipsSingleStmt.all(asset.id).map(r => ({
          projectId: String(r.projectId),
          categoryId: r.categoryId == null ? null : String(r.categoryId),
        }))
        : []);
    const currentVersion = typeof asset.current_version === 'number' ? asset.current_version : null;
    const rawVersionCount = Number(asset.version_count ?? 0);
    const versionCount = rawVersionCount > 0 ? rawVersionCount : (currentVersion !== null ? 1 : 0);
    return {
      id: asset.id,
      name: asset.name,
      type: asset.mime_type.split('/')[0],
      mimeType: asset.mime_type,
      mediaKind: assetMediaKind(asset.mime_type),
      width: asset.width,
      height: asset.height,
      durationMs: asset.duration_ms,
      size: asset.size,
      source: asset.file_path,
      filePath,
      previewPath,
      previewUrl: previewPath ? pathToFileURL(previewPath).href : '',
      reviewStatus: asset.review_status,
      rating: asset.rating,
      favorite: Boolean(asset.favorite),
      notes: asset.notes,
      tags: tags(asset.tags_json),
      importedAt: asset.imported_at,
      sha256: asset.sha256,
      storageMode: asset.storage_mode,
      originalSourcePath: asset.original_source_path,
      generation: imageGeneration(asset.generation_json),
      fileStatus: filePath ? 'ok' : 'missing',
      libraryPath: managed && within(this.vault.assets, asset.file_path) ? relative(this.vault.root, asset.file_path) : null,
      currentVersion,
      versionCount,
      memberships,
    };
  }

  search(filters: SearchInput) {
    const clauses: string[] = [];
    const parameters: SQLInputValue[] = [];
    let prefix = '';
    const cteParams: SQLInputValue[] = [];

    if (filters.minRating > 0) {
      clauses.push('a.rating >= ?');
      parameters.push(filters.minRating);
    }

    let fromClause = 'FROM assets a';
    if (filters.projectId || filters.categoryId) {
      if (!this.tables.has('project_assets') || (filters.categoryId && !this.tables.has('project_categories'))) {
        return { assets: [], total: 0, limit: filters.limit, offset: filters.offset };
      }
      if (filters.projectId) {
        // (project_id, asset_id) is PRIMARY KEY on project_assets, so JOIN produces at most 1 row per asset
        // and drives execution from the project_assets B-tree index in O(project_size).
        fromClause = 'FROM project_assets p JOIN assets a ON a.id = p.asset_id';
        clauses.push('p.project_id = ?');
        parameters.push(filters.projectId);
        if (filters.categoryId && filters.includeSubcategories) {
          prefix = `WITH RECURSIVE descendants(id, project_id) AS (
            SELECT id, project_id FROM project_categories WHERE id = ?
            UNION
            SELECT child.id, child.project_id FROM project_categories child
            JOIN descendants parent ON child.parent_id = parent.id AND child.project_id = parent.project_id
          )`;
          cteParams.push(filters.categoryId);
          clauses.push('EXISTS (SELECT 1 FROM descendants d WHERE d.id = p.category_id AND d.project_id = p.project_id)');
        } else if (filters.categoryId) {
          clauses.push('p.category_id = ?');
          parameters.push(filters.categoryId);
        }
      } else {
        const scope: string[] = ['p.asset_id = a.id'];
        if (filters.categoryId && filters.includeSubcategories) {
          prefix = `WITH RECURSIVE descendants(id, project_id) AS (
            SELECT id, project_id FROM project_categories WHERE id = ?
            UNION
            SELECT child.id, child.project_id FROM project_categories child
            JOIN descendants parent ON child.parent_id = parent.id AND child.project_id = parent.project_id
          )`;
          cteParams.push(filters.categoryId);
          scope.push('EXISTS (SELECT 1 FROM descendants d WHERE d.id = p.category_id AND d.project_id = p.project_id)');
        } else if (filters.categoryId) {
          scope.push('p.category_id = ?');
          parameters.push(filters.categoryId);
        }
        clauses.push(`EXISTS (SELECT 1 FROM project_assets p WHERE ${scope.join(' AND ')})`);
      }
    }

    for (const [column, value] of [
      ['a.favorite', filters.favorite],
      ['a.review_status', filters.reviewStatus],
      ['a.mime_type', filters.mimeType],
    ] as const) {
      if (value === undefined) continue;
      clauses.push(`${column} = ?`);
      parameters.push(typeof value === 'boolean' ? Number(value) : value);
    }

    if (filters.mediaKind) {
      const cond = sqlMediaKindCondition(filters.mediaKind);
      if (cond) {
        clauses.push(cond);
      } else {
        return { assets: [], total: 0, limit: filters.limit, offset: filters.offset };
      }
    }

    if (filters.format) {
      const cleaned = filters.format.toLowerCase().replace(/^\./, '');
      const canonical = cleaned === 'jpeg' ? 'jpg' : cleaned;
      const cond = sqlFormatCondition(canonical, false);
      if (cond) {
        clauses.push(cond.sql);
        parameters.push(...cond.params);
      } else {
        this.db.function('asset_format_matches', { deterministic: false }, name => {
          const assetExtension = extname(String(name)).slice(1).toLowerCase();
          return Number((assetExtension === 'jpeg' ? 'jpg' : assetExtension) === canonical);
        });
        clauses.push('asset_format_matches(a.name)');
      }
    }

    const residualClauses: SearchClause[] = [];
    const requiredTags = (filters.tags ?? []).map(folded);
    const hasFTS = this.tables.has('assets_fts');
    const ftsTerms: string[] = [];
    const genCol = this.field('generation_json', 'NULL');
    const versionExpr = this.tables.has('asset_versions')
      ? '(SELECT COUNT(*) FROM asset_versions av WHERE av.asset_id = a.id)'
      : '0';

    if (filters.query) {
      const parsedClauses = parseSearchQuery(filters.query);
      for (const clause of parsedClauses) {
        const { negated, predicate } = clause;
        switch (predicate.type) {
          case 'rating':
            clauses.push(negated ? `NOT (a.rating ${predicate.op} ?)` : `a.rating ${predicate.op} ?`);
            parameters.push(predicate.value);
            break;
          case 'favorite': {
            const want = negated ? !predicate.value : predicate.value;
            clauses.push(want ? 'a.favorite <> 0' : 'a.favorite = 0');
            break;
          }
          case 'width':
            clauses.push(negated ? `NOT (a.width ${predicate.op} ?)` : `a.width ${predicate.op} ?`);
            parameters.push(predicate.value);
            break;
          case 'height':
            clauses.push(negated ? `NOT (a.height ${predicate.op} ?)` : `a.height ${predicate.op} ?`);
            parameters.push(predicate.value);
            break;
          case 'size':
            clauses.push(negated ? `NOT (a.size ${predicate.op} ?)` : `a.size ${predicate.op} ?`);
            parameters.push(predicate.value);
            break;
          case 'mediaKind': {
            const cond = sqlMediaKindCondition(predicate.value);
            if (cond) {
              clauses.push(negated ? `NOT (${cond})` : cond);
            } else {
              residualClauses.push(clause);
            }
            break;
          }
          case 'format': {
            const cond = sqlFormatCondition(predicate.value, true);
            if (cond) {
              clauses.push(negated ? `NOT (${cond.sql})` : cond.sql);
              parameters.push(...cond.params);
            } else {
              residualClauses.push(clause);
            }
            break;
          }
          case 'unassigned': {
            const wantUnassigned = negated ? !predicate.value : predicate.value;
            if (this.tables.has('project_assets')) {
              clauses.push(`${wantUnassigned ? 'NOT ' : ''}EXISTS (SELECT 1 FROM project_assets pa WHERE pa.asset_id = a.id)`);
            } else {
              clauses.push(wantUnassigned ? '1 = 1' : '1 = 0');
            }
            break;
          }
          case 'versions':
            clauses.push(negated ? `NOT (${versionExpr} ${predicate.op} ?)` : `${versionExpr} ${predicate.op} ?`);
            parameters.push(predicate.value);
            break;
          case 'tag':
            residualClauses.push(clause);
            if (!negated) {
              if (hasFTS && safeFtsTermPattern.test(predicate.value)) {
                ftsTerms.push(predicate.value);
              } else if (safeAsciiTagPattern.test(predicate.value)) {
                clauses.push('INSTR(LOWER(a.tags_json), ?) > 0');
                parameters.push(predicate.value);
              }
            }
            break;
          case 'prompt':
          case 'model':
            residualClauses.push(clause);
            if (!negated) {
              if (!this.columns.has('generation_json')) {
                clauses.push('1 = 0');
              } else if (hasFTS && safeFtsTermPattern.test(predicate.value)) {
                ftsTerms.push(predicate.value);
              } else if (safeAsciiTermPattern.test(predicate.value)) {
                clauses.push('a.generation_json IS NOT NULL AND INSTR(LOWER(a.generation_json), ?) > 0');
                parameters.push(predicate.value);
              }
            }
            break;
          case 'text':
            residualClauses.push(clause);
            if (!negated) {
              if (hasFTS && safeFtsTermPattern.test(predicate.value)) {
                ftsTerms.push(predicate.value);
              } else if (safeAsciiTermPattern.test(predicate.value)) {
                if (this.columns.has('generation_json')) {
                  clauses.push('(INSTR(LOWER(a.name), ?) > 0 OR INSTR(LOWER(a.notes), ?) > 0 OR INSTR(LOWER(a.tags_json), ?) > 0 OR (a.generation_json IS NOT NULL AND INSTR(LOWER(a.generation_json), ?) > 0))');
                  parameters.push(predicate.value, predicate.value, predicate.value, predicate.value);
                } else {
                  clauses.push('(INSTR(LOWER(a.name), ?) > 0 OR INSTR(LOWER(a.notes), ?) > 0 OR INSTR(LOWER(a.tags_json), ?) > 0)');
                  parameters.push(predicate.value, predicate.value, predicate.value);
                }
              }
            }
            break;
        }
      }
    }

    for (const tag of requiredTags) {
      if (hasFTS && safeFtsTermPattern.test(tag)) {
        ftsTerms.push(tag);
      } else if (safeAsciiTagPattern.test(tag)) {
        clauses.push('INSTR(LOWER(a.tags_json), ?) > 0');
        parameters.push(tag);
      }
    }

    if (ftsTerms.length > 0) {
      const uniqueTerms = [...new Set(ftsTerms)];
      clauses.push('a.rowid IN (SELECT rowid FROM assets_fts WHERE assets_fts MATCH ?)');
      parameters.push(uniqueTerms.map(t => `"${t}"`).join(' '));
    }

    const needsTextUDF = residualClauses.length > 0 || requiredTags.length > 0;
    if (needsTextUDF) {
      clauses.push(`asset_text_matches(a.name, a.notes, a.tags_json, ${genCol})`);
      this.activeTextMatcher = (name, notes, rawTags, generation) => {
        const labels = tags(String(rawTags));
        if (requiredTags.length > 0) {
          const labelsFolded = labels.map(folded);
          if (!requiredTags.every(tag => labelsFolded.includes(tag))) return 0;
        }
        if (residualClauses.length === 0) return 1;
        return Number(matchesSearchClauses(residualClauses, {
          name: String(name),
          notes: String(notes),
          tags: labels,
          generation: null,
          getGeneration: () => imageGeneration(typeof generation === 'string' ? generation : null),
          mimeType: '',
          mediaKind: '',
          width: 0,
          height: 0,
          size: 0,
          rating: 0,
          favorite: false,
          versionCount: 0,
          assigned: false,
        }));
      };
    }

    const allParams = [...cteParams, ...parameters];
    const where = clauses.length > 0 ? `${fromClause} WHERE ${clauses.join(' AND ')}` : fromClause;
    try {
      let rows: Array<Record<string, SQLOutputValue>>;
      let total: number;
      if (!needsTextUDF) {
        // Pure SQL path: avoid COUNT(*) OVER() materializing all rows and avoid evaluating
        // correlated subqueries / wide columns before LIMIT by selecting sorted IDs first.
        total = Number(this.db.prepare(`${prefix} SELECT COUNT(*) AS count ${where}`).get(...allParams)?.count ?? 0);
        if (total === 0 || filters.offset >= total) {
          rows = [];
        } else {
          const idRows = this.db.prepare(`${prefix} SELECT a.id ${where}
            ORDER BY ${assetOrder[filters.sort]}, a.id DESC LIMIT ? OFFSET ?`).all(...allParams, filters.limit, filters.offset);
          if (idRows.length === 0) {
            rows = [];
          } else {
            const pageIds = idRows.map(r => String(r.id));
            const placeholders = pageIds.map(() => '?').join(', ');
            const hydrated = this.db.prepare(`SELECT ${this.assetSelectColumns} FROM assets a WHERE a.id IN (${placeholders})`).all(...pageIds);
            const byId = new Map(hydrated.map(r => [String(r.id), r]));
            rows = pageIds.map(id => byId.get(id)).filter((r): r is Record<string, SQLOutputValue> => r !== undefined);
          }
        }
      } else {
        // Text-UDF path: evaluate UDF once and store only tiny `a.id` in the window buffer, then hydrate page rows.
        const idRows = this.db.prepare(`${prefix} SELECT a.id, COUNT(*) OVER() AS _total ${where}
          ORDER BY ${assetOrder[filters.sort]}, a.id DESC LIMIT ? OFFSET ?`).all(...allParams, filters.limit, filters.offset);
        if (idRows.length > 0) {
          total = Number(idRows[0]._total);
          const pageIds = idRows.map(r => String(r.id));
          const placeholders = pageIds.map(() => '?').join(', ');
          const hydrated = this.db.prepare(`SELECT ${this.assetSelectColumns} FROM assets a WHERE a.id IN (${placeholders})`).all(...pageIds);
          const byId = new Map(hydrated.map(r => [String(r.id), r]));
          rows = pageIds.map(id => byId.get(id)).filter((r): r is Record<string, SQLOutputValue> => r !== undefined);
        } else if (filters.offset > 0) {
          total = Number(this.db.prepare(`${prefix} SELECT COUNT(*) AS count ${where}`).get(...allParams)?.count ?? 0);
          rows = [];
        } else {
          total = 0;
          rows = [];
        }
      }
      const membershipsMap = this.batchMemberships(rows.map(r => String(r.id)));
      const dirCache: DirValidationCache = {};
      return {
        assets: rows.map(row => this.asset(row, membershipsMap.get(String(row.id)) ?? [], dirCache)),
        total,
        limit: filters.limit,
        offset: filters.offset,
      };
    } finally {
      this.activeTextMatcher = null;
    }
  }

  getAsset(id: string) {
    const row = this.getAssetStmt.get(id);
    return row ? this.asset(row) : null;
  }

  assetVersions(assetId: string) {
    const row = this.db.prepare(`SELECT a.id, a.name, a.file_path,
      ${this.field('storage_mode', "'legacy_external'")} AS storage_mode,
      ${this.field('current_version', 'NULL')} AS current_version
      FROM assets a WHERE a.id = ?`).get(assetId);
    if (!row) return null;

    const id = String(row.id);
    const name = String(row.name);
    const filePath = String(row.file_path);
    const storageMode = String(row.storage_mode);
    const currentVersion = typeof row.current_version === 'number' ? row.current_version : null;
    const managed = storageMode === 'managed';

    const assetDir = join(this.vault.assets, id);
    const validManagedDir = managed
      && within(this.vault.assets, assetDir)
      && dirname(assetDir) === this.vault.assets
      && dirname(filePath) === assetDir;
    const objectsDir = join(assetDir, 'versions', 'objects');
    let resolvedObjectsDir: string | null = null;
    if (validManagedDir) {
      try {
        const real = realpathSync(objectsDir);
        if (within(this.vault.assets, real) && within(assetDir, real) && real === objectsDir) {
          resolvedObjectsDir = real;
        }
      } catch {
        resolvedObjectsDir = null;
      }
    }
    const expectedExt = extname(filePath).toLowerCase();

    const rows = this.tables.has('asset_versions')
      ? this.db.prepare(`SELECT version, object_path, sha256, size, width, height, duration_ms, source,
          created_at, note, restored_from FROM asset_versions WHERE asset_id = ? ORDER BY version ASC`).all(id)
      : [];

    const objectSizes = new Map<string, number>();
    let currentObjectPath: string | null = null;

    const versions = rows.map(item => {
      const version = Number(item.version);
      const objectPath = String(item.object_path);
      const sha256 = String(item.sha256);
      const size = Number(item.size ?? 0);
      objectSizes.set(objectPath, Math.max(objectSizes.get(objectPath) ?? 0, size));
      if (version === currentVersion) currentObjectPath = objectPath;

      let snapshotPath: string | null = null;
      const expectedObjectPath = expectedExt ? `objects/${sha256}${expectedExt}` : null;
      if (resolvedObjectsDir && expectedObjectPath && objectPath === expectedObjectPath
        && /^[0-9a-f]{64}$/.test(sha256)) {
        const candidate = join(assetDir, 'versions', objectPath);
        if (within(objectsDir, candidate)) {
          const info = fileInfo(candidate);
          if (info && within(resolvedObjectsDir, info.resolved)
            && dirname(info.resolved) === resolvedObjectsDir
            && info.size === size) {
            snapshotPath = info.resolved;
          }
        }
      }

      return {
        version,
        objectPath,
        sha256,
        size,
        width: Number(item.width ?? 0),
        height: Number(item.height ?? 0),
        durationMs: typeof item.duration_ms === 'number' ? item.duration_ms : null,
        source: String(item.source),
        createdAt: Number(item.created_at ?? 0),
        note: typeof item.note === 'string' ? item.note : null,
        restoredFrom: typeof item.restored_from === 'number' ? item.restored_from : null,
        snapshotPath,
      };
    });

    let totalBytes = 0;
    for (const size of objectSizes.values()) totalBytes += size;
    const currentBytes = currentObjectPath ? (objectSizes.get(currentObjectPath) ?? 0) : 0;
    const reclaimableBytes = Math.max(0, totalBytes - currentBytes);

    return {
      assetId: id,
      name,
      storageMode,
      currentVersion,
      versions,
      storage: {
        totalVersions: versions.length,
        historyVersions: versions.filter(v => v.version !== currentVersion).length,
        uniqueObjects: objectSizes.size,
        totalBytes,
        currentBytes,
        reclaimableBytes,
      },
    };
  }

  projects(includeArchived: boolean) {
    if (!this.tables.has('projects')) return [];
    return this.db.prepare(`SELECT id, name, archived, ${this.hasProjectsCreatedAt ? 'created_at' : '0'} AS createdAt FROM projects
      ${includeArchived ? '' : 'WHERE archived = 0'} ORDER BY archived, name_key, id`).all()
      .map(project => ({ ...project, archived: Boolean(project.archived) }));
  }

  categories(projectId: string) {
    if (!this.tables.has('project_categories')) return [];
    return this.db.prepare(`SELECT id, project_id AS projectId, parent_id AS parentId, name FROM project_categories
      WHERE project_id = ? ORDER BY name_key, id`).all(projectId).map(row => ({ ...row }));
  }

  syncTargets(projectId: string, categoryId?: string) {
    const parseJson = (raw: unknown) => {
      if (typeof raw !== 'string' || !raw) return {};
      try {
        const parsed: unknown = JSON.parse(raw);
        return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed as Record<string, unknown> : {};
      } catch {
        return {};
      }
    };
    const normalizeStringArray = (value: unknown) => (
      Array.isArray(value) ? value.filter((item): item is string => typeof item === 'string' && item.trim().length > 0) : []
    );
    const parseFilters = (raw: unknown) => {
      const obj = parseJson(raw);
      return {
        includeTags: normalizeStringArray(obj.includeTags),
        excludeTags: normalizeStringArray(obj.excludeTags),
        mediaKinds: normalizeStringArray(obj.mediaKinds),
        includeFormats: normalizeStringArray(obj.includeFormats),
        excludeFormats: normalizeStringArray(obj.excludeFormats),
        favoritesOnly: Boolean(obj.favoritesOnly),
        minRating: typeof obj.minRating === 'number' ? Math.max(0, Math.min(5, Math.trunc(obj.minRating))) : 0,
      };
    };
    const parseLayout = (raw: unknown) => {
      const obj = parseJson(raw);
      return {
        layout: typeof obj.layout === 'string' ? obj.layout : 'projectTree',
        naming: typeof obj.naming === 'string' ? obj.naming : 'preserve',
      };
    };
    const parseTransform = (raw: unknown) => {
      const obj = parseJson(raw);
      return {
        imageFormat: typeof obj.imageFormat === 'string' ? obj.imageFormat : 'original',
        quality: typeof obj.quality === 'number' ? Math.max(0.1, Math.min(1, obj.quality)) : 0.85,
        maxDimension: typeof obj.maxDimension === 'number' && obj.maxDimension > 0 ? Math.trunc(obj.maxDimension) : null,
        shrinkOnly: obj.shrinkOnly === undefined ? true : Boolean(obj.shrinkOnly),
        stripMetadata: Boolean(obj.stripMetadata),
        alphaBackground: typeof obj.alphaBackground === 'string' ? obj.alphaBackground : 'white',
        scaleSet: typeof obj.scaleSet === 'string' ? obj.scaleSet : 'single',
      };
    };

    const results: Array<{
      id: string;
      projectId: string;
      categoryId: string | null;
      name: string;
      destination: string;
      manifest: string | null;
      filters: ReturnType<typeof parseFilters>;
      layout: string;
      naming: string;
      transform: ReturnType<typeof parseTransform>;
      updatedAt: number;
    }> = [];
    const seen = new Set<string>();

    if (this.tables.has('assetcrate_sync_targets')) {
      const rows = categoryId !== undefined
        ? this.db.prepare(`SELECT id, project_id, category_id, name, destination, manifest, rules_json, layout_json, transform_json, updated_at
            FROM assetcrate_sync_targets WHERE project_id = ? AND category_id = ?
            ORDER BY updated_at DESC, name COLLATE NOCASE ASC, id ASC`).all(projectId, categoryId)
        : this.db.prepare(`SELECT id, project_id, category_id, name, destination, manifest, rules_json, layout_json, transform_json, updated_at
            FROM assetcrate_sync_targets WHERE project_id = ?
            ORDER BY CASE WHEN category_id = '' THEN 0 ELSE 1 END, updated_at DESC, name COLLATE NOCASE ASC, id ASC`).all(projectId);
      for (const row of rows) {
        const rawCategory = String(row.category_id ?? '');
        const destination = String(row.destination);
        seen.add(`${row.project_id}\0${rawCategory}\0${destination}`);
        const layout = parseLayout(row.layout_json);
        results.push({
          id: String(row.id),
          projectId: String(row.project_id),
          categoryId: rawCategory || null,
          name: String(row.name),
          destination,
          manifest: typeof row.manifest === 'string' ? row.manifest : null,
          filters: parseFilters(row.rules_json),
          layout: layout.layout,
          naming: layout.naming,
          transform: parseTransform(row.transform_json),
          updatedAt: Number(row.updated_at ?? 0),
        });
      }
    }

    if (this.tables.has('assetcrate_sync_preferences')) {
      const rows = categoryId !== undefined
        ? this.db.prepare(`SELECT project_id, category_id, destination, manifest
            FROM assetcrate_sync_preferences WHERE project_id = ? AND category_id = ?`).all(projectId, categoryId)
        : this.db.prepare(`SELECT project_id, category_id, destination, manifest
            FROM assetcrate_sync_preferences WHERE project_id = ?`).all(projectId);
      for (const row of rows) {
        const pId = String(row.project_id);
        const rawCategory = String(row.category_id ?? '');
        const destination = String(row.destination);
        if (seen.has(`${pId}\0${rawCategory}\0${destination}`)) continue;
        const legacyId = 'legacy:' + Buffer.from(`${pId}\0${rawCategory}`, 'utf8').toString('base64');
        results.push({
          id: legacyId,
          projectId: pId,
          categoryId: rawCategory || null,
          name: basename(destination) || '默认目标',
          destination,
          manifest: typeof row.manifest === 'string' ? row.manifest : null,
          filters: parseFilters('{}'),
          layout: 'projectTree',
          naming: 'preserve',
          transform: parseTransform('{}'),
          updatedAt: 0,
        });
      }
    }

    return results;
  }

  smartViews() {
    if (!this.tables.has('assetcrate_smart_views')) return [];
    const parseFilter = (raw: unknown) => {
      if (typeof raw !== 'string' || !raw) {
        return { mediaKind: null, format: null, tag: null, minRating: 0, favoritesOnly: false };
      }
      try {
        const parsed: unknown = JSON.parse(raw);
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          return { mediaKind: null, format: null, tag: null, minRating: 0, favoritesOnly: false };
        }
        const obj = parsed as Record<string, unknown>;
        return {
          mediaKind: typeof obj.mediaKind === 'string' ? obj.mediaKind : null,
          format: typeof obj.format === 'string' ? obj.format : null,
          tag: typeof obj.tag === 'string' ? obj.tag : null,
          minRating: typeof obj.minRating === 'number' ? Math.max(0, Math.min(5, Math.trunc(obj.minRating))) : 0,
          favoritesOnly: Boolean(obj.favoritesOnly),
        };
      } catch {
        return { mediaKind: null, format: null, tag: null, minRating: 0, favoritesOnly: false };
      }
    };
    return this.db.prepare(`SELECT id, name, symbol, query, filter_json, sort_order, created_at, updated_at
      FROM assetcrate_smart_views ORDER BY sort_order ASC, created_at ASC, id ASC`).all().map(row => ({
      id: String(row.id),
      name: String(row.name),
      symbol: String(row.symbol),
      query: String(row.query ?? ''),
      filter: parseFilter(row.filter_json),
      sortOrder: Number(row.sort_order ?? 0),
      createdAt: Number(row.created_at ?? 0),
      updatedAt: Number(row.updated_at ?? 0),
    }));
  }

  info() {
    const assetCount = Number(this.countAssetsStmt.get()?.count);
    return { indexPath: this.index, vaultPath: this.vault.root, assetsPath: this.vault.assets, assetCount };
  }

  duplicates({ limit, offset }: PageInput) {
    if (!this.columns.has('sha256')) return { groups: [], total: 0, limit, offset };
    const grouped = "FROM assets WHERE sha256 IS NOT NULL AND sha256 <> '' GROUP BY sha256 HAVING COUNT(*) > 1";
    const groupRows = this.db.prepare(`SELECT sha256, COUNT(*) AS count, COUNT(*) OVER() AS _total ${grouped}
      ORDER BY count DESC, sha256 LIMIT ? OFFSET ?`).all(limit, offset);
    let total: number;
    if (groupRows.length > 0) {
      total = Number(groupRows[0]._total);
    } else if (offset > 0) {
      total = Number(this.db.prepare(`SELECT COUNT(*) AS count FROM (SELECT sha256 ${grouped})`).get()?.count ?? 0);
    } else {
      total = 0;
    }
    const membersStmt = this.db.prepare(`SELECT ${this.assetSelectColumns} FROM assets a WHERE sha256 = ? ORDER BY imported_at DESC, id DESC LIMIT 25`);
    const groupMemberRows = groupRows.map(group => membersStmt.all(group.sha256));
    const allIds: string[] = [];
    for (const rows of groupMemberRows) {
      for (const row of rows) allIds.push(String(row.id));
    }
    const membershipsMap = this.batchMemberships(allIds);
    const dirCache: DirValidationCache = {};
    const groups = groupRows.map((group, idx) => ({
      sha256: group.sha256,
      count: group.count,
      assets: groupMemberRows[idx].map(row => this.asset(row, membershipsMap.get(String(row.id)) ?? [], dirCache)),
    }));
    return { groups, total, limit, offset };
  }
}

type CachedConnection = {
  indexPath: string;
  dev: bigint;
  ino: bigint;
  db: DatabaseSync;
  schemaVersionStmt: StatementSync;
  dataVersionStmt: StatementSync;
  schemaVersion: number;
  dataVersion: number;
  reader: LibraryReader;
};

export function openLibrary(configuredIndex = process.env.ASSETCRATE_INDEX) {
  let cached: CachedConnection | null = null;

  function closeCached() {
    if (cached) {
      try { cached.db.close(); } catch { /* ignore */ }
      cached = null;
    }
  }

  function ensureConnection(): CachedConnection {
    const candidatePath = configuredIndex ?? discoverIndex();
    if (!isAbsolute(candidatePath)) {
      closeCached();
      throw new Error('ASSETCRATE_INDEX must be the absolute path to an existing SQLite index.');
    }
    const st = statSync(candidatePath, { throwIfNoEntry: false, bigint: true });
    if (!st?.isFile()) {
      closeCached();
      throw new Error('ASSETCRATE_INDEX must be the absolute path to an existing SQLite index.');
    }
    if (cached && cached.dev === st.dev && cached.ino === st.ino) {
      return cached;
    }

    closeCached();
    const indexPath = realpathSync(candidatePath);
    const db = new DatabaseSync(indexPath, { readOnly: true, timeout: 2000 });
    try {
      const schemaVersionStmt = db.prepare('PRAGMA schema_version');
      const dataVersionStmt = db.prepare('PRAGMA data_version');
      const schemaVersion = Number(schemaVersionStmt.get()?.schema_version ?? 0);
      const dataVersion = Number(dataVersionStmt.get()?.data_version ?? 0);
      const reader = new LibraryReader(db, indexPath);
      cached = { indexPath, dev: st.dev, ino: st.ino, db, schemaVersionStmt, dataVersionStmt, schemaVersion, dataVersion, reader };
      return cached;
    } catch (error) {
      try { db.close(); } catch { /* ignore */ }
      throw error;
    }
  }

  function read<T>(operation: (reader: LibraryReader) => T): T {
    const conn = ensureConnection();
    conn.db.exec('BEGIN');
    try {
      const sv = Number(conn.schemaVersionStmt.get()?.schema_version ?? 0);
      const dv = Number(conn.dataVersionStmt.get()?.data_version ?? 0);
      if (sv !== conn.schemaVersion) {
        conn.reader = new LibraryReader(conn.db, conn.indexPath);
        conn.schemaVersion = sv;
        conn.dataVersion = dv;
      } else if (dv !== conn.dataVersion) {
        conn.reader.refreshVault();
        conn.dataVersion = dv;
      }
      return operation(conn.reader);
    } finally {
      try { conn.db.exec('ROLLBACK'); } catch { /* ignore */ }
    }
  }

  return {
    indexPath: () => ensureConnection().indexPath,
    close: () => closeCached(),
    search: (input: SearchInput) => read(reader => reader.search(input)),
    getAsset: (id: string) => read(reader => reader.getAsset(id)),
    assetVersions: (assetId: string) => read(reader => reader.assetVersions(assetId)),
    projects: (includeArchived: boolean) => read(reader => reader.projects(includeArchived)),
    categories: (projectId: string) => read(reader => reader.categories(projectId)),
    syncTargets: (projectId: string, categoryId?: string) => read(reader => reader.syncTargets(projectId, categoryId)),
    smartViews: () => read(reader => reader.smartViews()),
    info: () => read(reader => reader.info()),
    duplicates: (input: PageInput) => read(reader => reader.duplicates(input)),
  };
}

export type Library = ReturnType<typeof openLibrary>;
