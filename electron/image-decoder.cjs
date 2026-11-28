const fs = require('node:fs');
const { getMimeType } = require('./asset-utils.cjs');

function createImageDecoder({ BrowserWindow, nativeImage }) {
  let decoderWindow;
  let ready;

  function getDecoderWindow() {
    if (!decoderWindow || decoderWindow.isDestroyed()) {
      const window = new BrowserWindow({
        show: false,
        webPreferences: { contextIsolation: true, nodeIntegration: false, sandbox: true },
      });
      decoderWindow = window;
      ready = window.loadURL('data:text/html,' + encodeURIComponent(
        '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; img-src data:"><title>Image decoder</title>'
      )).then(() => window).catch((error) => {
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
  }

  async function createThumbnail(filename, thumbnailPath) {
    const result = await readImage(filename, 640);
    if (!result) return null;
    await fs.promises.writeFile(thumbnailPath, result.image.toPNG());
    return result.size;
  }

  function close() {
    if (decoderWindow && !decoderWindow.isDestroyed()) decoderWindow.destroy();
  }

  return { createThumbnail, readImage, close };
}

module.exports = { createImageDecoder };
