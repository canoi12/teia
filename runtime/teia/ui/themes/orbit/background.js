// Stars at three depths: those behind move less when the canvas is dragged.
const LAYERS = [[0.25, 90, 0.9], [0.5, 150, 1.3], [0.8, 260, 1.9]]; // speed, distance, size

const random = (x, y, n) => {
  const v = Math.sin(x * 127.1 + y * 311.7 + n * 74.7) * 43758.5453;
  return v - Math.floor(v);
};

export default {
  draw(ctx, view, { time, reduced, zoom, tint }) {
    ctx.translate(view.x, view.y);
    ctx.scale(1 / zoom, 1 / zoom); // from here on, in pixels of the screen
    const width = view.width * zoom, height = view.height * zoom;
    for (const [speed, gap, size] of LAYERS) {
      const ox = view.x * zoom * speed, oy = view.y * zoom * speed;
      for (let i = Math.floor(ox / gap); i * gap < ox + width; i++) {
        for (let j = Math.floor(oy / gap); j * gap < oy + height; j++) {
          const glow = reduced ? 0.6 : 0.6 + 0.4 * Math.sin(time * 1.3 + random(i, j, 3) * 6.28);
          ctx.fillStyle = tint("fg", glow * (0.25 + 0.5 * random(i, j, 4)));
          ctx.beginPath();
          ctx.arc((i + random(i, j, 1)) * gap - ox, (j + random(i, j, 2)) * gap - oy, size * (0.5 + 0.5 * random(i, j, 5)), 0, 6.283);
          ctx.fill();
        }
      }
    }
  },
};
