// The six invented desktops. Each is drawn with vectors on a 1600x1000 grid at any scale, as a
// function of the film's time only, so a frame always comes out the same.
//
// The real overview rests the video of a desktop that changes five times a second or more. So
// while the grid is open (from 8.5 s) these only change in steps slower than that, which the
// app does show live.
const W = 1600, H = 1000;
const UI = 'Inter', MONO = '"JetBrains Mono"';
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x));
const lerp = (a, b, t) => a + (b - a) * t;
const smooth = (x) => { x = clamp(x); return x * x * x * (x * (6 * x - 15) + 10); };
const noise = (n) => { const s = Math.sin(n * 127.1 + 311.7) * 43758.5453; return s - Math.floor(s); };
const mix = (a, b, t) => {
  const p = (h) => [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16)), A = p(a), B = p(b);
  return `rgb(${A.map((v, i) => Math.round(lerp(v, B[i], t))).join()})`;
};

function box(c, x, y, w, h, r, fill, stroke) {
  c.beginPath();
  c.roundRect(x, y, w, h, r);
  if (fill) { c.fillStyle = fill; c.fill(); }
  if (stroke) { c.strokeStyle = stroke; c.lineWidth = 1; c.stroke(); }
}
function text(c, s, x, y, size, color, { weight = 400, font = UI, align = 'left' } = {}) {
  c.font = `${weight} ${size}px ${font}`;
  c.textAlign = align;
  c.fillStyle = color;
  c.fillText(s, x, y);
}
function vertical(c, y0, y1, ...stops) {
  const g = c.createLinearGradient(0, y0, 0, y1);
  stops.forEach((s, i) => g.addColorStop(i / (stops.length - 1), s));
  return g;
}
/** Ridges one behind the other, for wallpapers and photos. */
function hills(c, w, h, sky, colors, seed, from = 0.45) {
  c.fillStyle = vertical(c, 0, h * 0.85, ...sky);
  c.fillRect(0, 0, w, h);
  colors.forEach((color, i) => {
    const base = h * lerp(from, 0.92, i / colors.length), a = h * 0.1, s = seed + i * 3.7;
    c.beginPath();
    c.moveTo(0, h);
    for (let x = 0; x <= 60; x++) {
      const u = x / 60;
      c.lineTo(u * w, base + a * (Math.sin(u * 4.1 + s) * 0.7 + Math.sin(u * 8.7 + s * 2.3) * 0.28));
    }
    c.lineTo(w, h);
    c.fillStyle = color;
    c.fill();
  });
}
/** A window on a remote desktop: soft shadow, one title row, and its content clipped. */
function win(c, x, y, w, h, { title, bar = '#f6f5f3', ink = '#55524e', body = '#ffffff', r = 12, edge = 'rgba(0,0,0,.14)' }, draw) {
  c.save();
  c.shadowColor = 'rgba(0,0,0,.28)';
  const k = c.getTransform().a;
  c.shadowBlur = 44 * k;
  c.shadowOffsetY = 16 * k;
  box(c, x, y, w, h, r, body);
  c.restore();
  c.save();
  c.beginPath();
  c.roundRect(x, y, w, h, r);
  c.clip();
  c.translate(x, y);
  c.fillStyle = body;
  c.fillRect(0, 0, w, h);
  c.save();
  c.beginPath();
  c.rect(0, 38, w, h - 38);
  c.clip();
  c.translate(0, 38);
  draw(w, h - 38);
  c.restore();
  c.fillStyle = bar;
  c.fillRect(0, 0, w, 38.5);
  text(c, title, w / 2, 24.5, 14, ink, { weight: 550, align: 'center' });
  c.strokeStyle = ink;
  c.globalAlpha = 0.7;
  c.lineWidth = 1.6;
  c.lineCap = 'round';
  c.beginPath();
  c.moveTo(w - 24, 14.5); c.lineTo(w - 15, 23.5);
  c.moveTo(w - 15, 14.5); c.lineTo(w - 24, 23.5);
  c.stroke();
  c.restore();
  box(c, x + 0.5, y + 0.5, w - 1, h - 1, r, null, edge);
}
function topBar(c, name, color, ink) {
  c.fillStyle = color;
  c.fillRect(0, 0, W, 32);
  text(c, name, 20, 21.5, 14, ink, { weight: 600 });
  text(c, 'Tue 10:24', W / 2, 21.5, 14, ink, { weight: 550, align: 'center' });
  c.fillStyle = ink;
  for (let i = 0; i < 3; i++) { c.beginPath(); c.arc(W - 62 + i * 18, 16, 4, 0, 7); c.fill(); }
}
// MARK: workshop - a terminal that recolours the picture next to it

export const typing = { start: 2.35, text: 'waves --palette coral', enter: 3.62 };
/** When each key goes down: an even hand with a little life in it. */
export const keys = [...typing.text].map((_, i, all) =>
  typing.start + (typing.enter - 0.2 - typing.start) * ((i + 0.35 * noise(i + 3)) / all.length));
/** Where the waves window is: dragged with the pointer. */
export const drag = { from: 4.5, to: 5.75, x: 860, y: 372, dx: -270, dy: -196 };
export const dragAt = (t) => {
  const p = smooth((t - drag.from) / (drag.to - drag.from));
  return { x: drag.x + drag.dx * p, y: drag.y + drag.dy * p - 26 * Math.sin(Math.PI * p) };
};

function workshop(c, t) {
  hills(c, W, H, ['#f7dcc0', '#f3c19b', '#eda67f'], ['#e39471', '#cf7a5d', '#b0604c', '#8a4a40', '#63373a'], 1.3, 0.5);
  c.fillStyle = '#fbeeda';
  c.beginPath(); c.arc(1190, 300, 74, 0, 7); c.fill();
  topBar(c, 'workshop', 'rgba(48,26,24,.92)', '#f6e7da');

  win(c, 120, 128, 800, 610, { title: 'Terminal', bar: '#2a2827', ink: '#b9b2ac', body: '#1b1a19', edge: 'rgba(255,255,255,.12)' }, () => {
    const dim = '#8b837c', ink = '#eee8e1', green = '#9ccb8b', blue = '#86b9cf', amber = '#e8b66b';
    const size = 19, line = 32;
    let y = 42;
    const row = (...parts) => {
      let x = 26;
      for (const [s, color] of parts) { text(c, s, x, y, size, color, { font: MONO }); x += c.measureText(s).width; }
      y += line;
      return x;
    };
    const prompt = [['~/waves ', blue], ['$ ', dim]];
    row(...prompt, ['make', ink]);
    row(['  lines  ', dim], ['28', ink]);
    row(['  points ', dim], ['4200', ink]);
    row(['  built  ', dim], ['waves', green]);
    y += 10;
    row(...prompt, ['waves --palette sea', ink]);
    row(['  watching ', dim], ['palette.toml', amber]);
    row(['  preview open', dim]);
    y += 10;
    const n = keys.filter((k) => k <= t).length;
    const x = row(...prompt, [typing.text.slice(0, n), ink]);
    const done = t >= typing.enter;
    if (done) {
      row(['  palette  ', dim], ['coral', '#ff8d6e']);
      if (t > typing.enter + 0.1) row(['  preview updated', dim]);
      y += 10;
    }
    const typed = t > typing.start - 0.1 && t < typing.enter;
    if (typed || (t * 1.9) % 2 < 1.15) {
      const at = done && t > typing.enter + 0.2 ? row(...prompt) : x, top = y - line - 17;
      if (!done || t > typing.enter + 0.2) { c.fillStyle = ink; c.fillRect(at + 1, top, 11, 23); }
    } else if (done && t > typing.enter + 0.2) row(...prompt);
  });

  const { x, y } = dragAt(t);
  win(c, x, y, 620, 470, { title: 'waves', bar: '#fbf8f3', body: '#fffdf9' }, (w, h) => {
    // The new colour runs through the lines from the front one to the back.
    const sea = ['#0e5a66', '#8ecbc4'], coral = ['#e2452f', '#ffc39a'];
    for (let i = 27; i >= 0; i--) {
      const u = i / 27, on = smooth((t - typing.enter - 0.06 - u * 0.4) / 0.25);
      const a = mix(sea[0], sea[1], u), b = mix(coral[0], coral[1], u);
      c.strokeStyle = on <= 0 ? a : on >= 1 ? b : (() => {
        const A = a.match(/\d+/g).map(Number), B = b.match(/\d+/g).map(Number);
        return `rgb(${A.map((v, j) => Math.round(lerp(v, B[j], on))).join()})`;
      })();
      c.lineWidth = lerp(3.4, 1.5, u);
      c.beginPath();
      for (let k = 0; k <= 110; k++) {
        const s = k / 110, env = Math.sin(Math.PI * s) ** 1.4;
        const yy = h / 2 + lerp(112, -112, u) + env * (
          78 * Math.sin(s * 6.2 + t * 1.5 + u * 2.6) + 26 * Math.sin(s * 11 - t * 1.1 + u * 4.2));
        k ? c.lineTo(s * w, yy) : c.moveTo(0, yy);
      }
      c.stroke();
    }
  });
}

// MARK: atlas - a map with a route being drawn

const route = [[330, 850], [395, 742], [540, 690], [640, 560], [820, 520], [905, 405], [1065, 372], [1180, 262], [1330, 226]];
function curve(c, pts) {
  c.moveTo(...pts[0]);
  for (let i = 0; i < pts.length - 1; i++) {
    const p = pts[Math.max(i - 1, 0)], a = pts[i], b = pts[i + 1], n = pts[Math.min(i + 2, pts.length - 1)];
    c.bezierCurveTo(a[0] + (b[0] - p[0]) / 6, a[1] + (b[1] - p[1]) / 6, b[0] - (n[0] - a[0]) / 6, b[1] - (n[1] - a[1]) / 6, b[0], b[1]);
  }
}
function along(pts, u) {
  const f = clamp(u) * (pts.length - 1), i = Math.min(Math.floor(f), pts.length - 2), s = f - i;
  const p = pts[Math.max(i - 1, 0)], a = pts[i], b = pts[i + 1], n = pts[Math.min(i + 2, pts.length - 1)];
  const q = (k) => {
    const m0 = (b[k] - p[k]) / 2, m1 = (n[k] - a[k]) / 2, s2 = s * s, s3 = s2 * s;
    return (2 * s3 - 3 * s2 + 1) * a[k] + (s3 - 2 * s2 + s) * m0 + (3 * s2 - 2 * s3) * b[k] + (s3 - s2) * m1;
  };
  return [q(0), q(1)];
}
function atlas(c, t) {
  c.fillStyle = '#f3efe6';
  c.fillRect(0, 0, W, H);
  // Water, parks, then streets from thin to wide.
  c.fillStyle = '#a9d3dc';
  c.beginPath();
  c.moveTo(0, 0); c.lineTo(620, 0);
  c.bezierCurveTo(560, 150, 380, 170, 330, 300);
  c.bezierCurveTo(280, 430, 120, 430, 0, 560);
  c.fill();
  c.beginPath();
  c.moveTo(1600, 560);
  c.bezierCurveTo(1430, 590, 1370, 700, 1230, 730);
  c.bezierCurveTo(1080, 765, 1010, 880, 960, 1000);
  c.lineTo(1180, 1000);
  c.bezierCurveTo(1230, 900, 1330, 850, 1430, 830);
  c.bezierCurveTo(1510, 815, 1560, 760, 1600, 740);
  c.fill();
  c.fillStyle = '#cfe0b6';
  c.beginPath(); c.ellipse(690, 300, 170, 104, -0.4, 0, 7); c.fill();
  c.beginPath(); c.ellipse(1390, 430, 120, 84, 0.3, 0, 7); c.fill();
  c.beginPath(); c.ellipse(640, 880, 190, 84, 0.15, 0, 7); c.fill();
  c.save();
  c.beginPath();
  c.moveTo(640, 0);
  c.bezierCurveTo(580, 160, 400, 180, 350, 310);
  c.bezierCurveTo(300, 450, 130, 450, 0, 580);
  c.lineTo(0, 1000); c.lineTo(940, 1000);
  c.bezierCurveTo(1000, 860, 1070, 745, 1220, 712);
  c.bezierCurveTo(1360, 680, 1420, 570, 1600, 540);
  c.lineTo(1600, 0);
  c.clip();
  c.strokeStyle = '#ffffff';
  c.translate(800, 500);
  c.rotate(-0.42);
  for (let i = -16; i <= 16; i++) {
    c.lineWidth = i % 4 ? 4 : 11;
    c.beginPath(); c.moveTo(i * 72, -1000); c.lineTo(i * 72 + 40 * Math.sin(i), 1000); c.stroke();
    c.beginPath(); c.moveTo(-1200, i * 72); c.lineTo(1200, i * 72 + 50 * Math.cos(i)); c.stroke();
  }
  c.restore();
  c.lineCap = c.lineJoin = 'round';
  for (const [color, width] of [['#e9c46f', 20], ['#fbe3a4', 14]]) {
    c.strokeStyle = color; c.lineWidth = width;
    c.beginPath(); curve(c, [[-40, 720], [300, 640], [640, 620], [980, 640], [1180, 560], [1380, 330], [1660, 250]]); c.stroke();
  }
  // It gets there just before the grid opens, and is still from then on.
  const u = clamp(0.24 + 0.76 * smooth((t - 6.4) / 2.0) ** 0.9);
  c.strokeStyle = 'rgba(232,80,54,.28)'; c.lineWidth = 11;
  c.beginPath(); curve(c, route); c.stroke();
  for (const [color, width] of [['#ffffff', 19], ['#e85036', 12]]) {
    c.strokeStyle = color; c.lineWidth = width;
    c.beginPath();
    for (let k = 0; k <= 160; k++) { const p = along(route, u * k / 160); k ? c.lineTo(...p) : c.moveTo(...p); }
    c.stroke();
  }
  for (const p of [route[0], route.at(-1)]) {
    c.beginPath(); c.arc(...p, 15, 0, 7); c.fillStyle = '#fff'; c.fill();
    c.lineWidth = 7; c.strokeStyle = '#2c2a28'; c.stroke();
  }
  const here = along(route, u);
  c.save();
  c.shadowColor = 'rgba(0,0,0,.3)'; c.shadowBlur = 16 * c.getTransform().a;
  c.beginPath(); c.arc(...here, 22, 0, 7); c.fillStyle = '#fff'; c.fill();
  c.restore();
  c.beginPath(); c.arc(...here, 14, 0, 7); c.fillStyle = '#e85036'; c.fill();

  const card = (x, y, w, h) => {
    c.save();
    c.shadowColor = 'rgba(40,30,10,.22)'; c.shadowBlur = 34 * c.getTransform().a; c.shadowOffsetY = 8 * c.getTransform().a;
    box(c, x, y, w, h, 20, '#ffffff');
    c.restore();
  };
  card(56, 56, 400, 64);
  c.strokeStyle = '#8d877e'; c.lineWidth = 3;
  c.beginPath(); c.arc(90, 85, 9, 0, 7); c.moveTo(97, 92); c.lineTo(104, 99); c.stroke();
  text(c, 'North Pier', 124, 96, 22, '#2c2a28', { weight: 500 });
  card(56, 146, 400, 168);
  text(c, u < 1 ? `${Math.ceil(18 * (1 - u))} min` : 'Arrived', 84, 212, 44, '#2c2a28', { weight: 650 });
  text(c, u < 1 ? `${(6.2 * (1 - u)).toFixed(1)} km to go` : '6.2 km in 18 min', 84, 248, 20, '#8d877e');
  box(c, 84, 274, 344, 8, 4, '#eee9df');
  box(c, 84, 274, Math.max(344 * u, 8), 8, 4, '#e85036');
  card(1480, 838, 64, 116);
  c.strokeStyle = '#55514b'; c.lineWidth = 3.5;
  c.beginPath(); c.moveTo(1501, 868); c.lineTo(1523, 868); c.moveTo(1512, 857); c.lineTo(1512, 879);
  c.moveTo(1501, 924); c.lineTo(1523, 924); c.stroke();
}

// MARK: forge - a dark wall of charts, a new reading every half second

function forge(c, t) {
  const tick = Math.floor(t * 2.5);
  c.fillStyle = '#0d1716';
  c.fillRect(0, 0, W, H);
  c.fillStyle = '#122120';
  c.fillRect(0, 0, 84, H);
  for (let i = 0; i < 6; i++) box(c, 26, 34 + i * 62, 32, 32, 9, i === 0 ? '#5fd6b4' : '#25403c');
  text(c, 'Workers', 124, 74, 32, '#e6f2ee', { weight: 620 });
  const panel = (x, y, w, h, title) => {
    box(c, x, y, w, h, 18, '#142523');
    text(c, title, x + 28, y + 44, 19, '#8fb0a8', { weight: 500 });
  };
  const series = (x, y, w, h, n, seed, color, fill) => {
    const at = (k) => 0.5 + 0.28 * Math.sin((tick + k) * 0.23 + seed) + 0.2 * (noise(tick + k + seed * 9) - 0.5);
    c.beginPath();
    for (let k = 0; k < n; k++) { const X = x + w * k / (n - 1), Y = y + h * (1 - at(k)); k ? c.lineTo(X, Y) : c.moveTo(X, Y); }
    c.strokeStyle = color; c.lineWidth = 5; c.lineJoin = 'round'; c.stroke();
    if (fill) { c.lineTo(x + w, y + h); c.lineTo(x, y + h); c.fillStyle = fill; c.fill(); }
  };
  panel(124, 112, 920, 440, 'Jobs per minute');
  c.strokeStyle = '#1d3431'; c.lineWidth = 2;
  for (let i = 0; i < 4; i++) { c.beginPath(); c.moveTo(152, 210 + i * 90); c.lineTo(1016, 210 + i * 90); c.stroke(); }
  series(152, 180, 864, 340, 42, 1, '#5fd6b4', 'rgba(95,214,180,.14)');
  series(152, 240, 864, 260, 42, 4, '#f0a04b');
  panel(1068, 112, 484, 440, 'Queue');
  const q = 0.62 + 0.16 * Math.sin(tick * 0.5);
  c.lineWidth = 36; c.lineCap = 'round';
  c.strokeStyle = '#1d3431'; c.beginPath(); c.arc(1310, 355, 122, 2.4, 7.02); c.stroke();
  c.strokeStyle = '#f0a04b'; c.beginPath(); c.arc(1310, 355, 122, 2.4, 2.4 + 4.62 * q); c.stroke();
  text(c, `${Math.round(q * 100)}`, 1310, 378, 68, '#e6f2ee', { weight: 620, align: 'center' });
  panel(124, 576, 700, 376, 'Load by core');
  for (let i = 0; i < 16; i++) {
    const v = clamp(0.25 + 0.5 * noise(i * 7 + Math.floor((tick + i) / 2)) + 0.2 * Math.sin(i + tick * 0.4), 0.08, 1);
    box(c, 156 + i * 40.5, 920 - 250 * v, 26, 250 * v, 7, v > 0.75 ? '#f0a04b' : '#3fa78c');
  }
  panel(848, 576, 704, 376, 'Memory');
  series(876, 650, 648, 130, 30, 7, '#86c6e8');
  series(876, 780, 648, 130, 30, 11, '#5fd6b4');
}

// MARK: orchard - a photo library that is importing

const skies = [
  [['#bfe0ea', '#f2efdc'], ['#8fb59a', '#5f9077', '#35604f', '#1f4038']],
  [['#f9d9a6', '#f2a272'], ['#d57a55', '#a7523f', '#6f3632']],
  [['#dfe9ef', '#b9cfdb'], ['#9ab4c2', '#6d8c9d', '#48667a', '#2c4556']],
  [['#fdf0cf', '#f6d27e'], ['#d9a94c', '#a97d33', '#6b5327']],
  [['#cfe9e1', '#8fcabd'], ['#5da79a', '#347d74', '#1e5551']],
  [['#f6c9bd', '#e48f7e'], ['#b9615a', '#833f45', '#4f2a35']],
];
function orchard(c, t) {
  c.fillStyle = '#eef1e8';
  c.fillRect(0, 0, W, H);
  c.fillStyle = '#e2e8d8';
  c.fillRect(0, 0, 260, H);
  text(c, 'Library', 36, 66, 26, '#2d3a2c', { weight: 650 });
  ['All Photos', 'Coast', 'Valley', 'Autumn', 'Winter'].forEach((s, i) => {
    if (!i) box(c, 20, 98, 220, 46, 12, '#4f7d4b');
    text(c, s, 40, 128 + i * 54, 19, i ? '#50604e' : '#ffffff', { weight: 500 });
  });
  // One more photo every 0.3 s from the moment the grid opens.
  const n = 5 + clamp(Math.floor((t - 8.9) / 0.3), 0, 7);
  text(c, `${1240 + n} photos`, 36, 952, 18, '#6c7c69', { weight: 500 });
  const cols = 4, g = 20, w = (W - 260 - 60 - (cols - 1) * g) / cols, h = (H - 60 - 2 * g) / 3;
  for (let i = 0; i < 12; i++) {
    const x = 290 + (i % cols) * (w + g), y = 30 + Math.floor(i / cols) * (h + g);
    c.save();
    c.beginPath(); c.roundRect(x, y, w, h, 14); c.clip();
    if (i < n) {
      c.translate(x, y);
      const [sky, ridges] = skies[(i * 5 + (i >> 2)) % 6];
      hills(c, w, h, sky, ridges, i * 1.9 + 0.6, 0.42 + 0.14 * noise(i));
      if (i % 3 !== 1) {
        c.globalCompositeOperation = 'soft-light';
        c.fillStyle = '#fff8e4'; c.beginPath(); c.arc(w * (0.25 + 0.5 * noise(i + 9)), h * 0.27, 24, 0, 7); c.fill();
      }
    } else { c.fillStyle = '#dde4d4'; c.fillRect(x, y, w, h); }
    c.restore();
  }
}

// MARK: beacon - sound clips on a timeline, exporting

function beacon(c, t) {
  c.fillStyle = '#211f1d';
  c.fillRect(0, 0, W, H);
  c.fillStyle = '#2c2926';
  c.fillRect(0, 0, W, 84);
  box(c, 32, 22, 40, 40, 20, '#f2c14e');
  c.fillStyle = '#211f1d'; c.beginPath(); c.moveTo(47, 33); c.lineTo(61, 42); c.lineTo(47, 51); c.fill();
  text(c, '00:48.2', 96, 53, 30, '#f3ece2', { weight: 500, font: MONO });
  const done = clamp(0.3 + Math.floor((t - 8) * 3) * 0.055, 0.3, 1);
  text(c, `Exporting ${Math.round(done * 100)}%`, 1250, 50, 20, '#b8aea2', { weight: 500, align: 'right' });
  box(c, 1274, 36, 290, 14, 7, '#453f39');
  box(c, 1274, 36, 290 * done, 14, 7, '#f2c14e');
  const tracks = [
    ['Drums', '#f2c14e', [[0, 0.46], [0.48, 0.98]]], ['Bass', '#ef8354', [[0.1, 0.62], [0.64, 0.9]]],
    ['Keys', '#8cc7a1', [[0, 0.3], [0.33, 0.78]]], ['Strings', '#7fb2c9', [[0.24, 0.98]]], ['Voice', '#f0e2c8', [[0.05, 0.4], [0.5, 0.86]]],
  ];
  const left = 230, width = W - left, height = (H - 84 - 46) / 5;
  c.fillStyle = '#272421'; c.fillRect(0, 84, left, H);
  for (let i = 0; i <= 16; i++) {
    c.fillStyle = i % 4 ? '#2d2a27' : '#3a3530'; c.fillRect(left + i * width / 16, 84, 2, H);
    if (i % 4 === 0) text(c, `${i + 1}`, left + 10 + i * width / 16, 114, 17, '#857b70', { font: MONO });
  }
  tracks.forEach(([name, color, clips], i) => {
    const y = 130 + i * height;
    text(c, name, 32, y + height / 2 + 7, 22, '#d9cfc3', { weight: 550 });
    for (const [a, b] of clips) {
      const x = left + a * width, w = (b - a) * width, mid = y + height / 2;
      box(c, x + 3, y + 7, w - 6, height - 14, 12, color);
      c.fillStyle = 'rgba(33,31,29,.62)';
      for (let k = 14; k < w - 14; k += 9) {
        const beat = i === 0 ? Math.exp(-((k / 62) % 1) * 3.2) : 0.35 + 0.65 * Math.abs(Math.sin(k * 0.013 * (i + 1) + i));
        const v = Math.max(5, (height - 50) * beat * (0.45 + 0.55 * noise(k + i * 90)));
        c.beginPath(); c.roundRect(x + k, mid - v / 2, 5, v, 2.5); c.fill();
      }
    }
  });
  const px = left + 0.55 * width;
  c.fillStyle = '#ffffff'; c.fillRect(px - 1.5, 90, 3, H);
  c.beginPath(); c.arc(px, 96, 9, 0, 7); c.fill();
}

// MARK: tundra - a printed vase going up layer by layer

function tundra(c, t) {
  c.fillStyle = vertical(c, 0, H, '#f2f7f9', '#cfdfe6');
  c.fillRect(0, 0, W, H);
  const cx = 640, floor = 860;
  c.strokeStyle = 'rgba(70,110,130,.22)'; c.lineWidth = 2;
  for (let i = -6; i <= 6; i++) {
    const p = (x, z) => [cx + (x - z) * 62, floor + (x + z) * 21];
    c.beginPath(); c.moveTo(...p(i, -6)); c.lineTo(...p(i, 6)); c.moveTo(...p(-6, i)); c.lineTo(...p(6, i)); c.stroke();
  }
  const total = 96, n = clamp(40 + Math.floor((t - 7.6) * 3.2) * 4, 40, total);
  c.fillStyle = 'rgba(40,70,90,.16)';
  c.beginPath(); c.ellipse(cx + 20, floor + 8, 210, 62, 0, 0, 7); c.fill();
  const radius = (u) => 128 + 92 * Math.sin(u * 3.5 + 0.1) - 60 * u + 70 * Math.max(0, u - 0.82) * 2.4;
  for (let i = 0; i < n; i++) {
    const u = i / total, y = floor - i * 7.1, r = radius(u), twist = u * 2.1;
    c.beginPath();
    for (let k = 0; k <= 90; k++) {
      const a = k / 90 * Math.PI * 2, rr = r * (1 + 0.075 * Math.cos(a * 9 + twist * 3));
      const X = cx + rr * Math.cos(a), Y = y + rr * 0.3 * Math.sin(a);
      k ? c.lineTo(X, Y) : c.moveTo(X, Y);
    }
    const g = c.createLinearGradient(cx - r, 0, cx + r, 0);
    const cs = ['#2f7f9a', '#5fb0c6', '#a5dbe4', '#3f93ad', '#1f5f79'];
    cs.forEach((k, j) => g.addColorStop(j / 4, k));
    c.fillStyle = g; c.fill();
    c.strokeStyle = i === n - 1 ? '#f4fbfc' : 'rgba(18,64,84,.28)'; c.lineWidth = i === n - 1 ? 5 : 1.6; c.stroke();
  }
  box(c, 1130, 60, 410, 880, 24, '#ffffff');
  text(c, 'Vase', 1166, 124, 34, '#1f3540', { weight: 650 });
  text(c, `Layer ${n} of ${total}`, 1166, 162, 21, '#6f8894', { weight: 500 });
  box(c, 1166, 190, 338, 14, 7, '#e3edf1');
  box(c, 1166, 190, 338 * n / total, 14, 7, '#3f93ad');
  ['Height', 'Width', 'Wall', 'Infill'].forEach((s, i) => {
    const y = 290 + i * 84;
    text(c, s, 1166, y, 21, '#6f8894');
    text(c, ['68 mm', '42 mm', '1.2 mm', '15%'][i], 1504, y, 21, '#1f3540', { weight: 550, align: 'right' });
    c.fillStyle = '#e8f0f3'; c.fillRect(1166, y + 28, 338, 2);
  });
  ['#3f93ad', '#e48f7e', '#f2c14e', '#35604f'].forEach((k, i) => {
    c.beginPath(); c.arc(1192 + i * 66, 668, 23, 0, 7); c.fillStyle = k; c.fill();
    if (!i) { c.strokeStyle = '#1f3540'; c.lineWidth = 3; c.beginPath(); c.arc(1192, 668, 29, 0, 7); c.stroke(); }
  });
  box(c, 1166, 846, 338, 58, 16, '#1f5f79');
  text(c, 'Pause', 1335, 882, 21, '#ffffff', { weight: 600, align: 'center' });
}

/** In the order of the tabs. */
export const machines = [
  { name: 'workshop', draw: workshop }, { name: 'atlas', draw: atlas }, { name: 'forge', draw: forge },
  { name: 'orchard', draw: orchard }, { name: 'beacon', draw: beacon }, { name: 'tundra', draw: tundra },
];
export { W, H, clamp, lerp, smooth };
