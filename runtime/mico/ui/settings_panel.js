// Settings & Preferences side panel: Permissions and local Voice (Whisper) configuration.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";

export const SettingsIcon = () => html`<svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <circle cx="8" cy="8" r="2.25" stroke="currentColor" stroke-width="1.45" />
  <path d="M6.9 1.75h2.2l.3 1.5c.39.11.76.26 1.1.45l1.3-.85 1.35 1.35-.85 1.3c.19.34.34.71.45 1.1l1.5.3v2.2l-1.5.3c-.11.39-.26.76-.45 1.1l.85 1.3-1.35 1.35-1.3-.85c-.34.19-.71.34-1.1.45l-.3 1.5H6.9l-.3-1.5a4.7 4.7 0 0 1-1.1-.45l-1.3.85-1.35-1.35.85-1.3a4.7 4.7 0 0 1-.45-1.1l-1.5-.3V6.9l1.5-.3c.11-.39.26-.76.45-1.1l-.85-1.3L4.2 2.85l1.3.85c.34-.19.71-.34 1.1-.45l.3-1.5Z"
    stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
</svg>`;

const RefreshIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M13.5 8a5.5 5.5 0 1 1-1.45-3.73" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
  <path d="M13.5 2.5v3.2h-3.2" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const LANG_OPTIONS = [
  { value: "auto", label: "Auto-detect" },
  { value: "pt", label: "Portuguese (pt)" },
  { value: "en", label: "English (en)" },
  { value: "es", label: "Spanish (es)" },
];

function formatMB(bytes) {
  if (typeof bytes !== "number" || bytes <= 0) return "";
  if (bytes >= 1048576) {
    const mb = bytes / 1048576;
    return (mb >= 10 ? Math.round(mb) : mb.toFixed(1)) + " MB";
  }
  return Math.max(1, Math.round(bytes / 1024)) + " KB";
}

function baseName(path) {
  if (!path) return "";
  const i = path.lastIndexOf("/");
  return i >= 0 ? path.slice(i + 1) : path;
}

export function SettingsPanel({ onClose, onSaved }) {
  const [data, setData] = useState(null);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [err, setErr] = useState("");
  const [saved, setSaved] = useState(false);

  const [approvalMode, setApprovalMode] = useState("ask");
  const [model, setModel] = useState("");
  const [modelsDir, setModelsDir] = useState("");
  const [lang, setLang] = useState("auto");
  const [threads, setThreads] = useState("8");
  const [vad, setVad] = useState(true);

  const savedTimer = useRef();
  const reqSeq = useRef(0);

  const syncForm = res => {
    const perms = (res && res.permissions) || {};
    setApprovalMode(perms.approval_mode || "ask");
    const voice = (res && res.voice) || {};
    const prefs = voice.prefs || {};
    const status = voice.status || {};
    setModel(prefs.model || "");
    setModelsDir(prefs.models_dir || "");
    setLang(prefs.lang || status.lang || "auto");
    setThreads(prefs.threads != null ? String(prefs.threads) : String(status.threads || 8));
    setVad(prefs.vad !== undefined && prefs.vad !== null ? Boolean(prefs.vad) : true);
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
    return () => clearTimeout(savedTimer.current);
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
        },
        voice: {
          model,
          models_dir: modelsDir.trim(),
          lang: lang || "auto",
          threads: threadsVal,
          vad: Boolean(vad),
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

  const voice = (data && data.voice) || {};
  const status = voice.status || {};
  const models = Array.isArray(voice.models) ? voice.models : [];
  const hasSavedModel = !model || models.some(m => m.path === model);
  const hasLangOpt = !lang || LANG_OPTIONS.some(o => o.value === lang);

  const statusText = loading && !data
    ? "Checking..."
    : status.available
    ? `Ready · ${status.model_name || "local"}`
    : status.reason || "Unavailable";
  const statusCls = "settings-status " + (loading && !data ? "loading" : status.available ? "ok" : "err");

  return html`<aside class="wide settings-panel">
    <h2>
      <span>Settings</span>
      <span class="explorer-head-actions">
        <button type="button" class="icon" title="Refresh" aria-label="Refresh" disabled=${loading} onClick=${load}><${RefreshIcon} /></button>
        <button type="button" class="icon" aria-label="Close" onClick=${onClose}>×</button>
      </span>
    </h2>

    <form class="settings-form" onSubmit=${handleSave}>
      ${err && html`<div class="settings-err">${err}</div>`}

      <div class="settings-section">
        <div class="settings-section-head">
          <h3>Permissions</h3>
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
      </div>

      <div class="settings-section">
        <div class="settings-section-head">
          <h3>Voice (Speech-to-Text)</h3>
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

        ${data && html`<div class="settings-meta">
          <span>Binary: ${status.bin || "not found"}</span>
          <span> · </span>
          <span>VAD: ${status.vad_available ? (status.vad_enabled ? "active" : "disabled") : (status.vad_enabled ? "enabled (no silero model)" : "no silero model")}</span>
          ${!status.ffmpeg && html`<span> · ffmpeg missing (WebM/Ogg decode)</span>`}
        </div>`}
      </div>

      <div class="settings-actions">
        <button type="submit" class="explorer-btn primary" disabled=${saving || (loading && !data)}>
          ${saving ? "Saving..." : "Save"}
        </button>
        ${saved && html`<span class="settings-saved" role="status">Saved</span>`}
      </div>
    </form>
  </aside>`;
}
