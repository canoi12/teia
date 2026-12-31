// The floating Teia assistant: a button, a panel with the conversation of the editor's global bot, and
// a point-at-an-element mode.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { Chat } from "./chat.js";

const SUGGESTIONS = ["Create a bot", "New workspace", "Change the theme", "Add a widget to the canvas"];
const CHAT_KEY = "teia.assistant.chat";

const savedChat = () => {
  try { return +localStorage.getItem(CHAT_KEY) || null; } catch { return null; }
};

// The Inbox and notifications open the panel from outside: the assistant has no workspace to go to.
const openers = new Set();
export const openAssistant = chatId => openers.forEach(open => open(chatId));

// The page elements that are worth pointing at. Everything else climbs to its closest one.
const PICKABLE = "[data-pick], button, a, input, textarea, select, [role=\"button\"], [role=\"tab\"], nav, header, aside, .g-node, .composer, .plan-section, section, main";

// What to call the element the person pointed at: its own label, its text, or its tag.
function labelOf(el) {
  if (!el) return "element";
  const pick = el.getAttribute && el.getAttribute("data-pick");
  if (pick) return pick;
  const named = el.getAttribute && (el.getAttribute("aria-label") || el.getAttribute("title"));
  if (named) return named;
  const text = (el.textContent || "").replace(/\s+/g, " ").trim();
  if (text) return text.length > 60 ? text.slice(0, 60) + "…" : text;
  return (el.tagName || "element").toLowerCase();
}

export function TeiaBot({ home, catalog, refreshModels, onTask }) {
  const [open, setOpen] = useState(false);
  const [picking, setPicking] = useState(false);
  const [bot, setBot] = useState(null);
  const [chatId, setChatId] = useState(savedChat);
  const [inject, setInject] = useState(null); // { seq, text } for the message being written
  const [problem, setProblem] = useState("");
  const [starting, setStarting] = useState(false);
  const [signal, setSignal] = useState(0); // restarts the polling of a conversation already shown
  const loading = useRef(false);
  const fabRef = useRef(), panelRef = useRef();
  const openRef = useRef(open), pickRef = useRef(picking);
  openRef.current = open;
  pickRef.current = picking;

  const keepChat = id => {
    setChatId(id);
    try {
      if (id) localStorage.setItem(CHAT_KEY, id);
      else localStorage.removeItem(CHAT_KEY);
    } catch {} // the conversation is then only kept while the page is open
  };

  const closePanel = () => { setOpen(false); setPicking(false); };
  const togglePanel = () => { if (open) closePanel(); else setOpen(true); };

  useEffect(() => {
    const show = id => { keepChat(id); setSignal(n => n + 1); setPicking(false); setOpen(true); };
    openers.add(show);
    return () => openers.delete(show);
  }, []);

  // The assistant is created the first time the panel opens; a failure is tried again on the next one.
  useEffect(() => {
    if (!open || bot || loading.current) return;
    loading.current = true;
    setProblem("");
    (async () => {
      const { id } = await api("/api/assistant", {});
      const [full, list] = await Promise.all([api(`/api/bots/${id}`), api(`/api/bots/${id}/chats`)]);
      // A kept conversation may be gone, or be of another database.
      const kept = savedChat();
      if (kept && !list.chats.some(c => c.id === kept)) keepChat(null);
      setBot(full);
    })().catch(e => setProblem(e.message)).finally(() => { loading.current = false; });
  }, [open]);

  // A suggestion is the first message of a new conversation.
  const start = async text => {
    setStarting(true);
    try {
      const r = await api(`/api/bots/${bot.id}/chats`, { text });
      keepChat(r.chat_id ?? r.id);
      setProblem("");
    } catch (e) {
      setProblem(e.message);
    }
    setStarting(false);
  };

  // The pointer is followed and the click is swallowed; what was picked goes into the message.
  useEffect(() => {
    if (!picking) return;
    let done = false;
    const mine = node => (fabRef.current && fabRef.current.contains(node)) || (panelRef.current && panelRef.current.contains(node));
    const targetAt = (x, y) => {
      const el = document.elementFromPoint(x, y);
      if (!el || mine(el)) return null;
      return el.closest(PICKABLE) || el;
    };
    const hovered = { el: null };
    const onMove = e => {
      const next = targetAt(e.clientX, e.clientY);
      if (next === hovered.el) return;
      if (hovered.el) hovered.el.classList.remove("tb-hl");
      hovered.el = next;
      if (next) next.classList.add("tb-hl");
    };
    const onPick = e => {
      const el = document.elementFromPoint(e.clientX, e.clientY);
      if (el && mine(el)) return; // the panel keeps working
      e.preventDefault();
      e.stopPropagation();
      if (done) return;
      done = true;
      const label = labelOf(targetAt(e.clientX, e.clientY));
      if (hovered.el) { hovered.el.classList.remove("tb-hl"); hovered.el = null; }
      setPicking(false);
      setOpen(true);
      setInject(was => ({ seq: (was ? was.seq : 0) + 1, text: "about this element: " + label }));
    };
    document.addEventListener("mousemove", onMove, true);
    document.addEventListener("pointerdown", onPick, true);
    document.addEventListener("mousedown", onPick, true);
    document.addEventListener("click", onPick, true);
    return () => {
      if (hovered.el) hovered.el.classList.remove("tb-hl");
      document.removeEventListener("mousemove", onMove, true);
      document.removeEventListener("pointerdown", onPick, true);
      document.removeEventListener("mousedown", onPick, true);
      document.removeEventListener("click", onPick, true);
    };
  }, [picking]);

  // Esc leaves the pick mode first, then closes the panel.
  useEffect(() => {
    const onKey = e => {
      if (e.key !== "Escape") return;
      if (pickRef.current) setPicking(false);
      else if (openRef.current) setOpen(false);
    };
    document.addEventListener("keydown", onKey, true);
    return () => document.removeEventListener("keydown", onKey, true);
  }, []);

  useEffect(() => {
    document.body.classList.toggle("tb-picking", picking);
    return () => document.body.classList.remove("tb-picking");
  }, [picking]);

  return html`${picking && html`<div class="tb-pick-banner" role="status">Click an element to point at it · Esc cancels</div>`}
    <button type="button" ref=${fabRef} class=${"tb-fab" + (open ? " tb-open" : "")}
      aria-label="Teia" aria-haspopup="dialog" aria-expanded=${open} title="Teia" onClick=${togglePanel}>
      ${open ? html`<${Svg} name="close" size=${22} />` : html`<${Svg} name="agent-teia" size=${30} />`}
    </button>
    ${open && html`<div class="tb-panel" ref=${panelRef} role="dialog" aria-label="Teia">
      <div class="tb-head">
        <span class="tb-avat"><${Svg} name="agent-teia" size=${20} /></span>
        <div class="tb-name"><b>Teia</b><span>assistant of the editor</span></div>
        <button type="button" class=${"tb-head-btn" + (picking ? " on" : "")} aria-pressed=${picking}
          title="Point at an element" aria-label="Point at an element" onClick=${() => setPicking(p => !p)}><${Svg} name="point" size=${15} /></button>
        <button type="button" class="tb-head-btn" title="Close" aria-label="Close" onClick=${closePanel}><${Svg} name="close" size=${15} /></button>
      </div>
      ${bot && !chatId && html`<div class="tb-suggest">
        ${SUGGESTIONS.map(s => html`<button type="button" key=${s} disabled=${starting} onClick=${() => start(s)}>${s}</button>`)}
      </div>`}
      ${problem && problem !== home.problem && html`<div class="problem notice">${problem}</div>`}
      <div class="tb-body">
        ${bot
          ? html`<${Chat} key=${chatId ? "chat:" + chatId : "teia:new"} window="teia" id=${chatId} isBot=${true} bot=${bot}
              start=${`/api/bots/${bot.id}/chats`} defaults=${home} catalog=${catalog} refreshModels=${refreshModels}
              onTask=${onTask} onCreated=${keepChat} pollSignal=${signal} draftInject=${inject} />`
          : !problem && html`<p class="hint">Loading…</p>`}
      </div>
    </div>`}`;
}
