// The page: projects, conversations and tasks on a canvas. Preact + htm, no build step.
// Text from the database is only ever rendered as text, never as markup.
import { html, render, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { Canvas, nameOf, seconds, zoomAt } from "./canvas.js";
import { Sidebar } from "./sidebar.js";
import { layout, pinNeighbours, bounds } from "./layout.js";

const money = v => "$" + v.toFixed(4);

// Asks again for as long as the page is open.
function usePoll(path, ms, initial) {
  const [data, setData] = useState(initial);
  const [problem, setProblem] = useState("");
  useEffect(() => {
    let timer, stopped = false;
    const poll = async () => {
      try {
        const r = await api(path);
        if (stopped) return;
        setData(r);
        setProblem("");
      } catch (e) {
        if (!stopped) setProblem(e.message);
      }
      if (!stopped) timer = setTimeout(poll, ms);
    };
    poll();
    return () => { stopped = true; clearTimeout(timer); };
  }, []);
  return [data, problem, setData];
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

const Section = ({ title, text }) => text ? html`<h3>${title}</h3><pre>${text}</pre>` : null;

function Panel({ task, now, onChat, onClose }) {
  const detail = useDetail(task, now);
  if (!task) return null;
  const t = detail || task;
  const status = [t.status, "time: " + seconds(t, now), t.mode && "mode: " + t.mode, t.model && "model: " + t.model,
    t.cost_usd !== undefined && "cost: " + money(t.cost_usd),
    t.tokens_in !== undefined && `tokens: ${t.tokens_in} / ${t.tokens_out}`, t.cwd].filter(Boolean).join("\n");
  return html`<aside>
    <h2>#${t.id} ${t.agent}<button class="icon" aria-label="Close the details" onClick=${onClose}>×</button></h2>
    ${task.chat_id && html`<button onClick=${() => onChat(task)}>go to its conversation</button>`}
    <${Section} title="status" text=${status} />
    <${Section} title="prompt" text=${t.prompt} />
    <${Section} title="answer" text=${t.text} />
    <${Section} title="error" text=${t.error} />
    <${Section} title="raw output (tail)" text=${t.events && t.events.map(e => `${e.stream}  ${e.line}`).join("\n")} />
  </aside>`;
}

// Saved positions and open windows. Changes show at once and are stored when `save` is called.
// "new:" windows have no conversation yet, so they only exist in this page.
function useLayout(onProblem) {
  const [saved, setSaved] = useState(null);
  const [chats, setChats] = useState({}); // window key -> { project, title }
  const now = useRef({}), dirty = useRef(new Set());
  useEffect(() => {
    let timer;
    const load = () => api("/api/layout").then(r => {
      now.current = r.items;
      setChats(Object.fromEntries(Object.entries(r.chats).map(([id, c]) => ["chat:" + id, c])));
      setSaved(r.items);
    }, e => { onProblem(e.message); timer = setTimeout(load, 2000); });
    load();
    return () => clearTimeout(timer);
  }, []);
  const save = () => {
    const items = {};
    for (const key of dirty.current) if (!key.startsWith("new:")) items[key] = now.current[key] || null;
    dirty.current.clear();
    if (Object.keys(items).length) api("/api/layout", { items }).then(() => onProblem(""), e => onProblem("layout not saved: " + e.message));
  };
  // A patch of null forgets the item.
  const change = (patches, store = true) => {
    const next = { ...now.current };
    for (const [key, patch] of Object.entries(patches)) {
      if (patch) next[key] = { ...next[key], ...patch }; else delete next[key];
      dirty.current.add(key);
    }
    now.current = next;
    setSaved(next);
    if (store) save();
  };
  return { saved, now, chats, setChats, change, save };
}

function storedCamera() {
  try {
    const c = JSON.parse(localStorage.getItem("camera"));
    return [c.x, c.y, c.z].every(Number.isFinite) && c.z > 0 ? c : null;
  } catch {
    return null;
  }
}

let windows = 0;

function App() {
  const [{ tasks, now }, offline] = usePoll("/api/state", 1500, { tasks: [], now: 0 });
  const [home, , setHome] = usePoll("/api/projects", 2000, { projects: [], active: [] });
  const [models, setModels] = useState([]);
  const [problem, setProblem] = useState("");
  const { saved, now: current, chats, setChats, change, save } = useLayout(setProblem);
  const [camera, setCamera] = useState(storedCamera() || { x: 40, y: 20, z: 1 });
  const [selected, setSelected] = useState(null);
  const [order, setOrder] = useState({});
  const [all, setAll] = useState({}); // windows that show every task
  const view = useRef(), top = useRef(0), target = useRef(null);
  const { nodes, links } = saved ? layout({ projects: home.projects, tasks, chats, saved, all }) : { nodes: [], links: [] };

  useEffect(() => { localStorage.setItem("camera", JSON.stringify(camera)); }, [camera]);
  useEffect(() => {
    let timer;
    const load = () => api("/api/models").then(r => { setModels(r.models); if (r.loading) timer = setTimeout(load, 700); }, () => {});
    load();
    return () => clearTimeout(timer);
  }, []);

  const show = (b, most) => {
    const r = view.current.getBoundingClientRect();
    const z = Math.max(0.15, Math.min(most, (r.width - 60) / b.w, (r.height - 40) / b.h));
    setCamera({ x: (r.width - b.w * z) / 2 - b.x * z, y: (r.height - b.h * z) / 2 - b.y * z, z });
  };
  // Goes to something as soon as it is on the canvas.
  const goTo = key => { target.current = key; setOrder(o => ({ ...o })); };
  useEffect(() => {
    const node = target.current && nodes.find(n => n.key === target.current);
    if (!node) return;
    target.current = null;
    show(node, 1);
  });
  useEffect(() => { // the project asked for by `mico open`, or everything on a first visit
    if (!saved || !home.projects.length) return;
    const id = sessionStorage.getItem("project");
    sessionStorage.removeItem("project");
    if (id) showProject(+id);
    else if (!localStorage.getItem("visited")) show(bounds(nodes), 1);
    localStorage.setItem("visited", "1");
  }, [!!saved && home.projects.length > 0]);

  const raise = key => { if (order[key] !== top.current || !top.current) setOrder(o => ({ ...o, [key]: ++top.current })); };
  const showProject = id => {
    const key = "project:" + id;
    if ((current.current[key] || {}).hidden) change({ [key]: { hidden: false } });
    goTo(key);
  };
  const openWindow = (key, project, title, patch) => {
    setChats(c => ({ ...c, [key]: { project, title } }));
    const parent = current.current["project:" + project] || {};
    change({
      [key]: { open: true, min: false, at: Date.now(), ...patch },
      ...(parent.hidden || parent.min) && { ["project:" + project]: { hidden: false, min: false } },
    });
    raise(key);
  };
  const act = {
    added: async id => { setHome(await api("/api/projects")); showProject(id); },
    showProject, change, save, raise, problem: setProblem, select: setSelected,
    pin: node => change(pinNeighbours(node, nodes, current.current), false),
    toggleAll: key => setAll(a => ({ ...a, [key]: !a[key] })),
    title: (id, title) => setChats(c => (c["chat:" + id] || {}).title === title ? c : { ...c, ["chat:" + id]: { ...c["chat:" + id], title } }),
    newChat: project => { const key = "new:" + ++windows; openWindow(key, project, ""); goTo(key); },
    openChat: (project, id, title) => {
      const key = "chat:" + id;
      if ((current.current[key] || {}).open) change({ [key]: { min: false } }); else openWindow(key, project, title);
      raise(key);
      goTo(key);
    },
    created: (key, id) => {
      const place = current.current[key];
      openWindow("chat:" + id, chats[key].project, "", place);
      change({ [key]: null });
    },
    closeChat: key => change({ [key]: key.startsWith("new:") ? null : { open: false } }),
    showTask: id => { setSelected("task:" + id); if (nodes.some(n => n.key === "task:" + id)) goTo("task:" + id); },
  };
  const tidy = () => {
    // Sizes and what is open stay; only positions go.
    change(Object.fromEntries(Object.entries(current.current).map(([key, item]) => {
      const { x, y, ...rest } = item;
      return [key, Object.keys(rest).length ? { ...rest, x: undefined, y: undefined } : null];
    })));
    goTo("everything");
  };
  useEffect(() => { if (target.current === "everything") { target.current = null; show(bounds(nodes), 1); } });
  const zoom = f => { const r = view.current.getBoundingClientRect(); setCamera(c => zoomAt(c, f, r.width / 2, r.height / 2)); };
  const task = selected && tasks.find(t => "task:" + t.id === selected);

  return html`
    <header>
      <strong>mico</strong>
      <span class="group">
        <button aria-label="Zoom out" onClick=${() => zoom(1 / 1.25)}>–</button>
        <button title="Back to 100%" onClick=${() => zoom(1 / camera.z)}>${Math.round(camera.z * 100)}%</button>
        <button aria-label="Zoom in" onClick=${() => zoom(1.25)}>+</button>
      </span>
      <button onClick=${() => show(bounds(nodes), 1)}>see everything</button>
      <button title="Forget the positions and arrange everything again" onClick=${tidy}>tidy up</button>
      ${home.active.filter(a => a.activity === "waiting").map(a => html`<button key=${a.chat} class="waiting" title=${a.title}
        onClick=${() => act.openChat(a.project, a.chat, a.title)}>
        ${nameOf((home.projects.find(p => p.id === a.project) || { path: "" }).path)} needs your answer</button>`)}
      ${(offline || problem) && html`<span class="problem">${offline || problem}</span>`}
    </header>
    <main>
      <${Sidebar} projects=${home.projects} active=${home.active} act=${act}
        isOpen=${id => !!saved && !!(saved["chat:" + id] || {}).open} />
      <${Canvas} view=${view} nodes=${nodes} links=${links} now=${now} selected=${selected} order=${order} chats=${chats}
        active=${home.active} defaults=${home} camera=${camera} setCamera=${setCamera} act=${act} />
      ${saved && !home.projects.length && !offline && html`<p class="welcome">Add the directory of a project to start.</p>`}
      <${Panel} task=${task} now=${now} onClose=${() => setSelected(null)}
        onChat=${t => act.openChat(t.project, t.chat_id, "")} />
    </main>
    <datalist id="models">${models.map(m => html`<option key=${m} value=${m} />`)}</datalist>`;
}

render(html`<${App} />`, document.body);
