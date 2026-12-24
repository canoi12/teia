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

const fresh = {}; // workspace -> windows without a conversation yet, which only exist in this page
const isNew = key => key.startsWith("new:");

// Saved positions and open windows. Changes show at once and are stored when `save` is called.
function useLayout(workspace, onProblem) {
  const [saved, setSaved] = useState(null);
  const [chats, setChats] = useState({}); // window key -> { project, title }
  const now = useRef({}), dirty = useRef(new Set());
  const path = `/api/workspaces/${workspace}/layout`;
  useEffect(() => {
    let timer, stopped = false;
    const load = () => api(path).then(r => {
      if (stopped) return;
      const kept = fresh[workspace] || { items: {}, chats: {} };
      now.current = { ...r.items, ...kept.items };
      setChats({ ...Object.fromEntries(Object.entries(r.chats).map(([id, c]) => ["chat:" + id, c])), ...kept.chats });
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

// The canvas of one workspace. request is what the sidebar asked to see: { project, chat?, title?, create? }.
function Workspace({ workspace, home, tasks, now, request, onDone, onOpen, reload, onProblem }) {
  const id = workspace.id, cameraKey = "camera " + id;
  const { saved, now: current, chats, setChats, change, save } = useLayout(id, onProblem);
  const [camera, setCamera] = useState(storedCamera(cameraKey) || { x: 40, y: 20, z: 1 });
  const [selected, setSelected] = useState(null);
  const [order, setOrder] = useState({});
  const [all, setAll] = useState({}); // windows that show every task
  const view = useRef(), top = useRef(0), target = useRef(null), first = useRef(!storedCamera(cameraKey));
  const projects = home.projects.filter(p => workspace.projects.includes(p.id));
  const { nodes, links } = saved ? layout({ projects, tasks, chats, saved, all }) : { nodes: [], links: [] };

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
  const openWindow = (key, project, title, patch) => {
    setChats(c => ({ ...c, [key]: { project, title } }));
    change({
      [key]: { open: true, min: false, at: Date.now(), ...patch },
      ...(current.current["project:" + project] || {}).min && { ["project:" + project]: { min: false } },
    });
    raise(key);
  };
  const act = {
    change, save, raise, select: setSelected,
    pin: node => change(pinNeighbours(node, nodes, current.current), false),
    toggleAll: key => setAll(a => ({ ...a, [key]: !a[key] })),
    title: (id, title) => setChats(c => (c["chat:" + id] || {}).title === title ? c : { ...c, ["chat:" + id]: { ...c["chat:" + id], title } }),
    newChat: project => { const key = "new:" + ++windows; openWindow(key, project, ""); goTo(key); },
    openChat: (project, id, title) => {
      const key = "chat:" + id;
      openWindow(key, project, title, (current.current[key] || {}).open && { at: current.current[key].at });
      goTo(key);
    },
    created: (key, id) => {
      const place = current.current[key];
      openWindow("chat:" + id, chats[key].project, "", place);
      change({ [key]: null });
    },
    closeChat: key => change({ [key]: isNew(key) ? null : { open: false } }),
    showTask: id => { setSelected("task:" + id); if (nodes.some(n => n.key === "task:" + id)) goTo("task:" + id); },
    removeProject: async project => {
      try {
        await api(`/api/workspaces/${id}/projects/${project}/remove`, {});
        onProblem("");
        await reload();
      } catch (e) {
        onProblem(e.message);
      }
    },
  };
  useEffect(() => {
    if (!request || !saved || !workspace.projects.includes(request.project)) return;
    onDone();
    if (request.create) act.newChat(request.project);
    else if (request.chat) act.openChat(request.project, request.chat, request.title || "");
    else goTo("project:" + request.project);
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
  const task = selected && tasks.find(t => "task:" + t.id === selected);

  return html`<div class="stage">
      <${Canvas} view=${view} nodes=${nodes} links=${links} now=${now} selected=${selected} order=${order} chats=${chats}
        workspace=${id} active=${home.active} defaults=${home} camera=${camera} setCamera=${setCamera} act=${act} />
      ${saved && !workspace.projects.length && html`<p class="welcome">Add the directory of a project to this workspace to start.</p>`}
      <div class="tools">
        <span class="group">
          <button aria-label="Zoom out" onClick=${() => zoom(1 / 1.25)}>–</button>
          <button title="Back to 100%" onClick=${() => zoom(1 / camera.z)}>${Math.round(camera.z * 100)}%</button>
          <button aria-label="Zoom in" onClick=${() => zoom(1.25)}>+</button>
        </span>
        <button onClick=${() => show(bounds(nodes), 1)}>see everything</button>
        <button title="Forget the positions and arrange everything again" onClick=${tidy}>tidy up</button>
      </div>
    </div>
    <${Panel} task=${task} now=${now} onClose=${() => setSelected(null)}
      onChat=${t => act.openChat(t.project, t.chat_id, (chats["chat:" + t.chat_id] || {}).title || "")} />`;
}

// Tasks that no conversation started and whose directory is in no workspace show in the first one.
function tasksOf(tasks, home, workspace) {
  const somewhere = new Set(home.workspaces.flatMap(w => w.projects));
  return tasks.flatMap(t => t.chat_id || somewhere.has(t.project) ? [t]
    : workspace.id === home.workspaces[0].id ? [{ ...t, project: 0 }] : []);
}

function App() {
  const [{ tasks, now }, offline] = usePoll("/api/state", 1500, { tasks: [], now: 0 });
  const [home, , setHome] = usePoll("/api/home", 2000, { workspaces: [], projects: [], active: [] });
  const [models, setModels] = useState([]);
  const [problem, setProblem] = useState("");
  const [chosen, setChosen] = useState(+localStorage.getItem("workspace"));
  const [request, setRequest] = useState(null);
  const [open, setOpen] = useState(new Set()); // windows of the workspace on screen
  const workspace = home.workspaces.find(w => w.id === chosen) || home.workspaces[0];

  useEffect(() => {
    let timer;
    const load = () => api("/api/models").then(r => { setModels(r.models); if (r.loading) timer = setTimeout(load, 700); }, () => {});
    load();
    return () => clearTimeout(timer);
  }, []);
  const act = {
    problem: setProblem,
    reload: async () => setHome(await api("/api/home")),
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
    if (found) act.go(found.id, { project });
  }, [!!workspace]);
  const label = a => {
    const w = home.workspaces.find(w => w.id === a.workspace), p = home.projects.find(p => p.id === a.project);
    return [home.workspaces.length > 1 && w && w.name, p && nameOf(p.path)].filter(Boolean).join(" / ");
  };

  return html`
    <header>
      <strong>mico</strong>
      ${home.active.filter(a => a.activity === "waiting").map(a => html`<button key=${a.chat} class="waiting" title=${a.title}
        onClick=${() => act.go(a.workspace, { project: a.project, chat: a.chat, title: a.title })}>${label(a)} needs your answer</button>`)}
      ${(offline || problem) && html`<span class="problem">${offline || problem}</span>`}
    </header>
    <main>
      ${workspace && html`
        <${Sidebar} home=${home} current=${workspace.id} act=${act} isOpen=${id => open.has("chat:" + id)} />
        <${Workspace} key=${workspace.id} workspace=${workspace} home=${home} tasks=${tasksOf(tasks, home, workspace)} now=${now}
          request=${request && request.workspace === workspace.id ? request : null} onDone=${() => setRequest(null)}
          onOpen=${setOpen} reload=${act.reload} onProblem=${setProblem} />`}
    </main>
    <datalist id="models">${models.map(m => html`<option key=${m} value=${m} />`)}</datalist>`;
}

render(html`<${App} />`, document.body);
