// A conversation. Polls quickly while teia works, slowly when idle.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { BotAvatar, formatTokens } from "./canvas.js";
import { CopyButton } from "./copy.js";
import { draftOf, keepDraft } from "./drafts.js";
import { AttachButton, ImagePicks, Pictures, useImages } from "./images.js";
import { isTouch } from "./screen.js";
import { Markdown } from "./markdown.js";
import { AgentSelect, EffortPicker, ModelPicker, ChevronIcon, useAgentModels, usePopoverClose, usePopoverPos, shortModel } from "./picker.js";
import { ApprovalButtons } from "./task.js";
import { useSuggest } from "./suggest.js";
import { VoiceButton } from "./voice.js";

const BUSY_MS = 250, SUBAGENT_MS = 1000, IDLE_MS = 3000;

// "#12" in a progress line opens that task on the board.
const withTasks = (line, onTask) => line.split(/(#\d+)/).map(part =>
  /^#\d+$/.test(part) ? html`<button class="link" onClick=${() => onTask && onTask(+part.slice(1))}>${part}</button>` : part);

function summary({ name, args }) {
  try {
    const a = JSON.parse(args);
    if (name === "delegate" && Array.isArray(a.tasks)) return a.tasks.map(t => t.agent || "#" + t.continue_task).join(", ");
    const v = a.path || a.file_path || a.command || a.cmd || a.query || a.description || a.subagent_type || a.agent || a.Role || a.name || (a.id && "#" + a.id) || "";
    return String(v).replace(/\s+/g, " ");
  } catch {
    return "";
  }
}

function isSubagentTool(item) {
  if (!item) return false;
  if ((item.kind || "").toLowerCase() === "subagent") return true;
  const n = (item.name || "").toLowerCase();
  if (n === "invoke_subagent" || n.includes("invoke_subagent") || n.includes("invoke subagent")) return true;
  if (item.name === "Agent" || item.name === "Task" || n === "task" || n === "subagent") return true;
  if (item.args) {
    try {
      const obj = typeof item.args === "string" ? JSON.parse(item.args) : item.args;
      if (obj && typeof obj.prompt === "string" && ((typeof obj.subagent_type === "string" && obj.subagent_type) || (typeof obj.agent === "string" && obj.agent))) return true;
    } catch {}
  }
  return false;
}

function toolKind(item) {
  if (isSubagentTool(item)) return "subagent";
  const k = (item.kind || "").toLowerCase();
  if (k === "edit" || k === "delete" || k === "move") return "edit";
  if (k === "execute" || k === "cmd" || k === "bash") return "cmd";
  if (k === "read" || k === "search" || k === "fetch") return "read";
  const n = (item.name || "").toLowerCase();
  if (n === "edit_file" || n === "write_file") return "edit";
  if (n === "run_command") return "cmd";
  if (n === "search_knowledge" || n.startsWith("search")) return "read";
  if (/^(edit|write|patch|multiedit|notebookedit|update_memory|write_own_file|delete_own_file|save_plan|save_tool)/.test(n) || /\b(edit|write|delete|create)\b/.test(n)) return "edit";
  if (/^(bash|sh|exec|run|cmd|execute|delegate)/.test(n) || /\b(bash|command|exec|run)\b/.test(n)) return "cmd";
  if (/^(read|list|grep|glob|find|search|fetch|view|outline)/.test(n) || /\b(read|list|grep|search|fetch|outline)\b/.test(n)) return "read";
  return "tool";
}

function formatJson(s) {
  if (typeof s !== "string") return s == null ? "" : String(s);
  const t = s.trimStart();
  if (t.startsWith("{") || t.startsWith("[")) {
    try { return JSON.stringify(JSON.parse(t), null, 2); } catch {}
  }
  return s;
}

function formatDur(item) {
  if (typeof item.duration_ms === "number" && Number.isFinite(item.duration_ms) && item.duration_ms >= 0) {
    const ms = item.duration_ms;
    return ms < 1000 ? `${Math.round(ms)}ms` : `${(ms / 1000).toFixed(1)}s`;
  }
  if (!item.started_at || !item.at || item.at <= item.started_at) return null;
  const ms = item.at - item.started_at;
  return ms < 1000 ? `${ms}ms` : `${(ms / 1000).toFixed(1)}s`;
}

function turnSnippet(text) {
  const oneLine = String(text || "").replace(/\s+/g, " ").trim();
  if (oneLine.length <= 48) return oneLine || "Message";
  return oneLine.slice(0, 47).trimEnd() + "…";
}

function extractRoleArg(args) {
  if (!args) return null;
  try {
    const obj = typeof args === "string" ? JSON.parse(args) : args;
    if (obj) {
      for (const k of ["Role", "description", "subagent_type", "agent"]) {
        if (typeof obj[k] === "string" && obj[k]) return obj[k];
      }
    }
  } catch {}
  return null;
}

function extractConversationId(result) {
  if (typeof result !== "string" || !result) return null;
  const start = result.indexOf("{");
  const end = result.lastIndexOf("}");
  if (start !== -1 && end > start) {
    try {
      const obj = JSON.parse(result.slice(start, end + 1));
      if (obj && typeof obj.conversationId === "string" && obj.conversationId) return obj.conversationId;
    } catch {}
  }
  const m = result.match(/"conversationId"\s*:\s*"([^"]+)"/);
  return m ? m[1] : null;
}

function SubagentCard({ subagent }) {
  const status = subagent.status || "running";
  const isRunning = status === "running";
  const isError = status === "error";
  const steps = Number(subagent.steps || 0);
  const tin = Number(subagent.tokens_in || 0);
  const tout = Number(subagent.tokens_out || 0);
  const tokParts = [];
  if (tin > 0) tokParts.push(`${formatTokens(tin)} ctx`);
  if (tout > 0) tokParts.push(`${formatTokens(tout)} out`);
  const stats = `${steps} ${steps === 1 ? "step" : "steps"}${tokParts.length ? " · " + tokParts.join(" / ") : ""}`;
  const actions = Array.isArray(subagent.actions) ? subagent.actions : [];
  const lastAction = subagent.last_action || (isRunning ? "starting..." : "");
  return html`<details class=${"tool subagent-card" + (isError ? " bad" : "")}>
    <summary>
      <span class="kind-badge kind-subagent">subagent</span>
      <b>${subagent.role || subagent.id || "Subagent"}</b>
      ${subagent.model && html`<span class="subagent-model" title=${subagent.model}>${shortModel(subagent.model)}</span>`}
      <span class="tool-detail" title=${lastAction}>${lastAction}</span>
      <span class="subagent-stats">${stats}</span>
      <span class="tool-state">
        ${isRunning ? html`<span class="subagent-status running"><i class="dot" />running</span>`
          : isError ? html`<span class="tool-status error" title="error">! error</span>`
          : html`<span class="tool-status done" title="done">✓ done</span>`}
      </span>
    </summary>
    <div class="tool-body subagent-body">
      ${!isRunning && subagent.summary && html`<div class="tool-section">
        <div class="tool-label">Summary</div>
        <div class="subagent-summary">${subagent.summary}</div>
      </div>`}
      ${actions.length > 0 && html`<div class="tool-section">
        <div class="tool-label">Actions (${actions.length})</div>
        <div class="subagent-actions">
          ${actions.map((a, idx) => html`<div class="subagent-action" key=${idx}>
            <span class="subagent-step">${a.step != null ? `#${a.step}` : ""}</span>
            <span class="subagent-act-name">${a.name}</span>
            ${a.detail && html`<span class="subagent-act-detail" title=${a.detail}>${a.detail}</span>`}
          </div>`)}
        </div>
      </div>`}
      ${!(!isRunning && subagent.summary) && actions.length === 0 && html`<p class="hint">Waiting for subagent activity...</p>`}
    </div>
  </details>`;
}

// When a message was sent, in the local time and format of the browser. The day only when it is not today.
function MessageTime({ at, mine }) {
  const date = new Date(at || NaN), now = new Date();
  if (isNaN(date)) return null;
  const today = date.toDateString() === now.toDateString();
  const label = date.toLocaleString([], {
    ...(today ? {} : { day: "numeric", month: "short" }),
    ...(date.getFullYear() === now.getFullYear() ? {} : { year: "numeric" }),
    hour: "2-digit", minute: "2-digit" });
  return html`<time class=${"msg-time" + (mine ? " mine" : "")} datetime=${date.toISOString()}
    title=${date.toLocaleString([], { dateStyle: "full", timeStyle: "medium" })}>${label}</time>`;
}

// The text that teia gives a message with only an image (images.lua).
const IMAGE_ALONE = "[image]";

function BotSender({ bot }) {
  return html`<div class="msg-sender">
    <${BotAvatar} name=${bot.name} id=${bot.id} color=${bot.color} avatar=${bot.avatar} avatarUrl=${bot.avatar_url} />
    <span class="msg-sender-name">${bot.name}</span>
    ${bot.label && html`<span class="msg-sender-label">${bot.label}</span>`}
  </div>`;
}

function Item({ item, busy, turnIndex, timed, sender }) {
  if (item.role === "user") {
    return html`<div class="msg msg-user" data-turn=${turnIndex}>
      ${item.images && html`<${Pictures} ids=${item.images} />`}
      ${!(item.images && item.text === IMAGE_ALONE) && html`<div class="user">${item.text}</div>`}
      <${MessageTime} at=${item.at} mine />
    </div>`;
  }
  if (item.role === "assistant") {
    return html`<div class="msg msg-assistant">
      ${sender && html`<${BotSender} bot=${sender} />`}
      <${Markdown} text=${item.text} />
      ${timed && html`<div class="msg-foot">
        <${CopyButton} text=${item.text} label="Copy answer" cls="copy-btn" />
        <${MessageTime} at=${item.at} />
      </div>`}
    </div>`;
  }
  if (item.role === "summary") {
    return html`<details class="summary-card"><summary>Compacted context</summary><${Markdown} text=${item.text} /></details>`;
  }
  if (item.role === "event") {
    return html`<div class="msg msg-event">${item.text}</div>`;
  }
  const failed = (item.result || "").startsWith("error: ") || item.status === "failed" || item.status === "error";
  const running = busy && item.result === undefined;
  const kind = toolKind(item);
  const detail = summary(item);
  const dur = formatDur(item);
  const inputText = item.args && item.args !== "{}" ? formatJson(item.args) : "";
  const hasOutput = item.result !== undefined && item.result !== "";
  return html`<details class=${"tool" + (failed ? " bad" : "")}>
    <summary>
      <span class=${"kind-badge kind-" + kind}>${kind}</span>
      <b>${item.name}</b>
      <span class="tool-detail" title=${detail}>${detail}</span>
      ${dur && html`<span class="tool-dur">${dur}</span>`}
      <span class="tool-state">
        ${running ? html`<i class="dot" title="running" />`
          : item.result === undefined ? html`<span class="tool-status aborted">interrupted</span>`
          : failed ? html`<span class="tool-status error" title="failed">!</span>`
          : html`<span class="tool-status done" title="done">✓</span>`}
      </span>
    </summary>
    <div class="tool-body">
      ${inputText && html`<div class="tool-section"><div class="tool-label">Input</div><pre class="tool-pre">${inputText}</pre></div>`}
      ${hasOutput && html`<div class="tool-section"><div class="tool-label">${failed ? "Error" : "Output"}</div><pre class="tool-pre">${formatJson(item.result)}</pre></div>`}
      ${!inputText && !hasOutput && html`<p class="hint">No additional details recorded.</p>`}
    </div>
  </details>`;
}

const isToolItem = item => item && item.role !== "user" && item.role !== "assistant" && item.role !== "summary" && item.role !== "event";

function itemDurMs(item) {
  if (typeof item.duration_ms === "number" && Number.isFinite(item.duration_ms) && item.duration_ms >= 0) return item.duration_ms;
  if (item.started_at && item.at && item.at > item.started_at) return item.at - item.started_at;
  return null;
}

function ToolGroup({ items, busy, children }) {
  let runningCount = 0, failedCount = 0, abortedCount = 0, totalMs = 0, hasDur = false;
  const counts = new Map();
  for (const item of items) {
    const failed = (item.result || "").startsWith("error: ") || item.status === "failed" || item.status === "error";
    const running = busy && item.result === undefined;
    if (running) runningCount++;
    else if (item.result === undefined) abortedCount++;
    else if (failed) failedCount++;
    const ms = itemDurMs(item);
    if (ms !== null) { totalMs += ms; hasDur = true; }
    const name = item.name || "tool";
    counts.set(name, (counts.get(name) || 0) + 1);
  }
  const totalDur = hasDur ? (totalMs < 1000 ? `${Math.round(totalMs)}ms` : `${(totalMs / 1000).toFixed(1)}s`) : null;
  let label, detail;
  if (items.length === 1) {
    label = `1 tool · ${items[0].name || "tool"}`;
    detail = summary(items[0]);
  } else {
    label = `${items.length} tools`;
    detail = [...counts.entries()].map(([name, n]) => n > 1 ? `${name} ×${n}` : name).join(", ");
  }
  return html`<details class=${"tool-group" + (failedCount > 0 ? " bad" : "")}>
    <summary class="tool-group-summary">
      <span class="tool-group-caret" aria-hidden="true"><${Svg} name="chevron-right" size=${12} /></span>
      <span class="tool-group-label">${label}</span>
      ${detail && html`<span class="tool-group-detail" title=${detail}>${detail}</span>`}
      ${totalDur && html`<span class="tool-dur">${totalDur}</span>`}
      <span class="tool-state">
        ${runningCount > 0 ? html`<span class="tool-group-status running"><i class="dot" />running</span>`
          : failedCount > 0 ? html`<span class="tool-status error" title=${`${failedCount} failed`}>! ${failedCount} failed</span>`
          : abortedCount > 0 ? html`<span class="tool-status aborted">interrupted</span>`
          : html`<span class="tool-status done" title="done">✓</span>`}
      </span>
    </summary>
    <div class="tool-group-list">${children}</div>
  </details>`;
}

const EMPTY = { items: [] };
let born; // the conversation just created here, whose window replaces the one being typed in
const approvalModes = new Map(); // per-conversation approval mode override, keyed by chat id or window key
const workerLevels = new Map(); // the same for the level of its workers
const stepLimits = new Map(); // the same for the step limit of native conversations; 0 means no limit
const STEP_OPTIONS = [["", "Default"], [40, "40"], [100, "100"], [0, "No limit"]];

const APPROVAL_OPTIONS = [
  { value: "", label: "Default", title: "Default (Settings)", desc: "Use global setting" },
  { value: "ask", label: "Ask", title: "Ask", desc: "Ask before every action" },
  { value: "edits", label: "Auto-edit", title: "Auto-edit", desc: "Auto-approve file edits" },
  { value: "commands", label: "Auto-cmd", title: "Auto-cmd", desc: "Auto-approve edits & commands" },
  { value: "full", label: "Full", title: "Full", desc: "Auto-approve edits, commands & reads" },
];

// The level of the workers, apart from that of the conversation.
export const WORKER_LEVELS = [
  { value: "", label: "Default", title: "Default", desc: "What Settings says" },
  { value: "ask", label: "Ask", title: "Ask", desc: "Asks before one that edits starts, and before each command" },
  { value: "edits", label: "Edits", title: "Edits", desc: "Starts and edits without asking, asks before each command" },
  { value: "commands", label: "Commands", title: "Edits and commands", desc: "Asks only for files outside the project" },
  { value: "full", label: "Full", title: "Full", desc: "Asks for nothing but its step limit" },
];

const APPROVAL_TONES = { edits: " perm-edits", commands: " perm-elevated", full: " perm-elevated" };

const OptionsIcon = () => html`<${Svg} name="sliders" size=${14} />`;

// Custom CLI agents with approvals = false cannot ask mid-turn: the server runs them read-only instead.
const NO_ASK_DESCS = { "": "Use global setting (Ask means read-only)", ask: "Read-only: this agent cannot ask mid-turn" };

export const TOOL_PRESETS = [
  { id: "auto", label: "Auto", desc: "Follows Settings", groups: [] },
  { id: "all", label: "All tools", desc: "All available tools", groups: ["all"] },
  { id: "basic", label: "Basic", desc: "Read, search, edit & run: the least to code", groups: ["basic"] },
  { id: "coder", label: "Coder", desc: "Read, edit & run commands", groups: ["search", "code", "bot"] },
  { id: "orchestrator", label: "Orchestrator", desc: "Read, memory & delegate", groups: ["orchestration", "search", "bot"] },
  { id: "dispatch", label: "Dispatch", desc: "Delegate & read task results only", groups: ["dispatch"] },
  { id: "readonly", label: "Read-only", desc: "Inspect files & search only", groups: ["search"] },
  // botOnly: these tools exist only for bots.
  { id: "interface", label: "Interface", desc: "Build widgets, sketches & canvas blocks", groups: ["widgets", "sketches", "blocks", "search", "bot"], botOnly: true },
];

// botOnly: every tool of the group exists only for bots. extra: a preset, with a box only while it is
// part of a stored list.
const TOOL_GROUPS = [
  { id: "dispatch", label: "dispatch", desc: "delegate, read_task, list_tasks" },
  { id: "orchestration", label: "orchestration", desc: "delegate, list_tasks, read_task, cancel_task, delete_task, list_models, manage_agents" },
  { id: "search", label: "search", desc: "search_knowledge, outline_file, read_file, list_dir, search_text, find_files" },
  { id: "code", label: "code", desc: "edit_file, write_file, run_command" },
  { id: "basic", label: "basic", desc: "read_file, search_text, find_files, edit_file, write_file, run_command", extra: true },
  { id: "plans", label: "plans", desc: "save_plan, list_plans, read_plan", botOnly: true },
  { id: "widgets", label: "widgets", desc: "list_widgets, read_widget, save_widget, edit_widget", botOnly: true },
  { id: "sketches", label: "sketches", desc: "list_sketches, read_sketch, save_sketch", botOnly: true },
  { id: "blocks", label: "blocks", desc: "list_blocks, save_block: cards on the canvas", botOnly: true },
  { id: "editor", label: "editor", desc: "list_ui_files, read_ui_file, edit_ui_file, write_ui_file, revert_ui_file" },
  { id: "extensions", label: "extensions", desc: "read_extension, save_extension" },
  { id: "plugins", label: "plugins", desc: "list_plugins, read_plugin, save_plugin", botOnly: true },
  { id: "admin", label: "admin", desc: "admin_inspect, create and change workspaces, projects and bots", botOnly: true },
  { id: "bot", label: "bot memory & files", wide: true, desc: "update_memory, write_own_file, delete_own_file", botOnly: true },
  { id: "lua", label: "lua", desc: "run_lua" },
  { id: "user", label: "user", desc: "custom saved tools" },
];

const TOOL_SECTIONS = [
  { label: "Code", groups: ["search", "code", "basic"] },
  { label: "Orchestration", groups: ["dispatch", "orchestration", "plans"] },
  { label: "Interface", groups: ["widgets", "sketches", "blocks", "editor", "plugins", "extensions", "admin"] },
  { label: "Extras", groups: ["bot", "lua", "user"] },
];

const GROUP_IDS = TOOL_GROUPS.map(g => g.id);

// [] follows Settings; ["all"] is every tool and stands alone. extra: the groups the server reported
// beyond the built-in list (the plugin groups of this moment), kept in the selection in that order.
export function normalizeGroups(list, extra) {
  const set = new Set(Array.isArray(list) ? list : []);
  if (set.has("all")) return ["all"];
  return [
    ...GROUP_IDS.filter(id => set.has(id)),
    ...(Array.isArray(extra) ? extra : []).filter(id => set.has(id)),
  ];
}

// The real set of group ids, independent of the built-in list: "all" stands alone, the rest are sorted so
// two lists compare by what they hold, not by the order they name it. A preset never holds a plugin group,
// so a selection that does cannot equal one.
function groupSet(list) {
  const set = new Set(Array.isArray(list) ? list : []);
  if (set.has("all")) return ["all"];
  return [...set].sort();
}

export function sameGroups(a, b) {
  const na = groupSet(a), nb = groupSet(b);
  return na.length === nb.length && na.every((v, i) => v === nb[i]);
}

// What the groups cost, asked once; Settings forgets it when the default changes.
let toolCosts = null;
const loadToolCosts = () => toolCosts || (toolCosts = api("/api/tool-groups").catch(() => { toolCosts = null; return null; }));
export const forgetToolCosts = () => { toolCosts = null; };

// Tokens of the tools of these groups, each counted once; bots also get their own tools.
function toolTokens(costs, groups, isBot) {
  const all = groups.includes("all");
  const list = costs.groups.filter(g => all || groups.includes(g.name)).flatMap(g => g.tools)
    .concat(all ? costs.other : []);
  const seen = new Map(list.filter(t => isBot || !t.bot_only).map(t => [t.name, t.tokens]));
  return [...seen.values()].reduce((sum, n) => sum + n, 0);
}

function ComposerMenu({
  approvalMode, globalApproval, noAsk, onSelectApproval, policyActive,
  maxSteps, onSteps, workerLevel, onWorkerLevel,
  native, toolGroups, activeToolGroups, context, isBot, onChangeTools,
  canCompact, sending, onCompact,
}) {
  const [open, setOpen] = useState(false);
  const [costs, setCosts] = useState(null);
  useEffect(() => { if (open && native) loadToolCosts().then(setCosts); }, [open, native]);
  const rootRef = useRef();
  const popRef = useRef();
  usePopoverClose(open, setOpen, rootRef);
  const effectiveDown = usePopoverPos(open, popRef, false, true);
  const [expanded, setExpanded] = useState({});
  const [hint, setHint] = useState("");

  const permOptions = noAsk ? APPROVAL_OPTIONS.map(o => ({ ...o, desc: NO_ASK_DESCS[o.value] || o.desc })) : APPROVAL_OPTIONS;
  const curPerm = permOptions.find(o => o.value === approvalMode) || permOptions[0];

  const extraIds = costs ? costs.groups.map(g => g.name).filter(n => !GROUP_IDS.includes(n)) : [];
  // Before the server has reported anything, keep the saved names that are not built in, so a box toggled
  // in the meantime never drops a plugin group (the server validates the names).
  const keptExtra = costs ? extraIds
    : (Array.isArray(toolGroups) ? toolGroups : []).filter(n => n !== "all" && !GROUP_IDS.includes(n));
  const selected = normalizeGroups(toolGroups, keptExtra);
  // Every group the server reports outside the built-in list, offered in one section of its own.
  const dynamicGroups = (costs ? costs.groups : []).filter(g => !GROUP_IDS.includes(g.name)).map(g => ({
    id: g.name,
    label: g.name.startsWith("plugins_") ? g.name.slice("plugins_".length) : g.name,
    desc: g.tools.map(t => t.name).join(", "),
    botOnly: g.tools.length > 0 && g.tools.every(t => t.bot_only),
  }));
  const sections = dynamicGroups.length
    ? [...TOOL_SECTIONS, { label: "Other", groups: dynamicGroups, dynamic: true }]
    : TOOL_SECTIONS;
  const preset = TOOL_PRESETS.find(p => sameGroups(p.groups, selected));
  const inUse = activeToolGroups && activeToolGroups.length ? activeToolGroups
    : costs && costs.default !== "auto" ? (costs.default === "all" ? ["all"] : costs.default) : null;
  const names = groups => groups.includes("all") ? "all tools" : groups.join(", ");
  const toolLabel = selected.length === 0 ? "Auto"
    : preset ? preset.label
    : selected.length === 1 ? selected[0]
    : `${selected.length} groups`;
  const current = selected.length > 0 ? selected : inUse;
  const tokens = groups => costs && groups ? toolTokens(costs, groups, isBot) : null;
  const cost = groups => tokens(groups) == null ? "" : `~${formatTokens(tokens(groups))} tokens`;

  // Checking a box from Auto or All starts a list; unchecking the last goes back to Auto.
  const toggleTool = id => {
    const set = new Set(selected.includes("all") ? [] : selected);
    if (set.has(id)) set.delete(id);
    else set.add(id);
    onChangeTools(normalizeGroups([...set], keptExtra));
  };

  const openPopover = () => {
    setExpanded(Object.fromEntries(sections.map(s => [s.label,
      s.groups.some(g => selected.includes(typeof g === "string" ? g : g.id))])));
    setHint("");
    setOpen(o => !o);
  };
  const presets = TOOL_PRESETS.filter(p => isBot || !p.botOnly);
  const describe = p => !p ? "Custom: " + names(selected)
    : p.id === "auto" && inUse ? `${p.desc} · in use: ${names(inUse)}` : p.desc;
  const shown = presets.find(p => p.id === hint) || (selected.length === 0 ? TOOL_PRESETS[0] : preset);

  // What runs without asking stays in sight, also when it comes from Settings.
  const fromSettings = !policyActive && !approvalMode && !!APPROVAL_TONES[globalApproval];
  // A policy in force replaces the level: no level is shown as chosen.
  const perm = policyActive ? null : fromSettings ? permOptions.find(o => o.value === globalApproval) : approvalMode ? curPerm : null;
  const tone = perm ? APPROVAL_TONES[perm.value] || " perm-ask" : "";
  const customized = (native && (maxSteps !== "" || workerLevel !== "")) || (native && selected.length > 0);
  const summaryParts = [];
  if (perm) summaryParts.push(`Approval: ${perm.title}${fromSettings ? " (from Settings)" : noAsk && approvalMode === "ask" ? " (read-only)" : ""}`);
  if (native && maxSteps !== "") summaryParts.push(`Steps: ${maxSteps === 0 ? "No limit" : maxSteps}`);
  if (native && workerLevel) summaryParts.push(`Workers: ${WORKER_LEVELS.find(o => o.value === workerLevel).title}`);
  if (native && selected.length > 0) summaryParts.push(`Tools: ${toolLabel}`);
  const title = summaryParts.length ? "Options — " + summaryParts.join(" · ") : "Conversation options";

  return html`<div class="picker" ref=${rootRef}>
    <button type="button" class=${"pill options-pill" + (tone || (customized ? " active" : ""))}
      aria-label=${perm ? "Conversation options, approval level " + perm.title : "Conversation options"} aria-expanded=${open} title=${title}
      onClick=${openPopover}>
      <${OptionsIcon} />
      ${perm && html`<span class="pill-text">${perm.label}</span>`}
      ${customized && html`<span class="options-dot" aria-hidden="true" />`}
    </button>
    ${open && html`<div ref=${popRef} class=${"popover popover-options" + (effectiveDown ? " down" : "")} role="dialog" aria-label="Conversation options">
      <div class="options-scroll">
        <div class="options-head">Permissions</div>
        ${policyActive && html`<div class="popover-note">This conversation follows the bot's policy. Change it in the bot's panel.</div>`}
        ${!policyActive && html`<div class="options-perms" role="group" aria-label="Approval level">
          ${permOptions.map(o => html`<button type="button" key=${o.value || "default"}
            class=${"popover-item agent-item" + (approvalMode === o.value ? " active" : "")}
            title=${o.title + " — " + o.desc}
            onClick=${() => onSelectApproval(o.value)}>
            <b>${o.title}</b>
            <small>${o.desc}</small>
          </button>`)}
        </div>`}
        ${native && html`<div class="popover-note">Workers it starts</div>
        <div class="chips" role="group" aria-label="Approval level of the workers">
          ${WORKER_LEVELS.map(o => html`<button type="button" key=${o.label}
            class=${"chip" + (workerLevel === o.value ? " active" : "")} aria-pressed=${workerLevel === o.value}
            title=${o.title + ": " + o.desc} onClick=${() => onWorkerLevel(o.value)}>${o.label}</button>`)}
        </div>`}
        ${native && onSteps && html`<div class="popover-note">Step limit</div>
        <div class="chips" role="group" aria-label="Step limit">
          ${STEP_OPTIONS.map(([v, label]) => html`<button type="button" key=${label}
            class=${"chip" + (maxSteps === v ? " active" : "")} aria-pressed=${maxSteps === v}
            title=${v === "" ? "Use the setting" : "Model responses per turn before asking to go on"}
            onClick=${() => onSteps(v)}>${label}</button>`)}
        </div>`}
        ${native && html`<div class="popover-sep" />
        <div class="options-head">Tools</div>
        <div class="tools-presets" role="group" aria-label="Presets" onPointerLeave=${() => setHint("")}>
          ${presets.map(p => {
            const groups = p.id === "auto" ? inUse : p.groups;
            const price = tokens(groups);
            return html`<button type="button" key=${p.id}
              class=${"tools-preset" + (preset && preset.id === p.id ? " active" : "")}
              aria-pressed=${!!preset && preset.id === p.id}
              title=${p.label + " — " + describe(p) + (price == null ? "" : ` (${cost(groups)})`)}
              onPointerEnter=${() => setHint(p.id)} onFocus=${() => setHint(p.id)} onBlur=${() => setHint("")}
              onClick=${() => onChangeTools(normalizeGroups(p.groups))}>
              <b>${p.label}</b>
              ${price != null && html`<small class="tools-cost">~${formatTokens(price)}</small>`}
            </button>`;
          })}
        </div>
        <div class="tools-desc" title=${describe(shown)}>${describe(shown)}</div>
        <div class="popover-sep" />
        ${sections.map(section => {
          const groups = section.dynamic
            ? section.groups.filter(g => selected.includes(g.id) || (isBot || !g.botOnly))
            : TOOL_GROUPS.filter(g => section.groups.includes(g.id)
                && (selected.includes(g.id) || !g.extra && (isBot || !g.botOnly)));
          if (!groups.length) return null;
          const chosen = groups.filter(g => selected.includes(g.id)).map(g => g.id);
          const isOpen = !!expanded[section.label];
          return html`<div class="tools-section" key=${section.label}>
            <button type="button" class="tools-section-head" aria-expanded=${isOpen}
              onClick=${() => setExpanded(e => ({ ...e, [section.label]: !isOpen }))}>
              <${ChevronIcon} />
              <span>${section.label}</span>
              ${chosen.length > 0 && html`<small class="tools-count">${chosen.length} selected</small>`}
              ${chosen.length > 0 && tokens(chosen) > 0 && html`<small class="tools-cost">~${formatTokens(tokens(chosen))}</small>`}
            </button>
            ${isOpen && html`<div class="tools-checks" role="group" aria-label=${section.label + " tool groups"}>
              ${groups.map(g => html`<label class=${"tools-check" + (g.wide ? " wide" : "") + (selected.includes(g.id) ? " active" : "")} key=${g.id} title=${g.desc}>
                <input type="checkbox" checked=${selected.includes(g.id)} onChange=${() => toggleTool(g.id)} />
                <span>${g.label}</span>
                ${tokens([g.id]) > 0 && html`<small class="tools-cost">${formatTokens(tokens([g.id]))}</small>`}
              </label>`)}
            </div>`}
          </div>`;
        })}`}
        ${context && tokens(current) != null && html`<div class="popover-note options-ctx-note">
          ~${formatTokens(tokens(current))} of ${formatTokens(context)} context tokens (${Math.round(tokens(current) * 100 / context)}%)
        </div>`}
      </div>
      ${canCompact && html`<div class="options-footer">
        <button type="button" class="options-compact-btn" disabled=${sending}
          onClick=${() => { setOpen(false); onCompact(); }}>
          <${CompactIcon} /><span>Compact context</span>
        </button>
      </div>`}
    </div>`}
  </div>`;
}

// What the context holds, by part. An agent that only tells the total gets one part.
function contextParts(u) {
  if (u.output == null && u.cache_hit == null) return [{ id: "input", label: "In use", tokens: u.input }];
  const cached = Math.min(u.input, u.cache_hit || 0);
  return [
    { id: "cache", label: "Input, from cache", tokens: cached },
    { id: "input", label: cached > 0 ? "Input, new" : "Input", tokens: u.input - cached },
    { id: "output", label: "Output", tokens: u.output || 0 },
  ].filter(p => p.tokens > 0);
}

// How full the context is, with what is in it on a click. size and compactAt may be unknown.
function ContextMeter({ usage, size, compactAt, engine, canCompact, sending, onCompact }) {
  const [open, setOpen] = useState(false);
  const rootRef = useRef(), popRef = useRef();
  usePopoverClose(open, setOpen, rootRef);
  const down = usePopoverPos(open, popRef);
  const parts = contextParts(usage), used = usage.input + (usage.output || 0);
  const percent = n => Math.min(100, n * 100 / size);
  const share = size ? percent(used) : null, limit = compactAt ? compactAt * 100 : 90;
  const shown = share == null ? "" : share > 0 && share < 1 ? "<1%" : Math.round(share) + "%";
  const tone = share == null ? "" : share >= limit ? " full" : share >= limit * 0.8 ? " high" : "";
  const exact = n => n.toLocaleString("en-US");
  const bar = html`<span class="ctx-bar" aria-hidden="true">
    ${parts.map(p => html`<i key=${p.id} class=${"ctx-part " + p.id} style=${{ width: (size ? percent(p.tokens) : p.tokens * 100 / used) + "%" }} />`)}
    ${size && compactAt && html`<b style=${{ left: compactAt * 100 + "%" }} />`}
  </span>`;
  return html`<div class="picker ctx-meter" ref=${rootRef}>
    <button type="button" class=${"ctx-badge" + tone} aria-expanded=${open}
      aria-label=${"Context: " + (size ? `${shown} used, ${exact(used)} of ${exact(size)} tokens` : `${exact(used)} tokens`)}
      title="What is in the context" onClick=${() => setOpen(o => !o)}>
      ${size && html`<span class="ctx-mini" aria-hidden="true"><i style=${{ width: share + "%" }} /></span>`}
      ${size ? shown : formatTokens(used) + " ctx"}
    </button>
    ${open && html`<div ref=${popRef} class=${"popover right popover-ctx" + (down ? " down" : "")} role="dialog" aria-label="Context">
      <div class="ctx-head"><b>${formatTokens(used)}${size ? " of " + formatTokens(size) : ""} tokens</b>${size && html`<span>${shown}</span>`}</div>
      ${bar}
      <dl class="ctx-rows">
        ${parts.map(p => html`<div key=${p.id}><dt><i class=${"ctx-part " + p.id} />${p.label}</dt><dd>${exact(p.tokens)}</dd></div>`)}
        ${size && html`<div key="free"><dt><i class="ctx-part free" />Free</dt><dd>${exact(Math.max(0, size - used))}</dd></div>`}
      </dl>
      <p>After the last call to the model.${usage.reasoning > 0 ? ` ${exact(usage.reasoning)} of the output is reasoning.` : ""}${size ? "" : " The size of this context is not known."}</p>
      <p>${engine ? `${engine} compacts on its own.`
        : compactAt && size ? `Compacts on its own when the next call would pass ${Math.round(compactAt * 100)}%, about ${formatTokens(Math.round(size * compactAt))}.`
        : "With no known size, it compacts only when the provider refuses a call for being too long."}</p>
      ${canCompact && html`<div class="options-footer"><button type="button" class="options-compact-btn" disabled=${sending}
        onClick=${() => { setOpen(false); onCompact(); }}><${CompactIcon} /><span>Compact context</span></button></div>`}
    </div>`}
  </div>`;
}

const SendIcon = () => html`<${Svg} name="send" size=${16} />`;
const StopIcon = () => html`<${Svg} name="stop" size=${14} />`;
const CompactIcon = () => html`<${Svg} name="compact" size=${13} />`;
const BoltIcon = () => html`<${Svg} name="steer" size=${13} />`;
const QueueIcon = () => html`<${Svg} name="queue" size=${14} />`;

// The texts of draftInject already written: the window may be mounted again with the same one.
const injected = new WeakSet();

// The inside of a conversation window. id is null until the first message creates the conversation.
// draftInject: { seq, text }, added to the message being written each time it is a new one.
export function Chat({ window: key, id, isBot, bot = null, focus, workspace, cwd, start, defaults, catalog, refreshModels, sketchContext, widgetContext, pluginContext, pollSignal = 0, draftInject, onCreated, onTitle, onTask }) {
  const modeKey = id ? "chat:" + id : key;
  const about = widgetContext ? widgetContext.slug : sketchContext ? sketchContext.slug
    : pluginContext ? pluginContext.type + "/" + pluginContext.slug : "";
  const [chat, setChat] = useState(EMPTY);
  // Nothing said yet: the agent, the model and the tools are still to be chosen here, and what is left
  // unsent belongs to where a new conversation would start, so that it comes back to the next one.
  const blank = !id || (chat !== EMPTY && !chat.busy && chat.items.length === 0);
  const place = blank ? [start, cwd, about].filter(Boolean).join(" ") : "chat:" + id;
  const [model, setModel] = useState("");
  const [delegateAgent, setDelegateAgent] = useState("");
  const [delegateModel, setDelegateModel] = useState("");
  const [effort, setEffort] = useState("");
  const [toolGroups, setToolGroups] = useState([]);
  const [approvalMode, setApprovalMode] = useState(() => approvalModes.get(modeKey) || "");
  const [workerLevel, setWorkerLevel] = useState(() => workerLevels.get(modeKey) || "");
  const [maxSteps, setMaxSteps] = useState(() => stepLimits.get(modeKey) ?? "");
  const [draft, setText] = useState(() => draftOf(key, place).text);
  const [problem, setProblem] = useState("");
  const [heard, setHeard] = useState(null); // text of a recording still being made
  const [round, setRound] = useState(0); // restarts polling right after an action
  const [sending, setSending] = useState(false);
  const [activeTurn, setActiveTurn] = useState(0);
  const [switchDismissed, setSwitchDismissed] = useState(false);
  const [away, setAway] = useState(""); // "up": the reader left the end; "new": and something came since
  const log = useRef(), pinned = useRef(true), lastTop = useRef(0), known = useRef({});
  const input = useRef(), delegateDirty = useRef(false), toolGroupsDirty = useRef(false), effortDirty = useRef(false), permissionsPending = useRef(0);
  const chatLoaded = chat !== EMPTY;
  const pickerAgent = chat.engine || delegateAgent;
  const agentModels = useAgentModels(pickerAgent);
  const selectedAgentObj = (catalog && catalog.agents || []).find(a => a.name === (chat.engine || delegateAgent));
  const directEngine = chat.engine || (blank && selectedAgentObj && (selectedAgentObj.direct || selectedAgentObj.acp) ? delegateAgent : "");
  const botId = isBot ? (widgetContext ? widgetContext.botId : sketchContext ? sketchContext.botId : pluginContext ? pluginContext.botId : +(start?.match(/^\/api\/bots\/(\d+)\/chats$/)?.[1] || 0)) : 0;
  // The assistant of the editor is in no workspace, so it comes as the prop.
  const botObj = bot || (botId && defaults && defaults.workspaces ? defaults.workspaces.flatMap(w => w.bots || []).find(b => b.id === botId) : null);
  const policyActive = !blank ? !!chat.policy_active : (!directEngine && !!(botObj && (botObj.policy || botObj.policy_error)));
  useEffect(() => { if (!id || id === born || blank) input.current.focus({ preventScroll: true }); }, [chatLoaded]);
  useEffect(() => { setApprovalMode(approvalModes.get(modeKey) || ""); }, [modeKey]);
  useEffect(() => { setWorkerLevel(workerLevels.get(modeKey) || ""); }, [modeKey]);
  useEffect(() => { setMaxSteps(stepLimits.get(modeKey) ?? ""); }, [modeKey]);
  useEffect(() => {
    if (!id || !chatLoaded || permissionsPending.current > 0) return;
    const savedApproval = chat.chat_approval_mode || "";
    if (savedApproval) approvalModes.set(modeKey, savedApproval);
    else approvalModes.delete(modeKey);
    setApprovalMode(savedApproval);
    const savedWorker = chat.chat_worker_level || "";
    if (savedWorker) workerLevels.set(modeKey, savedWorker);
    else workerLevels.delete(modeKey);
    setWorkerLevel(savedWorker);
  }, [id, chatLoaded, chat.chat_approval_mode, chat.chat_worker_level]);
  const chooseWorkerLevel = level => {
    if (level) workerLevels.set(modeKey, level);
    else workerLevels.delete(modeKey);
    setWorkerLevel(level);
    if (id) {
      setChat(prev => prev === EMPTY ? prev : { ...prev, chat_worker_level: level || undefined });
      permissionsPending.current++;
      api(`/api/chats/${id}/permissions`, { worker_level: level })
        .catch(e => setProblem(e.message))
        .finally(() => { permissionsPending.current--; });
    }
  };
  const chooseSteps = n => {
    if (n !== "") stepLimits.set(modeKey, n);
    else stepLimits.delete(modeKey);
    setMaxSteps(n);
  };
  const setDraft = text => { keepDraft(key, place, text); setText(text); };
  const images = useImages(() => draftOf(key, place).images, ids => keepDraft(key, place, draftOf(key, place).text, ids), setProblem);
  const ready = (draft.trim() || images.list.length > 0) && !images.busy;
  const chooseApproval = m => {
    if (m) approvalModes.set(modeKey, m);
    else approvalModes.delete(modeKey);
    setApprovalMode(m);
    if (id) {
      setChat(prev => prev === EMPTY ? prev : { ...prev, chat_approval_mode: m || undefined });
      permissionsPending.current++;
      api(`/api/chats/${id}/permissions`, { approval_mode: m })
        .catch(e => setProblem(e.message))
        .finally(() => { permissionsPending.current--; });
    }
  };

  // The text goes along when the place of the window changes (a widget starts the conversation), and one
  // that has none yet takes what belongs to where it now is (a conversation the page opened without text).
  useEffect(() => {
    if (draft || images.list.length) return keepDraft(key, place, draft);
    const stored = draftOf(key, place);
    if (stored.text) setText(stored.text);
    if (stored.images && stored.images.length) images.put(stored.images);
  }, [place]);

  useEffect(() => {
    if (!draftInject || !draftInject.seq || injected.has(draftInject)) return;
    injected.add(draftInject);
    const before = draftOf(key, place).text;
    setDraft(before + (before && !/\s$/.test(before) ? "\n" : "") + draftInject.text + " ");
    requestAnimationFrame(() => {
      const el = input.current;
      if (!el) return;
      el.focus({ preventScroll: true });
      el.setSelectionRange(el.value.length, el.value.length);
    });
  }, [draftInject && draftInject.seq]);

  useEffect(() => {
    const el = input.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = Math.min(el.scrollHeight, 160) + "px";
  }, [draft]);

  useEffect(() => {
    if (!id) return;
    let timer, stopped = false;
    const poll = async () => {
      let wait = IDLE_MS;
      try {
        const have = known.current.id === id ? known.current : null;
        const next = await api(`/api/chats/${id}${have ? "?rev=" + have.rev : ""}`);
        if (stopped) return;
        if (next.items) onTitle && onTitle(id, next.title); else next.items = have.items;
        known.current = next;
        setChat(next);
        if (!delegateDirty.current) {
          setDelegateAgent(next.engine || next.delegate_agent || "");
          setDelegateModel((next.engine ? next.model : next.delegate_model) || "");
        }
        if (!effortDirty.current) setEffort(next.effort || "");
        if (!toolGroupsDirty.current) {
          setToolGroups(Array.isArray(next.tool_groups) ? next.tool_groups : []);
        }
        if (next.busy || (Array.isArray(next.queue) && next.queue.length > 0)) wait = BUSY_MS;
        else if (Array.isArray(next.subagents) && next.subagents.some(sa => sa && sa.status === "running")) wait = SUBAGENT_MS;
        setProblem("");
      } catch (e) {
        if (stopped) return;
        setProblem(e.message);
      }
      timer = setTimeout(poll, wait);
    };
    poll();
    return () => { stopped = true; clearTimeout(timer); };
  }, [id, round, pollSignal]);

  const turns = [];
  const turnOf = new Array(chat.items.length);
  for (let i = 0; i < chat.items.length; i++) {
    if (chat.items[i].role === "user") {
      turnOf[i] = turns.length;
      turns.push(chat.items[i].text || "");
    }
  }

  // What a sketch, a widget or a plugin is asked at first goes inside a longer text, where no command works.
  const suggest = useSuggest({
    input, draft, setDraft, commands: !!id || !(widgetContext || sketchContext || pluginContext),
    url: (id ? `/api/chats/${id}` : botId ? `/api/bots/${botId}/chats` : start) + "/suggest",
    where: { engine: directEngine || undefined, cwd: id || isBot ? undefined : cwd || undefined, tool_groups: directEngine ? undefined : toolGroups },
  });

  const syncActiveTurn = () => {
    const el = log.current;
    if (!focus || !el || turns.length < 2) return;
    if (el.scrollHeight - el.scrollTop - el.clientHeight < 40) {
      setActiveTurn(turns.length - 1);
      return;
    }
    const cutoff = el.scrollTop + 80;
    let found = 0;
    for (const node of el.querySelectorAll("[data-turn]")) {
      if (node.offsetTop <= cutoff) found = +node.dataset.turn;
    }
    setActiveTurn(found);
  };

  const follow = on => {
    pinned.current = on;
    setAway(was => on ? "" : was || "up");
  };
  const toEnd = () => {
    follow(true);
    log.current.scrollTop = log.current.scrollHeight;
    lastTop.current = log.current.scrollTop;
  };
  const latest = [chat.items.length, (chat.live || "").length, (chat.live_thought || "").length, chat.approval && chat.approval.id].join();
  useEffect(() => { if (!pinned.current) setAway("new"); }, [latest]);
  // Follow new text only while the reader is at the end.
  useEffect(() => { if (pinned.current) toEnd(); });
  useEffect(() => { syncActiveTurn(); }, [focus, id, turns.length, chat.rev]);
  useEffect(() => {
    if (!chat.lost || draft || images.list.length) return;
    if (!(chat.lost_images && chat.lost === IMAGE_ALONE)) setDraft(chat.lost);
    if (chat.lost_images) images.put(chat.lost_images);
  }, [chat.lost, chat.busy]);

  const act = async (path, body) => {
    try {
      const r = await api(path, body);
      setProblem("");
      setRound(n => n + 1);
      return r;
    } catch (e) {
      setProblem(e.message);
    }
  };
  const send = async (mode) => {
    if (!ready || sending) return;
    // Typed alone, /clear (or /new) empties this conversation instead of becoming a message.
    if (/^\/(clear|new)$/i.test(draft.trim())) {
      if (!id) { setDraft(""); images.put([]); setProblem(""); return; }
      if (chat.busy) { setProblem("stop the conversation before clearing"); return; }
      setSending(true);
      try {
        const r = await act(`/api/chats/${id}/clear`, {});
        if (r) {
          setDraft("");
          images.put([]);
          known.current = {};
          setSwitchDismissed(false);
          setActiveTurn(0);
          follow(true);
          onTitle && onTitle(id, "");
          // Keep the conversation's own settings (engine, model, policy, tools): only what the turn made goes.
          setChat(prev => prev === EMPTY ? EMPTY : { ...prev, items: [], title: "", busy: false, approval: null,
            queue: [], live: null, live_thought: null, live_tools: [], log: [], error: null, lost: null,
            lost_images: null, subagents: null, usage: null, context: null, ext_session_id: null });
        }
      } finally { setSending(false); }
      return;
    }
    if (chat.busy) {
      if (!id) return;
      if (!mode) mode = "queue";
    }
    setSending(true);
    follow(true);
    known.current = {};
    const ctx = widgetContext || sketchContext || pluginContext;
    if (!id && ctx && typeof ctx.onBeforeAsk === "function") {
      const ok = await ctx.onBeforeAsk();
      if (ok === false) { setSending(false); return; }
    }
    let url, body;
    if (!id && ctx) {
      url = widgetContext
        ? `/api/bots/${ctx.botId}/widgets/${ctx.slug}/ask`
        : sketchContext ? `/api/bots/${ctx.botId}/sketches/${ctx.slug}/ask`
        : `/api/bots/${ctx.botId}/plugins/${ctx.type}/${ctx.slug}/ask`;
      body = { instruction: draft };
      if (approvalMode && !policyActive) body.approval_mode = approvalMode;
      if (effort) body.effort = effort;
      if (directEngine) {
        body.engine = directEngine;
        if (delegateModel) body.model = delegateModel;
      } else {
        if (maxSteps !== "") body.max_steps = maxSteps;
        if (workerLevel) body.worker_level = workerLevel;
        if (model) body.model = model;
        if (delegateAgent) {
          body.delegate_agent = delegateAgent;
          if (delegateModel) body.delegate_model = delegateModel;
        }
      }
    } else {
      url = id ? `/api/chats/${id}` : start;
      body = { text: draft, workspace };
      if (mode === "queue" || mode === "steer") body.mode = mode;
      if (!id && cwd) body.cwd = cwd;
      if (approvalMode && !policyActive) body.approval_mode = approvalMode;
      if (blank ? effort : effortDirty.current) body.effort = effort;
      if (directEngine) {
        if (blank) body.engine = directEngine;
        if (delegateModel) body.model = delegateModel;
      } else {
        if (maxSteps !== "") body.max_steps = maxSteps;
        if (workerLevel) body.worker_level = workerLevel;
        if (model) body.model = model;
        if (blank || delegateDirty.current) {
          if (delegateAgent || id) {
            body.delegate_agent = delegateAgent;
            body.delegate_model = delegateModel;
          }
        }
        if (blank) {
          if (toolGroups.length > 0) body.tool_groups = toolGroups;
        } else if (toolGroupsDirty.current) {
          body.tool_groups = toolGroups;
        }
      }
    }
    if (images.list.length) {
      body.images = images.list.map(i => i.id);
      if (!draft.trim() && body.instruction != null) body.instruction = IMAGE_ALONE;
    }
    const r = await act(url, body);
    if (r) {
      images.put([]);
      const nextModel = directEngine ? (delegateModel || chat.model) : (model || chat.model);
      const updatedToolGroups = !directEngine && toolGroupsDirty.current;
      setDraft("");
      setModel("");
      setSwitchDismissed(false);
      delegateDirty.current = false;
      toolGroupsDirty.current = effortDirty.current = false;
      if (blank) {
        const newId = r.chat_id ?? r.id;
        const bornKey = "chat:" + newId;
        if (bornKey !== key) { // the window had a key of its own until now
          if (approvalMode) approvalModes.set(bornKey, approvalMode);
          approvalModes.delete(key);
          if (maxSteps !== "") stepLimits.set(bornKey, maxSteps);
          stepLimits.delete(key);
          if (workerLevel) workerLevels.set(bornKey, workerLevel);
          workerLevels.delete(key);
        }
        if (approvalMode || workerLevel) {
          await api(`/api/chats/${newId}/permissions`, {
            ...(approvalMode ? { approval_mode: approvalMode } : {}),
            ...(workerLevel ? { worker_level: workerLevel } : {}),
          }).catch(() => {});
        }
        born = newId;
        setSending(false);
        return onCreated && onCreated(newId);
      }
      if ((nextModel && nextModel !== chat.model) || updatedToolGroups) {
        setChat(prev => prev === EMPTY ? prev : {
          ...prev,
          ...(nextModel && nextModel !== chat.model ? { model: nextModel } : {}),
          ...(updatedToolGroups ? { tool_groups: toolGroups.length > 0 ? toolGroups : undefined } : {}),
        });
      }
    }
    setSending(false);
  };
  const appendTranscript = text => {
    const clean = String(text || "").trim();
    if (!clean) return;
    setText(prev => {
      const sep = prev && !/\s$/.test(prev) ? " " : "";
      const next = prev + sep + clean;
      keepDraft(key, place, next);
      return next;
    });
    if (input.current) input.current.focus({ preventScroll: true });
  };
  const answer = (allow, option, form) => act(`/api/chats/${id}/approve`, { approval: chat.approval.id, allow, option, form }); // undefined is not sent
  const current = chat.model || defaults.model;
  const effectiveModel = model || (chat.model && chat.model !== defaults.model ? chat.model : "");
  let switchedModel = "";
  if (id && chat.items.length > 0) {
    if (chat.engine) {
      const baseModel = chat.model || (agentModels.entry && agentModels.entry.default) || "";
      if (delegateModel && delegateModel !== baseModel) switchedModel = delegateModel;
    } else if (!delegateAgent) {
      const baseModel = chat.model || defaults.model || "";
      const chosen = model || baseModel;
      if (model && chosen !== baseModel) switchedModel = chosen;
    }
  }
  const canCompact = !!(id && !chat.engine && !chat.busy && chat.items.length >= 2);
  const compact = () => act(`/api/chats/${id}/compact`, {});
  const jumpToTurn = i => {
    const el = log.current;
    const target = el && el.querySelector(`[data-turn="${i}"]`);
    if (!target) return;
    follow(false);
    setActiveTurn(i);
    target.scrollIntoView({ behavior: "smooth", block: "start" });
  };
  // Progress of the current turn goes with its tool calls, before the answer that follows them.
  const subagentsList = [];
  const subagentsById = new Map();
  if (Array.isArray(chat.subagents)) {
    for (const sa of chat.subagents) {
      if (sa && sa.id) {
        subagentsList.push(sa);
        subagentsById.set(sa.id, sa);
        if (sa.call_id && !subagentsById.has(sa.call_id)) subagentsById.set(sa.call_id, sa);
      }
    }
  }
  const renderedSubagents = new Set();
  const renderItem = (item, key, busy, turnIndex, timed, sender) => {
    let sa = null;
    if (subagentsList.length > 0 && isToolItem(item)) {
      if (item.id && subagentsById.has(item.id)) {
        const cand = subagentsById.get(item.id);
        if (cand && !renderedSubagents.has(cand.id)) sa = cand;
      }
      if (!sa) {
        const cid = extractConversationId(item.result);
        if (cid && !renderedSubagents.has(cid)) sa = subagentsById.get(cid) || null;
      }
      if (!sa && isSubagentTool(item)) {
        const roleArg = extractRoleArg(item.args);
        if (roleArg) {
          sa = subagentsList.find(s => !renderedSubagents.has(s.id) && s.role === roleArg) || null;
        }
        if (!sa) {
          sa = subagentsList.find(s => !renderedSubagents.has(s.id)) || null;
        }
      }
    }
    if (!sa) return html`<${Item} key=${key} item=${item} busy=${busy} turnIndex=${turnIndex} timed=${timed} sender=${sender} />`;
    renderedSubagents.add(sa.id);
    return [
      html`<${Item} key=${key} item=${item} busy=${busy} turnIndex=${turnIndex} />`,
      html`<${SubagentCard} key=${key + "-sa"} subagent=${sa} />`,
    ];
  };
  const cut = chat.items.findLastIndex(i => i.role !== "assistant") + 1;
  // One time per answer: the last text of each turn, once the turn is over.
  const timed = new Set();
  for (let i = chat.items.length - 1, open = !chat.busy; i >= 0; i--) {
    if (chat.items[i].role === "user" || chat.items[i].role === "event") open = true;
    else if (open && chat.items[i].role === "assistant") { timed.add(i); open = false; }
  }
  const headed = new Set();
  let needHead = true;
  for (let i = 0; i < chat.items.length; i++) {
    if (chat.items[i].role === "user" || chat.items[i].role === "event") needHead = true;
    else if (needHead && chat.items[i].role === "assistant") {
      headed.add(i);
      needHead = false;
    }
  }
  const liveNeedsHead = !!(bot && chat.live && needHead);
  const renderSegment = (items, keyPrefix, offset = 0) => {
    const out = [];
    for (let i = 0; i < items.length; ) {
      if (!isToolItem(items[i])) {
        const idx = offset + i;
        out.push(renderItem(items[i], keyPrefix + idx, chat.busy, turnOf[idx], timed.has(idx), bot && headed.has(idx) ? bot : null));
        i++;
      } else {
        const startIdx = i;
        const groupItems = [];
        const children = [];
        while (i < items.length && isToolItem(items[i])) {
          const idx = offset + i;
          groupItems.push(items[i]);
          children.push(renderItem(items[i], keyPrefix + idx, chat.busy, turnOf[idx], timed.has(idx), null));
          i++;
        }
        out.push(html`<${ToolGroup} key=${keyPrefix + "tg-" + (offset + startIdx)} items=${groupItems} busy=${chat.busy}>${children}</${ToolGroup}>`);
      }
    }
    return out;
  };
  const liveTools = chat.busy && Array.isArray(chat.live_tools) ? chat.live_tools.map(tl => ({
    role: "tool", id: tl.id, name: tl.name, kind: tl.kind, status: tl.status,
    started_at: tl.started_at, at: tl.at, args: tl.args || "{}", result: tl.result,
  })) : [];
  const showRail = focus && turns.length >= 2;

  return html`<section class="chat">
    <div class="log-wrap">
      <div class="log" ref=${log} onScroll=${e => {
        const el = e.currentTarget;
        // Text that arrives before this event also leaves the end behind: only going up means the reader left it.
        if (el.scrollHeight - el.scrollTop - el.clientHeight < 40) follow(true);
        else if (el.scrollTop < lastTop.current) follow(false);
        lastTop.current = el.scrollTop;
        syncActiveTurn();
      }}>
        <div class="log-inner">
          ${!chat.items.length && !chat.busy && html`<p class="hint">Ask about the code, or for work to hand to the agents. @ cites a file${!id && (widgetContext || sketchContext || pluginContext) ? "" : ", / calls a command"}.</p>`}
          ${renderSegment(chat.items.slice(0, cut), "", 0)}
          ${(chat.log || []).map((line, i) => html`<div class="step" key=${"l" + i}>${withTasks(line, onTask)}</div>`)}
          ${renderSegment(chat.items.slice(cut), "", cut)}
          ${liveTools.length > 0 && renderSegment(liveTools, "lt-", 0)}
          ${subagentsList.filter(sa => !renderedSubagents.has(sa.id)).map(sa =>
            html`<${SubagentCard} key=${"sa-extra-" + sa.id} subagent=${sa} />`)}
          ${chat.busy && chat.live_thought && html`<details class="thought-card"><summary>Thinking...</summary><pre>${chat.live_thought}</pre></details>`}
          ${chat.live && (liveNeedsHead
            ? html`<div class="msg msg-assistant"><${BotSender} bot=${bot} /><${Markdown} text=${chat.live} /></div>`
            : html`<${Markdown} text=${chat.live} />`)}
          ${chat.approval && html`<div class="approval" role="alertdialog" aria-label="Approval">
            <pre>${chat.approval.question}</pre>
            <${ApprovalButtons} key=${chat.approval.id} options=${chat.approval.options} form=${chat.approval.form} onAnswer=${answer}
              catalog=${catalog} refreshModels=${refreshModels} />
          </div>`}
          ${chat.busy && !chat.approval && !chat.live && !chat.live_thought && html`<div class="step pulse">working...</div>`}
          ${chat.error && html`<div class="problem">${chat.error}</div>`}
        </div>
      </div>
      ${away && html`<button type="button" class=${"to-end" + (away === "new" ? " fresh" : "")} aria-label="Go to the end" title="Go to the end"
        onClick=${toEnd}><${ChevronIcon} />${away === "new" && html`<span>New messages</span>`}</button>`}
      ${showRail && html`<nav class="chat-rail" aria-label="Conversation sections">
        ${turns.map((text, i) => {
          const tip = turnSnippet(text);
          return html`<button key=${i} type="button"
            class=${"chat-tick" + (i === activeTurn ? " active" : "")}
            aria-label=${tip}
            aria-current=${i === activeTurn ? "true" : undefined}
            onClick=${() => jumpToTurn(i)}>
            <span class="tick-bar" />
            <span class="tick-tip" aria-hidden="true">${tip}</span>
          </button>`;
        })}
      </nav>`}
    </div>
    ${(problem || (!current && defaults.problem)) && html`<div class="problem notice">${problem || defaults.problem}</div>`}
    ${!switchDismissed && switchedModel && html`<div class="model-switch-alert" role="status">
      <span class="model-switch-text">
        Model changed to <strong>${shortModel(switchedModel)}</strong> — the new model will re-read the conversation context (prompt cache resets on next turn).
      </span>
      <button type="button" class="model-switch-dismiss" aria-label="Dismiss model switch notice" title="Dismiss"
        onClick=${() => setSwitchDismissed(true)}>×</button>
    </div>`}
    ${Array.isArray(chat.queue) && chat.queue.length > 0 && html`<div class="chat-queue" role="region" aria-label="Queued messages">
      <div class="chat-queue-head">Queued (${chat.queue.length})</div>
      ${chat.queue.map((item, idx) => html`<div class=${"chat-queue-item" + (item.steering ? " steering" : "")} key=${item.id || idx}>
        <span class="chat-queue-idx">${item.steering ? "Sending next..." : idx + 1}</span>
        <span class="chat-queue-text" title=${item.text}>${item.text === IMAGE_ALONE && item.images ? "" : item.text}${item.images ? ` (${item.images.length} image${item.images.length > 1 ? "s" : ""})` : ""}</span>
        ${!item.steering && html`<div class="chat-queue-actions">
          <button type="button" class="chat-queue-btn steer" aria-label="Interrupt current turn and send now"
            title="Interrupt current turn and send now"
            onClick=${() => act(`/api/chats/${id}/queue/steer`, { queue_id: item.id })}><${BoltIcon} /></button>
          <button type="button" class="chat-queue-btn remove" aria-label="Remove from queue"
            title="Remove from queue"
            onClick=${() => act(`/api/chats/${id}/queue/remove`, { queue_id: item.id })}>×</button>
        </div>`}
      </div>`)}
    </div>`}
    <form class=${"composer" + (images.over ? " dropping" : "")} onSubmit=${e => { e.preventDefault(); send(); }} ...${images.drop}>
      ${heard && html`<div class="voice-live" role="status" aria-label="Live transcription"
        ref=${el => { if (el) el.scrollTop = el.scrollHeight; }}>
        ${heard.settled || heard.partial
          ? html`${heard.settled} <span class="voice-live-partial">${heard.partial}</span>`
          : html`<span class="voice-live-partial">Listening...</span>`}
      </div>`}
      ${suggest.popup}
      <${ImagePicks} list=${images.list} onRemove=${images.remove} />
      <textarea ref=${input} aria-label="Message" rows="2" ...${suggest.props} onPaste=${images.paste}
        placeholder=${chat.busy
          ? isTouch() ? "Queue a follow-up..." : "Queue a follow-up (Enter) or interrupt & send now (Ctrl+Enter)..."
          : isTouch() ? "Message" : "Message (Enter sends, Shift+Enter breaks line)"}
        value=${draft}
        onInput=${e => { setDraft(e.target.value); suggest.look(); }}
        onKeyDown=${e => {
          if (suggest.onKey(e)) return;
          if (isTouch() && !e.ctrlKey && !e.metaKey) return; // that keyboard has no Shift+Enter: the button sends
          if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
            e.preventDefault();
            if (chat.busy) send(e.ctrlKey || e.metaKey ? "steer" : "queue");
            else send();
          }
        }} />
      <div class="composer-bar">
        <div class="composer-left">
          <${AgentSelect} value=${chat.engine || delegateAgent} agents=${catalog && catalog.agents}
            directAcp=${blank} locked=${!!chat.engine}
            lockedTag=${selectedAgentObj && selectedAgentObj.acp ? "ACP" : "CLI"}
            onSelect=${a => { delegateDirty.current = true; setDelegateAgent(a); setDelegateModel(""); setEffort(""); }} />
          ${!pickerAgent
            ? html`<${ModelPicker} key="teia" value=${effectiveModel} placeholder=${defaults.model || "provider/model"}
                models=${catalog && catalog.models} loading=${catalog && catalog.loading}
                onRefresh=${refreshModels} label="Aranha model" defaultLabel="Use default"
                onSelect=${m => { setSwitchDismissed(false); setModel(m || (chat.model && defaults.model ? defaults.model : "")); }} />`
            : html`<${ModelPicker} key=${pickerAgent} value=${delegateModel}
                placeholder=${(agentModels.entry && agentModels.entry.default) || "default"}
                models=${agentModels.entry && agentModels.entry.models}
                providers=${agentModels.entry && agentModels.entry.providers}
                loading=${agentModels.loading} error=${agentModels.error}
                listable=${agentModels.entry ? agentModels.entry.listable : true}
                onRefresh=${agentModels.refresh} label=${pickerAgent + " model"} defaultLabel="Agent default"
                onSelect=${m => { setSwitchDismissed(false); delegateDirty.current = true; setDelegateModel(m); }} />`}
          ${directEngine && html`<${EffortPicker} key=${"effort " + directEngine} agent=${directEngine} value=${effort} model=${delegateModel || chat.model || (agentModels.entry && agentModels.entry.default)}
            efforts=${agentModels.entry && agentModels.entry.efforts} saved=${(defaults.efforts || {})[directEngine]}
            onSelect=${level => { effortDirty.current = true; setEffort(level); }} />`}
          ${!pickerAgent && html`<${EffortPicker} key="effort" agent="Aranha" value=${effort} model=${effectiveModel || defaults.model}
            efforts=${catalog && catalog.efforts} saved=${(defaults.efforts || {}).aranha}
            onSelect=${level => { effortDirty.current = true; setEffort(level); }} />`}
          <${ComposerMenu}
            approvalMode=${approvalMode}
            policyActive=${policyActive}
            globalApproval=${defaults && defaults.approval_mode}
            noAsk=${!!(directEngine && selectedAgentObj && !selectedAgentObj.asks)}
            onSelectApproval=${chooseApproval}
            maxSteps=${maxSteps}
            workerLevel=${workerLevel}
            onWorkerLevel=${chooseWorkerLevel}
            onSteps=${!chat.engine && !directEngine ? chooseSteps : null}
            native=${!chat.engine && !directEngine}
            toolGroups=${toolGroups}
            activeToolGroups=${chat.active_tool_groups}
            context=${chat.context}
            isBot=${isBot}
            onChangeTools=${groups => { toolGroupsDirty.current = true; setToolGroups(groups); }}
            canCompact=${canCompact}
            sending=${sending}
            onCompact=${compact} />
        </div>
        <div class="composer-right">
          ${chat.usage && chat.usage.input > 0 && html`<${ContextMeter} usage=${chat.usage} size=${chat.context} compactAt=${chat.compact_at}
            engine=${chat.engine} canCompact=${canCompact} sending=${sending} onCompact=${compact} />`}
          <${AttachButton} onFiles=${images.add} />
          <${VoiceButton} chat=${id || undefined} disabled=${chat.busy || sending} onLive=${setHeard} onTranscript=${appendTranscript} onError=${setProblem} />
          ${chat.busy
            ? html`${ready && html`<button type="button" class="queue-btn" aria-label="Queue message"
                  title="Queue message (Enter)" disabled=${sending}
                  onClick=${() => send("queue")}><${QueueIcon} /></button>
                <button type="button" class="steer-btn" aria-label="Interrupt and send now"
                  title="Interrupt and send now (Ctrl+Enter)" disabled=${sending}
                  onClick=${() => send("steer")}><${BoltIcon} /></button>`}
              <button type="button" class="stop-btn" aria-label="Stop" title="Stop"
                onClick=${() => act(`/api/chats/${id}/cancel`, {})}><${StopIcon} /></button>`
            : html`<button type="submit" class="send-btn" aria-label="Send" title="Send"
                disabled=${!ready || sending}><${SendIcon} /></button>`}
        </div>
      </div>
    </form>
  </section>`;
}
