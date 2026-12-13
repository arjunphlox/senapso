/**
 * The Senapso extension's tools (read only, Dec 11 2026).
 *
 * Same tool names as the old Senapso MCP server on the Worker (retired Dec 11 2026), now
 * reading the library folder: search_library, get_item, related_items, list_canvases,
 * get_canvas, plus library_stats (counts over time, for insights) and get_picture.
 * Writing tools (new canvas, add, link, note) come in the next step.
 */
import fs from 'node:fs/promises';
import path from 'node:path';
import { search, related, layer1 } from '../../src/lib/library.js';
import { LIBRARY_ID } from '../../src/lib/folder-canvas.js';
import { readCopy } from '../../src/lib/folder-write.js';

export const KINDS = ['website', 'tool', 'post', 'product', 'resource', 'article', 'course', 'book', 'image', 'video', 'music', 'snippet', 'typeface', 'note', 'pdf', 'place', 'individual', 'studio', 'foundry'];
const FIELDS = ['kind', 'tag', 'colour', 'site', 'place', 'why'];
const PERIODS = ['none', 'year', 'month'];
const PICTURE_TYPES = { '.webp': 'image/webp', '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif' };
/** Claude takes pictures up to about 5 MB. */
const MAX_PICTURE = 4.5 * 1024 * 1024;

const readOnly = { readOnlyHint: true, destructiveHint: false, openWorldHint: false };

export const TOOLS = [
  {
    name: 'search_library',
    title: 'Search my Senapso library',
    description: 'Search the saves in the Senapso Library by words, kind, tag, colour or date. Every word must match the title, site, author, place, tags, summary or note text. Returns short items, newest-matching first by score.',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string', description: 'Words to match. Leave empty to list by filters only.' },
        kind: { type: 'string', description: `One of: ${KINDS.join(', ')}` },
        tag: { type: 'string', description: 'A tag name, e.g. "wayfinding"' },
        colour: { type: 'string', description: 'A colour name (e.g. "cobalt blue") or #hex' },
        from: { type: 'string', description: 'Saved on or after this date (YYYY-MM-DD)' },
        to: { type: 'string', description: 'Saved on or before this date (YYYY-MM-DD)' },
        limit: { type: 'integer', minimum: 1, maximum: 100, default: 25 },
      },
    },
    annotations: { title: 'Search my Senapso library', ...readOnly },
  },
  {
    name: 'get_item',
    title: 'Open one save',
    description: 'Everything about one save by its slug: all tags, summary, why it was saved, people and places, and its written note or page text (up to max_chars).',
    inputSchema: {
      type: 'object',
      properties: {
        slug: { type: 'string' },
        max_chars: { type: 'integer', minimum: 0, maximum: 40000, default: 8000, description: 'How much of the note or page text to return' },
      },
      required: ['slug'],
    },
    annotations: { title: 'Open one save', ...readOnly },
  },
  {
    name: 'related_items',
    title: 'Related saves',
    description: 'Saves related to one save, with the reasons Senapso links them (same colour, style, idea, place, kind or source). Rules only, the same as the hover lines on Senapso\'s canvas.',
    inputSchema: {
      type: 'object',
      properties: { slug: { type: 'string' }, limit: { type: 'integer', minimum: 1, maximum: 50, default: 12 } },
      required: ['slug'],
    },
    annotations: { title: 'Related saves', ...readOnly },
  },
  {
    name: 'library_stats',
    title: 'Count saves',
    description: 'Counts over the library, for insights: the top kinds, tags, colours, sites, places or reasons (why) overall or per year or month, with optional filters. Use it for questions like "how did my taste change", "what am I deep on", "what did I save most in 2025".',
    inputSchema: {
      type: 'object',
      properties: {
        field: { type: 'string', enum: FIELDS, default: 'tag', description: 'What to count' },
        category: { type: 'string', description: 'For field "tag": only this tag category (style, subject, mood, format, domain, tool)' },
        period: { type: 'string', enum: PERIODS, default: 'none', description: 'Split the counts by year or month saved' },
        query: { type: 'string', description: 'Only saves matching these words' },
        kind: { type: 'string' },
        tag: { type: 'string' },
        from: { type: 'string', description: 'YYYY-MM-DD' },
        to: { type: 'string', description: 'YYYY-MM-DD' },
        top: { type: 'integer', minimum: 1, maximum: 50, default: 15, description: 'How many values per period' },
      },
    },
    annotations: { title: 'Count saves', ...readOnly },
  },
  {
    name: 'list_canvases',
    title: 'List canvases and saved views',
    description: 'The library canvas and every saved view (projects/*.canvas in the library), with card, group, link and note counts.',
    inputSchema: { type: 'object', properties: {} },
    annotations: { title: 'List canvases and saved views', ...readOnly },
  },
  {
    name: 'get_canvas',
    title: 'Open a canvas or saved view',
    description: 'The cards (with titles and slugs), groups and their sum-ups, links and notes of one canvas or saved view, by id or name. id "library" is the library canvas.',
    inputSchema: {
      type: 'object',
      properties: { id: { type: 'string', description: 'Canvas id or name', default: LIBRARY_ID } },
    },
    annotations: { title: 'Open a canvas or saved view', ...readOnly },
  },
  {
    name: 'get_picture',
    title: 'Look at a save\'s picture',
    description: 'The cover picture of one save, so you can look at it. Use only when the picture matters to the question: it is larger than text.',
    inputSchema: { type: 'object', properties: { slug: { type: 'string' } }, required: ['slug'] },
    annotations: { title: 'Look at a save\'s picture', ...readOnly },
  },
];

const text = (obj) => ({ content: [{ type: 'text', text: typeof obj === 'string' ? obj : JSON.stringify(obj, null, 1) }] });
const toolError = (msg) => ({ content: [{ type: 'text', text: msg }], isError: true });

/** What one save looks like in a list: short, so long lists stay cheap. */
export function brief(it) {
  const out = {
    slug: it.slug, title: it.title, kind: it.kind, source: it.source_url || it.domain || null,
    saved: it.added_at ? String(it.added_at).slice(0, 10) : null,
    tags: it.tags.map((t) => t.tag).slice(0, 8), colours: it.colours.map((c) => c.name).slice(0, 4),
    why: it.why.length ? it.why : undefined,
    place: it.place || undefined, author: it.author || undefined,
    summary: it.summary || undefined,
    file: it.file,
  };
  for (const k of Object.keys(out)) if (out[k] === undefined || out[k] === null) delete out[k];
  return out;
}

const day = (it) => String(it.added_at || '').slice(0, 10);
function inRange(it, from, to) {
  const d = day(it);
  if (from && (!d || d < from)) return false;
  if (to && (!d || d > to)) return false;
  return true;
}

/** search() from library.js, with the note text counted as part of the summary. */
function find(items, args, limit) {
  const pool = items.filter((it) => inRange(it, args.from, args.to));
  const withBody = pool.map((it) => ({ ...it, summary: [it.summary, it.body_words].filter(Boolean).join(' '), _it: it }));
  const hits = search(withBody, { query: args.query || '', kind: args.kind || null, tag: args.tag || null, colour: args.colour || null, limit });
  return hits.map((h) => h._it);
}

function findItem(items, slug) {
  const s = String(slug || '').trim().toLowerCase();
  return items.find((i) => String(i.slug).toLowerCase() === s) || items.find((i) => i.id === s) || null;
}

function valuesOf(it, field, category) {
  switch (field) {
    case 'kind': return it.kind ? [it.kind] : [];
    case 'colour': return it.colours.map((c) => c.name);
    case 'site': return it.domain ? [it.domain] : [];
    case 'place': return it.place ? [it.place] : [];
    case 'why': return it.why;
    default:
      return it.all_tags
        .filter((t) => !['color', 'intent', 'location'].includes(t.category))
        .filter((t) => !category || t.category === category)
        .map((t) => t.tag);
  }
}

function stats(items, args) {
  const field = FIELDS.includes(args.field) ? args.field : 'tag';
  const period = PERIODS.includes(args.period) ? args.period : 'none';
  const top = Math.min(Math.max(+args.top || 15, 1), 50);
  const pool = (args.query || args.kind || args.tag || args.from || args.to)
    ? find(items, args, 100000)
    : items;
  const groups = new Map();
  for (const it of pool) {
    const d = day(it);
    const p = period === 'year' ? d.slice(0, 4) || 'undated' : period === 'month' ? d.slice(0, 7) || 'undated' : 'all';
    if (!groups.has(p)) groups.set(p, { saves: 0, counts: new Map() });
    const g = groups.get(p);
    g.saves++;
    for (const v of new Set(valuesOf(it, field, args.category))) g.counts.set(v, (g.counts.get(v) || 0) + 1);
  }
  const periods = [...groups.entries()]
    .sort((a, b) => b[0].localeCompare(a[0]))
    .map(([p, g]) => ({
      period: p,
      saves: g.saves,
      top: [...g.counts.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0])).slice(0, top).map(([value, count]) => ({ value, count })),
    }));
  return { field, category: args.category || undefined, period, matching_saves: pool.length, periods };
}

function findCanvas(canvases, id) {
  const want = String(id || LIBRARY_ID).trim().toLowerCase();
  return canvases.find((c) => c.id.toLowerCase() === want)
    || canvases.find((c) => c.name.toLowerCase() === want)
    || canvases.find((c) => c.name.toLowerCase().includes(want))
    || null;
}

/** Runs one tool. `lib` is openLibrary(root). Returns an MCP tool result, or null for an unknown tool. */
export async function callTool(lib, name, args = {}) {
  const tool = TOOLS.find((t) => t.name === name);
  if (!tool) return null;
  let data;
  try { data = await lib.load(); } catch (e) { return toolError(e.message); }
  const { items, canvases, entities } = data;
  const bySlug = new Map(items.map((i) => [i.slug, i]));
  const title = (s) => (bySlug.get(s) || {}).title || s;

  switch (name) {
    case 'search_library': {
      const limit = Math.min(Math.max(+args.limit || 25, 1), 100);
      const hits = find(items, args, limit);
      return text({ library_size: items.length, count: hits.length, items: hits.map(brief) });
    }
    case 'get_item': {
      const it = findItem(items, args.slug);
      if (!it) return toolError(`No save with slug "${args.slug}". Use search_library to find one.`);
      let header = {};
      let body = '';
      try {
        const copy = readCopy(await lib.itemText(it));
        if (copy) { header = copy.header; body = String(copy.body || '').trim(); }
      } catch { /* file moved since the last read */ }
      const max = Math.min(Math.max(args.max_chars ?? 8000, 0), 40000);
      const nameOf = (id) => (entities.find((e) => e.id === id) || {}).name || id;
      const people = (Array.isArray(header.people) ? header.people : []).map((p) => (p && p.id ? { name: nameOf(p.id), role: p.role || undefined } : null)).filter(Boolean);
      const places = (Array.isArray(header.places) ? header.places : []).map(nameOf);
      return text({
        ...brief(it),
        tags: it.all_tags,
        people: people.length ? people : undefined,
        places: places.length ? places : undefined,
        snippets: Array.isArray(header.snippets) && header.snippets.length ? header.snippets.slice(0, 10) : undefined,
        details: header.meta && typeof header.meta === 'object' ? header.meta : undefined,
        opened: it.open_count,
        last_opened: it.last_opened_at || undefined,
        has_picture: !!it.cover,
        text: body ? body.slice(0, max) : undefined,
        text_cut: body.length > max ? `${body.length - max} more characters` : undefined,
      });
    }
    case 'related_items': {
      const seed = findItem(items, args.slug);
      if (!seed) return toolError(`No save with slug "${args.slug}".`);
      const rel = related(items, seed, { limit: Math.min(+args.limit || 12, 50) });
      return text({ for: seed.title, related: rel.map((r) => ({ ...brief(r.item), linked_by: r.reasons })) });
    }
    case 'library_stats':
      return text(stats(items, args));
    case 'list_canvases':
      return text(canvases.map((c) => ({
        id: c.id, name: c.name, file: c.file,
        cards: c.doc.cards.length, groups: c.doc.groups.length, links: c.doc.links.length, notes: c.doc.notes.length,
        updated: c.updated_at || undefined,
      })));
    case 'get_canvas': {
      const c = findCanvas(canvases, args.id);
      if (!c) return toolError(`No canvas "${args.id}". Use list_canvases.`);
      const d = c.doc;
      return text({
        id: c.id, name: c.name, file: c.file, arrange: d.groupBy || undefined,
        groups: d.groups.map((g) => ({ name: g.name, sum_up: g.summary || undefined, items: g.slugs.map((s) => ({ slug: s, title: title(s) })) })),
        cards: d.cards.map((card) => ({ slug: card.slug, title: title(card.slug), note: card.note || undefined, state: card.state || undefined })),
        links: d.links.map((l) => ({ a: title(l.a), b: title(l.b), kind: l.kind, label: l.label || undefined, also_alike: (bySlug.get(l.a) && bySlug.get(l.b)) ? layer1(bySlug.get(l.a), bySlug.get(l.b)).slice(0, 2).map(({ type, value }) => ({ type, value })) : undefined })),
        notes: d.notes.map((n) => ({ kind: n.kind, text: n.text, near: n.near ? title(n.near) : undefined })),
      });
    }
    case 'get_picture': {
      const it = findItem(items, args.slug);
      if (!it) return toolError(`No save with slug "${args.slug}".`);
      if (!it.cover) return toolError(`"${it.title}" has no picture in the library.`);
      const type = PICTURE_TYPES[path.extname(it.cover).toLowerCase()];
      if (!type) return toolError(`The picture of "${it.title}" is a ${path.extname(it.cover)} file, which Claude can't look at.`);
      let buf;
      try { buf = await fs.readFile(it.cover); } catch { return toolError(`The picture of "${it.title}" isn't on this computer yet (iCloud may still be downloading it).`); }
      if (buf.length > MAX_PICTURE) return toolError(`The picture of "${it.title}" is too large to send (${Math.round(buf.length / 1048576)} MB).`);
      return { content: [{ type: 'image', data: buf.toString('base64'), mimeType: type }, { type: 'text', text: it.title }] };
    }
    default:
      return null;
  }
}
