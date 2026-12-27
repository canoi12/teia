// Extensions on the canvas: the form of the model filter, and the question it asks before workers start.
import { html, useState } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { AgentIcon, AgentSelect, EffortPicker, ModelPicker, effortOf, shortModel, useAgentModels } from "./picker.js";

const MAX_TYPES = 8; // as in service/model_filter.lua
const agentLabel = agent => agent === "aranha" ? "Aranha" : agent;
const optionLabel = o => `${agentLabel(o.agent)} · ${o.model ? shortModel(o.model) : "its default model"}${o.effort ? ` · ${o.effort}` : ""}`;
const plural = (n, what) => `${n} ${what}${n === 1 ? "" : "s"}`;

const typesOf = block => (block.meta && block.meta.settings && Array.isArray(block.meta.settings.types)) ? block.meta.settings.types : [];
// Off where it is, by the user: it keeps its settings and its place.
export const isPaused = block => !!block.meta && block.meta.off === true;
export const isConnected = block => !(block.parent_key || "").startsWith("workspace:");

// What the closed block says.
export function extensionSummary(block) {
  if (isPaused(block)) return "Off: does nothing until you turn it on";
  const ready = typesOf(block).filter(t => t.options.length);
  if (!ready.length) return "Choose the models to turn it on";
  return (!isConnected(block) ? "Off: choose where it works" : `Asks before each worker: ${plural(ready.length, "kind")} of task`);
}

function OptionRow({ option, catalog, refreshModels, onChange, onRemove }) {
  const aranha = option.agent === "aranha";
  const own = useAgentModels(aranha ? "" : option.agent), entry = own.entry || {};
  const efforts = aranha ? catalog && catalog.efforts : entry.efforts, usual = (aranha ? catalog && catalog.default : entry.default) || "";
  const levels = model => (effortOf(efforts, model || usual) || { levels: [] }).levels;
  // The effort stays only if the other model has it too.
  const toModel = model => onChange({ agent: option.agent, model, ...(option.effort && levels(model).includes(option.effort) ? { effort: option.effort } : {}) });
  const toEffort = effort => onChange({ agent: option.agent, model: option.model, ...(effort ? { effort } : {}) });
  return html`<div class="ext-option">
    <${AgentSelect} down value=${aranha ? "" : option.agent} agents=${catalog && catalog.agents}
      onSelect=${a => onChange({ agent: a || "aranha", model: "" })} />
    ${aranha
      ? html`<${ModelPicker} key="aranha" down value=${option.model} models=${catalog && catalog.models} loading=${catalog && catalog.loading}
          onRefresh=${refreshModels} label="Model" defaultLabel="Its default model" onSelect=${toModel} />`
      : html`<${ModelPicker} key=${option.agent} down value=${option.model} models=${entry.models} providers=${entry.providers}
          loading=${own.loading} error=${own.error} listable=${own.entry ? entry.listable : true} onRefresh=${own.refresh}
          label="Model" defaultLabel="Its default model" onSelect=${toModel} />`}
    ${levels(option.model).length > 0
      ? html`<${EffortPicker} down agent=${agentLabel(option.agent)} value=${option.effort || ""} efforts=${efforts} model=${option.model || usual} onSelect=${toEffort} />`
      : option.effort && html`<small class="muted">${option.effort}</small>`}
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
  const parent = !isConnected(block) ? "" : block.parent_key;
  const places = [
    ...bots.map(b => [`bot:${b.id}`, `Every conversation of ${b.name}`]),
    ...Object.entries(chats).filter(([key]) => /^chat:\d+$/.test(key)).map(([key, c]) => [key, `Conversation: ${(c && c.title) || key.slice(5)}`]),
  ];
  if (parent && !parent.startsWith("all:") && !places.some(([key]) => key === parent)) places.push([parent, "A conversation that is closed"]);
  return html`<form class="ext-form" onSubmit=${save}>
    <label class="ext-field"><span>Works on</span>
      <select value=${parent} disabled=${busy} onChange=${e => run({ parent_key: e.currentTarget.value })}>
        <option value="">Nothing (off)</option>
        <option value=${"all:" + block.workspace_id}>The whole workspace</option>
        ${places.map(([key, label]) => html`<option key=${key} value=${key}>${label}</option>`)}
      </select>
    </label>
    <p class="hint">Before Aranha starts a worker there, it says the kind of the task and you pick who does it, among the options of that kind. A filter of the bot or of the conversation is used instead of that of the workspace. Kinds without options are not offered.</p>
    ${types.map((t, i) => html`<fieldset key=${i} class="ext-type">
      <div class="ext-type-head">
        <input type="text" value=${t.name} maxlength="40" placeholder="Kind of task" aria-label="Kind of task" onInput=${e => patch(i, { name: e.currentTarget.value })} />
        <button type="button" class="icon" aria-label=${`Remove the kind ${t.name}`} title="Remove this kind" onClick=${() => edit(types.filter((_, n) => n !== i))}><${Svg} name="trash" size=${13} /></button>
      </div>
      <input type="text" value=${t.when} maxlength="200" placeholder="When a task is of this kind: Aranha decides by it" aria-label=${`When a task is of the kind ${t.name}`} onInput=${e => patch(i, { when: e.currentTarget.value })} />
      ${t.options.map((o, j) => html`<${OptionRow} key=${j} option=${o} catalog=${catalog} refreshModels=${refreshModels}
        onChange=${next => patch(i, { options: t.options.map((x, n) => n === j ? next : x), always: t.always === j + 1 ? null : t.always })}
        onRemove=${() => patch(i, { options: t.options.filter((_, n) => n !== j), always: !t.always || t.always === j + 1 ? null : t.always > j + 1 ? t.always - 1 : t.always })} />`)}
      ${html`<button type="button" class="link" onClick=${() => patch(i, { options: [...t.options, { agent: "aranha", model: "" }] })}>+ Agent, model and effort</button>`}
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
  const [kinds, setKinds] = useState(() => form.tasks.map(t => t.kind)); // of each task: it can be moved to another
  const [chosen, setChosen] = useState({}); // group -> { option, always }
  const optionsOf = (kind, only) => {
    const found = form.kinds.find(k => k.name === kind);
    return found ? found.options.filter(o => !only || o.agent === only) : [];
  };
  const isAsked = (task, o) => o.agent === (task.agent || "") && o.model === (task.model || "") && (!task.effort || o.effort === task.effort);
  // One choice for all the tasks of a kind. Those that go on with a session keep its agent, so they are apart.
  const groups = [];
  form.tasks.forEach((task, i) => {
    const key = kinds[i] + "\n" + (task.only || "");
    let g = groups.find(g => g.key === key);
    if (!g) groups.push(g = { key, kind: kinds[i], only: task.only, options: optionsOf(kinds[i], task.only), tasks: [] });
    g.tasks.push({ task, i });
  });
  for (const g of groups) {
    const suggested = g.options.findIndex(o => g.tasks.some(({ task }) => isAsked(task, o)));
    Object.assign(g, { option: Math.max(0, suggested), always: false, ...chosen[g.key] });
  }
  const choose = (g, change) => setChosen(all => ({ ...all, [g.key]: { option: g.option, always: g.always, ...change } }));
  const start = () => onAnswer(true, form.tasks.map((_, i) => {
    const g = groups.find(g => g.tasks.some(t => t.i === i)), o = g.options[g.option];
    return { kind: g.kind, agent: o.agent, model: o.model, ...(o.effort ? { effort: o.effort } : {}), always: g.always };
  }));
  return html`<div class="ext-ask">
    ${groups.map(g => html`<div key=${g.key} class="ext-ask-task" role="group" aria-label=${g.kind}>
      <div class="ext-ask-kind"><b>${g.kind}</b><small class="muted">${plural(g.tasks.length, "task")}${g.only ? `, goes on with ${agentLabel(g.only)}` : ""}</small></div>
      <div class="ext-ask-options" role="radiogroup" aria-label=${"Agent, model and effort for " + g.kind}>
        ${g.options.map((o, j) => html`<button type="button" key=${g.key + j} role="radio" aria-checked=${j === g.option} disabled=${busy}
          class=${"pill" + (j === g.option ? " active" : "")} title=${o.model || "Its default model"} onClick=${() => choose(g, { option: j })}>
          <${AgentIcon} agent=${o.agent} /><span class="pill-text">${optionLabel(o)}</span>${g.tasks.some(({ task }) => isAsked(task, o)) && html`<small>suggested</small>`}
        </button>`)}
      </div>
      <label class="ext-always"><input type="checkbox" checked=${g.always} disabled=${busy}
        onChange=${e => choose(g, { always: e.currentTarget.checked })} /><span>Always use it for ${g.kind}</span></label>
      ${g.tasks.map(({ task: t, i }) => html`<details key=${i} class="ext-ask-prompt" open=${form.tasks.length === 1}>
        <summary>${t.mode === "edit" && html`<small class="muted">edits files · </small>`}${t.prompt.trim().split("\n")[0]}</summary>
        <pre tabindex="0">${t.prompt}${t.cut ? "\n[cut]" : ""}</pre>
        ${form.kinds.length > 1 && html`<label class="ext-field"><span>Not of this kind?</span>
          <select value=${kinds[i]} disabled=${busy} onChange=${e => { const kind = e.currentTarget.value; setKinds(list => list.map((k, n) => n === i ? kind : k)); }}>
            ${form.kinds.map(k => html`<option key=${k.name} value=${k.name} disabled=${!optionsOf(k.name, t.only).length}>${k.name}</option>`)}
          </select></label>`}
      </details>`)}
    </div>`)}
    <div class="approval-actions">
      <button type="button" class="allow" disabled=${busy || groups.some(g => !g.options.length)} onClick=${start}>Start</button>
      <button type="button" disabled=${busy} onClick=${() => onAnswer(false)}>Deny</button>
    </div>
  </div>`;
}
