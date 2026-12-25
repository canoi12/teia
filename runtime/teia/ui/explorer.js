// Reusable file system explorer panel: tree or icon grid + file viewer/editor.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { FileGrid } from "./filegrid.js";
import { FileTree, FilesIcon } from "./filetree.js";
import { highlightText, langFromPath } from "./highlight.js";

const TreeViewIcon = () => html`<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2.5 3.5h4.5M5 6.5h8.5M5 9.5h8.5M2.5 12.5h6.5" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" />
</svg>`;

const GridViewIcon = () => html`<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <rect x="2.25" y="2.25" width="4.75" height="4.75" rx="1" stroke="currentColor" stroke-width="1.4" />
  <rect x="9" y="2.25" width="4.75" height="4.75" rx="1" stroke="currentColor" stroke-width="1.4" />
  <rect x="2.25" y="9" width="4.75" height="4.75" rx="1" stroke="currentColor" stroke-width="1.4" />
  <rect x="9" y="9" width="4.75" height="4.75" rx="1" stroke="currentColor" stroke-width="1.4" />
</svg>`;

const RefreshIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M13.5 8a5.5 5.5 0 1 1-1.45-3.73" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
  <path d="M13.5 2.5v3.2h-3.2" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const PLAN_RE = /^docs\/plans\/([a-zA-Z0-9_-]+)\.md$/;
const SKETCH_RE = /^docs\/sketches\/([a-zA-Z0-9_-]+)\.sketch\.json$/;
const WIDGET_RE = /^docs\/widgets\/([a-zA-Z0-9_-]+)\.html$/;

function formatSize(bytes) {
  if (bytes == null) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function planTitle(text, slug) {
  const m = typeof text === "string" && text.match(/^#\s+(.+)$/m);
  return m ? m[1].trim() : slug;
}

export function ExplorerPanel({ scope, id, cwd, title, badges, onOpenPlan, onOpenSketch, onOpenWidget, onClose }) {
  const [viewMode, setViewMode] = useState(() => scope === "bot" ? "grid" : "tree");
  const [refreshKey, setRefreshKey] = useState(0);
  const [selected, setSelected] = useState(null);
  const [fileData, setFileData] = useState(null);
  const [loading, setLoading] = useState(false);
  const [loadErr, setLoadErr] = useState("");
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState("");
  const [saving, setSaving] = useState(false);
  const [saveErr, setSaveErr] = useState("");
  const editRef = useRef();
  const reqRef = useRef(0);

  const targetKey = `${scope || ""}:${id ?? ""}:${cwd || ""}`;
  useEffect(() => {
    reqRef.current++;
    setViewMode(scope === "bot" ? "grid" : "tree");
    setSelected(null);
    setFileData(null);
    setLoading(false);
    setLoadErr("");
    setEditing(false);
    setDraft("");
    setSaving(false);
    setSaveErr("");
  }, [targetKey]);

  useEffect(() => {
    if (editing && editRef.current) editRef.current.focus();
  }, [editing]);

  const loadFile = async path => {
    const seq = ++reqRef.current;
    setSelected(path);
    setFileData(null);
    setLoading(true);
    setLoadErr("");
    setEditing(false);
    setSaveErr("");
    const q = new URLSearchParams({ scope, id: String(id), path });
    if (cwd) q.set("cwd", cwd);
    try {
      const res = await api(`/api/fs/read?${q.toString()}`);
      if (reqRef.current !== seq) return;
      setFileData(res);
      setDraft(typeof res.text === "string" ? res.text : "");
    } catch (err) {
      if (reqRef.current !== seq) return;
      if (scope === "bot" && (path === "soul.md" || path === "memory.md") && err.message === "file not found") {
        setFileData({ path, text: "", size: 0 });
        setDraft("");
      } else {
        setLoadErr(err.message);
      }
    } finally {
      if (reqRef.current === seq) setLoading(false);
    }
  };

  const openFile = entry => {
    if (!entry || !entry.path) return;
    if (entry.path === selected && editing) return;
    loadFile(entry.path);
  };

  const refresh = () => {
    setRefreshKey(k => k + 1);
    if (selected && !editing) loadFile(selected);
  };

  const startEdit = () => {
    if (!fileData || typeof fileData.text !== "string") return;
    setDraft(fileData.text);
    setSaveErr("");
    setEditing(true);
  };

  const cancelEdit = () => {
    setDraft(fileData && typeof fileData.text === "string" ? fileData.text : "");
    setSaveErr("");
    setEditing(false);
  };

  const saveFile = async () => {
    if (!selected || saving) return;
    const seq = reqRef.current;
    setSaving(true);
    setSaveErr("");
    const body = { scope, id, path: selected, text: draft };
    if (cwd) body.cwd = cwd;
    try {
      const res = await api("/api/fs/write", body);
      if (reqRef.current !== seq) return;
      setFileData({ path: res.path || selected, text: draft, size: res.size ?? draft.length });
      setEditing(false);
    } catch (err) {
      if (reqRef.current !== seq) return;
      setSaveErr(err.message);
    } finally {
      if (reqRef.current === seq) setSaving(false);
    }
  };

  const readOnly = scope === "bot" && selected === "memory.md";
  const editable = !!(!readOnly && fileData && !fileData.binary && !fileData.too_large && typeof fileData.text === "string" && !loading && !loadErr);
  const dirty = editing && fileData && draft !== fileData.text;
  const planMatch = scope === "bot" && selected ? selected.match(PLAN_RE) : null;
  const sketchMatch = scope === "bot" && selected ? selected.match(SKETCH_RE) : null;
  const widgetMatch = scope === "bot" && selected ? selected.match(WIDGET_RE) : null;

  return html`<aside class="wide explorer-panel">
    <h2>
      <span class="explorer-title">
        <${FilesIcon} />
        <span class="explorer-title-text" title=${title || "Files"}>${title || "Files"}</span>
      </span>
      <span class="explorer-head-actions">
        <span class="explorer-view-toggle" role="group" aria-label="View mode">
          <button type="button" class=${viewMode === "tree" ? "active" : ""} title="Tree view" aria-label="Tree view"
            aria-pressed=${viewMode === "tree"} onClick=${() => setViewMode("tree")}><${TreeViewIcon} /></button>
          <button type="button" class=${viewMode === "grid" ? "active" : ""} title="Grid view" aria-label="Grid view"
            aria-pressed=${viewMode === "grid"} onClick=${() => setViewMode("grid")}><${GridViewIcon} /></button>
        </span>
        <button type="button" class="icon" title="Refresh files" aria-label="Refresh files" onClick=${refresh}>
          <${RefreshIcon} />
        </button>
        <button type="button" class="icon" aria-label="Close" onClick=${onClose}>×</button>
      </span>
    </h2>

    <div class="explorer-tree">
      ${viewMode === "grid"
        ? html`<${FileGrid} scope=${scope} id=${id} cwd=${cwd} title=${title}
            refreshKey=${refreshKey} selectedPath=${selected}
            onOpenPlan=${scope === "bot" ? onOpenPlan : null}
            onOpenSketch=${scope === "bot" ? onOpenSketch : null}
            onOpenWidget=${scope === "bot" ? onOpenWidget : null}
            onOpenFile=${openFile} />`
        : html`<${FileTree} scope=${scope} id=${id} cwd=${cwd} badges=${badges}
            refreshKey=${refreshKey} selectedPath=${selected} onSelect=${openFile} />`}
    </div>

    <div class="explorer-viewer">
      ${!selected
        ? html`<div class="explorer-hint">Select a file to view or edit</div>`
        : html`
          <div class="explorer-bar">
            <span class="explorer-path" title=${selected}>
              <span class="explorer-path-text">${selected}</span>
              ${dirty && html`<span class="explorer-dirty" title="Unsaved changes" aria-hidden="true" />`}
            </span>
            ${fileData && fileData.size != null && html`<span class="explorer-size">${formatSize(fileData.size)}</span>`}
            <div class="explorer-bar-actions">
              ${readOnly && html`<span class="doc-readonly-badge">Read-only</span>`}
              ${planMatch && onOpenPlan && html`<button type="button" class="explorer-btn"
                onClick=${() => onOpenPlan(planMatch[1], planTitle(fileData && fileData.text, planMatch[1]))}>Open on canvas</button>`}
              ${sketchMatch && onOpenSketch && html`<button type="button" class="explorer-btn"
                onClick=${() => onOpenSketch(sketchMatch[1], sketchMatch[1])}>Open sketch</button>`}
              ${widgetMatch && onOpenWidget && html`<button type="button" class="explorer-btn"
                onClick=${() => onOpenWidget(widgetMatch[1], widgetMatch[1])}>Open widget</button>`}
              ${editable && (!editing
                ? html`<button type="button" class="explorer-btn" onClick=${startEdit}>Edit</button>`
                : html`
                  <button type="button" class="explorer-btn primary" disabled=${saving || !dirty} onClick=${saveFile}>${saving ? "Saving..." : "Save"}</button>
                  <button type="button" class="explorer-btn" disabled=${saving} onClick=${cancelEdit}>Cancel</button>
                `)}
            </div>
          </div>
          ${saveErr && html`<div class="explorer-err">${saveErr}</div>`}
          ${loading
            ? html`<div class="explorer-hint">Loading file...</div>`
            : loadErr
              ? html`<div class="explorer-err">${loadErr}</div>`
              : fileData && fileData.binary
                ? html`<div class="explorer-hint">Binary file — text preview unavailable</div>`
                : fileData && fileData.too_large
                  ? html`<div class="explorer-hint">File is too large to preview</div>`
                  : editing
                    ? html`<textarea ref=${editRef} class="explorer-edit" value=${draft} spellcheck="false"
                        onInput=${e => { setSaveErr(""); setDraft(e.currentTarget.value); }}
                        onKeyDown=${e => {
                          if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "s") {
                            e.preventDefault();
                            if (!saving && dirty) saveFile();
                          }
                        }} />`
                    : fileData && readOnly && !fileData.text.trim()
                      ? html`<div class="explorer-hint">MEMORY.md is empty. Ask the bot to remember something.</div>`
                      : html`<pre class="explorer-code">${highlightText(fileData ? fileData.text : "", langFromPath((fileData && fileData.path) || selected))}</pre>`}
        `}
    </div>
  </aside>`;
}
