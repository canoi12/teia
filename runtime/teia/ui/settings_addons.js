// Add-ons tab of Settings: which local add-ons are installed, and which the user approved.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";

const PILLS = { approved: "settings-pill ok", pending: "settings-pill muted", problem: "settings-pill muted" };

export function AddonsPane({ title, data, onError }) {
  const [addons, setAddons] = useState(null);
  const [busy, setBusy] = useState("");
  const seq = useRef(0);

  const load = async () => {
    const mine = ++seq.current;
    try {
      const r = await api("/api/addons");
      if (seq.current === mine) setAddons(Array.isArray(r.addons) ? r.addons : []);
    } catch (e) {
      if (seq.current === mine) { setAddons([]); onError(e.message); }
    }
  };
  // data changes when Settings is refreshed.
  useEffect(() => { load(); }, [data]);

  const act = async (id, what) => {
    setBusy(id);
    onError("");
    try {
      await api(`/api/addons/${encodeURIComponent(id)}/${what}`, {});
    } catch (e) {
      onError(e.message);
    }
    await load();
    setBusy("");
  };

  return html`<div class="settings-section settings-section-list">
    <div class="settings-section-head">
      <h3>${title}</h3>
    </div>
    <small class="settings-hint">Install by copying a folder to <code>${"<config dir>/addons/<id>/"}</code> with
      addon.json, view.html and an optional SKILL.md, then approve it here. A change on disk asks again.</small>

    ${addons === null
      ? html`<div class="settings-empty">Loading add-ons...</div>`
      : addons.length === 0
      ? html`<div class="settings-empty">No add-ons found.</div>`
      : html`<div class="settings-list">
        ${addons.map(a => html`<div key=${a.id} class="settings-item">
          <div class="settings-item-head">
            <b>${a.title}</b>
            <code>${a.id}</code>
            ${a.version && html`<span class="settings-count">${a.version}</span>`}
            <span class=${PILLS[a.state] || "settings-pill muted"}>${a.state}</span>
            ${a.state !== "problem" && html`<button type="button"
              class=${"explorer-btn settings-item-count" + (a.state === "approved" ? "" : " primary")}
              disabled=${!!busy} onClick=${() => act(a.id, a.state === "approved" ? "revoke" : "approve")}>
              ${a.state === "approved" ? "Revoke" : "Install"}
            </button>`}
          </div>
          ${a.description && html`<div class="settings-item-desc">${a.description}</div>`}
          ${a.problem && html`<div class="settings-err">${a.problem}</div>`}
        </div>`)}
      </div>`}
  </div>`;
}
