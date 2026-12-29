// The sidebar: the workspaces, and the projects and conversations of the one on screen.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { openContextMenu } from "./contextmenu.js";
import { copyText } from "./copy.js";
import { BranchIcon, ConfirmDelete, Dot, Icon, nameOf, summary, wtLabel, wtTitle } from "./canvas.js";

const LIST_MS = 4000;

const PlusIcon = () => html`<${Svg} name="plus" size=${14} />`;

const ChevronIcon = ({ open }) => html`<${Svg} name=${open ? "chevron-down" : "chevron-right"} size=${14} />`;

const MoreIcon = () => html`<${Svg} name="more" size=${14} />`;

// Inline form with one field. submit throws to keep the form open.
function Ask({ open = true, field, placeholder, value, action, options, submit, act, onClose }) {
  const input = useRef();
  useEffect(() => {
    if (open && input.current) {
      input.current.focus();
      input.current.select();
    }
  }, [open]);
  if (!open) return null;
  const close = () => { act.problem(""); if (onClose) onClose(); };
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

function WorktreeGroup({ board, wt, chats, active, go, renderChatRow }) {
  const key = "fold wt:" + board + ":" + wt.path;
  const [open, setOpen] = useState(localStorage.getItem(key) !== "1");
  const toggle = () => { localStorage.setItem(key, open ? "1" : "0"); setOpen(!open); };
  const wtActivity = summary(active.filter(a => chats.some(c => c.id === a.chat)));
  return html`<div class="side-wt">
    <div class="side-wt-head" title=${wtTitle(wt)}
      onContextMenu=${e => openContextMenu(e, [
        { label: open ? "Collapse" : "Expand", icon: open ? "chevron-down" : "chevron-right", onSelect: toggle },
        { label: "New conversation in " + wtLabel(wt), icon: "chat-new", onSelect: () => go({ cwd: wt.path, create: true }) },
        { label: "Copy path", icon: "file", onSelect: () => copyText(wt.path) },
      ])}>
      <${Icon} cls="side-wt-fold" label=${open ? "Collapse worktree" : "Expand worktree"} onClick=${toggle}>
        <${ChevronIcon} open=${open} />
      </${Icon}>
      <button type="button" class="side-wt-toggle" onClick=${toggle}>
        <${BranchIcon} />
        <span class="side-wt-name">${wtLabel(wt)}</span>
        ${wt.main && html`<span class="wt-main-tag">main</span>`}
        ${!open && html`<${Dot} activity=${wtActivity} />`}
      </button>
      <${Icon} cls="side-wt-add" label=${"New conversation in " + wtLabel(wt)} onClick=${() => go({ cwd: wt.path, create: true })}>
        <${PlusIcon} />
      </${Icon}>
    </div>
    ${open && html`<div class="side-wt-chats">
      ${chats.map(c => renderChatRow(c, c.cwd || wt.path))}
      ${!chats.length && html`<span class="item empty">no conversations yet</span>`}
    </div>`}
  </div>`;
}

// version changes when a conversation starts or ends, to reload without waiting.
function Board({ workspace, board, path, name, title, worktrees, active, version, isOpen, plugins, act }) {
  const [expanded, setExpanded] = useState(localStorage.getItem("fold " + board) !== "1");
  const [chats, setChats] = useState([]);
  useEffect(() => {
    if (!expanded) return;
    let timer, stopped = false;
    const load = async () => {
      const r = await api(path).catch(() => null);
      if (stopped) return;
      if (r) setChats(r.chats);
      if (!document.hidden) {
        clearTimeout(timer);
        timer = setTimeout(load, LIST_MS);
      }
    };
    const onVis = () => {
      clearTimeout(timer);
      if (!document.hidden && !stopped) load();
    };
    document.addEventListener("visibilitychange", onVis);
    load();
    return () => {
      stopped = true;
      clearTimeout(timer);
      document.removeEventListener("visibilitychange", onVis);
    };
  }, [expanded, version]);
  const fold = () => { localStorage.setItem("fold " + board, expanded ? "1" : ""); setExpanded(!expanded); };
  const state = id => (active.find(a => a.chat === id) || {}).activity;
  const go = what => act.go(workspace, { board, ...what });
  const renderChatRow = (c, cwd) => html`<div key=${c.id} class="side-chat-row"
    onContextMenu=${e => openContextMenu(e, [
      { label: "Open conversation", icon: "chat", onSelect: () => go({ chat: c.id, title: c.title, ...(cwd ? { cwd } : {}) }) },
      { sep: true },
      {
        label: "Delete conversation",
        icon: "trash",
        danger: true,
        confirm: true,
        onSelect: async () => {
          if (await act.removeChat(c.id)) setChats(prev => prev.filter(x => x.id !== c.id));
        },
      },
    ])}>
    <button type="button" class=${"item" + (isOpen(c.id) ? " open" : "")} title=${c.title}
      onClick=${() => go({ chat: c.id, title: c.title, ...(cwd ? { cwd } : {}) })}>
      <${Dot} activity=${state(c.id)} />${c.title || "(no text)"}
    </button>
    <${ConfirmDelete} cls="side-chat-del" resetKey=${c.id}
      onConfirm=${async () => {
        if (await act.removeChat(c.id)) setChats(prev => prev.filter(x => x.id !== c.id));
      }} />
  </div>`;
  const hasWorktrees = worktrees && worktrees.length > 0;
  let groups;
  if (expanded && hasWorktrees) {
    let mainIdx = worktrees.findIndex(wt => wt.main);
    if (mainIdx < 0) mainIdx = 0;
    groups = worktrees.map(() => []);
    for (const c of chats) {
      let wi = c.cwd ? worktrees.findIndex(wt => wt.path === c.cwd) : -1;
      if (wi < 0) wi = mainIdx;
      groups[wi].push(c);
    }
  }
  const boardMenu = e => {
    const items = [
      { label: expanded ? "Collapse" : "Expand", icon: expanded ? "chevron-down" : "chevron-right", onSelect: fold },
      { label: "New conversation", icon: "chat-new", onSelect: () => go({ create: true }) },
    ];
    if (board.startsWith("bot:")) {
      items.push(
        { label: "Bot settings", icon: "sliders", onSelect: () => go({ details: true }) },
        { label: "Create plan", icon: "plan", onSelect: () => go({ newPlan: true }) },
        { label: "New sketch", icon: "sketch", onSelect: () => go({ newSketch: true }) },
        { label: "New widget", icon: "widget", onSelect: () => go({ newWidget: true }) },
        ...(plugins || []).map(p => ({ label: "New " + (p.title || p.id), icon: "block-extension", onSelect: () => go({ newPlugin: p.id }) })),
      );
    } else if (board.startsWith("project:")) {
      const projId = board.slice(8);
      items.push(
        { label: "Copy path", icon: "file", onSelect: () => copyText(title) },
        {
          label: "Remove from workspace",
          icon: "close",
          danger: true,
          confirm: true,
          onSelect: async () => {
            try {
              await api("/api/workspaces/" + workspace + "/projects/" + projId + "/remove", {});
              act.problem("");
              await act.reload();
            } catch (err) {
              act.problem(err.message);
            }
          },
        },
      );
    }
    openContextMenu(e, items);
  };
  return html`<section>
    <div class="row" onContextMenu=${boardMenu}>
      <${Icon} label=${expanded ? "Hide the conversations" : "Show the conversations"} onClick=${fold}>
        <${ChevronIcon} open=${expanded} />
      </${Icon}>
      <button class="name" title=${title} onClick=${() => go({})}>
        ${!expanded && html`<${Dot} activity=${summary(active)} />`}${name}</button>
      <${Icon} label="New conversation" onClick=${() => go({ create: true })}>
        <${PlusIcon} />
      </${Icon}>
    </div>
    ${expanded && hasWorktrees && worktrees.map((wt, wi) => html`<${WorktreeGroup} key=${wt.path}
      board=${board} wt=${wt} chats=${groups[wi]} active=${active} go=${go} renderChatRow=${renderChatRow} />`)}
    ${expanded && !hasWorktrees && chats.map(c => renderChatRow(c))}
    ${expanded && !hasWorktrees && !chats.length && html`<span class="item">no conversations yet</span>`}
  </section>`;
}

function Workspace({ workspace, home, current, isOpen, chatListVersion, act }) {
  const { id, name } = workspace, active = home.active.filter(a => a.workspace === id);
  const [expanded, setExpanded] = useState(() => {
    const saved = localStorage.getItem("fold workspace:" + id);
    if (saved === "1") return false;
    if (saved === "0") return true;
    return current;
  });
  const [editing, setEditing] = useState(false);
  const [addingBot, setAddingBot] = useState(false);
  const [addingProject, setAddingProject] = useState(false);
  useEffect(() => {
    if (!current) {
      setAddingBot(false);
      setAddingProject(false);
    }
  }, [current]);
  const toggle = () => {
    localStorage.setItem("fold workspace:" + id, expanded ? "1" : "0");
    setExpanded(!expanded);
  };
  const expand = () => {
    localStorage.setItem("fold workspace:" + id, "0");
    setExpanded(true);
  };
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
  return html`<div class=${"workspace" + (current ? " current" : "") + (expanded ? " expanded" : "")}>
    <div class="row" onContextMenu=${e => openContextMenu(e, [
      { label: expanded ? "Collapse" : "Expand", icon: expanded ? "chevron-down" : "chevron-right", onSelect: toggle },
      { label: "New bot", icon: "bot-bot", onSelect: () => { if (!current) act.go(id); expand(); setAddingBot(true); } },
      { label: "Add project", icon: "project", onSelect: () => { if (!current) act.go(id); expand(); setAddingProject(true); } },
      { label: "Rename workspace", icon: "edit", onSelect: () => setEditing(true) },
      ...(home.workspaces.length > 1 ? [
        { sep: true },
        { label: "Remove workspace", icon: "trash", danger: true, confirm: true, onSelect: remove },
      ] : []),
    ])}>
      <${Icon} label=${expanded ? "Collapse workspace" : "Expand workspace"} onClick=${toggle}>
        <${ChevronIcon} open=${expanded} />
      </${Icon}>
      <button class="name" aria-current=${current ? "true" : undefined} title=${name}
        onClick=${() => { if (!current) { act.go(id); expand(); } else toggle(); }}>
        <${Dot} activity=${summary(active)} />${name}</button>
      <${Icon} label=${"Rename or remove " + name} active=${editing} onClick=${() => setEditing(!editing)}>
        <${MoreIcon} />
      </${Icon}>
    </div>
    ${editing && html`<div class="edit">
      <${Ask} field="Workspace name" value=${name} action="Rename" act=${act} onClose=${() => setEditing(false)}
        submit=${async v => { await api("/api/workspaces/" + id, { name: v }); await act.reload(); }} />
      ${home.workspaces.length > 1 && html`<button class="danger" onClick=${remove}>Remove workspace</button>
        <small>Conversations, tasks and files are kept.</small>`}
    </div>`}
    ${expanded && html`
      <div class="side-subhead">
        <h3>bots</h3>
        <${Icon} label="New bot" active=${addingBot}
          onClick=${() => { if (addingBot) act.problem(""); setAddingBot(v => !v); }}>
          <${PlusIcon} />
        </${Icon}>
      </div>
      <${Ask} open=${addingBot} field="Bot name" placeholder="name" action="Create" act=${act}
        onClose=${() => setAddingBot(false)}
        submit=${async v => {
          const r = await api(`/api/workspaces/${id}/bots`, { name: v });
          await act.reload();
          act.go(id, { board: "bot:" + r.id, details: true });
        }} />
      ${workspace.bots.map(b => {
        const mine = active.filter(a => a.bot === b.id);
        return html`<${Board} key=${"bot:" + b.id} workspace=${id} board=${"bot:" + b.id} path=${`/api/bots/${b.id}/chats`}
          name=${b.name} title=${b.name} active=${mine} version=${mine.map(a => a.chat).join() + ":" + chatListVersion} isOpen=${isOpen} plugins=${home.plugins} act=${act} />`;
      })}
      <div class="side-subhead">
        <h3>projects</h3>
        <${Icon} label="Add project" active=${addingProject}
          onClick=${() => { if (addingProject) act.problem(""); setAddingProject(v => !v); }}>
          <${PlusIcon} />
        </${Icon}>
      </div>
      <${Ask} open=${addingProject} field="Project directory" placeholder="/full/path/of/the/project" action="Add" act=${act}
        onClose=${() => setAddingProject(false)}
        options=${home.projects.filter(p => !workspace.projects.includes(p.id)).map(p => p.path)}
        submit=${async v => {
          const r = await api("/api/projects", { path: v, workspace: id });
          await act.reload();
          act.go(id, { board: "project:" + r.id });
        }} />
      ${projects.map(p => {
        const mine = active.filter(a => !a.bot && a.project === p.id);
        return html`<${Board} key=${"project:" + p.id} workspace=${id} board=${"project:" + p.id} path=${`/api/workspaces/${id}/projects/${p.id}/chats`}
          name=${nameOf(p.path)} title=${p.path} worktrees=${p.worktrees} active=${mine} version=${mine.map(a => a.chat).join() + ":" + chatListVersion} isOpen=${isOpen} act=${act} />`;
      })}`}
  </div>`;
}

export function Sidebar({ home, current, open, isOpen, chatListVersion = 0, act }) {
  const [addingWorkspace, setAddingWorkspace] = useState(false);
  return html`<nav class=${"side" + (open ? " open" : "")} aria-label="Workspaces">
    <div class="side-head">
      <h2>workspaces</h2>
      <${Icon} label="New workspace" active=${addingWorkspace}
        onClick=${() => { if (addingWorkspace) act.problem(""); setAddingWorkspace(v => !v); }}>
        <${PlusIcon} />
      </${Icon}>
    </div>
    <${Ask} open=${addingWorkspace} field="Workspace name" placeholder="name" action="Create" act=${act}
      onClose=${() => setAddingWorkspace(false)}
      submit=${async v => {
        const r = await api("/api/workspaces", { name: v });
        await act.reload();
        act.go(r.id);
      }} />
    ${home.workspaces.map(w => html`<${Workspace} key=${w.id} workspace=${w} home=${home} current=${w.id === current}
      isOpen=${isOpen} chatListVersion=${chatListVersion} act=${act} />`)}
  </nav>`;
}
