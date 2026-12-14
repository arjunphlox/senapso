// Builds the shared cases for the one rule for what Senapso shows (src/lib/folder-show.js):
// test/fixtures/folder-show.json for the web tests, and the same JSON as a Swift string for
// FolderShowTests (apple/Senapso/SenapsoTests/FolderShowFixtures.swift). Run after changing
// the rule: `node scripts/make-folder-show-fixtures.mjs`.
import { writeFileSync } from 'node:fs';
import { fileKind, shown } from '../src/lib/folder-show.js';

const A = '4c9f1824-45ad-4265-98a6-95b71f16338b';
const B = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
const C = '11111111-2222-4333-8444-555555555555';
const D = '99999999-8888-4777-8666-555555555555';
const head = (lines, body = 'Notes.\n') => `---\n${lines.join('\n')}\n---\n${body}`;

const kinds = [];
const addKind = (name, path, text, state) => kinds.push({ name, path, head: text, state: state || null, expect: fileKind(path, text, state) });
addKind('a Senapso item file', 'items/2026/11/kometa.md', head([`id: "${A}"`, 'title: "Kometa"', 'kind: "typeface"']));
addKind('an id without quotes, in capitals', 'items/2026/11/b.md', head([`id: ${B.toUpperCase()}`, 'title: "B"']));
addKind('Windows line ends', 'items/2026/11/c.md', `---\r\nid: "${C}"\r\ntitle: "C"\r\n---\r\nbody\r\n`);
addKind('a byte-order mark before the header', 'items/2026/11/d.md', `﻿${head([`id: "${D}"`])}`);
addKind('the id further down the header', 'items/2026/11/e.md', head(['title: "E"', 'kind: "article"', `id: "${A}"`]));
addKind('a written note outside items/ with a Senapso header', 'Notes/My essay.md', head([`id: "${B}"`, 'title: "My essay"']));
addKind('a people file', 'people/kometa.md', head(['id: "person-kometa"', 'name: "Kometa"']));
addKind('a saved studio in people/ keeps its item id', 'people/reboot.md', head([`id: "${C}"`, 'name: "reboot"', 'kind: "studio"']));
addKind('a places file with no id', 'places/berlin.md', head(['name: "Berlin"']));
addKind('a person id outside people/', 'items/2026/11/p.md', head(['id: "person-jane"', 'name: "Jane"']));
addKind('items/: no header at all', 'items/2026/11/plain.md', '# Just text\nNo header here.\n');
addKind('a note of the person\'s own, no header', 'Notes/Shopping.md', '# Shopping\n- milk\n');
addKind('items/: header without an id', 'items/2026/11/noid.md', head(['title: "No id"', 'url: "https://example.com"']));
addKind('a note of the person\'s own with its own header, no id', 'Notes/Obsidian.md', head(['tags: [reading]', 'url: "https://example.com"']));
addKind('items/: an id that is broken JSON', 'items/2026/11/badjson.md', head(['id: "4c9f1824-45ad', 'title: "Broken"']));
addKind('items/: an id that is not a Senapso id', 'items/2026/11/hello.md', head(['id: "hello"']));
addKind('a note of the person\'s own with some other id', 'Notes/Other.md', head(['id: "hello"']));
addKind('items/: an id only in the body, not the header', 'items/2026/11/body.md', `${head(['title: "Body id"'])}id: "${A}"\n`);
addKind('items/: empty file', 'items/2026/11/empty.md', '');
addKind('items/: not downloaded yet', 'items/2026/11/cloud.md', null, 'not-downloaded');
addKind('a note of the person\'s own, not downloaded yet', 'Notes/Cloud.md', null, 'not-downloaded');
addKind('items/: could not be opened', 'items/2026/11/locked.md', null);
addKind('a note of the person\'s own, could not be opened', 'Notes/Locked.md', null);
addKind('items/ deeper inside the added folder', 'Senapso/items/2026/11/deep.md', '# no header\n');
addKind('a hidden file', 'items/2026/11/.draft.md', head([`id: "${A}"`]));
addKind('not a Markdown file', 'items/2026/11/notes.txt', head([`id: "${A}"`]));
addKind('upper-case .MD ending', 'items/2026/11/UPPER.MD', head([`id: "${C}"`]));

const sets = [];
const addSet = (name, folders, indexes, have) => sets.push({ name, folders, indexes, have, expect: shown(folders, indexes, have) });
addSet('one folder, library and files agree',
  [{ id: 'f1', addedAt: 10 }],
  { f1: { files: { 'items/2026/11/a.md': { id: A }, 'items/2026/11/b.md': { id: B } } } },
  [A, B]);
addSet('the same item in two folders shows once, from the oldest-added folder',
  [{ id: 'f2', addedAt: 20 }, { id: 'f1', addedAt: 10 }],
  { f1: { files: { 'items/a.md': { id: A } } }, f2: { files: { 'items/2026/a.md': { id: A }, 'items/b.md': { id: B } } } },
  [A, B]);
addSet('the same item twice in one folder shows once',
  [{ id: 'f1', addedAt: 10 }],
  { f1: { files: { 'items/2026/12/a copy.md': { id: A }, 'items/2026/11/a.md': { id: A.toUpperCase() } } } },
  [A]);
addSet('library items with no file don\'t show; files not in the library do',
  [{ id: 'f1', addedAt: 10 }],
  { f1: { files: { 'items/a.md': { id: A }, 'items/c.md': { id: C } } } },
  [A, B, D]);
addSet('files Senapso can\'t read are counted as plain cards',
  [{ id: 'f1', addedAt: 10 }],
  { f1: { files: { 'items/a.md': { id: A } }, broken: { 'items/x.md': { reason: 'no-id', modified: 1795867200 }, 'items/y.md': { reason: 'not-downloaded', modified: 0 }, 'items/z.md': { reason: 'something-new' } } } },
  [A]);
addSet('a known file iCloud is downloading again is its item\'s card, not a plain one too',
  [{ id: 'f1', addedAt: 10 }],
  { f1: { files: { 'items/a.md': { id: A }, 'items/b.md': { id: B } }, broken: { 'items/b.md': { reason: 'not-downloaded', modified: 1797097805 }, 'items/y.md': { reason: 'not-downloaded', modified: 0 } } } },
  [A, B]);
addSet('people and places files are not cards',
  [{ id: 'f1', addedAt: 10 }],
  { f1: { files: { 'people/kometa.md': { id: 'person-kometa' }, 'places/berlin.md': { id: 'place-berlin' }, 'items/a.md': { id: A } } } },
  [A]);
addSet('a saved studio in people/ is a card',
  [{ id: 'f1', addedAt: 10 }],
  { f1: { files: { 'people/reboot.md': { id: C }, 'people/kometa.md': { id: 'person-kometa' }, 'items/a.md': { id: A } } } },
  [A, C]);
addSet('no folders: nothing shows, everything is missing',
  [], {}, [B, A]);
addSet('a folder added but not read yet holds nothing',
  [{ id: 'f1', addedAt: 10 }, { id: 'f2', addedAt: 20 }],
  { f1: { files: { 'items/a.md': { id: A } } } },
  [A, B]);

writeFileSync(new URL('../test/fixtures/folder-show.json', import.meta.url), JSON.stringify({ kinds, sets }, null, 2) + '\n');
const json = JSON.stringify({ kinds, sets });
const swift = `// Generated by scripts/make-folder-show-fixtures.mjs from test/fixtures/folder-show.json. Don't edit.
// The web rule's expected output; FolderShowTests checks FolderShow.swift gives the same.
enum FolderShowFixtures {
    static let json = #"""
${json}
"""#
}
`;
writeFileSync(new URL('../apple/Senapso/SenapsoTests/FolderShowFixtures.swift', import.meta.url), swift);
console.log(`${kinds.length} file cases, ${sets.length} folder cases`);
