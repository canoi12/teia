// The form of a rule type a plugin contributes. It has no hand-written form: one control per field the
// plugin declared, saved whole through the extension block. Nothing is stored until Save.
import { html, useState } from "./vendor/preact.js";
import { isConnected } from "./extensions.js";

const settingsOf = block => (block.meta && typeof block.meta.settings === "object" && block.meta.settings) || {};

const labelOf = f => f.label || f.key;

// What the block holds, or the declared default. One fresh object, so a field the block does not have yet
// starts from its declaration.
function shown(fields, settings) {
  const out = {};
  for (const f of fields) {
    const v = settings[f.key];
    out[f.key] = v === undefined || v === null ? f.default : v;
  }
  return out;
}

// What the form sends back: a list is one item per line; a number stays a number; the rest as typed.
// A field the user did not touch carries its stored value, which for a list is already an array: keep its
// items instead of stringifying them into one. A number that does not parse keeps the declared default.
function collect(fields, values) {
  const out = {};
  for (const f of fields) {
    const v = values[f.key];
    if (f.type === "list") out[f.key] = (Array.isArray(v) ? v : String(v ?? "").split("\n"))
      .map(s => String(s).trim()).filter(Boolean);
    else if (f.type === "number") {
      if (v === "" || v === null || v === undefined) { out[f.key] = f.default; continue; }
      const n = Number(v);
      out[f.key] = Number.isFinite(n) ? n : f.default;
    }
    else out[f.key] = v === undefined || v === null ? f.default : v;
  }
  return out;
}

const asText = v => Array.isArray(v) ? v.join(", ")
  : v !== null && typeof v === "object" ? JSON.stringify(v) : String(v ?? "");

// One declared field. An unknown type is shown, never acted on: a plugin may be newer than this page.
function Field({ f, value, disabled, onChange }) {
  const label = labelOf(f);
  if (f.type === "boolean") return html`<label class="ext-field"><input type="checkbox" checked=${!!value}
    disabled=${disabled} onChange=${e => onChange(e.currentTarget.checked)} /><span>${label}</span></label>`;
  if (f.type === "select") return html`<label class="ext-field"><span>${label}</span>
    <select value=${value} disabled=${disabled} onChange=${e => onChange(e.currentTarget.value)}>
      ${(f.options || []).map(o => html`<option key=${o} value=${o}>${o}</option>`)}
    </select></label>`;
  if (f.type === "number") return html`<label class="ext-field"><span>${label}</span>
    <input type="number" value=${value ?? ""} disabled=${disabled} onInput=${e => onChange(e.currentTarget.value)} /></label>`;
  if (f.type === "text") return html`<label class="ext-field"><span>${label}</span>
    <input type="text" value=${value ?? ""} disabled=${disabled} onInput=${e => onChange(e.currentTarget.value)} /></label>`;
  if (f.type === "list") return html`<label class="flow-code"><span>${label}</span>
    <textarea rows="3" spellcheck="false" placeholder="One item per line" disabled=${disabled}
      value=${Array.isArray(value) ? value.join("\n") : String(value ?? "")}
      onInput=${e => onChange(e.currentTarget.value)}></textarea></label>`;
  return html`<div class="ext-field"><span>${label}</span>
    <span class="muted" title="This page does not know how to edit this kind of field">${asText(value)}</span></div>`;
}

export function RuleForm({ block, spec, fields, bots = [], chats = {}, act }) {
  const list = Array.isArray(fields) ? fields : (spec && spec.fields) || [];
  const saved = shown(list, settingsOf(block));
  const [draft, setDraft] = useState(null), [busy, setBusy] = useState(false), [problem, setProblem] = useState("");
  const savedParent = isConnected(block) ? (block.parent_key || "") : "";
  const [target, setTarget] = useState(null); // null: its place has not been edited
  const values = draft || saved;
  const set = (key, v) => { setDraft({ ...values, [key]: v }); setProblem(""); };
  const parent = target === null ? savedParent : target;
  const places = [
    ...bots.map(b => [`bot:${b.id}`, `Every conversation of ${b.name}`]),
    ...Object.entries(chats).filter(([key]) => /^chat:\d+$/.test(key)).map(([key, c]) => [key, `Conversation: ${(c && c.title) || key.slice(5)}`]),
  ];
  if (parent && !parent.startsWith("all:") && !places.some(([key]) => key === parent)) places.push([parent, "A conversation that is closed"]);
  const choose = value => { setTarget(value === savedParent ? null : value); setProblem(""); };
  const discard = () => { setDraft(null); setTarget(null); setProblem(""); };
  const edited = () => draft !== null || target !== null;
  const save = async e => {
    e.preventDefault();
    if (!edited() || busy) return;
    setBusy(true);
    setProblem("");
    try {
      await act.updateExtension(block.id, {
        ...(draft !== null ? { settings: collect(list, draft) } : {}),
        ...(target !== null ? { parent_key: target } : {}),
      });
      discard();
    } catch (err) {
      setProblem(err.message);
    } finally {
      setBusy(false);
    }
  };
  return html`<form class="ext-form rule-form" onSubmit=${save}>
    <label class="ext-field"><span>Works on</span>
      <select value=${parent} disabled=${busy} onChange=${e => choose(e.currentTarget.value)}>
        <option value="">Nothing (off)</option>
        <option value=${"all:" + block.workspace_id}>The whole workspace</option>
        ${places.map(([key, label]) => html`<option key=${key} value=${key}>${label}</option>`)}
      </select>
    </label>
    ${list.length === 0 && html`<p class="hint">This rule has nothing to set. It runs with its declared defaults.</p>`}
    ${list.map(f => html`<${Field} key=${f.key} f=${f} value=${values[f.key]} disabled=${busy} onChange=${v => set(f.key, v)} />`)}
    ${problem && html`<div class="problem" role="alert">${problem}</div>`}
    <div class="approval-actions">
      <button type="submit" class="allow" disabled=${busy || !edited()}>${busy ? "Saving..." : "Save"}</button>
      ${edited() && html`<button type="button" disabled=${busy} onClick=${discard}>Discard</button>`}
    </div>
  </form>`;
}
