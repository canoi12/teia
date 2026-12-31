// Extensions on the canvas: the forms of the model filter and of the worker picker, and the questions they ask
// before workers start.
import { html, useState } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { AgentIcon, AgentSelect, EffortPicker, ModelPicker, effortOf, shortModel, useAgentModels } from "./picker.js";

const MAX_TYPES = 8; // as in service/model_filter.lua
const MAX_PICK_KINDS = 12; // as in service/worker_pick.lua
const agentLabel = agent => agent === "aranha" ? "Aranha" : agent;
const optionLabel = o => `${agentLabel(o.agent)} · ${o.model ? shortModel(o.model) : "its default model"}${o.effort ? ` · ${o.effort}` : ""}`;
// ACP has three states: absent keeps what the request asked for, true runs the worker over ACP, false on its CLI.
const acpOf = v => v === true ? true : v === false ? false : undefined;
const pickLabel = o => optionLabel(o) + (acpOf(o.acp) === true ? " · ACP" : acpOf(o.acp) === false ? " · CLI" : "");
const plural = (n, what) => `${n} ${what}${n === 1 ? "" : "s"}`;

const typesOf = block => (block.meta && block.meta.settings && Array.isArray(block.meta.settings.types)) ? block.meta.settings.types : [];
// Off where it is, by the user: it keeps its settings and its place.
export const isPaused = block => !!block.meta && block.meta.off === true;
export const isConnected = block => !(block.parent_key || "").startsWith("workspace:");

// What the closed block says.
export function extensionSummary(block) {
  if (isPaused(block)) return "Off: does nothing until you turn it on";
  const types = typesOf(block), picker = !!block.meta && block.meta.type === "worker-pick";
  // The worker picker has kinds only: who works is chosen at each request.
  const ready = picker ? types : types.filter(t => Array.isArray(t.options) && t.options.length);
  if (!ready.length) return picker ? "Add a kind of task to turn it on" : "Choose the models to turn it on";
  return (!isConnected(block) ? "Off: choose where it works" : `Asks before each worker: ${plural(ready.length, "kind")} of task`);
}

// Where an extension works: nowhere, the whole workspace, a bot, or one conversation of it.
function WorksOn({ block, bots, chats, busy, onChange }) {
  const parent = !isConnected(block) ? "" : block.parent_key;
  const places = [
    ...bots.map(b => [`bot:${b.id}`, `Every conversation of ${b.name}`]),
    ...Object.entries(chats).filter(([key]) => /^chat:\d+$/.test(key)).map(([key, c]) => [key, `Conversation: ${(c && c.title) || key.slice(5)}`]),
  ];
  if (parent && !parent.startsWith("all:") && !places.some(([key]) => key === parent)) places.push([parent, "A conversation that is closed"]);
  return html`<label class="ext-field"><span>Works on</span>
    <select value=${parent} disabled=${busy} onChange=${e => onChange({ parent_key: e.currentTarget.value })}>
      <option value="">Nothing (off)</option>
      <option value=${"all:" + block.workspace_id}>The whole workspace</option>
      ${places.map(([key, label]) => html`<option key=${key} value=${key}>${label}</option>`)}
    </select>
  </label>`;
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
  return html`<form class="ext-form" onSubmit=${save}>
    <${WorksOn} block=${block} bots=${bots} chats=${chats} busy=${busy} onChange=${run} />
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

// The settings of a worker picker: the kinds of task it tells apart, and where it works. Who works is not set
// here: that is chosen at each request, from the recent choices of the kind or assembled then. Nothing is stored
// until Save.
export function WorkerPickForm({ block, bots, chats = {}, act }) {
  const [draft, setDraft] = useState(null), [busy, setBusy] = useState(false), [problem, setProblem] = useState("");
  const types = draft || typesOf(block);
  const edit = next => { setDraft(next); setProblem(""); };
  const patch = (i, change) => edit(types.map((t, n) => n === i ? { ...t, ...change } : t));
  const run = async change => {
    setBusy(true); setProblem("");
    try { await act.updateExtension(block.id, change); return true; } catch (e) { setProblem(e.message); return false; } finally { setBusy(false); }
  };
  // "always" is set in the answer to the question. Here it can only be cleared, at once.
  const askEveryTime = i => {
    const next = types.map((t, n) => n === i ? { ...t, always: null } : t);
    if (draft) edit(next); else run({ settings: { types: next } });
  };
  const save = async e => {
    e.preventDefault();
    const clean = types.map(t => ({ name: t.name, when: t.when,
      ...(t.always && typeof t.always === "object" ? { always: t.always } : {}) }));
    if (!busy && await run({ settings: { types: clean } })) setDraft(null);
  };
  return html`<form class="ext-form" onSubmit=${save}>
    <${WorksOn} block=${block} bots=${bots} chats=${chats} busy=${busy} onChange=${run} />
    <p class="hint">Before Aranha starts a worker there, it says the kind of the task and you choose who does it: agent, model, effort and ACP, from the recent choices of that kind or assembled right then. Nothing is chosen here in advance.</p>
    ${types.map((t, i) => html`<fieldset key=${i} class="ext-type">
      <div class="ext-type-head">
        <input type="text" value=${t.name} maxlength="40" placeholder="Kind of task" aria-label="Kind of task" onInput=${e => patch(i, { name: e.currentTarget.value })} />
        <button type="button" class="icon" aria-label=${`Remove the kind ${t.name}`} title="Remove this kind" onClick=${() => edit(types.filter((_, n) => n !== i))}><${Svg} name="trash" size=${13} /></button>
      </div>
      <input type="text" value=${t.when} maxlength="200" placeholder="When a task is of this kind: Aranha decides by it" aria-label=${`When a task is of the kind ${t.name}`} onInput=${e => patch(i, { when: e.currentTarget.value })} />
      ${t.always && typeof t.always === "object" && html`<div class="ext-always-line">
        <small class="muted" title="Marked in the answer to the question">Starts without asking: ${pickLabel(t.always)}</small>
        <button type="button" class="link" disabled=${busy} onClick=${() => askEveryTime(i)}>Ask every time</button>
      </div>`}
    </fieldset>`)}
    ${types.length < MAX_PICK_KINDS && html`<button type="button" class="link" onClick=${() => edit([...types, { name: "", when: "" }])}>+ Kind of task</button>`}
    ${problem && html`<div class="problem" role="alert">${problem}</div>`}
    ${draft && html`<div class="approval-actions">
      <button type="submit" class="allow" disabled=${busy}>${busy ? "Saving..." : "Save"}</button>
      <button type="button" disabled=${busy} onClick=${() => { setDraft(null); setProblem(""); }}>Discard</button>
    </div>`}
  </form>`;
}

const knownAgent = (agents, name) => !!name && agents.some(a => a.name === name);
const hasAcp = (agents, name) => { const a = agents.find(x => x.name === name); return !!(a && a.acp === true); };
// ACP only where the agent has it: anywhere else it goes back to what the request asked for.
const withAcp = (pick, agents) => pick && pick.acp === true && !hasAcp(agents, pick.agent) ? { ...pick, acp: undefined } : pick;
const pickValid = (pick, agents, only) => !!pick && knownAgent(agents, pick.agent) && (!only || pick.agent === only)
  && !(pick.acp === true && !hasAcp(agents, pick.agent));
const samePick = (a, b) => a.agent === b.agent && (a.model || "") === (b.model || "") && (a.effort || "") === (b.effort || "")
  && acpOf(a.acp) === acpOf(b.acp);

// What a choice starts as: the suggestion of the model that delegates when it can run here, for a task that goes
// on with a session its agent, else the first agent there is.
function firstPick(task, only, agents) {
  const fits = name => knownAgent(agents, name) && (!only || name === only);
  const s = (task && task.suggestion) || {};
  if (s.valid === true && fits(s.agent)) {
    return withAcp({ agent: s.agent, model: s.model || "", effort: s.effort || "", acp: acpOf(s.acp) }, agents);
  }
  const agent = only && fits(only) ? only : (agents[0] && agents[0].name) || "";
  return agent ? { agent, model: "", effort: "", acp: undefined } : null;
}

// The choices already made for a kind, those that just failed last. A task that goes on with a session keeps its agent.
const recentOf = (kinds, kind, only) => {
  const found = kinds.find(k => k.name === kind);
  const list = found && Array.isArray(found.recent) ? found.recent : [];
  return only ? list.filter(r => r.agent === only) : list;
};

// What the model that delegates proposed, said quietly: it is where the choice starts, not a choice.
function Suggested({ suggestion }) {
  const s = suggestion || {};
  if (!s.agent && !s.note) return null;
  const label = s.agent ? pickLabel({ agent: s.agent, model: s.model || "", effort: s.effort || "", acp: acpOf(s.acp) }) : "";
  const text = s.valid === false ? `Suggested ${s.agent ? `"${s.agent}"` : "choice"} (unavailable)` : `Suggested: ${label}`;
  return html`<small class="muted ext-suggest" title=${s.note || ""}>${text}${s.note ? ` — ${s.note}` : ""}</small>`;
}

const ACP_STATES = [[undefined, "Auto", "Keeps what the request asked for"], [true, "ACP", "Runs the worker over ACP"], [false, "CLI", "Runs it on the agent's own CLI"]];

// Who does one task, or all the tasks of a group: a recent choice of its kind, or an agent, model, effort and ACP
// assembled here. Outside WorkerPickAsk: defined there it would be remounted on every render and lose the focus.
function PickPicker({ kind, scope, pick, agents, recent, only, catalog, refreshModels, busy, always, onPick, onAlways }) {
  const chosen = pick || { agent: "", model: "", effort: "", acp: undefined };
  const agent = chosen.agent, aranha = agent === "aranha";
  const own = useAgentModels(aranha || !agent ? "" : agent), entry = own.entry || {};
  const efforts = aranha ? catalog && catalog.efforts : entry.efforts, usual = (aranha ? catalog && catalog.default : entry.default) || "";
  const levels = model => (effortOf(efforts, model || usual) || { levels: [] }).levels;
  const info = agents.find(a => a.name === agent);
  const fixed = only || (agents.length === 1 ? agents[0].name : "");
  const set = change => onPick({ ...chosen, ...change });
  // Another agent takes other models and efforts, and may not take ACP at all.
  const toAgent = name => onPick({ agent: name, model: "", effort: "", acp: undefined });
  // The effort stays only if the other model has it too.
  const toModel = model => set({ model, ...(chosen.effort && !levels(model).includes(chosen.effort) ? { effort: "" } : {}) });
  return html`<div class="ext-pick">
    ${recent.length > 0 && html`<div class="ext-ask-options" role="radiogroup" aria-label=${`Recent choices for ${kind}, ${scope}`}>
      ${recent.map((r, j) => {
        const on = samePick(chosen, r);
        return html`<button type="button" key=${j} role="radio" aria-checked=${on} disabled=${busy}
          class=${"pill" + (on ? " active" : "")} title=${r.model || "Its default model"}
          onClick=${() => onPick({ agent: r.agent, model: r.model || "", effort: r.effort || "", acp: acpOf(r.acp) })}>
          <${AgentIcon} agent=${r.agent} /><span class="pill-text">${pickLabel(r)}</span>${r.last_failed && html`<small class="ext-failed">last failed</small>`}
        </button>`;
      })}
    </div>`}
    <div class="ext-option">
      ${fixed
        ? html`<span class="pill locked" title=${only ? `This task goes on with ${agentLabel(agent)}` : `The only agent here: ${agentLabel(agent)}`}>
            <${AgentIcon} agent=${agent} /><span class="pill-text">${agentLabel(agent)}</span></span>`
        : html`<${AgentSelect} down value=${aranha ? "" : agent} agents=${agents} onSelect=${a => toAgent(a || "aranha")} />`}
      ${aranha
        ? html`<${ModelPicker} key="aranha" down value=${chosen.model} models=${catalog && catalog.models} loading=${catalog && catalog.loading}
            onRefresh=${refreshModels} label="Model" defaultLabel="Its default model" onSelect=${toModel} />`
        : agent && html`<${ModelPicker} key=${agent} down value=${chosen.model} models=${entry.models} providers=${entry.providers}
            loading=${own.loading} error=${own.error} listable=${own.entry ? entry.listable : true} onRefresh=${own.refresh}
            label="Model" defaultLabel="Its default model" onSelect=${toModel} />`}
      ${levels(chosen.model).length > 0
        ? html`<${EffortPicker} down agent=${agentLabel(agent)} value=${chosen.effort || ""} efforts=${efforts} model=${chosen.model || usual}
            onSelect=${effort => set({ effort: effort || "" })} />`
        : chosen.effort && html`<small class="muted">${chosen.effort}</small>`}
    </div>
    ${info && info.acp === true && html`<div class="ext-ask-options" role="radiogroup" aria-label=${`ACP or CLI for ${kind}, ${scope}`}>
      ${ACP_STATES.map(([value, label, title]) => html`<button type="button" key=${label} role="radio"
        aria-checked=${acpOf(chosen.acp) === value} disabled=${busy} title=${title}
        class=${"pill" + (acpOf(chosen.acp) === value ? " active" : "")} onClick=${() => set({ acp: value })}>${label}</button>`)}
    </div>`}
    <label class="ext-always"><input type="checkbox" aria-label=${`Always use it for ${kind}, ${scope}`} checked=${always} disabled=${busy}
      onChange=${e => onAlways(e.currentTarget.checked)} /><span>Always use it for ${kind}</span></label>
  </div>`;
}

// The question of the worker picker, before workers start. form: the view of service/worker_pick.lua.
// onAnswer(allow, picks): one choice per task, in the order of form.tasks.
export function WorkerPickAsk({ form, catalog, refreshModels, busy, onAnswer }) {
  const agents = Array.isArray(form.agents) ? form.agents : [];
  const allKinds = Array.isArray(form.kinds) ? form.kinds : [];
  const tasks = Array.isArray(form.tasks) ? form.tasks : [];
  const [moved, setMoved] = useState(() => tasks.map(t => t.kind)); // the kind of each task: it can change
  const [chosen, setChosen] = useState({}); // task -> its choice
  const [sameFor, setSameFor] = useState({}); // group -> one choice for all its tasks
  const [shared, setShared] = useState({}); // group -> that choice
  // kind -> who ticked "Always": a task or a group. One owner, as a kind keeps only one.
  const [alwaysByKind, setAlwaysByKind] = useState({});
  // Tasks of a kind are shown together. Those that go on with a session keep its agent, so they are apart.
  const groups = [];
  tasks.forEach((task, i) => {
    const kind = moved[i] || task.kind, key = kind + "\n" + (task.only || "");
    let g = groups.find(g => g.key === key);
    if (!g) groups.push(g = { key, kind, only: task.only || "", recent: recentOf(allKinds, kind, task.only), tasks: [] });
    g.tasks.push({ task, i });
  });
  for (const g of groups) g.same = !!sameFor[g.key];
  const pickOf = (g, i) => {
    if (g.same) return shared[g.key] !== undefined ? shared[g.key] : firstPick(g.tasks[0].task, g.only, agents);
    return Object.prototype.hasOwnProperty.call(chosen, i) ? chosen[i] : firstPick(tasks[i], g.only, agents);
  };
  const setAlways = (kind, owner, on) => setAlwaysByKind(all => ({ ...all, [kind]: on ? owner : undefined }));
  // "Always" was ticked for what the user saw then, so it does not pass to the other way of choosing.
  const toggleSame = (g, on) => {
    if (on) setShared(all => ({ ...all, [g.key]: pickOf(g, g.tasks[0].i) }));
    setSameFor(all => ({ ...all, [g.key]: on }));
    const owner = alwaysByKind[g.kind];
    if (owner === g.key || g.tasks.some(t => t.i === owner)) setAlways(g.kind, owner, false);
  };
  // In another kind the recents are others, so the choice starts again.
  const move = (i, kind) => {
    const was = moved[i] || tasks[i].kind;
    if (alwaysByKind[was] === i) setAlways(was, i, false);
    setChosen(all => { const next = { ...all }; delete next[i]; return next; });
    setMoved(list => list.map((k, n) => n === i ? kind : k));
  };
  const ready = groups.every(g => g.same
    ? pickValid(pickOf(g, g.tasks[0].i), agents, g.only)
    : g.tasks.every(({ i }) => pickValid(pickOf(g, i), agents, g.only)));
  const start = () => onAnswer(true, tasks.map((task, i) => {
    const g = groups.find(x => x.tasks.some(t => t.i === i)), p = pickOf(g, i) || {};
    const always = alwaysByKind[g.kind] === (g.same ? g.key : i);
    return { kind: g.kind, agent: p.agent, model: p.model || "",
      ...(p.effort ? { effort: p.effort } : {}),
      ...(p.acp === true || p.acp === false ? { acp: p.acp } : {}),
      ...(always ? { always: true } : {}) };
  }));
  return html`<div class="ext-ask">
    ${groups.map(g => html`<div key=${g.key} class="ext-ask-task" role="group" aria-label=${g.kind}>
      <div class="ext-ask-kind"><b>${g.kind}</b><small class="muted">${plural(g.tasks.length, "task")}${g.only ? `, goes on with ${agentLabel(g.only)}` : ""}</small>
        ${g.tasks.length > 1 && html`<label class="ext-always"><input type="checkbox" checked=${g.same} disabled=${busy}
          onChange=${e => toggleSame(g, e.currentTarget.checked)} /><span>Use the same for all ${g.tasks.length} tasks</span></label>`}
      </div>
      ${g.same && html`<${PickPicker} kind=${g.kind} scope="all tasks" pick=${pickOf(g, g.tasks[0].i)} agents=${agents} recent=${g.recent}
        only=${g.only} catalog=${catalog} refreshModels=${refreshModels} busy=${busy} always=${alwaysByKind[g.kind] === g.key}
        onPick=${p => setShared(all => ({ ...all, [g.key]: p }))} onAlways=${on => setAlways(g.kind, g.key, on)} />`}
      ${g.tasks.map(({ task: t, i }) => html`<div key=${i} class="ext-ask-one">
        <details class="ext-ask-prompt" open=${tasks.length === 1}>
          <summary>${t.mode === "edit" && html`<small class="muted">edits files · </small>`}${(t.prompt || "").trim().split("\n")[0]}</summary>
          <pre tabindex="0">${t.prompt}${t.cut ? "\n[cut]" : ""}</pre>
          ${allKinds.length > 1 && html`<label class="ext-field"><span>Not of this kind?</span>
            <select value=${moved[i] || t.kind} disabled=${busy} onChange=${e => move(i, e.currentTarget.value)}>
              ${allKinds.map(k => html`<option key=${k.name} value=${k.name}>${k.name}</option>`)}
            </select></label>`}
        </details>
        <${Suggested} suggestion=${t.suggestion} />
        ${!g.same && html`<${PickPicker} kind=${g.kind} scope=${"task " + (i + 1)} pick=${pickOf(g, i)} agents=${agents} recent=${g.recent}
          only=${g.only} catalog=${catalog} refreshModels=${refreshModels} busy=${busy} always=${alwaysByKind[g.kind] === i}
          onPick=${p => setChosen(all => ({ ...all, [i]: p }))} onAlways=${on => setAlways(g.kind, i, on)} />`}
      </div>`)}
    </div>`)}
    <div class="approval-actions">
      <button type="button" class="allow" disabled=${busy || !ready} onClick=${start}>Start</button>
      <button type="button" disabled=${busy} onClick=${() => onAnswer(false)}>Deny</button>
    </div>
  </div>`;
}
