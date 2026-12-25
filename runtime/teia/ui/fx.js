// Canvas 2D organic FX layer: multi-harmonic gelatinous Bot blobs, squash-and-stretch, node halos, and living particles.
const TAU = Math.PI * 2, BLOB_VERTS = 24, BOT_RADIUS = 58, MAX_PARTICLES = 80;

function hashSeed(key) {
  let h = 2166136261;
  for (let i = 0; i < key.length; i++) h = Math.imul(h ^ key.charCodeAt(i), 16777619);
  return ((h >>> 0) / 4294967295) * TAU;
}

function nodeShape(n) {
  if (!n) return null;
  if (n.kind === "bot") return n.expanded ? { hw: 150, hh: 120 } : { circle: true, r: BOT_RADIUS };
  if (n.kind === "project") return { hw: 52, hh: 46 };
  if (n.kind === "wt") return { hw: 74, hh: 22 };
  if (n.kind === "chat") return n.r > 100 ? { hw: 210, hh: 240 } : { hw: 88, hh: 28 };
  if (n.kind === "task") return n.expanded ? { hw: 200, hh: 220 } : { hw: 86, hh: 28 };
  if (n.kind === "widget") return n.expanded ? { hw: 220, hh: 180 } : { hw: 80, hh: 20 };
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

export function edgeEndpoints(pa, na, pb, nb) {
  const dx = pb.x - pa.x, dy = pb.y - pa.y, len = Math.hypot(dx, dy) || 1;
  const ux = dx / len, uy = dy / len;
  let offA = borderOffset(nodeShape(na), ux, uy);
  let offB = borderOffset(nodeShape(nb), -ux, -uy);
  if (offA + offB >= len - 6) {
    const scale = Math.max(0, (len - 6) / Math.max(1, offA + offB));
    offA *= scale;
    offB *= scale;
  }
  return {
    a: { x: pa.x + ux * offA, y: pa.y + uy * offA },
    b: { x: pb.x - ux * offB, y: pb.y - uy * offB },
  };
}

// Matches the quadratic Bezier curve used by edgeCurve() in graph.js.
function edgePoint(pa, na, pb, nb, u) {
  const { a, b } = edgeEndpoints(pa, na, pb, nb);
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
  const cls = e.cls || "";
  if ((cls.includes("plan-flow") || cls.includes("plan-target")) && cls.includes("active")) return true;
  return isNodeActive(nodeByKey.get(e.a)) || isNodeActive(nodeByKey.get(e.b));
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

function traceBotBlob(ctx, x, y, r, t, seed, jx, jy, active, reduced) {
  const spd = reduced ? 0 : Math.min(26, Math.hypot(jx, jy));
  const stretch = spd > 0.15 ? Math.min(0.26, spd * 0.013) : 0;
  const ang = stretch > 0 ? Math.atan2(jy, jx) : 0, ux = Math.cos(ang), uy = Math.sin(ang);
  const scaleAlong = 1 + stretch, scalePerp = 1 / (1 + stretch * 0.65);
  const amp = reduced ? 1.8 : (active ? 4.2 : 2.7), time = reduced ? 0 : t;
  const pts = new Array(BLOB_VERTS);
  for (let i = 0; i < BLOB_VERTS; i++) {
    const a = (i / BLOB_VERTS) * TAU;
    const w = 0.48 * Math.sin(2 * a + time * 1.17 + seed)
      + 0.32 * Math.sin(3 * a - time * 0.83 + seed * 2)
      + 0.20 * Math.sin(5 * a + time * 1.51 + seed * 0.5);
    const ri = r + amp * w, px0 = Math.cos(a) * ri, py0 = Math.sin(a) * ri;
    if (stretch > 0) {
      const along = px0 * ux + py0 * uy, perp = -px0 * uy + py0 * ux;
      pts[i] = { x: x + along * scaleAlong * ux - perp * scalePerp * uy, y: y + along * scaleAlong * uy + perp * scalePerp * ux };
    } else {
      pts[i] = { x: x + px0, y: y + py0 };
    }
  }
  ctx.beginPath();
  ctx.moveTo((pts[BLOB_VERTS - 1].x + pts[0].x) * 0.5, (pts[BLOB_VERTS - 1].y + pts[0].y) * 0.5);
  for (let i = 0; i < BLOB_VERTS; i++) {
    const cur = pts[i], nxt = pts[(i + 1) % BLOB_VERTS];
    ctx.quadraticCurveTo(cur.x, cur.y, (cur.x + nxt.x) * 0.5, (cur.y + nxt.y) * 0.5);
  }
  ctx.closePath();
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
        const active = isNodeActive(n);
        drawGlowHalo(ctx, pos.x, pos.y, (pos.r || 46) * 1.75,
          active ? "rgba(90, 169, 255, 0.22)" : "rgba(110, 145, 200, 0.09)",
          active ? "rgba(90, 169, 255, 0.07)" : "rgba(110, 145, 200, 0.02)");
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
      const r = pos.r || BOT_RADIUS, hue = Number.isFinite(n.hue) ? n.hue : 210;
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
      traceBotBlob(ctx, pos.x, pos.y, r, t, st.seed, st.jx, st.jy, active, reduced);
      const body = ctx.createRadialGradient(pos.x - r * 0.28, pos.y - r * 0.30, r * 0.1, pos.x, pos.y, r * 1.12);
      body.addColorStop(0, `hsla(${hue}, 48%, 22%, 0.96)`);
      body.addColorStop(1, `hsla(${hue}, 58%, 14%, 0.97)`);
      ctx.fillStyle = body;
      ctx.fill();
      ctx.lineWidth = active ? 2 : 1.5;
      ctx.strokeStyle = `hsla(${hue}, 72%, 58%, ${active ? 0.86 : 0.64})`;
      ctx.stroke();

      ctx.save();
      ctx.clip();
      ctx.beginPath();
      ctx.ellipse(pos.x - r * 0.34, pos.y - r * 0.36, r * 0.44, r * 0.21, -Math.PI * 0.22, 0, TAU);
      const spec = ctx.createRadialGradient(pos.x - r * 0.38, pos.y - r * 0.40, 2, pos.x - r * 0.34, pos.y - r * 0.36, r * 0.46);
      spec.addColorStop(0, "rgba(255, 255, 255, 0.20)");
      spec.addColorStop(1, "rgba(255, 255, 255, 0)");
      ctx.fillStyle = spec;
      ctx.fill();
      ctx.restore();
    }
    if (reduced) return;

    const activeEdges = edges.filter(e => positions.has(e.a) && positions.has(e.b) && isEdgeActive(e, nodeByKey));
    let remaining = MAX_PARTICLES;
    if (activeEdges.length > 0 && remaining > 0) {
      const budget = moteNodes.length > 0 ? Math.min(32, Math.floor(remaining * 0.45)) : remaining;
      const perEdge = Math.max(1, Math.min(2, Math.floor(budget / activeEdges.length)));
      for (const e of activeEdges) {
        if (remaining <= 0) break;
        const a = positions.get(e.a), b = positions.get(e.b), na = nodeByKey.get(e.a), nb = nodeByKey.get(e.b), es = hashSeed(e.a + ">" + e.b);
        const cls = e.cls || "";
        const rgb = cls.includes("plan-flow") ? "76, 195, 138"
          : cls.includes("widget-link") ? "70, 198, 178"
          : "90, 169, 255";
        const count = Math.min(perEdge, remaining);
        for (let i = 0; i < count; i++) {
          const u = ((t * (0.42 + (es % 0.16)) + es / TAU + i / count) % 1 + 1) % 1, fade = Math.sin(u * Math.PI);
          if (fade <= 0.04) continue;
          const pt = edgePoint(a, na, b, nb, u), tLen = Math.hypot(pt.tx, pt.ty) || 1;
          ctx.strokeStyle = `rgba(${rgb}, ${(fade * 0.35).toFixed(3)})`;
          ctx.lineWidth = 3;
          ctx.lineCap = "round";
          ctx.beginPath();
          ctx.moveTo(pt.x - (pt.tx / tLen) * 11, pt.y - (pt.ty / tLen) * 11);
          ctx.lineTo(pt.x, pt.y);
          ctx.stroke();
          drawParticleDot(ctx, pt.x, pt.y, 2.7, `rgba(${rgb}, ${(fade * 0.28).toFixed(3)})`, `rgba(${rgb}, ${(fade * 0.92).toFixed(3)})`);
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
          const rx = isBot ? (pos.r || BOT_RADIUS) + drift : 88 + drift * 0.8, ry = isBot ? rx : 38 + drift * 0.7;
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
