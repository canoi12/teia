// The looks a bot can have on the canvas. Each one is a file of themes/teia/bots/, shipped or added
// by the user; docs/WEB_UI.md describes what such a file exports.
import { useState, useEffect } from "./vendor/preact.js";
import { api } from "./api.js";

const DIR = "themes/teia/bots/", DEFAULT = "web";
const SAFE = new URL(import.meta.url).pathname.startsWith("/safe/");
const RADIUS = 58, MIN_RADIUS = 30, MAX_RADIUS = 120;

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

// Nothing but the label for the instant it takes to load them.
const BLANK = { ...PLAIN, draw() {} };

const styles = new Map(); // id -> { id, label, radius, draw, error?, original? }
const listeners = new Set();
const changed = () => { for (const fn of listeners) fn(); };

async function read(base, id) {
  const def = (await import(base + DIR + id + ".js")).default;
  if (!def || typeof def.draw !== "function") throw new Error("it must export default { draw(ctx, bot, frame) { ... } }");
  const radius = Number.isFinite(def.radius) ? Math.min(MAX_RADIUS, Math.max(MIN_RADIUS, def.radius)) : RADIUS;
  return { id, label: typeof def.label === "string" && def.label ? def.label : id, radius, draw: def.draw.bind(def) };
}

// What stands in for a look that failed: the shipped file, when it was a change of one, or a circle.
async function standIn(id, error) {
  const original = SAFE ? null : await read("/safe/", id).catch(() => null);
  return { ...(original || { ...PLAIN, id, label: id }), error: String(error && error.message || error), original: !!original };
}

const load = id => read("./", id).catch(e => {
  console.error(`teia: the canvas style "${id}" was not loaded:`, e);
  return standIn(id, e);
});

// Loads the looks that are not loaded yet, so a new file shows up without reloading the page.
// A changed file needs a reload: the browser keeps the modules it already has.
let loading = null, ready = false;
export function loadBotStyles() {
  loading = loading || (async () => {
    try {
      const { styles: ids } = await api("/api/bot-styles" + (SAFE ? "?safe=1" : ""));
      const fresh = await Promise.all(ids.filter(id => !styles.has(id)).map(load));
      for (const s of fresh) styles.set(s.id, s);
      let gone = false;
      for (const id of [...styles.keys()]) if (!ids.includes(id)) { styles.delete(id); gone = true; }
      if (fresh.length || gone) changed();
    } catch (e) {
      console.error("teia: the canvas styles were not loaded:", e);
    } finally {
      loading = null;
      if (!ready) { ready = true; changed(); }
    }
  })();
  return loading;
}

const usable = s => s && (!s.error || s.original);

// The look to draw for the style of a bot: its own, the default one, or a plain circle.
export function botStyle(id) {
  if (!ready) return BLANK;
  const own = styles.get(id || DEFAULT);
  if (usable(own)) return own;
  const def = styles.get(DEFAULT);
  return usable(def) ? def : PLAIN;
}

// A look that fails while drawing is replaced until the page reloads.
export function dropBotStyle(id, error) {
  const s = styles.get(id);
  if (!s) return;
  console.error(`teia: the canvas style "${id}" failed and was turned off:`, error);
  styles.set(id, { ...s, ...PLAIN, id, label: s.label, error: String(error && error.message || error), original: false });
  changed();
  if (!s.error) standIn(id, error).then(next => { styles.set(id, { ...next, label: s.label }); changed(); });
}

// The list for the panel, the default first. Looks for new files when the component appears.
export function useBotStyles() {
  const [, tick] = useState(0);
  useEffect(() => {
    const fn = () => tick(n => n + 1);
    listeners.add(fn);
    loadBotStyles();
    return () => { listeners.delete(fn); };
  }, []);
  return [...styles.values()].sort((a, b) => (b.id === DEFAULT) - (a.id === DEFAULT) || a.label.localeCompare(b.label));
}

export { DEFAULT as DEFAULT_BOT_STYLE };
