// Threads of silk that float a little, with small spiders walking on those at work.
const TAU = Math.PI * 2, MAX_PARTICLES = 80;

function drawCrawlingSpider(ctx, x, y, angle, t, phase, hue, fade, light) {
  ctx.save();
  ctx.translate(x, y);
  ctx.rotate(angle);

  // Soft aura so the spider reads cleanly over dark threads.
  ctx.fillStyle = `hsla(${hue}, 88%, 66%, ${(fade * 0.24).toFixed(3)})`;
  ctx.beginPath();
  ctx.arc(0, 0, 9.5, 0, TAU);
  ctx.fill();

  const stroke = `hsla(${hue}, 92%, ${light ? 34 : 78}%, ${(fade * 0.95).toFixed(3)})`;
  const fill = `hsla(${hue}, 55%, ${light ? 86 : 18}%, ${(fade * 0.96).toFixed(3)})`;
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

export default {
  curve(a, b) {
    const dx = b.x - a.x, dy = b.y - a.y, len = Math.hypot(dx, dy) || 1, bend = Math.min(9, len * 0.03);
    return [{ x: (a.x + b.x) / 2 - (dy / len) * bend, y: (a.y + b.y) / 2 + (dx / len) * bend }];
  },

  // A slow swing of the whole thread, and two ripples that run along it in opposite ways.
  wave(u, { length }, { time: t, seed }) {
    const size = Math.min(13, length * 0.05), tied = Math.sin(u * Math.PI), turns = Math.max(0.75, length / 420);
    return size * tied * (0.5 * Math.sin(t * 0.55 + seed)
      + 0.5 * Math.sin(u * turns * TAU - t * 0.9 + seed * 3)
      + 0.2 * Math.sin(u * turns * 1.8 * TAU + t * 0.65 + seed * 5));
  },

  draw(ctx, link, { time: t, seed, busy, index, reduced, light }) {
    if (!link.active || reduced) return;
    const { hue } = link;
    // Subtle lit thread so the active path stands out cleanly from idle ones.
    ctx.strokeStyle = `hsla(${hue}, 82%, 64%, 0.28)`;
    ctx.lineWidth = 2.2;
    ctx.lineCap = "round";
    link.trace(ctx);
    ctx.stroke();

    const count = Math.max(1, Math.min(2, Math.floor((busy.nodes ? 28 : MAX_PARTICLES) / busy.links)));
    if (index * count >= MAX_PARTICLES) return;
    for (let i = 0; i < count; i++) {
      const u = (t * (0.28 + (seed % 0.12)) + seed / TAU + i / count) % 1;
      const fade = Math.min(1, Math.sin(u * Math.PI) * 1.5);
      if (fade <= 0.05) continue;
      const { x, y, angle } = link.at(u);
      ctx.strokeStyle = `hsla(${hue}, 86%, 70%, ${(fade * 0.34).toFixed(3)})`;
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.moveTo(x - Math.cos(angle) * 14, y - Math.sin(angle) * 14);
      ctx.lineTo(x, y);
      ctx.stroke();
      drawCrawlingSpider(ctx, x, y, angle, t, seed + i * 2.1, hue, fade, light);
    }
  },
};
