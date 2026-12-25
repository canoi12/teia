// Floating Plan window on the canvas, backed by @me/docs/plans/<slug>.md.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { Markdown } from "./markdown.js";
import { AgentSelect, ModelPicker, useAgentModels } from "./picker.js";

const DRAFT_POLL_MS = 1500, READY_POLL_MS = 4000, REVISE_POLL_MS = 1000;
const MAX_UNDO = 10;
const MIN_SELECTION = 4, MAX_SELECTION = 1200;
const shortModel = id => (id ? id.split("/").pop() : "");

export const PlanIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M4.5 2.25h5.25L12.75 5.25v8a1 1 0 0 1-1 1h-7.25a1 1 0 0 1-1-1v-10a1 1 0 0 1 1-1Z"
    stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
  <path d="M9.5 2.25v3h3" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
  <path d="M5.75 8h4.5M5.75 10.75h3.25" stroke="currentColor" stroke-width="1.35" stroke-linecap="round" />
</svg>`;

export const SoulIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M8 1.75L9.45 6.05L13.75 7.5L9.45 8.95L8 13.25L6.55 8.95L2.25 7.5L6.55 6.05L8 1.75Z"
    stroke="currentColor" stroke-width="1.35" stroke-linejoin="round" />
  <path d="M12.75 2.25v2M11.75 3.25h2" stroke="currentColor" stroke-width="1.2" stroke-linecap="round" />
</svg>`;

export const MemoryIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M3 3.25A1.25 1.25 0 0 1 4.25 2H12.5v11H4.25A1.25 1.25 0 0 1 3 11.75v-8.5Z"
    stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
  <path d="M5.5 2v11M7.75 5.25h2.75M7.75 8h2.75" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" />
</svg>`;

const EditIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M11.2 2.6a1.4 1.4 0 0 1 2 2L5.5 12.3 2.5 13l.7-3 8-7.4Z"
    stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
</svg>`;

const EyeIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M1.75 8S4 4 8 4s6.25 4 6.25 4-2.25 4-6.25 4S1.75 8 1.75 8Z"
    stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
  <circle cx="8" cy="8" r="1.75" stroke="currentColor" stroke-width="1.4" />
</svg>`;

const MinimizeIcon = ({ min }) => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  ${min
    ? html`<path d="M8 3.5v9M3.5 8h9" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />`
    : html`<path d="M3.5 8h9" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />`}
</svg>`;

const CloseIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M4.2 4.2l7.6 7.6M11.8 4.2l-7.6 7.6" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" />
</svg>`;

const SparkleIcon = () => html`<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M8 1.75L9.35 5.65L13.25 7L9.35 8.35L8 12.25L6.65 8.35L2.75 7L6.65 5.65L8 1.75Z"
    stroke="currentColor" stroke-width="1.35" stroke-linejoin="round" />
  <path d="M12.5 10.5v2.5M11.25 11.75h2.5" stroke="currentColor" stroke-width="1.25" stroke-linecap="round" />
</svg>`;

const UndoIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M4.25 6.25H10a3.25 3.25 0 1 1 0 6.5H7.25" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round" />
  <path d="M6.25 3.75L3.75 6.25l2.5 2.5" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const SlidersMiniIcon = () => html`<svg width="12" height="12" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2.5 4.5h2M7.5 4.5h6M2.5 8h6M11.5 8h2M2.5 11.5h3M8.5 11.5h5" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
  <circle cx="6" cy="4.5" r="1.4" stroke="currentColor" stroke-width="1.35" />
  <circle cx="10" cy="8" r="1.4" stroke="currentColor" stroke-width="1.35" />
  <circle cx="7" cy="11.5" r="1.4" stroke="currentColor" stroke-width="1.35" />
</svg>`;

const PlayIcon = () => html`<svg width="12" height="12" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M4.25 3.1v9.8a.45.45 0 0 0 .68.38l8.1-4.9a.45.45 0 0 0 0-.76l-8.1-4.9a.45.45 0 0 0-.68.38Z" fill="currentColor" />
</svg>`;

export function splitSections(text) {
  const lines = String(text || "").split("\n");
  const sections = [];
  let cur = { heading: "", lines: [] };
  let fence = null;
  for (const line of lines) {
    const fm = line.match(/^\s*(```+|~~~+)/);
    if (fm) {
      if (!fence) fence = fm[1][0];
      else if (line.trim().startsWith(fence.repeat(3))) fence = null;
    }
    const hm = !fence && line.match(/^##\s+(.+?)\s*$/);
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

const box = (n, z) => ({ left: n.x + "px", top: n.y + "px", width: n.w + "px", height: n.h + "px", zIndex: z });

export function PlanWindow({ node, z, focused, modal = false, onBack, onClose, plan, botModel, defaults, planRuns, catalog, refreshModels, act }) {
  const botId = plan?.bot;
  const slug = plan?.slug;
  const chatId = plan?.chatId;
  const [data, setData] = useState(null);
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState("");
  const [saving, setSaving] = useState(false);
  const [undoing, setUndoing] = useState(false);
  const [problem, setProblem] = useState("");
  const [round, setRound] = useState(0);
  const [undoStack, setUndoStack] = useState([]);
  const [revising, setRevising] = useState(null); // { sectionIndex, chatId, prevText }
  const [justRevised, setJustRevised] = useState(null);
  const [selPill, setSelPill] = useState(null); // { left, top, winY, text, sectionIndex, heading }
  const [reviseTarget, setReviseTarget] = useState(null); // { type, sectionIndex, heading, selection, anchorY }
  const [reviseText, setReviseText] = useState("");
  const [reviseAgent, setReviseAgent] = useState("");
  const [reviseModel, setReviseModel] = useState("");
  const [showOptions, setShowOptions] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const [reviseErr, setReviseErr] = useState("");
  const [execOpen, setExecOpen] = useState(false);
  const [execNotes, setExecNotes] = useState("");
  const [execAgent, setExecAgent] = useState("");
  const [execModel, setExecModel] = useState("");
  const [execBusy, setExecBusy] = useState(false);
  const [execErr, setExecErr] = useState("");
  const winRef = useRef();
  const bodyRef = useRef();
  const pillRef = useRef();
  const reviseRef = useRef();
  const reviseInputRef = useRef();
  const execRef = useRef();
  const execBtnRef = useRef();
  const execNotesRef = useRef();
  const editorRef = useRef();
  const prevExists = useRef(false);
  const agentModels = useAgentModels(reviseAgent);
  const execAgentModels = useAgentModels(execAgent);
  const acpAgents = (catalog && catalog.agents || []).filter(a => a.acp);
  const activeRun = (planRuns || (defaults && defaults.plan_runs) || []).find(r => r.bot === botId && r.slug === slug);

  useEffect(() => {
    if (!botId || !slug || editing) return;
    let timer, stopped = false;
    const poll = async () => {
      let exists = false;
      try {
        const r = await api(`/api/bots/${botId}/plans/${slug}`);
        if (stopped) return;
        exists = !!r.exists;
        setData(r);
        setProblem("");
        if (exists && !prevExists.current) {
          prevExists.current = true;
          act.reload();
        } else {
          prevExists.current = exists;
        }
        if (revising) {
          if (exists && r.text !== revising.prevText) {
            const doneIdx = revising.sectionIndex;
            setRevising(null);
            setJustRevised(doneIdx);
            act.reload();
          } else if (revising.chatId) {
            try {
              const c = await api(`/api/chats/${revising.chatId}`);
              if (stopped) return;
              if (!c.busy) {
                const r2 = await api(`/api/bots/${botId}/plans/${slug}`);
                if (stopped) return;
                setData(r2);
                if (r2.exists && r2.text !== revising.prevText) {
                  const doneIdx = revising.sectionIndex;
                  setRevising(null);
                  setJustRevised(doneIdx);
                  act.reload();
                } else {
                  setRevising(null);
                  if (c.error) setProblem(c.error);
                }
              }
            } catch (_) {
              // Ignore transient chat poll errors while plan polling continues.
            }
          }
        }
      } catch (e) {
        if (!stopped) setProblem(e.message);
      }
      if (!stopped) timer = setTimeout(poll, revising ? REVISE_POLL_MS : (exists ? READY_POLL_MS : DRAFT_POLL_MS));
    };
    poll();
    return () => { stopped = true; clearTimeout(timer); };
  }, [botId, slug, editing, round, revising]);

  useEffect(() => {
    if (justRevised === null || justRevised === undefined) return;
    const timer = setTimeout(() => setJustRevised(null), 1800);
    return () => clearTimeout(timer);
  }, [justRevised]);

  useEffect(() => {
    if (editing && editorRef.current) editorRef.current.focus({ preventScroll: true });
  }, [editing]);

  useEffect(() => {
    if (reviseTarget && reviseInputRef.current) {
      requestAnimationFrame(() => reviseInputRef.current && reviseInputRef.current.focus({ preventScroll: true }));
    }
  }, [reviseTarget]);

  const isMin = !modal && !!(node && node.min);
  useEffect(() => {
    if (isMin || editing) {
      setSelPill(null);
      setReviseTarget(null);
      setExecOpen(false);
    }
  }, [isMin, editing]);

  useEffect(() => {
    if (revising || (activeRun && activeRun.busy)) setExecOpen(false);
  }, [!!revising, !!(activeRun && activeRun.busy)]);

  useEffect(() => {
    if (execOpen && execNotesRef.current) {
      requestAnimationFrame(() => execNotesRef.current && execNotesRef.current.focus({ preventScroll: true }));
    }
  }, [execOpen]);

  useEffect(() => {
    if (!execOpen) return;
    const onDown = e => {
      if (execRef.current && execRef.current.contains(e.target)) return;
      if (execBtnRef.current && execBtnRef.current.contains(e.target)) return;
      if (e.target.closest && e.target.closest(".popover")) return;
      setExecOpen(false);
    };
    const onKey = e => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        setExecOpen(false);
      }
    };
    addEventListener("pointerdown", onDown, true);
    addEventListener("keydown", onKey, true);
    return () => {
      removeEventListener("pointerdown", onDown, true);
      removeEventListener("keydown", onKey, true);
    };
  }, [execOpen]);

  useEffect(() => {
    if (!selPill) return;
    const body = bodyRef.current;
    const pill = pillRef.current;
    if (body && pill) {
      const clamped = Math.max(8, Math.min(selPill.centerX - pill.offsetWidth / 2, Math.max(8, body.clientWidth - pill.offsetWidth - 8)));
      if (Math.abs(clamped - selPill.left) > 1) {
        setSelPill(prev => prev ? { ...prev, left: clamped } : null);
      }
    }
    const onDown = e => {
      if (pillRef.current && pillRef.current.contains(e.target)) return;
      setSelPill(null);
    };
    const onKey = e => {
      if (e.key === "Escape") {
        e.preventDefault();
        setSelPill(null);
      }
    };
    addEventListener("pointerdown", onDown, true);
    addEventListener("keydown", onKey, true);
    return () => {
      removeEventListener("pointerdown", onDown, true);
      removeEventListener("keydown", onKey, true);
    };
  }, [selPill]);

  useEffect(() => {
    if (!reviseTarget) return;
    const onDown = e => {
      if (reviseRef.current && reviseRef.current.contains(e.target)) return;
      if (e.target.closest && e.target.closest(".popover")) return;
      setReviseTarget(null);
    };
    addEventListener("pointerdown", onDown, true);
    return () => removeEventListener("pointerdown", onDown, true);
  }, [reviseTarget]);

  const title = (data && data.title) || (plan && plan.title) || slug || "Plan";
  const isDrafting = !data || !data.exists;
  const sections = data && data.exists ? splitSections(data.text) : [];

  const startEdit = () => {
    setDraft((data && data.text) || "");
    setProblem("");
    setSelPill(null);
    setReviseTarget(null);
    setEditing(true);
  };

  const saveEdit = async e => {
    e.preventDefault();
    if (saving) return;
    setSaving(true);
    setProblem("");
    try {
      const saved = await api(`/api/bots/${botId}/plans/${slug}`, { text: draft });
      setData(prev => ({ ...(prev || {}), slug: saved.slug, path: saved.path, title: saved.title, text: draft, exists: true }));
      prevExists.current = true;
      setEditing(false);
      setRound(r => r + 1);
      await act.reload();
    } catch (err) {
      setProblem(err.message);
    } finally {
      setSaving(false);
    }
  };

  const openRevise = target => {
    if (revising) return;
    setExecOpen(false);
    setSelPill(null);
    setReviseErr("");
    setReviseText("");
    setReviseTarget(target);
  };

  const submitExecute = async e => {
    if (e) e.preventDefault();
    if (execBusy || !data || !data.exists) return;
    setExecBusy(true);
    setExecErr("");
    try {
      await act.executePlan(botId, slug, {
        model: execModel || undefined,
        engine: execAgent || undefined,
        notes: execNotes.trim() || undefined,
      });
      setExecOpen(false);
      setExecNotes("");
    } catch (err) {
      setExecErr(err.message);
    } finally {
      setExecBusy(false);
    }
  };

  const closeRevise = () => {
    setReviseTarget(null);
    setReviseErr("");
  };

  const submitRevise = async e => {
    if (e) e.preventDefault();
    const instruction = reviseText.trim();
    if (!instruction || !reviseTarget || submitting || revising || !data || !data.exists) return;
    const prevText = data.text || "";
    setSubmitting(true);
    setReviseErr("");
    try {
      const body = { instruction };
      if (reviseTarget.heading) body.section = reviseTarget.heading;
      if (reviseTarget.selection) body.selection = reviseTarget.selection;
      if (reviseAgent) body.engine = reviseAgent;
      if (reviseModel) body.model = reviseModel;
      const r = await api(`/api/bots/${botId}/plans/${slug}/revise`, body);
      setUndoStack(s => [...s.slice(-(MAX_UNDO - 1)), prevText]);
      setRevising({ sectionIndex: reviseTarget.sectionIndex, chatId: r.chat_id, prevText });
      setReviseTarget(null);
      setReviseText("");
    } catch (err) {
      setReviseErr(err.message);
    } finally {
      setSubmitting(false);
    }
  };

  const undoRevision = async () => {
    if (!undoStack.length || editing || revising || undoing) return;
    const prev = undoStack[undoStack.length - 1];
    setUndoing(true);
    setProblem("");
    try {
      const saved = await api(`/api/bots/${botId}/plans/${slug}`, { text: prev });
      setUndoStack(s => s.slice(0, -1));
      setData(d => ({ ...(d || {}), slug: saved.slug, path: saved.path, title: saved.title, text: prev, exists: true }));
      prevExists.current = true;
      setRound(r => r + 1);
      await act.reload();
    } catch (err) {
      setProblem(err.message);
    } finally {
      setUndoing(false);
    }
  };

  const handleBodyMouseUp = () => {
    if (editing || !data || !data.exists || revising) {
      setSelPill(null);
      return;
    }
    const sel = window.getSelection();
    if (!sel || sel.isCollapsed || sel.rangeCount === 0) {
      setSelPill(null);
      return;
    }
    const body = bodyRef.current;
    if (!body || !sel.anchorNode || !sel.focusNode || !body.contains(sel.anchorNode) || !body.contains(sel.focusNode)) {
      setSelPill(null);
      return;
    }
    const anchorEl = sel.anchorNode.nodeType === 1 ? sel.anchorNode : sel.anchorNode.parentElement;
    const focusEl = sel.focusNode.nodeType === 1 ? sel.focusNode : sel.focusNode.parentElement;
    if ((anchorEl && anchorEl.closest(".selection-pill, .revise-pill, .plan-sec-btn"))
      || (focusEl && focusEl.closest(".selection-pill, .revise-pill, .plan-sec-btn"))) {
      return;
    }
    const trimmed = sel.toString().trim();
    if (trimmed.length < MIN_SELECTION) {
      setSelPill(null);
      return;
    }
    const selectedText = trimmed.slice(0, MAX_SELECTION);
    const range = sel.getRangeAt(0);
    const rangeRect = range.getBoundingClientRect();
    const bodyRect = body.getBoundingClientRect();
    if (!rangeRect || (!rangeRect.width && !rangeRect.height) || !bodyRect.width) {
      setSelPill(null);
      return;
    }
    const scale = bodyRect.width / (body.offsetWidth || bodyRect.width || 1);
    const centerX = (rangeRect.left + rangeRect.width / 2 - bodyRect.left) / scale + body.scrollLeft;
    const relTop = (rangeRect.top - bodyRect.top) / scale + body.scrollTop;
    const relBottom = (rangeRect.bottom - bodyRect.top) / scale + body.scrollTop;
    const estWidth = 148;
    const left = Math.max(8, Math.min(centerX - estWidth / 2, Math.max(8, body.clientWidth - estWidth - 8)));
    const minVisibleTop = body.scrollTop + 8;
    const maxVisibleTop = Math.max(minVisibleTop, body.scrollTop + body.clientHeight - 40);
    const aboveTop = relTop - 38;
    const top = Math.max(minVisibleTop, Math.min(aboveTop >= minVisibleTop ? aboveTop : relBottom + 8, maxVisibleTop));
    const winRect = winRef.current ? winRef.current.getBoundingClientRect() : bodyRect;
    const winY = (rangeRect.bottom - winRect.top) / scale + 8;

    const secEl = (anchorEl && anchorEl.closest("[data-section]")) || (focusEl && focusEl.closest("[data-section]"));
    const sectionIndex = secEl ? +secEl.dataset.section : null;
    const secObj = sectionIndex !== null ? sections.find(s => s.index === sectionIndex) : null;
    const heading = (secObj && secObj.heading) || title;

    setSelPill({ left, centerX, top, winY, text: selectedText, sectionIndex, heading });
  };

  const winHeight = winRef.current ? winRef.current.clientHeight : (node ? node.h : 560);
  const reviseTop = reviseTarget ? Math.max(52, Math.min(reviseTarget.anchorY || 56, Math.max(52, winHeight - 210))) : 56;
  const reviseDown = reviseTop <= winHeight * 0.52;
  const effectiveModelLabel = reviseAgent
    ? (reviseModel ? `${reviseAgent} · ${shortModel(reviseModel)}` : reviseAgent)
    : shortModel(reviseModel || botModel || (defaults && defaults.model) || "");
  const reviseSnippet = reviseTarget && reviseTarget.selection
    ? reviseTarget.selection.replace(/\s+/g, " ").trim()
    : "";
  const nodeKey = node?.key || (botId && slug ? `plan:${botId}-${slug}` : "");
  const winStyle = modal ? { position: "relative", width: "100%", height: "100%" } : box(node, z);

  return html`<div ref=${winRef} class=${"window plan-window" + (focused ? " focused" : "") + (modal ? " modal-inner" : "")} style=${winStyle}
      onPointerDownCapture=${modal ? undefined : () => act.raise(nodeKey)}>
    <div class="bar plan-bar" data-key=${modal ? undefined : nodeKey}>
      ${modal && onBack && html`<button type="button" class="fg-back" onClick=${onBack}>← Back to Files</button>`}
      <span class="plan-bar-icon"><${PlanIcon} /></span>
      <b title=${title}>${title}</b>
      ${isDrafting && html`<span class="plan-badge" title="Waiting for bot to write the plan file"><i class="dot" />Drafting...</span>`}
      ${!isDrafting && revising && html`<button type="button" class="plan-badge plan-revising-badge"
        title="Revision in progress — click to open chat"
        onClick=${() => revising.chatId && act.openChat("bot:" + botId, revising.chatId, title)}>
        <i class="dot" />Revising...
      </button>`}
      ${!isDrafting && !editing && activeRun && activeRun.busy && html`<button type="button"
        class="plan-badge plan-exec-badge"
        title="Execution in progress — click to open chat"
        onClick=${() => act.openChat("bot:" + botId, activeRun.chat_id, title)}>
        <i class="dot" />Executing...
      </button>`}
      ${!isDrafting && !editing && !(activeRun && activeRun.busy) && !revising && html`<button type="button"
        ref=${execBtnRef}
        class=${"plan-exec-btn" + (execOpen ? " active" : "")}
        title="Execute this plan"
        aria-expanded=${execOpen}
        onClick=${() => { setExecErr(""); setReviseTarget(null); setExecOpen(o => !o); }}>
        <${PlayIcon} /><span>Execute</span>
      </button>`}
      <div class="head-actions">
        ${undoStack.length > 0 && !editing && !revising && data && data.exists && html`<button type="button" class="icon head-btn"
          disabled=${undoing} title="Undo last revision" aria-label="Undo last revision"
          onClick=${undoRevision}>
          <${UndoIcon} />
        </button>`}
        ${data && data.exists && html`<button type="button" class=${"icon head-btn" + (editing ? " active" : "")}
          title=${editing ? "Preview plan" : "Edit plan"} aria-label=${editing ? "Preview plan" : "Edit plan"}
          onClick=${() => editing ? setEditing(false) : startEdit()}>
          ${editing ? html`<${EyeIcon} />` : html`<${EditIcon} />`}
        </button>`}
        ${!modal && node && html`<button type="button" class="icon head-btn"
          title=${isMin ? "Expand" : "Minimize"} aria-label=${isMin ? "Expand" : "Minimize"}
          onClick=${() => act.change({ [nodeKey]: { min: !isMin } })}>
          <${MinimizeIcon} min=${isMin} />
        </button>`}
        <button type="button" class="icon head-btn danger-hover"
          title="Close the window; the plan file is kept" aria-label="Close the window; the plan file is kept"
          onClick=${() => modal ? (onClose && onClose()) : act.closePlan(nodeKey)}>
          <${CloseIcon} />
        </button>
      </div>
    </div>
    ${!isMin && html`
      ${problem && html`<div class="notice problem">${problem}</div>`}
      ${editing ? html`<form class="plan-editor" onSubmit=${saveEdit}>
        <textarea ref=${editorRef} value=${draft} onInput=${e => setDraft(e.currentTarget.value)}
          onKeyDown=${e => { if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); setEditing(false); } }}
          placeholder="# Plan Title&#10;&#10;## Goal&#10;..." />
        <div class="plan-editor-foot">
          <small class="hint">${data?.path || `docs/plans/${slug}.md`}</small>
          <div class="plan-editor-actions">
            <button type="button" onClick=${() => { setEditing(false); setProblem(""); }}>Cancel</button>
            <button type="submit" class="plan-save-btn" disabled=${saving}>${saving ? "Saving..." : "Save"}</button>
          </div>
        </div>
      </form>` : !data ? html`<div class="plan-body"><p class="hint">Loading plan...</p></div>`
      : !data.exists ? html`<div class="plan-body plan-drafting">
        <div class="plan-draft-card">
          <div class="plan-draft-head"><i class="dot" /><strong>Drafting plan...</strong></div>
          <p class="hint">Waiting for the bot to write <code>${data.path}</code>.</p>
          <div class="plan-shimmer">
            <span class="pulse" style="width: 72%" />
            <span class="pulse" style="width: 90%" />
            <span class="pulse" style="width: 58%" />
          </div>
          ${chatId && html`<button type="button" class="plan-jump-btn"
            onClick=${() => act.openChat("bot:" + botId, chatId, title)}>Open drafting chat</button>`}
        </div>
      </div>` : html`<div class="plan-body" ref=${bodyRef} onMouseUp=${handleBodyMouseUp}>
        ${sections.length ? sections.map(s => html`<section key=${s.index}
          class=${"plan-section" + (revising && revising.sectionIndex === s.index ? " revising" : "") + (justRevised === s.index ? " revised" : "")}
          data-section=${s.index}>
          <button type="button" class="plan-sec-btn" disabled=${!!revising}
            title=${s.heading ? `Revise "${s.heading}"` : "Revise section"}
            aria-label=${s.heading ? `Revise section ${s.heading}` : "Revise section"}
            onClick=${e => {
              const secEl = e.currentTarget.closest("[data-section]");
              const secRect = secEl && secEl.getBoundingClientRect();
              const winRect = winRef.current && winRef.current.getBoundingClientRect();
              const scale = winRect && winRef.current.offsetWidth ? winRect.width / winRef.current.offsetWidth : 1;
              const anchorY = secRect && winRect ? (secRect.top - winRect.top) / scale + 12 : 56;
              openRevise({
                type: "section",
                sectionIndex: s.index,
                heading: s.heading || title,
                selection: "",
                anchorY,
              });
            }}>
            <${SparkleIcon} /><span>Revise</span>
          </button>
          ${s.heading && html`<div class="plan-section-head"><h3 class="plan-section-title">${s.heading}</h3></div>`}
          ${s.body && html`<${Markdown} text=${s.body} />`}
        </section>`) : html`<p class="hint">This plan is empty.</p>`}
        ${selPill && html`<button type="button" ref=${pillRef} class="selection-pill"
          style=${{ left: selPill.left + "px", top: selPill.top + "px" }}
          onMouseDown=${e => e.preventDefault()}
          onPointerDown=${e => e.stopPropagation()}
          onClick=${() => openRevise({
            type: "selection",
            sectionIndex: selPill.sectionIndex,
            heading: selPill.heading,
            selection: selPill.text,
            anchorY: selPill.winY,
          })}>
          <${SparkleIcon} /><span>Revise selection</span>
        </button>`}
      </div>`}
      ${!editing && reviseTarget && html`<form ref=${reviseRef} class="revise-pill"
        style=${{ top: reviseTop + "px" }}
        onSubmit=${submitRevise}
        onKeyDown=${e => { if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); closeRevise(); } }}>
        <div class="revise-pill-head">
          <span class="revise-pill-label">
            <${SparkleIcon} />
            ${reviseTarget.type === "selection"
              ? html`<span class="revise-pill-quote" title=${reviseSnippet}>“${reviseSnippet.length > 68 ? reviseSnippet.slice(0, 65) + "..." : reviseSnippet}”</span>`
              : html`<span class="revise-pill-target">Section: <b>${reviseTarget.heading}</b></span>`}
          </span>
          <button type="button" class="icon revise-pill-close" title="Close" aria-label="Close" onClick=${closeRevise}>
            <${CloseIcon} />
          </button>
        </div>
        <textarea ref=${reviseInputRef} rows="2" placeholder="What should change in this section?" value=${reviseText}
          onInput=${e => { setReviseErr(""); setReviseText(e.currentTarget.value); }}
          onKeyDown=${e => {
            if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); closeRevise(); }
            else if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); submitRevise(); }
          }} />
        ${showOptions && html`<div class="revise-pill-controls">
          <${AgentSelect} value=${reviseAgent} agents=${acpAgents} directAcp=${true} down=${reviseDown}
            onSelect=${a => { setReviseAgent(a); setReviseModel(""); setReviseErr(""); }} />
          ${!reviseAgent
            ? html`<${ModelPicker} key="mico" value=${reviseModel}
                placeholder=${botModel || (defaults && defaults.model) || "provider/model"}
                models=${catalog && catalog.models} loading=${catalog && catalog.loading}
                onRefresh=${refreshModels} down=${reviseDown} label="mico model" defaultLabel="Use default"
                onSelect=${m => { setReviseModel(m); setReviseErr(""); }} />`
            : html`<${ModelPicker} key=${reviseAgent} value=${reviseModel}
                placeholder=${(agentModels.entry && agentModels.entry.default) || "default"}
                models=${agentModels.entry && agentModels.entry.models}
                providers=${agentModels.entry && agentModels.entry.providers}
                loading=${agentModels.loading} error=${agentModels.error}
                listable=${agentModels.entry ? agentModels.entry.listable : true}
                onRefresh=${agentModels.refresh} down=${reviseDown} label=${reviseAgent + " model"} defaultLabel="Agent default"
                onSelect=${m => { setReviseModel(m); setReviseErr(""); }} />`}
        </div>`}
        ${reviseErr && html`<div class="revise-pill-err">${reviseErr}</div>`}
        <div class="revise-pill-foot">
          <button type="button" class=${"revise-model-toggle" + (showOptions || reviseAgent || reviseModel ? " active" : "")}
            aria-expanded=${showOptions} title="Choose agent or model"
            onClick=${() => setShowOptions(o => !o)}>
            <${SlidersMiniIcon} />
            <span>${effectiveModelLabel || "Model"}</span>
          </button>
          <div class="revise-pill-actions">
            <button type="button" onClick=${closeRevise}>Cancel</button>
            <button type="submit" class="plan-create-btn" disabled=${submitting || !reviseText.trim()}>
              ${submitting ? "Revising..." : "Revise"}
            </button>
          </div>
        </div>
      </form>`}
      ${!editing && execOpen && data && data.exists && !(activeRun && activeRun.busy) && !revising && html`<form ref=${execRef}
        class="plan-popover plan-exec-popover"
        onSubmit=${submitExecute}
        onKeyDown=${e => { if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); setExecOpen(false); } }}>
        <div class="plan-popover-head">
          <strong>Execute plan</strong>
          <small>${slug}</small>
        </div>
        <textarea ref=${execNotesRef} rows="2" placeholder="Optional notes or constraints for execution..." value=${execNotes}
          onInput=${e => { setExecErr(""); setExecNotes(e.currentTarget.value); }}
          onKeyDown=${e => {
            if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); submitExecute(); }
          }} />
        <div class="plan-popover-controls">
          <${AgentSelect} value=${execAgent} agents=${acpAgents} directAcp=${true} down=${true}
            onSelect=${a => { setExecAgent(a); setExecModel(""); setExecErr(""); }} />
          ${!execAgent
            ? html`<${ModelPicker} key="mico" value=${execModel}
                placeholder=${botModel || (defaults && defaults.model) || "provider/model"}
                models=${catalog && catalog.models} loading=${catalog && catalog.loading}
                onRefresh=${refreshModels} down=${true} label="mico model" defaultLabel="Use default"
                onSelect=${m => { setExecModel(m); setExecErr(""); }} />`
            : html`<${ModelPicker} key=${execAgent} value=${execModel}
                placeholder=${(execAgentModels.entry && execAgentModels.entry.default) || "default"}
                models=${execAgentModels.entry && execAgentModels.entry.models}
                providers=${execAgentModels.entry && execAgentModels.entry.providers}
                loading=${execAgentModels.loading} error=${execAgentModels.error}
                listable=${execAgentModels.entry ? execAgentModels.entry.listable : true}
                onRefresh=${execAgentModels.refresh} down=${true} label=${execAgent + " model"} defaultLabel="Agent default"
                onSelect=${m => { setExecModel(m); setExecErr(""); }} />`}
        </div>
        ${execErr && html`<div class="plan-popover-err">${execErr}</div>`}
        <div class="plan-popover-foot">
          <button type="button" onClick=${() => setExecOpen(false)}>Cancel</button>
          <button type="submit" class="plan-create-btn" disabled=${execBusy}>
            ${execBusy ? "Starting..." : "Start execution"}
          </button>
        </div>
      </form>`}
      ${!modal && html`<div class="grip" data-resize=${nodeKey} title="Resize"></div>`}
    `}
  </div>`;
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
