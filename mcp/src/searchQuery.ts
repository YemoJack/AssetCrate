import { extname } from 'node:path';

export type Comparison = '=' | '>' | '>=' | '<' | '<=';

export type SearchPredicate =
  | { type: 'text'; value: string }
  | { type: 'tag'; value: string }
  | { type: 'mediaKind'; value: string }
  | { type: 'format'; value: string }
  | { type: 'rating'; op: Comparison; value: number }
  | { type: 'favorite'; value: boolean }
  | { type: 'versions'; op: Comparison; value: number }
  | { type: 'width'; op: Comparison; value: number }
  | { type: 'height'; op: Comparison; value: number }
  | { type: 'size'; op: Comparison; value: number }
  | { type: 'unassigned'; value: boolean }
  | { type: 'prompt'; value: string }
  | { type: 'model'; value: string };

export type SearchClause = {
  negated: boolean;
  predicate: SearchPredicate;
};

export type SearchCandidate = {
  name: string;
  notes: string;
  tags: string[];
  generation: Record<string, string> | null;
  getGeneration?: () => Record<string, string> | null;
  mimeType: string;
  mediaKind: string;
  width: number;
  height: number;
  size: number;
  rating: number;
  favorite: boolean;
  versionCount: number;
  assigned: boolean;
};

const nonAsciiPattern = /[^\x00-\x7f]/;

function folded(value: string) {
  return nonAsciiPattern.test(value) ? value.normalize('NFC').toLowerCase() : value.toLowerCase();
}

function canonicalFormat(raw: string) {
  const cleaned = raw.trim().toLowerCase().replace(/^\.+/, '');
  if (cleaned === 'jpeg') return 'jpg';
  if (cleaned === 'tif') return 'tiff';
  if (cleaned === 'aif') return 'aiff';
  return cleaned;
}

function compareNumber(lhs: number, op: Comparison, rhs: number) {
  switch (op) {
    case '=': return lhs === rhs;
    case '>': return lhs > rhs;
    case '>=': return lhs >= rhs;
    case '<': return lhs < rhs;
    case '<=': return lhs <= rhs;
  }
}

function splitComparison(raw: string): [Comparison, string] {
  if (raw.startsWith('>=')) return ['>=', raw.slice(2)];
  if (raw.startsWith('<=')) return ['<=', raw.slice(2)];
  if (raw.startsWith('>')) return ['>', raw.slice(1)];
  if (raw.startsWith('<')) return ['<', raw.slice(1)];
  if (raw.startsWith('=')) return ['=', raw.slice(1)];
  return ['=', raw];
}

function parseIntComparison(raw: string): { op: Comparison; value: number } | null {
  const [op, rest] = splitComparison(raw);
  if (!/^-?\d+$/.test(rest)) return null;
  return { op, value: Number(rest) };
}

function parseBytesComparison(raw: string): { op: Comparison; value: number } | null {
  const [op, rest] = splitComparison(raw.toLowerCase());
  const match = /^(\d+(?:\.\d+)?)(gb|mb|kb|b)?$/.exec(rest);
  if (!match) return null;
  const amount = Number(match[1]);
  if (!Number.isFinite(amount) || amount < 0) return null;
  const unit = match[2] ?? 'b';
  const multiplier = unit === 'gb' ? 1024 ** 3 : unit === 'mb' ? 1024 ** 2 : unit === 'kb' ? 1024 : 1;
  return { op, value: Math.round(amount * multiplier) };
}

function parseBool(raw: string): boolean | null {
  switch (raw.toLowerCase()) {
    case 'true': case '1': case 'yes': case 'y': return true;
    case 'false': case '0': case 'no': case 'n': return false;
    default: return null;
  }
}

function parseMediaKind(raw: string): string | null {
  switch (raw.toLowerCase()) {
    case 'image': case 'img': case '图片': return 'image';
    case 'audio': case '音频': return 'audio';
    case 'video': case '视频': return 'video';
    case 'model': case '3d': case '模型': return 'model';
    case 'document': case 'doc': case 'pdf': case '文档': return 'document';
    case 'font': case '字体': return 'font';
    default: return null;
  }
}

function tokenize(input: string) {
  const tokens: Array<{ raw: string; negated: boolean; body: string }> = [];
  let index = 0;
  while (index < input.length) {
    while (index < input.length && /\s/.test(input[index])) index += 1;
    if (index >= input.length) break;
    const start = index;
    let negated = false;
    if (input[index] === '-' && index + 1 < input.length && !/\s/.test(input[index + 1])) {
      negated = true;
      index += 1;
    }
    let body = '';
    while (index < input.length && !/\s/.test(input[index])) {
      if (input[index] === '"') {
        index += 1;
        while (index < input.length && input[index] !== '"') {
          body += input[index];
          index += 1;
        }
        if (index < input.length && input[index] === '"') index += 1;
      } else {
        body += input[index];
        index += 1;
      }
    }
    tokens.push({ raw: input.slice(start, index), negated, body });
  }
  return tokens;
}

function parseStructured(token: { negated: boolean; body: string }): SearchClause | null {
  const colon = token.body.indexOf(':');
  if (colon <= 0) return null;
  const key = token.body.slice(0, colon).toLowerCase();
  const value = token.body.slice(colon + 1).trim();
  if (!value) return null;

  switch (key) {
    case 'tag':
      return { negated: token.negated, predicate: { type: 'tag', value: folded(value) } };
    case 'kind':
    case 'type': {
      const kind = parseMediaKind(value);
      return kind ? { negated: token.negated, predicate: { type: 'mediaKind', value: kind } } : null;
    }
    case 'format':
    case 'ext': {
      const format = canonicalFormat(value);
      return format ? { negated: token.negated, predicate: { type: 'format', value: format } } : null;
    }
    case 'rating': {
      const parsed = parseIntComparison(value);
      return parsed && parsed.value >= 0 && parsed.value <= 5
        ? { negated: token.negated, predicate: { type: 'rating', ...parsed } }
        : null;
    }
    case 'is': {
      const lower = value.toLowerCase();
      if (lower === 'favorite' || lower === 'fav' || lower === 'starred') {
        return { negated: token.negated, predicate: { type: 'favorite', value: true } };
      }
      if (lower === 'unassigned') {
        return { negated: token.negated, predicate: { type: 'unassigned', value: true } };
      }
      return null;
    }
    case 'favorite':
    case 'fav': {
      const flag = parseBool(value);
      return flag === null ? null : { negated: token.negated, predicate: { type: 'favorite', value: flag } };
    }
    case 'has': {
      const lower = value.toLowerCase();
      if (lower === 'versions' || lower === 'version' || lower === 'history') {
        return { negated: token.negated, predicate: { type: 'versions', op: '>=', value: 2 } };
      }
      return null;
    }
    case 'versions':
    case 'version': {
      const parsed = parseIntComparison(value);
      return parsed && parsed.value >= 0 ? { negated: token.negated, predicate: { type: 'versions', ...parsed } } : null;
    }
    case 'width':
    case 'w': {
      const parsed = parseIntComparison(value);
      return parsed && parsed.value >= 0 ? { negated: token.negated, predicate: { type: 'width', ...parsed } } : null;
    }
    case 'height':
    case 'h': {
      const parsed = parseIntComparison(value);
      return parsed && parsed.value >= 0 ? { negated: token.negated, predicate: { type: 'height', ...parsed } } : null;
    }
    case 'size': {
      const parsed = parseBytesComparison(value);
      return parsed ? { negated: token.negated, predicate: { type: 'size', ...parsed } } : null;
    }
    case 'unassigned': {
      const flag = parseBool(value);
      return flag === null ? null : { negated: token.negated, predicate: { type: 'unassigned', value: flag } };
    }
    case 'prompt':
      return { negated: token.negated, predicate: { type: 'prompt', value: folded(value) } };
    case 'model':
      return { negated: token.negated, predicate: { type: 'model', value: folded(value) } };
    default:
      return null;
  }
}

export function parseSearchQuery(raw: string): SearchClause[] {
  const clauses: SearchClause[] = [];
  for (const token of tokenize(raw)) {
    if (!token.raw) continue;
    const structured = parseStructured(token);
    if (structured) {
      clauses.push(structured);
    } else {
      const text = token.negated ? token.body : token.raw;
      if (text) clauses.push({ negated: token.negated, predicate: { type: 'text', value: folded(text) } });
    }
  }
  return clauses;
}

export function matchesSearchClauses(clauses: SearchClause[], candidate: SearchCandidate): boolean {
  if (!clauses.length) return true;
  let baseSearchable: string | null = null;
  let fullSearchable: string | null = null;
  let tagSet: Set<string> | null = null;
  let resolvedGeneration: Record<string, string> | null | undefined;
  const getGen = () => {
    if (resolvedGeneration === undefined) {
      resolvedGeneration = candidate.getGeneration ? candidate.getGeneration() : candidate.generation;
    }
    return resolvedGeneration;
  };
  const getBaseSearchable = () => {
    if (baseSearchable === null) {
      baseSearchable = folded([candidate.name, candidate.notes, ...candidate.tags].join(' '));
    }
    return baseSearchable;
  };
  const getFullSearchable = () => {
    if (fullSearchable === null) {
      const gen = getGen();
      if (!gen) {
        fullSearchable = getBaseSearchable();
      } else {
        fullSearchable = `${getBaseSearchable()} ${folded(Object.values(gen).join(' '))}`;
      }
    }
    return fullSearchable;
  };
  const getTagSet = () => {
    if (tagSet === null) tagSet = new Set(candidate.tags.map(folded));
    return tagSet;
  };

  for (const { negated, predicate } of clauses) {
    let matched = false;
    switch (predicate.type) {
      case 'text':
        // Fast check name/notes/tags before lazily parsing generation_json.
        matched = getBaseSearchable().includes(predicate.value) || getFullSearchable().includes(predicate.value);
        break;
      case 'tag':
        matched = getTagSet().has(predicate.value);
        break;
      case 'mediaKind':
        matched = candidate.mediaKind === predicate.value;
        break;
      case 'format': {
        const ext = canonicalFormat(extname(candidate.name));
        matched = ext === predicate.value;
        break;
      }
      case 'rating':
        matched = compareNumber(candidate.rating, predicate.op, predicate.value);
        break;
      case 'favorite':
        matched = candidate.favorite === predicate.value;
        break;
      case 'versions':
        matched = compareNumber(candidate.versionCount, predicate.op, predicate.value);
        break;
      case 'width':
        matched = compareNumber(candidate.width, predicate.op, predicate.value);
        break;
      case 'height':
        matched = compareNumber(candidate.height, predicate.op, predicate.value);
        break;
      case 'size':
        matched = compareNumber(candidate.size, predicate.op, predicate.value);
        break;
      case 'unassigned':
        matched = (!candidate.assigned) === predicate.value;
        break;
      case 'prompt': {
        const gen = getGen();
        const hay = gen ? folded([gen.prompt ?? '', gen.negativePrompt ?? ''].join(' ')) : '';
        matched = Boolean(hay.trim()) && hay.includes(predicate.value);
        break;
      }
      case 'model': {
        const gen = getGen();
        const hay = gen?.model ? folded(gen.model) : '';
        matched = Boolean(hay) && hay.includes(predicate.value);
        break;
      }
    }
    if (negated ? matched : !matched) return false;
  }
  return true;
}
