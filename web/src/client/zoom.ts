// Zoom: magnifies the desktop on this screen (the remote desktop is unchanged). The
// view is a CSS transform on the surface, so pointer input, which maps client
// positions through the surface's on-screen box, follows it.
//
// Pinch zooms freely. Smart zoom jumps between fitting the desktop and its actual
// size (a two-finger double-tap, and the on-screen keyboard opening), and touch
// devices remember the zoom for the next visit.
import type { App } from './app';
import { el } from './app';

/** Zoom in until one desktop pixel covers this many CSS pixels. */
const MAX_CSS_PX_PER_DESK_PX = 4;
/** Smart zoom shows the desktop at its actual size: a desktop pixel per CSS pixel,
 * as a monitor at the desktop's own scaling would. */
const READABLE_CSS_PX_PER_DESK_PX = 1;
/** A two-finger double-tap zooms in at least this much, so it does something even on a
 * screen that already shows the desktop at its actual size. */
const MIN_TOGGLE_ZOOM = 2;
const ANIMATE_MS = 200;
/** localStorage key that remembers the zoom on this device (touch devices only). */
const ZOOM_KEY = 'voxl-zoom';
const SAVE_DELAY_MS = 300;

export type Zoom = ReturnType<typeof createZoom>;

interface View {
	z: number;
	tx: number;
	ty: number;
}

const fitView = (): View => ({ z: 1, tx: 0, ty: 0 });

/** An axis' offset (from `at`, the untransformed position) that keeps the zoomed
 * desktop (`size` long) covering the window, or centered in it while it is smaller. */
function place(t: number, at: number, size: number, view: number) {
	if (size <= view) return (view - size) / 2 - at;
	return Math.min(-at, Math.max(view - size - at, t));
}

/** Move an axis by `d` from where it is, `t`. The keyboard may have moved the desktop
 * past the limits in `place`: it can move back, but doesn't jump there. */
function panned(t: number, d: number, at: number, size: number, view: number) {
	if (size <= view) return t;
	return Math.min(
		Math.max(t, -at),
		Math.max(Math.min(t, view - size - at), t + d)
	);
}

export function createZoom(app: App) {
	const { surface } = app;
	const reset = el('reset-zoom');
	reset.addEventListener('click', () => {
		changes++;
		typing = null;
		animateTo(fitView());
	});
	let z = 1,
		tx = 0,
		ty = 0;
	/** The surface's untransformed box, in client pixels. */
	let box = { x: 0, y: 0, w: 0, h: 0 };
	/** The view and the fingers' centroid and spread when the pinch began. */
	let from = { z: 1, tx: 0, ty: 0, x: 0, y: 0, spread: 1 };
	/** Counts zooms the user asked for (pinch, two-finger double-tap, Reset). */
	let changes = 0;
	let anim = 0;
	let saveTimer: ReturnType<typeof setTimeout> | undefined;
	let restored = false;
	/** The keyboard's zoom (zoomIn), for typing and not one to remember: the tapped
	 * desktop point (a fraction of the desktop), where it was in the window (a fraction
	 * of the window), and what to call after the view changes. Null otherwise. */
	let typing: {
		fx: number;
		fy: number;
		sx: number;
		sy: number;
		done?: () => void;
	} | null = null;
	const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');

	function measure() {
		const r = surface.getBoundingClientRect();
		box = { x: r.left - tx, y: r.top - ty, w: r.width / z, h: r.height / z };
	}

	const limit = (nz: number) =>
		Math.min(
			Math.max(1, MAX_CSS_PX_PER_DESK_PX / app.view.scale),
			Math.max(1, nz)
		);

	/** The view at zoom `nz` with offsets (ntx, nty), kept inside the window. */
	function clamp(nz: number, ntx: number, nty: number): View {
		const cz = limit(nz);
		if (cz === 1) return fitView();
		return {
			z: cz,
			tx: place(ntx, box.x, box.w * cz, window.innerWidth),
			ty: place(nty, box.y, box.h * cz, window.innerHeight),
		};
	}
	/** The view at zoom `nz` that keeps the desktop point under (x, y) under it. */
	function around(x: number, y: number, nz: number): View {
		measure();
		const ux = (x - box.x - tx) / z,
			uy = (y - box.y - ty) / z;
		return clamp(nz, x - box.x - nz * ux, y - box.y - nz * uy);
	}

	function show(v: View) {
		({ z, tx, ty } = v);
		reset.hidden = z === 1;
		// Trackpad mode's cursor scales back by this to keep its size (index.html).
		surface.style.setProperty('--zoom', String(z));
		surface.style.transform =
			z === 1 ? '' : `translate(${tx}px, ${ty}px) scale(${z})`;
	}
	function stop() {
		cancelAnimationFrame(anim);
		anim = 0;
	}
	function set(nz: number, ntx: number, nty: number) {
		stop();
		show(clamp(nz, ntx, nty));
		save();
	}
	/** Ease from the current view to `to`, then call `done`. */
	function animateTo(to: View, done?: () => void) {
		stop();
		const start = { z, tx, ty };
		const t0 = performance.now();
		const step = (now: number) => {
			const t = reducedMotion.matches
				? 1
				: Math.min(1, (now - t0) / ANIMATE_MS);
			const k = 1 - (1 - t) ** 3;
			const lerp = (a: number, b: number) => a + (b - a) * k;
			if (t < 1) {
				show({
					z: lerp(start.z, to.z),
					tx: lerp(start.tx, to.tx),
					ty: lerp(start.ty, to.ty),
				});
				anim = requestAnimationFrame(step);
				return;
			}
			anim = 0;
			// The window may have changed size on the way (the keyboard opening).
			measure();
			show(clamp(to.z, to.tx, to.ty));
			save();
			done?.();
		};
		anim = requestAnimationFrame(step);
	}

	/** The desktop was laid out again (the window turned or changed size) while zoomed
	 * in for typing: zoom to the actual size at the new fit scale, with the tapped point
	 * where it was in the window, and let the keyboard lay out again. */
	function retype(t: NonNullable<typeof typing>) {
		stop();
		const nz = limit(READABLE_CSS_PX_PER_DESK_PX / app.view.scale);
		show(
			clamp(
				nz,
				t.sx * window.innerWidth - box.x - nz * t.fx * box.w,
				t.sy * window.innerHeight - box.y - nz * t.fy * box.h
			)
		);
		t.done?.();
	}

	/** Remember the zoom as CSS pixels per desktop pixel and the desktop point at the
	 * window's center, so it carries over to another window size or desktop size. */
	function save() {
		if (!app.isTouch || !restored || typing) return;
		// Worked out now, not when the timer fires: by then the keyboard may have zoomed in
		// for typing, which isn't to be remembered.
		const value =
			z === 1
				? null
				: JSON.stringify({
						k: z * app.view.scale,
						x: (window.innerWidth / 2 - box.x - tx) / z / box.w,
						y: (window.innerHeight / 2 - box.y - ty) / z / box.h,
					});
		clearTimeout(saveTimer);
		saveTimer = setTimeout(() => {
			try {
				if (value === null) localStorage.removeItem(ZOOM_KEY);
				else localStorage.setItem(ZOOM_KEY, value);
			} catch {}
		}, SAVE_DELAY_MS);
	}
	function restore() {
		restored = true;
		if (!app.isTouch) return;
		let saved: { k?: unknown; x?: unknown; y?: unknown } | null = null;
		try {
			saved = JSON.parse(localStorage.getItem(ZOOM_KEY) || 'null');
		} catch {}
		const { k, x, y } = saved ?? {};
		if (typeof k !== 'number' || typeof x !== 'number' || typeof y !== 'number')
			return;
		const nz = k / app.view.scale;
		set(
			nz,
			window.innerWidth / 2 - box.x - nz * x * box.w,
			window.innerHeight / 2 - box.y - nz * y * box.h
		);
	}

	return {
		/** Start a pinch with the fingers' centroid at (x, y), `spread` apart. */
		begin(x: number, y: number, spread: number) {
			stop();
			changes++;
			typing = null;
			measure();
			from = { z, tx, ty, x, y, spread: Math.max(1, spread) };
		},
		/** Zoom by how much the fingers spread, keeping the desktop under them. */
		pinch(x: number, y: number, spread: number) {
			const nz = limit((from.z * Math.max(1, spread)) / from.spread);
			// The desktop point that was under the centroid stays under it.
			const ux = (from.x - box.x - from.tx) / from.z,
				uy = (from.y - box.y - from.ty) / from.z;
			set(nz, x - box.x - nz * ux, y - box.y - nz * uy);
		},
		/** Move a zoomed-in view by (dx, dy); returns what it couldn't move (at an edge). */
		pan(dx: number, dy: number): [number, number] {
			if (z === 1) return [dx, dy];
			stop();
			// The keyboard may have moved the surface since the pinch.
			measure();
			const ox = tx,
				oy = ty;
			tx = panned(tx, dx, box.x, box.w * z, window.innerWidth);
			ty = panned(ty, dy, box.y, box.h * z, window.innerHeight);
			show({ z, tx, ty });
			save();
			return [dx - (tx - ox), dy - (ty - oy)];
		},
		/** Two-finger double-tap: zoom out to fit if zoomed in, or else in to the
		 * desktop's actual size (at least MIN_TOGGLE_ZOOM) around (x, y). */
		toggle(x: number, y: number) {
			changes++;
			typing = null;
			if (z > 1) return animateTo(fitView());
			const nz = Math.max(
				MIN_TOGGLE_ZOOM,
				READABLE_CSS_PX_PER_DESK_PX / app.view.scale
			);
			animateTo(around(x, y, nz));
		},
		/** Zoom in to the desktop's actual size around (x, y), if the view fits the
		 * desktop and shows it smaller than that. Calls `done` when the view settles.
		 * Returns whether it zoomed. */
		zoomIn(x: number, y: number, done?: () => void) {
			if (z !== 1) return false;
			const nz = limit(READABLE_CSS_PX_PER_DESK_PX / app.view.scale);
			if (nz <= 1) return false;
			measure();
			typing = {
				fx: (x - box.x - tx) / z / box.w,
				fy: (y - box.y - ty) / z / box.h,
				sx: x / window.innerWidth,
				sy: y / window.innerHeight,
				done,
			};
			animateTo(around(x, y, nz), done);
			return true;
		},
		/** Zoom out to fit the desktop. */
		fit() {
			typing = null;
			if (z !== 1) animateTo(fitView());
		},
		/** Changes to the zoom the user asked for so far. */
		changes: () => changes,
		/** Keep the view inside the window after the desktop is laid out again. */
		relayout() {
			measure();
			if (!restored) return restore();
			if (typing) return retype(typing);
			if (anim) return;
			set(z, tx, ty);
		},
	};
}
