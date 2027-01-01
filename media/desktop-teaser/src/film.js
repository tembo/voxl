// The film: one window on an empty page, which becomes the app icon. Everything is a function
// of the time in seconds. Positions in the window are in its own points, from its top left.
import { H, W, clamp, drag, dragAt, lerp, machines, smooth } from './desktops.js';
import { cutRect, icon, smoothRect } from './icon.js';

export const width = 1920, height = 1080;
const paper = '#f2f2f1';

// The app, as in MainWindow, TitleBar, MachineView, MachineGrid and MachineTile.
const app = { w: 1040, h: 688, bar: 40, margin: 8, radius: 11 };
const screen = { x: 8, y: 40, w: 1024, h: 640 };
const tiles = [0, 1, 2, 3, 4, 5].map((i) => ({ x: 25 + (i % 3) * 337, y: 40 + (i < 3 ? 74 : 334), w: 317, h: 198 }));
const atlasTab = { from: 332, to: 451 };

// MARK: When things happen

export const at = {
  click: 1.0, type: 2.35, grab: drag.from, drop: drag.to, tab: 7.15, grid: 8.5, stack: 10.35, name: 12.2,
};

/** cubic-bezier(), as in CSS and Core Animation. */
function bezier(x1, y1, x2, y2) {
  const f = (a, b, t) => 3 * a * t * (1 - t) ** 2 + 3 * b * t * t * (1 - t) + t ** 3;
  return (x) => {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    let lo = 0, hi = 1;
    for (let i = 0; i < 40; i++) { const m = (lo + hi) / 2; f(x1, x2, m) < x ? (lo = m) : (hi = m); }
    return f(y1, y2, (lo + hi) / 2);
  };
}
const settle = bezier(0.22, 0.75, 0.16, 1), open = bezier(0.42, 0, 0.1, 1), glide = bezier(0.56, 0, 0.2, 1);
const part = (t, from, to) => clamp((t - from) / (to - from));

/** A value that makes moves which may overlap: [from, to, new value]. */
const moves = (start, list) => (t) => {
  let value = start, last = start;
  for (const [from, to, target] of list) { value += (target - last) * smooth(part(t, from, to)); last = target; }
  return value;
};
const onDesktop = (x, y) => [screen.x + x * 0.64, screen.y + y * 0.64];

const middle = [app.w / 2, app.h / 2];
const near = onDesktop(570, 415), side = onDesktop(925, 505), follow = onDesktop(850, 440);
const camera = {
  x: moves(middle[0], [[1.25, 2.75, near[0]], [3.5, 4.6, side[0]], [4.6, 5.8, follow[0]], [5.55, 7.05, middle[0]]]),
  y: moves(middle[1], [[1.25, 2.75, near[1]], [3.5, 4.6, side[1]], [4.6, 5.8, follow[1]], [5.55, 7.05, middle[1]]]),
  zoom: (t) => Math.exp(moves(Math.log(1.25), [
    [1.25, 2.85, Math.log(2.9)], [3.45, 4.7, Math.log(2.35)], [5.55, 7.1, Math.log(1.25)], [6.6, 11.6, Math.log(1.29)]])(t)),
};

const grip = (t) => { const p = dragAt(t); return onDesktop(p.x + 220, p.y + 20); };
const pointerX = moves(middle[0] + 150, [[0.12, 0.92, middle[0]], [3.72, 4.4, grip(0)[0]], [5.95, 6.95, 378], [7.55, 8.45, 560]]);
const pointerY = moves(middle[1] + 92, [[0.12, 0.92, middle[1]], [3.72, 4.4, grip(0)[1]], [5.95, 6.95, 21], [7.55, 8.45, 236]]);
function pointer(t) {
  // The moves above know nothing of the drag, so what it added is taken over by the next one.
  const [x0, y0] = grip(0), [x1, y1] = grip(t), rest = 1 - smooth(part(t, 5.95, 6.95));
  return [pointerX(t) + (x1 - x0) * rest, pointerY(t) + (y1 - y0) * rest];
}
/** Down for a moment on a click, and for as long as the window is held. */
const pressed = (t) => {
  const press = (down, up) => smooth(part(t, down - 0.07, down)) * (1 - smooth(part(t, up, up + 0.14)));
  return Math.max(press(at.click, at.click + 0.03), press(at.grab - 0.04, at.drop + 0.06), press(at.tab, at.tab + 0.03));
};

// MARK: Pictures of the real app

const pictures = {};
export const ready = Promise.all(
  ['bar-workshop', 'bar-workshop-hover', 'bar-atlas-hover', 'bar-atlas', 'names-1', 'names-2', 'shadow'].map(async (name) => {
    const image = new Image();
    image.src = `/chrome/${name}.png`;
    await image.decode();
    pictures[name] = image;
  }));

/** What the overview shows of a machine. Workshop never holds still, so the app shows it for a
 *  moment and rests it for two seconds (PreviewPacer). The others change slowly enough. */
function timeInGrid(i, t) {
  if (i || t < at.grid) return t;
  const on = 0.25, round = 2.25, n = Math.floor((t - at.grid) / round);
  return at.grid + n * round + Math.min(t - at.grid - n * round, on);
}
function desktop(c, i, r, t) {
  c.save();
  c.translate(r.x, r.y);
  c.scale(r.w / W, r.h / H);
  machines[i].draw(c, t);
  c.restore();
}
function hairline(c, r, radius, alpha = 0.1) {
  c.strokeStyle = `rgba(255,255,255,${alpha})`;
  c.lineWidth = 1;
  c.stroke(smoothRect({ x: r.x + 0.5, y: r.y + 0.5, w: r.w - 1, h: r.h - 1, top: radius - 0.5, bottom: radius - 0.5 }));
}
const rounded = (r, radius) => smoothRect({ ...r, top: radius, bottom: radius });
const between = (a, b, p) => Object.fromEntries(Object.keys(b).filter((k) => typeof b[k] === 'number').map((k) => [k, lerp(a[k], b[k], p)]));

function shade(c, shape, stops) {
  const g = c.createLinearGradient(0, shape.y, 0, shape.y + shape.h);
  stops.forEach(([at, color]) => g.addColorStop(at, color));
  return g;
}

// MARK: The window, up to the overview

function drawWindow(c, t) {
  // It opens from where the pointer clicked, in the middle of the page.
  const size = open(part(t, at.click + 0.02, at.click + 1.25));
  if (size <= 0) return;
  c.save();
  c.translate(...middle);
  c.scale(size, size);
  c.translate(-middle[0], -middle[1]);
  const radius = Math.min(app.radius / size, 200);
  c.globalAlpha = smooth(part(size, 0.05, 0.6));
  c.globalAlpha *= 1 - smooth(part(t, at.stack - 0.35, at.stack + 0.15));
  c.drawImage(pictures.shadow, -23, -19, 1086, 734);
  c.globalAlpha = 1;
  const window = rounded({ x: 0, y: 0, w: app.w, h: app.h }, radius);
  c.fillStyle = '#000';
  c.fill(window);
  c.save();
  c.clip(window);
  const [x, y] = pointer(t), isOver = y < 34 && x > atlasTab.from && x < atlasTab.to;
  const bar = `bar-${t < at.tab ? 'workshop' : 'atlas'}${isOver ? '-hover' : ''}`;
  c.drawImage(pictures[bar], 0, 0, app.w, app.bar);

  const grid = open(part(t, at.grid, at.grid + 0.8));
  if (grid > 0) drawGrid(c, t, grid, 1);
  else {
    c.save();
    c.clip(rounded(screen, radius));
    desktop(c, t < at.tab ? 0 : 1, screen, t);
    c.restore();
    hairline(c, screen, radius);
  }
  c.restore();
  hairline(c, { x: 0, y: 0, w: app.w, h: app.h }, radius, 0.2);
  c.restore();
}

function drawNames(c, alpha) {
  c.globalAlpha = alpha;
  c.drawImage(pictures['names-1'], 0, 312 + 4.5, app.w, 37.5);
  c.drawImage(pictures['names-2'], 0, 572 + 4.5, app.w, 37.5);
  c.globalAlpha = 1;
}
function drawRing(c, alpha) {
  c.globalAlpha = alpha;
  c.strokeStyle = '#e0e0e0';
  c.lineWidth = 2;
  const r = tiles[1];
  c.stroke(rounded({ x: r.x - 3, y: r.y - 3, w: r.w + 6, h: r.h + 6 }, app.radius + 3));
  c.globalAlpha = 1;
}
/** The machine on screen goes into its tile, and the others appear around it. */
function drawGrid(c, t, p) {
  drawNames(c, p);
  for (const i of [0, 2, 3, 4, 5, 1]) {
    const r = i === 1 ? between(screen, tiles[1], p) : tiles[i];
    c.globalAlpha = i === 1 ? 1 : p;
    c.save();
    c.clip(rounded(r, app.radius));
    desktop(c, i, r, timeInGrid(i, t));
    c.restore();
    hairline(c, r, app.radius);
  }
  drawRing(c, p);
}

// MARK: The stack

const body = { x: 750, y: 232, w: 420, h: 420 };
const unit = body.w / icon.body.w;
const placed = ({ x, y, w, h, top, bottom }) => ({
  x: body.x + (x - icon.body.x) * unit, y: body.y + (y - icon.body.y) * unit, w: w * unit, h: h * unit, top: top * unit, bottom: bottom * unit,
});
const places = { body: placed(icon.body), front: placed(icon.front), middle: placed(icon.middle), back: placed(icon.back) };
const spare = document.createElement('canvas'), sc = spare.getContext('2d', { willReadFrequently: true });

/** A screen on its way to being one layer of the icon: its detail goes soft, then plain. */
function drawLayer(c, i, shape, path, fill, plain, t) {
  c.save();
  c.clip(path);
  if (plain < 1) {
    const k = c.getTransform().a, pad = 1 + 0.16 * plain;
    // As wide as the shape needs, in the desktop's own proportions.
    const w = Math.max(shape.w, shape.h * 1.6) * pad, h = w / 1.6;
    const r = { x: shape.x + (shape.w - w) / 2, y: shape.y + (shape.h - h) / 2, w, h };
    if (plain > 0.002) {
      spare.width = Math.ceil(w * k);
      spare.height = Math.ceil(h * k);
      sc.setTransform(k, 0, 0, k, 0, 0);
      desktop(sc, i, { x: 0, y: 0, w, h }, timeInGrid(i, t));
      c.filter = `blur(${(plain * 15 * k).toFixed(2)}px) saturate(${1 - 0.7 * plain})`;
      c.drawImage(spare, r.x, r.y, w, h);
      c.filter = 'none';
    } else desktop(c, i, r, timeInGrid(i, t));
  }
  if (plain > 0) {
    c.globalAlpha = smooth(part(plain, 0.12, 1));
    c.fillStyle = fill;
    c.fill(path);
  }
  c.restore();
}

function drawStack(c, t, view) {
  const on = (from, to) => glide(part(t, at.stack + from, at.stack + to));
  const onPage = (r) => ({
    x: width / 2 + (r.x - view.x) * view.zoom, y: height / 2 + (r.y - view.y) * view.zoom, w: r.w * view.zoom, h: r.h * view.zoom,
    top: app.radius * view.zoom, bottom: app.radius * view.zoom,
  });
  const start = onPage({ x: 0, y: 0, w: app.w, h: app.h }), whole = on(0, 1.85);
  const tile = between(start, places.body, whole), shape = smoothRect(tile);

  // The icon has no shadow. The window's goes before its corners start to change.
  const shadow = 1 - smooth(part(t, at.stack - 0.35, at.stack + 0.15));
  if (shadow > 0) {
    const kx = tile.w / app.w, ky = tile.h / app.h;
    c.globalAlpha = shadow;
    c.drawImage(pictures.shadow, tile.x - 23 * kx, tile.y - 19 * ky, 1086 * kx, 734 * ky);
    c.globalAlpha = 1;
  }
  c.fillStyle = '#000';
  c.fill(shape);
  const finish = smooth(part(whole, 0.35, 1));
  c.globalAlpha = finish;
  c.fillStyle = shade(c, tile, icon.tile);
  c.fill(shape);
  c.globalAlpha = 1;

  // What belongs to the window goes first.
  const leaving = 1 - smooth(part(t, at.stack - 0.05, at.stack + 0.28));
  if (leaving > 0) {
    c.save();
    c.clip(shape);
    c.translate(tile.x, tile.y);
    c.scale(tile.w / app.w, tile.w / app.w);
    c.globalAlpha = leaving;
    c.drawImage(pictures['bar-atlas'], 0, 0, app.w, app.bar);
    drawNames(c, leaving);
    drawRing(c, leaving);
    c.restore();
  }
  const edge = 1 - finish;
  if (edge > 0) {
    c.strokeStyle = `rgba(255,255,255,${0.2 * edge})`;
    c.lineWidth = view.zoom;
    const d = view.zoom / 2;
    c.stroke(smoothRect({ x: tile.x + d, y: tile.y + d, w: tile.w - 2 * d, h: tile.h - 2 * d, top: tile.top - d, bottom: tile.bottom - d }));
  }
  c.globalAlpha = finish;
  const d = 1.5 * unit;
  c.strokeStyle = shade(c, tile, icon.rim);
  c.lineWidth = 3 * unit;
  c.stroke(smoothRect({ x: tile.x + d, y: tile.y + d, w: tile.w - 2 * d, h: tile.h - 2 * d, top: tile.top - d, bottom: tile.bottom - d }));
  c.globalAlpha = 1;

  const plain = (from, to) => smooth(part(t, at.stack + from, at.stack + to));
  const front = between(onPage(tiles[1]), places.front, on(0.08, 1.95));
  const second = between(onPage(tiles[0]), places.middle, on(0.02, 1.66));
  const third = between(onPage(tiles[2]), places.back, on(0, 1.6));
  // Three more slide in under the front one and stay there.
  const f = places.front, under = { x: f.x + 24, y: f.y + 24, w: f.w - 48, h: f.h - 48, top: 30, bottom: 40 };
  for (const i of [3, 5, 4]) {
    const r = between(onPage(tiles[i]), under, on(0, 1.38));
    if (t < at.stack + 1.5) {
      drawLayer(c, i, r, smoothRect(r), '#2a2a2a', plain(0.95, 1.38), t);
      if (edge > 0) { c.strokeStyle = `rgba(255,255,255,${0.1 * edge})`; c.lineWidth = view.zoom; c.stroke(smoothRect(r)); }
    }
  }
  // Behind the one in front of it, a screen is cut off until only its top shows. It starts
  // where the one in front hides it, so all that's seen is the gap opening.
  const cut = smooth(part(t, at.stack + 1.2, at.stack + 2.15));
  for (const [i, r, before, { fill }] of [[2, third, second, icon.back], [0, second, front, icon.middle]]) {
    const y = lerp(before.y + 110 * unit, before.y - icon.space * unit, cut);
    drawLayer(c, i, r, cut > 0 ? cutRect(r, y, icon.cut * unit * cut) : smoothRect(r), fill, plain(0.85, 1.8), t);
  }
  drawLayer(c, 1, front, smoothRect(front), shade(c, front, icon.lit), plain(0.9, 1.95), t);
}

function drawName(c, t) {
  const line = (text, y, font, color, from) => {
    const p = part(t, from, from + 0.75);
    if (p <= 0) return;
    c.globalAlpha = smooth(p);
    c.font = font;
    c.letterSpacing = font.startsWith('6') ? '-1.6px' : '0px';
    c.textAlign = 'center';
    c.fillStyle = color;
    c.fillText(text, width / 2, y + 12 * (1 - settle(p)));
    c.globalAlpha = 1;
    c.letterSpacing = '0px';
  };
  line('voxl', 744, '600 62px Inter', '#111111', at.name);
  line('Every machine, one window.', 800, '400 27px Inter', '#6b6b69', at.name + 0.22);
}

function drawPointer(c, x, y, size, press, alpha) {
  c.save();
  c.globalAlpha = alpha;
  c.translate(x, y);
  c.scale(size * (1 - 0.13 * press), size * (1 - 0.13 * press));
  const arrow = new Path2D('M0 0V16.6L3.9 12.9 6.5 18.9 9 17.8 6.4 11.9H11.8Z');
  const k = c.getTransform().a;
  c.shadowColor = 'rgba(0,0,0,.35)';
  c.shadowBlur = 2.4 * k;
  c.shadowOffsetY = 1 * k;
  c.lineJoin = 'round';
  c.strokeStyle = '#fff';
  c.lineWidth = 2.4;
  c.stroke(arrow);
  c.shadowColor = 'transparent';
  c.fillStyle = '#0b0b0b';
  c.fill(arrow);
  c.restore();
}

export function draw(c, t) {
  c.fillStyle = paper;
  c.fillRect(0, 0, width, height);
  const view = { x: camera.x(t), y: camera.y(t), zoom: camera.zoom(t) };
  if (t < at.stack) {
    c.save();
    c.translate(width / 2, height / 2);
    c.scale(view.zoom, view.zoom);
    c.translate(-view.x, -view.y);
    drawWindow(c, t);
    c.restore();
  } else drawStack(c, t, view);
  drawName(c, t);
  const shown = 1 - smooth(part(t, at.stack - 0.45, at.stack - 0.1));
  if (shown > 0) {
    const [x, y] = pointer(t);
    drawPointer(
      c, width / 2 + (x - view.x) * view.zoom, height / 2 + (y - view.y) * view.zoom, 1.85 * (view.zoom / 1.25) ** 0.7, pressed(t), shown);
  }
}
