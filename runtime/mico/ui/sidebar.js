// The sidebar: every project and its conversations, on the canvas or not.
import { html, useState, useEffect } from "./vendor/preact.js";
import { api } from "./api.js";
import { Dot, Icon, nameOf } from "./canvas.js";

const LIST_MS = 4000;

function AddProject({ act }) {
  const [adding, setAdding] = useState(false);
  if (!adding) return html`<button onClick=${() => setAdding(true)}>add project</button>`;
  const add = async e => {
    e.preventDefault();
    try {
      const { id } = await api("/api/projects", { path: new FormData(e.currentTarget).get("path").trim() });
      act.problem("");
      setAdding(false);
      act.added(id);
    } catch (err) {
      act.problem(err.message);
    }
  };
  return html`<form onSubmit=${add} onKeyDown=${e => { if (e.key === "Escape") setAdding(false); }}>
    <input name="path" aria-label="Project directory" placeholder="/full/path/of/the/project" ref=${el => el && !el.value && el.focus()} />
    <div><button>Add</button> <button type="button" onClick=${() => { setAdding(false); act.problem(""); }}>Cancel</button></div>
  </form>`;
}

// version changes when a conversation starts or ends, to reload without waiting.
function Project({ project, active, version, isOpen, act }) {
  const [expanded, setExpanded] = useState(localStorage.getItem("fold " + project.id) !== "1");
  const [chats, setChats] = useState([]);
  useEffect(() => {
    if (!expanded) return;
    let timer, stopped = false;
    const load = async () => {
      const r = await api(`/api/projects/${project.id}/chats`).catch(() => null);
      if (stopped) return;
      if (r) setChats(r.chats);
      timer = setTimeout(load, LIST_MS);
    };
    load();
    return () => { stopped = true; clearTimeout(timer); };
  }, [expanded, version]);
  const fold = () => { localStorage.setItem("fold " + project.id, expanded ? "1" : ""); setExpanded(!expanded); };
  const state = id => (active.find(a => a.chat === id) || {}).activity;
  const summary = active.some(a => a.activity === "waiting") ? "waiting" : active.length ? "busy" : null;
  return html`<section>
    <div class="row">
      <${Icon} label=${expanded ? "Hide the conversations" : "Show the conversations"} sign=${expanded ? "▾" : "▸"} onClick=${fold} />
      <button class="name" title=${project.path} onClick=${() => act.showProject(project.id)}>
        ${!expanded && html`<${Dot} activity=${summary} />`}${nameOf(project.path)}</button>
      <${Icon} label="New conversation" sign="+" onClick=${() => act.newChat(project.id)} />
    </div>
    ${expanded && chats.map(c => html`<button key=${c.id} class=${"item" + (isOpen(c.id) ? " open" : "")} title=${c.title}
      onClick=${() => act.openChat(project.id, c.id, c.title)}><${Dot} activity=${state(c.id)} />${c.title || "(no text)"}</button>`)}
    ${expanded && !chats.length && html`<span class="item">no conversations yet</span>`}
  </section>`;
}

export function Sidebar({ projects, active, isOpen, act }) {
  // By id, not by last use: things must not move under the pointer.
  return html`<nav class="side" aria-label="Projects">
    <h2>projects</h2>
    ${[...projects].sort((a, b) => a.id - b.id).map(p => {
      const mine = active.filter(a => a.project === p.id);
      return html`<${Project} key=${p.id} project=${p} active=${mine} version=${mine.map(a => a.chat).join()} isOpen=${isOpen} act=${act} />`;
    })}
    <${AddProject} act=${act} />
  </nav>`;
}
