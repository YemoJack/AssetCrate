const fs = require('node:fs');
const path = require('node:path');
const { createHash, randomUUID } = require('node:crypto');

const errorCodes = {
  EACCES: 'PERMISSION_DENIED', EPERM: 'PERMISSION_DENIED', EXDEV: 'CROSS_DEVICE_ERROR',
  EEXIST: 'TARGET_EXISTS', ENOENT: 'FILE_NOT_FOUND', ENOTDIR: 'FILE_NOT_FOUND',
};

const errorMessages = {
  PERMISSION_DENIED: '系统拒绝访问该文件或文件夹。',
  CROSS_DEVICE_ERROR: '无法在两个磁盘之间传输文件。',
  TARGET_EXISTS: '目标位置已有同名文件。',
  FILE_NOT_FOUND: '文件或文件夹已不存在。',
  UNSUPPORTED_FORMAT: '所选文件不是支持的图片格式，或图片已损坏。',
  DB_ERROR: '无法保存素材库索引。',
  UNKNOWN_ERROR: '文件操作失败。',
};

function appError(code, message = errorMessages[code], detail) {
  return {
    code, message,
    ...(code === 'PERMISSION_DENIED' && {
      actionHint: '请在系统设置的「隐私与安全性 → 文件与文件夹」中检查授权，或选择其他文件夹。',
    }),
    ...(detail && { detail }),
  };
}

function mapFsError(error, message) {
  const code = errorCodes[error.code] ?? (Object.hasOwn(errorMessages, error.code) ? error.code : 'UNKNOWN_ERROR');
  const specific = { EROFS: '目标文件系统为只读。', ENOSPC: '目标磁盘空间不足。' }[error.code];
  return appError(code, message ?? specific ?? errorMessages[code], error.systemCode ?? error.code ?? error.message);
}

async function computeFileSha256(filePath) {
  const hash = createHash('sha256');
  for await (const chunk of fs.createReadStream(filePath)) hash.update(chunk);
  return hash.digest('hex');
}

function sanitizeFilename(filename) {
  const safe = path.basename(filename).replace(/[<>:"/\\|?*\x00-\x1f]/g, '_').trim();
  return safe && safe !== '.' && safe !== '..' ? safe : 'image';
}

async function safeCopyToDirectory(source, directory, preferredName = path.basename(source), { renameOnConflict = true } = {}) {
  const filename = sanitizeFilename(preferredName);
  const { name, ext } = path.parse(filename);
  for (let attempt = 0; ; attempt += 1) {
    const candidate = path.join(directory, attempt ? `${name} (${attempt})${ext}` : filename);
    try {
      await fs.promises.copyFile(source, candidate, fs.constants.COPYFILE_EXCL);
      return candidate;
    } catch (error) {
      if (error.code !== 'EEXIST' || !renameOnConflict) throw error;
    }
  }
}

async function safeMoveFile(source, destination) {
  if (path.resolve(source) === path.resolve(destination)) return;
  // Reserve the name so POSIX rename cannot overwrite a pre-existing file.
  const reservation = await fs.promises.open(destination, 'wx');
  await reservation.close();
  const staged = `${destination}.${randomUUID()}.tmp`;
  let sourceStats;
  try {
    try {
      await fs.promises.rename(source, destination);
      return;
    } catch (error) {
      if (error.code !== 'EXDEV') throw error;
    }
    sourceStats = await fs.promises.lstat(source, { bigint: true });
    await fs.promises.copyFile(source, staged, fs.constants.COPYFILE_EXCL);
    const [stagedStats, sourceHash, stagedHash] = await Promise.all([
      fs.promises.stat(staged, { bigint: true }), computeFileSha256(source), computeFileSha256(staged),
    ]);
    if (sourceStats.size !== stagedStats.size || sourceHash !== stagedHash) throw new Error('Copied file did not match its source');
    await fs.promises.rename(staged, destination);
  } catch (error) {
    await Promise.allSettled([fs.promises.rm(staged, { force: true }), fs.promises.rm(destination, { force: true })]);
    throw error;
  }
  // The destination is a verified copy. Keep it if removal fails.
  try {
    const current = await fs.promises.lstat(source, { bigint: true });
    if (!current.isFile() || current.dev !== sourceStats.dev || current.ino !== sourceStats.ino
      || current.mtimeNs !== sourceStats.mtimeNs || current.size !== sourceStats.size) {
      throw new Error('Source changed while completing the move');
    }
    await fs.promises.unlink(source);
  } catch (error) {
    return { warning: mapFsError(error, '文件已复制到目标位置，原文件未能移除。') };
  }
}

module.exports = { appError, computeFileSha256, mapFsError, safeCopyToDirectory, safeMoveFile, sanitizeFilename };
