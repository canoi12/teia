// Agents and Aranha tabs of Settings: the effort of each agent, and the tools of teia's own.
import { html, useState } from "./vendor/preact.js";
import { TOOL_PRESETS, sameGroups, forgetToolCosts } from "./chat.js";
import { effortOf, providerKey, useAgentModels } from "./picker.js";
import { SaveForm, useSave } from "./settings_fields.js";

const MANY = 30; // more models than this are searched, not listed

// The effort saved for an agent and for some of its models. Each choice is stored at once.
function EffortFields({ agent, installed, efforts: told, saved, onError, onSaved }) {
  const [busy, store] = useSave({ onError, onSaved });
  // Some agents only tell the levels of their models when these are listed.
  const { entry } = useAgentModels(installed && Object.keys(told).length === 1 ? agent : "");
  const efforts = entry && entry.efforts || told;
  const own = saved || {}, models = own.models || {};
  const save = next => store({ efforts: { [agent]: next } });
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

export function AgentsPane({ title, data, onError, onSaved }) {
  const agents = (data && data.agents) || [];
  return html`<div class="settings-section settings-section-list">
    <div class="settings-section-head">
      <h3>${title}</h3>
      ${data && html`<span class="settings-count">${agents.filter(a => a.installed).length}/${agents.length} installed</span>`}
    </div>

    ${!data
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
          ${a.efforts && html`<${EffortFields} agent=${a.name} installed=${a.installed} efforts=${a.efforts} saved=${(data.efforts || {})[a.name]} onError=${onError} onSaved=${onSaved} />`}
        </div>`)}
      </div>`}

    <small class="settings-hint">The effort counts for new turns and for workers. A conversation can choose its own beside the model.</small>
    <small class="settings-hint settings-footer-hint">Custom agents live in ~/.config/teia/agents/*.lua.</small>
  </div>`;
}

const TOOL_FILTERS = [
  { id: "all", label: "All" },
  { id: "read", label: "Read" },
  { id: "write", label: "Write" },
  { id: "orchestrate", label: "Orchestrate" },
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

export function AranhaPane({ title, data, draft, onDraft, onError, onSaved }) {
  const [toolFilter, setToolFilter] = useState("all");
  const savedDefault = data && data.agent.tool_groups;
  const { choice } = { choice: defaultChoice(savedDefault), ...draft };
  const toPatch = () => {
    const preset = DEFAULT_CHOICES.find(p => p.id === choice);
    return { agent: { tool_groups: preset ? presetValue(preset) : savedDefault } };
  };
  const nativeTools = (data && data.native_tools) || [];
  const filteredTools = toolFilter === "all" ? nativeTools : nativeTools.filter(t => t.access === toolFilter);
  return html`<div class="settings-section settings-section-list">
    <div class="settings-section-head">
      <h3>${title}</h3>
      ${data && html`<span class="settings-count">${filteredTools.length}${toolFilter !== "all" ? `/${nativeTools.length}` : ""} tools</span>`}
    </div>

    <${SaveForm} cls="settings-form settings-default" ...${{ draft, onDraft, toPatch, onError }} disabled=${!data}
      onSaved=${res => { forgetToolCosts(); onSaved(res); }}>
      <label class="settings-field">
        <span>Default tools</span>
        <select value=${choice} disabled=${!data}
          onChange=${e => onDraft({ choice: e.currentTarget.value })}>
          ${DEFAULT_CHOICES.map(p => html`<option key=${p.id} value=${p.id}>
            ${p.id === "auto" ? "Auto (recommended: fewer tools when the context is small)" : p.label}
          </option>`)}
          ${defaultChoice(savedDefault) === "custom" && html`<option key="custom" value="custom">${savedDefault.join(", ")} (saved)</option>`}
        </select>
        <small class="settings-hint">For conversations that leave Tools on Auto.</small>
      </label>
    <//>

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

    ${!data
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
  </div>`;
}
