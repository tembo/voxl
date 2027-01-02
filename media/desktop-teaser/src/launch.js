// The launch film: what voxl desktop does, shown by using it. A Mac's desktop with the app's window on
// it: a Linux, a macOS, a Windows and a Raspberry Pi desktop are its tabs, every cut is a change of tab,
// and the machines do the talking. The window is footage of the real app and the machines are real
// recordings (capture/tabs/ says how they're made). The desktop around it is drawn here, and so are
// full screen and the overview after it. Then the app's overview becomes its icon. Everything is a function of the time
// in seconds.
import { cutRect, icon, smoothRect } from './icon.js';

export const width = 1920, height = 1200, fps = 60, length = 27.25;
const paper = '#f2f2f1', ink = '#111111';

// The screen is 1600 by 1000 points, with the window in the middle of it. The window is drawn in its own
// points, `app`, which are `big` of the screen's, and `footage` is where it was when it was filmed. The
// machine's picture has the shape of the screen, so in full screen it fills it.
const screen = { x: 0, y: 0, w: 1600, h: 1000 }, zoom = width / screen.w, big = 1.18;
const app = { w: 1043, h: 690, radius: 11 }, footage = { x: 120, y: 33 };
const win = { x: (screen.w - app.w * big) / 2, y: (screen.h - app.h * big) / 2, w: app.w * big, h: app.h * big };
const onScreen = (r) => ({ x: win.x + r.x * big, y: win.y + r.y * big, w: r.w * big, h: r.h * big });
const inside = { x: 8, y: 40, w: 1027, h: 642 };
// The overview, in the window's points.
const tiles = [0, 1, 2, 3].map((i) => ({ x: 108.5 + (i % 2) * 423, y: i < 2 ? 60.5 : 374.5, w: 403, h: 252 })), tileCorner = 9;

/** The film takes longer over things than the recordings do. Each line is a shot: when it starts in the film,
 *  and the part of the recordings it shows, which then holds still until the next one. */
const shots = [
  [0, 0, 1.45], [2, 1.53, 2.45], [3.25, 2.53, 3.2], [4.5, 3.28, 3.95],  // this is a computer, so is this, and this, even this
  [5.75, 4.03, 4.2], [6.25, 4.27, 4.45], [6.75, 4.53, 4.7],  // and back through them
  [7.25, 4.78, 6.45], [10, 8.53, 10.95], [12.75, 11.03, 12.2], [14.5, 12.28, 13.4],
  [16.25, 14, 14.99], [17.5, 15, 16.99], [20, 17, 18.99], [22, 19, 19.74], [22.75, 19.75, 20.99], [24.5, 21, 99],
];
const recorded = (t) => { const [from, a, b] = shots.findLast(([from]) => t >= from); return Math.min(a + t - from, b); };
/** Shots whose screen was recorded on its own: folder, when, and how far into it they start. */
const inserts = [['hello', 3.25, 4.5, 0], ['hello', 6.25, 6.75, 1.25], ['tabs', 7.25, 10, 0]];
const insert = (t) => inserts.find(([, from, to]) => t >= from && t < to);

/** When things happen in the recordings. What's before `line` is as capture/tabs/r/plan.json has it. */
const at = { line: 14, full: 15, tabs: [[17, 'mac'], [17.5, 'windows'], [18, 'pi'], [18.5, 'linux']], leave: 19, grid: 19.75, stack: 21, name: 21.75 };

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
const names = ['finder', 'safari', 'messages', 'voxl', 'tembo', 'music', 'notes'];
const pictures = Object.fromEntries(await Promise.all([
  ...['wallpaper.jpg', 'menu.png', 'status.png', 'clock.png', 'file.png', 'label.png', 'label-selected.png', ...names.map((n) => `${n}.png`)]
    .map(async (f) => [f.split('.')[0], await load(`/footage/mac/${f}`)]),
  (async () => ['overview', await load('/footage/overview.png')])(),
]));
const ghost = await (await fetch('/footage/ghost.json')).json();
const frame = (t, from) => String(Math.max(Math.floor((t - from) * fps + 1e-3), 0) + 1).padStart(4, '0');
const order = ['linux', 'mac', 'windows', 'pi'];
/** Each machine's picture at a moment. */
const source = {
  linux: (t) => `linux/${frame(Math.min(t, 23), 13.9)}`, mac: () => 'mac/0001', pi: () => 'pi/0001',
  windows: (t, film) => `windows/${frame(t < 18.5 ? t - 17.5 : Math.min(film - 22.25, 2.4), 0)}`,
};
const filmed = {};
const front = (t) => at.tabs.findLast(([from]) => t >= from)?.[1] ?? 'linux';
export async function prepare(film) {
  const t = recorded(film), want = {}, own = insert(film);
  filmed.own = undefined;
  if (own) want.own = `/footage/full/${own[0]}/${frame(film - own[1] + own[3], 0)}.jpg`;
  if (t < at.full + 0.6 || t >= at.leave) want.film = `/footage/win/${frame(Math.min(t, 13.4), 0)}.jpg`;
  if (t >= at.line) for (const m of t < at.grid ? [front(t)] : order) want[m] = `/footage/full/${source[m](Math.min(t, at.stack), Math.min(film, 24.5))}.jpg`;
  await Promise.all(Object.entries(want).map(async ([k, url]) => { if (filmed[k]?.url !== url) { const p = await load(url); p.url = url; filmed[k] = p; } }));
}

// MARK: The overview becomes the icon

const body = { x: 770, y: 352, w: 380, h: 380 }, unit = body.w / icon.body.w;
const placed = ({ x, y, w, h, top, bottom }) => ({
  x: body.x + (x - icon.body.x) * unit, y: body.y + (y - icon.body.y) * unit, w: w * unit, h: h * unit, top: top * unit, bottom: bottom * unit,
});
const places = { body: placed(icon.body), front: placed(icon.front), middle: placed(icon.middle), back: placed(icon.back) };
function stack(t) {
  const on = (from, to) => swift(part(t, at.stack + from, at.stack + to)), corner = tileCorner * big * zoom;
  const onPage = (r, top = corner) => { const o = onScreen(r); return { x: o.x * zoom, y: o.y * zoom, w: o.w * zoom, h: o.h * zoom, top, bottom: top }; };
  const f = places.front, under = { x: f.x + 24, y: f.y + 24, w: f.w - 48, h: f.h - 48, top: 30, bottom: 40 };
  const to = (i, place, from, until) => between(onPage(tiles[i]), place, on(from, until));
  return {
    tile: between(onPage({ x: 0, y: 0, w: app.w, h: app.h }, app.radius * big * zoom), places.body, on(0, 0.72)),
    0: to(0, places.front, 0.03, 0.75), 1: to(1, places.middle, 0.01, 0.69), 2: to(2, places.back, 0, 0.67), 3: to(3, under, 0, 0.56),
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
    const ratio = screen.w / screen.h, k = c.getTransform().a, pad = 1 + 0.16 * plain;
    const w = Math.max(r.w, r.h * ratio) * pad, h = w / ratio;
    spare.width = Math.ceil(w * k);
    spare.height = Math.ceil(h * k);
    sc.imageSmoothingQuality = 'high';
    sc.drawImage(filmed[order[i]], 0, 0, spare.width, spare.height);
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
  const lifted = 1 - since(0, 0.2);
  c.save();
  if (lifted > 0) { c.shadowColor = `rgba(18,18,24,${0.45 * lifted})`; c.shadowBlur = 54 * 2 * zoom; c.shadowOffsetY = 24 * 2 * zoom; }
  c.fillStyle = '#000';
  c.fill(shape);
  c.restore();
  c.globalAlpha = finish;
  c.fillStyle = shade(c, tile, icon.tile);
  c.fill(shape);

  // What belongs to the window goes first: its title bar, the names and the ring.
  const leaving = 1 - since(0, 0.12);
  if (leaving > 0) {
    c.save();
    c.clip(shape);
    c.globalAlpha = leaving;
    c.drawImage(filmed.film, 4, 4, app.w * 2 - 8, inside.y * 2, tile.x, tile.y, tile.w, inside.y * tile.h / app.h);
    drawNames(c, leaving, { x: tile.x, y: tile.y + inside.y * tile.h / app.h, w: tile.w, h: tile.h * (1 - inside.y / app.h) });
    c.restore();
  }
  c.globalAlpha = finish;
  const d = 1.5 * unit;
  c.strokeStyle = shade(c, tile, icon.rim);
  c.lineWidth = 3 * unit;
  c.stroke(smoothRect({ x: tile.x + d, y: tile.y + d, w: tile.w - 2 * d, h: tile.h - 2 * d, top: tile.top - d, bottom: tile.bottom - d }));
  c.globalAlpha = 1;

  if (t < at.stack + 0.63) drawLayer(c, 3, now[3], smoothRect(now[3]), '#2a2a2a', since(0.399, 0.58));
  // A screen behind is cut off until only its top shows, from where the one in front hides it.
  const cut = since(0.5, 0.9);
  for (const [i, before, { fill }] of [[2, now[1], icon.back], [1, now[0], icon.middle]]) {
    const y = lerp(before.y + 110 * unit, before.y - icon.space * unit, cut);
    drawLayer(c, i, now[i], cut > 0 ? cutRect(now[i], y, icon.cut * unit * cut) : smoothRect(now[i]), fill, since(0.357, 0.756));
  }
  drawLayer(c, 0, now[0], smoothRect(now[0]), shade(c, now[0], icon.lit), since(0.378, 0.819));
}

// MARK: The Mac

const between4 = (a, b, p) => ({ x: lerp(a.x, b.x, p), y: lerp(a.y, b.y, p), w: lerp(a.w, b.w, p), h: lerp(a.h, b.h, p) });
const round = (r, radius) => smoothRect({ ...r, top: radius, bottom: radius });
const grow = (r, by) => ({ x: r.x - by, y: r.y - by, w: r.w + 2 * by, h: r.h + 2 * by });
/** A picture that never changes, drawn once. */
const once = (paint) => {
  let kept;
  return (c) => {
    if (!kept) { kept = new OffscreenCanvas(2 * width, 2 * height); const k = kept.getContext('2d'); k.scale(2 * zoom, 2 * zoom); k.imageSmoothingQuality = 'high'; paint(k); }
    c.drawImage(kept, 0, 0, screen.w, screen.h);
  };
};
const wallpaper = once((c) => c.drawImage(pictures.wallpaper, 0, 0, screen.w, screen.h));
const menu = once((c) => {
  const mark = (p, x) => c.drawImage(p, x, 4, p.naturalWidth / 2, p.naturalHeight / 2);
  mark(pictures.menu, 15);
  mark(pictures.clock, screen.w - 18 - pictures.clock.naturalWidth / 2);
  mark(pictures.status, screen.w - 18 - pictures.clock.naturalWidth / 2 - 12 - pictures.status.naturalWidth / 2);
  c.globalCompositeOperation = 'source-in';
  c.fillStyle = 'rgba(0,0,0,.85)';
  c.fillRect(0, 0, screen.w, screen.h);
});
const dock = once((c) => {
  const size = 48, gap = 11, pad = 8, w = names.length * size + (names.length - 1) * gap + 2 * pad, h = size + 2 * pad;
  const r = { x: (screen.w - w) / 2, y: screen.h - 8 - h, w, h }, shape = round(r, 22);
  c.save();
  c.shadowColor = 'rgba(18,18,24,.16)'; c.shadowBlur = 26 * 2 * zoom; c.shadowOffsetY = 8 * 2 * zoom;
  c.fillStyle = '#fff'; c.fill(shape);
  c.restore();
  c.save();
  c.clip(shape);
  c.filter = `blur(${18 * 2 * zoom}px) saturate(1.3)`;
  c.drawImage(pictures.wallpaper, 0, 0, screen.w, screen.h);
  c.filter = 'none';
  c.fillStyle = 'rgba(255,255,255,.34)'; c.fillRect(r.x, r.y, r.w, r.h);
  c.restore();
  const rim = c.createLinearGradient(0, r.y, 0, r.y + r.h);
  rim.addColorStop(0, 'rgba(255,255,255,.85)'); rim.addColorStop(0.5, 'rgba(255,255,255,.25)'); rim.addColorStop(1, 'rgba(255,255,255,.55)');
  c.strokeStyle = rim; c.lineWidth = 0.75; c.stroke(round(grow(r, -0.375), 21.6));
  let x = r.x + pad;
  for (const n of names) {
    const at = { x, y: r.y + pad, w: size, h: size }, shape = round(at, 12.5);
    c.save();
    c.shadowColor = 'rgba(0,0,0,.20)'; c.shadowBlur = 5 * 2 * zoom; c.shadowOffsetY = 1.5 * 2 * zoom;
    c.fillStyle = '#888'; c.fill(round(grow(at, -0.5), 12.2));
    c.restore();
    c.save(); c.clip(shape);
    c.drawImage(pictures[n], at.x, at.y, size, size);
    c.restore();
    if (n === 'finder' || n === 'voxl') { c.fillStyle = 'rgba(0,0,0,.55)'; c.beginPath(); c.arc(x + size / 2, r.y + r.h - 3.8, 1.4, 0, 7); c.fill(); }
    x += size + gap;
  }
});
/** The Mac's own shadow under the window in front. */
const shadow = once((c) => {
  for (const [blur, y, color] of [[54, 24, 'rgba(18,18,24,.45)'], [11, 3, 'rgba(18,18,24,.22)']]) {
    c.shadowColor = color; c.shadowBlur = blur * 2 * zoom; c.shadowOffsetY = y * 2 * zoom;
    c.fillStyle = '#000'; c.fill(round(win, app.radius * big));
  }
});

// The file and the pointer are in the window's points, like the footage they go in and out of.
const file = { x: 1094, y: 248.5, w: 56, h: 37.5 }, edge = 1170 - footage.x;
/** Where the file is while it's dragged. Near the window it's where it was filmed, as it's half in it. */
function dragged(t) {
  const i = Math.floor(t * fps + 1e-3), of = (k) => ghost[k], now = of(i);
  if (!now) return;
  const even = i > 531 && i < 546 ? [0, 1].map((a) => (of(i - 1)[a] + now[a] + of(i + 1)[a]) / 3) : now;
  const x = even[0] - footage.x, far = 1302 - 1170, room = file.x - edge;
  return { x: x <= edge ? x : edge + room * (1 - (1 - Math.min((x - edge) / far, 1)) ** (far / room)), y: even[1] - footage.y, since: i - 531 };
}
function drawFile(c, selected) {
  if (selected) {
    const box = round({ x: file.x - 7, y: file.y - 17.5, w: 70, h: 70 }, 7);
    c.fillStyle = 'rgba(0,0,0,.10)'; c.fill(box);
    c.strokeStyle = 'rgba(0,0,0,.10)'; c.lineWidth = 1; c.stroke(box);
  }
  drawThumb(c, file.x, file.y, selected);
}
function drawThumb(c, x, y, selected) {
  c.save();
  c.shadowColor = 'rgba(0,0,0,.28)'; c.shadowBlur = 4 * 2 * zoom; c.shadowOffsetY = 1.5 * 2 * zoom;
  c.drawImage(pictures.file, x, y, file.w, file.h);
  c.restore();
  const p = selected ? pictures['label-selected'] : darkLabel;
  c.save();
  c.drawImage(p, x + file.w / 2 - 30.5, y + 56.5, 61, 16.5);
  c.restore();
}
function drawPointer(c, x, y) {
  const path = new Path2D();
  [[0, 0], [0, 16.6], [3.8, 13.1], [6.3, 18.9], [9.1, 17.7], [6.6, 12], [11.8, 12]].forEach((p, i) => (i ? path.lineTo(x + p[0], y + p[1]) : path.moveTo(x, y)));
  path.closePath();
  c.save();
  c.lineJoin = 'round'; c.lineWidth = 2.4; c.strokeStyle = '#fff';
  c.shadowColor = 'rgba(0,0,0,.35)'; c.shadowBlur = 3 * 2 * zoom; c.shadowOffsetY = 1 * 2 * zoom;
  c.stroke(path);
  c.restore();
  c.fillStyle = '#000'; c.fill(path);
}
/** The hand on the Mac: it comes for the file while the line before is up, takes it to the window, and comes back out. */
function pointer(t, ghost) {
  const rest = { x: 1290 - footage.x - 62, y: 560 - footage.y }, grab = { x: file.x + 28, y: file.y + 18.5 };
  if (ghost) { const p = smooth(clamp(ghost.since / 14)); return { x: ghost.x + lerp(28, 15.7, p), y: ghost.y + lerp(18.5, 17, p) }; }
  if (t < 7.65) return;
  if (t < 9) { const p = swift(part(t, 7.65, 8.4)); return { x: lerp(1215, grab.x, p), y: lerp(520, grab.y, p) + 20 * Math.sin(Math.PI * p) }; }
  if (t < 10.45) return;
  const p = smooth(part(t, 10.43, 10.88));
  return { x: lerp(900 - footage.x, 1290 - footage.x, p) - 62 * smooth(part(p, 0.75, 1)), y: lerp(330 - footage.y, rest.y, p) };
}

/** The window, from its place (0) to full screen (1). */
function drawWindow(c, t, p) {
  const m = 1 - p, picture = between4(onScreen(inside), screen, p);
  const outer = {
    x: picture.x - inside.x * big * m, y: picture.y - inside.y * big * m,
    w: picture.w + (app.w - inside.w) * big * m, h: picture.h + (app.h - inside.h) * big * m,
  };
  const shape = round(outer, app.radius * big * m + 0.01);
  if (p === 0) shadow(c);
  else {
    c.save();
    c.shadowColor = `rgba(18,18,24,${0.45 * m})`; c.shadowBlur = 54 * 2 * zoom; c.shadowOffsetY = 24 * 2 * zoom;
    c.fillStyle = '#000'; c.fill(shape);
    c.restore();
  }
  c.fillStyle = '#000';
  c.fill(shape);
  c.save();
  c.clip(round(grow(outer, -0.75 * m), (app.radius * big - 0.5) * m + 0.01));
  const bar = 1 - part(p, 0, 0.45);
  if (t < at.line) {
    c.drawImage(filmed.film, win.x, win.y, win.w, win.h);
    if (filmed.own) {
      c.save();
      c.clip(round(picture, 7.5 * big));
      c.drawImage(filmed.own, picture.x, picture.y, picture.w, picture.h);
      c.restore();
      c.strokeStyle = 'rgba(255,255,255,.15)'; c.lineWidth = 1; c.stroke(round(grow(picture, -0.5), 7 * big));
    }
  } else {
    if (bar > 0) {
      c.globalAlpha = bar;
      c.drawImage(filmed.film, 0, 0, app.w * 2, inside.y * 2, outer.x, outer.y, win.w, inside.y * big);
      c.globalAlpha = 1;
    }
    if (t < at.grid) {
      c.save();
      c.clip(round(picture, 7.5 * big * m + 0.01));
      c.drawImage(filmed[front(t)], picture.x, picture.y, picture.w, picture.h);
      c.restore();
      if (m > 0) { c.strokeStyle = `rgba(255,255,255,${0.15 * m})`; c.lineWidth = 1; c.stroke(round(grow(picture, -0.5), 7 * big * m + 0.01)); }
    } else drawOverview(c, t);
  }
  c.restore();
  if (m > 0) { c.strokeStyle = `rgba(255,255,255,${0.22 * m})`; c.lineWidth = 0.75; c.stroke(round(grow(outer, -0.375), app.radius * big * m + 0.01)); }
  return shape;
}
/** In the window's points. */
function asWindow(c, paint) { c.save(); c.translate(win.x, win.y); c.scale(big, big); paint(); c.restore(); }
/** The desktop, with the menu bar and the Dock out of sight when `away` is 1. */
function drawDesk(c, selected, away = 0) {
  wallpaper(c);
  asWindow(c, () => drawFile(c, selected));
  c.save(); c.translate(0, -34 * away); menu(c); c.restore();
  c.save(); c.translate(0, 96 * away); dock(c); c.restore();
}
/** The file's name, dark as the wallpaper is light. */
const darkLabel = (() => {
  const p = pictures.label, k = new OffscreenCanvas(p.naturalWidth, p.naturalHeight), l = k.getContext('2d');
  l.drawImage(p, 0, 0);
  l.globalCompositeOperation = 'source-in';
  l.fillStyle = 'rgba(0,0,0,.85)';
  l.fillRect(0, 0, k.width, k.height);
  return k;
})();
const empty = once((c) => drawDesk(c, false));
function drawMac(c, t, film) {
  const full = swift(part(t, at.full, at.full + 0.6)) - swift(part(t, at.leave, at.leave + 0.6)), drag = t < 10 ? dragged(t) : undefined;
  if (full === 1) { c.drawImage(filmed[front(t)], 0, 0, screen.w, screen.h); return; }
  drawDesk(c, t >= 8.5 && t < 10.3, full);
  const shape = drawWindow(c, t, full), hand = pointer(film < 10 ? film - 1.47 : t, drag);
  if (!drag && !hand) return;
  // What's over the window is in its footage already.
  c.save();
  const out = new Path2D();
  out.rect(0, 0, screen.w, screen.h);
  out.addPath(shape);
  c.clip(out, 'evenodd');
  asWindow(c, () => {
    if (drag) { c.globalAlpha = lerp(0.6, 0.97, clamp(drag.since / 8)); drawThumb(c, drag.x, drag.y, true); c.globalAlpha = 1; }
    if (hand && hand.x > app.w + (drag ? 3 : 0)) { c.globalAlpha = 1 - part(t, 12.3, 12.45); drawPointer(c, hand.x, hand.y); }
  });
  c.restore();
}

// MARK: The overview

/** The names and the ring, which are the real app's, from under the title bar. The screens go on top. */
function drawNames(c, alpha, to) {
  const s = pictures.overview.naturalWidth / 1440;
  c.globalAlpha = alpha;
  c.drawImage(pictures.overview, footage.x * s + 4, (footage.y + inside.y) * s, app.w * s - 8, (app.h - inside.y) * s - 4, to.x, to.y, to.w, to.h);
  c.globalAlpha = 1;
}
function drawOverview(c, t) {
  const p = swift(part(t, at.grid, at.grid + 0.5)), others = smooth(part(t, at.grid + 0.05, at.grid + 0.35));
  drawNames(c, smooth(part(t, at.grid + 0.22, at.grid + 0.5)), onScreen({ x: 0, y: inside.y, w: app.w, h: app.h - inside.y }));
  const place = (i, r, radius) => { c.save(); c.clip(round(r, radius)); c.drawImage(filmed[order[i]], r.x, r.y, r.w, r.h); c.restore(); };
  for (const i of [1, 2, 3]) {
    const r = tiles[i], k = lerp(1.35, 1, p);
    c.globalAlpha = others;
    place(i, onScreen({ x: lerp(tiles[0].x, r.x, k), y: lerp(tiles[0].y, r.y, k), w: r.w * k, h: r.h * k }), tileCorner * big);
  }
  c.globalAlpha = 1;
  place(0, between4(onScreen(inside), onScreen(tiles[0]), p), lerp(7.5, tileCorner, p) * big);
}

/** Points that show how fast things move, for the motion blur. */
export function marks(film) {
  const t = recorded(film);
  if (t < at.stack) return {};
  return Object.fromEntries(Object.entries(stack(t)).map(([k, r]) => [k, [[r.x, r.y], [r.x + r.w, r.y + r.h]]]));
}
export function samples(t, shutter) {
  const a = marks(t), b = marks(t + shutter);
  const far = Math.max(0, ...Object.keys(a).filter((k) => b[k]).flatMap((k) => a[k].map((p, i) => Math.hypot(p[0] - b[k][i][0], p[1] - b[k][i][1]))));
  return Math.min(Math.max(Math.ceil(far * 1.2), 1), 48);
}
export function draw(c, film) {
  const t = recorded(film);
  c.imageSmoothingQuality = 'high';
  c.fillStyle = paper;
  c.fillRect(0, 0, width, height);
  c.save();
  c.scale(zoom, zoom);
  if (t < at.stack) drawMac(c, t, film);
  else {
    c.globalAlpha = 1 - smooth(part(t, at.stack, at.stack + 0.5));
    if (c.globalAlpha > 0) empty(c);
  }
  c.restore();
  if (t >= at.stack) drawStack(c, t);

  const p = part(t, at.name, at.name + 0.45);
  if (p <= 0) return;
  c.globalAlpha = smooth(p);
  c.fillStyle = ink;
  c.font = '600 84px Inter';
  c.letterSpacing = '-2.5px';
  c.textAlign = 'center';
  c.fillText('voxl', width / 2 - 1.25, 848 + 10 * (1 - swift(p)));
  c.globalAlpha = 1;
}
