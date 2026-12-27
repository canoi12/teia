// A worker is a satellite: two solar panels beside the card, and a signal while it works.
export default {
  width: 250,
  height: 64,
  draw(ctx, node, { time, seed, reduced, tint, active }) {
    if (node.expanded) return;
    ctx.strokeStyle = tint(active ? "accent" : "dim", 0.8);
    ctx.fillStyle = tint("accent", active ? 0.3 : 0.12);
    for (const side of [-1, 1]) {
      ctx.beginPath();
      ctx.moveTo(side * 92, 0);
      ctx.lineTo(side * 102, 0);
      ctx.rect(side > 0 ? 102 : -124, -20, 22, 40);
      ctx.moveTo(side * 102, 0);
      ctx.lineTo(side * 124, 0);
      ctx.moveTo(side * 113, -20);
      ctx.lineTo(side * 113, 20);
      ctx.fill();
      ctx.stroke();
    }
    if (!active) return;
    for (let i = 0; i < 3; i++) {
      const u = reduced ? i / 3 : (time * 0.4 + seed + i / 3) % 1;
      ctx.beginPath();
      ctx.arc(0, -30, 10 + u * 50, -2.4, -0.74);
      ctx.strokeStyle = tint("accent", (1 - u) * 0.7);
      ctx.lineWidth = 2;
      ctx.stroke();
    }
  },
};
