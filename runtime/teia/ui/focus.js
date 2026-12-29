// Focus / Chat mode: full-height conversation view with owner header, workers beside it, and empty-state launcher.
import { html, useState, useEffect } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { openContextMenu } from "./contextmenu.js";
import { Conversation, ownerOf } from "./conversation.js";
import { copyText } from "./copy.js";
import { BotPanel } from "./bot.js";
import { ExplorerPanel } from "./explorer.js";
import { ClosedPanel } from "./closed.js";
import { TaskPanel } from "./task.js";
import {
  BotAvatar, BranchIcon, FolderIcon, Icon, SlidersIcon,
  nameOf, shortModel, wtLabel, wtTitle,
} from "./canvas.js";
import { isPhone } from "./screen.js";
import { useBack } from "./back.js";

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
                  <div class="focus-card-title-row">
                    <b title=${b.name}>${b.name}</b>
                    ${b.label && html`<span class="bot-label-pill" title=${b.label}>${b.label}</span>`}
                  </div>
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
  activeChat, request, onDone, onFocusChat, onBack, onNewChat, onCreated, onTitle, onRemoveChat, ask, reload, onProblem,
}) {
  const [selected, setSelected] = useState(null);
  const [explorer, setExplorer] = useState(null);
  const [again, setAgain] = useState(null);
  useBack(!!selected, () => setSelected(null));
  useBack(!!explorer, () => setExplorer(null));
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

  const owner = activeChat && ownerOf(activeChat.board, activeChat.cwd, workspace.id, workspace.bots, home.projects);

  useEffect(() => {
    setSelected(null);
    setExplorer(null);
    setAgain(null);
  }, [workspace.id]);

  // A panel takes the whole screen of a phone: it goes away for what was asked for.
  const uncover = () => {
    setSelected(null);
    setExplorer(null);
  };

  useEffect(() => {
    setAgain(null);
    if (isPhone()) return uncover();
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
      const next = owner && owner.files;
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
    if (isPhone()) uncover();
    if (request.task) {
      selectPanel("task:" + request.task);
      return;
    }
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
    reload, select: selectPanel,
    connect: (botId, projectId, connected) => ask(`/api/bots/${botId}/projects`, { project: projectId, connected }),
    cancelTask: taskId => ask(`/api/tasks/${taskId}/cancel`, {}),
    answerTask: (task, body) => ask(`/api/tasks/${task}/answer`, body),
    removeTask: async taskId => {
      if (!await ask(`/api/tasks/${taskId}/remove`, {})) return false;
      setSelected(s => s === "task:" + taskId ? null : s);
      return true;
    },
    removeClosed: async group => {
      if (!group) return false;
      const body = group.chat ? { chat: group.chat } : { cwds: (group.dirs || []).filter(d => d && d.trim()) };
      if (!body.chat && !body.cwds.length) return false;
      try {
        const res = await api("/api/closed-tasks/remove", body);
        if (onProblem) onProblem("");
        await reload();
        for (const tid of res.deleted || []) {
          setSelected(s => s === "task:" + tid ? null : s);
        }
        return true;
      } catch (e) {
        if (onProblem) onProblem(e.message);
        return false;
      }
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
    body = html`<div class="focus focus-idle">
      <${EmptyState} workspace=${workspace} projects=${projects} onNewChat=${onNewChat}
        onBotSettings=${board => selectPanel(board)} />
    </div>`;
  } else {
    body = html`<div class="focus">
      <${Conversation} window=${activeChat.key} id=${activeChat.id} title=${activeChat.title} cwd=${activeChat.cwd} owner=${owner}
        headClass="focus-head" filesOpen=${!!explorer} settingsOpen=${selected === activeChat.board}
        onBack=${onBack}
        onFiles=${() => { if (!explorer) setSelected(null); setExplorer(explorer ? null : owner.files); }}
        onSettings=${() => selectPanel(s => s === activeChat.board ? null : activeChat.board)}
        last=${html`<${Icon} cls="head-btn" label="New conversation"
          onClick=${() => onNewChat(activeChat.board, activeChat.cwd)}><${PlusIcon} /></${Icon}>`}
        workspace=${workspace} home=${home} tasks=${tasks} closed=${closed} now=${now} selected=${selected}
        catalog=${catalog} refreshModels=${refreshModels} act=${act}
        onRemove=${onRemoveChat} onCreated=${onCreated} onTitle=${onTitle}
        onTask=${taskId => selectPanel("task:" + taskId)} onClosed=${key => selectPanel("closed:" + key)} />
    </div>`;
  }

  const bot = selected && workspace.bots.find(b => "bot:" + b.id === selected);
  const task = selected && tasks.find(t => "task:" + t.id === selected);

  const closedOwner = selected && selected.startsWith("closed:") && selected.slice(7);

  return html`${body}
    ${closedOwner && html`<${ClosedPanel} key=${closedOwner} group=${closed.get(closedOwner)} now=${now}
      onOpen=${id => selectPanel("task:" + id)} onReopen=${act.reopenTask} onDelete=${act.removeTask}
      onDeleteAll=${act.removeClosed} onClose=${() => setSelected(null)} />`}
    ${explorer && html`<${ExplorerPanel} scope=${explorer.scope} id=${explorer.id} cwd=${explorer.cwd}
      title=${explorer.title} onClose=${() => setExplorer(null)} />`}
    ${bot && html`<${BotPanel} key=${bot.id} bot=${bot} projects=${projects} defaults=${home}
      catalog=${catalog} refreshModels=${refreshModels} act=${act} onClose=${() => setSelected(null)} />`}
    ${task && html`<${TaskPanel} key=${task.id} task=${task} now=${now} act=${act}
      what=${again && again.id === task.id && again.what}
      onClose=${() => setSelected(null)}
      onChat=${t => {
        if (isPhone()) setSelected(null); // it may be the conversation already under this panel
        const b = activeChat?.board || (t.project ? "project:" + t.project : null);
        if (b) onFocusChat({ key: "chat:" + t.chat_id, id: t.chat_id, board: b, title: activeChat?.id === t.chat_id ? activeChat.title : "", cwd: t.cwd });
      }} />`}`;
}
