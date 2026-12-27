// The gelatinous body shared by looks of this theme: call it from draw(), with the origin at the bot.
const TAU = Math.PI * 2, VERTS = 24;

// Leaves the outline as the current path: it wobbles by itself and stretches along the motion.
export function traceBlob(ctx, bot, frame) {
  const { time: t, seed, active, reduced, motion: { x: jx, y: jy } } = frame, r = bot.radius;
  const spd = reduced ? 0 : Math.min(26, Math.hypot(jx, jy));
  const stretch = spd > 0.15 ? Math.min(0.26, spd * 0.013) : 0;
  const ang = stretch > 0 ? Math.atan2(jy, jx) : 0, ux = Math.cos(ang), uy = Math.sin(ang);
  const scaleAlong = 1 + stretch, scalePerp = 1 / (1 + stretch * 0.65);
  const amp = reduced ? 1.8 : (active ? 4.2 : 1.1), time = reduced ? 0 : t * (active ? 1 : 0.45);
  const pts = new Array(VERTS);
  for (let i = 0; i < VERTS; i++) {
    const a = (i / VERTS) * TAU;
    const w = 0.48 * Math.sin(2 * a + time * 1.17 + seed)
      + 0.32 * Math.sin(3 * a - time * 0.83 + seed * 2)
      + 0.20 * Math.sin(5 * a + time * 1.51 + seed * 0.5);
    const ri = r + amp * w, px0 = Math.cos(a) * ri, py0 = Math.sin(a) * ri;
    if (stretch > 0) {
      const along = px0 * ux + py0 * uy, perp = -px0 * uy + py0 * ux;
      pts[i] = { x: along * scaleAlong * ux - perp * scalePerp * uy, y: along * scaleAlong * uy + perp * scalePerp * ux };
    } else {
      pts[i] = { x: px0, y: py0 };
    }
  }
  ctx.beginPath();
  ctx.moveTo((pts[VERTS - 1].x + pts[0].x) * 0.5, (pts[VERTS - 1].y + pts[0].y) * 0.5);
  for (let i = 0; i < VERTS; i++) {
    const cur = pts[i], nxt = pts[(i + 1) % VERTS];
    ctx.quadraticCurveTo(cur.x, cur.y, (cur.x + nxt.x) * 0.5, (cur.y + nxt.y) * 0.5);
  }
  ctx.closePath();
}

// The blob filled, outlined and shining.
export function drawGel(ctx, bot, frame) {
  const r = bot.radius, hue = bot.hue, active = frame.active, light = frame.light;
  traceBlob(ctx, bot, frame);
  const body = ctx.createRadialGradient(-r * 0.28, -r * 0.30, r * 0.1, 0, 0, r * 1.12);
  body.addColorStop(0, light ? `hsla(${hue}, 70%, 93%, 0.96)` : `hsla(${hue}, 48%, 22%, 0.96)`);
  body.addColorStop(1, light ? `hsla(${hue}, 60%, 84%, 0.97)` : `hsla(${hue}, 58%, 14%, 0.97)`);
  ctx.fillStyle = body;
  ctx.fill();
  ctx.lineWidth = active ? 2 : 1.5;
  ctx.strokeStyle = `hsla(${hue}, 72%, ${light ? 46 : 58}%, ${active ? 0.86 : 0.64})`;
  ctx.stroke();

  ctx.save();
  ctx.clip();
  ctx.beginPath();
  ctx.ellipse(-r * 0.34, -r * 0.36, r * 0.44, r * 0.21, -Math.PI * 0.22, 0, TAU);
  const spec = ctx.createRadialGradient(-r * 0.38, -r * 0.40, 2, -r * 0.34, -r * 0.36, r * 0.46);
  spec.addColorStop(0, `rgba(255, 255, 255, ${light ? 0.8 : 0.2})`);
  spec.addColorStop(1, "rgba(255, 255, 255, 0)");
  ctx.fillStyle = spec;
  ctx.fill();
  ctx.restore();
}
