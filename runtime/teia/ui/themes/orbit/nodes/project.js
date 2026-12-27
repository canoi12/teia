// A project is a star: the more work on it, the brighter.
export default {
  bare: true,
  radius: 44,
  draw(ctx, node, { time, seed, reduced, tint, active }) {
    if (node.expanded) return;
    const beat = reduced ? 1 : 1 + (active ? 0.12 : 0.04) * Math.sin(time * (active ? 3 : 1) + seed);
    const r = node.radius * (active ? 2 : 1.5) * beat, color = node.caught || active ? "warn" : "dim";
    const light = ctx.createRadialGradient(0, -12, 2, 0, -12, r);
    light.addColorStop(0, tint(color, active ? 0.75 : 0.5));
    light.addColorStop(0.3, tint(color, 0.2));
    light.addColorStop(1, tint(color, 0));
    ctx.fillStyle = light;
    ctx.beginPath();
    ctx.arc(0, -12, r, 0, Math.PI * 2);
    ctx.fill();
  },
};
