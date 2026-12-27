// A round web of silk that floats in the air, and stretches when the bot is dragged.
const TAU = Math.PI * 2;

export default {
  label: "Web",
  radius: 58,
  draw(ctx, bot, frame) {
    const { time: t, seed, active, reduced, motion: { x: jx, y: jy } } = frame;
    const r = bot.radius, hue = bot.hue, light = frame.light, tint = frame.tint;
    const spokes = 10;
    const maxR = r * 1.56;
    const ringFracs = [0.24, 0.44, 0.64, 0.83, 0.98];
    const spd = reduced ? 0 : Math.min(26, Math.hypot(jx, jy));
    const stretch = spd > 0.15 ? Math.min(0.28, spd * 0.014) : 0;
    const ang = stretch > 0 ? Math.atan2(jy, jx) : 0, ux = Math.cos(ang), uy = Math.sin(ang);
    const scaleAlong = 1 + stretch, scalePerp = 1 / (1 + stretch * 0.65);
    const amp = reduced ? 2.0 : (active ? 6.2 : 1.5), time = reduced ? 0 : t * (active ? 1 : 0.45);
    const lagX = reduced ? 0 : Math.max(-14, Math.min(14, -jx * 0.35));
    const lagY = reduced ? 0 : Math.max(-14, Math.min(14, -jy * 0.35));
    const baseRot = seed * 0.35;

    // Apply gelatinous squash-and-stretch + organic wave to a point at radial fraction f.
    const warp = (a, f) => {
      const w = 0.48 * Math.sin(2 * a + time * 1.17 + seed)
        + 0.32 * Math.sin(3 * a - time * 0.83 + seed * 2)
        + 0.20 * Math.sin(5 * a + time * 1.51 + seed * 0.5);
      const ri = (maxR + amp * w) * f;
      // The silk swings around its center, each ring a little after the one inside.
      const at = a + (reduced ? 0 : f * (0.06 * Math.sin(time * 0.7 - f * 2.4 + seed) + 0.035 * Math.sin(time * 1.1 + a * 2 - f * 3)));
      const px0 = Math.cos(at) * ri, py0 = Math.sin(at) * ri;
      let dx = px0, dy = py0;
      if (stretch > 0) {
        const along = px0 * ux + py0 * uy, perp = -px0 * uy + py0 * ux;
        dx = along * scaleAlong * ux - perp * scalePerp * uy;
        dy = along * scaleAlong * uy + perp * scalePerp * ux;
      }
      return { x: dx + lagX * f * f, y: dy + lagY * f * f };
    };

    const tips = new Array(spokes);
    for (let i = 0; i < spokes; i++) {
      const a = baseRot + (i / spokes) * TAU;
      tips[i] = { a, pt: warp(a, 1) };
    }

    ctx.save();
    ctx.lineCap = "round";

    // Soft dark backdrop behind the hub so the icon, name and model pop clearly over silk threads.
    const haze = ctx.createRadialGradient(0, 0, 6, 0, 0, r * 0.94);
    haze.addColorStop(0, tint("haze", 0.8));
    haze.addColorStop(0.55, tint("haze", 0.44));
    haze.addColorStop(1, tint("haze", 0));
    ctx.fillStyle = haze;
    ctx.beginPath();
    ctx.arc(0, 0, r * 0.94, 0, TAU);
    ctx.fill();

    // Radial silk spokes from center to outer tips.
    ctx.strokeStyle = `hsla(${hue}, 74%, ${light ? 40 : 64}%, ${active ? 0.62 : 0.40})`;
    ctx.lineWidth = active ? 1.45 : 1.15;
    ctx.beginPath();
    for (let i = 0; i < spokes; i++) {
      const mid = warp(tips[i].a, 0.52);
      ctx.moveTo(0, 0);
      ctx.quadraticCurveTo(mid.x, mid.y, tips[i].pt.x, tips[i].pt.y);
    }
    ctx.stroke();

    // Concentric scalloped silk rings with organic elasticity.
    for (let ri = 0; ri < ringFracs.length; ri++) {
      const f = ringFracs[ri];
      const pts = tips.map(sp => warp(sp.a, f));
      const alpha = (active ? 0.58 : 0.36) - Math.abs(ri - 2) * 0.04;
      ctx.strokeStyle = `hsla(${hue}, 78%, ${light ? 42 : 68}%, ${Math.max(0.16, alpha).toFixed(3)})`;
      ctx.lineWidth = ri === ringFracs.length - 1 ? 1.05 : 1.25;
      ctx.beginPath();
      for (let i = 0; i < spokes; i++) {
        const p1 = pts[i], p2 = pts[(i + 1) % spokes];
        const mx = (p1.x + p2.x) * 0.43;
        const my = (p1.y + p2.y) * 0.43;
        if (i === 0) ctx.moveTo(p1.x, p1.y);
        ctx.quadraticCurveTo(mx, my, p2.x, p2.y);
      }
      ctx.closePath();
      ctx.stroke();
    }

    // Shimmering dewdrops at outer spoke tips.
    for (let i = 0; i < spokes; i++) {
      const p = tips[i].pt;
      const shimmer = 0.5 + 0.5 * Math.sin(t * (active ? 3.2 : 0.7) + seed + i * 1.7);
      const pulse = reduced ? 0.72 : (active ? 0.45 + 0.55 * shimmer : 0.72 + 0.22 * shimmer);
      ctx.fillStyle = `hsla(${hue}, 90%, ${light ? 38 : 78}%, ${(pulse * (active ? 0.90 : 0.52)).toFixed(3)})`;
      ctx.beginPath();
      ctx.arc(p.x, p.y, active ? 2.2 : 1.7, 0, TAU);
      ctx.fill();
    }
    ctx.restore();
  },
};
