// Touch works like a phone's own browser: tap = click, swipe = scroll, long press =
// right click, long press then move = left-drag (select text, drag things), pinch =
// zoom the view in or out. The content follows the fingers: one or two fingers move
// a zoomed-in view, and scroll the desktop once the view reaches its edge.
//
// Trackpad mode (the toolbar's trackpad button) makes the screen work like a laptop's
// trackpad instead: one finger moves the cursor from where it is, farther the faster
// it moves; tap = click and two-finger tap = right click where the cursor is; press
// and hold, then move = drag. Two fingers and pinch work as above.
import { cmd } from '../protocol';
import type { App } from './app';
import type { Zoom } from './zoom';

const SLOP = 10;
const LONG_PRESS = 550;
/** A tap this soon (GTK's and Qt's double-click time) and this close (CSS px) after
 * the last one clicks the same spot, so double-taps double-click even though the
 * finger lands a little off. */
const MULTI_TAP_MS = 400;
const MULTI_TAP_PX = 24;
/** Trackpad mode: two fingers lifted this soon after landing, without moving, right click. */
const TWO_TAP_MS = 300;
/** Trackpad mode's pointer acceleration: the cursor moves (1 + ACCEL * speed) times as
 * far across the desktop on screen as the finger, speed in CSS px per ms, at most
 * MAX_GAIN times: slow moves are precise, fast ones cross the screen. */
const ACCEL = 0.8;
const MAX_GAIN = 3;
/** Fling: a swipe keeps scrolling after the finger lifts, slowing by this factor per ms
 * (a phone's own deceleration), until it drops below MIN_FLING CSS px per ms. A finger
 * held still for FLING_WINDOW ms before lifting doesn't fling. */
const FRICTION = 0.998;
const MIN_FLING = 0.02;
const FLING_WINDOW = 100;

interface Hooks {
	/** A tap clicked where the pointer is. */
	tap(): void;
	/** A drag or double-tap may have selected text. */
	selection(): void;
	/** Move the remote pointer to a client (CSS pixel) position. */
	moveTo(x: number, y: number): void;
	/** Trackpad mode: move the remote pointer by (dx, dy) desktop pixels. */
	moveBy(dx: number, dy: number): void;
	/** Trackpad mode: send the cursor's position again, so a click lands on it. */
	point(): void;
	queueScroll(dx: number, dy: number): void;
	deskPerPx(): number;
	zoom: Zoom;
}

export function createTouch(app: App, hooks: Hooks) {
	const { send } = app;
	const pts = new Map<number, { x: number; y: number }>();
	let trackpad = false;
	/** 'two': two fingers down, not yet moved enough to tell a scroll from a pinch.
	 * 'move': trackpad mode, one finger moving the cursor.
	 * 'hold': held still past a long press; a move drags, lifting right clicks. */
	let mode:
		| 'pending'
		| 'hold'
		| 'drag'
		| 'move'
		| 'two'
		| 'scroll'
		| 'pinch'
		| 'done'
		| null = null;
	let start = { x: 0, y: 0 };
	let timer: ReturnType<typeof setTimeout> | undefined;
	let lastMid: [number, number] = [0, 0];
	let startMid: [number, number] = [0, 0];
	let startSpread = 0;
	let lastTap = { x: 0, y: 0, t: -Infinity };
	/** Scroll velocity in CSS px per ms, and when it was last measured. */
	let vel: [number, number] = [0, 0];
	let velT = 0;
	let fling = 0;
	/** Scroll by (dx, dy) CSS px: move a zoomed-in view first, then the desktop. */
	function scrollBy(dx: number, dy: number) {
		const k = hooks.deskPerPx();
		const [rx, ry] = hooks.zoom.pan(dx, dy);
		hooks.queueScroll(-rx * k, -ry * k);
	}
	function startFling() {
		let [vx, vy] = vel;
		let t = performance.now();
		const step = (now: number) => {
			const dt = now - t;
			t = now;
			const f = Math.pow(FRICTION, dt);
			vx *= f;
			vy *= f;
			if (Math.hypot(vx, vy) < MIN_FLING) {
				fling = 0;
				return;
			}
			scrollBy(vx * dt, vy * dt);
			fling = requestAnimationFrame(step);
		};
		fling = requestAnimationFrame(step);
	}
	function stopFling() {
		cancelAnimationFrame(fling);
		fling = 0;
	}
	/** Trackpad mode: where the finger was, and when, at the last cursor move. */
	let last = { x: 0, y: 0, t: 0 };
	/** When the second finger landed. */
	let twoAt = 0;
	const mid = (): [number, number] => {
		let x = 0,
			y = 0;
		for (const p of pts.values()) {
			x += p.x;
			y += p.y;
		}
		return [x / pts.size, y / pts.size];
	};
	/** Mean distance of the fingers from their centroid (half the gap for two). */
	const spread = () => {
		const [mx, my] = mid();
		let d = 0;
		for (const p of pts.values()) d += Math.hypot(p.x - mx, p.y - my);
		return d / pts.size;
	};
	/** Measure the gesture from where the fingers are now (they were added or lifted). */
	const rebase = () => {
		startMid = lastMid = mid();
		startSpread = spread();
		if (mode === 'pinch') hooks.zoom.begin(...startMid, startSpread);
	};
	const click = (button: number) => {
		send(cmd.button(button, true));
		send(cmd.button(button, false));
	};
	/** Trackpad mode: move the cursor as far as the finger moved, more when it's fast. */
	function glide(p: { x: number; y: number }, t: number) {
		const dx = p.x - last.x,
			dy = p.y - last.y;
		const speed = Math.hypot(dx, dy) / Math.max(1, t - last.t);
		const k = hooks.deskPerPx() * Math.min(MAX_GAIN, 1 + ACCEL * speed);
		last = { x: p.x, y: p.y, t };
		hooks.moveBy(dx * k, dy * k);
	}

	function down(e: PointerEvent) {
		stopFling();
		try {
			app.surface.setPointerCapture(e.pointerId);
		} catch {}
		pts.set(e.pointerId, { x: e.clientX, y: e.clientY });
		if (pts.size === 1) {
			mode = 'pending';
			start = { x: e.clientX, y: e.clientY };
			last = { ...start, t: e.timeStamp };
			timer = setTimeout(() => {
				if (mode !== 'pending') return;
				if (trackpad) {
					// Held still: press the button where the cursor is and drag from there.
					hooks.point();
					send(cmd.button(1, true));
					mode = 'drag';
				} else mode = 'hold';
				navigator.vibrate?.(10);
			}, LONG_PRESS);
		} else {
			if (pts.size === 2) {
				clearTimeout(timer);
				if (mode === 'drag') send(cmd.button(1, false));
				mode = 'two';
				twoAt = e.timeStamp;
			}
			rebase();
		}
	}
	function move(e: PointerEvent) {
		const p = pts.get(e.pointerId);
		if (!p) return;
		p.x = e.clientX;
		p.y = e.clientY;
		if (mode === 'pending' && Math.hypot(p.x - start.x, p.y - start.y) > SLOP) {
			clearTimeout(timer);
			if (trackpad) mode = 'move';
			else {
				mode = 'scroll';
				// Wheel events go to what's under the pointer, so scroll what's under the finger.
				hooks.moveTo(start.x, start.y);
				lastMid = [start.x, start.y];
				vel = [0, 0];
				velT = e.timeStamp;
			}
		}
		if (mode === 'hold' && Math.hypot(p.x - start.x, p.y - start.y) > SLOP) {
			mode = 'drag';
			hooks.moveTo(start.x, start.y);
			send(cmd.button(1, true));
		}
		if (mode === 'move' || (mode === 'drag' && trackpad)) glide(p, e.timeStamp);
		else if (mode === 'drag') hooks.moveTo(p.x, p.y);
		if (pts.size < 2 && mode !== 'scroll') return;
		if (mode === 'two') {
			// A pinch changes the fingers' gap faster than it moves their centroid
			// (twice as fast with one finger still); a scroll moves them together.
			const [mx, my] = mid();
			const moved = Math.hypot(mx - startMid[0], my - startMid[1]);
			const gap = 2 * Math.abs(spread() - startSpread);
			if (gap > SLOP && gap > moved) {
				mode = 'pinch';
				rebase();
			} else if (moved > SLOP) {
				mode = 'scroll';
				if (!trackpad) hooks.moveTo(...startMid);
			}
		}
		if (mode === 'pinch') hooks.zoom.pinch(...mid(), spread());
		else if (mode === 'scroll') {
			const m = mid();
			const dx = m[0] - lastMid[0],
				dy = m[1] - lastMid[1],
				dt = e.timeStamp - velT;
			if (dt > 0) {
				vel = [0.8 * (dx / dt) + 0.2 * vel[0], 0.8 * (dy / dt) + 0.2 * vel[1]];
				velT = e.timeStamp;
			}
			scrollBy(dx, dy);
			lastMid = m;
		}
	}
	function up(e: PointerEvent) {
		if (!pts.delete(e.pointerId)) return;
		if (mode === 'pending') {
			clearTimeout(timer);
			if (trackpad) {
				// The cursor stays put between taps, so double-taps double-click.
				hooks.point();
				click(1);
				hooks.tap();
			} else {
				const now = performance.now();
				const double =
					now - lastTap.t < MULTI_TAP_MS &&
					Math.hypot(start.x - lastTap.x, start.y - lastTap.y) < MULTI_TAP_PX;
				const at = double ? lastTap : start;
				lastTap = { x: at.x, y: at.y, t: now };
				hooks.moveTo(at.x, at.y);
				click(1);
				hooks.tap();
				if (double) hooks.selection();
			}
			mode = 'done';
		} else if (mode === 'hold') {
			hooks.moveTo(start.x, start.y);
			click(3);
			mode = 'done';
		} else if (mode === 'drag') {
			if (!trackpad) hooks.moveTo(e.clientX, e.clientY);
			send(cmd.button(1, false));
			hooks.selection();
			mode = 'done';
		} else if (mode === 'move') mode = 'done';
		else if (
			mode === 'two' &&
			trackpad &&
			pts.size === 1 &&
			e.timeStamp - twoAt < TWO_TAP_MS
		) {
			hooks.point();
			click(3);
			mode = 'done';
		} else if (mode === 'two' || mode === 'scroll' || mode === 'pinch') {
			if (
				mode === 'scroll' &&
				pts.size === 0 &&
				e.timeStamp - velT < FLING_WINDOW
			)
				startFling();
			if (pts.size < 2) mode = 'done';
			else rebase();
		}
		if (pts.size === 0) mode = null;
	}
	function cancel(e: PointerEvent) {
		clearTimeout(timer);
		if (mode === 'drag') send(cmd.button(1, false));
		pts.delete(e.pointerId);
		mode = pts.size ? 'done' : null;
	}
	/** Switch trackpad mode on or off, ending a gesture in progress. */
	function setTrackpad(on: boolean) {
		trackpad = on;
		clearTimeout(timer);
		if (mode === 'drag') send(cmd.button(1, false));
		mode = pts.size ? 'done' : null;
	}
	return { down, move, up, cancel, setTrackpad };
}
