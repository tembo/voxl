// The on-screen keyboard on touch devices: opening and closing it, the row of keys
// phone keyboards lack, and keeping the spot being typed at in view, zoomed in to the
// desktop's actual size if the view shows it smaller.
import type { App } from './app';
import { el } from './app';
import type { setupKeyboard } from './keyboard';
import { shiftIntoView } from './viewport';
import type { Zoom } from './zoom';

/** The page doesn't know where the desktop's text fields are, so it keeps this much
 * around the last tap in view (CSS px). */
const TAP_HEIGHT = 32;
const TAP_WIDTH = 80;
/** Embedded: how much of the desktop below that to show above the key row (CSS px). */
const BELOW_TAP = 40;

export function setupTouchKeyboard(
	app: App,
	keys: ReturnType<typeof setupKeyboard>,
	zoom: Zoom
) {
	const { kbd, surface, tools, desk } = app;
	const row = el('touch-keys');
	const copy = el('copy-btn');
	const viewport = window.visualViewport;
	/** The last tap, as a fraction of the desktop. */
	let last = { x: 0.5, y: 0.5 };
	/** How far the desktop is moved to keep it in view. */
	let shift = 0;
	let copyTimer: ReturnType<typeof setTimeout> | undefined;
	let keyboardUp = false;
	let back: CloseWatcher | undefined;
	/** zoom.changes() when opening the keyboard zoomed in; null if it didn't. */
	let zoomedAt: number | null = null;

	function layout() {
		if (row.hidden) return;
		const top = viewport?.offsetTop ?? 0;
		const end = top + (viewport?.height ?? innerHeight);
		const rowTop = end - row.offsetHeight;
		row.style.top = `${rowTop}px`;
		const box = surface.getBoundingClientRect();
		const x = box.left + last.x * box.width;
		const y = box.top - shift + last.y * box.height - TAP_HEIGHT / 2;
		// On a wide screen the row takes only the side away from the tap (index.html),
		// which may then sit beside it instead of above it.
		row.style.left = '';
		const docked = row.offsetWidth < innerWidth;
		let bottom = rowTop;
		if (docked) {
			const onRight = x < innerWidth / 2;
			const left = onRight ? innerWidth - row.offsetWidth : 0;
			row.style.left = `${left}px`;
			const clear = onRight
				? x + TAP_WIDTH / 2 <= left
				: x - TAP_WIDTH / 2 >= row.offsetWidth;
			if (clear) bottom = end;
		}
		if (app.inIframe) {
			// A frame can't see the keyboard, but the browser scrolls the embedding page
			// to the focused element as it opens. Bring the tapped spot down to the key
			// row, with some of the desktop below it, and put kbd over both.
			const rest = box.top - shift + box.height - y - TAP_HEIGHT;
			const room = bottom - top - TAP_HEIGHT;
			const below = docked ? 0 : Math.max(0, Math.min(BELOW_TAP, rest, room));
			shift = bottom - below - TAP_HEIGHT - y;
			const from = Math.min(y + shift, rowTop);
			kbd.style.top = `${from}px`;
			kbd.style.height = `${end - from}px`;
		} else if (box.height > bottom - top)
			// Too tall to show whole: keep the tapped spot above the keys.
			shift = shiftIntoView(top, bottom, y, TAP_HEIGHT);
		else shift = shiftIntoView(top, bottom, box.top - shift, box.height);
		surface.style.top = `${shift}px`;
	}

	function open() {
		if (app.readOnly || !desk.w) return;
		const opening = row.hidden;
		row.hidden = false;
		tools.hidden = true;
		visible?.disconnect();
		// A frame isn't told that Android's Back hid the keyboard. Take the next Back to
		// close the row, or it would leave the page.
		if (app.inIframe && !back && 'CloseWatcher' in window) {
			back = new CloseWatcher();
			back.addEventListener('close', close);
		}
		// Before focusing: focus is what makes the browser scroll to kbd.
		layout();
		if (!keys.focusSoft()) return close();
		if (opening) zoomToTap();
	}
	/** Zoom in on the last tap, so what's typed there can be read. */
	function zoomToTap() {
		const box = surface.getBoundingClientRect();
		const x = box.left + last.x * box.width,
			y = box.top + last.y * box.height;
		if (zoom.zoomIn(x, y, layout)) zoomedAt = zoom.changes();
	}
	function close() {
		back?.destroy();
		back = undefined;
		keyboardUp = false;
		// Zoom back out, unless the user zoomed since.
		if (zoomedAt !== null && zoomedAt === zoom.changes()) zoom.fit();
		zoomedAt = null;
		if (!row.hidden) {
			row.hidden = true;
			tools.hidden = false;
			if (visible) visible.observe(document.documentElement);
			else {
				shift = 0;
				surface.style.top = '';
			}
		}
		keys.blurSoft();
	}
	// Embedded: the page stays scrolled after the keyboard closes, so keep the desktop
	// in the part of the frame that shows.
	const visible = app.inIframe
		? new IntersectionObserver(
				(entries) => {
					const { top, bottom, height } = entries.at(-1)!.intersectionRect;
					if (!row.hidden || !height) return;
					// Its size without the zoom, so that Reset leaves it in view too.
					const { offsetTop: y, offsetHeight: h } = surface;
					// If it doesn't fit, leave it: scrolling the page reaches all of it.
					shift = h > height ? 0 : shiftIntoView(top, bottom, y - shift, h);
					surface.style.top = `${shift}px`;
				},
				{ threshold: Array.from({ length: 101 }, (_, i) => i / 100) }
			)
		: undefined;
	function resize() {
		if (row.hidden) return;
		const up =
			!!viewport && innerHeight - viewport.height * viewport.scale > 120;
		// Android's Back hides the keyboard without blurring kbd.
		if (keyboardUp && !up) return close();
		keyboardUp = up;
		layout();
	}
	viewport?.addEventListener('resize', resize);
	viewport?.addEventListener('scroll', layout);
	window.addEventListener('resize', layout);
	kbd.addEventListener('blur', () => {
		if (!row.hidden) close();
	});
	el('kb-btn').addEventListener('click', open);

	// Keep focus on kbd, or the keyboard closes. Safari on iPhone sometimes sends
	// mousedown, which moves focus, even when pointerdown was prevented.
	for (const type of ['pointerdown', 'mousedown'])
		row.addEventListener(type, (e) => e.preventDefault());
	row.addEventListener('click', (e) => {
		const key = (e.target as Element).closest('button')?.dataset.key;
		if (!key) return;
		if (key === 'Hide') close();
		else keys.shortcut(key);
	});

	function hideCopy() {
		clearTimeout(copyTimer);
		copy.hidden = true;
	}
	copy.addEventListener('click', () => {
		keys.shortcut('Copy');
		hideCopy();
	});

	return {
		/** The desktop went away, or this viewer may no longer type. */
		update() {
			if (!app.readOnly && desk.w) return;
			hideCopy();
			close();
		},
		/** A tap at (x, y) on the desktop. */
		tap(x: number, y: number) {
			if (!desk.w) return;
			hideCopy();
			keys.resetText();
			last = { x: x / desk.w, y: y / desk.h };
			// Also brings back a keyboard that Android's Back hid.
			if (!row.hidden) open();
		},
		/** A gesture that may have selected text: offer to copy it. */
		selection() {
			if (app.readOnly || !desk.w) return;
			clearTimeout(copyTimer);
			copy.hidden = false;
			copyTimer = setTimeout(hideCopy, 10000);
		},
	};
}
