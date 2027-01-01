// The film: one window on an empty page, which becomes the app icon. Everything is a function
// of the time in seconds. Positions in the window are in its own points, from its top left.
import { cutRect, icon, smoothRect } from './icon.js';

export const width = 1920, height = 1080, fps = 60, length = 9.8;
export const paper = '#f2f2f1';

// The app, as in MainWindow, TitleBar, MachineView, MachineGrid and MachineTile.
export const app = { w: 1040, h: 688, bar: 40, margin: 8, radius: 11 };
export const screen = { x: 8, y: 40, w: 1024, h: 640, top: app.radius, bottom: app.radius };
export const tiles = [0, 1, 2, 3, 4, 5].map((i) => ({ x: 25 + (i % 3) * 337, y: 40 + (i < 3 ? 74 : 334), w: 317, h: 198, top: app.radius, bottom: app.radius }));
const caption = 42;
// Where its tab is before it's picked. The one in front is wider, so it moves a little after.
const atlasTab = { from: 332, to: 451 }, atlasTabFront = { from: 304, to: 421 };

// MARK: The recordings

// Real desktops, in tab order, 2560x1600 each. The first two are recorded at 60 fps, along with
// where the pointer was twice a frame. See README.md.
const names = ['workshop', 'atlas', 'forge', 'orchard', 'beacon', 'tundra'];
const takes = await Promise.all(names.slice(0, 2).map(async (n) => (await fetch(`/footage/${n}.json`)).json()));
const pixel = screen.w / 2560;
const onScreen = ([x, y]) => [screen.x + x * pixel, screen.y + y * pixel];

// MARK: When things happen

const frames = (n) => n / fps;
export const at = { click: 0.34, workshop: frames(43), tab: frames(228), grid: 5.5, stack: 6.75 };
const grab = at.workshop + frames(takes[0].times.grab), drop = at.workshop + frames(takes[0].times.drop);
const turned = at.tab + frames(takes[1].times.drop);

export const clamp = (x) => Math.min(Math.max(x, 0), 1);
export const lerp = (a, b, p) => a + (b - a) * p;
export const smooth = (p) => p * p * (3 - 2 * p);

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
export const part = (t, from, to) => clamp((t - from) / (to - from));
/** Off quickly, then a soft landing. */
export const swift = bezier(0.3, 0, 0.12, 1);
/** What the app opens its overview with, in 0.28 s: MachineTile.animation. */
const overview = bezier(0.2, 0.8, 0.2, 1);

/** A value that makes moves which may overlap, so that one flows into the next. */
const moves = (start, list) => (t) => {
  let value = start, last = start;
  for (const [from, to, target] of list) { value += (target - last) * swift(part(t, from, to)); last = target; }
  return value;
};

// In on the terminal while the window still opens, and back out while the terminal is dragged.
const middle = [app.w / 2, app.h / 2], wide = 1.36, near = [470, 464];
const into = [0.47, 1.1], outOf = [grab + 0.06, grab + 0.7];
const camera = {
  x: moves(middle[0], [[...into, near[0]], [...outOf, middle[0]]]),
  y: moves(middle[1], [[...into, near[1]], [...outOf, middle[1]]]),
  zoom: (t) => Math.exp(moves(Math.log(wide), [[...into, Math.log(2.5)], [...outOf, Math.log(wide)]])(t)),
};

/** Where the pointer was in a recording, between its two points a frame. */
function recorded({ path }, t) {
  const f = clamp(t * fps * 2 / (path.length - 1)) * (path.length - 1), i = Math.min(Math.floor(f), path.length - 2);
  return onScreen([0, 1].map((k) => lerp(path[i][k], path[i + 1][k], f - i)));
}
/** From one point to another, a little off the straight line, as a hand does it. */
function hand(a, b, p, arc) {
  const q = swift(p), s = arc * Math.sin(Math.PI * q);
  return [lerp(a[0], b[0], q) - (b[1] - a[1]) * s, lerp(a[1], b[1], q) + (b[0] - a[0]) * s];
}
const tab = onScreen(takes[1].path[0]), last = [862, 470];
function pointer(t) {
  if (t < at.workshop) return hand([middle[0] + 150, middle[1] + 92], middle, part(t, -0.1, 0.3), 0.08);
  const leaves = drop + 0.1;
  if (t < leaves) return recorded(takes[0], t - at.workshop);
  if (t < at.tab) return hand(recorded(takes[0], leaves - at.workshop), tab, part(t, leaves, leaves + 0.42), -0.07);
  const rests = at.grid + 0.34;
  if (t < rests) return recorded(takes[1], t - at.tab);
  return hand(recorded(takes[1], rests - at.tab), last, part(t, rests, rests + 0.56), 0.07);
}
/** Down for a moment on a click, and for as long as something is held. */
const pressed = (t) => {
  const press = (down, up) => smooth(part(t, down - 0.05, down)) * (1 - smooth(part(t, up, up + 0.1)));
  return Math.max(press(at.click, at.click + 0.03), press(grab, drop + 0.06), press(at.tab, at.tab + 0.03), press(at.tab + frames(takes[1].times.grab), turned));
};

// MARK: Pictures

export const pictures = {};
const load = async (url) => { const image = new Image(); image.src = url; await image.decode(); return image; };
await Promise.all([
  ...['bar-workshop', 'bar-workshop-hover', 'bar-atlas-hover', 'bar-atlas', 'names-1', 'names-2', 'shadow'].map(async (n) => { pictures[n] = await load(`/chrome/${n}.png`); }),
  ...['arrow-gnome', 'arrow-kde', ...names.slice(2)].map(async (n) => { pictures[n] = await load(`/footage/${n}.png`); }),
]);
/** Loads the frames of the recordings that the picture at a time is made of. */
export async function prepare(t) {
  await Promise.all([at.workshop, at.tab].map(async (start, i) => {
    const n = Math.min(Math.max(Math.floor((t - start) * fps + 1e-3), 0), takes[i].times.end - 1), url = `/footage/${names[i]}/${String(n).padStart(4, '0')}.jpg`;
    if (pictures[names[i]]?.url !== url) { pictures[names[i]] = await load(url); pictures[names[i]].url = url; }
  }));
}
function desktop(c, i, r) { c.drawImage(pictures[names[i]], r.x, r.y, r.w, r.h); }
function hairline(c, { top, bottom, ...r }, radius, alpha = 0.1) {
  c.strokeStyle = `rgba(255,255,255,${alpha})`;
  c.lineWidth = 1;
  c.stroke(smoothRect({ x: r.x + 0.5, y: r.y + 0.5, w: r.w - 1, h: r.h - 1, top: (radius ?? top) - 0.5, bottom: (radius ?? bottom) - 0.5 }));
}
const rounded = (r, radius) => smoothRect({ ...r, top: radius, bottom: radius });
export const between = (a, b, p) => Object.fromEntries(Object.keys(b).filter((k) => typeof b[k] === 'number').map((k) => [k, lerp(a[k], b[k], p)]));

export function shade(c, shape, stops) {
  const g = c.createLinearGradient(0, shape.y, 0, shape.y + shape.h);
  stops.forEach(([at, color]) => g.addColorStop(at, color));
  return g;
}

// MARK: The window, up to the overview

const opening = (t) => swift(part(t, at.click - 0.03, at.click + 0.4));
export function drawWindow(c, t) {
  // It opens from where the pointer clicked, in the middle of the page.
  const size = lerp(0.04, 1, opening(t));
  if (t < at.click) return;
  c.save();
  c.translate(...middle);
  c.scale(size, size);
  c.translate(-middle[0], -middle[1]);
  const radius = Math.min(app.radius / size, 200);
  c.globalAlpha = smooth(part(size, 0.05, 0.5));
  c.globalAlpha *= 1 - smooth(part(t, at.stack - 0.14, at.stack + 0.06));
  c.drawImage(pictures.shadow, -23, -19, 1086, 734);
  c.globalAlpha = 1;
  const window = rounded({ x: 0, y: 0, w: app.w, h: app.h }, radius);
  c.fillStyle = '#000';
  c.fill(window);
  c.save();
  c.clip(window);
  const [x, y] = pointer(t), over = t < at.tab ? atlasTab : atlasTabFront, isOver = y < 34 && x > over.from && x < over.to;
  const bar = `bar-${t < at.tab ? 'workshop' : 'atlas'}${isOver ? '-hover' : ''}`;
  c.drawImage(pictures[bar], 0, 0, app.w, app.bar);

  const grid = overview(part(t, at.grid, at.grid + 0.28));
  if (grid > 0) drawGrid(c, t, grid, 1);
  else {
    c.save();
    c.clip(rounded(screen, radius));
    desktop(c, t < at.tab ? 0 : 1, screen);
    c.restore();
    hairline(c, screen, radius);
  }
  c.restore();
  hairline(c, { x: 0, y: 0, w: app.w, h: app.h }, radius, 0.2);
  c.restore();
}

export function drawNames(c, alpha) {
  c.globalAlpha = alpha;
  c.drawImage(pictures['names-1'], 0, 312 + 4.5, app.w, 37.5);
  c.drawImage(pictures['names-2'], 0, 572 + 4.5, app.w, 37.5);
  c.globalAlpha = 1;
}
/** The app rings the tile the pointer last moved over, and the one in front until then. */
function ringed(t) {
  let found = 1;
  for (let u = at.grid + 0.34; u <= t; u += frames(0.5)) {
    const [x, y] = pointer(u), i = tiles.findIndex((r) => x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h + caption);
    if (i >= 0) found = i;
  }
  return found;
}
export function drawRing(c, t, alpha) {
  c.globalAlpha = alpha;
  c.strokeStyle = '#e0e0e0';
  c.lineWidth = 2;
  const r = tiles[ringed(t)];
  c.stroke(smoothRect(grown(r, 3)));
  c.globalAlpha = 1;
}
/** A shape with a border around it, whose corners have the same centres. */
export const grown = (r, by) => ({ x: r.x - by, y: r.y - by, w: r.w + 2 * by, h: r.h + 2 * by, top: r.top + by, bottom: r.bottom + by });
/** The machine on screen goes into its tile, and the others appear around it. */
function drawGrid(c, t, p) {
  drawNames(c, p);
  drawRing(c, t, p);
  for (const i of [0, 2, 3, 4, 5, 1]) {
    const r = i === 1 ? between(screen, tiles[1], p) : tiles[i];
    c.globalAlpha = i === 1 ? 1 : p;
    c.save();
    c.clip(smoothRect(r));
    desktop(c, i, r);
    c.restore();
    hairline(c, r);
  }
}

// MARK: The stack

const body = { x: 750, y: 232, w: 420, h: 420 };
export const unit = body.w / icon.body.w;
const placed = ({ x, y, w, h, top, bottom }) => ({
  x: body.x + (x - icon.body.x) * unit, y: body.y + (y - icon.body.y) * unit, w: w * unit, h: h * unit, top: top * unit, bottom: bottom * unit,
});
export const places = { body: placed(icon.body), front: placed(icon.front), middle: placed(icon.middle), back: placed(icon.back) };
const spare = document.createElement('canvas'), sc = spare.getContext('2d', { willReadFrequently: true });

/** A screen on its way to being one layer of the icon: its detail goes soft, then plain. */
export function drawLayer(c, i, shape, path, fill, plain) {
  c.save();
  c.clip(path);
  if (plain < 1) {
    const { a, b } = c.getTransform(), k = Math.hypot(a, b), pad = 1 + 0.16 * plain;
    // As wide as the shape needs, in the desktop's own proportions.
    const w = Math.max(shape.w, shape.h * 1.6) * pad, h = w / 1.6;
    const r = { x: shape.x + (shape.w - w) / 2, y: shape.y + (shape.h - h) / 2, w, h };
    if (plain > 0.002) {
      spare.width = Math.ceil(w * k);
      spare.height = Math.ceil(h * k);
      sc.setTransform(k, 0, 0, k, 0, 0);
      desktop(sc, i, { x: 0, y: 0, w, h });
      c.filter = `blur(${(plain * 15 * k).toFixed(2)}px) saturate(${1 - 0.7 * plain})`;
      c.drawImage(spare, r.x, r.y, w, h);
      c.filter = 'none';
    } else desktop(c, i, r);
  }
  if (plain > 0) {
    c.globalAlpha = smooth(part(plain, 0.12, 1));
    c.fillStyle = fill;
    c.fill(path);
  }
  c.restore();
}

/** Where everything in the stack is: the window on its way to the icon's tile, and the screens. */
function stack(t, view) {
  const on = (from, to) => swift(part(t, at.stack + from, at.stack + to));
  const placeOnPage = (r) => {
    const [x, y] = onPage(view, [r.x, r.y]), radius = app.radius * view.zoom;
    return { x, y, w: r.w * view.zoom, h: r.h * view.zoom, top: radius, bottom: radius };
  };
  // Three of them slide in under the front one and stay there.
  const f = places.front, under = { x: f.x + 24, y: f.y + 24, w: f.w - 48, h: f.h - 48, top: 30, bottom: 40 };
  const to = (i, place, from, until) => between(placeOnPage(tiles[i]), place, on(from, until));
  return {
    tile: between(placeOnPage({ x: 0, y: 0, w: app.w, h: app.h }), places.body, on(0, 0.72)),
    front: to(1, places.front, 0.03, 0.75), second: to(0, places.middle, 0.01, 0.69), third: to(2, places.back, 0, 0.67),
    3: to(3, under, 0, 0.56), 4: to(4, under, 0, 0.56), 5: to(5, under, 0, 0.56),
  };
}

export function drawStack(c, t, view) {
  const places = stack(t, view), { tile, front, second, third } = places, shape = smoothRect(tile);
  const whole = swift(part(t, at.stack, at.stack + 0.72));

  // The icon has no shadow. The window's goes before its corners start to change.
  const shadow = 1 - smooth(part(t, at.stack - 0.14, at.stack + 0.06));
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
  const leaving = 1 - smooth(part(t, at.stack, at.stack + 0.12));
  if (leaving > 0) {
    c.save();
    c.clip(shape);
    c.translate(tile.x, tile.y);
    c.scale(tile.w / app.w, tile.w / app.w);
    c.globalAlpha = leaving;
    c.drawImage(pictures['bar-atlas'], 0, 0, app.w, app.bar);
    drawNames(c, leaving);
    drawRing(c, t, leaving);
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
  for (const i of [3, 5, 4]) {
    const r = places[i];
    if (t < at.stack + 0.63) {
      drawLayer(c, i, r, smoothRect(r), '#2a2a2a', plain(0.399, 0.58));
      if (edge > 0) { c.strokeStyle = `rgba(255,255,255,${0.1 * edge})`; c.lineWidth = view.zoom; c.stroke(smoothRect(r)); }
    }
  }
  // Behind the one in front of it, a screen is cut off until only its top shows. It starts
  // where the one in front hides it, so all that's seen is the gap opening.
  const cut = smooth(part(t, at.stack + 0.5, at.stack + 0.9));
  for (const [i, r, before, { fill }] of [[2, third, second, icon.back], [0, second, front, icon.middle]]) {
    const y = lerp(before.y + 110 * unit, before.y - icon.space * unit, cut);
    drawLayer(c, i, r, cut > 0 ? cutRect(r, y, icon.cut * unit * cut) : smoothRect(r), fill, plain(0.357, 0.756));
  }
  drawLayer(c, 1, front, smoothRect(front), shade(c, front, icon.lit), plain(0.378, 0.819));
}

export function drawName(c, t, all = true) {
  const line = (text, y, font, color, from) => {
    const p = part(t, from, from + 0.45);
    if (p <= 0) return;
    c.globalAlpha = smooth(p);
    c.font = font;
    c.letterSpacing = font.startsWith('6') ? '-1.6px' : '0px';
    c.textAlign = 'center';
    c.fillStyle = color;
    c.fillText(text, width / 2, y + 10 * (1 - swift(p)));
    c.globalAlpha = 1;
    c.letterSpacing = '0px';
  };
  line('voxl', 744, '600 62px Inter', '#111111', at.stack + 0.76);
  if (all) line('Every machine, one window.', 800, '400 27px Inter', '#6b6b69', at.stack + 0.86);
}

/** The Mac's arrow, or the one of the desktop it's on. Just as tall, so it doesn't jump. */
function drawPointer(c, x, y, size, press, alpha, theme) {
  c.save();
  c.globalAlpha = alpha;
  c.translate(x, y);
  c.scale(size * (1 - 0.1 * press), size * (1 - 0.1 * press));
  if (theme) {
    const [image, hotX, hotY, tall] = theme, k = 20.5 / tall;
    c.drawImage(image, -hotX * k, -hotY * k, image.width * k, image.height * k);
  } else {
    const arrow = new Path2D('M0 0V16.6L3.9 12.9 6.5 18.9 9 17.8 6.4 11.9H11.8Z'), k = c.getTransform().a;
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
  }
  c.restore();
}

const look = (t) => ({ x: camera.x(t), y: camera.y(t), zoom: camera.zoom(t) });
const onPage = (view, [x, y]) => [width / 2 + (x - view.x) * view.zoom, height / 2 + (y - view.y) * view.zoom];

/** Points on the page that show how fast things move: the pointer, and the corners of the
 *  window, of the front screen and, in the stack, of everything in it. */
export function marks(t, view = look(t)) {
  const corners = (r) => [[r.x, r.y], [r.x + r.w, r.y], [r.x, r.y + r.h], [r.x + r.w, r.y + r.h]];
  const points = { pointer: [onPage(view, pointer(t))] };
  if (t < at.stack) {
    const size = lerp(0.04, 1, opening(t));
    points.window = corners({ x: 0, y: 0, w: app.w, h: app.h }).map((p) => onPage(view, p.map((v, k) => middle[k] + (v - middle[k]) * size)));
    points.screen = corners(between(screen, tiles[1], overview(part(t, at.grid, at.grid + 0.28)))).map((p) => onPage(view, p));
  } else Object.entries(stack(t, view)).forEach(([name, r]) => { points[name] = corners(r); });
  return points;
}
/** How many moments to average for a frame: one when all is still, else about one a pixel. */
export function samples(t, shutter) { return moments(t, shutter, marks(t), marks(t + shutter)); }
export function moments(t, shutter, a, b) {
  const far = Math.max(...Object.keys(a).filter((k) => b[k] && !(k === 'pointer' && t > at.stack)).flatMap((k) => a[k].map((p, i) => Math.hypot(p[0] - b[k][i][0], p[1] - b[k][i][1]))));
  const fades = [[at.grid, 0.3], [at.stack - 0.14, 1.04], [at.stack + 0.76, 0.6]].some(([from, long]) => t >= from - shutter && t < from + long);
  return Math.min(Math.max(Math.ceil(far * 1.2), fades ? 4 : 1), 64);
}

export function draw(c, t) {
  c.imageSmoothingQuality = 'high';
  c.fillStyle = paper;
  c.fillRect(0, 0, width, height);
  const view = look(t);
  if (t < at.stack) {
    c.save();
    c.translate(width / 2, height / 2);
    c.scale(view.zoom, view.zoom);
    c.translate(-view.x, -view.y);
    drawWindow(c, t);
    c.restore();
  } else drawStack(c, t, view);
  drawName(c, t);
  const shown = 1 - smooth(part(t, at.stack - 0.06, at.stack + 0.1));
  if (shown > 0) {
    const p = pointer(t), [x, y] = onPage(view, p);
    const isRemote = opening(t) > 0.5 && t < at.grid && p[1] > screen.y;
    const theme = !isRemote ? null : t < at.tab ? [pictures['arrow-gnome'], 12, 4, 80] : [pictures['arrow-kde'], 12, 12, 72];
    drawPointer(c, x, y, 1.6 * (view.zoom / wide) ** 0.7, pressed(t), shown, theme);
  }
}
