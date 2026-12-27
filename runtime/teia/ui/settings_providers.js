// Providers tab of Settings.
import { html } from "./vendor/preact.js";

export function ProvidersPane({ title, data }) {
  const providers = (data && data.providers) || [], defaultModel = data && data.default_model;
  return html`<div class="settings-section settings-section-list">
    <div class="settings-section-head">
      <h3>${title}</h3>
      <span class="settings-summary-pill" title=${defaultModel || "No default model configured"}>
        <span class="settings-summary-label">Default</span>
        <code>${defaultModel || "none"}</code>
      </span>
    </div>

    ${!data
      ? html`<div class="settings-empty">Loading providers...</div>`
      : providers.length === 0
      ? html`<div class="settings-empty">No providers configured.</div>`
      : html`<div class="settings-list">
        ${providers.map(p => html`<div key=${p.name} class="settings-item">
          <div class="settings-item-head">
            <b>${p.name}</b>
            <span class=${p.ready ? "settings-pill ok" : "settings-pill warn"}>
              ${p.ready ? "ready" : (p.key_env ? `needs ${p.key_env}` : "needs key")}
            </span>
            ${p.model && html`<code class="settings-item-model" title=${p.model}>${p.model}</code>`}
          </div>
          ${p.base_url && html`<div class="settings-item-url" title=${p.base_url}>${p.base_url}</div>`}
          ${p.description && html`<div class="settings-item-desc">${p.description}</div>`}
        </div>`)}
      </div>`}

    <small class="settings-hint settings-footer-hint">Configure providers in ~/.config/teia/config.lua and API keys in ~/.config/teia/secrets.env.</small>
  </div>`;
}
