// The threads between elements of the canvas: where they start and end, and the way they take.
import { dropPart, part } from "./parts.js";

// Files of a theme have names for people; the page, short ones.
const PARTS = { wt: "worktree", planrun: "plan" };
export const nodePart = kind => "nodes/" + (PARTS[kind] || kind);
export const kindName = kind => PARTS[kind] || kind;

const SIZES = { wt: [148, 44], chat: [176, 56], task: [172, 56], widget: [160, 40], sketch: [160, 40], block: [184, 72], planrun: [188, 72] };
const OPEN = { bot: [300, 240], project: [300, 230], chat: [420, 480], task: [400, 440], widget: [440, 360], block: [310, 240] };

// { width, height } of a card, or { radius } of a round one.
export function nodeSize(n) {
  const open = n.expanded && OPEN[n.kind];
  if (open) return { width: open[0], height: open[1] };
  const def = n.kind !== "bot" && part(nodePart(n.kind));
  if (def && def.radius) return { radius: def.radius };
  const size = SIZES[n.kind];
  if (!size) return { radius: n.kind === "project" ? 44 : n.r || 36 };
  return { width: def && def.width || size[0], height: def && def.height || size[1] };
}

function borderOffset(n, ux, uy) {
  if (!n) return 0;
  const { radius, width, height } = nodeSize(n);
  if (radius) return radius + 2;
  return 1 / Math.max(Math.abs(ux) / (width / 2 + 2), Math.abs(uy) / (height / 2 + 2), 1e-6);
}

function endpoints(pa, na, pb, nb, cls) {
  const isAccessPort = cls === "access" && na && na.kind === "bot";
  const start = isAccessPort ? { x: pa.x + (na.expanded ? 150 : na.r), y: pa.y } : pa;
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

// The thread of an edge, as the parts of a theme see it. nb may be null: a thread being pulled.
export function linkOf(e, pa, na, pb, nb) {
  const [a, b] = endpoints(pa, na, pb, nb, e.cls), cls = e.cls || "";
  const link = { kind: cls.split(" ")[0].replace(/-link$/, ""), from: a, to: b, length: Math.hypot(b.x - a.x, b.y - a.y) };
  const def = part("links");
  let mids = [];
  if (def && def.curve) {
    try {
      mids = def.curve(a, b, link) || [];
      if (!Array.isArray(mids) || mids.length > 2 || !mids.every(p => Number.isFinite(p.x) && Number.isFinite(p.y))) {
        throw new Error("curve() must return up to two points: [{ x, y }]");
      }
    } catch (error) {
      mids = [];
      dropPart("links", def, error);
    }
  }
  const points = [a, ...mids, b];
  // The point at u, from 0 to 1, and the direction of the thread there.
  link.at = u => {
    let row = points;
    while (row.length > 2) row = row.slice(1).map((p, i) => mix(row[i], p, u));
    return { ...mix(row[0], row[1], u), angle: Math.atan2(row[1].y - row[0].y, row[1].x - row[0].x) };
  };
  link.trace = ctx => {
    ctx.beginPath();
    ctx.moveTo(a.x, a.y);
    if (mids.length === 2) ctx.bezierCurveTo(mids[0].x, mids[0].y, mids[1].x, mids[1].y, b.x, b.y);
    else if (mids.length) ctx.quadraticCurveTo(mids[0].x, mids[0].y, b.x, b.y);
    else ctx.lineTo(b.x, b.y);
  };
  const xy = p => `${p.x.toFixed(1)},${p.y.toFixed(1)}`;
  link.svg = `M${xy(a)} ${["L", "Q", "C"][mids.length]}${[...mids, b].map(xy).join(" ")}`;
  return link;
}
