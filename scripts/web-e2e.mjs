// The web door in a real browser: headless Chromium logs in, attaches the
// first pane, types into it and screenshots the page.
//
//   node scripts/web-e2e.mjs https://127.0.0.1:7443/ <token> out.png [mobile]
//
// Then `gctd dump <pane>` on that daemon should show `hi-from-42`. Needs
// Chromium.app. The cert is self-signed, so the browser is told to ignore it.
import { spawn } from 'node:child_process';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const CHROMIUM = '/Applications/Chromium.app/Contents/MacOS/Chromium';
const DEBUG_PORT = 19333;
const STEP_MS = 1500;
const PHONE = { width: 390, height: 844, deviceScaleFactor: 2, mobile: true };

const [url, token, out, mobile] = process.argv.slice(2);
if (!out) {
  console.error('usage: web-e2e.mjs <url> <token> <out.png> [mobile]');
  process.exit(2);
}

const profile = mkdtempSync(join(tmpdir(), 'gct-web-e2e.'));
const chrome = spawn(CHROMIUM, [
  '--headless=new', `--remote-debugging-port=${DEBUG_PORT}`, `--user-data-dir=${profile}`,
  '--ignore-certificate-errors', '--window-size=1000,800', 'about:blank',
], { stdio: 'ignore' });
// Whatever happens below, no headless browser outlives the run.
process.on('exit', () => chrome.kill());

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

let targets;
for (let i = 0; i < 50 && !targets; i++) {
  try {
    targets = await (await fetch(`http://127.0.0.1:${DEBUG_PORT}/json`)).json();
  } catch {
    await sleep(200);
  }
}
const ws = new WebSocket(targets.find((t) => t.type === 'page').webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r));

// Chrome DevTools Protocol: one request, one reply by id.
let seq = 0;
const waits = new Map();
const errors = [];
ws.addEventListener('message', (e) => {
  const m = JSON.parse(e.data);
  if (m.id && waits.has(m.id)) {
    waits.get(m.id)(m);
    waits.delete(m.id);
  }
  if (m.method === 'Runtime.exceptionThrown') {
    errors.push(m.params.exceptionDetails.exception?.description);
  }
});
const cdp = (method, params = {}) => new Promise((r) => {
  const id = ++seq;
  waits.set(id, r);
  ws.send(JSON.stringify({ id, method, params }));
});
const js = async (expr) =>
  (await cdp('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true })).result?.result?.value;
const key = (type) => cdp('Input.dispatchKeyEvent', { type, key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13, text: '\r' });

await cdp('Runtime.enable');
await cdp('Page.enable');
if (mobile) {
  await cdp('Emulation.setDeviceMetricsOverride', PHONE);
  await cdp('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 5 });
}
await cdp('Page.navigate', { url });
await sleep(STEP_MS);

await js(`document.getElementById('token').value = ${JSON.stringify(token)}; document.getElementById('login').requestSubmit(); 1`);
await sleep(STEP_MS);
console.log('logged in:', await js(`!document.getElementById('app').hidden`));
console.log('panes:', await js(`[...document.querySelectorAll('#pane-list li')].map(l => l.firstChild.textContent).join(' | ')`));

await js(`document.querySelector('#pane-list li').click(); 1`);
await sleep(STEP_MS / 2);
await cdp('Input.insertText', { text: 'echo hi-from-$((6*7))' });
await key('keyDown');
await key('keyUp');
await sleep(STEP_MS);

const shot = await cdp('Page.captureScreenshot', { format: 'png' });
writeFileSync(out, Buffer.from(shot.result.data, 'base64'));
console.log('attached:', await js(`document.getElementById('title').textContent`));
console.log('errors:', errors.length ? errors.join('\n') : 'none');
ws.close();
process.exit(errors.length ? 1 : 0);
