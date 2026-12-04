// gct in a browser: the daemon's panes, one at a time, in xterm.js.
//
//   page ──wss /ws──► gctd       first message: the token ("ok" back)
//                                then gct frames, both ways
//
//   frame = u32 BE length ‖ tag ‖ JSON
//                              ‖ 16-byte pane id ‖ bytes   (input/output/replay)
//
// Attaching sizes the pty, so the page attaches at the size the canvas gave
// the pane and scales the font to fit. "fit" hands the pane to this screen
// until you leave it, then gives the canvas its size back.
'use strict';

const PROTO = 13;
const TAG = {
  hello: 1, createPane: 2, attachPane: 3, inputPane: 4, resizePane: 5, detachPane: 6,
  welcome: 64, paneCreated: 65, paneMeta: 66, outputPane: 67, paneExit: 68, paneList: 69,
  errorReply: 70, replayPane: 77,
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
const NEW_PANE = { cols: 100, rows: 30, gap: 40 };
const FONT = { family: 'ui-monospace, SFMono-Regular, Menlo, monospace', min: 6, max: 15, fit: 14 };
const RETRY_MS = 2000;
const NOTE_MS = 4000;
const TOKEN_KEY = 'gct.token';

const KEYS = {
  esc: '\x1b', tab: '\t', 'ctrl-c': '\x03', pipe: '|', tilde: '~',
  up: '\x1b[A', down: '\x1b[B', right: '\x1b[C', left: '\x1b[D',
};

const $ = (id) => document.getElementById(id);
const enc = new TextEncoder();
const dec = new TextDecoder();

const state = {
  ws: null,
  token: '',
  panes: new Map(),     // id ─► PaneMeta
  cells: CELLS_FALLBACK,
  current: null,        // attached pane id
  grid: null,           // the canvas's {cols, rows} for it
  fitted: false,        // pty sized to this screen instead
  ctrl: false,          // sticky ctrl from the key bar
  joined: false,        // logged in at least once this visit
  reqID: null,          // our createPane, to attach when it lands
  inbox: new Uint8Array(0),
};

const term = new Terminal({
  fontFamily: FONT.family,
  fontSize: FONT.max,
  scrollback: 5000,
  cursorBlink: true,
  theme: { background: '#16181d' },
});
term.open($('term'));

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
    const id = idString(p.subarray(1, 1 + ID_BYTES));
    if (id === state.current) {
      term.write(p.slice(1 + ID_BYTES));
    }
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
  if (localRemember()) {
    localStorage.setItem(TOKEN_KEY, state.token);
  }
  $('login').hidden = true;
  $('app').hidden = false;
  send(TAG.hello, { version: PROTO });
}

function localRemember() {
  return $('remember').checked;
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

// ── Panes ─────────────────────────────────────────────────────────────

function welcome(w) {
  if (w.cells) {
    state.cells = w.cells;
  }
  state.panes.clear();
  for (const m of w.panes || []) {
    if (!m.hud) {
      state.panes.set(m.id, m);
    }
  }
  renderList();

  // Reconnected: pick up where we were.
  const again = state.current && state.panes.has(state.current) ? state.current : null;
  state.current = null;
  if (again) {
    attach(again);
    return;
  }
  if (state.panes.size === 0) {
    title('no panes: ＋ makes one');
    return;
  }
  $('panes').hidden = false;
  title('pick a pane');
}

function created(c) {
  if (c.meta.hud) {
    return;
  }
  state.panes.set(c.meta.id, c.meta);
  renderList();
  if (c.reqID && c.reqID === state.reqID) {
    state.reqID = null;
    attach(c.meta.id);
  }
}

function updated(m) {
  if (m.hud) {
    state.panes.delete(m.id);
    renderList();
    return;
  }
  state.panes.set(m.id, m);
  renderList();
  if (m.id !== state.current) {
    return;
  }
  title(label(m));

  // The canvas resized it: follow, unless this screen holds the size.
  const g = gridOf(m);
  if (state.fitted || (g.cols === state.grid.cols && g.rows === state.grid.rows)) {
    return;
  }
  state.grid = g;
  shape(g);
}

function exited(x) {
  if (x.kept) {
    return;
  }
  state.panes.delete(x.id);
  renderList();
  if (x.id !== state.current) {
    return;
  }
  state.current = null;
  term.reset();
  title('pane closed');
  $('panes').hidden = false;
}

function label(m) {
  return m.name || m.title || m.proc || m.cwd.split('/').pop() || m.cwd;
}

function renderList() {
  const ul = $('pane-list');
  ul.replaceChildren();
  if (state.panes.size === 0) {
    const li = document.createElement('li');
    li.className = 'empty';
    li.textContent = 'no panes';
    ul.append(li);
    return;
  }
  for (const m of state.panes.values()) {
    const li = document.createElement('li');
    li.textContent = label(m);
    const sub = document.createElement('small');
    sub.textContent = m.host === 'local' ? m.cwd : `${m.host} · ${m.cwd}`;
    li.append(sub);
    li.setAttribute('aria-current', String(m.id === state.current));
    li.onclick = () => {
      $('panes').hidden = true;
      attach(m.id);
    };
    ul.append(li);
  }
}

// The cells a pane's world rect holds, as the canvas sizes it.
function gridOf(m) {
  const c = state.cells;
  return {
    cols: Math.max(MIN_CELLS, Math.floor((m.rect.w - c.chromeW) / c.cellW)),
    rows: Math.max(MIN_CELLS, Math.floor((m.rect.h - c.chromeH) / c.cellH)),
  };
}

function attach(id) {
  if (id === state.current) {
    return;
  }
  leave();
  const m = state.panes.get(id);
  if (!m) {
    return;
  }

  state.current = id;
  state.grid = gridOf(m);
  term.reset();
  shape(state.grid);
  title(label(m));
  renderList();
  send(TAG.attachPane, { id, cols: state.grid.cols, rows: state.grid.rows });
  term.focus();
}

// Detach, and give a fitted pane its canvas size back.
function leave() {
  const id = state.current;
  if (!id) {
    return;
  }
  if (state.fitted && state.grid) {
    send(TAG.resizePane, { id, cols: state.grid.cols, rows: state.grid.rows });
  }
  setFitted(false);
  send(TAG.detachPane, { id });
  state.current = null;
}

// xterm at `g` cells, font as large as fits the screen's width.
function shape(g) {
  const width = $('screen').clientWidth - 8;
  const size = Math.floor(width / (g.cols * charWidth(1)));
  term.options.fontSize = Math.max(FONT.min, Math.min(FONT.max, size));
  term.resize(g.cols, g.rows);
}

// Width of one cell at `px` font size.
let measure;
function charWidth(px) {
  measure ??= document.createElement('canvas').getContext('2d');
  measure.font = `${px * 100}px ${FONT.family}`;
  return measure.measureText('W').width / 100;
}

function fitToScreen() {
  const s = $('screen');
  const cellW = charWidth(FONT.fit);
  const cellH = FONT.fit * 1.2;
  return {
    cols: Math.max(MIN_CELLS, Math.floor((s.clientWidth - 8) / cellW)),
    rows: Math.max(MIN_CELLS, Math.floor((s.clientHeight - 8) / cellH)),
  };
}

function toggleFit() {
  const id = state.current;
  if (!id) {
    return;
  }
  const g = state.fitted ? state.grid : fitToScreen();
  setFitted(!state.fitted);
  term.options.fontSize = FONT.fit;
  shape(g);
  send(TAG.resizePane, { id, cols: g.cols, rows: g.rows });
}

function setFitted(on) {
  state.fitted = on;
  $('fit').setAttribute('aria-pressed', String(on));
}

// New pane right of everything, at a size agents and humans both like.
function newPane() {
  const c = state.cells;
  const w = NEW_PANE.cols * c.cellW + c.chromeW;
  const h = NEW_PANE.rows * c.cellH + c.chromeH;
  let x = 0;
  let y = 0;
  for (const m of state.panes.values()) {
    x = Math.max(x, m.rect.x + m.rect.w + NEW_PANE.gap);
    y = Math.min(y, m.rect.y);
  }
  state.reqID = crypto.randomUUID();
  send(TAG.createPane, { rect: { x, y, w, h }, allowOverlap: false, gap: 0, reqID: state.reqID });
}

// ── Input ─────────────────────────────────────────────────────────────

function type(text) {
  if (!state.current) {
    return;
  }
  sendData(TAG.inputPane, state.current, enc.encode(ctrlMapped(text)));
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

term.onData(type);
term.onBinary((s) => {
  if (state.current) {
    sendData(TAG.inputPane, state.current, Uint8Array.from(s, (ch) => ch.charCodeAt(0)));
  }
});

$('keys').addEventListener('click', (e) => {
  const b = e.target.closest('button');
  if (!b) {
    return;
  }
  if (b.dataset.mod === 'ctrl') {
    state.ctrl = !state.ctrl;
    b.setAttribute('aria-pressed', String(state.ctrl));
  } else if (b.dataset.send) {
    type(KEYS[b.dataset.send]);
  }
  term.focus();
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
$('fit').onclick = toggleFit;
$('logout').onclick = () => {
  leave();
  forget();
  // Unhooked first: this close is ours, not a dropped line.
  const ws = state.ws;
  state.ws = null;
  ws?.close();
  showLogin('');
};

$('login').addEventListener('submit', (e) => {
  e.preventDefault();
  state.token = $('token').value.trim();
  $('token').value = '';
  $('login-note').textContent = 'connecting…';
  connect();
});

window.addEventListener('resize', () => {
  if (state.current && !state.fitted) {
    shape(state.grid);
  }
});

// Closing the tab mid-fit: hand the canvas its size back.
window.addEventListener('pagehide', leave);

state.token = localStorage.getItem(TOKEN_KEY) || '';
if (state.token) {
  connect();
} else {
  showLogin('');
}
