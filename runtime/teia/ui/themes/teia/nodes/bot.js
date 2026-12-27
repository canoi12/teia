// The light around a bot, whatever its look (bots/), and the particles that circle it at work.
import { halo, motes } from "../light.js";

export default {
  draw(ctx, node, frame) {
    const { hue, active, expanded } = node, r = expanded ? 155 : node.radius;
    const alpha = (active ? (frame.reduced ? 0.34 : 0.32 + 0.08 * Math.sin(frame.time * 2.1 + frame.seed)) : 0.17) * (expanded ? 0.85 : 1);
    halo(ctx, r * (expanded ? (active ? 1.85 : 1.55) : (active ? 1.9 : 1.52)),
      `hsla(${hue}, 75%, 52%, ${alpha.toFixed(3)})`, `hsla(${hue}, 75%, 52%, ${(alpha * 0.32).toFixed(3)})`);
  },
  over(ctx, node, frame) {
    if (!node.active) return;
    const reach = drift => (node.expanded ? 155 : node.radius) + drift;
    motes(ctx, frame, reach, reach, a => `hsla(${node.hue}, 85%, 68%, ${a.toFixed(3)})`, a => `hsla(${node.hue}, 88%, 74%, ${a.toFixed(3)})`);
  },
};
