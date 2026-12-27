// Voice tab of Settings: how speech becomes text.
import { html } from "./vendor/preact.js";
import { SaveForm } from "./settings_fields.js";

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

function toThreads(text) {
  if (text.trim() === "") return null;
  const n = Number(text);
  if (!Number.isInteger(n) || n < 1 || n > 64) throw new Error("Threads must be a whole number between 1 and 64");
  return n;
}

export function VoicePane({ title, data, draft, onDraft, onError, onSaved }) {
  const voice = (data && data.voice) || {}, prefs = voice.prefs || {}, status = voice.status || {};
  const models = Array.isArray(voice.models) ? voice.models : [];
  const { model, modelsDir, lang, threads, vad, warm, terms } = {
    model: prefs.model || "",
    modelsDir: prefs.models_dir || "",
    lang: prefs.lang || status.lang || "auto",
    threads: String(prefs.threads ?? status.threads ?? 8),
    vad: prefs.vad ?? true,
    warm: Boolean(prefs.warm),
    terms: prefs.terms || "",
    ...draft,
  };
  const edit = change => onDraft({ ...draft, ...change });
  const toPatch = () => ({ voice: { model, models_dir: modelsDir.trim(), lang, threads: toThreads(threads), vad, warm, terms: terms.trim() } });
  const hasSavedModel = !model || models.some(m => m.path === model);
  const hasLangOpt = !lang || LANG_OPTIONS.some(o => o.value === lang);
  const statusText = !data ? "Checking..." : status.available ? `Ready · ${status.model_name || "local"}` : status.reason || "Unavailable";
  const statusCls = "settings-status " + (!data ? "loading" : status.available ? "ok" : "err");
  return html`<${SaveForm} ...${{ draft, onDraft, toPatch, onError, onSaved }} disabled=${!data}>
    <div class="settings-section">
      <div class="settings-section-head">
        <h3>${title}</h3>
        <span class=${statusCls} title=${status.model || status.reason || ""}>
          <span class="settings-status-dot" aria-hidden="true" />
          <span>${statusText}</span>
        </span>
      </div>

      <label class="settings-field">
        <span>Model</span>
        <select value=${model} disabled=${!data} onChange=${e => edit({ model: e.currentTarget.value })}>
          <option value="">Auto (recommended)</option>
          ${models.map(m => {
            const sz = formatMB(m.size);
            return html`<option key=${m.path} value=${m.path}>${m.name}${sz ? ` (${sz})` : ""}</option>`;
          })}
          ${!hasSavedModel && html`<option key=${model} value=${model}>${baseName(model)} (saved)</option>`}
        </select>
        ${models.length === 0 && html`<small class="settings-hint">No ggml-*.bin models found in default directories.</small>`}
      </label>

      <label class="settings-field">
        <span>Models directory</span>
        <input type="text" value=${modelsDir} placeholder="~/Sources/whisper.cpp/models"
          disabled=${!data}
          onInput=${e => edit({ modelsDir: e.currentTarget.value })} />
        <small class="settings-hint">Optional folder scanned first for ggml-*.bin and Silero VAD models.</small>
      </label>

      <div class="settings-row">
        <label class="settings-field">
          <span>Language</span>
          <select value=${lang} disabled=${!data} onChange=${e => edit({ lang: e.currentTarget.value })}>
            ${LANG_OPTIONS.map(o => html`<option key=${o.value} value=${o.value}>${o.label}</option>`)}
            ${!hasLangOpt && html`<option key=${lang} value=${lang}>${lang}</option>`}
          </select>
        </label>

        <label class="settings-field">
          <span>Threads</span>
          <input type="number" min="1" max="64" step="1" value=${threads} placeholder="8"
            disabled=${!data}
            onInput=${e => edit({ threads: e.currentTarget.value })} />
        </label>
      </div>

      <label class="settings-check">
        <input type="checkbox" checked=${vad} disabled=${!data}
          onChange=${e => edit({ vad: e.currentTarget.checked })} />
        <span>Skip silence (Silero VAD)</span>
      </label>

      <label class="settings-check">
        <input type="checkbox" checked=${warm} disabled=${!data}
          onChange=${e => edit({ warm: e.currentTarget.checked })} />
        <span>Keep the model loaded and show the text while I speak</span>
      </label>
      <small class="settings-hint">Needs whisper-server built for the GPU, and holds the size of the model in memory while teia runs.
        Without them each recording is transcribed at the end.</small>

      <label class="settings-field">
        <span>Names and terms</span>
        <input type="text" value=${terms} maxlength="400" placeholder="worktree, Aranha, LuaJIT"
          disabled=${!data}
          onInput=${e => edit({ terms: e.currentTarget.value })} />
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
  <//>`;
}
