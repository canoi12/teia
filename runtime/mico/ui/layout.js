// Where everything goes on the canvas. Pure: data and saved positions in, nodes out.
//
// Boards, which are bots and projects, hold conversations (and "scripts": tasks that no conversation
// started); a conversation holds tasks. A line goes from each bot to the projects it can use. Saved positions are relative to the parent, so moving a parent moves what it holds.
// What was never moved flows: conversations under each other in their board, bots in a
// column and projects in another to its right.
const PAD = 24, BAR = 44, GAP = 32;
export const HEAD = 58;
const WT = { w: 260, h: 68, gap: 22 };
const ARTIFACT = { w: 220, h: 48, gap: 10 };
const TASK = { w: 260, h: 116, gap: 18 };
export const CHAT = { w: 460, h: 560, minW: 340, minH: 280, max: 1600 };
export const PLAN = { w: 460, h: 520, minW: 320, minH: 240, max: 1400 };
export const DOC = { w: 460, h: 480, minW: 320, minH: 240, max: 1400 };
const RECENT = 12;

export function layout({ bots, projects, tasks, chats, plans = {}, docs = {}, saved, all }) {
  const nodes = [], links = [];
  const place = key => saved[key] || {};
  const pinned = key => place(key).x !== undefined;
  const windows = new Map(), byOwner = new Map();
  for (const key of Object.keys(saved)) {
    const item = chats[key] || plans[key] || docs[key];
    if (!saved[key].open || !item) continue;
    if (!windows.has(item.board)) windows.set(item.board, []);
    windows.get(item.board).push(key);
  }
  for (const t of tasks) {
    const key = t.chat_id ? "chat:" + t.chat_id : "scripts:" + (t.project || 0);
    if (!byOwner.has(key)) byOwner.set(key, []);
    byOwner.get(key).push(t);
  }
  const byId = (a, b) => a.id - b.id;
  const list = [...projects].sort(byId);
  if (byOwner.has("scripts:0")) list.push({ id: 0, path: "" });

  const layoutItems = (keys, boardKey, containerKey, tasksOf, originX = 0, originY = 0) => {
    const out = [];
    let y = originY;
    for (const k of [...keys.filter(pinned), ...keys.filter(k => !pinned(k))]) {
      const s = place(k), scripts = k.startsWith("scripts:"), isPlan = k.startsWith("plan:"), isDoc = k.startsWith("doc:");
      const isFloatingDoc = isPlan || isDoc;
      const min = scripts ? s.min !== false : !!s.min;
      const mine = isFloatingDoc ? [] : tasksOf(k);
      const def = isPlan ? PLAN : isDoc ? DOC : CHAT;
      const w = {
        key: k, kind: scripts ? "scripts" : isPlan ? "plan" : isDoc ? "doc" : "chat", board: boardKey, container: containerKey, min, tasks: mine,
        x: pinned(k) ? s.x : originX, y: pinned(k) ? s.y : y,
        w: scripts ? 260 : s.w || def.w,
        h: min || scripts ? BAR : s.h || def.h,
      };
      out.push(w);
      let bottom = w.y + w.h;
      if (!min && !isFloatingDoc) {
        const older = all[k] ? 0 : Math.max(0, mine.length - RECENT);
        const cards = [...older || all[k] ? [{ more: older }] : [], ...mine.slice(older)];
        const rows = Math.max(1, Math.floor((w.h + TASK.gap) / (TASK.h + TASK.gap))), sessions = new Map();
        cards.forEach((task, i) => {
          const tk = task.more === undefined ? "task:" + task.id : "more:" + k, t = place(tk);
          const rx = t.x ?? w.w + 60 + Math.floor(i / rows) * (TASK.w + 30), ry = t.y ?? (i % rows) * (TASK.h + TASK.gap);
          const n = { key: tk, kind: task.more === undefined ? "task" : "more", board: boardKey, container: containerKey,
            owner: k, task, rx, ry, x: w.x + rx, y: w.y + ry, w: TASK.w, h: TASK.h };
          out.push(n);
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
    return out;
  };

  const boards = new Map();
  let flow = 0, column = 0, widest = 0;
  const add = (kind, p) => {
    const key = kind + ":" + p.id, own = place(key), inside = [];
    const keys = (windows.get(key) || []).sort((a, b) => (saved[a].at || 0) - (saved[b].at || 0));
    const worktrees = kind === "project" ? (p.worktrees || []) : [];
    const hasWorktrees = !own.min && worktrees.length > 0;
    if (hasWorktrees) {
      let mainIdx = worktrees.findIndex(w => w.main);
      if (mainIdx < 0) mainIdx = 0;
      const wtKeys = worktrees.map(() => []);
      for (const k of keys) {
        const cwd = chats[k] && chats[k].cwd;
        let wi = cwd ? worktrees.findIndex(wt => wt.path === cwd) : -1;
        if (wi < 0) wi = mainIdx;
        wtKeys[wi].push(k);
      }
      const wtScripts = worktrees.map(() => []);
      for (const t of byOwner.get("scripts:" + p.id) || []) {
        let wi = t.cwd ? worktrees.findIndex(wt => wt.path === t.cwd) : -1;
        if (wi < 0) wi = mainIdx;
        wtScripts[wi].push(t);
      }
      for (let wi = 0; wi < worktrees.length; wi++) {
        if (wtScripts[wi].length) wtKeys[wi].push(wi === mainIdx ? "scripts:" + p.id : "scripts:" + p.id + "-" + wi);
      }
      const wtList = worktrees.map((wt, wi) => ({ wt, wi, key: "wt:" + p.id + "-" + wi }));
      let y = 0;
      for (const entry of [...wtList.filter(e => pinned(e.key)), ...wtList.filter(e => !pinned(e.key))]) {
        const { wt, wi, key: wtKey } = entry, ws = place(wtKey);
        const wtNode = {
          key: wtKey, kind: "wt", board: key, projectId: p.id, wt, path: wt.path,
          x: pinned(wtKey) ? ws.x : 0, y: pinned(wtKey) ? ws.y : y, w: WT.w, h: WT.h,
        };
        const cKeys = wtKeys[wi];
        const wtInside = layoutItems(cKeys, key, undefined, k =>
          k.startsWith("scripts:") ? wtScripts[wi] : (byOwner.get(k) || []),
          wtNode.x + WT.w + 64, wtNode.y);
        for (const n of wtInside) {
          if (n.kind === "chat" || n.kind === "scripts") links.push({ a: wtNode, b: n, cls: "wt-link" });
        }
        const groupBottom = wtInside.length ? Math.max(...wtInside.map(n => n.y + n.h)) : wtNode.y + WT.h;
        y = Math.max(y, Math.max(wtNode.y + WT.h, groupBottom) + (cKeys.length ? GAP : WT.gap));
        inside.push(wtNode, ...wtInside);
      }
    } else if (kind === "bot") {
      if (!own.min) {
        const artifacts = [
          { key: "art:" + p.id + "-soul", artKind: "soul", botId: p.id, targetKey: "doc:" + p.id + "-soul", label: "soul.md", filled: !!p.has_soul },
          { key: "art:" + p.id + "-memory", artKind: "memory", botId: p.id, targetKey: "doc:" + p.id + "-memory", label: "memory.md", filled: !!p.has_memory },
          ...(p.plans || []).map(pl => ({
            key: "art:" + p.id + "-plan-" + pl.slug,
            artKind: "plan",
            botId: p.id,
            slug: pl.slug,
            targetKey: "plan:" + p.id + "-" + pl.slug,
            label: pl.title || pl.slug,
            filled: true,
          })),
        ];
        const artNodes = new Map();
        let ay = 0;
        for (const art of artifacts) {
          const n = {
            key: art.key, kind: "artifact", board: key,
            botId: art.botId, artKind: art.artKind, slug: art.slug,
            label: art.label, filled: art.filled,
            isOpen: !!(saved[art.targetKey] && saved[art.targetKey].open),
            x: 0, y: ay, w: ARTIFACT.w, h: ARTIFACT.h,
          };
          inside.push(n);
          artNodes.set(art.targetKey, n);
          ay += ARTIFACT.h + ARTIFACT.gap;
        }
        const botInside = layoutItems(keys, key, undefined, k => byOwner.get(k) || [], ARTIFACT.w + 48, 0);
        for (const n of botInside) {
          if ((n.kind === "doc" || n.kind === "plan") && artNodes.has(n.key)) {
            links.push({ a: artNodes.get(n.key), b: n, cls: "art-link" });
          }
        }
        inside.push(...botInside);
      }
    } else {
      if (kind === "project" && byOwner.has("scripts:" + p.id)) keys.push("scripts:" + p.id);
      if (!own.min) inside.push(...layoutItems(keys, key, undefined, k => byOwner.get(k) || []));
    }
    const left = Math.min(0, ...inside.map(n => n.x)), top = Math.min(0, ...inside.map(n => n.y));
    const right = Math.max(own.min ? 300 : (kind === "bot" ? 520 : 480), ...inside.map(n => n.x + n.w));
    const bottom = Math.max(own.min ? -PAD : (kind === "bot" ? 130 : 60), ...inside.map(n => n.y + n.h));
    // Not from left and top: pulling something out of a board must not push the rest.
    const rx = own.x ?? column, ry = own.y ?? flow + HEAD + PAD;
    const board = { key, kind, id: p.id, path: p.path, name: p.name, model: p.model, projectsCount: (p.projects || []).length,
      worktrees, worktreesCount: worktrees.length, min: !!own.min, empty: !hasWorktrees && !keys.length, rx, ry,
      x: rx + left - PAD, y: ry + top - PAD - HEAD, w: right - left + 2 * PAD, h: bottom - top + 2 * PAD + HEAD };
    nodes.push(board);
    boards.set(key, board);
    widest = Math.max(widest, board.x + board.w);
    flow = Math.max(flow, ry + bottom + PAD + 48);
    for (const n of inside) {
      if (n.rx === undefined) { n.rx = n.x; n.ry = n.y; }
      n.x += rx; n.y += ry;
      nodes.push(n);
    }
  };
  // First the boards with a position, so the others go below them.
  const addAll = (kind, list) => {
    const at = p => pinned(kind + ":" + p.id);
    for (const p of [...list.filter(at), ...list.filter(p => !at(p))]) add(kind, p);
  };
  addAll("bot", [...bots].sort(byId));
  if (bots.length) { flow = 0; column = widest + PAD + 140; }
  addAll("project", list);
  for (const bot of bots) for (const id of bot.projects) {
    const a = boards.get("bot:" + bot.id), b = boards.get("project:" + id);
    if (b) links.push({ a, b, cls: "access" });
  }
  return { nodes, links };
}

export const isBoard = n => n.kind === "project" || n.kind === "bot";

// Moving one thing out of the flow must not make its neighbours jump: they stay where they are.
export function pinNeighbours(node, nodes, saved) {
  const group = n => isBoard(n) ? "" : "in " + n.board;
  const out = {};
  if (node.kind === "task" || node.kind === "more") return out; // tasks have fixed slots
  for (const n of nodes) {
    if (n !== node && !["task", "more", "artifact"].includes(n.kind) && group(n) === group(node) && (saved[n.key] || {}).x === undefined) {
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
