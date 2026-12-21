// Headless Chromium regression suite for web/src/client/{zoom,pointer,cursor}.ts.
// Runs directly against the TypeScript sources using Node 22 + CDP (no npm deps).
// Usage: node bench/tests/web-client.mjs
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'voxl-web-test-'));

function bundleHarness() {
	const entry = path.join(tmpDir, 'entry.ts');
	const out = path.join(tmpDir, 'bundle.js');
	fs.writeFileSync(
		entry,
		[
			`import { createZoom } from ${JSON.stringify(path.join(root, 'web/src/client/zoom.ts'))};`,
			`import { setupPointer } from ${JSON.stringify(path.join(root, 'web/src/client/pointer.ts'))};`,
			`import { createCursor } from ${JSON.stringify(path.join(root, 'web/src/client/cursor.ts'))};`,
			'window.__voxl = { createZoom, setupPointer, createCursor };',
		].join('\n')
	);

	const esbuild = process.env.ESBUILD || 'esbuild';
	try {
		execFileSync(
			esbuild,
			[entry, '--bundle', '--format=iife', '--target=es2022', `--outfile=${out}`],
			{ stdio: 'pipe' }
		);
	} catch {
		execFileSync(
			process.env.BUN || 'bun',
			['build', entry, '--bundle', '--format=iife', '--target=browser', `--outfile=${out}`],
			{ stdio: 'pipe' }
		);
	}
	return fs.readFileSync(out, 'utf8');
}

function startServer(bundleJs) {
	const html = `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<style>
  * { box-sizing: border-box; }
  html, body { margin: 0; padding: 0; width: 100%; height: 100%; }
  #scroller { position: relative; width: 100%; height: 100%; overflow: auto; }
  #banner { display: none; height: 110px; width: 100%; }
  #surface { position: relative; width: 600px; height: 400px; transform-origin: 0 0; }
  #pointer { position: absolute; left: 50%; top: 50%; }
  #pad { position: fixed; inset: 0; }
</style>
</head>
<body>
  <div id="scroller">
    <div id="banner"></div>
    <div id="surface"><div id="pointer"></div></div>
    <div id="spacer" style="height: 2000px; width: 2000px;"></div>
  </div>
  <div id="pad" hidden></div>
  <textarea id="kbd"></textarea>
  <div id="tools"></div>
  <script src="/bundle.js"></script>
</body>
</html>`;

	return new Promise((resolve) => {
		const server = http.createServer((req, res) => {
			if (req.url === '/bundle.js') {
				res.writeHead(200, { 'content-type': 'application/javascript' });
				res.end(bundleJs);
				return;
			}
			res.writeHead(200, { 'content-type': 'text/html' });
			res.end(html);
		});
		server.listen(0, '127.0.0.1', () => {
			const { port } = server.address();
			resolve({ server, url: `http://127.0.0.1:${port}/` });
		});
	});
}

async function launchChromium() {
	const bin = process.env.CHROMIUM || 'chromium';
	const userDataDir = path.join(tmpDir, 'profile');
	const proc = spawn(
		bin,
		[
			'--headless=new',
			'--no-sandbox',
			'--disable-gpu',
			'--disable-dev-shm-usage',
			'--remote-debugging-port=0',
			`--user-data-dir=${userDataDir}`,
			'--window-size=1280,800',
			'about:blank',
		],
		{ stdio: ['ignore', 'pipe', 'pipe'] }
	);

	let stderr = '';
	const wsUrl = await new Promise((resolve, reject) => {
		const timeout = setTimeout(
			() => reject(new Error(`Timed out launching Chromium:\n${stderr}`)),
			15000
		);
		proc.stderr.on('data', (chunk) => {
			stderr += chunk.toString();
			const match = stderr.match(/DevTools listening on (ws:\/\/\S+)/);
			if (match) {
				clearTimeout(timeout);
				resolve(match[1]);
			}
		});
		proc.on('exit', (code) => {
			clearTimeout(timeout);
			reject(new Error(`Chromium exited (${code}):\n${stderr}`));
		});
	});

	const port = new URL(wsUrl).port;
	const targets = await fetch(`http://127.0.0.1:${port}/json/list`).then((r) =>
		r.json()
	);
	const pageTarget = targets.find((t) => t.type === 'page');
	const ws = new WebSocket(pageTarget.webSocketDebuggerUrl);
	await new Promise((resolve, reject) => {
		ws.addEventListener('open', resolve, { once: true });
		ws.addEventListener('error', reject, { once: true });
	});

	let nextId = 1;
	const pending = new Map();
	const listeners = new Map();
	ws.addEventListener('message', ({ data }) => {
		const msg = JSON.parse(data.toString());
		if (msg.id) {
			const p = pending.get(msg.id);
			if (p) {
				pending.delete(msg.id);
				if (msg.error) p.reject(new Error(msg.error.message));
				else p.resolve(msg.result);
			}
		} else if (msg.method && listeners.has(msg.method)) {
			for (const fn of listeners.get(msg.method)) fn(msg.params);
		}
	});

	const send = (method, params = {}) =>
		new Promise((resolve, reject) => {
			const id = nextId++;
			pending.set(id, { resolve, reject });
			ws.send(JSON.stringify({ id, method, params }));
		});

	const once = (method) =>
		new Promise((resolve) => {
			const set = listeners.get(method) || new Set();
			const wrapped = (params) => {
				set.delete(wrapped);
				resolve(params);
			};
			set.add(wrapped);
			listeners.set(method, set);
		});

	await send('Page.enable');
	await send('Runtime.enable');

	return {
		send,
		once,
		async goto(url) {
			const loaded = once('Page.loadEventFired');
			await send('Page.navigate', { url });
			await loaded;
		},
		async evalJson(expression) {
			const res = await send('Runtime.evaluate', {
				expression: `(async () => (${expression}))()`,
				awaitPromise: true,
				returnByValue: true,
			});
			if (res.exceptionDetails) {
				throw new Error(
					res.exceptionDetails.exception?.description ||
						res.exceptionDetails.text
				);
			}
			return res.result.value;
		},
		async close() {
			ws.close();
			proc.kill('SIGTERM');
			await new Promise((r) => proc.once('exit', r));
		},
	};
}

const bundleJs = bundleHarness();
const { server, url } = await startServer(bundleJs);
const browser = await launchChromium();

try {
	await browser.goto(url);
	const results = await browser.evalJson(`(async () => {
		const { createZoom, setupPointer, createCursor } = window.__voxl;
		const checks = [];
		const record = (name, pass, detail) => checks.push({ name, pass, detail });
		const nextFrame = () =>
			new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));

		function freshDom(deskW = 1200, deskH = 800) {
			const scroller = document.getElementById('scroller');
			const banner = document.getElementById('banner');
			const oldSurface = document.getElementById('surface');
			const surface = document.createElement('div');
			surface.id = 'surface';
			const pointer = document.createElement('div');
			pointer.id = 'pointer';
			surface.appendChild(pointer);
			oldSurface.replaceWith(surface);

			const oldPad = document.getElementById('pad');
			const pad = document.createElement('div');
			pad.id = 'pad';
			pad.hidden = true;
			oldPad.replaceWith(pad);

			window.scrollTo(0, 0);
			scroller.scrollTop = 0;
			scroller.scrollLeft = 0;
			scroller.style.overflow = 'auto';
			scroller.style.height = '100%';
			banner.style.display = 'none';
			surface.style.marginLeft = '0px';
			surface.style.marginTop = '0px';
			surface.style.width = '600px';
			surface.style.height = '400px';
			surface.style.transform = '';
			surface.style.cursor = '';

			const sent = [];
			const app = {
				worker: null,
				post() {},
				send(d) { sent.push(d); },
				sendBin() {},
				surface,
				kbd: document.getElementById('kbd'),
				tools: document.getElementById('tools'),
				isMac: false,
				remoteMac: false,
				readOnly: false,
				inIframe: false,
				desk: { w: deskW, h: deskH },
				view: { scale: 0.5 },
			};
			return { app, sent };
		}

		function expectedMove(surface, desk, clientX, clientY) {
			const r = surface.getBoundingClientRect();
			const x = Math.round(((clientX - r.left) * desk.w) / r.width);
			const y = Math.round(((clientY - r.top) * desk.h) / r.height);
			return [
				Math.max(0, Math.min(desk.w - 1, x)),
				Math.max(0, Math.min(desk.h - 1, y)),
			];
		}

		function lastMoveCmd(sent) {
			for (let i = sent.length - 1; i >= 0; i--) {
				if (sent[i].startsWith('m,')) {
					const [, x, y] = sent[i].split(',');
					return [Number(x), Number(y)];
				}
			}
			return null;
		}

		function lastScrollCmd(sent) {
			for (let i = sent.length - 1; i >= 0; i--) {
				if (sent[i].startsWith('sp,')) {
					const [, dx, dy] = sent[i].split(',');
					return [Number(dx), Number(dy)];
				}
			}
			return null;
		}

		// ================================================================
		// 1. P1 reviewer repro: same-frame layout shift before drag release
		// ================================================================
		{
			const { app, sent } = freshDom(1200, 800);
			const zoom = createZoom(app);
			setupPointer(app, zoom, () => {});
			await nextFrame();

			app.surface.dispatchEvent(
				new PointerEvent('pointerdown', {
					pointerId: 1, pointerType: 'mouse', button: 0,
					clientX: 240, clientY: 100, bubbles: true,
				})
			);
			app.surface.style.marginLeft = '80px';
			const exp = expectedMove(app.surface, app.desk, 270, 100);
			app.surface.dispatchEvent(
				new PointerEvent('pointerup', {
					pointerId: 1, pointerType: 'mouse', button: 0,
					clientX: 270, clientY: 100, bubbles: true,
				})
			);
			const got = lastMoveCmd(sent);
			record(
				'P1 repro: drag release after same-frame +80px shift',
				got && got[0] === exp[0] && got[1] === exp[1],
				{ expected: exp, got, sent }
			);
		}

		// ================================================================
		// 2. P1 extended: same-frame move/resize across drag, release, wheel, touch
		// ================================================================
		{
			const { app, sent } = freshDom(1200, 800);
			const zoom = createZoom(app);
			setupPointer(app, zoom, () => {});
			await nextFrame();

			app.surface.dispatchEvent(
				new PointerEvent('pointerdown', {
					pointerId: 1, pointerType: 'mouse', button: 0,
					clientX: 240, clientY: 100, bubbles: true,
				})
			);
			app.surface.style.marginLeft = '80px';
			const expShift = expectedMove(app.surface, app.desk, 270, 100);
			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 1, pointerType: 'mouse',
					clientX: 270, clientY: 100, bubbles: true,
				})
			);
			const gotShift = lastMoveCmd(sent);
			record(
				'P1 drag move after same-frame +80px shift',
				gotShift && gotShift[0] === expShift[0] && gotShift[1] === expShift[1],
				{ expected: expShift, got: gotShift }
			);

			app.surface.style.width = '300px';
			const expResize = expectedMove(app.surface, app.desk, 230, 100);
			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 1, pointerType: 'mouse',
					clientX: 230, clientY: 100, bubbles: true,
				})
			);
			const gotResize = lastMoveCmd(sent);
			record(
				'P1 drag move after same-frame resize 600->300 before ResizeObserver',
				gotResize && gotResize[0] === expResize[0] && gotResize[1] === expResize[1],
				{ expected: expResize, got: gotResize }
			);

			const expUp = expectedMove(app.surface, app.desk, 200, 100);
			app.surface.dispatchEvent(
				new PointerEvent('pointerup', {
					pointerId: 1, pointerType: 'mouse', button: 0,
					clientX: 200, clientY: 100, bubbles: true,
				})
			);
			const gotUp = lastMoveCmd(sent);
			record(
				'P1 drag release after same-frame resize 600->300',
				gotUp && gotUp[0] === expUp[0] && gotUp[1] === expUp[1],
				{ expected: expUp, got: gotUp }
			);
		}

		{
			// Wheel after same-frame shift + resize + single getBoundingClientRect call per event
			const { app, sent } = freshDom(1200, 800);
			const zoom = createZoom(app);
			setupPointer(app, zoom, () => {});
			await nextFrame();

			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 1, pointerType: 'mouse',
					clientX: 100, clientY: 100, bubbles: true,
				})
			);
			app.surface.style.marginLeft = '60px';
			app.surface.style.width = '300px';
			const expPos = expectedMove(app.surface, app.desk, 210, 100);
			const expDy = 10 * (app.desk.w / app.surface.getBoundingClientRect().width);

			let rectCalls = 0;
			const origRect = app.surface.getBoundingClientRect.bind(app.surface);
			app.surface.getBoundingClientRect = () => {
				rectCalls++;
				return origRect();
			};
			app.surface.dispatchEvent(
				new WheelEvent('wheel', {
					clientX: 210, clientY: 100, deltaX: 0, deltaY: 10, deltaMode: 0, bubbles: true,
				})
			);
			app.surface.getBoundingClientRect = origRect;

			const gotPos = lastMoveCmd(sent);
			await nextFrame();
			const gotScroll = lastScrollCmd(sent);
			record(
				'P1 wheel coords, delta, and single-read after same-frame shift+resize',
				gotPos && gotPos[0] === expPos[0] && gotPos[1] === expPos[1] &&
					gotScroll && Math.abs(gotScroll[1] - expDy) < 0.01 &&
					rectCalls === 1,
				{ expectedPos: expPos, gotPos, expectedDy: expDy, gotScroll, rectCalls }
			);
		}

		{
			// Touch tap and drag after same-frame shift+resize
			const { app, sent } = freshDom(1200, 800);
			const zoom = createZoom(app);
			setupPointer(app, zoom, () => {});
			await nextFrame();

			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 1, pointerType: 'mouse', clientX: 50, clientY: 50, bubbles: true,
				})
			);
			app.surface.dispatchEvent(
				new PointerEvent('pointerdown', {
					pointerId: 10, pointerType: 'touch', clientX: 200, clientY: 120, bubbles: true,
				})
			);
			app.surface.style.marginLeft = '80px';
			const expTap = expectedMove(app.surface, app.desk, 200, 120);
			app.surface.dispatchEvent(
				new PointerEvent('pointerup', {
					pointerId: 10, pointerType: 'touch', clientX: 200, clientY: 120, bubbles: true,
				})
			);
			const gotTap = lastMoveCmd(sent);
			record(
				'P1 touch tap after same-frame +80px shift',
				gotTap && gotTap[0] === expTap[0] && gotTap[1] === expTap[1],
				{ expected: expTap, got: gotTap }
			);

			app.surface.style.marginLeft = '0px';
			app.surface.style.width = '600px';
			await nextFrame();
			app.surface.dispatchEvent(
				new PointerEvent('pointerdown', {
					pointerId: 11, pointerType: 'touch', clientX: 100, clientY: 100, bubbles: true,
				})
			);
			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 11, pointerType: 'touch', clientX: 150, clientY: 100, bubbles: true,
				})
			);
			app.surface.style.width = '300px';
			const expTouchDrag = expectedMove(app.surface, app.desk, 200, 100);
			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 11, pointerType: 'touch', clientX: 200, clientY: 100, bubbles: true,
				})
			);
			const gotTouchDrag = lastMoveCmd(sent);
			app.surface.dispatchEvent(
				new PointerEvent('pointerup', {
					pointerId: 11, pointerType: 'touch', clientX: 200, clientY: 100, bubbles: true,
				})
			);
			record(
				'P1 touch drag after same-frame resize 600->300',
				gotTouchDrag && gotTouchDrag[0] === expTouchDrag[0] && gotTouchDrag[1] === expTouchDrag[1],
				{ expected: expTouchDrag, got: gotTouchDrag }
			);
		}

		{
			// Touch two-finger scroll delta after same-frame resize
			const { app, sent } = freshDom(1200, 800);
			const zoom = createZoom(app);
			setupPointer(app, zoom, () => {});
			await nextFrame();

			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 1, pointerType: 'mouse', clientX: 50, clientY: 50, bubbles: true,
				})
			);
			app.surface.dispatchEvent(
				new PointerEvent('pointerdown', {
					pointerId: 20, pointerType: 'touch', clientX: 100, clientY: 100, bubbles: true,
				})
			);
			app.surface.dispatchEvent(
				new PointerEvent('pointerdown', {
					pointerId: 21, pointerType: 'touch', clientX: 140, clientY: 100, bubbles: true,
				})
			);
			app.surface.style.width = '300px';
			const liveDeskPerPx = app.desk.w / app.surface.getBoundingClientRect().width;
			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 20, pointerType: 'touch', clientX: 100, clientY: 130, bubbles: true,
				})
			);
			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 21, pointerType: 'touch', clientX: 140, clientY: 130, bubbles: true,
				})
			);
			await nextFrame();
			const gotScroll = lastScrollCmd(sent);
			const expScrollY = -30 * liveDeskPerPx;
			record(
				'P1 touch two-finger scroll delta after same-frame resize',
				gotScroll && Math.abs(gotScroll[1] - expScrollY) < 0.01,
				{ expectedScrollY: expScrollY, gotScroll }
			);
		}

		{
			// Trackpad glide delta and single-read after same-frame resize
			const { app, sent } = freshDom(1200, 800);
			const zoom = createZoom(app);
			const ptr = setupPointer(app, zoom, () => {});
			ptr.setTrackpad(true);
			await nextFrame();

			// Place pointer at center (600, 400)
			app.surface.dispatchEvent(
				new PointerEvent('pointerdown', {
					pointerId: 30, pointerType: 'touch', clientX: 100, clientY: 100, bubbles: true,
				})
			);
			// Move past SLOP to enter trackpad 'move' mode and warm any same-frame cache
			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 30, pointerType: 'touch', clientX: 120, clientY: 100, bubbles: true,
				})
			);
			const before = lastMoveCmd(sent);
			// Resize surface 600 -> 300 in the same frame before ResizeObserver
			app.surface.style.width = '300px';
			let rectCalls = 0;
			const origRect = app.surface.getBoundingClientRect.bind(app.surface);
			app.surface.getBoundingClientRect = () => {
				rectCalls++;
				return origRect();
			};
			// Same-frame fast move (dt <= 1ms -> MAX_GAIN=3):
			// live width 300 (deskPerPx=4) => dx=10 * 4 * 3 = 120; stale width 600 => 60.
			app.surface.dispatchEvent(
				new PointerEvent('pointermove', {
					pointerId: 30, pointerType: 'touch', clientX: 130, clientY: 100, bubbles: true,
				})
			);
			app.surface.getBoundingClientRect = origRect;
			const after = lastMoveCmd(sent);
			const deltaX = after[0] - before[0];
			record(
				'P1 trackpad glide uses live bounds and single rect read after resize',
				deltaX === 120 && rectCalls === 1,
				{ before, after, deltaX, rectCalls }
			);
		}

		// ================================================================
		// 3. P3 reviewer repro: cursor cache hash collision + hotspot + 32-entry cap
		// ================================================================
		{
			const { app } = freshDom(1200, 800);
			app.view.scale = 1;
			const cursor = createCursor(app);

			function makeCursorMsg(w, h, hx, hy, firstBytes) {
				const buf = new ArrayBuffer(14 + w * h * 4);
				const dv = new DataView(buf);
				dv.setUint8(0, 2);
				dv.setUint16(2, w);
				dv.setUint16(4, h);
				dv.setUint16(6, hx);
				dv.setUint16(8, hy);
				const rgba = new Uint8Array(buf, 14);
				rgba.set(firstBytes, 0);
				return buf;
			}

			const origToDataURL = HTMLCanvasElement.prototype.toDataURL;
			let encodeCount = 0;
			HTMLCanvasElement.prototype.toDataURL = function (...args) {
				encodeCount++;
				return origToDataURL.apply(this, args);
			};

			try {
				const msgA = makeCursorMsg(24, 24, 2, 3, [216, 203, 8, 255, 34, 232, 132, 255]);
				const msgB = makeCursorMsg(24, 24, 2, 3, [159, 155, 81, 255, 17, 39, 144, 255]);

				cursor.set(msgA);
				const urlA1 = app.surface.style.cursor;
				const countAfterA1 = encodeCount;

				cursor.set(msgB);
				const urlB = app.surface.style.cursor;
				const countAfterB = encodeCount;

				cursor.set(msgA);
				const urlA2 = app.surface.style.cursor;
				const countAfterA2 = encodeCount;

				record(
					'P3 repro: colliding 24x24 cursors A->B->A render distinct B and reuse A',
					urlA1 !== urlB && urlA2 === urlA1 && countAfterA1 === 1 && countAfterB === 2 && countAfterA2 === 2,
					{
						distinctAB: urlA1 !== urlB,
						sameA: urlA2 === urlA1,
						encodeCounts: [countAfterA1, countAfterB, countAfterA2],
					}
				);

				// Hotspot mismatch verification (same RGBA + dims, different hotspot)
				const msgA_hot2 = makeCursorMsg(24, 24, 9, 11, [216, 203, 8, 255, 34, 232, 132, 255]);
				cursor.set(msgA_hot2);
				const curHot2 = app.surface.style.cursor;
				const countAfterHot2 = encodeCount;
				cursor.set(msgA_hot2);
				const countAfterHot2Repeat = encodeCount;
				record(
					'P3 hotspot check: different hotspot does not falsely hit entry and applies new hotspot',
					curHot2.includes(' 9 11,') && countAfterHot2 === 3 && countAfterHot2Repeat === 3,
					{ cursorCss: curHot2.slice(-30), countAfterHot2, countAfterHot2Repeat }
				);

				// Mutation safety: mutating caller buffer after set() does not corrupt cache
				const mutableBuf = makeCursorMsg(16, 16, 0, 0, [10, 20, 30, 255]);
				cursor.set(mutableBuf);
				const urlOrig = app.surface.style.cursor;
				const countMut1 = encodeCount;
				new Uint8Array(mutableBuf, 14).set([99, 88, 77, 255]);
				cursor.set(mutableBuf);
				const urlMut = app.surface.style.cursor;
				const countMut2 = encodeCount;
				record(
					'P3 mutation safety: mutating caller ArrayBuffer does not match stale entry',
					urlMut !== urlOrig && countMut2 === countMut1 + 1,
					{ distinct: urlMut !== urlOrig, countMut1, countMut2 }
				);

				// 32-entry cache limit
				const cursor32 = createCursor(app);
				encodeCount = 0;
				const msgs = [];
				for (let i = 0; i < 33; i++) {
					msgs.push(makeCursorMsg(16, 16, 1, 1, [i * 7, i * 3, 128, 255]));
				}
				for (let i = 0; i < 32; i++) cursor32.set(msgs[i]);
				const after32 = encodeCount;
				for (let i = 0; i < 32; i++) cursor32.set(msgs[i]);
				const after32Hits = encodeCount;
				cursor32.set(msgs[32]);
				const after33 = encodeCount;
				cursor32.set(msgs[1]);
				const afterMsg1 = encodeCount;
				cursor32.set(msgs[0]);
				const afterMsg0 = encodeCount;
				record(
					'P3 cache cap: holds 32 entries and evicts oldest on 33rd',
					after32 === 32 && after32Hits === 32 && after33 === 33 && afterMsg1 === 33 && afterMsg0 === 34,
					{ after32, after32Hits, after33, afterMsg1, afterMsg0 }
				);
			} finally {
				HTMLCanvasElement.prototype.toDataURL = origToDataURL;
			}
		}

		// ================================================================
		// 4. Earlier 10 pointer-rect Chromium cases
		// ================================================================
		{
			const { app, sent } = freshDom(1200, 800);
			const zoom = createZoom(app);
			setupPointer(app, zoom, () => {});
			await nextFrame();

			const checkMove = (label, type, x, y) => {
				const exp = expectedMove(app.surface, app.desk, x, y);
				app.surface.dispatchEvent(
					new PointerEvent(type, {
						pointerId: 1, pointerType: 'mouse', button: 0,
						clientX: x, clientY: y, bubbles: true,
					})
				);
				const got = lastMoveCmd(sent);
				record(
					label,
					got && got[0] === exp[0] && got[1] === exp[1],
					{ expected: exp, got }
				);
			};

			// Case 1: Baseline pointermove
			checkMove('10-case #1: baseline pointermove', 'pointermove', 300, 200);

			// Case 2 & 3: After window.scrollTo (pointermove & pointerdown)
			const scroller = document.getElementById('scroller');
			scroller.style.overflow = 'visible';
			scroller.style.height = 'auto';
			window.scrollTo(40, 90);
			await nextFrame();
			checkMove('10-case #2: after window.scrollTo (pointermove)', 'pointermove', 250, 150);
			checkMove('10-case #3: after window.scrollTo (pointerdown)', 'pointerdown', 260, 160);
			window.scrollTo(0, 0);
			await nextFrame();

			// Case 4: After scrolling an overflow ancestor container
			scroller.style.overflow = 'auto';
			scroller.style.height = '300px';
			scroller.scrollTop = 75;
			scroller.scrollLeft = 25;
			await nextFrame();
			checkMove('10-case #4: after overflow ancestor scroll', 'pointermove', 220, 140);
			scroller.scrollTop = 0;
			scroller.scrollLeft = 0;
			scroller.style.height = '100%';
			await nextFrame();

			// Case 5: Showing a 110px sibling banner + same-tick pointerdown
			document.getElementById('banner').style.display = 'block';
			checkMove('10-case #5: 110px sibling banner + same-tick pointerdown', 'pointerdown', 310, 240);

			// Case 6: Shifting marginLeft/marginTop + same-tick pointermove
			app.surface.style.marginLeft = '45px';
			app.surface.style.marginTop = '35px';
			checkMove('10-case #6: marginLeft/marginTop shift + pointermove', 'pointermove', 350, 290);

			// Case 7: After window resize
			app.surface.style.width = '480px';
			app.surface.style.height = '320px';
			window.dispatchEvent(new Event('resize'));
			checkMove('10-case #7: after window resize', 'pointermove', 280, 260);

			// Case 8: After pinch zoom (zoom.begin + zoom.pinch)
			zoom.begin(200, 200, 50);
			zoom.pinch(200, 200, 100);
			checkMove('10-case #8: after pinch zoom', 'pointermove', 300, 250);

			// Case 9: After zoom.pan
			zoom.pan(-40, -30);
			checkMove('10-case #9: after zoom.pan', 'pointermove', 320, 270);

			// Case 10: After zoom.fit
			document.getElementById('banner').style.display = 'none';
			app.surface.style.marginLeft = '0px';
			app.surface.style.marginTop = '0px';
			app.surface.style.width = '600px';
			app.surface.style.height = '400px';
			zoom.fit();
			checkMove('10-case #10: after zoom.fit', 'pointermove', 330, 220);
		}

		return checks;
	})()`);

	let failed = 0;
	for (const c of results) {
		const tag = c.pass ? 'PASS' : 'FAIL';
		if (!c.pass) failed++;
		console.log(`[${tag}] ${c.name} ${c.pass ? '' : JSON.stringify(c.detail)}`);
	}
	console.log(`\nSummary: ${results.length - failed}/${results.length} passed`);
	if (failed > 0) process.exitCode = 1;
} finally {
	await browser.close();
	server.close();
	fs.rmSync(tmpDir, { recursive: true, force: true });
}
