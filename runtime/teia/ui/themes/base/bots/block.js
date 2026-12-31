// A flat block: no wobble, no gradient, no glow.
export default {
  label: "Block",
  radius: 58,
  draw(ctx, bot, frame) {
    const { active, light, tint } = frame, r = bot.radius, hw = r * 0.92, hh = r * 0.76;
    ctx.beginPath();
    ctx.rect(-hw, -hh, hw * 2, hh * 2);
    ctx.fillStyle = tint("card", 1);
    ctx.fill();
    ctx.lineWidth = active ? 3 : 2;
    ctx.strokeStyle = `hsla(${bot.hue}, 72%, ${light ? 42 : 62}%, ${active ? 0.95 : 0.7})`;
    ctx.stroke();
  },
};
