// teia as an installed app: the service worker, the browser's offer to install it, and its tab in Settings.
import { html, useState, useEffect } from "./vendor/preact.js";
import { REMOTE, api, forgetApps, inApp } from "./api.js";

// One worker for the whole address, /safe/ included, so this path is absolute.
if (navigator.serviceWorker) {
  navigator.serviceWorker.register("/sw.js", { updateViaCache: "none" })
    .catch(e => console.warn("teia: no service worker:", e.message));
}

let offer = null; // the browser's own install dialog, while it can be opened
const listeners = new Set();
const setOffer = e => { offer = e; for (const fn of listeners) fn(); };
addEventListener("beforeinstallprompt", e => { e.preventDefault(); setOffer(e); });
addEventListener("appinstalled", () => setOffer(null));

const day = ms => new Date(ms).toLocaleString([], { dateStyle: "medium", timeStyle: "short" });

function Phones({ onError }) {
  const [data, setData] = useState(null);
  const load = (path, body) => { onError(""); return api(path, body).then(setData, e => onError(e.message)); };
  useEffect(() => { load("/api/phones"); }, []);
  return html`<div class="settings-section">
    <div class="settings-section-head"><h3>Phones</h3></div>
    <small class="settings-hint">A phone reaches this computer through Tailscale, signed in to the same account. To connect one, run <code>teia phone</code> in a terminal. A connected phone can do everything this page can.</small>
    ${data && data.phones.map(p => html`<div key=${p.id} class="phone-row">
      <span><strong>${p.name}</strong><small class="settings-hint">Added ${day(p.added)} · last used ${day(p.seen)}</small></span>
      <button type="button" class="explorer-btn" onClick=${() => load(`/api/phones/${p.id}/remove`, {})}>Remove</button>
    </div>`)}
    ${data && !data.phones.length && html`<p class="settings-hint">No phone is connected.</p>`}
  </div>`;
}

export function InstallPane({ onError }) {
  const [, tick] = useState(0);
  const [note, setNote] = useState("");
  useEffect(() => {
    const fn = () => tick(n => n + 1);
    listeners.add(fn);
    return () => listeners.delete(fn);
  }, []);
  const install = async () => {
    const e = offer;
    setOffer(null); // it opens only once
    await e.prompt();
  };
  const forget = async () => {
    onError(""); setNote("");
    try { await forgetApps(); setNote("Done. Installed apps ask for teia open the next time they open."); } catch (e) { onError(e.message); }
  };
  return html`<div class="settings-form">
    <div class="settings-section">
      <div class="settings-section-head"><h3>Install teia as an app</h3></div>
      <small class="settings-hint">Its own window and icon on this device. teia itself keeps running where it runs now: the app is only the page, always in its current version.</small>
      ${inApp() ? html`<p class="settings-hint">This window is the installed app.</p>`
        : offer ? html`<div><button type="button" class="explorer-btn primary" onClick=${install}>Install</button></div>`
        : html`<p class="settings-hint">Use the install option of the browser, in the address bar or its menu. Chrome, Chromium, Edge and Brave have one; if teia is already installed, they offer to open it instead. On an iPhone, use Share, then Add to Home Screen.</p>`}
    </div>
    ${!REMOTE && html`<${Phones} onError=${onError} />`}
    ${!REMOTE && html`<div class="settings-section">
      <div class="settings-section-head"><h3>Access of installed apps</h3></div>
      <small class="settings-hint">An installed app keeps a key in the browser, so that its icon opens without teia open. Remove it if you no longer trust that browser profile.</small>
      <div><button type="button" class="explorer-btn" onClick=${forget}>Disconnect installed apps</button></div>
      ${note && html`<p class="settings-hint">${note}</p>`}
    </div>`}
  </div>`;
}
