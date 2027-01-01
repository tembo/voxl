// The launch film: DOOM on six machines at once, in noVNC's browser tabs and in voxl desktop, with
// the same keys pressed at the same moments. Both windows are footage; capture/race/ says how it's
// made. Then the app's overview becomes its icon. Everything is a function of the time in seconds.
import { cutRect, icon, smoothRect } from './icon.js';

export const width = 1080, height = 1350, fps = 60, length = 13;
const paper = '#f2f2f1', ink = '#111111';

// The two windows are as large as each other, and so is the app's in its own points.
const app = { w: 1040, h: 624, bar: 40, radius: 11 };
const tiles = [0, 1, 2, 3, 4, 5].map((i) => ({ x: 25 + (i % 3) * 337, y: i < 3 ? 102 : 342, w: 317, h: 178 }));
const scale = 0.904, left = (width - app.w * scale) / 2;
const rows = { top: 92, app: 756 };

/** When the keys are pressed, as in capture/race/plan.json, and what follows. */
const keys = [[2, 2], [3, 3], [4, 4], [5, 5], [6, 6], [7, 1], [7.25, 2], [7.5, 3], [7.75, 4], [8, 5], [8.25, 6]];
const at = { grid: 9, leave: 9.55, stack: 10.25, name: 11 };

// MARK: Timing

const clamp = (x) => Math.min(Math.max(x, 0), 1);
const lerp = (a, b, p) => a + (b - a) * p;
const smooth = (p) => p * p * (3 - 2 * p);
const part = (t, from, to) => clamp((t - from) / (to - from));
/** cubic-bezier(.3, 0, .12, 1): off quickly, then a soft landing. */
function swift(x) {
  if (x <= 0 || x >= 1) return clamp(x);
  const f = (a, b, t) => 3 * a * t * (1 - t) ** 2 + 3 * b * t * t * (1 - t) + t ** 3;
  let lo = 0, hi = 1;
  for (let i = 0; i < 40; i++) { const m = (lo + hi) / 2; f(0.3, 0.12, m) < x ? (lo = m) : (hi = m); }
  return f(0, 1, (lo + hi) / 2);
}
const between = (a, b, p) => Object.fromEntries(Object.keys(b).filter((k) => typeof b[k] === 'number').map((k) => [k, lerp(a[k], b[k], p)]));

// MARK: Footage

const race = await (await fetch('/footage/race.json')).json();
const load = async (url) => { const image = new Image(); image.src = url; await image.decode(); return image; };
const pictures = { shadow: await load('/chrome/shadow-wide.png') };
const frameAt = (t) => Math.min(Math.floor(t * fps + 1e-3), Math.round(at.stack * fps));
export async function prepare(t) {
  await Promise.all(['top', 'app'].map(async (side) => {
    const n = race[side].frames[frameAt(t)], url = `/footage/${side}/${String(n + 1).padStart(4, '0')}.jpg`;
    if (pictures[side]?.url !== url) { pictures[side] = await load(url); pictures[side].url = url; }
  }));
}
/** Pictures that were new in the last second, read twice a second. The overview isn't counted. */
const rate = (side, t) => race[side].fps[Math.floor(Math.min(t, side === 'app' ? at.grid - 0.01 : 99) * 2 + 1e-6) * fps / 2];

// MARK: The windows

/** Where the app's window is: below noVNC's, then in the middle. */
function view(t) {
  const p = swift(part(t, at.leave, at.stack + 0.1)), zoom = lerp(scale, 0.96, p);
  return { zoom, x: (width - app.w * zoom) / 2, y: lerp(rows.app, (height - app.h * zoom) / 2 - 40, p) };
}
function drawWindow(c, image, { x, y, zoom }) {
  c.save();
  c.translate(x, y);
  c.scale(zoom, zoom);
  c.drawImage(pictures.shadow, -23, -19, 1086, 670);
  const shape = smoothRect({ x: 0, y: 0, w: app.w, h: app.h, top: app.radius, bottom: app.radius });
  c.clip(shape);
  c.drawImage(image, 0, 0, app.w, app.h);
  c.restore();
}

function drawHeader(c, t, y, title, side) {
  const right = width - left, middle = y - 42;
  c.textBaseline = 'alphabetic';
  c.textAlign = 'left';
  c.fillStyle = ink;
  c.font = '600 42px Inter';
  c.letterSpacing = '-1.2px';
  c.fillText(title, left, middle + 15);
  c.letterSpacing = '0px';

  // The rate.
  const w = 138, h = 50, value = String(rate(side, t));
  c.fillStyle = '#fff';
  c.beginPath();
  c.roundRect(right - w, middle - h / 2, w, h, h / 2);
  c.fill();
  c.fillStyle = side === 'app' ? '#28c840' : '#ff5f57';
  c.beginPath();
  c.arc(right - w + 24, middle, 6, 0, 7);
  c.fill();
  c.fillStyle = ink;
  c.font = '650 27px Inter';
  c.textAlign = 'right';
  c.fillText(value, right - w + 78, middle + 9.5);
  c.fillStyle = '#77777a';
  c.font = '450 20px Inter';
  c.textAlign = 'left';
  c.fillText('fps', right - w + 86, middle + 9);

  // The keys: the one pressed last is dark, and goes down as it's pressed.
  const [pressed, key] = keys.findLast(([k]) => k <= t + 1e-6) ?? [-9, 1];
  const size = 38, gap = 8, start = right - w - 30 - 6 * size - 5 * gap;
  for (let k = 1; k <= 6; k++) {
    const on = k === key && !(side === 'app' && t >= at.grid), down = on ? 1 - smooth(part(t, pressed + 0.03, pressed + 0.2)) : 0;
    c.save();
    c.translate(start + (k - 1) * (size + gap) + size / 2, middle);
    c.scale(1 - 0.12 * down, 1 - 0.12 * down);
    c.fillStyle = on ? ink : '#fff';
    c.beginPath();
    c.roundRect(-size / 2, -size / 2, size, size, 10);
    c.fill();
    c.fillStyle = on ? '#fff' : '#a0a0a2';
    c.font = '550 19px Inter';
    c.textAlign = 'center';
    c.fillText(String(k), 0, 7);
    c.restore();
  }
}

// MARK: The overview becomes the icon

const body = { x: 325, y: 400, w: 430, h: 430 }, unit = body.w / icon.body.w;
const placed = ({ x, y, w, h, top, bottom }) => ({
  x: body.x + (x - icon.body.x) * unit, y: body.y + (y - icon.body.y) * unit, w: w * unit, h: h * unit, top: top * unit, bottom: bottom * unit,
});
const places = { body: placed(icon.body), front: placed(icon.front), middle: placed(icon.middle), back: placed(icon.back) };
function stack(t) {
  const v = view(at.stack + 0.1), on = (from, to) => swift(part(t, at.stack + from, at.stack + to));
  const now = view(t), onPage = (r) => ({ x: now.x + r.x * now.zoom, y: now.y + r.y * now.zoom, w: r.w * v.zoom, h: r.h * v.zoom, top: app.radius * v.zoom, bottom: app.radius * v.zoom });
  const f = places.front, under = { x: f.x + 24, y: f.y + 24, w: f.w - 48, h: f.h - 48, top: 30, bottom: 40 };
  const to = (i, place, from, until) => between(onPage(tiles[i]), place, on(from, until));
  return {
    tile: between(onPage({ x: 0, y: 0, w: app.w, h: app.h }), places.body, on(0, 0.72)),
    1: to(1, places.front, 0.03, 0.75), 0: to(0, places.middle, 0.01, 0.69), 2: to(2, places.back, 0, 0.67),
    3: to(3, under, 0, 0.56), 4: to(4, under, 0, 0.56), 5: to(5, under, 0, 0.56),
  };
}
function shade(c, shape, stops) {
  const g = c.createLinearGradient(0, shape.y, 0, shape.y + shape.h);
  stops.forEach(([p, color]) => g.addColorStop(p, color));
  return g;
}
const spare = document.createElement('canvas'), sc = spare.getContext('2d', { willReadFrequently: true });
/** A screen on its way to being a layer of the icon: its detail goes soft, then plain. */
function drawLayer(c, i, r, path, fill, plain) {
  c.save();
  c.clip(path);
  if (plain < 1) {
    const ratio = tiles[i].w / tiles[i].h, k = c.getTransform().a, pad = 1 + 0.16 * plain;
    const w = Math.max(r.w, r.h * ratio) * pad, h = w / ratio, s = pictures.app.naturalWidth / app.w, from = tiles[i];
    spare.width = Math.ceil(w * k);
    spare.height = Math.ceil(h * k);
    sc.imageSmoothingQuality = 'high';
    sc.drawImage(pictures.app, from.x * s, from.y * s, from.w * s, from.h * s, 0, 0, spare.width, spare.height);
    if (plain > 0.002) c.filter = `blur(${(plain * 15 * k).toFixed(2)}px) saturate(${1 - 0.7 * plain})`;
    c.drawImage(spare, r.x + (r.w - w) / 2, r.y + (r.h - h) / 2, w, h);
    c.filter = 'none';
  }
  if (plain > 0) {
    c.globalAlpha = smooth(part(plain, 0.12, 1));
    c.fillStyle = fill;
    c.fill(path);
  }
  c.restore();
}
function drawStack(c, t) {
  const now = stack(t), { tile } = now, shape = smoothRect(tile), since = (from, to) => smooth(part(t, at.stack + from, at.stack + to));
  const finish = smooth(part(swift(part(t, at.stack, at.stack + 0.72)), 0.35, 1));
  const shadow = 1 - since(-0.14, 0.06), kx = tile.w / app.w, ky = tile.h / app.h;
  if (shadow > 0) {
    c.globalAlpha = shadow;
    c.drawImage(pictures.shadow, tile.x - 23 * kx, tile.y - 19 * ky, 1086 * kx, 670 * ky);
  }
  c.globalAlpha = 1;
  c.fillStyle = '#000';
  c.fill(shape);
  c.globalAlpha = finish;
  c.fillStyle = shade(c, tile, icon.tile);
  c.fill(shape);

  // What belongs to the window goes first: its title bar, the names and the ring.
  const leaving = 1 - since(0, 0.12);
  if (leaving > 0) {
    c.save();
    c.clip(shape);
    c.globalAlpha = leaving;
    c.drawImage(pictures.app, tile.x, tile.y, tile.w, tile.h);
    c.restore();
  }
  c.globalAlpha = finish;
  const d = 1.5 * unit;
  c.strokeStyle = shade(c, tile, icon.rim);
  c.lineWidth = 3 * unit;
  c.stroke(smoothRect({ x: tile.x + d, y: tile.y + d, w: tile.w - 2 * d, h: tile.h - 2 * d, top: tile.top - d, bottom: tile.bottom - d }));
  c.globalAlpha = 1;

  if (t < at.stack + 0.63) for (const i of [3, 5, 4]) drawLayer(c, i, now[i], smoothRect(now[i]), '#2a2a2a', since(0.399, 0.58));
  // A screen behind is cut off until only its top shows, from where the one in front hides it.
  const cut = since(0.5, 0.9);
  for (const [i, before, { fill }] of [[2, now[0], icon.back], [0, now[1], icon.middle]]) {
    const y = lerp(before.y + 110 * unit, before.y - icon.space * unit, cut);
    drawLayer(c, i, now[i], cut > 0 ? cutRect(now[i], y, icon.cut * unit * cut) : smoothRect(now[i]), fill, since(0.357, 0.756));
  }
  drawLayer(c, 1, now[1], smoothRect(now[1]), shade(c, now[1], icon.lit), since(0.378, 0.819));
}

// MARK: The page

/** Points that show how fast things move, for the motion blur. */
export function marks(t) {
  const corners = (r) => [[r.x, r.y], [r.x + r.w, r.y + r.h]];
  if (t < at.leave) return {};
  if (t < at.stack) { const v = view(t); return { app: corners({ x: v.x, y: v.y, w: app.w * v.zoom, h: app.h * v.zoom }) }; }
  return Object.fromEntries(Object.entries(stack(t)).map(([k, r]) => [k, corners(r)]));
}
export function samples(t, shutter) {
  const a = marks(t), b = marks(t + shutter);
  const far = Math.max(0, ...Object.keys(a).filter((k) => b[k]).flatMap((k) => a[k].map((p, i) => Math.hypot(p[0] - b[k][i][0], p[1] - b[k][i][1]))));
  return Math.min(Math.max(Math.ceil(far * 1.2), 1), 48);
}
export function draw(c, t) {
  c.imageSmoothingQuality = 'high';
  c.fillStyle = paper;
  c.fillRect(0, 0, width, height);

  // noVNC and both headers go as the app moves to the middle.
  const gone = swift(part(t, at.leave, at.leave + 0.5)), here = 1 - smooth(part(t, at.leave, at.leave + 0.3));
  if (here > 0) {
    c.save();
    c.globalAlpha = here;
    c.translate(0, -60 * gone);
    drawHeader(c, t, rows.top, 'noVNC', 'top');
    drawWindow(c, pictures.top, { x: left, y: rows.top, zoom: scale });
    drawHeader(c, t, rows.app, 'voxl desktop', 'app');
    c.restore();
  }
  if (t < at.stack) drawWindow(c, pictures.app, view(t));
  else drawStack(c, t);

  const p = part(t, at.name, at.name + 0.45);
  if (p > 0) {
    c.globalAlpha = smooth(p);
    c.fillStyle = ink;
    c.font = '600 60px Inter';
    c.letterSpacing = '-1.8px';
    c.textAlign = 'center';
    c.fillText('voxl desktop', width / 2, 936 + 10 * (1 - swift(p)));
    c.letterSpacing = '0px';
    c.globalAlpha = 1;
  }
}
