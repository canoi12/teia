// Plugins tab of Settings: which local plugins are installed, and which the user approved.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { forgetToolCosts } from "./chat.js";

const PILLS = { approved: "settings-pill ok", pending: "settings-pill muted", problem: "settings-pill muted" };
const short = (h) => (h ? h.slice(0, 12) : "");
// A permission the approved record did not have yet: the page marks what an update asks beyond it.
const isNewPermission = (review, p) => {
  const prev = review.previous;
  return !!(prev && Array.isArray(prev.permissions) && !prev.permissions.includes(p));
};

export function PluginsPane({ title, data, onError, onSaved }) {
  const [plugins, setPlugins] = useState(null);
  const [native, setNative] = useState([]);
  const [busy, setBusy] = useState("");
  const [open, setOpen] = useState("");
  const [review, setReview] = useState(null);
  const seq = useRef(0);
  const rseq = useRef(0);

  const load = async () => {
    const mine = ++seq.current;
    try {
      const r = await api("/api/plugins");
      if (seq.current === mine) {
        setPlugins(Array.isArray(r.plugins) ? r.plugins : []);
        setNative(Array.isArray(r.native) ? r.native : []);
      }
    } catch (e) {
      if (seq.current === mine) { setPlugins([]); onError(e.message); }
    }
  };
  // data changes when Settings is refreshed.
  useEffect(() => { load(); }, [data]);

  const show = async (id) => {
    if (open === id) { setOpen(""); setReview(null); return; }
    setOpen(id);
    setReview(null);
    onError("");
    const mine = ++rseq.current;
    try {
      const r = await api(`/api/plugins/${encodeURIComponent(id)}/review`);
      if (rseq.current === mine) setReview(r);
    } catch (e) {
      if (rseq.current === mine) onError(e.message);
    }
  };

  const act = async (id, what, body) => {
    setBusy(id);
    onError("");
    try {
      await api(`/api/plugins/${encodeURIComponent(id)}/${what}`, body);
      // Approving or revoking changes the tool groups the composer may offer: drop the cached list.
      forgetToolCosts();
      onSaved();
    } catch (e) {
      onError(e.message);
    }
    setOpen("");
    setReview(null);
    await load();
    setBusy("");
  };

  return html`<div class="settings-section settings-section-list">
    <div class="settings-section-head">
      <h3>${title}</h3>
    </div>
    <small class="settings-hint">Install by copying a folder to <code>${"<config dir>/plugins/<id>/"}</code> with
      plugin.json, view.html, and an optional SKILL.md, tools/ or rules/ folder, then review and approve it here.
      A change on disk asks again.</small>

    ${native.length > 0 && html`<div class="settings-list">
      ${native.map(n => html`<div key=${n.id} class="settings-item">
        <div class="settings-item-head">
          <b>${n.title}</b>
          <code>${n.id}</code>
          <span class="settings-pill ok">built in</span>
          ${n.hook && html`<span class="settings-pill muted">${"on: " + n.hook}</span>`}
        </div>
        ${n.description && html`<div class="settings-item-desc">${n.description}</div>`}
        ${n.group && html`<div class="settings-meta">${"tool group " + n.group}</div>`}
        ${n.skill && html`<div class="settings-meta">${"skill " + n.skill}</div>`}
        ${Array.isArray(n.rules) && n.rules.length > 0 && html`<div class="settings-meta">${"rules (" + n.rules.length + "): " + n.rules.join(", ")}</div>`}
        <div class="settings-meta">Ships with teia; always trusted, never approved or revoked.</div>
      </div>`)}
    </div>`}

    ${plugins === null
      ? html`<div class="settings-empty">Loading plugins...</div>`
      : plugins.length === 0
      ? html`<div class="settings-empty">No installed plugins found.</div>`
      : html`<div class="settings-list">
        ${plugins.map(a => html`<div key=${a.id} class="settings-item">
          <div class="settings-item-head">
            <b>${a.title}</b>
            <code>${a.id}</code>
            ${a.version && html`<span class="settings-count">${a.version}</span>`}
            <span class=${PILLS[a.state] || "settings-pill muted"}>${a.state}</span>
            <button type="button" class="explorer-btn settings-item-count" disabled=${!!busy} onClick=${() => show(a.id)}>
              ${open === a.id ? "Close" : "Review"}
            </button>
            ${a.state === "approved" && html`<button type="button" class="explorer-btn" disabled=${!!busy}
              onClick=${() => act(a.id, "revoke")}>Revoke</button>`}
          </div>
          ${a.description && html`<div class="settings-item-desc">${a.description}</div>`}
          ${a.problem && html`<div class="settings-err">${a.problem}</div>`}
          ${open === a.id && html`<div>
            ${review === null
              ? html`<div class="settings-empty">Loading review...</div>`
              : html`<div>
                ${review.problem && html`<div class="settings-err">${review.problem}</div>`}
                ${review.description && html`<div class="settings-item-desc">${review.description}</div>`}
                <div class="settings-meta">${"checksum " + short(review.checksum)}</div>
                ${(review.files || []).map(f => html`<div key=${f.name} class="settings-meta">
                  ${f.name + " — " + f.size + " bytes — " + short(f.sha256)}</div>`)}
                ${(review.permissions || []).length > 0 && html`<div class="settings-meta">permissions</div>`}
                ${(review.permissions || []).map(p => html`<div key=${p} class="settings-meta">
                  ${p}${isNewPermission(review, p) && html` <span class="settings-pill muted">new</span>`}</div>`)}
                <div class="settings-meta">manifest</div>
                <pre class="explorer-code">${review.manifest || ""}</pre>
                ${review.skill && html`<div class="settings-meta">SKILL.md</div>`}
                ${review.skill && html`<pre class="explorer-code">${review.skill}</pre>`}
                ${review.view && html`<div class="settings-meta">view</div>`}
                ${review.view && html`<pre class="explorer-code">${review.view}</pre>`}
                ${(review.tools || []).map(t => html`<div key=${t.name}>
                  <div class="settings-meta">${"tool " + t.name + " (" + t.access + ")"}</div>
                  <pre class="explorer-code">${t.json}</pre>
                  <pre class="explorer-code">${t.code}</pre>
                  <pre class="explorer-code">${t.test}</pre>
                </div>`)}
                ${(review.rules || []).map(r => html`<div key=${r.id}>
                  <div class="settings-meta">${"rule " + r.title + " (" + r.id + ", on " + r.on + ")"}</div>
                  <div class="settings-meta">${r.file}</div>
                  ${(r.settings || []).map(f => html`<div key=${f.key} class="settings-meta">
                    ${"settings " + f.key + " (" + f.type + (f.label ? ", " + f.label : "") + ", default " + JSON.stringify(f.default)
                      + (Array.isArray(f.options) && f.options.length ? ", options " + f.options.join(", ") : "") + ")"}</div>`)}
                  <pre class="explorer-code">${r.code}</pre>
                </div>`)}
                ${!review.problem && review.state !== "approved" && html`<button type="button" class="explorer-btn primary"
                  disabled=${!!busy} onClick=${() => act(a.id, "approve", { checksum: review.checksum })}>
                  Install what I reviewed
                </button>`}
              </div>`}
          </div>`}
        </div>`)}
      </div>`}
  </div>`;
}
