// The looks a bot can have on the canvas: the files of bots/ in the default theme and in the active one.
import { dropPart, part, partsOf } from "./parts.js";
import { currentTheme } from "./theme.js";

const FALLBACK = "block", RADIUS = 58, MIN_RADIUS = 30;

// What is drawn when even the default look is missing or broken.
const PLAIN = {
  id: "", label: "Plain", radius: RADIUS,
  draw(ctx, bot, { active, light }) {
    ctx.beginPath();
    ctx.arc(0, 0, bot.radius, 0, Math.PI * 2);
    ctx.fillStyle = `hsl(${bot.hue}, 40%, ${light ? 90 : 16}%)`;
    ctx.fill();
    ctx.lineWidth = active ? 2.5 : 1.5;
    ctx.strokeStyle = `hsl(${bot.hue}, 70%, 58%)`;
    ctx.stroke();
  },
};

const looks = new WeakMap(); // the same object for the same file, so previews are not drawn again
function look(id, def) {
  if (!looks.has(def)) looks.set(def, { id, def, label: def.label || id, radius: Math.max(MIN_RADIUS, def.radius || RADIUS), draw: def.draw });
  return looks.get(def);
}
const find = id => { const def = part("bots/" + id); return def && look(id, def); };

export const defaultBotStyle = () => currentTheme().bot || FALLBACK;

// The look to draw for the style of a bot: its own, the default one, or a plain circle.
export const botStyle = id => id && find(id) || find(defaultBotStyle()) || find(FALLBACK) || PLAIN;

export const dropBotStyle = (style, error) => dropPart("bots/" + style.id, style.def, error);

// The list for the panel, the default first.
export function botStyles() {
  const first = defaultBotStyle();
  return partsOf("bots/").map(({ name, def, error }) => {
    const id = name.slice(5);
    return { id, look: def ? look(id, def) : PLAIN, label: def && def.label || id, error: error && error.message };
  }).sort((a, b) => (b.id === first) - (a.id === first) || a.label.localeCompare(b.label));
}
