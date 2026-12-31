// Straight threads with a flat trace, without motion.
import { ACCESS_RING } from "../../links.js";

const TAU = Math.PI * 2;

export default {
  curve: () => [],
  draw(ctx, link, frame) {
    // The ring marks where a bot<->project thread leaves the bot, idle or not. Its radius is
    // ACCESS_RING and the shared links.js starts the thread ACCESS_GAP away, so the ring sits just
    // outside the card and the wire begins at its edge.
    if (link.kind === "access") {
      const { x, y } = link.from;
      ctx.fillStyle = frame.tint("bg", 1);
      ctx.beginPath();
      ctx.arc(x, y, ACCESS_RING, 0, TAU);
      ctx.fill();
      ctx.strokeStyle = link.active ? `hsla(${link.hue}, 90%, 60%, 0.95)` : frame.tint("line", 0.9);
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.arc(x, y, ACCESS_RING, 0, TAU);
      ctx.stroke();
    }
    if (!link.active) return;
    ctx.strokeStyle = frame.tint("accent", 0.9);
    ctx.lineWidth = 2;
    link.trace(ctx);
    ctx.stroke();
  },
};
