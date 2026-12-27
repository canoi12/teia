// Extensions on the canvas: the form of the model filter, and the question it asks before workers start.
import { html, useState } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { AgentIcon, AgentSelect, ModelPicker, shortModel, useAgentModels } from "./picker.js";

const MAX_TYPES = 8, MAX_OPTIONS = 3; // as in service/model_filter.lua
const agentLabel = agent => agent === "aranha" ? "Aranha" : agent;
const optionLabel = o => `${agentLabel(o.agent)} · ${o.model ? shortModel(o.model) : "its default model"}`;
const plural = (n, what) => `${n} ${what}${n === 1 ? "" : "s"}`;

const typesOf = block => (block.meta && block.meta.settings && Array.isArray(block.meta.settings.types)) ? block.meta.settings.types : [];
const isOff = block => (block.parent_key || "").startsWith("workspace:");

// What the closed block says.
export function extensionSummary(block) {
  const ready = typesOf(block).filter(t => t.options.length);
  if (!ready.length) return "Choose the models to turn it on";
  return (isOff(block) ? "Off: connect it to a bot or a conversation" : `Asks before each worker: ${plural(ready.length, "kind")} of task`);
}

function OptionRow({ option, catalog, refreshModels, onChange, onRemove }) {
  const aranha = option.agent === "aranha";
  const own = useAgentModels(aranha ? "" : option.agent), entry = own.entry || {};
  return html`<div class="ext-option">
    <${AgentSelect} down value=${aranha ? "" : option.agent} agents=${catalog && catalog.agents}
      onSelect=${a => onChange({ agent: a || "aranha", model: "" })} />
    ${aranha
      ? html`<${ModelPicker} key="aranha" down value=${option.model} models=${catalog && catalog.models} loading=${catalog && catalog.loading}
          onRefresh=${refreshModels} label="Model" defaultLabel="Its default model" onSelect=${model => onChange({ ...option, model })} />`
      : html`<${ModelPicker} key=${option.agent} down value=${option.model} models=${entry.models} providers=${entry.providers}
          loading=${own.loading} error=${own.error} listable=${own.entry ? entry.listable : true} onRefresh=${own.refresh}
          label="Model" defaultLabel="Its default model" onSelect=${model => onChange({ ...option, model })} />`}
    <button type="button" class="icon" aria-label="Remove this option" title="Remove this option" onClick=${onRemove}><${Svg} name="close" size=${12} /></button>
  </div>`;
}

// The settings of a model filter. Nothing is stored until Save.
export function ModelFilterForm({ block, bots, chats = {}, catalog, refreshModels, act }) {
  const [draft, setDraft] = useState(null), [busy, setBusy] = useState(false), [problem, setProblem] = useState("");
  const types = draft || typesOf(block);
  const edit = next => { setDraft(next); setProblem(""); };
  const patch = (i, change) => edit(types.map((t, n) => n === i ? { ...t, ...change } : t));
  const run = async change => {
    setBusy(true); setProblem("");
    try { await act.updateExtension(block.id, change); return true; } catch (e) { setProblem(e.message); return false; } finally { setBusy(false); }
  };
  const save = async e => {
    e.preventDefault();
    if (!busy && await run({ settings: { types } })) setDraft(null);
  };
  const parent = isOff(block) ? "" : block.parent_key;
  const places = [
    ...bots.map(b => [`bot:${b.id}`, `Every conversation of ${b.name}`]),
    ...Object.entries(chats).filter(([key]) => /^chat:\d+$/.test(key)).map(([key, c]) => [key, `Conversation: ${(c && c.title) || key.slice(5)}`]),
  ];
  if (parent && !places.some(([key]) => key === parent)) places.push([parent, "A conversation that is closed"]);
  return html`<form class="ext-form" onSubmit=${save}>
    <label class="ext-field"><span>Works on</span>
      <select value=${parent} disabled=${busy} onChange=${e => run({ parent_key: e.currentTarget.value })}>
        <option value="">Nothing (off)</option>
        ${places.map(([key, label]) => html`<option key=${key} value=${key}>${label}</option>`)}
      </select>
    </label>
    <p class="hint">Before Aranha starts a worker there, you pick who does it. Kinds without options are not offered.</p>
    ${types.map((t, i) => html`<fieldset key=${i} class="ext-type">
      <div class="ext-type-head">
        <input type="text" value=${t.name} maxlength="40" placeholder="Kind of task" aria-label="Kind of task" onInput=${e => patch(i, { name: e.currentTarget.value })} />
        <button type="button" class="icon" aria-label=${`Remove the kind ${t.name}`} title="Remove this kind" onClick=${() => edit(types.filter((_, n) => n !== i))}><${Svg} name="trash" size=${13} /></button>
      </div>
      <input type="text" value=${t.when} maxlength="200" placeholder="When a task is of this kind" aria-label=${`When a task is of the kind ${t.name}`} onInput=${e => patch(i, { when: e.currentTarget.value })} />
      ${t.options.map((o, j) => html`<${OptionRow} key=${j} option=${o} catalog=${catalog} refreshModels=${refreshModels}
        onChange=${next => patch(i, { options: t.options.map((x, n) => n === j ? next : x), always: t.always === j + 1 ? null : t.always })}
        onRemove=${() => patch(i, { options: t.options.filter((_, n) => n !== j), always: !t.always || t.always === j + 1 ? null : t.always > j + 1 ? t.always - 1 : t.always })} />`)}
      ${t.options.length < MAX_OPTIONS && html`<button type="button" class="link" onClick=${() => patch(i, { options: [...t.options, { agent: "aranha", model: "" }] })}>+ Agent and model</button>`}
      ${t.options.length > 0 && html`<label class="ext-field"><span>Start</span>
        <select value=${String(t.always || "")} onChange=${e => patch(i, { always: +e.currentTarget.value || null })}>
          <option value="">Ask me every time</option>
          ${t.options.map((o, j) => html`<option key=${j} value=${String(j + 1)}>Always ${optionLabel(o)}</option>`)}
        </select>
      </label>`}
    </fieldset>`)}
    ${types.length < MAX_TYPES && html`<button type="button" class="link" onClick=${() => edit([...types, { name: "", when: "", options: [] }])}>+ Kind of task</button>`}
    ${problem && html`<div class="problem" role="alert">${problem}</div>`}
    ${draft && html`<div class="approval-actions">
      <button type="submit" class="allow" disabled=${busy}>${busy ? "Saving..." : "Save"}</button>
      <button type="button" disabled=${busy} onClick=${() => { setDraft(null); setProblem(""); }}>Discard</button>
    </div>`}
  </form>`;
}

// The question before workers start. form: the view of service/model_filter.lua. onAnswer(allow, picks).
export function WorkersForm({ form, busy, onAnswer }) {
  const optionsOf = (task, name) => {
    const kind = form.kinds.find(k => k.name === name);
    return kind ? kind.options.filter(o => !task.only || o.agent === task.only) : [];
  };
  const isAsked = (task, o) => o.agent === (task.agent || "") && o.model === (task.model || "");
  const first = (task, kind) => {
    const list = optionsOf(task, kind);
    return Math.max(0, list.findIndex(o => isAsked(task, o)));
  };
  const [picks, setPicks] = useState(() => form.tasks.map(t => ({ kind: t.kind || "", option: first(t, t.kind), always: false })));
  const patch = (i, change) => setPicks(list => list.map((p, n) => n === i ? { ...p, ...change } : p));
  const chosen = form.tasks.map((t, i) => optionsOf(t, picks[i].kind)[picks[i].option]);
  const start = () => onAnswer(true, picks.map((p, i) => ({ kind: p.kind, agent: chosen[i].agent, model: chosen[i].model, always: p.always })));
  return html`<div class="ext-ask">
    ${form.tasks.map((t, i) => {
      const options = optionsOf(t, picks[i].kind);
      const suggested = (t.agent || t.model) && !options.some(o => isAsked(t, o));
      return html`<div key=${i} class="ext-ask-task" role="group" aria-label=${`Task ${i + 1}`}>
        <pre tabindex="0">${t.prompt}${t.cut ? "\n[cut]" : ""}</pre>
        <label class="ext-field"><span>Kind${t.mode === "edit" ? " · edits files" : ""}</span>
          <select value=${picks[i].kind} disabled=${busy} onChange=${e => { const kind = e.currentTarget.value; patch(i, { kind, option: first(t, kind) }); }}>
            ${!picks[i].kind && html`<option value="">Choose...</option>`}
            ${form.kinds.map(k => html`<option key=${k.name} value=${k.name} disabled=${!optionsOf(t, k.name).length}>${k.name}</option>`)}
          </select>
        </label>
        <div class="ext-ask-options" role="radiogroup" aria-label="Agent and model">
          ${options.map((o, j) => html`<button type="button" key=${picks[i].kind + j} role="radio" aria-checked=${j === picks[i].option} disabled=${busy}
            class=${"pill" + (j === picks[i].option ? " active" : "")} title=${o.model || "Its default model"} onClick=${() => patch(i, { option: j })}>
            <${AgentIcon} agent=${o.agent} /><span class="pill-text">${optionLabel(o)}</span>${isAsked(t, o) && html`<small>suggested</small>`}
          </button>`)}
        </div>
        ${suggested && html`<small class="muted">It suggested ${[t.agent, t.model].filter(Boolean).join(" · ")}, which is not an option here.</small>`}
        ${picks[i].kind && html`<label class="ext-always"><input type="checkbox" checked=${picks[i].always} disabled=${busy}
          onChange=${e => patch(i, { always: e.currentTarget.checked })} /><span>Always use it for ${picks[i].kind}</span></label>`}
      </div>`;
    })}
    <div class="approval-actions">
      <button type="button" class="allow" disabled=${busy || chosen.some(o => !o)} onClick=${start}>Start</button>
      <button type="button" disabled=${busy} onClick=${() => onAnswer(false)}>Deny</button>
    </div>
  </div>`;
}
