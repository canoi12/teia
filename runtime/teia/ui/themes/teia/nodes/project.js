// A project is prey: wrapped in silk when a bot reaches it, fluttering when someone works on it.
import { halo } from "../light.js";

const TAU = Math.PI * 2;

function prey(ctx, r, { active, caught }, { time: t, seed, reduced, tint }) {
  const pulse = reduced ? 1 : (active ? 0.92 + 0.08 * Math.sin(t * 3.1 + seed) : 1);
  const flutter = reduced ? 0 : Math.sin(t * (active ? 9.5 : 0.8) + seed) * (active ? 3.6 : 0.35);
  halo(ctx, r * (active ? 1.9 : 1.65) * pulse,
    active ? tint("accent", 0.24) : caught ? tint("steel", 0.12) : tint("steel", 0.09),
    active ? tint("accent", 0.07) : tint("steel", 0.02));

  // Soft dark center backdrop (no hard rounded box) so the folder icon and project name stand out.
  const haze = ctx.createRadialGradient(0, 0, 4, 0, 0, r * 1.05);
  haze.addColorStop(0, tint("haze", 0.74));
  haze.addColorStop(0.6, tint("haze", 0.34));
  haze.addColorStop(1, tint("haze", 0));
  ctx.fillStyle = haze;
  ctx.beginPath();
  ctx.arc(0, 0, r * 1.05, 0, TAU);
  ctx.fill();

  if (!caught && !active) return;
  // Delicate silk-wrap cocoon strands around a project caught by a bot's web.
  ctx.strokeStyle = active ? tint("accent-text-60", 0.42) : tint("steel", 0.20);
  ctx.lineWidth = 1.15;
  ctx.lineCap = "round";
  const rx = r * 1.24, ry = r * 1.06;
  for (const ang of [-0.36, 0.36]) {
    ctx.beginPath();
    ctx.ellipse(0, 0, rx, ry * 0.72, ang, 0, TAU);
    ctx.stroke();
  }

  // Tiny stylized prey wings on the upper sides (calm when idle, fluttering when worked on).
  const wingStroke = active ? tint("accent-text-60", 0.62) : tint("steel", 0.26);
  const wingFill = active ? tint("accent", 0.14) : tint("steel", 0.05);
  ctx.strokeStyle = wingStroke;
  ctx.fillStyle = wingFill;
  ctx.lineWidth = 1.1;
  for (const dir of [-1, 1]) {
    ctx.beginPath();
    ctx.moveTo(dir * (r * 0.82), -r * 0.38);
    ctx.quadraticCurveTo(
      dir * (r * 1.48), -r * 0.96 - flutter,
      dir * (r * 1.38), -r * 0.14 + flutter * 0.5
    );
    ctx.quadraticCurveTo(
      dir * (r * 1.10), -r * 0.04,
      dir * (r * 0.82), -r * 0.38
    );
    ctx.fill();
    ctx.stroke();
  }
}

export default {
  draw(ctx, node, frame) {
    const { active, expanded } = node, { tint } = frame;
    if (!expanded && node.id !== "project:0") return prey(ctx, node.radius, node, frame);
    // Open, or the place of the workers that belong to no project.
    halo(ctx, expanded ? 140 : node.radius * 1.75, active ? tint("accent", 0.22) : tint("steel", expanded ? 0.10 : 0.09),
      active ? tint("accent", expanded ? 0.06 : 0.07) : tint("steel", 0.02));
  },
};
