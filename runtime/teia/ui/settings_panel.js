// Settings & Preferences side panel: Permissions, Workers, Appearance, Voice, Providers, Agents, Aranha (Native Tools), MCP, Phone access, and Install.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { brokenParts } from "./parts.js";
import { SAFE, Svg, loadTheme, setTheme, themeOf, useTheme } from "./theme.js";
import { REMOTE, api } from "./api.js";
import { CopyPath } from "./canvas.js";
import { InstallPane } from "./installed.js";
import { PhoneIcon, PhonePane } from "./phone.js";
import { AgentIcon, effortOf, providerKey, useAgentModels } from "./picker.js";
import { TOOL_PRESETS, WORKER_LEVELS, sameGroups, forgetToolCosts } from "./chat.js";

export const SettingsIcon = () => html`<${Svg} name="settings" size=${16} />`;

const RefreshIcon = () => html`<${Svg} name="refresh" size=${14} />`;

const ShieldIcon = () => html`<${Svg} name="permissions" size=${16} />`;

const MicIcon = () => html`<${Svg} name="mic" size=${16} />`;

const AppearanceIcon = () => html`<${Svg} name="appearance" size=${16} />`;

const ProvidersIcon = () => html`<${Svg} name="provider" size=${16} />`;

const AgentsIcon = () => html`<${Svg} name="agents" size=${16} />`;

const McpIcon = () => html`<${Svg} name="mcp" size=${16} />`;

const AranhaTabIcon = () => html`<${AgentIcon} agent="aranha" size=${16} />`;

const InstallIcon = () => html`<${Svg} name="app" size=${16} />`;

const WorkersIcon = () => html`<${Svg} name="agent" size=${16} />`;

const STEP_LIMITS = ["20", "40", "100", "200", "0"];
const TABS = [
  { id: "permissions", title: "Permissions", Icon: ShieldIcon },
  { id: "workers", title: "Workers", Icon: WorkersIcon },
  { id: "appearance", title: "Appearance", Icon: AppearanceIcon },
  { id: "voice", name: "Voice", title: "Voice (Speech-to-Text)", Icon: MicIcon },
  { id: "providers", title: "Providers", Icon: ProvidersIcon },
  { id: "agents", title: "Agents", Icon: AgentsIcon },
  { id: "aranha", name: "Aranha", title: "Aranha (Native Tools)", Icon: AranhaTabIcon },
  { id: "mcp", title: "MCP Server", Icon: McpIcon },
  ...(REMOTE ? [] : [{ id: "phone", title: "Phone access", Icon: () => html`<${PhoneIcon} size=${16} />` }]),
  { id: "install", name: "Install", title: "Install as an App", Icon: InstallIcon },
];

const CLOSE_AFTER = [["1", "1 minute"], ["2", "2 minutes (default)"], ["5", "5 minutes"], ["15", "15 minutes"], ["60", "1 hour"], ["0", "Never"]];
const MAX_FINISHED = ["3", "5", "10", "20", "50"];

function WorkersPane({ saved: prefs, onError, onSaved }) {
  const [busy, setBusy] = useState(false);
  if (!prefs) return null;
  // Each choice is stored at once: there is nothing else in this tab to save with it.
  const save = async (key, value) => {
    setBusy(true); onError("");
    try { onSaved(await api("/api/settings", { workers: { [key]: value } })); } catch (e) { onError(e.message); } finally { setBusy(false); }
  };
  const steps = String(prefs.max_steps ?? "");
  const minutes = String(prefs.close_minutes), max = String(prefs.max_finished);
  return html`<div class="settings-form"><div class="settings-section">
    <div class="settings-section-head"><h3>Workers</h3></div>
    <label class="settings-field">
      <span>Permission of the workers</span>
      <select value=${prefs.approval_mode || ""} disabled=${busy} onChange=${e => save("approval_mode", e.currentTarget.value)}>
        <option value="">Same as the conversation (default)</option>
        ${WORKER_LEVELS.filter(o => o.value).map(o => html`<option key=${o.value} value=${o.value}>${o.title}</option>`)}
      </select>
      ${prefs.approval_mode && html`<small class="settings-hint">${WORKER_LEVELS.find(o => o.value === prefs.approval_mode).desc}.</small>`}
      <small class="settings-hint">A level of their own, whatever the conversation that starts them may do. Each conversation can choose another in its options.
        A bot that only orchestrates starts workers that edit. Aranha, Claude Code and Pi ask in the inbox for what is not allowed; the others
        cannot ask in the middle of their work, so you are asked before they start.</small>
    </label>
    <label class="settings-field">
      <span>Step limit of Aranha workers</span>
      <select value=${steps} disabled=${busy} onChange=${e => save("max_steps", e.currentTarget.value === "" ? null : +e.currentTarget.value)}>
        <option value="">Same as Permissions (default)</option>
        ${steps !== "" && !STEP_LIMITS.includes(steps) && html`<option key=${steps} value=${steps}>${steps} (saved)</option>`}
        ${STEP_LIMITS.map(v => html`<option key=${v} value=${v}>${v === "0" ? "No limit" : v}</option>`)}
      </select>
      <small class="settings-hint">At the limit the worker waits and asks in the inbox whether to go on from where it is.</small>
    </label>
    <label class="settings-field">
      <span>Close a finished worker after</span>
      <select value=${minutes} disabled=${busy} onChange=${e => save("close_minutes", +e.currentTarget.value)}>
        ${!CLOSE_AFTER.some(([v]) => v === minutes) && html`<option key=${minutes} value=${minutes}>${minutes} minutes (saved)</option>`}
        ${CLOSE_AFTER.map(([v, name]) => html`<option key=${v} value=${v}>${name}</option>`)}
      </select>
      <small class="settings-hint">For those that ended well or were cancelled. One that failed waits for you, and while you have one open its time does not count.</small>
    </label>
    <label class="settings-field">
      <span>Finished workers on the canvas, per conversation</span>
      <select value=${max} disabled=${busy} onChange=${e => save("max_finished", +e.currentTarget.value)}>
        ${!MAX_FINISHED.includes(max) && html`<option key=${max} value=${max}>${max} (saved)</option>`}
        ${MAX_FINISHED.map(v => html`<option key=${v} value=${v}>${v === "10" ? "10 (default)" : v}</option>`)}
      </select>
      <small class="settings-hint">Past this the oldest close first, failed ones included. Those still working never close, nor do those you brought back.</small>
    </label>
    <p class="settings-hint">Closing only hides a worker: "closed" on its conversation or project lists them.</p>
  </div></div>`;
}

const MANY = 30; // more models than this are searched, not listed

// The effort saved for an agent and for some of its models. Each choice is stored at once.
function EffortFields({ agent, installed, efforts: told, saved, onError, onSaved }) {
  const [busy, setBusy] = useState(false);
  // Some agents only tell the levels of their models when these are listed.
  const { entry } = useAgentModels(installed && Object.keys(told).length === 1 ? agent : "");
  const efforts = entry && entry.efforts || told;
  const own = saved || {}, models = own.models || {};
  const save = async next => {
    setBusy(true); onError("");
    try { onSaved(await api("/api/settings", { efforts: { [agent]: next } })); } catch (e) { onError(e.message); } finally { setBusy(false); }
  };
  const setModel = (id, level) => save({ ...own, models: { ...models, [id]: level || null } });
  const all = [...new Set([...effortOf(efforts, "").levels, ...Object.values(efforts).flatMap(e => e.levels || [])])];
  const known = Object.keys(efforts).filter(id => !id.endsWith("*") && !efforts[id].id && (efforts[id].levels || []).length);
  // A provider stands for all its models.
  const levelsOf = id => !id.endsWith("/*") || efforts[id] ? effortOf(efforts, id).levels
    : [...new Set(known.filter(m => providerKey(m) === id).flatMap(m => efforts[m].levels))];
  const nameOf = id => id.endsWith("/*") ? id.slice(0, -2) + " (all models)" : id;
  const options = (levels, value) => [...levels, ...(value && !levels.includes(value) ? [value] : [])].map(l => html`<option key=${l} value=${l}>${l}</option>`);
  const providers = [...new Set([...Object.keys(efforts).filter(id => id.endsWith("/*")), ...known.map(providerKey).filter(Boolean)])];
  const free = [...providers.sort(), ...known.sort()].filter(id => !models[id]);
  const add = id => {
    if (!free.includes(id)) return false;
    const levels = levelsOf(id), usual = effortOf(efforts, id).usual;
    setModel(id, own.default && levels.includes(own.default) ? own.default : usual || levels[0]);
    return true;
  };
  const label = id => id.endsWith("/*") ? nameOf(id) : id + (efforts[id].default ? ` (default: ${efforts[id].default})` : "");
  return html`<div class="effort-fields">
    <label><span>Effort</span>
      <select value=${own.default || ""} disabled=${busy} onChange=${e => save({ ...own, default: e.currentTarget.value || null })}>
        <option value="">Leave to ${agent}</option>
        ${options(all, own.default)}
      </select>
    </label>
    ${Object.keys(models).sort().map(id => html`<label key=${id}><span title=${id}>${nameOf(id)}</span>
      <select value=${models[id]} disabled=${busy} onChange=${e => setModel(id, e.currentTarget.value)}>
        <option value="">Same as the agent</option>
        ${options(levelsOf(id), models[id])}
      </select>
    </label>`)}
    ${free.length > MANY ? html`<input class="effort-add" list=${"effort-models-" + agent} placeholder="Set for one model or provider..." disabled=${busy}
        aria-label=${"Set the effort of one model of " + agent} onChange=${e => { if (add(e.currentTarget.value.trim())) e.currentTarget.value = ""; }} />
      <datalist id=${"effort-models-" + agent}>${free.map(id => html`<option key=${id} value=${id}>${label(id)}</option>`)}</datalist>`
    : free.length > 0 && html`<select class="effort-add" aria-label=${"Set the effort of one model of " + agent} value="" disabled=${busy}
      onChange=${e => { const id = e.currentTarget.value; e.currentTarget.value = ""; add(id); }}>
      <option value="">Set for one model...</option>
      ${free.map(id => html`<option key=${id} value=${id}>${label(id)}</option>`)}
    </select>`}
  </div>`;
}

// A small drawing of the page in the colors of a theme.
const ThemePreview = ({ colors: c }) => html`<span class="theme-preview" style=${{ background: c.bg, borderColor: c.line }} aria-hidden="true">
  <span style=${{ background: c.card, borderColor: c.line }}>
    <i style=${{ background: c.fg, width: "70%" }}></i>
    <i style=${{ background: c.dim, width: "45%" }}></i>
  </span>
  <span class="theme-dots">${["accent", "ok", "warn", "err", "alt"].map(k => html`<i key=${k} style=${{ background: c[k] }}></i>`)}</span>
</span>`;

const THEME_EXAMPLE = `{
  "name": "My theme",
  "scheme": "dark",
  "colors": { "bg": "#101418", "card": "#1a2027", "accent": "#ffb347" }
}`;

function AppearancePane({ onError }) {
  const { dir, scene, active, scenes } = useTheme(), [busy, setBusy] = useState(false), [asking, setAsking] = useState(null);
  useEffect(() => { loadTheme(); }, []); // one may have been added meanwhile
  const pick = async id => {
    setBusy(true); setAsking(null); onError("");
    try { await setTheme(id); } catch (e) { onError(e.message); } finally { setBusy(false); }
  };
  const here = scenes.find(s => s.id === scene);
  return html`<div class="settings-form">
    ${SAFE && html`<p class="settings-hint">This is the safe page: it keeps the original look. Your choice is for the normal page.</p>`}
    <section class="settings-section">
      <div class="settings-section-head">
        <h3>Scene</h3>
        <span class="settings-count">${scenes.length} installed</span>
      </div>
      <small class="settings-hint">What the canvas looks like: how bots, projects and threads are drawn.</small>
      <div class="theme-list" role="radiogroup" aria-label="Scene">
        ${scenes.map(s => html`<div key=${s.id}>
          <button type="button" role="radio" aria-checked=${s.id === scene} disabled=${busy} class=${"theme-opt scene-opt" + (s.id === scene ? " active" : "")}
            onClick=${() => { if (s.id !== scene) s.code ? setAsking(s.id) : pick(themeOf(s)); }}>
            <span class="theme-name">${s.name}</span>
            <span class="settings-count">${s.themes.length} ${s.themes.length === 1 ? "theme" : "themes"}</span>
          </button>
          ${asking === s.id && html`<div class="theme-warn">
            <span>This scene has code. It can do everything this page can: read conversations, start agents and approve edits.</span>
            <button type="button" class="explorer-btn primary" disabled=${busy} onClick=${() => pick(themeOf(s))}>Use it</button>
            <button type="button" class="explorer-btn" onClick=${() => setAsking(null)}>Cancel</button>
          </div>`}
          ${s.id === scene && brokenParts().map(({ name, error }) => html`<div key=${name} class="settings-err">${error.url.replace(/^.*themes\//, "")}: ${error.message}</div>`)}
        </div>`)}
      </div>
      ${dir && html`<details class="settings-help">
        <summary>Add a scene</summary>
        <p>Put its folder here. It is a folder with a <code>theme.json</code> and the files that draw:</p>
        <${CopyPath} path=${dir + "/"} />
        <p>Then press Refresh at the top of this panel. What it does not draw stays as in Teia.</p>
      </details>`}
    </section>

    ${here && html`<section class="settings-section">
      <div class="settings-section-head">
        <h3>Themes of ${here.name}</h3>
        <span class="settings-count">${here.themes.length} installed</span>
      </div>
      <small class="settings-hint">The colors and fonts of the whole page. Each scene has its own, and remembers the last one you used.</small>
      <div class="theme-grid" role="radiogroup" aria-label="Theme">
        ${here.themes.map(t => html`<button key=${t.id} type="button" role="radio" aria-checked=${t.id === active} disabled=${busy}
          class=${"theme-opt theme-tile" + (t.id === active ? " active" : "")} onClick=${() => pick(t.id)}>
          <${ThemePreview} colors=${t.colors} />
          <span class="theme-name">${t.name}</span>
        </button>`)}
      </div>
      ${here.themes.flatMap(t => t.problems.map(p => html`<div key=${t.id + p} class="settings-err">${t.name}: ${p}</div>`))}
      ${dir && html`<details class="settings-help">
        <summary>Add a theme to ${here.name}</summary>
        <p>Save a file such as <code>my-theme.json</code> here:</p>
        <${CopyPath} path=${`${dir}/${here.id}/colors/`} />
        <pre>${THEME_EXAMPLE}</pre>
        <p>Then press Refresh at the top of this panel. Colors you leave out come from ${here.name}.</p>
      </details>`}
    </section>`}
  </div>`;
}

const TOOL_FILTERS = [
  { id: "all", label: "All" },
  { id: "read", label: "Read" },
  { id: "write", label: "Write" },
  { id: "orchestrate", label: "Orchestrate" },
];

const LANG_OPTIONS = [
  { value: "auto", label: "Auto-detect" },
  { value: "pt", label: "Portuguese (pt)" },
  { value: "en", label: "English (en)" },
  { value: "es", label: "Spanish (es)" },
];

// The presets a default can be; Auto and All are stored as words, the others as their groups.
const DEFAULT_CHOICES = ["auto", "all", "basic", "coder", "orchestrator", "readonly", "dispatch"]
  .map(id => TOOL_PRESETS.find(p => p.id === id));
const presetValue = p => p.id === "auto" || p.id === "all" ? p.id : p.groups;
function defaultChoice(saved) {
  if (!Array.isArray(saved)) return saved || "auto";
  const preset = DEFAULT_CHOICES.find(p => Array.isArray(presetValue(p)) && sameGroups(p.groups, saved));
  return preset ? preset.id : "custom";
}

function formatMB(bytes) {
  if (typeof bytes !== "number" || bytes <= 0) return "";
  if (bytes >= 1048576) {
    const mb = bytes / 1048576;
    return (mb >= 10 ? Math.round(mb) : mb.toFixed(1)) + " MB";
  }
  return Math.max(1, Math.round(bytes / 1024)) + " KB";
}

function serverText(status) {
  const server = status.server || {};
  if (!status.server_found) return "whisper-server not found";
  if (server.state === "ready") return "ready on " + server.gpu;
  if (server.state === "failed") return "off (" + server.error + ")";
  return server.state === "loading" ? "loading..." : "off";
}

function baseName(path) {
  if (!path) return "";
  const i = path.lastIndexOf("/");
  return i >= 0 ? path.slice(i + 1) : path;
}

export function SettingsPanel({ onClose, onSaved }) {
  const [tab, setTab] = useState("permissions");
  const [data, setData] = useState(null);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [err, setErr] = useState("");
  const [saved, setSaved] = useState(false);

  const [approvalMode, setApprovalMode] = useState("ask");
  const [maxSteps, setMaxSteps] = useState("40");
  const [model, setModel] = useState("");
  const [modelsDir, setModelsDir] = useState("");
  const [lang, setLang] = useState("auto");
  const [threads, setThreads] = useState("8");
  const [vad, setVad] = useState(true);
  const [warm, setWarm] = useState(false);
  const [terms, setTerms] = useState("");
  const [toolFilter, setToolFilter] = useState("all");
  const [toolDefault, setToolDefault] = useState("auto");
  const [copied, setCopied] = useState(false);

  const savedTimer = useRef();
  const copyTimer = useRef();
  const reqSeq = useRef(0);

  const syncForm = res => {
    const perms = (res && res.permissions) || {};
    setApprovalMode(perms.approval_mode || "ask");
    setMaxSteps(String(perms.max_steps ?? 40));
    const voice = (res && res.voice) || {};
    const prefs = voice.prefs || {};
    const status = voice.status || {};
    setModel(prefs.model || "");
    setModelsDir(prefs.models_dir || "");
    setLang(prefs.lang || status.lang || "auto");
    setThreads(prefs.threads != null ? String(prefs.threads) : String(status.threads || 8));
    setVad(prefs.vad !== undefined && prefs.vad !== null ? Boolean(prefs.vad) : true);
    setWarm(Boolean(prefs.warm));
    setTerms(prefs.terms || "");
    setToolDefault(defaultChoice(res && res.agent && res.agent.tool_groups));
  };

  const load = async () => {
    const seq = ++reqSeq.current;
    setLoading(true);
    setErr("");
    try {
      const res = await api("/api/settings");
      if (reqSeq.current !== seq) return;
      setData(res);
      syncForm(res);
    } catch (e) {
      if (reqSeq.current === seq) setErr(e.message || "Failed to load settings");
    } finally {
      if (reqSeq.current === seq) setLoading(false);
    }
  };

  useEffect(() => {
    load();
    return () => {
      clearTimeout(savedTimer.current);
      clearTimeout(copyTimer.current);
    };
  }, []);

  const clearSaved = () => {
    clearTimeout(savedTimer.current);
    if (saved) setSaved(false);
  };

  const handleSave = async e => {
    e.preventDefault();
    if (saving) return;
    setErr("");
    clearTimeout(savedTimer.current);
    setSaved(false);

    const rawThreads = threads.trim();
    let threadsVal = null;
    if (rawThreads !== "") {
      const n = Number(rawThreads);
      if (!Number.isInteger(n) || n < 1 || n > 64) {
        setErr("Threads must be a whole number between 1 and 64");
        return;
      }
      threadsVal = n;
    }

    setSaving(true);
    try {
      const res = await api("/api/settings", {
        permissions: {
          approval_mode: approvalMode || "ask",
          max_steps: Number(maxSteps),
        },
        voice: {
          model,
          models_dir: modelsDir.trim(),
          lang: lang || "auto",
          threads: threadsVal,
          vad: Boolean(vad),
          warm: Boolean(warm),
          terms: terms.trim(),
        },
      });
      setData(res);
      syncForm(res);
      setSaved(true);
      savedTimer.current = setTimeout(() => setSaved(false), 2500);
      if (onSaved) onSaved();
    } catch (e2) {
      setErr(e2.message || "Failed to save settings");
    } finally {
      setSaving(false);
    }
  };

  // Its own request: it must not send what the other tabs show, nor reset their edits.
  const saveToolDefault = async e => {
    e.preventDefault();
    if (saving) return;
    setErr("");
    clearTimeout(savedTimer.current);
    setSaved(false);
    const preset = DEFAULT_CHOICES.find(p => p.id === toolDefault);
    setSaving(true);
    try {
      const res = await api("/api/settings", {
        agent: { tool_groups: preset ? presetValue(preset) : data.agent.tool_groups },
      });
      forgetToolCosts();
      setData(res);
      setToolDefault(defaultChoice(res.agent.tool_groups));
      setSaved(true);
      savedTimer.current = setTimeout(() => setSaved(false), 2500);
      if (onSaved) onSaved();
    } catch (e2) {
      setErr(e2.message || "Failed to save settings");
    } finally {
      setSaving(false);
    }
  };

  const settings = data || {};
  const savedDefault = settings.agent && settings.agent.tool_groups;
  const voice = settings.voice || {};
  const status = voice.status || {};
  const models = Array.isArray(voice.models) ? voice.models : [];
  const providers = Array.isArray(settings.providers) ? settings.providers : [];
  const agents = Array.isArray(settings.agents) ? settings.agents : [];
  const nativeTools = Array.isArray(settings.native_tools) ? settings.native_tools : [];
  const filteredTools = toolFilter === "all"
    ? nativeTools
    : nativeTools.filter(t => t.access === toolFilter);
  const mcp = settings.mcp || {};
  const mcpDefaultGroups = Array.isArray(mcp.default_groups) ? mcp.default_groups : [];
  const mcpGroups = Array.isArray(mcp.groups) ? mcp.groups : [];
  const mcpCmd = `${mcp.command || "teia"} mcp${mcpDefaultGroups.length ? " --groups " + mcpDefaultGroups.join(",") : ""}`;

  const copyMcpCommand = async () => {
    try {
      await navigator.clipboard.writeText(mcpCmd);
      clearTimeout(copyTimer.current);
      setCopied(true);
      copyTimer.current = setTimeout(() => setCopied(false), 1800);
    } catch {}
  };
  const hasSavedModel = !model || models.some(m => m.path === model);
  const hasLangOpt = !lang || LANG_OPTIONS.some(o => o.value === lang);

  const statusText = loading && !data
    ? "Checking..."
    : status.available
    ? `Ready · ${status.model_name || "local"}`
    : status.reason || "Unavailable";
  const statusCls = "settings-status " + (loading && !data ? "loading" : status.available ? "ok" : "err");

  const activeTab = TABS.find(t => t.id === tab) || TABS[0];

  return html`<aside class="wide settings-panel">
    <h2>
      <span>Settings</span>
      <span class="explorer-head-actions">
        <button type="button" class="icon" title="Refresh" aria-label="Refresh" disabled=${loading} onClick=${() => { load(); if (tab === "appearance") loadTheme(); }}><${RefreshIcon} /></button>
        <button type="button" class="icon" aria-label="Close" onClick=${onClose}>×</button>
      </span>
    </h2>

    ${err && html`<div class="settings-err">${err}</div>`}

    <div class="settings-body">
    <div class="settings-nav" role="tablist" aria-orientation="vertical" aria-label="Settings categories">
      ${TABS.map(t => html`<button key=${t.id} type="button" role="tab"
        aria-selected=${tab === t.id}
        aria-label=${t.title}
        title=${t.title}
        class=${tab === t.id ? "settings-tab active" : "settings-tab"}
        onClick=${() => { setTab(t.id); setErr(""); }}>
        <${t.Icon} />
        <span>${t.name || t.title}</span>
      </button>`)}
    </div>

    <div key=${tab} class="settings-pane" role="tabpanel" aria-label=${activeTab.title}>
      ${tab === "permissions" && html`<form class="settings-form" onSubmit=${handleSave}>
        <div class="settings-section">
          <div class="settings-section-head">
            <h3>${activeTab.title}</h3>
          </div>

          <label class="settings-field">
            <span>Default approval level</span>
            <select value=${approvalMode} disabled=${loading && !data}
              onChange=${e => { clearSaved(); setApprovalMode(e.currentTarget.value); }}>
              <option value="ask">Ask every time (safest)</option>
              <option value="edits">Auto-approve file edits</option>
              <option value="commands">Auto-approve edits & commands</option>
              <option value="full">Full auto (edits, commands & reads)</option>
            </select>
            <small class="settings-hint">Bot memory, skills, and self-made tools always require explicit approval.</small>
          </label>

          <label class="settings-field">
            <span>Step limit per turn</span>
            <select value=${maxSteps} disabled=${loading && !data}
              onChange=${e => { clearSaved(); setMaxSteps(e.currentTarget.value); }}>
              ${!STEP_LIMITS.includes(maxSteps) && html`<option key=${maxSteps} value=${maxSteps}>${maxSteps} (saved)</option>`}
              ${STEP_LIMITS.map(v => html`<option key=${v} value=${v}>${v === "0" ? "No limit" : v === "40" ? "40 (default)" : v}</option>`)}
            </select>
            <small class="settings-hint">A step is one model response, which may call several tools. The agent asks before going on past the limit.</small>
          </label>
        </div>

        <div class="settings-actions">
          <button type="submit" class="explorer-btn primary" disabled=${saving || (loading && !data)}>
            ${saving ? "Saving..." : "Save"}
          </button>
          ${saved && html`<span class="settings-saved" role="status">Saved</span>`}
        </div>
      </form>`}

      ${tab === "workers" && html`<${WorkersPane} saved=${settings.workers} onError=${setErr}
        onSaved=${res => { setData(res); if (onSaved) onSaved(); }} />`}

      ${tab === "appearance" && html`<${AppearancePane} onError=${setErr} />`}

      ${tab === "phone" && html`<${PhonePane} onError=${setErr} />`}

      ${tab === "install" && html`<${InstallPane} onError=${setErr} />`}

      ${tab === "voice" && html`<form class="settings-form" onSubmit=${handleSave}>
        <div class="settings-section">
          <div class="settings-section-head">
            <h3>${activeTab.title}</h3>
            <span class=${statusCls} title=${status.model || status.reason || ""}>
              <span class="settings-status-dot" aria-hidden="true" />
              <span>${statusText}</span>
            </span>
          </div>

          <label class="settings-field">
            <span>Model</span>
            <select value=${model} disabled=${loading && !data} onChange=${e => { clearSaved(); setModel(e.currentTarget.value); }}>
              <option value="">Auto (recommended)</option>
              ${models.map(m => {
                const sz = formatMB(m.size);
                return html`<option key=${m.path} value=${m.path}>${m.name}${sz ? ` (${sz})` : ""}</option>`;
              })}
              ${!hasSavedModel && html`<option key=${model} value=${model}>${baseName(model)} (saved)</option>`}
            </select>
            ${models.length === 0 && !loading && html`<small class="settings-hint">No ggml-*.bin models found in default directories.</small>`}
          </label>

          <label class="settings-field">
            <span>Models directory</span>
            <input type="text" value=${modelsDir} placeholder="~/Sources/whisper.cpp/models"
              disabled=${loading && !data}
              onInput=${e => { clearSaved(); setModelsDir(e.currentTarget.value); }} />
            <small class="settings-hint">Optional folder scanned first for ggml-*.bin and Silero VAD models.</small>
          </label>

          <div class="settings-row">
            <label class="settings-field">
              <span>Language</span>
              <select value=${lang} disabled=${loading && !data} onChange=${e => { clearSaved(); setLang(e.currentTarget.value); }}>
                ${LANG_OPTIONS.map(o => html`<option key=${o.value} value=${o.value}>${o.label}</option>`)}
                ${!hasLangOpt && html`<option key=${lang} value=${lang}>${lang}</option>`}
              </select>
            </label>

            <label class="settings-field">
              <span>Threads</span>
              <input type="number" min="1" max="64" step="1" value=${threads} placeholder="8"
                disabled=${loading && !data}
                onInput=${e => { clearSaved(); setThreads(e.currentTarget.value); }} />
            </label>
          </div>

          <label class="settings-check">
            <input type="checkbox" checked=${vad} disabled=${loading && !data}
              onChange=${e => { clearSaved(); setVad(e.currentTarget.checked); }} />
            <span>Skip silence (Silero VAD)</span>
          </label>

          <label class="settings-check">
            <input type="checkbox" checked=${warm} disabled=${loading && !data}
              onChange=${e => { clearSaved(); setWarm(e.currentTarget.checked); }} />
            <span>Keep the model loaded and show the text while I speak</span>
          </label>
          <small class="settings-hint">Needs whisper-server built for the GPU, and holds the size of the model in memory while teia runs.
            Without them each recording is transcribed at the end.</small>

          <label class="settings-field">
            <span>Names and terms</span>
            <input type="text" value=${terms} maxlength="400" placeholder="worktree, Aranha, LuaJIT"
              disabled=${loading && !data}
              onInput=${e => { clearSaved(); setTerms(e.currentTarget.value); }} />
            <small class="settings-hint">Separated by commas. Projects, bots and names from the conversation are added on their own.</small>
          </label>

          ${data && html`<div class="settings-meta">
            <span>Binary: ${status.bin || "not found"}</span>
            <span> · </span>
            <span>VAD: ${status.vad_available ? (status.vad_enabled ? "active" : "disabled") : (status.vad_enabled ? "enabled (no silero model)" : "no silero model")}</span>
            ${status.warm && html`<span> · Loaded model: ${serverText(status)}</span>`}
            ${!status.ffmpeg && html`<span> · ffmpeg missing (WebM/Ogg decode)</span>`}
          </div>`}
        </div>

        <div class="settings-actions">
          <button type="submit" class="explorer-btn primary" disabled=${saving || (loading && !data)}>
            ${saving ? "Saving..." : "Save"}
          </button>
          ${saved && html`<span class="settings-saved" role="status">Saved</span>`}
        </div>
      </form>`}

      ${tab === "providers" && html`<div class="settings-section settings-section-list">
        <div class="settings-section-head">
          <h3>${activeTab.title}</h3>
          <span class="settings-summary-pill" title=${settings.default_model || "No default model configured"}>
            <span class="settings-summary-label">Default</span>
            <code>${settings.default_model || "none"}</code>
          </span>
        </div>

        ${loading && !data
          ? html`<div class="settings-empty">Loading providers...</div>`
          : providers.length === 0
          ? html`<div class="settings-empty">No providers configured.</div>`
          : html`<div class="settings-list">
            ${providers.map(p => html`<div key=${p.name} class="settings-item">
              <div class="settings-item-head">
                <b>${p.name}</b>
                <span class=${p.ready ? "settings-pill ok" : "settings-pill warn"}>
                  ${p.ready ? "ready" : (p.key_env ? `needs ${p.key_env}` : "needs key")}
                </span>
                ${p.model && html`<code class="settings-item-model" title=${p.model}>${p.model}</code>`}
              </div>
              ${p.base_url && html`<div class="settings-item-url" title=${p.base_url}>${p.base_url}</div>`}
              ${p.description && html`<div class="settings-item-desc">${p.description}</div>`}
            </div>`)}
          </div>`}

        <small class="settings-hint settings-footer-hint">Configure providers in ~/.config/teia/config.lua and API keys in ~/.config/teia/secrets.env.</small>
      </div>`}

      ${tab === "agents" && html`<div class="settings-section settings-section-list">
        <div class="settings-section-head">
          <h3>${activeTab.title}</h3>
          ${data && html`<span class="settings-count">${agents.filter(a => a.installed).length}/${agents.length} installed</span>`}
        </div>

        ${loading && !data
          ? html`<div class="settings-empty">Loading agents...</div>`
          : agents.length === 0
          ? html`<div class="settings-empty">No agents registered.</div>`
          : html`<div class="settings-list">
            ${agents.map(a => html`<div key=${a.name} class="settings-item">
              <div class="settings-item-head">
                <b>${a.name}</b>
                <span class=${a.acp ? "acp-tag" : "cli-tag"}>${a.acp ? "ACP" : "CLI"}</span>
                <span class=${a.installed ? "settings-pill ok" : "settings-pill muted"}>
                  ${a.installed ? "installed" : "not found"}
                </span>
                ${a.default_model && html`<code class="settings-item-model" title=${a.default_model}>${a.default_model}</code>`}
              </div>
              ${a.description && html`<div class="settings-item-desc">${a.description}</div>`}
              ${a.efforts && html`<${EffortFields} agent=${a.name} installed=${a.installed} efforts=${a.efforts} saved=${(settings.efforts || {})[a.name]} onError=${setErr}
                onSaved=${res => { setData(res); if (onSaved) onSaved(); }} />`}
            </div>`)}
          </div>`}

        <small class="settings-hint">The effort counts for new turns and for workers. A conversation can choose its own beside the model.</small>
        <small class="settings-hint settings-footer-hint">Custom agents live in ~/.config/teia/agents/*.lua.</small>
      </div>`}

      ${tab === "aranha" && html`<div class="settings-section settings-section-list">
        <div class="settings-section-head">
          <h3>${activeTab.title}</h3>
          ${data && html`<span class="settings-count">${filteredTools.length}${toolFilter !== "all" ? `/${nativeTools.length}` : ""} tools</span>`}
        </div>

        <form class="settings-form settings-default" onSubmit=${saveToolDefault}>
          <label class="settings-field">
            <span>Default tools</span>
            <select value=${toolDefault} disabled=${!data}
              onChange=${e => { clearSaved(); setToolDefault(e.currentTarget.value); }}>
              ${DEFAULT_CHOICES.map(p => html`<option key=${p.id} value=${p.id}>
                ${p.id === "auto" ? "Auto (recommended: fewer tools when the context is small)" : p.label}
              </option>`)}
              ${defaultChoice(savedDefault) === "custom" && html`<option key="custom" value="custom">${savedDefault.join(", ")} (saved)</option>`}
            </select>
            <small class="settings-hint">For conversations that leave Tools on Auto.</small>
          </label>
          <div class="settings-actions">
            <button type="submit" class="explorer-btn primary" disabled=${saving || !data}>${saving ? "Saving..." : "Save"}</button>
            ${saved && html`<span class="settings-saved" role="status">Saved</span>`}
          </div>
        </form>

        <div class="settings-filters" role="group" aria-label="Filter tools by access">
          ${TOOL_FILTERS.map(f => html`<button key=${f.id} type="button"
            class=${"settings-filter" + (toolFilter === f.id ? " active" : "")}
            aria-pressed=${toolFilter === f.id}
            onClick=${() => setToolFilter(f.id)}>${f.label}</button>`)}
          ${nativeTools.some(t => t.access === "user") && html`<button type="button"
            class=${"settings-filter" + (toolFilter === "user" ? " active" : "")}
            aria-pressed=${toolFilter === "user"}
            onClick=${() => setToolFilter("user")}>User</button>`}
        </div>

        ${loading && !data
          ? html`<div class="settings-empty">Loading native tools...</div>`
          : filteredTools.length === 0
          ? html`<div class="settings-empty">No tools match this filter.</div>`
          : html`<div class="settings-list">
            ${filteredTools.map(t => html`<div key=${t.name} class="settings-item">
              <div class="settings-item-head">
                <b>${t.name}</b>
                <span class=${"settings-pill " + (t.access || "read")}>${t.access || "read"}</span>
                ${t.bot_only && html`<span class="settings-pill muted">bot</span>`}
                ${(t.groups || []).filter(g => g !== "bot").map(g => html`<span key=${g} class="settings-pill muted" title="Tool group">${g}</span>`)}
              </div>
              ${t.description && html`<div class="settings-item-desc single" title=${t.description}>${t.description}</div>`}
            </div>`)}
          </div>`}
      </div>`}

      ${tab === "mcp" && html`<div class="settings-section settings-section-list">
        <div class="settings-section-head">
          <h3>${activeTab.title}</h3>
          <span class="settings-pill orchestrate">${mcp.transport || "stdio"}</span>
        </div>

        <div class="settings-cmd">
          <code title=${mcpCmd}>${mcpCmd}</code>
          <button type="button" class="settings-copy-btn" onClick=${copyMcpCommand}>${copied ? "Copied" : "Copy"}</button>
        </div>

        ${mcpDefaultGroups.length > 0 && html`<div class="settings-mcp-defaults">
          <span class="settings-mcp-label">Default groups:</span>
          ${mcpDefaultGroups.map(g => html`<span key=${g} class="settings-pill ok">${g}</span>`)}
        </div>`}

        ${loading && !data
          ? html`<div class="settings-empty">Loading MCP configuration...</div>`
          : mcpGroups.length === 0
          ? html`<div class="settings-empty">No MCP tool groups registered.</div>`
          : html`<div class="settings-list">
            ${mcpGroups.map(g => {
              const gtools = Array.isArray(g.tools) ? g.tools : [];
              return html`<div key=${g.name} class="settings-item">
                <div class="settings-item-head">
                  <b>${g.name}</b>
                  <span class=${g.enabled ? "settings-pill ok" : "settings-pill muted"}>
                    ${g.enabled ? "enabled" : "optional"}
                  </span>
                  <span class="settings-count settings-item-count">${gtools.length} ${gtools.length === 1 ? "tool" : "tools"}</span>
                </div>
                ${gtools.length > 0
                  ? html`<div class="settings-tool-chips">
                    ${gtools.map(tn => html`<code key=${tn} class="settings-tool-chip">${tn}</code>`)}
                  </div>`
                  : html`<div class="settings-item-desc single">No custom user tools loaded.</div>`}
              </div>`;
            })}
          </div>`}
      </div>`}
    </div>
    </div>
  </aside>`;
}
