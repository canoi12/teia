// Dragging with a mouse, a pen or a finger, and zooming with two fingers.

let current = null; // ends the drag under way; two fingers take its place

// Follows the pointer of a pointerdown until it is released. move(event, dx, dy) gets how far it went, and
// end(cancelled, event) is called once. body is a class for the whole page meanwhile. Returns what cancels it.
export function drag(e, { move, end, body = "dragging" }) {
  const id = e.pointerId, x = e.clientX, y = e.clientY;
  let over = false;
  const onMove = ev => { if (ev.pointerId === id) move(ev, ev.clientX - x, ev.clientY - y); };
  const finish = (cancelled, ev) => {
    if (over) return;
    over = true;
    if (current === cancel) current = null;
    removeEventListener("pointermove", onMove);
    removeEventListener("pointerup", onEnd);
    removeEventListener("pointercancel", onEnd);
    if (body) document.body.classList.remove(body);
    if (end) end(cancelled, ev);
  };
  const onEnd = ev => { if (ev.pointerId === id) finish(ev.type !== "pointerup", ev); };
  const cancel = () => finish(true);
  addEventListener("pointermove", onMove);
  addEventListener("pointerup", onEnd);
  addEventListener("pointercancel", onEnd);
  if (body) document.body.classList.add(body);
  current = cancel;
  return cancel;
}

// Two fingers on el: zoom(factor, x, y, dx, dy), with where their middle was in el and how far it went.
// Returns what stops listening.
export function pinch(el, zoom) {
  const at = new Map();
  let last = null;
  const measure = () => {
    if (at.size < 2) return null;
    const [a, b] = at.values(), r = el.getBoundingClientRect();
    return { d: Math.max(10, Math.hypot(a.x - b.x, a.y - b.y)), x: (a.x + b.x) / 2 - r.left, y: (a.y + b.y) / 2 - r.top };
  };
  const down = e => {
    if (e.pointerType !== "touch") return;
    at.set(e.pointerId, { x: e.clientX, y: e.clientY });
    last = measure();
    if (!last) return;
    e.stopPropagation(); // the second finger drags nothing
    if (current) current();
  };
  const move = e => {
    if (!at.has(e.pointerId)) return;
    at.set(e.pointerId, { x: e.clientX, y: e.clientY });
    const now = measure();
    if (now) zoom(now.d / last.d, last.x, last.y, now.x - last.x, now.y - last.y);
    last = now;
  };
  const up = e => { if (at.delete(e.pointerId)) last = measure(); };
  el.addEventListener("pointerdown", down, true);
  addEventListener("pointermove", move);
  addEventListener("pointerup", up);
  addEventListener("pointercancel", up);
  return () => {
    el.removeEventListener("pointerdown", down, true);
    removeEventListener("pointermove", move);
    removeEventListener("pointerup", up);
    removeEventListener("pointercancel", up);
  };
}

// After a tap that opens something under the finger, whose click would land on what just opened.
export function swallowClick() {
  const stop = e => { e.stopPropagation(); e.preventDefault(); };
  addEventListener("click", stop, { capture: true, once: true });
  setTimeout(() => removeEventListener("click", stop, true), 350);
}
