// The launch film: what voxl desktop does, shown by using it. A Mac's desktop with the app's window on
// it: a Linux, a macOS, a Windows and a Raspberry Pi desktop are its tabs, every cut is a change of tab,
// and the machines do the talking. The window is footage of the real app and the machines are real
// recordings (capture/tabs/ says how they're made). The desktop around it is drawn here, and so is
// going full screen. Then the app's overview becomes its icon. Everything is a function of the time
// in seconds.
import { cutRect, icon, smoothRect } from './icon.js';

export const width = 1920, height = 1200, fps = 60, length = 23;
const paper = '#f2f2f1', ink = '#111111';

// The screen is 1440 by 900 points. The window is in the middle of it; `footage` is where it was when
// it was filmed. The machine's picture has the shape of the screen, so in full screen it fills it.
const screen = { x: 0, y: 0, w: 1440, h: 900 }, zoom = width / screen.w;
const app = { x: 198.5, y: 105, w: 1043, h: 690, radius: 11 }, footage = { x: 120, y: 33 };
const inside = { x: 8, y: 40, w: 1027, h: 642 };
// The overview, in the window's points as it was filmed, and what it is in full screen.
const wide = screen.w / app.w, top = app.h - screen.h / wide;
const tiles = [0, 1, 2, 3].map((i) => ({ x: 108.5 + (i % 2) * 423, y: i < 2 ? 60.5 : 374.5, w: 403, h: 252 }))
  .map((r) => ({ x: r.x * wide, y: (r.y - top) * wide, w: r.w * wide, h: r.h * wide }));

/** When things happen. What's before `line` is as capture/tabs/r/plan.json has it. */
const at = { line: 14, full: 15, tabs: [[17, 'mac'], [17.5, 'windows'], [18, 'pi'], [18.5, 'linux']], grid: 19, stack: 20.25, name: 21 };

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
const names = ['finder', 'safari', 'messages', 'photos', 'music', 'voxl'];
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
  windows: (t) => `windows/${frame(Math.min(t - 17.5 + 13.55, 16.3), 13.55)}`,
};
const filmed = {};
const front = (t) => at.tabs.findLast(([from]) => t >= from)?.[1] ?? 'linux';
export async function prepare(t) {
  const want = {};
  if (t < at.full + 0.6) want.film = `/footage/win/${frame(Math.min(t, 13.4), 0)}.jpg`;
  if (t >= at.line) for (const m of t < at.grid ? [front(t)] : order) want[m] = `/footage/full/${source[m](Math.min(t, at.stack))}.jpg`;
  await Promise.all(Object.entries(want).map(async ([k, url]) => { if (filmed[k]?.url !== url) { const p = await load(url); p.url = url; filmed[k] = p; } }));
}

// MARK: The overview becomes the icon

const body = { x: 770, y: 352, w: 380, h: 380 }, unit = body.w / icon.body.w;
const placed = ({ x, y, w, h, top, bottom }) => ({
  x: body.x + (x - icon.body.x) * unit, y: body.y + (y - icon.body.y) * unit, w: w * unit, h: h * unit, top: top * unit, bottom: bottom * unit,
});
const places = { body: placed(icon.body), front: placed(icon.front), middle: placed(icon.middle), back: placed(icon.back) };
const tileCorner = 11;
function stack(t) {
  const on = (from, to) => swift(part(t, at.stack + from, at.stack + to)), corner = tileCorner * zoom;
  const onPage = (r, top = corner) => ({ x: r.x * zoom, y: r.y * zoom, w: r.w * zoom, h: r.h * zoom, top, bottom: top });
  const f = places.front, under = { x: f.x + 24, y: f.y + 24, w: f.w - 48, h: f.h - 48, top: 30, bottom: 40 };
  const to = (i, place, from, until) => between(onPage(tiles[i]), place, on(from, until));
  return {
    tile: between(onPage(screen, 0), places.body, on(0, 0.72)),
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
  c.fillStyle = '#000';
  c.fill(shape);
  c.globalAlpha = finish;
  c.fillStyle = shade(c, tile, icon.tile);
  c.fill(shape);

  // The names and the ring go first.
  const leaving = 1 - since(0, 0.12);
  if (leaving > 0) {
    c.save();
    c.clip(shape);
    drawNames(c, leaving, tile);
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
  c.fillStyle = 'rgba(12,16,24,.86)';
  c.fillRect(0, 0, screen.w, screen.h);
});
const dock = once((c) => {
  const size = 50, gap = 11, pad = 9, rule = 13, w = names.length * size + (names.length - 1) * gap + 2 * pad + rule, h = size + 2 * pad;
  const r = { x: (screen.w - w) / 2, y: screen.h - 9 - h, w, h }, shape = round(r, 22);
  c.save();
  c.shadowColor = 'rgba(20,40,80,.20)'; c.shadowBlur = 26 * 2 * zoom; c.shadowOffsetY = 8 * 2 * zoom;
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
    if (n === 'voxl') { c.fillStyle = 'rgba(0,0,0,.16)'; c.fillRect(x + (rule - gap) / 2 - 0.4, r.y + 13, 0.8, r.h - 26); x += rule; }
    const at = { x, y: r.y + pad, w: size, h: size }, shape = round(at, 13);
    c.save();
    c.shadowColor = 'rgba(0,0,0,.20)'; c.shadowBlur = 5 * 2 * zoom; c.shadowOffsetY = 1.5 * 2 * zoom;
    c.fillStyle = '#888'; c.fill(round(grow(at, -0.5), 12.7));
    c.restore();
    c.save(); c.clip(shape);
    c.drawImage(pictures[n], at.x, at.y, size, size);
    c.restore();
    if (n === 'finder' || n === 'voxl') { c.fillStyle = 'rgba(0,0,0,.55)'; c.beginPath(); c.arc(x + size / 2, r.y + r.h - 4.2, 1.5, 0, 7); c.fill(); }
    x += size + gap;
  }
});
/** The Mac's own shadow under the window in front. */
const shadow = once((c) => {
  for (const [blur, y, color] of [[46, 20, 'rgba(18,28,58,.42)'], [10, 3, 'rgba(18,28,58,.20)']]) {
    c.shadowColor = color; c.shadowBlur = blur * 2 * zoom; c.shadowOffsetY = y * 2 * zoom;
    c.fillStyle = '#000'; c.fill(round(app, app.radius));
  }
});

const file = { x: 1312, y: 353.5, w: 56, h: 37.5 }, moved = { x: app.x - footage.x, y: app.y - footage.y };
/** Where the file is while it's dragged. Near the window it's where it was filmed, as it's half in it. */
function dragged(t) {
  const i = Math.floor(t * fps + 1e-3), of = (k) => ghost[k], now = of(i);
  if (!now) return;
  const even = i > 531 && i < 546 ? [0, 1].map((a) => (of(i - 1)[a] + now[a] + of(i + 1)[a]) / 3) : now;
  const u = Math.max(even[0] - 1170, 0);
  return { x: Math.min(even[0], 1170) + u - 0.00393 * u * u + moved.x, y: even[1] + moved.y, since: i - 531 };
}
function drawFile(c, selected) {
  if (selected) {
    const box = round({ x: file.x - 7, y: file.y - 17.5, w: 70, h: 70 }, 7);
    c.fillStyle = 'rgba(0,0,0,.16)'; c.fill(box);
    c.strokeStyle = 'rgba(255,255,255,.32)'; c.lineWidth = 1.5; c.stroke(box);
  }
  drawThumb(c, file.x, file.y, selected);
}
function drawThumb(c, x, y, selected) {
  c.save();
  c.shadowColor = 'rgba(0,0,0,.28)'; c.shadowBlur = 4 * 2 * zoom; c.shadowOffsetY = 1.5 * 2 * zoom;
  c.drawImage(pictures.file, x, y, file.w, file.h);
  c.restore();
  const p = selected ? pictures['label-selected'] : pictures.label;
  c.save();
  if (!selected) { c.shadowColor = 'rgba(0,0,0,.55)'; c.shadowBlur = 3 * 2 * zoom; c.shadowOffsetY = 0.5 * 2 * zoom; }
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
/** The hand on the Mac: it comes for the file, takes it to the window, and comes back out. */
function pointer(t, ghost) {
  const rest = { x: 900 + 390 + moved.x, y: 330 + 230 + moved.y }, grab = { x: file.x + 28, y: file.y + 18.5 };
  if (ghost) { const p = smooth(clamp(ghost.since / 14)); return { x: ghost.x + lerp(28, 15.7, p), y: ghost.y + lerp(18.5, 17, p) }; }
  if (t < 7.65) return;
  if (t < 9) { const p = swift(part(t, 7.65, 8.4)); return { x: lerp(1462, grab.x, p), y: lerp(660, grab.y, p) + 20 * Math.sin(Math.PI * p) }; }
  if (t < 10.45) return;
  const p = smooth(part(t, 10.485, 10.935));
  return { x: lerp(900 + moved.x, rest.x, p), y: lerp(330 + moved.y, rest.y, p) };
}

function drawWindow(c, t) {
  const p = swift(part(t, at.full, at.full + 0.6)), m = 1 - p;
  const picture = between4({ x: app.x + inside.x, y: app.y + inside.y, w: inside.w, h: inside.h }, screen, p);
  const outer = {
    x: picture.x - inside.x * m, y: picture.y - inside.y * m,
    w: picture.w + (app.w - inside.w) * m, h: picture.h + (app.h - inside.h) * m,
  };
  const shape = round(outer, app.radius * m + 0.01);
  if (p === 0) shadow(c);
  else if (p < 1) {
    c.save();
    c.shadowColor = `rgba(18,28,58,${0.42 * m})`; c.shadowBlur = 46 * 2 * zoom; c.shadowOffsetY = 20 * 2 * zoom;
    c.fillStyle = '#000'; c.fill(shape);
    c.restore();
  }
  c.fillStyle = '#000';
  c.fill(shape);
  c.save();
  c.clip(round(grow(outer, -0.75 * m), (app.radius - 0.5) * m + 0.01));
  const bar = 1 - part(p, 0, 0.45);
  if (t < at.line) c.drawImage(filmed.film, app.x, app.y, app.w, app.h);
  else if (bar > 0) {
    const s = filmed.film.naturalWidth / app.w;
    c.globalAlpha = bar;
    c.drawImage(filmed.film, 0, 0, app.w * s, inside.y * s, outer.x, outer.y, app.w, inside.y);
    c.globalAlpha = 1;
  }
  if (t >= at.line) {
    const edge = round(picture, 7.5 * m + 0.01);
    c.save();
    c.clip(edge);
    c.drawImage(filmed[front(t)], picture.x, picture.y, picture.w, picture.h);
    c.restore();
    if (m > 0) { c.strokeStyle = `rgba(255,255,255,${0.15 * m})`; c.lineWidth = 1; c.stroke(round(grow(picture, -0.5), 7 * m + 0.01)); }
  }
  c.restore();
  if (m > 0) { c.strokeStyle = `rgba(255,255,255,${0.2 * m})`; c.lineWidth = 0.75; c.stroke(round(grow(outer, -0.375), app.radius * m + 0.01)); }
  return shape;
}
function drawMac(c, t) {
  if (t >= at.full + 0.6) { c.drawImage(filmed[front(t)], 0, 0, screen.w, screen.h); return; }
  const away = swift(part(t, at.full, at.full + 0.45)), drag = t < 10 ? dragged(t) : undefined;
  wallpaper(c);
  drawFile(c, t >= 8.5 && t < 10.3);
  c.save(); c.translate(0, -34 * away); menu(c); c.restore();
  c.save(); c.translate(0, 96 * away); dock(c); c.restore();
  const shape = drawWindow(c, t);
  // What's over the window is in its footage already.
  const hand = pointer(t, drag);
  if (!drag && !hand) return;
  c.save();
  const out = new Path2D();
  out.rect(0, 0, screen.w, screen.h);
  out.addPath(shape);
  c.clip(out, 'evenodd');
  if (drag) { c.globalAlpha = lerp(0.6, 0.97, clamp(drag.since / 8)); drawThumb(c, drag.x, drag.y, true); c.globalAlpha = 1; }
  if (hand && hand.x > app.x + app.w + 6) { c.globalAlpha = 1 - part(t, 12.3, 12.45); drawPointer(c, hand.x, hand.y); }
  c.restore();
}

// MARK: The overview, in full screen

/** The names and the ring, which are the real app's. The screens go on top. */
function drawNames(c, alpha, to) {
  const s = pictures.overview.naturalWidth / 1440;
  c.globalAlpha = alpha;
  c.drawImage(pictures.overview, footage.x * s + 4, (footage.y + top) * s, app.w * s - 8, (app.h - top) * s - 6, to.x, to.y, to.w, to.h);
  c.globalAlpha = 1;
}
function drawOverview(c, t) {
  const p = swift(part(t, at.grid, at.grid + 0.5)), others = smooth(part(t, at.grid + 0.05, at.grid + 0.35));
  c.fillStyle = '#000';
  c.fillRect(0, 0, screen.w, screen.h);
  drawNames(c, smooth(part(t, at.grid + 0.22, at.grid + 0.5)), screen);
  const place = (i, r, radius) => { c.save(); c.clip(round(r, radius)); c.drawImage(filmed[order[i]], r.x, r.y, r.w, r.h); c.restore(); };
  for (const i of [1, 2, 3]) {
    const r = tiles[i], k = lerp(1.35, 1, p);
    c.globalAlpha = others;
    place(i, { x: lerp(tiles[0].x, r.x, k), y: lerp(tiles[0].y, r.y, k), w: r.w * k, h: r.h * k }, tileCorner);
  }
  c.globalAlpha = 1;
  place(0, between4(screen, tiles[0], p), tileCorner * clamp(p * 4) + 0.01);
}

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
  if (t < at.stack) {
    c.save();
    c.scale(zoom, zoom);
    (t < at.grid ? drawMac : drawOverview)(c, t);
    c.restore();
  } else drawStack(c, t);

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
