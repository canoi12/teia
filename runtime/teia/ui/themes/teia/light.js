// Halos and particles shared by the elements of this theme, drawn around the origin.
const TAU = Math.PI * 2, MAX_PARTICLES = 80;

export function halo(ctx, r, colorMid, colorEdge) {
  const grad = ctx.createRadialGradient(0, 0, r * 0.15, 0, 0, r);
  grad.addColorStop(0, colorMid);
  grad.addColorStop(0.55, colorEdge);
  grad.addColorStop(1, "rgba(0, 0, 0, 0)");
  ctx.fillStyle = grad;
  ctx.beginPath();
  ctx.arc(0, 0, r, 0, TAU);
  ctx.fill();
}

function particle(ctx, x, y, r, glowColor, coreColor) {
  ctx.fillStyle = glowColor;
  ctx.beginPath();
  ctx.arc(x, y, r * 2.3, 0, TAU);
  ctx.fill();
  ctx.fillStyle = coreColor;
  ctx.beginPath();
  ctx.arc(x, y, r, 0, TAU);
  ctx.fill();
}

// Up to six particles around an element at work, fewer when there are many. rx and ry: how far.
export function motes(ctx, frame, rx, ry, glow, core) {
  if (frame.reduced) return;
  const { time: t, seed, busy } = frame;
  const count = Math.max(1, Math.min(6, Math.floor((MAX_PARTICLES - Math.min(28, busy.links * 2)) / busy.nodes)));
  if (frame.index * count >= MAX_PARTICLES) return;
  for (let i = 0; i < count; i++) {
    const ph = seed + (i / count) * TAU + (i % 2) * 0.35, dir = i % 2 === 0 ? 1 : -0.78;
    const ang = ph + t * (0.45 + (i % 3) * 0.16) * dir, drift = 7 + 8 * Math.sin(t * 1.15 + ph * 1.7);
    const alpha = 0.42 + 0.38 * (0.5 + 0.5 * Math.sin(t * 1.9 + ph));
    particle(ctx, Math.cos(ang) * rx(drift), Math.sin(ang) * ry(drift), 2.0 + (i % 3) * 0.75, glow(alpha * 0.28), core(alpha));
  }
}
