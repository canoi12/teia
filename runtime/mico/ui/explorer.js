// Reusable file system explorer panel: tree + file viewer/editor.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { FileTree, FilesIcon } from "./filetree.js";

const RefreshIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M13.5 8a5.5 5.5 0 1 1-1.45-3.73" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
  <path d="M13.5 2.5v3.2h-3.2" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const PLAN_RE = /^docs\/plans\/([a-zA-Z0-9_-]+)\.md$/;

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

export function ExplorerPanel({ scope, id, cwd, title, badges, onOpenPlan, onClose }) {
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
      setLoadErr(err.message);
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

  const editable = !!(fileData && !fileData.binary && !fileData.too_large && typeof fileData.text === "string" && !loading && !loadErr);
  const dirty = editing && fileData && draft !== fileData.text;
  const planMatch = scope === "bot" && selected ? selected.match(PLAN_RE) : null;

  return html`<aside class="wide explorer-panel">
    <h2>
      <span class="explorer-title">
        <${FilesIcon} />
        <span class="explorer-title-text" title=${title || "Files"}>${title || "Files"}</span>
      </span>
      <span class="explorer-head-actions">
        <button type="button" class="icon" title="Refresh files" aria-label="Refresh files" onClick=${refresh}>
          <${RefreshIcon} />
        </button>
        <button type="button" class="icon" aria-label="Close" onClick=${onClose}>×</button>
      </span>
    </h2>

    <div class="explorer-tree">
      <${FileTree} scope=${scope} id=${id} cwd=${cwd} badges=${badges}
        refreshKey=${refreshKey} selectedPath=${selected} onSelect=${openFile} />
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
              ${planMatch && onOpenPlan && html`<button type="button" class="explorer-btn"
                onClick=${() => onOpenPlan(planMatch[1], planTitle(fileData && fileData.text, planMatch[1]))}>Open on canvas</button>`}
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
                    : html`<pre class="explorer-code">${fileData ? fileData.text : ""}</pre>`}
        `}
    </div>
  </aside>`;
}
