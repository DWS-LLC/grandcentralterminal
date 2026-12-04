// gct in a browser: the daemon's canvas, every pane where the Mac puts it.
//
//   page ──wss /ws──► gctd       first message: the token ("ok" back)
//                                then gct frames, both ways
//
//   frame = u32 BE length ‖ tag ‖ JSON
//                              ‖ 16-byte pane id ‖ bytes   (input/output/replay)
//
//   #viewport                     screen px, dotted
//   ├── #world   camera           world points, y flipped (gct is y-up)
//   │   ├── groups                tinted frames around their members
//   │   ├── cables                parent ──► child
//   │   └── panes                 titlebar + xterm scaled into the rect
//   └── #huds                     docked to screen corners, ignore the camera
//
// A pane attaches at the grid the canvas gave it, so the pty keeps its size,
// and xterm is scaled into the rect. Panes attach once they scroll into view.
'use strict';

const PROTO = 13;
const TAG = {
  hello: 1, createPane: 2, attachPane: 3, inputPane: 4, closePane: 7, renamePane: 8, movePane: 11,
  welcome: 64, paneCreated: 65, paneMeta: 66, outputPane: 67, paneExit: 68, paneList: 69,
  errorReply: 70, groupCreated: 71, groupMeta: 72, groupExit: 73, paneFocus: 75, replayPane: 77,
};
const DATA_TAGS = new Set([TAG.inputPane, TAG.outputPane, TAG.replayPane]);
const ID_BYTES = 16;
const HEADER_BYTES = 4;

// The web door's close codes (net/src/web.rs).
const CLOSE_BAD_TOKEN = 4001;
const CLOSE_NO_TOKEN = 4003;
const CLOSE_TOKEN_CHANGED = 4004;
const LOGIN_OK = 'ok';

// Grid.swift's fallback, until a canvas reports its cell size.
const CELLS_FALLBACK = { cellW: 8, cellH: 17, chromeW: 8, chromeH: 39 };
const MIN_CELLS = 20;
const NEW_PANE = { cols: 100, rows: 30 };
const FONT = { family: 'ui-monospace, SFMono-Regular, Menlo, monospace', size: 14 };

// GroupGeometry (Overlap.swift): member union, padded, title on top.
const GROUP = { pad: 16, clearance: 22 };

// xterm's default ANSI 16, standing in for the Mac's ghostty theme.
const ANSI = [
  '#2e3436', '#cc0000', '#4e9a06', '#c4a000', '#3465a4', '#75507b', '#06989a', '#d3d7cf',
  '#555753', '#ef2929', '#8ae234', '#fce94f', '#729fcf', '#ad7fa8', '#34e2e2', '#eeeeec',
];
const PALETTE_PREFIX = 'palette:';

// CanvasCables.swift: hued ANSI slots, lifted toward white, 3pt or 2px.
const CABLE = { slots: [1, 2, 3, 4, 5, 6, 9, 10, 11, 12, 13, 14], lift: 0.3, width: 3, minPx: 2, reach: 0.35, sag: 0.12 };

const ZOOM = { min: 0.05, max: 4, wheel: 0.01, margin: 24 };
const DOT_PX = 24;
const DOT_MIN_PX = 10;
const LINE_PX = 16;
const TAP_PX = 6;
const DOUBLE_TAP_MS = 400;
// Panes this far past the screen edge (share of the screen) attach early.
const ATTACH_AHEAD = 0.5;
// HUDs shrink to keep this gap on screens smaller than they are.
const HUD_GAP = 8;

const RETRY_MS = 2000;
const NOTE_MS = 4000;
const TOKEN_KEY = 'gct.token';

const KEYS = {
  esc: '\x1b', tab: '\t', 'ctrl-c': '\x03', pipe: '|', tilde: '~',
  up: '\x1b[A', down: '\x1b[B', right: '\x1b[C', left: '\x1b[D',
};

// What a redraw touches: the camera alone, or every pane, group and cable.
const Draw = Object.freeze({ camera: 1, scene: 2 });
const Gesture = Object.freeze({ none: 0, pan: 1, drag: 2, pinch: 3 });
const Zoom = Object.freeze({ keep: 0, fit: 1 });

const $ = (id) => document.getElementById(id);
const enc = new TextEncoder();
const dec = new TextDecoder();
const SVG_NS = 'http://www.w3.org/2000/svg';

const state = {
  ws: null,
  token: '',
  joined: false,        // logged in at least once this visit
  inbox: new Uint8Array(0),
  cells: CELLS_FALLBACK,
  views: new Map(),     // pane id ─► view
  groups: new Map(),    // group id ─► GroupMeta
  focus: null,          // focused pane id
  cam: { x: 0, y: 0, z: 1 },  // world point (y flipped) at the screen's top left
  framed: false,        // camera fit to the panes once this visit
  glyph: null,          // one xterm cell, css px at FONT.size
  reqID: null,          // our createPane, to focus when it lands
  ctrl: false,          // sticky ctrl from the key bar
  pending: 0,           // Draw bits waiting on the next frame
};

const gest = { mode: Gesture.none, pointers: new Map(), start: null, cam: null, view: null, rect: null, moved: false, pinch: null };

function make(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) {
    e.className = cls;
  }
  if (text) {
    e.textContent = text;
  }
  return e;
}

const layers = {
  groups: make('div', 'layer'),
  cables: document.createElementNS(SVG_NS, 'svg'),
  panes: make('div', 'layer'),
};
layers.cables.classList.add('cables');
$('world').append(layers.groups, layers.cables, layers.panes);

// ── Wire ──────────────────────────────────────────────────────────────

function frame(tag, body) {
  const out = new Uint8Array(HEADER_BYTES + 1 + body.length);
  new DataView(out.buffer).setUint32(0, 1 + body.length);
  out[HEADER_BYTES] = tag;
  out.set(body, HEADER_BYTES + 1);
  return out;
}

function send(tag, json) {
  if (state.ws?.readyState !== WebSocket.OPEN) {
    return;
  }
  state.ws.send(frame(tag, enc.encode(JSON.stringify(json))));
}

function sendData(tag, id, bytes) {
  if (state.ws?.readyState !== WebSocket.OPEN) {
    return;
  }
  const body = new Uint8Array(ID_BYTES + bytes.length);
  body.set(idBytes(id), 0);
  body.set(bytes, ID_BYTES);
  state.ws.send(frame(tag, body));
}

// "DEADBEEF-…" ⇄ 16 bytes, the way Swift's UUID writes them.
function idBytes(id) {
  const hex = id.replace(/-/g, '');
  return Uint8Array.from({ length: ID_BYTES }, (_, i) => parseInt(hex.substr(i * 2, 2), 16));
}

function idString(b) {
  const h = Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('').toUpperCase();
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

// WebSocket messages are byte chunks, not frames: buffer, then cut.
function ingest(chunk) {
  const merged = new Uint8Array(state.inbox.length + chunk.length);
  merged.set(state.inbox, 0);
  merged.set(chunk, state.inbox.length);

  let at = 0;
  while (merged.length - at >= HEADER_BYTES) {
    const len = new DataView(merged.buffer, at).getUint32(0);
    if (merged.length - at - HEADER_BYTES < len) {
      break;
    }
    const payload = merged.subarray(at + HEADER_BYTES, at + HEADER_BYTES + len);
    at += HEADER_BYTES + len;
    dispatch(payload);
  }
  state.inbox = merged.slice(at);
}

function dispatch(p) {
  const tag = p[0];
  if (DATA_TAGS.has(tag)) {
    output(tag, idString(p.subarray(1, 1 + ID_BYTES)), p.slice(1 + ID_BYTES));
    return;
  }

  let msg;
  try {
    msg = JSON.parse(dec.decode(p.subarray(1)));
  } catch {
    return;
  }
  switch (tag) {
    case TAG.welcome:
    case TAG.paneList:
      welcome(msg);
      break;
    case TAG.paneCreated:
      created(msg);
      break;
    case TAG.paneMeta:
      updated(msg);
      break;
    case TAG.paneExit:
      exited(msg);
      break;
    case TAG.groupCreated:
      grouped(msg.meta);
      break;
    case TAG.groupMeta:
      grouped(msg);
      break;
    case TAG.groupExit:
      state.groups.delete(msg.id);
      redraw(Draw.scene);
      break;
    case TAG.paneFocus:
      focusOn(msg.id, Zoom.fit);
      break;
    case TAG.errorReply:
      note(msg.message);
      break;
  }
}

// ── Connection ────────────────────────────────────────────────────────

function connect() {
  const ws = new WebSocket(`wss://${location.host}/ws`);
  ws.binaryType = 'arraybuffer';
  state.ws = ws;
  state.inbox = new Uint8Array(0);

  ws.onopen = () => ws.send(state.token);
  ws.onmessage = (e) => {
    if (typeof e.data === 'string') {
      if (e.data === LOGIN_OK) {
        loggedIn();
      }
      return;
    }
    ingest(new Uint8Array(e.data));
  };
  ws.onclose = (e) => {
    if (state.ws !== ws) {
      return;
    }
    state.ws = null;
    if (e.code === CLOSE_BAD_TOKEN || e.code === CLOSE_NO_TOKEN || e.code === CLOSE_TOKEN_CHANGED) {
      forget();
      showLogin(e.reason);
      return;
    }
    // Never got in: say so instead of retrying behind a blank page.
    if (!state.joined) {
      showLogin("can't reach the daemon");
      return;
    }
    note('connection lost; retrying');
    setTimeout(connect, RETRY_MS);
  };
}

function loggedIn() {
  state.joined = true;
  if ($('remember').checked) {
    localStorage.setItem(TOKEN_KEY, state.token);
  }
  $('login').hidden = true;
  $('app').hidden = false;
  send(TAG.hello, { version: PROTO });
}

function forget() {
  localStorage.removeItem(TOKEN_KEY);
  state.token = '';
  state.joined = false;
}

function showLogin(why) {
  $('app').hidden = true;
  $('login').hidden = false;
  $('login-note').textContent = why || '';
  $('token').focus();
}

// ── Session ───────────────────────────────────────────────────────────

// The whole canvas, on login and every reconnect: rebuilt from scratch,
// panes replay their history when they attach again.
function welcome(w) {
  if (w.cells) {
    state.cells = w.cells;
  }
  const was = state.focus;
  clearScene();
  for (const g of w.groups || []) {
    state.groups.set(g.id, g);
  }
  for (const m of w.panes || []) {
    makeView(m);
  }

  const back = state.views.get(was);
  if (back) {
    focusOn(back.id, Zoom.keep);
  }
  if (!state.framed) {
    state.framed = true;
    fitAll();
  }
  renderList();
  redraw(Draw.scene);
}

function created(c) {
  if (state.views.has(c.meta.id)) {
    updated(c.meta);
    return;
  }
  makeView(c.meta);
  renderList();
  redraw(Draw.scene);
  if (c.reqID && c.reqID === state.reqID) {
    state.reqID = null;
    // The view must be placed before it can be zoomed to.
    requestAnimationFrame(() => focusOn(c.meta.id, Zoom.fit));
  }
}

function updated(m) {
  const v = state.views.get(m.id);
  if (!v) {
    makeView(m);
    renderList();
    redraw(Draw.scene);
    return;
  }

  // A title update mid-drag must not snap the pane back.
  const dragging = gest.mode === Gesture.drag && gest.view === v;
  v.meta = dragging ? { ...m, rect: v.meta.rect } : m;
  if (v.id === state.focus) {
    title(label(m));
  }
  renderList();
  redraw(Draw.scene);
}

function exited(x) {
  const v = state.views.get(x.id);
  if (!v) {
    return;
  }
  if (x.kept) {
    v.meta.exited = true;
    redraw(Draw.scene);
    return;
  }
  dropView(v);
  renderList();
  redraw(Draw.scene);
}

function grouped(g) {
  state.groups.set(g.id, g);
  redraw(Draw.scene);
}

function output(tag, id, bytes) {
  const v = state.views.get(id);
  if (!v) {
    return;
  }
  if (tag !== TAG.replayPane) {
    v.xterm.write(bytes);
    return;
  }
  // History, not live: the queries in it were answered long ago.
  v.replaying = true;
  v.xterm.write(bytes, () => { v.replaying = false; });
}

function label(m) {
  return m.name || m.title || m.proc || m.cwd.split('/').pop() || m.cwd;
}

// ── Pane views ────────────────────────────────────────────────────────
//
//   .pane ─┬─ .bar      name, ×          drag to move, double-click to rename
//          ├─ .term     xterm, scaled into the rect
//          └─ .shield   eats the pointer until the pane is focused, so a
//                       drag across a pane pans instead of selecting text

function makeView(meta) {
  const el = make('div', 'pane');
  const bar = make('div', 'bar');
  const name = make('span', 'name');
  const close = make('button', 'close', '×');
  const area = make('div', 'term');
  const host = make('div', 'host');
  const shield = make('div', 'shield');
  bar.append(name, close);
  area.append(host);
  el.append(bar, area, shield);
  el.dataset.id = meta.id;
  (meta.hud ? $('huds') : layers.panes).append(el);

  const xterm = new Terminal({
    fontFamily: FONT.family,
    fontSize: FONT.size,
    scrollback: 5000,
    theme: { background: '#16181d' },
  });
  const v = { id: meta.id, meta, el, name, area, host, shield, xterm, grid: gridOf(meta), scale: 1, attached: false, replaying: false };
  xterm.open(host);
  xterm.resize(v.grid.cols, v.grid.rows);
  hush(v);

  xterm.onData((s) => type(v.id, s));
  xterm.onBinary((s) => sendData(TAG.inputPane, v.id, Uint8Array.from(s, (ch) => ch.charCodeAt(0))));
  // The first paint is the first moment a cell can be measured.
  xterm.onRender(() => {
    if (!state.glyph) {
      redraw(Draw.scene);
    }
  });
  close.onclick = () => closePane(v);
  state.views.set(meta.id, v);
  return v;
}

// The Mac answers terminal queries too; two answers land in the program as
// typed garbage. Panes not focused here, and replayed history, stay quiet.
function hush(v) {
  const quiet = () => v.replaying || state.focus !== v.id;
  const p = v.xterm.parser;
  p.registerCsiHandler({ final: 'c' }, quiet);
  p.registerCsiHandler({ prefix: '>', final: 'c' }, quiet);
  p.registerCsiHandler({ final: 'n' }, quiet);
  p.registerCsiHandler({ prefix: '?', final: 'n' }, quiet);
  p.registerCsiHandler({ prefix: '?', intermediates: '$', final: 'p' }, quiet);
  p.registerCsiHandler({ prefix: '>', final: 'q' }, quiet);
  for (const osc of [4, 10, 11, 12]) {
    p.registerOscHandler(osc, (data) => data.includes('?') && quiet());
  }
}

function dropView(v) {
  v.xterm.dispose();
  v.el.remove();
  state.views.delete(v.id);
  if (state.focus === v.id) {
    state.focus = null;
    title('');
  }
}

function clearScene() {
  for (const v of [...state.views.values()]) {
    dropView(v);
  }
  state.groups.clear();
}

// The cells a pane holds, as the canvas sizes it: the world rect, or the
// HUD's screen size.
function gridOf(m) {
  const c = state.cells;
  const size = m.hud || m.rect;
  return {
    cols: Math.max(MIN_CELLS, Math.floor((size.w - c.chromeW) / c.cellW)),
    rows: Math.max(MIN_CELLS, Math.floor((size.h - c.chromeH) / c.cellH)),
  };
}

// PaneView's chrome: a border all round, the titlebar on top.
function chrome() {
  const border = state.cells.chromeW / 2;
  return { border, bar: state.cells.chromeH - border };
}

function placeView(v) {
  const m = v.meta;
  const box = m.hud ? hudBox(m.hud) : domRect(m.rect);
  const layer = m.hud ? $('huds') : layers.panes;
  if (v.el.parentNode !== layer) {
    layer.append(v.el);
  }

  v.el.classList.toggle('hud', Boolean(m.hud));
  v.el.classList.toggle('ended', Boolean(m.exited));
  v.el.classList.toggle('offline', Boolean(m.offline));
  v.name.textContent = m.host === 'local' ? label(m) : `${label(m)} · ${m.host}`;
  Object.assign(v.el.style, {
    left: `${box.left}px`,
    top: `${box.top}px`,
    width: `${box.w}px`,
    height: `${box.h}px`,
    transform: box.scale === 1 ? '' : `scale(${box.scale})`,
  });

  // Titlebar on top, terminal inside the border, shield over the terminal.
  const c = chrome();
  const inner = { left: `${c.border}px`, top: `${c.bar}px`, width: `${box.w - c.border * 2}px`, height: `${box.h - c.bar - c.border}px` };
  v.el.firstChild.style.height = `${c.bar}px`;
  Object.assign(v.area.style, inner);
  Object.assign(v.shield.style, inner);

  // The canvas resized it: follow. The canvas sends the pty its size.
  const g = gridOf(m);
  if (g.cols !== v.grid.cols || g.rows !== v.grid.rows) {
    v.grid = g;
    v.xterm.resize(g.cols, g.rows);
  }
  fitTerm(v, box.w - c.border * 2, box.h - c.bar - c.border);
}

// Scale xterm's natural size into `w`×`h`, aspect kept.
function fitTerm(v, w, h) {
  const g = glyph(v);
  if (!g) {
    return;
  }
  v.scale = Math.min(w / (v.grid.cols * g.w), h / (v.grid.rows * g.h));
  v.host.style.transform = `scale(${v.scale})`;
}

// One xterm cell in css px, measured once: every pane uses the same font.
function glyph(v) {
  if (state.glyph) {
    return state.glyph;
  }
  const screen = v.host.querySelector('.xterm-screen');
  if (!screen?.offsetWidth || !screen.offsetHeight) {
    return null;
  }
  state.glyph = { w: screen.offsetWidth / v.xterm.cols, h: screen.offsetHeight / v.xterm.rows };
  return state.glyph;
}

// World rect (y-up) ─► the world layer's css box (y-down).
function domRect(r) {
  return { left: r.x, top: -(r.y + r.h), w: r.w, h: r.h, scale: 1 };
}

// HudPlacement.resolve, in screen px; shrunk on screens it would not fit.
function hudBox(p) {
  const vp = $('viewport');
  const vw = vp.clientWidth;
  const vh = vp.clientHeight;
  const scale = Math.max(0.1, Math.min(1, (vw - HUD_GAP * 2) / p.w, (vh - HUD_GAP * 2) / p.h));
  const dx = Math.min(p.dx, HUD_GAP + (vw - HUD_GAP * 2 - p.w * scale));
  const dy = Math.min(p.dy, HUD_GAP + (vh - HUD_GAP * 2 - p.h * scale));
  const left = p.corner.endsWith('l') ? dx : vw - dx - p.w * scale;
  const top = p.corner.startsWith('t') ? dy : vh - dy - p.h * scale;
  return { left, top, w: p.w, h: p.h, scale };
}

function attach(v) {
  if (v.attached) {
    return;
  }
  v.attached = true;
  send(TAG.attachPane, { id: v.id, cols: v.grid.cols, rows: v.grid.rows });
}

// Attach what is on screen, or nearly: a phone never streams 40 panes.
function attachVisible() {
  const vp = $('viewport');
  const { x, y, z } = state.cam;
  const w = vp.clientWidth / z;
  const h = vp.clientHeight / z;
  const view = { left: x - w * ATTACH_AHEAD, top: y - h * ATTACH_AHEAD, w: w * (1 + ATTACH_AHEAD * 2), h: h * (1 + ATTACH_AHEAD * 2) };

  for (const v of state.views.values()) {
    if (v.attached) {
      continue;
    }
    if (!v.meta.hud && !overlaps(domRect(v.meta.rect), view)) {
      continue;
    }
    attach(v);
  }
}

function overlaps(a, b) {
  return a.left < b.left + b.w && b.left < a.left + a.w && a.top < b.top + b.h && b.top < a.top + a.h;
}

// ── Groups and cables ─────────────────────────────────────────────────

function renderGroups() {
  const out = [];
  for (const g of state.groups.values()) {
    const rects = g.members.map((id) => state.views.get(id)?.meta).filter((m) => m && !m.hud).map((m) => m.rect);
    if (rects.length === 0) {
      continue;
    }

    const b = domRect(groupBounds(rects));
    const el = make('div', 'group');
    el.style.setProperty('--group', groupColor(g));
    Object.assign(el.style, { left: `${b.left}px`, top: `${b.top}px`, width: `${b.w}px`, height: `${b.h}px` });
    const tag = make('div', 'label', g.name || '');
    tag.style.height = `${GROUP.clearance}px`;
    el.append(tag);
    out.push(el);
  }
  layers.groups.replaceChildren(...out);
}

function groupBounds(rects) {
  const minX = Math.min(...rects.map((r) => r.x));
  const minY = Math.min(...rects.map((r) => r.y));
  const maxX = Math.max(...rects.map((r) => r.x + r.w));
  const maxY = Math.max(...rects.map((r) => r.y + r.h));
  return {
    x: minX - GROUP.pad,
    y: minY - GROUP.pad,
    w: maxX - minX + GROUP.pad * 2,
    h: maxY - minY + GROUP.pad * 2 + GROUP.clearance,
  };
}

// GroupColor.resolve: a hex, "palette:N", or the name's hash.
function groupColor(g) {
  const spec = g.color;
  if (spec?.startsWith(PALETTE_PREFIX)) {
    return ANSI[(parseInt(spec.slice(PALETTE_PREFIX.length), 10) || 0) % ANSI.length];
  }
  if (spec && /^#?[0-9a-f]{3,8}$/i.test(spec)) {
    return spec.startsWith('#') ? spec : `#${spec}`;
  }
  return ANSI[fnv(g.name ?? g.id) % ANSI.length];
}

// String.gctHash: FNV-1a over the UTF-8 bytes.
function fnv(s) {
  let h = 2166136261;
  for (const b of enc.encode(s)) {
    h = Math.imul(h ^ b, 16777619) >>> 0;
  }
  return h;
}

function renderCables() {
  const out = [];
  for (const v of state.views.values()) {
    const p = state.views.get(v.meta.parent)?.meta;
    if (!p || p.hud || v.meta.hud) {
      continue;
    }
    const path = document.createElementNS(SVG_NS, 'path');
    path.setAttribute('d', cablePath(p.rect, v.meta.rect));
    path.setAttribute('stroke', cableColor(p, v.meta));
    out.push(path);
  }
  layers.cables.replaceChildren(...out);
}

// One palette slot per cable, hashed from "parent -> child".
function cableColor(p, c) {
  const slot = CABLE.slots[fnv(`${label(p)} -> ${label(c)}`) % CABLE.slots.length];
  return mix(ANSI[slot], '#ffffff', CABLE.lift);
}

function mix(a, b, t) {
  const rgb = (hex) => [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16));
  const [x, y] = [rgb(a), rgb(b)];
  return `rgb(${x.map((v, i) => Math.round(v + (y[i] - v) * t)).join(' ')})`;
}

// A sagging curve between the sides the two panes face each other on.
//   parent ─┐
//           ╰──╮
//              └─ child
function cablePath(a, b) {
  const pa = port(a, side(a, b));
  const pb = port(b, side(b, a));
  const len = Math.hypot(pb.x - pa.x, pb.y - pa.y);
  const reach = len * CABLE.reach;
  const sag = len * CABLE.sag;
  const c1 = { x: pa.x + pa.nx * reach, y: pa.y + pa.ny * reach + sag };
  const c2 = { x: pb.x + pb.nx * reach, y: pb.y + pb.ny * reach + sag };
  return `M${pa.x} ${pa.y} C${c1.x} ${c1.y} ${c2.x} ${c2.y} ${pb.x} ${pb.y}`;
}

// Cable.swift's side(of:facing:): across the wider gap, else toward center.
function side(r, o) {
  const gapX = Math.max(o.x - (r.x + r.w), r.x - (o.x + o.w));
  const gapY = Math.max(o.y - (r.y + r.h), r.y - (o.y + o.h));
  const dx = (o.x + o.w / 2) - (r.x + r.w / 2);
  const dy = (o.y + o.h / 2) - (r.y + r.h / 2);

  if (gapX > 0 || gapY > 0) {
    if (gapX >= gapY) {
      return dx >= 0 ? 'right' : 'left';
    }
    return dy >= 0 ? 'top' : 'bottom';
  }
  if (Math.abs(dx / Math.max(r.w, 1)) >= Math.abs(dy / Math.max(r.h, 1))) {
    return dx >= 0 ? 'right' : 'left';
  }
  return dy >= 0 ? 'top' : 'bottom';
}

// The middle of that side, and which way out, in the world layer (y-down).
function port(r, s) {
  const b = domRect(r);
  switch (s) {
    case 'left': return { x: b.left, y: b.top + b.h / 2, nx: -1, ny: 0 };
    case 'right': return { x: b.left + b.w, y: b.top + b.h / 2, nx: 1, ny: 0 };
    case 'top': return { x: b.left + b.w / 2, y: b.top, nx: 0, ny: -1 };
    default: return { x: b.left + b.w / 2, y: b.top + b.h, nx: 0, ny: 1 };
  }
}

// ── Camera ────────────────────────────────────────────────────────────

function redraw(what) {
  if (state.pending === 0) {
    requestAnimationFrame(draw);
  }
  state.pending |= what;
}

function draw() {
  const what = state.pending;
  state.pending = 0;
  if (what & Draw.scene) {
    for (const v of state.views.values()) {
      placeView(v);
    }
    renderGroups();
    renderCables();
    $('empty').hidden = [...state.views.values()].some((v) => !v.meta.hud);
  }
  applyCamera();
  attachVisible();
}

function applyCamera() {
  const { x, y, z } = state.cam;
  $('world').style.transform = `translate(${-x * z}px, ${-y * z}px) scale(${z})`;
  layers.cables.setAttribute('stroke-width', String(Math.max(CABLE.width, CABLE.minPx / z)));

  // The dots ride along, a coarser grid when they would turn to mud.
  let dot = DOT_PX * z;
  while (dot < DOT_MIN_PX) {
    dot *= 4;
  }
  const vp = $('viewport').style;
  vp.backgroundSize = `${dot}px ${dot}px`;
  vp.backgroundPosition = `${-x * z}px ${-y * z}px`;
}

function clampZoom(z) {
  return Math.min(ZOOM.max, Math.max(ZOOM.min, z));
}

// Zoom by `f`, keeping the world point under screen point `p` still.
function zoomAt(p, f) {
  const c = state.cam;
  const z = clampZoom(c.z * f);
  const wx = c.x + p.x / c.z;
  const wy = c.y + p.y / c.z;
  state.cam = { x: wx - p.x / z, y: wy - p.y / z, z };
  redraw(Draw.camera);
}

// Center a css box on screen, as large as fits, no larger than `cap`.
function frameBox(b, cap) {
  const vp = $('viewport');
  const vw = vp.clientWidth;
  const vh = vp.clientHeight;
  const z = clampZoom(Math.min(cap, (vw - ZOOM.margin * 2) / b.w, (vh - ZOOM.margin * 2) / b.h));
  state.cam = { x: b.left + b.w / 2 - vw / (2 * z), y: b.top + b.h / 2 - vh / (2 * z), z };
  redraw(Draw.camera);
}

function fitAll() {
  const rects = [...state.views.values()].filter((v) => !v.meta.hud).map((v) => v.meta.rect);
  if (rects.length === 0) {
    state.cam = { x: 0, y: 0, z: 1 };
    redraw(Draw.camera);
    return;
  }
  frameBox(domRect(groupBounds(rects)), 1);
}

// The focused pane, as big as fits, never past its text's natural size:
// crisp, and xterm's mouse math holds at 1:1.
function zoomPane() {
  const v = state.views.get(state.focus);
  if (!v || v.meta.hud) {
    return;
  }
  frameBox(domRect(v.meta.rect), 1 / v.scale);
}

// ── Focus and pane actions ────────────────────────────────────────────

function focusOn(id, zoom) {
  const v = state.views.get(id);
  if (!v) {
    return;
  }
  if (state.focus !== id) {
    state.views.get(state.focus)?.el.classList.remove('focused');
    state.focus = id;
    v.el.classList.add('focused');
    title(label(v.meta));
    renderList();
  }
  if (zoom === Zoom.fit) {
    zoomPane();
  }
  attach(v);
  v.xterm.focus();
}

function closePane(v) {
  if (!confirm(`Close ${label(v.meta)}?`)) {
    return;
  }
  send(TAG.closePane, { id: v.id });
}

function rename(v) {
  if (v.meta.hud) {
    return;
  }
  const name = prompt('Pane name (empty: automatic)', v.meta.name || '');
  if (name === null) {
    return;
  }
  send(TAG.renamePane, { id: v.id, name: name.trim() || null });
}

// New pane in the middle of the view; the daemon nudges it off neighbors.
function newPane() {
  const c = state.cells;
  const vp = $('viewport');
  const { x, y, z } = state.cam;
  const w = NEW_PANE.cols * c.cellW + c.chromeW;
  const h = NEW_PANE.rows * c.cellH + c.chromeH;
  const cx = x + vp.clientWidth / (2 * z);
  const cy = -(y + vp.clientHeight / (2 * z));
  state.reqID = crypto.randomUUID();
  send(TAG.createPane, { rect: { x: cx - w / 2, y: cy - h / 2, w, h }, allowOverlap: false, gap: 0, reqID: state.reqID });
}

function renderList() {
  const ul = $('pane-list');
  ul.replaceChildren();
  if (state.views.size === 0) {
    ul.append(make('li', 'empty', 'no panes'));
    return;
  }
  for (const v of state.views.values()) {
    const m = v.meta;
    const li = make('li', '', label(m));
    const where = m.host === 'local' ? m.cwd : `${m.host} · ${m.cwd}`;
    li.append(make('small', '', m.hud ? `HUD · ${where}` : where));
    li.setAttribute('aria-current', String(v.id === state.focus));
    li.onclick = () => {
      $('panes').hidden = true;
      focusOn(v.id, Zoom.fit);
    };
    ul.append(li);
  }
}

// ── Gestures ──────────────────────────────────────────────────────────
//
//   drag background / unfocused pane   pan        wheel          pan
//   drag a titlebar                    move pane  ctrl+wheel     zoom
//   tap a pane                         focus      two fingers    pinch zoom
//
// A focused terminal keeps its own pointer: selection, scrollback, mouse.

const viewport = $('viewport');

function point(e) {
  const r = viewport.getBoundingClientRect();
  return { x: e.clientX - r.left, y: e.clientY - r.top };
}

function inFocusedTerm(target) {
  return Boolean(target.closest('.pane.focused .term'));
}

viewport.addEventListener('pointerdown', (e) => {
  gest.pointers.set(e.pointerId, point(e));
  if (gest.pointers.size === 2) {
    startPinch();
    return;
  }
  if (gest.pointers.size > 2 || e.button !== 0 || e.target.closest('button') || inFocusedTerm(e.target)) {
    return;
  }

  const pane = e.target.closest('.pane');
  const v = pane ? state.views.get(pane.dataset.id) : null;
  const onBar = Boolean(e.target.closest('.bar')) && v && !v.meta.hud;
  Object.assign(gest, {
    mode: onBar ? Gesture.drag : Gesture.pan,
    start: point(e),
    cam: { ...state.cam },
    view: v,
    rect: v ? { ...v.meta.rect } : null,
    moved: false,
  });
  viewport.setPointerCapture(e.pointerId);
  viewport.classList.toggle('panning', gest.mode === Gesture.pan);
});

viewport.addEventListener('pointermove', (e) => {
  if (!gest.pointers.has(e.pointerId)) {
    return;
  }
  gest.pointers.set(e.pointerId, point(e));
  if (gest.mode === Gesture.pinch) {
    pinch();
    return;
  }
  if (gest.mode === Gesture.none) {
    return;
  }

  const p = point(e);
  const dx = p.x - gest.start.x;
  const dy = p.y - gest.start.y;
  if (!gest.moved && Math.hypot(dx, dy) < TAP_PX) {
    return;
  }
  gest.moved = true;

  const z = state.cam.z;
  if (gest.mode === Gesture.pan) {
    state.cam = { ...gest.cam, x: gest.cam.x - dx / z, y: gest.cam.y - dy / z };
    redraw(Draw.camera);
    return;
  }
  // World y grows up, the screen's down.
  gest.view.meta.rect = { ...gest.rect, x: gest.rect.x + dx / z, y: gest.rect.y - dy / z };
  redraw(Draw.scene);
});

function release(e) {
  if (!gest.pointers.delete(e.pointerId)) {
    return;
  }
  if (gest.mode === Gesture.pinch) {
    // The finger left behind does nothing until it lifts too.
    gest.mode = gest.pointers.size === 0 ? Gesture.none : Gesture.pinch;
    return;
  }
  if (gest.mode === Gesture.none) {
    return;
  }

  const { mode, view, moved } = gest;
  gest.mode = Gesture.none;
  viewport.classList.remove('panning');
  if (!moved) {
    tapped(e, mode, view);
    return;
  }
  if (mode === Gesture.drag) {
    send(TAG.movePane, { id: view.id, rect: view.meta.rect, allowOverlap: false, gap: 0 });
  }
}

// A tap focuses its pane; a second tap on the titlebar renames it. Pointer
// capture sends dblclick to the viewport, so double taps are counted here.
let lastBarTap = { id: null, at: 0 };
function tapped(e, mode, view) {
  if (!view || e.type !== 'pointerup') {
    return;
  }
  const now = e.timeStamp;
  const again = mode === Gesture.drag && lastBarTap.id === view.id && now - lastBarTap.at < DOUBLE_TAP_MS;
  lastBarTap = mode === Gesture.drag && !again ? { id: view.id, at: now } : { id: null, at: 0 };
  focusOn(view.id, Zoom.keep);
  if (again) {
    rename(view);
  }
}

viewport.addEventListener('pointerup', release);
viewport.addEventListener('pointercancel', release);

function startPinch() {
  const [a, b] = [...gest.pointers.values()];
  gest.mode = Gesture.pinch;
  gest.pinch = { dist: Math.hypot(b.x - a.x, b.y - a.y), mid: { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 }, cam: { ...state.cam } };
  viewport.classList.remove('panning');
}

// Zoom by the fingers' spread, pan by their midpoint.
function pinch() {
  const [a, b] = [...gest.pointers.values()];
  const { dist, mid, cam } = gest.pinch;
  const now = { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 };
  const z = clampZoom(cam.z * Math.hypot(b.x - a.x, b.y - a.y) / Math.max(dist, 1));
  const wx = cam.x + mid.x / cam.z;
  const wy = cam.y + mid.y / cam.z;
  state.cam = { x: wx - now.x / z, y: wy - now.y / z, z };
  redraw(Draw.camera);
}

viewport.addEventListener('wheel', (e) => {
  if (!e.ctrlKey && inFocusedTerm(e.target)) {
    return;
  }
  e.preventDefault();
  if (e.ctrlKey) {
    zoomAt(point(e), Math.exp(-e.deltaY * ZOOM.wheel));
    return;
  }
  const k = e.deltaMode === WheelEvent.DOM_DELTA_LINE ? LINE_PX : 1;
  const z = state.cam.z;
  state.cam = { ...state.cam, x: state.cam.x + e.deltaX * k / z, y: state.cam.y + e.deltaY * k / z };
  redraw(Draw.camera);
}, { passive: false });

// Safari's trackpad pinch; on touch screens the pointers already pinch.
let gestureZ = 1;
viewport.addEventListener('gesturestart', (e) => {
  e.preventDefault();
  gestureZ = state.cam.z;
});
viewport.addEventListener('gesturechange', (e) => {
  e.preventDefault();
  if (gest.mode === Gesture.pinch) {
    return;
  }
  zoomAt(point(e), gestureZ * e.scale / state.cam.z);
});

new ResizeObserver(() => redraw(Draw.scene)).observe(viewport);

// ── Input ─────────────────────────────────────────────────────────────

function type(id, text) {
  sendData(TAG.inputPane, id, enc.encode(ctrlMapped(text)));
}

// Sticky ctrl from the key bar applies to the next letter typed.
function ctrlMapped(text) {
  if (!state.ctrl || text.length !== 1) {
    return text;
  }
  state.ctrl = false;
  $('ctrl').setAttribute('aria-pressed', 'false');
  const c = text.toLowerCase().charCodeAt(0);
  const letter = c >= 0x61 && c <= 0x7a;
  return letter ? String.fromCharCode(c & 0x1f) : text;
}

$('keys').addEventListener('click', (e) => {
  const b = e.target.closest('button');
  const v = state.views.get(state.focus);
  if (!b || !v) {
    return;
  }
  if (b.dataset.mod === 'ctrl') {
    state.ctrl = !state.ctrl;
    b.setAttribute('aria-pressed', String(state.ctrl));
  } else if (b.dataset.send) {
    type(v.id, KEYS[b.dataset.send]);
  }
  v.xterm.focus();
});

// ── Chrome ────────────────────────────────────────────────────────────

function title(t) {
  $('title').textContent = t;
  document.title = t ? `${t} · GCT` : 'GCT';
}

let noteTimer;
function note(text) {
  const s = $('status');
  s.textContent = text;
  s.hidden = false;
  clearTimeout(noteTimer);
  noteTimer = setTimeout(() => { s.hidden = true; }, NOTE_MS);
}

$('menu').onclick = () => { $('panes').hidden = !$('panes').hidden; };
$('new').onclick = newPane;
$('fit-all').onclick = fitAll;
$('zoom-pane').onclick = zoomPane;
$('toggle-huds').onclick = (e) => {
  const huds = $('huds');
  huds.hidden = !huds.hidden;
  e.currentTarget.setAttribute('aria-pressed', String(!huds.hidden));
};
$('toggle-huds').setAttribute('aria-pressed', 'true');

$('logout').onclick = () => {
  forget();
  // Unhooked first: this close is ours, not a dropped line.
  const ws = state.ws;
  state.ws = null;
  ws?.close();
  clearScene();
  state.framed = false;
  $('panes').hidden = true;
  showLogin('');
};

$('login').addEventListener('submit', (e) => {
  e.preventDefault();
  state.token = $('token').value.trim();
  $('token').value = '';
  $('login-note').textContent = 'connecting…';
  connect();
});

state.token = localStorage.getItem(TOKEN_KEY) || '';
if (state.token) {
  connect();
} else {
  showLogin('');
}
