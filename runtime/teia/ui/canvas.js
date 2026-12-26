// The canvas: pans, zooms, and moves or resizes what is on it. What things mean is up to app.js.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Chat } from "./chat.js";
import { FilesIcon } from "./filetree.js";
import { CHAT, DOC, HEAD, PLAN, isBoard } from "./layout.js";
import { BotDocWindow, MemoryIcon, PlanIcon, PlanWindow, SoulIcon } from "./plan.js";
import { AgentSelect, ModelPicker, SpiderIcon, useAgentModels } from "./picker.js";
export { PlanIcon };

const STATES = ["succeeded", "running", "queued", "failed"];
export const color = s => `var(--${STATES.includes(s) ? s : "other"})`;
export const seconds = (t, now) => t.started_at ? (((t.ended_at || now) - t.started_at) / 1000).toFixed(1) + " s" : "-";
export const silent = t => { const s = Math.round(t.quiet / 1000); return "no output for " + (s < 120 ? s + " s" : Math.round(s / 60) + " min"); };
export const nameOf = path => path.split("/").pop() || path || "other tasks";
const ACTIVITY = { waiting: "waiting for your answer", busy: "working" };
export const shortModel = id => (id ? id.split("/").pop() : "");
const AGENTS = new Set(["aranha", "claude", "codex", "opencode", "pi", "agy", "hermes"]);
export const agentClass = a => "agent-tag" + (AGENTS.has(a) ? " agent-" + a : "");

const BOT_HUES = [210, 165, 275, 32, 335, 190, 145, 245];
export const BOT_COLORS = [
  "#5aa9ff", "#38bdf8", "#2dd4bf", "#4cc38a", "#a3e635",
  "#f59e0b", "#fb7185", "#f472b6", "#c084fc", "#818cf8",
];
export function hexToHue(hex) {
  if (typeof hex !== "string" || !/^#[0-9a-f]{6}$/i.test(hex)) return null;
  const r = parseInt(hex.slice(1, 3), 16) / 255;
  const g = parseInt(hex.slice(3, 5), 16) / 255;
  const b = parseInt(hex.slice(5, 7), 16) / 255;
  const max = Math.max(r, g, b), min = Math.min(r, g, b), d = max - min;
  if (d === 0) return 210;
  let h = max === r ? ((g - b) / d + (g < b ? 6 : 0)) : max === g ? ((b - r) / d + 2) : ((r - g) / d + 4);
  return Math.round(h * 60) % 360;
}
export function botHue(id, name, color) {
  const custom = hexToHue(color);
  if (custom !== null) return custom;
  let h = Number(id) || 0;
  for (const ch of String(name || "")) h = (h * 31 + ch.charCodeAt(0)) >>> 0;
  return BOT_HUES[h % BOT_HUES.length];
}

export const ChatPlusIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M8.5 3H4a2 2 0 0 0-2 2v5.5a2 2 0 0 0 2 2h1.5v2l2.5-2h4a2 2 0 0 0 2-2V8.5" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round" />
  <path d="M12.5 2v4M10.5 4h4" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
</svg>`;

export const SlidersIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2.5 4.5h1.5M7 4.5h6.5M2.5 8h6.5M12 8h1.5M2.5 11.5h2.5M8 11.5h5.5" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" />
  <circle cx="5.5" cy="4.5" r="1.5" stroke="currentColor" stroke-width="1.4" />
  <circle cx="10.5" cy="8" r="1.5" stroke="currentColor" stroke-width="1.4" />
  <circle cx="6.5" cy="11.5" r="1.5" stroke="currentColor" stroke-width="1.4" />
</svg>`;

export const FolderIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2 4.5A1.5 1.5 0 0 1 3.5 3h2.6c.4 0 .78.16 1.06.44L8.2 4.5h4.3A1.5 1.5 0 0 1 14 6v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5v-7Z"
    stroke="currentColor" stroke-width="1.45" stroke-linejoin="round" />
</svg>`;

export const BranchIcon = () => html`<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <circle cx="4.5" cy="3.5" r="1.75" stroke="currentColor" stroke-width="1.4" />
  <circle cx="4.5" cy="12.5" r="1.75" stroke="currentColor" stroke-width="1.4" />
  <circle cx="11.5" cy="5.5" r="1.75" stroke="currentColor" stroke-width="1.4" />
  <path d="M4.5 5.25v5.5M11.5 7.25A3.25 3.25 0 0 1 8.25 10.5H4.5" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" />
</svg>`;

export const wtLabel = wt => wt.branch || (wt.detached && wt.head ? "@" + wt.head : nameOf(wt.path));
export const wtTitle = wt => [
  wt.path,
  wt.branch ? "branch: " + wt.branch : wt.detached ? "detached" : wt.bare ? "bare" : "",
  wt.head ? "HEAD " + wt.head : "",
  wt.main ? "main" : "",
  wt.locked ? "locked" : "",
  wt.prunable ? "prunable" : "",
].filter(Boolean).join(" · ");

const MinimizeIcon = ({ min }) => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  ${min
    ? html`<path d="M8 3.5v9M3.5 8h9" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />`
    : html`<path d="M3.5 8h9" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />`}
</svg>`;

export const CloseIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M4.2 4.2l7.6 7.6M11.8 4.2l-7.6 7.6" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" />
</svg>`;

export const TrashIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M3 4.5h10M6 4.5V3h4v1.5M5 4.5l.7 8.5h4.6l.7-8.5" stroke="currentColor" stroke-width="1.35" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

export function ConfirmDelete({ cls = "", label = "Delete conversation", resetKey, onConfirm }) {
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const btnRef = useRef();
  const mounted = useRef(true);

  useEffect(() => () => { mounted.current = false; }, []);
  useEffect(() => {
    setConfirming(false);
    setBusy(false);
  }, [resetKey]);

  useEffect(() => {
    if (!confirming) return;
    const onDown = e => {
      if (btnRef.current && !btnRef.current.contains(e.target)) setConfirming(false);
    };
    const onKey = e => {
      if (e.key === "Escape") {
        e.stopPropagation();
        setConfirming(false);
      }
    };
    document.addEventListener("pointerdown", onDown, true);
    document.addEventListener("keydown", onKey, true);
    return () => {
      document.removeEventListener("pointerdown", onDown, true);
      document.removeEventListener("keydown", onKey, true);
    };
  }, [confirming]);

  const onClick = async e => {
    e.stopPropagation();
    if (busy) return;
    if (!confirming) {
      setConfirming(true);
      return;
    }
    setBusy(true);
    try {
      await onConfirm();
    } finally {
      if (mounted.current) {
        setBusy(false);
        setConfirming(false);
      }
    }
  };

  return html`<button ref=${btnRef} type="button"
    class=${(confirming ? "confirm-del-btn danger" : "icon danger-hover") + (cls ? " " + cls : "")}
    title=${confirming ? "Click again to permanently delete" : label}
    aria-label=${confirming ? "Confirm " + label.toLowerCase() : label}
    disabled=${busy}
    onClick=${onClick}
    onBlur=${() => { if (confirming && !busy) setConfirming(false); }}>
    ${confirming ? (busy ? "..." : "Delete?") : html`<${TrashIcon} />`}
  </button>`;
}

const StopIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <rect x="4" y="4" width="8" height="8" rx="1.5" fill="currentColor" />
</svg>`;

const RepeatIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M13 8a5 5 0 1 1-1.35-3.42" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
  <path d="M13 2.5v3h-3" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const ContinueIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M3.5 8h9M9 4.5L12.5 8 9 11.5" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

export const BOT_ICONS = [
  { id: "spider", label: "Spider" },
  { id: "bot", label: "Bot" },
  { id: "spark", label: "Spark" },
  { id: "terminal", label: "Terminal" },
  { id: "code", label: "Code" },
  { id: "bolt", label: "Bolt" },
  { id: "eye", label: "Eye" },
  { id: "shield", label: "Shield" },
  { id: "compass", label: "Compass" },
  { id: "book", label: "Book" },
  { id: "bug", label: "Bug" },
];

export function BotIconSvg({ id = "spider", size = 16 }) {
  if (id === "bot") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <rect x="2.5" y="4.2" width="11" height="8.3" rx="2.4" stroke="currentColor" stroke-width="1.4" />
    <circle cx="6" cy="8.3" r="1" fill="currentColor" />
    <circle cx="10" cy="8.3" r="1" fill="currentColor" />
    <path d="M8 1.8v2.4" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" />
  </svg>`;
  if (id === "spark") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M8 1.6 9.7 6.3 14.4 8 9.7 9.7 8 14.4 6.3 9.7 1.6 8 6.3 6.3 8 1.6Z" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
  </svg>`;
  if (id === "terminal") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M3 4.5 6.8 8 3 11.5M8.2 11.5h4.8" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
  </svg>`;
  if (id === "code") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M5.5 4.2 2 8l3.5 3.8M10.5 4.2 14 8l-3.5 3.8M9 3.2 7 12.8" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" />
  </svg>`;
  if (id === "bolt") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M9.2 1.8 3.6 8.8h4.2L6.8 14.2l5.6-7h-4.2l1-5.4Z" stroke="currentColor" stroke-width="1.35" stroke-linejoin="round" />
  </svg>`;
  if (id === "eye") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M1.6 8s2.4-4.3 6.4-4.3S14.4 8 14.4 8s-2.4 4.3-6.4 4.3S1.6 8 1.6 8Z" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
    <circle cx="8" cy="8" r="1.9" stroke="currentColor" stroke-width="1.4" />
  </svg>`;
  if (id === "shield") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M8 1.8 3 3.8v4c0 3.2 2.1 5.4 5 6.4 2.9-1 5-3.2 5-6.4v-4L8 1.8Z" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
  </svg>`;
  if (id === "compass") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <circle cx="8" cy="8" r="6" stroke="currentColor" stroke-width="1.35" />
    <path d="m10.6 5.4-1.4 3.8-3.8 1.4 1.4-3.8 3.8-1.4Z" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round" />
  </svg>`;
  if (id === "book") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M2.5 3.2h4.2A1.8 1.8 0 0 1 8.5 5v8.2a1.4 1.4 0 0 0-1.4-1.2H2.5V3.2ZM13.5 3.2H9.3A1.8 1.8 0 0 0 7.5 5v8.2a1.4 1.4 0 0 1 1.4-1.2h4.6V3.2Z" stroke="currentColor" stroke-width="1.35" stroke-linejoin="round" />
  </svg>`;
  if (id === "bug") return html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <ellipse cx="8" cy="9.2" rx="3.1" ry="3.8" stroke="currentColor" stroke-width="1.35" />
    <path d="M5.6 6.2a2.4 2.4 0 0 1 4.8 0M8 5.4V13M5 7.2 2.4 6M11 7.2 13.6 6M4.8 9.6H2.2M11.2 9.6h2.6M5.2 11.8 2.8 13.4M10.8 11.8l2.4 1.6" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" />
  </svg>`;
  return html`<${SpiderIcon} size=${size} />`;
}

export function BotAvatar({ name, id, color, avatar, avatarUrl }) {
  const hue = botHue(id, name, color);
  const letter = ((name || "").trim().match(/[a-zA-Z0-9]/) || [])[0];
  const mode = avatar || "spider";
  return html`<div class="bot-avatar" aria-hidden="true"
    style=${{ background: `hsl(${hue} 55% 22%)`, borderColor: `hsl(${hue} 65% 42%)`, color: `hsl(${hue} 90% 82%)` }}>
    ${mode === "image" && avatarUrl
      ? html`<img class="bot-avatar-img" src=${avatarUrl} alt="" />`
      : mode === "letter" && letter
        ? letter.toUpperCase()
        : html`<${BotIconSvg} id=${mode} size=${16} />`}
  </div>`;
}

const box = (n, z) => ({ left: n.x + "px", top: n.y + "px", width: n.w + "px", height: n.h + "px", zIndex: z });
export const Icon = ({ label, sign, cls = "", active = false, onClick, children }) => html`<button type="button"
  class=${"icon" + (cls ? " " + cls : "") + (active ? " active" : "")}
  title=${label} aria-label=${label} onClick=${onClick}>${children || sign}</button>`;
export const Dot = ({ activity }) => activity ? html`<i class=${"dot " + activity} title=${ACTIVITY[activity]}></i>` : null;

export const summary = active => active.some(a => a.activity === "waiting") ? "waiting" : active.length ? "busy" : null;

function taskSummary(tasks) {
  const running = tasks.filter(t => t.status === "running" || t.status === "queued").length;
  return tasks.length ? `${tasks.length} task${tasks.length > 1 ? "s" : ""}${running ? `, ${running} running` : ""}` : "";
}

function ProjectHead({ node, z, activity, act }) {
  const wtCount = node.worktreesCount || 0;
  return html`<div class=${"head project-head" + (node.min ? " min" : "")} data-key=${node.key} style=${{ ...box(node, z), height: HEAD + "px" }}>
    <div class="proj-badge"><${FolderIcon} /></div>
    <div class="head-meta">
      <div class="head-title"><${Dot} activity=${node.min && activity} /><b title=${nameOf(node.path)}>${nameOf(node.path)}</b></div>
      <small title=${node.path}>${wtCount > 0 ? `${wtCount} worktree${wtCount === 1 ? "" : "s"}` : node.path}</small>
    </div>
    <div class="head-actions">
      ${node.id > 0 && wtCount === 0 && html`<${Icon} cls="head-btn" label="New chat" onClick=${() => act.newChat(node.key)}><${ChatPlusIcon} /></${Icon}>`}
      ${node.id > 0 && html`<${Icon} cls="head-btn" label="Browse files" onClick=${() => act.openExplorer({ scope: "project", id: node.id, title: nameOf(node.path) })}><${FilesIcon} /></${Icon}>`}
      <${Icon} cls="head-btn" label=${node.min ? "Expand the project" : "Minimize the project"} onClick=${() => act.change({ [node.key]: { min: !node.min } })}><${MinimizeIcon} min=${node.min} /></${Icon}>
      ${node.id > 0 && html`<${Icon} cls="head-btn danger-hover" label="Take the project out of this workspace; everything in it is kept" onClick=${() => act.removeProject(node.id)}><${CloseIcon} /></${Icon}>`}
    </div>
  </div>`;
}

function WorktreeCard({ node, z, act }) {
  const wt = node.wt, label = wtLabel(wt);
  const projectId = node.projectId ?? +node.board.split(":")[1];
  return html`<div class="node wt-card" data-key=${node.key} style=${box(node, z)} title=${wtTitle(wt)}>
    <div class="wt-card-top">
      <span class="wt-card-who">
        <${BranchIcon} />
        <b title=${label}>${label}</b>
        ${wt.main && html`<span class="wt-main-tag">main</span>`}
      </span>
      <div class="wt-card-actions">
        <${Icon} cls="head-btn wt-btn" label="Browse files" onClick=${() => act.openExplorer({ scope: "project", id: projectId, cwd: node.path, title: `${nameOf(wt.path)} (${label})` })}><${FilesIcon} /></${Icon}>
        <${Icon} cls="head-btn wt-btn" label=${"New chat in " + label} onClick=${() => act.newChat(node.board, node.path)}><${ChatPlusIcon} /></${Icon}>
      </div>
    </div>
    <small class="wt-path" title=${wt.path}>${wt.path}</small>
  </div>`;
}

function ArtifactCard({ node, z, act }) {
  const icon = node.artKind === "soul"
    ? html`<${SoulIcon} />`
    : node.artKind === "memory"
      ? html`<${MemoryIcon} />`
      : html`<${PlanIcon} />`;
  const sub = node.artKind === "soul"
    ? (node.filled ? "Bot identity" : "Empty")
    : node.artKind === "memory"
      ? (node.filled ? "Persistent notes" : "Empty")
      : `docs/plans/${node.slug}.md`;
  const open = () => {
    if (node.artKind === "plan") act.openPlan(node.botId, node.slug, node.label);
    else act.openDoc(node.botId, node.artKind);
  };
  return html`<button type="button"
      class=${"node artifact-card art-" + node.artKind + (node.isOpen ? " open" : "")}
      style=${box(node, z)} title=${node.label} onClick=${open}>
    <span class="artifact-icon">${icon}</span>
    <span class="artifact-meta">
      <span class="artifact-label">${node.label}</span>
      <span class="artifact-sub">${sub}</span>
    </span>
    ${(node.filled || node.isOpen) && html`<span class=${"artifact-dot" + (node.isOpen ? " open" : " filled")} aria-hidden="true" />`}
  </button>`;
}

function BotHead({ node, z, activity, selected, planning, onPlanToggle, defaults, catalog, refreshModels, act }) {
  const count = node.projectsCount || 0;
  const sub = `${node.model ? shortModel(node.model) : "bot"} · ${count} project${count === 1 ? "" : "s"}`;
  const [goal, setGoal] = useState("");
  const [planAgent, setPlanAgent] = useState("");
  const [planModel, setPlanModel] = useState("");
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState("");
  const popRef = useRef();
  const inputRef = useRef();
  const toggleRef = useRef();
  const agentModels = useAgentModels(planAgent);
  const acpAgents = (catalog && catalog.agents || []).filter(a => a.acp);

  useEffect(() => {
    if (!planning) return;
    setProblem("");
    requestAnimationFrame(() => inputRef.current && inputRef.current.focus({ preventScroll: true }));
    const onDown = e => {
      if (popRef.current && popRef.current.contains(e.target)) return;
      if (toggleRef.current && toggleRef.current.contains(e.target)) return;
      onPlanToggle(false);
    };
    addEventListener("pointerdown", onDown, true);
    return () => removeEventListener("pointerdown", onDown, true);
  }, [planning]);

  const submit = async e => {
    if (e) e.preventDefault();
    const text = goal.trim();
    if (!text || busy) return;
    setBusy(true);
    setProblem("");
    try {
      const opts = {};
      if (planAgent) opts.engine = planAgent;
      if (planModel) opts.model = planModel;
      await act.createPlan(node.id, text, opts);
      setGoal("");
      onPlanToggle(false);
    } catch (err) {
      setProblem(err.message);
    } finally {
      setBusy(false);
    }
  };

  return html`<div class=${"head bot-head" + (selected ? " selected" : "") + (node.min ? " min" : "")} data-key=${node.key}
      style=${{ ...box(node, planning ? Math.max(z, 900) : z), height: HEAD + "px" }}>
    <${BotAvatar} name=${node.name} id=${node.id} color=${node.color} avatar=${node.avatar} avatarUrl=${node.avatar_url} />
    <div class="head-meta">
      <div class="head-title"><${Dot} activity=${node.min && activity} /><b title=${node.name}>${node.name}</b></div>
      <small title=${sub}>${sub}</small>
    </div>
    <div class="head-actions">
      <${Icon} cls="head-btn" label="New chat" onClick=${() => act.newChat(node.key)}><${ChatPlusIcon} /></${Icon}>
      <span ref=${toggleRef}><${Icon} cls="head-btn" active=${planning} label="Create a plan"
        onClick=${() => { if (!planning) act.raise(node.key); onPlanToggle(!planning); }}><${PlanIcon} /></${Icon}></span>
      <${Icon} cls="head-btn" label="Browse files" onClick=${() => act.openExplorer({ scope: "bot", id: node.id, title: node.name })}><${FilesIcon} /></${Icon}>
      <${Icon} cls="head-btn" active=${selected} label="Bot settings & soul" onClick=${() => act.select(node.key)}><${SlidersIcon} /></${Icon}>
      <${Icon} cls="head-btn" label=${node.min ? "Expand the bot" : "Minimize the bot"} onClick=${() => act.change({ [node.key]: { min: !node.min } })}><${MinimizeIcon} min=${node.min} /></${Icon}>
    </div>
    ${planning && html`<form class="plan-popover" ref=${popRef} onSubmit=${submit}
        onKeyDown=${e => { if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); onPlanToggle(false); } }}>
      <div class="plan-popover-head">
        <strong>Create plan</strong>
        <small>${node.name}</small>
      </div>
      <textarea ref=${inputRef} rows="3" placeholder="What do you want to plan?" value=${goal}
        onInput=${e => { setProblem(""); setGoal(e.currentTarget.value); }}
        onKeyDown=${e => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } }} />
      <div class="plan-popover-controls">
        <${AgentSelect} value=${planAgent} agents=${acpAgents} directAcp=${true} down=${true}
          onSelect=${a => { setPlanAgent(a); setPlanModel(""); setProblem(""); }} />
        ${!planAgent
          ? html`<${ModelPicker} key="teia" value=${planModel}
              placeholder=${node.model || (defaults && defaults.model) || "provider/model"}
              models=${catalog && catalog.models} loading=${catalog && catalog.loading}
              onRefresh=${refreshModels} down=${true} label="Aranha model" defaultLabel="Use default"
              onSelect=${m => { setPlanModel(m); setProblem(""); }} />`
          : html`<${ModelPicker} key=${planAgent} value=${planModel}
              placeholder=${(agentModels.entry && agentModels.entry.default) || "default"}
              models=${agentModels.entry && agentModels.entry.models}
              providers=${agentModels.entry && agentModels.entry.providers}
              loading=${agentModels.loading} error=${agentModels.error}
              listable=${agentModels.entry ? agentModels.entry.listable : true}
              onRefresh=${agentModels.refresh} down=${true} label=${planAgent + " model"} defaultLabel="Agent default"
              onSelect=${m => { setPlanModel(m); setProblem(""); }} />`}
      </div>
      ${problem && html`<div class="plan-popover-err">${problem}</div>`}
      <div class="plan-popover-foot">
        <button type="button" onClick=${() => onPlanToggle(false)}>Cancel</button>
        <button type="submit" class="plan-create-btn" disabled=${busy || !goal.trim()}>${busy ? "Starting..." : "Create"}</button>
      </div>
    </form>`}
    <div class="port" data-port=${node.key} title="Drag to a project to connect it"></div>
  </div>`;
}

function ChatWindow({ node, z, focused, workspace, chat, activity, defaults, catalog, refreshModels, act }) {
  const [kind, owner] = node.board.split(":");
  const start = kind === "bot" ? `/api/bots/${owner}/chats` : `/api/workspaces/${workspace}/projects/${owner}/chats`;
  const id = node.key.startsWith("chat:") ? +node.key.slice(5) : null;
  return html`<div class=${"window" + (focused ? " focused" : "")} style=${box(node, z)} onPointerDownCapture=${() => act.raise(node.key)}>
    <div class="bar" data-key=${node.key}>
      <${Dot} activity=${activity} />
      <b title=${chat.title}>${chat.title || "new conversation"}</b><small>${node.min && taskSummary(node.tasks)}</small>
      <div class="head-actions">
        <${Icon} cls="head-btn" label=${node.min ? "Expand" : "Minimize"} onClick=${() => act.change({ [node.key]: { min: !node.min } })}><${MinimizeIcon} min=${node.min} /></${Icon}>
        <${Icon} cls="head-btn danger-hover" label="Close the window; the conversation is kept" onClick=${() => act.closeChat(node.key)}><${CloseIcon} /></${Icon}>
      </div>
    </div>
    ${!node.min && html`<${Chat} window=${node.key} id=${id} isBot=${kind === "bot"} workspace=${workspace} cwd=${chat.cwd} start=${start} defaults=${defaults}
      catalog=${catalog} refreshModels=${refreshModels}
      onCreated=${id => act.created(node.key, id)} onTitle=${act.title} onTask=${act.showTask} />
      <div class="grip" data-resize=${node.key} title="Resize"></div>`}
  </div>`;
}

function Card({ node, z, now, selected, act }) {
  if (node.kind === "scripts") return html`<div class="window" style=${box(node, z)}><div class="bar" data-key=${node.key}>
    <b title="Tasks that no conversation started">from scripts</b><small>${taskSummary(node.tasks)}</small>
    <div class="head-actions">
      <${Icon} cls="head-btn" label=${node.min ? "Show the tasks" : "Hide the tasks"} onClick=${() => act.change({ [node.key]: { min: !node.min } })}><${MinimizeIcon} min=${node.min} /></${Icon}>
    </div>
  </div></div>`;
  if (node.kind === "more") return html`<button type="button" class="node more" style=${box(node, z)} onClick=${() => act.toggleAll(node.owner)}>
    ${node.task.more ? `${node.task.more} older tasks` : "hide older tasks"}</button>`;
  const t = node.task;
  const model = t.model ? shortModel(t.model) : "";
  return html`<div class=${"node task" + (selected ? " selected" : "")} data-key=${node.key} tabindex="0" role="button"
      style=${{ ...box(node, z), "--state": t.quiet ? "var(--other)" : color(t.status) }} onKeyDown=${e => { if (e.key === "Enter" && e.target === e.currentTarget) act.select(node.key); }}>
    <div class="task-top">
      <span class="task-who">
        <span class=${agentClass(t.agent)}>${t.agent}</span>
        <span class="task-id">#${t.id}</span>
      </span>
      <span class=${"task-status" + (t.quiet ? " quiet" : "")}>${t.quiet ? silent(t) : `${t.status} · ${seconds(t, now)}`}</span>
    </div>
    <div class="task-body">
      <p class="task-prompt">${t.prompt}</p>
      <div class=${"task-model" + (model ? "" : " muted")} title=${t.model || "Agent default model"}>${model || "default"}</div>
    </div>
    <div class="foot"><small title=${t.changes || ""}>${t.changes || ""}</small>
      ${t.status === "running" || t.status === "queued"
        ? html`<${Icon} cls="task-btn danger-hover" label=${"Cancel task " + t.id} onClick=${() => act.cancelTask(t.id)}><${StopIcon} /></${Icon}>`
        : html`<${Icon} cls="task-btn" label=${"Repeat task " + t.id} onClick=${() => act.again(t.id, "repeat")}><${RepeatIcon} /></${Icon}>
          ${t.session_id && html`<${Icon} cls="task-btn" label=${"Continue task " + t.id} onClick=${() => act.again(t.id, "continue")}><${ContinueIcon} /></${Icon}>`}`}
    </div>
  </div>`;
}

// Lines meet boards at the title, worktrees at center, and chats near the top bar.
const exit = n => ({ x: n.x + n.w, y: n.y + (isBoard(n) ? HEAD / 2 : n.kind === "wt" || n.kind === "artifact" ? n.h / 2 : Math.min(n.h / 2, 60)) });
function curve({ a, b }) {
  const { x: x1, y: y1 } = exit(a), x2 = b.x;
  const y2 = b.y + (isBoard(b) ? HEAD / 2 : b.kind === "chat" || b.kind === "plan" || b.kind === "doc" ? Math.min(b.h / 2, 34) : b.h / 2);
  const mid = (x1 + x2) / 2;
  return `M${x1},${y1} C${mid},${y1} ${mid},${y2} ${x2},${y2}`;
}

export const ZOOM = { min: 0.15, max: 2 };
export function zoomAt(c, factor, px, py) {
  const z = Math.min(ZOOM.max, Math.max(ZOOM.min, c.z * factor));
  return { x: px - (px - c.x) * z / c.z, y: py - (py - c.y) * z / c.z, z };
}

export function Canvas({ view, nodes, links, now, selected, order, chats, plans = {}, docs = {}, planPopoverBot, setPlanPopoverBot, workspace, active, defaults, catalog, refreshModels, camera, setCamera, act }) {
  const latest = useRef();
  const [wire, setWire] = useState(null); // a connection being dragged: { from, x, y, over }
  latest.current = { nodes, camera, act };
  useEffect(() => {
    const el = view.current;
    if (!el) return;
    // Not a passive listener: the wheel zooms the canvas instead of scrolling the page. Text scrolls.
    const wheel = e => {
      if (!e.ctrlKey && e.target.closest(".log, textarea, .popover, .plan-body, .plan-popover, .selection-pill, .revise-pill")) return;
      e.preventDefault();
      const r = el.getBoundingClientRect();
      setCamera(c => zoomAt(c, Math.exp(-e.deltaY * 0.0015), e.clientX - r.left, e.clientY - r.top));
    };
    el.addEventListener("wheel", wheel, { passive: false });
    return () => el.removeEventListener("wheel", wheel);
  }, []);

  const connect = (e, key) => {
    const from = latest.current.nodes.find(n => n.key === key);
    const at = ev => {
      const r = view.current.getBoundingClientRect(), { camera: c, nodes } = latest.current;
      const x = (ev.clientX - r.left - c.x) / c.z, y = (ev.clientY - r.top - c.y) / c.z;
      const over = nodes.findLast(n => n.kind === "project" && n.id > 0 && x >= n.x && x <= n.x + n.w && y >= n.y && y <= n.y + n.h);
      return { from, x, y, w: 0, h: 0, over: over && over.key };
    };
    const move = ev => setWire(at(ev));
    const up = ev => {
      for (const [name, fn] of [["pointermove", move], ["pointerup", up], ["pointercancel", up]]) removeEventListener(name, fn);
      document.body.classList.remove("dragging");
      setWire(null);
      const { over } = at(ev);
      if (ev.type === "pointerup" && over) latest.current.act.connect(from.id, +over.split(":")[1], true);
    };
    addEventListener("pointermove", move);
    addEventListener("pointerup", up);
    addEventListener("pointercancel", up);
    document.body.classList.add("dragging");
  };

  const down = e => {
    if (e.button !== 0 || e.target.closest("button, input, select, textarea, a, .plan-popover, .selection-pill, .revise-pill")) return;
    const port = e.target.closest("[data-port]");
    if (port) return connect(e, port.dataset.port);
    const grip = e.target.closest("[data-resize]"), handle = e.target.closest("[data-key]");
    if (!grip && !handle && e.target.closest(".window")) return; // the text of a window can be selected
    const key = grip ? grip.dataset.resize : handle && handle.dataset.key;
    const node = key && latest.current.nodes.find(n => n.key === key);
    const from = { x: e.clientX, y: e.clientY }, camera = latest.current.camera;
    let moved = false;
    if (node) latest.current.act.raise(key);
    const move = ev => {
      const dx = ev.clientX - from.x, dy = ev.clientY - from.y;
      if (!moved && Math.hypot(dx, dy) < 4) return;
      if (!moved && node && !grip) latest.current.act.pin(node);
      moved = true;
      const { act, camera: c } = latest.current;
      const limits = node && node.kind === "plan" ? PLAN : node && node.kind === "doc" ? DOC : CHAT;
      const size = v => Math.min(limits.max, v);
      if (grip) act.change({ [key]: { w: size(Math.max(limits.minW, node.w + dx / c.z)), h: size(Math.max(limits.minH, node.h + dy / c.z)) } }, false);
      else if (node) act.change({ [key]: { x: node.rx + dx / c.z, y: node.ry + dy / c.z } }, false);
      else setCamera({ ...camera, x: camera.x + dx, y: camera.y + dy });
    };
    const up = () => {
      for (const [name, fn] of [["pointermove", move], ["pointerup", up], ["pointercancel", up]]) removeEventListener(name, fn);
      document.body.classList.remove("dragging");
      if (moved) { if (node) latest.current.act.save(); }
      else if (!node || node.kind === "task" || node.kind === "bot") latest.current.act.select(key || null);
    };
    addEventListener("pointermove", move);
    addEventListener("pointerup", up);
    addEventListener("pointercancel", up);
    document.body.classList.add("dragging");
  };

  const z = key => 10 + (order[key] || 0);
  const topOrder = Math.max(0, ...Object.values(order));
  return html`<div class="view" ref=${view} onPointerDown=${down}
      onScroll=${e => { e.currentTarget.scrollLeft = e.currentTarget.scrollTop = 0; } /* focus must not scroll it */}>
    <div class="world" style=${{ transform: `translate(${camera.x}px,${camera.y}px) scale(${camera.z})` }}>
      ${nodes.filter(isBoard).map(n => html`<div key=${"frame " + n.key}
          class=${"frame " + n.kind + (wire && wire.over === n.key ? " over" : "")} style=${box(n, 0)}>
        ${n.empty && !n.min && html`<div class="board-empty">
          <p>${n.kind === "bot" && !links.some(l => l.a === n)
            ? "Drag the dot on the right to a project this bot can use, or start a chat."
            : "Start a new chat, or open one from the sidebar."}</p>
          ${(n.kind === "bot" || n.id > 0) && html`<button type="button" class="empty-cta" onClick=${() => act.newChat(n.key)}>
            <${ChatPlusIcon} /><span>Start a chat</span>
          </button>`}
        </div>`}</div>`)}
      <svg>${links.map(l => html`<path key=${l.a.key + l.b.key} class=${l.cls || ""} d=${curve(l)} />`)}
        ${wire && html`<path class="access" d=${curve({ a: wire.from, b: wire })} />`}</svg>
      ${links.filter(l => l.cls === "access").map(l => html`<button type="button" key=${"cut " + l.a.key + l.b.key} class="cut"
        title=${`Disconnect ${l.a.name} from ${nameOf(l.b.path)}`} aria-label=${`Disconnect ${l.a.name} from ${nameOf(l.b.path)}`}
        style=${{ left: (exit(l.a).x + l.b.x) / 2 - 10 + "px", top: (exit(l.a).y + l.b.y + HEAD / 2) / 2 - 10 + "px" }}
        onClick=${() => act.connect(l.a.id, l.b.id, false)}><${CloseIcon} /></button>`)}
      ${nodes.map(n => n.kind === "project"
        ? html`<${ProjectHead} key=${n.key} node=${n} z=${z(n.key)} act=${act}
            activity=${summary(active.filter(a => !a.bot && a.project === n.id))} />`
        : n.kind === "bot"
        ? html`<${BotHead} key=${n.key} node=${n} z=${z(n.key)} act=${act} selected=${n.key === selected}
            planning=${planPopoverBot === n.id} onPlanToggle=${on => setPlanPopoverBot && setPlanPopoverBot(on ? n.id : null)}
            defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels}
            activity=${summary(active.filter(a => a.bot === n.id))} />`
        : n.kind === "artifact"
        ? html`<${ArtifactCard} key=${n.key} node=${n} z=${z(n.key)} act=${act} />`
        : n.kind === "wt"
        ? html`<${WorktreeCard} key=${n.key} node=${n} z=${z(n.key)} act=${act} />`
        : n.kind === "chat"
        ? html`<${ChatWindow} key=${n.key} node=${n} z=${z(n.key)} focused=${topOrder > 0 && order[n.key] === topOrder} workspace=${workspace} chat=${chats[n.key]}
            defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels} act=${act}
            activity=${(active.find(a => "chat:" + a.chat === n.key) || {}).activity} />`
        : n.kind === "plan"
        ? html`<${PlanWindow} key=${n.key} node=${n} z=${z(n.key)} focused=${topOrder > 0 && order[n.key] === topOrder}
            plan=${plans[n.key]} botModel=${(nodes.find(b => b.key === n.board) || {}).model}
            defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels} act=${act} />`
        : n.kind === "doc"
        ? html`<${BotDocWindow} key=${n.key} node=${n} z=${z(n.key)} focused=${topOrder > 0 && order[n.key] === topOrder}
            doc=${docs[n.key]} act=${act} />`
        : html`<${Card} key=${n.key} node=${n} z=${z(n.key)} now=${now} selected=${n.key === selected} act=${act} />`)}
    </div>
  </div>`;
}
