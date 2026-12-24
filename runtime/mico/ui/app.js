// The page: chat on the left, live board of agents and tasks. Preact + htm, no build step.
// Text from the database is only ever rendered as text, never as markup.
import { html, render, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { Chat } from "./chat.js";

const POLL_MS = 1500;
const STATES = ["succeeded", "running", "queued", "failed"];
const color = s => `var(--${STATES.includes(s) ? s : "other"})`;
const money = v => "$" + v.toFixed(4);
const seconds = (t, now) => t.started_at ? (((t.ended_at || now) - t.started_at) / 1000).toFixed(1) + " s" : "-";

function useLiveState() {
  const [data, setData] = useState({ tasks: [], now: 0 });
  const [problem, setProblem] = useState("connecting...");
  useEffect(() => {
    let timer, stopped = false;
    const poll = async () => {
      try {
        setData(await api("/api/state"));
        setProblem("");
      } catch (e) {
        setProblem(e.message);
      }
      if (!stopped) timer = setTimeout(poll, POLL_MS);
    };
    poll();
    return () => { stopped = true; clearTimeout(timer); };
  }, []);
  return [data, problem];
}

// Details of the selected task; refreshed while it runs and when it changes state.
function useDetail(task, now) {
  const [detail, setDetail] = useState(null);
  const version = task && `${task.id} ${task.status} ${task.status === "running" ? now : ""}`;
  useEffect(() => {
    let stale = false;
    if (task) api("/api/tasks/" + task.id).then(d => { if (!stale) setDetail(d); }, () => {});
    return () => { stale = true; };
  }, [version]);
  return task && detail && detail.id === task.id ? detail : null;
}

// One lane per agent: the bot on the left, its tasks in creation order.
// Positions the user dragged win over the automatic ones.
function layout(tasks, moved) {
  const agents = new Map(), nodes = [], links = [], sessions = new Map();
  for (const t of tasks) {
    if (!agents.has(t.agent)) agents.set(t.agent, []);
    agents.get(t.agent).push(t);
  }
  const node = (key, x, y, w, extra) => {
    const n = { key, x, y, w, h: 96, ...moved[key], ...extra };
    nodes.push(n);
    return n;
  };
  let y = 0;
  for (const [agent, list] of agents) {
    const bot = node("bot " + agent, 0, y, 120, { agent, tasks: list });
    list.forEach((task, i) => {
      const n = node("task " + task.id, 200 + (i % 4) * 250, y + Math.floor(i / 4) * 120, 220, { task });
      const session = task.session_id && agent + "\n" + task.session_id;
      const previous = session && sessions.get(session);
      if (previous) links.push({ a: previous, b: n, cls: "session" });
      if (i % 4 === 0 || !previous) links.push({ a: bot, b: n });
      if (session) sessions.set(session, n);
    });
    y += Math.ceil(list.length / 4) * 120 + 40;
  }
  return { nodes, links };
}

function curve({ a, b }) {
  const x1 = a.x + a.w, y1 = a.y + a.h / 2, x2 = b.x, y2 = b.y + b.h / 2, mid = (x1 + x2) / 2;
  return `M${x1},${y1} C${mid},${y1} ${mid},${y2} ${x2},${y2}`;
}

function Node({ node, now, selected, onSelect }) {
  const { task, tasks } = node;
  const busy = tasks && tasks.some(t => t.status === "running");
  const state = task ? task.status : busy ? "running" : tasks[tasks.length - 1].status;
  const cls = `node ${task ? "task" : "bot"}${busy ? " busy" : ""}${selected ? " selected" : ""}`;
  return html`
    <div class=${cls} data-key=${node.key} tabindex="0"
         style=${{ left: node.x + "px", top: node.y + "px", "--state": color(state) }}
         onKeyDown=${e => { if (e.key === "Enter") onSelect(node.key); }}>
      ${task
        ? html`<small><b>#${task.id} ${task.status}</b><span>${seconds(task, now)}</span></small><p>${task.prompt}</p>`
        : html`<div class="face"><i></i><i></i></div><div>${node.agent}</div>`}
    </div>`;
}

function Board({ nodes, links, now, selected, onSelect, onMove, camera, setCamera }) {
  const view = useRef(), drag = useRef(null);
  useEffect(() => {
    // Not a passive listener: the wheel zooms the board instead of scrolling the page.
    const wheel = e => {
      e.preventDefault();
      const r = view.current.getBoundingClientRect(), px = e.clientX - r.left, py = e.clientY - r.top;
      setCamera(c => {
        const z = Math.min(2, Math.max(0.2, c.z * Math.exp(-e.deltaY * 0.0015)));
        return { x: px - (px - c.x) * z / c.z, y: py - (py - c.y) * z / c.z, z };
      });
    };
    view.current.addEventListener("wheel", wheel, { passive: false });
    return () => view.current.removeEventListener("wheel", wheel);
  }, []);

  const down = e => {
    if (e.button !== 0) return;
    const el = e.target.closest("[data-key]"), key = el && el.dataset.key;
    drag.current = { key, x: e.clientX, y: e.clientY, moved: false };
    view.current.setPointerCapture(e.pointerId);
  };
  const move = e => {
    const d = drag.current;
    if (!d) return;
    const dx = e.clientX - d.x, dy = e.clientY - d.y;
    if (!d.moved && Math.hypot(dx, dy) < 4) return;
    d.moved = true; d.x = e.clientX; d.y = e.clientY;
    const node = nodes.find(n => n.key === d.key);
    if (node) onMove(node.key, { x: node.x + dx / camera.z, y: node.y + dy / camera.z });
    else setCamera(c => ({ ...c, x: c.x + dx, y: c.y + dy }));
  };
  const up = () => {
    if (drag.current && !drag.current.moved) onSelect(drag.current.key || null);
    drag.current = null;
  };

  return html`
    <div class="view" ref=${view} onPointerDown=${down} onPointerMove=${move} onPointerUp=${up}
         onPointerCancel=${() => drag.current = null}>
      <div class="world" style=${{ transform: `translate(${camera.x}px,${camera.y}px) scale(${camera.z})` }}>
        <svg>${links.map(l => html`<path key=${l.a.key + l.b.key} class=${l.cls || ""} d=${curve(l)} />`)}</svg>
        ${nodes.map(n => html`<${Node} key=${n.key} node=${n} now=${now} selected=${n.key === selected} onSelect=${onSelect} />`)}
      </div>
    </div>`;
}

const Section = ({ title, text }) => text ? html`<h3>${title}</h3><pre>${text}</pre>` : null;

function Panel({ node, detail, now, onChat }) {
  if (!node) return null;
  if (node.tasks) {
    const count = {};
    for (const t of node.tasks) count[t.status] = (count[t.status] || 0) + 1;
    return html`<aside><h2>${node.agent}</h2>
      <${Section} title="tasks" text=${Object.entries(count).map(([s, n]) => `${s}: ${n}`).join("\n")} />
      <${Section} title="recorded cost" text=${money(node.tasks.reduce((sum, t) => sum + (t.cost_usd || 0), 0))} />
    </aside>`;
  }
  const t = detail || node.task;
  const status = [t.status, "time: " + seconds(t, now), t.mode && "mode: " + t.mode, t.model && "model: " + t.model,
    t.cost_usd !== undefined && "cost: " + money(t.cost_usd),
    t.tokens_in !== undefined && `tokens: ${t.tokens_in} / ${t.tokens_out}`, t.cwd].filter(Boolean).join("\n");
  return html`<aside><h2>#${t.id} ${t.agent}</h2>
    ${node.task.chat_id && html`<button onClick=${() => onChat(node.task)}>open its conversation</button>`}
    <${Section} title="status" text=${status} />
    <${Section} title="prompt" text=${t.prompt} />
    <${Section} title="answer" text=${t.text} />
    <${Section} title="error" text=${t.error} />
    <${Section} title="raw output (tail)" text=${t.events && t.events.map(e => `${e.stream}  ${e.line}`).join("\n")} />
  </aside>`;
}

const HOME = { x: 30, y: 30, z: 1 };

const stored = key => +sessionStorage.getItem(key) || null;

function App() {
  const [{ tasks, now }, problem] = useLiveState();
  const [home, setHome] = useState({ projects: [], waiting: [] });
  const [chosen, setChosen] = useState({ project: stored("project"), chat: stored("chat") });
  const [everywhere, setEverywhere] = useState(false);
  const [filter, setFilter] = useState("");
  const [moved, setMoved] = useState({});
  const [selected, setSelected] = useState(null);
  const [camera, setCamera] = useState(HOME);
  // Without a choice (or after the chosen one is gone), the project used last.
  const project = home.projects.some(p => p.id === chosen.project) ? chosen.project : (home.projects[0] || {}).id || null;
  const choose = next => {
    sessionStorage.setItem("project", next.project || "");
    sessionStorage.setItem("chat", next.chat || "");
    setChosen(next);
  };
  useEffect(() => {
    let timer, stopped = false;
    const load = () => api("/api/projects").catch(() => null).then(r => {
      if (stopped) return;
      if (r) setHome(r);
      timer = setTimeout(load, 3000);
    });
    load();
    return () => { stopped = true; clearTimeout(timer); };
  }, [chosen.project]);
  const shown = tasks.filter(t => everywhere || t.project === project);
  const { nodes, links } = layout(shown.filter(t => !filter || t.status === filter), moved);
  const node = nodes.find(n => n.key === selected);
  const detail = useDetail(node && node.task, now);
  const statuses = [...new Set([...shown.map(t => t.status), filter])].filter(Boolean).sort();

  return html`
    <header>
      <strong>mico</strong>
      <select aria-label="Filter by status" value=${filter} onChange=${e => setFilter(e.target.value)}>
        <option value="">every status</option>
        ${statuses.map(s => html`<option key=${s} value=${s}>${s}</option>`)}
      </select>
      <label><input type="checkbox" checked=${everywhere} onChange=${e => setEverywhere(e.target.checked)} /> every project</label>
      <button onClick=${() => { setMoved({}); setCamera(HOME); }}>reset layout</button>
      ${home.waiting.filter(w => w.chat !== chosen.chat).map(w => html`<button key=${w.chat} class="waiting" onClick=${() => choose(w)}>
        ${(home.projects.find(p => p.id === w.project) || { path: "" }).path.split("/").pop()} needs your answer</button>`)}
      ${problem ? html`<span class="problem">${problem}</span>`
        : html`<span>${shown.length ? `${shown.length} task(s), live` : "no tasks yet"}</span>`}
    </header>
    <main>
      <${Chat} projects=${home.projects} defaults=${home} project=${project} id=${chosen.chat}
        onProject=${id => choose({ project: id, chat: null })} setId=${chat => choose({ project, chat })}
        onTask=${id => setSelected("task " + id)} />
      <${Board} nodes=${nodes} links=${links} now=${now} selected=${selected} onSelect=${setSelected}
        onMove=${(key, pos) => setMoved(m => ({ ...m, [key]: pos }))} camera=${camera} setCamera=${setCamera} />
      <${Panel} node=${node} detail=${detail} now=${now}
        onChat=${t => choose({ project: t.project, chat: t.chat_id })} />
    </main>`;
}

render(html`<${App} />`, document.body);
