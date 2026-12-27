// The canvas under the elements: runs the parts of the theme on every frame, and gives them the motion
// they react to.
import { botStyle } from "./bot_styles.js";
import { kindName, linkOf, nodePart, nodeSize } from "./links.js";
import { dropPart, part } from "./parts.js";
import { isLight, tint } from "./theme.js";

const TAU = Math.PI * 2;

function hashSeed(key) {
  let h = 2166136261;
  for (let i = 0; i < key.length; i++) h = Math.imul(h ^ key.charCodeAt(i), 16777619);
  return ((h >>> 0) / 4294967295) * TAU;
}

function isNodeActive(n) {
  if (!n) return false;
  if (n.kind === "bot") return n.activity === "busy" || n.activity === "waiting";
  if (n.kind === "chat") return n.activity === "busy";
  if (n.kind === "task") return !!(n.task && n.task.status === "running");
  return n.kind === "planrun" && !!n.busy;
}

function isEdgeActive(e, nodeByKey) {
  if (typeof e.active === "boolean") return e.active;
  const cls = e.cls || "";
  if (cls.includes("widget-link") || cls.includes("sketch-link") || cls.includes("block-link")) return false;
  if (cls.includes("plan-flow") || cls.includes("plan-target")) return cls.includes("active");
  const nb = nodeByKey.get(e.b);
  if (cls.includes("chat-link") || cls.includes("wt-link")) return !!(nb && nb.kind === "chat" && nb.activity === "busy");
  if (cls.includes("task-link") || cls.includes("session")) return !!(nb && nb.kind === "task" && nb.task && nb.task.status === "running");
  if (cls.includes("access")) return false;
  return isNodeActive(nb);
}

function edgeHue(e, nodeByKey) {
  if (Number.isFinite(e.hue)) return e.hue;
  const cls = e.cls || "";
  if (cls.includes("plan-flow")) return 152;
  if (cls.includes("widget-link")) return 170;
  const na = nodeByKey.get(e.a);
  if (na && na.kind === "bot" && Number.isFinite(na.hue)) return na.hue;
  return 211;
}

export function createFxLayer(canvas, getState) {
  const ctx = canvas && canvas.getContext ? canvas.getContext("2d") : null;
  if (!ctx) return { start() {}, stop() {}, nudge() {} };
  const mql = typeof window !== "undefined" && window.matchMedia
    ? window.matchMedia("(prefers-reduced-motion: reduce)") : null;
  const motions = new Map();
  let width = 1, height = 1, dpr = 1, running = false, rafId = 0, lastTs = 0, ro = null;
  const isReduced = () => !!(mql && mql.matches);

  function resize() {
    const rect = canvas.getBoundingClientRect(), nextDpr = window.devicePixelRatio || 1;
    const nw = Math.max(1, Math.round(rect.width)), nh = Math.max(1, Math.round(rect.height));
    const tw = Math.max(1, Math.round(nw * nextDpr)), th = Math.max(1, Math.round(nh * nextDpr));
    if (canvas.width !== tw || canvas.height !== th || dpr !== nextDpr) {
      width = nw; height = nh; dpr = nextDpr; canvas.width = tw; canvas.height = th;
    }
  }

  function updateMotion(key, x, y, dt, dragged) {
    let st = motions.get(key);
    if (!st) {
      st = { prevX: x, prevY: y, svx: 0, svy: 0, jx: 0, jy: 0, jvx: 0, jvy: 0, seed: hashSeed(key) };
      motions.set(key, st);
      return st;
    }
    const dx = x - st.prevX, dy = y - st.prevY;
    st.prevX = x; st.prevY = y;
    if (!dragged && Math.hypot(dx, dy) > 180) {
      st.svx = st.svy = st.jx = st.jy = st.jvx = st.jvy = 0;
      return st;
    }
    const alpha = 1 - Math.pow(0.75, dt);
    st.svx += (dx / dt - st.svx) * alpha;
    st.svy += (dy / dt - st.svy) * alpha;
    // Damped spring follows smooth velocity so dragging stretches and release jiggles.
    const k = 0.24, c = 0.16;
    st.jvx += ((st.svx - st.jx) * k - st.jvx * c) * dt;
    st.jvy += ((st.svy - st.jy) * k - st.jvy * c) * dt;
    st.jx += st.jvx * dt; st.jy += st.jvy * dt;
    return st;
  }

  // Files of a theme draw, maybe written by the user. One that fails is dropped and the frame starts over.
  function draws(name, def, hook, pos, args) {
    ctx.save();
    try {
      if (pos) ctx.translate(pos.x, pos.y);
      def[hook](ctx, ...args);
      ctx.restore();
      return true;
    } catch (e) {
      dropPart(name, def, e);
      canvas.width = canvas.width; // forgets clips and transforms the failed code left behind
      nudge();
      return false;
    }
  }

  function renderFrame(ts) {
    const state = getState ? getState() : null;
    if (!state || !state.positions) return;
    const camera = state.camera || { x: 0, y: 0, z: 1 }, positions = state.positions, dragKey = state.dragKey || null;
    const dt = lastTs ? Math.min(2, Math.max(0.25, (ts - lastTs) / 16.667)) : 1;
    lastTs = ts;

    resize();
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, width, height);
    ctx.translate(camera.x, camera.y);
    ctx.scale(camera.z, camera.z);

    // What the parts see: plain values with the names of the documentation.
    const nodeByKey = new Map(), items = [];
    for (const n of state.nodes || []) {
      nodeByKey.set(n.key, n);
      const pos = positions.get(n.key);
      if (!pos) continue;
      const st = updateMotion(n.key, pos.x, pos.y, dt, dragKey === n.key);
      const node = {
        id: n.key, kind: kindName(n.kind), name: n.name || n.title || n.label || (n.task && n.task.agent) || (n.block && n.block.title) || "",
        ...nodeSize(n), expanded: !!n.expanded, active: isNodeActive(n) || !!n.preyActive, activity: n.activity || null,
        status: n.task ? n.task.status : null, caught: !!n.caught, selected: n.key === state.selected, hue: Number.isFinite(n.hue) ? n.hue : 210,
      };
      items.push({ n, pos, node, def: part(nodePart(n.kind)), seed: st.seed, motion: { x: st.jx, y: st.jy } });
    }
    for (const k of motions.keys()) if (!nodeByKey.has(k)) motions.delete(k);
    const links = [];
    for (const e of state.edges || []) {
      const a = positions.get(e.a), b = positions.get(e.b);
      if (a && b) links.push({ e, a, b, active: isEdgeActive(e, nodeByKey) });
    }

    const frame = {
      time: ts * 0.001, dt: dt / 60, light: isLight(), tint, reduced: isReduced(), zoom: camera.z,
      busy: { nodes: items.filter(i => i.node.active && (i.n.kind === "bot" || i.n.kind === "task")).length, links: links.filter(l => l.active).length },
    };

    const background = part("background");
    if (background && background.draw) {
      const view = { x: -camera.x / camera.z, y: -camera.y / camera.z, width: width / camera.z, height: height / camera.z };
      if (!draws("background", background, "draw", null, [view, frame])) return;
    }

    const paint = (item, hook, index) => {
      const own = { ...frame, seed: item.seed, motion: item.motion, active: item.node.active, index };
      return !item.def || !item.def[hook] || draws(nodePart(item.n.kind), item.def, hook, item.pos, [item.node, own]);
    };
    for (const item of items) if (item.n.kind !== "bot" && !paint(item, "draw", 0)) return;
    for (const item of items) {
      if (item.n.kind !== "bot") continue;
      if (!paint(item, "draw", 0)) return;
      if (item.node.expanded) continue;
      const style = botStyle(item.n.style), { name, hue, activity, active } = item.node;
      const own = { ...frame, seed: item.seed, motion: item.motion, active };
      if (!draws("bots/" + style.id, style.def || style, "draw", item.pos, [{ name, hue, radius: item.pos.r || item.n.r, activity }, own])) return;
    }

    const thread = part("links");
    if (thread && thread.draw) {
      let index = 0;
      for (const { e, a, b, active } of links) {
        const link = linkOf(e, a, nodeByKey.get(e.a), b, nodeByKey.get(e.b));
        link.active = active;
        link.hue = edgeHue(e, nodeByKey);
        const own = { ...frame, seed: hashSeed(e.a + ">" + e.b), index: active ? index++ : 0 };
        if (!draws("links", thread, "draw", null, [link, own])) return;
      }
    }
    let index = 0;
    for (const item of items) if (!paint(item, "over", item.node.active && (item.n.kind === "bot" || item.n.kind === "task") ? index++ : 0)) return;
  }

  function schedule() { if (running && !document.hidden && !rafId) rafId = requestAnimationFrame(tick); }
  function tick(ts) { rafId = 0; if (!running || document.hidden) return; renderFrame(ts); if (!isReduced()) schedule(); }
  function nudge() { if (running && !document.hidden) schedule(); }
  function onVis() { if (document.hidden) { if (rafId) { cancelAnimationFrame(rafId); rafId = 0; } lastTs = 0; } else nudge(); }
  function onMotion() { lastTs = 0; if (rafId) { cancelAnimationFrame(rafId); rafId = 0; } nudge(); }

  function start() {
    if (running) return;
    running = true;
    resize();
    if (typeof ResizeObserver !== "undefined") { ro = new ResizeObserver(() => { resize(); nudge(); }); ro.observe(canvas); }
    document.addEventListener("visibilitychange", onVis);
    if (mql && mql.addEventListener) mql.addEventListener("change", onMotion);
    else if (mql && mql.addListener) mql.addListener(onMotion);
    nudge();
  }

  function stop() {
    running = false;
    if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
    if (ro) { ro.disconnect(); ro = null; }
    document.removeEventListener("visibilitychange", onVis);
    if (mql && mql.removeEventListener) mql.removeEventListener("change", onMotion);
    else if (mql && mql.removeListener) mql.removeListener(onMotion);
    motions.clear();
  }

  return { start, stop, nudge };
}
