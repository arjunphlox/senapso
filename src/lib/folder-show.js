/**
 * The one rule for what Senapso shows (folder-only plan step 1, Dec 2 2026).
 *
 * An item shows when a readable Senapso file for it sits in one of the added folders.
 * The count is the number of cards shown, nothing else. A Senapso file that can't be read
 * (broken header, not downloaded yet, can't be opened) shows as a plain card with its
 * file name and a short note, so nothing is dropped without a trace. Items a library copy
 * holds with no file don't show; the Folders check lists them.
 *
 * Pure functions, no I/O. The web loads this as /lib/folder-show.js (folders.js); the
 * Apple twin is `Store/FolderShow.swift`. Both are checked against the same cases:
 * test/fixtures/folder-show.json (`node scripts/make-folder-show-fixtures.mjs`).
 *
 *   fileKind(path, head)          one .md file and the start of its text → what it is
 *   shown(folders, indexes, have) the added folders' indexes → the cards and the count
 */

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** Why a Senapso file shows as a plain card. Apps show `NOTES[reason]` under the file name. */
export const NOTES = {
  'no-header': 'No Senapso header at the top',
  'no-id': 'The header has no id',
  'bad-header': 'The header can’t be read',
  'bad-id': 'The id isn’t a Senapso id',
  'not-downloaded': 'Not downloaded yet',
  'unreadable': 'Can’t be opened',
};

/** Senapso keeps its items in an items/ folder: a file there is Senapso's, even when broken. */
const inItems = (path) => /(^|\/)items\//.test(String(path || ''));
/** People and places files: details items point to. A saved studio, person or foundry
 * there keeps its item id and is still an item (folder v2 moved them out of items/). */
const isEntityPath = (path) => /^(people|places)\//.test(String(path || ''));

/**
 * What one .md file is, from its path in the folder and the start of its text (the first
 * 4 KB is enough: the id is near the top of a Senapso header).
 *   head  the text, or null when the file couldn't be opened
 *   state 'not-downloaded' when iCloud hasn't brought the file to this device yet
 * Returns { item: id } | { entity: id } | { broken: reason } | null (a file of the
 * person's own, not a Senapso file: it never shows as a card).
 */
export function fileKind(path, head, state) {
  const name = String(path || '').split('/').pop();
  if (!name.toLowerCase().endsWith('.md') || name.startsWith('.')) return null;
  const ours = inItems(path);
  if (state === 'not-downloaded') return ours ? { broken: 'not-downloaded' } : null;
  if (head == null) return ours ? { broken: 'unreadable' } : null;
  const text = String(head).replace(/^﻿/, '');
  if (!/^---\r?\n/.test(text)) return ours ? { broken: 'no-header' } : null;
  const lines = text.split(/\r?\n/).slice(1);
  let raw = null;
  for (const l of lines) {
    const line = l.trim();
    if (line === '---') break;
    if (line.startsWith('id:')) { raw = line.slice(3).trim(); break; }
  }
  if (raw === null || raw === '') {
    if (isEntityPath(path)) return null;
    return ours ? { broken: 'no-id' } : null;
  }
  let id = raw;
  if (raw.startsWith('"')) {
    try { id = JSON.parse(raw); } catch { return ours ? { broken: 'bad-header' } : null; }
    if (typeof id !== 'string') return ours ? { broken: 'bad-header' } : null;
  }
  id = id.trim().toLowerCase();
  if (/^(person|place)-/.test(id)) return { entity: id };
  if (UUID.test(id)) return { item: id };
  if (isEntityPath(path)) return { entity: id };
  return ours ? { broken: 'bad-id' } : null;
}

/**
 * The cards Senapso shows for the added folders.
 *   folders  [{ id, addedAt }]
 *   indexes  { folderId: { files: { path: { id } }, broken?: { path: { reason, modified } } } }
 *   have     the item ids (any case) a library copy on this device holds
 * Returns {
 *   items:   [{ id, folderId, path, have }]  one per item (its main copy: the oldest-added
 *            folder, then the first path), in folder order; `have` false = the
 *            file's item isn't in this device's library yet (a plain card until it's read)
 *   broken:  [{ folderId, path, reason, note, modified }]
 *   missing: [id]  library items with no file in any folder (they don't show)
 *   count:   items.length + broken.length
 * }
 */
export function shown(folders, indexes, have = []) {
  const haveSet = new Set([...have].map((id) => String(id).toLowerCase()));
  const ordered = [...(folders || [])].sort((a, b) => (a.addedAt || 0) - (b.addedAt || 0) || String(a.id).localeCompare(String(b.id)));
  const byId = new Map();
  const broken = [];
  for (const f of ordered) {
    const ix = (indexes || {})[f.id] || {};
    for (const path of Object.keys(ix.files || {}).sort()) {
      const e = ix.files[path];
      const id = e && e.id ? String(e.id).toLowerCase() : '';
      if (!UUID.test(id) || byId.has(id)) continue;
      byId.set(id, { id, folderId: f.id, path, have: haveSet.has(id) });
    }
    for (const path of Object.keys(ix.broken || {}).sort()) {
      // A file already known by its last read (iCloud is downloading a newer copy) is its
      // item's card: not a second, plain one (iPhone, Dec 14 2026: 432 counted twice).
      if ((ix.files || {})[path]) continue;
      const b = ix.broken[path] || {};
      const reason = NOTES[b.reason] ? b.reason : 'unreadable';
      broken.push({ folderId: f.id, path, reason, note: NOTES[reason], modified: b.modified || 0 });
    }
  }
  const items = [...byId.values()];
  const missing = [...haveSet].filter((id) => UUID.test(id) && !byId.has(id)).sort();
  return { items, broken, missing, count: items.length + broken.length };
}

/** The plain card's title: the file name without .md. */
export function plainTitle(path) {
  return String(path || '').split('/').pop().replace(/\.md$/i, '') || 'Untitled';
}
