// The parts of the canvas that a theme draws: one file each, of the active theme or, when it lacks
// one or that one fails, of the default theme. docs/WEB_UI.md describes what each file exports.
const SAFE = new URL(import.meta.url).pathname.startsWith("/safe/");
const TIMEOUT = 8000;

const parts = new Map(); // name, such as "nodes/task" -> { name, def, urls, original, error }
const failed = new Map(); // url -> why. A changed file needs a reload: the browser keeps its modules
const listeners = new Set();
const changed = () => { for (const fn of listeners) fn(); };

const functions = { bots: ["draw"], nodes: ["draw", "over"], links: ["curve", "wave", "draw"], background: ["draw"], scene: ["create"] };

const between = (v, min, max) => Number.isFinite(v) ? Math.min(max, Math.max(min, v)) : undefined;

async function read(url, name) {
  let timer;
  const late = new Promise((_, no) => { timer = setTimeout(() => no(new Error("it took too long to load")), TIMEOUT); });
  const def = (await Promise.race([import(url), late]).finally(() => clearTimeout(timer))).default;
  const known = functions[name.split("/")[0]];
  if (!def || !known.some(k => typeof def[k] === "function")) throw new Error("it must export default { " + known.map(k => k + "() { ... }").join(", or ") + " }");
  const out = { bare: !!def.bare, radius: between(def.radius, 20, 120), width: between(def.width, 40, 400), height: between(def.height, 20, 300) };
  if (typeof def.label === "string" && def.label) out.label = def.label;
  for (const k of known) if (typeof def[k] === "function") out[k] = def[k].bind(def);
  return out;
}

// The first file that works.
async function resolve(name, urls) {
  let error = null;
  for (const url of urls) {
    if (!failed.has(url)) {
      try {
        return { name, urls, url, def: await read(url, name), error };
      } catch (e) {
        console.error(`teia: ${url} was not loaded:`, e);
        failed.set(url, String(e && e.message || e));
      }
    }
    error = error || { url, message: failed.get(url) };
  }
  return { name, urls, url: null, def: null, error };
}

// files: name -> the themes that have it, the active one first. shipped: the scenes of the chain that
// teia also ships, so a broken override gives way to the copy they ship.
export async function loadParts(files, shipped = []) {
  const next = await Promise.all(Object.entries(files || {}).map(([name, themes]) => {
    const urls = themes.map(t => `./themes/${t}/${name}.js`);
    if (!SAFE) for (const t of shipped) if (themes.includes(t)) urls.push(`/safe/themes/${t}/${name}.js`); // as shipped
    const old = parts.get(name);
    return old && old.urls.join() === urls.join() ? old : resolve(name, urls);
  }));
  parts.clear();
  for (const p of next) parts.set(p.name, p);
}

export const part = name => { const p = parts.get(name); return p && p.def; };
export const partsOf = dir => [...parts.values()].filter(p => p.name.startsWith(dir));
export const brokenParts = () => [...parts.values()].filter(p => p.error);

// A file that fails while drawing gives way to the next one, until the page reloads.
export function dropPart(name, def, error) {
  const p = parts.get(name);
  if (!p || p.def !== def) return;
  console.error(`teia: ${p.url} failed and was turned off:`, error);
  failed.set(p.url, String(error && error.message || error));
  parts.set(name, { ...p, def: null, error: p.error || { url: p.url, message: failed.get(p.url) } });
  changed();
  resolve(name, p.urls).then(r => { if (parts.get(name) && parts.get(name).urls === p.urls) { parts.set(name, r); changed(); } });
}

export function onParts(fn) {
  listeners.add(fn);
  return () => { listeners.delete(fn); };
}
