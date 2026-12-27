// Access from a phone: the QR code that connects one and the list of those connected. The same panel opens
// from the top bar and as a tab of Settings.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { CopyPath } from "./canvas.js";

export const PhoneIcon = ({ size = 16 }) => html`<${Svg} name="phone" size=${size} />`;

const day = ms => new Date(ms).toLocaleString([], { dateStyle: "medium", timeStyle: "short" });

// Dark on light in every theme: cameras expect it.
function QrCode({ rows }) {
  const size = rows.length + 8;
  const d = rows.map((row, y) => [...row.matchAll(/1+/g)].map(m => `M${m.index + 4} ${y + 4}h${m[0].length}v1h-${m[0].length}z`).join("")).join("");
  return html`<svg class="phone-qr" viewBox=${`0 0 ${size} ${size}`} shape-rendering="crispEdges" role="img" aria-label="QR code that connects the phone">
    <rect width=${size} height=${size} fill="#fff" /><path d=${d} fill="#000" /></svg>`;
}

function Missing({ step, onAgain }) {
  return html`<p>${step.text}</p>
    ${step.command && html`<${CopyPath} path=${step.command} />`}
    ${step.link && html`<a href=${step.link} target="_blank" rel="noopener noreferrer">${step.link}</a>`}
    <div><button type="button" class="explorer-btn primary" onClick=${onAgain}>Check again</button></div>`;
}

function Invite({ invite, onStart }) {
  if (invite.state === "checking") return html`<p class="settings-hint">Checking Tailscale...</p>`;
  if (invite.state === "missing") return html`<${Missing} step=${invite.missing} onAgain=${onStart} />`;
  if (invite.state === "ready") {
    return html`<${QrCode} rows=${invite.qr} />
      <p>Point the camera of the phone here, with Tailscale connected there.</p>
      <p class="settings-hint">Or open <code>https://${invite.host}/</code> and type <b class="phone-code">${invite.code.slice(0, 4)} ${invite.code.slice(4)}</b>. It works once, for 10 minutes.</p>
      ${invite.ip && html`<p class="settings-hint">This computer in Tailscale: ${invite.ip}</p>`}`;
  }
  return html`${invite.state === "connected" && html`<p class="phone-ok" role="status">The phone is connected.</p>`}
    ${invite.state === "expired" && html`<p>That code no longer works.</p>`}
    <div><button type="button" class="explorer-btn primary" onClick=${onStart}>${invite.state ? "Connect another phone" : "Show the QR code"}</button></div>`;
}

// auto: asks for a code at once, for who came from the button of the top bar.
export function PhonePane({ auto, onError }) {
  const [data, setData] = useState(null);
  const last = useRef(0);
  const load = async (path, body) => {
    const mine = ++last.current;
    try {
      const r = await api(path, body);
      if (mine === last.current) { setData(r); onError(""); }
    } catch (e) { if (mine === last.current) onError(e.message); }
  };
  const start = () => load("/api/phones/invite", {});
  useEffect(() => {
    if (auto) start(); else load("/api/phones");
    return () => { last.current = -1; };
  }, []);
  const state = data && data.invite.state;
  useEffect(() => { // follow it until the phone arrives
    if (state !== "checking" && state !== "ready") return;
    const timer = setInterval(() => load("/api/phones"), state === "checking" ? 400 : 1500);
    return () => clearInterval(timer);
  }, [state]);
  return html`<div class="settings-form">
    <div class="settings-section">
      <div class="settings-section-head"><h3>Connect a phone</h3></div>
      <small class="settings-hint">Through Tailscale, at home or away. Only devices of your own Tailscale account get in.</small>
      ${data && html`<div class="phone-invite"><${Invite} invite=${data.invite} onStart=${start} /></div>`}
    </div>
    <div class="settings-section">
      <div class="settings-section-head"><h3>Connected phones</h3></div>
      <small class="settings-hint">They can do everything this page can, agents that run commands included.</small>
      ${data && data.phones.map(p => html`<div key=${p.id} class="phone-row">
        <span><strong>${p.name}</strong><small class="settings-hint">Added ${day(p.added)} · last used ${day(p.seen)}</small></span>
        <button type="button" class="explorer-btn" onClick=${() => load(`/api/phones/${p.id}/remove`, {})}>Remove</button>
      </div>`)}
      ${data && !data.phones.length && html`<p class="settings-hint">None yet.</p>`}
    </div>
  </div>`;
}

export function PhonePanel({ onClose }) {
  const [error, setError] = useState("");
  return html`<aside class="phone-panel">
    <h2><span>Phone access</span><button type="button" class="icon" aria-label="Close" onClick=${onClose}>×</button></h2>
    ${error && html`<div class="settings-err">${error}</div>`}
    <${PhonePane} auto onError=${setError} />
  </aside>`;
}
