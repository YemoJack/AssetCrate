import { createHash, timingSafeEqual } from 'node:crypto';
import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import { batchInput, libraryCommands, metadataPatch } from './commands.js';
import type { Library } from './library.js';
import { assetSort, identifier, searchInput } from './queries.js';

function send(res: ServerResponse, status: number, body: unknown) {
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
  });
  res.end(JSON.stringify(body));
}

function digest(value: string) {
  return createHash('sha256').update(value).digest();
}

function booleanParam(value: string | null) {
  if (value === null) return undefined;
  if (value === 'true' || value === '1') return true;
  if (value === 'false' || value === '0') return false;
  return value;
}

function integerParam(value: string | null, fallback: number, min: number, max: number) {
  const number = Number.parseInt(value ?? '', 10);
  return Number.isFinite(number) ? Math.min(max, Math.max(min, number)) : fallback;
}

function searchParams(params: URLSearchParams) {
  const sort = assetSort.safeParse(params.get('sort'));
  return searchInput.safeParse({
    query: params.get('q') ?? undefined,
    reviewStatus: params.get('status') || undefined,
    favorite: booleanParam(params.get('favorite')),
    projectId: params.get('projectId') ?? undefined,
    categoryId: params.get('categoryId') ?? undefined,
    includeSubcategories: booleanParam(params.get('includeSubcategories')),
    tags: params.getAll('tag'),
    format: params.get('format') || undefined,
    mediaKind: params.get('mediaKind') || undefined,
    mimeType: params.get('mimeType') || undefined,
    minRating: integerParam(params.get('minRating'), 0, 0, 5),
    limit: integerParam(params.get('limit'), 100, 1, 200),
    offset: integerParam(params.get('offset'), 0, 0, Number.MAX_SAFE_INTEGER),
    sort: sort.data,
  });
}

async function readPatch(request: IncomingMessage) {
  const chunks: Buffer[] = [];
  let length = 0;
  for await (const chunk of request.iterator({ destroyOnReturn: false })) {
    length += chunk.length;
    if (length > 32 * 1024) {
      request.resume();
      return null;
    }
    chunks.push(chunk);
  }
  try {
    return metadataPatch.safeParse(JSON.parse(Buffer.concat(chunks).toString('utf8')));
  } catch (error) {
    if (error instanceof SyntaxError) return undefined;
    throw error;
  }
}

export function startHttpApi(library: Library, { token, port }: { token: string; port: number }) {
  if (!token || /[^!-~]/.test(token)) throw new Error('Set ASSETCRATE_API_TOKEN to a nonempty token without whitespace.');
  if (!Number.isInteger(port) || port < 0 || port > 65535) throw new Error('Invalid AssetCrate API port.');
  const expected = digest(token);
  const commands = libraryCommands(library);
  const server = createServer(async (req, res) => {
    const authorization = /^Bearer ([^\s]+)$/i.exec(req.headers.authorization ?? '');
    if (!authorization || !timingSafeEqual(expected, digest(authorization[1]))) {
      res.setHeader('WWW-Authenticate', 'Bearer');
      return send(res, 401, { error: 'unauthorized' });
    }

    let url: URL;
    try {
      url = new URL(req.url ?? '/', 'http://127.0.0.1');
    } catch {
      return send(res, 400, { error: 'invalid URL' });
    }
    const detail = /^\/api\/assets\/([^/]+)$/.exec(url.pathname);
    const action = /^\/api\/changes\/([^/]+)\/(apply|undo)$/.exec(url.pathname);
    if (!detail && !action && !['/api/health', '/api/assets'].includes(url.pathname)) {
      return send(res, 404, { error: 'not found' });
    }
    const allowed = action ? ['POST'] : detail ? ['GET', 'PATCH'] : ['GET'];
    if (!allowed.includes(req.method ?? '')) {
      res.setHeader('Allow', allowed.join(', '));
      const error = detail && req.method === 'DELETE'
        ? 'Use the AssetCrate app to confirm deletion and move the original to Trash.'
        : 'method not allowed';
      return send(res, 405, { error });
    }

    try {
      if (action) {
        const batch = batchInput.safeParse({ batchId: decodeURIComponent(action[1]) });
        if (!batch.success) return send(res, 400, { error: 'invalid batch ID' });
        try {
          const execute = action[2] === 'apply' ? commands.apply : commands.undo;
          return send(res, 200, { batch: await execute(batch.data.batchId) });
        } catch (error) {
          return send(res, 409, { error: (error as Error).message });
        }
      }
      if (url.pathname === '/api/health') return send(res, 200, { ok: true, service: 'dev-asset-vault' });
      if (detail) {
        const parsed = identifier.safeParse(decodeURIComponent(detail[1]));
        if (!parsed.success) return send(res, 400, { error: 'invalid asset ID' });
        const asset = library.getAsset(parsed.data);
        if (!asset) return send(res, 404, { error: 'asset not found' });
        if (req.method === 'GET') return send(res, 200, asset);
        const patch = await readPatch(req);
        if (patch === null) return send(res, 413, { error: 'asset patch exceeds 32 KiB' });
        if (!patch?.success || !Object.keys(patch.data).length) return send(res, 400, { error: 'invalid asset patch' });
        try {
          const batch = await commands.propose({ assetIds: [parsed.data], ...patch.data });
          const batchId = String(batch.id);
          res.setHeader('Location', `/api/changes/${batchId}/apply`);
          return send(res, 202, { batch, approval: 'Review the batch in the AssetCrate File menu.' });
        } catch (error) {
          return send(res, 409, { error: (error as Error).message });
        }
      }
      if (url.searchParams.has('shared')) return send(res, 400, { error: 'invalid asset filter: shared' });
      const filters = searchParams(url.searchParams);
      if (!filters.success) {
        const keys = filters.error.issues.map(issue => issue.path.join('.')).join(', ');
        return send(res, 400, { error: `invalid asset filters: ${keys}` });
      }
      return send(res, 200, library.search(filters.data));
    } catch (error) {
      if (error instanceof URIError) return send(res, 400, { error: 'invalid asset ID' });
      console.error('AssetCrate API:', error);
      return send(res, 500, { error: 'unable to read the AssetCrate index' });
    }
  });
  return server.listen(port, '127.0.0.1');
}
