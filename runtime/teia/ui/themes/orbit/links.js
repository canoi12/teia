// Straight threads, with pulses of light on those at work.
import { ACCESS_RING } from "../../links.js";

export default {
  curve: () => [],
  draw(ctx, link, { time, seed, reduced, tint }) {
    // The ring marks where a bot<->project thread leaves the bot, idle or not. Its radius is
    // ACCESS_RING and the shared links.js starts the thread ACCESS_GAP away, so the ring sits just
    // outside the card and the wire begins at its edge.
    if (link.kind === "access") {
      const { x, y } = link.from;
      ctx.fillStyle = tint("bg", 1);
      ctx.beginPath();
      ctx.arc(x, y, ACCESS_RING, 0, 6.283);
      ctx.fill();
      ctx.strokeStyle = link.active ? `hsla(${link.hue}, 90%, 70%, 0.95)` : tint("dim", 0.8);
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.arc(x, y, ACCESS_RING, 0, 6.283);
      ctx.stroke();
    }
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
