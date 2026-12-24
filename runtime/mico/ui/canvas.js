// The canvas: pans, zooms, and moves or resizes what is on it. What things mean is up to app.js.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Chat } from "./chat.js";
import { CHAT, isBoard } from "./layout.js";

const STATES = ["succeeded", "running", "queued", "failed"];
const color = s => `var(--${STATES.includes(s) ? s : "other"})`;
export const seconds = (t, now) => t.started_at ? (((t.ended_at || now) - t.started_at) / 1000).toFixed(1) + " s" : "-";
export const silent = t => { const s = Math.round(t.quiet / 1000); return "no output for " + (s < 120 ? s + " s" : Math.round(s / 60) + " min"); };
export const nameOf = path => path.split("/").pop() || path || "other tasks";
const ACTIVITY = { waiting: "waiting for your answer", busy: "working" };

const box = (n, z) => ({ left: n.x + "px", top: n.y + "px", width: n.w + "px", height: n.h + "px", zIndex: z });
export const Icon = ({ label, sign, onClick }) => html`<button class="icon" title=${label} aria-label=${label} onClick=${onClick}>${sign}</button>`;
export const Dot = ({ activity }) => activity ? html`<i class=${"dot " + activity} title=${ACTIVITY[activity]}></i>` : null;

export const summary = active => active.some(a => a.activity === "waiting") ? "waiting" : active.length ? "busy" : null;

function taskSummary(tasks) {
  const running = tasks.filter(t => t.status === "running" || t.status === "queued").length;
  return tasks.length ? `${tasks.length} task${tasks.length > 1 ? "s" : ""}${running ? `, ${running} running` : ""}` : "";
}

function ProjectHead({ node, z, activity, act }) {
  return html`<div class="head" data-key=${node.key} style=${{ ...box(node, z), height: "46px" }}>
    <${Dot} activity=${node.min && activity} />
    <b>${nameOf(node.path)}</b><small title=${node.path}>${node.path}</small>
    ${node.id > 0 && html`<button onClick=${() => act.newChat(node.key)}>new chat</button>`}
    <${Icon} label=${node.min ? "Expand the project" : "Minimize the project"} sign=${node.min ? "+" : "–"} onClick=${() => act.change({ [node.key]: { min: !node.min } })} />
    ${node.id > 0 && html`<${Icon} label="Take the project out of this workspace; everything in it is kept" sign="×" onClick=${() => act.removeProject(node.id)} />`}
  </div>`;
}

function BotHead({ node, z, activity, selected, act }) {
  return html`<div class=${"head bot" + (selected ? " selected" : "")} data-key=${node.key} style=${{ ...box(node, z), height: "46px" }}>
    <${Dot} activity=${node.min && activity} />
    <b>${node.name}</b><small>${node.model || "bot"}</small>
    <button onClick=${() => act.newChat(node.key)}>new chat</button>
    <button onClick=${() => act.select(node.key)}>soul</button>
    <${Icon} label=${node.min ? "Expand the bot" : "Minimize the bot"} sign=${node.min ? "+" : "–"} onClick=${() => act.change({ [node.key]: { min: !node.min } })} />
    <div class="port" data-port=${node.key} title="Drag to a project to connect it"></div>
  </div>`;
}

function ChatWindow({ node, z, workspace, chat, activity, defaults, catalog, refreshModels, act }) {
  const [kind, owner] = node.board.split(":");
  const start = kind === "bot" ? `/api/bots/${owner}/chats` : `/api/workspaces/${workspace}/projects/${owner}/chats`;
  const id = node.key.startsWith("chat:") ? +node.key.slice(5) : null;
  return html`<div class="window" style=${box(node, z)} onPointerDownCapture=${() => act.raise(node.key)}>
    <div class="bar" data-key=${node.key}>
      <${Dot} activity=${activity} />
      <b title=${chat.title}>${chat.title || "new conversation"}</b><small>${node.min && taskSummary(node.tasks)}</small>
      <${Icon} label=${node.min ? "Expand" : "Minimize"} sign=${node.min ? "+" : "–"} onClick=${() => act.change({ [node.key]: { min: !node.min } })} />
      <${Icon} label="Close the window; the conversation is kept" sign="×" onClick=${() => act.closeChat(node.key)} />
    </div>
    ${!node.min && html`<${Chat} window=${node.key} id=${id} workspace=${workspace} start=${start} defaults=${defaults}
      catalog=${catalog} refreshModels=${refreshModels}
      onCreated=${id => act.created(node.key, id)} onTitle=${act.title} onTask=${act.showTask} />
      <div class="grip" data-resize=${node.key} title="Resize"></div>`}
  </div>`;
}

function Card({ node, z, now, selected, act }) {
  if (node.kind === "scripts") return html`<div class="window" style=${box(node, z)}><div class="bar" data-key=${node.key}>
    <b title="Tasks that no conversation started">from scripts</b><small>${taskSummary(node.tasks)}</small>
    <${Icon} label=${node.min ? "Show the tasks" : "Hide the tasks"} sign=${node.min ? "+" : "–"} onClick=${() => act.change({ [node.key]: { min: !node.min } })} />
  </div></div>`;
  if (node.kind === "more") return html`<button class="node more" style=${box(node, z)} onClick=${() => act.toggleAll(node.owner)}>
    ${node.task.more ? `${node.task.more} older tasks` : "hide older tasks"}</button>`;
  const t = node.task;
  return html`<div class=${"node task" + (selected ? " selected" : "")} data-key=${node.key} tabindex="0" role="button"
      style=${{ ...box(node, z), "--state": t.quiet ? "var(--other)" : color(t.status) }} onKeyDown=${e => { if (e.key === "Enter" && e.target === e.currentTarget) act.select(node.key); }}>
    <small><b>#${t.id} ${t.agent}</b><span>${t.quiet ? silent(t) : t.status + " " + seconds(t, now)}</span></small><p>${t.prompt}</p>
    <div class="foot"><small>${t.changes || ""}</small>
      ${t.status === "running" || t.status === "queued"
        ? html`<${Icon} label=${"Cancel task " + t.id} sign="■" onClick=${() => act.cancelTask(t.id)} />`
        : html`<${Icon} label=${"Repeat task " + t.id} sign="↻" onClick=${() => act.again(t.id, "repeat")} />
          ${t.session_id && html`<${Icon} label=${"Continue task " + t.id} sign="→" onClick=${() => act.again(t.id, "continue")} />`}`}
    </div>
  </div>`;
}

// Lines meet boards at the title.
const exit = n => ({ x: n.x + n.w, y: n.y + (isBoard(n) ? 23 : Math.min(n.h / 2, 60)) });
function curve({ a, b }) {
  const { x: x1, y: y1 } = exit(a), x2 = b.x, y2 = b.y + (isBoard(b) ? 23 : b.h / 2), mid = (x1 + x2) / 2;
  return `M${x1},${y1} C${mid},${y1} ${mid},${y2} ${x2},${y2}`;
}

export const ZOOM = { min: 0.15, max: 2 };
export function zoomAt(c, factor, px, py) {
  const z = Math.min(ZOOM.max, Math.max(ZOOM.min, c.z * factor));
  return { x: px - (px - c.x) * z / c.z, y: py - (py - c.y) * z / c.z, z };
}

export function Canvas({ view, nodes, links, now, selected, order, chats, workspace, active, defaults, catalog, refreshModels, camera, setCamera, act }) {
  const latest = useRef();
  const [wire, setWire] = useState(null); // a connection being dragged: { from, x, y, over }
  latest.current = { nodes, camera, act };
  useEffect(() => {
    // Not a passive listener: the wheel zooms the canvas instead of scrolling the page. Text scrolls.
    const wheel = e => {
      if (!e.ctrlKey && e.target.closest(".log, textarea, .popover")) return;
      e.preventDefault();
      const r = view.current.getBoundingClientRect();
      setCamera(c => zoomAt(c, Math.exp(-e.deltaY * 0.0015), e.clientX - r.left, e.clientY - r.top));
    };
    view.current.addEventListener("wheel", wheel, { passive: false });
    return () => view.current && view.current.removeEventListener("wheel", wheel);
  }, []);

  const connect = (e, key) => {
    const from = latest.current.nodes.find(n => n.key === key);
    const at = ev => {
      const r = view.current.getBoundingClientRect(), { camera: c, nodes } = latest.current;
      const x = (ev.clientX - r.left - c.x) / c.z, y = (ev.clientY - r.top - c.y) / c.z;
      const over = nodes.findLast(n => n.kind === "project" && n.id > 0 && x >= n.x && x <= n.x + n.w && y >= n.y && y <= n.y + n.h);
      return { from, x, y, w: 0, h: 0, over: over && over.key };
    };
    const move = ev => setWire(at(ev));
    const up = ev => {
      for (const [name, fn] of [["pointermove", move], ["pointerup", up], ["pointercancel", up]]) removeEventListener(name, fn);
      document.body.classList.remove("dragging");
      setWire(null);
      const { over } = at(ev);
      if (ev.type === "pointerup" && over) latest.current.act.connect(from.id, +over.split(":")[1], true);
    };
    addEventListener("pointermove", move);
    addEventListener("pointerup", up);
    addEventListener("pointercancel", up);
    document.body.classList.add("dragging");
  };

  const down = e => {
    if (e.button !== 0 || e.target.closest("button, input, select, textarea, a")) return;
    const port = e.target.closest("[data-port]");
    if (port) return connect(e, port.dataset.port);
    const grip = e.target.closest("[data-resize]"), handle = e.target.closest("[data-key]");
    if (!grip && !handle && e.target.closest(".window")) return; // the text of a window can be selected
    const key = grip ? grip.dataset.resize : handle && handle.dataset.key;
    const node = key && latest.current.nodes.find(n => n.key === key);
    const from = { x: e.clientX, y: e.clientY }, camera = latest.current.camera;
    let moved = false;
    if (node) latest.current.act.raise(key);
    const move = ev => {
      const dx = ev.clientX - from.x, dy = ev.clientY - from.y;
      if (!moved && Math.hypot(dx, dy) < 4) return;
      if (!moved && node && !grip) latest.current.act.pin(node);
      moved = true;
      const { act, camera: c } = latest.current;
      const size = v => Math.min(CHAT.max, v);
      if (grip) act.change({ [key]: { w: size(Math.max(CHAT.minW, node.w + dx / c.z)), h: size(Math.max(CHAT.minH, node.h + dy / c.z)) } }, false);
      else if (node) act.change({ [key]: { x: node.rx + dx / c.z, y: node.ry + dy / c.z } }, false);
      else setCamera({ ...camera, x: camera.x + dx, y: camera.y + dy });
    };
    const up = () => {
      for (const [name, fn] of [["pointermove", move], ["pointerup", up], ["pointercancel", up]]) removeEventListener(name, fn);
      document.body.classList.remove("dragging");
      if (moved) { if (node) latest.current.act.save(); }
      else if (!node || node.kind === "task" || node.kind === "bot") latest.current.act.select(key || null);
    };
    addEventListener("pointermove", move);
    addEventListener("pointerup", up);
    addEventListener("pointercancel", up);
    document.body.classList.add("dragging");
  };

  const z = key => 10 + (order[key] || 0);
  return html`<div class="view" ref=${view} onPointerDown=${down}
      onScroll=${e => { e.currentTarget.scrollLeft = e.currentTarget.scrollTop = 0; } /* focus must not scroll it */}>
    <div class="world" style=${{ transform: `translate(${camera.x}px,${camera.y}px) scale(${camera.z})` }}>
      ${nodes.filter(isBoard).map(n => html`<div key=${"frame " + n.key}
          class=${"frame " + n.kind + (wire && wire.over === n.key ? " over" : "")} style=${box(n, 0)}>
        ${n.empty && !n.min && html`<p>${n.kind === "bot" && !links.some(l => l.a === n) ? "Drag the dot at the right to a project this bot can use."
          : "Start a new chat, or open one from the sidebar."}</p>`}</div>`)}
      <svg>${links.map(l => html`<path key=${l.a.key + l.b.key} class=${l.cls || ""} d=${curve(l)} />`)}
        ${wire && html`<path class="access" d=${curve({ a: wire.from, b: wire })} />`}</svg>
      ${links.filter(l => l.cls === "access").map(l => html`<button key=${"cut " + l.a.key + l.b.key} class="cut"
        title=${`Disconnect ${l.a.name} from ${nameOf(l.b.path)}`} aria-label=${`Disconnect ${l.a.name} from ${nameOf(l.b.path)}`}
        style=${{ left: (exit(l.a).x + l.b.x) / 2 - 10 + "px", top: (exit(l.a).y + l.b.y + 23) / 2 - 10 + "px" }}
        onClick=${() => act.connect(l.a.id, l.b.id, false)}>×</button>`)}
      ${nodes.map(n => n.kind === "project"
        ? html`<${ProjectHead} key=${n.key} node=${n} z=${z(n.key)} act=${act}
            activity=${summary(active.filter(a => !a.bot && a.project === n.id))} />`
        : n.kind === "bot"
        ? html`<${BotHead} key=${n.key} node=${n} z=${z(n.key)} act=${act} selected=${n.key === selected}
            activity=${summary(active.filter(a => a.bot === n.id))} />`
        : n.kind === "chat"
        ? html`<${ChatWindow} key=${n.key} node=${n} z=${z(n.key)} workspace=${workspace} chat=${chats[n.key]}
            defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels} act=${act}
            activity=${(active.find(a => "chat:" + a.chat === n.key) || {}).activity} />`
        : html`<${Card} key=${n.key} node=${n} z=${z(n.key)} now=${now} selected=${n.key === selected} act=${act} />`)}
    </div>
  </div>`;
}
