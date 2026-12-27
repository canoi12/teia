// Frosted-glass focus modals for interacting with Chats, Files, Plans, and Bot Docs over the graph.
import { html, useEffect, useRef, useState } from "./vendor/preact.js";
import { Chat } from "./chat.js";
import { ClosedButton } from "./closed.js";
import { FileGrid } from "./filegrid.js";
import { FilesIcon } from "./filetree.js";
import {
  BotAvatar, BranchIcon, CloseIcon, ConfirmDelete, FolderIcon, Icon, SlidersIcon,
  agentClass, color, nameOf, seconds, shortModel, silent, wtLabel, wtTitle,
} from "./canvas.js";
import { AgentSelect, ModelPicker, useAgentModels } from "./picker.js";
import { BotDocWindow, PlanWindow } from "./plan.js";
import { SketchWindow } from "./sketch.js";
import { WidgetWindow } from "./widget.js";

function ChatModal({ modal, workspace, home, tasks, closed, now, catalog, refreshModels, chats, act, onClose }) {
  const live = (chats && chats[modal.key]) || {};
  const board = live.board || modal.board;
  const cwd = live.cwd !== undefined ? live.cwd : modal.cwd;
  const title = live.title || modal.title || "";
  const chatId = modal.key.startsWith("chat:") ? +modal.key.slice(5) : (modal.id ?? null);
  const [kind, ownerStr] = (board || "").split(":");
  const ownerId = +ownerStr;
  const isBot = kind === "bot";
  const botObj = isBot ? workspace.bots.find(b => b.id === ownerId) : null;
  const projObj = !isBot ? home.projects.find(p => p.id === ownerId) : null;
  const wt = projObj && cwd ? (projObj.worktrees || []).find(w => w.path === cwd) : null;
  const start = isBot
    ? `/api/bots/${ownerId}/chats`
    : `/api/workspaces/${workspace.id}/projects/${ownerId}/chats`;
  const chatTasks = chatId ? tasks.filter(t => t.chat_id === chatId) : [];

  const closedCount = (closed.get(modal.key) || { n: 0 }).n;

  const openFiles = () => {
    if (isBot) {
      act.openExplorer({ scope: "bot", id: ownerId, title: botObj ? botObj.name : "Bot" });
    } else {
      const pName = projObj ? nameOf(projObj.path) : "Project";
      act.openExplorer({
        scope: "project",
        id: ownerId,
        cwd: cwd || null,
        title: wt ? `${pName} (${wtLabel(wt)})` : pName,
      });
    }
  };

  return html`<div class="graph-modal graph-modal-chat" role="dialog" aria-modal="true"
      aria-label=${title || "Conversation"}>
    <div class="graph-modal-head">
      ${isBot
        ? html`<${BotAvatar} name=${botObj?.name} id=${ownerId} color=${botObj?.color} avatar=${botObj?.avatar} avatarUrl=${botObj?.avatar_url} />
            <span class="focus-owner">${botObj ? botObj.name : "Bot"}</span>`
        : html`<div class="proj-badge"><${FolderIcon} /></div>
            <span class="focus-owner">${projObj ? nameOf(projObj.path) : "Project"}</span>
            ${wt && html`<span class="focus-wt" title=${wtTitle(wt)}><${BranchIcon} /><span>${wtLabel(wt)}</span></span>`}`}
      <span class="focus-sep" aria-hidden="true">/</span>
      <h2 class="focus-title" title=${title || "new conversation"}>${title || "new conversation"}</h2>
      <div class="focus-actions">
        ${ownerId > 0 && html`<${Icon} cls="head-btn" label="Browse files" onClick=${openFiles}><${FilesIcon} /></${Icon}>`}
        ${isBot && botObj && html`<${Icon} cls="head-btn" label="Bot settings & soul"
          onClick=${() => act.select(board)}><${SlidersIcon} /></${Icon}>`}
        ${chatId && html`<${ConfirmDelete} cls="head-btn" resetKey=${chatId}
          onConfirm=${() => act.removeChat(chatId)} />`}
        <${Icon} cls="head-btn danger-hover" label="Close conversation modal" onClick=${onClose}><${CloseIcon} /></${Icon}>
      </div>
    </div>
    ${(chatTasks.length > 0 || closedCount > 0) && html`<div class="focus-tasks" aria-label="Linked tasks">
      ${chatTasks.map(t => {
        const model = t.model ? shortModel(t.model) : "";
        const tip = `${t.agent} #${t.id}${model ? " · " + t.model : ""} · ${t.quiet ? silent(t) : t.status + " · " + seconds(t, now)}`;
        return html`<button key=${t.id} type="button" class="focus-task-pill"
          style=${{ "--state": t.quiet ? "var(--other)" : color(t.status) }}
          title=${tip} onClick=${() => act.showTask(t.id)}>
          <span class=${"focus-task-dot" + (t.status === "running" ? " live" : "")}></span>
          <span class="focus-task-id">#${t.id}</span>
          <span class=${agentClass(t.agent)}>${t.agent}</span>
          ${model && html`<span class="focus-task-model">${model}</span>`}
        </button>`;
      })}
      <${ClosedButton} n=${closedCount} onClick=${() => act.showClosed(modal.key)} />
    </div>`}
    <div class="graph-modal-body focus-body">
      <${Chat} key=${modal.key} window=${modal.key} id=${chatId} isBot=${isBot} focus=${true}
        workspace=${workspace.id} cwd=${cwd} start=${start} defaults=${home}
        catalog=${catalog} refreshModels=${refreshModels}
        onCreated=${newId => act.created(modal.key, newId)}
        onTitle=${act.title}
        onTask=${act.showTask} />
    </div>
  </div>`;
}

function FilesModal({ modal, botObj, defaults, catalog, refreshModels, act, onUpdateModal, onClose }) {
  const [creating, setCreating] = useState(false); // false | "plan" | "sketch" | "widget"
  const [goal, setGoal] = useState("");
  const [sketchTitle, setSketchTitle] = useState("");
  const [widgetTitle, setWidgetTitle] = useState("");
  const [agent, setAgent] = useState("");
  const [model, setModel] = useState("");
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState("");
  const inputRef = useRef();
  const sketchRef = useRef();
  const widgetRef = useRef();
  const agentModels = useAgentModels(agent);
  const acpAgents = (catalog && catalog.agents || []).filter(a => a.acp);
  const title = modal.title || (botObj && botObj.name) || "Files";

  useEffect(() => {
    setCreating(false);
    setGoal("");
    setSketchTitle("");
    setWidgetTitle("");
    setProblem("");
  }, [modal.scope, modal.id]);

  useEffect(() => {
    if (creating === "plan") requestAnimationFrame(() => inputRef.current && inputRef.current.focus({ preventScroll: true }));
    if (creating === "sketch") requestAnimationFrame(() => sketchRef.current && sketchRef.current.focus({ preventScroll: true }));
    if (creating === "widget") requestAnimationFrame(() => widgetRef.current && widgetRef.current.focus({ preventScroll: true }));
  }, [creating]);

  const submitPlan = async e => {
    if (e) e.preventDefault();
    const text = goal.trim();
    if (!text || busy) return;
    setBusy(true);
    setProblem("");
    try {
      const opts = {};
      if (agent) opts.engine = agent;
      if (model) opts.model = model;
      await act.createPlan(modal.id, text, opts, modal);
    } catch (err) {
      setProblem(err.message);
      setBusy(false);
    }
  };

  const submitSketch = async e => {
    if (e) e.preventDefault();
    if (busy) return;
    setBusy(true);
    setProblem("");
    try {
      await act.createSketch(modal.id, sketchTitle.trim(), modal);
    } catch (err) {
      setProblem(err.message);
      setBusy(false);
    }
  };

  const submitWidget = async e => {
    if (e) e.preventDefault();
    if (busy) return;
    setBusy(true);
    setProblem("");
    try {
      await act.createWidget(modal.id, widgetTitle.trim(), modal);
    } catch (err) {
      setProblem(err.message);
      setBusy(false);
    }
  };

  return html`<div class="graph-modal graph-modal-files" role="dialog" aria-modal="true"
      aria-label=${title + " files"}>
    ${creating === "plan" && html`<form class="fg-create-plan" onSubmit=${submitPlan}
        onKeyDown=${e => { if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); setCreating(false); } }}>
      <div class="plan-popover-head">
        <strong>New plan</strong>
        <small>${title}</small>
      </div>
      <textarea ref=${inputRef} rows="2" placeholder="What do you want to plan?" value=${goal}
        onInput=${e => { setProblem(""); setGoal(e.currentTarget.value); }}
        onKeyDown=${e => { if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); submitPlan(); } }} />
      <div class="plan-popover-controls">
        <${AgentSelect} value=${agent} agents=${acpAgents} directAcp=${true} down=${true}
          onSelect=${a => { setAgent(a); setModel(""); setProblem(""); }} />
        ${!agent
          ? html`<${ModelPicker} key="teia" value=${model}
              placeholder=${(botObj && botObj.model) || (defaults && defaults.model) || "provider/model"}
              models=${catalog && catalog.models} loading=${catalog && catalog.loading}
              onRefresh=${refreshModels} down=${true} label="Aranha model" defaultLabel="Use default"
              onSelect=${m => { setModel(m); setProblem(""); }} />`
          : html`<${ModelPicker} key=${agent} value=${model}
              placeholder=${(agentModels.entry && agentModels.entry.default) || "default"}
              models=${agentModels.entry && agentModels.entry.models} providers=${agentModels.entry && agentModels.entry.providers}
              loading=${agentModels.loading} error=${agentModels.error}
              listable=${agentModels.entry ? agentModels.entry.listable : true}
              onRefresh=${agentModels.refresh} down=${true} label=${agent + " model"} defaultLabel="Agent default"
              onSelect=${m => { setModel(m); setProblem(""); }} />`}
        <div class="fg-create-actions">
          <button type="button" onClick=${() => setCreating(false)}>Cancel</button>
          <button type="submit" class="plan-create-btn" disabled=${busy || !goal.trim()}>${busy ? "Starting..." : "Create"}</button>
        </div>
      </div>
      ${problem && html`<div class="plan-popover-err">${problem}</div>`}
    </form>`}
    ${creating === "sketch" && html`<form class="fg-create-plan" onSubmit=${submitSketch}
        onKeyDown=${e => { if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); setCreating(false); } }}>
      <div class="plan-popover-head">
        <strong>New sketch</strong>
        <small>${title}</small>
      </div>
      <div class="plan-popover-controls">
        <input ref=${sketchRef} type="text" class="fg-sketch-title-input" placeholder="Untitled sketch"
          value=${sketchTitle} onInput=${e => { setProblem(""); setSketchTitle(e.currentTarget.value); }} />
        <div class="fg-create-actions">
          <button type="button" onClick=${() => setCreating(false)}>Cancel</button>
          <button type="submit" class="plan-create-btn" disabled=${busy}>${busy ? "Creating..." : "Create"}</button>
        </div>
      </div>
      ${problem && html`<div class="plan-popover-err">${problem}</div>`}
    </form>`}
    ${creating === "widget" && html`<form class="fg-create-plan" onSubmit=${submitWidget}
        onKeyDown=${e => { if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); setCreating(false); } }}>
      <div class="plan-popover-head">
        <strong>New widget</strong>
        <small>${title}</small>
      </div>
      <div class="plan-popover-controls">
        <input ref=${widgetRef} type="text" class="fg-widget-title-input" placeholder="Untitled widget"
          value=${widgetTitle} onInput=${e => { setProblem(""); setWidgetTitle(e.currentTarget.value); }} />
        <div class="fg-create-actions">
          <button type="button" onClick=${() => setCreating(false)}>Cancel</button>
          <button type="submit" class="plan-create-btn" disabled=${busy}>${busy ? "Creating..." : "Create"}</button>
        </div>
      </div>
      ${problem && html`<div class="plan-popover-err">${problem}</div>`}
    </form>`}
    <${FileGrid} scope=${modal.scope || "bot"} id=${modal.id} cwd=${modal.cwd || null} title=${title}
      initialPath=${modal.path || ""}
      onPathChange=${p => onUpdateModal && onUpdateModal({ ...modal, path: p })}
      onOpenDoc=${what => act.openDoc(modal.id, what, modal)}
      onOpenPlan={(slug, name) => act.openPlan(modal.id, slug, name, undefined, modal)}
      onCreatePlan=${() => { setProblem(""); setCreating(c => c === "plan" ? false : "plan"); }}
      onOpenSketch={(slug, name) => act.openSketch(modal.id, slug, name, modal)}
      onCreateSketch=${() => { setProblem(""); setCreating(c => c === "sketch" ? false : "sketch"); }}
      onOpenWidget={(slug, name) => act.openWidget(modal.id, slug, name, modal)}
      onCreateWidget=${() => { setProblem(""); setCreating(c => c === "widget" ? false : "widget"); }}
      onClose=${onClose} />
  </div>`;
}

export function GraphOverlay({
  modal, workspace, home, tasks, closed, now, catalog, refreshModels, chats, plans = {}, docs = {}, planRuns = [], act, onNavigate, onClose,
}) {
  useEffect(() => {
    if (!modal) return;
    const onKey = e => {
      if (e.key === "Escape" && !e.defaultPrevented) {
        e.preventDefault();
        onClose();
      }
    };
    addEventListener("keydown", onKey);
    return () => removeEventListener("keydown", onKey);
  }, [!!modal, onClose]);

  if (!modal) return null;

  let content;
  if (modal.kind === "chat") {
    content = html`<${ChatModal} modal=${modal} workspace=${workspace} home=${home} tasks=${tasks} closed=${closed} now=${now}
      catalog=${catalog} refreshModels=${refreshModels} chats=${chats} act=${act} onClose=${onClose} />`;
  } else if (modal.kind === "files") {
    const botObj = modal.scope === "bot" ? workspace.bots.find(b => b.id === modal.id) : null;
    content = html`<${FilesModal} modal=${modal} botObj=${botObj} defaults=${home}
      catalog=${catalog} refreshModels=${refreshModels} act=${act} onUpdateModal=${onNavigate} onClose=${onClose} />`;
  } else if (modal.kind === "plan") {
    const plan = plans[modal.key] || {
      board: "bot:" + modal.botId,
      bot: modal.botId,
      slug: modal.slug,
      title: modal.title,
      chatId: modal.chatId,
    };
    const botObj = workspace.bots.find(b => b.id === (plan.bot || modal.botId));
    content = html`<div class="graph-modal graph-modal-doc" role="dialog" aria-modal="true"
        aria-label=${plan.title || modal.slug || "Plan"}>
      <${PlanWindow} key=${modal.key} modal=${true} onBack=${modal.back ? () => onNavigate(modal.back) : null}
        onClose=${onClose} focused=${true} plan=${plan} botModel=${botObj && botObj.model}
        defaults=${home} planRuns=${planRuns} catalog=${catalog} refreshModels=${refreshModels} act=${act} />
    </div>`;
  } else if (modal.kind === "sketch") {
    const botObj = workspace.bots.find(b => b.id === modal.botId);
    content = html`<div class="graph-modal graph-modal-sketch" role="dialog" aria-modal="true"
        aria-label=${modal.title || modal.slug || "Sketch"}>
      <${SketchWindow} key=${modal.key} botId=${modal.botId} slug=${modal.slug}
        workspaceId=${workspace.id}
        botModel=${botObj && botObj.model} defaults=${home}
        catalog=${catalog} refreshModels=${refreshModels}
        onBack=${modal.back ? () => onNavigate(modal.back) : null}
        onClose=${onClose} act=${act} />
    </div>`;
  } else if (modal.kind === "widget") {
    const botObj = workspace.bots.find(b => b.id === modal.botId);
    const botProjects = (botObj && botObj.projects || [])
      .map(pid => home.projects.find(p => p.id === pid))
      .filter(Boolean)
      .map(p => ({ id: p.id, name: nameOf(p.path), path: p.path }));
    const approvalMode = (home && home.approval_mode) || "ask";
    content = html`<div class="graph-modal graph-modal-widget" role="dialog" aria-modal="true"
        aria-label=${modal.title || modal.slug || "Widget"}>
      <${WidgetWindow} key=${modal.key} botId=${modal.botId} slug=${modal.slug}
        workspaceId=${workspace.id}
        botModel=${botObj && botObj.model} defaults=${home}
        catalog=${catalog} refreshModels=${refreshModels}
        projects=${botProjects} approvalMode=${approvalMode}
        onBack=${modal.back ? () => onNavigate(modal.back) : null}
        onClose=${onClose} act=${act} />
    </div>`;
  } else if (modal.kind === "doc") {
    const doc = docs[modal.key] || { board: "bot:" + modal.botId, bot: modal.botId, what: modal.what };
    const what = doc.what || modal.what;
    content = html`<div class="graph-modal graph-modal-doc" role="dialog" aria-modal="true"
        aria-label=${what === "memory" ? "MEMORY.md" : "SOUL.md"}>
      <${BotDocWindow} key=${modal.key} modal=${true} readOnly=${what === "memory"}
        onBack=${modal.back ? () => onNavigate(modal.back) : null}
        onClose=${onClose} focused=${true} doc=${doc} act=${act} />
    </div>`;
  }

  return html`<div class="graph-modal-backdrop" onMouseDown=${e => { if (e.target === e.currentTarget) onClose(); }}>
    ${content}
  </div>`;
}
