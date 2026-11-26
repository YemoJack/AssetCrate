const path = require('node:path');

const supportedExtensions = new Set(['.png', '.jpg', '.jpeg', '.webp', '.gif']);
const mimeTypes = Object.freeze({
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.webp': 'image/webp',
  '.gif': 'image/gif',
});
const reviewStatuses = new Set(['inbox', 'approved', 'archived']);

function getExtension(filePath) {
  return path.extname(filePath).toLowerCase();
}

function isSupportedImage(filePath) {
  return supportedExtensions.has(getExtension(filePath));
}

function getMimeType(filePath) {
  return mimeTypes[getExtension(filePath)] ?? null;
}

function normalizeTags(tags) {
  if (!Array.isArray(tags)) return [];
  return [...new Set(tags
    .filter((tag) => typeof tag === 'string')
    .map((tag) => tag.trim())
    .filter(Boolean))];
}

function parseTagsJson(value) {
  try {
    return normalizeTags(JSON.parse(value || '[]'));
  } catch {
    return [];
  }
}

function normalizeAssetPatch(changes, current) {
  const patch = changes && typeof changes === 'object' ? changes : {};
  const reviewStatus = reviewStatuses.has(patch.reviewStatus) ? patch.reviewStatus : current.review_status;
  const rating = Number.isInteger(patch.rating)
    ? Math.max(0, Math.min(5, patch.rating))
    : Number(current.rating);
  const favorite = patch.favorite === undefined
    ? Number(current.favorite)
    : (patch.favorite ? 1 : 0);
  const notes = typeof patch.notes === 'string' ? patch.notes : current.notes;
  const tags = Array.isArray(patch.tags) ? normalizeTags(patch.tags) : parseTagsJson(current.tags_json);
  return { reviewStatus, rating, favorite, notes, tags };
}

module.exports = {
  getExtension,
  getMimeType,
  isSupportedImage,
  mimeTypes,
  normalizeAssetPatch,
  normalizeTags,
  parseTagsJson,
  reviewStatuses,
  supportedExtensions,
};
