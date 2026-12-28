// What the canvas, the panels and the menus share: names, colors, icons, bot avatars, the delete button and the zoom.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { CopyButton } from "./copy.js";
import { Svg } from "./theme.js";

const STATES = ["succeeded", "running", "queued", "failed"];
export const color = s => `var(--${STATES.includes(s) ? s : "other"})`;
export const seconds = (t, now) => t.started_at ? (((t.ended_at || now) - t.started_at) / 1000).toFixed(1) + " s" : "-";
export const formatTokens = n => n >= 1e6 ? (n / 1e6).toFixed(1).replace(/\.0$/, "") + "M"
  : n >= 1000 ? (n / 1000).toFixed(1).replace(/\.0$/, "") + "k" : String(Math.round(n));
export function formatSize(bytes) {
  if (bytes == null) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}
// What tells one worker from another when comparing: its effort, its time, its calls to the model and its cost. What
// is not known is said, never guessed: effort is "" for the one of the agent itself, and missing in old workers.
export const effortText = t => t.effort || (t.effort === "" ? "default effort" : "effort unknown");
export const callsText = t => t.requests === undefined ? null : `${t.requests} model call${t.requests === 1 ? "" : "s"}`;
export const timeText = (t, now) => seconds(t, now) + (t.waited_ms ? ` (${(t.waited_ms / 1000).toFixed(1)} s waiting for you)` : "");
// The cost: as the agent told it, or with "~" when teia worked it out from the published prices.
export const costText = t => t.cost_usd !== undefined ? "$" + t.cost_usd.toFixed(4)
  : t.cost_estimated !== undefined ? "~$" + t.cost_estimated.toFixed(4) : null;
export const measures = (t, now) => [effortText(t), t.started_at && seconds(t, now), callsText(t), costText(t)].filter(Boolean).join(" · ");
// How a worker is doing, when that is not just its status: it waits for the user, or has gone quiet.
export const notice = t => t.ask ? "needs your answer" : t.quiet ? silent(t) : null;
export const taskColor = t => notice(t) ? "var(--other)" : color(t.status);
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

export const ChatPlusIcon = () => html`<${Svg} name="chat-new" size=${15} />`;

export const SlidersIcon = () => html`<${Svg} name="sliders" size=${15} />`;

export const FolderIcon = () => html`<${Svg} name="project" size=${15} />`;

export const BranchIcon = () => html`<${Svg} name="branch" size=${13} />`;

export const wtLabel = wt => wt.branch || (wt.detached && wt.head ? "@" + wt.head : nameOf(wt.path));
export const wtTitle = wt => [
  wt.path,
  wt.branch ? "branch: " + wt.branch : wt.detached ? "detached" : wt.bare ? "bare" : "",
  wt.head ? "HEAD " + wt.head : "",
  wt.main ? "main" : "",
  wt.locked ? "locked" : "",
  wt.prunable ? "prunable" : "",
].filter(Boolean).join(" · ");

export const CloseIcon = () => html`<${Svg} name="close" size=${15} />`;

export const TrashIcon = () => html`<${Svg} name="trash" size=${14} />`;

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

export const BotIconSvg = ({ id = "spider", size = 16 }) =>
  html`<${Svg} name=${id === "spider" ? "spider" : "bot-" + id} size=${size} />`;

export function BotAvatar({ name, id, color, avatar, avatarUrl }) {
  const hue = botHue(id, name, color);
  const letter = ((name || "").trim().match(/[a-zA-Z0-9]/) || [])[0];
  const mode = avatar || "spider";
  return html`<div class="bot-avatar" aria-hidden="true"
    style=${{ background: `light-dark(hsl(${hue} 60% 88%), hsl(${hue} 55% 22%))`, borderColor: `light-dark(hsl(${hue} 55% 58%), hsl(${hue} 65% 42%))`,
      color: `light-dark(hsl(${hue} 70% 28%), hsl(${hue} 90% 82%))` }}>
    ${mode === "image" && avatarUrl
      ? html`<img class="bot-avatar-img" src=${avatarUrl} alt="" />`
      : mode === "letter" && letter
        ? letter.toUpperCase()
        : html`<${BotIconSvg} id=${mode} size=${16} />`}
  </div>`;
}

export const Icon = ({ label, sign, cls = "", active = false, onClick, children }) => html`<button type="button"
  class=${"icon" + (cls ? " " + cls : "") + (active ? " active" : "")}
  title=${label} aria-label=${label} onClick=${onClick}>${children || sign}</button>`;
export const Dot = ({ activity }) => activity ? html`<i class=${"dot " + activity} title=${ACTIVITY[activity]}></i>` : null;

export const summary = active => active.some(a => a.activity === "waiting") ? "waiting" : active.length ? "busy" : null;

export const ZOOM = { min: 0.15, max: 2 };
export function zoomAt(c, factor, px, py) {
  const z = Math.min(ZOOM.max, Math.max(ZOOM.min, c.z * factor));
  return { x: px - (px - c.x) * z / c.z, y: py - (py - c.y) * z / c.z, z };
}

// A path or command to copy.
export function CopyPath({ path }) {
  return html`<div class="settings-cmd">
    <code title=${path}>${path}</code>
    <${CopyButton} text=${path} cls="settings-copy-btn" />
  </div>`;
}
