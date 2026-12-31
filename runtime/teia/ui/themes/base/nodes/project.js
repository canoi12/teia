// A plain folder: a small tab on the top-left and a flat body. Nothing flutters or wraps it.
export default {
  bare: true,
  radius: 44,
  draw(ctx, node, { tint }) {
    if (node.expanded || node.id === "project:0") return; // open, or the placeholder of the projects-less workers
    const r = node.radius, w = r * 1.8, h = r * 1.45, tab = w * 0.42, tabH = r * 0.3;
    const l = -w / 2, t = -h / 2 + tabH / 2, b = h / 2;
    ctx.beginPath();
    ctx.moveTo(l, t);
    ctx.lineTo(l, t - tabH);
    ctx.lineTo(l + tab, t - tabH);
    ctx.lineTo(l + tab + r * 0.12, t);
    ctx.lineTo(l + w, t);
    ctx.lineTo(l + w, b);
    ctx.lineTo(l, b);
    ctx.closePath();
    ctx.fillStyle = tint("card");
    ctx.fill();
    ctx.lineWidth = 2;
    ctx.strokeStyle = tint(node.active || node.selected ? "accent" : "line");
    ctx.stroke();
    if (node.caught) { // a bot reaches this project: a flat accent mark, not a cocoon
      ctx.fillStyle = tint("accent");
      ctx.fillRect(l + w * 0.72, t + r * 0.3, r * 0.18, r * 0.18);
    }
  },
};
