// Interactive minimalist JSON Sketch / Canvas editor backed by @me/docs/sketches/<slug>.sketch.json.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { CloseIcon } from "./botdoc.js";
import { AgentSelect, ModelPicker, useAgentModels } from "./picker.js";

const COLORS = [
  { id: "slate", label: "Slate", hex: "#94a3b8" },
  { id: "blue", label: "Blue", hex: "#5aa9ff" },
  { id: "emerald", label: "Emerald", hex: "#4cc38a" },
  { id: "amber", label: "Amber", hex: "#e5b454" },
  { id: "purple", label: "Purple", hex: "#b88cff" },
];

const TOOLS = [
  { id: "select", label: "Select / Move" },
  { id: "box", label: "Box" },
  { id: "text", label: "Text note" },
  { id: "arrow", label: "Arrow" },
];

export const SketchIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <rect x="2" y="2.5" width="5.5" height="4.5" rx="1.2" stroke="currentColor" stroke-width="1.35" />
  <rect x="8.5" y="9" width="5.5" height="4.5" rx="1.2" stroke="currentColor" stroke-width="1.35" />
  <path d="M7.5 4.75h2.25A1.5 1.5 0 0 1 11.25 6.25V9" stroke="currentColor" stroke-width="1.35" stroke-linecap="round" />
  <path d="M9.75 7.5L11.25 9l1.5-1.5" stroke="currentColor" stroke-width="1.35" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const ToolIcon = ({ id }) => {
  if (id === "select") return html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M3.5 2.5l9 5.2-4.1 1.2-1.9 3.9-3-10.3Z" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
  </svg>`;
  if (id === "box") return html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <rect x="2.5" y="3.5" width="11" height="9" rx="1.8" stroke="currentColor" stroke-width="1.45" />
  </svg>`;
  if (id === "text") return html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M3.5 4h9M8 4v8.5M6 12.5h4" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
  </svg>`;
  return html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
    <path d="M3 12.5L12.5 3M8 3h4.5v4.5" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round" />
  </svg>`;
};

const TrashIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M3 4.5h10M6 4.5V3h4v1.5M5 4.5l.7 8.5h4.6l.7-8.5" stroke="currentColor" stroke-width="1.35" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const SparkleIcon = () => html`<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M8 1.75L9.35 5.65L13.25 7L9.35 8.35L8 12.25L6.65 8.35L2.75 7L6.65 5.65L8 1.75Z"
    stroke="currentColor" stroke-width="1.35" stroke-linejoin="round" />
</svg>`;

const uid = p => `${p}_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 6)}`;
const nodeBox = el => el.type === "box"
  ? { x: el.x, y: el.y, w: el.w || 180, h: el.h || 96 }
  : { x: el.x, y: el.y, w: el.w || 140, h: el.h || 34 };

function anchorPoint(rect, tx, ty) {
  const cx = rect.x + rect.w / 2, cy = rect.y + rect.h / 2;
  const dx = tx - cx, dy = ty - cy;
  if (!dx && !dy) return [cx, cy];
  const t = 1 / Math.max(Math.abs(dx) / (rect.w / 2), Math.abs(dy) / (rect.h / 2));
  return [cx + dx * t, cy + dy * t];
}

export function SketchWindow({ botId, slug, botModel, defaults, catalog, refreshModels, onBack, onClose, act }) {
  const [title, setTitle] = useState(slug || "Untitled sketch");
  const [elements, setElements] = useState([]);
  const [loading, setLoading] = useState(true);
  const [dirty, setDirty] = useState(false);
  const [saving, setSaving] = useState(false);
  const [problem, setProblem] = useState("");
  const [tool, setTool] = useState("select");
  const [color, setColor] = useState("blue");
  const [selectedId, setSelectedId] = useState(null);
  const [arrowFrom, setArrowFrom] = useState(null);
  const [editingId, setEditingId] = useState(null);
  const [editVal, setEditVal] = useState("");
  const [dragBox, setDragBox] = useState(null);
  const [askOpen, setAskOpen] = useState(false);
  const [askText, setAskText] = useState("");
  const [askAgent, setAskAgent] = useState("");
  const [askModel, setAskModel] = useState("");
  const [askBusy, setAskBusy] = useState(false);
  const [askErr, setAskErr] = useState("");
  const boardRef = useRef();
  const editInputRef = useRef();
  const askInputRef = useRef();
  const askPopRef = useRef();
  const askBtnRef = useRef();
  const agentModels = useAgentModels(askAgent);
  const acpAgents = (catalog && catalog.agents || []).filter(a => a.acp);

  useEffect(() => {
    if (!botId || !slug) return;
    let cancelled = false;
    setLoading(true);
    setProblem("");
    api(`/api/bots/${botId}/sketches/${slug}`).then(
      r => {
        if (cancelled) return;
        const d = r.data || {};
        setTitle(d.title || r.title || slug);
        setElements(Array.isArray(d.elements) ? d.elements : []);
        setDirty(false);
        setSelectedId(null);
        setArrowFrom(null);
        setEditingId(null);
        setLoading(false);
      },
      e => {
        if (cancelled) return;
        setProblem(e.message);
        setLoading(false);
      }
    );
    return () => { cancelled = true; };
  }, [botId, slug]);

  useEffect(() => {
    if (editingId && editInputRef.current) {
      editInputRef.current.focus({ preventScroll: true });
      editInputRef.current.select();
    }
  }, [editingId]);

  useEffect(() => {
    if (askOpen && askInputRef.current) {
      requestAnimationFrame(() => askInputRef.current && askInputRef.current.focus({ preventScroll: true }));
    }
  }, [askOpen]);

  useEffect(() => {
    if (!askOpen) return;
    const onDown = e => {
      if (askPopRef.current && askPopRef.current.contains(e.target)) return;
      if (askBtnRef.current && askBtnRef.current.contains(e.target)) return;
      if (e.target.closest && e.target.closest(".popover")) return;
      setAskOpen(false);
    };
    addEventListener("pointerdown", onDown, true);
    return () => removeEventListener("pointerdown", onDown, true);
  }, [askOpen]);

  const save = async () => {
    if (saving) return false;
    setSaving(true);
    setProblem("");
    const cleanTitle = title.trim() || slug || "Untitled sketch";
    try {
      const r = await api(`/api/bots/${botId}/sketches/${slug}`, {
        data: { version: 1, title: cleanTitle, elements },
      });
      setTitle(r.title || cleanTitle);
      setDirty(false);
      if (act && act.reload) await act.reload();
      return true;
    } catch (err) {
      setProblem(err.message);
      return false;
    } finally {
      setSaving(false);
    }
  };

  const deleteSelected = () => {
    if (!selectedId) return;
    setElements(prev => prev.filter(el => el.id !== selectedId && el.from !== selectedId && el.to !== selectedId));
    setSelectedId(null);
    setEditingId(null);
    setDirty(true);
  };

  useEffect(() => {
    const onKey = e => {
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "s") {
        e.preventDefault();
        save();
        return;
      }
      if (e.key === "Escape") {
        if (editingId) { e.preventDefault(); e.stopPropagation(); setEditingId(null); return; }
        if (askOpen) { e.preventDefault(); e.stopPropagation(); setAskOpen(false); return; }
        if (arrowFrom) { e.preventDefault(); e.stopPropagation(); setArrowFrom(null); return; }
      }
      const tag = e.target && e.target.tagName;
      if ((e.key === "Delete" || e.key === "Backspace") && tag !== "INPUT" && tag !== "TEXTAREA" && !editingId) {
        if (selectedId) { e.preventDefault(); deleteSelected(); }
      }
    };
    addEventListener("keydown", onKey);
    return () => removeEventListener("keydown", onKey);
  });

  const boardPoint = e => {
    const el = boardRef.current;
    const r = el.getBoundingClientRect();
    return { x: Math.round(e.clientX - r.left + el.scrollLeft), y: Math.round(e.clientY - r.top + el.scrollTop) };
  };

  const commitEdit = () => {
    if (!editingId) return;
    const id = editingId, val = editVal;
    setEditingId(null);
    setElements(prev => prev.map(el => el.id === id ? { ...el, label: val } : el));
    setDirty(true);
  };

  const onBoardDown = e => {
    if (e.button !== 0 || e.target.closest(".sketch-node, .sketch-arrow-label, .sketch-arrow-hit")) return;
    if (editingId) commitEdit();
    const p = boardPoint(e);
    if (tool === "box") {
      setDragBox({ x1: p.x, y1: p.y, x2: p.x, y2: p.y });
      const move = ev => { const q = boardPoint(ev); setDragBox(b => b ? { ...b, x2: q.x, y2: q.y } : null); };
      const up = ev => {
        removeEventListener("pointermove", move);
        removeEventListener("pointerup", up);
        const q = boardPoint(ev);
        setDragBox(null);
        const rw = Math.abs(q.x - p.x), rh = Math.abs(q.y - p.y);
        const el = {
          id: uid("box"), type: "box", color, label: "Box",
          x: rw >= 24 ? Math.min(p.x, q.x) : Math.max(16, p.x - 90),
          y: rh >= 24 ? Math.min(p.y, q.y) : Math.max(16, p.y - 48),
          w: rw >= 24 ? Math.max(80, rw) : 180,
          h: rh >= 24 ? Math.max(48, rh) : 96,
        };
        setElements(prev => [...prev, el]);
        setSelectedId(el.id);
        setTool("select");
        setDirty(true);
      };
      addEventListener("pointermove", move);
      addEventListener("pointerup", up);
      return;
    }
    if (tool === "text") {
      const el = { id: uid("txt"), type: "text", x: Math.max(16, p.x - 40), y: Math.max(16, p.y - 14), label: "Note", color };
      setElements(prev => [...prev, el]);
      setSelectedId(el.id);
      setEditingId(el.id);
      setEditVal("Note");
      setTool("select");
      setDirty(true);
      return;
    }
    setSelectedId(null);
    setArrowFrom(null);
  };

  const onNodeDown = (e, el) => {
    if (e.button !== 0 || editingId === el.id) return;
    e.stopPropagation();
    if (tool === "arrow") {
      if (!arrowFrom) { setArrowFrom(el.id); setSelectedId(el.id); return; }
      if (arrowFrom !== el.id) {
        const arr = { id: uid("arr"), type: "arrow", from: arrowFrom, to: el.id, color };
        setElements(prev => [...prev, arr]);
        setSelectedId(arr.id);
        setDirty(true);
      }
      setArrowFrom(null);
      return;
    }
    setSelectedId(el.id);
    const sx = e.clientX, sy = e.clientY, ox = el.x, oy = el.y;
    let moved = false;
    const move = ev => {
      const dx = Math.round(ev.clientX - sx), dy = Math.round(ev.clientY - sy);
      if (!moved && Math.hypot(dx, dy) < 3) return;
      moved = true;
      setElements(prev => prev.map(item => item.id === el.id ? { ...item, x: Math.max(0, ox + dx), y: Math.max(0, oy + dy) } : item));
      setDirty(true);
    };
    const up = () => { removeEventListener("pointermove", move); removeEventListener("pointerup", up); };
    addEventListener("pointermove", move);
    addEventListener("pointerup", up);
  };

  const onResizeDown = (e, el) => {
    e.stopPropagation();
    const sx = e.clientX, sy = e.clientY, ow = el.w || 180, oh = el.h || 96;
    const move = ev => {
      const w = Math.max(80, Math.round(ow + ev.clientX - sx));
      const h = Math.max(48, Math.round(oh + ev.clientY - sy));
      setElements(prev => prev.map(item => item.id === el.id ? { ...item, w, h } : item));
      setDirty(true);
    };
    const up = () => { removeEventListener("pointermove", move); removeEventListener("pointerup", up); };
    addEventListener("pointermove", move);
    addEventListener("pointerup", up);
  };

  const pickColor = cid => {
    setColor(cid);
    if (selectedId) {
      setElements(prev => prev.map(el => el.id === selectedId ? { ...el, color: cid } : el));
      setDirty(true);
    }
  };

  const submitAsk = async e => {
    if (e) e.preventDefault();
    const instruction = askText.trim();
    if (!instruction || askBusy) return;
    setAskBusy(true);
    setAskErr("");
    try {
      if (dirty && !(await save())) { setAskBusy(false); return; }
      const body = { instruction };
      if (askAgent) body.engine = askAgent;
      if (askModel) body.model = askModel;
      const r = await api(`/api/bots/${botId}/sketches/${slug}/ask`, body);
      setAskOpen(false);
      setAskText("");
      if (act && act.openChat) act.openChat("bot:" + botId, r.chat_id, title || slug);
    } catch (err) {
      setAskErr(err.message);
    } finally {
      setAskBusy(false);
    }
  };

  const selectedEl = elements.find(el => el.id === selectedId) || null;
  const activeColor = (selectedEl && selectedEl.color) || color;
  const byId = new Map(elements.map(el => [el.id, el]));
  const arrows = elements.filter(el => el.type === "arrow");
  const nodes = elements.filter(el => el.type !== "arrow");
  const svgW = Math.max(960, ...nodes.map(n => (n.x || 0) + (n.w || 180) + 120));
  const svgH = Math.max(640, ...nodes.map(n => (n.y || 0) + (n.h || 96) + 120));

  return html`<div class="sketch-win">
    <div class="sketch-topbar">
      ${onBack && html`<button type="button" class="fg-back" onClick=${onBack}>← Back to Files</button>`}
      <span class="sketch-bar-icon"><${SketchIcon} /></span>
      <input class="sketch-title-input" value=${title} aria-label="Sketch title"
        onInput=${e => { setTitle(e.currentTarget.value); setDirty(true); }} />
      ${dirty && html`<span class="sketch-dirty" title="Unsaved changes" aria-label="Unsaved changes" />`}
      <div class="sketch-top-actions">
        <button type="button" class=${"sketch-save-btn" + (dirty ? " primary" : "")} disabled=${saving}
          title="Save sketch (Ctrl+S)" onClick=${save}>${saving ? "Saving..." : "Save"}</button>
        <button type="button" ref=${askBtnRef} class=${"sketch-ask-btn" + (askOpen ? " active" : "")}
          aria-expanded=${askOpen} onClick=${() => { setAskErr(""); setAskOpen(o => !o); }}>
          <${SparkleIcon} /><span>Ask bot</span>
        </button>
        ${onClose && html`<button type="button" class="icon head-btn danger-hover" aria-label="Close" title="Close"
          onClick=${onClose}><${CloseIcon} /></button>`}
      </div>
    </div>

    ${askOpen && html`<form ref=${askPopRef} class="plan-popover sketch-ask-popover" onSubmit=${submitAsk}>
      <div class="plan-popover-head"><strong>Ask bot about sketch</strong><small>${slug}</small></div>
      <textarea ref=${askInputRef} rows="3" placeholder="e.g. Add error handling boxes and label the auth flow"
        value=${askText} onInput=${e => { setAskErr(""); setAskText(e.currentTarget.value); }}
        onKeyDown=${e => { if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); submitAsk(); } }} />
      <div class="plan-popover-controls">
        <${AgentSelect} value=${askAgent} agents=${acpAgents} directAcp=${true} down=${true}
          onSelect=${a => { setAskAgent(a); setAskModel(""); setAskErr(""); }} />
        ${!askAgent
          ? html`<${ModelPicker} key="mico" value=${askModel}
              placeholder=${botModel || (defaults && defaults.model) || "provider/model"}
              models=${catalog && catalog.models} loading=${catalog && catalog.loading}
              onRefresh=${refreshModels} down=${true} label="mico model" defaultLabel="Use default"
              onSelect=${m => { setAskModel(m); setAskErr(""); }} />`
          : html`<${ModelPicker} key=${askAgent} value=${askModel}
              placeholder=${(agentModels.entry && agentModels.entry.default) || "default"}
              models=${agentModels.entry && agentModels.entry.models} providers=${agentModels.entry && agentModels.entry.providers}
              loading=${agentModels.loading} error=${agentModels.error}
              listable=${agentModels.entry ? agentModels.entry.listable : true}
              onRefresh=${agentModels.refresh} down=${true} label=${askAgent + " model"} defaultLabel="Agent default"
              onSelect=${m => { setAskModel(m); setAskErr(""); }} />`}
        <div class="fg-create-actions">
          <button type="button" onClick=${() => setAskOpen(false)}>Cancel</button>
          <button type="submit" class="plan-create-btn" disabled=${askBusy || !askText.trim()}>${askBusy ? "Sending..." : "Ask"}</button>
        </div>
      </div>
      ${askErr && html`<div class="plan-popover-err">${askErr}</div>`}
    </form>`}

    <div class="sketch-toolbar" role="toolbar" aria-label="Sketch tools">
      <div class="sketch-tool-group">
        ${TOOLS.map(t => html`<button key=${t.id} type="button"
          class=${"sketch-tool-btn" + (tool === t.id ? " active" : "")}
          title=${t.label} aria-pressed=${tool === t.id}
          onClick=${() => { setTool(t.id); setArrowFrom(null); }}>
          <${ToolIcon} id=${t.id} /><span>${t.label.split(" ")[0]}</span>
        </button>`)}
      </div>
      <div class="sketch-swatches" role="group" aria-label="Element color">
        ${COLORS.map(c => html`<button key=${c.id} type="button"
          class=${"sketch-swatch" + (activeColor === c.id ? " active" : "")}
          style=${{ "--sw": c.hex }} title=${c.label} aria-label=${c.label}
          onClick=${() => pickColor(c.id)} />`)}
      </div>
      <button type="button" class="sketch-tool-btn danger" disabled=${!selectedId} title="Delete selected (Del)"
        onClick=${deleteSelected}><${TrashIcon} /><span>Delete</span></button>
      ${tool === "arrow" && html`<span class="sketch-hint">${arrowFrom ? "Click target element" : "Click source element"}</span>`}
    </div>

    ${problem && html`<div class="notice problem">${problem}</div>`}

    <div ref=${boardRef} class=${"sketch-board tool-" + tool} onPointerDown=${onBoardDown}>
      ${loading ? html`<div class="sketch-empty">Loading sketch...</div>`
      : !elements.length && !dragBox && html`<div class="sketch-empty">Choose Box, Text, or Arrow above, or ask the bot to draft a diagram.</div>`}
      <svg class="sketch-svg" style=${{ width: svgW + "px", height: svgH + "px" }} aria-hidden="true">
        <defs>
          ${COLORS.map(c => html`<marker key=${c.id} id=${"sketch-arr-" + c.id} viewBox="0 0 10 10"
              refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">
            <path d="M 1 1.5 L 8.5 5 L 1 8.5 z" fill=${c.hex} />
          </marker>`)}
        </defs>
        ${arrows.map(el => {
          const a = byId.get(el.from), b = byId.get(el.to);
          if (!a || !b || a.type === "arrow" || b.type === "arrow") return null;
          const ra = nodeBox(a), rb = nodeBox(b);
          const [x1, y1] = anchorPoint(ra, rb.x + rb.w / 2, rb.y + rb.h / 2);
          const [x2, y2] = anchorPoint(rb, ra.x + ra.w / 2, ra.y + ra.h / 2);
          const c = COLORS.some(x => x.id === el.color) ? el.color : "slate";
          const hex = COLORS.find(x => x.id === c).hex;
          const sel = selectedId === el.id;
          return html`<g key=${el.id} class=${"sketch-arrow" + (sel ? " selected" : "")}>
            <line class="sketch-arrow-hit" x1=${x1} y1=${y1} x2=${x2} y2=${y2} stroke="transparent" stroke-width="14"
              onPointerDown=${e => { e.stopPropagation(); setSelectedId(el.id); }}
              onDblClick=${e => { e.stopPropagation(); setEditingId(el.id); setEditVal(el.label || ""); }} />
            <line x1=${x1} y1=${y1} x2=${x2} y2=${y2} stroke=${hex} stroke-width=${sel ? 2.6 : 2}
              marker-end=${`url(#sketch-arr-${c})`} />
          </g>`;
        })}
      </svg>

      ${arrows.map(el => {
        const a = byId.get(el.from), b = byId.get(el.to);
        if (!a || !b || a.type === "arrow" || b.type === "arrow") return null;
        if (!el.label && editingId !== el.id) return null;
        const ra = nodeBox(a), rb = nodeBox(b);
        const [x1, y1] = anchorPoint(ra, rb.x + rb.w / 2, rb.y + rb.h / 2);
        const [x2, y2] = anchorPoint(rb, ra.x + ra.w / 2, ra.y + ra.h / 2);
        const style = { left: Math.round((x1 + x2) / 2) + "px", top: Math.round((y1 + y2) / 2) + "px" };
        return html`<div key=${"lbl-" + el.id} class="sketch-arrow-label" style=${style}
          onDblClick=${e => { e.stopPropagation(); setEditingId(el.id); setEditVal(el.label || ""); }}>
          ${editingId === el.id
            ? html`<input ref=${editInputRef} class="sketch-inline-input" value=${editVal}
                onInput=${e => setEditVal(e.currentTarget.value)}
                onBlur=${commitEdit}
                onKeyDown=${e => { if (e.key === "Enter") commitEdit(); else if (e.key === "Escape") setEditingId(null); }} />`
            : el.label}
        </div>`;
      })}

      ${nodes.map(el => {
        const sel = selectedId === el.id, isSrc = arrowFrom === el.id;
        const c = el.color || "slate";
        const style = el.type === "box"
          ? { left: el.x + "px", top: el.y + "px", width: (el.w || 180) + "px", height: (el.h || 96) + "px" }
          : { left: el.x + "px", top: el.y + "px" };
        return html`<div key=${el.id}
          class=${`sketch-node sketch-${el.type} tint-${c}${sel ? " selected" : ""}${isSrc ? " arrow-src" : ""}`}
          style=${style}
          onPointerDown=${e => onNodeDown(e, el)}
          onDblClick=${e => { e.stopPropagation(); setEditingId(el.id); setEditVal(el.label || ""); }}>
          ${editingId === el.id
            ? html`<input ref=${editInputRef} class="sketch-inline-input" value=${editVal}
                onInput=${e => setEditVal(e.currentTarget.value)}
                onBlur=${commitEdit}
                onKeyDown=${e => { if (e.key === "Enter") commitEdit(); else if (e.key === "Escape") setEditingId(null); }} />`
            : html`<span class="sketch-node-label">${el.label || ""}</span>`}
          ${el.type === "box" && sel && tool === "select" && html`<div class="sketch-resize"
            title="Resize" onPointerDown=${e => onResizeDown(e, el)} />`}
        </div>`;
      })}

      ${dragBox && html`<div class="sketch-drag-preview" style=${{
        left: Math.min(dragBox.x1, dragBox.x2) + "px",
        top: Math.min(dragBox.y1, dragBox.y2) + "px",
        width: Math.abs(dragBox.x2 - dragBox.x1) + "px",
        height: Math.abs(dragBox.y2 - dragBox.y1) + "px",
      }} />`}
    </div>
  </div>`;
}
