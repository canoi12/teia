// The threads between elements of the canvas: where they start and end, and the way they take.
import { hashSeed } from "./elements.js";
import { dropPart, part } from "./parts.js";

// Files of a theme have names for people; the page, short ones.
const PARTS = { wt: "worktree", planrun: "plan" };
export const nodePart = kind => "nodes/" + (PARTS[kind] || kind);
export const kindName = kind => PARTS[kind] || kind;

const SIZES = { wt: [148, 36], chat: [164, 52], task: [184, 58], widget: [160, 36], sketch: [160, 36], block: [184, 72], planrun: [188, 66] };
const OPEN = { bot: [300, 240], project: [300, 230], chat: [420, 480], task: [400, 440], widget: [440, 360], block: [310, 240] };
const CORNERS = { wt: 999, widget: 999, sketch: 999, chat: 18, task: 14, block: 12, planrun: 14 };

// A bot<->project thread leaves the bot at the middle of the side that faces the project, pushed out
// by this gap. The scenes draw a ring of ACCESS_RING radius (2px stroke) on that point: the two
// numbers are one decision — the gap is the ring's radius plus half its stroke, so the wire starts at
// the ring and the ring touches the card.
export const ACCESS_GAP = 6;
export const ACCESS_RING = 5;

const measured = new Map();
export function setNodeBoxes(boxes) {
  measured.clear();
  if (!boxes) return;
  for (const [k, v] of boxes) measured.set(k, v);
}

// { width, height } of a card, or { radius } of a round one.
export function nodeSize(n) {
  const open = n.expanded && OPEN[n.kind];
  if (open) {
    const box = measured.get(n.key);
    return box ? { width: box.width, height: box.height } : { width: open[0], height: open[1] };
  }
  const def = n.kind !== "bot" && part(nodePart(n.kind));
  if (def && def.radius) return { radius: def.radius };
  const size = SIZES[n.kind];
  if (!size) return { radius: n.kind === "project" ? 44 : n.r || 36 };
  if (def && (def.width || def.height)) return { width: def.width || size[0], height: def.height || size[1] };
  if (!def || !def.bare) {
    const box = measured.get(n.key);
    if (box) return { width: box.width, height: box.height };
  }
  return { width: size[0], height: size[1] };
}

function borderOffset(n, ux, uy) {
  if (!n) return 0;
  const { radius, width, height } = nodeSize(n);
  if (radius) return radius;
  const hx = width / 2, hy = height / 2;
  const ax = Math.abs(ux), ay = Math.abs(uy);
  let t = 1 / Math.max(ax / hx, ay / hy, 1e-6);
  const rawCorner = n.expanded ? 16 : (CORNERS[n.kind] || 0);
  const cr = Math.min(rawCorner, hx, hy);
  if (cr > 0) {
    const cx = hx - cr, cy = hy - cr;
    if (ax * t > cx && ay * t > cy) {
      const b = ax * cx + ay * cy;
      const c = cx * cx + cy * cy - cr * cr;
      t = b + Math.sqrt(Math.max(0, b * b - c));
    }
  }
  const def = !n.expanded && n.kind !== "bot" && part(nodePart(n.kind));
  return def && def.bare ? t : Math.max(0, t - 0.5);
}

// Where a bot<->project thread leaves the bot: the middle of the side facing the other end, pushed
// out by ACCESS_GAP so the ring drawn there sits just outside the card.
function accessPort(pa, na, pb) {
  const dx = pb.x - pa.x, dy = pb.y - pa.y;
  if (!na.expanded) {
    const len = Math.hypot(dx, dy) || 1;
    return { x: pa.x + (dx / len) * (na.r + ACCESS_GAP), y: pa.y + (dy / len) * (na.r + ACCESS_GAP) };
  }
  if (Math.abs(dx) >= Math.abs(dy)) {
    const sx = dx < 0 ? -1 : 1;
    return { x: pa.x + sx * (nodeSize(na).width / 2 + ACCESS_GAP), y: pa.y };
  }
  const sy = dy < 0 ? -1 : 1;
  return { x: pa.x, y: pa.y + sy * (nodeSize(na).height / 2 + ACCESS_GAP) };
}

function endpoints(pa, na, pb, nb, cls) {
  const isAccessPort = cls === "access" && na && na.kind === "bot";
  const start = isAccessPort ? accessPort(pa, na, pb) : pa;
  const dx = pb.x - start.x, dy = pb.y - start.y, len = Math.hypot(dx, dy) || 1;
  const ux = dx / len, uy = dy / len;
  let offA = isAccessPort ? 0 : borderOffset(na, ux, uy);
  let offB = borderOffset(nb, -ux, -uy);
  if (offA + offB >= len - 6) {
    const scale = Math.max(0, (len - 6) / Math.max(1, offA + offB));
    offA *= scale;
    offB *= scale;
  }
  return [{ x: start.x + ux * offA, y: start.y + uy * offA }, { x: pb.x - ux * offB, y: pb.y - uy * offB }];
}

const mix = (p, q, u) => ({ x: p.x + (q.x - p.x) * u, y: p.y + (q.y - p.y) * u });

const STEP = 26, MAX_STEPS = 24; // a thread that waves is drawn through points this far apart

// The moment every thread is shown at, so that its line, its button and what runs on it agree.
const clock = { time: 0, reduced: true };
export function setLinkClock({ time, reduced }) { Object.assign(clock, { time, reduced }); }

// The thread of an edge, as the parts of a theme see it. nb may be null: a thread being pulled.
export function linkOf(e, pa, na, pb, nb) {
  const [a, b] = endpoints(pa, na, pb, nb, e.cls), cls = e.cls || "";
  const link = { kind: cls.split(" ")[0].replace(/-link$/, ""), active: !!e.active, from: a, to: b, length: Math.hypot(b.x - a.x, b.y - a.y) };
  const def = part("links");
  // A failure in the file of a theme gives way to a plain thread now, and to the next file later.
  const ask = (run, otherwise) => {
    try { return run(); } catch (error) { dropPart("links", def, error); return otherwise; }
  };
  const mids = def && def.curve ? ask(() => {
    const points = def.curve(a, b, link) || [];
    if (!Array.isArray(points) || points.length > 2 || !points.every(p => Number.isFinite(p.x) && Number.isFinite(p.y))) {
      throw new Error("curve() must return up to two points: [{ x, y }]");
    }
    return points;
  }, []) : [];
  const points = [a, ...mids, b];
  const still = u => {
    let row = points;
    while (row.length > 2) row = row.slice(1).map((p, i) => mix(row[i], p, u));
    return { ...mix(row[0], row[1], u), angle: Math.atan2(row[1].y - row[0].y, row[1].x - row[0].x) };
  };

  // How far each point is from its place, to the side. The ends stay where they are tied.
  let offsets = null;
  const steps = Math.min(MAX_STEPS, Math.max(4, Math.ceil(link.length / STEP)));
  if (def && def.wave && !clock.reduced) {
    const frame = { time: clock.time, seed: hashSeed((e.a || "") + ">" + (e.b || "")) };
    offsets = ask(() => Array.from({ length: steps + 1 }, (_, i) => {
      const offset = i === 0 || i === steps ? 0 : def.wave(i / steps, link, frame);
      if (!Number.isFinite(offset)) throw new Error("wave() must return a number");
      return offset;
    }), null);
  }
  const xy = p => `${p.x.toFixed(1)},${p.y.toFixed(1)}`;
  if (!offsets) {
    link.at = still;
    link.trace = ctx => {
      ctx.beginPath();
      ctx.moveTo(a.x, a.y);
      if (mids.length === 2) ctx.bezierCurveTo(mids[0].x, mids[0].y, mids[1].x, mids[1].y, b.x, b.y);
      else if (mids.length) ctx.quadraticCurveTo(mids[0].x, mids[0].y, b.x, b.y);
      else ctx.lineTo(b.x, b.y);
    };
    link.svg = `M${xy(a)} ${["L", "Q", "C"][mids.length]}${[...mids, b].map(xy).join(" ")}`;
    return link;
  }

  const line = offsets.map((offset, i) => {
    const p = still(i / steps);
    return { x: p.x - Math.sin(p.angle) * offset, y: p.y + Math.cos(p.angle) * offset };
  });
  // Smooth: each point bends the line, which passes halfway between it and the next.
  const bends = line.slice(1, -1).map((p, i) => [p, i === steps - 2 ? b : mix(p, line[i + 2], 0.5)]);
  // The point at u, from 0 to 1, and the direction of the thread there.
  link.at = u => {
    const x = Math.min(steps - 2, Math.max(0, u * steps - 0.5)), i = Math.min(steps - 2, Math.floor(x));
    const [c, end] = bends[i], start = i ? bends[i - 1][1] : a;
    const lo = i ? i + 0.5 : 0, hi = i === steps - 2 ? steps : i + 1.5, v = Math.min(1, Math.max(0, (u * steps - lo) / (hi - lo)));
    const p = mix(start, c, v), q = mix(c, end, v);
    return { ...mix(p, q, v), angle: Math.atan2(q.y - p.y, q.x - p.x) };
  };
  link.trace = ctx => {
    ctx.beginPath();
    ctx.moveTo(a.x, a.y);
    for (const [c, end] of bends) ctx.quadraticCurveTo(c.x, c.y, end.x, end.y);
  };
  link.svg = `M${xy(a)} ` + bends.map(([c, end]) => `Q${xy(c)} ${xy(end)}`).join(" ");
  return link;
}
