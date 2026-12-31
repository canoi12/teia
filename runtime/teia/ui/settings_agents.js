// Agents and Aranha tabs of Settings: the effort of each agent, and the tools of teia's own.
import { html, useState } from "./vendor/preact.js";
import { TOOL_PRESETS, sameGroups, forgetToolCosts } from "./chat.js";
import { AgentIcon, effortOf, providerKey, useAgentModels } from "./picker.js";
import { AddModel, SaveForm, STEP_LIMITS, useSave } from "./settings_fields.js";
import { ProvidersPane } from "./settings_providers.js";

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
    const levels = levelsOf(id), usual = effortOf(efforts, id).usual;
    setModel(id, own.default && levels.includes(own.default) ? own.default : usual || levels[0]);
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
    <${AddModel} name=${agent} what="effort" ids=${free} label=${label} busy=${busy} onAdd=${add} />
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

const TOOL_GROUP_ORDER = ["dispatch", "orchestration", "search", "code", "plans", "bot", "lua", "user"];

function compareGroups(a, b) {
  if (a === b) return 0;
  if (a === "other") return 1;
  if (b === "other") return -1;
  const ia = TOOL_GROUP_ORDER.indexOf(a), ib = TOOL_GROUP_ORDER.indexOf(b);
  if (ia >= 0 && ib >= 0) return ia - ib;
  if (ia >= 0) return -1;
  if (ib >= 0) return 1;
  return a < b ? -1 : 1;
}

const groupOf = t => {
  const groups = t.groups || [];
  if (!groups.length) return "other";
  return [...groups].sort(compareGroups)[0];
};

function groupTools(tools) {
  const groups = new Map();
  for (const t of tools) {
    const g = groupOf(t);
    if (!groups.has(g)) groups.set(g, []);
    groups.get(g).push(t);
  }
  return [...groups.entries()].sort(([a], [b]) => compareGroups(a, b));
}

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
  const [subtab, setSubtab] = useState("tools");
  const [toolFilter, setToolFilter] = useState("all");
  const savedDefault = data && data.agent.tool_groups;
  const savedPermissions = data ? data.permissions : {};
  const { choice, maxSteps } = {
    choice: defaultChoice(savedDefault),
    maxSteps: String(savedPermissions.max_steps ?? 40),
    ...draft,
  };
  const toPatch = () => {
    const preset = DEFAULT_CHOICES.find(p => p.id === choice);
    return {
      agent: { tool_groups: preset ? presetValue(preset) : savedDefault },
      permissions: { max_steps: Number(maxSteps) },
    };
  };
  const nativeTools = (data && data.native_tools) || [];
  const filteredTools = toolFilter === "all" ? nativeTools : nativeTools.filter(t => t.access === toolFilter);
  const groupedTools = groupTools(filteredTools);
  return html`<div class="settings-aranha">
    <div class="agent-intro">
      <div class="agent-intro-head">
        <${AgentIcon} agent="aranha" size=${28} />
        <b>Aranha</b>
        <span class="agent-label">native</span>
        <span class="agent-label">built-in</span>
      </div>
      <p class="settings-hint">teia's own agent: native, built into the binary, with no external CLI to install. It handles quick, simple tasks and the everyday conversations; for heavier work, delegate to another agent.</p>
    </div>

    <div class="settings-subnav" role="group" aria-label="Aranha sections">
      <button type="button" class=${subtab === "tools" ? "settings-subtab active" : "settings-subtab"}
        aria-pressed=${subtab === "tools"}
        onClick=${() => setSubtab("tools")}>Tools</button>
      <button type="button" class=${subtab === "providers" ? "settings-subtab active" : "settings-subtab"}
        aria-pressed=${subtab === "providers"}
        onClick=${() => setSubtab("providers")}>Providers</button>
    </div>

    <div class="settings-subpane">
      ${subtab === "providers"
        ? html`<${ProvidersPane} title="Providers" data=${data} onError=${onError} onSaved=${onSaved} embedded=${true} />`
        : html`<div class="settings-tools">
          <div class="settings-section-head">
            <h3>${title}</h3>
            ${data && html`<span class="settings-count">${filteredTools.length}${toolFilter !== "all" ? `/${nativeTools.length}` : ""} tools</span>`}
          </div>

          <${SaveForm} cls="settings-form settings-default" ...${{ draft, onDraft, toPatch, onError }} disabled=${!data}
            onSaved=${res => { forgetToolCosts(); onSaved(res); }}>
            <div class="settings-section">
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
              <label class="settings-field">
                <span>Step limit per turn</span>
                <select value=${maxSteps} disabled=${!data}
                  onChange=${e => onDraft({ maxSteps: e.currentTarget.value })}>
                  ${!STEP_LIMITS.includes(maxSteps) && html`<option key=${maxSteps} value=${maxSteps}>${maxSteps} (saved)</option>`}
                  ${STEP_LIMITS.map(v => html`<option key=${v} value=${v}>${v === "0" ? "No limit" : v === "40" ? "40 (default)" : v}</option>`)}
                </select>
                <small class="settings-hint">A step is one model response, which may call several tools. The agent asks before going on past the limit.</small>
              </label>
            </div>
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
            : groupedTools.map(([group, tools]) => html`<details key=${`${group}:${toolFilter}`} class="settings-group" open=${toolFilter !== "all"}>
              <summary>
                <span class="settings-group-name">${group}</span>
                <span class="settings-group-count">${tools.length}</span>
              </summary>
              ${tools.map(t => html`<div key=${t.name} class="settings-tool">
                <b class="settings-tool-name">${t.name}</b>
                <span class=${"settings-pill " + (t.access || "read")}>${t.access || "read"}</span>
                ${t.bot_only && html`<span class="settings-pill muted">bot</span>`}
                ${t.description && html`<span class="settings-tool-desc" title=${t.description}>${t.description}</span>`}
              </div>`)}
            </details>`)}
        </div>`}
    </div>
  </div>`;
}
