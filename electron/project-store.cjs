const { randomUUID } = require('node:crypto');

function userError(message, code = 'UNKNOWN_ERROR') {
  return Object.assign(new Error(message), { code, messageForUser: true });
}

function normalizedName(value) {
  const name = typeof value === 'string' ? value.trim().normalize('NFC') : '';
  if (!name || name.length > 80 || /[<>:"/\\|?*\x00-\x1f]/.test(name) || /\.$/.test(name)
      || /^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(name)) {
    throw userError('请使用 1–80 个字符的名称，避免路径符号、末尾句点和系统保留名。');
  }
  return name;
}

function createProjectStore({ rows, run, persist, enqueue }) {
  run(`CREATE TABLE IF NOT EXISTS projects (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, name_key TEXT NOT NULL UNIQUE,
    archived INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS project_categories (
    id TEXT PRIMARY KEY, project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    parent_id TEXT REFERENCES project_categories(id) ON DELETE CASCADE, name TEXT NOT NULL, name_key TEXT NOT NULL
  );
  CREATE UNIQUE INDEX IF NOT EXISTS project_category_name ON project_categories(project_id, COALESCE(parent_id, ''), name_key);
  CREATE TABLE IF NOT EXISTS project_assets (
    project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    category_id TEXT REFERENCES project_categories(id) ON DELETE SET NULL,
    added_at INTEGER NOT NULL, PRIMARY KEY (project_id, asset_id)
  );
  CREATE INDEX IF NOT EXISTS project_assets_by_asset ON project_assets(asset_id);`);

  function listProjects() {
    return {
      projects: rows('SELECT id, name, archived, created_at AS createdAt FROM projects ORDER BY archived, name_key, id')
        .map((project) => ({ ...project, archived: Boolean(project.archived) })),
      categories: rows('SELECT id, project_id AS projectId, parent_id AS parentId, name FROM project_categories ORDER BY name_key, id'),
      memberships: rows('SELECT project_id AS projectId, asset_id AS assetId, category_id AS categoryId FROM project_assets'),
    };
  }

  function projectById(id, requireActive = false) {
    const project = typeof id === 'string' && rows('SELECT * FROM projects WHERE id = ?', [id])[0];
    if (!project) throw userError('找不到该项目。', 'FILE_NOT_FOUND');
    if (requireActive && project.archived) throw userError('此项目已归档，请先恢复项目。');
    return project;
  }

  function categoryById(projectId, id) {
    const category = typeof id === 'string' && rows('SELECT * FROM project_categories WHERE project_id = ? AND id = ?', [projectId, id])[0];
    if (!category) throw userError('找不到该项目中的分类。', 'FILE_NOT_FOUND');
    return category;
  }

  function checkImportTarget(target) {
    if (target == null) return null;
    if (typeof target !== 'object') throw userError('无法识别导入目标。');
    const { projectId, categoryId = null } = target;
    projectById(projectId, true);
    if (categoryId !== null) categoryById(projectId, categoryId);
    return { projectId, categoryId };
  }

  function hasAsset(projectId, assetId) {
    return rows('SELECT 1 FROM project_assets WHERE project_id = ? AND asset_id = ?', [projectId, assetId]).length > 0;
  }

  function attachNewAsset(target, assetId) {
    run('INSERT OR IGNORE INTO project_assets (project_id, asset_id, category_id, added_at) VALUES (?, ?, ?, ?)',
      [target.projectId, assetId, target.categoryId, Date.now()]);
  }

  function saveCategory(projectId, id, value, parentId) {
    const name = normalizedName(value);
    const key = name.toLowerCase();
    if (parentId !== null) {
      let parent = categoryById(projectId, parentId);
      while (parent) {
        if (parent.id === id) throw userError('分类不能移入自身或其子分类。');
        parent = parent.parent_id === null ? null : categoryById(projectId, parent.parent_id);
      }
    }
    if (rows('SELECT id FROM project_categories WHERE project_id = ? AND parent_id IS ? AND name_key = ? AND id != ?',
      [projectId, parentId, key, id]).length) throw userError('该层级已有同名分类。', 'TARGET_EXISTS');
    run(`INSERT INTO project_categories (id, project_id, parent_id, name, name_key) VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET parent_id = excluded.parent_id, name = excluded.name, name_key = excluded.name_key`,
      [id, projectId, parentId, name, key]);
  }

  function saveProjectName(id, value) {
    const name = normalizedName(value);
    const key = name.toLowerCase();
    if (rows('SELECT id FROM projects WHERE name_key = ? AND id != ?', [key, id]).length) {
      throw userError('已有同名项目。', 'TARGET_EXISTS');
    }
    run(`INSERT INTO projects (id, name, name_key, created_at) VALUES (?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET name = excluded.name, name_key = excluded.name_key`, [id, name, key, Date.now()]);
  }

  function assignAssets(command, targets) {
    if (!Array.isArray(targets) || !targets.length) throw userError('请选择至少一个项目。');
    const checkedTargets = targets.map(checkImportTarget);
    if (checkedTargets.some((target) => !target) || new Set(checkedTargets.map((target) => target.projectId)).size !== checkedTargets.length) {
      throw userError('每个项目只能选择一个归类位置。');
    }
    for (const id of assetIds(command)) {
      if (!rows('SELECT 1 FROM assets WHERE id = ?', [id]).length) throw userError('部分素材已不存在。', 'FILE_NOT_FOUND');
      for (const target of checkedTargets) {
        run(`INSERT INTO project_assets (project_id, asset_id, category_id, added_at) VALUES (?, ?, ?, ?)
          ON CONFLICT(project_id, asset_id) DO UPDATE SET category_id = excluded.category_id`,
          [target.projectId, id, target.categoryId, Date.now()]);
      }
    }
  }

  function mutateProject(command) {
    return enqueue(() => {
      if (!command || typeof command !== 'object') throw userError('无法识别项目操作。');
      let projectId = command.projectId;
      let categoryId = command.categoryId;
      persist(() => {
        if (command.type === 'createProject') {
          projectId = randomUUID();
          saveProjectName(projectId, command.name);
          if (command.withDefaults === true) {
            for (const name of ['角色', '场景', 'UI', '参考']) saveCategory(projectId, randomUUID(), name, null);
          }
          return;
        }
        if (command.type === 'assignMultipleAssets') {
          assignAssets(command, command.targets);
          return;
        }
        projectById(projectId, !['renameProject', 'archiveProject', 'deleteProject'].includes(command.type));
        switch (command.type) {
          case 'renameProject':
            saveProjectName(projectId, command.name);
            break;
          case 'archiveProject':
            run('UPDATE projects SET archived = ? WHERE id = ?', [Number(command.archived === true), projectId]);
            break;
          case 'deleteProject':
            run('DELETE FROM projects WHERE id = ?', [projectId]);
            break;
          case 'createCategory':
            categoryId = randomUUID();
            saveCategory(projectId, categoryId, command.name, command.parentId ?? null);
            break;
          case 'editCategory':
            categoryById(projectId, categoryId);
            saveCategory(projectId, categoryId, command.name, command.parentId ?? null);
            break;
          case 'deleteCategory':
            categoryById(projectId, categoryId);
            run('DELETE FROM project_categories WHERE id = ?', [categoryId]);
            break;
          case 'assignAssets':
            assignAssets(command, [{ projectId, categoryId }]);
            break;
          case 'removeAssets':
            for (const id of assetIds(command)) run('DELETE FROM project_assets WHERE project_id = ? AND asset_id = ?', [projectId, id]);
            break;
          default:
            throw userError('无法识别项目操作。');
        }
      });
      return { library: listProjects(), projectId, categoryId };
    });
  }

  function assetIds(command) {
    if (!Array.isArray(command.assetIds) || !command.assetIds.length
      || command.assetIds.some((id) => typeof id !== 'string')) throw userError('请选择要整理的素材。');
    return new Set(command.assetIds);
  }

  function exportEntries({ projectId, categoryId, assetIds: selectedIds } = {}) {
    const project = projectById(projectId);
    if (categoryId != null) categoryById(projectId, categoryId);
    const selected = Array.isArray(selectedIds) ? new Set(selectedIds) : null;
    const categories = new Map(rows('SELECT * FROM project_categories WHERE project_id = ?', [projectId]).map((category) => [category.id, category]));
    const entries = [];
    for (const member of rows('SELECT asset_id, category_id FROM project_assets WHERE project_id = ? ORDER BY added_at, asset_id', [projectId])) {
      if (selected && !selected.has(member.asset_id)) continue;
      const segments = [];
      let inScope = categoryId === undefined || member.category_id === categoryId;
      let current = categories.get(member.category_id);
      while (current) {
        segments.unshift(current.name);
        inScope ||= current.id === categoryId;
        current = categories.get(current.parent_id);
      }
      if (inScope) entries.push({ id: member.asset_id, segments });
    }
    return { name: project.name, entries };
  }

  return { listProjects, mutateProject, checkImportTarget, hasAsset, attachNewAsset, exportEntries };
}

module.exports = { createProjectStore, userError };
