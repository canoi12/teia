// The page: projects, conversations and tasks on a canvas. Preact + htm, no build step.
// Text from the database is only ever rendered as text, never as markup.
import { html, render, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { Canvas, nameOf, zoomAt } from "./canvas.js";
import { BotPanel } from "./bot.js";
import { TaskPanel } from "./task.js";
import { UsagePanel } from "./usage.js";
import { Sidebar } from "./sidebar.js";
import { layout, pinNeighbours, bounds } from "./layout.js";

const UsageIcon = () => html`<svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2.5 13h11M4.5 10.5V7.5M8 10.5V3.5M11.5 10.5V5.5" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const MinusIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M3.5 8h9" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />
</svg>`;

const PlusIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M8 3.5v9M3.5 8h9" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />
</svg>`;

const FitViewIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2.5 5.5V3.5a1 1 0 0 1 1-1h2M10.5 2.5h2a1 1 0 0 1 1 1v2M13.5 10.5v2a1 1 0 0 1-1 1h-2M5.5 13.5h-2a1 1 0 0 1-1-1v-2"
    stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
  <rect x="5.5" y="5.5" width="5" height="5" rx="0.75" stroke="currentColor" stroke-width="1.35" />
</svg>`;

const GridIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <rect x="2.5" y="2.5" width="4.5" height="4.5" rx="1" stroke="currentColor" stroke-width="1.45" />
  <rect x="9" y="2.5" width="4.5" height="4.5" rx="1" stroke="currentColor" stroke-width="1.45" />
  <rect x="2.5" y="9" width="4.5" height="4.5" rx="1" stroke="currentColor" stroke-width="1.45" />
  <rect x="9" y="9" width="4.5" height="4.5" rx="1" stroke="currentColor" stroke-width="1.45" />
</svg>`;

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

const fresh = {}; // workspace -> windows without a conversation yet, which only exist in this page
const isNew = key => key.startsWith("new:");

// Saved positions and open windows. Changes show at once and are stored when `save` is called.
function useLayout(workspace, onProblem) {
  const [saved, setSaved] = useState(null);
  const [chats, setChats] = useState({}); // window key -> { board, title }
  const now = useRef({}), dirty = useRef(new Set());
  const path = `/api/workspaces/${workspace}/layout`;
  useEffect(() => {
    let timer, stopped = false;
    const load = () => api(path).then(r => {
      if (stopped) return;
      const kept = fresh[workspace] || { items: {}, chats: {} };
      now.current = { ...r.items, ...kept.items };
      setChats({ ...Object.fromEntries(Object.entries(r.chats).map(([id, c]) => ["chat:" + id, { board: c.bot ? "bot:" + c.bot : "project:" + c.project, title: c.title }])), ...kept.chats });
      setSaved(now.current);
    }, e => { if (!stopped) { onProblem(e.message); timer = setTimeout(load, 2000); } });
    load();
    return () => { stopped = true; clearTimeout(timer); };
  }, []);
  useEffect(() => {
    const keep = o => Object.fromEntries(Object.entries(o).filter(([key]) => isNew(key)));
    if (saved) fresh[workspace] = { items: keep(saved), chats: keep(chats) };
  }, [saved, chats]);
  const save = () => {
    const items = {};
    for (const key of dirty.current) if (!isNew(key)) items[key] = now.current[key] || null;
    dirty.current.clear();
    if (Object.keys(items).length) api(path, { items }).then(() => onProblem(""), e => onProblem("layout not saved: " + e.message));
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

function storedCamera(key) {
  try {
    const c = JSON.parse(localStorage.getItem(key));
    return [c.x, c.y, c.z].every(Number.isFinite) && c.z > 0 ? c : null;
  } catch {
    return null;
  }
}

let windows = 0;

// The canvas of one workspace. request is what the sidebar asked to see: { board, chat?, title?, create?, details? }.
function Workspace({ workspace, home, tasks, now, catalog, refreshModels, request, onDone, onOpen, reload, onProblem }) {
  const id = workspace.id, cameraKey = "camera " + id;
  const { saved, now: current, chats, setChats, change, save } = useLayout(id, onProblem);
  const [camera, setCamera] = useState(storedCamera(cameraKey) || { x: 40, y: 20, z: 1 });
  const [selected, setSelected] = useState(null);
  const [again, setAgain] = useState(null); // what the panel of a task is asking about
  const [order, setOrder] = useState({});
  const [all, setAll] = useState({}); // windows that show every task
  const view = useRef(), top = useRef(0), target = useRef(null), first = useRef(!storedCamera(cameraKey));
  const projects = home.projects.filter(p => workspace.projects.includes(p.id));
  const { nodes, links } = saved ? layout({ bots: workspace.bots, projects, tasks, chats, saved, all }) : { nodes: [], links: [] };

  const show = (b, most) => {
    const r = view.current.getBoundingClientRect();
    const z = Math.max(0.15, Math.min(most, (r.width - 60) / b.w, (r.height - 40) / b.h));
    setCamera({ x: (r.width - b.w * z) / 2 - b.x * z, y: (r.height - b.h * z) / 2 - b.y * z, z });
  };
  // Goes to something as soon as it is on the canvas.
  const goTo = key => { target.current = key; setOrder(o => ({ ...o })); };
  useEffect(() => {
    const node = target.current === "everything" ? bounds(nodes) : nodes.find(n => n.key === target.current);
    if (!node) return;
    target.current = null;
    show(node, 1);
  });
  useEffect(() => { if (!first.current) localStorage.setItem(cameraKey, JSON.stringify(camera)); }, [camera]);
  useEffect(() => { // a workspace never seen here starts with everything in view
    if (!first.current || !nodes.length) return;
    first.current = false;
    if (!target.current) goTo("everything");
  }, [nodes.length > 0]);
  useEffect(() => { if (saved) onOpen(new Set(Object.keys(saved).filter(k => saved[k].open))); }, [saved]);

  const raise = key => { if (order[key] !== top.current || !top.current) setOrder(o => ({ ...o, [key]: ++top.current })); };
  const openWindow = (key, board, title, patch) => {
    setChats(c => ({ ...c, [key]: { board, title } }));
    change({
      [key]: { open: true, min: false, at: Date.now(), ...patch },
      ...(current.current[board] || {}).min && { [board]: { min: false } },
    });
    raise(key);
  };
  const act = {
    change, save, raise, select: setSelected,
    pin: node => change(pinNeighbours(node, nodes, current.current), false),
    toggleAll: key => setAll(a => ({ ...a, [key]: !a[key] })),
    title: (id, title) => setChats(c => (c["chat:" + id] || {}).title === title ? c : { ...c, ["chat:" + id]: { ...c["chat:" + id], title } }),
    newChat: board => { const key = "new:" + ++windows; openWindow(key, board, ""); goTo(key); },
    openChat: (board, id, title) => {
      const key = "chat:" + id;
      openWindow(key, board, title, (current.current[key] || {}).open && { at: current.current[key].at });
      goTo(key);
    },
    created: (key, id) => {
      const place = current.current[key];
      openWindow("chat:" + id, chats[key].board, "", place);
      change({ [key]: null });
    },
    closeChat: key => change({ [key]: isNew(key) ? null : { open: false } }),
    showTask: id => { setSelected("task:" + id); if (nodes.some(n => n.key === "task:" + id)) goTo("task:" + id); },
    removeProject: project => ask(`/api/workspaces/${id}/projects/${project}/remove`, {}),
    connect: (bot, project, connected) => ask(`/api/bots/${bot}/projects`, { project, connected }),
    reload,
    cancelTask: task => ask(`/api/tasks/${task}/cancel`, {}),
    removeTask: async task => {
      if (!await ask(`/api/tasks/${task}/remove`, {})) return false;
      setSelected(s => s === "task:" + task ? null : s);
      return true;
    },
    // what: "repeat", "continue" or null. The panel asks before starting anything.
    again: (task, what) => { setSelected("task:" + task); setAgain(what && { id: task, what }); },
    started: task => { setAgain(null); setSelected("task:" + task); },
  };
  const ask = async (path, body) => {
    try {
      await api(path, body);
      onProblem("");
      await reload();
      return true;
    } catch (e) {
      onProblem(e.message);
      return false;
    }
  };
  useEffect(() => {
    if (!request || !saved || !nodes.some(n => n.key === request.board)) return;
    onDone();
    if (request.create) act.newChat(request.board);
    else if (request.chat) act.openChat(request.board, request.chat, request.title || "");
    else goTo(request.board);
    if (request.details) setSelected(request.board);
  });
  const tidy = () => {
    // Sizes and what is open stay; only positions go.
    change(Object.fromEntries(Object.entries(current.current).map(([key, item]) => {
      const { x, y, ...rest } = item;
      return [key, Object.keys(rest).length ? { ...rest, x: undefined, y: undefined } : null];
    })));
    goTo("everything");
  };
  const zoom = f => { const r = view.current.getBoundingClientRect(); setCamera(c => zoomAt(c, f, r.width / 2, r.height / 2)); };
  const bot = selected && workspace.bots.find(b => "bot:" + b.id === selected);
  const task = selected && tasks.find(t => "task:" + t.id === selected);

  return html`<div class="stage">
      <${Canvas} view=${view} nodes=${nodes} links=${links} now=${now} selected=${selected} order=${order} chats=${chats}
        workspace=${id} active=${home.active} defaults=${home} catalog=${catalog} refreshModels=${refreshModels}
        camera=${camera} setCamera=${setCamera} act=${act} />
      ${saved && !workspace.projects.length && !workspace.bots.length && html`<p class="welcome">Add a project to this workspace to start, and a bot to work on it.</p>`}
      <div class="tools">
        <span class="group">
          <button type="button" class="tool-icon" aria-label="Zoom out" title="Zoom out" onClick=${() => zoom(1 / 1.25)}><${MinusIcon} /></button>
          <button type="button" title="Back to 100%" onClick=${() => zoom(1 / camera.z)}>${Math.round(camera.z * 100)}%</button>
          <button type="button" class="tool-icon" aria-label="Zoom in" title="Zoom in" onClick=${() => zoom(1.25)}><${PlusIcon} /></button>
        </span>
        <button type="button" class="tool-icon" aria-label="See everything" title="See everything" onClick=${() => show(bounds(nodes), 1)}><${FitViewIcon} /></button>
        <button type="button" class="tool-icon" aria-label="Tidy up" title="Tidy up — forget positions and arrange everything again" onClick=${tidy}><${GridIcon} /></button>
      </div>
    </div>
    ${bot && html`<${BotPanel} key=${bot.id} bot=${bot} projects=${projects} defaults=${home} catalog=${catalog} refreshModels=${refreshModels} act=${act} onClose=${() => setSelected(null)} />`}
    ${task && html`<${TaskPanel} key=${task.id} task=${task} now=${now} act=${act} what=${again && again.id === task.id && again.what} onClose=${() => setSelected(null)}
      onChat=${t => act.openChat(chats["chat:" + t.chat_id].board, t.chat_id, chats["chat:" + t.chat_id].title)} />`}`;
}

// Tasks that no conversation started and whose directory is in no workspace show in the first one.
function tasksOf(tasks, home, workspace) {
  const somewhere = new Set(home.workspaces.flatMap(w => w.projects));
  return tasks.flatMap(t => t.chat_id || somewhere.has(t.project) ? [t]
    : workspace.id === home.workspaces[0].id ? [{ ...t, project: 0 }] : []);
}

function App() {
  const [{ tasks, now }, offline, setState] = usePoll("/api/state", 1500, { tasks: [], now: 0 });
  const [home, , setHome] = usePoll("/api/home", 2000, { workspaces: [], projects: [], active: [] });
  const [catalog, setCatalog] = useState({ models: [], providers: [], agents: [], loading: false });
  const [problem, setProblem] = useState("");
  const [chosen, setChosen] = useState(+localStorage.getItem("workspace"));
  const [request, setRequest] = useState(null);
  const [open, setOpen] = useState(new Set()); // windows of the workspace on screen
  const [showUsage, setShowUsage] = useState(false);
  const modelsTimer = useRef();
  const workspace = home.workspaces.find(w => w.id === chosen) || home.workspaces[0];

  const loadModels = (refresh = false) => {
    clearTimeout(modelsTimer.current);
    api(refresh ? "/api/models?refresh=1" : "/api/models").then(r => {
      setCatalog({ models: r.models || [], providers: r.providers || [], agents: r.agents || [], loading: !!r.loading });
      if (r.loading) modelsTimer.current = setTimeout(() => loadModels(false), 700);
    }, () => {});
  };
  useEffect(() => {
    loadModels(false);
    return () => clearTimeout(modelsTimer.current);
  }, []);
  const act = {
    problem: setProblem,
    reload: async () => {
      const [h, s] = await Promise.all([api("/api/home"), api("/api/state")]);
      setHome(h);
      setState(s);
    },
    go: (id, what) => {
      localStorage.setItem("workspace", id);
      setChosen(id);
      setRequest(what ? { ...what, workspace: id } : null);
    },
  };
  useEffect(() => { // the project asked for by `mico open`
    const project = +sessionStorage.getItem("project");
    if (!workspace || !project) return;
    sessionStorage.removeItem("project");
    const holds = w => w.projects.includes(project);
    const found = holds(workspace) ? workspace : home.workspaces.find(holds);
    if (found) act.go(found.id, { board: "project:" + project });
  }, [!!workspace]);
  const label = a => {
    const w = home.workspaces.find(w => w.id === a.workspace), b = w && w.bots.find(b => b.id === a.bot), p = home.projects.find(p => p.id === a.project);
    return [home.workspaces.length > 1 && w && w.name, b ? b.name : p && nameOf(p.path)].filter(Boolean).join(" / ");
  };

  return html`
    <header>
      <strong>mico</strong>
      ${home.active.filter(a => a.activity === "waiting").map(a => html`<button key=${a.chat} class="waiting" title=${a.title}
        onClick=${() => act.go(a.workspace, { board: a.bot ? "bot:" + a.bot : "project:" + a.project, chat: a.chat, title: a.title })}>${label(a)} needs your answer</button>`)}
      ${(offline || problem) && html`<span class="problem">${offline || problem}</span>`}
      <button type="button" class=${showUsage ? "usage-btn active" : "usage-btn"}
        aria-label="Usage & Quotas" title="Usage & Quotas" onClick=${() => setShowUsage(v => !v)}><${UsageIcon} /></button>
    </header>
    <main>
      ${workspace && html`
        <${Sidebar} home=${home} current=${workspace.id} act=${act} isOpen=${id => open.has("chat:" + id)} />
        <${Workspace} key=${workspace.id} workspace=${workspace} home=${home} tasks=${tasksOf(tasks, home, workspace)} now=${now}
          catalog=${catalog} refreshModels=${() => loadModels(true)}
          request=${request && request.workspace === workspace.id ? request : null} onDone=${() => setRequest(null)}
          onOpen=${setOpen} reload=${act.reload} onProblem=${setProblem} />`}
      ${showUsage && html`<${UsagePanel} onClose=${() => setShowUsage(false)} />`}
    </main>
    <datalist id="models">${catalog.models.map(m => html`<option key=${m} value=${m} />`)}</datalist>`;
}

render(html`<${App} />`, document.body);
