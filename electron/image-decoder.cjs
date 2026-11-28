const fs = require('node:fs');
const { getMimeType } = require('./asset-utils.cjs');

const THUMBNAIL_MAX_SIZE = 400;
const DEFAULT_IDLE_MS = 5000;

function createImageDecoder({ BrowserWindow, nativeImage, idleMs = DEFAULT_IDLE_MS }) {
  let decoderWindow = null;
  let ready = null;
  let activeJobs = 0;
  let idleTimer = null;

  function clearIdleTimer() {
    if (idleTimer) {
      clearTimeout(idleTimer);
      idleTimer = null;
    }
  }

  function close() {
    clearIdleTimer();
    const current = decoderWindow;
    decoderWindow = null;
    ready = null;
    if (current && !current.isDestroyed()) current.destroy();
  }

  function scheduleIdleClose() {
    clearIdleTimer();
    if (activeJobs > 0 || !decoderWindow) return;
    idleTimer = setTimeout(() => {
      idleTimer = null;
      if (activeJobs === 0) close();
    }, idleMs);
    idleTimer.unref?.();
  }

  function getDecoderWindow() {
    clearIdleTimer();
    if (!decoderWindow || decoderWindow.isDestroyed()) {
      const window = new BrowserWindow({
        show: false,
        webPreferences: { contextIsolation: true, nodeIntegration: false, sandbox: true },
      });
      decoderWindow = window;
      ready = window.loadURL('data:text/html,' + encodeURIComponent(
        '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; img-src data:"><title>Image decoder</title>'
      )).then(() => window).catch((error) => {
        if (decoderWindow === window) {
          decoderWindow = null;
          ready = null;
        }
        if (!window.isDestroyed()) window.destroy();
        throw error;
      });
    }
    return ready;
  }

  async function readImage(filename, maxSize) {
    const image = nativeImage.createFromPath(filename);
    if (!image.isEmpty()) {
      const size = image.getSize();
      const scale = maxSize ? Math.min(1, maxSize / Math.max(size.width, size.height)) : 1;
      return { image: scale < 1 ? image.resize({ width: Math.max(1, Math.round(size.width * scale)) }) : image, size };
    }

    const mime = getMimeType(filename);
    if (mime !== 'image/gif' && mime !== 'image/webp') return null;
    activeJobs += 1;
    try {
      const data = await fs.promises.readFile(filename);
      const source = `data:${mime};base64,${data.toString('base64')}`;
      const window = await getDecoderWindow();
      const decoded = await window.webContents.executeJavaScript(`(async () => {
        const image = new Image();
        image.src = ${JSON.stringify(source)};
        try { await image.decode(); } catch { return null; }
        const width = image.naturalWidth;
        const height = image.naturalHeight;
        const maximum = ${JSON.stringify(maxSize ?? null)};
        const scale = maximum ? Math.min(1, maximum / Math.max(width, height)) : 1;
        const canvas = document.createElement('canvas');
        canvas.width = Math.max(1, Math.round(width * scale));
        canvas.height = Math.max(1, Math.round(height * scale));
        canvas.getContext('2d').drawImage(image, 0, 0, canvas.width, canvas.height);
        return { width, height, png: canvas.toDataURL('image/png') };
      })()`);
      if (!decoded) return null;
      const decodedImage = nativeImage.createFromDataURL(decoded.png);
      return decodedImage.isEmpty() ? null : { image: decodedImage, size: { width: decoded.width, height: decoded.height } };
    } finally {
      activeJobs -= 1;
      scheduleIdleClose();
    }
  }

  async function createThumbnail(filename, thumbnailPath) {
    const result = await readImage(filename, THUMBNAIL_MAX_SIZE);
    if (!result) return null;
    const isJpeg = getMimeType(filename) === 'image/jpeg' && typeof result.image.toJPEG === 'function';
    const buffer = isJpeg ? result.image.toJPEG(82) : result.image.toPNG();
    await fs.promises.writeFile(thumbnailPath, buffer);
    return result.size;
  }

  return { createThumbnail, readImage, close };
}

module.exports = { createImageDecoder };
