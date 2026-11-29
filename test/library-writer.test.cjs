const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const test = require('node:test');
const { takeLibraryWriter } = require('../electron/library-writer.cjs');

const indexName = 'dev-asset-vault.sqlite';

function profile(t) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'assetcrate-writer-'));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  return directory;
}

test('the native and Electron writer lease excludes a second writer and can be reacquired', (t) => {
  const directory = profile(t);
  const native = new DatabaseSync(path.join(directory, '.assetcrate-writer.sqlite'));
  native.exec('BEGIN EXCLUSIVE');
  assert.throws(() => takeLibraryWriter(directory, indexName), /素材库正在使用/);
  native.close();
  const release = takeLibraryWriter(directory, indexName);
  assert.throws(() => takeLibraryWriter(directory, indexName), /素材库正在使用/);
  release();
  takeLibraryWriter(directory, indexName)();
});

test('Electron checkpoints committed WAL data left behind by an interrupted writer', (t) => {
  const directory = profile(t);
  const index = path.join(directory, indexName);
  const interrupted = spawnSync(process.execPath, ['-e', `
    const { DatabaseSync } = require('node:sqlite');
    const db = new DatabaseSync(process.argv[1]);
    db.exec("PRAGMA journal_mode = WAL; CREATE TABLE assets (id TEXT); INSERT INTO assets VALUES ('saved');");
    process.kill(process.pid, 'SIGKILL');
  `, index]);
  assert.equal(interrupted.signal, 'SIGKILL');
  assert.ok(fs.statSync(index + '-wal').size > 0);
  takeLibraryWriter(directory, indexName)();
  const reader = new DatabaseSync(index, { readOnly: true });
  assert.equal(reader.prepare('PRAGMA journal_mode').get().journal_mode, 'delete');
  assert.equal(reader.prepare('SELECT id FROM assets').get().id, 'saved');
  reader.close();
});

test('Electron leaves an interrupted native import for the native app to recover', (t) => {
  const directory = profile(t);
  const index = new DatabaseSync(path.join(directory, indexName));
  index.exec('CREATE TABLE assetcrate_pending_imports (id TEXT); INSERT INTO assetcrate_pending_imports VALUES (\'pending\');');
  index.close();
  assert.throws(() => takeLibraryWriter(directory, indexName), /还有待恢复/);
  const repair = new DatabaseSync(path.join(directory, indexName));
  repair.exec('DELETE FROM assetcrate_pending_imports');
  repair.close();
  takeLibraryWriter(directory, indexName)();
});

test('Electron preserves the vault move journal until native recovery completes', (t) => {
  const directory = profile(t);
  const filename = path.join(directory, indexName);
  const index = new DatabaseSync(filename);
  index.exec("CREATE TABLE assetcrate_vault_move (id INTEGER); INSERT INTO assetcrate_vault_move VALUES (1);");
  index.close();
  assert.throws(() => takeLibraryWriter(directory, indexName), /托管库搬迁仍有待恢复/);
  const repair = new DatabaseSync(filename);
  assert.equal(repair.prepare('SELECT id FROM assetcrate_vault_move').get().id, 1);
  repair.exec('DELETE FROM assetcrate_vault_move');
  repair.close();
  takeLibraryWriter(directory, indexName)();
});
