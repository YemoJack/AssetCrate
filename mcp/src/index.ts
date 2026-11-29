import { serveStdio } from '@modelcontextprotocol/server/stdio';
import { startHttpApi } from './http.js';
import { openLibrary } from './library.js';
import { createMcpServer } from './server.js';

const library = openLibrary();
const args = process.argv.slice(2);

try {
  if (args.length === 0) {
    serveStdio(() => createMcpServer(library), { onerror: error => console.error(error) });
  } else if (args.length === 1 && args[0] === '--http') {
    const port = Number(process.env.ASSETCRATE_API_PORT ?? process.env.DEV_ASSET_VAULT_API_PORT ?? 4317);
    const server = startHttpApi(library, { port, token: process.env.ASSETCRATE_API_TOKEN ?? '' });
    server.on('listening', () => {
      const address = server.address();
      if (address && typeof address !== 'string') console.error(`AssetCrate API listening on http://127.0.0.1:${address.port}`);
    });
    server.on('error', error => {
      console.error(error.message);
      process.exitCode = 1;
    });
  } else {
    throw new Error('Usage: node dist/index.js [--http]');
  }
} catch (error) {
  console.error(error instanceof Error ? error.message : error);
  process.exitCode = 1;
}
