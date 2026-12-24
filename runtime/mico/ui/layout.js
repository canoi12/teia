// Where everything goes on the canvas. Pure: data and saved positions in, nodes out.
//
// A project holds conversations (and "scripts": tasks that no conversation started); a conversation
// holds tasks. Saved positions are relative to the parent, so moving a parent moves what it holds.
// What was never moved flows: conversations under each other, projects under each other.
const PAD = 24, HEAD = 46, BAR = 44, GAP = 32;
const TASK = { w: 220, h: 96, gap: 16 };
export const CHAT = { w: 440, h: 540, minW: 320, minH: 260, max: 1600 };
const RECENT = 12;

export function layout({ projects, tasks, chats, saved, all }) {
  const nodes = [], links = [];
  const place = key => saved[key] || {};
  const pinned = key => place(key).x !== undefined;
  const windows = new Map(), byOwner = new Map();
  for (const key of Object.keys(saved)) {
    const chat = chats[key];
    if (!saved[key].open || !chat) continue;
    if (!windows.has(chat.project)) windows.set(chat.project, []);
    windows.get(chat.project).push(key);
  }
  for (const t of tasks) {
    const key = t.chat_id ? "chat:" + t.chat_id : "scripts:" + (t.project || 0);
    if (!byOwner.has(key)) byOwner.set(key, []);
    byOwner.get(key).push(t);
  }
  const list = [...projects].sort((a, b) => a.id - b.id);
  if (byOwner.has("scripts:0")) list.push({ id: 0, path: "" });

  let flow = 0;
  const visible = list.filter(p => !place("project:" + p.id).hidden);
  // First the projects with a position, so the others go below them.
  for (const p of [...visible.filter(p => pinned("project:" + p.id)), ...visible.filter(p => !pinned("project:" + p.id))]) {
    const key = "project:" + p.id, own = place(key), inside = [];
    const keys = (windows.get(p.id) || []).sort((a, b) => (saved[a].at || 0) - (saved[b].at || 0));
    if (byOwner.has("scripts:" + p.id)) keys.push("scripts:" + p.id);
    let y = 0;
    if (!own.min) for (const k of [...keys.filter(pinned), ...keys.filter(k => !pinned(k))]) {
      const s = place(k), scripts = k.startsWith("scripts:"), min = scripts ? s.min !== false : !!s.min;
      const mine = byOwner.get(k) || [];
      const w = {
        key: k, kind: scripts ? "scripts" : "chat", project: p.id, min, tasks: mine,
        x: pinned(k) ? s.x : 0, y: pinned(k) ? s.y : y,
        w: scripts ? 260 : s.w || CHAT.w, h: min || scripts ? BAR : s.h || CHAT.h,
      };
      inside.push(w);
      let bottom = w.y + w.h;
      if (!min) {
        const older = all[k] ? 0 : Math.max(0, mine.length - RECENT);
        const cards = [...older || all[k] ? [{ more: older }] : [], ...mine.slice(older)];
        const rows = Math.max(1, Math.floor((w.h + TASK.gap) / (TASK.h + TASK.gap))), sessions = new Map();
        cards.forEach((task, i) => {
          const tk = task.more === undefined ? "task:" + task.id : "more:" + k, t = place(tk);
          const rx = t.x ?? w.w + 60 + Math.floor(i / rows) * (TASK.w + 30), ry = t.y ?? (i % rows) * (TASK.h + TASK.gap);
          const n = { key: tk, kind: task.more === undefined ? "task" : "more", project: p.id, owner: k, task, rx, ry,
            x: w.x + rx, y: w.y + ry, w: TASK.w, h: TASK.h };
          inside.push(n);
          bottom = Math.max(bottom, n.y + n.h);
          if (n.kind === "more") return;
          const session = task.session_id && task.agent + "\n" + task.session_id, previous = session && sessions.get(session);
          links.push({ a: w, b: n });
          if (previous) links.push({ a: previous, b: n, cls: "session" });
          if (session) sessions.set(session, n);
        });
      }
      y = Math.max(y, bottom + GAP);
    }
    const left = Math.min(0, ...inside.map(n => n.x)), top = Math.min(0, ...inside.map(n => n.y));
    const right = Math.max(own.min ? 300 : 480, ...inside.map(n => n.x + n.w)), bottom = Math.max(own.min ? -PAD : 60, ...inside.map(n => n.y + n.h));
    const rx = own.x ?? 0, ry = own.y ?? flow + HEAD + PAD - top;
    nodes.push({ key, kind: "project", path: p.path, id: p.id, min: !!own.min, empty: !keys.length, rx, ry,
      x: rx + left - PAD, y: ry + top - PAD - HEAD, w: right - left + 2 * PAD, h: bottom - top + 2 * PAD + HEAD });
    flow = Math.max(flow, ry + bottom + PAD + 48);
    for (const n of inside) {
      if (n.rx === undefined) { n.rx = n.x; n.ry = n.y; }
      n.x += rx; n.y += ry;
      nodes.push(n);
    }
  }
  return { nodes, links };
}

// Moving one thing out of the flow must not make its neighbours jump: they stay where they are.
export function pinNeighbours(node, nodes, saved) {
  const group = n => n.kind === "project" ? "" : n.kind === "task" ? "task " + n.owner : "in " + n.project;
  const out = {};
  if (node.kind === "task" || node.kind === "more") return out; // tasks have fixed slots
  for (const n of nodes) {
    if (n !== node && !["task", "more"].includes(n.kind) && group(n) === group(node) && (saved[n.key] || {}).x === undefined) {
      out[n.key] = { x: n.rx, y: n.ry };
    }
  }
  return out;
}

export function bounds(nodes) {
  if (!nodes.length) return { x: 0, y: 0, w: 1, h: 1 };
  const x = Math.min(...nodes.map(n => n.x)), y = Math.min(...nodes.map(n => n.y));
  return { x, y, w: Math.max(...nodes.map(n => n.x + n.w)) - x, h: Math.max(...nodes.map(n => n.y + n.h)) - y };
}
