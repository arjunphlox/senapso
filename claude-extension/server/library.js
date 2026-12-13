/**
 * The Senapso Library folder as the Claude extension sees it (Dec 11 2026).
 *
 * Reads the folder with the same pure code the web app uses (src/lib/folder-read.js,
 * library.js, folder-canvas.js), so Claude sees exactly the items and canvases Senapso
 * shows. Files are read once and kept; each call looks at file dates only and reads
 * again just the files that changed, so a 7,888-item library costs one full read.
 *
 * Read only: nothing here writes to the folder.
 */
import fs from 'node:fs/promises';
import path from 'node:path';
import { readCopy, isLibraryId } from '../../src/lib/folder-write.js';
import { itemFromFile } from '../../src/lib/folder-read.js';
import { slimItem, words } from '../../src/lib/library.js';
import { fromFileText, DIR as CANVAS_DIR, EXT as CANVAS_EXT, LIBRARY_ID } from '../../src/lib/folder-canvas.js';

/** Folders Senapso never keeps items in: pictures, the 30-day trash, hidden folders. */
const SKIP_DIRS = new Set(['media', '.trash', 'node_modules']);
/** How many files are read at once. */
const BATCH = 64;
/**
 * A read this recent is used as it is: Claude often calls several tools in a row, and
 * looking at every file's date takes about a second on a 7,900-item iCloud folder.
 */
const FRESH_MS = 15000;

const posix = (p) => p.split(path.sep).join('/');

/** Every .md file and every projects/*.canvas file, with its date and size. */
async function walk(root) {
  const md = [];
  const canvases = [];
  async function visit(dir, rel) {
    let entries;
    try { entries = await fs.readdir(dir, { withFileTypes: true }); } catch { return; }
    for (const e of entries) {
      if (e.name.startsWith('.')) continue;
      const abs = path.join(dir, e.name);
      const r = rel ? `${rel}/${e.name}` : e.name;
      if (e.isDirectory()) {
        if (!SKIP_DIRS.has(e.name)) await visit(abs, r);
        continue;
      }
      if (!e.isFile()) continue;
      const lower = e.name.toLowerCase();
      const isMd = lower.endsWith('.md');
      const isCanvas = lower.endsWith(CANVAS_EXT) && r.startsWith(`${CANVAS_DIR}/`);
      if (!isMd && !isCanvas) continue;
      let st;
      try { st = await fs.stat(abs); } catch { continue; }
      (isMd ? md : canvases).push({ rel: r, abs, mtime: st.mtimeMs, size: st.size });
    }
  }
  await visit(root, '');
  return { md, canvases };
}

async function inBatches(list, fn) {
  const out = [];
  for (let i = 0; i < list.length; i += BATCH) {
    out.push(...await Promise.all(list.slice(i, i + BATCH).map(fn)));
  }
  return out;
}

/** A people/ or places/ file's entity: { id, name, kind, type, path }, or null. */
function entityOf(header, rel) {
  if (!header || !header.id) return null;
  if (!/^(people|places)\//.test(rel)) return null;
  return {
    id: String(header.id),
    name: header.name || header.title || String(header.id),
    kind: header.kind || null,
    type: rel.startsWith('places/') ? 'place' : 'person',
    path: rel,
  };
}

/** A header's cover or first picture, as a full path on this computer. */
function coverPath(header, abs) {
  const imgs = Array.isArray(header.images) ? header.images : [];
  const rel = header.cover || (imgs.find((i) => i && i.file) || {}).file;
  if (!rel || typeof rel !== 'string' || /^[a-z]+:/i.test(rel)) return null;
  return path.resolve(path.dirname(abs), rel);
}

/** One item file → the record Claude's tools work with. */
function recordOf(change, header, f, root) {
  const x = change.fields;
  const row = {
    slug: x.slug, title: x.title, kind: x.kind, domain: x.domain, source_url: x.source_url,
    author: x.author, tags: x.tags, summary: x.summary, added_at: x.added_at,
    last_opened_at: x.last_opened_at, cover_aspect: x.cover_aspect, og_image_path: null,
  };
  const slim = slimItem(row);
  delete slim.figma_image;
  delete slim.senapso_url;
  delete slim.image;
  const tags = Array.isArray(x.tags) ? x.tags : [];
  return {
    ...slim,
    id: change.id,
    file: f.rel,
    path: f.abs,
    cover: coverPath(header, f.abs),
    why: tags.filter((t) => t.category === 'intent').map((t) => t.tag),
    all_tags: tags.map((t) => ({ tag: t.tag, category: t.category || null, weight: t.weight })),
    open_count: x.open_count || 0,
    needs_review: !!x.needs_review,
    status: x.status || 'active',
    has_body: !!(x.body_markdown && x.body_markdown.trim()),
    // Words of the body, for search only (first 2,000 characters).
    body_words: x.body_markdown ? words(String(x.body_markdown).slice(0, 2000)).join(' ') : '',
  };
}

/**
 * A library folder, read lazily and kept fresh.
 *   const lib = openLibrary('/Users/me/Library/Mobile Documents/com~apple~CloudDocs/Senapso Library');
 *   const { items, canvases, entities } = await lib.load();
 */
export function openLibrary(root) {
  const cache = new Map();      // rel → { mtime, size, kind: 'item'|'entity'|'other', value }
  const canvasCache = new Map(); // rel → { mtime, size, value }
  let entitiesKey = '';
  let last = null;
  let running = null;

  /** One read at a time: a call made while a read runs gets that read's result. */
  let readAt = 0;
  function load({ force = false } = {}) {
    if (!force && last && Date.now() - readAt < FRESH_MS) return Promise.resolve(last);
    if (!running) running = loadNow().then((d) => { readAt = Date.now(); return d; }).finally(() => { running = null; });
    return running;
  }

  async function loadNow() {
    try {
      const st = await fs.stat(root);
      if (!st.isDirectory()) throw new Error('not a folder');
    } catch {
      throw new Error(`Can't open the Senapso Library folder at ${root}. Check the folder in the extension's settings.`);
    }
    const { md, canvases } = await walk(root);
    const live = new Set(md.map((f) => f.rel));
    for (const k of cache.keys()) if (!live.has(k)) cache.delete(k);

    const fresh = (f) => {
      const c = cache.get(f.rel);
      return c && c.mtime === f.mtime && c.size === f.size;
    };

    // 1. People and places first: item files point at them.
    const entityFiles = md.filter((f) => /^(people|places)\//.test(f.rel));
    await inBatches(entityFiles.filter((f) => !fresh(f)), async (f) => {
      let text = null;
      try { text = await fs.readFile(f.abs, 'utf8'); } catch { /* not downloaded or unreadable */ }
      const copy = text && readCopy(text);
      cache.set(f.rel, { mtime: f.mtime, size: f.size, text, header: copy ? copy.header : null });
    });
    const entities = entityFiles
      .map((f) => entityOf((cache.get(f.rel) || {}).header, f.rel))
      .filter(Boolean);
    const key = entities.map((e) => `${e.id}=${e.name}`).sort().join('|');
    if (key !== entitiesKey) {
      // A renamed person or place changes the items that point at it: read items again.
      for (const [k, c] of cache) if (c.item !== undefined) cache.delete(k);
      entitiesKey = key;
    }

    // 2. Items: any .md file whose header id is a Senapso item id (people files included).
    await inBatches(md.filter((f) => !fresh(f) || cache.get(f.rel).item === undefined), async (f) => {
      const had = cache.get(f.rel);
      let text = had && had.mtime === f.mtime && had.size === f.size ? had.text : null;
      if (text == null) {
        try { text = await fs.readFile(f.abs, 'utf8'); } catch { text = null; }
      }
      let item = null;
      const copy = text && readCopy(text);
      if (copy && isLibraryId(copy.header.id)) {
        try {
          const change = itemFromFile(text, f.rel, { entities, modified: f.mtime });
          if (change) item = recordOf(change, copy.header, f, root);
        } catch { item = null; }
      }
      // Keep only what the tools need; the text is read again when one item is opened.
      cache.set(f.rel, { mtime: f.mtime, size: f.size, header: copy ? copy.header : null, item });
    });

    const byId = new Map();
    for (const f of md) {
      const it = (cache.get(f.rel) || {}).item;
      if (!it || it.status === 'deleted') continue;
      // Two copies of one item (an iCloud " 2.md" copy): keep the first path in sort order.
      const had = byId.get(it.id);
      if (!had || f.rel < had.file) byId.set(it.id, it);
    }
    const items = [...byId.values()].sort((a, b) => String(b.added_at || '').localeCompare(String(a.added_at || '')));

    // 3. Canvases and saved views.
    const slugByPath = new Map(items.map((i) => [i.file.toLowerCase(), i.slug]));
    const slugForPath = (p) => slugByPath.get(posix(String(p || '')).replace(/^\.?\//, '').toLowerCase()) || null;
    const liveCanvas = new Set(canvases.map((f) => f.rel));
    for (const k of canvasCache.keys()) if (!liveCanvas.has(k)) canvasCache.delete(k);
    for (const f of canvases) {
      const c = canvasCache.get(f.rel);
      if (c && c.mtime === f.mtime && c.size === f.size) continue;
      let value = null;
      try { value = fromFileText(await fs.readFile(f.abs, 'utf8'), f.rel, slugForPath); } catch { value = null; }
      canvasCache.set(f.rel, { mtime: f.mtime, size: f.size, value });
    }
    const canvasList = canvases
      .map((f) => {
        const v = (canvasCache.get(f.rel) || {}).value;
        return v ? { ...v, file: f.rel } : null;
      })
      .filter(Boolean)
      .sort((a, b) => (a.id === LIBRARY_ID ? -1 : b.id === LIBRARY_ID ? 1 : a.name.localeCompare(b.name)));

    last = { items, canvases: canvasList, entities, root };
    return last;
  }

  /** The item file's text, read now. */
  async function itemText(item) {
    return fs.readFile(item.path, 'utf8');
  }

  return { load, itemText, root };
}
