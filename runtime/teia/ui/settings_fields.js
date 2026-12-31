// What the tabs of Settings share: storing preferences, now or with a Save button.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";

// The choices of a step limit per turn (0 means no limit).
export const STEP_LIMITS = ["20", "40", "100", "200", "0"];

// save(patch) stores some preferences and gives the new settings to onSaved. False if it failed.
export function useSave({ onError, onSaved }) {
  const [busy, setBusy] = useState(false);
  const save = async patch => {
    setBusy(true); onError("");
    try { onSaved(await api("/api/settings", patch)); return true; } catch (e) { onError(e.message); return false; } finally { setBusy(false); }
  };
  return [busy, save];
}

// A form with its Save button. toPatch gives what to store, or throws what is wrong with it. draft holds what
// was edited and not saved; Settings keeps it while other tabs are open.
export function SaveForm({ cls, draft, onDraft, toPatch, disabled, onError, onSaved, children }) {
  const [busy, save] = useSave({ onError, onSaved }), [saved, setSaved] = useState(false), timer = useRef();
  useEffect(() => () => clearTimeout(timer.current), []);
  const submit = async e => {
    e.preventDefault();
    if (busy) return;
    clearTimeout(timer.current);
    setSaved(false);
    let patch;
    try { patch = toPatch(); } catch (err) { onError(err.message); return; }
    if (!await save(patch)) return;
    onDraft(null);
    setSaved(true);
    timer.current = setTimeout(() => setSaved(false), 2500);
  };
  return html`<form class=${cls || "settings-form"} onSubmit=${submit}>
    ${children}
    <div class="settings-actions">
      <button type="submit" class="explorer-btn primary" disabled=${busy || disabled}>${busy ? "Saving..." : "Save"}</button>
      ${saved && !draft && html`<span class="settings-saved" role="status">Saved</span>`}
    </div>
  </form>`;
}

const MANY = 30; // more models than this are searched, not listed

// Chooses one of ids to give it a setting of its own. name: whose models these are.
export function AddModel({ name, what, ids, label = id => id, busy, onAdd }) {
  const text = `Set the ${what} of one model of ${name}`, list = `models-${what}-${name}`;
  if (!ids.length) return null;
  const options = ids.map(id => html`<option key=${id} value=${id}>${label(id)}</option>`);
  return ids.length > MANY ? html`<input class="effort-add" list=${list} placeholder="Set for one model or provider..." disabled=${busy}
      aria-label=${text} onChange=${e => { const id = e.currentTarget.value.trim(); if (ids.includes(id)) { e.currentTarget.value = ""; onAdd(id); } }} />
    <datalist id=${list}>${options}</datalist>`
  : html`<select class="effort-add" aria-label=${text} value="" disabled=${busy}
      onChange=${e => { const id = e.currentTarget.value; e.currentTarget.value = ""; onAdd(id); }}>
      <option value="">Set for one model...</option>
      ${options}
    </select>`;
}
