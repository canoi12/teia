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

// The browser of the phone does not know the certificate of teia.
const LanHelp = ({ host }) => html`<details class="settings-help">
  <summary>The phone warns that the connection is not private</summary>
  <p>That is expected the first time: the certificate is made by teia, on this computer. In a network you trust, go on past the warning (Advanced, or Show Details).</p>
  <p>Without the warning, and to install teia as an app on the phone, install its certificate there once:</p>
  <p>1. On the phone, open this address and accept the download.</p>
  <${CopyPath} path=${`https://${host}/teia.crt`} />
  <p>2. Android: Settings, search for "CA certificate", and pick the file. iPhone: Settings, Profile Downloaded, then General, About, Certificate Trust Settings.</p>
  <p>It only works for addresses of local networks, never for sites of the internet.</p>
</details>`;

function Lan({ lan, invite, onStart, onTurn }) {
  if (!lan.on) {
    return html`<p>Straight through your Wi-Fi, without a VPN. Anyone in the network sees that teia is here, but only a phone with a code gets in. Turn it on only in networks you trust.</p>
      <div><button type="button" class="explorer-btn primary" onClick=${() => onTurn(true)}>Turn on</button></div>`;
  }
  return html`${lan.problem ? html`<p class="settings-err">${lan.problem}</p>`
      : html`<${Invite} invite=${invite} onStart=${onStart} /><${LanHelp} host=${lan.host} />`}
    <div><button type="button" class="explorer-btn" onClick=${() => onTurn(false)}>Turn off the local network</button></div>`;
}

const WAYS = [["lan", "Local network"], ["tailscale", "Tailscale"]];
const WAY = "teia.phone-way";

function Invite({ invite, onStart }) {
  if (invite.state === "checking") return html`<p class="settings-hint">Checking Tailscale...</p>`;
  if (invite.state === "missing") return html`<${Missing} step=${invite.missing} onAgain=${onStart} />`;
  if (invite.state === "ready") {
    return html`<${QrCode} rows=${invite.qr} />
      <p>Point the camera of the phone here, with ${invite.way === "lan" ? "it on the same network" : "Tailscale connected there"}.</p>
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
      if (mine === last.current) { setData(r); onError(""); return r; }
    } catch (e) { if (mine === last.current) onError(e.message); }
  };
  const [way, setWay] = useState(() => localStorage.getItem(WAY) === "tailscale" ? "tailscale" : "lan");
  const start = (to = way) => load("/api/phones/invite", { way: to });
  const choose = to => {
    setWay(to);
    localStorage.setItem(WAY, to);
    if (to === "tailscale" || data && data.lan.host) start(to);
  };
  const turn = async on => {
    const r = await load("/api/phones/lan", { on });
    if (on && r && r.lan.host) start("lan");
  };
  useEffect(() => {
    load("/api/phones").then(r => { if (auto && r && (way === "tailscale" || r.lan.host)) start(); });
    return () => { last.current = -1; };
  }, []);
  const state = data && data.invite.state;
  useEffect(() => { // follow it until the phone arrives
    if (state !== "checking" && state !== "ready") return;
    const timer = setInterval(() => load("/api/phones"), state === "checking" ? 400 : 1500);
    return () => clearInterval(timer);
  }, [state]);
  const invite = data && (data.invite.way === way ? data.invite : {}); // the server follows one at a time
  return html`<div class="settings-form">
    <div class="settings-section">
      <div class="settings-section-head"><h3>Connect a phone</h3></div>
      <div class="mode-switch phone-ways" role="group" aria-label="How the phone reaches this computer">
        ${WAYS.map(([id, name]) => html`<button key=${id} type="button" class=${id === way ? "active" : ""} aria-pressed=${id === way} onClick=${() => choose(id)}>${name}</button>`)}
      </div>
      ${data && html`<div class="phone-invite">
        ${way === "lan" ? html`<${Lan} lan=${data.lan} invite=${invite} onStart=${() => start()} onTurn=${turn} />`
          : html`<small class="settings-hint">At home or away. Only devices of your own Tailscale account get in.</small>
            <${Invite} invite=${invite} onStart=${() => start()} />`}
      </div>`}
    </div>
    <div class="settings-section">
      <div class="settings-section-head"><h3>Connected phones</h3></div>
      <small class="settings-hint">They can do everything this page can, agents that run commands included.</small>
      ${data && data.phones.map(p => html`<div key=${p.id} class="phone-row">
        <span><strong>${p.name}</strong><small class="settings-hint">${WAYS.find(([id]) => id === p.way)[1]} · added ${day(p.added)} · last used ${day(p.seen)}</small></span>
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
