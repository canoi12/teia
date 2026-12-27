// Telling the user about the inbox when the page is out of sight: the count in the title and notifications of the system.
import { html, useEffect, useRef, useState } from "./vendor/preact.js";
import { REMOTE, api } from "./api.js";
import { taskName } from "./inbox.js";

const HIDDEN_MS = 5000; // browsers slow the timers of a hidden page, some to one a minute
const ON = "teia.notify", TOLD = "teia.notified", MAX_TOLD = 200;
const TITLE = document.title;

// The inbox while the page is hidden, when the other questions to the server stop. null until then.
export function useHiddenInbox() {
  const [inbox, setInbox] = useState(null);
  useEffect(() => {
    let timer, round = 0;
    const start = () => {
      const mine = ++round;
      clearTimeout(timer);
      const ask = async () => {
        const r = await api("/api/inbox").catch(() => null); // the page says what is wrong when it is seen
        if (mine !== round) return;
        if (r) setInbox(r);
        timer = setTimeout(ask, HIDDEN_MS);
      };
      if (document.hidden) timer = setTimeout(ask, HIDDEN_MS);
    };
    document.addEventListener("visibilitychange", start);
    start();
    return () => { round++; clearTimeout(timer); document.removeEventListener("visibilitychange", start); };
  }, []);
  return inbox;
}

const supported = () => isSecureContext && "Notification" in window && !!navigator.serviceWorker;
const isOn = () => supported() && Notification.permission === "granted" && localStorage.getItem(ON) === "1";

// Keeps the keys and gives those that no page of this browser had: one notification for each item, with many tabs.
function claim(keys) {
  return navigator.locks.request(TOLD, () => {
    let told = [];
    try { told = JSON.parse(localStorage.getItem(TOLD)) || []; } catch {}
    const mine = keys.filter(k => !told.includes(k));
    if (mine.length) localStorage.setItem(TOLD, JSON.stringify([...told, ...mine].slice(-MAX_TOLD)));
    return mine;
  });
}

const short = s => { const t = (s || "").replace(/\s+/g, " ").trim(); return t.length > 160 ? t.slice(0, 159) + "\u2026" : t; };

function textOf({ chat, task, flow, ask, place }) {
  if (flow) return { title: "A workflow needs your answer", body: [place, short(`${flow.title}: ${ask.question}`)].filter(Boolean).join("\n") };
  const kind = chat ? "A conversation needs your answer" : task.ask ? "A worker needs your answer" : "A worker failed";
  return { title: kind, body: [place, short(chat ? chat.question : task.ask ? task.ask.question : `${taskName(task)}: ${task.error || task.status}`)].filter(Boolean).join("\n") };
}

async function notify(items) {
  const watching = !document.hidden && document.hasFocus();
  const mine = new Set(await claim(items.map(i => i.key)));
  items = items.filter(i => mine.has(i.key));
  if (watching || !items.length) return;
  const page = await navigator.serviceWorker.getRegistration();
  const one = items.length === 1 && textOf(items[0]);
  const asks = items.filter(i => i.chat || i.flow || i.task.ask).length, broken = items.length - asks;
  const { title, body } = one || { title: `${items.length} new items in the inbox`,
    body: [asks && `${asks} waiting for your answer`, broken && `${broken} failed`].filter(Boolean).join(", ") };
  await page.showNotification(title, { body, tag: items[0].key, icon: "app/icon-192.png", data: one ? items[0].go : {} });
}

// items: the whole inbox. now: the time of the server, 0 until the items are known. onGo(go) shows the item of a clicked notification; without a workspace it stood for several.
export function useNotifications(items, now, onGo) {
  const known = useRef(null), began = useRef(0), go = useRef(), ready = now > 0;
  go.current = onGo;
  useEffect(() => { document.title = (items.length ? `(${items.length}) ` : "") + TITLE; }, [items.length]);
  useEffect(() => {
    if (!ready) return;
    began.current = began.current || now;
    // An old one may appear late: the page gets a limited number of tasks.
    const fresh = known.current && items.filter(i => !known.current.has(i.key) && i.at >= began.current);
    known.current = new Set(items.map(i => i.key).concat(known.current ? [...known.current] : [])); // one that comes back is not new
    if (fresh && fresh.length && isOn()) notify(fresh).catch(e => console.warn("teia: no notification:", e.message));
  }, [ready, items.map(i => i.key).join()]);
  useEffect(() => {
    const worker = navigator.serviceWorker;
    if (!worker) return;
    const clicked = e => { if (e.data && e.data.inbox) go.current(e.data.inbox); };
    worker.addEventListener("message", clicked);
    return () => worker.removeEventListener("message", clicked);
  }, []);
}

export function NotificationsPane({ title, onError }) {
  const [, redraw] = useState(0);
  const turnOn = async () => {
    onError("");
    try {
      if (await Notification.requestPermission() === "granted") {
        const page = await navigator.serviceWorker.getRegistration();
        if (!page || !page.active) throw new Error("the browser did not start the service worker of teia; reload the page and try again");
        localStorage.setItem(ON, "1");
      }
    } catch (e) { onError("Notifications are not on: " + e.message); }
    redraw(n => n + 1);
  };
  const turnOff = () => { localStorage.removeItem(ON); redraw(n => n + 1); };
  const why = !isSecureContext ? "Not available: this page did not come over a secure connection (https, or this same computer), and browsers only allow notifications there."
    : !supported() ? "Not available in this browser. On an iPhone, first add teia to the Home Screen (Share, then Add to Home Screen) and open it from there."
    : Notification.permission === "denied" ? "Blocked: this browser refuses notifications from teia. Allow them in its settings for this site, then come back here."
    : "";
  return html`<div class="settings-form"><div class="settings-section">
    <div class="settings-section-head"><h3>${title}</h3>
      <span class=${"settings-pill " + (isOn() ? "ok" : "muted")}>${isOn() ? "on" : why ? "unavailable" : "off"}</span></div>
    <small class="settings-hint">Tells you when a conversation, a worker or a workflow needs your answer, or a worker fails, while you are not looking at teia. For this browser only.</small>
    ${why ? html`<p class="settings-hint" role="status">${why}</p>`
      : html`<div><button type="button" class=${"explorer-btn" + (isOn() ? "" : " primary")} onClick=${isOn() ? turnOff : turnOn}>${isOn() ? "Turn off" : "Turn on"}</button></div>`}
    <small class="settings-hint">The page or the installed app must stay open${REMOTE ? ", and a phone stops pages that stay long in the background" : ""}: closed, it tells you nothing.</small>
  </div></div>`;
}
