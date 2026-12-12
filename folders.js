/**
 * Senapso — folder sources on the web (folder engine plan, section 4b).
 *
 * The person adds one or more Senapso folders; each is indexed (item id → file
 * path) so the Settings panel can list the folders and every item's panel can
 * show which folder holds it. The web shows nothing from Cloudflare (Dec 3 2026):
 * every item is read from its file (`parsed`, kept on this browser so a launch reads
 * only changed files) and every picture from the folder's media files (`pic`).
 * Saves and edits are written only to the folders (Dec 3 2026, folder web app step 1):
 *   - One folder takes new saves ("New saves go here"; the first added by default).
 *   - A new save or an edit writes the item's v2 file (src/lib/folder-write.js,
 *     served as /lib/folder-write.js). An item already in a folder is written to
 *     its main copy (the oldest-added folder holding it). Opening an item never writes.
 *   - A file changed outside Senapso since Senapso last wrote it is merged, never
 *     overwritten: tags and links combine, the newer value wins, both notes kept.
 *     Copies of one item in two folders merge the same way into the main copy.
 *   - Delete moves every copy to its own folder's .trash/<day>/; day folders older
 *     than 30 days are cleared on the next read.
 *   - The first time writes are possible on this browser, Senapso only records what
 *     each item looks like (a baseline), so turning writes on never rewrites the folder.
 *   - Part 3: per folder, asked on Add, Senapso also reads the person's own Markdown, text,
 *     CSV, bookmark and link files (src/lib/folder-ingest.js). Each new link becomes a plain
 *     link item, the same id on every device, saved as a Markdown file in that folder. A
 *     link already saved isn't added twice. The source files stay in the folder but don't
 *     show in Senapso, and are never written, moved or trashed (`copiesOf` leaves them out).
 *
 * Folders open through File System Access, so this works in Chrome, Edge and
 * Arc on a computer. Google Drive and Dropbox come in phase 3. Folder handles
 * and the index live in IndexedDB on this browser only; the index survives a
 * reload, so panels show folders before the folder is reconnected.
 *
 * An item's folder comes from where its file sits; it is never written into
 * the file. The same item in two folders shows once and lists both (Arjun's
 * pick, Nov 28 2026). Removing a folder only forgets it here: the folder and
 * its files are never touched.
 *
 * Browser: `window.SenapsoFolders`. Node (tests): `require('./folders')` for
 * the pure helpers.
 */
(function (root) {
  'use strict';

  // ---------------------------------------------------------- pure helpers

  /** Item id from the start of a Senapso .md file, or null. Header lines are `key: <json>`. */
  function headerId(text) {
    const src = String(text || '');
    if (!/^---\r?\n/.test(src)) return null;
    const end = src.search(/\r?\n---\r?\n/);
    const head = end < 0 ? src : src.slice(0, end);
    const m = /^id:[ \t]*("(?:[^"\\]|\\.)*"|[^\s#]+)[ \t]*\r?$/m.exec(head);
    if (!m) return null;
    let v = m[1];
    if (v.startsWith('"')) { try { v = JSON.parse(v); } catch { return null; } }
    v = String(v).trim();
    return v || null;
  }

  /** id/name/kind/aliases from a people/ or places/ file's header (one JSON value per line). */
  function headerEntity(text) {
    const id = headerId(text);
    if (!id) return null;
    const src = String(text);
    const end = src.search(/\r?\n---\r?\n/);
    const head = end < 0 ? src : src.slice(0, end);
    const val = (key) => {
      const m = new RegExp(`^${key}:[ \\t]*(.+?)[ \\t]*\\r?$`, 'm').exec(head);
      if (!m) return null;
      try { return JSON.parse(m[1]); } catch { return null; }
    };
    const aliases = val('aliases');
    return { id, name: val('name') || id, kind: val('kind') || null, aliases: Array.isArray(aliases) ? aliases : [] };
  }

  /** Item ids are UUIDs; people and places that exist only as files have person-/place- ids. */
  function isLibraryId(id) {
    return /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(id || ''));
  }

  /**
   * Library items a folder holds: people and places files that aren't saves don't count.
   * Spreadsheets and exports don't show, so an item made from one counts once its own
   * Markdown file is written.
   */
  function countItems(files) {
    const ids = new Set();
    for (const e of Object.values(files || {})) if (e && isLibraryId(e.id)) ids.add(e.id.toLowerCase());
    return ids.size;
  }

  /** The person's own files a folder reads links from (part 3), when it reads them. */
  function ingestFile(name) {
    return !!name && !name.startsWith('.') && /\.(md|markdown|txt|webloc|url|csv|html?)$/i.test(name);
  }

  /** PDFs and videos: each one is an item itself (folder-ingest.js `fileType`), never read as text. */
  const MEDIA_FILE = /\.(pdf|mp4|mov|m4v)$/i;
  function mediaFile(name) {
    return !!name && !String(name).split('/').pop().startsWith('.') && MEDIA_FILE.test(name);
  }
  /** A `meta.file` path inside the folder that names a PDF or video. */
  function ownFile(path) {
    const p = String(path || '');
    return !!p && !p.startsWith('/') && !p.split('/').includes('..') && mediaFile(p);
  }

  /** A PDF or video item's place in its folder (`meta.file`), or null. */
  function fileOf(item) {
    let m = item && item.metadata;
    if (typeof m === 'string') { try { m = JSON.parse(m); } catch { m = null; } }
    const f = m && typeof m === 'object' ? m.file : null;
    return typeof f === 'string' && ownFile(f) ? f : null;
  }

  /** The folder that takes new saves: the one marked, else the oldest-added. */
  function savesFolder(folders) {
    const ordered = folders.slice().sort((a, b) => (a.addedAt || 0) - (b.addedAt || 0));
    return ordered.find((f) => f.takesSaves) || ordered[0] || null;
  }

  /** Folders Senapso walks for items; media/ and projects/ hold no items, dot-folders are private. */
  function skipDir(name) {
    return !name || name.startsWith('.') || name === 'media' || name === 'projects' || name === 'node_modules';
  }

  /**
   * Item id → folders that hold it, in the order the folders were added.
   * `folders` = [{ id, name, addedAt }], `indexes` = { folderId: { files: { path: { id } }, found? } }.
   * A Senapso file is a copy ({ folderId, name, path }); a file of the person's own that
   * lists the item's link is marked `found: true` (Senapso never writes or moves those).
   */
  /**
   * iCloud Drive names a clash copy "name 2.md" / "1 2.jpg" (a space and a number before the
   * extension). Returns the plain name ("name.md") for such a path, else null. Apple twin:
   * `FolderShow.plainName`. A copy is only treated as one when its plain file holds the same id.
   */
  function plainName(path) {
    const m = /^(.*[^\s/]) \d+(\.[A-Za-z0-9]+)?$/.exec(String(path || ''));
    return m ? m[1] + (m[2] || '') : null;
  }
  /** Plain names before iCloud copies, so "name.md" is always an item's main file, never "name 2.md". */
  function plainFirst(entries) {
    const plain = [], copies = [];
    for (const e of entries) (plainName(e[0]) ? copies : plain).push(e);
    return plain.concat(copies);
  }

  function buildLookup(folders, indexes) {
    const byItem = new Map();
    const ordered = folders.slice().sort((a, b) => (a.addedAt || 0) - (b.addedAt || 0));
    const note = (id, loc) => {
      let list = byItem.get(id);
      if (!list) byItem.set(id, (list = []));
      if (!list.some((x) => x.folderId === loc.folderId && !!x.found === !!loc.found)) list.push(loc);
    };
    for (const f of ordered) {
      const files = (indexes[f.id] && indexes[f.id].files) || {};
      for (const [path, entry] of plainFirst(Object.entries(files))) {
        if (entry && entry.id) note(entry.id, { folderId: f.id, name: f.name, path });
      }
    }
    for (const f of ordered) {
      const found = (indexes[f.id] && indexes[f.id].found) || {};
      for (const [path, rec] of Object.entries(found)) {
        for (const l of (rec && rec.links) || []) if (l && l.id) note(l.id, { folderId: f.id, name: f.name, path, found: true });
      }
    }
    return byItem;
  }

  /** "12 min ago" style label for a scan time. */
  function agoLabel(ms, now = Date.now()) {
    if (!ms) return 'not read yet';
    const s = Math.max(0, Math.round((now - ms) / 1000));
    if (s < 60) return 'just now';
    const m = Math.round(s / 60);
    if (m < 60) return `${m} min ago`;
    const h = Math.round(m / 60);
    if (h < 24) return `${h} h ago`;
    const d = Math.round(h / 24);
    return `${d} day${d === 1 ? '' : 's'} ago`;
  }

  const pure = { plainName, headerId, headerEntity, isLibraryId, countItems, ingestFile, mediaFile, ownFile, fileOf, savesFolder, skipDir, buildLookup, agoLabel };
  if (typeof window === 'undefined') {
    if (typeof module !== 'undefined') module.exports = pure;
    return;
  }

  // ---------------------------------------------------------- IndexedDB

  const DB_NAME = 'senapso-folders';
  // v2 (part 2): `written` = per item what Senapso last wrote ({ id, fp, folderId, path, mtime, size }),
  // `meta` = small flags ({ id: 'baseline', at }).
  // v3 (Dec 3 2026, nothing from Cloudflare): `parsed` = each item file read into an item
  // ({ id: 'folderId|path', folderId, path, mtime, size, row }), so a reload reads only changed files.
  const STORES = ['folders', 'indexes', 'written', 'meta', 'parsed'];
  let dbPromise = null;
  function db() {
    if (!dbPromise) {
      dbPromise = new Promise((resolve, reject) => {
        const req = indexedDB.open(DB_NAME, 3);
        req.onupgradeneeded = () => {
          for (const s of STORES) if (!req.result.objectStoreNames.contains(s)) req.result.createObjectStore(s, { keyPath: 'id' });
        };
        req.onsuccess = () => resolve(req.result);
        req.onerror = () => reject(req.error);
      });
    }
    return dbPromise;
  }
  async function tx(store, mode, fn) {
    const d = await db();
    return new Promise((resolve, reject) => {
      const t = d.transaction(store, mode);
      const s = t.objectStore(store);
      const out = fn(s);
      t.oncomplete = () => resolve(out && 'result' in out ? out.result : undefined);
      t.onerror = () => reject(t.error);
      t.onabort = () => reject(t.error);
    });
  }
  const getAll = (store) => tx(store, 'readonly', (s) => s.getAll());
  const get = (store, key) => tx(store, 'readonly', (s) => s.get(key));
  const put = (store, value) => tx(store, 'readwrite', (s) => s.put(value));
  const putMany = (store, values) => tx(store, 'readwrite', (s) => { for (const v of values) s.put(v); });
  const del = (store, key) => tx(store, 'readwrite', (s) => s.delete(key));

  // ---------------------------------------------------------- state

  // Safari has no folder picker: the Senapso Safari extension opens the folders added in the
  // Senapso app instead (folder-bridge.js), and they read and write the same way.
  const picker = typeof window.showDirectoryPicker === 'function';
  const findBridge = () => (window.SenapsoFolderBridge && window.SenapsoFolderBridge.present ? window.SenapsoFolderBridge : null);
  let bridge = picker ? null : findBridge();
  let fromApp = !!bridge;
  let supported = picker || fromApp;
  /** Safari: waits up to `ms` for the extension to mark the page (it can come late on iPhone/iPad). */
  async function detect(ms) {
    if (supported || !window.SenapsoFolderBridge) return supported;
    if (await window.SenapsoFolderBridge.wait(ms)) { bridge = findBridge(); fromApp = !!bridge; supported = fromApp; }
    return supported;
  }
  let appProblem = null;
  let folders = [];          // [{ id, name, handle, addedAt, takesSaves, count, scannedAt, status, error }]
  let indexes = {};          // folderId → { id, files: { path: { id, mtime, size, ent? } } }
  let lookup = new Map();
  let ready = null;
  const scanning = new Set();
  // While a folder is being read: paths Senapso wrote (entry) or moved away (null) meanwhile.
  const duringScan = new Map();

  // Items read from their files (the web shows nothing from Cloudflare, Arjun Dec 3 2026).
  let parsed = new Map();   // 'folderId|path' → { id, folderId, path, mtime, size, row }
  let itemsVersion = 0;     // goes up whenever an item read from a file changes

  let held = new Set();
  let heldVersion = 0;   // goes up whenever the set of items the folders hold or can't read changes
  let brokenSig = '';
  function emit() {
    lookup = buildLookup(folders, indexes);
    // The one rule (folder-show.js): an item shows when a readable Senapso file for it is in
    // an added folder; a Senapso file that can't be read shows as a plain card.
    const next = new Set();
    if (S) for (const it of S.shown(folders, indexes).items) next.add(it.id);
    else for (const [id, locs] of lookup) if (isLibraryId(id) && locs.some((l) => !l.found)) next.add(String(id).toLowerCase());
    const bsig = Object.values(indexes).map((ix) => Object.keys((ix && ix.broken) || {}).sort().join('|')).join('/');
    if (next.size !== held.size || [...next].some((id) => !held.has(id)) || bsig !== brokenSig) heldVersion++;
    held = next;
    brokenSig = bsig;
    document.dispatchEvent(new CustomEvent('senapso:folderschange'));
  }

  function load() {
    if (!ready) {
      ready = (async () => {
        try { await showLib(); } catch (e) { console.warn('[folders] could not load the show rule', e); }
        try {
          // The newest items first (keys run by folder, then items/<year>/<month>/), so the
          // first screen shows quickly; the rest follow a moment later (allParsed).
          const [f, ix, pr] = await Promise.all([getAll('folders'), getAll('indexes'), newestParsed(FIRST_ITEMS)]);
          parsed = new Map((pr || []).map((r) => [r.id, r]));
          buildMedia();
          folders = f || [];
          if (fromApp) folders = await appFolders(folders);
          indexes = Object.fromEntries((ix || []).map((x) => [x.id, x]));
          for (const folder of folders) {
            folder.status = await permission(folder, false);
            if (indexes[folder.id]) folder.count = countItems(indexes[folder.id].files);
          }
        } catch (e) {
          console.warn('[folders] could not open the folder list', e);
          folders = []; indexes = {};
        }
        emit();
        allParsed = (parsed.size < FIRST_ITEMS ? Promise.resolve() : getAll('parsed').then((all) => {
          for (const r of all || []) if (!parsed.has(r.id)) parsed.set(r.id, r);
          buildMedia();
          itemsVersion++;
          document.dispatchEvent(new CustomEvent('senapso:folderschange'));
        })).catch((e) => console.warn('[folders] could not read the saved items', e));
        // Re-read folders already allowed (Chrome keeps the grant for installed apps and "Allow on every visit").
        for (const folder of folders) if (folder.status === 'granted') scan(folder.id);
      })();
    }
    return ready;
  }

  const FIRST_ITEMS = 400;
  let allParsed = Promise.resolve();
  /** The last `n` items read, by key (newest month last in each folder). */
  async function newestParsed(n) {
    const d = await db();
    return new Promise((resolve, reject) => {
      const out = [];
      const req = d.transaction('parsed', 'readonly').objectStore('parsed').openCursor(null, 'prev');
      req.onsuccess = () => {
        const c = req.result;
        if (!c || out.length >= n) return resolve(out);
        out.push(c.value);
        c.continue();
      };
      req.onerror = () => reject(req.error);
    });
  }

  /**
   * Safari: the folders are the ones added in the Senapso app on this device, in the app's
   * order (the first takes new saves). One the app no longer has is forgotten here.
   */
  async function appFolders(stored) {
    const list = await bridge.folders();
    if (list.error) { appProblem = list.error; return []; }
    appProblem = null;
    const out = list.map((a, i) => {
      const old = stored.find((f) => f.id === a.id) || {};
      return {
        count: 0, scannedAt: 0, ingest: false, ...old,
        id: a.id, name: a.name, addedAt: i + 1, takesSaves: i === 0,
        handle: bridge.handle(a.id, a.name, a.appId),
      };
    });
    for (const f of stored) {
      if (out.some((o) => o.id === f.id)) continue;
      delete indexes[f.id];
      try { await Promise.all([del('folders', f.id), del('indexes', f.id)]); } catch { /* ignore */ }
    }
    for (const f of out) saveFolder(f).catch(() => {});
    return out;
  }

  // Read and write: Senapso writes saves, edits and .trash moves (part 2). A folder
  // allowed read-only in part 1 asks once more.
  async function permission(folder, ask) {
    if (!folder.handle || !folder.handle.queryPermission) return 'missing';
    const opts = { mode: 'readwrite' };
    let state = await folder.handle.queryPermission(opts);
    if (state !== 'granted' && ask) state = await folder.handle.requestPermission(opts);
    return state === 'granted' ? 'granted' : 'needs-access';
  }

  function saveFolder(folder) {
    const { status, error, ...rest } = folder;
    // An extension folder's handle is made fresh on each load (it can't be stored).
    if (rest.handle && rest.handle.senapsoExtension) delete rest.handle;
    return put('folders', rest);
  }

  // ---------------------------------------------------------- file helpers

  /** Directory handle for a folder-relative dir path, created when `create`. */
  async function dirAt(root, dirPath, create) {
    let dir = root;
    for (const seg of String(dirPath || '').split('/').filter(Boolean)) dir = await dir.getDirectoryHandle(seg, { create });
    return dir;
  }
  const split = (path) => { const i = path.lastIndexOf('/'); return [i < 0 ? '' : path.slice(0, i), path.slice(i + 1)]; };
  async function fileAt(root, path, create = false) {
    const [d, n] = split(path);
    return (await dirAt(root, d, create)).getFileHandle(n, { create });
  }
  async function readText(root, path) {
    try { const f = await (await fileAt(root, path)).getFile(); return { text: await f.text(), mtime: f.lastModified, size: f.size }; }
    catch { return null; }
  }
  /** Writes through the browser's swap file, so a cut-off write never leaves half a file. */
  async function writeFile(root, path, data) {
    const h = await fileAt(root, path, true);
    const w = await h.createWritable();
    await w.write(data);
    await w.close();
    const f = await h.getFile();
    return { mtime: f.lastModified, size: f.size };
  }
  async function exists(root, path) {
    try { await fileAt(root, path); return true; } catch { return false; }
  }
  /** Moves a file inside one folder (copy then remove where the browser has no move()). */
  async function moveFile(root, from, to) {
    const src = await fileAt(root, from);
    const [d, n] = split(to);
    const dest = await dirAt(root, d, true);
    if (typeof src.move === 'function') {
      try { await src.move(dest, n); return; } catch { /* fall back to copy */ }
    }
    const file = await src.getFile();
    const w = await (await dest.getFileHandle(n, { create: true })).createWritable();
    await w.write(file);
    await w.close();
    const [fd, fn] = split(from);
    await (await dirAt(root, fd, false)).removeEntry(fn);
  }

  let writer = null;
  /** The shared writer (src/lib/folder-write.js), loaded the first time Senapso writes. */
  function lib() {
    if (!writer) writer = import(new URL('lib/folder-write.js', document.baseURI).href);
    return writer;
  }
  let reader = null;
  /** The shared reader of Senapso files changed outside Senapso (src/lib/folder-read.js). */
  function readLib() {
    if (!reader) reader = import(new URL('lib/folder-read.js', document.baseURI).href);
    return reader;
  }
  let shower = null;
  let S = null;   // the loaded rule, once ready
  /** The one rule for what shows (src/lib/folder-show.js), shared with the Apple apps. */
  function showLib() {
    if (!shower) shower = import(new URL('lib/folder-show.js', document.baseURI).href).then((m) => (S = m));
    return shower;
  }
  let ingester = null;
  /** The shared reader of the person's own files (src/lib/folder-ingest.js). */
  function ingestLib() {
    if (!ingester) ingester = import(new URL('lib/folder-ingest.js', document.baseURI).href);
    return ingester;
  }

  // ---------------------------------------------------------- scanning

  /** Walks a folder for .md files, reading only the start of files that changed. */
  const iCloudTimers = new Map();
  async function scan(folderId) {
    const folder = folders.find((f) => f.id === folderId);
    if (!folder || scanning.has(folderId)) return;
    scanning.add(folderId);
    duringScan.set(folderId, new Map());
    folder.status = 'reading';
    folder.error = null;
    emit();
    const firstRead = !indexes[folderId];
    const prev = (indexes[folderId] && indexes[folderId].files) || {};
    // Senapso files that changed since the last read: read in full once the library is in
    // memory (readFiles), for edits made outside Senapso and items Senapso doesn't have yet.
    // On a folder's first read only new items are taken, never edits.
    const unread = { ...((indexes[folderId] && indexes[folderId].unread) || {}) };
    const prevFound = (indexes[folderId] && indexes[folderId].found) || {};
    const prevBroken = (indexes[folderId] && indexes[folderId].broken) || {};
    const ingest = !!folder.ingest;
    const files = {};
    // Senapso files that can't be read: they show as plain cards (the one rule, folder-show.js).
    const broken = {};
    let R = null;
    try { R = await showLib(); } catch (e) { console.warn('[folders] could not load the show rule', e); }
    // The person's own files (part 3, when the folder reads them): unchanged ones keep
    // their links; changed ones are marked stale and read in full by ingestFolder.
    const found = {};
    const changed = new Set();
    let pending = [];
    const maybeFound = (path, file) => {
      const media = mediaFile(path);
      if (!ingest || (!media && file.size > 20 * 1024 * 1024)) return;
      const old = prevFound[path];
      if (old && old.mtime === file.lastModified && old.size === file.size && !old.stale) { found[path] = old; return; }
      found[path] = { mtime: file.lastModified, size: file.size, links: (old && old.links) || [], stale: true };
      if (old && old.self) found[path].self = old.self;
      if (old && old.file) found[path].file = old.file;
    };
    let waitingOnICloud = 0;
    const flush = async () => {
      const batch = pending; pending = [];
      await Promise.all(batch.map(async ({ path, handle }) => {
        try {
          // A PDF or video: only its size and date (the Safari stand-in never reads its bytes here).
          if (mediaFile(path)) { maybeFound(path, handle.stat ? handle.stat() : await handle.getFile()); return; }
          const file = await handle.getFile();
          if (!/\.md$/i.test(path)) { maybeFound(path, file); return; }
          const old = prev[path];
          const isEntity = /^(people|places)\//.test(path);
          // A written note Senapso made into an item: still read for the links it lists.
          const self = ingest && prevFound[path] && prevFound[path].self;
          if (old && old.mtime === file.lastModified && old.size === file.size && !(isEntity && !old.ent)) {
            files[path] = old;
            if (self && self === old.id) maybeFound(path, file);
            return;
          }
          const kept = prevFound[path];
          if (kept && kept.mtime === file.lastModified && kept.size === file.size && !kept.stale) { if (ingest) found[path] = kept; return; }
          const was = prevBroken[path];
          if (was && was.mtime === file.lastModified && was.size === file.size) { broken[path] = was; return; }
          const head = await file.slice(0, 4096).text();
          const kind = R ? R.fileKind(path, head) : (headerId(head) ? { item: headerId(head) } : null);
          if (kind && kind.broken) {
            broken[path] = { reason: kind.broken, modified: file.lastModified, mtime: file.lastModified, size: file.size };
            return;
          }
          const id = kind && (kind.item || kind.entity);
          if (!id) { maybeFound(path, file); return; }
          const entry = { id, mtime: file.lastModified, size: file.size };
          if (isEntity) entry.ent = headerEntity(head);
          files[path] = entry;
          changed.add(id);
          if (isLibraryId(id)) unread[path] = unread[path] || (firstRead ? 0 : 1);
          if (self && self === id) maybeFound(path, file);
        } catch (e) {
          // Safari: a file iCloud hasn't brought to this device yet keeps its last known
          // entry (the extension asked iCloud for it), as in the Apple apps.
          if (e && e.senapsoNotDownloaded && prev[path]) { files[path] = prev[path]; return; }
          // One it has never read shows as "Not downloaded yet" and is read again on the
          // next pass (it has no size or time here, so it isn't kept as is).
          if (e && e.senapsoNotDownloaded) waitingOnICloud++;
          // A Senapso file that can't be opened still shows, as a plain card.
          const kind = R && R.fileKind(path, null, e && e.senapsoNotDownloaded ? 'not-downloaded' : undefined);
          if (kind && kind.broken) broken[path] = { reason: kind.broken, modified: 0 };
        }
      }));
    };
    const walk = async (dir, prefix) => {
      for await (const [name, handle] of dir.entries()) {
        if (handle.kind === 'directory') {
          if (!skipDir(name)) await walk(handle, `${prefix}${name}/`);
        } else if ((/\.md$/i.test(name) && !name.startsWith('.')) || (ingest && (ingestFile(name) || mediaFile(name)))) {
          pending.push({ path: `${prefix}${name}`, handle });
          if (pending.length >= (folder.handle.batchSize || 48)) await flush();
        }
      }
    };
    try {
      await walk(folder.handle, '');
      await flush();
      // Writes and .trash moves Senapso made while the read ran win over what it saw.
      for (const [path, entry] of duringScan.get(folderId) || []) {
        if (entry) files[path] = entry; else delete files[path];
        delete broken[path];
      }
      for (const path of Object.keys(unread)) if (!files[path]) delete unread[path];
      // PDFs and videos that left their place: kept so a renamed or moved one keeps its item.
      const gone = { ...((indexes[folderId] && indexes[folderId].gone) || {}) };
      if (ingest) {
        for (const [path, rec] of Object.entries(prevFound)) if (rec && rec.file && !found[path]) gone[path] = { mtime: rec.mtime, size: rec.size, file: rec.file };
        for (const path of Object.keys(gone)) if (found[path]) delete gone[path];
      }
      indexes[folderId] = { id: folderId, files, found, unread, broken, gone };
      folder.count = countItems(files);
      folder.scannedAt = Date.now();
      folder.status = 'granted';
      retryPics();
      await put('indexes', indexes[folderId]);
      await saveFolder(folder);
    } catch (e) {
      console.warn('[folders] read failed', e);
      folder.status = e && e.name === 'NotAllowedError' ? 'needs-access' : 'error';
      folder.error = e && e.name === 'NotFoundError' ? 'Not reachable. It may have moved: use Replace.' : 'Not reachable right now.';
    } finally {
      scanning.delete(folderId);
      duringScan.delete(folderId);
      emit();
    }
    // Safari: files iCloud is still bringing to this iPhone or iPad. The extension asked for
    // them; read the folder again shortly so they turn into items as they arrive.
    clearTimeout(iCloudTimers.get(folderId));
    if (fromApp && waitingOnICloud && folder.status === 'granted') {
      iCloudTimers.set(folderId, setTimeout(() => scan(folderId), 15000));
    }
    if (folder.status === 'granted') {
      clearTrash(folder).catch((e) => console.warn('[folders] trash clear-out failed', e));
      if (changed.size) mergeCopies(changed, folderId).catch((e) => console.warn('[folders] merge failed', e));
      if (folder.ingest) ingestFolder(folderId).catch((e) => console.warn('[folders] reading files failed', e));
      // The items the grid shows are read from the changed files (readFiles has nothing left).
      parseFolder(folderId).catch((e) => console.warn('[folders] reading items failed', e));
      if (unsaved.size) retryUnsaved().catch((e) => console.warn('[folders] writing owed changes failed', e));
    }
  }

  // ---------------------------------------------------------- items read from their files

  const parsing = new Set();
  const parseAgain = new Set();
  const pkey = (folderId, path) => `${folderId}|${path}`;

  /**
   * Reads every item file that changed since it was last read into an item (folder-read.js
   * `itemFromFile`), kept on this browser so a reload reads only changed files. This is what
   * the grid shows: nothing comes from Cloudflare.
   */
  async function parseFolder(folderId) {
    const folder = folders.find((f) => f.id === folderId);
    const ix = indexes[folderId];
    if (!folder || !folder.handle || !ix) return 0;
    if (parsing.has(folderId)) { parseAgain.add(folderId); return 0; }
    parsing.add(folderId);
    await allParsed;   // every item read before, so only changed files are read again
    let changed = 0;
    // For the app (it still sends these on to Cloudflare's copy, which takes web edits until
    // the copies retire): edits made to a file outside Senapso, and items new to Senapso.
    const edits = [];
    const fresh = [];
    try {
      const [R, W] = await Promise.all([readLib(), lib()]);
      const ctx = folderContext(folderId);
      const live = new Set();
      const todo = [];
      for (const [path, e] of Object.entries(ix.files || {})) {
        if (!e || !isLibraryId(e.id)) continue;
        const key = pkey(folderId, path);
        live.add(key);
        const rec = parsed.get(key);
        if (!rec || rec.v !== PARSE_V || rec.mtime !== e.mtime || rec.size !== e.size) todo.push({ key, path, id: String(e.id).toLowerCase() });
      }
      const show = () => { buildMedia(); itemsVersion++; document.dispatchEvent(new CustomEvent('senapso:folderschange')); };
      // Safari folders (the extension) read more files per round.
      const step = folder.handle.batchSize || 48;
      // A folder read for the first time on this browser is not news: everything in it would be.
      const firstRead = ![...parsed.keys()].some((k) => k.startsWith(`${folderId}|`));
      const news = [];
      for (let i = 0; i < todo.length; i += step) {
        const batch = todo.slice(i, i + step);
        const out = await Promise.all(batch.map(async ({ key, path, id }) => {
          const r = await readText(folder.handle, path);
          if (!r) return null;
          let c = null;
          try { c = R.itemFromFile(r.text, path, { entities: ctx.entities, modified: r.mtime }); } catch { c = null; }
          if (!c) return null;
          const before = parsed.get(key);
          const last = before ? await get('written', id) : null;
          const ours = last && last.folderId === folderId && last.path === path && last.mtime === r.mtime && last.size === r.size;
          if (before && !ours) {
            const e = R.fileEdits(before.row, r.text, { path, entities: ctx.entities, paths: [...ctx.paths] });
            if (e) { edits.push({ id, fields: e.fields, clock: r.mtime }); news.push([id, 'changed']); }
          } else if (!before && host && host.known && !host.known(id)) {
            fresh.push({ ...c, clock: r.mtime });
          }
          if (!before && !firstRead && !(host && host.known && host.known(id))) news.push([id, 'new']);
          const row = { id: c.id, ...c.fields, palette: paletteOf(W, r.text) };
          return {
            rec: { id: key, v: PARSE_V, folderId, path, mtime: r.mtime, size: r.size, row, media: mediaOf(W, r.text, path) },
            // The file as read is the item: a later web edit overwrites it rather than merging.
            written: { id, fp: W.fingerprint(row), folderId, path, mtime: r.mtime, size: r.size, extra: last ? last.extra || null : null },
          };
        }));
        const recs = out.filter(Boolean);
        for (const x of recs) parsed.set(x.rec.id, x.rec);
        if (recs.length) {
          await putMany('parsed', recs.map((x) => x.rec));
          await putMany('written', recs.map((x) => x.written));
        }
        if (ix.unread) for (const t of batch) delete ix.unread[t.path];
        changed += recs.length;
        // A big first read shows its items as it goes, every ~500 files.
        if (recs.length && Math.floor((i + step) / 480) > Math.floor(i / 480)) show();
      }
      const gone = [...parsed.keys()].filter((k) => k.startsWith(`${folderId}|`) && !live.has(k));
      if (gone.length) {
        for (const k of gone) parsed.delete(k);
        await tx('parsed', 'readwrite', (st) => { for (const k of gone) st.delete(k); });
        changed += gone.length;
      }
      if (todo.length) await put('indexes', ix);
      if (news.length) noteNews(news);
      if (changed) show();
    } finally {
      parsing.delete(folderId);
    }
    if (host && edits.length) await host.update(edits).catch((e) => console.warn('[folders] passing edits on failed', e));
    for (let i = 0; host && host.push && i < fresh.length; i += 100) {
      try { await host.push(fresh.slice(i, i + 100)); } catch (e) { console.warn('[folders] sending new items failed', e); break; }
    }
    if (parseAgain.delete(folderId)) changed += await parseFolder(folderId);
    return changed;
  }

  // Rows read before the cover's colours (`palette`, written by the Apple apps) were kept:
  // a launch reads those files once more so colour search sees every save.
  const PARSE_V = 2;
  /** The cover's main colours from a file (`#rrggbb`, biggest first), or null. */
  function paletteOf(W, text) {
    const copy = W.readCopy(text);
    const p = copy && copy.header.palette;
    return Array.isArray(p) ? p.filter((x) => typeof x === 'string' && /^#[0-9a-f]{6}$/i.test(x)).map((x) => x.toLowerCase()) : null;
  }

  // ---------------------------------------------------------- new in the folders

  // What arrived in the folders, or was changed there by another app, agent or device,
  // as this browser found it: id → [found at (ms), 'new' | 'changed']. A file Senapso wrote
  // here, or one whose only change is what Senapso keeps up itself (colours, dates), is not news.
  const NEWS_KEY = 'senapso.news';
  const NEWS_CAP = 400;
  function readNews() { try { return JSON.parse(localStorage.getItem(NEWS_KEY)) || {}; } catch { return {}; } }
  function noteNews(list) {
    const now = Date.now(), all = readNews();
    for (const [id, how] of list) all[id] = [now, all[id] && all[id][1] === 'new' ? 'new' : how];
    const keep = Object.entries(all).sort((a, b) => b[1][0] - a[1][0]).slice(0, NEWS_CAP);
    try { localStorage.setItem(NEWS_KEY, JSON.stringify(Object.fromEntries(keep))); } catch { /* full: skip */ }
    document.dispatchEvent(new CustomEvent('senapso:news'));
  }
  /** News found after `since` (ms): [{ id, at, how }], newest first. */
  function news(since = 0) {
    return Object.entries(readNews()).filter(([, v]) => v[0] > since)
      .map(([id, v]) => ({ id, at: v[0], how: v[1] })).sort((a, b) => b.at - a.at);
  }

  // ---------------------------------------------------------- pictures from the folder

  /** A file's pictures: stored image path → the folder's own copy (`file`, from the folder's top). */
  function mediaOf(W, text, path) {
    const copy = W.readCopy(text);
    const list = copy && Array.isArray(copy.header.images) ? copy.header.images : [];
    const out = {};
    const base = path.split('/').slice(0, -1);
    for (const img of list) {
      const key = img && (img.path || img.url);
      if (!key || !img.file || /^[a-z]+:/i.test(img.file)) continue;
      const parts = base.slice();
      for (const seg of String(img.file).split('/')) {
        if (seg === '..') parts.pop(); else if (seg && seg !== '.') parts.push(seg);
      }
      out[key] = parts.join('/');
    }
    return out;
  }
  let media = new Map();   // stored image path → { folderId, file }
  function buildMedia() {
    const next = new Map();
    for (const rec of parsed.values()) {
      for (const [k, file] of Object.entries(rec.media || {})) if (!next.has(k)) next.set(k, { folderId: rec.folderId, file });
    }
    media = next;
  }

  // Pictures show from the folder's media files, never from Cloudflare. Display code asks
  // `pic(path)`: a picture read before comes back at once; otherwise a blank stand-in shows
  // (the card keeps its size) and the picture swaps in as soon as the file is read. A
  // picture the folder doesn't have shows the card's glyph.
  const BLANK = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';
  const NONE = 'about:invalid#no-picture';
  const picUrls = new Map();   // stored path → blob: URL, or '' when the folder has none
  const picWant = new Set();
  let picTimer = null;
  function pic(path) {
    if (!supported || !path || /^(data|blob|about):/.test(path)) return path;
    const got = picUrls.get(path);
    if (got !== undefined) return got || NONE;
    if (!media.has(path)) return NONE;
    picWant.add(path);
    if (!picTimer) picTimer = setTimeout(readPics, 0);
    return `${BLANK}#${encodeURIComponent(path)}`;
  }
  async function readPics() {
    picTimer = null;
    const list = [...picWant];
    picWant.clear();
    for (let i = 0; i < list.length; i += 24) {
      await Promise.all(list.slice(i, i + 24).map(async (path) => {
        const file = await picFile(path);
        picUrls.set(path, file ? URL.createObjectURL(file) : '');
      }));
      swapPics();
    }
  }
  function swapPics() {
    const head = `${BLANK}#`;
    for (const img of document.querySelectorAll('img')) {
      const src = img.getAttribute('src');
      if (!src || !src.startsWith(head)) continue;
      const path = decodeURIComponent(src.slice(head.length));
      if (picUrls.has(path)) img.src = picUrls.get(path) || NONE;
    }
  }
  // Pictures made on this browser (pasted, dropped, added in a panel, or read by the Chrome
  // extension) before their item's file is written: the write copies them into media/.
  const localPics = new Map();   // stored path → Blob
  /** Holds a new picture's bytes under its stored path, and shows it at once. */
  function putPicture(path, blob) {
    if (!path || !blob) return;
    localPics.set(path, blob);
    const had = picUrls.get(path);
    if (had) URL.revokeObjectURL(had);
    picUrls.set(path, URL.createObjectURL(blob));
  }
  /** A picture's file from the folder (a File, which is a Blob), or null when the folder has none. */
  async function picFile(path) {
    if (path && localPics.has(path)) return localPics.get(path);
    const m = path && media.get(path);
    const folder = m && folders.find((f) => f.id === m.folderId);
    if (!folder || !folder.handle) return null;
    try { return await (await fileAt(folder.handle, m.file)).getFile(); } catch { return null; }
  }
  /**
   * A PDF or video item's own file, for the detail view to page through or play: a File,
   * or null when no added folder holds it (moved away, or no access yet). Looked for in the
   * folders holding the item's Senapso file, oldest-added first.
   */
  async function itemFile(item) {
    const rel = fileOf(item);
    if (!rel) return null;
    const near = copiesOf(item.id).map((l) => l.folderId);
    const order = [...new Set([...near, ...folders.map((f) => f.id)])];
    for (const id of order) {
      const folder = folders.find((f) => f.id === id);
      if (!folder || !folder.handle) continue;
      try { return await (await fileAt(folder.handle, rel)).getFile(); } catch { /* not in this one */ }
    }
    return null;
  }

  /** Pictures that couldn't be read (no access yet) are tried again after a good read. */
  function retryPics() {
    for (const [k, v] of picUrls) if (!v) picUrls.delete(k);
  }

  // Senapso's own writes: read the written files back in a moment (many writes, one read).
  const parseSoon = new Map();
  function queueParse(folderId) {
    clearTimeout(parseSoon.get(folderId));
    parseSoon.set(folderId, setTimeout(() => {
      parseSoon.delete(folderId);
      parseFolder(folderId).catch((e) => console.warn('[folders] reading items failed', e));
    }, 800));
  }

  /**
   * The items the folders hold, read from their main copies: [{ row, fresh }]. `fresh` is
   * false while a file changed since it was read (the app keeps its own copy until then).
   */
  function items() {
    if (!S) return [];
    const out = [];
    for (const it of S.shown(folders, indexes).items) {
      const rec = parsed.get(pkey(it.folderId, it.path));
      if (!rec) continue;
      const e = (indexes[it.folderId].files || {})[it.path] || {};
      out.push({ row: rec.row, fresh: rec.mtime === e.mtime && rec.size === e.size });
    }
    return out;
  }

  // ---------------------------------------------------------- changes made in the folder (grid part 1)

  const reading = new Set();
  const readAgain = new Set();

  /**
   * Reads the Senapso files that changed in a folder since it was last read. A file edited
   * outside Senapso updates its item (only the fields the file changed); a file whose item
   * Senapso doesn't have yet adds it. A file Senapso wrote itself changes nothing. Only an
   * item's main copy is read: a copy in a later folder merges into it first (mergeCopies).
   */
  async function readFiles(folderId) {
    const folder = folders.find((f) => f.id === folderId);
    const ix = indexes[folderId];
    if (!host || !host.update || !folder || !folder.handle || !ix || !ix.unread) return 0;
    const paths = Object.keys(ix.unread);
    if (!paths.length) return 0;
    if (reading.has(folderId)) { readAgain.add(folderId); return 0; }
    reading.add(folderId);
    let done = 0;
    try {
      const [R, W] = await Promise.all([readLib(), lib()]);
      const byId = new Map();
      for (const it of host.items()) if (it && it.id) byId.set(String(it.id).toLowerCase(), it);
      const ctx = folderContext(folderId);
      const edits = [], fresh = [];
      for (const path of paths) {
        const takeEdits = ix.unread[path] === 1;
        const entry = ix.files[path];
        const id = entry && String(entry.id).toLowerCase();
        const main = id && copiesOf(entry.id)[0];
        if (!id || !isLibraryId(id) || !main || main.folderId !== folderId || main.path !== path) { delete ix.unread[path]; continue; }
        const item = byId.get(id);
        const last = await get('written', id);
        if (item && last && last.folderId === folderId && last.path === path && last.mtime === entry.mtime && last.size === entry.size) { delete ix.unread[path]; continue; }
        if (item && !takeEdits) { delete ix.unread[path]; continue; }
        const r = await readText(folder.handle, path);
        if (!r) { delete ix.unread[path]; continue; }
        if (item) {
          const e = R.fileEdits(item, r.text, { path, entities: ctx.entities, paths: [...ctx.paths] });
          if (e) edits.push({ id, path, read: r, change: { id, fields: e.fields, clock: r.mtime } });
          else await put('written', { id, fp: W.fingerprint(item), folderId, path, mtime: r.mtime, size: r.size, extra: last ? last.extra || null : null });
        } else {
          const c = R.itemFromFile(r.text, path, { entities: ctx.entities, modified: r.mtime });
          if (c) fresh.push({ id, path, read: r, change: { ...c, clock: r.mtime } });
        }
        delete ix.unread[path];
      }
      // The app updates its copy and sends the changes on; then Senapso records what each
      // file holds, so these items aren't written back to the folder.
      const record = async (list, items) => {
        for (const x of list) {
          const it = items.get(x.id);
          if (it) await put('written', { id: x.id, fp: W.fingerprint(it), folderId, path: x.path, mtime: x.read.mtime, size: x.read.size, extra: null });
        }
      };
      if (edits.length) { const items = await host.update(edits.map((x) => x.change)); await record(edits, items); done += edits.length; }
      if (fresh.length) { const items = await host.addFiles(fresh.map((x) => x.change)); await record(fresh, items); done += fresh.length; }
      await put('indexes', ix);
      if (done) emit();
    } finally {
      reading.delete(folderId);
    }
    if (readAgain.delete(folderId)) done += await readFiles(folderId);
    return done;
  }

  // ---------------------------------------------------------- the person's own files (part 3)

  // The app hands over the library once it is fully in memory: { items(), push(changes), added(rows) }.
  let host = null;
  const ingesting = new Set();
  const ingestAgain = new Set();
  // Item id → the folder whose spreadsheet or export it came from: its Markdown file goes there.
  const origin = new Map();

  /** The library is in memory: read the files of folders that turn them into items. */
  function setLibrary(h) {
    host = h;
    for (const f of folders) if (f.ingest && indexes[f.id]) ingestFolder(f.id).catch((e) => console.warn('[folders] reading files failed', e));
    for (const f of folders) if (indexes[f.id]) readFiles(f.id).catch((e) => console.warn('[folders] reading changed files failed', e));
    if (unsaved.size) retryUnsaved().catch((e) => console.warn('[folders] writing owed changes failed', e));
  }

  /**
   * Reads the changed files of a folder that turns its other files into items, and adds
   * an item for every link the library doesn't hold yet (no AI, no page reads: plain links
   * the Mac sorts later). A link already saved just gains this file in its Folder row.
   * A link that leaves a file keeps its item (Arjun's pick); only the Folder row goes.
   */
  async function ingestFolder(folderId) {
    const folder = folders.find((f) => f.id === folderId);
    const ix = indexes[folderId];
    if (!host || !folder || !folder.ingest || !ix || !ix.found || !folder.handle) return 0;
    if (ingesting.has(folderId)) { ingestAgain.add(folderId); return 0; }
    const stale = Object.entries(ix.found).filter(([, r]) => r.stale);
    if (!stale.length) return 0;
    ingesting.add(folderId);
    let made = 0;
    try {
      const I = await ingestLib();
      const byKey = new Map();
      const ids = new Set();
      const byFile = new Map();   // a PDF or video's place in this folder → its item
      for (const it of host.items()) {
        if (!it || !it.id) continue;
        ids.add(String(it.id).toLowerCase());
        if (it.source_url) byKey.set(I.normaliseUrl(it.source_url), it.id);
        const f = fileOf(it);
        if (f) byFile.set(f, String(it.id).toLowerCase());
      }
      const moves = [];
      const now = new Date().toISOString();
      const fresh = new Map();
      const undo = [];
      const notes = [];
      for (const [path, rec] of stale) {
        // A PDF or video is an item itself: never read, only placed.
        if (I.fileType(path)) {
          let id = byFile.get(path);
          if (!id) {
            // Renamed or moved: the same size and date as one that left its place.
            const g = Object.entries(ix.gone || {}).find(([, x]) => x && x.size === rec.size && x.mtime === rec.mtime && ids.has(x.file));
            if (g) { id = g[1].file; delete ix.gone[g[0]]; moves.push({ id, path }); }
          }
          if (!id) {
            id = await I.fileItemId(path);
            // One whose item was deleted in Senapso stays deleted.
            const deleted = rec.file && !ids.has(rec.file);
            if (!deleted && !ids.has(id) && !fresh.has(id)) fresh.set(id, I.fileItem(path, { id, modified: rec.mtime, now }));
            if (deleted) id = rec.file;
          }
          undo.push([path, rec]);
          ix.found[path] = { mtime: rec.mtime, size: rec.size, links: [], file: id };
          continue;
        }
        const r = await readText(folder.handle, path);
        if (!r) continue;
        // A note with real writing of its own is an item itself (its links still are too).
        if (!rec.self && I.isWrittenNote(path, r.text)) {
          const id = await I.noteItemId(path);
          const note = I.noteItem(path, r.text, { id, modified: r.mtime, now });
          if (note) {
            notes.push({ path, note, read: r });
            if (!ids.has(id)) fresh.set(id, note.change);
          }
        }
        const before = new Set((rec.links || []).map((l) => l.key));
        const links = I.readLinks(path, r.text, { modified: r.mtime });
        const out = [];
        for (const l of links) {
          let id = byKey.get(l.key);
          if (!id) {
            id = await I.linkItemId(l.key);
            // A link this file listed before whose item was deleted in Senapso stays deleted.
            if (!ids.has(id) && !before.has(l.key) && !fresh.has(id)) fresh.set(id, I.linkChange(l, { id, now }));
          }
          out.push({ key: l.key, id });
        }
        undo.push([path, rec]);
        ix.found[path] = { mtime: r.mtime, size: r.size, links: out };
        if (rec.self) ix.found[path].self = rec.self;
      }
      // New items go up 100 at a time. Their clock is the oldest possible, so a link another
      // device already made into an item (and maybe sorted) is never overwritten.
      const changes = [...fresh.values()].map((c) => ({ ...c, clock: 1 }));
      const rows = [];
      try {
        for (let i = 0; i < changes.length; i += 100) {
          const batch = changes.slice(i, i + 100);
          const res = await host.push(batch);
          if (!res || !Array.isArray(res.results)) throw new Error('push failed');
          const applied = new Set(res.results.filter((x) => x.status === 'applied').map((x) => x.id));
          for (const c of batch) if (applied.has(c.id)) { origin.set(c.id, folderId); rows.push({ id: c.id, ...c.fields }); }
        }
      } catch (e) {
        // Offline or signed out: the files stay to read next time (a re-sent link is a no-op).
        for (const [path, rec] of undo) ix.found[path] = rec;
        throw e;
      }
      // Written notes get Senapso's details at their top, before the grid shows them.
      for (const { path, note, read } of notes) {
        const item = rows.find((x) => x.id === note.id) || host.items().find((x) => x && x.id === note.id);
        if (!item) continue;
        try {
          if (await writeNote(folder, path, note, read, item)) ix.found[path].self = note.id;
        } catch (e) { console.warn('[folders] could not add details to a note', path, e); }
      }
      if (rows.length) { made += rows.length; host.added(rows); }
      // Renamed or moved PDFs and videos: their items follow (written like any edit).
      for (const m of moves) if (host.moved) host.moved(m.id, m.path);
      folder.count = countItems(ix.files);
      await put('indexes', ix);
      await saveFolder(folder);
      emit();
    } finally {
      ingesting.delete(folderId);
    }
    if (ingestAgain.delete(folderId)) made += await ingestFolder(folderId);
    return made;
  }

  /**
   * Adds Senapso's details at the top of a written note, keeping its text and its own
   * details. Skipped when the file changed since it was read (the next read tries again).
   */
  async function writeNote(folder, path, note, read, item) {
    if (!writable(folder)) return false;
    const now = await readText(folder.handle, path);
    if (!now || now.text !== read.text) return false;
    const W = await lib();
    const out = W.itemFile(item, { ...folderContext(folder.id), existing: { path, header: note.extra, body: note.body } });
    const stat = await writeFile(folder.handle, path, out.text);
    noteIndexed(folder.id, path, item.id, stat);
    origin.set(item.id, folder.id);
    await put('written', { id: item.id, fp: W.fingerprint(item), folderId: folder.id, path, mtime: stat.mtime, size: stat.size, extra: null });
    if (indexes[folder.id].found && indexes[folder.id].found[path]) Object.assign(indexes[folder.id].found[path], { mtime: stat.mtime, size: stat.size });
    return true;
  }

  /** Turn reading the folder's other files on or off. Off keeps the items already made. */
  async function setIngest(folderId, on) {
    await load();
    const folder = folders.find((f) => f.id === folderId);
    if (!folder || !!folder.ingest === !!on) return;
    folder.ingest = !!on;
    if (!on && indexes[folderId]) { delete indexes[folderId].found; await put('indexes', indexes[folderId]); }
    await saveFolder(folder);
    emit();
    if (on && folder.status === 'granted') scan(folderId);
  }

  /** Removes .trash/<day> folders older than 30 days. */
  async function clearTrash(folder) {
    const W = await lib();
    let trash;
    try { trash = await folder.handle.getDirectoryHandle(W.TRASH_DIR); } catch { return; }
    for await (const [name, handle] of trash.entries()) {
      if (handle.kind === 'directory' && W.trashExpired(name)) await trash.removeEntry(name, { recursive: true });
    }
  }

  // ---------------------------------------------------------- writing

  // 'reading' is a granted folder being re-read: writes go ahead meanwhile.
  const writable = (f) => f && (f.status === 'granted' || f.status === 'reading') && f.handle;
  let writeChain = Promise.resolve();
  /** One write at a time, so two edits to one item never race. */
  const serial = (fn) => (writeChain = writeChain.then(fn, fn));

  /** Entities and used paths for one folder, from its index. */
  function folderContext(folderId) {
    const files = (indexes[folderId] && indexes[folderId].files) || {};
    const entities = [];
    const paths = new Set();
    for (const [path, e] of Object.entries(files)) {
      paths.add(path.toLowerCase());
      if (e.ent) entities.push({ ...e.ent, type: path.startsWith('places/') ? 'place' : 'person', path });
    }
    return { entities, paths };
  }

  function noteIndexed(folderId, path, id, stat) {
    const ix = indexes[folderId] || (indexes[folderId] = { id: folderId, files: {} });
    ix.files[path] = { ...(ix.files[path] || {}), id, mtime: stat.mtime, size: stat.size };
    if (ix.broken) delete ix.broken[path];   // Senapso just wrote a readable file there
    if (duringScan.has(folderId)) duringScan.get(folderId).set(path, ix.files[path]);
    if (isLibraryId(id)) queueParse(folderId);
  }

  /** Copies an item's images into media/ (skipping ones already there). */
  async function copyMedia(root, media) {
    for (const m of media) {
      if (await exists(root, m.file)) continue;
      const held = localPics.get(m.remote);
      if (held) {
        try { await writeFile(root, m.file, held); localPics.delete(m.remote); } catch (e) { console.warn('[folders] picture write failed', m.file, e); }
        continue;
      }
      try {
        const url = /^https?:/i.test(m.remote) ? m.remote : new URL(m.remote, location.origin).href;
        const res = await fetch(url, { credentials: 'same-origin' });
        if (!res.ok) continue;
        await writeFile(root, m.file, await res.blob());
      } catch { /* an image that can't be fetched stays a link in the header */ }
    }
  }

  /**
   * Writes one item (sync API shape) to its main copy, or to the new-saves folder when no
   * folder holds it. Returns { folderId, path } or null when nothing could be written.
   */
  async function writeItem(item, fp) {
    const W = await lib();
    const where = copiesOf(item.id).find((l) => writable(folders.find((f) => f.id === l.folderId)));
    const from = origin.get(item.id) && folders.find((f) => f.id === origin.get(item.id));
    const target = where ? folders.find((f) => f.id === where.folderId) : writable(from) ? from : savesFolder(folders.filter(writable));
    if (!target || !writable(target)) return null;
    const root = target.handle;
    const ctx = folderContext(target.id);
    let existing = null;
    let current = null;
    if (where) {
      current = await readText(root, where.path);
      const copy = current && W.readCopy(current.text);
      if (copy) existing = { path: where.path, ...copy };
    }
    const out = W.itemFile(item, { ...ctx, existing });
    let text = out.text;
    // Notes a merge brought in from outside Senapso (D1 doesn't hold them), kept on later writes.
    let extra = null;
    if (existing) {
      // Overwrite only a file Senapso wrote last; anything else changed outside Senapso is merged.
      const last = await get('written', item.id);
      const ours = last && last.path === where.path && last.folderId === target.id && last.mtime === current.mtime && last.size === current.size;
      if (!ours) {
        const edited = Date.parse(item.updated_at || '') || Date.now();
        const merged = W.mergeCopies({ header: out.header, body: out.body, mtime: edited }, { ...existing, mtime: current.mtime });
        text = W.copyText(merged);
        const mine = String(out.body || '').trim();
        if (merged.body !== mine) extra = mine && merged.body.startsWith(`${mine}\n\n`) ? merged.body.slice(mine.length + 2) : merged.body;
      } else if (last.extra) {
        extra = last.extra;
        text = W.copyText({ header: out.header, body: W.mergeNotes(String(out.body || '').trim(), extra) });
      }
      if (text === current.text) {
        await put('written', { id: item.id, fp, folderId: target.id, path: where.path, mtime: current.mtime, size: current.size, extra });
        return { folderId: target.id, path: where.path };
      }
    }
    for (const e of out.entities) {
      if (!(await exists(root, e.path))) noteIndexed(target.id, e.path, e.id, await writeFile(root, e.path, e.text));
      const ix = indexes[target.id].files[e.path];
      if (ix) ix.ent = { id: e.id, name: e.header.name, kind: e.header.kind, aliases: e.header.aliases || [] };
    }
    await copyMedia(root, out.media);
    const stat = await writeFile(root, out.path, text);
    noteIndexed(target.id, out.path, item.id, stat);
    await put('written', { id: item.id, fp, folderId: target.id, path: out.path, mtime: stat.mtime, size: stat.size, extra });
    await put('indexes', indexes[target.id]);
    target.count = countItems(indexes[target.id].files);
    return { folderId: target.id, path: out.path };
  }

  // ---------------------------------------------------------- changes not saved (plan step 2)

  // Items whose change isn't in a folder file yet: a write failed, or no folder could take
  // it (Chrome wants access again). The bottom bar shows a "not saved" pill while any are
  // owed; they're written as soon as a folder can take them. Kept across reloads.
  const UNSAVED_KEY = 'senapso.folders.unsaved';
  const unsaved = new Set((() => { try { return JSON.parse(localStorage.getItem(UNSAVED_KEY)) || []; } catch { return []; } })());
  let lastWriteError = null;   // the last write error's name, e.g. NotAllowedError
  function noteUnsaved(id, ok, err) {
    const had = unsaved.has(id);
    if (ok) unsaved.delete(id); else unsaved.add(id);
    if (err) lastWriteError = err.name || 'Error';
    if (!unsaved.size) lastWriteError = null;
    if (had !== unsaved.has(id) || err) {
      try { localStorage.setItem(UNSAVED_KEY, JSON.stringify([...unsaved])); } catch { /* storage full: kept in memory */ }
      document.dispatchEvent(new CustomEvent('senapso:folderschange'));
    }
  }

  /** Writes every owed change again (the pill's "Try again", and after access comes back). */
  function retryUnsaved() {
    // Needs the library in memory (setLibrary) to know what each owed item holds now.
    if (!unsaved.size || !host || !folders.some(writable)) return Promise.resolve(0);
    return serial(async () => {
      const W = await lib();
      const byId = new Map();
      if (host) for (const it of host.items()) if (it && it.id) byId.set(String(it.id), it);
      let wrote = 0;
      for (const id of [...unsaved]) {
        const item = byId.get(id);
        if (!item) { noteUnsaved(id, true); continue; }   // deleted since
        try {
          const r = await writeItem(item, W.fingerprint(item));
          noteUnsaved(id, !!r);
          if (r) wrote++;
        } catch (e) { console.warn('[folders] write failed', id, e); noteUnsaved(id, false, e); }
      }
      if (wrote) emit();
      return wrote;
    });
  }

  /**
   * The "not saved" pill: how many changes are owed, why, and the folder to fix.
   * reason: 'needs-access' (allow access again), 'refused' (pick the folder again),
   * 'unreachable' (moved or gone), 'error' (try again), 'waiting' (the library is still
   * loading; they're written once it has).
   */
  function unsavedState() {
    if (!unsaved.size || !folders.length) return { count: 0 };
    const ordered = folders.slice().sort((a, b) => (a.addedAt || 0) - (b.addedAt || 0));
    const blocked = ordered.find((f) => f.status === 'needs-access') || ordered.find((f) => f.status === 'error');
    const saves = savesFolder(folders);
    const folder = blocked || saves || ordered[0];
    const reason = blocked ? (blocked.status === 'needs-access' ? 'needs-access' : 'unreachable')
      : lastWriteError === 'NotAllowedError' || lastWriteError === 'NoModificationAllowedError' ? 'refused'
      : lastWriteError ? 'error' : 'waiting';
    return { count: unsaved.size, reason, folderId: folder.id, folderName: folders.length > 1 && !blocked ? null : folder.name };
  }

  /** An item was saved or edited in Senapso. Writes it when what a file holds changed. */
  function itemChanged(item) {
    if (!item || !item.id) return Promise.resolve(null);
    // A folder is added but none can take writes right now: owe the change.
    if (!folders.some(writable)) { if (folders.length) noteUnsaved(String(item.id), false); return Promise.resolve(null); }
    return serial(async () => {
      const W = await lib();
      // No baseline gate (Dec 3 2026): the library is the folders' files, each recorded as
      // written when read, so a save or edit on a new browser is written at once.
      const fp = W.fingerprint(item);
      const last = await get('written', item.id);
      if (last && last.fp === fp) return null;
      try {
        const r = await writeItem(item, fp);
        noteUnsaved(String(item.id), !!r);
        if (r) emit();
        return r;
      } catch (e) {
        console.warn('[folders] write failed', item.id, e);
        noteUnsaved(String(item.id), false, e);
        return null;
      }
    });
  }

  /**
   * The whole library is in memory. The first time writes are possible on this browser this
   * only records each item's fingerprint (nothing is written). After that it writes items
   * whose fingerprint changed since Senapso last saw them (edits made on another device).
   */
  function syncLibrary(items) {
    if (!folders.some(writable)) return Promise.resolve(0);
    return serial(async () => {
      const W = await lib();
      const baseline = await get('meta', 'baseline');
      if (!baseline) {
        const rows = items.filter((i) => i && i.id).map((i) => ({ id: i.id, fp: W.fingerprint(i) }));
        await putMany('written', rows);
        await put('meta', { id: 'baseline', at: Date.now(), items: rows.length });
        return 0;
      }
      const known = new Map((await getAll('written')).map((r) => [r.id, r]));
      let wrote = 0;
      for (let i = 0; i < items.length; i++) {
        const item = items[i];
        if (!item || !item.id) continue;
        const fp = W.fingerprint(item);
        const last = known.get(item.id);
        if (last && last.fp === fp) continue;
        try {
          const r = await writeItem(item, fp);
          if (r) wrote++;
          if (r || unsaved.has(String(item.id))) noteUnsaved(String(item.id), !!r);
        } catch (e) { console.warn('[folders] write failed', item.id, e); noteUnsaved(String(item.id), false, e); }
        if (i % 200 === 199) await new Promise((r) => setTimeout(r, 0)); // stay out of the way of scrolling
      }
      if (wrote) emit();
      return wrote;
    });
  }

  /**
   * Copies of one item in two folders: a copy that changed in `changedFolderId` is merged
   * into the main copy (oldest-added folder). A change to the main copy itself pulls
   * nothing in, so an edit made in Senapso is never undone by an older copy elsewhere.
   */
  function mergeCopies(ids, changedFolderId) {
    return serial(async () => {
      const W = await lib();
      let merged = 0;
      for (const id of ids) {
        const locs = copiesOf(id).filter((l) => writable(folders.find((f) => f.id === l.folderId)));
        if (locs.length < 2 || locs[0].folderId === changedFolderId || !locs.some((l) => l.folderId === changedFolderId)) continue;
        const main = folders.find((f) => f.id === locs[0].folderId);
        const first = await readText(main.handle, locs[0].path);
        let acc = first && W.readCopy(first.text);
        if (!acc) continue;
        acc = { ...acc, mtime: first.mtime };
        for (const l of locs.slice(1)) {
          const r = await readText(folders.find((f) => f.id === l.folderId).handle, l.path);
          const copy = r && W.readCopy(r.text);
          if (copy) acc = { ...W.mergeCopies(acc, { ...copy, mtime: r.mtime }), mtime: Math.max(acc.mtime, r.mtime) };
        }
        const text = W.copyText(acc);
        if (text === first.text) continue;
        const stat = await writeFile(main.handle, locs[0].path, text);
        noteIndexed(main.id, locs[0].path, id, stat);
        // The main copy now holds the other copy's edits: Senapso takes them in too.
        (indexes[main.id].unread || (indexes[main.id].unread = {}))[locs[0].path] = 1;
        merged++;
      }
      if (merged) {
        for (const f of folders) if (indexes[f.id]) await put('indexes', indexes[f.id]);
        emit();
        for (const f of folders) if (indexes[f.id] && indexes[f.id].unread) readFiles(f.id).catch(() => {});
      }
      return merged;
    });
  }

  /** Deleted in Senapso: every copy goes to its own folder's .trash/<day>/, with its images. */
  function itemDeleted(itemId) {
    const locs = copiesOf(itemId);
    if (!locs.length) return Promise.resolve(0);
    return serial(async () => {
      const W = await lib();
      let moved = 0;
      for (const l of locs) {
        const folder = folders.find((f) => f.id === l.folderId);
        if (!writable(folder)) continue;
        try {
          const r = await readText(folder.handle, l.path);
          const copy = r && W.readCopy(r.text);
          const dir = l.path.split('/').slice(0, -1);
          const media = new Set();
          for (const img of (copy && copy.header.images) || []) {
            if (!img || !img.file) continue;
            const parts = [...dir];
            for (const seg of String(img.file).split('/')) { if (seg === '..') parts.pop(); else if (seg && seg !== '.') parts.push(seg); }
            if (parts[0] === 'media') media.add(parts.join('/'));
          }
          // A PDF or video item: deleting it in Senapso deletes its file too (to .trash, like its pictures).
          const own = copy && copy.header.meta && copy.header.meta.file;
          if (typeof own === 'string' && ownFile(own)) media.add(own);
          await moveFile(folder.handle, l.path, W.trashPath(l.path));
          for (const m of media) { try { await moveFile(folder.handle, m, W.trashPath(m)); } catch { /* already gone */ } }
          delete indexes[folder.id].files[l.path];
          if (duringScan.has(folder.id)) duringScan.get(folder.id).set(l.path, null);
          folder.count = countItems(indexes[folder.id].files);
          await put('indexes', indexes[folder.id]);
          moved++;
        } catch (e) {
          console.warn('[folders] move to .trash failed', l.path, e);
        }
      }
      await del('written', itemId);
      emit();
      return moved;
    });
  }

  // ---------------------------------------------------------- actions

  async function pick() {
    try {
      return await window.showDirectoryPicker({ id: 'senapso-folder', mode: 'readwrite' });
    } catch (e) {
      if (e && e.name === 'AbortError') return null;
      throw e;
    }
  }

  async function sameAsExisting(handle, exceptId) {
    for (const f of folders) {
      if (f.id === exceptId || !f.handle || !f.handle.isSameEntry) continue;
      try { if (await f.handle.isSameEntry(handle)) return { duplicate: f }; } catch { /* ignore */ }
      // One folder inside another would count its files twice.
      try { if (f.handle.resolve && (await f.handle.resolve(handle))) return { covered: f }; } catch { /* ignore */ }
      try { if (handle.resolve && (await handle.resolve(f.handle))) return { covers: f }; } catch { /* ignore */ }
    }
    return null;
  }

  /**
   * Add a folder: pick, then `choose(name)` asks what to read from it (resolves true for
   * "also its other files", false for Senapso items only, null to cancel), remember, read.
   * Returns the folder, a clash, or null when cancelled.
   */
  async function add(choose) {
    if (fromApp) return null;   // Safari: folders are added in the Senapso app
    await load();
    const handle = await pick();
    if (!handle) return null;
    const clash = await sameAsExisting(handle);
    if (clash) return clash;
    const ingest = typeof choose === 'function' ? await choose(handle.name) : false;
    if (ingest == null) return null;
    const folder = {
      id: (crypto.randomUUID && crypto.randomUUID()) || `f-${Date.now()}`,
      name: handle.name, handle, addedAt: Date.now(), takesSaves: !folders.length, count: 0, scannedAt: 0, status: 'granted',
      ingest: !!ingest,
    };
    folders.push(folder);
    await saveFolder(folder);
    emit();
    scan(folder.id);
    return folder;
  }

  /** Replace: point an entry at another folder (a moved or renamed copy). Keeps its place in the list. */
  async function replace(folderId) {
    if (fromApp) return null;
    await load();
    const folder = folders.find((f) => f.id === folderId);
    if (!folder) return null;
    const handle = await pick();
    if (!handle) return null;
    const clash = await sameAsExisting(handle, folderId);
    if (clash) return clash;
    folder.handle = handle;
    folder.name = handle.name;
    folder.status = 'granted';
    await saveFolder(folder);
    scan(folderId);
    return folder;
  }

  /** Remove: Senapso forgets the folder and hides its items' folder rows. The folder and files stay as they are. */
  async function remove(folderId) {
    if (fromApp) return;
    await load();
    const wasSaves = savesFolder(folders) && savesFolder(folders).id === folderId;
    folders = folders.filter((f) => f.id !== folderId);
    delete indexes[folderId];
    const gone = [...parsed.keys()].filter((k) => k.startsWith(`${folderId}|`));
    for (const k of gone) parsed.delete(k);
    await Promise.all([del('folders', folderId), del('indexes', folderId),
      tx('parsed', 'readwrite', (st) => { for (const k of gone) st.delete(k); })]);
    // The next folder in the list takes new saves.
    if (wasSaves && folders.length) await setSavesFolder(savesFolder(folders.map((f) => ({ ...f, takesSaves: false }))).id);
    emit();
  }

  /** Marks the folder that takes new saves. */
  async function setSavesFolder(folderId) {
    await load();
    for (const f of folders) {
      const on = f.id === folderId;
      if (!!f.takesSaves !== on) { f.takesSaves = on; await saveFolder(f); }
    }
    emit();
  }

  /** Ask the browser for access again (Chrome asks once per visit unless allowed on every visit). */
  async function reconnect(folderId) {
    await load();
    const folder = folders.find((f) => f.id === folderId);
    if (!folder) return;
    folder.status = await permission(folder, true);
    emit();
    if (folder.status === 'granted') scan(folderId);
  }

  function list() {
    const saves = savesFolder(folders);
    return folders
      .slice()
      .sort((a, b) => (a.addedAt || 0) - (b.addedAt || 0))
      .map(({ handle, ...f }) => ({ ...f, ingest: !!f.ingest, takesSaves: !!saves && saves.id === f.id, reading: scanning.has(f.id) || ingesting.has(f.id) }));
  }

  /** Folders holding an item: [{ folderId, name, path, found? }], oldest-added folder first. */
  function foldersFor(itemId) {
    return (itemId && lookup.get(itemId)) || [];
  }

  /** True when an added folder holds a Senapso file for the item: only those show (grid part 1). */
  function holds(itemId) {
    return !!itemId && held.has(String(itemId).toLowerCase());
  }

  /**
   * Where the folders stand, for the grid: `none` (no folder added), `reading` (added but
   * not read yet on this browser), `ready`. Unsupported browsers can't open folders.
   */
  function state() {
    if (!supported) return 'unsupported';
    if (!folders.length) return 'none';
    return folders.some((f) => indexes[f.id]) ? 'ready' : 'reading';
  }

  /**
   * Plain cards (the one rule, folder-show.js): Senapso files that can't be read, and, when
   * `have` (the ids this browser's library holds) is given, item files whose item it doesn't
   * hold yet. [{ folderId, folderName, path, title, reason, note, modified, id? }]
   */
  function plainFiles(have) {
    if (!S) return [];
    const out = S.shown(folders, indexes, have ? [...have] : []);
    const named = (id) => (folders.find((f) => f.id === id) || {}).name || '';
    const list = out.broken.map((b) => ({ ...b, folderName: named(b.folderId), title: S.plainTitle(b.path) }));
    if (have) {
      for (const it of out.items) {
        if (it.have) continue;
        const e = (indexes[it.folderId].files || {})[it.path] || {};
        list.push({ id: it.id, folderId: it.folderId, folderName: named(it.folderId), path: it.path,
          title: S.plainTitle(it.path), reason: 'not-read', note: 'Not read yet', modified: e.mtime || 0 });
      }
    }
    return list;
  }

  /** Writes items Senapso's copy holds but no folder has into the new-saves folder. */
  function putBack(items) {
    return serial(async () => {
      const W = await lib();
      let wrote = 0;
      for (const item of items) {
        if (!item || !item.id || holds(item.id)) continue;
        try { if (await writeItem(item, W.fingerprint(item))) wrote++; } catch (e) { console.warn('[folders] put back failed', item.id, e); }
      }
      if (wrote) emit();
      return wrote;
    });
  }

  // Coming back to Senapso re-reads the folders, so edits made meanwhile show up.
  let lastFocusRead = 0;
  function readOnReturn() {
    if (document.visibilityState !== 'visible' || Date.now() - lastFocusRead < 20000) return;
    lastFocusRead = Date.now();
    for (const f of folders) if (f.status === 'granted') scan(f.id);
  }
  document.addEventListener('visibilitychange', readOnReturn);
  window.addEventListener('focus', readOnReturn);

  /** Only the item's Senapso files: the person's own files are never written or moved. */
  function copiesOf(itemId) {
    return foldersFor(itemId).filter((l) => !l.found);
  }

  // ---------------------------------------------------------- canvases (projects/*.canvas)
  // Canvases and saved views are JSON Canvas files in each folder's projects/ (format:
  // src/lib/folder-canvas.js; canvas.js reads and writes them through these).

  /** Every canvas file in the readable folders: [{ folderId, file, text, mtime }]. */
  async function readCanvasFiles() {
    const out = [];
    for (const f of folders) {
      if (!writable(f)) continue;
      let dir;
      try { dir = await dirAt(f.handle, 'projects', false); } catch { continue; }
      try {
        for await (const [name, h] of dir.entries()) {
          if (h.kind !== 'file' || !/\.canvas$/i.test(name) || name.startsWith('.')) continue;
          try { const file = await h.getFile(); out.push({ folderId: f.id, file: 'projects/' + name, text: await file.text(), mtime: file.lastModified }); }
          catch { /* not downloaded or unreadable: skip */ }
        }
      } catch { /* folder went away */ }
    }
    return out;
  }

  /** One canvas file's text, or null. */
  async function readCanvasFile(folderId, file) {
    const f = folders.find((x) => x.id === folderId);
    if (!writable(f)) return null;
    const r = await readText(f.handle, file);
    return r ? r.text : null;
  }

  /**
   * Writes a canvas file into `folderId` (else the new-saves folder). A renamed canvas
   * passes its old file, which is moved to .trash/. Returns { folderId, file } or null.
   */
  function writeCanvasFile(folderId, file, text, oldFile) {
    return serial(async () => {
      const f = folders.find((x) => x.id === folderId && writable(x)) || (writable(savesFolder(folders)) ? savesFolder(folders) : null);
      if (!f) return null;
      try {
        await writeFile(f.handle, file, text);
        if (oldFile && oldFile !== file && f.id === folderId) {
          const W = await lib();
          try { await moveFile(f.handle, oldFile, W.trashPath(oldFile)); } catch { /* already gone */ }
        }
        return { folderId: f.id, file };
      } catch (e) {
        console.warn('[folders] canvas write failed', file, e);
        return null;
      }
    });
  }

  /** Deleting a canvas moves its file to that folder's .trash/<day>/. */
  function trashCanvasFile(folderId, file) {
    return serial(async () => {
      const f = folders.find((x) => x.id === folderId);
      if (!writable(f)) return false;
      const W = await lib();
      try { await moveFile(f.handle, file, W.trashPath(file)); return true; } catch { return false; }
    });
  }

  /** Can canvases be written here (a readable folder that takes new saves)? */
  function canWriteCanvases() {
    return supported && writable(savesFolder(folders));
  }

  // ---------------------------------------------------------- profile (folder web app, step 3)

  // The person's name, designation and photo live in the library folder, shared with the
  // Apple apps: senapso.json `profile: { name, designation, photo }`, photo = a folder-root
  // path (profile.<ext>). Other keys in senapso.json are kept as they are.
  const INFO = 'senapso.json';
  /** The folder that holds the profile: the new-saves folder, else the first one added. */
  function profileFolder() {
    const f = savesFolder(folders.filter((x) => x.handle));
    return f && f.handle ? f : null;
  }
  function parseInfo(text) {
    try { const o = JSON.parse(text); return o && typeof o === 'object' && !Array.isArray(o) ? o : {}; } catch { return {}; }
  }
  /** { name, designation, photo (a blob: URL or null) }, or null when no folder is open. */
  async function readProfile() {
    const f = profileFolder();
    if (!f) return null;
    const r = await readText(f.handle, INFO);
    const p = (r && parseInfo(r.text).profile) || {};
    // No profile written yet: a photo already copied to the folder root (profile.<ext>).
    const tries = typeof p.photo === 'string' && p.photo && !p.photo.includes('..') ? [p.photo]
      : p.photo === undefined ? ['webp', 'jpg', 'jpeg', 'png', 'heic', 'gif', 'avif'].map((x) => `profile.${x}`) : [];
    let photo = null;
    for (const path of tries) {
      try { photo = URL.createObjectURL(await (await fileAt(f.handle, path)).getFile()); break; } catch { /* not there (yet) */ }
    }
    return { name: typeof p.name === 'string' ? p.name : '', designation: typeof p.designation === 'string' ? p.designation : '', photo };
  }
  /** Saves profile text fields and/or a new photo (a Blob) into the folder. */
  async function writeProfile(patch = {}, photoBlob = null) {
    const f = profileFolder();
    if (!f || !writable(f)) throw new Error('no folder to write to');
    const r = await readText(f.handle, INFO);
    const info = r ? parseInfo(r.text) : {};
    const p = { ...(info.profile && typeof info.profile === 'object' ? info.profile : {}) };
    for (const k of ['name', 'designation']) if (typeof patch[k] === 'string') p[k] = patch[k];
    if (photoBlob) {
      const ext = ({ 'image/png': 'png', 'image/webp': 'webp', 'image/gif': 'gif', 'image/heic': 'heic', 'image/avif': 'avif' })[photoBlob.type] || 'jpg';
      p.photo = `profile.${ext}`;
      await writeFile(f.handle, p.photo, photoBlob);
    }
    info.profile = p;
    await writeFile(f.handle, INFO, JSON.stringify(info, null, 2) + '\n');
    return readProfile();
  }

  /** Folder-root path of an item's main Senapso file, or null (for JSON Canvas file nodes). */
  function itemPath(itemId) {
    const l = copiesOf(itemId)[0];
    return l ? l.path : null;
  }

  root.SenapsoFolders = {
    readCanvasFiles, readCanvasFile, writeCanvasFile, trashCanvasFile, canWriteCanvases, itemPath, news,
    get supported() { return supported; }, get fromApp() { return fromApp; }, detect, appProblem: () => appProblem, load, list, add, replace, remove, reconnect, rescan: scan, foldersFor, agoLabel,
    setSavesFolder, itemChanged, itemDeleted, syncLibrary, setLibrary, setIngest,
    holds, state, putBack, plainFiles, itemFile, fileOf, heldVersion: () => heldVersion, items, itemsVersion: () => itemsVersion, pic, picFile, putPicture, readProfile, writeProfile, unsaved: unsavedState, retryUnsaved,
  };
})(typeof window !== 'undefined' ? window : globalThis);
