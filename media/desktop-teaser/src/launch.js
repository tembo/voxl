// The launch film: what voxl desktop does, shown by using it. The frame is the app's window, every cut
// is a real change of tab, and the machines do the talking. All of it is footage of the real app;
// capture/tabs/ says how it's made. Then the app's overview becomes its icon. Everything is a
// function of the time in seconds.
import { cutRect, icon, smoothRect } from './icon.js';

export const width = 1080, height = 1350, fps = 60, length = 17.5;
const paper = '#f2f2f1', ink = '#111111';

// The app's window and its overview, in the app's own points. The footage shows 940x1175 of them.
const app = { w: 900, h: 1129, radius: 11 }, zoom = width / 940;
const tiles = [0, 1, 2, 3, 4, 5].map((i) => ({ x: 25 + (i % 3) * 290, y: i < 3 ? 203 : 595.3, w: 270, h: 330 }));

/** When the overview folds, after the keys of capture/tabs/plan.json. */
const at = { stack: 14.75, name: 15.5 };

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

const load = async (url) => { const image = new Image(); image.src = url; await image.decode(); return image; };
const pictures = { shadow: await load('/chrome/shadow-tall.png'), overview: await load('/footage/overview.png') };
export async function prepare(t) {
  const url = `/footage/${String(Math.floor(Math.min(t, at.stack) * fps + 1e-3) + 1).padStart(4, '0')}.jpg`;
  if (pictures.film?.url !== url) { pictures.film = await load(url); pictures.film.url = url; }
}

// MARK: The overview becomes the icon

const body = { x: 325, y: 400, w: 430, h: 430 }, unit = body.w / icon.body.w;
const placed = ({ x, y, w, h, top, bottom }) => ({
  x: body.x + (x - icon.body.x) * unit, y: body.y + (y - icon.body.y) * unit, w: w * unit, h: h * unit, top: top * unit, bottom: bottom * unit,
});
const places = { body: placed(icon.body), front: placed(icon.front), middle: placed(icon.middle), back: placed(icon.back) };
function stack(t) {
  const on = (from, to) => swift(part(t, at.stack + from, at.stack + to)), corner = app.radius * zoom;
  const onPage = (r) => ({ x: (20 + r.x) * zoom, y: (23 + r.y) * zoom, w: r.w * zoom, h: r.h * zoom, top: corner, bottom: corner });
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
    const w = Math.max(r.w, r.h * ratio) * pad, h = w / ratio, s = pictures.overview.naturalWidth / 940, from = tiles[i];
    spare.width = Math.ceil(w * k);
    spare.height = Math.ceil(h * k);
    sc.imageSmoothingQuality = 'high';
    sc.drawImage(pictures.overview, (20 + from.x) * s, (23 + from.y) * s, from.w * s, from.h * s, 0, 0, spare.width, spare.height);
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
  const shadow = 1 - since(0, 0.16), kx = tile.w / app.w, ky = tile.h / app.h;
  if (shadow > 0) {
    c.globalAlpha = shadow;
    c.drawImage(pictures.shadow, tile.x - 23 * kx, tile.y - 19 * ky, (app.w + 46) * kx, (app.h + 46) * ky);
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
    c.drawImage(pictures.film, 20 * zoom, 23 * zoom, app.w * zoom, app.h * zoom, tile.x, tile.y, tile.w, tile.h);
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
  if (t < at.stack) return {};
  return Object.fromEntries(Object.entries(stack(t)).map(([k, r]) => [k, [[r.x, r.y], [r.x + r.w, r.y + r.h]]]));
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
  if (t < at.stack) c.drawImage(pictures.film, 0, 0, width, height);
  else drawStack(c, t);

  const line = (text, y, font, spacing, color, from) => {
    const p = part(t, from, from + 0.45);
    if (p <= 0) return;
    c.globalAlpha = smooth(p);
    c.fillStyle = color;
    c.font = font;
    c.letterSpacing = spacing;
    c.textAlign = 'center';
    c.fillText(text, width / 2, y + 10 * (1 - swift(p)));
    c.globalAlpha = 1;
  };
  line('voxl desktop', 936, '600 60px Inter', '-1.8px', ink, at.name);
  line('every computer you have, in one window', 994, '450 31px Inter', '-0.5px', '#6b6b6e', at.name + 0.3);
}
