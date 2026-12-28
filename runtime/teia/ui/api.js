// Access to the teia server that served this page.

// Only phones get the page over https (web/phones.lua): there the token is the key of this phone, which stays.
export const REMOTE = location.protocol === "https:";
const keep = REMOTE ? localStorage : sessionStorage;
export const hasToken = () => !!keep.getItem("token");
// The token travels in the query for the PDF viewer: its iframe and new tabs are plain GETs without headers.
export const withToken = (path) => path + (path.includes("?") ? "&" : "?") + "t=" + encodeURIComponent(keep.getItem("token") || "");

// The fragment, which the browser never sends to a server, brings the token (teia ui) or a code
// that gets it once (teia open), and the project to show.
const start = new URLSearchParams(location.hash.slice(1).replace(/^(?=[0-9a-f]+(&|$))/, "token="));
history.replaceState(null, "", location.pathname);
if (start.get("token")) keep.setItem("token", start.get("token"));
if (REMOTE && start.get("phone")) await arrive(start.get("phone"));
if (start.get("code")) await enter("x-teia-code", start.get("code"));

// The icon of the installed app opens the address alone, so the app keeps a key that gets the token. The
// browser shares it with its tabs: an app without one leaves a note, and the next tab with access gets it.
const APP_KEY = "teia.app-key", APP_WAITS = "teia.app-waits";
export const inApp = () => !matchMedia("(display-mode: browser), (display-mode: fullscreen)").matches;
if (!keep.getItem("token")) await enterApp();
keepAppKey();
addEventListener("appinstalled", () => { localStorage.setItem(APP_WAITS, "1"); keepAppKey(); });
addEventListener("storage", e => {
  if (e.key === APP_KEY && e.newValue && inApp() && !keep.getItem("token")) location.reload();
  if (e.key === APP_WAITS && e.newValue) keepAppKey();
});

// Exchanges a code or key for the token. Returns the status, 0 when teia did not answer.
async function enter(header, value, more = {}) {
  const res = await fetch("/api/token", { method: "POST", headers: { [header]: value, ...more } }).catch(() => null);
  if (res && res.ok) keep.setItem("token", (await res.json()).token);
  return res ? res.status : 0;
}

export function enterPhone(code) {
  const name = (navigator.userAgent.match(/iPhone|iPad|Android/) || ["Browser"])[0];
  return enter("x-teia-phone-code", code, { "x-teia-phone-name": name });
}

// From the QR code. A phone that already has access keeps its key; the code stays for another one.
async function arrive(code) {
  const res = hasToken() && await fetch("/api/state", { headers: { "x-teia-token": keep.getItem("token") } }).catch(() => null);
  if (res && res.ok) return;
  if (await enterPhone(code) !== 200) sessionStorage.setItem("phone-refused", "1");
}

async function enterApp() {
  if (REMOTE || !inApp()) return false;
  const key = localStorage.getItem(APP_KEY);
  const status = key ? await enter("x-teia-app-key", key) : 403;
  if (status === 403) {
    localStorage.removeItem(APP_KEY);
    keep.removeItem("token");
    localStorage.setItem(APP_WAITS, "1");
  }
  return status === 200;
}

async function keepAppKey() {
  if (REMOTE || !keep.getItem("token") || localStorage.getItem(APP_KEY) || !(inApp() || localStorage.getItem(APP_WAITS))) return;
  try {
    localStorage.setItem(APP_KEY, (await api("/api/app-key", {})).key);
    localStorage.removeItem(APP_WAITS);
  } catch {} // no access here either: the note stays for another tab
}

export async function forgetApps() {
  await api("/api/app-key/remove", {});
  localStorage.removeItem(APP_KEY);
}

if (start.get("project")) {
  sessionStorage.setItem("project", start.get("project"));
}
addEventListener("hashchange", () => location.reload());

// With a body, POSTs it. Refusals become errors with the server's explanation.
export async function api(path, body, again = true) {
  const headers = { "x-teia-token": keep.getItem("token") || "" };
  if (body) headers["content-type"] = "application/json";
  let res;
  try {
    res = await fetch(path, body ? { method: "POST", headers, body: JSON.stringify(body) } : { headers });
  } catch {
    throw new Error("disconnected: is teia ui still running?");
  }
  if (res.status === 502) throw new Error("disconnected: teia is not running on the computer"); // Tailscale answers for it
  const refusal = res.status === 403 && !(res.headers.get("content-type") || "").includes("json"); // of the token, not of what was asked
  if (refusal) {
    if (REMOTE) { // this phone was removed: ask for a code again
      keep.removeItem("token");
      location.reload();
    }
    if (again && await enterApp()) return api(path, body, false); // teia ui has a new token on every start
    throw new Error(inApp() ? "access denied: run teia open --link and open the address in this browser; this window then connects on its own"
      : "access denied: use teia open, or the address printed by teia ui");
  }
  if (res.status === 413) throw new Error("the message is too long");
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw Object.assign(new Error(data.error || "teia ui answered " + res.status), { status: res.status });
  return data;
}
