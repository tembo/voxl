// Draws frames in headless Chromium and saves them as PNG.
//   node frames.mjs <out folder>                 every frame of the film
//   node frames.mjs <out folder> at <s> <s> ...  some moments
//   node frames.mjs <out file.json> motion       where everything is in every frame, for checks
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const here = import.meta.dirname;
const [out, what, ...rest] = process.argv.slice(2), fps = 60;
const footage = process.env.FOOTAGE ?? join(here, 'footage');
const film = process.env.FILM ?? 'film';
const length = +readFileSync(join(here, `src/${film}.js`), 'utf8').match(/length = ([\d.]+)/)[1];
const times = what === 'at' ? rest.map(Number) : Array.from({ length: Math.round(length * fps) }, (_, i) => i / fps);
if (what !== 'motion') mkdirSync(out, { recursive: true });

const types = { html: 'text/html', js: 'text/javascript', png: 'image/png', jpg: 'image/jpeg', json: 'application/json' };
async function worker(next) {
  let save;
  const server = createServer((req, res) => {
    if (req.method === 'POST') {
      const parts = [];
      req.on('data', (d) => parts.push(d)).on('end', async () => { await save(Buffer.concat(parts)); res.end(); });
      return;
    }
    const { pathname } = new URL(req.url, 'http://x'), path = pathname === '/' ? '/index.html' : pathname;
    const file = path === '/inter.woff2' ? join(here, '../../web/inter.woff2')
      : path.startsWith('/footage/') ? join(footage, path.slice(9))
      : path.startsWith('/chrome/') ? join(here, path) : join(here, 'src', path);
    try {
      res.setHeader('content-type', types[file.split('.').pop()] ?? 'application/octet-stream');
      res.end(readFileSync(file));
    } catch { res.statusCode = 404; res.end(); }
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const profile = mkdtempSync(join(tmpdir(), 'teaser-'));
  const browser = spawn('chromium', ['--headless=new', '--no-sandbox', '--disable-gpu', '--force-color-profile=srgb',
    '--font-render-hinting=none', '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank'],
    { stdio: ['ignore', 'ignore', 'pipe'] });
  const port = await new Promise((r) => browser.stderr.on('data', (d) => { const m = `${d}`.match(/127\.0\.0\.1:(\d+)/); if (m) r(m[1]); }));
  const page = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find((p) => p.type === 'page');
  const ws = new WebSocket(page.webSocketDebuggerUrl);
  await new Promise((r) => { ws.onopen = r; });
  let id = 0;
  const waiting = new Map();
  ws.onmessage = (m) => { const d = JSON.parse(m.data); waiting.get(d.id)?.(d); waiting.delete(d.id); };
  const call = (method, params) => new Promise((r) => { waiting.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
  const run = async (expression) => {
    const { result } = await call('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.exception?.description ?? result.exceptionDetails.text);
    return result.result.value;
  };
  await call('Page.navigate', { url: `http://127.0.0.1:${server.address().port}/?film=${film}` });
  for (let i = 0; !(await run('window.ready === true')); i++) {
    if (await run('window.filmError')) break;
    if (i > 600) throw new Error('the page did not load');
    await new Promise((r) => setTimeout(r, 50));
  }
  const problem = await run('window.filmError');
  if (problem) throw new Error(problem);
  for (let i = next(); i < times.length; i = next()) {
    save = (data) => writeFile(join(out, `${String(i).padStart(5, '0')}.png`), data);
    if (what === 'motion') motion[i] = await run(`motion(${times[i]})`);
    else await run(`frame(${times[i]})`);
  }
  ws.close();
  server.close();
  await new Promise((r) => { browser.on('exit', r); browser.kill(); });
  rmSync(profile, { recursive: true, force: true, maxRetries: 5 });
}
const motion = [];
let taken = 0;
await Promise.all(Array.from({ length: Math.min(+(process.env.JOBS ?? 8), times.length) }, () => worker(() => taken++)));
if (what === 'motion') await writeFile(out, JSON.stringify(motion));
