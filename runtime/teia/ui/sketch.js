// Interactive minimalist JSON Sketch / Canvas editor backed by @me/docs/sketches/<slug>.sketch.json.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { CloseIcon } from "./botdoc.js";
import { ConfirmDelete } from "./canvas.js";
import { Chat } from "./chat.js";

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

const ChatIcon = () => html`<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2.5 3.5A1.5 1.5 0 0 1 4 2h8a1.5 1.5 0 0 1 1.5 1.5v6A1.5 1.5 0 0 1 12 11H6.5l-3 2.5V11H4A1.5 1.5 0 0 1 2.5 9.5v-6Z"
    stroke="currentColor" stroke-width="1.35" stroke-linejoin="round" />
</svg>`;

const uid = p => `${p}_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 6)}`;
const DEFAULT_TABS = () => [{ tabId: "t1", chatId: null, title: "Chat 1" }];
const sketchChatKey = (botId, slug) => `teia sketch chat:${botId}:${slug}`;

function maxTabSeq(tabs) {
  let max = 1;
  for (const t of tabs) {
    const m = typeof t.tabId === "string" && t.tabId.match(/^t(\d+)$/);
    if (m) max = Math.max(max, Number(m[1]));
  }
  return max;
}

function loadChatState(botId, slug) {
  const key = botId && slug ? sketchChatKey(botId, slug) : "";
  const fallback = { key, open: false, activeTabId: "t1", tabs: DEFAULT_TABS(), nextSeq: 1 };
  if (!key) return fallback;
  try {
    const raw = localStorage.getItem(key);
    if (!raw) return fallback;
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object") return fallback;
    const seen = new Set();
    const tabs = [];
    for (const t of Array.isArray(parsed.tabs) ? parsed.tabs : []) {
      if (!t || typeof t !== "object" || typeof t.tabId !== "string" || !t.tabId || seen.has(t.tabId)) continue;
      seen.add(t.tabId);
      const chatId = typeof t.chatId === "number" && Number.isFinite(t.chatId) ? t.chatId : null;
      const title = typeof t.title === "string" && t.title ? t.title : "Chat";
      tabs.push({ tabId: t.tabId, chatId, title });
    }
    if (!tabs.length) return fallback;
    const activeTabId = typeof parsed.activeTabId === "string" && seen.has(parsed.activeTabId)
      ? parsed.activeTabId
      : tabs[0].tabId;
    return { key, open: Boolean(parsed.open), activeTabId, tabs, nextSeq: maxTabSeq(tabs) };
  } catch {
    return fallback;
  }
}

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

export function SketchWindow({ botId, slug, workspaceId, botModel, defaults, catalog, refreshModels, onBack, onClose, act }) {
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
  const [chatState, setChatState] = useState(() => loadChatState(botId, slug));
  const chatOpen = chatState.open;
  const tabs = chatState.tabs;
  const activeTabId = chatState.activeTabId;
  const nextTabSeq = useRef(chatState.nextSeq);
  const lastRemoteRef = useRef("");
  const boardRef = useRef();
  const editInputRef = useRef();
  const dragCleanupRef = useRef(null);

  useEffect(() => () => {
    if (dragCleanupRef.current) dragCleanupRef.current();
  }, []);

  useEffect(() => {
    const key = botId && slug ? sketchChatKey(botId, slug) : "";
    if (chatState.key !== key) {
      const restored = loadChatState(botId, slug);
      nextTabSeq.current = restored.nextSeq;
      setChatState(restored);
    }
  }, [botId, slug]);

  useEffect(() => {
    const key = botId && slug ? sketchChatKey(botId, slug) : "";
    if (!key || chatState.key !== key) return;
    try {
      localStorage.setItem(key, JSON.stringify({
        open: Boolean(chatState.open),
        activeTabId: chatState.activeTabId,
        tabs: chatState.tabs.map(t => ({ tabId: t.tabId, chatId: t.chatId ?? null, title: t.title })),
      }));
    } catch {}
  }, [botId, slug, chatState]);

  useEffect(() => {
    if (!botId || !slug) return;
    let cancelled = false;
    setLoading(true);
    setProblem("");
    api(`/api/bots/${botId}/sketches/${slug}`).then(
      r => {
        if (cancelled) return;
        const d = r.data || {};
        const nextTitle = d.title || r.title || slug;
        const nextElems = Array.isArray(d.elements) ? d.elements : [];
        lastRemoteRef.current = JSON.stringify({ title: nextTitle, elements: nextElems });
        setTitle(nextTitle);
        setElements(nextElems);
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

  // Live auto-refresh while side-chat is open and there are no unsaved local edits.
  useEffect(() => {
    if (!botId || !slug || !chatOpen || dirty || loading || editingId) return;
    let cancelled = false, timer;
    const poll = async () => {
      try {
        const r = await api(`/api/bots/${botId}/sketches/${slug}`);
        if (cancelled) return;
        const d = r.data || {};
        const nextTitle = d.title || r.title || slug;
        const nextElems = Array.isArray(d.elements) ? d.elements : [];
        const sig = JSON.stringify({ title: nextTitle, elements: nextElems });
        if (sig !== lastRemoteRef.current) {
          lastRemoteRef.current = sig;
          setTitle(nextTitle);
          setElements(nextElems);
          setSelectedId(cur => cur && nextElems.some(el => el.id === cur) ? cur : null);
          setArrowFrom(cur => cur && nextElems.some(el => el.id === cur) ? cur : null);
        }
      } catch {}
      if (!cancelled) timer = setTimeout(poll, 2500);
    };
    timer = setTimeout(poll, 2500);
    return () => { cancelled = true; clearTimeout(timer); };
  }, [botId, slug, chatOpen, dirty, loading, editingId]);

  const save = async () => {
    if (saving) return false;
    setSaving(true);
    setProblem("");
    const cleanTitle = title.trim() || slug || "Untitled sketch";
    try {
      const r = await api(`/api/bots/${botId}/sketches/${slug}`, {
        data: { version: 1, title: cleanTitle, elements },
      });
      const savedTitle = r.title || cleanTitle;
      lastRemoteRef.current = JSON.stringify({ title: savedTitle, elements });
      setTitle(savedTitle);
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
        if (arrowFrom) { e.preventDefault(); e.stopPropagation(); setArrowFrom(null); return; }
      }
      const tag = e.target && e.target.tagName;
      if ((e.key === "Delete" || e.key === "Backspace") && tag !== "INPUT" && tag !== "TEXTAREA"
          && !editingId && !(e.target && e.target.closest && e.target.closest(".sketch-side-chat"))) {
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
      if (dragCleanupRef.current) dragCleanupRef.current();
      setDragBox({ x1: p.x, y1: p.y, x2: p.x, y2: p.y });
      const move = ev => { const q = boardPoint(ev); setDragBox(b => b ? { ...b, x2: q.x, y2: q.y } : null); };
      const stopDrag = () => {
        removeEventListener("pointermove", move);
        removeEventListener("pointerup", up);
        removeEventListener("pointercancel", cancel);
        if (dragCleanupRef.current === stopDrag) dragCleanupRef.current = null;
      };
      const cancel = () => {
        stopDrag();
        setDragBox(null);
      };
      const up = ev => {
        stopDrag();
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
      dragCleanupRef.current = stopDrag;
      addEventListener("pointermove", move);
      addEventListener("pointerup", up);
      addEventListener("pointercancel", cancel);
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
    if (dragCleanupRef.current) dragCleanupRef.current();
    const sx = e.clientX, sy = e.clientY, ox = el.x, oy = el.y;
    let moved = false;
    const move = ev => {
      const dx = Math.round(ev.clientX - sx), dy = Math.round(ev.clientY - sy);
      if (!moved && Math.hypot(dx, dy) < 3) return;
      moved = true;
      setElements(prev => prev.map(item => item.id === el.id ? { ...item, x: Math.max(0, ox + dx), y: Math.max(0, oy + dy) } : item));
      setDirty(true);
    };
    const up = () => {
      removeEventListener("pointermove", move);
      removeEventListener("pointerup", up);
      removeEventListener("pointercancel", up);
      if (dragCleanupRef.current === up) dragCleanupRef.current = null;
    };
    dragCleanupRef.current = up;
    addEventListener("pointermove", move);
    addEventListener("pointerup", up);
    addEventListener("pointercancel", up);
  };

  const onResizeDown = (e, el) => {
    e.stopPropagation();
    if (dragCleanupRef.current) dragCleanupRef.current();
    const sx = e.clientX, sy = e.clientY, ow = el.w || 180, oh = el.h || 96;
    const move = ev => {
      const w = Math.max(80, Math.round(ow + ev.clientX - sx));
      const h = Math.max(48, Math.round(oh + ev.clientY - sy));
      setElements(prev => prev.map(item => item.id === el.id ? { ...item, w, h } : item));
      setDirty(true);
    };
    const up = () => {
      removeEventListener("pointermove", move);
      removeEventListener("pointerup", up);
      removeEventListener("pointercancel", up);
      if (dragCleanupRef.current === up) dragCleanupRef.current = null;
    };
    dragCleanupRef.current = up;
    addEventListener("pointermove", move);
    addEventListener("pointerup", up);
    addEventListener("pointercancel", up);
  };

  const pickColor = cid => {
    setColor(cid);
    if (selectedId) {
      setElements(prev => prev.map(el => el.id === selectedId ? { ...el, color: cid } : el));
      setDirty(true);
    }
  };

  const addTab = () => {
    const n = ++nextTabSeq.current;
    const tabId = "t" + n;
    setChatState(prev => ({
      ...prev,
      tabs: [...prev.tabs, { tabId, chatId: null, title: "Chat " + n }],
      activeTabId: tabId,
    }));
  };

  const closeTab = (e, tabId) => {
    e.stopPropagation();
    setChatState(prev => {
      if (prev.tabs.length <= 1) return prev;
      const idx = prev.tabs.findIndex(t => t.tabId === tabId);
      const next = prev.tabs.filter(t => t.tabId !== tabId);
      let nextActive = prev.activeTabId;
      if (nextActive === tabId) {
        const fallback = next[Math.min(idx, next.length - 1)];
        if (fallback) nextActive = fallback.tabId;
      }
      return { ...prev, tabs: next, activeTabId: nextActive };
    });
  };

  const activeTab = tabs.find(t => t.tabId === activeTabId) || tabs[0];
  const selectedEl = elements.find(el => el.id === selectedId) || null;
  const activeColor = (selectedEl && selectedEl.color) || color;
  const byId = new Map(elements.map(el => [el.id, el]));
  const arrows = elements.filter(el => el.type === "arrow");
  const nodes = elements.filter(el => el.type !== "arrow");
  const svgW = Math.max(960, ...nodes.map(n => (n.x || 0) + (n.w || 180) + 120));
  const svgH = Math.max(640, ...nodes.map(n => (n.y || 0) + (n.h || 96) + 120));

  return html`<div class=${"sketch-win sketch-window" + (chatOpen ? " with-chat" : "")}>
    <div class="sketch-topbar">
      ${onBack && html`<button type="button" class="fg-back" onClick=${onBack}>← Back to Files</button>`}
      <span class="sketch-bar-icon"><${SketchIcon} /></span>
      <input class="sketch-title-input" value=${title} aria-label="Sketch title"
        onInput=${e => { setTitle(e.currentTarget.value); setDirty(true); }} />
      ${dirty && html`<span class="sketch-dirty" title="Unsaved changes" aria-label="Unsaved changes" />`}
      <div class="sketch-top-actions">
        <button type="button" class=${"sketch-save-btn" + (dirty ? " primary" : "")} disabled=${saving}
          title="Save sketch (Ctrl+S)" onClick=${save}>${saving ? "Saving..." : "Save"}</button>
        <button type="button" class=${"sketch-ask-btn" + (chatOpen ? " active" : "")}
          aria-pressed=${chatOpen} title="Toggle sketch side-chat"
          onClick=${() => setChatState(prev => ({ ...prev, open: !prev.open }))}>
          <${ChatIcon} /><span>Chat</span>
        </button>
        ${act && act.removeSketch && html`<${ConfirmDelete} cls="head-btn" label="Delete sketch" resetKey=${slug}
          onConfirm=${() => act.removeSketch(botId, slug)} />`}
        ${onClose && html`<button type="button" class="icon head-btn danger-hover" aria-label="Close" title="Close"
          onClick=${onClose}><${CloseIcon} /></button>`}
      </div>
    </div>

    <div class="sketch-workspace">
      <div class="sketch-canvas-pane">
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
      </div>

      ${chatOpen && activeTab && html`<div class="sketch-side-chat" role="complementary" aria-label="Sketch chat">
        <div class="sketch-chat-tabs" role="tablist" aria-label="Sketch chat tabs">
          ${tabs.map(tab => {
            const active = tab.tabId === activeTab.tabId;
            return html`<div key=${tab.tabId} role="tab" aria-selected=${active} tabindex="0"
              class=${"sketch-chat-tab" + (active ? " active" : "")}
              onClick=${() => setChatState(prev => ({ ...prev, activeTabId: tab.tabId }))}
              onKeyDown=${e => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); setChatState(prev => ({ ...prev, activeTabId: tab.tabId })); } }}>
              <span class="sketch-chat-tab-title" title=${tab.title}>${tab.title}</span>
              ${tabs.length > 1 && html`<button type="button" class="sketch-chat-tab-close"
                aria-label=${"Close " + tab.title} title="Close tab"
                onClick=${e => closeTab(e, tab.tabId)}>×</button>`}
            </div>`;
          })}
          <button type="button" class="sketch-chat-tab-add" aria-label="New chat tab" title="New chat tab"
            onClick=${addTab}>+</button>
        </div>
        <div class="sketch-chat-body">
          <${Chat} key=${activeTab.tabId} window=${"sketch:" + slug + ":" + activeTab.tabId}
            id=${activeTab.chatId} isBot=${true} workspace=${workspaceId}
            start=${"/api/bots/" + botId + "/chats"}
            sketchContext=${{ botId, slug, onBeforeAsk: dirty ? save : null }}
            defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels}
            onCreated=${newId => {
              const tid = activeTab.tabId;
              setChatState(prev => ({
                ...prev,
                tabs: prev.tabs.map(t => t.tabId === tid ? { ...t, chatId: newId } : t),
              }));
              if (act && act.registerArtifactChat) act.registerArtifactChat(newId, { botId, kind: "sketch", slug, title: title || slug });
              if (act && act.reload) act.reload();
            }}
            onTitle=${(cid, t) => {
              if (t) setChatState(prev => ({
                ...prev,
                tabs: prev.tabs.map(tab => tab.chatId === cid ? { ...tab, title: t } : tab),
              }));
            }}
            onTask=${act && act.showTask} />
        </div>
      </div>`}
    </div>
  </div>`;
}
