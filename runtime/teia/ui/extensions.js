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

// One choice among the options of a kind, for one task or for all of a group. Outside WorkersForm: defined
// there it would be remounted on every render and lose the focus.
function WorkerPicker({ kind, scope, options, selected, isSuggested, always, busy, onSelect, onAlways }) {
  return html`<div class="ext-ask-options" role="radiogroup" aria-label=${`Agent, model and effort for ${kind}, ${scope}`}>
      ${options.map((o, j) => html`<button type="button" key=${j} role="radio" aria-checked=${j === selected} disabled=${busy}
        class=${"pill" + (j === selected ? " active" : "")} title=${o.model || "Its default model"} onClick=${() => onSelect(j)}>
        <${AgentIcon} agent=${o.agent} /><span class="pill-text">${optionLabel(o)}</span>${isSuggested(o) && html`<small>suggested</small>`}
      </button>`)}
    </div>
    <label class="ext-always"><input type="checkbox" aria-label=${`Always use it for ${kind}, ${scope}`} checked=${always} disabled=${busy}
      onChange=${e => onAlways(e.currentTarget.checked)} /><span>Always use it for ${kind}</span></label>`;
}

// The question before workers start. form: the view of service/model_filter.lua. onAnswer(allow, picks).
export function WorkersForm({ form, busy, onAnswer }) {
  const [kinds, setKinds] = useState(() => form.tasks.map(t => t.kind)); // of each task: it can be moved to another
  const [chosen, setChosen] = useState({}); // task -> option
  const [sameFor, setSameFor] = useState({}); // group -> one choice for all its tasks
  const [shared, setShared] = useState({}); // group -> option
  // kind -> who ticked "Always": a task or a group. One owner, as a kind keeps only one.
  const [alwaysByKind, setAlwaysByKind] = useState({});
  const optionsOf = (kind, only) => {
    const found = form.kinds.find(k => k.name === kind);
    return found ? found.options.filter(o => !only || o.agent === only) : [];
  };
  const isAsked = (task, o) => o.agent === (task.agent || "") && o.model === (task.model || "") && (!task.effort || o.effort === task.effort);
  // Tasks of a kind are shown together. Those that go on with a session keep its agent, so they are apart.
  const groups = [];
  form.tasks.forEach((task, i) => {
    const key = kinds[i] + "\n" + (task.only || "");
    let g = groups.find(g => g.key === key);
    if (!g) groups.push(g = { key, kind: kinds[i], only: task.only, options: optionsOf(kinds[i], task.only), tasks: [] });
    g.tasks.push({ task, i });
  });
  for (const g of groups) {
    const suggested = g.options.findIndex(o => g.tasks.some(({ task }) => isAsked(task, o)));
    Object.assign(g, { same: !!sameFor[g.key], option: shared[g.key] ?? Math.max(0, suggested) });
  }
  const optionOf = (g, i) => g.same ? g.option : chosen[i] ?? Math.max(0, g.options.findIndex(o => isAsked(form.tasks[i], o)));
  const setAlways = (kind, owner, on) => setAlwaysByKind(all => ({ ...all, [kind]: on ? owner : undefined }));
  // "Always" was ticked for what the user saw then, so it does not pass to the other way of choosing.
  const toggleSame = (g, on) => {
    setSameFor(all => ({ ...all, [g.key]: on }));
    if (on) setShared(all => ({ ...all, [g.key]: g.option })); // stays if tasks leave the group
    const owner = alwaysByKind[g.kind];
    if (owner === g.key || g.tasks.some(t => t.i === owner)) setAlways(g.kind, owner, false);
  };
  // In another kind the options are others.
  const move = (i, kind) => {
    if (alwaysByKind[kinds[i]] === i) setAlways(kinds[i], i, false);
    setChosen(all => ({ ...all, [i]: undefined }));
    setKinds(list => list.map((k, n) => n === i ? kind : k));
  };
  const start = () => onAnswer(true, form.tasks.map((_, i) => {
    const g = groups.find(g => g.tasks.some(t => t.i === i)), o = g.options[optionOf(g, i)];
    return { kind: g.kind, agent: o.agent, model: o.model, ...(o.effort ? { effort: o.effort } : {}), always: alwaysByKind[g.kind] === (g.same ? g.key : i) };
  }));
  return html`<div class="ext-ask">
    ${groups.map(g => html`<div key=${g.key} class="ext-ask-task" role="group" aria-label=${g.kind}>
      <div class="ext-ask-kind"><b>${g.kind}</b><small class="muted">${plural(g.tasks.length, "task")}${g.only ? `, goes on with ${agentLabel(g.only)}` : ""}</small>
        ${g.tasks.length > 1 && html`<label class="ext-always"><input type="checkbox" checked=${g.same} disabled=${busy}
          onChange=${e => toggleSame(g, e.currentTarget.checked)} /><span>Use the same for all ${g.tasks.length} tasks</span></label>`}
      </div>
      ${g.same && html`<${WorkerPicker} kind=${g.kind} scope="all tasks" options=${g.options} selected=${g.option} busy=${busy}
        isSuggested=${o => g.tasks.some(({ task }) => isAsked(task, o))} onSelect=${j => setShared(all => ({ ...all, [g.key]: j }))}
        always=${alwaysByKind[g.kind] === g.key} onAlways=${on => setAlways(g.kind, g.key, on)} />`}
      ${g.tasks.map(({ task: t, i }) => html`<div key=${i} class="ext-ask-one">
        <details class="ext-ask-prompt" open=${form.tasks.length === 1}>
          <summary>${t.mode === "edit" && html`<small class="muted">edits files · </small>`}${t.prompt.trim().split("\n")[0]}</summary>
          <pre tabindex="0">${t.prompt}${t.cut ? "\n[cut]" : ""}</pre>
          ${form.kinds.length > 1 && html`<label class="ext-field"><span>Not of this kind?</span>
            <select value=${kinds[i]} disabled=${busy} onChange=${e => move(i, e.currentTarget.value)}>
              ${form.kinds.map(k => html`<option key=${k.name} value=${k.name} disabled=${!optionsOf(k.name, t.only).length}>${k.name}</option>`)}
            </select></label>`}
        </details>
        ${!g.same && html`<${WorkerPicker} kind=${g.kind} scope=${"task " + (i + 1)} options=${g.options} selected=${optionOf(g, i)} busy=${busy}
          isSuggested=${o => isAsked(t, o)} onSelect=${j => setChosen(all => ({ ...all, [i]: j }))}
          always=${alwaysByKind[g.kind] === i} onAlways=${on => setAlways(g.kind, i, on)} />`}
      </div>`)}
    </div>`)}
    <div class="approval-actions">
      <button type="button" class="allow" disabled=${busy || groups.some(g => !g.options.length)} onClick=${start}>Start</button>
      <button type="button" disabled=${busy} onClick=${() => onAnswer(false)}>Deny</button>
    </div>
  </div>`;
}
