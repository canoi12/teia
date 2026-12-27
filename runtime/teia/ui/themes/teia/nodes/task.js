// A worker glows while it runs.
import { halo, motes } from "../light.js";

export default {
  draw(ctx, node, { time, seed, reduced, tint }) {
    if (!node.active) return;
    halo(ctx, 94 * (reduced ? 1 : 0.88 + 0.12 * Math.sin(time * 2.4 + seed)), tint("accent", 0.20), tint("accent", 0.06));
  },
  over(ctx, node, frame) {
    if (!node.active) return;
    motes(ctx, frame, d => 88 + d * 0.8, d => 38 + d * 0.7, a => frame.tint("accent", a), a => frame.tint("accent-text-60", a));
  },
};
