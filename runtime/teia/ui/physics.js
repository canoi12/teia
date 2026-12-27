// Lightweight 2D spring-force physics engine for the Living Organic Graph.
// Pure JS (no DOM/Preact), frame-normalized step units with 0% CPU settling.

const DAMPING = 0.82;
const MAX_V = 45;
const CENTER_GRAVITY = 0.004;
const REPULSION_PAD = 44;
const ROOT_MIN_SEP = 320;
const REPULSION_K = 0.14;
const BOX_GAP = 22;    // room between two cards
const BOX_PUSH = 14;   // the most a card is pushed per step, so they part smoothly
const BOX_ROUNDS = 16;
const GOLDEN_ANGLE = 2.399963229728653;
const SPREAD_MIN = 0.7;
const SPREAD_MAX = 2.0;

const clampSpread = v => Math.max(SPREAD_MIN, Math.min(SPREAD_MAX, Number.isFinite(+v) ? +v : 1));
const isRoot = n => n.kind === "bot" || n.kind === "project" || !!n.anchor;

function hashKey(key) {
  let h = 2166136261;
  for (let i = 0; i < key.length; i++) {
    h ^= key.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return (h >>> 0) / 4294967295;
}

export function createSim(initialSpread = 1) {
  const nodes = new Map(); // key -> { key, kind, x, y, vx, vy, r, hw, hh, mass, anchor, pinned }
  let edges = [];          // [{ a, b, baseRest, rest, strength }]
  let spread = clampSpread(initialSpread);
  let dragKey = null;
  let prevEdgeSig = "";
  let gravityAlpha = 1;

  function sync(graphNodes, graphEdges, savedPositions = {}) {
    const incoming = new Set(graphNodes.map(n => n.key));
    let changed = false;

    for (const key of nodes.keys()) {
      if (!incoming.has(key)) {
        nodes.delete(key);
        if (dragKey === key) dragKey = null;
        changed = true;
      }
    }

    const parentOf = new Map();
    const restOf = new Map();
    for (const e of graphEdges) {
      if (!parentOf.has(e.b)) parentOf.set(e.b, e.a);
      if (!restOf.has(e.b)) restOf.set(e.b, e.rest || 150);
    }

    // Place roots before satellites so fresh children orbit an existing parent position.
    const roots = graphNodes.filter(n => n.anchor || !n.parent);
    const ordered = [...roots, ...graphNodes.filter(n => !(n.anchor || !n.parent))];
    const siblingCounts = new Map();
    let rootSpawnCount = 0;
    const totalRoots = roots.length;

    for (const g of ordered) {
      const existing = nodes.get(g.key);
      if (existing) {
        const nextR = g.r ?? existing.r;
        const nextMass = g.mass ?? existing.mass;
        if (nextR !== existing.r || nextMass !== existing.mass || g.hw !== existing.hw || g.hh !== existing.hh) {
          existing.hw = g.hw;
          existing.hh = g.hh;
          existing.r = nextR;
          existing.mass = nextMass;
          gravityAlpha = Math.max(gravityAlpha, 0.22);
          changed = true;
        }
        existing.anchor = !!g.anchor;
        existing.kind = g.kind ?? existing.kind;
        continue;
      }
      changed = true;
      const saved = savedPositions && savedPositions[g.key];
      const hasSaved = !!(saved && Number.isFinite(saved.x) && Number.isFinite(saved.y));
      let x, y;
      if (hasSaved) {
        x = saved.x;
        y = saved.y;
      } else {
        const pKey = g.parent || parentOf.get(g.key);
        const pNode = pKey ? nodes.get(pKey) : null;
        if (pNode) {
          const idx = siblingCounts.get(pKey) || 0;
          siblingCounts.set(pKey, idx + 1);
          const base = Math.hypot(pNode.x, pNode.y) > 10 ? Math.atan2(pNode.y, pNode.x) : hashKey(pKey) * Math.PI * 2;
          const angle = base + idx * GOLDEN_ANGLE;
          const dist = (restOf.get(g.key) || (pNode.r + (g.r || 36) + 56)) * spread;
          x = pNode.x + Math.cos(angle) * dist;
          y = pNode.y + Math.sin(angle) * dist;
        } else {
          const idx = rootSpawnCount++;
          const angle = totalRoots <= 6 ? (idx * Math.PI * 2) / totalRoots : idx * GOLDEN_ANGLE;
          const dist = totalRoots <= 1 ? 0 : (220 + Math.floor(idx / 6) * 160) * spread;
          x = Math.cos(angle) * dist;
          y = Math.sin(angle) * dist;
        }
      }
      nodes.set(g.key, {
        key: g.key,
        kind: g.kind || null,
        x, y,
        vx: 0, vy: 0,
        r: g.r ?? 40,
        hw: g.hw, hh: g.hh, // half of its width and height, when it must not be covered
        mass: g.mass ?? 1,
        anchor: !!g.anchor,
        pinned: hasSaved,
      });
      if (!hasSaved && g.anchor) gravityAlpha = 1;
    }

    const nextEdges = [];
    for (const e of graphEdges) {
      if (nodes.has(e.a) && nodes.has(e.b)) {
        const baseRest = e.rest ?? 160;
        nextEdges.push({ a: e.a, b: e.b, baseRest, rest: baseRest * spread, strength: e.strength ?? 0.06 });
      }
    }
    const edgeSig = nextEdges.map(e => `${e.a}>${e.b}:${e.baseRest}`).join("|");
    if (edgeSig !== prevEdgeSig) {
      prevEdgeSig = edgeSig;
      changed = true;
    }
    edges = nextEdges;
    return changed;
  }

  function setDrag(key, x, y) {
    dragKey = key;
    const n = nodes.get(key);
    if (n) {
      n.x = x;
      n.y = y;
      n.vx = 0;
      n.vy = 0;
      n.pinned = true;
    }
  }

  function endDrag() {
    dragKey = null;
  }

  // The forces only bring elements near their place. This parts the ones that still cover each other, along
  // the shorter way out. The one being dragged stays under the pointer.
  function part(list) {
    let clear = true;
    for (let i = 0; i < list.length; i++) {
      const a = list[i];
      if (!a.hw) continue;
      for (let j = i + 1; j < list.length; j++) {
        const b = list[j];
        if (!b.hw) continue;
        const dx = b.x - a.x, dy = b.y - a.y;
        const ox = a.hw + b.hw + BOX_GAP - Math.abs(dx), oy = a.hh + b.hh + BOX_GAP - Math.abs(dy);
        if (ox <= 0.01 || oy <= 0.01) continue;
        clear = false;
        const ax = ox < oy ? "x" : "y", v = ax === "x" ? "vx" : "vy", d = ax === "x" ? dx : dy;
        const side = d > 0 || (d === 0 && a.key < b.key) ? 1 : -1, push = Math.min(BOX_PUSH, ax === "x" ? ox : oy);
        const wa = a.key === dragKey ? 0 : 1 / a.mass, wb = b.key === dragKey ? 0 : 1 / b.mass;
        a[ax] -= side * push * wa / (wa + wb);
        b[ax] += side * push * wb / (wa + wb);
        if (a[v] * side > 0) a[v] = 0;
        if (b[v] * side < 0) b[v] = 0;
      }
    }
    return clear;
  }

  function step(dt = 1) {
    const h = Math.max(0.2, Math.min(2.0, Number.isFinite(dt) ? dt : 1));
    const list = [...nodes.values()];
    const count = list.length;
    if (!count) return 0;

    const fx = new Float64Array(count);
    const fy = new Float64Array(count);
    const idxByKey = new Map();
    for (let i = 0; i < count; i++) idxByKey.set(list[i].key, i);

    for (const e of edges) {
      const ia = idxByKey.get(e.a);
      const ib = idxByKey.get(e.b);
      if (ia === undefined || ib === undefined) continue;
      const a = list[ia], b = list[ib];
      const dx = b.x - a.x;
      const dy = b.y - a.y;
      const dist = Math.hypot(dx, dy);
      const ux = dist > 0.001 ? dx / dist : Math.cos(hashKey(a.key + b.key) * Math.PI * 2);
      const uy = dist > 0.001 ? dy / dist : Math.sin(hashKey(a.key + b.key) * Math.PI * 2);
      // Clamp extreme stretch so dragging a node pulls its cluster smoothly instead of snapping.
      const delta = Math.max(-e.rest * 0.9, Math.min(e.rest * 2.2, dist - e.rest));
      const f = delta * e.strength;
      fx[ia] += ux * f;
      fy[ia] += uy * f;
      fx[ib] -= ux * f;
      fy[ib] -= uy * f;
    }

    for (let i = 0; i < count; i++) {
      const a = list[i];
      const aRoot = isRoot(a);
      for (let j = i + 1; j < count; j++) {
        const b = list[j];
        const baseMin = a.r + b.r + REPULSION_PAD * spread;
        const minDist = aRoot && isRoot(b) ? Math.max(baseMin, ROOT_MIN_SEP * spread) : baseMin;
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        const d2 = dx * dx + dy * dy;
        if (d2 >= minDist * minDist) continue;
        const dist = Math.sqrt(d2);
        const ux = dist > 0.01 ? dx / dist : Math.cos((i + 1) * GOLDEN_ANGLE);
        const uy = dist > 0.01 ? dy / dist : Math.sin((i + 1) * GOLDEN_ANGLE);
        const rep = (minDist - dist) * REPULSION_K;
        fx[i] -= ux * rep;
        fy[i] -= uy * rep;
        fx[j] += ux * rep;
        fy[j] += uy * rep;
      }
    }

    const damp = Math.pow(DAMPING, h);
    const gScale = gravityAlpha > 0.02 ? CENTER_GRAVITY * gravityAlpha : 0;
    gravityAlpha = gravityAlpha > 0.02 ? gravityAlpha * Math.pow(0.985, h) : 0;
    const from = list.map(n => [n.x, n.y]);
    for (let i = 0; i < count; i++) {
      const n = list[i];
      if (n.key === dragKey) {
        n.vx = 0;
        n.vy = 0;
        continue;
      }
      if (n.anchor && !n.pinned && gScale) {
        fx[i] += -n.x * gScale;
        fy[i] += -n.y * gScale;
      }
      let vx = (n.vx + (fx[i] / n.mass) * h) * damp;
      let vy = (n.vy + (fy[i] / n.mass) * h) * damp;
      const spd = Math.hypot(vx, vy);
      if (spd > MAX_V) {
        const s = MAX_V / spd;
        vx *= s;
        vy *= s;
      }
      n.vx = spd < 0.001 ? 0 : vx;
      n.vy = spd < 0.001 ? 0 : vy;
      n.x += n.vx * h;
      n.y += n.vy * h;
    }
    for (let round = 0; round < BOX_ROUNDS && !part(list); round++);
    // What counts as moving is the way actually made: cards that hold each other are at rest.
    return Math.max(...list.map((n, i) => Math.hypot(n.x - from[i][0], n.y - from[i][1]) / h));
  }

  function bounds() {
    if (!nodes.size) return { x: 0, y: 0, w: 1, h: 1 };
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    for (const n of nodes.values()) {
      const pad = n.r + 36;
      if (n.x - pad < minX) minX = n.x - pad;
      if (n.y - pad < minY) minY = n.y - pad;
      if (n.x + pad > maxX) maxX = n.x + pad;
      if (n.y + pad > maxY) maxY = n.y + pad;
    }
    return { x: minX, y: minY, w: Math.max(1, maxX - minX), h: Math.max(1, maxY - minY) };
  }

  function setSpread(v) {
    const next = clampSpread(v);
    if (Math.abs(next - spread) < 1e-6) return false;
    spread = next;
    for (const e of edges) e.rest = e.baseRest * spread;
    gravityAlpha = Math.max(gravityAlpha, 0.35);
    return true;
  }

  function reset() {
    nodes.clear();
    prevEdgeSig = "";
    dragKey = null;
    gravityAlpha = 1;
  }

  return { nodes, get edges() { return edges; }, get spread() { return spread; }, sync, setSpread, setDrag, endDrag, step, bounds, reset };
}
