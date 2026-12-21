// The remote cursor, drawn locally by the browser so pointer movement has no stream
// latency. Cursor messages: type byte, pad, width, height, hot x, hot y (u16 each),
// serial (u32), then RGBA.
import type { App } from './app';
import { el } from './app';

// On-screen cursor size bounds in CSS pixels, applied to the image's longer side.
// 24 is the standard pointer size (Xcursor's default), so a desktop scaled down
// into a small window (an embedded sidebar) keeps a normal-sized pointer.
const MIN_CURSOR_PX = 24;
const MAX_CURSOR_PX = 128;
const CURSOR_CACHE_MAX = 32;

interface CursorCacheEntry {
	w: number;
	h: number;
	hx: number;
	hy: number;
	dpw: number;
	dph: number;
	hash: number;
	rgba: Uint8ClampedArray;
	url: string;
}

function hashRgba(bytes: Uint8ClampedArray): number {
	let h = 0x811c9dc5;
	for (let i = 0; i < bytes.length; i++)
		h = Math.imul(h ^ bytes[i], 0x01000193);
	return h >>> 0;
}

function bytesEqual(a: Uint8ClampedArray, b: Uint8ClampedArray): boolean {
	if (a.length !== b.length) return false;
	for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
	return true;
}

export function createCursor(app: App) {
	let msg: ArrayBuffer | null = null;
	const src = document.createElement('canvas');
	const scaled = document.createElement('canvas');
	const cache: CursorCacheEntry[] = [];
	/** Trackpad mode's cursor (pointer.ts), which shows the same image. */
	const pointer = el('pointer');

	function apply() {
		if (!msg) return;
		const v = new DataView(msg);
		const w = v.getUint16(2),
			h = v.getUint16(4),
			hx = v.getUint16(6),
			hy = v.getUint16(8);
		if (!w || !h) {
			app.surface.style.cursor = 'none';
			pointer.classList.add('none');
			return;
		}
		// Cursor images are in desktop pixels; show them at the on-screen scale, but
		// never smaller than a normal pointer.
		const dpr = window.devicePixelRatio || 1;
		const size = Math.max(w, h);
		const s = Math.min(
			Math.max(app.view.scale, MIN_CURSOR_PX / size),
			MAX_CURSOR_PX / size
		);
		const cw = Math.max(1, Math.round(w * s)),
			ch = Math.max(1, Math.round(h * s));
		const dpw = Math.max(1, Math.round(cw * dpr)),
			dph = Math.max(1, Math.round(ch * dpr));
		const rgba = new Uint8ClampedArray(msg, 14, w * h * 4);
		const hash = hashRgba(rgba);
		let url: string | undefined;
		for (let i = 0; i < cache.length; i++) {
			const e = cache[i];
			if (
				e.hash === hash &&
				e.w === w &&
				e.h === h &&
				e.hx === hx &&
				e.hy === hy &&
				e.dpw === dpw &&
				e.dph === dph &&
				bytesEqual(e.rgba, rgba)
			) {
				url = e.url;
				if (i > 0) {
					for (let j = i; j > 0; j--) cache[j] = cache[j - 1];
					cache[0] = e;
				}
				break;
			}
		}
		if (!url) {
			if (src.width !== w || src.height !== h) {
				src.width = w;
				src.height = h;
			}
			src.getContext('2d')!.putImageData(new ImageData(rgba, w, h), 0, 0);
			scaled.width = dpw;
			scaled.height = dph;
			const cx = scaled.getContext('2d')!;
			cx.imageSmoothingQuality = 'high';
			cx.clearRect(0, 0, dpw, dph);
			cx.drawImage(src, 0, 0, dpw, dph);
			url = scaled.toDataURL('image/png');
			cache.unshift({
				w,
				h,
				hx,
				hy,
				dpw,
				dph,
				hash,
				rgba: rgba.slice(),
				url,
			});
			if (cache.length > CURSOR_CACHE_MAX) cache.pop();
		}
		const hsx = Math.round(hx * s),
			hsy = Math.round(hy * s);
		app.surface.style.cursor =
			dpr > 1
				? `-webkit-image-set(url(${url}) ${dpr}x) ${hsx} ${hsy}, url(${url}) ${hsx} ${hsy}, default`
				: `url(${url}) ${hsx} ${hsy}, default`;
		if (dpr > 1 && !app.surface.style.cursor)
			app.surface.style.cursor = `url(${url}) ${hsx} ${hsy}, default`;
		Object.assign(pointer.style, {
			backgroundImage: `url(${url})`,
			width: `${cw}px`,
			height: `${ch}px`,
			margin: `${-hsy}px 0 0 ${-hsx}px`,
			transformOrigin: `${hsx}px ${hsy}px`,
		});
		pointer.classList.remove('none');
	}

	return {
		set(buf: ArrayBuffer) {
			msg = buf;
			apply();
		},
		apply,
	};
}
