const fs = require('node:fs');
const path = require('node:path');
const { isSupportedImage } = require('./asset-utils.cjs');

const unavailablePathErrors = new Set(['ENOENT', 'ENOTDIR', 'EACCES', 'EPERM', 'ELOOP']);

function fileIdentity(stats) {
  return `${stats.dev}:${stats.ino}:${stats.birthtimeNs}`;
}

function readFileStats(filePath) {
  try {
    const stats = fs.statSync(filePath, { bigint: true });
    return stats.isFile() ? stats : null;
  } catch (error) {
    if (unavailablePathErrors.has(error.code)) return null;
    throw error;
  }
}

async function findMovedImage(identity, directories, acceptPath) {
  if (!identity) return null;

  const seen = new Set();
  let entriesRemaining = 5000;
  let directoriesRemaining = 100;
  async function scan(directory, depth) {
    if (seen.has(directory) || !entriesRemaining || !directoriesRemaining) return null;
    seen.add(directory);
    directoriesRemaining -= 1;
    const children = [];
    try {
      for await (const entry of await fs.promises.opendir(directory)) {
        if (!entriesRemaining) break;
        entriesRemaining -= 1;
        const candidate = path.join(directory, entry.name);
        if (entry.isDirectory() && depth && !entry.name.startsWith('.')) children.push(candidate);
        if (!entry.isFile() || !isSupportedImage(candidate)) continue;
        const stats = readFileStats(candidate);
        if (stats && fileIdentity(stats) === identity && acceptPath(candidate)) return candidate;
      }
    } catch (error) {
      if (!unavailablePathErrors.has(error.code)) throw error;
    }
    for (const child of children) {
      const match = await scan(child, depth - 1);
      if (match) return match;
    }
    return null;
  }

  for (const [directory, depth] of directories) {
    const match = await scan(directory, depth);
    if (match) return match;
    if (!directoriesRemaining || !entriesRemaining) break;
  }
  return null;
}

module.exports = { fileIdentity, readFileStats, findMovedImage };
