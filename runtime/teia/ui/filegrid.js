// Unity/Finder-style icon-grid file browser for bots and project directories.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { highlightText, langFromPath } from "./highlight.js";

const PLAN_RE = /^docs\/plans\/([a-zA-Z0-9_-]+)\.md$/;
const SKETCH_RE = /^docs\/sketches\/([a-zA-Z0-9_-]+)\.sketch\.json$/;
const WIDGET_RE = /^docs\/widgets\/([a-zA-Z0-9_-]+)\.html$/;

const RefreshIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M13.5 8a5.5 5.5 0 1 1-1.45-3.73" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
  <path d="M13.5 2.5v3.2h-3.2" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const CloseIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M4.2 4.2l7.6 7.6M11.8 4.2l-7.6 7.6" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" />
</svg>`;

const FolderTileIcon = () => html`<svg width="36" height="36" viewBox="0 0 36 36" fill="none" aria-hidden="true">
  <path d="M4.5 9.5A3 3 0 0 1 7.5 6.5h6.1c.9 0 1.76.38 2.34 1.04l1.62 1.86H28.5a3 3 0 0 1 3 3v14a3 3 0 0 1-3 3h-21a3 3 0 0 1-3-3v-17Z"
    fill="currentColor" fill-opacity="0.16" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round" />
  <path d="M4.5 13h27" stroke="currentColor" stroke-width="1.5" stroke-opacity="0.45" />
</svg>`;

const SoulTileIcon = () => html`<svg width="36" height="36" viewBox="0 0 36 36" fill="none" aria-hidden="true">
  <path d="M18 4.5l3.2 9.3L30.5 17l-9.3 3.2L18 29.5l-3.2-9.3L5.5 17l9.3-3.2L18 4.5Z"
    fill="currentColor" fill-opacity="0.16" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round" />
  <path d="M28 5.5v4M26 7.5h4M8 25.5v3M6.5 27h3" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />
</svg>`;

const MemoryTileIcon = () => html`<svg width="36" height="36" viewBox="0 0 36 36" fill="none" aria-hidden="true">
  <rect x="6.5" y="5.5" width="23" height="25" rx="3" fill="currentColor" fill-opacity="0.15" stroke="currentColor" stroke-width="1.8" />
  <path d="M12 5.5v25M16.5 12.5h8.5M16.5 18h8.5M16.5 23.5h5.5" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" />
</svg>`;

const PlanTileIcon = () => html`<svg width="36" height="36" viewBox="0 0 36 36" fill="none" aria-hidden="true">
  <path d="M9.5 5.5h11.6L27.5 12v18.5a2 2 0 0 1-2 2h-16a2 2 0 0 1-2-2v-23a2 2 0 0 1 2-2Z"
    fill="currentColor" fill-opacity="0.15" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round" />
  <path d="M20.5 5.5V12H27" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" />
  <path d="M12.5 17.5h11M12.5 22h11M12.5 26.5h7" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" />
</svg>`;

const SketchTileIcon = () => html`<svg width="36" height="36" viewBox="0 0 36 36" fill="none" aria-hidden="true">
  <rect x="5.5" y="7" width="12" height="10" rx="2.2" fill="currentColor" fill-opacity="0.16" stroke="currentColor" stroke-width="1.8" />
  <rect x="18.5" y="19" width="12" height="10" rx="2.2" fill="currentColor" fill-opacity="0.16" stroke="currentColor" stroke-width="1.8" />
  <path d="M17.5 12h4.5a2.5 2.5 0 0 1 2.5 2.5V19" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" />
  <path d="M21.5 16l3 3 3-3" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const WidgetTileIcon = () => html`<svg width="36" height="36" viewBox="0 0 36 36" fill="none" aria-hidden="true">
  <rect x="5.5" y="7" width="25" height="22" rx="3.5" fill="currentColor" fill-opacity="0.15" stroke="currentColor" stroke-width="1.8" />
  <path d="M5.5 13.5h25" stroke="currentColor" stroke-width="1.5" stroke-opacity="0.55" />
  <path d="M14.5 19l-3.2 3.2 3.2 3.2M21.5 19l3.2 3.2-3.2 3.2" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const DocTileIcon = ({ skill }) => html`<svg width="36" height="36" viewBox="0 0 36 36" fill="none" aria-hidden="true">
  <path d="M9.5 5.5h11.6L27.5 12v18.5a2 2 0 0 1-2 2h-16a2 2 0 0 1-2-2v-23a2 2 0 0 1 2-2Z"
    fill="currentColor" fill-opacity="0.13" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round" />
  <path d="M20.5 5.5V12H27" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" />
  ${skill
    ? html`<path d="M15 20.5l-2.5 2.5L15 25.5M21 20.5l2.5 2.5L21 25.5M18.8 19.5l-1.6 7" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round" />`
    : html`<path d="M12.5 19h11M12.5 23.5h8" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" />`}
</svg>`;

function formatSize(bytes) {
  if (bytes == null) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function folderTint(name) {
  if (name === "skills" || name === "sketches") return "purple";
  if (name === "docs" || name === "plans") return "blue";
  if (name === "widgets") return "emerald";
  if (name === "history") return "amber";
  return "slate";
}

function classify(entry, scope, path) {
  if (entry.type === "dir") return { kind: "dir", tint: folderTint(entry.name), label: entry.name, sub: "" };
  if (scope === "bot" && entry.path === "soul.md") return { kind: "soul", tint: "amber", label: "SOUL.md", sub: "Identity" };
  if (scope === "bot" && entry.path === "memory.md") return { kind: "memory", tint: "emerald", label: "MEMORY.md", sub: "Read-only" };
  const pm = scope === "bot" && entry.path.match(PLAN_RE);
  if (pm) return { kind: "plan", slug: pm[1], tint: "blue", label: entry.name, sub: "Plan" };
  const sm = scope === "bot" && entry.path.match(SKETCH_RE);
  if (sm) return { kind: "sketch", slug: sm[1], tint: "purple", label: entry.name, sub: "Sketch" };
  const wm = scope === "bot" && entry.path.match(WIDGET_RE);
  if (wm) return { kind: "widget", slug: wm[1], tint: "emerald", label: entry.name, sub: "Widget" };
  if (scope === "bot" && (entry.path.startsWith("skills/") || path === "skills")) {
    return { kind: "skill", tint: "purple", label: entry.name, sub: "Skill" };
  }
  if (scope === "bot" && (entry.path.startsWith("history/") || path === "history")) {
    return { kind: "file", tint: "amber", label: entry.name, sub: formatSize(entry.size) };
  }
  return { kind: "file", tint: "slate", label: entry.name, sub: formatSize(entry.size) };
}

function tileIcon(kind) {
  if (kind === "dir") return html`<${FolderTileIcon} />`;
  if (kind === "soul") return html`<${SoulTileIcon} />`;
  if (kind === "memory") return html`<${MemoryTileIcon} />`;
  if (kind === "plan") return html`<${PlanTileIcon} />`;
  if (kind === "sketch") return html`<${SketchTileIcon} />`;
  if (kind === "widget") return html`<${WidgetTileIcon} />`;
  return html`<${DocTileIcon} skill=${kind === "skill"} />`;
}

export function FileGrid({
  scope, id, cwd, title, refreshKey = 0, initialPath = "", selectedPath,
  onPathChange, onOpenDoc, onOpenPlan, onCreatePlan, onOpenSketch, onCreateSketch, onOpenWidget, onCreateWidget, onOpenFile, onClose,
}) {
  const [path, setPath] = useState(initialPath);
  const [entries, setEntries] = useState(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const [innerRefresh, setInnerRefresh] = useState(0);
  const [viewFile, setViewFile] = useState(null);
  const [fileData, setFileData] = useState(null);
  const [fileLoading, setFileLoading] = useState(false);
  const [fileErr, setFileErr] = useState("");
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState("");
  const [saving, setSaving] = useState(false);
  const [saveErr, setSaveErr] = useState("");
  const dirSeq = useRef(0), fileSeq = useRef(0), editRef = useRef();
  const rootKey = `${scope || ""}:${id ?? ""}:${cwd || ""}`;
  const prevRoot = useRef(rootKey);

  const navigate = nextPath => {
    setViewFile(null);
    setEditing(false);
    setSaveErr("");
    setPath(nextPath);
    if (onPathChange) onPathChange(nextPath);
  };

  useEffect(() => {
    if (prevRoot.current !== rootKey) {
      prevRoot.current = rootKey;
      setPath(initialPath || "");
      setViewFile(null);
      setEditing(false);
      setSaveErr("");
    }
  }, [rootKey]);

  useEffect(() => {
    if (!scope || id == null) return;
    const seq = ++dirSeq.current;
    setLoading(true);
    setError("");
    const q = new URLSearchParams({ scope, id: String(id), path });
    if (cwd) q.set("cwd", cwd);
    api(`/api/fs/tree?${q.toString()}`).then(
      res => {
        if (dirSeq.current !== seq) return;
        let list = res.entries || [];
        if (scope === "bot" && path === "") {
          const soul = list.find(e => e.name === "soul.md") || { name: "soul.md", path: "soul.md", type: "file" };
          const mem = list.find(e => e.name === "memory.md") || { name: "memory.md", path: "memory.md", type: "file" };
          list = [soul, mem, ...list.filter(e => e.name !== "soul.md" && e.name !== "memory.md")];
        }
        setEntries(list);
        setLoading(false);
      },
      err => {
        if (dirSeq.current !== seq) return;
        setEntries([]);
        setError(err.message);
        setLoading(false);
      }
    );
  }, [rootKey, path, refreshKey, innerRefresh]);

  useEffect(() => {
    if (editing && editRef.current) editRef.current.focus();
  }, [editing]);

  const loadInlineFile = async (entry, readOnly) => {
    const seq = ++fileSeq.current;
    setViewFile({ path: entry.path, name: entry.name, readOnly: !!readOnly });
    setFileData(null);
    setFileLoading(true);
    setFileErr("");
    setEditing(false);
    setSaveErr("");
    const q = new URLSearchParams({ scope, id: String(id), path: entry.path });
    if (cwd) q.set("cwd", cwd);
    try {
      const res = await api(`/api/fs/read?${q.toString()}`);
      if (fileSeq.current !== seq) return;
      setFileData(res);
      setDraft(typeof res.text === "string" ? res.text : "");
    } catch (err) {
      if (fileSeq.current !== seq) return;
      if (scope === "bot" && (entry.path === "soul.md" || entry.path === "memory.md") && err.message === "file not found") {
        setFileData({ path: entry.path, text: "", size: 0 });
        setDraft("");
      } else {
        setFileErr(err.message);
      }
    } finally {
      if (fileSeq.current === seq) setFileLoading(false);
    }
  };

  const saveInlineFile = async () => {
    if (!viewFile || saving || viewFile.readOnly) return;
    const seq = fileSeq.current;
    setSaving(true);
    setSaveErr("");
    const body = { scope, id, path: viewFile.path, text: draft };
    if (cwd) body.cwd = cwd;
    try {
      const res = await api("/api/fs/write", body);
      if (fileSeq.current !== seq) return;
      setFileData({ path: res.path || viewFile.path, text: draft, size: res.size ?? draft.length });
      setEditing(false);
      setInnerRefresh(k => k + 1);
    } catch (err) {
      if (fileSeq.current !== seq) return;
      setSaveErr(err.message);
    } finally {
      if (fileSeq.current === seq) setSaving(false);
    }
  };

  const openEntry = entry => {
    if (entry.type === "dir") return navigate(entry.path);
    const meta = classify(entry, scope, path);
    if (meta.kind === "soul" || meta.kind === "memory") {
      if (onOpenDoc) return onOpenDoc(meta.kind);
      if (onOpenFile) return onOpenFile(entry);
      return loadInlineFile(entry, meta.kind === "memory");
    }
    if (meta.kind === "plan" && onOpenPlan) return onOpenPlan(meta.slug, entry.name.replace(/\.md$/, ""));
    if (meta.kind === "sketch" && onOpenSketch) return onOpenSketch(meta.slug, entry.name.replace(/\.sketch\.json$/, ""));
    if (meta.kind === "widget" && onOpenWidget) return onOpenWidget(meta.slug, entry.name.replace(/\.html$/, ""));
    if (onOpenFile) return onOpenFile(entry);
    return loadInlineFile(entry, false);
  };

  const parts = path ? path.split("/").filter(Boolean) : [];
  const editable = !!(viewFile && !viewFile.readOnly && fileData && !fileData.binary && !fileData.too_large && typeof fileData.text === "string" && !fileLoading && !fileErr);
  const dirty = editing && fileData && draft !== fileData.text;

  return html`<div class="fg-wrap">
    <div class="fg-bar">
      <nav class="fg-crumb" aria-label="Breadcrumb">
        <button type="button" class=${"fg-crumb-btn" + (!parts.length && !viewFile ? " active" : "")}
          onClick=${() => navigate("")}>${title || "Files"}</button>
        ${parts.map((seg, i) => {
          const target = parts.slice(0, i + 1).join("/");
          const isCur = i === parts.length - 1 && !viewFile;
          return html`<span class="fg-crumb-sep" aria-hidden="true">/</span>
            <button key=${target} type="button" class=${"fg-crumb-btn" + (isCur ? " active" : "")}
              onClick=${() => navigate(target)}>${seg}</button>`;
        })}
        ${viewFile && html`<span class="fg-crumb-sep" aria-hidden="true">/</span>
          <span class="fg-crumb-btn active">${viewFile.name}</span>`}
      </nav>
      <div class="fg-bar-actions">
        ${scope === "bot" && onCreatePlan && html`<button type="button" class="fg-new-plan" onClick=${onCreatePlan}>+ New plan</button>`}
        ${scope === "bot" && onCreateSketch && html`<button type="button" class="fg-new-plan fg-new-sketch" onClick=${onCreateSketch}>+ New sketch</button>`}
        ${scope === "bot" && onCreateWidget && html`<button type="button" class="fg-new-plan fg-new-widget" onClick=${onCreateWidget}>+ New widget</button>`}
        <button type="button" class="icon head-btn" title="Refresh files" aria-label="Refresh files"
          onClick=${() => {
            setInnerRefresh(k => k + 1);
            if (viewFile && !editing) loadInlineFile({ path: viewFile.path, name: viewFile.name }, viewFile.readOnly);
          }}><${RefreshIcon} /></button>
        ${onClose && html`<button type="button" class="icon head-btn danger-hover" title="Close" aria-label="Close"
          onClick=${onClose}><${CloseIcon} /></button>`}
      </div>
    </div>

    ${viewFile ? html`<div class="fg-file-view">
      <div class="fg-file-bar">
        <button type="button" class="fg-back" onClick=${() => { setViewFile(null); setEditing(false); setSaveErr(""); }}>← Back to folder</button>
        <span class="explorer-path" title=${viewFile.path}>
          <span class="explorer-path-text">${viewFile.path}</span>
          ${dirty && html`<span class="explorer-dirty" title="Unsaved changes" aria-hidden="true" />`}
        </span>
        ${fileData && fileData.size != null && html`<span class="explorer-size">${formatSize(fileData.size)}</span>`}
        <div class="explorer-bar-actions">
          ${viewFile.readOnly && html`<span class="doc-readonly-badge">Read-only</span>`}
          ${editable && (!editing
            ? html`<button type="button" class="explorer-btn" onClick=${() => { setDraft(fileData.text); setSaveErr(""); setEditing(true); }}>Edit</button>`
            : html`<button type="button" class="explorer-btn primary" disabled=${saving || !dirty} onClick=${saveInlineFile}>${saving ? "Saving..." : "Save"}</button>
              <button type="button" class="explorer-btn" disabled=${saving} onClick=${() => { setDraft(fileData.text); setSaveErr(""); setEditing(false); }}>Cancel</button>`)}
        </div>
      </div>
      ${saveErr && html`<div class="explorer-err">${saveErr}</div>`}
      ${fileLoading ? html`<div class="fg-empty">Loading file...</div>`
        : fileErr ? html`<div class="explorer-err">${fileErr}</div>`
        : fileData && fileData.binary ? html`<div class="fg-empty">Binary file — text preview unavailable</div>`
        : fileData && fileData.too_large ? html`<div class="fg-empty">File is too large to preview</div>`
        : editing ? html`<textarea ref=${editRef} class="explorer-edit" value=${draft} spellcheck="false"
            onInput=${e => { setSaveErr(""); setDraft(e.currentTarget.value); }}
            onKeyDown=${e => {
              if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "s") {
                e.preventDefault();
                if (!saving && dirty) saveInlineFile();
              } else if (e.key === "Escape") {
                e.preventDefault();
                e.stopPropagation();
                setEditing(false);
              }
            }} />`
        : fileData && viewFile.readOnly && !fileData.text.trim()
          ? html`<div class="fg-empty">MEMORY.md is empty. Ask the bot to remember something.</div>`
          : html`<pre class="explorer-code">${highlightText(fileData ? fileData.text : "", langFromPath((fileData && fileData.path) || viewFile.path))}</pre>`}
    </div>` : html`<div class="fg-scroll">
      ${error ? html`<div class="fg-empty fg-err">${error}</div>`
        : loading && !entries ? html`<div class="fg-empty">Loading files...</div>`
        : !entries || entries.length === 0 ? html`<div class="fg-empty">Empty folder</div>`
        : html`<div class="fg-grid">
          ${entries.map(entry => {
            const meta = classify(entry, scope, path);
            const active = selectedPath === entry.path;
            return html`<button key=${entry.path} type="button" title=${entry.path}
              class=${"fg-tile" + (active ? " active" : "")}
              onClick=${() => openEntry(entry)}>
              <span class=${"fg-icon fg-tint-" + meta.tint}>${tileIcon(meta.kind)}</span>
              <span class="fg-name">${meta.label}</span>
              ${meta.sub && html`<span class="fg-sub">${meta.sub}</span>`}
            </button>`;
          })}
        </div>`}
    </div>`}
  </div>`;
}
