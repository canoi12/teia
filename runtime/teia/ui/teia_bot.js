// The floating Teia assistant: a button, a chat panel and a point-at-an-element mode.
// VISUAL PROTOTYPE: there is no backend, no API call, no tool and no permission here. The mock
// conversation lives in the helpers below so it is easy to delete when the real bot arrives.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";

// A short comment above each mock keeps the real bot easy to find: none of this talks to a server.
const GREETING = "Hi. I take care of creating and extending this editor: workspaces, bots, widgets and the interface itself. What do you want to do?";
const SUGGESTIONS = ["create a bot", "new workspace", "change the theme", "a widget on the canvas"];
const PROPOSAL_DEFAULT = [
  ["create", "bot \"Reader\" (workspace main)"],
  ["groups", "search, pdf"],
  ["writes to", "needs your ok"],
];
const PROPOSAL_ELEMENT = [
  ["pointed element", "what you clicked"],
  ["action", "change its name"],
];

// What the mock answers, by keyword, the same way the prototype does.
function mockReply(text) {
  const t = text.toLowerCase();
  if (t.includes("workspace") || t.includes("project")) {
    return "I could create a new workspace with the projects you pick and put the bots inside it. Want me to set it up?";
  }
  if (t.includes("bot")) {
    return "I can create a bot with its own soul, tool groups and skills — the pdf skill and the search group, for example.";
  }
  if (t.includes("theme") || t.includes("color")) {
    return "That touches the editor interface: I would copy the color file to your folder and show you the diff before applying it.";
  }
  if (t.includes("widget")) {
    return "I create a widget with the layout you describe, and it shows up on the canvas right away.";
  }
  if (t.includes("element")) {
    return "I got the point you picked. Do you want me to change that element, or just describe it?";
  }
  return "Understood. Before changing any file I show you what I am going to change and wait for your ok.";
}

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

export function TeiaBot() {
  const [open, setOpen] = useState(false);
  const [picking, setPicking] = useState(false);
  const [input, setInput] = useState("");
  const [messages, setMessages] = useState([]);
  const said = useRef(0), idRef = useRef(0), started = useRef(false), timers = useRef(new Set());
  const fabRef = useRef(), panelRef = useRef(), bodyRef = useRef(), inputRef = useRef();
  const openRef = useRef(open), pickRef = useRef(picking);
  openRef.current = open;
  pickRef.current = picking;

  const add = m => {
    const id = ++idRef.current;
    setMessages(prev => [...prev, { id, ...m }]);
    return id;
  };

  // The mock answer: a thinking line, then a bubble, and a proposal after the first turn.
  const respond = (text, turn) => {
    const typingId = add({ kind: "typing" });
    const timer = setTimeout(() => {
      timers.current.delete(timer);
      setMessages(prev => prev.filter(m => m.id !== typingId));
      add({ kind: "bot", text: mockReply(text) });
      if (turn === 1) {
        add({ kind: "proposal", rows: text.toLowerCase().includes("element") ? PROPOSAL_ELEMENT : PROPOSAL_DEFAULT });
      }
    }, 650);
    timers.current.add(timer);
  };

  const send = raw => {
    const text = (raw != null ? raw : input).trim();
    if (!text) return;
    add({ kind: "you", text });
    setInput("");
    said.current += 1;
    respond(text, said.current);
  };

  const closePanel = () => { setOpen(false); setPicking(false); };
  const togglePanel = () => { if (open) closePanel(); else setOpen(true); };

  // The greeting appears the first time the panel is opened.
  useEffect(() => {
    if (open && !started.current) { started.current = true; add({ kind: "bot", text: GREETING }); }
  }, [open]);

  // A proposal only changes its own card: the buttons are a mock and never call anything.
  const approve = id => {
    setMessages(prev => prev.map(m => (m.id === id ? { ...m, done: true } : m)));
    add({ kind: "bot", text: "Applied. I opened the diff for you to check." });
  };
  const adjust = () => {
    add({ kind: "bot", text: "Ok, tell me what to change in the proposal." });
    if (inputRef.current) inputRef.current.focus();
  };

  // Keep the newest message in view.
  useEffect(() => {
    const b = bodyRef.current;
    if (b) b.scrollTop = b.scrollHeight;
  }, [messages, open]);

  // Following the pointer and swallowing the click are the only parts that really work here.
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
      add({ kind: "chip", text: label });
      setInput("about this element: ");
      requestAnimationFrame(() => inputRef.current && inputRef.current.focus());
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

  useEffect(() => () => { for (const t of timers.current) clearTimeout(t); }, []);
  useEffect(() => {
    document.body.classList.toggle("tb-picking", picking);
    return () => document.body.classList.remove("tb-picking");
  }, [picking]);

  const message = m => {
    if (m.kind === "typing") return html`<div key=${m.id} class="tb-b tb-bot tb-typing">thinking…</div>`;
    if (m.kind === "chip") return html`<div key=${m.id} class="tb-chip">◎ ${m.text}</div>`;
    if (m.kind === "proposal") return html`<div key=${m.id} class="tb-prop">
      <h5>proposal · waiting for your ok</h5>
      ${m.rows.map(([k, v]) => html`<div key=${k} class="tb-prop-row"><em>${k}</em><b>${v}</b></div>`)}
      ${m.done
        ? html`<p class="tb-approved">✓ approved</p>`
        : html`<div class="tb-prop-acts">
          <button type="button" class="tb-approve" onClick=${() => approve(m.id)}>Approve</button>
          <button type="button" onClick=${adjust}>Adjust</button>
        </div>`}
    </div>`;
    return html`<div key=${m.id} class=${"tb-b " + (m.kind === "you" ? "tb-you" : "tb-bot")}>${m.text}</div>`;
  };

  return html`${picking && html`<div class="tb-pick-banner" role="status">Click an element to point at it · Esc cancels</div>`}
    <button type="button" ref=${fabRef} class=${"tb-fab" + (open ? " tb-open" : "")}
      aria-label="Teia" aria-haspopup="dialog" aria-expanded=${open} title="Teia" onClick=${togglePanel}>
      ${open ? html`<${Svg} name="close" size=${22} />` : html`<${Svg} name="agent-teia" size=${30} />`}
    </button>
    ${open && html`<div class="tb-panel" ref=${panelRef} role="dialog" aria-label="Teia">
      <div class="tb-head">
        <span class="tb-avat"><${Svg} name="agent-teia" size=${20} /></span>
        <div class="tb-name"><b>Teia</b><span>editor assistant · prototype</span></div>
        <button type="button" class=${"tb-head-btn" + (picking ? " on" : "")} aria-pressed=${picking}
          title="Point at an element" aria-label="Point at an element" onClick=${() => setPicking(p => !p)}><${Svg} name="point" size=${15} /></button>
        <button type="button" class="tb-head-btn" title="Close" aria-label="Close" onClick=${closePanel}><${Svg} name="close" size=${15} /></button>
      </div>
      <div class="tb-body" ref=${bodyRef}>${messages.map(message)}</div>
      <div class="tb-suggest">
        ${SUGGESTIONS.map(s => html`<button type="button" key=${s} onClick=${() => send(s)}>${s}</button>`)}
      </div>
      <div class="tb-foot">
        <textarea class="tb-input" ref=${inputRef} rows="1" placeholder="What do you want to create or change?" value=${input}
          onInput=${e => {
            setInput(e.currentTarget.value);
            e.currentTarget.style.height = "auto";
            e.currentTarget.style.height = Math.min(96, e.currentTarget.scrollHeight) + "px";
          }}
          onKeyDown=${e => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); send(); } }} />
        <button type="button" class="tb-send" title="Send" aria-label="Send" onClick=${() => send()}><${Svg} name="send" size=${16} /></button>
      </div>
    </div>`}`;
}
