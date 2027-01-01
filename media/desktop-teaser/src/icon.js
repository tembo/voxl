// The app icon's shapes, ported from clients/macos/App/Packaging/make-icon.swift. Same numbers,
// on its 1024 grid. The film moves everything towards `icon`.
const corner = [
  [1.528665, 0], [1.088493, 0], [0.868407, 0], [0.631494, 0.074911], [0.372824, 0.16906],
  [0.16906, 0.372824], [0.074911, 0.631494], [0, 0.868407], [0, 1.088493], [0, 1.528665],
];
export const icon = {
  body: { x: 100, y: 100, w: 824, h: 824, top: 215, bottom: 215 },
  front: { x: 188, y: 404, w: 648, h: 432, top: 84, bottom: 124 },
  middle: { x: 242, y: 320, w: 540, h: 432, top: 76, bottom: 90, fill: '#757575' },
  back: { x: 296, y: 236, w: 432, h: 432, top: 68, bottom: 90, fill: '#3d3d3d' },
  /** How much of a screen behind shows, the space below that, and the radius where it's cut. */
  shown: 58, space: 26, cut: 14,
  tile: [[0, '#222222'], [1, '#060606']],
  lit: [[0, '#ffffff'], [0.35, '#f2f2f2'], [0.7, '#d1d1d1'], [1, '#a3a3a3']],
  rim: [[0, 'rgba(255,255,255,.36)'], [0.22, 'rgba(255,255,255,.12)'], [1, 'rgba(255,255,255,.05)']],
};

/** The four corners, each as ten points: a start and three curves. */
function corners({ x, y, w, h, top, bottom }) {
  const r = x + w, b = y + h;
  return [
    corner.map(([p, q]) => [r - p * top, y + q * top]), corner.map(([p, q]) => [r - q * bottom, b - p * bottom]),
    corner.map(([p, q]) => [x + p * bottom, b - q * bottom]), corner.map(([p, q]) => [x + q * top, y + p * top]),
  ];
}
/** A rectangle with the continuous corners macOS uses. */
export function smoothRect(shape) {
  const path = new Path2D();
  corners(shape).forEach((p, i) => {
    i ? path.lineTo(...p[0]) : path.moveTo(...p[0]);
    for (const j of [1, 4, 7]) path.bezierCurveTo(...p[j], ...p[j + 1], ...p[j + 2]);
  });
  path.closePath();
  return path;
}

/** Keeps the part of a convex polygon where nx*x + ny*y <= d. */
function clip(points, nx, ny, d) {
  const out = [];
  points.forEach((a, i) => {
    const b = points[(i + 1) % points.length], p = nx * a[0] + ny * a[1] - d, q = nx * b[0] + ny * b[1] - d;
    if (p <= 0) out.push(a);
    if (p * q < 0) { const t = p / (p - q); out.push([a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t]); }
  });
  return out;
}
/** The same shape cut off at `y`, with the new corners rounded as the icon does it: shrunk by
 *  the radius and grown back out. */
export function cutRect(shape, y, radius) {
  let points = [];
  for (const p of corners(shape)) {
    points.push(p[0]);
    for (const j of [1, 4, 7]) for (let k = 1; k <= 12; k++) {
      const t = k / 12, s = 1 - t, [a, b, c, d] = [p[j - 1], p[j], p[j + 1], p[j + 2]];
      points.push([0, 1].map((i) => s * s * s * a[i] + 3 * s * s * t * b[i] + 3 * s * t * t * c[i] + t * t * t * d[i]));
    }
  }
  points = clip(points, 0, 1, y);
  const path = new Path2D();
  if (radius > 0.01) {
    let core = points;
    points.forEach((a, i) => {
      const b = points[(i + 1) % points.length], l = Math.hypot(b[0] - a[0], b[1] - a[1]);
      if (l < 1e-6) return;
      const nx = (b[1] - a[1]) / l, ny = (a[0] - b[0]) / l;  // Outwards, as the points go clockwise.
      core = clip(core, nx, ny, nx * a[0] + ny * a[1] - radius);
    });
    core = core.filter((a, i) => { const b = core[(i + 1) % core.length]; return Math.hypot(a[0] - b[0], a[1] - b[1]) > 1e-4; });
    const angle = (a, b) => Math.atan2(a[0] - b[0], b[1] - a[1]);
    core.forEach((a, i) => {
      const before = core[(i + core.length - 1) % core.length], after = core[(i + 1) % core.length];
      path.arc(a[0], a[1], radius, angle(before, a), angle(a, after));
    });
  } else points.forEach((p, i) => (i ? path.lineTo(...p) : path.moveTo(...p)));
  path.closePath();
  return path;
}
