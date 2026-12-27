// Floating SOUL.md / MEMORY.md window and shared Markdown plan helpers.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { Markdown } from "./markdown.js";

export const READY_POLL_MS = 4000;
export const box = (n, z) => ({ left: n.x + "px", top: n.y + "px", width: n.w + "px", height: n.h + "px", zIndex: z });

export const SoulIcon = () => html`<${Svg} name="soul" size=${15} />`;

export const MemoryIcon = () => html`<${Svg} name="memory" size=${15} />`;

export const EditIcon = () => html`<${Svg} name="edit" size=${14} />`;

export const EyeIcon = () => html`<${Svg} name="preview" size=${14} />`;

export const MinimizeIcon = ({ min }) => html`<${Svg} name=${min ? "plus" : "minus"} size=${15} />`;

export const CloseIcon = () => html`<${Svg} name="close" size=${15} />`;

const TASK_ITEM = /^(\s*[-*+]\s+\[)([ xX])(\]\s+.*)$/;

function nextFenceState(line, fence) {
  if (!fence) {
    const m = line.match(/^\s*(```+|~~~+)/);
    return m ? { ch: m[1][0], len: m[1].length } : null;
  }
  const t = line.trim();
  if (t.length >= fence.len && t.replaceAll(fence.ch, "") === "") return null;
  return fence;
}

export function splitSections(text) {
  const lines = String(text || "").split("\n");
  const sections = [];
  let cur = { heading: "", lines: [] };
  let fence = null;
  for (const line of lines) {
    const nextFence = nextFenceState(line, fence);
    const hm = !fence && !nextFence && line.match(/^##\s+(.+?)\s*$/);
    fence = nextFence;
    if (hm) {
      if (cur.heading || cur.lines.some(l => l.trim())) sections.push(cur);
      cur = { heading: hm[1], lines: [line] };
    } else {
      cur.lines.push(line);
    }
  }
  if (cur.heading || cur.lines.some(l => l.trim())) sections.push(cur);
  return sections.map((s, index) => {
    const raw = s.lines.join("\n").trim();
    const body = s.heading ? s.lines.slice(1).join("\n").trim() : raw;
    return { heading: s.heading, body, raw, index };
  });
}

export function countProgress(text) {
  const lines = String(text || "").split("\n");
  let total = 0, done = 0, section = "", currentSection = null, fence = null;
  for (const rawLine of lines) {
    const line = rawLine.replace(/\r$/, "");
    const nextFence = nextFenceState(line, fence);
    if (fence || nextFence) {
      fence = nextFence;
      continue;
    }
    const hm = line.match(/^##\s+(.+?)\s*$/);
    if (hm) {
      section = hm[1];
      continue;
    }
    const tm = line.match(TASK_ITEM);
    if (tm) {
      total++;
      if (tm[2] === "x" || tm[2] === "X") done++;
      else if (currentSection === null && section) currentSection = section;
    }
  }
  return { total, done, current_section: currentSection };
}

export function toggleCheckboxInSection(fullText, sectionIndex, localCheckIndex) {
  const lines = String(fullText || "").split("\n");
  let curHasContent = false, curHeading = "", secIdx = 0, localIdx = 0, fence = null;
  for (let i = 0; i < lines.length; i++) {
    const rawLine = lines[i];
    const cr = rawLine.endsWith("\r") ? "\r" : "";
    const line = cr ? rawLine.slice(0, -1) : rawLine;
    const nextFence = nextFenceState(line, fence);
    if (fence || nextFence) {
      fence = nextFence;
      curHasContent = true;
      continue;
    }
    const hm = line.match(/^##\s+(.+?)\s*$/);
    if (hm) {
      if (curHeading || curHasContent) secIdx++;
      curHeading = hm[1];
      curHasContent = true;
      localIdx = 0;
      continue;
    }
    if (line.trim()) curHasContent = true;
    if (secIdx === sectionIndex) {
      const tm = line.match(TASK_ITEM);
      if (tm) {
        if (localIdx === localCheckIndex) {
          const nextMark = (tm[2] === "x" || tm[2] === "X") ? " " : "x";
          lines[i] = tm[1] + nextMark + tm[3] + cr;
          return lines.join("\n");
        }
        localIdx++;
      }
    }
  }
  return String(fullText || "");
}

export function BotDocWindow({ node, z, focused, modal = false, readOnly = false, onBack, onClose, doc, act }) {
  const m = !doc && node && node.key.match(/^doc:(\d+)-(soul|memory)$/);
  const botId = doc?.bot ?? (m ? +m[1] : null);
  const what = doc?.what ?? (m ? m[2] : "soul");
  const isReadOnly = readOnly || what === "memory";
  const title = what === "soul" ? "SOUL.md" : "MEMORY.md";
  const nodeKey = node?.key || (botId ? `doc:${botId}-${what}` : "");
  const isMin = !modal && !!(node && node.min);
  const [loaded, setLoaded] = useState(null);
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState("");
  const [saving, setSaving] = useState(false);
  const [problem, setProblem] = useState("");
  const [round, setRound] = useState(0);
  const editorRef = useRef();

  useEffect(() => {
    if (!botId || (editing && !isReadOnly)) return;
    let timer, stopped = false;
    const poll = async () => {
      try {
        const r = await api(`/api/bots/${botId}`);
        if (stopped) return;
        setLoaded(r[what] || "");
        setProblem("");
      } catch (e) {
        if (!stopped) setProblem(e.message);
      }
      if (!stopped) timer = setTimeout(poll, READY_POLL_MS);
    };
    poll();
    return () => { stopped = true; clearTimeout(timer); };
  }, [botId, what, editing, isReadOnly, round]);

  useEffect(() => {
    if (isReadOnly && editing) setEditing(false);
  }, [isReadOnly, editing]);

  useEffect(() => {
    if (editing && !isReadOnly && editorRef.current) editorRef.current.focus({ preventScroll: true });
  }, [editing, isReadOnly]);

  const startEdit = () => {
    if (isReadOnly) return;
    setDraft(loaded ?? "");
    setProblem("");
    setEditing(true);
  };

  const saveEdit = async e => {
    e.preventDefault();
    if (saving || isReadOnly) return;
    setSaving(true);
    setProblem("");
    try {
      const saved = await api(`/api/bots/${botId}`, { [what]: draft, was: { [what]: loaded ?? "" } });
      setLoaded(saved[what] ?? draft);
      setEditing(false);
      setRound(r => r + 1);
      await act.reload();
    } catch (err) {
      setProblem(err.message);
    } finally {
      setSaving(false);
    }
  };

  const winStyle = modal ? { position: "relative", width: "100%", height: "100%" } : box(node, z);

  return html`<div class=${"window plan-window doc-window" + (focused ? " focused" : "") + (modal ? " modal-inner" : "")} style=${winStyle}
      onPointerDownCapture=${modal ? undefined : () => act.raise(nodeKey)}>
    <div class="bar plan-bar" data-key=${modal ? undefined : nodeKey}>
      ${modal && onBack && html`<button type="button" class="fg-back" onClick=${onBack}>← Back to Files</button>`}
      <span class="plan-bar-icon">${what === "memory" ? html`<${MemoryIcon} />` : html`<${SoulIcon} />`}</span>
      <b title=${title}>${title}</b>
      ${isReadOnly && html`<span class="doc-readonly-badge">Read-only</span>`}
      <div class="head-actions">
        ${!isReadOnly && loaded !== null && html`<button type="button" class=${"icon head-btn" + (editing ? " active" : "")}
          title=${editing ? "Preview " + title : "Edit " + title}
          aria-label=${editing ? "Preview " + title : "Edit " + title}
          onClick=${() => editing ? setEditing(false) : startEdit()}>
          ${editing ? html`<${EyeIcon} />` : html`<${EditIcon} />`}
        </button>`}
        ${!modal && node && html`<button type="button" class="icon head-btn"
          title=${isMin ? "Expand" : "Minimize"} aria-label=${isMin ? "Expand" : "Minimize"}
          onClick=${() => act.change({ [nodeKey]: { min: !isMin } })}>
          <${MinimizeIcon} min=${isMin} />
        </button>`}
        <button type="button" class="icon head-btn danger-hover"
          title=${"Close the window; " + title + " is kept"} aria-label=${"Close the window; " + title + " is kept"}
          onClick=${() => modal ? (onClose && onClose()) : act.closeDoc(nodeKey)}>
          <${CloseIcon} />
        </button>
      </div>
    </div>
    ${!isMin && html`
      ${problem && html`<div class="notice problem">${problem}</div>`}
      ${editing && !isReadOnly ? html`<form class="plan-editor" onSubmit=${saveEdit}>
        <textarea ref=${editorRef} value=${draft} onInput=${e => setDraft(e.currentTarget.value)}
          onKeyDown=${e => { if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); setEditing(false); } }}
          placeholder="Define who this bot is and how it works..." />
        <div class="plan-editor-foot">
          <small class="hint">${title}</small>
          <div class="plan-editor-actions">
            <button type="button" onClick=${() => { setEditing(false); setProblem(""); }}>Cancel</button>
            <button type="submit" class="plan-save-btn" disabled=${saving}>${saving ? "Saving..." : "Save"}</button>
          </div>
        </div>
      </form>` : loaded === null ? html`<div class="plan-body"><p class="hint">Loading ${title}...</p></div>`
      : !loaded.trim() ? html`<div class="plan-body">
        <div class="doc-empty">
          <p class="hint">${isReadOnly
            ? "MEMORY.md is empty. Ask the bot to remember something."
            : "No soul instructions yet. Edit to define this bot's identity and working style."}</p>
          ${!isReadOnly && html`<button type="button" class="plan-jump-btn" onClick=${startEdit}>Edit ${title}</button>`}
        </div>
      </div>` : html`<div class="plan-body">
        <section class="plan-section doc-content"><${Markdown} text=${loaded} /></section>
      </div>`}
      ${!modal && html`<div class="grip" data-resize=${nodeKey} title="Resize"></div>`}
    `}
  </div>`;
}
