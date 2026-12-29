// The back button of a phone closes what lies over the page, one layer at a time.
// While any layer is open the page keeps one entry of its own in the history, so back has somewhere to go
// instead of leaving the app.
import { useEffect, useRef } from "./vendor/preact.js";

const layers = [];   // open layers, the last one on top: { close }
let sentinel = false; // the page holds one history entry over the one it was opened at
let dropping = false; // we are taking that entry out of the history

// No URL is given: the address must not change, since a new hash reloads the page (api.js).
function protect() {
  if (sentinel || typeof history.pushState !== "function") return;
  history.pushState({ teiaBack: true }, "");
  sentinel = true;
}

// The last layer left: its entry goes away, so the address stays the one of the page and the next back leaves the app.
function drop() {
  if (!sentinel || dropping) return;
  dropping = true;
  history.back();
}

addEventListener("popstate", () => {
  if (dropping) { // the entry we took out: back is where the page was
    dropping = false;
    sentinel = false;
    if (layers.length) protect(); // one opened meanwhile
    return;
  }
  if (!sentinel) return; // nothing lay over the page: the browser leaves the app, as before
  sentinel = false;
  // The layer is not popped here: the cleanup of its effect does it, and finds no entry left to drop.
  const top = layers[layers.length - 1];
  if (!top) { protect(); return; }
  // close() says whether the layer is still open (a window that went back to the one before it).
  if (top.close() || layers.length > 1) protect();
});

// active: the layer is open. close: what closes it; it returns true when the layer stays open.
export function useBack(active, close) {
  const ref = useRef(close);
  ref.current = close;
  useEffect(() => {
    if (!active) return;
    const layer = { close: () => !!ref.current() };
    layers.push(layer);
    protect();
    return () => {
      const i = layers.indexOf(layer);
      if (i >= 0) layers.splice(i, 1);
      if (!layers.length) drop();
    };
  }, [!!active]);
}
