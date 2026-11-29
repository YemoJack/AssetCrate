const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');

// Kept in sync with macos/Sources/AssetCrateCore/LibraryWriteLease.swift.
const LOCK_NAME = '.assetcrate-writer.sqlite';

function libraryError(message) {
  return Object.assign(new Error(message), { messageForUser: true });
}

function takeLibraryWriter(profile, databaseName) {
  fs.mkdirSync(profile, { recursive: true });
  const directory = fs.realpathSync(profile);
  const lock = new DatabaseSync(path.join(directory, LOCK_NAME));
  try {
    lock.exec('BEGIN EXCLUSIVE');
  } catch (error) {
    lock.close();
    if (error.errcode === 5 || error.errcode === 6) {
      throw libraryError('素材库正在使用。请等待原生版的导入完成，或完全退出另一实例后重试。');
    }
    throw error;
  }
  try {
    prepareIndexForExport(path.join(directory, databaseName));
  } catch (error) {
    lock.close();
    throw error;
  }
  return () => lock.close();
}

function prepareIndexForExport(filename) {
  const stats = fs.lstatSync(filename, { throwIfNoEntry: false });
  if (!stats) return;
  if (!stats.isFile()) throw libraryError('素材索引必须是常规文件。');
  const database = new DatabaseSync(filename);
  try {
    if (database.prepare("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'assetcrate_pending_imports'").get()
        && database.prepare('SELECT 1 FROM assetcrate_pending_imports LIMIT 1').get()) {
      throw libraryError('上次原生导入还有待恢复的文件。请在原生版重新导入后再打开 Electron。');
    }
    if (database.prepare("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'assetcrate_vault_move'").get()
        && database.prepare('SELECT 1 FROM assetcrate_vault_move LIMIT 1').get()) {
      throw libraryError('托管库搬迁仍有待恢复的文件。请在原生版设置中完成恢复后再打开 Electron。');
    }
    if (database.prepare('PRAGMA journal_mode').get().journal_mode !== 'wal') return;
    const checkpoint = database.prepare('PRAGMA wal_checkpoint(TRUNCATE)').get();
    if (checkpoint.busy !== 0 || database.prepare('PRAGMA journal_mode = DELETE').get().journal_mode !== 'delete') {
      throw libraryError('素材索引仍有打开的 SQLite 连接。请关闭其他连接后重试。');
    }
  } finally {
    database.close();
  }
}

module.exports = { takeLibraryWriter };
