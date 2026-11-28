const { spawn } = require('node:child_process');
const { readdirSync, statSync } = require('node:fs');
const path = require('node:path');
const electron = require('electron');

const root = path.join(__dirname, '..');
const mainDirectory = path.join(root, 'electron');
const rendererUrl = 'http://127.0.0.1:5173';

let child;
let restartRequested = false;
let stopping = false;

function revision() {
  return readdirSync(mainDirectory).filter((filename) => path.extname(filename) === '.cjs').sort().map((filename) => {
    const stats = statSync(path.join(mainDirectory, filename), { bigint: true, throwIfNoEntry: false });
    return `${filename}:${stats?.mtimeNs}:${stats?.ino}`;
  }).join('\n');
}

let previousRevision = revision();
const polling = setInterval(() => {
  const currentRevision = revision();
  if (currentRevision === previousRevision) return;
  previousRevision = currentRevision;
  if (!restartRequested) {
    restartRequested = true;
    child.kill();
  }
}, 400);

function startElectron() {
  child = spawn(electron, [path.join(mainDirectory, 'main.cjs')], {
    cwd: root,
    env: { ...process.env, ELECTRON_RENDERER_URL: rendererUrl },
    stdio: 'inherit',
  });
  child.on('error', (error) => console.error(error));
  child.on('close', (code) => {
    if (restartRequested && !stopping) {
      restartRequested = false;
      startElectron();
      return;
    }
    clearInterval(polling);
    process.exitCode = stopping ? 0 : code ?? 1;
  });
}

function stop() {
  if (stopping) return;
  stopping = true;
  clearInterval(polling);
  child.kill();
}

process.on('SIGINT', stop);
process.on('SIGTERM', stop);
startElectron();
