// A conversation with its header and its workers, as Focus mode and the window over the canvas show it.
import { html } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { Chat } from "./chat.js";
import { FilesIcon } from "./filetree.js";
import { BotAvatar, BranchIcon, ConfirmDelete, FolderIcon, Icon, SlidersIcon, nameOf, wtLabel, wtTitle } from "./canvas.js";
import { WorkersColumn } from "./workers.js";

const BackIcon = () => html`<span class="focus-back-icon" aria-hidden="true"><${Svg} name="chevron-right" size=${16} /></span>`;

// Whose conversation it is, from its board ("bot:1", "project:2"): the names to show, where a new one starts
// and what the file explorer opens.
export function ownerOf(board, cwd, workspaceId, bots, projects) {
  const [kind, id] = (board || "").split(":"), isBot = kind === "bot";
  const found = (isBot ? bots : projects).find(x => x.id === +id);
  const bot = isBot ? found : null, project = isBot ? null : found;
  const wt = project && cwd ? (project.worktrees || []).find(w => w.path === cwd) : null;
  const name = bot ? bot.name : project ? nameOf(project.path) : isBot ? "Bot" : "Project";
  const fullName = wt ? `${name} (${wtLabel(wt)})` : name;
  return {
    id: +id, isBot, bot, wt, name, fullName,
    start: isBot ? `/api/bots/${id}/chats` : `/api/workspaces/${workspaceId}/projects/${id}/chats`,
    files: +id > 0 ? { scope: isBot ? "bot" : "project", id: +id, cwd: !isBot && cwd || null, title: fullName } : null,
  };
}

// window, id, title and cwd are of the conversation; last is the last button of the header.
export function Conversation({
  window: key, id, title, cwd, owner, headClass, filesOpen, settingsOpen, onBack, onFiles, onSettings, last,
  workspace, home, tasks, closed, now, selected, catalog, refreshModels, act, onRemove, onCreated, onTitle, onTask, onClosed,
}) {
  const { bot, wt, isBot } = owner, name = title || "new conversation";
  const live = id && Array.isArray(home?.active) ? home.active.find(a => a.chat === id)?.activity : null;
  return html`<div class=${headClass}>
      ${onBack && html`<${Icon} cls="head-btn focus-back-btn" label="Back to conversations" onClick=${onBack}><${BackIcon} /></${Icon}>`}
      ${isBot
        ? html`<${BotAvatar} name=${bot?.name} id=${owner.id} color=${bot?.color} avatar=${bot?.avatar} avatarUrl=${bot?.avatar_url} />`
        : html`<div class="proj-badge"><${FolderIcon} /></div>`}
      <div class="focus-head-meta">
        <div class="focus-head-top">
          <span class="focus-owner">${owner.name}</span>
          ${bot && bot.label && html`<span class="bot-label-pill focus-bot-label" title=${bot.label}>${bot.label}</span>`}
          ${wt && html`<span class="focus-wt" title=${wtTitle(wt)}><${BranchIcon} /><span>${wtLabel(wt)}</span></span>`}
        </div>
        <div class="focus-head-sub">
          ${live === "waiting"
            ? html`<span class="focus-status waiting"><i class="dot waiting" />waiting for your answer</span>`
            : live === "busy"
            ? html`<span class="focus-status busy"><i class="dot" />working…</span>`
            : null}
          ${live && html`<span class="focus-sub-sep" aria-hidden="true">·</span>`}
          <h2 class="focus-title" title=${name}>${name}</h2>
        </div>
      </div>
      <div class="focus-actions">
        ${owner.files && html`<${Icon} cls="head-btn" active=${filesOpen} label="Browse files" onClick=${onFiles}><${FilesIcon} /></${Icon}>`}
        ${bot && html`<${Icon} cls="head-btn" active=${settingsOpen} label="Bot settings & soul" onClick=${onSettings}><${SlidersIcon} /></${Icon}>`}
        ${id && html`<${ConfirmDelete} cls="head-btn" resetKey=${id} onConfirm=${() => onRemove(id)} />`}
        ${last}
      </div>
    </div>
    <div class="focus-split">
      <div class="focus-body">
        <${Chat} key=${key} window=${key} id=${id} isBot=${isBot} bot=${bot} focus=${true}
          workspace=${workspace.id} cwd=${cwd} start=${owner.start} defaults=${home}
          catalog=${catalog} refreshModels=${refreshModels}
          onCreated=${newId => onCreated(key, newId)} onTitle=${onTitle} onTask=${onTask} />
      </div>
      <${WorkersColumn} tasks=${id ? tasks.filter(t => t.chat_id === id) : []} closed=${(closed.get(key) || { n: 0 }).n}
        now=${now} selected=${selected} act=${act} onOpen=${onTask} onClosed=${() => onClosed(key)} />
    </div>`;
}
