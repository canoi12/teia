// A planet with bands, shade and a ring.
const TAU = Math.PI * 2;

function ring(ctx, r, hue, from, to, active) {
  for (const [k, alpha] of [[1.42, 0.75], [1.6, 0.4]]) {
    ctx.beginPath();
    ctx.ellipse(0, 0, r * k, r * k * 0.3, -0.35, from, to);
    ctx.lineWidth = r * 0.07;
    ctx.strokeStyle = `hsla(${hue + 25}, 70%, 72%, ${active ? alpha : alpha * 0.7})`;
    ctx.stroke();
  }
}

export default {
  label: "Planet",
  radius: 62,
  draw(ctx, bot, { time, active, reduced, motion, seed }) {
    const r = bot.radius * 0.88, hue = bot.hue, turn = reduced ? 0 : time * (active ? 22 : 5);
    ctx.rotate(Math.max(-0.5, Math.min(0.5, motion.x * 0.02)));
    ring(ctx, r, hue, Math.PI, TAU, active);

    ctx.save();
    ctx.beginPath();
    ctx.arc(0, 0, r, 0, TAU);
    ctx.clip();
    ctx.fillStyle = `hsl(${hue}, 48%, 27%)`;
    ctx.fillRect(-r, -r, r * 2, r * 2);
    ctx.rotate(-0.35);
    for (let i = 0; i < 6; i++) {
      const y = -r + (i + 0.5) * (r / 3), bend = 5 * Math.sin(seed * 3 + i * 2 + turn * 0.05);
      ctx.beginPath();
      ctx.moveTo(-r, y);
      ctx.bezierCurveTo(-r / 3, y + bend, r / 3, y - bend, r, y);
      ctx.lineWidth = r * (0.1 + 0.07 * Math.sin(i * 5 + seed));
      ctx.strokeStyle = `hsla(${hue + (i % 2 ? 18 : -14)}, 55%, ${i % 2 ? 42 : 20}%, 0.75)`;
      ctx.stroke();
    }
    ctx.rotate(0.35);
    const shade = ctx.createRadialGradient(-r * 0.45, -r * 0.5, r * 0.1, -r * 0.1, -r * 0.1, r * 1.25);
    shade.addColorStop(0, "rgba(255, 255, 255, 0.22)");
    shade.addColorStop(0.4, "rgba(0, 0, 0, 0.12)");
    shade.addColorStop(1, "rgba(0, 0, 0, 0.8)");
    ctx.fillStyle = shade;
    ctx.fillRect(-r, -r, r * 2, r * 2);
    ctx.restore();

    ring(ctx, r, hue, 0, Math.PI, active);
  },
};
