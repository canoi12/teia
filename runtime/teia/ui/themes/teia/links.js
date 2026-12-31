// Threads of silk that float gently, with pulses of light traveling along those at work.
import { ACCESS_RING } from "../../links.js";

const TAU = Math.PI * 2, MAX_PARTICLES = 80;

function drawLightPulse(ctx, link, u, fade, light) {
  const { hue } = link;
  const { x, y } = link.at(u);

  // Soft luminous trail behind the pulse, following the curved thread.
  const trailSpan = Math.min(0.11, 28 / Math.max(1, link.length));
  const steps = 4;
  ctx.lineCap = "round";
  for (let s = 0; s < steps; s++) {
    const u0 = Math.max(0, u - (trailSpan * (s + 1)) / steps);
    const u1 = Math.max(0, u - (trailSpan * s) / steps);
    if (u1 <= u0) continue;
    const p0 = link.at(u0), p1 = link.at(u1);
    const alpha = fade * (1 - s / steps) * (light ? 0.36 : 0.44);
    ctx.strokeStyle = `hsla(${hue}, 92%, ${light ? 48 : 74}%, ${alpha.toFixed(3)})`;
    ctx.lineWidth = 3.6 - s * 0.65;
    ctx.beginPath();
    ctx.moveTo(p0.x, p0.y);
    ctx.lineTo(p1.x, p1.y);
    ctx.stroke();
  }

  // Radial glow halo.
  const haloR = 11.5;
  const grad = ctx.createRadialGradient(x, y, 0, x, y, haloR);
  grad.addColorStop(0, `hsla(${hue}, 95%, ${light ? 50 : 78}%, ${(fade * (light ? 0.52 : 0.66)).toFixed(3)})`);
  grad.addColorStop(0.45, `hsla(${hue}, 90%, ${light ? 46 : 68}%, ${(fade * (light ? 0.22 : 0.28)).toFixed(3)})`);
  grad.addColorStop(1, `hsla(${hue}, 88%, ${light ? 44 : 64}%, 0)`);
  ctx.fillStyle = grad;
  ctx.beginPath();
  ctx.arc(x, y, haloR, 0, TAU);
  ctx.fill();

  // Crisp bright core.
  ctx.fillStyle = `hsla(${hue}, 100%, ${light ? 40 : 92}%, ${(fade * 0.96).toFixed(3)})`;
  ctx.beginPath();
  ctx.arc(x, y, 2.5, 0, TAU);
  ctx.fill();
}

// The port ring of a bot<->project thread: a soft halo like the pulses', brighter while the link is
// at work. Its radius is ACCESS_RING and the shared links.js starts the thread ACCESS_GAP away, so
// the ring sits just outside the card and the wire begins at its edge.
function drawAccessRing(ctx, link, { reduced, light, tint }) {
  const { x, y } = link.from, { hue, active } = link;
  if (!reduced) {
    const halo = ctx.createRadialGradient(x, y, 0, x, y, ACCESS_RING * 2.6);
    halo.addColorStop(0, `hsla(${hue}, 90%, ${light ? 48 : 72}%, ${active ? 0.5 : 0.26})`);
    halo.addColorStop(1, `hsla(${hue}, 90%, ${light ? 46 : 68}%, 0)`);
    ctx.fillStyle = halo;
    ctx.beginPath();
    ctx.arc(x, y, ACCESS_RING * 2.6, 0, TAU);
    ctx.fill();
  }
  ctx.fillStyle = tint("bg", 1);
  ctx.beginPath();
  ctx.arc(x, y, ACCESS_RING, 0, TAU);
  ctx.fill();
  ctx.strokeStyle = active
    ? `hsla(${hue}, 96%, ${light ? 42 : 78}%, 0.98)`
    : `hsla(${hue}, 60%, ${light ? 46 : 62}%, 0.6)`;
  ctx.lineWidth = 2;
  ctx.beginPath();
  ctx.arc(x, y, ACCESS_RING, 0, TAU);
  ctx.stroke();
}

export default {
  curve(a, b) {
    const dx = b.x - a.x, dy = b.y - a.y, len = Math.hypot(dx, dy) || 1, bend = Math.min(9, len * 0.03);
    return [{ x: (a.x + b.x) / 2 - (dy / len) * bend, y: (a.y + b.y) / 2 + (dx / len) * bend }];
  },

  // Active threads carry a gentle wave; idle threads only drift subtly.
  wave(u, { length, active }, { time: t, seed }) {
    const size = active ? Math.min(8, length * 0.032) : Math.min(3, length * 0.012);
    const time = active ? t : t * 0.45;
    const tied = Math.sin(u * Math.PI), turns = Math.max(0.75, length / 420);
    return size * tied * (0.5 * Math.sin(time * 0.55 + seed)
      + 0.5 * Math.sin(u * turns * TAU - time * 0.9 + seed * 3)
      + 0.2 * Math.sin(u * turns * 1.8 * TAU + time * 0.65 + seed * 5));
  },

  draw(ctx, link, { time: t, seed, busy, index, reduced, light, tint }) {
    if (link.kind === "access") drawAccessRing(ctx, link, { reduced, light, tint });
    if (!link.active) return;
    const { hue } = link;
    // Subtle lit thread so active paths stand out even with reduced motion.
    ctx.strokeStyle = `hsla(${hue}, 82%, ${light ? 44 : 64}%, ${light ? 0.24 : 0.28})`;
    ctx.lineWidth = 2.2;
    ctx.lineCap = "round";
    link.trace(ctx);
    ctx.stroke();

    if (reduced) return;

    const count = Math.max(1, Math.min(2, Math.floor((busy.nodes ? 28 : MAX_PARTICLES) / busy.links)));
    if (index * count >= MAX_PARTICLES) return;
    for (let i = 0; i < count; i++) {
      const u = (t * (0.28 + (seed % 0.12)) + seed / TAU + i / count) % 1;
      const fade = Math.min(1, Math.sin(u * Math.PI) * 1.5);
      if (fade <= 0.05) continue;
      drawLightPulse(ctx, link, u, fade, light);
    }
  },
};
