// The sidebar: the workspaces, and the projects and conversations of the one on screen.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { Dot, Icon, nameOf, summary } from "./canvas.js";

const LIST_MS = 4000;

// A button that turns into a form with one field. submit throws to keep the form open.
function Ask({ label, field, placeholder, value, action, options, submit, act, onClose }) {
  const [open, setOpen] = useState(!label), input = useRef();
  useEffect(() => { if (open) input.current.select(); }, [open]);
  if (!open) return html`<button onClick=${() => setOpen(true)}>${label}</button>`;
  const close = () => { act.problem(""); if (label) setOpen(false); if (onClose) onClose(); };
  const send = async e => {
    e.preventDefault();
    try {
      await submit(new FormData(e.currentTarget).get("value").trim());
      close();
    } catch (err) {
      act.problem(err.message);
    }
  };
  return html`<form onSubmit=${send} onKeyDown=${e => { if (e.key === "Escape") close(); }}>
    <input name="value" aria-label=${field} placeholder=${placeholder} defaultValue=${value} list=${options && "known"} ref=${input} />
    ${options && html`<datalist id="known">${options.map(o => html`<option key=${o} value=${o} />`)}</datalist>`}
    <div><button>${action}</button> <button type="button" onClick=${close}>Cancel</button></div>
  </form>`;
}

// version changes when a conversation starts or ends, to reload without waiting.
function Board({ workspace, board, path, name, title, active, version, isOpen, act }) {
  const [expanded, setExpanded] = useState(localStorage.getItem("fold " + board) !== "1");
  const [chats, setChats] = useState([]);
  useEffect(() => {
    if (!expanded) return;
    let timer, stopped = false;
    const load = async () => {
      const r = await api(path).catch(() => null);
      if (stopped) return;
      if (r) setChats(r.chats);
      timer = setTimeout(load, LIST_MS);
    };
    load();
    return () => { stopped = true; clearTimeout(timer); };
  }, [expanded, version]);
  const fold = () => { localStorage.setItem("fold " + board, expanded ? "1" : ""); setExpanded(!expanded); };
  const state = id => (active.find(a => a.chat === id) || {}).activity;
  const go = what => act.go(workspace, { board, ...what });
  return html`<section>
    <div class="row">
      <${Icon} label=${expanded ? "Hide the conversations" : "Show the conversations"} sign=${expanded ? "▾" : "▸"} onClick=${fold} />
      <button class="name" title=${title} onClick=${() => go({})}>
        ${!expanded && html`<${Dot} activity=${summary(active)} />`}${name}</button>
      <${Icon} label="New conversation" sign="+" onClick=${() => go({ create: true })} />
    </div>
    ${expanded && chats.map(c => html`<button key=${c.id} class=${"item" + (isOpen(c.id) ? " open" : "")} title=${c.title}
      onClick=${() => go({ chat: c.id, title: c.title })}><${Dot} activity=${state(c.id)} />${c.title || "(no text)"}</button>`)}
    ${expanded && !chats.length && html`<span class="item">no conversations yet</span>`}
  </section>`;
}

function Workspace({ workspace, home, current, isOpen, act }) {
  const [editing, setEditing] = useState(false);
  const { id, name } = workspace, active = home.active.filter(a => a.workspace === id);
  const remove = async () => {
    try {
      await api(`/api/workspaces/${id}/remove`, {});
      act.problem("");
      await act.reload();
    } catch (e) {
      act.problem(e.message);
    }
  };
  // By id, not by last use: things must not move under the pointer.
  const projects = workspace.projects.map(p => home.projects.find(q => q.id === p)).filter(Boolean);
  return html`<div class=${"workspace" + (current ? " current" : "")}>
    <div class="row">
      <button class="name" aria-current=${current ? "true" : undefined} title=${name} onClick=${() => act.go(id)}>
        <${Dot} activity=${summary(active)} />${name}</button>
      <${Icon} label=${"Rename or remove " + name} sign="…" onClick=${() => setEditing(!editing)} />
    </div>
    ${editing && html`<div class="edit">
      <${Ask} field="Workspace name" value=${name} action="Rename" act=${act} onClose=${() => setEditing(false)}
        submit=${async v => { await api("/api/workspaces/" + id, { name: v }); await act.reload(); }} />
      ${home.workspaces.length > 1 && html`<button class="danger" onClick=${remove}>Remove workspace</button>
        <small>Conversations, tasks and files are kept.</small>`}
    </div>`}
    ${current && html`
      <h3>bots</h3>
      ${workspace.bots.map(b => {
        const mine = active.filter(a => a.bot === b.id);
        return html`<${Board} key=${"bot:" + b.id} workspace=${id} board=${"bot:" + b.id} path=${`/api/bots/${b.id}/chats`}
          name=${b.name} title=${b.name} active=${mine} version=${mine.map(a => a.chat).join()} isOpen=${isOpen} act=${act} />`;
      })}
      <${Ask} label="new bot" field="Bot name" placeholder="name" action="Create" act=${act}
        submit=${async v => {
          const r = await api(`/api/workspaces/${id}/bots`, { name: v });
          await act.reload();
          act.go(id, { board: "bot:" + r.id, details: true });
        }} />
      <h3>projects</h3>
      ${projects.map(p => {
        const mine = active.filter(a => !a.bot && a.project === p.id);
        return html`<${Board} key=${"project:" + p.id} workspace=${id} board=${"project:" + p.id} path=${`/api/workspaces/${id}/projects/${p.id}/chats`}
          name=${nameOf(p.path)} title=${p.path} active=${mine} version=${mine.map(a => a.chat).join()} isOpen=${isOpen} act=${act} />`;
      })}
      <${Ask} label="add project" field="Project directory" placeholder="/full/path/of/the/project" action="Add" act=${act}
        options=${home.projects.filter(p => !workspace.projects.includes(p.id)).map(p => p.path)}
        submit=${async v => {
          const r = await api("/api/projects", { path: v, workspace: id });
          await act.reload();
          act.go(id, { board: "project:" + r.id });
        }} />`}
  </div>`;
}

export function Sidebar({ home, current, isOpen, act }) {
  return html`<nav class="side" aria-label="Workspaces">
    <h2>workspaces</h2>
    ${home.workspaces.map(w => html`<${Workspace} key=${w.id} workspace=${w} home=${home} current=${w.id === current}
      isOpen=${isOpen} act=${act} />`)}
    <${Ask} label="new workspace" field="Workspace name" placeholder="name" action="Create" act=${act}
      submit=${async v => {
        const r = await api("/api/workspaces", { name: v });
        await act.reload();
        act.go(r.id);
      }} />
  </nav>`;
}
