// Straight threads, with pulses of light on those at work.
export default {
  curve: () => [],
  draw(ctx, link, { time, seed, reduced }) {
    if (!link.active) return;
    ctx.strokeStyle = `hsla(${link.hue}, 90%, 70%, 0.35)`;
    ctx.lineWidth = 3;
    link.trace(ctx);
    ctx.stroke();
    if (reduced) return;
    for (let i = 0; i < 3; i++) {
      const { x, y } = link.at((time * 0.45 + seed + i / 3) % 1);
      const light = ctx.createRadialGradient(x, y, 0, x, y, 11);
      light.addColorStop(0, `hsla(${link.hue}, 100%, 88%, 1)`);
      light.addColorStop(0.25, `hsla(${link.hue}, 95%, 72%, 0.7)`);
      light.addColorStop(1, `hsla(${link.hue}, 95%, 72%, 0)`);
      ctx.fillStyle = light;
      ctx.beginPath();
      ctx.arc(x, y, 11, 0, 6.283);
      ctx.fill();
    }
  },
};
