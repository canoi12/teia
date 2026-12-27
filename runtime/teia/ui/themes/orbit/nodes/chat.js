// The card of a conversation is drawn here; the page only writes the text on top.
export default {
  bare: true,
  draw(ctx, node, { tint, active }) {
    if (node.expanded) return;
    const w = node.width / 2 - 4, h = node.height / 2 - 1;
    ctx.beginPath();
    ctx.moveTo(-w + 14, -h);
    ctx.lineTo(w, -h);
    ctx.lineTo(w, h - 14);
    ctx.lineTo(w - 14, h);
    ctx.lineTo(-w, h);
    ctx.lineTo(-w, -h + 14);
    ctx.closePath();
    ctx.fillStyle = tint("card", 0.9);
    ctx.fill();
    ctx.strokeStyle = node.selected ? tint("fg", 0.9) : tint("accent", active ? 1 : 0.55);
    ctx.lineWidth = active || node.selected ? 2 : 1.2;
    ctx.stroke();
  },
};
