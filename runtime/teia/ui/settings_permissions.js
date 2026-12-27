// Permissions and Workers tabs of Settings.
import { html } from "./vendor/preact.js";
import { WORKER_LEVELS } from "./chat.js";
import { SaveForm, useSave } from "./settings_fields.js";

const STEP_LIMITS = ["20", "40", "100", "200", "0"];

export function PermissionsPane({ title, data, draft, onDraft, onError, onSaved }) {
  const saved = data ? data.permissions : {};
  const { approvalMode, maxSteps } = { approvalMode: saved.approval_mode || "ask", maxSteps: String(saved.max_steps ?? 40), ...draft };
  const edit = change => onDraft({ ...draft, ...change });
  const toPatch = () => ({ permissions: { approval_mode: approvalMode, max_steps: Number(maxSteps) } });
  return html`<${SaveForm} ...${{ draft, onDraft, toPatch, onError, onSaved }} disabled=${!data}>
    <div class="settings-section">
      <div class="settings-section-head">
        <h3>${title}</h3>
      </div>

      <label class="settings-field">
        <span>Default approval level</span>
        <select value=${approvalMode} disabled=${!data}
          onChange=${e => edit({ approvalMode: e.currentTarget.value })}>
          <option value="ask">Ask every time (safest)</option>
          <option value="edits">Auto-approve file edits</option>
          <option value="commands">Auto-approve edits & commands</option>
          <option value="full">Full auto (edits, commands & reads)</option>
        </select>
        <small class="settings-hint">Bot memory, skills, and self-made tools always require explicit approval.</small>
      </label>

      <label class="settings-field">
        <span>Step limit per turn</span>
        <select value=${maxSteps} disabled=${!data}
          onChange=${e => edit({ maxSteps: e.currentTarget.value })}>
          ${!STEP_LIMITS.includes(maxSteps) && html`<option key=${maxSteps} value=${maxSteps}>${maxSteps} (saved)</option>`}
          ${STEP_LIMITS.map(v => html`<option key=${v} value=${v}>${v === "0" ? "No limit" : v === "40" ? "40 (default)" : v}</option>`)}
        </select>
        <small class="settings-hint">A step is one model response, which may call several tools. The agent asks before going on past the limit.</small>
      </label>
    </div>
  <//>`;
}

const CLOSE_AFTER = [["1", "1 minute"], ["2", "2 minutes (default)"], ["5", "5 minutes"], ["15", "15 minutes"], ["60", "1 hour"], ["0", "Never"]];
const MAX_FINISHED = ["3", "5", "10", "20", "50"];

export function WorkersPane({ data, onError, onSaved }) {
  const [busy, store] = useSave({ onError, onSaved }), prefs = data && data.workers;
  if (!prefs) return null;
  // Each choice is stored at once: there is nothing else in this tab to save with it.
  const save = (key, value) => store({ workers: { [key]: value } });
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
