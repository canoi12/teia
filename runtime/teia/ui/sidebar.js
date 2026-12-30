// The sidebar: the workspaces, and the projects and conversations of the one on screen.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { openContextMenu } from "./contextmenu.js";
import { botCatalog } from "./catalog.js";
import { copyText } from "./copy.js";
import {
  BotAvatar, BranchIcon, ConfirmDelete, Dot, FolderIcon, Icon,
  botHue, nameOf, shortModel, summary, wtLabel, wtTitle,
} from "./canvas.js";

const LIST_MS = 4000;

const PlusIcon = () => html`<${Svg} name="plus" size=${14} />`;

const ChevronIcon = ({ open }) => html`<${Svg} name=${open ? "chevron-down" : "chevron-right"} size=${14} />`;

const MoreIcon = () => html`<${Svg} name="more" size=${14} />`;

const SearchIcon = () => html`<${Svg} name="search" size=${13} />`;

const CloseIcon = () => html`<${Svg} name="close" size=${12} />`;

function shortTime(ms) {
  if (!ms) return "";
  const d = new Date(ms);
  if (isNaN(d)) return "";
  const now = new Date();
  if (d.toDateString() === now.toDateString()) {
    return d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  }
  const yest = new Date(now);
  yest.setDate(now.getDate() - 1);
  if (d.toDateString() === yest.toDateString()) return "Yesterday";
  const diffDays = (now - d) / 86400000;
  if (diffDays > 0 && diffDays < 6) {
    return d.toLocaleDateString([], { weekday: "short" });
  }
  return d.toLocaleDateString([], {
    day: "numeric",
    month: "short",
    ...(d.getFullYear() === now.getFullYear() ? {} : { year: "2-digit" }),
  });
}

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
function Board({ workspace, board, path, name, title, bot, worktrees, active, version, isOpen, query, home, act }) {
  const [expanded, setExpanded] = useState(localStorage.getItem("fold " + board) !== "1");
  const [chats, setChats] = useState([]);
  const needle = (query || "").trim().toLowerCase();
  const shouldLoad = expanded || !!needle;
  useEffect(() => {
    if (!shouldLoad) return;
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
  }, [shouldLoad, version]);
  const fold = () => { localStorage.setItem("fold " + board, expanded ? "1" : ""); setExpanded(!expanded); };
  const state = id => (active.find(a => a.chat === id) || {}).activity;
  const boardActivity = summary(active);
  const go = what => act.go(workspace, { board, ...what });

  const boardMatches = !needle
    || (name || "").toLowerCase().includes(needle)
    || (title || "").toLowerCase().includes(needle)
    || (bot && bot.label && bot.label.toLowerCase().includes(needle))
    || (bot && bot.model && bot.model.toLowerCase().includes(needle));
  const visibleChats = needle && !boardMatches
    ? chats.filter(c => (c.title || "").toLowerCase().includes(needle))
    : chats;
  if (needle && !boardMatches && visibleChats.length === 0) return null;

  const isExpanded = expanded || (!!needle && visibleChats.length > 0);
  const hasOpenChat = chats.some(c => isOpen(c.id));

  const renderChatRow = (c, cwd) => {
    const time = shortTime(c.updated_at);
    const open = isOpen(c.id);
    return html`<div key=${c.id} class=${"side-chat-row" + (open ? " open" : "")}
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
      <button type="button" class=${"item" + (open ? " open" : "")} title=${c.title || "(no text)"}
        onClick=${() => go({ chat: c.id, title: c.title, ...(cwd ? { cwd } : {}) })}>
        <${Dot} activity=${state(c.id)} />
        <span class="side-chat-title">${c.title || "(no text)"}</span>
        ${time && html`<span class="side-chat-time">${time}</span>`}
      </button>
      <${ConfirmDelete} cls="side-chat-del" resetKey=${c.id}
        onConfirm=${async () => {
          if (await act.removeChat(c.id)) setChats(prev => prev.filter(x => x.id !== c.id));
        }} />
    </div>`;
  };
  const hasWorktrees = worktrees && worktrees.length > 0;
  let groups;
  if (isExpanded && hasWorktrees) {
    let mainIdx = worktrees.findIndex(wt => wt.main);
    if (mainIdx < 0) mainIdx = 0;
    groups = worktrees.map(() => []);
    for (const c of visibleChats) {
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
      const botId = +board.slice(4);
      items.push(
        { label: "Bot settings", icon: "sliders", onSelect: () => go({ details: true }) },
        { label: "Create plan", icon: "plan", onSelect: () => go({ newPlan: true }) },
        ...botCatalog(home, act).map(entry => ({
          label: entry.label, icon: entry.icon,
          onSelect: () => { go({ canvas: true }); entry.onSelect(botId); },
        })),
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

  if (bot) {
    const hue = botHue(bot.id, bot.name, bot.color);
    const sub = bot.label || (bot.model ? shortModel(bot.model) : "");
    const latest = chats[0];
    const latestTime = latest ? shortTime(latest.updated_at) : "";
    return html`<section class=${"side-bot" + (hasOpenChat ? " active" : "")} style=${{ "--bot-hue": hue }}>
      <div class="side-bot-card" onContextMenu=${boardMenu}>
        <button type="button" class="side-bot-main" title=${bot.label ? `${bot.name} — ${bot.label}` : bot.name}
          onClick=${() => go({})}>
          <span class="side-avatar-wrap">
            <${BotAvatar} name=${bot.name} id=${bot.id} color=${bot.color} avatar=${bot.avatar} avatarUrl=${bot.avatar_url} />
            ${boardActivity && html`<i class=${"side-avatar-dot " + boardActivity} aria-hidden="true" />`}
          </span>
          <span class="side-bot-info">
            <span class="side-bot-top">
              <span class="side-bot-name">${bot.name}</span>
              ${!isExpanded && latestTime && html`<span class="side-bot-time">${latestTime}</span>`}
            </span>
            <span class="side-bot-sub">
              ${bot.label
                ? html`<span class="side-bot-label">${bot.label}</span>`
                : sub
                  ? html`<span class="side-bot-model">${sub}</span>`
                  : html`<span class="side-bot-model">${bot.projects.length} project${bot.projects.length === 1 ? "" : "s"}</span>`}
            </span>
          </span>
        </button>
        <div class="side-bot-actions">
          <${Icon} cls="side-bot-btn" label="New conversation" onClick=${() => go({ create: true })}>
            <${PlusIcon} />
          </${Icon}>
          <${Icon} cls="side-bot-btn" label=${isExpanded ? "Hide conversations" : "Show conversations"} onClick=${fold}>
            <${ChevronIcon} open=${isExpanded} />
          </${Icon}>
        </div>
      </div>
      ${isExpanded && html`<div class="side-bot-chats">
        ${visibleChats.map(c => renderChatRow(c))}
        ${!visibleChats.length && html`<span class="item empty">no conversations yet</span>`}
      </div>`}
    </section>`;
  }

  return html`<section class="side-proj">
    <div class="row side-proj-row" onContextMenu=${boardMenu}>
      <${Icon} label=${isExpanded ? "Hide the conversations" : "Show the conversations"} onClick=${fold}>
        <${ChevronIcon} open=${isExpanded} />
      </${Icon}>
      <button class="name side-proj-name" title=${title} onClick=${() => go({})}>
        <span class="side-proj-icon"><${FolderIcon} /></span>
        ${!isExpanded && html`<${Dot} activity=${boardActivity} />`}
        <span class="side-proj-label">${name}</span>
      </button>
      <${Icon} label="New conversation" onClick=${() => go({ create: true })}>
        <${PlusIcon} />
      </${Icon}>
    </div>
    ${isExpanded && hasWorktrees && worktrees.map((wt, wi) => html`<${WorktreeGroup} key=${wt.path}
      board=${board} wt=${wt} chats=${groups[wi]} active=${active} go=${go} renderChatRow=${renderChatRow} />`)}
    ${isExpanded && !hasWorktrees && visibleChats.map(c => renderChatRow(c))}
    ${isExpanded && !hasWorktrees && !visibleChats.length && html`<span class="item empty">no conversations yet</span>`}
  </section>`;
}

function Workspace({ workspace, home, current, isOpen, chatListVersion, query, act }) {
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
  const showBody = expanded || !!query.trim();
  return html`<div class=${"workspace" + (current ? " current" : "") + (showBody ? " expanded" : "")}>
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
        <${ChevronIcon} open=${showBody} />
      </${Icon}>
      <button class="name side-ws-name" aria-current=${current ? "true" : undefined} title=${name}
        onClick=${() => { if (!current) { act.go(id); expand(); } else toggle(); }}>
        <span class="side-ws-icon"><${Svg} name="workspace" size=${14} /></span>
        <${Dot} activity=${summary(active)} />
        <span class="side-ws-label">${name}</span>
      </button>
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
    ${showBody && html`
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
      <div class="side-bots-list">
        ${workspace.bots.map(b => {
          const mine = active.filter(a => a.bot === b.id);
          return html`<${Board} key=${"bot:" + b.id} workspace=${id} board=${"bot:" + b.id} path=${`/api/bots/${b.id}/chats`}
            name=${b.name} title=${b.name} bot=${b} active=${mine} version=${mine.map(a => a.chat).join() + ":" + chatListVersion}
            isOpen=${isOpen} query=${query} home=${home} act=${act} />`;
        })}
      </div>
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
          name=${nameOf(p.path)} title=${p.path} worktrees=${p.worktrees} active=${mine} version=${mine.map(a => a.chat).join() + ":" + chatListVersion}
          isOpen=${isOpen} query=${query} act=${act} />`;
      })}`}
  </div>`;
}

export function Sidebar({ home, current, open, fullMobile = false, isOpen, chatListVersion = 0, act }) {
  const [addingWorkspace, setAddingWorkspace] = useState(false);
  const [query, setQuery] = useState("");
  return html`<nav class=${"side" + (open ? " open" : "") + (fullMobile ? " mobile-home" : "")} aria-label="Workspaces">
    <div class="side-head">
      <h2>workspaces</h2>
      <${Icon} label="New workspace" active=${addingWorkspace}
        onClick=${() => { if (addingWorkspace) act.problem(""); setAddingWorkspace(v => !v); }}>
        <${PlusIcon} />
      </${Icon}>
    </div>
    <div class="side-search">
      <${SearchIcon} />
      <input type="search" value=${query} placeholder="Filter bots, projects, chats..." aria-label="Filter conversations"
        onInput=${e => setQuery(e.currentTarget.value)} />
      ${query && html`<button type="button" class="side-search-clear" aria-label="Clear filter"
        onClick=${() => setQuery("")}><${CloseIcon} /></button>`}
    </div>
    <${Ask} open=${addingWorkspace} field="Workspace name" placeholder="name" action="Create" act=${act}
      onClose=${() => setAddingWorkspace(false)}
      submit=${async v => {
        const r = await api("/api/workspaces", { name: v });
        await act.reload();
        act.go(r.id);
      }} />
    ${home.workspaces.map(w => html`<${Workspace} key=${w.id} workspace=${w} home=${home} current=${w.id === current}
      isOpen=${isOpen} chatListVersion=${chatListVersion} query=${query} act=${act} />`)}
  </nav>`;
}
