// Providers pane of Settings, shown inside Aranha: what is configured, and how teia's own agent uses their models.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { forgetAgentModels, useAgentModels } from "./picker.js";
import { AddModel, useSave } from "./settings_fields.js";

const COMPACT_AT = [50, 55, 60, 65, 70, 75, 80, 85, 90];

// What is being typed for a number field, kept apart from what is saved: only blur or Enter commits it, so a
// partial number is never sent. A failed save leaves the text in place for the user to fix.
function useDraft(value, onCommit, onError) {
  const shown = value == null ? "" : String(value);
  const [text, setText] = useState(shown);
  const typed = useRef(shown); // the freshest text, so a commit never reads a stale closure
  useEffect(() => { typed.current = shown; setText(shown); }, [shown]);
  const update = next => { typed.current = next; setText(next); };
  const commit = () => {
    const trimmed = typed.current.trim();
    if (trimmed === "") { if (value != null) onCommit(null); return; }
    const n = Number(trimmed);
    if (!Number.isFinite(n)) { onError(`Expected a number, got "${trimmed}"`); return; }
    if (n !== value) onCommit(n);
  };
  return [text, update, commit];
}

// One line of settings: of a model, or of all those of a provider. usual: for each field, what counts when it
// is empty, as [value, where it comes from].
function TuningRow({ name, own, usual, window: size, busy, onSave, onReset, onError }) {
  const set = (key, text) => onSave({ ...own, [key]: text.trim() === "" ? null : Number(text) });
  const [context, setContext, saveContext] = useDraft(own.context, v => onSave({ ...own, context: v }), onError);
  const [temperature, setTemperature, saveTemperature] = useDraft(own.temperature, v => onSave({ ...own, temperature: v }), onError);
  const told = ([value, from], unit = "") => value == null ? from : `${value}${unit} (${from})`;
  const compact = own.compact_at ?? "";
  const enter = commit => e => { if (e.key === "Enter") { e.preventDefault(); commit(); } };
  return html`<div class="tuning-row">
    <div class="tuning-head"><b title=${name}>${name}</b>
      ${onReset && html`<button type="button" class="link" disabled=${busy} aria-label=${"Reset " + name} onClick=${onReset}>Reset</button>`}
    </div>
    <label><span>Context limit</span>
      <input type="number" min="1024" step="1" value=${context} placeholder=${told(usual.context)}
        aria-label=${"Context limit of " + name} onInput=${e => setContext(e.currentTarget.value)}
        onBlur=${saveContext} onKeyDown=${enter(saveContext)} />
    </label>
    <label><span>Compact at</span>
      <select value=${String(compact)} disabled=${busy} aria-label=${"Compact at, " + name} onChange=${e => set("compact_at", e.currentTarget.value)}>
        <option value="">${told(usual.compact_at, "%")}</option>
        ${compact !== "" && !COMPACT_AT.includes(compact) && html`<option key=${compact} value=${String(compact)}>${compact}%</option>`}
        ${COMPACT_AT.map(v => html`<option key=${v} value=${String(v)}>${v}%</option>`)}
      </select>
    </label>
    <label><span>Temperature</span>
      <input type="number" min="0" max="2" step="any" value=${temperature} placeholder=${told(usual.temperature)}
        aria-label=${"Temperature of " + name} onInput=${e => setTemperature(e.currentTarget.value)}
        onBlur=${saveTemperature} onKeyDown=${enter(saveTemperature)} />
    </label>
    ${size && html`<small class="settings-hint">This model has ${size.toLocaleString("en")} tokens${own.context > size ? ", so the limit changes nothing" : ""}.</small>`}
  </div>`;
}

function Tuning({ provider, data, models, onError, onSaved }) {
  const [busy, store] = useSave({ onError, onSaved }), [added, setAdded] = useState([]);
  const saved = data.models || {}, prefix = provider.name + "/", all = prefix + "*", own = saved[all] || {};
  const save = (ref, next) => store({ models: { [ref]: next } });
  const mine = ref => ref.startsWith(prefix) && ref !== all;
  const rows = [...new Set([...Object.keys(saved).filter(mine), ...added])].sort();
  const free = models.filter(ref => mine(ref) && !rows.includes(ref));
  const base = {
    context: provider.context ? [provider.context, "provider file"] : [null, "Automatic"],
    compact_at: [data.default_compact_at, "default"],
    temperature: provider.temperature != null ? [provider.temperature, "provider file"] : [null, "Automatic"],
  };
  const ofModel = Object.fromEntries(Object.entries(base).map(([k, v]) => [k, own[k] != null ? [own[k], "all models"] : v]));
  const count = Object.keys(saved).filter(ref => ref.startsWith(prefix)).length;
  return html`<details class="tuning" open=${count > 0}>
    <summary>Context, compaction and temperature</summary>
    <div class="effort-fields">
      <${TuningRow} name="All models" own=${own} usual=${base} busy=${busy} onSave=${next => save(all, next)}
        onError=${onError} onReset=${saved[all] && (() => save(all, null))} />
      ${rows.map(ref => html`<${TuningRow} key=${ref} name=${ref.slice(prefix.length)} own=${saved[ref] || {}} usual=${ofModel}
        window=${(data.model_windows || {})[ref]} busy=${busy} onError=${onError} onSave=${next => { setAdded(a => a.includes(ref) ? a : [...a, ref]); save(ref, next); }}
        onReset=${() => { setAdded(a => a.filter(r => r !== ref)); if (saved[ref]) save(ref, null); }} />`)}
      <${AddModel} name=${provider.name} what="context" ids=${free} label=${ref => ref.slice(prefix.length)} busy=${busy}
        onAdd=${ref => setAdded(a => a.includes(ref) ? a : [...a, ref])} />
    </div>
  </details>`;
}

export function ProvidersPane({ title, data, onError, onSaved, embedded = false }) {
  const { entry } = useAgentModels("aranha");
  const [busy, save] = useSave({ onError, onSaved });
  const providers = (data && data.providers) || [], defaultModel = data && data.default_model;
  const off = Object.fromEntries(providers.filter(p => p.disabled).map(p => [p.name, true]));
  // The whole map of turned-off providers goes to the server: {} clears the preference.
  const toggle = async p => {
    const next = { ...off };
    if (next[p.name]) delete next[p.name]; else next[p.name] = true;
    if (await save({ providers: { disabled: next } })) forgetAgentModels();
  };
  const enabled = providers.filter(p => !p.disabled);
  const disabled = providers.filter(p => p.disabled);
  const item = p => html`<div key=${p.name} class=${p.disabled ? "settings-item off" : "settings-item"}>
    <div class="settings-item-head">
      <b>${p.name}</b>
      <span class=${p.disabled ? "settings-pill muted" : p.ready ? "settings-pill ok" : "settings-pill warn"}>
        ${p.disabled ? "disabled" : p.ready ? "ready" : (p.key_env ? `needs ${p.key_env}` : "needs key")}
      </span>
      ${p.model && html`<code class="settings-item-model" title=${p.model}>${p.model}</code>`}
    </div>
    ${p.base_url && html`<div class="settings-item-url" title=${p.base_url}>${p.base_url}</div>`}
    ${p.description && html`<div class="settings-item-desc">${p.description}</div>`}
    <label class="settings-check" title=${p.disabled ? `Turn ${p.name} back on in the model list` : `Hide ${p.name} from the model list`}>
      <input type="checkbox" checked=${!p.disabled} disabled=${busy}
        aria-label=${`Show ${p.name} in the model list`}
        onChange=${() => toggle(p)} />
      <span>${p.disabled ? "Disabled: hidden from the model list" : "Enabled"}</span>
    </label>
    <${Tuning} provider=${p} data=${data} models=${(entry && entry.models) || []} onError=${onError} onSaved=${onSaved} />
  </div>`;
  const providerItems = html`
    ${enabled.map(item)}
    ${disabled.length > 0 && html`<details class="settings-group">
      <summary><span class="settings-group-name">Disabled (${disabled.length})</span></summary>
      <div class="settings-providers-list">
        ${disabled.map(item)}
      </div>
    </details>`}`;
  return html`<div class=${embedded ? "settings-providers" : "settings-section settings-section-list"}>
    <div class=${embedded ? "settings-section-head settings-providers-head" : "settings-section-head"}>
      ${!embedded && html`<h3>${title}</h3>`}
      <span class="settings-summary-pill" title=${defaultModel || "No default model configured"}>
        <span class="settings-summary-label">Default</span>
        <code>${defaultModel || "none"}</code>
      </span>
    </div>

    ${!data
      ? html`<div class="settings-empty">Loading providers...</div>`
      : providers.length === 0
      ? html`<div class="settings-empty">No providers configured.</div>`
      : html`
        <small class="settings-hint">For conversations and workers of Aranha, from their next message on. A provider whose key is not set does not
          appear in the model list; turn off here the ones you do not use (enabled = false in its provider file hides one for good).
          The context limit is how much teia uses: it never makes the model larger, and the size a local server loads is set in that
          server (in Ollama, OLLAMA_CONTEXT_LENGTH). When a model's size is unknown, the limit also tells teia when to compact.</small>
        <div class=${embedded ? "settings-providers-list" : "settings-list"}>
          ${providerItems}
        </div>`}

    <small class="settings-hint settings-footer-hint">Add providers in ~/.config/teia/providers/*.lua and API keys in ~/.config/teia/secrets.env.</small>
  </div>`;
}
