// A plan glows while it is written or carried out.
import { halo } from "../light.js";

export default {
  draw(ctx, node, { time, seed, reduced, tint }) {
    if (!node.active) return;
    halo(ctx, 106 * (reduced ? 1 : 0.9 + 0.1 * Math.sin(time * 2.1 + seed)), tint("ok", 0.22), tint("ok", 0.07));
  },
};
