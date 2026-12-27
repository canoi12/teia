// Canvas 2D organic FX layer: node halos, living particles and the motion the looks of the bots react to.
import { botStyle, dropBotStyle } from "./bot_styles.js";

const TAU = Math.PI * 2, MAX_PARTICLES = 80;

function hashSeed(key) {
  let h = 2166136261;
  for (let i = 0; i < key.length; i++) h = Math.imul(h ^ key.charCodeAt(i), 16777619);
  return ((h >>> 0) / 4294967295) * TAU;
}

function nodeShape(n) {
  if (!n) return null;
  if (n.kind === "bot") return n.expanded ? { hw: 150, hh: 120 } : { circle: true, r: n.r };
  if (n.kind === "project") return n.expanded ? { hw: 150, hh: 115 } : { circle: true, r: 44 };
  if (n.kind === "wt") return { hw: 74, hh: 22 };
  if (n.kind === "chat") return n.r > 100 ? { hw: 210, hh: 240 } : { hw: 88, hh: 28 };
  if (n.kind === "task") return n.expanded ? { hw: 200, hh: 220 } : { hw: 86, hh: 28 };
  if (n.kind === "widget") return n.expanded ? { hw: 220, hh: 180 } : { hw: 80, hh: 20 };
  if (n.kind === "sketch") return { hw: 80, hh: 20 };
  if (n.kind === "block") return n.expanded ? { hw: 155, hh: 120 } : { hw: 92, hh: 36 };
  if (n.kind === "planrun") return { hw: 94, hh: 36 };
  return { circle: true, r: n.r || 36 };
}

function borderOffset(shape, ux, uy) {
  if (!shape) return 0;
  if (shape.circle) return shape.r + 2;
  const ax = Math.abs(ux), ay = Math.abs(uy);
  const denom = Math.max(ax / (shape.hw + 2), ay / (shape.hh + 2), 1e-6);
  return 1 / denom;
}

export function edgeEndpoints(pa, na, pb, nb, cls) {
  const isAccessPort = cls === "access" && na && na.kind === "bot";
  const start = isAccessPort ? { x: pa.x + (na.expanded ? 150 : na.r), y: pa.y } : pa;
  const dx = pb.x - start.x, dy = pb.y - start.y, len = Math.hypot(dx, dy) || 1;
  const ux = dx / len, uy = dy / len;
  let offA = isAccessPort ? 0 : borderOffset(nodeShape(na), ux, uy);
  let offB = borderOffset(nodeShape(nb), -ux, -uy);
  if (offA + offB >= len - 6) {
    const scale = Math.max(0, (len - 6) / Math.max(1, offA + offB));
    offA *= scale;
    offB *= scale;
  }
  return {
    a: { x: start.x + ux * offA, y: start.y + uy * offA },
    b: { x: pb.x - ux * offB, y: pb.y - uy * offB },
  };
}

// Matches the quadratic Bezier curve used by edgeCurve() in graph.js.
function edgePoint(pa, na, pb, nb, u, cls) {
  const { a, b } = edgeEndpoints(pa, na, pb, nb, cls);
  const dx = b.x - a.x, dy = b.y - a.y, len = Math.hypot(dx, dy) || 1, bend = Math.min(22, len * 0.07);
  const mx = (a.x + b.x) * 0.5 - (dy / len) * bend, my = (a.y + b.y) * 0.5 + (dx / len) * bend, inv = 1 - u;
  return {
    x: inv * inv * a.x + 2 * inv * u * mx + u * u * b.x,
    y: inv * inv * a.y + 2 * inv * u * my + u * u * b.y,
    tx: 2 * inv * (mx - a.x) + 2 * u * (b.x - mx),
    ty: 2 * inv * (my - a.y) + 2 * u * (b.y - my),
  };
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

function drawCrawlingSpider(ctx, x, y, angle, t, phase, hue, fade) {
  ctx.save();
  ctx.translate(x, y);
  ctx.rotate(angle);

  // Soft aura so the spider reads cleanly over dark threads.
  ctx.fillStyle = `hsla(${hue}, 88%, 66%, ${(fade * 0.24).toFixed(3)})`;
  ctx.beginPath();
  ctx.arc(0, 0, 9.5, 0, TAU);
  ctx.fill();

  const stroke = `hsla(${hue}, 92%, 78%, ${(fade * 0.95).toFixed(3)})`;
  const fill = `hsla(${hue}, 55%, 18%, ${(fade * 0.96).toFixed(3)})`;
  const gait = t * 14 + phase;

  // Four pairs of tiny jointed legs with alternating walking gait.
  const legs = [
    [2.0, 1.3, 4.4, 3.8, 6.2, 5.2],
    [0.8, 1.6, 2.0, 4.6, 2.8, 6.6],
    [-0.7, 1.6, -1.5, 4.6, -2.5, 6.6],
    [-2.0, 1.3, -4.3, 3.9, -6.1, 5.4],
  ];
  ctx.strokeStyle = stroke;
  ctx.lineWidth = 1.15;
  ctx.lineCap = "round";
  ctx.lineJoin = "round";
  ctx.beginPath();
  for (let i = 0; i < legs.length; i++) {
    const [x0, y0, mx, my, ex, ey] = legs[i];
    const wL = Math.sin(gait + i * Math.PI) * 1.15;
    const wR = Math.sin(gait + (i + 1) * Math.PI) * 1.15;
    // Left side (-y)
    ctx.moveTo(x0, -y0);
    ctx.lineTo(mx + wL * 0.45, -my);
    ctx.lineTo(ex + wL, -ey);
    // Right side (+y)
    ctx.moveTo(x0, y0);
    ctx.lineTo(mx + wR * 0.45, my);
    ctx.lineTo(ex + wR, ey);
  }
  ctx.stroke();

  // Abdomen (rear) and cephalothorax (front).
  ctx.fillStyle = fill;
  ctx.lineWidth = 1.25;
  ctx.beginPath();
  ctx.ellipse(-2.1, 0, 2.5, 2.0, 0, 0, TAU);
  ctx.fill();
  ctx.stroke();

  ctx.beginPath();
  ctx.arc(2.1, 0, 1.55, 0, TAU);
  ctx.fill();
  ctx.stroke();

  ctx.restore();
}

function drawGlowHalo(ctx, x, y, r, colorMid, colorEdge) {
  const grad = ctx.createRadialGradient(x, y, r * 0.15, x, y, r);
  grad.addColorStop(0, colorMid);
  grad.addColorStop(0.55, colorEdge);
  grad.addColorStop(1, "rgba(0, 0, 0, 0)");
  ctx.fillStyle = grad;
  ctx.beginPath();
  ctx.arc(x, y, r, 0, TAU);
  ctx.fill();
}

function drawParticleDot(ctx, x, y, r, glowColor, coreColor) {
  ctx.fillStyle = glowColor;
  ctx.beginPath();
  ctx.arc(x, y, r * 2.3, 0, TAU);
  ctx.fill();
  ctx.fillStyle = coreColor;
  ctx.beginPath();
  ctx.arc(x, y, r, 0, TAU);
  ctx.fill();
}

function drawProjectPrey(ctx, x, y, r, t, seed, caught, active, reduced) {
  const pulse = reduced ? 1 : (active ? 0.92 + 0.08 * Math.sin(t * 3.1 + seed) : 1);
  const flutter = reduced ? 0 : Math.sin(t * (active ? 9.5 : 1.8) + seed) * (active ? 3.6 : 1.1);
  drawGlowHalo(ctx, x, y, r * (active ? 1.9 : 1.65) * pulse,
    active ? "rgba(90, 169, 255, 0.24)" : caught ? "rgba(150, 175, 215, 0.12)" : "rgba(110, 145, 200, 0.09)",
    active ? "rgba(90, 169, 255, 0.07)" : "rgba(110, 145, 200, 0.02)");

  ctx.save();
  // Soft dark center backdrop (no hard rounded box) so the folder icon and project name stand out.
  const haze = ctx.createRadialGradient(x, y, 4, x, y, r * 1.05);
  haze.addColorStop(0, "rgba(8, 10, 14, 0.74)");
  haze.addColorStop(0.6, "rgba(10, 12, 17, 0.34)");
  haze.addColorStop(1, "rgba(0, 0, 0, 0)");
  ctx.fillStyle = haze;
  ctx.beginPath();
  ctx.arc(x, y, r * 1.05, 0, TAU);
  ctx.fill();

  if (!caught && !active) { ctx.restore(); return; }
  // Delicate silk-wrap cocoon strands around a project caught by a bot's web.
  ctx.strokeStyle = active ? "rgba(155, 210, 255, 0.42)" : "rgba(180, 200, 230, 0.20)";
  ctx.lineWidth = 1.15;
  ctx.lineCap = "round";
  const rx = r * 1.24, ry = r * 1.06;
  for (const ang of [-0.36, 0.36]) {
    ctx.beginPath();
    ctx.ellipse(x, y, rx, ry * 0.72, ang, 0, TAU);
    ctx.stroke();
  }

  // Tiny stylized prey wings on the upper sides (calm when idle, fluttering when worked on).
  const wingStroke = active ? "rgba(150, 212, 255, 0.62)" : "rgba(170, 194, 226, 0.26)";
  const wingFill = active ? "rgba(90, 169, 255, 0.14)" : "rgba(150, 180, 220, 0.05)";
  ctx.strokeStyle = wingStroke;
  ctx.fillStyle = wingFill;
  ctx.lineWidth = 1.1;
  for (const dir of [-1, 1]) {
    ctx.beginPath();
    ctx.moveTo(x + dir * (r * 0.82), y - r * 0.38);
    ctx.quadraticCurveTo(
      x + dir * (r * 1.48), y - r * 0.96 - flutter,
      x + dir * (r * 1.38), y - r * 0.14 + flutter * 0.5
    );
    ctx.quadraticCurveTo(
      x + dir * (r * 1.10), y - r * 0.04,
      x + dir * (r * 0.82), y - r * 0.38
    );
    ctx.fill();
    ctx.stroke();
  }
  ctx.restore();
}

export function createFxLayer(canvas, getState) {
  const ctx = canvas && canvas.getContext ? canvas.getContext("2d") : null;
  if (!ctx) return { start() {}, stop() {}, nudge() {} };
  const mql = typeof window !== "undefined" && window.matchMedia
    ? window.matchMedia("(prefers-reduced-motion: reduce)") : null;
  const blobStates = new Map();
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

  function updateBlobState(key, x, y, dt, dragged) {
    let st = blobStates.get(key);
    if (!st) {
      st = { prevX: x, prevY: y, svx: 0, svy: 0, jx: 0, jy: 0, jvx: 0, jvy: 0, seed: hashSeed(key) };
      blobStates.set(key, st);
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

  // The look is a file, maybe of the user. One that fails is dropped and the frame starts over.
  function drawBot(n, pos, radius, hue, active, time, st, reduced) {
    const style = botStyle(n.style);
    const bot = { name: n.name, hue, radius, activity: n.activity || null };
    const frame = { time, seed: st.seed, active, reduced, motion: { x: st.jx, y: st.jy } };
    ctx.save();
    try {
      ctx.translate(pos.x, pos.y);
      style.draw(ctx, bot, frame);
      ctx.restore();
      return true;
    } catch (e) {
      dropBotStyle(style.id, e);
      canvas.width = canvas.width; // forgets clips and transforms the failed code left behind
      nudge();
      return false;
    }
  }

  function renderFrame(ts) {
    const state = getState ? getState() : null;
    if (!state || !state.positions) return;
    const camera = state.camera || { x: 0, y: 0, z: 1 }, nodes = state.nodes || [];
    const edges = state.edges || [], positions = state.positions, dragKey = state.dragKey || null;
    const dt = lastTs ? Math.min(2, Math.max(0.25, (ts - lastTs) / 16.667)) : 1;
    lastTs = ts;
    const t = ts * 0.001, reduced = isReduced();

    resize();
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, width, height);
    ctx.translate(camera.x, camera.y);
    ctx.scale(camera.z, camera.z);

    const nodeByKey = new Map(), botKeys = new Set(), moteNodes = [];
    for (const n of nodes) {
      nodeByKey.set(n.key, n);
      const pos = positions.get(n.key);
      if (!pos) continue;
      if (n.kind === "bot") {
        botKeys.add(n.key);
        if (n.activity === "busy" || n.activity === "waiting") moteNodes.push({ node: n, pos });
      } else if (n.kind === "project") {
        const active = isNodeActive(n) || !!n.preyActive;
        if (n.expanded) {
          drawGlowHalo(ctx, pos.x, pos.y, 140,
            active ? "rgba(90, 169, 255, 0.22)" : "rgba(110, 145, 200, 0.10)",
            active ? "rgba(90, 169, 255, 0.06)" : "rgba(110, 145, 200, 0.02)");
        } else if (n.id !== 0) {
          drawProjectPrey(ctx, pos.x, pos.y, pos.r || 44, t, hashSeed(n.key), !!n.caught, active, reduced);
        } else {
          drawGlowHalo(ctx, pos.x, pos.y, (pos.r || 44) * 1.75,
            active ? "rgba(90, 169, 255, 0.22)" : "rgba(110, 145, 200, 0.09)",
            active ? "rgba(90, 169, 255, 0.07)" : "rgba(110, 145, 200, 0.02)");
        }
      } else if (n.kind === "task" && n.task && n.task.status === "running") {
        const pulse = reduced ? 1 : 0.88 + 0.12 * Math.sin(t * 2.4 + hashSeed(n.key));
        drawGlowHalo(ctx, pos.x, pos.y, 94 * pulse, "rgba(90, 169, 255, 0.20)", "rgba(90, 169, 255, 0.06)");
        moteNodes.push({ node: n, pos });
      } else if (n.kind === "planrun" && n.busy) {
        const pulse = reduced ? 1 : 0.9 + 0.1 * Math.sin(t * 2.1 + hashSeed(n.key));
        drawGlowHalo(ctx, pos.x, pos.y, 106 * pulse, "rgba(76, 195, 138, 0.22)", "rgba(76, 195, 138, 0.07)");
      }
    }
    for (const k of blobStates.keys()) if (!botKeys.has(k)) blobStates.delete(k);

    for (const n of nodes) {
      if (n.kind !== "bot") continue;
      const pos = positions.get(n.key);
      if (!pos) continue;
      const st = updateBlobState(n.key, pos.x, pos.y, dt, dragKey === n.key);
      const r = pos.r || n.r, hue = Number.isFinite(n.hue) ? n.hue : 210;
      const active = n.activity === "busy" || n.activity === "waiting";
      const haloAlpha = active ? (reduced ? 0.34 : 0.32 + 0.08 * Math.sin(t * 2.1 + st.seed)) : 0.17;

      if (n.expanded) {
        drawGlowHalo(ctx, pos.x, pos.y, r * (active ? 1.85 : 1.55),
          `hsla(${hue}, 75%, 52%, ${(haloAlpha * 0.85).toFixed(3)})`,
          `hsla(${hue}, 75%, 52%, ${(haloAlpha * 0.28).toFixed(3)})`);
        continue;
      }

      drawGlowHalo(ctx, pos.x, pos.y, r * (active ? 1.9 : 1.52),
        `hsla(${hue}, 75%, 52%, ${haloAlpha.toFixed(3)})`,
        `hsla(${hue}, 75%, 52%, ${(haloAlpha * 0.32).toFixed(3)})`);
      if (!drawBot(n, pos, r, hue, active, t, st, reduced)) return;
    }
    if (reduced) return;

    const activeEdges = edges.filter(e => positions.has(e.a) && positions.has(e.b) && isEdgeActive(e, nodeByKey));
    let remaining = MAX_PARTICLES;
    if (activeEdges.length > 0 && remaining > 0) {
      const budget = moteNodes.length > 0 ? Math.min(28, Math.floor(remaining * 0.45)) : remaining;
      const perEdge = Math.max(1, Math.min(2, Math.floor(budget / activeEdges.length)));
      for (const e of activeEdges) {
        if (remaining <= 0) break;
        const a = positions.get(e.a), b = positions.get(e.b), na = nodeByKey.get(e.a), nb = nodeByKey.get(e.b), es = hashSeed(e.a + ">" + e.b);
        const hue = edgeHue(e, nodeByKey);
        const { a: ea, b: eb } = edgeEndpoints(a, na, b, nb, e.cls);
        const dx = eb.x - ea.x, dy = eb.y - ea.y, len = Math.hypot(dx, dy) || 1, bend = Math.min(22, len * 0.07);
        const mx = (ea.x + eb.x) * 0.5 - (dy / len) * bend, my = (ea.y + eb.y) * 0.5 + (dx / len) * bend;

        // Subtle lit thread so the active path stands out cleanly from idle edges.
        ctx.strokeStyle = `hsla(${hue}, 82%, 64%, 0.28)`;
        ctx.lineWidth = 2.2;
        ctx.lineCap = "round";
        ctx.beginPath();
        ctx.moveTo(ea.x, ea.y);
        ctx.quadraticCurveTo(mx, my, eb.x, eb.y);
        ctx.stroke();

        const count = Math.min(perEdge, remaining);
        for (let i = 0; i < count; i++) {
          const u = ((t * (0.28 + (es % 0.12)) + es / TAU + i / count) % 1 + 1) % 1;
          const fade = Math.min(1, Math.sin(u * Math.PI) * 1.5);
          if (fade <= 0.05) continue;
          const pt = edgePoint(a, na, b, nb, u, e.cls), tLen = Math.hypot(pt.tx, pt.ty) || 1;
          const angle = Math.atan2(pt.ty, pt.tx);
          ctx.strokeStyle = `hsla(${hue}, 86%, 70%, ${(fade * 0.34).toFixed(3)})`;
          ctx.lineWidth = 2;
          ctx.lineCap = "round";
          ctx.beginPath();
          ctx.moveTo(pt.x - (pt.tx / tLen) * 14, pt.y - (pt.ty / tLen) * 14);
          ctx.lineTo(pt.x, pt.y);
          ctx.stroke();
          drawCrawlingSpider(ctx, pt.x, pt.y, angle, t, es + i * 2.1, hue, fade);
          remaining--;
        }
      }
    }

    if (moteNodes.length > 0 && remaining > 0) {
      const perNode = Math.max(1, Math.min(6, Math.floor(remaining / moteNodes.length)));
      for (const { node, pos } of moteNodes) {
        if (remaining <= 0) break;
        const seed = hashSeed(node.key), isBot = node.kind === "bot";
        const hue = isBot && Number.isFinite(node.hue) ? node.hue : 211;
        const count = Math.min(perNode, remaining);
        for (let i = 0; i < count; i++) {
          const ph = seed + (i / count) * TAU + (i % 2) * 0.35, dir = i % 2 === 0 ? 1 : -0.78;
          const ang = ph + t * (0.45 + (i % 3) * 0.16) * dir, drift = 7 + 8 * Math.sin(t * 1.15 + ph * 1.7);
          const rx = isBot ? (pos.r || node.r) + drift : 88 + drift * 0.8, ry = isBot ? rx : 38 + drift * 0.7;
          const alpha = 0.42 + 0.38 * (0.5 + 0.5 * Math.sin(t * 1.9 + ph));
          drawParticleDot(ctx, pos.x + Math.cos(ang) * rx, pos.y + Math.sin(ang) * ry, 2.0 + (i % 3) * 0.75,
            isBot ? `hsla(${hue}, 85%, 68%, ${(alpha * 0.28).toFixed(3)})` : `rgba(90, 169, 255, ${(alpha * 0.28).toFixed(3)})`,
            isBot ? `hsla(${hue}, 88%, 74%, ${alpha.toFixed(3)})` : `rgba(140, 200, 255, ${alpha.toFixed(3)})`);
          remaining--;
        }
      }
    }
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
    blobStates.clear();
  }

  return { start, stop, nudge };
}
