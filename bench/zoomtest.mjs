// Touch zoom checks through the web client on an emulated phone: the keyboard's zoom
// keeps the tapped point in view through rotation, a delayed save never stores the
// keyboard's zoom, hiding the keyboard zooms back out, and a pinch while typing is
// remembered. Runs each check with and without reduced motion; exits 1 on a failure.
//
//   node bench/zoomtest.mjs [url]   (a voxl whose desktop is 2560x1600)
//   SHOTS=dir saves screenshots of the rotation check.
import { createRequire } from 'module';
const require = createRequire(
	process.env.PLAYWRIGHT_NODE_MODULES || process.cwd() + '/node_modules/'
);
const { chromium } = require('playwright');
const url = process.argv[2] || 'http://localhost:6902/';
const shots = process.env.SHOTS;

const b = await chromium.launch({
	executablePath: process.env.CHROMIUM || 'chromium',
	args: ['--no-sandbox'],
});
let failures = 0;
function check(name, ok, detail) {
	console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}${detail ? `  (${detail})` : ''}`);
	if (!ok) failures++;
}

async function phone(reducedMotion) {
	const ctx = await b.newContext({
		viewport: { width: 390, height: 844 },
		deviceScaleFactor: 3,
		isMobile: true,
		hasTouch: true,
		reducedMotion,
	});
	const p = await ctx.newPage();
	p.on('pageerror', (e) => console.log('[page]', e.message));
	const cdp = await ctx.newCDPSession(p);
	const touch = (type, pts) =>
		cdp.send('Input.dispatchTouchEvent', {
			type,
			touchPoints: pts.map(([x, y], id) => ({ x, y, id })),
		});
	const page = {
		p,
		async open() {
			await p.goto(url);
			await p.waitForFunction(
				() => document.getElementById('status').style.display === 'none',
				null,
				{ timeout: 15000 }
			);
			await p.waitForTimeout(500);
		},
		async tap(x, y) {
			await touch('touchStart', [[x, y]]);
			await p.waitForTimeout(40);
			await touch('touchEnd', []);
		},
		async pinch(x, y, from, to) {
			const steps = 8;
			await touch('touchStart', [[x - from, y], [x + from, y]]);
			for (let i = 1; i <= steps; i++) {
				const d = from + ((to - from) * i) / steps;
				await touch('touchMove', [[x - d, y], [x + d, y]]);
				await p.waitForTimeout(16);
			}
			await touch('touchEnd', []);
		},
		keyboard: () => p.tap('#kb-btn'),
		hide: () => p.tap('#touch-keys [data-key="Hide"]'),
		/** The zoom, in CSS px per desktop px, and what's saved. */
		state: () =>
			p.evaluate(() => {
				const s = document.getElementById('surface');
				const r = s.getBoundingClientRect();
				return {
					cssPerDesk: r.width / 2560,
					fit: Math.min(innerWidth / 2560, innerHeight / 1600),
					zoomed: !!s.style.transform,
					saved: localStorage.getItem('voxl-zoom'),
					typing: !document.getElementById('touch-keys').hidden,
				};
			}),
		/** Desktop pixel under a client position. */
		toDesk: (x, y) =>
			p.evaluate(
				([x, y]) => {
					const r = document.getElementById('surface').getBoundingClientRect();
					return [((x - r.left) * 2560) / r.width, ((y - r.top) * 1600) / r.height];
				},
				[x, y]
			),
		/** Where a desktop pixel is on screen, and the part of the window it should be in:
		 * above the key row while it shows. */
		locate: (dx, dy) =>
			p.evaluate(
				([dx, dy]) => {
					const r = document.getElementById('surface').getBoundingClientRect();
					const row = document.getElementById('touch-keys');
					return {
						x: r.left + (dx * r.width) / 2560,
						y: r.top + (dy * r.height) / 1600,
						w: innerWidth,
						h: row.hidden ? innerHeight : row.getBoundingClientRect().top,
					};
				},
				[dx, dy]
			),
		close: () => ctx.close(),
	};
	return page;
}

const inView = (l) => l.x >= 0 && l.x <= l.w && l.y >= 0 && l.y <= l.h;
const fmt = (l) => `${Math.round(l.x)},${Math.round(l.y)} in ${l.w}x${Math.round(l.h)}`;
/** Zoomed to the desktop's actual size at this window's fit scale. */
const actualSize = (s) => Math.abs(s.cssPerDesk - 1) < 0.02;

for (const motion of ['no-preference', 'reduce']) {
	console.log(`-- reduced motion: ${motion}`);
	const shot = async (page, name) =>
		shots && page.p.screenshot({ path: `${shots}/${motion}-${name}.png` });

	// Rotating with the keyboard open keeps the tapped point in view, both ways.
	let page = await phone(motion);
	await page.open();
	await page.p.evaluate(() => localStorage.clear());
	await page.open();
	const [dx, dy] = await page.toDesk(250, 500);
	await page.tap(250, 500);
	await page.p.waitForTimeout(300);
	await page.keyboard();
	await page.p.waitForTimeout(500);
	let l = await page.locate(dx, dy);
	check('keyboard zooms to the tapped point', inView(l) && actualSize(await page.state()), fmt(l));
	await shot(page, '1-portrait');
	await page.p.setViewportSize({ width: 844, height: 390 });
	await page.p.waitForTimeout(800);
	l = await page.locate(dx, dy);
	let s = await page.state();
	check('rotate to landscape: tapped point in view', inView(l), fmt(l));
	check('rotate to landscape: actual size at the new fit', actualSize(s) && s.typing, `${s.cssPerDesk.toFixed(3)} css px per desktop px`);
	await shot(page, '2-landscape');
	await page.p.setViewportSize({ width: 390, height: 844 });
	await page.p.waitForTimeout(800);
	l = await page.locate(dx, dy);
	s = await page.state();
	check('rotate back to portrait: tapped point in view', inView(l), fmt(l));
	check('rotate back to portrait: actual size at the new fit', actualSize(s) && s.typing, `${s.cssPerDesk.toFixed(3)} css px per desktop px`);
	await shot(page, '3-portrait-again');

	// Hiding the keyboard zooms back out, and nothing is remembered.
	await page.hide();
	await page.p.waitForTimeout(800);
	s = await page.state();
	check('hide keyboard: back to fit, nothing saved', !s.zoomed && s.saved === null, JSON.stringify(s.saved));

	// A save scheduled at fit (by a resize) doesn't store the keyboard's zoom that
	// follows it: a reload while typing fits the desktop again.
	await page.p.setViewportSize({ width: 390, height: 820 });
	await page.p.waitForTimeout(20);
	await page.keyboard();
	await page.p.waitForTimeout(350);
	s = await page.state();
	check('resize then keyboard: keyboard zoomed in', s.zoomed && s.typing);
	await page.p.reload();
	await page.p.waitForFunction(() => document.getElementById('status').style.display === 'none');
	await page.p.waitForTimeout(700);
	s = await page.state();
	check('reload while typing: fits the desktop', !s.zoomed && s.saved === null, `${s.cssPerDesk.toFixed(3)} css px per desktop px, saved ${s.saved}`);

	// A pinch while typing is the user's own zoom: it's kept on hiding the keyboard and
	// remembered across a reload.
	await page.keyboard();
	await page.p.waitForTimeout(500);
	await page.pinch(195, 300, 40, 80);
	await page.p.waitForTimeout(500);
	const pinched = (await page.state()).cssPerDesk;
	await page.hide();
	await page.p.waitForTimeout(500);
	s = await page.state();
	check('pinch while typing: kept after hiding the keyboard', s.zoomed && Math.abs(s.cssPerDesk - pinched) < 0.01, `${pinched.toFixed(3)} -> ${s.cssPerDesk.toFixed(3)}`);
	await page.p.reload();
	await page.p.waitForFunction(() => document.getElementById('status').style.display === 'none');
	await page.p.waitForTimeout(700);
	s = await page.state();
	check('pinch while typing: restored after a reload', s.zoomed && Math.abs(s.cssPerDesk - pinched) < 0.01, `${s.cssPerDesk.toFixed(3)} css px per desktop px`);
	await page.close();
}

await b.close();
console.log(failures ? `${failures} failed` : 'all passed');
process.exit(failures ? 1 : 0);
