// Focus / Chat mode: full-height conversation view with owner header, linked tasks, and empty-state launcher.
import { html, useState, useEffect } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { openContextMenu, taskMenuItems, copyText } from "./contextmenu.js";
import { Chat } from "./chat.js";
import { BotPanel } from "./bot.js";
import { ExplorerPanel } from "./explorer.js";
import { FilesIcon } from "./filetree.js";
import { ClosedButton, ClosedPanel } from "./closed.js";
import { TaskPanel } from "./task.js";
import {
  BotAvatar, BranchIcon, ConfirmDelete, FolderIcon, Icon, SlidersIcon,
  agentClass, color, nameOf, seconds, shortModel, silent, wtLabel, wtTitle,
} from "./canvas.js";

const PlusIcon = () => html`<${Svg} name="plus" size=${15} />`;

const isMac = typeof navigator !== "undefined" && /Mac|iPhone|iPad|iPod/i.test(navigator.platform || "");

function EmptyState({ workspace, projects, onNewChat, onBotSettings }) {
  const hasAny = workspace.bots.length > 0 || projects.length > 0;
  return html`<div class="focus-empty">
    <div class="focus-empty-inner">
      <div class="focus-empty-hero">
        <h2>${workspace.name}</h2>
        <p>${hasAny
          ? "Pick a conversation from the sidebar, or start a new one below."
          : "Add a project or bot in the sidebar to get started."}</p>
        <div class="focus-empty-hint">
          <span>Press</span>
          <kbd>${isMac ? "⌘K" : "Ctrl+K"}</kbd>
          <span>to jump anywhere</span>
        </div>
      </div>

      ${workspace.bots.length > 0 && html`<section class="focus-launcher-group">
        <h3>Bots</h3>
        <div class="focus-launcher-grid">
          ${workspace.bots.map(b => {
            const sub = `${b.model ? shortModel(b.model) : "default model"} · ${b.projects.length} project${b.projects.length === 1 ? "" : "s"}`;
            return html`<div key=${b.id} class="focus-card"
              onContextMenu=${e => openContextMenu(e, [
                { label: "New chat", icon: "chat-new", onSelect: () => onNewChat("bot:" + b.id) },
                { label: "Bot settings", icon: "sliders", onSelect: () => onBotSettings("bot:" + b.id) },
              ])}>
              <div class="focus-card-head">
                <${BotAvatar} name=${b.name} id=${b.id} color=${b.color} avatar=${b.avatar} avatarUrl=${b.avatar_url} />
                <div class="focus-card-meta">
                  <b title=${b.name}>${b.name}</b>
                  <small title=${sub}>${sub}</small>
                </div>
                <${Icon} cls="head-btn" label=${b.name + " settings"} onClick=${() => onBotSettings("bot:" + b.id)}>
                  <${SlidersIcon} />
                </${Icon}>
                <button type="button" class="focus-new-btn" onClick=${() => onNewChat("bot:" + b.id)}>
                  <${PlusIcon} /><span>New chat</span>
                </button>
              </div>
            </div>`;
          })}
        </div>
      </section>`}

      ${projects.length > 0 && html`<section class="focus-launcher-group">
        <h3>Projects & Worktrees</h3>
        <div class="focus-launcher-grid">
          ${projects.map(p => {
            const wts = p.worktrees || [];
            return html`<div key=${p.id} class="focus-card"
              onContextMenu=${e => openContextMenu(e, [
                ...(wts.length === 0 ? [{ label: "New chat", icon: "chat-new", onSelect: () => onNewChat("project:" + p.id) }] : []),
                { label: "Copy path", icon: "file", onSelect: () => copyText(p.path) },
              ])}>
              <div class="focus-card-head">
                <div class="proj-badge"><${FolderIcon} /></div>
                <div class="focus-card-meta">
                  <b title=${nameOf(p.path)}>${nameOf(p.path)}</b>
                  <small title=${p.path}>${p.path}</small>
                </div>
                ${wts.length === 0 && html`<button type="button" class="focus-new-btn" onClick=${() => onNewChat("project:" + p.id)}>
                  <${PlusIcon} /><span>New chat</span>
                </button>`}
              </div>
              ${wts.length > 0 && html`<div class="focus-card-wts">
                ${wts.map(wt => html`<div key=${wt.path} class="focus-card-wt" title=${wtTitle(wt)}
                  onContextMenu=${e => openContextMenu(e, [
                    { label: "New chat in " + wtLabel(wt), icon: "chat-new", onSelect: () => onNewChat("project:" + p.id, wt.path) },
                    { label: "Copy path", icon: "file", onSelect: () => copyText(wt.path) },
                  ])}>
                  <span class="focus-card-wt-name">
                    <${BranchIcon} />
                    <span>${wtLabel(wt)}</span>
                    ${wt.main && html`<span class="wt-main-tag">main</span>`}
                  </span>
                  <button type="button" class="focus-new-btn" onClick=${() => onNewChat("project:" + p.id, wt.path)}>
                    <${PlusIcon} /><span>New chat</span>
                  </button>
                </div>`)}
              </div>`}
            </div>`;
          })}
        </div>
      </section>`}
    </div>
  </div>`;
}

export function FocusView({
  workspace, home, tasks, closed, onWatch, now, catalog, refreshModels,
  activeChat, request, onDone, onFocusChat, onNewChat, onCreated, onTitle, onRemoveChat, ask, reload,
}) {
  const [selected, setSelected] = useState(null);
  const [explorer, setExplorer] = useState(null);
  const [again, setAgain] = useState(null);
  const projects = workspace.projects.map(pid => home.projects.find(p => p.id === pid)).filter(Boolean);

  const watched = selected && selected.startsWith("task:") ? selected.slice(5) : "";
  useEffect(() => onWatch(watched), [watched]);

  const selectPanel = val => {
    setSelected(prev => {
      const next = typeof val === "function" ? val(prev) : val;
      if (next) setExplorer(null);
      return next;
    });
  };

  const explorerForChat = chat => {
    if (!chat || !chat.board) return null;
    const [kind, ownerStr] = chat.board.split(":");
    const ownerId = +ownerStr;
    if (kind === "bot") {
      const b = workspace.bots.find(x => x.id === ownerId);
      return { scope: "bot", id: ownerId, cwd: null, title: b ? b.name : "Bot" };
    }
    const p = projects.find(x => x.id === ownerId) || home.projects.find(x => x.id === ownerId);
    const wt = p && chat.cwd ? (p.worktrees || []).find(w => w.path === chat.cwd) : null;
    const projTitle = p ? nameOf(p.path) : "Project";
    return {
      scope: "project",
      id: ownerId,
      cwd: chat.cwd || null,
      title: wt ? `${projTitle} (${wtLabel(wt)})` : projTitle,
    };
  };

  useEffect(() => {
    setSelected(null);
    setExplorer(null);
    setAgain(null);
  }, [workspace.id]);

  useEffect(() => {
    setAgain(null);
    setSelected(s => {
      if (!s) return null;
      if (s.startsWith("bot:") && activeChat?.board === s) return s;
      if (s.startsWith("task:") && activeChat?.id) {
        const tid = +s.slice(5);
        if (tasks.some(t => t.id === tid && t.chat_id === activeChat.id)) return s;
      }
      return null;
    });
    setExplorer(cur => {
      if (!cur) return null;
      const next = explorerForChat(activeChat);
      if (!next) return null;
      if (cur.scope === next.scope && cur.id === next.id && (cur.cwd || null) === (next.cwd || null)) {
        return cur.title === next.title ? cur : { ...cur, title: next.title };
      }
      return next;
    });
  }, [activeChat?.key, activeChat?.cwd]);

  useEffect(() => {
    if (!request) return;
    onDone();
    if (request.details) {
      selectPanel(request.board);
      return;
    }
    if (!request.chat && !request.create && request.board) {
      if (activeChat?.board === request.board) return;
      const [kind, owner] = request.board.split(":");
      const path = kind === "bot"
        ? `/api/bots/${owner}/chats`
        : `/api/workspaces/${workspace.id}/projects/${owner}/chats`;
      api(path).then(r => {
        const first = (r.chats || [])[0];
        if (first) {
          onFocusChat({
            key: "chat:" + first.id,
            id: first.id,
            board: request.board,
            title: first.title || "",
            cwd: first.cwd || request.cwd,
          });
        } else {
          onNewChat(request.board, request.cwd);
        }
      }, () => onNewChat(request.board, request.cwd));
    }
  }, [request]);

  const act = {
    reload,
    connect: (botId, projectId, connected) => ask(`/api/bots/${botId}/projects`, { project: projectId, connected }),
    cancelTask: taskId => ask(`/api/tasks/${taskId}/cancel`, {}),
    removeTask: async taskId => {
      if (!await ask(`/api/tasks/${taskId}/remove`, {})) return false;
      setSelected(s => s === "task:" + taskId ? null : s);
      return true;
    },
    closeTask: async task => {
      if (!await ask(`/api/tasks/${task}/close`, {})) return false;
      setSelected(s => s === "task:" + task ? null : s);
      return true;
    },
    reopenTask: task => ask(`/api/tasks/${task}/reopen`, {}),
    again: (taskId, what) => { selectPanel("task:" + taskId); setAgain(what && { id: taskId, what }); },
    started: taskId => { setAgain(null); selectPanel("task:" + taskId); },
  };

  let body;
  if (!activeChat) {
    body = html`<div class="focus">
      <${EmptyState} workspace=${workspace} projects=${projects} onNewChat=${onNewChat}
        onBotSettings=${board => selectPanel(board)} />
    </div>`;
  } else {
    const [kind, ownerStr] = activeChat.board.split(":");
    const ownerId = +ownerStr;
    const isBot = kind === "bot";
    const botObj = isBot ? workspace.bots.find(b => b.id === ownerId) : null;
    const projObj = !isBot ? projects.find(p => p.id === ownerId) || home.projects.find(p => p.id === ownerId) : null;
    const wt = projObj && activeChat.cwd ? (projObj.worktrees || []).find(w => w.path === activeChat.cwd) : null;
    const start = isBot
      ? `/api/bots/${ownerId}/chats`
      : `/api/workspaces/${workspace.id}/projects/${ownerId}/chats`;
    const closedCount = (closed.get(activeChat.key) || { n: 0 }).n;
    const chatTasks = activeChat.id ? tasks.filter(t => t.chat_id === activeChat.id) : [];

    body = html`<div class="focus">
      <div class="focus-head">
        ${isBot
          ? html`<${BotAvatar} name=${botObj?.name} id=${ownerId} color=${botObj?.color} avatar=${botObj?.avatar} avatarUrl=${botObj?.avatar_url} />
              <span class="focus-owner">${botObj ? botObj.name : "Bot"}</span>`
          : html`<div class="proj-badge"><${FolderIcon} /></div>
              <span class="focus-owner">${projObj ? nameOf(projObj.path) : "Project"}</span>
              ${wt && html`<span class="focus-wt" title=${wtTitle(wt)}><${BranchIcon} /><span>${wtLabel(wt)}</span></span>`}`}
        <span class="focus-sep" aria-hidden="true">/</span>
        <h2 class="focus-title" title=${activeChat.title || "new conversation"}>${activeChat.title || "new conversation"}</h2>
        <div class="focus-actions">
          <${Icon} cls="head-btn" active=${!!explorer} label="Browse files"
            onClick=${() => {
              if (explorer) { setExplorer(null); return; }
              const target = explorerForChat(activeChat);
              if (target) { setSelected(null); setExplorer(target); }
            }}><${FilesIcon} /></${Icon}>
          ${isBot && botObj && html`<${Icon} cls="head-btn" active=${selected === activeChat.board}
            label="Bot settings & soul"
            onClick=${() => selectPanel(s => s === activeChat.board ? null : activeChat.board)}><${SlidersIcon} /></${Icon}>`}
          ${activeChat.id && html`<${ConfirmDelete} cls="head-btn" resetKey=${activeChat.id}
            onConfirm=${() => onRemoveChat(activeChat.id)} />`}
          <${Icon} cls="head-btn" label="New conversation"
            onClick=${() => onNewChat(activeChat.board, activeChat.cwd)}><${PlusIcon} /></${Icon}>
        </div>
      </div>

      ${(chatTasks.length > 0 || closedCount > 0) && html`<div class="focus-tasks" aria-label="Linked tasks">
        ${chatTasks.map(t => {
          const isSel = selected === "task:" + t.id;
          const model = t.model ? shortModel(t.model) : "";
          const tip = `${t.agent} #${t.id}${model ? " · " + t.model : ""} · ${t.quiet ? silent(t) : t.status + " · " + seconds(t, now)}`;
          return html`<button key=${t.id} type="button"
            class=${"focus-task-pill" + (isSel ? " active" : "")}
            style=${{ "--state": t.quiet ? "var(--other)" : color(t.status) }}
            title=${tip}
            onClick=${() => selectPanel(s => s === "task:" + t.id ? null : "task:" + t.id)}
            onContextMenu=${e => openContextMenu(e, taskMenuItems(t, {
              onOpen: () => selectPanel("task:" + t.id),
              onCancel: () => act.cancelTask(t.id),
              onRepeat: () => act.again(t.id, "repeat"),
              onContinue: () => act.again(t.id, "continue"),
              onClose: () => act.closeTask(t.id),
              onDelete: () => act.removeTask(t.id),
            }))}>
            <span class=${"focus-task-dot" + (t.status === "running" ? " live" : "")}></span>
            <span class="focus-task-id">#${t.id}</span>
            <span class=${agentClass(t.agent)}>${t.agent}</span>
            ${model && html`<span class="focus-task-model">${model}</span>`}
          </button>`;
        })}
        <${ClosedButton} n=${closedCount} onClick=${() => selectPanel("closed:" + activeChat.key)} />
      </div>`}

      <div class="focus-body">
        <${Chat} key=${activeChat.key} window=${activeChat.key} id=${activeChat.id} isBot=${isBot}
          focus=${true} workspace=${workspace.id} cwd=${activeChat.cwd} start=${start} defaults=${home}
          catalog=${catalog} refreshModels=${refreshModels}
          onCreated=${newId => onCreated(activeChat.key, newId)}
          onTitle=${onTitle}
          onTask=${taskId => selectPanel("task:" + taskId)} />
      </div>
    </div>`;
  }

  const bot = selected && workspace.bots.find(b => "bot:" + b.id === selected);
  const task = selected && tasks.find(t => "task:" + t.id === selected);

  const closedOwner = selected && selected.startsWith("closed:") && selected.slice(7);

  return html`${body}
    ${closedOwner && html`<${ClosedPanel} key=${closedOwner} group=${closed.get(closedOwner)} now=${now}
      onOpen=${id => selectPanel("task:" + id)} onReopen=${act.reopenTask} onDelete=${act.removeTask} onClose=${() => setSelected(null)} />`}
    ${explorer && html`<${ExplorerPanel} scope=${explorer.scope} id=${explorer.id} cwd=${explorer.cwd}
      title=${explorer.title} onClose=${() => setExplorer(null)} />`}
    ${bot && html`<${BotPanel} key=${bot.id} bot=${bot} projects=${projects} defaults=${home}
      catalog=${catalog} refreshModels=${refreshModels} act=${act} onClose=${() => setSelected(null)} />`}
    ${task && html`<${TaskPanel} key=${task.id} task=${task} now=${now} act=${act}
      what=${again && again.id === task.id && again.what}
      onClose=${() => setSelected(null)}
      onChat=${t => {
        const b = activeChat?.board || (t.project ? "project:" + t.project : null);
        if (b) onFocusChat({ key: "chat:" + t.chat_id, id: t.chat_id, board: b, title: activeChat?.id === t.chat_id ? activeChat.title : "", cwd: t.cwd });
      }} />`}`;
}
