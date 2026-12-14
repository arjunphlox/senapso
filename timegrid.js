/* Senapso calendar (time grid, chunk 1)
   ----------------------------------------------------------------------------
   The library as one pannable, zoomable calendar: 7 rows of ISO weeks, one
   column per day, newest save at the top of its day. The Senapso card sits in
   last week's Thursday column. One year at a time; the jump menu switches.
   Design: "Time grid – option 2" v23 (docs/plans/time-grid.md once merged).

   Speed: layout is plain arithmetic over the year's items (no DOM). Only the
   cards in view get DOM nodes (spatial hash, pooled); when columns get small
   or too many cards are in view, days paint as colour blocks on one canvas.
   Screen-space text (labels, pills, the Senapso title) sits on its own layer so
   it stays crisp at any zoom.

   Reads the library through window.SenapsoApp (app.js). Opening an item still
   uses the side panel; the full view comes in chunk 2. */
(function () {
  'use strict';

  const OLD = new URLSearchParams(location.search).get('grid') === 'old' || localStorage.getItem('senapso.oldGrid') === '1';
  if (OLD) return;

  const DAY = 864e5, COL = 200, GAP = 16, ROWGAP = 240, PHH = 150, CELL = 800, WEEK_GAP = 48;
  const PAINT_COL = 36;        // a column narrower than this on screen: paint colour blocks
  const DOM_CAP = 450;         // more cards than this in view: paint
  const RM = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
  const MON3 = MONTHS.map(m => m.slice(0, 3)), DAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
  const TAGS = ['Explore', 'Stellate', 'Connect the dots', 'Think in constellations', 'See the pattern, not the pile', 'Collect to connect', 'Saved, not forgotten'];
  const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const A = () => window.SenapsoApp || {};

  let App = null;
  const html = document.documentElement;

  // ---------- dates ----------
  function isoWeekYear(d) {
    const t = new Date(Date.UTC(d.getFullYear(), d.getMonth(), d.getDate())), n = t.getUTCDay() || 7;
    t.setUTCDate(t.getUTCDate() + 4 - n);
    const y = t.getUTCFullYear(), y0 = new Date(Date.UTC(y, 0, 1));
    return [y, Math.ceil(((t - y0) / DAY + 1) / 7)];
  }
  function mondayOf(y, w) { const j4 = new Date(y, 0, 4), dow = j4.getDay() || 7; const m = new Date(y, 0, 4 - dow + 1); m.setDate(m.getDate() + (w - 1) * 7); return m; }
  const weeksIn = y => isoWeekYear(new Date(y, 11, 28))[1];
  const dayKey = d => d.getFullYear() * 10000 + d.getMonth() * 100 + d.getDate();
  const today = () => new Date();
  const homeWeek = () => { const d = today(); d.setDate(d.getDate() - 7); return isoWeekYear(d); };   // last week: [year, week]
  const part = d => d.getDate() <= 10 ? 'early' : d.getDate() <= 20 ? 'mid' : 'late';

  // ---------- state ----------
  let sugg = null;
  let root, stage, world, ov, ink, ictx, topEl, navEl, trEl, xmenu, label, ph, menu, subPill, subPh;
  let active = false, YEAR = null, VW = 0, VH = 0, VX = 0, VY = 0;
  let L = null;                 // what the stage shows: the year's calendar, or the Constellation canvas
  let Lcal = null;              // the year's calendar layout (kept while Constellation shows)
  let VIEW = 'cal';             // how the stage arranges saves: 'cal' Time | 'kind' Kind | 'con' Free
  // One Canvas (Arjun, Dec 1 2026): Show = All or a saved view (a canvas: the saves added
  // to it); Arrange = Time, Kind or Free (the canvas's own layout, groups and lines).
  const SHOW_KEY = 'senapso.canvas.show', ARR_KEY = 'senapso.canvas.arrange';
  let SHOW = localStorage.getItem(SHOW_KEY) || 'all';
  let ARR = localStorage.getItem(ARR_KEY) || '';
  let SHOWSET = null;           // slugs of the saved view on show, null = All
  let CON = null;               // the canvas Constellation shows: { id, name, pos: Map slug → [x, y], groups, edited, off }
  let GHOSTS = new Map();       // Constellation while searching: matches not on the canvas, slug → [x, y]
  const cam = { x: 0, y: 0, s: 1 };
  let zoomed = null;            // what is open: { i: -1 } = the Senapso card, { i, slug } = a save; .full = full view
  let matchSet = null;          // slugs that pass search + filters, null = everything
  let hovered = null, tagI = 0;

  // ---------- layout ----------
  function hOf(it) {
    const w = it.image_width, h = it.image_height;
    const r = w && h ? h / w : it.has_image ? 630 / 1200 : 1;
    return Math.round(COL * Math.max(.55, Math.min(1.5, r)));
  }
  // Spacing (Arjun, Dec 1 2026, same on every app and size): one 20 gutter from the
  // sides, above the bottom bar and above the top toolbar. measure() refreshes these.
  let INSET = 20, TOP = 20;
  const R = 12, BAR_H = 44;   // corner radius of a filled save; the toolbar's pill height
  function frameGaps() {
    const g = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--gutter')) || 20;
    INSET = g; TOP = g;
  }
  function botGap() {
    const bar = document.querySelector('.bottom-bar');
    if (!bar) return 64;
    const r = bar.getBoundingClientRect();
    return Math.max(INSET, VY + VH - r.top + INSET);
  }
  function itemsOfYear(y) {
    const out = [];
    for (const it of App.items()) {
      if (!it.added_at || (SHOWSET && !SHOWSET.has(it.slug))) continue;
      const d = new Date(it.added_at);
      if (isNaN(d)) continue;
      if (isoWeekYear(d)[0] !== y) continue;
      out.push({ it, d });
    }
    return out;
  }
  // A saved view's years (ISO week years, newest first), or null for All.
  function viewYears() {
    if (!SHOWSET) return null;
    const ys = new Set();
    for (const it of App.items()) { if (!it.added_at || !SHOWSET.has(it.slug)) continue; const d = new Date(it.added_at); if (!isNaN(d)) ys.add(isoWeekYear(d)[0]); }
    return ys.size ? [...ys].sort((a, b) => b - a) : null;
  }
  // The year under the camera: in a saved view, the row nearest the middle of the screen.
  function yearInView() {
    if (!L || !L.rows) return YEAR;
    let best = L.rows[0], bd = Infinity;
    for (const r of L.rows) { const d = Math.max(0, r.top - cam.y, cam.y - r.bot); if (d < bd) { bd = d; best = r; } }
    return best.year;
  }
  function yearsWithItems() {   // calendar months, newest first; each remembers its newest save
    const m = new Map();
    for (const it of App.items()) {
      if (!it.added_at || (SHOWSET && !SHOWSET.has(it.slug))) continue; const d = new Date(it.added_at); if (isNaN(d)) continue;
      const k = d.getFullYear() * 100 + d.getMonth();
      const g = m.get(k); if (g) { g.n++; if (d > g.d) { g.d = d; g.slug = it.slug; } } else m.set(k, { y: d.getFullYear(), m: d.getMonth(), n: 1, d, slug: it.slug });
    }
    return [...m.values()].sort((a, b) => (b.y * 100 + b.m) - (a.y * 100 + a.m));
  }
  function layout() {
    const [hy, pw] = homeWeek(), isHome = YEAR === hy, now = today();
    const fw = VW - 2 * INSET, fh = VH - (TOP + BAR_H + INSET) - botGap();   // the Senapso card's shape: the box it fills
    const HW = COL, HH = HW * Math.max(.3, fh / Math.max(1, fw));   // not rounded: it fills its box exactly
    const stackH = list => list.reduce((s, e) => s + hOf(e.it), 0) + GAP * (list.length - 1);
    // One row for the whole year (Arjun, Dec 1 2026): days run left to right, oldest to
    // newest. Only days with saves get a column; empty days and weeks take no room.
    // The Senapso day (this week's Thursday) keeps its column.
    // A saved view shows every year that holds its saves, one row each, newest on top
    // (Arjun, Dec 2 2026); All shows the year on show.
    const multi = viewYears();
    const years = multi || [YEAR];
    let sc = null;
    let rows = years.map(y => ({ year: y, cols: [], weeks: [], x: 0, cur: null }));
    const closeWeek = R => { const k = R.cur; if (!k) return; const sun = new Date(k.mon); sun.setDate(k.mon.getDate() + 6); R.weeks.push({ w: k.w, mon: k.mon, sun, x0: k.x0, x1: R.x - GAP, c0: k.c0, c1: R.cols.length }); R.x += WEEK_GAP - GAP; R.cur = null; };
    for (const R of rows) {
     const Y = R.year, byDay = new Map();
     for (const e of itemsOfYear(Y)) { const k = dayKey(e.d); let l = byDay.get(k); if (!l) byDay.set(k, l = []); l.push(e); }
     for (const l of byDay.values()) l.sort((a, b) => b.d - a.d);
     for (let w = 1, n = weeksIn(Y); w <= n; w++) {
      const mon = mondayOf(Y, w);
      for (let d = 0; d < 7; d++) {
        const day = new Date(mon); day.setDate(mon.getDate() + d);
        const list = byDay.get(dayKey(day)) || null, home = !multi && isHome && w === pw && d === 3;   // a saved view shows only its saves
        if (!list && !home) continue;
        if (R.cur && R.cur.w !== w) closeWeek(R);
        if (!R.cur) R.cur = { w, mon, x0: R.x, c0: R.cols.length };
        const prev = R.cols.length > R.cur.c0 ? R.cols[R.cols.length - 1] : null;
        if (prev && prev.day.getMonth() !== day.getMonth()) R.x += WEEK_GAP - GAP;   // a new month mid-week: room for both months' boxes
        const c = { x: R.x, w: COL, day, list, n: list ? list.length : 0, h: list ? stackH(list) : 0 };
        if (home) { c.senapso = true; sc = c; R.home = true; }
        R.cols.push(c); R.x += COL + GAP;
      }
     }
    }
    rows.forEach(R => { closeWeek(R); R.width = Math.max(0, R.x - WEEK_GAP); });
    rows = rows.filter(r => r.cols.length);
    if (!rows.length) rows = [{ year: YEAR, cols: [], weeks: [], width: 0 }];
    const rc = sc ? rows.findIndex(r => r.home) : multi ? 0 : Math.floor((rows.length - 1) / 2);
    // A saved view's years start at the same left edge, so they read as a timeline.
    const wMax = Math.max(...rows.map(r => r.width));
    rows.forEach((row, r) => { const dx = r === rc && sc ? -(sc.x + sc.w / 2) : multi ? -wMax / 2 : -row.width / 2; row.cols.forEach(c => c.x += dx); row.weeks.forEach(w => { w.x0 += dx; w.x1 += dx; }); });
    // vertical: each column centred on its row's line; a row is as tall as its busiest day
    rows.forEach(row => {
      row.up = 0; row.down = 0;
      row.cols.forEach(c => {
        if (c.senapso) {
          const half = c.list ? Math.ceil(c.list.length / 2) : 0;
          c.above = c.list ? c.list.slice(0, half) : []; c.below = c.list ? c.list.slice(half) : [];
          c.ha = c.above.length ? stackH(c.above) + GAP : 0; c.hb = c.below.length ? stackH(c.below) + GAP : 0;
          c.up = HH / 2 + c.ha; c.down = HH / 2 + c.hb;
        } else { c.up = c.h / 2; c.down = c.h / 2; }
        row.up = Math.max(row.up, c.up); row.down = Math.max(row.down, c.down);
      });
    });
    rows[rc].y = 0;
    const rg = multi ? ROWGAP * 2.5 : ROWGAP;   // years far enough apart for their month names when zoomed out
    for (let r = rc - 1; r >= 0; r--) rows[r].y = rows[r + 1].y - rows[r + 1].up - rg - rows[r].down;
    for (let r = rc + 1; r < rows.length; r++) rows[r].y = rows[r - 1].y + rows[r - 1].down + rg + rows[r].up;

    const cards = [], groups = [];
    let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
    const put = (list, x, y) => { for (const e of list) { const h = hOf(e.it); cards.push({ it: e.it, d: e.d, x, y, w: COL, h }); y += h + GAP; } };
    rows.forEach(row => {
      row.cols.forEach(c => {
        c.top = row.y - c.up; c.bot = row.y + c.down;
        if (c.senapso) { put(c.above, c.x, c.top); put(c.below, c.x, row.y + HH / 2 + GAP); }
        else if (c.list) put(c.list, c.x, c.top);
        groups.push({ k: 'day', x: c.x, w: c.w, top: c.top, bot: c.bot, t: `${DAYS[c.day.getDay()]} ${c.day.getDate()}` + (c.list ? ` · ${c.n}` : '') });
        minX = Math.min(minX, c.x); maxX = Math.max(maxX, c.x + c.w); minY = Math.min(minY, c.top); maxY = Math.max(maxY, c.bot);
      });
      row.weeks.forEach(wk => {
        const cs = row.cols.slice(wk.c0, wk.c1), top = Math.min(...cs.map(c => c.top)), bot = Math.max(...cs.map(c => c.bot));
        const m0 = MON3[wk.mon.getMonth()], m1 = MON3[wk.sun.getMonth()];
        const range = m0 === m1 ? `${m0} ${wk.mon.getDate()}–${wk.sun.getDate()}` : `${m0} ${wk.mon.getDate()} – ${m1} ${wk.sun.getDate()}`;
        groups.push({ k: 'wk', x: wk.x0, w: wk.x1 - wk.x0, top, bot, t: `${range} • Week ${wk.w}` });
      });
      let run = null;
      const close = () => { if (run && run.any) groups.push({ k: 'mo', x: run.x0, w: run.x1 - run.x0, top: run.top, bot: run.bot, t: MONTHS[run.m] + (multi ? ' ' + row.year : '') }); run = null; };
      row.cols.forEach(c => {
        const m = c.day.getMonth();
        if (!run || run.m !== m) { close(); run = { m, x0: c.x, x1: c.x + c.w, top: c.top, bot: c.bot, any: !!(c.list || c.senapso) }; }
        else { run.x1 = c.x + c.w; run.top = Math.min(run.top, c.top); run.bot = Math.max(run.bot, c.bot); run.any = run.any || !!(c.list || c.senapso); }
      });
      close();
    });
    // spatial hash over cards
    const hash = spatial(cards);
    const bySlug = new Map(cards.map((c, i) => [c.it.slug, i]));
    const hdr = world.querySelector('.tg-hdr');
    hdr.style.cssText = sc ? `left:${-HW / 2}px;top:${-HH / 2}px;width:${HW}px;height:${HH}px` : 'display:none';
    hdr.setAttribute('aria-label', `Senapso, ${App.items().length} saves`);
    L = { HW, HH, senapso: !!sc, cards, groups, hash, bySlug, bounds: { minX, maxX, minY, maxY }, count: App.items().length,
      rows: multi ? rows.map(r => ({ year: r.year, y: r.y, top: r.y - r.up, bot: r.y + r.down })) : null };
    Lcal = L;
    if (VIEW === 'con') L = conLayout();
    else if (VIEW === 'kind') L = kindLayout();
  }
  // ---------- Kind: one row of kinds, side by side ----------
  // Each kind is a box of columns, newest first: a column per month (split when a month
  // holds more than the box's height), the biggest kind on the left.
  const kindName = it => { const k = it.kind || (it.source_url ? 'website' : 'note'); return k === 'link' ? 'Website' : k === 'pdf' ? 'PDF' : k.charAt(0).toUpperCase() + k.slice(1); };
  function kindLayout() {
    const base = Lcal, by = new Map();
    for (const it of App.items()) {
      if (!it.added_at || (SHOWSET && !SHOWSET.has(it.slug))) continue;
      const d = new Date(it.added_at); if (isNaN(d)) continue;
      const k = kindName(it); let l = by.get(k); if (!l) by.set(k, l = []); l.push({ it, d });
    }
    const bands = [...by].map(([name, list]) => ({ name, list: list.sort((a, b) => b.d - a.d) })).sort((a, b) => b.list.length - a.list.length);
    const cards = [], groups = [];
    let x = 0, maxH = 0;
    bands.forEach(b => {
      const per = Math.max(3, Math.min(8, Math.round(Math.sqrt(b.list.length / 10))));
      b.x0 = x; let mo = null;
      const closeMo = () => { if (mo) groups.push({ k: 'wk', x: mo.x0, w: x - GAP - mo.x0, top: 0, bot: mo.h, t: `${MON3[mo.m]} ${mo.y} • ${mo.n}` }); };
      let col = null;
      b.list.forEach(e => {
        const m = e.d.getMonth(), y = e.d.getFullYear();
        if (!mo || mo.m !== m || mo.y !== y) { if (col) x += COL + GAP; closeMo(); if (mo) x += WEEK_GAP - GAP; mo = { m, y, x0: x, n: 0, h: 0 }; col = { x, y: 0, n: 0 }; }
        else if (col.n >= per) { x += COL + GAP; col = { x, y: 0, n: 0 }; }
        const h = hOf(e.it);
        cards.push({ it: e.it, d: e.d, x: col.x, y: col.y, w: COL, h, band: b });
        col.y += h + GAP; col.n++; mo.n++; mo.h = Math.max(mo.h, col.y - GAP); maxH = Math.max(maxH, col.y - GAP);
      });
      if (col) x += COL + GAP;
      closeMo();
      b.x1 = x - GAP; b.h = maxH;
      x += WEEK_GAP * 4;
    });
    bands.forEach(b => groups.push({ k: 'mo', x: b.x0, w: b.x1 - b.x0, top: 0, bot: Math.max(...groups.filter(g => g.k === 'wk' && g.x >= b.x0 && g.x < b.x1).map(g => g.bot), 0), t: `${b.name} • ${b.list.length}` }));
    // the row is centred on the stage, its top a little above the middle
    const W = Math.max(0, x - WEEK_GAP * 4), dx = -Math.round(W / 2), dy = -Math.round(Math.min(maxH, 900) / 2);
    cards.forEach(c => { c.x += dx; c.y += dy; });
    groups.forEach(g => { g.x += dx; g.top += dy; g.bot += dy; });
    bands.forEach(b => { b.x0 += dx; b.x1 += dx; });
    let minX = dx, maxX = dx + W, minY = dy, maxY = dy + maxH;
    if (!cards.length) { minX = -base.HW; maxX = base.HW; minY = -base.HH; maxY = base.HH; }
    const hdr = world.querySelector('.tg-hdr'); hdr.style.cssText = 'display:none';
    return { HW: base.HW, HH: base.HH, senapso: false, cards, groups, hash: spatial(cards), bySlug: new Map(cards.map((c, i) => [c.it.slug, i])),
      bounds: { minX, maxX, minY, maxY }, members: { minX, maxX, minY, maxY }, count: base.count, kind: true, bands };
  }
  function fitKind(instant, ms = 700) {
    const b = L.members, s = Math.max(minS(), Math.min(maxS(), VW * .9 / Math.max(1, Math.min(b.maxX - b.minX, 6 * (COL + GAP) * 4)), (VH - botGap() - 60) * .8 / Math.max(1, b.maxY - b.minY)));
    // start at the left end: the biggest kind, its newest saves
    const x = b.minX + (VW / 2 - INSET) / s - 40, y = (b.minY + b.maxY) / 2;
    if (instant) { stopGlide(); cam.x = x; cam.y = y; cam.s = s; apply(); } else flyTo(x, y, s, ms);
  }
  function spatial(cards) {
    const hash = new Map();
    cards.forEach((o, i) => {
      for (let gx = Math.floor(o.x / CELL); gx <= Math.floor((o.x + o.w) / CELL); gx++)
        for (let gy = Math.floor(o.y / CELL); gy <= Math.floor((o.y + o.h) / CELL); gy++) {
          const k = gx + ',' + gy; let a = hash.get(k); if (!a) hash.set(k, a = []); a.push(i);
        }
    });
    return hash;
  }
  function query(r) {
    const out = new Set();
    for (let gx = Math.floor(r.x0 / CELL); gx <= Math.floor(r.x1 / CELL); gx++)
      for (let gy = Math.floor(r.y0 / CELL); gy <= Math.floor(r.y1 / CELL); gy++) {
        const a = L.hash.get(gx + ',' + gy); if (!a) continue;
        for (const i of a) { const c = L.cards[i]; if (c.x < r.x1 && c.x + c.w > r.x0 && c.y < r.y1 && c.y + c.h > r.y0) out.add(i); }
      }
    return out;
  }
  const viewRect = (m = 0) => ({ x0: cam.x - (VW / 2 + m) / cam.s, x1: cam.x + (VW / 2 + m) / cam.s, y0: cam.y - (VH / 2 + m) / cam.s, y1: cam.y + (VH / 2 + m) / cam.s });
  const toScreen = (x, y) => [VW / 2 + (x - cam.x) * cam.s, VH / 2 + (y - cam.y) * cam.s];
  const hdrRect = () => ({ x: -L.HW / 2, y: -L.HH / 2, w: L.HW, h: L.HH });

  // ---------- DOM ----------
  function build() {
    root = document.createElement('div');
    root.id = 'tg';
    root.innerHTML = `
      <div id="tg-stage" aria-label="Your saves as a calendar: one column per day, weeks in rows" tabindex="-1"><div id="tg-world"><div class="tg-hdr" data-hdr="1" role="button" tabindex="0" aria-label="Senapso"></div></div></div>
      <canvas id="tg-ink" aria-hidden="true"></canvas><canvas id="tg-lines" aria-hidden="true"></canvas>
      <div id="tg-ov"><div class="tg-oh" role="img" aria-label="Senapso"></div><div class="tg-ocnt"></div><div class="tg-otg">${TAGS[0]}</div><div class="tg-ot"></div><div class="tg-groups"></div><div class="tg-pills"></div><div class="tg-cgs"></div></div>
      <div id="tg-top"><button id="tg-back" class="tg-tb" type="button" aria-label="Back to all saves" title="Back (Esc)"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M15 5l-7 7 7 7"/></svg></button><button id="tg-label" type="button" aria-haspopup="menu" aria-expanded="false" title="Change view"><span class="ph"></span><svg viewBox="0 0 10 10" aria-hidden="true"><path d="M2 3.5l3 3 3-3" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/></svg></button><button id="tg-yr" type="button" aria-haspopup="menu" aria-expanded="false" hidden><span class="ph"></span><svg viewBox="0 0 10 10" aria-hidden="true"><path d="M2 3.5l3 3 3-3" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/></svg></button></div>
      <div id="tg-nav"><button id="tg-prev" class="tg-tb" type="button" aria-label="Older save" title="Older (←)"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M14.5 6l-6 6 6 6"/></svg></button><button id="tg-next" class="tg-tb" type="button" aria-label="Newer save" title="Newer (→)"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9.5 6l6 6-6 6"/></svg></button></div>
      <div id="tg-tr"><button id="tg-exp" type="button" aria-label="Export what the canvas shows" title="Export" aria-haspopup="menu" aria-expanded="false"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 14.5V3M8.5 6.5 12 3l3.5 3.5M8.5 9.5h-1A2.5 2.5 0 0 0 5 12v6.5A2.5 2.5 0 0 0 7.5 21h9a2.5 2.5 0 0 0 2.5-2.5V12a2.5 2.5 0 0 0-2.5-2.5h-1"/></svg></button></div>
      <div id="tg-xmenu" role="menu" aria-label="Export"></div>
      <div id="tg-menu" role="menu" aria-label="Go to a time"></div>
      <div id="tg-a11y" class="sr-only" aria-live="polite"></div>
      <nav id="tg-list" class="sr-only" aria-label="Saves in view, oldest first"><ul></ul></nav>`;
    const mc = document.querySelector('.main-content');
    mc.prepend(root);
    // full view: the search bar's place in the bottom bar holds what you can do with the save
    const bar = document.querySelector('.bottom-bar');
    if (bar && !bar.querySelector('#tg-acts')) {
      const ic = d => `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${d}</svg>`;
      const acts = document.createElement('div');
      acts.id = 'tg-acts'; acts.setAttribute('role', 'group'); acts.setAttribute('aria-label', 'This save');
      acts.innerHTML =
        `<a id="tg-aopen" href="#" target="_blank" rel="noopener">${ic("<path d='M14 5h5v5M19 5l-8 8M17 14v4a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1V8a1 1 0 0 1 1-1h4'/>")}<span>Open link</span></a>` +
        `<button id="tg-adet" type="button" aria-pressed="false">${ic("<circle cx='12' cy='12' r='8'/><path d='M12 11v5'/><circle cx='12' cy='8' r='.6' fill='currentColor'/>")}<span>Details</span></button>` +
        `<button id="tg-acan" type="button" aria-pressed="false">${ic("<circle cx='6' cy='17' r='2'/><circle cx='12' cy='6' r='2'/><circle cx='18' cy='16' r='2'/><path d='M7 15.2l4-7.4M13 7.8l4 6.4M8 17h8' stroke-dasharray='2 2.2'/>")}<span>Add to canvas</span></button>` +
        `<button id="tg-ashare" type="button">${ic("<path d='M12 4v11M8 8l4-4 4 4M6 13v5a1 1 0 0 0 1 1h10a1 1 0 0 0 1-1v-5'/>")}<span>Share</span></button>` +
        `<button id="tg-amore" type="button" aria-label="More actions" aria-haspopup="menu">${ic("<circle cx='6' cy='12' r='1.2' fill='currentColor'/><circle cx='12' cy='12' r='1.2' fill='currentColor'/><circle cx='18' cy='12' r='1.2' fill='currentColor'/>")}</button>`;
      const srch = bar.querySelector('.bar-search');
      if (srch) srch.after(acts); else bar.appendChild(acts);
    }
    // tag pills just above the search bar while it is focused (replaces the filter panel)
    sugg = document.createElement('div');
    sugg.id = 'tg-sugg'; sugg.setAttribute('role', 'listbox'); sugg.setAttribute('aria-label', 'Filter by tag');
    document.body.appendChild(sugg);
    stage = root.querySelector('#tg-stage'); world = root.querySelector('#tg-world'); ov = root.querySelector('#tg-ov');
    ink = root.querySelector('#tg-ink'); ictx = ink.getContext('2d');
    topEl = root.querySelector('#tg-top'); label = root.querySelector('#tg-label'); ph = label.querySelector('.ph'); menu = root.querySelector('#tg-menu');
    subPill = root.querySelector('#tg-yr'); subPh = subPill.querySelector('.ph');
    navEl = root.querySelector('#tg-nav');
    trEl = root.querySelector('#tg-tr'); xmenu = root.querySelector('#tg-xmenu');
    bindInput();
  }

  // ---------- render ----------
  const rendered = new Map();   // card index -> { el, pill }
  let groupEls = [], groupMode = '', painting = false;
  function renderGroups() {
    const box = ov.querySelector('.tg-groups');
    box.innerHTML = L.groups.map(g => `<div class="tg-og ${g.k}"><span>${esc(g.t)}</span>${g.k === 'day' ? '' : `<span class="lb">${esc(g.t)}</span>`}</div>`).join('');
    groupEls = [...box.children];
  }
  function clearCards() { rendered.forEach(r => { r.el.remove(); r.pill.remove(); }); rendered.clear(); }
  // Imageless cards: the grid card's neutral tile with its kind glyph
  const glyph = it => (A().glyphTileHTML ? A().glyphTileHTML(it) : `<span class="nm">${esc(it.title || it.domain || '')}</span>`);
  function cardEl(c, i) {
    const el = document.createElement('div');
    el.className = 'tg-card' + (c.ghost ? ' ghost' : ''); el.dataset.i = i; el.tabIndex = -1;
    el.style.cssText = `left:${c.x}px;top:${c.y}px;width:${c.w}px;height:${c.h}px`;
    if (zoomed && zoomed.i === i) { el.classList.add('zoomed'); el.style.height = trueH(c) + 'px'; }
    el.setAttribute('aria-label', c.it.title || c.it.domain || 'Save');
    if (c.it.has_image && c.it.image_path) {
      const img = document.createElement('img');
      img.alt = ''; img.decoding = 'async'; img.draggable = false;
      el.draggable = true;   // hold, then drag: the picture file goes along (dragOut)
      img.src = App.pic(zoomed && zoomed.i === i && shownImg.get(c.it.slug) ? shownImg.get(c.it.slug).path : c.it.image_path);
      img.onload = () => {
        const k = c.it.slug;
        if (A().needsBackdrop && A().needsBackdrop(img)) { img.classList.add('see-through'); backdrop.add(k); }
        // no stored size: the open picture takes its real shape once it loads
        if (!c.it.image_width && !natDim.has(k) && img.naturalWidth) { natDim.set(k, { w: img.naturalWidth, h: img.naturalHeight }); if (zoomed && zoomed.i === i && L.cards[i] === c) { setZoomEl(i, true); go(zoomed.full ? fullCam() : detailCam(), false, 300); } }
        if (bitmaps.has(k) || loading.has(k) || !window.createImageBitmap) return; loading.add(k); createImageBitmap(img, { resizeWidth: BM_W, resizeQuality: 'low' }).then(bm => keepBitmap(k, bm)).catch(() => {}).finally(() => loading.delete(k)); };
      img.onerror = () => { img.remove(); el.insertAdjacentHTML('beforeend', glyph(c.it)); };
      el.appendChild(img);
    } else el.innerHTML = glyph(c.it);
    // The grid card's URL pill, review badge and post badges, at screen size (drawOverlay)
    const pill = document.createElement('div');
    pill.className = 'tg-op'; pill.dataset.i = i; pill.innerHTML = A().cardChromeHTML ? A().cardChromeHTML(c.it) : '';
    ov.querySelector('.tg-pills').appendChild(pill);
    return { el, pill };
  }
  function render() {
    if (!L) return;
    const vr = viewRect(200), want = query(vr);
    painting = !(zoomed && zoomed.i >= 0) && (COL * cam.s < PAINT_COL || want.size > DOM_CAP);
    root.classList.toggle('painting', painting);
    if (painting) { clearCards(); paint(want); }
    else {
      ictx.clearRect(0, 0, ink.width, ink.height);
      rendered.forEach((r, i) => { if (!want.has(i)) { r.el.remove(); r.pill.remove(); rendered.delete(i); } });
      const frag = document.createDocumentFragment();
      want.forEach(i => { if (rendered.has(i)) return; const r = cardEl(L.cards[i], i); rendered.set(i, r); frag.appendChild(r.el); });
      world.appendChild(frag);
      rendered.forEach((r, i) => r.el.classList.toggle('miss', !!matchSet && !matchSet.has(L.cards[i].it.slug)));
      paintSelected();
    }
  }
  /** Selected cards wear a ring (only cards on screen are touched). */
  function paintSelected() {
    const on = App.selecting && App.selecting();
    rendered.forEach((r, i) => r.el.classList.toggle('sel', !!on && App.isSelected(L.cards[i].it.slug)));
  }
  // Far out: each save paints as a tiny bitmap of its image (colour block until it loads)
  const bitmaps = new Map(), loading = new Set(), BM_CAP = 2500, BM_W = 96;
  const backdrop = new Set();   // saves whose picture is light and see-through (needsBackdrop)
  const BACKDROP = '#1d1d1f';
  let loadQ = [], inflight = 0, paintSoon = null;
  function wantBitmap(it) {
    if (!it.has_image || !it.image_path || bitmaps.has(it.slug) || loading.has(it.slug) || !window.createImageBitmap) return;
    loading.add(it.slug); loadQ.push(it); pump();
  }
  function keepBitmap(k, bm) {
    bitmaps.set(k, bm);
    if (A().needsBackdrop && A().needsBackdrop(bm)) backdrop.add(k);
    if (bitmaps.size > BM_CAP) { const o = bitmaps.keys().next().value, b = bitmaps.get(o); bitmaps.delete(o); if (b && b.close) b.close(); }
    if (painting && !paintSoon) paintSoon = setTimeout(() => { paintSoon = null; if (painting) render(); }, 120);
  }
  function pump() {
    while (inflight < 10 && loadQ.length) {
      const it = loadQ.pop(); inflight++;
      App.picFile(it.image_path).then(b => b || Promise.reject(404))
        .then(b => farBitmap(it.image_path, b))
        .then(bm => keepBitmap(it.slug, bm))
        .catch(() => { bitmaps.set(it.slug, null); })
        .finally(() => { inflight--; loading.delete(it.slug); pump(); });
    }
  }
  // Far-zoom pictures kept between visits (Cache Storage, like the Apple apps' thumbs-64 on
  // disk): one small WebP a picture, named by its path, size, date and width, so a changed
  // file gets a new name. The next visit reads a few KB instead of decoding the whole
  // picture again (Dec 11 2026). Without Cache Storage it decodes the file as before.
  const THUMBS = 'senapso-thumbs-v1';
  let thumbsOpen = null;
  const thumbs = () => thumbsOpen || (thumbsOpen = (window.caches ? caches.open(THUMBS) : Promise.reject(0)).catch(() => null));
  const thumbKey = (path, b) => `/__thumb/${BM_W}/${b.size}/${b.lastModified || 0}/${encodeURIComponent(path)}`;
  async function farBitmap(path, b) {
    const cache = b.lastModified ? await thumbs() : null;   // a picture not in a file yet: not kept
    const key = cache && thumbKey(path, b);
    if (cache) {
      const hit = await cache.match(key).catch(() => null);
      if (hit) { try { return await createImageBitmap(await hit.blob()); } catch { /* unreadable: made again */ } }
    }
    const bm = await createImageBitmap(b.type === 'image/svg+xml' ? await svgImage(b) : b, { resizeWidth: BM_W, resizeQuality: 'low' });
    if (cache && window.OffscreenCanvas) {
      try {
        const oc = new OffscreenCanvas(bm.width, bm.height);
        oc.getContext('2d').drawImage(bm, 0, 0);
        const small = await oc.convertToBlob({ type: 'image/webp', quality: 0.9 });
        cache.put(key, new Response(small, { headers: { 'Content-Type': small.type } })).catch(() => {});
      } catch { /* not kept: made again next visit */ }
    }
    return bm;
  }
  // createImageBitmap can't read an SVG file: it reads the <img> the SVG draws into.
  function svgImage(blob) {
    return new Promise((ok, no) => {
      const u = URL.createObjectURL(blob), im = new Image();
      im.onload = () => { URL.revokeObjectURL(u); ok(im); };
      im.onerror = () => { URL.revokeObjectURL(u); no(415); };
      im.src = u;
    });
  }
  function paint(want) {
    const dpr = devicePixelRatio || 1;
    ictx.setTransform(dpr, 0, 0, dpr, 0, 0); ictx.clearRect(0, 0, VW, VH);
    const css = getComputedStyle(root), card = css.getPropertyValue('--tg-card').trim() || '#222';
    loadQ.forEach(it => loading.delete(it.slug)); loadQ = [];   // only what is in view now
    for (const i of want) {
      const c = L.cards[i], [x, y] = toScreen(c.x, c.y), w = Math.max(1, c.w * cam.s), h = Math.max(1, c.h * cam.s - .5);
      if (x > VW || y > VH || x + w < 0 || y + h < 0) continue;
      ictx.globalAlpha = matchSet && !matchSet.has(c.it.slug) ? .12 : 1;
      const bm = bitmaps.get(c.it.slug);
      if (bm) {   // cover-crop the bitmap into the card
        if (backdrop.has(c.it.slug)) { ictx.fillStyle = BACKDROP; ictx.fillRect(x, y, w, h); }
        const r = Math.max(w / bm.width, h / bm.height), sw = w / r, sh = h / r;
        ictx.drawImage(bm, (bm.width - sw) / 2, (bm.height - sh) / 2, sw, sh, x, y, w, h);
      } else {
        ictx.fillStyle = card; ictx.fillRect(x, y, w, h);
        if (bm === undefined) wantBitmap(c.it);
      }
    }
    ictx.globalAlpha = 1;
  }

  let rafId = null, movingT;
  function apply() {
    world.style.transform = `translate(${VW / 2 - cam.x * cam.s}px,${VH / 2 - cam.y * cam.s}px) scale(${cam.s})`;
    world.style.setProperty('--tg-inv', 1 / cam.s);   // the glyph on imageless cards keeps its grid size
    world.classList.add('moving'); clearTimeout(movingT); movingT = setTimeout(() => world.classList.remove('moving'), 180);
    if (!rafId) rafId = requestAnimationFrame(() => { rafId = null; render(); drawOverlay(); scheduleLabel(); });
  }
  function drawOverlay() {
    drawGroups();
    // Senapso title + tagline, at screen size
    const oh = ov.querySelector('.tg-oh'), otg = ov.querySelector('.tg-otg'), ocnt = ov.querySelector('.tg-ocnt');
    if (L.senapso) {
      const [hx, hy] = toScreen(-L.HW / 2, -L.HH / 2), hs = cam.s;
      const onH = hx < VW && hx + L.HW * hs > 0 && hy < VH && hy + L.HH * hs > 0 && L.HW * hs >= 24;
      oh.style.display = onH ? '' : 'none';
      // Layout from Figma "Senapso Card" (135:93 / 135:108, Arjun Dec 14 2026): a 378 x 666
      // card with 20 padding, the count top-left and the tagline top-right in Karst 16, the
      // dotted wordmark across the bottom at the full inner width. In card units (200 across
      // its longer side): padding 6, text 4.8. Count and tagline show once they are 11 px
      // (Claude assumed: the old never-under-11 rule). No count until every save is in.
      const u = hs * Math.max(1, L.HH / L.HW), pad = 6 * u, ww = L.HW * hs - 2 * pad;
      if (onH) {
        oh.style.width = ww + 'px'; oh.style.height = (ww * 49.28 / 338) + 'px';
        oh.style.transform = `translate(${hx + pad}px,${hy + L.HH * hs - pad}px) translateY(-100%)`;
      }
      const txtOn = onH && 4.8 * u >= 11;
      otg.style.display = txtOn ? '' : 'none';
      const n = A().loading && A().loading() ? '' : L.count;
      ocnt.style.display = txtOn && n !== '' ? '' : 'none';
      if (txtOn) {
        otg.style.fontSize = ocnt.style.fontSize = (4.8 * u) + 'px';
        otg.style.transform = `translate(${hx + L.HW * hs - pad}px,${hy + pad}px) translateX(-100%)`;
        ocnt.textContent = n; ocnt.style.transform = `translate(${hx + pad}px,${hy + pad}px)`;
      }
    } else { oh.style.display = 'none'; otg.style.display = 'none'; ocnt.style.display = 'none'; }
    // domain pills on cards wide enough to hold one
    const zi = zoomed && zoomed.i >= 0 ? zoomed.i : null;
    rendered.forEach((r, i) => {
      const c = L.cards[i], isZ = i === zi;
      const [x0, y0] = toScreen(c.x, c.y), w = c.w * cam.s, h = (isZ ? trueH(c) : c.h) * cam.s;
      // while something is open only its own pill shows, and none in the full view
      const vis = !painting && (zoomed ? isZ && !zoomed.full : true) && w >= 120 && x0 < VW && x0 + w > 0 && y0 < VH && y0 + h > 0 && r.pill.firstChild;
      if (!vis) { if (r.pill.style.display !== 'none') r.pill.style.display = 'none'; return; }
      r.pill.style.display = '';
      r.pill.classList.toggle('filled', isZ);
      r.pill.style.transform = `translate(${x0}px,${y0}px)`; r.pill.style.width = w + 'px'; r.pill.style.height = h + 'px';
      r.pill.classList.toggle('hov', i === hovered);
    });
    const ot = ov.querySelector('.tg-ot');
    if (hovered != null && rendered.has(hovered) && !drag && !painting && !zoomed) {
      const c = L.cards[hovered], [x0, y0] = toScreen(c.x, c.y), w = c.w * cam.s, h = c.h * cam.s;
      const kl = A().kindLine ? A().kindLine(c.it) : '';
      ot.innerHTML = esc(c.it.title || '') + (kl ? `<span class="card-kind-line">${esc(kl)}</span>` : ''); ot.style.width = Math.max(0, w - 24) + 'px'; ot.style.maxHeight = Math.max(0, h - 52) + 'px';
      ot.style.transform = `translate(${x0 + 12}px,${y0 + 12}px)`; ot.classList.toggle('on', w >= 140 && h - 52 >= 36);   // too small: only the URL pill
    } else ot.classList.remove('on');
    drawCon();
  }
  // The box saves fill (no line drawn since Nov 30): one gutter from the sides and above
  // the bar. The detail view's box starts below the top toolbar, the same gutter under it.
  function frameBox() { return { l: INSET, t: zoomed ? TOP + BAR_H + INSET : TOP, r: VW - INSET, b: VH - botGap() }; }
  function drawGroups() {
    const weeks = VW / ((7 * COL + 7 * GAP) * cam.s);
    const mode = weeks <= 1.15 ? 'day' : weeks <= 4.6 ? 'wk' : 'mo';
    if (mode !== groupMode) { groupMode = mode; root.dataset.labels = mode; }
    const F = frameBox();
    for (let i = 0; i < L.groups.length; i++) {
      const g = L.groups[i], el = groupEls[i];
      const on = !zoomed && (g.k === mode || (mode === 'day' && g.k === 'wk'));
      let vis = false, x, y0, y1, w;
      if (on) {
        [x, y0] = toScreen(g.x, g.top); y1 = toScreen(g.x, g.bot)[1]; w = g.w * cam.s;
        // the day's label line sits 8 above its first save
        if (g.k === 'day') { y0 -= 8; y1 = y0; } else { const px = Math.max(1, Math.min(8, WEEK_GAP * cam.s / 2 - 1)); y0 -= mode === 'day' ? 26 : 10; y1 += 10; x -= px; w += 2 * px; }   // clear of its saves (8, less only when the gap to the next group is smaller), never over its neighbour
        vis = x < VW && x + w > 0 && y0 - 20 < VH && y1 > 0;
      }
      if (!vis) { if (el.style.display !== 'none') el.style.display = 'none'; continue; }
      el.style.display = ''; el.style.width = w + 'px'; el.style.height = (y1 - y0) + 'px'; el.style.transform = `translate(${x}px,${y0}px)`;
      // a week or month shows its label and rounded box only while at least half of it is inside the frame (each way)
      if (g.k !== 'day') {
        const fx = (Math.min(x + w, F.r) - Math.max(x, F.l)) / w, fy = (Math.min(y1, F.b) - Math.max(y0, F.t)) / Math.max(1, y1 - y0);
        if (fx < .5 || fy < .5) { el.style.display = 'none'; continue; }
        el.classList.add('boxed');
      }
      const lv = w >= 44 ? '' : 'hidden', st = el.children[0], sb = el.children[1];
      if (!sb) { st.style.visibility = lv; continue; }
      const topIn = y0 - 18 >= F.t && y0 <= F.b, botIn = y1 >= F.t && y1 + 18 <= F.b;
      st.style.visibility = lv || (topIn ? '' : 'hidden'); sb.style.visibility = lv || (!topIn && botIn ? '' : 'hidden');
    }
  }
  // ---------- top toolbar ----------
  // Glass pills the bottom bar's height, one gutter from the top and the left;
  // the detail view's older / newer at the top right, on the same line.
  function placeFrame() {
    const dpr = devicePixelRatio || 1;
    ink.width = VW * dpr; ink.height = VH * dpr; ink.style.width = VW + 'px'; ink.style.height = VH + 'px';
    topEl.style.left = INSET + 'px'; topEl.style.top = TOP + 'px';
    navEl.style.right = INSET + 'px'; navEl.style.top = TOP + 'px';
    trEl.style.right = INSET + 'px'; trEl.style.top = TOP + 'px';
    xmenu.style.right = INSET + 'px'; xmenu.style.top = (TOP + BAR_H + 8) + 'px';
    menu.style.top = (TOP + BAR_H + 8) + 'px';
  }
  // Panning only re-reads the pills once the camera slows (Dec 2 2026: no accent flash;
  // the week and month labels on the canvas say where you are).
  let liveT;
  function live() { clearTimeout(liveT); liveT = setTimeout(scheduleLabel, 260); }

  // Cover (Arjun, Dec 2 2026): the home screen, the Senapso card filling the window over
  // All by time. Only Folders and the view pill, reading "Cover", show there.
  let cover = false;
  function setCover(on) {
    on = !!on && VIEW === 'cal' && SHOW === 'all';
    if (on === cover) return;
    cover = on; root.classList.toggle('cover', on);
    if (on) { closeMenu(); swapLabel('Cover', '', 'cover'); }
  }

  // ---------- New in your folders (a pill in the search tag row) ----------
  // What arrived in the folders, or was changed there by another app, agent or device, since
  // the last look (folders.js `news`). "New · N" filters the canvas to those saves; taking
  // the filter off marks them seen (app.js setNewsFilter). Apple twin: FolderNews.swift.
  const SEEN_KEY = 'senapso.news.seen';
  function newsIds() {
    const F = window.SenapsoFolders;
    if (!F || !F.news) return [];
    const since = +(localStorage.getItem(SEEN_KEY) || 0);
    return [...new Set(F.news(since).map(n => n.id))].filter(id => App.itemById(id));
  }
  function flyToNews(ids) {   // the newest of them, so the filter never lands on an empty stretch
    if (!L) return;
    let best = null;
    for (const id of ids) { const it = App.itemById(id), i = it && L.bySlug.get(it.slug), c = i != null && L.cards[i]; if (c && (!best || c.d > best.d)) best = c; }
    if (best) flyTo(best.x + best.w / 2, best.y + best.h / 2, outS(best), 640, () => glow(best));
  }
  const ARR_NAME = { time: 'Time', kind: 'Kind', free: 'Free' };
  let shown = '', subShown = '', pending = null, pendT = 0, labelRAF = null;
  function scheduleLabel() { if (labelRAF || zoomed) return; labelRAF = requestAnimationFrame(() => { labelRAF = null; updateLabel(); }); }
  // The view pill names the view and how it is arranged ("All · Time", "Aampe · Free"),
  // or "Cover". The pill after it shows only when the arrangement needs one: the year
  // in Time, the kind in view in Kind.
  function updateLabel(force) {
    if (zoomed || !L) return;
    let main, week = '';
    if (VIEW === 'con') { main = CON.name; week = 'Free' + (CON.edited && !CON.id ? ' · not saved' : ''); }
    else { main = showName(); week = ARR_NAME[arr()]; }
    let sub = '';
    if (VIEW === 'cal') sub = String(yearInView());
    else if (VIEW === 'kind') { const bd = (L.bands || []).find(b => cam.x >= b.x0 - WEEK_GAP * 2 && cam.x <= b.x1 + WEEK_GAP * 2) || (L.bands || [])[0]; sub = bd ? bd.name : ''; }
    subPill.hidden = !sub;
    if (sub !== subShown) { subShown = sub; subPh.textContent = sub; subPill.title = VIEW === 'kind' ? 'Go to a kind' : 'Go to a time'; }
    const key = main + '|' + week;
    if (key === shown) { pending = null; return; }
    if (!force && shown && !shown.startsWith('z') && shown !== 'cover') {
      if (pending !== key) { pending = key; pendT = performance.now(); setTimeout(scheduleLabel, 260); return; }
      if (performance.now() - pendT < 250) { setTimeout(scheduleLabel, 60); return; }
    }
    pending = null; swapLabel(main, week, key);
  }
  function swapLabel(main, week, key) {
    shown = key || main;
    const h = esc(main) + (week ? ' <span class="w">· ' + esc(week) + '</span>' : '');
    if (RM || !ph.innerHTML) { ph.innerHTML = h; return; }
    ph.classList.add('out');
    setTimeout(() => { ph.innerHTML = h; ph.classList.remove('out'); ph.classList.add('in'); void ph.offsetWidth; ph.classList.remove('in'); }, 140);
  }

  // ---------- camera ----------
  const zoomS = () => VW / COL;
  const outS = r => (VW < 600 ? .3 * VW / r.w : .3 * VH / r.h);
  // one row per year (Dec 1 2026): zooming all the way out fits the whole row, down to 1.5px columns
  const minS = () => { const b = L.bounds, fit = VW * .94 / (b.maxX - b.minX); return Math.max(Math.min(5, Math.max(1.5, fit * COL)) / COL, Math.min((VW < 600 ? 56 : 80) / COL, fit)); };
  const maxS = () => zoomS() * 1.05;
  let anim = null;
  function flyTo(x, y, s, ms = 520, done) {
    stopGlide(); cancelAnimationFrame(anim);
    if (RM) ms = 1;
    const a = { ...cam }, t0 = performance.now(), ease = t => t < .5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
    const step = now => {
      const t = Math.min(1, (now - t0) / ms), k = ease(t);
      // Zoom on a straight line: the point that ends at the screen centre travels there
      // in a straight line while the scale changes smoothly (no swing out and back).
      cam.s = Math.exp(Math.log(a.s) + (Math.log(s) - Math.log(a.s)) * k);
      cam.x = x - (1 - k) * (x - a.x) * a.s / cam.s; cam.y = y - (1 - k) * (y - a.y) * a.s / cam.s; apply();
      if (t < 1) anim = requestAnimationFrame(step); else { anim = null; cam.x = x; cam.y = y; cam.s = s; apply(); done && done(); settle(); }
    };
    anim = requestAnimationFrame(step);
  }
  // ---------- detail view and full view (Arjun, Dec 2 2026) ----------
  // The Senapso card and every save open the same way. Detail view: the whole picture
  // (or the Senapso card) fits the box between the top toolbar and the bottom bar, its
  // own shape, no box around it; the other saves fade out. Full view: zoom in from
  // there and it fits the whole window with every bar hidden; zoom and pan freely.
  // Zooming out past the fit pulls back with friction; let go past the line and the
  // detail view comes back (a haptic tap where the device has one).
  const FULL_MAX = 8, FULL_EXIT = .75;   // full view zooms to 8x its fit; let go under 75% of it to leave
  const detailBox = () => ({ l: INSET, t: TOP + BAR_H + INSET, r: VW - INSET, b: VH - botGap() });
  function zRect() {   // what is open, in world units: the Senapso card, or a save at its picture's shape
    if (!zoomed) return null;
    if (zoomed.i < 0) return hdrRect();
    const c = L.cards[zoomed.i]; return { x: c.x, y: c.y, w: c.w, h: trueH(c) };
  }
  function fitCam(r, B) {
    const s = Math.min((B.r - B.l) / r.w, (B.b - B.t) / r.h);
    return { s, x: r.x + r.w / 2 - ((B.l + B.r) / 2 - VW / 2) / s, y: r.y + r.h / 2 - ((B.t + B.b) / 2 - VH / 2) / s };
  }
  const detailCam = () => fitCam(zRect(), detailBox());
  const fullCam = () => fitCam(zRect(), { l: 0, t: 0, r: VW, b: VH });
  function go(t, instant, ms = 640, done) {
    if (instant || RM) { stopGlide(); cancelAnimationFrame(anim); anim = null; cam.x = t.x; cam.y = t.y; cam.s = t.s; apply(); done && done(); }
    else flyTo(t.x, t.y, t.s, ms, done);
  }
  const buzz = () => { try { if (navigator.vibrate) navigator.vibrate(10); } catch { /* no haptics here */ } };
  function setFull(on) {
    if (!zoomed) on = false;
    if (zoomed) { zoomed.full = on; zoomed.entering = false; }
    fz = null;
    root.classList.toggle('full', on); html.classList.toggle('tg-full', on);
    if (on) { closeMenu(); stopIdle(); } else poke();
  }
  function enterFull() { if (!zoomed || zoomed.full) return; setFull(true); go(fullCam(), false, 420, placeFileView); }
  function exitFull() { if (!zoomed || !zoomed.full) return; setFull(false); go(detailCam(), false, 420, placeFileView); }
  // A zoom in the full view (pinch, trackpad, ctrl-wheel). raw is the scale the fingers
  // ask for; under the fit it moves less and less (friction).
  let fz = null;   // the zoom under way: { armed } once it has passed the line out
  function fullZoom(sx, sy, raw) {
    const f = fullCam().s; let s;
    if (zoomed.entering) {   // still on the way in from the detail view: no friction yet
      if (raw >= f) zoomed.entering = false;
      s = Math.max(detailCam().s, Math.min(f * FULL_MAX, raw));
    } else {
      s = raw >= f ? Math.min(f * FULL_MAX, raw) : f * Math.max(.6, Math.pow(raw / f, .35));
      const armed = raw / f < FULL_EXIT;
      if (!fz) fz = { armed: false };
      if (armed !== fz.armed) { fz.armed = armed; if (armed) buzz(); }
    }
    const wx = cam.x + (sx - VW / 2) / cam.s, wy = cam.y + (sy - VH / 2) / cam.s;
    cam.s = s; cam.x = wx - (sx - VW / 2) / s; cam.y = wy - (sy - VH / 2) / s; clampFull(); apply();
  }
  function endFullZoom() {   // fingers off: out to the detail view, or back to the fit
    if (!zoomed || !zoomed.full) return;
    const armed = fz && fz.armed, f = fullCam().s;
    fz = null;
    if (zoomed.entering) { zoomed.entering = false; if (cam.s <= detailCam().s * 1.02) { exitFull(); return; } go(fullCam(), false, 360); return; }
    if (armed) { exitFull(); return; }
    if (cam.s < f) go(fullCam(), false, 320);
  }
  function clampFull() {   // the picture stays in the window: centred while smaller, edges no further in than the window's
    const r = zRect(), w = VW / 2 / cam.s, h = VH / 2 / cam.s;
    cam.x = r.w * cam.s <= VW ? r.x + r.w / 2 : Math.max(r.x + w, Math.min(r.x + r.w - w, cam.x));
    cam.y = r.h * cam.s <= VH ? r.y + r.h / 2 : Math.max(r.y + h, Math.min(r.y + r.h - h, cam.y));
  }
  function refit() {   // the window or the details panel changed size
    if (!zoomed) return;
    go(zoomed.full ? fullCam() : detailCam(), true);
    placeFileView();
  }
  // The Senapso card opens like a save: it fits the detail view's box
  function fillSenapso(instant) {
    if (!L.senapso) return;
    if (zoomed && zoomed.i >= 0) leaveItem();
    zoomed = { i: -1 };
    root.classList.add('filled'); setFull(false); stopIdle(); setCover(true);
    go(detailCam(), instant);
  }
  function unfill() { if (!zoomed) return; if (zoomed.i >= 0) { leaveItem(); return; } setFull(false); zoomed = null; root.classList.remove('filled'); setCover(false); shown = ''; scheduleLabel(); }
  function zoomOutSenapso() { const r = hdrRect(); unfill(); flyTo(r.x + r.w / 2, r.y + r.h / 2, outS(r), 640); }

  // ---------- a save's detail view ----------
  const shownImg = new Map();   // slug → the picture the detail view shows { path, width, height }
  const natDim = new Map();     // slug → the cover's own size, read once it loads (saves with no stored size)
  const trueH = c => {
    const p = shownImg.get(c.it.slug), n = natDim.get(c.it.slug);
    const w = p ? p.width : c.it.image_width || (n && n.w), h = p ? p.height : c.it.image_height || (n && n.h);
    return c.it.has_image && w && h ? Math.round(c.w * h / w) : c.h;
  };
  function setZoomEl(i, on) {
    const r = rendered.get(i); if (!r) return; const c = L.cards[i];
    r.el.classList.toggle('zoomed', on); r.el.style.height = (on ? trueH(c) : c.h) + 'px';
    const img = r.el.querySelector('img'), p = shownImg.get(c.it.slug);
    if (img) img.src = App.pic(on && p ? p.path : c.it.image_path);
  }
  // ---------- PDFs and videos (Dec 6 2026): paged through or played in the detail view ----------
  // The file opens straight from the folder over the detail view's box (the whole window in
  // the full view): the browser's own PDF viewer, or a video player with its controls.
  let fileView = null;   // { slug, el, url }
  const F_ = () => window.SenapsoFolders;
  const isFileItem = it => !!(it && (it.kind === 'pdf' || it.kind === 'video') && F_() && F_().fileOf && F_().fileOf(it));
  function placeFileView() {
    if (!fileView) return;
    const B = zoomed && zoomed.full ? { l: 0, t: 0, r: VW, b: VH } : detailBox();
    Object.assign(fileView.el.style, { left: B.l + 'px', top: B.t + 'px', width: Math.max(0, B.r - B.l) + 'px', height: Math.max(0, B.b - B.t) + 'px' });
  }
  function hideFileView() {
    if (!fileView) return;
    const v = fileView.el.querySelector('video'); if (v) v.pause();
    fileView.el.remove(); if (fileView.url) URL.revokeObjectURL(fileView.url);
    fileView = null;
  }
  async function showFileView(it) {
    if (fileView && fileView.slug === it.slug) { placeFileView(); return; }
    hideFileView();
    if (!isFileItem(it)) return;
    const el = document.createElement('div');
    el.className = 'tg-file'; el.setAttribute('role', 'region'); el.setAttribute('aria-label', it.kind === 'pdf' ? 'PDF' : 'Video');
    el.innerHTML = '<div class="tg-file-note">Opening…</div>';
    const mine = fileView = { slug: it.slug, el, url: null };
    root.appendChild(el); placeFileView();
    let file = null; try { file = await F_().itemFile(it); } catch { file = null; }
    if (fileView !== mine) return;   // another save opened meanwhile
    if (!file) { el.innerHTML = '<div class="tg-file-note">This file isn’t in your folders anymore, or Senapso can’t open it here.</div>'; return; }
    const type = it.kind === 'pdf' ? 'application/pdf' : (file.type || 'video/mp4');
    const blob = file.type === type ? file : new Blob([file], { type });
    mine.url = URL.createObjectURL(blob);
    if (it.kind === 'pdf') {
      el.innerHTML = `<iframe title="${esc(it.title || 'PDF')}" src="${mine.url}"></iframe>`;
    } else {
      el.innerHTML = `<video controls playsinline preload="metadata" src="${mine.url}"></video>`;
      el.querySelector('video').addEventListener('error', () => { if (fileView === mine) el.innerHTML = '<div class="tg-file-note">This browser can’t play this video.</div>'; });
    }
  }
  function fillItem(i, instant, full) {
    const c = L && L.cards[i]; if (!c) return;
    const wasFull = zoomed && zoomed.i >= 0;
    if (zoomed && zoomed.i >= 0 && zoomed.i !== i) setZoomEl(zoomed.i, false);
    closeMenu(); hovered = null;
    if (!zoomed || zoomed.i !== i) shownImg.delete(c.it.slug);
    zoomed = { i, slug: c.it.slug };
    root.classList.add('filled', 'fc'); html.classList.add('tg-fc'); setFull(!!full);
    setZoomEl(i, true); itemTop(); writeURL(c.it.slug, !wasFull);
    if (App.openSlug && App.openSlug() && App.openSlug() !== c.it.slug) App.openItem(c.it.slug);   // the details panel follows
    syncActs();
    hideFileView();
    go(full ? fullCam() : detailCam(), instant, 640, () => { if (zoomed && zoomed.i === i) showFileView(c.it); });
  }
  // Detail view: the toolbar and the bottom bar hide after 4 s with no pointer movement,
  // touch or key (Arjun, Nov 30 2026); any of those brings them back.
  let idleT = null;
  function poke() {
    if (!zoomed || zoomed.i < 0) return;
    html.classList.remove('tg-idle'); clearTimeout(idleT);
    idleT = setTimeout(() => { if (zoomed && zoomed.i >= 0 && !menu.classList.contains('open')) html.classList.add('tg-idle'); }, 4000);
  }
  function stopIdle() { clearTimeout(idleT); html.classList.remove('tg-idle'); }
  function leaveItem() {   // back to the calendar, the camera where it is
    if (!zoomed || zoomed.i < 0) return;
    stopIdle(); hideFileView();
    setZoomEl(zoomed.i, false); setFull(false);
    zoomed = null; root.classList.remove('filled', 'fc'); html.classList.remove('tg-fc'); shown = '';
    if (App.openSlug && App.openSlug()) App.closeItem();
    writeURL(null);
  }
  function zoomOutItem() {
    if (!zoomed || zoomed.i < 0) return;
    const c = L.cards[zoomed.i]; leaveItem();
    flyTo(c.x + c.w / 2, c.y + c.h / 2, outS(c), 640, () => glow(c));
  }
  // ?item=<slug> while a save is open, so a link or Back returns to it (old ?panel= links too)
  let pendingURL = false;   // the linked save hasn't streamed in yet
  function writeURL(slug, push) {
    const p = new URLSearchParams(location.search), cur = p.get('item');
    if ((cur || null) === (slug || null)) return;
    if (slug) p.set('item', slug); else p.delete('item');
    const q = p.toString(), url = location.pathname + (q ? '?' + q : '') + location.hash;
    history[push ? 'pushState' : 'replaceState'](Object.assign({}, history.state, { item: slug || null }), '', url);
  }
  function openFromURL(instant) {
    const p = new URLSearchParams(location.search), slug = p.get('item') || p.get('panel');
    if (!slug) { if (zoomed && zoomed.i >= 0) leaveItem(); return false; }
    const it = App.item(slug); if (!it || !it.added_at) { pendingURL = true; return false; }
    pendingURL = false;
    const y = isoWeekYear(new Date(it.added_at))[0]; if (y !== YEAR) setYear(y);
    const i = L.bySlug.get(slug); if (i == null) return false;
    if (!zoomed || zoomed.i !== i) fillItem(i, instant);
    return true;
  }
  const shortTitle = t => { t = String(t || '').split(/\s[|•·–—]\s/)[0].trim(); return t.length > 44 ? t.slice(0, 42).replace(/\s+\S*$/, '') + '…' : t; };
  const fmtD = d => d.getDate() + ' ' + MONTHS[d.getMonth()] + (d.getFullYear() !== today().getFullYear() ? ' ' + d.getFullYear() : '');
  // detail view pill (Dec 2 2026): a shorter title and date, "2 Dec" or "2 Dec ’24"
  const pillTitle = t => { t = shortTitle(t); return t.length > 24 ? t.slice(0, 23).replace(/\s+\S*$/, '').replace(/[\s,.;:–—-]+$/, '') + '…' : t; };
  const pillDate = d => d.getDate() + ' ' + MON3[d.getMonth()] + (d.getFullYear() !== today().getFullYear() ? ' ’' + String(d.getFullYear()).slice(2) : '');
  function itemTop() {
    const c = L.cards[zoomed.i];
    swapLabel(pillTitle(c.it.title || c.it.domain || 'Save'), pillDate(c.d), 'z' + zoomed.i);
  }
  function syncActs() {
    if (!zoomed || zoomed.i < 0) return;
    const it = L.cards[zoomed.i].it, a = document.getElementById('tg-aopen');
    if (!a) return;
    a.href = it.source_url || '#'; a.style.display = it.source_url ? '' : 'none';
    const onC = VIEW === 'con' ? CON.pos.has(it.slug) : !!(window.SenapsoCanvas && window.SenapsoCanvas.has && window.SenapsoCanvas.has(it.slug));
    const ac = document.getElementById('tg-acan'); ac.querySelector('span').textContent = onC ? 'On canvas' : 'Add to canvas'; ac.setAttribute('aria-pressed', onC);
    document.getElementById('tg-adet').setAttribute('aria-pressed', !!(App.openSlug && App.openSlug() === it.slug));
    document.getElementById('tg-ashare').style.display = it.source_url ? '' : 'none';
  }
  // newest first, only saves that pass search + filters
  const itemOrder = () => L.cards.map((c, i) => i).filter(i => !matchSet || matchSet.has(L.cards[i].it.slug)).sort((a, b) => L.cards[b].d - L.cards[a].d);
  function stepItem(d) {   // +1 newer, -1 older
    if (!zoomed || zoomed.i < 0) return;
    const ord = itemOrder(), k = ord.indexOf(zoomed.i), j = ord[k - d];
    if (j == null) { App.toast && App.toast(d > 0 ? 'This is the newest save' : 'This is the oldest save this year'); return; }
    const f = !!zoomed.full; fillItem(j, f, f);   // the full view stays full
  }
  function openItemMenu() {   // same-day saves (Constellation: the saves nearest it on the canvas)
    const c = L.cards[zoomed.i], k = dayKey(c.d), tm = d => String(d.getHours()).padStart(2, '0') + ':' + String(d.getMinutes()).padStart(2, '0');
    const con = VIEW === 'con';
    const list = con ? [zoomed.i, ...L.cards.map((o, j) => j).filter(j => j !== zoomed.i && !L.cards[j].ghost).sort((a, b) => Math.hypot(L.cards[a].x - c.x, L.cards[a].y - c.y) - Math.hypot(L.cards[b].x - c.x, L.cards[b].y - c.y)).slice(0, 10)]
      : itemOrder().filter(j => dayKey(L.cards[j].d) === k);
    menu.innerHTML = `<div class="yr">${con ? 'Near it on this canvas' : 'Saved the same day'}</div>` + list.map(j => `<button type="button" role="menuitem" data-z="${j}"${j === zoomed.i ? ' aria-current="true"' : ''}>${esc(shortTitle(L.cards[j].it.title || L.cards[j].it.domain || 'Save'))}<span>${j === zoomed.i ? 'open' : con ? esc(L.cards[j].it.domain || '') : tm(L.cards[j].d)}</span></button>`).join('');
    placeMenu(label);
    const b = menu.querySelector('[aria-current]') || menu.querySelector('button'); if (b) b.focus({ preventScroll: true });
  }
  function bindActs() {
    root.querySelector('#tg-back').addEventListener('click', zoomOutItem);
    root.querySelector('#tg-prev').addEventListener('click', () => stepItem(-1));
    root.querySelector('#tg-next').addEventListener('click', () => stepItem(1));
    const cur = () => zoomed && zoomed.i >= 0 ? L.cards[zoomed.i].it : null;
    const on = (id, f) => { const el = document.getElementById(id); if (el) el.addEventListener('click', f); };
    on('tg-adet', () => { const it = cur(); if (!it) return; if (App.openSlug() === it.slug) App.closeItem(); else App.openItem(it.slug); setTimeout(syncActs, 0); });
    on('tg-acan', () => { const it = cur(); if (!it) return; if (VIEW === 'con') { toggleOnCon(it); setTimeout(syncActs, 0); return; } if (!window.SenapsoCanvas) return; if (!window.SenapsoCanvas.has(it.slug)) { window.SenapsoCanvas.addAuto(it.slug); App.toast && App.toast('Added to the canvas'); } setTimeout(syncActs, 0); });
    on('tg-ashare', async () => {
      const it = cur(); if (!it || !it.source_url) return;
      try { if (navigator.share) { await navigator.share({ title: it.title || '', url: it.source_url }); return; } } catch (e) { if (e && e.name === 'AbortError') return; }
      try { await navigator.clipboard.writeText(it.source_url); App.toast && App.toast('Link copied'); } catch { App.toast && App.toast(it.source_url); }
    });
    on('tg-amore', e => { const it = cur(); if (!it) return; const r = e.currentTarget.getBoundingClientRect(); App.openCardMenu(it.slug, r.left + r.width / 2, r.top, true); });
  }
  function zoomAt(sx, sy, ns) {
    // zooming in on an open save or the Senapso card goes to its full view; zooming out leaves it
    if (zoomed && !zoomed.full && ns > cam.s * 1.001) { setFull(true); zoomed.entering = true; }
    if (zoomed && zoomed.full) { fullZoom(sx, sy, ns); return; }
    unfill();
    ns = Math.max(minS(), Math.min(maxS(), ns));
    const wx = cam.x + (sx - VW / 2) / cam.s, wy = cam.y + (sy - VH / 2) / cam.s;
    cam.s = ns; cam.x = wx - (sx - VW / 2) / ns; cam.y = wy - (sy - VH / 2) / ns; clampCam(); apply();
  }
  function clampCam() { if (zoomed) { if (zoomed.full) clampFull(); return; } const b = L.bounds; cam.x = Math.max(b.minX, Math.min(b.maxX, cam.x)); cam.y = Math.max(b.minY, Math.min(b.maxY, cam.y)); }
  // Past an edge or a zoom limit, the canvas stretches (feel.js) while a finger still pulls,
  // then springs back. Not in the detail view: that has its own rules.
  const Feel = window.SenapsoFeel;
  function stretchTo(x, y) {   // x, y: where the centre would be with no edges
    const b = L.bounds;
    cam.x = Feel.clamp(x, b.minX, b.maxX, VW / cam.s); cam.y = Feel.clamp(y, b.minY, b.maxY, VH / cam.s);
  }
  function zoomStretch(sx, sy, ns) {   // zoomAt, but past the limits it stretches
    unfill();
    ns = Feel.scale(ns, minS(), maxS());
    const wx = cam.x + (sx - VW / 2) / cam.s, wy = cam.y + (sy - VH / 2) / cam.s;
    cam.s = ns; stretchTo(wx - (sx - VW / 2) / ns, wy - (sy - VH / 2) / ns); apply();
  }
  function pastLimit() { const b = L.bounds; return cam.x < b.minX || cam.x > b.maxX || cam.y < b.minY || cam.y > b.maxY || cam.s < minS() - 1e-6 || cam.s > maxS() + 1e-6; }
  function springBack(sx, sy) {   // true when it had to; sx, sy: the screen point zoom eases around
    if (zoomed || !pastLimit()) return false;
    if (sx == null) { sx = VW / 2; sy = VH / 2; }
    const s = Math.max(minS(), Math.min(maxS(), cam.s));
    const wx = cam.x + (sx - VW / 2) / cam.s, wy = cam.y + (sy - VH / 2) / cam.s, b = L.bounds;
    const x = Math.max(b.minX, Math.min(b.maxX, wx - (sx - VW / 2) / s)), y = Math.max(b.minY, Math.min(b.maxY, wy - (sy - VH / 2) / s));
    flyTo(x, y, s, Feel.springMs);
    return true;
  }
  let snapT;
  function snapFill(delay = 0) {   // the Senapso card snaps to fill when it covers 85% of the width
    clearTimeout(snapT);
    snapT = setTimeout(() => {
      if (zoomed || anim || glideId || ptrs.size) return;
      if (L.senapso && L.HW * cam.s / VW >= .85 && Math.hypot(cam.x, cam.y) < L.HW) { fillSenapso(); return; }
      if (COL * cam.s / VW < .85) return;   // a save covering 85% of the width snaps to its full view
      let bi = null, bd = Infinity; for (const i of query(viewRect(0))) { const c = L.cards[i], d = Math.hypot(c.x + c.w / 2 - cam.x, c.y + c.h / 2 - cam.y); if (d < bd) { bd = d; bi = i; } }
      if (bi != null) fillItem(bi);
    }, delay);
  }
  function settle() { scheduleLabel(); clearTimeout(settle.t); settle.t = setTimeout(() => { noteResume(); listInView(); }, 600); }
  // Screen readers and keyboard Tab: a hidden list of the saves in view, in date order.
  // Rebuilt only once the camera rests, so panning does no extra work.
  let listSig = '';
  function listInView() {
    const ul = root && root.querySelector('#tg-list ul'); if (!ul || !L) return;
    const ids = [...query(viewRect(0))].sort((a, b) => (L.cards[a].it.added_at || '').localeCompare(L.cards[b].it.added_at || '')).slice(0, 60);
    const sig = ids.join(','); if (sig === listSig) return; listSig = sig;
    ul.innerHTML = ids.map(i => { const it = L.cards[i].it; return `<li><button type="button" data-i="${i}">${App.esc(shortTitle(it.title || it.domain || 'Untitled'))}, ${App.esc(fmtD(new Date(it.added_at)))}</button></li>`; }).join('');
  }

  // ---------- input ----------
  const ptrs = new Map(); let drag = null, vel = { x: 0, y: 0 }, glideId = null, samples = [], pressT = null;
  // Hold a save still, then drag: its picture file leaves Senapso, into Figma, Mail or the
  // desktop (Finder basics, Arjun chose hold-then-drag, Dec 6 2026; Apple twin DragOut.swift).
  // A quick drag still pans, or moves the save in Free. Mouse and pen; a finger's hold is the menu.
  const HOLD_MS = 350;
  let holdT = null, holdOut = null;
  const MIME = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', webp: 'image/webp', gif: 'image/gif', svg: 'image/svg+xml', avif: 'image/avif', heic: 'image/heic' };
  const fileName = t => { t = String(t || '').replace(/[\\/:?%*|"<>\r\n\t]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 80).trim(); return !t || t.startsWith('.') ? 'Senapso picture' : t; };
  function dragOut(e, c, el) {
    const img = el.querySelector('img'), src = (img && img.currentSrc) || '';
    if (!/^(blob:|https?:)/.test(src) || !img.naturalWidth) return false;
    const p = (zoomed && zoomed.slug === c.it.slug && shownImg.get(c.it.slug) && shownImg.get(c.it.slug).path) || c.it.image_path || '';
    const ext = ((/\.([a-z0-9]+)(?:[?#]|$)/i.exec(p) || [])[1] || 'png').toLowerCase();
    const dt = e.dataTransfer; dt.effectAllowed = 'copy';
    dt.setData('DownloadURL', `${MIME[ext] || 'application/octet-stream'}:${fileName(c.it.title || c.it.domain)}.${ext}:${new URL(src, location.href).href}`);
    if (c.it.source_url) dt.setData('text/uri-list', c.it.source_url);
    // a small copy of the picture under the pointer
    const side = 120, k = side / Math.max(img.naturalWidth, img.naturalHeight), cv = document.createElement('canvas');
    cv.width = Math.round(img.naturalWidth * k); cv.height = Math.round(img.naturalHeight * k);
    cv.style.cssText = 'position:fixed;left:-9999px;top:0;border-radius:8px';
    cv.getContext('2d').drawImage(img, 0, 0, cv.width, cv.height);
    document.body.appendChild(cv); dt.setDragImage(cv, cv.width / 2, cv.height / 2); setTimeout(() => cv.remove(), 0);
    return true;
  }
  function stopGlide() { cancelAnimationFrame(glideId); glideId = null; }
  const local = e => [e.clientX - VX, e.clientY - VY];
  function glide() {
    if (RM) { settle(); return; }
    let last = performance.now();
    const step = now => {
      const dt = Math.min(48, now - last) / 1000; last = now;
      const f = Math.exp(-4.2 * dt); vel.x *= f; vel.y *= f;
      cam.x -= vel.x * dt / cam.s; cam.y -= vel.y * dt / cam.s; clampCam(); apply(); live();
      if (Math.hypot(vel.x, vel.y) > 12) glideId = requestAnimationFrame(step); else { glideId = null; settle(); }
    };
    glideId = requestAnimationFrame(step);
  }
  let lastTap = { t: 0, x: 0, y: 0, el: null };
  function tap(e, target) {
    // Selecting (a card's Select, or ⌘/Ctrl-click): a tap adds or removes the card.
    const sc = !zoomed && target.closest('.tg-card');
    if (sc && App.toggleSelect && ((App.selecting && App.selecting()) || (e.pointerType === 'mouse' && (e.metaKey || e.ctrlKey)))) {
      const c = L.cards[+sc.dataset.i]; if (c && !c.ghost) App.toggleSelect(c.it.slug);
      lastTap = { t: 0, el: null }; return;
    }
    const el = target.closest('.tg-card, .tg-hdr'), now = performance.now();
    const dbl = el && lastTap.el === el && now - lastTap.t < 340 && Math.hypot(e.clientX - lastTap.x, e.clientY - lastTap.y) < 24;
    lastTap = dbl ? { t: 0, el: null } : { t: now, x: e.clientX, y: e.clientY, el };
    if (!dbl) return;
    if (zoomed && zoomed.full) { exitFull(); return; }   // full view: a double tap goes back to the detail view
    if (el.dataset.hdr) { if (zoomed) zoomOutSenapso(); else fillSenapso(); return; }
    const i = +el.dataset.i;
    if (zoomed && zoomed.i === i) zoomOutItem(); else if (L.cards[i]) fillItem(i);
  }
  function bindInput() {
    stage.addEventListener('pointerdown', e => {
      if (e.button === 2) return;
      closeMenu();
      stage.setPointerCapture(e.pointerId); ptrs.set(e.pointerId, { x: e.clientX, y: e.clientY });
      stopGlide(); if (anim) { cancelAnimationFrame(anim); anim = null; }
      clearTimeout(pressT); clearTimeout(holdT); holdOut = null;
      if (ptrs.size === 1) {
        drag = { sx: e.clientX, sy: e.clientY, lx: e.clientX, ly: e.clientY, moved: false, t: e.target }; samples = [];
        const hc = e.pointerType !== 'touch' && e.target.closest('.tg-card[draggable="true"]'), id = e.pointerId;
        if (hc && !hc.classList.contains('ghost') && (!zoomed || zoomed.i === +hc.dataset.i)) {
          // held still: let go of the pointer so the browser's own drag can take the file
          holdT = setTimeout(() => { if (drag && !drag.moved) { holdOut = +hc.dataset.i; try { stage.releasePointerCapture(id); } catch (_) {} } }, HOLD_MS);
        }
        // Constellation: a save moves with the pointer (a tap still opens it)
        const cc = VIEW === 'con' && !zoomed && e.target.closest('.tg-card');
        if (cc) { const i = +cc.dataset.i, c = L.cards[i]; drag.card = { i, x0: c.x, y0: c.y }; }
        if (e.pointerType !== 'mouse') {   // press and hold: the card menu
          const t = e.target, x = e.clientX, y = e.clientY;
          const pc = !zoomed && t.closest('.tg-card'); if (pc) { hovered = +pc.dataset.i; drawOverlay(); }   // a finger on a save: its lines
          pressT = setTimeout(() => { if (drag && !drag.moved) { const c = t.closest('.tg-card'); if (c) { drag = null; ptrs.clear(); App.openCardMenu(L.cards[+c.dataset.i].it.slug, x, y); } } }, 520);
        }
      } else if (ptrs.size === 2) { const [p, q] = [...ptrs.values()]; drag = { pinch: Math.hypot(p.x - q.x, p.y - q.y), s: cam.s, moved: true, mx: (p.x + q.x) / 2 - VX, my: (p.y + q.y) / 2 - VY }; }
    });
    stage.addEventListener('pointermove', e => {
      if (holdOut != null) return;   // the browser's drag has the pointer now
      if (!ptrs.has(e.pointerId) || !drag) return;
      ptrs.set(e.pointerId, { x: e.clientX, y: e.clientY });
      if (drag.pinch) {
        const [p, q] = [...ptrs.values()]; if (!q) return;
        const mx = (p.x + q.x) / 2 - VX, my = (p.y + q.y) / 2 - VY;
        const k = Math.hypot(p.x - q.x, p.y - q.y) / drag.pinch;
        if (zoomed && !zoomed.full && Math.abs(k - 1) < .03) return;   // a still open save ignores a pinch's first wobble
        if (!(zoomed && zoomed.full) && !(zoomed && k > 1)) unfill();
        cam.x -= (mx - drag.mx) / cam.s; cam.y -= (my - drag.my) / cam.s; drag.mx = mx; drag.my = my;
        if (zoomed) zoomAt(mx, my, drag.s * k); else zoomStretch(mx, my, drag.s * k);
        live(); return;
      }
      if (!drag.moved && Math.hypot(e.clientX - drag.sx, e.clientY - drag.sy) < 5) return;
      if (!drag.moved) { clearTimeout(pressT); if (!(zoomed && zoomed.full)) unfill(); }
      drag.moved = true; stage.classList.add('dragging');
      if (e.pointerType !== 'mouse' && hovered != null) hovered = null;
      if (drag.card) { cardDragMove(drag, e); return; }
      if (zoomed) { cam.x -= (e.clientX - drag.lx) / cam.s; cam.y -= (e.clientY - drag.ly) / cam.s; clampCam(); }
      else { if (!drag.raw) drag.raw = { x: cam.x, y: cam.y }; drag.raw.x -= (e.clientX - drag.lx) / cam.s; drag.raw.y -= (e.clientY - drag.ly) / cam.s; stretchTo(drag.raw.x, drag.raw.y); }
      drag.lx = e.clientX; drag.ly = e.clientY;
      samples.push({ x: e.clientX, y: e.clientY, t: performance.now() }); if (samples.length > 6) samples.shift();
      apply(); live();
    });
    const endPtr = e => {
      clearTimeout(pressT); clearTimeout(holdT);
      if (holdOut != null) { holdOut = null; ptrs.delete(e.pointerId); drag = null; stage.classList.remove('dragging'); return; }
      if (e.pointerType !== 'mouse' && hovered != null) { hovered = null; drawOverlay(); }
      if (!ptrs.has(e.pointerId)) return;
      ptrs.delete(e.pointerId); stage.classList.remove('dragging');
      if (!drag) return;
      if (drag.pinch) {   // the first finger up ends the pinch
        const d = drag; drag = null;
        if (zoomed && zoomed.full) endFullZoom(); else { const back = springBack(d.mx, d.my); settle(); snapFill(back ? Feel.springMs + 60 : 60); }
        return;
      }
      if (!drag.moved) { const t = drag.t; drag = null; tap(e, t); return; }
      if (drag.card) { const d = drag; drag = null; cardDrop(d); return; }
      const now = performance.now(), s = samples.filter(p => now - p.t < 90);
      drag = null;
      if (springBack()) return;
      if (s.length > 1) {
        const a = s[0], b = s[s.length - 1], dt = Math.max(16, b.t - a.t);
        vel = { x: (b.x - a.x) / dt * 1000, y: (b.y - a.y) / dt * 1000 };
        const sp = Math.hypot(vel.x, vel.y), cap = 3200; if (sp > cap) { vel.x *= cap / sp; vel.y *= cap / sp; }
        glide();
      } else settle();
    };
    stage.addEventListener('pointerup', endPtr); stage.addEventListener('pointercancel', endPtr);
    // A drag the browser starts on a save: only after a hold (dragOut); a quick one stays a pan
    world.addEventListener('dragstart', e => {
      const el = e.target.closest && e.target.closest('.tg-card'), i = el ? +el.dataset.i : -1;
      if (i < 0 || i !== holdOut || !L.cards[i] || !dragOut(e, L.cards[i], el)) { e.preventDefault(); holdOut = null; return; }
      ptrs.clear(); drag = null;
    });
    world.addEventListener('dragend', () => { holdOut = null; });
    let wheelT;
    // A wheel burst's own camera, before the edges stretch it. Past an edge, the trackpad's
    // coasting (deltas that keep shrinking) stops pushing and the canvas springs back at once.
    let wheelRaw = null, coast = { last: 0, n: 0, blocked: false, t: 0 };
    stage.addEventListener('wheel', e => {
      e.preventDefault(); e.stopPropagation(); closeMenu();   // the old grid's pinch zoom on .main-content stays out of it
      const [lx, ly] = local(e);
      if ((e.ctrlKey || e.metaKey) && gest) return;   // Safari sends the pinch as gesture events too
      const now = performance.now(), mag = Math.hypot(e.deltaX, e.deltaY);
      if (now - coast.t > 120 || mag > coast.last * 1.05) coast.blocked = false;
      coast.t = now;
      if (coast.blocked && !(e.ctrlKey || e.metaKey)) { coast.last = mag; return; }
      stopGlide();
      if (anim && (!zoomed || zoomed.full)) { cancelAnimationFrame(anim); anim = null; }
      if (e.ctrlKey || e.metaKey) {
        // lines (Firefox) and pages as pixels; a mouse wheel notch zooms one even step
        const dy = e.deltaY * (e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? VH : 1);
        const ns = (zoomed && zoomed.full && fz && fz.raw || wheelRaw && wheelRaw.s || cam.s) * Math.exp(-Math.max(-50, Math.min(50, dy)) * .01);
        if (zoomed) { zoomAt(lx, ly, ns); if (zoomed && zoomed.full) (fz = fz || { armed: false }).raw = ns; }   // friction needs what the fingers asked for
        else { wheelRaw = { s: ns, lx, ly }; zoomStretch(lx, ly, ns); }
      }
      else if (zoomed && zoomed.full) { cam.x += e.deltaX / cam.s; cam.y += e.deltaY / cam.s; clampFull(); apply(); return; }
      else {
        unfill(); let dx = e.deltaX, dy = e.deltaY; if (e.shiftKey && !dx) { dx = dy; dy = 0; }
        if (!wheelRaw || wheelRaw.s) wheelRaw = { x: cam.x, y: cam.y };
        wheelRaw.x += dx / cam.s; wheelRaw.y += dy / cam.s; stretchTo(wheelRaw.x, wheelRaw.y); apply();
        // past an edge and the deltas keep shrinking: that's the coast, so spring back now
        if (pastLimit()) { coast.n = mag < coast.last ? coast.n + 1 : 0; if (coast.n >= 2) { coast.blocked = true; coast.n = 0; wheelRaw = null; springBack(); } }
        else coast.n = 0;
      }
      coast.last = mag;
      live(); clearTimeout(wheelT);
      wheelT = setTimeout(() => { if (zoomed && zoomed.full) { endFullZoom(); return; } const r = wheelRaw; wheelRaw = null; const back = !anim && springBack(r && r.lx, r && r.ly); settle(); snapFill(back ? Feel.springMs + 20 : 0); }, 180);
    }, { passive: false });
    // Safari: a trackpad pinch comes as gesture events, not ctrl-wheel, so zoom from their scale
    // (and keep the page itself from zooming). On iPad and iPhone the two pointers already pinch.
    let gest = null;
    stage.addEventListener('gesturestart', e => {
      e.preventDefault(); e.stopPropagation();
      if (ptrs.size >= 2) return;
      stopGlide(); closeMenu(); if (anim) { cancelAnimationFrame(anim); anim = null; }
      gest = { s: cam.s };
    }, { passive: false });
    stage.addEventListener('gesturechange', e => {
      e.preventDefault(); e.stopPropagation();
      if (!gest || ptrs.size >= 2 || !(e.scale > 0)) return;
      const [lx, ly] = e.clientX != null ? local(e) : [VW / 2, VH / 2];
      gest.lx = lx; gest.ly = ly;
      if (zoomed) zoomAt(lx, ly, gest.s * e.scale); else zoomStretch(lx, ly, gest.s * e.scale);
      live();
    }, { passive: false });
    stage.addEventListener('gestureend', e => {
      e.preventDefault(); e.stopPropagation();
      if (!gest) return; const g = gest; gest = null; if (zoomed && zoomed.full) { endFullZoom(); return; } const back = springBack(g.lx, g.ly); settle(); snapFill(back ? Feel.springMs + 60 : 60);
    }, { passive: false });
    // the old grid's touch pinch on .main-content stays out of the calendar
    ['touchstart', 'touchmove'].forEach(n => stage.addEventListener(n, e => e.stopPropagation(), { passive: true }));
    stage.addEventListener('contextmenu', e => {
      const c = e.target.closest('.tg-card'); if (!c) return;
      e.preventDefault(); App.openCardMenu(L.cards[+c.dataset.i].it.slug, e.clientX, e.clientY);
    });
    world.addEventListener('mouseover', e => { const c = e.target.closest('.tg-card'); hovered = c ? +c.dataset.i : null; drawOverlay(); });
    world.addEventListener('mouseleave', e => { if (e.relatedTarget && e.relatedTarget.closest && e.relatedTarget.closest('.tg-op')) return; hovered = null; drawOverlay(); });
    // the pill layer sits over the cards: pointing at a pill keeps its card hovered
    const pl = ov.querySelector('.tg-pills');
    pl.addEventListener('mouseover', e => { const p = e.target.closest('.tg-op'); if (p) { hovered = +p.dataset.i; drawOverlay(); } });
    pl.addEventListener('mouseout', e => { if (!e.relatedTarget || !e.relatedTarget.closest || !e.relatedTarget.closest('.tg-op, .tg-card')) { hovered = null; drawOverlay(); } });
    bindSearch();
    for (const ev of ['pointermove', 'pointerdown', 'wheel', 'keydown']) document.addEventListener(ev, poke, { passive: true });
    label.addEventListener('click', e => { e.stopPropagation(); const was = menuOwner === label; closeMenu(); if (was) return; if (zoomed && zoomed.i >= 0) openItemMenu(); else openMenu(); });
    subPill.addEventListener('click', e => { e.stopPropagation(); const was = menuOwner === subPill; closeMenu(); if (!was) openSubMenu(); });
    bindActs();
    bindConGroups();
    root.querySelector('#tg-list').addEventListener('click', e => { const b = e.target.closest('[data-i]'); if (b) fillItem(+b.dataset.i); });
    menu.addEventListener('click', onMenu);
    menu.addEventListener('mouseover', e => { const b = e.target.closest('button'); if (!b || b.closest('form')) return; if (b.dataset.yr) openSub(b); else closeSub(); });
    menu.addEventListener('keydown', e => { const b = e.target.closest && e.target.closest('[data-yr]'); if (b && e.key === 'ArrowRight') { e.preventDefault(); openSub(b, true); } });
    document.addEventListener('pointerdown', e => { if (!e.target.closest('#tg-menu, #tg-sub, #tg-label, #tg-yr')) closeMenu(); });
    bindExport();
    addEventListener('keydown', onKey);
  }
  // ---------- export (top right) ----------
  // Exports what the canvas shows now: the saves in view's arrangement (Time, Kind or
  // Free), in their spots, with the boxes around them, after search and filters.
  function exportModel() {
    const cards = [];
    L.cards.forEach(c => {
      if (c.ghost || (matchSet && !matchSet.has(c.it.slug))) return;
      cards.push({ slug: c.it.slug, item: c.it, x: c.x, y: c.y, w: c.w, h: c.h, state: null, reason: '', image: c.it.has_image ? c.it.image_path : null, groups: [] });
    });
    const bySlug = new Map(cards.map(c => [c.slug, c]));
    const groups = [], tint = 'rgba(128,128,128,0.10)';
    const boxOf = slugs => { let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity; slugs.forEach(s => { const c = bySlug.get(s); if (c) { x0 = Math.min(x0, c.x); y0 = Math.min(y0, c.y); x1 = Math.max(x1, c.x + c.w); y1 = Math.max(y1, c.y + c.h); } }); return { x: x0 - 8, y: y0 - 8, w: x1 - x0 + 16, h: y1 - y0 + 16 }; };
    if (VIEW === 'con') {
      (CON && CON.groups || []).forEach(g => { const slugs = g.slugs.filter(s => bySlug.has(s)); if (slugs.length < 2) return; groups.push({ ...boxOf(slugs), pills: [g.name || 'Group'], user: true, slugs, tint }); });
    } else {
      // Time: one box per month; Kind: one per kind
      L.groups.filter(g => g.k === 'mo').forEach(g => {
        const slugs = cards.filter(c => c.x >= g.x && c.x < g.x + g.w && c.y >= g.top - 1 && c.y <= g.bot).map(c => c.slug);
        if (slugs.length) groups.push({ x: g.x - 8, y: g.top - 8, w: g.w + 16, h: g.bot - g.top + 16, pills: [g.t], user: false, slugs, tint });
      });
    }
    groups.forEach(g => g.slugs.forEach(s => bySlug.get(s).groups.push(g.pills[0])));
    let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
    cards.forEach(c => { x0 = Math.min(x0, c.x); y0 = Math.min(y0, c.y); x1 = Math.max(x1, c.x + c.w); y1 = Math.max(y1, c.y + c.h); });
    groups.forEach(g => { x0 = Math.min(x0, g.x); y0 = Math.min(y0, g.y - 40); x1 = Math.max(x1, g.x + g.w); y1 = Math.max(y1, g.y + g.h); });
    if (!Number.isFinite(x0)) { x0 = 0; y0 = 0; x1 = 400; y1 = 300; }
    const name = (SHOW === 'all' ? 'Senapso' : showName()) + ' · ' + ({ time: 'Time', kind: 'Kind', free: 'Free' })[arr()];
    const doc = { v: 2, name, cards: cards.map(c => ({ slug: c.slug, x: Math.round(c.x), y: Math.round(c.y) })), groups: groups.filter(g => g.user).map(g => ({ name: g.pills[0], slugs: g.slugs })), links: [], notes: [] };
    const label = id => { const c = bySlug.get(id); return c ? c.item.title || c.item.domain || id : id; };
    const centre = id => { const c = bySlug.get(id); return c ? { x: c.x + c.w / 2, y: c.y + c.h / 2 } : null; };
    return { name, doc, cards, bySlug, groups, links: [], notes: [], bounds: { x: x0, y: y0, w: x1 - x0, h: y1 - y0 }, label, centre };
  }
  function openExport() {
    closeMenu();
    const F = (window.SenapsoCanvasExport && SenapsoCanvasExport.FORMATS) || {};
    xmenu.innerHTML = '<div class="yr">Export</div>' + Object.entries(F).map(([k, v]) => `<button type="button" role="menuitem" data-export="${k}">${esc(v.label)}<span>${esc(v.hint)}</span></button>`).join('');
    xmenu.classList.add('open'); root.querySelector('#tg-exp').setAttribute('aria-expanded', 'true');
    const b = xmenu.querySelector('button'); if (b) b.focus({ preventScroll: true });
  }
  function closeExport() { if (!xmenu || !xmenu.classList.contains('open')) return; xmenu.classList.remove('open'); root.querySelector('#tg-exp').setAttribute('aria-expanded', 'false'); }
  async function exportAs(fmt) {
    closeExport();
    const toast = (A().toast || (t => console.log(t)));
    if (!window.SenapsoCanvasExport) { toast('Export is still loading, try again'); return; }
    const m = exportModel();
    if (!m.cards.length) { toast('Nothing on the canvas to export yet'); return; }
    try { await SenapsoCanvasExport.run(fmt, m, toast); }
    catch (err) { console.error(err); toast('Export failed: ' + (err && err.message || 'unknown error')); }
  }
  function bindExport() {
    root.querySelector('#tg-exp').addEventListener('click', e => { e.stopPropagation(); if (xmenu.classList.contains('open')) closeExport(); else openExport(); });
    xmenu.addEventListener('click', e => { const b = e.target.closest('[data-export]'); if (b) exportAs(b.dataset.export); });
    xmenu.addEventListener('keydown', e => { if (e.key === 'Escape') { e.stopPropagation(); closeExport(); root.querySelector('#tg-exp').focus(); } });
    document.addEventListener('pointerdown', e => { if (!e.target.closest('#tg-xmenu, #tg-exp')) closeExport(); });
  }
  function onKey(e) {
    if (!active) return;
    const a = document.activeElement;
    if (a && (a.tagName === 'INPUT' || a.tagName === 'TEXTAREA' || a.isContentEditable)) return;
    const k = e.key, step = 240 / cam.s;
    // the details panel keeps its keys, except the full view's arrows and Esc
    if (a && a.closest && a.closest('.card-menu')) return;
    if (a && a.closest && a.closest('.panels-container') && !(zoomed && zoomed.i >= 0 && (k === 'ArrowLeft' || k === 'ArrowRight'))) return;
    if (k === 'Escape') { if (menu.classList.contains('open')) closeMenu(); else if (zoomed && zoomed.full) exitFull(); else if (zoomed && zoomed.i >= 0) zoomOutItem(); else if (zoomed) zoomOutSenapso(); else return; }
    else if (menu.classList.contains('open')) return;
    else if (zoomed && zoomed.i >= 0 && (k === 'ArrowLeft' || k === 'ArrowRight')) stepItem(k === 'ArrowLeft' ? -1 : 1);
    else if (zoomed && zoomed.i >= 0 && (k === 'Enter' || k === ' ')) { const it = L.cards[zoomed.i].it; if (App.openSlug() === it.slug) App.closeItem(); else App.openItem(it.slug); setTimeout(syncActs, 0); }
    // Quick Look's habit (Dec 6 2026): space opens the save under the pointer in the full view
    else if (k === ' ' && !zoomed && hovered != null && L.cards[hovered] && !L.cards[hovered].ghost) fillItem(hovered);
    else if (k === 'ArrowUp' || k === 'ArrowDown') { const y0 = cam.y; cam.y += k === 'ArrowUp' ? -step : step; clampCam(); const y = cam.y; cam.y = y0; unfill(); flyTo(cam.x, y, cam.s, 240); }
    else if ((k === 'ArrowLeft' || k === 'ArrowRight') && !zoomed) flyTo(cam.x + (k === 'ArrowLeft' ? -step : step), cam.y, cam.s, 240);
    else if (k === 'h' || k === 'H' || k === 'Home') goRecent(true);
    else if ((k === '=' || k === '+') && zoomed && !zoomed.full) enterFull();
    else if ((k === '=' || k === '+') && zoomed) { fullZoom(VW / 2, VH / 2, cam.s * 1.25); fz = null; }
    else if (k === '-' && zoomed && zoomed.full) { const f = fullCam().s; if (cam.s <= f * 1.01) exitFull(); else { fullZoom(VW / 2, VH / 2, Math.max(f, cam.s / 1.25)); fz = null; } }
    else if (k === '=' || k === '+') { zoomAt(VW / 2, VH / 2, cam.s * 1.25); snapFill(200); }
    else if (k === '-') zoomAt(VW / 2, VH / 2, cam.s / 1.25);
    else return;
    e.preventDefault();
  }

  // ---------- jump menu ----------
  const RES_KEY = 'senapso.calendar.resume';
  function noteResume() {
    if (zoomed || anim || !L || VIEW !== 'cal' || SHOW !== 'all') return;
    if (L.senapso && Math.hypot(cam.x, cam.y) < L.HW) return;   // looking at Senapso is not a place to resume
    let best = null, bd = Infinity;
    L.groups.forEach(g => { if (g.k !== 'wk') return; const d = Math.max(0, g.x - cam.x, cam.x - g.x - g.w) + Math.max(0, g.top - cam.y, cam.y - g.bot); if (d < bd) { bd = d; best = g; } });
    if (!best || bd > 2000) return;
    localStorage.setItem(RES_KEY, JSON.stringify({ y: YEAR, x: cam.x, cy: cam.y, s: cam.s, t: best.t.split(' • ')[0] + (YEAR !== homeWeek()[0] ? ' ' + YEAR : '') }));
  }
  const CHECK = '<svg viewBox="0 0 10 10" aria-hidden="true"><path d="M2 5.2l2 2 4-4.4" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/></svg>';
  const ARROW = '<svg viewBox="0 0 10 10" aria-hidden="true"><path d="M3.5 2l3 3-3 3" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/></svg>';
  function buildMenu() {
    const S = store(), views = S ? S.known() : [];
    // The view pill (Dec 2 2026): Cover, then Show (All or a saved view), then Arrange
    // (Time, Kind, Free; Free needs a view). Where to go lives on the pill after it.
    let h = `<button type="button" role="menuitemradio" aria-checked="${cover}" data-cover="1">Cover<span>${cover ? CHECK : ''}</span></button>`;
    // Each view's count is what it shows: its saves that are in the library on show
    // (Arjun, Dec 2 2026). Unknown until the list has loaded once: left blank.
    const shownSlugs = new Set(App.items().map(it => it.slug));
    const countOf = c => { const l = S && S.slugsOf ? S.slugsOf(c.id) : null; if (!l) return ''; let n = 0; for (const s of l) if (shownSlugs.has(s)) n++; return String(n); };
    const allOn = !cover && SHOW === 'all';
    h += `<div class="yr">Show</div><button type="button" role="menuitemradio" aria-checked="${allOn}" data-show="all">All<span>${shownSlugs.size}${allOn ? CHECK : ''}</span></button>`;
    h += views.map(c => `<button type="button" role="menuitemradio" aria-checked="${c.id === SHOW}" data-show="${esc(c.id)}">${esc(c.name)}<span>${countOf(c)}${c.id === SHOW ? CHECK : ''}</span></button>`).join('');
    h += `<form class="tg-save"><input type="text" maxlength="80" placeholder="New view" aria-label="New view name"><button type="submit">Add</button></form>`;
    // Copies (look-alikes, Dec 6 2026): a filter on the canvas with a "Copies · N" chip, not a dialog.
    h += `<div class="yr">Arrange</div>` + [['time', 'Time'], ['kind', 'Kind'], ['free', 'Free']].map(([k, t]) => {
      const off = k === 'free' && SHOW === 'all', on = !cover && arr() === k;
      return `<button type="button" role="menuitemradio" aria-checked="${on}" data-arr="${k}"${off ? ' disabled' : ''}>${t}<span>${on ? CHECK : off ? 'Pick a view' : ''}</span></button>`;
    }).join('');
    if (VIEW === 'con') {
      h += `<div class="yr">${esc(CON.name)}</div><button type="button" role="menuitem" data-con="fresh">Add this week's saves<span>${thisWeek().filter(it => !CON.pos.has(it.slug)).length}</span></button>`;
      if (CON.id && CON.id !== 'library') h += `<button type="button" role="menuitem" data-con="del">Delete “${esc(CON.name)}”<span></span></button>`;
    }
    menu.innerHTML = h; closeSub();
    const f = menu.querySelector('form.tg-save');
    f.addEventListener('submit', async ev => {
      ev.preventDefault(); const name = f.querySelector('input').value.trim(); if (!name || !S) return;
      closeMenu();
      const id = await S.saveAs(name, [], []);
      await setShow(id); setArrange('free');
      App.toast && App.toast(`Added the view “${name}”`);
    });
    f.addEventListener('keydown', e => e.stopPropagation());
    // Once per opening: refresh the list (names and counts), then redraw if still open.
    if (S && !buildMenu.asked) { buildMenu.asked = true; S.list().then(() => { const a = document.activeElement;
      if (!menu.classList.contains('open') || !menu.querySelector('[data-show]') || (a && a.tagName === 'INPUT' && menu.contains(a))) return;   // closed, the other pill's menu, or typing a name
      const key = a && menu.contains(a) ? a.dataset.show || a.dataset.arr || a.dataset.cover : null;
      buildMenu();
      const b = key && menu.querySelector(`[data-show="${CSS.escape(key)}"], [data-arr="${CSS.escape(key)}"], [data-cover="${CSS.escape(key)}"]`); if (b) b.focus({ preventScroll: true }); }).catch(() => {}); }
  }
  // The pill after the view pill: Time = Resume, Recent and the years (each a sub-menu
  // of its months, Arjun Nov 30 2026); Kind = the kinds.
  function buildSubMenu() {
    let h = '';
    if (VIEW === 'cal') {
      let res = null; try { res = JSON.parse(localStorage.getItem(RES_KEY)); } catch { /* none */ }
      const thisYear = today().getFullYear();
      h += (res && SHOW === 'all' ? `<button type="button" role="menuitem" data-resume="1">Resume<span>${esc(res.t)}</span></button>` : '') + `<button type="button" role="menuitem" data-recent="1">Recent<span>${SHOWSET ? SHOWSET.size : App.items().length} saves</span></button>`;
      const years = new Map();
      for (const g of yearsWithItems()) { let y = years.get(g.y); if (!y) years.set(g.y, y = { n: 0, months: [] }); y.n += g.n; y.months.push(g); }
      menuYears = years;
      for (const [y, v] of years) h += `<button type="button" role="menuitem" aria-haspopup="menu" aria-expanded="false" data-yr="${y}"${y === yearInView() ? ' aria-current="true"' : ''}>${y === thisYear ? 'This year' : y}<span>${v.n}${ARROW}</span></button>`;
    } else if (VIEW === 'kind') {
      h += (L.bands || []).map((b, i) => `<button type="button" role="menuitem" data-band="${i}"${b.name === subShown ? ' aria-current="true"' : ''}>${esc(b.name)}<span>${b.list.length}</span></button>`).join('');
    }
    menu.innerHTML = h; closeSub();
  }
  const arr = () => VIEW === 'con' ? 'free' : VIEW === 'kind' ? 'kind' : 'time';
  function showName() { if (SHOW === 'all') return 'All'; const S = store(), c = S && S.known().find(c => c.id === SHOW); return c ? c.name : (S && S.id() === SHOW ? S.name() : 'View'); }
  function refreshShow() {
    const S = store();
    // Every save in the view counts, placed or not (Free needs a spot; Time and Kind don't).
    SHOWSET = SHOW !== 'all' && S && S.id() === SHOW ? new Set(S.slugs ? S.slugs() : S.cards().map(c => c.slug)) : SHOW !== 'all' ? new Set() : null;
  }
  // Show All or a saved view: the same cards, filtered where they stand.
  async function setShow(id) {
    const S = store();
    // Leaving Cover (the filled Senapso card) or an open save: the view shows, and its name on the pill.
    if (zoomed && id !== 'all') { if (zoomed.i >= 0) leaveItem(); else unfill(); }
    if (id !== 'all' && S && S.id() !== id) { conSig = ''; await S.open(id); }
    SHOW = id; localStorage.setItem(SHOW_KEY, id);
    if (id === 'all' && VIEW === 'con') { setArrange('time'); return; }
    if (VIEW === 'con') { refreshShow(); shown = ''; scheduleLabel(); return; }   // the canvas switch above already moved the cards
    morphTo(() => { refreshShow(); if (VIEW === 'con') { CON = loadCon(); L = conLayout(); } else { pickYear(); layout(); } });
    shown = ''; scheduleLabel(); fitView();
  }
  // A view with nothing in the year on show opens on its newest save's year.
  function pickYear() {
    if (!SHOWSET || VIEW !== 'cal') return;
    if (itemsOfYear(YEAR).length) return;
    let best = null; for (const it of App.items()) if (SHOWSET.has(it.slug) && (!best || it.added_at > best.added_at)) best = it;
    if (best) YEAR = isoWeekYear(new Date(best.added_at))[0];
  }
  function setArrange(a) {
    ARR = a; localStorage.setItem(ARR_KEY, a);
    const C = window.SenapsoCanvas;
    if (a === 'free') { if (C && C.setMode) C.setMode('canvas'); else setView('con'); return; }
    if (VIEW === 'con') { if (C && C.setMode) C.setMode('grid'); else setView(a === 'kind' ? 'kind' : 'cal'); return; }
    setView(a === 'kind' ? 'kind' : 'cal');
  }
  function fitView() {
    if (coverNext && VIEW === 'cal' && SHOW === 'all') { coverNext = false; goRecent(true); return; }
    if (VIEW === 'con') fitCon(false);
    else if (VIEW === 'kind') fitKind(false);
    else { cam.s = Math.max(minS(), Math.min(maxS(), cam.s)); if (L.senapso) flyTo(0, 0, Math.min(cam.s, outS(hdrRect())), 700); else { const b = L.bounds; flyTo((b.minX + b.maxX) / 2, (b.minY + b.maxY) / 2, minS(), 700); } }
  }
  let menuYears = new Map(), subEl = null;
  function openSub(b, focus) {
    const v = menuYears.get(+b.dataset.yr); if (!v) return;
    if (!subEl) {
      subEl = document.createElement('div'); subEl.id = 'tg-sub'; subEl.setAttribute('role', 'menu'); root.appendChild(subEl);
      subEl.addEventListener('click', e => { closeSub(); onMenu(e); });
      subEl.addEventListener('keydown', e => { if (e.key === 'ArrowLeft' || e.key === 'Escape') { e.stopPropagation(); const yb = menu.querySelector('[aria-expanded="true"]'); closeSub(); if (yb) yb.focus(); } });
    }
    menu.querySelectorAll('[data-yr]').forEach(x => x.setAttribute('aria-expanded', x === b ? 'true' : 'false'));
    subEl.setAttribute('aria-label', b.dataset.yr);
    subEl.innerHTML = v.months.map(g => `<button type="button" role="menuitem" data-slug="${esc(g.slug)}">${MONTHS[g.m]}<span>${g.n}</span></button>`).join('');
    const m = menu.getBoundingClientRect(), r = b.getBoundingClientRect(), rr = root.getBoundingClientRect();
    subEl.style.left = (m.right - rr.left + 4) + 'px'; subEl.style.top = Math.max(8, r.top - rr.top - 6) + 'px';
    subEl.classList.add('open');
    if (focus) { const f = subEl.querySelector('button'); if (f) f.focus({ preventScroll: true }); }
  }
  function closeSub() { if (subEl) subEl.classList.remove('open'); if (menu) menu.querySelectorAll('[data-yr]').forEach(x => x.setAttribute('aria-expanded', 'false')); }
  let menuOwner = null;   // the pill whose menu is open
  function placeMenu(btn) {
    menuOwner = btn; btn.setAttribute('aria-expanded', 'true');
    menu.setAttribute('aria-label', btn === subPill ? subPill.title : btn === label && zoomed ? 'Saved the same day' : 'Change view');
    menu.style.left = Math.max(INSET, btn.getBoundingClientRect().left - root.getBoundingClientRect().left) + 'px';
    menu.classList.add('open');
  }
  function openMenu() { buildMenu.asked = false; buildMenu(); placeMenu(label); const b = menu.querySelector('button[aria-checked="true"], button'); if (b) b.focus({ preventScroll: true }); }
  function openSubMenu() { buildSubMenu(); placeMenu(subPill); const b = menu.querySelector('[aria-current], button'); if (b) b.focus({ preventScroll: true }); }
  function closeMenu() { closeSub(); if (!menu || !menu.classList.contains('open')) return; menu.classList.remove('open'); if (menuOwner) menuOwner.setAttribute('aria-expanded', 'false'); menuOwner = null; }
  // Cover always goes home: All, by time, this year, the Senapso card in the middle.
  let coverNext = false;   // the switch to All by time ends on the filled card
  async function goCover() {
    if (VIEW === 'cal' && SHOW === 'all') { goRecent(true); return; }
    YEAR = homeWeek()[0]; coverNext = true;
    if (VIEW === 'kind') { SHOW = 'all'; localStorage.setItem(SHOW_KEY, 'all'); setArrange('time'); return; }
    await setShow('all');   // from Free this also arranges by time
  }
  function onMenu(e) {
    const b = e.target.closest('button'); if (!b || b.closest('form')) return;
    if (b.dataset.cover) { closeMenu(); goCover(); return; }
    if (b.dataset.con) { closeMenu(); conMenuAct(b); return; }
    if (b.dataset.show) { closeMenu(); if (b.dataset.show !== SHOW) setShow(b.dataset.show); return; }
    if (b.dataset.arr) { closeMenu(); if (b.dataset.arr !== arr()) setArrange(b.dataset.arr); return; }
    if (b.dataset.band != null) { closeMenu(); const bd = L.bands && L.bands[+b.dataset.band]; if (bd) { unfill(); const sc = Math.max(minS(), Math.min(cam.s, VW * .9 / (6 * (COL + GAP)))); flyTo(bd.x0 + (VW / 2 - INSET) / sc - 40, cam.y, sc, 800); } return; }
    if (b.dataset.yr) { openSub(b, e.detail === 0); return; }
    closeMenu();
    if (b.dataset.z != null) { const j = +b.dataset.z; if (!zoomed || j !== zoomed.i) fillItem(j); return; }
    if (b.dataset.recent) { goRecent(); return; }
    if (b.dataset.resume) { const r = JSON.parse(localStorage.getItem(RES_KEY)); if (r.y !== YEAR) setYear(r.y); unfill(); flyTo(r.x, r.cy, r.s, 800); return; }
    const it = App.item(b.dataset.slug); if (!it) return;
    const y = isoWeekYear(new Date(it.added_at))[0];
    if (y !== YEAR) setYear(y);
    unfill();
    const i = L.bySlug.get(it.slug), c = i == null ? null : L.cards[i];
    if (c) flyTo(c.x + c.w / 2, c.y + c.h / 2, outS(c), 800, () => glow(c));
  }
  // Copies on (look-alikes, Dec 6 2026): the view goes to the newest matching save, as a
  // jump from the menu does, so the copies are in sight rather than off screen.
  function toNewestMatch() {
    const f = App.filtered(); if (!f || !f.length || !matchSet) return;
    const it = f.reduce((a, b) => (String(b.added_at || '') > String(a.added_at || '') ? b : a));
    const y = isoWeekYear(new Date(it.added_at))[0];
    if (y !== YEAR) setYear(y);
    unfill();
    const i = L.bySlug.get(it.slug), c = i == null ? null : L.cards[i];
    if (c) flyTo(c.x + c.w / 2, c.y + c.h / 2, Math.min(outS(c), Math.max(minS(), VW * .9 / (6 * (COL + GAP)))), 800, () => glow(c));
  }
  function glow(c) { const i = L.bySlug.get(c.it.slug), r = rendered.get(i); if (r) { r.el.classList.add('glow'); setTimeout(() => r.el.classList.remove('glow'), 900); } }
  function goRecent(fill) {
    if (VIEW === 'kind') { unfill(); fitKind(false); return; }
    if (VIEW === 'con') { unfill(); if (fill) fillSenapso(); else flyTo(0, 0, Math.min(cam.s, outS(hdrRect())) || outS(hdrRect()), 700); return; }
    const [hy] = homeWeek();
    if (YEAR !== hy) setYear(hy);
    if (!L.senapso) return;
    unfill();
    if (fill) { fillSenapso(); return; }
    const r = hdrRect(); flyTo(0, 0, Math.min(cam.s, outS(r)) || outS(r), 700);
  }
  function setYear(y) {
    if (L && L.rows && L.rows.some(r => r.year === y)) { YEAR = y; return; }   // a saved view: every year is already on the stage
    YEAR = y; clearCards();
    layout(); renderGroups();
    const [hy] = homeWeek();
    if (y !== hy) { cam.x = 0; cam.y = 0; cam.s = Math.max(minS(), cam.s); }
    shown = ''; apply();
  }

  // ---------- search: grouped tag pills above the bar ----------
  const CATS = [['subject', 'Subject'], ['style', 'Style'], ['format', 'Format'], ['domain', 'Field'], ['tool', 'Tool'], ['location', 'Place'], ['mood', 'Mood'], ['color', 'Colour']];
  let tagIndex = null, tagSig = '';
  const flip = new Set(); let flipQ = '';   // groups opened or closed by hand
  function tagsIndex() {   // tag -> { cat, n }, rebuilt only when the library changes
    const all = App.items(), sig = all.length + ':' + (all[0] && all[0].slug);
    if (tagIndex && sig === tagSig) return tagIndex;
    const m = new Map();
    for (const it of all) for (const t of it.tags || []) {
      if (!t || !t.tag || t.category === 'intent' || (t.weight != null && t.weight < .5)) continue;
      const e = m.get(t.tag); if (e) e.n++; else m.set(t.tag, { cat: t.category, n: 1 });
    }
    tagIndex = m; tagSig = sig; return m;
  }
  function renderSugg() {
    const inp = document.getElementById('search-input');
    if (!sugg || !inp) return;
    const q = inp.value.trim().toLowerCase(), picked = new Set(App.activeTags ? App.activeTags() : []);
    if (q !== flipQ) { flip.clear(); flipQ = q; }   // a new search resets hand-opened groups
    const all = new Map(), hit = new Map();
    for (const [tag, e] of tagsIndex()) {
      if (picked.has(tag)) continue;
      let l = all.get(e.cat); if (!l) all.set(e.cat, l = []); l.push([tag, e.n]);
      if (q && tag.toLowerCase().includes(q)) { let m = hit.get(e.cat); if (!m) hit.set(e.cat, m = []); m.push([tag, e.n]); }
    }
    let h = '';
    const fixed = [];
    const news = App.newsOn && App.newsOn(), newsN = news ? App.newsOn() : newsIds().length;
    if (App.copyCount) {   // saves whose picture is saved more than once (look-alikes, Dec 6 2026)
      const n = App.copyCount();
      if (n == null) countCopiesLater();
      else if (n || App.copiesOn()) fixed.push(`<button type="button" data-fx="copies" aria-pressed="${App.copiesOn()}">Copies<span>${n}</span></button>`);
    }
    if (newsN) fixed.push(`<button type="button" data-fx="news" aria-pressed="${!!news}">New<span>${newsN}</span></button>`);
    if (App.needsReview) fixed.push(`<button type="button" data-fx="review" aria-pressed="${App.needsReview()}">Needs review</button>`);
    if (App.offlineOnly && window.SenapsoOffline) fixed.push(`<button type="button" data-fx="offline" aria-pressed="${App.offlineOnly()}">Available offline</button>`);
    if (fixed.length && !q) h += `<div class="sg">${fixed.join('')}</div>`;
    // each group is a button; it opens its tags beside it. A search opens the groups it matches.
    for (const [cat, name] of CATS) {
      const l = (hit.get(cat) || all.get(cat)); if (!l || !l.length) continue;
      const open = !!hit.get(cat) !== flip.has(cat);
      l.sort((a, b) => b[1] - a[1]);
      h += `<div class="sg"><button type="button" class="gt" data-cat="${cat}" aria-expanded="${open}">${name}</button>` +
        (open ? l.slice(0, q ? 8 : 5).map(([t, n]) => `<button type="button" data-tag="${esc(t)}">${esc(t)}<span>${n}</span></button>`).join('') : '') + '</div>';
    }
    if (!h) h = q ? '<div class="none">No tags match. Search still looks through titles, notes and links.</div>' : '';
    sugg.innerHTML = h;
    placeSugg();
  }
  // The copies count needs the library's picture prints compared once: done after the row
  // shows, then the row draws again with the pill.
  let copyWait = false, copyFailed = false;
  function countCopiesLater() {
    if (copyWait || copyFailed || !App.countCopies) return;
    copyWait = true;
    setTimeout(() => App.countCopies()
      .then(() => { copyWait = false; if (sugg.classList.contains('open')) renderSugg(); })
      .catch(() => { copyWait = false; copyFailed = true; }), 0);
  }
  function placeSugg() {
    const bar = document.querySelector('.bottom-bar'); if (!bar || !sugg) return;
    const r = bar.getBoundingClientRect();
    // edge to edge of the window; the first and last pills line up with the bar
  sugg.style.left = '0px'; sugg.style.width = '100%'; sugg.style.paddingLeft = r.left + 'px'; sugg.style.paddingRight = (document.documentElement.clientWidth - r.right) + 'px';
  sugg.style.bottom = (innerHeight - r.top + 10) + 'px';
  }
  function showSugg(on) {
    if (!sugg) return;
    if (on && active && !(zoomed && zoomed.i >= 0)) { renderSugg(); sugg.classList.add('open'); } else sugg.classList.remove('open');
  }
  function bindSearch() {
    const inp = document.getElementById('search-input'); if (!inp) return;
    inp.addEventListener('focus', () => showSugg(true));
    inp.addEventListener('input', () => { if (sugg.classList.contains('open')) renderSugg(); else showSugg(true); });
    inp.addEventListener('blur', () => setTimeout(() => { if (!sugg.contains(document.activeElement)) showSugg(false); }, 120));
    inp.addEventListener('keydown', e => {   // Backspace in an empty search takes off the last picked tag
      if (e.key === 'Backspace' && !inp.value && App.activeTags && App.activeTags().length) { App.toggleTag(App.activeTags().pop()); renderSugg(); }
    });
    sugg.addEventListener('pointerdown', e => e.preventDefault());   // keep focus in the search
    sugg.addEventListener('click', e => {
      const b = e.target.closest('button'); if (!b) return;
      if (b.dataset.fx === 'news') {
        if (App.newsOn()) App.setNews(null);
        else { const ids = newsIds(); unfill(); App.setNews(ids, Date.now()); setTimeout(() => flyToNews(ids), 0); }
      }
      else if (b.dataset.fx === 'review') App.setNeedsReview(!App.needsReview());
      else if (b.dataset.fx === 'offline') App.setOfflineOnly(!App.offlineOnly());
      else if (b.dataset.fx === 'copies') {
        const on = App.copiesOn();
        Promise.resolve(App.toggleCopies()).then(() => { renderSugg(); if (!on) setTimeout(toNewestMatch, 200); });
      }
      else if (b.dataset.cat) { if (flip.has(b.dataset.cat)) flip.delete(b.dataset.cat); else flip.add(b.dataset.cat); }
      else if (b.dataset.tag) {
        App.toggleTag(b.dataset.tag);
        if (inp.value) { inp.value = ''; inp.dispatchEvent(new Event('input')); }
      }
      renderSugg();
    });
    // account and add open as popovers above their buttons: a click elsewhere closes them
    document.addEventListener('pointerdown', e => {
      if (!active || !App.toolOpen || !App.toolOpen()) return;
      if (e.target.closest('.panel-tool, #settings-btn, #folders-btn, #import-btn, .card-menu, .toast')) return;
      App.closeTool();
    });
    addEventListener('resize', placeSugg);
    document.addEventListener('senapso:news', () => { if (sugg.classList.contains('open')) renderSugg(); });
  }

  // ---------- life cycle ----------
  function measure() {
    const mc = document.querySelector('.main-content'), r = mc.getBoundingClientRect();
    VX = r.left; VY = 0; VW = r.width; VH = innerHeight; frameGaps();
    root.style.left = VX + 'px'; root.style.width = VW + 'px'; root.style.height = VH + 'px';
  }
  function updateMatch() {
    const all = App.items(), f = App.filtered();
    matchSet = f && f.length !== all.length ? new Set(f.map(i => i.slug)) : null;
  }
  let relayT = null, lastSig = '', afHome = null, fbHome = null;
  // What the layout depends on: the count, the newest save, and every saved date
  // (a hash, under 1 ms for 10k saves), so a card moves when its date changes.
  function itemsSig() {
    const all = App.items(); let h = 2166136261;
    for (let i = 0; i < all.length; i++) { const d = all[i].added_at || ''; for (let j = 0; j < d.length; j++) { h ^= d.charCodeAt(j); h = Math.imul(h, 16777619); } }
    return all.length + ':' + (all[0] && all[0].slug) + ':' + (h >>> 0);
  }
  const keep0 = () => zoomed && zoomed.i >= 0;
  function relayout(keepCam) {
    if (!active) return;
    const sig = itemsSig();
    updateMatch();
    if (pendingURL && !(zoomed && zoomed.i >= 0)) { lastSig = ''; }
    if (VIEW === 'con' && sig !== lastSig) noteNewSave();
    if (VIEW === 'con' && sig === lastSig && keepCam && !(zoomed && zoomed.i >= 0)) { clearCards(); L = conLayout(); render(); drawOverlay(); return; }   // search: ghosts come and go
    if (sig === lastSig && keepCam) { rendered.forEach((r, i) => r.el.classList.toggle('miss', !!matchSet && !matchSet.has(L.cards[i].it.slug))); render(); shown = ''; scheduleLabel(); return; }
    lastSig = sig;
    // Older saves streamed in: a view still showing an empty year moves to its newest save's.
    if (SHOWSET && !keep0()) pickYear();
    // a filled save stays filled when more saves stream in (or a new one lands)
    const keep = zoomed && zoomed.i >= 0 ? zoomed.slug : null, keepFull = !!(zoomed && zoomed.full);
    if (keep) { setFull(false); zoomed = null; root.classList.remove('filled', 'fc'); html.classList.remove('tg-fc'); }
    clearCards();
    layout(); renderGroups();
    if (pendingURL && !keep) { lastSig = sig; if (openFromURL(true)) return; }
    const ki = keep != null ? L.bySlug.get(keep) : null;
    if (ki != null) fillItem(ki, true, keepFull); else { if (keep) leaveItem(); apply(); }
  }
  // ---------- Detail view: its pictures ----------
  // The thumbnails live in the Details panel (its first section, app.js); a tap there
  // shows that picture here (window.SenapsoCalendar.showPicture).
  function pictures(it) {
    const imgs = (it.images || []).filter(x => x && x.path);
    return imgs.length ? imgs : it.image_path ? [{ path: it.image_path, is_primary: true, width: it.image_width, height: it.image_height }] : [];
  }
  function showPicture(c, pic) {
    shownImg.set(c.it.slug, pic);
    const i = zoomed.i;
    setZoomEl(i, true);
    refit();
    drawOverlay();
  }
  function showPictureBySlug(slug, path) {
    const c = zoomed && zoomed.i >= 0 && L.cards[zoomed.i]; if (!c || c.it.slug !== slug) return false;
    const fresh = App.item(slug); if (fresh) c.it = fresh;
    const pic = pictures(c.it).find(x => x.path === path); if (!pic) return false;
    showPicture(c, pic); return true;
  }

  // ---------- Constellation ----------
  // The calendar's own stage shows a canvas: the same frame, pill, Senapso card and
  // edge dot. Switching views moves each save from its calendar spot to its canvas
  // spot. Canvases are stored by canvas.js (projects/*.canvas in the folder + local copies) in
  // its units (cards 274 wide); here they are scaled to the calendar's (200).
  const store = () => window.SenapsoCanvas && window.SenapsoCanvas.store;
  const K = () => COL / ((store() && store().W) || 274);
  function rng(seed) { let a = seed >>> 0; return () => { a = (a + 0x6D2B79F5) >>> 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
  const hdrBox = () => { const b = Lcal || L; return { x: -b.HW / 2 - 40, y: -b.HH / 2 - 40, w: b.HW + 80, h: b.HH + 80 }; };
  // Loose: on a stretched spiral around Senapso, newest closest, uneven gaps so it doesn't read as a grid (prototype).
  function loosePlace(list, avoid, seed, r0 = 140) {
    const rand = rng(seed), placed = avoid.slice(), out = new Map();
    const asp = Math.max(.6, Math.min(1.6, VW / Math.max(1, VH - botGap())));
    list.forEach(it => {
      const w = COL, h = hOf(it), a0 = rand() * 6.28;
      for (let t = 0; t < 4000; t++) {
        const a = a0 + t * .41 + rand() * .25, r = r0 + t * 5;
        const x = Math.round(Math.cos(a) * r * asp - w / 2), y = Math.round(Math.sin(a) * r - h / 2), pad = 28 + rand() * 70;
        if (!placed.some(p => x - pad < p.x + p.w && x + w + pad > p.x && y - pad < p.y + p.h && y + h + pad > p.y)) { placed.push({ x, y, w, h }); out.set(it.slug, [x, y]); break; }
      }
    });
    return out;
  }
  function thisWeek() {
    // Plain cards (files not read yet) are dated by the file, not saved this week.
    const all = App.items().filter(it => !it.plain), [ty, tw] = isoWeekYear(today());
    let list = all.filter(it => { const [y, w] = isoWeekYear(new Date(it.added_at)); return y === ty && w === tw; });
    if (list.length < 6) { const since = Date.now() - 7 * DAY; list = all.filter(it => Date.parse(it.added_at) >= since); }
    return list.slice(0, 60).sort((a, b) => Date.parse(b.added_at) - Date.parse(a.added_at));
  }
  function freshCon() { return { id: null, name: 'This week', pos: loosePlace(thisWeek(), [hdrBox()], 45), groups: [], edited: false, off: { x: 0, y: 0 } }; }
  // The open canvas, or "This week" laid out loosely when it has nothing on it yet.
  function loadCon() {
    const S = store(); if (!S) return freshCon();
    const cs = S.cards(); if (!cs.length) return { id: S.id(), name: S.name(), pos: new Map(), groups: [], edited: true, off: { x: 0, y: 0 } };
    const k = K(), pos = new Map(cs.map(c => [c.slug, [c.x * k, c.y * k]]));
    // Saved canvases keep their own layout; when it covers the centre, it shows below Senapso.
    const hb = hdrBox(); let x0 = Infinity, x1 = -Infinity, y0 = Infinity, covered = false;
    pos.forEach(([x, y], slug) => { const it = App.item(slug), h = it ? hOf(it) : COL; x0 = Math.min(x0, x); x1 = Math.max(x1, x + COL); y0 = Math.min(y0, y); if (x < hb.x + hb.w && x + COL > hb.x && y < hb.y + hb.h && y + h > hb.y) covered = true; });
    const off = covered ? { x: Math.round(-(x0 + x1) / 2), y: Math.round(hb.y + hb.h + 80 - y0) } : { x: 0, y: 0 };
    pos.forEach((p, slug) => pos.set(slug, [p[0] + off.x, p[1] + off.y]));
    return { id: S.id(), name: S.name(), pos, groups: S.groups(), edited: true, off };
  }
  function conLayout() {
    const base = Lcal, HW = base.HW, HH = base.HH;
    if (!CON) CON = loadCon();
    const cards = [];
    CON.pos.forEach(([x, y], slug) => { const it = App.item(slug); if (it) cards.push({ it, d: new Date(it.added_at), x, y, w: COL, h: hOf(it) }); });
    let minX = -HW / 2, maxX = HW / 2, minY = -HH / 2, maxY = HH / 2;
    cards.forEach(c => { minX = Math.min(minX, c.x); maxX = Math.max(maxX, c.x + c.w); minY = Math.min(minY, c.y); maxY = Math.max(maxY, c.y + c.h); });
    // Searching: matching saves that aren't on the canvas show faintly around it; drag one in to keep it.
    if (matchSet) {
      const list = []; for (const slug of matchSet) { if (!CON.pos.has(slug)) { const it = App.item(slug); if (it) list.push(it); if (list.length >= 24) break; } }
      const keep = new Map(), add = [];
      list.forEach(it => { const p = GHOSTS.get(it.slug); if (p) keep.set(it.slug, p); else add.push(it); });
      const avoid = [hdrBox(), ...cards.map(c => ({ x: c.x, y: c.y, w: c.w, h: c.h })), ...[...keep].map(([slug, p]) => ({ x: p[0], y: p[1], w: COL, h: hOf(App.item(slug)) }))];
      const r0 = Math.max(Math.abs(minY), Math.abs(maxY)) + 160;
      loosePlace(add, avoid, 7, r0).forEach((p, slug) => keep.set(slug, p));
      GHOSTS = keep;
      keep.forEach(([x, y], slug) => { const it = App.item(slug); cards.push({ it, d: new Date(it.added_at), x, y, w: COL, h: hOf(it), ghost: true }); });
    } else GHOSTS = new Map();
    cards.forEach(c => { minX = Math.min(minX, c.x); maxX = Math.max(maxX, c.x + c.w); minY = Math.min(minY, c.y); maxY = Math.max(maxY, c.y + c.h); });
    const hdr = world.querySelector('.tg-hdr');
    hdr.style.cssText = `left:${-HW / 2}px;top:${-HH / 2}px;width:${HW}px;height:${HH}px`;
    return { HW, HH, senapso: true, cards, groups: [], hash: spatial(cards), bySlug: new Map(cards.map((c, i) => [c.it.slug, i])),
      bounds: { minX: minX - 1200, maxX: maxX + 1200, minY: minY - 1200, maxY: maxY + 1200 }, members: { minX, maxX, minY, maxY }, count: base.count, con: true };
  }
  function fitCon(instant, ms = 700) {
    const b = L.members, s = Math.max(minS(), Math.min(maxS(), VW * .8 / (b.maxX - b.minX), (VH - botGap() - 60) * .85 / (b.maxY - b.minY)));
    const x = (b.minX + b.maxX) / 2, y = (b.minY + b.maxY) / 2;
    if (instant) { stopGlide(); cam.x = x; cam.y = y; cam.s = s; apply(); } else flyTo(x, y, s, ms);
  }
  // Each save glides from where it was to where it is in the other view.
  function morphTo(build) {
    const from = new Map(); rendered.forEach((r, i) => from.set(L.cards[i].it.slug, { x: L.cards[i].x, y: L.cards[i].y, r }));
    rendered.clear();
    build();
   
    renderGroups(); render();
    const moving = [];
    rendered.forEach((r, i) => {
      const c = L.cards[i], f = from.get(c.it.slug);
      if (f) { f.r.el.remove(); f.r.pill.remove(); from.delete(c.it.slug); r.el.style.left = f.x + 'px'; r.el.style.top = f.y + 'px'; }
      else r.el.style.opacity = '0';
      moving.push([r.el, c]);
    });
    if (RM) { moving.forEach(([el, c]) => { el.style.left = c.x + 'px'; el.style.top = c.y + 'px'; el.style.opacity = ''; }); from.forEach(f => { f.r.el.remove(); f.r.pill.remove(); }); return; }
    from.forEach(f => { f.r.pill.remove(); f.r.el.classList.add('leaving'); });   // not in the other view: they fade where they are
    void world.offsetWidth;
    world.classList.add('morph');
    moving.forEach(([el, c]) => { el.style.left = c.x + 'px'; el.style.top = c.y + 'px'; el.style.opacity = ''; });
    from.forEach(f => { f.r.el.style.opacity = '0'; });
    clearTimeout(morphTo.t); morphTo.t = setTimeout(() => { world.classList.remove('morph'); from.forEach(f => f.r.el.remove()); drawOverlay(); }, 760);
  }
  function setView(v) {
    if (v === VIEW || !L) return;
    if (zoomed && zoomed.i >= 0) leaveItem(); else if (zoomed) unfill();
    closeMenu(); hovered = null;
    if (v === 'con') newestSeen = App.items()[0] && App.items()[0].slug;
    if (v === 'con') { const S = store(); if (S && SHOW !== S.id()) { SHOW = S.id(); localStorage.setItem(SHOW_KEY, SHOW); } }
    morphTo(() => {
      VIEW = v; root.classList.toggle('con', v === 'con'); root.classList.toggle('kind', v === 'kind');
      refreshShow();
      if (v === 'con') { if (!CON || !CON.edited || (store() && CON.id !== store().id())) CON = loadCon(); L = conLayout(); }
      else { pickYear(); layout(); }
    });
    shown = ''; scheduleLabel();
    fitView();
  }
  // The stored canvas changed (another device, Add to Canvas, a switch): show it as it is now.
  let conSig = '';
  function reloadCon() {
    const S = store(); if (!S || !CON) return;
    if (!CON.id && !S.cards().length) return;   // still the unsaved "This week" canvas
    const sig = S.id() + '|' + S.name() + '|' + S.cards().map(c => c.slug + c.x + ',' + c.y).join(';');
    if (sig === conSig) return; conSig = sig;
    const switched = CON.id !== S.id();
    if (switched) { morphTo(() => { CON = loadCon(); L = conLayout(); }); fitCon(false, 600); }
    else { CON = loadCon(); clearCards(); L = conLayout(); render(); }
    shown = ''; scheduleLabel();
  }
  function toStore(slug) { const p = CON.pos.get(slug), k = K(); return { slug, x: (p[0] - CON.off.x) / k, y: (p[1] - CON.off.y) / k }; }
  function cardDragMove(d, e) {
    const c = L.cards[d.card.i], r = rendered.get(d.card.i);
    c.x = Math.round(d.card.x0 + (e.clientX - d.sx) / cam.s); c.y = Math.round(d.card.y0 + (e.clientY - d.sy) / cam.s);
    if (r) { r.el.style.left = c.x + 'px'; r.el.style.top = c.y + 'px'; r.el.classList.add('lifted'); }
    hovered = null; near = nearOf(c); suggest = suggestOf(c); focusC = c; drawOverlay();
  }
  function cardDrop(d) {
    const c = L.cards[d.card.i], r = rendered.get(d.card.i);
    if (r) r.el.classList.remove('lifted');
    const slug = c.it.slug, sg = suggest;
    near = []; suggest = null; focusC = null;
    if (c.ghost) { c.ghost = false; GHOSTS.delete(slug); if (r) r.el.classList.remove('ghost'); }
    CON.pos.set(slug, [c.x, c.y]); CON.edited = true;
    // Dropped next to a save: they group. Dropped clear of its group: it leaves the group.
    const cur = CON.groups.find(g => g.slugs.includes(slug));
    if (sg) {
      if (cur && cur !== sg.join) cur.slugs = cur.slugs.filter(x => x !== slug);
      if (sg.join) { if (!sg.join.slugs.includes(slug)) sg.join.slugs.push(slug); }
      else { const other = CON.groups.find(g => g.slugs.includes(sg.with)); if (other) other.slugs = other.slugs.filter(x => x !== sg.with); CON.groups.push({ id: Math.random().toString(36).slice(2, 9), name: sg.name, slugs: [sg.with, slug] }); }
    } else if (cur) {
      const b = groupBox({ slugs: cur.slugs.filter(x => x !== slug) }), cx = c.x + c.w / 2, cy = c.y + c.h / 2;
      if (!b || cx < b.x - 60 || cx > b.x + b.w + 60 || cy < b.y - 60 || cy > b.y + b.h + 60) cur.slugs = cur.slugs.filter(x => x !== slug);
    }
    CON.groups = CON.groups.filter(g => g.slugs.length >= 2);
    L.hash = spatial(L.cards); renderConGroups();
    if (CON.id && store()) { conSig = ''; store().setMany([toStore(slug)]); store().setGroups(CON.groups); }
    shown = ''; scheduleLabel(); drawOverlay();
  }

  // What saves share (Layer 1 rules, the prototype's kinds): colour, style, looks (colour + style), kind, place, idea.
  const SIM = {
    place: { color: '#e8590c', w: 3.0 }, colour: { color: '#3b5bdb', w: 1.4 }, looks: { color: null, dash: [6, 5], w: 1.6 },
    kind: { color: '#7048e8', w: 0.8 }, idea: { color: '#2b8a3e', w: 1.5 }, style: { color: '#1098ad', w: 1.0 },
  };
  const SKIP = new Set(['website', 'design', 'web', 'page', 'site', 'home', 'app', 'online', 'free', 'new', 'best']);
  const nice = t => (t.charAt(0).toUpperCase() + t.slice(1)).replace(/-/g, ' ');
  const featCache = new Map();
  function feats(it) {
    let fs = featCache.get(it.slug); if (fs) return fs;
    const tags = (it.tags || []).slice().sort((a, b) => (b.weight || 0) - (a.weight || 0));
    const by = (cat, w) => tags.filter(t => t.category === cat && (t.weight || 0) >= w).map(t => String(t.tag).toLowerCase());
    fs = [];
    const cols = by('color', .3).slice(0, 2), sty = by('style', .5).slice(0, 3);
    cols.forEach(t => fs.push({ f: 'c:' + t, type: 'colour', tag: t }));
    sty.forEach(t => fs.push({ f: 's:' + t, type: 'style', tag: t }));
    if (cols[0] && sty[0]) fs.push({ f: 'l:' + cols[0] + '|' + sty[0], type: 'looks', tag: cols[0] + ', ' + sty[0] });
    const fm = by('format', .4)[0]; if (fm && fm !== 'website') fs.push({ f: 'k:' + fm, type: 'kind', tag: fm });
    by('location', .3).slice(0, 1).forEach(t => fs.push({ f: 'p:' + t, type: 'place', tag: t }));
    const dom = String(it.domain || '').split('.')[0];
    by('subject', .6).filter(t => !SKIP.has(t) && t !== dom).slice(0, 4).forEach(t => fs.push({ f: 'i:' + t, type: 'idea', tag: t }));
    featCache.set(it.slug, fs); return fs;
  }
  let INV = null, invN = 0;
  function inv() { const all = App.items(); if (INV && invN === all.length) return INV; INV = new Map(); invN = all.length; all.forEach(it => feats(it).forEach(x => INV.set(x.f, (INV.get(x.f) || 0) + 1))); return INV; }
  // how strongly two saves are related, and the strongest thing they share
  function rel(a, b) {
    const I = inv(), fb = new Set(feats(b).map(x => x.f)), N = invN, cap = N * .5;
    let sc = 0, best = null, bw = 0;
    feats(a).forEach(x => { if (!fb.has(x.f)) return; const n = I.get(x.f) || 1; if (n > cap) return; const w = SIM[x.type].w * Math.log(1 + N / n); sc += w; if (w > bw) { bw = w; best = x; } });
    return { s: sc, best };
  }
  let near = [], suggest = null, focusC = null;
  const NEAR = 640, SNAP = 56;
  function nearOf(c) {
    const out = [];
    L.cards.forEach(b => {
      if (b === c || b.ghost) return;
      const d = Math.hypot(b.x + b.w / 2 - c.x - c.w / 2, b.y + b.h / 2 - c.y - c.h / 2); if (d > NEAR) return;
      const r = rel(c.it, b.it); if (r.s >= 1.8 && r.best) out.push({ b, d, r });
    });
    return out.sort((p, q) => p.d - q.d).slice(0, 8);
  }
  function suggestOf(c) {
    let best = null;
    L.cards.forEach(m => {
      if (m === c || m.ghost) return;
      const gx = Math.max(0, m.x - (c.x + c.w), c.x - (m.x + m.w)), gy = Math.max(0, m.y - (c.y + c.h), c.y - (m.y + m.h)), g = Math.hypot(gx, gy);
      if (g <= SNAP && (!best || g < best.g)) best = { m, g };
    });
    if (!best) return null;
    const slug = c.it.slug, mine = CON.groups.find(g => g.slugs.includes(slug)), theirs = CON.groups.find(g => g.slugs.includes(best.m.it.slug));
    if (theirs && theirs === mine) return null;
    const slugs = theirs ? theirs.slugs.filter(x => x !== slug).concat(slug) : [best.m.it.slug, slug];
    let name = theirs ? theirs.name : null;
    if (!name) { const r = rel(c.it, best.m.it); name = r.best ? nice(r.best.tag) : 'New group'; }
    return { slugs, name, join: theirs || null, with: best.m.it.slug };
  }
  function groupBox(g) {
    let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
    g.slugs.forEach(slug => { const i = L.bySlug.get(slug); if (i == null) return; const c = L.cards[i]; x0 = Math.min(x0, c.x); y0 = Math.min(y0, c.y); x1 = Math.max(x1, c.x + c.w); y1 = Math.max(y1, c.y + c.h); });
    return x0 === Infinity ? null : { x: x0, y: y0, w: x1 - x0, h: y1 - y0 };
  }
  // A group's pills: its name, at most two things every member shares, and one maybe-related save.
  const metaCache = new Map();
  function groupMeta(g) {
    const sig = g.slugs.join(',') + '|' + g.name + '|' + (g.no || []).join(',');
    const hit = metaCache.get(g.id); if (hit && hit.sig === sig) return hit.m;
    let common = null;
    g.slugs.forEach(slug => { const it = App.item(slug); if (!it) return; const m = new Map(feats(it).map(x => [x.f, x])); if (!common) common = m; else common.forEach((v, k) => { if (!m.has(k)) common.delete(k); }); });
    const traits = [...(common ? common.values() : [])].sort((a, b) => SIM[b.type].w - SIM[a.type].w).filter(x => x.tag.toLowerCase() !== g.name.toLowerCase()).slice(0, 2);
    const want = new Map(); g.slugs.forEach(slug => { const it = App.item(slug); if (it) feats(it).forEach(x => want.set(x.f, (want.get(x.f) || 0) + SIM[x.type].w)); });
    let best = null;
    for (const it of App.items()) {
      if (CON.pos.has(it.slug) || (g.no || []).includes(it.slug)) continue;
      let sc = 0, n = 0; for (const x of feats(it)) { const w = want.get(x.f); if (w) { sc += w; n++; } }
      if (n >= 2 && (!best || sc > best.s)) best = { it, s: sc };
    }
    const m = { traits, maybe: best && best.s >= Math.max(3, g.slugs.length * .35) ? best.it : null };
    metaCache.set(g.id, { sig, m }); return m;
  }
  const shortT = t => { t = String(t || '').split(/\s[|•·–—-]\s/)[0].trim(); if (t.length <= 24) return t; const c = t.slice(0, 24), sp = c.lastIndexOf(' '); return (sp > 10 ? c.slice(0, sp) : c) + '…'; };
  let cgEls = [];
  function renderConGroups() {
    const box = ov.querySelector('.tg-cgs'); box.innerHTML = ''; cgEls = [];
    if (VIEW !== 'con' || !CON) return;
    box.innerHTML = CON.groups.map((g, i) => {
      const m = groupMeta(g);
      return `<div class="tg-cg" data-g="${i}"><button type="button" class="tg-cp nm" data-act="grab" title="Drag to move the group, click to rename">${esc(g.name)}</button>` +
        m.traits.map(x => `<span class="tg-cp tr"><i style="background:${SIM[x.type].color || 'var(--text-secondary)'}"></i>${esc(nice(x.tag))}</span>`).join('') +
        (m.maybe ? `<button type="button" class="tg-cp mb" data-act="maybe" title="Shares a few things with this group. Click to add it.">+ Maybe: ${esc(shortT(m.maybe.title || m.maybe.domain))}</button><button type="button" class="tg-cp mx" data-act="nomaybe" aria-label="Not related">×</button>` : '') + '</div>';
    }).join('');
    cgEls = [...box.children];
  }
  function persistCon(slugs) { if (CON.id && store()) { conSig = ''; if (slugs && slugs.length) store().setMany(slugs.map(toStore)); store().setGroups(CON.groups); } }
  function bindConGroups() {
    const box = ov.querySelector('.tg-cgs');
    box.addEventListener('click', e => {
      const b = e.target.closest('[data-act]'), row = e.target.closest('.tg-cg'); if (!b || !row) return;
      const g = CON.groups[+row.dataset.g], m = groupMeta(g);
      if (b.dataset.act === 'maybe' && m.maybe) {
        const bx = groupBox(g), it = m.maybe, h = hOf(it);
        let p = [Math.round(bx.x + bx.w + 24), Math.round(bx.y)];
        const hit = L.cards.some(c => !c.ghost && p[0] < c.x + c.w && p[0] + COL > c.x && p[1] < c.y + c.h && p[1] + h > c.y);
        if (hit) p = loosePlace([it], [hdrBox(), ...L.cards.map(c => ({ x: c.x, y: c.y, w: c.w, h: c.h }))], 3, 0).get(it.slug) || p;
        CON.pos.set(it.slug, p); g.slugs.push(it.slug); CON.edited = true;
        clearCards(); L = conLayout(); render(); renderConGroups(); persistCon([it.slug]); shown = ''; scheduleLabel();
        const i = L.bySlug.get(it.slug); if (i != null) glow(L.cards[i]);
      } else if (b.dataset.act === 'nomaybe' && m.maybe) { (g.no = g.no || []).push(m.maybe.slug); renderConGroups(); drawOverlay(); }
    });
    // drag a group by its name; a click on the name renames it
    box.addEventListener('pointerdown', e => {
      const b = e.target.closest('[data-act=grab]'), row = e.target.closest('.tg-cg'); if (!b || !row || b.isContentEditable) return;
      e.stopPropagation(); e.preventDefault();
      const g = CON.groups[+row.dataset.g], sx = e.clientX, sy = e.clientY, from = g.slugs.map(slug => [slug, ...CON.pos.get(slug)]);
      let moved = false; b.setPointerCapture(e.pointerId);
      b.onpointermove = ev => {
        if (!moved && Math.hypot(ev.clientX - sx, ev.clientY - sy) < 4) return; moved = true;
        const dx = (ev.clientX - sx) / cam.s, dy = (ev.clientY - sy) / cam.s;
        from.forEach(([slug, x, y]) => { const p = [Math.round(x + dx), Math.round(y + dy)]; CON.pos.set(slug, p); const i = L.bySlug.get(slug); if (i == null) return; const c = L.cards[i]; c.x = p[0]; c.y = p[1]; const r = rendered.get(i); if (r) { r.el.style.left = c.x + 'px'; r.el.style.top = c.y + 'px'; } });
        drawOverlay();
      };
      b.onpointerup = () => {
        b.onpointermove = b.onpointerup = null;
        if (moved) { CON.edited = true; L.hash = spatial(L.cards); persistCon(g.slugs); shown = ''; scheduleLabel(); return; }
        b.contentEditable = 'plaintext-only'; b.focus(); document.getSelection().selectAllChildren(b);
        const done = ok => { b.onblur = b.onkeydown = null; b.contentEditable = 'false'; const t = b.textContent.trim(); if (ok && t && t !== g.name) { g.name = t; CON.edited = true; persistCon(); } renderConGroups(); drawOverlay(); };
        b.onkeydown = ev => { ev.stopPropagation(); if (ev.key === 'Enter') { ev.preventDefault(); done(true); } if (ev.key === 'Escape') done(false); };
        b.onblur = () => done(true);
      };
    });
  }
  // Lines, group tints and the dotted "drop to group" box, in screen space so they stay thin at any zoom.
  let lctx = null;
  let cgFor = null;
  function drawCon() {
    const cv = root.querySelector('#tg-lines'); if (!cv) return;
    if (VIEW === 'con' && CON && cgFor !== L) { cgFor = L; renderConGroups(); }
    if (VIEW !== 'con' && cgEls.length) { cgFor = null; renderConGroups(); }
    if (!lctx) lctx = cv.getContext('2d');
    const dpr = devicePixelRatio || 1;
    if (cv.width !== Math.round(VW * dpr) || cv.height !== Math.round(VH * dpr)) { cv.width = Math.round(VW * dpr); cv.height = Math.round(VH * dpr); cv.style.width = VW + 'px'; cv.style.height = VH + 'px'; }
    lctx.setTransform(dpr, 0, 0, dpr, 0, 0); lctx.clearRect(0, 0, VW, VH);
    const on = VIEW === 'con' && !zoomed && CON;
    cgEls.forEach(el => { el.style.display = 'none'; });
    if (zoomed || (!on && hovered == null)) return;
    const css = getComputedStyle(root), accent = css.getPropertyValue('--accent').trim() || '#e5e1de', ink = css.getPropertyValue('--text').trim() || '#eee', F = frameBox();
    const R = (x, y, w, h) => { const [a, b] = toScreen(x, y); return [a, b, w * cam.s, h * cam.s]; };
    if (on) CON.groups.forEach((g, i) => {
      const b = groupBox(g); if (!b) return;
      const [x, y, w, h] = R(b.x - 16, b.y - 16, b.w + 32, b.h + 32);
      if (x > VW || y > VH || x + w < 0 || y + h < 0) return;
      lctx.fillStyle = accent; lctx.globalAlpha = .07; lctx.beginPath(); lctx.roundRect(x, y, w, h, 14); lctx.fill(); lctx.globalAlpha = 1;
      const el = cgEls[i]; if (!el) return;
      el.style.display = ''; el.style.transform = `translate(${Math.max(x, F.l + 12)}px,${Math.max(y - 32, F.t + 12)}px)`;
    });
    if (on && suggest) {
      const b = groupBox({ slugs: suggest.slugs }); if (b) {
        const [x, y, w, h] = R(b.x - 16, b.y - 16, b.w + 32, b.h + 32);
        lctx.strokeStyle = accent; lctx.lineWidth = 2; lctx.setLineDash([6, 5]); lctx.beginPath(); lctx.roundRect(x, y, w, h, 14); lctx.stroke(); lctx.setLineDash([]);
        lctx.globalAlpha = .06; lctx.fillStyle = accent; lctx.fill(); lctx.globalAlpha = 1;
        tag(x + w / 2, y - 14, (suggest.join ? 'Drop to add to ' : 'Drop to group · ') + suggest.name, accent, css.getPropertyValue('--accent-contrast').trim() || '#4f3422');
      }
    }
    // lines: while dragging (Free), to nearby saves that share something; otherwise, in every
    // arrangement, from the save under the pointer (or finger) to its 3 closest saves on screen,
    // each labelled with what they share (Arjun, Dec 2 2026: nothing shows at rest).
    let lines = [];
    if (on && drag && drag.card && drag.moved) lines = near.map(n => ({ a: L.cards[drag.card.i], b: n.b, r: n.r, al: Math.max(.3, 1 - n.d / NEAR), lab: n.d < NEAR * .65 }));
    else if (hovered != null && L.cards[hovered] && !L.cards[hovered].ghost) {
      const a = L.cards[hovered], out = [];
      for (const j of query(viewRect(0))) {
        const b = L.cards[j]; if (b === a || b.ghost || (matchSet && !matchSet.has(b.it.slug))) continue;
        const r = rel(a.it, b.it); if (r.s >= 1.8 && r.best) out.push({ a, b, r });
      }
      lines = out.sort((p, q) => q.r.s - p.r.s).slice(0, 3).map(l => ({ ...l, al: .95, lab: true }));
    }
    lines.forEach(l => {
      const d = SIM[l.r.best.type], col = d.color || ink;
      const [ax, ay] = edge(l.a, l.b), [bx, by] = edge(l.b, l.a);
      lctx.globalAlpha = l.al; lctx.strokeStyle = col; lctx.fillStyle = col; lctx.lineWidth = 1.6; lctx.setLineDash(d.dash || []);
      lctx.beginPath(); lctx.moveTo(ax, ay); lctx.lineTo(bx, by); lctx.stroke(); lctx.setLineDash([]);
      [[ax, ay], [bx, by]].forEach(([x, y]) => { lctx.beginPath(); lctx.arc(x, y, 3, 0, 7); lctx.fill(); });
      lctx.globalAlpha = 1;
      if (l.lab && Math.hypot(bx - ax, by - ay) > 90) tag((ax + bx) / 2, (ay + by) / 2, nice(l.r.best.tag), col, '#fff');
    });
    function edge(a, b) {   // where the line from a's centre towards b's centre leaves a
      const [x, y, w, h] = R(a.x, a.y, a.w, a.h), [bx, by, bw, bh] = R(b.x, b.y, b.w, b.h);
      const cx = x + w / 2, cy = y + h / 2, dx = bx + bw / 2 - cx, dy = by + bh / 2 - cy;
      const k = Math.min(Math.abs((w / 2) / (dx || 1e-6)), Math.abs((h / 2) / (dy || 1e-6)), 1);
      return [cx + dx * k, cy + dy * k];
    }
    function tag(x, y, text, bg, fg) {
      lctx.font = '500 11px Karst, system-ui, sans-serif';
      const tw = lctx.measureText(text).width + 16;
      lctx.fillStyle = bg; lctx.beginPath(); lctx.roundRect(x - tw / 2, y - 10, tw, 20, 10); lctx.fill();
      lctx.fillStyle = fg; lctx.textAlign = 'center'; lctx.textBaseline = 'middle'; lctx.fillText(text, x, y + .5);
    }
  }
  // Full view's "Add to canvas": on or off the canvas Constellation shows.
  function toggleOnCon(it) {
    if (CON.pos.has(it.slug)) {
      CON.pos.delete(it.slug); CON.groups.forEach(g => { g.slugs = g.slugs.filter(x => x !== it.slug); }); CON.groups = CON.groups.filter(g => g.slugs.length >= 2); CON.edited = true;
      if (CON.id && store()) { conSig = ''; store().remove(it.slug); }
      App.toast && App.toast(`Taken off “${CON.name}”`);
    } else {
      const p = loosePlace([it], [hdrBox(), ...L.cards.filter(c => !c.ghost).map(c => ({ x: c.x, y: c.y, w: c.w, h: c.h }))], 11).get(it.slug) || [0, (Lcal || L).HH];
      CON.pos.set(it.slug, p); CON.edited = true; persistCon([it.slug]);
      App.toast && App.toast(`Added to “${CON.name}”`);
    }
    shown = ''; renderConGroups();
  }
  // A new save while Constellation shows: it lands in the middle of the view.
  let newestSeen = null;
  function noteNewSave() {
    const it = App.items()[0]; if (!it) return;
    const fresh = newestSeen && it.slug !== newestSeen && Date.now() - Date.parse(it.added_at) < 120000;
    newestSeen = it.slug;
    if (!fresh || CON.pos.has(it.slug)) return;
    CON.pos.set(it.slug, [Math.round(cam.x - COL / 2), Math.round(cam.y - hOf(it) / 2)]); CON.edited = true; persistCon([it.slug]);
  }
  async function conMenuAct(b) {
    const S = store(), a = b.dataset.con;
    if (a === 'fresh') {   // this week's saves join the view, laid out loosely around what is there
      const add = thisWeek().filter(it => !CON.pos.has(it.slug)); if (!add.length) return;
      const avoid = [hdrBox(), ...L.cards.filter(c => !c.ghost).map(c => ({ x: c.x, y: c.y, w: c.w, h: c.h }))];
      morphTo(() => { loosePlace(add, avoid, 45).forEach((p, slug) => CON.pos.set(slug, p)); CON.edited = true; persistCon(add.map(it => it.slug)); L = conLayout(); });
      fitCon(false, 600); shown = ''; scheduleLabel(); return;
    }
    if (!S) return;
    if (a === 'del') { if (!confirm(`Delete the view “${CON.name}”? Its saves stay in Senapso.`)) return; conSig = ''; await S.remove_(); SHOW = 'all'; localStorage.setItem(SHOW_KEY, 'all'); setArrange('time'); }
  }

  function setActive(on) {
    if (on === active) return;
    active = on;
    html.classList.toggle('view-calendar', on);
    const af = document.getElementById('active-filters');
    if (!on) { closeMenu(); leaveItem(); showSugg(false); html.classList.remove('tg-on'); if (af && afHome) afHome.after(af); const fb = document.getElementById('folders-btn'); if (fb && fbHome) fbHome.after(fb); return; }
    if (!root) build();
    html.classList.add('tg-on');
    // applied filters sit beside the pill, top-left: they explain what is in view
    if (af) { if (!afHome) afHome = document.querySelector('.content-inner > .header'); topEl.appendChild(af); }
    // Folders leads the top bar (Arjun, Dec 2 2026): Folders, the view pill, then the
    // pill the view needs. The bottom bar keeps search, filters and add.
    const fb = document.getElementById('folders-btn');
    if (fb) { if (!fbHome) fbHome = fb.previousElementSibling; topEl.prepend(fb); }
    measure(); placeFrame();
    if (YEAR == null) {
      YEAR = homeWeek()[0];
      if (!ARR) ARR = wantView() === 'con' ? 'free' : 'time';   // before Dec 2026: Calendar / Constellation
      if (wantView() === 'con') { VIEW = 'con'; const S = store(); if (S) SHOW = S.id(); }
      else if (ARR === 'free') ARR = 'time';
      if (VIEW !== 'con' && ARR === 'kind') VIEW = 'kind';
      refreshShow(); pickYear();
      root.classList.toggle('con', VIEW === 'con'); root.classList.toggle('kind', VIEW === 'kind');
      layout(); renderGroups(); lastSig = itemsSig();
      updateMatch();
      if (VIEW === 'con') fitCon(true);
      else if (VIEW === 'kind') fitKind(true);
      else if (L.senapso && SHOW === 'all') fillSenapso(true); else { cam.s = minS(); apply(); }
      const restored = App.openSlug && App.openSlug();
      if (!openFromURL(true) && restored) { const i = L.bySlug.get(restored); if (i != null) fillItem(i, true); }
      addEventListener('popstate', () => { if (active) openFromURL(false); });
    } else {
      relayout(false);
      // Animated switch back from Constellation.
      if (!RM && root.animate) root.animate([{ opacity: 0, transform: 'scale(.97)' }, { opacity: 1, transform: 'none' }], { duration: 260, easing: 'cubic-bezier(.2,.8,.2,1)' });
    }
  }
  function wantActive() { return true; }
  const wantView = () => html.classList.contains('view-con') ? 'con' : 'cal';
  function init() {
    App = window.SenapsoApp; if (!App) return;
    setActive(wantActive());
    new MutationObserver(() => { setActive(wantActive()); if (active && YEAR != null) { const w = wantView(); if (w === 'con' && VIEW !== 'con') setView('con'); else if (w !== 'con' && VIEW === 'con') setView(ARR === 'kind' ? 'kind' : 'cal'); } }).observe(html, { attributes: true, attributeFilter: ['class'] });
    document.addEventListener('senapso:canvas', () => {
      if (!active || (drag && drag.card)) return;
      if (VIEW === 'con') { reloadCon(); return; }
      if (SHOW === 'all') return;
      const before = SHOWSET ? SHOWSET.size : -1; refreshShow();
      // The view's saves arrived (or changed): open on a year that holds them.
      if (SHOWSET && SHOWSET.size !== before) { pickYear(); clearCards(); layout(); renderGroups(); apply(); shown = ''; scheduleLabel(); }
    });
    document.addEventListener('senapso:canvas-focus', e => { const slug = e.detail && e.detail.slug; if (!slug) return; const go = () => { const i = L.bySlug.get(slug); if (i != null) { const c = L.cards[i]; unfill(); flyTo(c.x + c.w / 2, c.y + c.h / 2, outS(c), 700, () => glow(c)); } }; if (VIEW !== 'con') { html.classList.add('view-con'); setTimeout(go, 760); } else go(); });
    document.addEventListener('senapso:results', () => { clearTimeout(relayT); relayT = setTimeout(() => relayout(true), 120); });
    document.addEventListener('senapso:themechange', () => { if (active && painting) render(); });
    document.addEventListener('senapso:selection', () => { if (active) paintSelected(); });
    document.addEventListener('senapso:loaded', () => { if (active && L) drawOverlay(); });
    let rz;
    const onResize = () => { clearTimeout(rz); rz = setTimeout(() => { if (!active) return; const z = zoomed; measure(); placeFrame(); if (z && z.i >= 0) { refit(); syncActs(); return; } clearCards(); layout(); renderGroups(); if (z) refit(); else { clampCam(); apply(); } }, 120); };
    addEventListener('resize', onResize);
    const pc = document.getElementById('panels-container');
    if (pc && window.ResizeObserver) new ResizeObserver(onResize).observe(pc);
    setInterval(() => {   // taglines in the Senapso card, one every 4 s
      if (!active) return;
      const otg = ov.querySelector('.tg-otg'); if (otg.style.display === 'none') return;
      const next = () => { tagI = (tagI + 1) % TAGS.length; otg.textContent = TAGS[tagI]; };
      if (RM) { next(); return; }
      otg.classList.add('out'); setTimeout(() => { next(); otg.classList.remove('out'); }, 400);
    }, 4000);
    window.SenapsoCalendar = { showPicture: showPictureBySlug, shownPath: slug => { const p = zoomed && zoomed.i >= 0 && zoomed.slug === slug && shownImg.get(slug); return p ? p.path : null; }, _debug: () => ({ L, cam, rendered: rendered.size, painting }), openItem: slug => { const i = L && L.bySlug.get(slug); if (i == null) return false; fillItem(i); return true; }, closeItem: () => zoomOutItem(), showView: id => setShow(id), flyToItem: slug => { const i = L && L.bySlug.get(slug); if (i == null) return false; const c = L.cards[i]; unfill(); flyTo(c.x + c.w / 2, c.y + c.h / 2, outS(c), 700, () => glow(c)); return true; }, active: () => active };
  }
  if (window.SenapsoApp) init();
  else document.addEventListener('senapso:ready', init, { once: true });
})();
