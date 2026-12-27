// Messages not sent yet: by window while the page is open, and by place in the browser to survive a reload.
// A place is a conversation, or where a new one would start.
const KEY = "teia.drafts", MAX = 40, WAIT_MS = 300;

const read = () => {
  try { return new Map(JSON.parse(localStorage.getItem(KEY)) || []); } catch { return new Map(); }
};
const left = read(); // of the page before this one: each goes to the first window of its place
const open = new Map(); // window -> { place, text, images }
const changed = new Set();
let timer;

// { text, images }, the images as the ids that teia gave them.
export function draftOf(key, place) {
  const old = left.get(place); // a text alone is kept as such
  if (!open.has(key) && old) open.set(key, { place, ...(typeof old === "string" ? { text: old, images: [] } : old) });
  left.delete(place);
  return open.get(key) || { text: "", images: [] };
}

export function keepDraft(key, place, text, images = draftOf(key, place).images) {
  const before = open.get(key);
  if (before) changed.add(before.place); // a new conversation gets another place when it starts
  open.delete(key); // the last one written is the last of the map
  if (text || images.length) open.set(key, { place, text, images });
  left.delete(place);
  changed.add(place);
  clearTimeout(timer);
  timer = setTimeout(save, WAIT_MS);
}

// Only what this page changed, so that tabs do not undo each other.
function save() {
  clearTimeout(timer);
  if (!changed.size) return;
  const all = read();
  for (const place of changed) {
    const last = [...open.values()].filter(d => d.place === place).pop();
    all.delete(place);
    if (last) all.set(place, last.images.length ? { text: last.text, images: last.images } : last.text);
  }
  changed.clear();
  try { localStorage.setItem(KEY, JSON.stringify([...all].slice(-MAX))); } catch {} // full: they stay in the page
}
addEventListener("pagehide", save);
document.addEventListener("visibilitychange", () => { if (document.hidden) save(); }); // a phone may end the page without more notice
