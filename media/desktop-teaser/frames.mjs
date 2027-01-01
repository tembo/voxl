// Draws frames in headless Chromium and saves them as PNG.
//   node frames.mjs <out folder> <film | machine name> <scale> <from s> <to s> [fps=60]
//   node frames.mjs <out folder> <film | machine name> <scale> at <s> <s> ...
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const here = import.meta.dirname;
const [out, what, scale, from, ...rest] = process.argv.slice(2);
const times = from === 'at' ? rest.map(Number)
  : Array.from({ length: Math.round((rest[0] - from) * (rest[1] ?? 60)) }, (_, i) => +from + i / (rest[1] ?? 60));
mkdirSync(out, { recursive: true });

const types = { html: 'text/html', js: 'text/javascript', png: 'image/png' };
async function worker(next) {
  let save;
  const server = createServer((req, res) => {
    if (req.method === 'POST') {
      const parts = [];
      req.on('data', (d) => parts.push(d)).on('end', async () => { await save(Buffer.concat(parts)); res.end(); });
      return;
    }
    const path = req.url === '/' ? '/index.html' : req.url;
    const file = path === '/inter.woff2' ? join(here, '../../web/inter.woff2')
      : path === '/mono.ttf' ? join(process.env.MONO_FONT, 'JetBrainsMono[wght].ttf')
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
  await call('Page.navigate', { url: `http://127.0.0.1:${server.address().port}/` });
  for (let i = 0; !(await run('window.ready === true')); i++) {
    if (i > 200) throw new Error('the page did not load');
    await new Promise((r) => setTimeout(r, 50));
  }
  const problem = await run('window.filmError');
  if (problem && what === 'film') throw new Error(problem);
  for (let i = next(); i < times.length; i = next()) {
    save = (data) => writeFile(join(out, `${String(i).padStart(5, '0')}.png`), data);
    await run(`frame(${JSON.stringify(what)}, ${times[i]}, ${scale})`);
  }
  ws.close();
  server.close();
  await new Promise((r) => { browser.on('exit', r); browser.kill(); });
  rmSync(profile, { recursive: true, force: true, maxRetries: 5 });
}
let taken = 0;
await Promise.all(Array.from({ length: Math.min(+(process.env.JOBS ?? 6), times.length) }, () => worker(() => taken++)));
