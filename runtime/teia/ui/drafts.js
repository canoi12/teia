// Messages not sent yet: by window while the page is open, and by place in the browser to survive a reload.
// A place is a conversation, or where a new one would start.
const KEY = "teia.drafts", MAX = 40, WAIT_MS = 300;

const read = () => {
  try { return new Map(JSON.parse(localStorage.getItem(KEY)) || []); } catch { return new Map(); }
};
const left = read(); // of the page before this one: each goes to the first window of its place
const open = new Map(); // window -> { place, text }
const changed = new Set();
let timer;

export function draftOf(key, place) {
  if (!open.has(key) && left.get(place)) open.set(key, { place, text: left.get(place) });
  left.delete(place);
  return open.get(key)?.text || "";
}

export function keepDraft(key, place, text) {
  const before = open.get(key);
  if (before) changed.add(before.place); // a new conversation gets another place when it starts
  open.delete(key); // the last one written is the last of the map
  if (text) open.set(key, { place, text });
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
    if (last) all.set(place, last.text);
  }
  changed.clear();
  try { localStorage.setItem(KEY, JSON.stringify([...all].slice(-MAX))); } catch {} // full: they stay in the page
}
addEventListener("pagehide", save);
document.addEventListener("visibilitychange", () => { if (document.hidden) save(); }); // a phone may end the page without more notice
