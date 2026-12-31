// Living Organic Graph canvas: spring-simulated floating nodes, curved SVG edges, and floating action pills.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { openContextMenu, taskMenuItems } from "./contextmenu.js";
import { botCatalog } from "./catalog.js";
import { ownerOf } from "./conversation.js";
import { copyText } from "./copy.js";
import { Svg, useTheme } from "./theme.js";
import { api } from "./api.js";
import { drag, pinch, swallowClick } from "./drag.js";
import { createSim } from "./physics.js";
import { botStyle } from "./bot_styles.js";
import { createFxLayer } from "./fx.js";
import { linkOf, nodePart, nodeSize, setNodeBoxes } from "./links.js";
import { part } from "./parts.js";
import { Chat } from "./chat.js";
import { TaskPanel } from "./task.js";
import { FilesIcon } from "./filetree.js";
import {
  BotAvatar, BranchIcon, ChatPlusIcon, CloseIcon, ConfirmDelete, Dot, FolderIcon, SlidersIcon,
  agentClass, botHue, measures, nameOf, notice, seconds, shortModel, summary, taskColor, wtLabel, wtTitle, zoomAt,
} from "./canvas.js";
import { MemoryIcon, PlanIcon, SoulIcon } from "./plan.js";
import { ClosedButton, Countdown, isLeaving, working } from "./closed.js";
import { SketchIcon } from "./sketch.js";
import { ReloadIcon, WidgetFrame, WidgetIcon } from "./widget.js";
import { ModelFilterForm, WorkerPickForm, extensionSummary, isConnected, isPaused } from "./extensions.js";
import { WorkflowPanel, workflowSummary } from "./workflow.js";
import { RuleForm } from "./rule_form.js";
import { AgentIcon, AgentSelect, ModelPicker, useAgentModels } from "./picker.js";

export function buildGraph({
  workspaceId, bots = [], projects = [], tasks = [], chats = {}, blocks = [],
  active = [], flows = [], planRuns = [], saved = {},
  expandedChats = {}, expandedTasks = {}, expandedBots = {}, expandedProjects = {}, expandedWidgets = {}, expandedBlocks = {},
  hiddenArtifacts = {}, closed = new Map(),
}) {
  const closedOf = key => (closed.get(key) || { n: 0 }).n;
  const nodes = [], edges = [], nodeMap = new Map();
  const pushNode = n => { nodes.push(n); nodeMap.set(n.key, n); };
  const botIds = new Set(bots.map(b => b.id));
  const byId = (a, b) => a.id - b.id;

  const projList = [...projects].sort(byId);
  const projById = new Map(projList.map(p => [p.id, p]));
  const hasOrphanScripts = tasks.some(t => !t.chat_id && !t.project) || closedOf("project:0") > 0;
  if (hasOrphanScripts && !projList.some(p => p.id === 0)) projList.push({ id: 0, path: "", worktrees: [] });
  const projIds = new Set(projList.map(p => p.id));

  for (const b of [...bots].sort(byId)) {
    const botKey = "bot:" + b.id;
    const isExpanded = !!expandedBots[botKey];
    const linkedProjects = (b.projects || [])
      .map(pid => projById.get(pid))
      .filter(Boolean)
      .map(p => ({ id: p.id, name: nameOf(p.path), path: p.path }));
    pushNode({
      key: botKey, kind: "bot", id: b.id, name: b.name, label: b.label || null, model: b.model, color: b.color || null,
      avatar: b.avatar || null, avatar_url: b.avatar_url || null, style: b.style || null,
      projects: b.projects || [], projectsCount: (b.projects || []).length,
      linkedProjects,
      plans: b.plans || [],
      sketches: b.sketches || [],
      widgets: b.widgets || [],
      plugin_docs: b.plugin_docs || [],
      has_soul: !!b.has_soul,
      has_memory: !!b.has_memory,
      expanded: isExpanded,
      hue: botHue(b.id, b.name, b.color),
      r: isExpanded ? 155 : botStyle(b.style).radius,
      mass: isExpanded ? 2.1 : 1.8,
      anchor: true,
      activity: summary(active.filter(a => a.bot === b.id)),
    });
    const bHue = botHue(b.id, b.name, b.color);
    for (const w of b.widgets || []) {
      if (!w || !w.slug) continue;
      const wk = "widget:" + b.id + ":" + w.slug;
      if (hiddenArtifacts[wk] || nodeMap.has(wk)) continue;
      const wExpanded = !!expandedWidgets[wk];
      pushNode({
        key: wk, kind: "widget", botId: b.id, slug: w.slug, title: w.title || w.slug,
        parent: botKey, linkedProjects, expanded: wExpanded,
        r: wExpanded ? 230 : 36, mass: wExpanded ? 2.3 : 0.95,
      });
      edges.push({ a: botKey, b: wk, rest: wExpanded ? 310 : 185, strength: 0.075, cls: "widget-link", hue: bHue, active: false });
    }
    for (const sk of b.sketches || []) {
      if (!sk || !sk.slug) continue;
      const skk = "sketch:" + b.id + ":" + sk.slug;
      if (hiddenArtifacts[skk] || nodeMap.has(skk)) continue;
      pushNode({
        key: skk, kind: "sketch", botId: b.id, slug: sk.slug, title: sk.title || sk.slug,
        parent: botKey, r: 36, mass: 0.95,
      });
      edges.push({ a: botKey, b: skk, rest: 185, strength: 0.075, cls: "sketch-link", hue: bHue, active: false });
    }
  }

  for (const p of projList) {
    const projKey = "project:" + p.id;
    const wts = p.worktrees || [];
    const pExpanded = !!expandedProjects[projKey];
    pushNode({
      key: projKey, kind: "project", id: p.id, path: p.path,
      name: p.id === 0 ? "other tasks" : nameOf(p.path),
      worktrees: wts, worktreesCount: wts.length, closed: closedOf(projKey),
      expanded: pExpanded,
      r: pExpanded ? 155 : 44, mass: pExpanded ? 2.1 : 1.8, anchor: true,
      activity: summary(active.filter(a => !a.bot && a.project === p.id)),
    });
    wts.forEach((wt, wi) => {
      const wtKey = `wt:${p.id}-${wi}`;
      pushNode({
        key: wtKey, kind: "wt", board: projKey, projectId: p.id, wt, path: wt.path,
        label: wtLabel(wt), main: !!wt.main, r: 36, mass: 1.1, parent: projKey,
      });
      edges.push({ a: projKey, b: wtKey, rest: 190, strength: 0.085, cls: "wt-link" });
    });
  }

  const pathIn = (cwd, root) => !!(cwd && root && (cwd === root || cwd.startsWith(root.replace(/\/+$/, "") + "/")));
  const projectIdForCwd = cwd => {
    if (!cwd) return null;
    for (const p of projList) {
      if (!p.id) continue;
      if (pathIn(cwd, p.path)) return p.id;
      for (const wt of p.worktrees || []) if (pathIn(cwd, wt.path)) return p.id;
    }
    return null;
  };

  const botHueById = new Map();
  for (const b of bots) botHueById.set(b.id, botHue(b.id, b.name, b.color));

  const wtFor = (projId, cwd) => {
    const proj = nodeMap.get("project:" + projId);
    const wts = proj && proj.worktrees;
    if (!wts || !wts.length) return "project:" + projId;
    let wi = cwd ? wts.findIndex(w => w.path === cwd) : -1;
    if (wi < 0) wi = Math.max(0, wts.findIndex(w => w.main));
    return `wt:${projId}-${wi}`;
  };

  const chatEntries = new Map();
  for (const [key, c] of Object.entries(chats)) {
    if (!c || (saved[key] && saved[key].open === false)) continue;
    const [kind, oid] = (c.board || "").split(":");
    const id = +oid;
    if ((kind === "bot" && botIds.has(id)) || (kind === "project" && projIds.has(id))) {
      chatEntries.set(key, { key, chatId: key.startsWith("chat:") ? +key.slice(5) : null, board: c.board, title: c.title || "", cwd: c.cwd, artifact: c.artifact || null });
    }
  }
  for (const a of active) {
    if (workspaceId && a.workspace && a.workspace !== workspaceId) continue;
    const key = "chat:" + a.chat;
    if (chatEntries.has(key)) {
      if (a.artifact && !chatEntries.get(key).artifact) chatEntries.get(key).artifact = a.artifact;
      continue;
    }
    const board = a.bot ? "bot:" + a.bot : a.project ? "project:" + a.project : null;
    if (!board || !nodeMap.has(board)) continue;
    chatEntries.set(key, { key, chatId: a.chat, board, title: a.title || "", cwd: a.cwd, artifact: a.artifact || null });
  }

  const tasksByChat = new Map(), scriptTasks = new Map();
  for (const t of tasks) {
    if (t.chat_id) {
      const ck = "chat:" + t.chat_id;
      if (!tasksByChat.has(ck)) tasksByChat.set(ck, []);
      tasksByChat.get(ck).push(t);
    } else {
      const pk = wtFor(t.project || 0, t.cwd);
      if (!scriptTasks.has(pk)) scriptTasks.set(pk, []);
      scriptTasks.get(pk).push(t);
    }
  }

  const activeBotProjects = new Set();
  const activeWorktrees = new Set();
  for (const a of active) {
    if (a.activity !== "busy") continue;
    if (a.bot) {
      const pid = a.project || projectIdForCwd(a.cwd);
      if (pid) activeBotProjects.add(a.bot + ":" + pid);
    } else if (a.project) {
      const wk = wtFor(a.project, a.cwd);
      if (wk.startsWith("wt:")) activeWorktrees.add(wk);
    }
  }
  for (const t of tasks) {
    if (t.status !== "running") continue;
    const pid = t.project || projectIdForCwd(t.cwd);
    if (t.chat_id) {
      const c = chatEntries.get("chat:" + t.chat_id);
      if (c && c.board && c.board.startsWith("bot:") && pid) {
        activeBotProjects.add(c.board.slice(4) + ":" + pid);
      } else if (pid) {
        const wk = wtFor(pid, t.cwd);
        if (wk.startsWith("wt:")) activeWorktrees.add(wk);
      }
    } else if (pid) {
      const wk = wtFor(pid, t.cwd);
      if (wk.startsWith("wt:")) activeWorktrees.add(wk);
    }
  }

  for (const e of edges) {
    if (e.cls === "wt-link" && e.b.startsWith("wt:")) e.active = activeWorktrees.has(e.b);
  }

  for (const b of bots) {
    const a = "bot:" + b.id;
    const hue = botHueById.get(b.id);
    for (const pid of b.projects || []) {
      const bKey = "project:" + pid;
      const pNode = nodeMap.get(bKey);
      if (pNode) {
        const isAct = activeBotProjects.has(b.id + ":" + pid);
        pNode.caught = true;
        if (isAct) pNode.preyActive = true;
        edges.push({
          a, b: bKey, rest: 460, strength: 0.035, cls: "access",
          bot: b, projectId: pid, hue, active: isAct,
        });
      }
    }
  }

  const emitTasks = (parentKey, list, taskRest = 185, hue) => {
    const sessions = new Map();
    for (const t of list) {
      const tk = "task:" + t.id;
      const isExpanded = !!expandedTasks[tk];
      const running = t.status === "running";
      pushNode({
        key: tk, kind: "task", task: t, parent: parentKey,
        expanded: isExpanded,
        r: isExpanded ? 215 : 38,
        mass: isExpanded ? 2.2 : 0.95,
      });
      edges.push({ a: parentKey, b: tk, rest: isExpanded ? 265 : taskRest, strength: 0.085, cls: "task-link", hue, active: running });
      const sess = t.session_id && `${t.agent}\n${t.session_id}`;
      if (sess && sessions.has(sess)) edges.push({ a: sessions.get(sess), b: tk, rest: 120, strength: 0.06, cls: "session", hue, active: running });
      if (sess) sessions.set(sess, tk);
    }
  };

  const planRunByChat = new Map();
  for (const run of planRuns) {
    if (!botIds.has(run.bot)) continue;
    const prKey = "planrun:" + run.bot + "-" + run.slug;
    if (nodeMap.has(prKey)) continue;
    const rTasks = tasks.filter(t => t.chat_id === run.chat_id);
    const flowCls = "plan-flow" + (run.busy ? " active" : "");
    const hue = botHueById.get(run.bot);
    pushNode({
      key: prKey, kind: "planrun", botId: run.bot, slug: run.slug, title: run.title,
      section: run.section || (run.progress && run.progress.current_section) || "",
      progress: run.progress || null,
      chatId: run.chat_id, busy: !!run.busy, tasks: rTasks, closed: closedOf("chat:" + run.chat_id), r: 42, mass: 1.2, parent: "bot:" + run.bot,
    });
    edges.push({ a: "bot:" + run.bot, b: prKey, rest: 195, strength: 0.08, cls: flowCls, hue, active: !!run.busy });
    if (run.chat_id) planRunByChat.set(run.chat_id, { key: prKey, cls: flowCls, busy: !!run.busy });
    const targets = new Map();
    for (const t of rTasks) {
      const tk = t.project ? wtFor(t.project, t.cwd) : null;
      const targetKey = (tk && nodeMap.has(tk)) ? tk : (t.project && nodeMap.has("project:" + t.project) ? "project:" + t.project : null);
      if (!targetKey) continue;
      const running = t.status === "running" || t.status === "queued";
      targets.set(targetKey, (targets.get(targetKey) || false) || running);
    }
    for (const [targetKey, hasRunningTask] of targets.entries()) {
      const isAct = !!(run.busy || hasRunningTask);
      edges.push({
        a: prKey, b: targetKey, rest: 260, strength: 0.02,
        cls: "plan-target" + (isAct ? " active" : ""), hue, active: isAct,
      });
    }
  }

  const activeArtifacts = new Set();
  for (const c of chatEntries.values()) {
    const pr = c.chatId ? planRunByChat.get(c.chatId) : null;
    const [kind, oid] = c.board.split(":");
    let parentKey = pr && nodeMap.has(pr.key) ? pr.key : (kind === "bot" ? c.board : wtFor(+oid, c.cwd));
    let displayTitle = c.title;
    if (!pr && kind === "bot") {
      let art = c.artifact;
      if (!art && c.title) {
        const wm = c.title.match(/^Widget\s+`([^`]*)`\s+\(([\w_-]+)\)/);
        const sm = !wm && c.title.match(/^Sketch\s+`([^`]*)`\s+\(([\w_-]+)\)/);
        if (wm) art = { kind: "widget", slug: wm[2], title: wm[1] };
        else if (sm) art = { kind: "sketch", slug: sm[2], title: sm[1] };
      }
      if (art && art.slug) {
        const artKey = `${art.kind}:${oid}:${art.slug}`;
        if (hiddenArtifacts[artKey]) continue;
        if (nodeMap.has(artKey)) {
          parentKey = artKey;
          displayTitle = (art.title || art.slug) + " · chat";
        }
      }
    }
    const mine = tasksByChat.get(c.key) || [];
    const actItem = active.find(a => "chat:" + a.chat === c.key);
    const isExpanded = !!expandedChats[c.key];
    const chatBusy = !!(actItem && actItem.activity === "busy");
    if (chatBusy && (parentKey.startsWith("widget:") || parentKey.startsWith("sketch:"))) {
      activeArtifacts.add(parentKey);
    }
    const hue = kind === "bot" ? botHueById.get(+oid) : undefined;
    pushNode({
      key: c.key, kind: "chat", chatId: c.chatId, board: c.board, cwd: c.cwd, title: displayTitle,
      activity: actItem && actItem.activity, tasksCount: mine.length, closed: closedOf(c.key), expanded: isExpanded,
      r: isExpanded ? 225 : 40, mass: isExpanded ? 2.4 : 1.0, parent: parentKey,
    });
    const edgeCls = pr ? pr.cls : (parentKey.startsWith("wt:") ? "wt-link" : "chat-link");
    edges.push({
      a: parentKey, b: c.key, rest: isExpanded ? 320 : (pr ? 195 : 225), strength: 0.075,
      cls: edgeCls, hue, active: chatBusy || !!(pr && pr.busy),
    });
    emitTasks(c.key, mine, isExpanded ? 270 : 185, hue);
  }
  for (const e of edges) {
    if ((e.cls === "widget-link" || e.cls === "sketch-link") && activeArtifacts.has(e.b)) e.active = true;
  }
  for (const [parentKey, list] of scriptTasks.entries()) {
    if (nodeMap.has(parentKey)) emitTasks(parentKey, list);
  }
  for (const bl of blocks) {
    if (!bl || !bl.id) continue;
    if (bl.parent_key && hiddenArtifacts[bl.parent_key]) continue;
    const bk = "block:" + bl.id;
    if (nodeMap.has(bk)) continue;
    const bExpanded = !!expandedBlocks[bk];
    const hasParent = !!(bl.parent_key && nodeMap.has(bl.parent_key));
    pushNode({
      key: bk, kind: "block", block: bl, flow: flows.find(f => f.block === bl.id), parent: hasParent ? bl.parent_key : null,
      expanded: bExpanded, r: bExpanded ? (bl.kind === "extension" ? 235 : 170) : 44, mass: bExpanded ? 2.1 : 0.95,
    });
    if (hasParent) {
      edges.push({ a: bl.parent_key, b: bk, rest: bExpanded ? 260 : 190, strength: 0.07, cls: "block-link", active: false });
    }
  }
  // A theme may give an element another size, which the physics follows.
  for (const n of nodes) {
    const { radius, width, height } = nodeSize(n);
    // A closed bot also needs room for its web or legs, which are drawn around it.
    const around = n.kind === "bot" && !n.expanded ? 22 : 0;
    n.hw = (radius || width / 2) + around;
    n.hh = (radius || height / 2) + around;
    const def = n.kind !== "bot" && !n.expanded && part(nodePart(n.kind));
    if (!def || !(def.radius || def.width || def.height)) continue;
    n.r = radius || Math.max(30, (width + height) / 5);
  }
  return { nodes, edges };
}

// The round mark at the corner of every closed card, with the icon of what it is.
const Seal = ({ icon, children }) => html`<span class="g-seal" aria-hidden="true">${children || html`<${Svg} name=${icon} size=${13} />`}</span>`;

const EyeToggleIcon = ({ hidden }) => html`<${Svg} name=${hidden ? "hidden" : "visible"} size=${13} />`;

export function PlanPopover({ bot, pos, camera, defaults, catalog, refreshModels, act, onClose }) {
  const [goal, setGoal] = useState("");
  const [agent, setAgent] = useState("");
  const [model, setModel] = useState("");
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState("");
  const inputRef = useRef();
  const agentModels = useAgentModels(agent);
  const acpAgents = (catalog && catalog.agents || []).filter(a => a.acp);

  useEffect(() => {
    requestAnimationFrame(() => inputRef.current && inputRef.current.focus({ preventScroll: true }));
  }, [bot.id]);

  const submit = async e => {
    if (e) e.preventDefault();
    const text = goal.trim();
    if (!text || busy) return;
    setBusy(true);
    setProblem("");
    try {
      const opts = {};
      if (agent) opts.engine = agent;
      if (model) opts.model = model;
      await act.createPlan(bot.id, text, opts);
      setGoal("");
      onClose();
    } catch (err) {
      setProblem(err.message);
    } finally {
      setBusy(false);
    }
  };

  const sx = pos.x * camera.z + camera.x;
  const sy = (pos.y + bot.r) * camera.z + camera.y + 12;
  return html`<form class="plan-popover graph-plan-popover" style=${{ left: sx + "px", top: sy + "px" }}
      onPointerDown=${e => e.stopPropagation()} onSubmit=${submit}
      onKeyDown=${e => { if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); onClose(); } }}>
    <div class="plan-popover-head"><strong>Create plan</strong><small>${bot.name}</small></div>
    <textarea ref=${inputRef} rows="3" placeholder="What do you want to plan?" value=${goal}
      onInput=${e => { setProblem(""); setGoal(e.currentTarget.value); }}
      onKeyDown=${e => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } }} />
    <div class="plan-popover-controls">
      <${AgentSelect} value=${agent} agents=${acpAgents} directAcp=${true} down=${true}
        onSelect=${a => { setAgent(a); setModel(""); setProblem(""); }} />
      ${!agent
        ? html`<${ModelPicker} key="teia" value=${model} placeholder=${bot.model || (defaults && defaults.model) || "provider/model"}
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
    </div>
    ${problem && html`<div class="plan-popover-err">${problem}</div>`}
    <div class="plan-popover-foot">
      <button type="button" onClick=${onClose}>Cancel</button>
      <button type="submit" class="plan-create-btn" disabled=${busy || !goal.trim()}>${busy ? "Starting..." : "Create"}</button>
    </div>
  </form>`;
}

export function ActionPill({ node, pos, camera, viewEl, planning, onPlanToggle, act, onDismiss }) {
  const btns = [];
  if (node.kind === "bot") {
    btns.push({ label: "+ Chat", icon: html`<${ChatPlusIcon} />`, run: () => { onDismiss(); act.newChat(node.key); } });
    btns.push({ label: "+ Plan", icon: html`<${PlanIcon} />`, active: planning, run: () => onPlanToggle(!planning) });
    btns.push({ label: "Files", icon: html`<${FilesIcon} />`, run: () => { onDismiss(); act.openBotFiles(node.id, node.name); } });
    btns.push({ label: "Settings", icon: html`<${SlidersIcon} />`, run: () => { onDismiss(); act.select(node.key); } });
  } else if (node.kind === "project" && node.id > 0) {
    if (node.worktreesCount === 0) btns.push({ label: "+ Chat", icon: html`<${ChatPlusIcon} />`, run: () => { onDismiss(); act.newChat(node.key); } });
    btns.push({ label: "Files", icon: html`<${FilesIcon} />`, run: () => { onDismiss(); act.openExplorer({ scope: "project", id: node.id, title: node.name }); } });
    btns.push({ label: "Remove", icon: html`<${CloseIcon} />`, danger: true, run: () => { onDismiss(); act.removeProject(node.id); } });
  } else if (node.kind === "wt") {
    btns.push({ label: "+ Chat", icon: html`<${ChatPlusIcon} />`, run: () => { onDismiss(); act.newChat(node.board, node.path); } });
    btns.push({ label: "Files", icon: html`<${FilesIcon} />`, run: () => { onDismiss(); act.openExplorer({ scope: "project", id: node.projectId, cwd: node.path, title: `${nameOf(node.path)} (${node.label})` }); } });
  }
  if (!btns.length) return null;
  const vw = viewEl ? viewEl.clientWidth : 900;
  const sx = Math.max(120, Math.min(vw - 120, pos.x * camera.z + camera.x));
  const aboveY = (pos.y - node.r) * camera.z + camera.y - 12;
  const below = aboveY < 54;
  const sy = below ? (pos.y + node.r) * camera.z + camera.y + 12 : aboveY;
  return html`<div class=${"graph-actions" + (below ? " below" : "")} style=${{ left: sx + "px", top: sy + "px" }} onPointerDown=${e => e.stopPropagation()}>
    ${btns.map(b => html`<button key=${b.label} type="button"
      class=${"graph-act-btn" + (b.active ? " active" : "") + (b.danger ? " danger" : "")}
      onClick=${b.run}>${b.icon}<span>${b.label}</span></button>`)}
  </div>`;
}

const ExpandModalIcon = () => html`<${Svg} name="expand" size=${14} />`;

const CollapseIcon = () => html`<${Svg} name="minus" size=${14} />`;

const BLOCK_ICONS = ["checklist", "link", "media", "card", "extension"];
const isWorkflow = block => block.kind === "extension" && !!block.meta && block.meta.type === "workflow";

// The declared spec of an extension type the page has no hand-written form for: a rule of a plugin. Nil
// for the built-ins and for a type whose plugin was removed.
const ruleSpecOf = (block, ruleTypes) => {
  const type = block && block.meta && block.meta.type;
  return (type && (ruleTypes || []).find(t => t.name === type)) || null;
};

// An extension that is a plugin rule: not one of the built-in hand-written forms. One whose type is not in
// the known rule types (its plugin is gone) can only be turned off or deleted.
const isRuleBlock = block => !!block && block.kind === "extension" && !!block.meta
  && block.meta.type !== "model-filter" && block.meta.type !== "worker-pick" && block.meta.type !== "workflow";
const isLostRule = (block, ruleTypes) => isRuleBlock(block) && !ruleSpecOf(block, ruleTypes);

// One menu entry per rule type a plugin contributes. Its own title, and the extension icon.
const pluginRuleItems = (ruleTypes, onOpen) => (ruleTypes || [])
  .filter(t => t.plugin)
  .map(t => ({ label: `${t.title}${t.hook ? ` (${t.hook})` : ""}`, icon: "block-extension", onSelect: () => onOpen(t.name) }));
const BlockKindIcon = ({ kind, workflow }) => {
  const name = workflow ? "workflow" : kind === "pdf" ? "file" : "block-" + (BLOCK_ICONS.includes(kind) ? kind : "note");
  return html`<${Svg} name=${name} size=${13} />`;
};
const PluginDocIcon = () => html`<${Svg} name="block-extension" size=${13} />`;

function InlineWidgetCard({ node, approvalMode, act, zoom = 1 }) {
  const sizeKey = "teia.widgetSize." + node.key;
  const [htmlContent, setHtmlContent] = useState("");
  const [title, setTitle] = useState(node.title || node.slug);
  const [loading, setLoading] = useState(true);
  const [problem, setProblem] = useState("");
  const [toast, setToast] = useState("");
  const [reloadSeq, setReloadSeq] = useState(0);
  const [size, setSize] = useState(() => {
    try {
      const raw = localStorage.getItem(sizeKey);
      if (!raw) return null;
      const p = JSON.parse(raw);
      if (p && Number.isFinite(p.w) && Number.isFinite(p.h)) {
        return {
          w: Math.max(300, Math.min(960, Math.round(p.w))),
          h: Math.max(220, Math.min(760, Math.round(p.h))),
        };
      }
    } catch {}
    return null;
  });
  const toastTimerRef = useRef(0);
  const cardRef = useRef();

  useEffect(() => () => clearTimeout(toastTimerRef.current), []);

  const showToast = msg => {
    clearTimeout(toastTimerRef.current);
    setToast(msg);
    toastTimerRef.current = setTimeout(() => setToast(""), 3200);
  };

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setProblem("");
    api(`/api/bots/${node.botId}/widgets/${node.slug}`).then(
      r => {
        if (cancelled) return;
        setHtmlContent(typeof r.html === "string" ? r.html : "");
        setTitle(r.title || node.title || node.slug);
        setLoading(false);
      },
      err => {
        if (cancelled) return;
        setProblem(err.message);
        setLoading(false);
      }
    );
    return () => { cancelled = true; };
  }, [node.botId, node.slug, reloadSeq]);

  const sendWidgetAsk = async (instruction, action, toastMsg) => {
    setProblem("");
    try {
      const body = { instruction };
      if (action) body.action = action;
      await api(`/api/bots/${node.botId}/widgets/${node.slug}/ask`, body);
      if (toastMsg) showToast(toastMsg);
      if (act && act.reload) act.reload();
    } catch (err) {
      setProblem(err.message);
    }
  };

  const handleAsk = text => sendWidgetAsk(text, null, "Sent to bot");
  const handleAction = (instruction, action) =>
    sendWidgetAsk(instruction, action, action && action.name ? "Triggered: " + action.name : "Sent to bot");

  const startResize = (e, dir) => {
    if (e.button !== 0) return;
    const el = cardRef.current;
    if (!el) return;
    e.stopPropagation();
    e.preventDefault();
    const startW = el.offsetWidth, startH = el.offsetHeight;
    const z = zoom || 1;
    let latest = { w: startW, h: startH };
    drag(e, {
      body: "resizing",
      move: (ev, dx, dy) => {
        const w = dir.includes("e") ? Math.max(300, Math.min(960, Math.round(startW + dx / z))) : startW;
        const h = dir.includes("s") ? Math.max(220, Math.min(760, Math.round(startH + dy / z))) : startH;
        latest = { w, h };
        setSize(latest);
      },
      end: cancelled => {
        if (cancelled) return;
        try { localStorage.setItem(sizeKey, JSON.stringify(latest)); } catch {}
      },
    });
  };

  const resetSize = e => {
    e.stopPropagation();
    setSize(null);
    try { localStorage.removeItem(sizeKey); } catch {}
  };

  return html`<div ref=${cardRef} class="g-widget-inline jelly-expand"
    style=${size ? { width: size.w + "px", height: size.h + "px" } : undefined}>
    <div class="g-widget-inline-bar">
      <span class="g-widget-inline-icon"><${WidgetIcon} /></span>
      <span class="g-widget-inline-title" title=${title}>${title}</span>
      ${toast && html`<span class="widget-toast" role="status">${toast}</span>`}
      <div class="g-widget-inline-actions">
        <button type="button" class="icon head-btn" title="Reload widget" aria-label="Reload widget"
          onClick=${e => { e.stopPropagation(); setReloadSeq(n => n + 1); }}><${ReloadIcon} /></button>
        <button type="button" class="icon head-btn" title="Open full widget editor" aria-label="Open full widget editor"
          onClick=${e => { e.stopPropagation(); act.openWidget(node.botId, node.slug, title); }}><${ExpandModalIcon} /></button>
        <button type="button" class="icon head-btn" title="Collapse" aria-label="Collapse"
          onClick=${e => { e.stopPropagation(); act.collapseWidget(node.key); }}><${CollapseIcon} /></button>
      </div>
    </div>
    <div class="g-widget-inline-body" onPointerDown=${e => e.stopPropagation()} onWheel=${e => e.stopPropagation()}>
      ${problem && html`<div class="notice problem">${problem}</div>`}
      ${loading
        ? html`<div class="widget-empty">Loading widget...</div>`
        : html`<${WidgetFrame}
            botId=${node.botId}
            slug=${node.slug}
            htmlContent=${htmlContent}
            title=${title}
            reloadSeq=${reloadSeq}
            projects=${node.linkedProjects}
            approvalMode=${approvalMode}
            onAsk=${handleAsk}
            onAction=${handleAction}
            onProblem=${setProblem}
            onToast=${showToast}
            act=${act} />`}
    </div>
    <div class="g-widget-resize-e" title="Drag to resize width (double-click to reset)"
      onPointerDown=${e => startResize(e, "e")} onDblClick=${resetSize} />
    <div class="g-widget-resize-s" title="Drag to resize height (double-click to reset)"
      onPointerDown=${e => startResize(e, "s")} onDblClick=${resetSize} />
    <div class="g-widget-resize-se" title="Drag to resize (double-click to reset)"
      onPointerDown=${e => startResize(e, "se")} onDblClick=${resetSize} />
  </div>`;
}

// The X of a worker or a conversation, only where closing keeps everything: what deletes stays in the menu, which asks first.
export function CloseX({ node, act, cls = "cut g-close" }) {
  const t = node.task;
  const close = node.kind === "chat" ? () => act.closeChat(node.key)
    : node.kind === "task" && !working(t) && t.closed !== 1 ? () => act.closeTask(t.id) : null;
  const label = `Close; the ${t ? "worker" : "conversation"} is kept`;
  return close && html`<button type="button" class=${cls} title=${label} aria-label=${label}
    onClick=${e => { e.stopPropagation(); close(); }}><${CloseIcon} /></button>`;
}

export function nodeMenuItems(node, { act, setPlanPopoverBot, ruleTypes, defaults } = {}) {
  if (!node) return [];
  switch (node.kind) {
    case "bot":
      return [
        { label: "New chat", icon: "chat-new", onSelect: () => act.newChat(node.key) },
        {
          label: "Create",
          icon: "plus",
          children: [
            { label: "New plan", icon: "plan", onSelect: () => setPlanPopoverBot && setPlanPopoverBot(node.id) },
            ...botCatalog(defaults, act).map(e => ({ label: e.label, icon: e.icon, onSelect: () => e.onSelect(node.id) })),
          ],
        },
        {
          label: "Rules & flow",
          icon: "block-extension",
          children: [
            { label: "Model filter", icon: "block-extension", onSelect: () => act.openExtension("model-filter", node.key) },
            { label: "Worker picker", icon: "block-extension", onSelect: () => act.openExtension("worker-pick", node.key) },
            { label: "New workflow", icon: "workflow", onSelect: () => act.openExtension("workflow", node.key) },
            ...pluginRuleItems(ruleTypes, name => act.openExtension(name, node.key)),
          ],
        },
        { sep: true },
        { label: "Browse files", icon: "files", onSelect: () => act.openExplorer({ scope: "bot", id: node.id, title: node.name }) },
        { label: "Open soul", icon: "soul", onSelect: () => act.openDoc(node.id, "soul") },
        { label: "Open memory", icon: "memory", onSelect: () => act.openDoc(node.id, "memory") },
        { label: "Bot settings", icon: "sliders", onSelect: () => act.select(node.key) },
      ];
    case "project": {
      if (!(node.id > 0)) {
        return node.closed > 0
          ? [
              { label: `Closed workers (${node.closed})`, icon: "clock", onSelect: () => act.showClosed(node.key) },
              { label: `Delete closed (${node.closed})`, icon: "trash", danger: true, confirm: true, onSelect: () => act.removeClosedKey(node.key) },
            ]
          : [];
      }
      const items = [
        { label: "New chat", icon: "chat-new", onSelect: () => act.newChat(node.key) },
        { label: "Browse files", icon: "files", onSelect: () => act.openExplorer({ scope: "project", id: node.id, title: node.name }) },
        { label: "Copy path", icon: "file", onSelect: () => copyText(node.path) },
      ];
      if (node.closed > 0) {
        items.push(
          { label: `Closed workers (${node.closed})`, icon: "clock", onSelect: () => act.showClosed(node.key) },
          { label: `Delete closed (${node.closed})`, icon: "trash", danger: true, confirm: true, onSelect: () => act.removeClosedKey(node.key) },
        );
      }
      items.push(
        { sep: true },
        { label: "Remove from workspace", icon: "close", danger: true, confirm: true, onSelect: () => act.removeProject(node.id) }
      );
      return items;
    }
    case "wt":
      return [
        { label: `New chat in ${node.label}`, icon: "chat-new", onSelect: () => act.newChat(node.board, node.path) },
        { label: "Browse files", icon: "files", onSelect: () => act.openExplorer({ scope: "project", id: node.projectId, cwd: node.path, title: `${node.label}` }) },
        { label: "Copy path", icon: "file", onSelect: () => copyText(node.path) },
      ];
    case "chat": {
      const items = [];
      if (act.expandToModal) items.push({ label: "Open in modal", icon: "expand", onSelect: () => act.expandToModal(node) });
      if (node.closed > 0) items.push(
        { label: `Closed workers (${node.closed})`, icon: "clock", onSelect: () => act.showClosed(node.key) },
        { label: `Delete closed (${node.closed})`, icon: "trash", danger: true, confirm: true, onSelect: () => act.removeClosedKey(node.key) },
      );
      items.push({ label: "Close window", icon: "close", onSelect: () => act.closeChat(node.key) });
      if (node.chatId) {
        items.push(
          {
            label: "Rules & flow",
            icon: "block-extension",
            children: [
              { label: "Model filter", icon: "block-extension", onSelect: () => act.openExtension("model-filter", node.key) },
              { label: "Worker picker", icon: "block-extension", onSelect: () => act.openExtension("worker-pick", node.key) },
              ...pluginRuleItems(ruleTypes, name => act.openExtension(name, node.key)),
            ],
          },
          { sep: true },
          { label: "Delete conversation", icon: "trash", danger: true, confirm: true, onSelect: () => act.removeChat(node.chatId) }
        );
      }
      return items;
    }
    case "task":
      return taskMenuItems(node.task, {
        onOpen: () => act.showTask(node.task.id),
        onCancel: () => act.cancelTask(node.task.id),
        onRepeat: () => act.again(node.task.id, "repeat"),
        onContinue: () => act.again(node.task.id, "continue"),
        onClose: () => act.closeTask(node.task.id),
        onDelete: () => act.removeTask(node.task.id),
      });
    case "widget":
      return [
        { label: "Open widget", icon: "widget", onSelect: () => act.openWidget(node.botId, node.slug, node.title) },
        { label: "Delete widget", icon: "trash", danger: true, confirm: true, onSelect: () => act.removeWidget(node.botId, node.slug) },
      ];
    case "sketch":
      return [
        { label: "Open sketch", icon: "sketch", onSelect: () => act.openSketch(node.botId, node.slug, node.title) },
        { label: "Delete sketch", icon: "trash", danger: true, confirm: true, onSelect: () => act.removeSketch(node.botId, node.slug) },
      ];
    case "block": {
      const items = [];
      const extension = node.block.kind === "extension", lost = isLostRule(node.block, ruleTypes);
      if (extension && isConnected(node.block) && (!lost || !isPaused(node.block))) items.push({ label: isPaused(node.block) ? "Turn on" : "Turn off", icon: isPaused(node.block) ? "play" : "stop", onSelect: () => act.toggleExtension(node.block) });
      if (extension) { if (!lost) items.push({ label: "Duplicate", icon: "copy", onSelect: () => act.duplicateExtension(node.block) }); }
      else if (act.startChatFromBlock) items.push({ label: "Start chat from block", icon: "chat-new", onSelect: () => act.startChatFromBlock(node.block) });
      if (act.removeBlock) items.push({ label: "Delete block", icon: "trash", danger: true, confirm: true, onSelect: () => act.removeBlock(node.block.id) });
      return items;
    }
    default:
      return [];
  }
}

export function canvasMenuItems(act, opts = {}) {
  const items = [];
  // The canvas menu attaches what it creates to the whole workspace: "all:<id>", not nothing.
  const all = opts.workspaceId ? "all:" + opts.workspaceId : "";
  if (act.createBot) items.push({ label: "New bot", icon: "bot-bot", onSelect: () => act.createBot() });
  if (act.addProject) items.push({ label: "Add project", icon: "project", onSelect: () => act.addProject() });
  if (act.promptNewBlock) items.push({ label: "New note block", icon: "block-note", onSelect: () => act.promptNewBlock() });
  if (act.openExtension) {
    items.push({
      label: "Rules & flow",
      icon: "block-extension",
      children: [
        { label: "New model filter", icon: "block-extension", onSelect: () => act.openExtension("model-filter", all) },
        { label: "New worker picker", icon: "block-extension", onSelect: () => act.openExtension("worker-pick", all) },
        { label: "New workflow", icon: "workflow", onSelect: () => act.openExtension("workflow") },
        ...pluginRuleItems(opts.ruleTypes, name => act.openExtension(name, all)),
      ],
    });
  }
  items.push({ sep: true });
  if (act.fitView) items.push({ label: "See everything", icon: "fit-view", onSelect: () => act.fitView() });
  if (act.tidy) items.push({ label: "Tidy up", icon: "tidy-up", onSelect: () => act.tidy() });
  if (!opts.isScene && act.resetZoom) items.push({ label: "Reset zoom (100%)", icon: "refresh", onSelect: () => act.resetZoom() });
  return items;
}

export function GraphNode({ node, pos, now, selected, actionActive, wireOver, expanded, zOrder, workspaceId, bots, projects, again, onChat, planPopoverBot, setPlanPopoverBot, defaults, catalog, refreshModels, approvalMode, hiddenArtifacts, chats, ruleTypes, act, camera }) {
  const style = { left: pos.x + "px", top: pos.y + "px" };
  const createEntries = botCatalog(defaults, act);
  const onCtx = e => openContextMenu(e, nodeMenuItems(node, { act, setPlanPopoverBot, ruleTypes, defaults }));
  if (node.kind === "bot") {
    const sub = node.model ? shortModel(node.model) : "bot";
    if (expanded) {
      const plans = node.plans || [];
      const sketches = node.sketches || [];
      const widgets = node.widgets || [];
      const pluginDocs = node.plugin_docs || [];
      const nativeEntries = createEntries.filter(e => e.kind === "native");
      const pluginEntries = createEntries.filter(e => e.kind === "plugin");
      const linked = node.linkedProjects || [];
      const planning = planPopoverBot === node.id;
      return html`<div class=${"g-node g-bot-inline" + (node.activity ? " " + node.activity : "") + (selected ? " selected" : "")}
          data-gnode=${node.key}
          style=${{ ...style, "--hue": node.hue, zIndex: 20 + zOrder }}
          onContextMenu=${onCtx}
          onPointerDownCapture=${e => { if (!e.target.closest(".g-bot-inline-actions")) act.raise(node.key); }}>
        <div class="g-bot-inline-bar">
          <${BotAvatar} name=${node.name} id=${node.id} color=${node.color} avatar=${node.avatar} avatarUrl=${node.avatar_url} />
          <div class="g-bot-inline-meta">
            <div class="g-bot-inline-title-row">
              <b title=${node.name}>${node.name}</b>
              ${node.label && html`<span class="bot-label-pill g-bot-label" title=${node.label}>${node.label}</span>`}
            </div>
            <small title=${node.model || "Agent default model"}>${sub}</small>
          </div>
          ${node.activity && html`<${Dot} activity=${node.activity} />`}
          <div class="g-bot-inline-actions">
            <button type="button" class="icon head-btn" title="Collapse to orb" aria-label="Collapse to orb"
              onClick=${e => { e.stopPropagation(); act.collapseBot(node.key); }}><${CollapseIcon} /></button>
          </div>
        </div>
        <div class="g-bot-inline-body">
          <div class="g-bot-chips">
            <button type="button" class=${"g-bot-chip g-bot-chip-doc g-bot-chip-soul" + (node.has_soul ? "" : " empty")}
              title="Open SOUL.md" onClick=${e => { e.stopPropagation(); act.openDoc(node.id, "soul"); }}>
              <${SoulIcon} /><span>SOUL.md</span>
            </button>
            <button type="button" class=${"g-bot-chip g-bot-chip-doc g-bot-chip-memory" + (node.has_memory ? "" : " empty")}
              title="Open MEMORY.md" onClick=${e => { e.stopPropagation(); act.openDoc(node.id, "memory"); }}>
              <${MemoryIcon} /><span>MEMORY.md</span>
            </button>
            ${linked.length > 0
              ? linked.map(p => html`<span key=${p.id} class="g-bot-chip g-bot-chip-proj" title=${p.name}>
                  <${FolderIcon} /><span>${p.name}</span>
                </span>`)
              : html`<span class="g-bot-hint">Drag port to connect a project</span>`}
          </div>
          ${plans.length > 0 && html`<details class="g-bot-group">
            <summary class="g-bot-group-head" onClick=${e => e.stopPropagation()}>
              <span class="g-bot-group-caret" aria-hidden="true"><${Svg} name="chevron-right" size=${12} /></span>
              <span class="g-bot-group-title">Plans</span>
              <span class="g-bot-group-count">${plans.length}</span>
            </summary>
            <div class="g-bot-group-list">
              ${plans.map(pl => html`<div key=${pl.slug} class="g-bot-plan-row">
                <button type="button" class="g-bot-plan-item" title=${pl.title || pl.slug}
                  onClick=${e => { e.stopPropagation(); act.openPlan(node.id, pl.slug, pl.title); }}>
                  <${PlanIcon} /><span>${pl.title || pl.slug}</span>
                </button>
                ${act.removePlan && html`<${ConfirmDelete} cls="g-bot-row-btn" label="Delete plan" resetKey=${pl.slug}
                  onConfirm=${() => act.removePlan(node.id, pl.slug)} />`}
              </div>`)}
            </div>
          </details>`}
          ${sketches.length > 0 && html`<details class="g-bot-group">
            <summary class="g-bot-group-head" onClick=${e => e.stopPropagation()}>
              <span class="g-bot-group-caret" aria-hidden="true"><${Svg} name="chevron-right" size=${12} /></span>
              <span class="g-bot-group-title">Sketches</span>
              <span class="g-bot-group-count">${sketches.length}</span>
            </summary>
            <div class="g-bot-group-list">
              ${sketches.map(sk => {
                const skKey = `sketch:${node.id}:${sk.slug}`;
                const isHidden = !!(hiddenArtifacts && hiddenArtifacts[skKey]);
                return html`<div key=${sk.slug} class="g-bot-plan-row">
                  <button type="button" class="g-bot-plan-item g-bot-sketch-item" title=${sk.title || sk.slug}
                    onClick=${e => { e.stopPropagation(); act.openSketch(node.id, sk.slug, sk.title); }}>
                    <${SketchIcon} /><span>${sk.title || sk.slug}</span>
                  </button>
                  <button type="button" class=${"icon g-bot-row-btn" + (isHidden ? " muted" : "")}
                    title=${isHidden ? "Show on canvas" : "Hide from canvas"}
                    aria-label=${isHidden ? "Show sketch on canvas" : "Hide sketch from canvas"}
                    onClick=${e => { e.stopPropagation(); act.toggleArtifactHidden(skKey); }}>
                    <${EyeToggleIcon} hidden=${isHidden} />
                  </button>
                  ${act.removeSketch && html`<${ConfirmDelete} cls="g-bot-row-btn" label="Delete sketch" resetKey=${sk.slug}
                    onConfirm=${() => act.removeSketch(node.id, sk.slug)} />`}
                </div>`;
              })}
            </div>
          </details>`}
          ${widgets.length > 0 && html`<details class="g-bot-group">
            <summary class="g-bot-group-head" onClick=${e => e.stopPropagation()}>
              <span class="g-bot-group-caret" aria-hidden="true"><${Svg} name="chevron-right" size=${12} /></span>
              <span class="g-bot-group-title">Widgets</span>
              <span class="g-bot-group-count">${widgets.length}</span>
            </summary>
            <div class="g-bot-group-list">
              ${widgets.map(wg => {
                const wgKey = `widget:${node.id}:${wg.slug}`;
                const isHidden = !!(hiddenArtifacts && hiddenArtifacts[wgKey]);
                return html`<div key=${wg.slug} class="g-bot-plan-row">
                  <button type="button" class="g-bot-plan-item g-bot-widget-item" title=${wg.title || wg.slug}
                    onClick=${e => { e.stopPropagation(); act.openWidget(node.id, wg.slug, wg.title); }}>
                    <${WidgetIcon} /><span>${wg.title || wg.slug}</span>
                  </button>
                  <button type="button" class=${"icon g-bot-row-btn" + (isHidden ? " muted" : "")}
                    title=${isHidden ? "Show on canvas" : "Hide from canvas"}
                    aria-label=${isHidden ? "Show widget on canvas" : "Hide widget from canvas"}
                    onClick=${e => { e.stopPropagation(); act.toggleArtifactHidden(wgKey); }}>
                    <${EyeToggleIcon} hidden=${isHidden} />
                  </button>
                  ${act.removeWidget && html`<${ConfirmDelete} cls="g-bot-row-btn" label="Delete widget" resetKey=${wg.slug}
                    onConfirm=${() => act.removeWidget(node.id, wg.slug)} />`}
                </div>`;
              })}
            </div>
          </details>`}
          ${pluginDocs.length > 0 && html`<details class="g-bot-group">
            <summary class="g-bot-group-head" onClick=${e => e.stopPropagation()}>
              <span class="g-bot-group-caret" aria-hidden="true"><${Svg} name="chevron-right" size=${12} /></span>
              <span class="g-bot-group-title">Plugins</span>
              <span class="g-bot-group-count">${pluginDocs.length}</span>
            </summary>
            <div class="g-bot-group-list">
              ${pluginDocs.map(doc => html`<div key=${doc.type + ":" + doc.slug} class="g-bot-plan-row">
                <button type="button" class="g-bot-plan-item" title=${doc.type + "/" + doc.slug}
                  onClick=${e => { e.stopPropagation(); act.openPlugin({ botId: node.id, type: doc.type, slug: doc.slug, title: doc.title }); }}>
                  <${PluginDocIcon} /><span>${doc.title || doc.slug}</span>
                </button>
                ${act.removePluginDoc && html`<${ConfirmDelete} cls="g-bot-row-btn" label="Delete plugin document" resetKey=${doc.type + ":" + doc.slug}
                  onConfirm=${() => act.removePluginDoc(node.id, doc.type, doc.slug)} />`}
              </div>`)}
            </div>
          </details>`}
          <div class="g-bot-actions">
            <div class="g-bot-primary-actions">
              <button type="button" class="g-bot-act-btn primary" onClick=${e => { e.stopPropagation(); act.newChat(node.key); }}>
                <${ChatPlusIcon} /><span>+ Chat</span>
              </button>
              <button type="button" class="g-bot-act-btn" onClick=${e => { e.stopPropagation(); act.openBotFiles(node.id, node.name); }}>
                <${FilesIcon} /><span>Files</span>
              </button>
              <button type="button" class="g-bot-act-btn" onClick=${e => { e.stopPropagation(); act.select(node.key); }}>
                <${SlidersIcon} /><span>Settings</span>
              </button>
            </div>
            <details class="g-bot-create-group" open=${planning || undefined}>
              <summary class="g-bot-create-summary" onClick=${e => e.stopPropagation()}>
                <${Svg} name="plus" size=${13} />
                <span>Create & rules</span>
                <span class="g-bot-group-caret" aria-hidden="true"><${Svg} name="chevron-right" size=${12} /></span>
              </summary>
              <div class="g-bot-create-body">
                <div class="g-bot-create-section">
                  <div class="g-bot-create-cat">Built-in</div>
                  <div class="g-bot-create-grid">
                    <button type="button" class=${"g-bot-act-btn" + (planning ? " active" : "")}
                      onClick=${e => { e.stopPropagation(); setPlanPopoverBot && setPlanPopoverBot(cur => cur === node.id ? null : node.id); }}>
                      <${PlanIcon} /><span>+ Plan</span>
                    </button>
                    ${nativeEntries.map(entry => html`<button key=${entry.id} type="button" class="g-bot-act-btn"
                      onClick=${e => { e.stopPropagation(); entry.onSelect(node.id); }}>
                      <${Svg} name=${entry.icon} /><span>+ ${entry.title}</span>
                    </button>`)}
                    <button type="button" class="g-bot-act-btn" onClick=${e => { e.stopPropagation(); act.createBlock({ parent_key: node.key, kind: "note", title: "New note", body: "" }); }}>
                      <${BlockKindIcon} kind="note" /><span>+ Block</span>
                    </button>
                  </div>
                </div>
                ${pluginEntries.length > 0 && html`<div class="g-bot-create-section">
                  <div class="g-bot-create-cat">Plugins</div>
                  <div class="g-bot-create-grid">
                    ${pluginEntries.map(entry => html`<button key=${entry.id} type="button" class="g-bot-act-btn"
                      onClick=${e => { e.stopPropagation(); entry.onSelect(node.id); }}>
                      <${Svg} name=${entry.icon} /><span>+ ${entry.title}</span>
                    </button>`)}
                  </div>
                </div>`}
                <div class="g-bot-create-section">
                  <div class="g-bot-create-cat">Rules & flow</div>
                  <div class="g-bot-create-grid">
                    <button type="button" class="g-bot-act-btn"
                      onClick=${e => { e.stopPropagation(); act.openExtension("model-filter", node.key); }}>
                      <${Svg} name="block-extension" /><span>Model filter</span>
                    </button>
                    <button type="button" class="g-bot-act-btn"
                      onClick=${e => { e.stopPropagation(); act.openExtension("worker-pick", node.key); }}>
                      <${Svg} name="block-extension" /><span>Worker picker</span>
                    </button>
                    <button type="button" class="g-bot-act-btn"
                      onClick=${e => { e.stopPropagation(); act.openExtension("workflow", node.key); }}>
                      <${Svg} name="workflow" /><span>Workflow</span>
                    </button>
                    ${(ruleTypes || []).filter(t => t.plugin).map(t => html`<button key=${t.name} type="button" class="g-bot-act-btn"
                      title=${t.plugin + " · " + t.title + (t.hook ? " (" + t.hook + ")" : "")}
                      onClick=${e => { e.stopPropagation(); act.openExtension(t.name, node.key); }}>
                      <${Svg} name="block-extension" /><span>${t.title}</span>
                    </button>`)}
                  </div>
                </div>
              </div>
            </details>
          </div>
        </div>
        <div class="g-port" data-port=${node.key} title="Drag to a project to connect or disconnect"></div>
      </div>`;
    }
    return html`<div class=${"g-node g-bot" + (node.activity ? " " + node.activity : "") + (selected || actionActive ? " selected" : "")}
        data-gnode=${node.key} style=${{ ...style, "--hue": node.hue, "--r": node.r + "px" }}
        onContextMenu=${onCtx}>
      <div class="g-body g-bot-orb">
        <${BotAvatar} name=${node.name} id=${node.id} color=${node.color} avatar=${node.avatar} avatarUrl=${node.avatar_url} />
        <b title=${node.name}>${node.name}</b>
        <small title=${sub}>${sub}</small>
        ${node.activity && html`<${Dot} activity=${node.activity} />`}
        <div class="g-port" data-port=${node.key} title="Drag to a project to connect or disconnect"></div>
      </div>
    </div>`;
  }
  if (node.kind === "project") {
    if (expanded) {
      const wts = node.worktrees || [];
      return html`<div class=${"g-node g-proj-inline" + (node.activity ? " " + node.activity : "") + (wireOver ? " over" : "")}
          data-gnode=${node.key}
          style=${{ ...style, zIndex: 20 + zOrder }}
          onContextMenu=${onCtx}
          onPointerDownCapture=${e => { if (!e.target.closest(".g-bot-inline-actions")) act.raise(node.key); }}>
        <div class="g-proj-inline-bar">
          <div class="proj-badge"><${FolderIcon} /></div>
          <div class="g-proj-inline-meta">
            <b title=${node.name}>${node.name}</b>
            ${node.path && html`<small title=${node.path}>${node.path}</small>`}
          </div>
          ${node.activity && html`<${Dot} activity=${node.activity} />`}
          <div class="g-bot-inline-actions">
            <button type="button" class="icon head-btn" title="Collapse project" aria-label="Collapse project"
              onClick=${e => { e.stopPropagation(); act.collapseProject(node.key); }}><${CollapseIcon} /></button>
          </div>
        </div>
        <div class="g-proj-inline-body">
          ${wts.length > 0 && html`<div class="g-proj-wt-list">
            <div class="g-bot-plans-label">Worktrees (${wts.length})</div>
            ${wts.map((wt, wi) => html`<div key=${wi} class="g-proj-wt-row" title=${wtTitle(wt)}>
              <${BranchIcon} />
              <span class="g-pill-label">${wtLabel(wt)}</span>
              ${wt.main && html`<span class="wt-main-tag">main</span>`}
              <button type="button" class="g-proj-wt-chat"
                onClick=${e => { e.stopPropagation(); act.newChat("project:" + node.id, wt.path); }}>+ Chat</button>
            </div>`)}
          </div>`}
          <div class="g-bot-actions">
            ${node.id > 0 && html`<button type="button" class="g-bot-act-btn"
              onClick=${e => { e.stopPropagation(); act.newChat(node.key); }}>
              <${ChatPlusIcon} /><span>+ Chat</span>
            </button>`}
            ${node.id > 0 && html`<button type="button" class="g-bot-act-btn"
              onClick=${e => { e.stopPropagation(); act.openExplorer({ scope: "project", id: node.id, title: node.name }); }}>
              <${FilesIcon} /><span>Files</span>
            </button>`}
            <${ClosedButton} n=${node.closed} cls="g-bot-act-btn" onClick=${() => act.showClosed(node.key)} />
            ${node.id > 0 && html`<button type="button" class="g-bot-act-btn"
              onClick=${e => { e.stopPropagation(); act.collapseProject(node.key); act.removeProject(node.id); }}>
              <${CloseIcon} /><span>Remove</span>
            </button>`}
          </div>
        </div>
      </div>`;
    }
    return html`<div class=${"g-node g-project" + (node.activity ? " " + node.activity : "") + (actionActive ? " selected" : "") + (wireOver ? " over" : "")}
        data-gnode=${node.key} style=${style} title=${node.path || node.name} onContextMenu=${onCtx}>
      <div class="g-body g-proj-core">
        <div class="proj-badge"><${FolderIcon} /></div>
        <b title=${node.name}>${node.name}</b>
        ${node.activity && html`<${Dot} activity=${node.activity} />`}
        <${ClosedButton} n=${node.closed} cls="on-card" onClick=${() => act.showClosed(node.key)} />
      </div>
    </div>`;
  }
  if (node.kind === "sketch") {
    return html`<div class=${"g-node g-sketch" + (actionActive ? " selected" : "")}
        data-gnode=${node.key} style=${style} title=${node.title || node.slug} onContextMenu=${onCtx}>
      <div class="g-body g-pill g-sketch-pill">
        <${Seal} icon="sketch" />
        <span class="g-pill-label">${node.title || node.slug}</span>
        <button type="button" class="icon g-pill-hide" title="Hide from canvas" aria-label="Hide sketch from canvas"
          onClick=${e => { e.stopPropagation(); act.toggleArtifactHidden(node.key); }}>
          <${EyeToggleIcon} hidden=${true} />
        </button>
      </div>
    </div>`;
  }
  if (node.kind === "wt") {
    return html`<div class=${"g-node g-wt" + (actionActive ? " selected" : "")} data-gnode=${node.key} style=${style} title=${wtTitle(node.wt)} onContextMenu=${onCtx}>
      <div class="g-body g-pill">
        <${Seal} icon="branch" />
        <span class="g-pill-label">${node.label}</span>
        ${node.main && html`<span class="wt-main-tag">main</span>`}
      </div>
    </div>`;
  }
  if (node.kind === "artifact") {
    const tip = node.sub ? `${node.label} — ${node.sub}` : node.label;
    return html`<div class=${"g-node g-artifact art-" + node.artKind + (actionActive ? " selected" : "")}
        data-gnode=${node.key} style=${style} title=${tip} onContextMenu=${onCtx}>
      <div class="g-body g-pill g-files-pill">
        <${Seal} icon="files" />
        <span class="g-files-meta">
          <span class="g-pill-label">${node.label}</span>
          ${node.sub && html`<span class="g-files-sub">${node.sub}</span>`}
        </span>
      </div>
    </div>`;
  }
  if (node.kind === "planrun") {
    const total = (node.tasks || []).length + (node.closed || 0);
    const done = (node.tasks || []).filter(t => t.status === "succeeded" || t.status === "failed" || t.status === "cancelled").length + (node.closed || 0);
    const statusText = node.busy ? "Executing..." : "Completed";
    const taskText = total > 0 ? `${done}/${total} task${total === 1 ? "" : "s"}` : "";
    const p = node.progress;
    const hasSteps = !!(p && p.total > 0);
    const pct = hasSteps ? Math.round((p.done / p.total) * 100) : 0;
    return html`<div class=${"g-node g-planrun" + (node.busy ? " busy" : "") + (selected ? " selected" : "")}
        data-gnode=${node.key} style=${style} title=${node.title || node.slug} onContextMenu=${onCtx}>
      <div class="g-body g-planrun-card">
        <${Seal} icon="plan" />
        <div class="g-planrun-top">
          <b class="g-planrun-title" title=${node.title || node.slug}>${node.title || node.slug}</b>
        </div>
        ${node.section && html`<div class="g-planrun-sec" title=${node.section}>${node.section}</div>`}
        ${hasSteps && html`<div class="g-planrun-progress">
          <div class="g-planrun-bar"><i style=${{ width: pct + "%" }} /></div>
          <span class="g-planrun-steps">${p.done}/${p.total}</span>
        </div>`}
        <div class="g-planrun-meta">
          <span class="g-planrun-status">
            ${node.busy ? html`<i class="dot" />` : html`<i class="g-planrun-done-dot" />`}
            <span>${statusText}</span>
          </span>
          ${taskText && html`<span class="g-planrun-count">${taskText}</span>`}
        </div>
      </div>
    </div>`;
  }
  if (node.kind === "chat") {
    if (expanded) {
      const owner = ownerOf(node.board, node.cwd, workspaceId, bots, projects);
      const title = node.title || "new conversation";
      const steady = expanded === "steady";
      return html`<div class=${"g-node g-chat-inline" + (node.activity ? " " + node.activity : "") + (steady ? " steady" : "")}
          data-gnode=${node.key}
          style=${{ ...style, zIndex: 20 + zOrder }}
          onContextMenu=${onCtx}
          onPointerDownCapture=${e => { if (!e.target.closest(".g-chat-inline-actions")) act.raise(node.key); }}>
        <div class="g-chat-inline-bar">
          <${Dot} activity=${node.activity} />
          <span class="g-chat-inline-owner" title=${owner.fullName}>${owner.fullName}</span>
          <span class="g-chat-inline-sep" aria-hidden="true">/</span>
          <span class="g-chat-inline-title" title=${title}>${title}</span>
          <div class="g-chat-inline-actions">
            <${ClosedButton} n=${node.closed} onClick=${() => act.showClosed(node.key)} />
            ${node.chatId && html`<${ConfirmDelete} cls="head-btn" resetKey=${node.chatId}
              onConfirm=${() => act.removeChat(node.chatId)} />`}
            <button type="button" class="icon head-btn" title="Open in full modal" aria-label="Open in full modal"
              onClick=${e => { e.stopPropagation(); act.expandToModal(node); }}><${ExpandModalIcon} /></button>
            <button type="button" class="icon head-btn" title="Collapse to bubble" aria-label="Collapse to bubble"
              onClick=${e => { e.stopPropagation(); act.collapseChat(node.key); }}><${CollapseIcon} /></button>
            <${CloseX} node=${node} act=${act} cls="icon head-btn" />
          </div>
        </div>
        <div class="g-chat-inline-body">
          <${Chat} key=${node.key} window=${node.key} id=${node.chatId ?? null} isBot=${owner.isBot} focus=${false}
            workspace=${workspaceId} cwd=${node.cwd} start=${owner.start} defaults=${defaults}
            catalog=${catalog} refreshModels=${refreshModels}
            onCreated=${newId => act.created(node.key, newId)}
            onTitle=${act.title}
            onTask=${act.showTask} />
        </div>
      </div>`;
    }
    return html`<div class=${"g-node g-chat" + (node.activity ? " " + node.activity : "")} data-gnode=${node.key} style=${style} title=${node.title || "new conversation"} onContextMenu=${onCtx}>
      <div class="g-body g-chat-card">
        <${Seal} icon="chat" />
        <${Dot} activity=${node.activity} />
        <span class="g-chat-title">${node.title || "new conversation"}</span>
        ${node.tasksCount > 0 && html`<span class="g-badge">${node.tasksCount}</span>`}
        <${ClosedButton} n=${node.closed} cls="on-card" onClick=${() => act.showClosed(node.key)} />
        <${CloseX} node=${node} act=${act} />
      </div>
    </div>`;
  }
  if (node.kind === "block") {
    const bl = node.block || {};
    const meta = (bl.meta && typeof bl.meta === "object") ? bl.meta : {};
    const accentColor = typeof meta.color === "string" && /^#[0-9a-f]{6}$/i.test(meta.color) ? meta.color : null;
    const kind = bl.kind || "note", workflow = isWorkflow(bl);
    // A plugin rule: a spec the page reads from /api/rule-types. Nil for a built-in or one whose plugin is gone.
    const spec = kind === "extension" ? ruleSpecOf(bl, ruleTypes) : null;
    const ruleSpec = !workflow && meta.type !== "model-filter" && meta.type !== "worker-pick" ? spec : null;
    const hookName = kind === "extension" ? (spec?.hook || (workflow ? "workflow" : meta.type === "model-filter" || meta.type === "worker-pick" ? "delegate" : null)) : null;
    const hookBadge = hookName ? (hookName === "workflow" ? "workflow" : "on: " + hookName) : null;
    const items = kind === "checklist" && Array.isArray(meta.items) ? meta.items : null;
    const doneCount = items ? items.filter(it => it && typeof it === "object" && it.done).length : 0;
    const safeUrl = typeof meta.url === "string" && /^https?:\/\//i.test(meta.url) ? meta.url : null;
    const pillText = meta.tag || meta.source || null;
    const blockStyle = accentColor ? { ...style, "--block-accent": accentColor } : style;
    // An old row can never crash the canvas: only a well-formed pdf meta gets a button.
    const pdfPath = kind === "pdf" && typeof meta.path === "string" && meta.path ? meta.path : null;
    const pdfOpen = pdfPath && (meta.scope === "project" || meta.scope === "bot") && Number.isInteger(meta.id) && meta.id >= 1;

    const paused = kind === "extension" && isPaused(bl);

    if (expanded) {
      const toggleItem = idx => {
        const nextItems = items.map((it, i) => i === idx
          ? (typeof it === "object" && it ? { ...it, done: !it.done } : { text: String(it || ""), done: true })
          : it);
        act.updateBlock(bl.id, { meta: { ...meta, items: nextItems } });
      };
      const extension = kind === "extension";
      return html`<div class=${"g-node g-block expanded" + (extension ? " extension" : "") + (selected ? " selected" : "") + (accentColor ? " accented" : "")}
          data-gnode=${node.key}
          style=${{ ...blockStyle, zIndex: 20 + zOrder }}
          onContextMenu=${onCtx}
          onPointerDownCapture=${e => { if (!e.target.closest(".g-block-inline-actions")) act.raise(node.key); }}>
        <div class="g-block-inline jelly-expand">
          <div class="g-block-inline-bar">
            <span class="g-block-inline-icon"><${BlockKindIcon} kind=${kind} workflow=${workflow} /></span>
            <span class="g-block-inline-title" title=${bl.title || "Untitled"}>${bl.title || "Untitled"}</span>
            ${hookBadge && html`<span class=${"g-hook-badge hook-" + hookName}>${hookBadge}</span>`}
            <div class="g-block-inline-actions">
              ${extension && isConnected(bl) && (!isLostRule(bl, ruleTypes) || !paused) && html`<button type="button" class=${"ext-switch" + (paused ? "" : " on")} role="switch" aria-checked=${!paused} aria-label="Turned on"
                title=${paused ? "Turn on" : "Turn off, without losing its settings"} onClick=${e => { e.stopPropagation(); act.toggleExtension(bl); }}>${paused ? "Off" : "On"}</button>`}
              <${ConfirmDelete} cls="icon head-btn" label="Delete block" resetKey=${bl.id}
                onConfirm=${() => act.removeBlock(bl.id)} />
              <button type="button" class="icon head-btn" title="Collapse" aria-label="Collapse"
                onClick=${e => { e.stopPropagation(); act.collapseBlock(node.key); }}><${CollapseIcon} /></button>
            </div>
          </div>
          <div class="g-block-inline-body" onPointerDown=${e => e.stopPropagation()} onWheel=${e => e.stopPropagation()}>
            ${workflow ? html`<${WorkflowPanel} key=${bl.id} block=${bl} bots=${bots} flow=${node.flow} catalog=${catalog} refreshModels=${refreshModels} act=${act} />`
              : !extension ? null
              : meta.type === "model-filter" ? html`<${ModelFilterForm} key=${bl.id} block=${bl} bots=${bots} chats=${chats} catalog=${catalog} refreshModels=${refreshModels} act=${act} />`
              : meta.type === "worker-pick" ? html`<${WorkerPickForm} key=${bl.id} block=${bl} bots=${bots} chats=${chats} act=${act} />`
              : ruleSpec ? html`<${RuleForm} key=${bl.id} block=${bl} spec=${ruleSpec} fields=${ruleSpec.fields} bots=${bots} chats=${chats} act=${act} />`
              : html`<p class="hint">The plugin that made this rule is not installed or not approved, so it does nothing. Turn it off, or install the plugin again.</p>`}
            ${(meta.tag || meta.source) && html`<div class="g-block-tags">
              ${meta.tag && html`<span class="g-block-tag">${String(meta.tag)}</span>`}
              ${meta.source && html`<span class="g-block-tag muted">${String(meta.source)}</span>`}
            </div>`}
            ${safeUrl && html`<a class="g-block-link" href=${safeUrl} target="_blank" rel="noopener noreferrer">${safeUrl}</a>`}
            ${items && html`<div class="g-block-checklist">
              ${items.map((it, idx) => {
                const checked = Boolean(it && typeof it === "object" && it.done);
                const label = typeof it === "string" ? it : ((it && (it.text || it.label)) || "");
                return html`<label key=${idx} class=${"g-block-check" + (checked ? " done" : "")}>
                  <input type="checkbox" checked=${checked} onChange=${() => toggleItem(idx)} />
                  <span>${label}</span>
                </label>`;
              })}
            </div>`}
            ${bl.body && !extension && html`<div class="g-block-text">${bl.body}</div>`}
            ${pdfPath && html`<div class="g-block-text muted">${pdfPath}</div>`}
            ${!extension && html`<div class="g-block-inline-foot">
              ${pdfOpen && html`<button type="button" class="g-bot-act-btn" onClick=${e => { e.stopPropagation(); act.openPdf(meta.scope, meta.id, typeof meta.cwd === "string" ? meta.cwd : null, meta.path, bl.title); }}>
                <${Svg} name="file" size=${13} /><span>Open PDF</span>
              </button>`}
              <button type="button" class="g-bot-act-btn" onClick=${e => { e.stopPropagation(); act.startChatFromBlock(bl); }}>
                <${ChatPlusIcon} /><span>New chat from block</span>
              </button>
            </div>`}
          </div>
        </div>
      </div>`;
    }

    return html`<div class=${"g-node g-block" + (selected ? " selected" : "") + (accentColor ? " accented" : "") + (paused ? " paused" : "")}
        data-gnode=${node.key} style=${blockStyle} title=${bl.title || "Block"} onContextMenu=${onCtx}>
      <div class="g-body g-block-card">
        <${Seal}><${BlockKindIcon} kind=${kind} workflow=${workflow} /><//>
        <div class="g-block-head">
          <span class="g-block-kind">${workflow ? "workflow" : kind}</span>
          ${hookBadge && html`<span class=${"g-hook-badge hook-" + hookName}>${hookBadge}</span>`}
          ${pillText && html`<span class="g-block-tag">${String(pillText)}</span>`}
        </div>
        <div class="g-block-title">${bl.title || "Untitled"}</div>
        ${items
          ? html`<div class="g-block-preview">${doneCount}/${items.length} done</div>`
          : kind === "extension" ? html`<div class="g-block-preview">${workflow ? workflowSummary(bl, node.flow)
              : ruleSpec ? `${ruleSpec.plugin} · ${ruleSpec.title}`
              : meta.type && meta.type !== "model-filter" && meta.type !== "worker-pick" ? "The plugin is not installed" : extensionSummary(bl)}</div>`
          : (bl.body ? html`<div class="g-block-preview">${bl.body}</div>` : null)}
      </div>
    </div>`;
  }
  if (node.kind === "widget") {
    if (expanded) {
      return html`<div class=${"g-node g-widget expanded" + (selected ? " selected" : "")}
          data-gnode=${node.key}
          style=${{ ...style, zIndex: 20 + zOrder }}
          onContextMenu=${onCtx}
          onPointerDownCapture=${e => { if (!e.target.closest(".g-widget-inline-actions")) act.raise(node.key); }}>
        <${InlineWidgetCard} node=${node} approvalMode=${approvalMode} act=${act} zoom=${camera ? camera.z : 1} />
      </div>`;
    }
    return html`<div class=${"g-node g-widget" + (selected ? " selected" : "")}
        data-gnode=${node.key} style=${style} title=${node.title || node.slug} onContextMenu=${onCtx}>
      <div class="g-body g-pill g-widget-pill">
        <${Seal} icon="widget" />
        <span class="g-pill-label">${node.title || node.slug}</span>
        <button type="button" class="icon g-pill-hide" title="Hide from canvas" aria-label="Hide widget from canvas"
          onClick=${e => { e.stopPropagation(); act.toggleArtifactHidden(node.key); }}>
          <${EyeToggleIcon} hidden=${true} />
        </button>
      </div>
    </div>`;
  }
  const t = node.task, model = t.model ? shortModel(t.model) : "";
  const stColor = taskColor(t);
  const live = working(t);
  if (expanded) {
    return html`<div class=${"g-node g-task-inline" + (selected ? " selected" : "")}
        data-gnode=${node.key}
        style=${{ ...style, "--state": stColor, zIndex: 20 + zOrder }}
        onContextMenu=${onCtx}
        onPointerDownCapture=${e => { if (!e.target.closest(".g-task-inline-actions")) act.raise(node.key); }}>
      <div class="g-task-inline-bar">
        <i class=${"g-task-inline-dot" + (live ? " live" : "")} title=${t.status} />
        <span class="task-id">#${t.id}</span>
        <span class=${agentClass(t.agent)}>${t.agent}</span>
        <span class=${"task-panel-model" + (t.model ? "" : " muted")} title=${t.model || "Agent default model"}>
          ${t.model ? model : "default"}
        </span>
        <div class="g-task-inline-actions">
          <button type="button" class="icon head-btn" title="Open in full side panel" aria-label="Open in full side panel"
            onClick=${e => { e.stopPropagation(); act.openTaskSide(t.id); }}><${ExpandModalIcon} /></button>
          <button type="button" class="icon head-btn" title="Collapse to bubble" aria-label="Collapse to bubble"
            onClick=${e => { e.stopPropagation(); act.collapseTask(node.key); }}><${CollapseIcon} /></button>
          <${CloseX} node=${node} act=${act} cls="icon head-btn" />
        </div>
      </div>
      <div class="g-task-inline-body">
        <${TaskPanel} inline=${true} task=${t} now=${now} act=${act}
          what=${again && again.id === t.id && again.what}
          onClose=${() => act.collapseTask(node.key)}
          onExpandSide=${() => act.openTaskSide(t.id)}
          onChat=${onChat} />
      </div>
    </div>`;
  }
  const prompt = (t.prompt || "").trim().replace(/\s+/g, " ");
  const ended = !live && t.status !== "succeeded"; // failed, cancelled or interrupted: not told by color alone
  return html`<div class=${"g-node g-task" + (selected ? " selected" : "") + (isLeaving(t) ? " leaving" : "")} data-gnode=${node.key}
      style=${{ ...style, "--state": stColor }}
      onContextMenu=${onCtx}
      title=${`${t.prompt}\n\n${measures(t, now)}` + (t.closes_at ? `\nLeaves the canvas when the time ends; opening it stops the clock.` : "")}>
    <div class="g-body g-task-card">
      <${Seal}><${AgentIcon} agent=${t.agent} size=${13} /><//>
      <div class="g-task-prompt">${prompt || `${t.agent} #${t.id}`}</div>
      <div class="g-task-meta">
        <span class="g-task-who">${t.agent} #${t.id}${t.effort ? " · " + t.effort : ""}</span>
        ${ended && html`<span class="g-task-end">${t.status}</span>`}
        <span class="g-task-time">${live && html`<i class="dot" />`}${notice(t) ? notice(t) : t.closes_at ? html`<${Countdown} at=${t.closes_at} />` : seconds(t, now)}</span>
      </div>
      <${CloseX} node=${node} act=${act} />
    </div>
  </div>`;
}

// What a click on an element does, in any scene.
export function openNode(node, act, setActionKey, setPlanPopoverBot) {
  const { key, kind } = node;
  if (kind === "wt") setActionKey(cur => cur === key ? null : key);
  else setActionKey(null);
  if (setPlanPopoverBot) setPlanPopoverBot(null);
  if (kind === "sketch") act.openSketch(node.botId, node.slug, node.title);
  else if (kind === "planrun") act.openPlan(node.botId, node.slug, node.title, node.chatId);
  else if (kind === "artifact") act.openBotFiles(node.botId, node.botName);
  else if (node.expanded) return;
  else if (kind === "bot") act.expandBot(key);
  else if (kind === "project" && node.id > 0) act.expandProject(key);
  else if (kind === "chat") act.openChatNode(node);
  else if (kind === "task") act.expandTask(key);
  else if (kind === "widget") act.expandWidget(key);
  else if (kind === "block") act.expandBlock(key);
}

export function GraphCanvas({
  view, graphRef, workspaceId, bots, projects, tasks, chats, blocks = [], active, flows, planRuns = [], saved, now, selected,
  expandedChats = {}, expandedTasks = {}, expandedBots = {}, expandedProjects = {}, expandedWidgets = {}, expandedBlocks = {},
  hiddenArtifacts = {}, closed, approvalMode = "ask",
  again = null, onChat, order = {},
  planPopoverBot, setPlanPopoverBot, spread = 1,
  defaults, catalog, refreshModels, camera, setCamera, ruleTypes, act,
}) {
  const simRef = useRef(null);
  if (!simRef.current) simRef.current = createSim(spread);
  const sim = simRef.current;
  const pathsRef = useRef(new Map()), cutsRef = useRef(new Map()); // the elements of each thread
  const keep = (map, e) => el => { if (el) map.current.set(e.a + ">" + e.b, el); else map.current.delete(e.a + ">" + e.b); };
  const fxCanvasRef = useRef(null), fxRef = useRef(null), dragRef = useRef(null);
  const worldRef = useRef(null), boxesRef = useRef(new Map());
  const cameraRef = useRef(camera);
  cameraRef.current = camera;
  const [fxReady, setFxReady] = useState(false);
  const [, setTick] = useState(0);
  const [actionKey, setActionKey] = useState(null);
  const [wire, setWire] = useState(null);
  const rafRef = useRef(0), draggingRef = useRef(false), warmupRef = useRef(false), lastTsRef = useRef(0);
  const latest = useRef();

  const theme = useTheme();
  const { nodes: gNodes, edges: gEdges } = buildGraph({
    workspaceId, bots, projects, tasks, chats, blocks, active, flows, planRuns, saved,
    expandedChats, expandedTasks, expandedBots, expandedProjects, expandedWidgets, expandedBlocks, hiddenArtifacts, closed,
  });
  const stateRef = useRef({ nodes: gNodes, edges: gEdges });
  stateRef.current = { nodes: gNodes, edges: gEdges, selected: actionKey };
  const changed = sim.sync(gNodes, gEdges, saved);
  if (!warmupRef.current && sim.nodes.size > 0) {
    warmupRef.current = true;
    const anySaved = gNodes.some(n => saved[n.key] && Number.isFinite(saved[n.key].x));
    if (!anySaved) for (let i = 0; i < 90; i++) sim.step(1);
  }

  const wake = () => {
    if (rafRef.current) return;
    lastTsRef.current = performance.now();
    const loop = ts => {
      const dt = Math.min(2, Math.max(0.25, (ts - lastTsRef.current) / 16.667));
      lastTsRef.current = ts;
      const maxSpeed = sim.step(dt);
      if (fxRef.current) fxRef.current.nudge();
      setTick(t => t + 1);
      if (maxSpeed >= 0.12 || draggingRef.current) rafRef.current = requestAnimationFrame(loop);
      else rafRef.current = 0;
    };
    rafRef.current = requestAnimationFrame(loop);
  };

  useEffect(() => {
    const canvas = fxCanvasRef.current;
    if (!canvas || !canvas.getContext || !canvas.getContext("2d")) return;
    // Threads that wave move on every frame, without drawing the page again.
    const moveThread = (e, link) => {
      const key = e.a + ">" + e.b, path = pathsRef.current.get(key), cut = cutsRef.current.get(key);
      if (path) path.setAttribute("d", link.svg);
      if (!cut) return;
      const { x, y } = link.at(0.5);
      cut.style.left = x - 10 + "px";
      cut.style.top = y - 10 + "px";
    };
    const fx = createFxLayer(canvas, () => ({
      camera: cameraRef.current,
      nodes: stateRef.current.nodes,
      edges: stateRef.current.edges,
      selected: stateRef.current.selected,
      positions: simRef.current.nodes,
      dragKey: dragRef.current,
      onLink: moveThread,
    }));
    fxRef.current = fx;
    fx.start();
    setFxReady(true);
    return () => {
      fx.stop();
      fxRef.current = null;
      setFxReady(false);
    };
  }, []);

  useEffect(() => { if (fxRef.current) fxRef.current.nudge(); }, [camera, gNodes, gEdges]);
  useEffect(() => {
    const world = worldRef.current;
    if (!world) return;
    const next = new Map();
    for (const el of world.querySelectorAll("[data-gnode]")) {
      const key = el.dataset.gnode;
      const body = el.querySelector(":scope > .g-body") || el;
      const w = body.offsetWidth, h = body.offsetHeight;
      if (key && w > 0 && h > 0) next.set(key, { width: w, height: h });
    }
    const prev = boxesRef.current;
    let diff = next.size !== prev.size;
    if (!diff) {
      for (const [k, v] of next) {
        const p = prev.get(k);
        if (!p || p.width !== v.width || p.height !== v.height) { diff = true; break; }
      }
    }
    if (!diff) return;
    boxesRef.current = next;
    setNodeBoxes(next);
    const byKey = new Map(stateRef.current.nodes.map(n => [n.key, n]));
    for (const e of stateRef.current.edges) {
      const a = sim.nodes.get(e.a), b = sim.nodes.get(e.b);
      if (!a || !b) continue;
      const key = e.a + ">" + e.b;
      const link = linkOf(e, a, byKey.get(e.a), b, byKey.get(e.b));
      const path = pathsRef.current.get(key);
      if (path) path.setAttribute("d", link.svg);
      const cut = cutsRef.current.get(key);
      if (cut) {
        const mid = link.at(0.5);
        cut.style.left = mid.x - 10 + "px";
        cut.style.top = mid.y - 10 + "px";
      }
    }
    if (fxRef.current) fxRef.current.nudge();
  });
  useEffect(() => () => setNodeBoxes(null), []);
  useEffect(() => { if (changed) wake(); });
  useEffect(() => { if (sim.setSpread(spread)) wake(); }, [spread]);
  useEffect(() => () => { if (rafRef.current) cancelAnimationFrame(rafRef.current); }, []);
  useEffect(() => {
    if (planPopoverBot && !expandedBots["bot:" + planPopoverBot]) {
      setActionKey("bot:" + planPopoverBot);
    }
  }, [planPopoverBot]);

  if (graphRef) {
    graphRef.current = {
      bounds: () => sim.bounds(),
      nodeBox: key => { const n = sim.nodes.get(key); return n ? { x: n.x - n.r - 60, y: n.y - n.r - 60, w: n.r * 2 + 120, h: n.r * 2 + 120 } : null; },
      // Only the card, as it is drawn.
      cardBox: key => {
        const n = sim.nodes.get(key), el = n && [...worldRef.current.querySelectorAll("[data-gnode]")].find(x => x.dataset.gnode === key);
        const body = el && (el.querySelector(":scope > .g-body") || el), w = body && body.offsetWidth, h = body && body.offsetHeight;
        return w && h ? { x: n.x - w / 2, y: n.y - h / 2, w, h } : null;
      },
      rename: (oldKey, newKey) => {
        const n = sim.nodes.get(oldKey);
        if (n && !sim.nodes.has(newKey)) {
          sim.nodes.delete(oldKey);
          sim.nodes.set(newKey, { ...n, key: newKey });
        }
      },
      reset: () => { sim.reset(); sim.sync(gNodes, gEdges, {}); for (let i = 0; i < 15; i++) sim.step(1); setTick(t => t + 1); wake(); },
    };
  }

  latest.current = { gNodes, camera, act, expandedChats, expandedTasks, expandedBots, expandedProjects, expandedWidgets, expandedBlocks };

  useEffect(() => {
    const el = view.current;
    if (!el) return;
    const wheel = e => {
      if (!e.ctrlKey && e.target.closest(".popover, .plan-popover, .g-chat-inline-body, .g-chat-inline textarea, .g-chat-inline button, .g-chat-inline .log, .g-chat-inline .popover, .g-task-inline-body, .g-task-inline textarea, .g-task-inline button, .g-bot-inline-body, .g-bot-inline button, .g-widget-inline-body, .g-widget-inline button, .g-block-inline-body, .g-block-inline button, .g-block-inline a, .g-block-inline input")) return;
      e.preventDefault();
      const r = el.getBoundingClientRect();
      setCamera(c => zoomAt(c, Math.exp(-e.deltaY * 0.0015), e.clientX - r.left, e.clientY - r.top));
    };
    el.addEventListener("wheel", wheel, { passive: false });
    const stopPinch = pinch(el, (factor, x, y, dx, dy) => setCamera(c => {
      const next = zoomAt(c, factor, x, y);
      return { ...next, x: next.x + dx, y: next.y + dy };
    }));
    return () => { el.removeEventListener("wheel", wheel); stopPinch(); };
  }, []);

  const startWire = (e, botKey) => {
    const from = latest.current.gNodes.find(n => n.key === botKey);
    const fromPos = sim.nodes.get(botKey);
    if (!from || !fromPos) return;
    const at = ev => {
      const r = view.current.getBoundingClientRect(), c = latest.current.camera;
      const x = (ev.clientX - r.left - c.x) / c.z, y = (ev.clientY - r.top - c.y) / c.z;
      const over = latest.current.gNodes.find(n => {
        if (n.kind !== "project" || n.id <= 0) return false;
        const p = sim.nodes.get(n.key);
        return p && Math.hypot(x - p.x, y - p.y) <= n.r + 20;
      });
      return { from, x, y, over: over && over.key };
    };
    drag(e, {
      move: ev => setWire(at(ev)),
      end: (cancelled, ev) => {
        setWire(null);
        const over = !cancelled && at(ev).over;
        if (!over) return;
        const pid = +over.split(":")[1];
        latest.current.act.connect(from.id, pid, !(from.projects || []).includes(pid));
      },
    });
  };

  const down = e => {
    if (e.button !== 0 || e.target.closest("button, input, select, textarea, a, .plan-popover, .graph-actions, .popover, .g-chat-inline-body, .g-chat-inline .log, .g-task-inline-body, .g-bot-inline-body, .g-proj-inline-body, .g-widget-inline-body, .g-widget-resize-e, .g-widget-resize-s, .g-widget-resize-se, .g-block-inline-body")) return;
    if (e.target.closest(".g-chat-inline") && !e.target.closest(".g-chat-inline-bar")) return;
    if (e.target.closest(".g-task-inline") && !e.target.closest(".g-task-inline-bar")) return;
    if (e.target.closest(".g-bot-inline") && !e.target.closest(".g-bot-inline-bar") && !e.target.closest("[data-port]")) return;
    if (e.target.closest(".g-proj-inline") && !e.target.closest(".g-proj-inline-bar")) return;
    if (e.target.closest(".g-widget-inline") && !e.target.closest(".g-widget-inline-bar")) return;
    if (e.target.closest(".g-block-inline") && !e.target.closest(".g-block-inline-bar")) return;
    const port = e.target.closest("[data-port]");
    if (port) return startWire(e, port.dataset.port);
    const el = e.target.closest("[data-gnode]");
    const key = el && el.dataset.gnode;
    const node = key && latest.current.gNodes.find(n => n.key === key);
    const simNode = key && sim.nodes.get(key);
    const startCam = latest.current.camera;
    const startPos = simNode ? { x: simNode.x, y: simNode.y } : null;
    let moved = false;

    drag(e, {
      move: (ev, dx, dy) => {
        if (!moved && Math.hypot(dx, dy) < 4) return;
        moved = true;
        if (node && startPos) {
          draggingRef.current = true;
          dragRef.current = key;
          const c = latest.current.camera;
          sim.setDrag(key, startPos.x + dx / c.z, startPos.y + dy / c.z);
          wake();
        } else {
          setCamera({ ...startCam, x: startCam.x + dx, y: startCam.y + dy });
        }
      },
      end: cancelled => {
        if (moved) {
          if (node) {
            draggingRef.current = false;
            dragRef.current = null;
            if (cancelled && startPos) sim.setDrag(key, startPos.x, startPos.y);
            sim.endDrag();
            const finalPos = sim.nodes.get(key);
            if (!cancelled && finalPos && !key.startsWith("new:") && key.length < 90) {
              latest.current.act.change({ [key]: { x: Math.round(finalPos.x), y: Math.round(finalPos.y) } });
            }
            wake();
          }
          return;
        }
        if (cancelled) return;
        if (!node) {
          setActionKey(null);
          setPlanPopoverBot && setPlanPopoverBot(null);
          latest.current.act.select(null);
          return;
        }
        if (e.pointerType === "touch") swallowClick();
        openNode(node, latest.current.act, setActionKey, setPlanPopoverBot);
      },
    });
  };

  const activeNode = actionKey && gNodes.find(n => n.key === actionKey);
  const activePos = activeNode && sim.nodes.get(activeNode.key);
  const planBot = planPopoverBot && gNodes.find(n => n.key === "bot:" + planPopoverBot);
  const planBotPos = planBot && sim.nodes.get(planBot.key);

  const nodeByKey = new Map(gNodes.map(n => [n.key, n]));
  // Kinds whose card the theme draws on the canvas: the page keeps only the text.
  const bare = ["project", "wt", "chat", "task", "widget", "sketch", "block", "planrun"]
    .filter(k => (part(nodePart(k)) || {}).bare).map(k => " bare-" + k).join("");

  return html`<div class=${"view graph-view" + (fxReady ? " fx-ready" : "")} ref=${view} onPointerDown=${down}
      onContextMenu=${e => openContextMenu(e, canvasMenuItems(act, { ruleTypes, workspaceId }))}
      onScroll=${e => { e.currentTarget.scrollLeft = e.currentTarget.scrollTop = 0; }}>
    <canvas class="graph-fx" ref=${fxCanvasRef} aria-hidden="true" />
    <div ref=${worldRef} class=${"world" + bare} style=${{ transform: `translate(${camera.x}px,${camera.y}px) scale(${camera.z})` }}>
      <svg>${gEdges.map(e => {
        const a = sim.nodes.get(e.a), b = sim.nodes.get(e.b);
        if (!a || !b) return null;
        return html`<path key=${e.a + ">" + e.b} ref=${keep(pathsRef, e)} class=${"g-edge" + (e.cls ? " " + e.cls : "")} d=${linkOf(e, a, nodeByKey.get(e.a), b, nodeByKey.get(e.b)).svg} />`;
      })}
      ${wire && sim.nodes.get(wire.from.key) && html`<path class="access" d=${linkOf({ cls: "access" }, sim.nodes.get(wire.from.key), wire.from, wire, null).svg} />`}</svg>
      ${gEdges.filter(e => e.cls === "access").map(e => {
        const a = sim.nodes.get(e.a), b = sim.nodes.get(e.b);
        if (!a || !b) return null;
        const mid = linkOf(e, a, nodeByKey.get(e.a), b, nodeByKey.get(e.b)).at(0.5);
        const proj = gNodes.find(n => n.key === e.b);
        return html`<button type="button" key=${"cut " + e.a + e.b} ref=${keep(cutsRef, e)} class="cut"
          title=${`Disconnect ${e.bot.name} from ${proj ? proj.name : ""}`}
          aria-label=${`Disconnect ${e.bot.name} from ${proj ? proj.name : ""}`}
          style=${{ left: mid.x - 10 + "px", top: mid.y - 10 + "px" }}
          onClick=${ev => { ev.stopPropagation(); act.connect(e.bot.id, e.projectId, false); }}><${CloseIcon} /></button>`;
      })}
      ${gNodes.map(n => {
        const p = sim.nodes.get(n.key);
        const exp = n.kind === "chat" ? expandedChats[n.key]
          : n.kind === "task" ? expandedTasks[n.key]
          : n.kind === "bot" ? expandedBots[n.key]
          : n.kind === "project" ? expandedProjects[n.key]
          : n.kind === "widget" ? expandedWidgets[n.key]
          : n.kind === "block" ? expandedBlocks[n.key]
          : false;
        return p ? html`<${GraphNode} key=${n.key + (exp ? ":inline" : ":bubble")} node=${n} pos=${p} now=${now}
          selected=${n.key === selected} actionActive=${n.key === actionKey} wireOver=${wire && wire.over === n.key}
          expanded=${exp} zOrder=${order[n.key] || 0}
          workspaceId=${workspaceId} bots=${bots} projects=${projects}
          again=${again} onChat=${onChat}
          planPopoverBot=${planPopoverBot} setPlanPopoverBot=${setPlanPopoverBot}
          defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels}
          approvalMode=${approvalMode} hiddenArtifacts=${hiddenArtifacts} chats=${chats} ruleTypes=${ruleTypes} camera=${camera} act=${act} />` : null;
      })}
    </div>
    ${activeNode && activePos && !planBot && !(activeNode.kind === "bot" && expandedBots[activeNode.key]) && html`<${ActionPill} node=${activeNode} pos=${activePos} camera=${camera} viewEl=${view.current}
      planning=${false} onPlanToggle=${on => setPlanPopoverBot && setPlanPopoverBot(on ? activeNode.id : null)}
      act=${act} onDismiss=${() => setActionKey(null)} />`}
    ${planBot && planBotPos && html`<${PlanPopover} bot=${planBot} pos=${planBotPos} camera=${camera}
      defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels} act=${act}
      onClose=${() => setPlanPopoverBot && setPlanPopoverBot(null)} />`}
  </div>`;
}
