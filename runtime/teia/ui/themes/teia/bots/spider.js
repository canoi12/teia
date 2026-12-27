// The gelatinous body with eight legs that sway and lag behind when the bot is dragged.
import { drawGel } from "../gel.js";

const TAU = Math.PI * 2;

function drawLegs(ctx, bot, frame) {
  const { time: t, seed, active, reduced, motion: { x: jx, y: jy } } = frame;
  const r = bot.radius, hue = bot.hue, light = frame.light;
  const specs = [
    { a: -0.58, kr: 1.30, ka: -0.82, fr: 1.54, fa: -1.04 },
    { a: -0.19, kr: 1.36, ka: -0.34, fr: 1.60, fa: -0.46 },
    { a:  0.19, kr: 1.36, ka:  0.34, fr: 1.60, fa:  0.48 },
    { a:  0.58, kr: 1.30, ka:  0.82, fr: 1.52, fa:  1.06 },
  ];
  const speed = active ? 3.4 : 1.05;
  const amp = reduced ? 0 : (active ? 4.4 : 2.1);
  const lagX = reduced ? 0 : Math.max(-14, Math.min(14, -jx * 0.45));
  const lagY = reduced ? 0 : Math.max(-14, Math.min(14, -jy * 0.45));

  ctx.save();
  ctx.lineCap = "round";
  ctx.lineJoin = "round";

  for (const dir of [-1, 1]) {
    for (let i = 0; i < specs.length; i++) {
      const s = specs[i];
      const sway = amp ? Math.sin(t * speed + seed + i * 1.35 + (dir < 0 ? 0.65 : 0)) * amp : 0;
      const sx = Math.cos(s.a) * r * 0.86 * dir;
      const sy = Math.sin(s.a) * r * 0.86;
      const kx = Math.cos(s.ka) * r * s.kr * dir + lagX * 0.35;
      const ky = Math.sin(s.ka) * r * s.kr + sway * 0.55 + lagY * 0.35;
      const fx = Math.cos(s.fa) * r * s.fr * dir + lagX;
      const fy = Math.sin(s.fa) * r * s.fr + sway + lagY;

      ctx.strokeStyle = `hsla(${hue}, 46%, ${light ? 92 : 12}%, 0.78)`;
      ctx.lineWidth = 4.6;
      ctx.beginPath();
      ctx.moveTo(sx, sy);
      ctx.lineTo(kx, ky);
      ctx.lineTo(fx, fy);
      ctx.stroke();

      ctx.strokeStyle = `hsla(${hue}, 74%, ${light ? 44 : 60}%, ${active ? 0.88 : 0.56})`;
      ctx.lineWidth = 2.1;
      ctx.beginPath();
      ctx.moveTo(sx, sy);
      ctx.lineTo(kx, ky);
      ctx.lineTo(fx, fy);
      ctx.stroke();

      ctx.fillStyle = `hsla(${hue}, 86%, ${light ? 36 : 74}%, ${active ? 0.92 : 0.62})`;
      ctx.beginPath();
      ctx.arc(fx, fy, 1.9, 0, TAU);
      ctx.fill();
    }
  }
  ctx.restore();
}

export default {
  label: "Spider",
  radius: 58,
  draw(ctx, bot, frame) {
    drawLegs(ctx, bot, frame);
    drawGel(ctx, bot, frame);
  },
};
