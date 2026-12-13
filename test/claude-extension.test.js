// Senapso for Claude (claude-extension/): the read-only tools against a small library folder
// written with the same code the apps write with (folder-write.js, folder-canvas.js).
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const ITEMS = [
  {
    id: '11111111-1111-4111-8111-111111111111', slug: 'kyoto-station-signs', title: 'Kyoto station signs',
    source_url: 'https://example.com/kyoto-signs', domain: 'example.com', kind: 'article',
    summary: 'Wayfinding in Kyoto station, bilingual signs.', status: 'active', added_at: '2024-04-02T10:00:00Z',
    author: 'Ken Ito',
    tags: [
      { tag: 'wayfinding', category: 'subject', weight: 0.9 }, { tag: 'swiss', category: 'style', weight: 0.7 },
      { tag: 'teal', category: 'color', weight: 0.6 }, { tag: 'reference', category: 'intent', weight: 1 },
      { tag: 'kyoto', category: 'location', weight: 1 },
    ],
    body_markdown: 'Notes on the pictograms and the yellow floor lines.',
    images: [{ path: 'https://example.com/a.webp' }],
  },
  {
    id: '22222222-2222-4222-8222-222222222222', slug: 'airport-wayfinding', title: 'Airport wayfinding system',
    source_url: 'https://studio.example/airport', domain: 'studio.example', kind: 'website',
    summary: 'A signage system for a regional airport.', status: 'active', added_at: '2025-06-10T10:00:00Z',
    tags: [{ tag: 'wayfinding', category: 'subject', weight: 0.8 }, { tag: 'swiss', category: 'style', weight: 0.5 }, { tag: 'teal', category: 'color', weight: 0.4 }],
  },
  {
    id: '33333333-3333-4333-8333-333333333333', slug: 'pastel-packaging', title: 'Pastel packaging',
    source_url: 'https://shop.example/pack', domain: 'shop.example', kind: 'product',
    summary: 'Soft colour boxes.', status: 'active', added_at: '2025-07-01T10:00:00Z',
    tags: [{ tag: 'packaging', category: 'subject', weight: 0.9 }, { tag: 'pastel', category: 'style', weight: 0.6 }, { tag: 'to-buy', category: 'intent', weight: 1 }],
  },
];

async function makeLibrary() {
  const W = await import('../src/lib/folder-write.js');
  const C = await import('../src/lib/folder-canvas.js');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'senapso-lib-'));
  const write = (rel, text) => {
    fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
    fs.writeFileSync(path.join(dir, rel), text);
  };
  let entities = [];
  const paths = new Set();
  const pathOf = {};
  for (const item of ITEMS) {
    const out = W.itemFile(item, { entities, paths });
    write(out.path, out.text);
    pathOf[item.slug] = out.path;
    for (const e of out.entities) { write(e.path, e.text); }
    entities = entities.concat(out.entities.map((e) => ({ id: e.id, name: e.header.name, kind: e.header.kind, path: e.path })));
    for (const m of out.media) write(m.file, 'RIFFxxxxWEBP');
  }
  write('projects/Signs.canvas', C.toFileText({
    id: 'signs1', name: 'Signs', rev: 1,
    doc: {
      cards: [{ slug: 'kyoto-station-signs', x: 0, y: 0 }, { slug: 'airport-wayfinding', x: 300, y: 0 }],
      groups: [{ id: 'g1', name: 'Transit', slugs: ['kyoto-station-signs', 'airport-wayfinding'], summary: 'Two transit sign systems.' }],
      links: [{ id: 'l1', a: 'kyoto-station-signs', b: 'airport-wayfinding', kind: 'influence', label: 'same grid' }],
      notes: [{ id: 'n1', kind: 'question', text: 'Which reads faster?' }],
    },
  }, (s) => pathOf[s] || null));
  write('notes/plain.md', 'Just my own note, not a Senapso file.');
  write('media/ignored/x.md', '---\nid: "44444444-4444-4444-8444-444444444444"\n---\n');
  return dir;
}

const made = [];
test.after(() => { for (const d of made) fs.rmSync(d, { recursive: true, force: true }); });

const setup = async () => {
  const dir = await makeLibrary();
  made.push(dir);
  const { openLibrary } = await import('../claude-extension/server/library.js');
  const T = await import('../claude-extension/server/tools.js');
  const lib = openLibrary(dir);
  const call = async (name, args) => {
    const out = await T.callTool(lib, name, args);
    return out.isError ? { error: out.content[0].text } : (out.content[0].type === 'text' ? JSON.parse(out.content[0].text) : out);
  };
  return { dir, lib, call, T };
};

test('reads every save and canvas, and skips media/ and plain notes', async () => {
  const { lib } = await setup();
  const { items, canvases } = await lib.load();
  assert.deepStrictEqual(items.map((i) => i.slug).sort(), ['airport-wayfinding', 'kyoto-station-signs', 'pastel-packaging']);
  assert.strictEqual(canvases.length, 1);
  assert.strictEqual(canvases[0].doc.cards.length, 2);
});

test('search finds by words, note text, tag, kind and date', async () => {
  const { call } = await setup();
  assert.deepStrictEqual((await call('search_library', { query: 'wayfinding' })).items.map((i) => i.slug).sort(), ['airport-wayfinding', 'kyoto-station-signs']);
  assert.deepStrictEqual((await call('search_library', { query: 'pictograms' })).items.map((i) => i.slug), ['kyoto-station-signs']);
  assert.deepStrictEqual((await call('search_library', { tag: 'pastel' })).items.map((i) => i.slug), ['pastel-packaging']);
  assert.deepStrictEqual((await call('search_library', { kind: 'website' })).items.map((i) => i.slug), ['airport-wayfinding']);
  assert.deepStrictEqual((await call('search_library', { from: '2025-01-01' })).items.map((i) => i.slug).sort(), ['airport-wayfinding', 'pastel-packaging']);
});

test('get_item returns tags, why, places and the note text', async () => {
  const { call } = await setup();
  const it = await call('get_item', { slug: 'kyoto-station-signs' });
  assert.strictEqual(it.title, 'Kyoto station signs');
  assert.deepStrictEqual(it.why, ['reference']);
  assert.match(it.text, /pictograms/);
  assert.ok(it.places && it.places.length === 1, 'kyoto as a place');
  assert.ok(it.people && it.people.some((p) => p.name === 'Ken Ito'), 'author from people/');
  assert.strictEqual(it.has_picture, true);
  assert.match((await call('get_item', { slug: 'nope' })).error, /No save/);
});

test('related_items uses the canvas rules', async () => {
  const { call } = await setup();
  const r = await call('related_items', { slug: 'kyoto-station-signs' });
  assert.strictEqual(r.related[0].slug, 'airport-wayfinding');
  assert.ok(r.related[0].linked_by.length > 0);
});

test('library_stats counts per year', async () => {
  const { call } = await setup();
  const s = await call('library_stats', { field: 'tag', category: 'subject', period: 'year' });
  assert.deepStrictEqual(s.periods.map((p) => p.period), ['2025', '2024']);
  const y25 = s.periods[0];
  assert.strictEqual(y25.saves, 2);
  assert.deepStrictEqual(y25.top.map((t) => t.value).sort(), ['packaging', 'wayfinding']);
  const why = await call('library_stats', { field: 'why' });
  assert.deepStrictEqual(why.periods[0].top.map((t) => t.value).sort(), ['reference', 'to-buy']);
});

test('canvases list and open by id or name', async () => {
  const { call } = await setup();
  const list = await call('list_canvases', {});
  assert.deepStrictEqual(list.map((c) => [c.name, c.cards, c.groups, c.links, c.notes]), [['Signs', 2, 1, 1, 1]]);
  const c = await call('get_canvas', { id: 'signs' });
  assert.strictEqual(c.groups[0].sum_up, 'Two transit sign systems.');
  assert.strictEqual(c.links[0].a, 'Kyoto station signs');
  assert.strictEqual(c.notes[0].kind, 'question');
});

test('a file changed on disk is read again', async () => {
  const { dir, lib, call } = await setup();
  const { items } = await lib.load();
  const file = path.join(dir, items.find((i) => i.slug === 'pastel-packaging').file);
  const text = fs.readFileSync(file, 'utf8').replace('Pastel packaging', 'Pastel boxes');
  fs.writeFileSync(file, text);
  const t = new Date(Date.now() + 5000);
  fs.utimesSync(file, t, t);
  assert.strictEqual((await call('get_item', { slug: 'pastel-packaging' })).title, 'Pastel packaging', 'a read under 15 s old is reused');
  await lib.load({ force: true });
  assert.strictEqual((await call('get_item', { slug: 'pastel-packaging' })).title, 'Pastel boxes');
});

test('get_picture sends the cover as an image', async () => {
  const { call } = await setup();
  const out = await call('get_picture', { slug: 'kyoto-station-signs' });
  assert.strictEqual(out.content[0].type, 'image');
  assert.strictEqual(out.content[0].mimeType, 'image/webp');
  assert.match((await call('get_picture', { slug: 'airport-wayfinding' })).error, /no picture/);
});

test('a missing folder gives a plain message', async () => {
  const { openLibrary } = await import('../claude-extension/server/library.js');
  const T = await import('../claude-extension/server/tools.js');
  const out = await T.callTool(openLibrary('/nowhere/Senapso Library'), 'search_library', {});
  assert.ok(out.isError);
  assert.match(out.content[0].text, /Can't open the Senapso Library folder/);
});
