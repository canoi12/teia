// Unity/Finder-style icon-grid file browser for bots and project directories.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { formatSize } from "./canvas.js";
import { highlightText, langFromPath } from "./highlight.js";
import { usePopoverClose } from "./picker.js";
import { FileTree } from "./filetree.js";

const PLAN_RE = /^docs\/plans\/([a-zA-Z0-9_-]+)\.md$/;
const SKETCH_RE = /^docs\/sketches\/([a-zA-Z0-9_-]+)\.sketch\.json$/;
const WIDGET_RE = /^docs\/widgets\/([a-zA-Z0-9_-]+)\.html$/;

const PLUGIN_RE = /^docs\/plugins\/([a-zA-Z0-9_-]+)\/([a-zA-Z0-9_-]+)\.json$/;

const RefreshIcon = () => html`<${Svg} name="refresh" size=${14} />`;

const CloseIcon = () => html`<${Svg} name="close" size=${15} />`;

const FolderTileIcon = () => html`<${Svg} name="tile-folder" size=${36} />`;

const SoulTileIcon = () => html`<${Svg} name="tile-soul" size=${36} />`;

const MemoryTileIcon = () => html`<${Svg} name="tile-memory" size=${36} />`;

const PlanTileIcon = () => html`<${Svg} name="tile-plan" size=${36} />`;

const SketchTileIcon = () => html`<${Svg} name="tile-sketch" size=${36} />`;

const WidgetTileIcon = () => html`<${Svg} name="tile-widget" size=${36} />`;

const PluginTileIcon = () => html`<${Svg} name="block-extension" size=${36} />`;

const DocTileIcon = ({ skill }) => html`<${Svg} name=${skill ? "tile-skill" : "tile-doc"} size=${36} />`;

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
  const pl = scope === "bot" && entry.path.match(PLUGIN_RE);
  if (pl) return { kind: "plugin", type: pl[1], slug: pl[2], tint: "slate", label: entry.name, sub: "Plugin" };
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
  if (kind === "plugin") return html`<${PluginTileIcon} />`;
  return html`<${DocTileIcon} skill=${kind === "skill"} />`;
}

export function FileGrid({
  scope, id, cwd, title, refreshKey = 0, initialPath = "", selectedPath, allowTree = false,
  onPathChange, onOpenDoc, onOpenPlan, onCreatePlan, onOpenSketch, onOpenWidget, onOpenFile, onOpenPdf, onOpenPlugin, onClose,
  createEntries = [], onCreateEntry,
}) {
  const [path, setPath] = useState(initialPath);
  const [viewMode, setViewMode] = useState("grid");
  const [query, setQuery] = useState("");
  const [newOpen, setNewOpen] = useState(false);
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
  const dirSeq = useRef(0), fileSeq = useRef(0), editRef = useRef(), newRef = useRef();
  const rootKey = `${scope || ""}:${id ?? ""}:${cwd || ""}`;
  const prevRoot = useRef(rootKey);

  usePopoverClose(newOpen, setNewOpen, newRef);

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
      setViewMode("grid");
      setNewOpen(false);
      setViewFile(null);
      setEditing(false);
      setSaveErr("");
    }
  }, [rootKey]);

  useEffect(() => {
    setQuery("");
  }, [rootKey, path]);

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
    if (onOpenPdf && /\.pdf$/i.test(entry.path)) return onOpenPdf({ scope, id, cwd, path: entry.path });
    const plugin = onOpenPlugin && scope === "bot" && entry.path.match(PLUGIN_RE);
    if (plugin) return onOpenPlugin(plugin[1], plugin[2]);
    if (meta.kind === "plan" && onOpenPlan) return onOpenPlan(meta.slug, entry.name.replace(/\.md$/, ""));
    if (meta.kind === "sketch" && onOpenSketch) return onOpenSketch(meta.slug, entry.name.replace(/\.sketch\.json$/, ""));
    if (meta.kind === "widget" && onOpenWidget) return onOpenWidget(meta.slug, entry.name.replace(/\.html$/, ""));
    if (onOpenFile) return onOpenFile(entry);
    return loadInlineFile(entry, false);
  };

  const parts = path ? path.split("/").filter(Boolean) : [];
  const editable = !!(viewFile && !viewFile.readOnly && fileData && !fileData.binary && !fileData.too_large && typeof fileData.text === "string" && !fileLoading && !fileErr);
  const dirty = editing && fileData && draft !== fileData.text;
  const nativeEntries = createEntries.filter(e => e.kind !== "plugin");
  const pluginEntries = createEntries.filter(e => e.kind === "plugin");
  const needle = query.trim().toLowerCase();
  const list = entries || [];
  const filtered = !needle ? list : list.filter(entry => {
    const meta = classify(entry, scope, path);
    return entry.name.toLowerCase().includes(needle)
      || (entry.path && entry.path.toLowerCase().includes(needle))
      || (meta.label && meta.label.toLowerCase().includes(needle))
      || (meta.sub && meta.sub.toLowerCase().includes(needle));
  });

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
        ${scope === "bot" && (onCreatePlan || createEntries.length > 0) && html`<div class="fg-new-wrap" ref=${newRef}>
          <button type="button" class=${"fg-new-btn" + (newOpen ? " open" : "")}
            aria-haspopup="menu" aria-expanded=${newOpen}
            onClick=${() => setNewOpen(v => !v)}>
            <${Svg} name="plus" size=${13} />
            <span>New</span>
            <${Svg} name="chevron-down" size=${12} />
          </button>
          ${newOpen && html`<div class="fg-new-menu" role="menu">
            ${(onCreatePlan || nativeEntries.length > 0) && html`<div class="fg-new-cat">Built-in</div>`}
            ${onCreatePlan && html`<button type="button" role="menuitem" class="fg-new-item"
              onClick=${() => { setNewOpen(false); onCreatePlan(); }}>
              <${Svg} name="plan" size=${14} /><span>New plan</span>
            </button>`}
            ${nativeEntries.map(entry => html`<button key=${entry.id} type="button" role="menuitem" class="fg-new-item"
              onClick=${() => { setNewOpen(false); onCreateEntry(entry); }}>
              <${Svg} name=${entry.icon} size=${14} /><span>${entry.label}</span>
            </button>`)}
            ${pluginEntries.length > 0 && html`<div class="fg-new-cat">Plugins</div>`}
            ${pluginEntries.map(entry => html`<button key=${entry.id} type="button" role="menuitem" class="fg-new-item"
              onClick=${() => { setNewOpen(false); onCreateEntry(entry); }}>
              <${Svg} name=${entry.icon} size=${14} /><span>${entry.label}</span>
            </button>`)}
          </div>`}
        </div>`}
        ${allowTree && html`<span class="explorer-view-toggle" role="group" aria-label="View mode">
          <button type="button" class=${viewMode === "grid" ? "active" : ""} title="Grid view" aria-label="Grid view"
            aria-pressed=${viewMode === "grid"} onClick=${() => { setViewFile(null); setEditing(false); setSaveErr(""); setViewMode("grid"); }}>
            <${Svg} name="view-grid" size=${13} />
          </button>
          <button type="button" class=${viewMode === "tree" ? "active" : ""} title="Tree view" aria-label="Tree view"
            aria-pressed=${viewMode === "tree"} onClick=${() => { setViewFile(null); setEditing(false); setSaveErr(""); setViewMode("tree"); }}>
            <${Svg} name="view-tree" size=${13} />
          </button>
        </span>`}
        <button type="button" class="icon head-btn" title="Refresh files" aria-label="Refresh files"
          onClick=${() => {
            setInnerRefresh(k => k + 1);
            if (viewFile && !editing) loadInlineFile({ path: viewFile.path, name: viewFile.name }, viewFile.readOnly);
          }}><${RefreshIcon} /></button>
        ${onClose && html`<button type="button" class="icon head-btn danger-hover" title="Close" aria-label="Close"
          onClick=${onClose}><${CloseIcon} /></button>`}
      </div>
    </div>

    ${!viewFile && viewMode === "grid" && html`<div class="fg-search">
      <${Svg} name="search" size=${13} />
      <input type="search" value=${query} placeholder="Filter files..." aria-label="Filter files"
        onInput=${e => setQuery(e.currentTarget.value)} />
      ${query && html`<button type="button" class="fg-search-clear" title="Clear filter" aria-label="Clear filter"
        onClick=${() => setQuery("")}><${Svg} name="close" size=${12} /></button>`}
    </div>`}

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
    </div>` : allowTree && viewMode === "tree" ? html`<div class="fg-tree-wrap">
      <${FileTree} scope=${scope} id=${id} cwd=${cwd} refreshKey=${refreshKey + innerRefresh}
        selectedPath=${selectedPath} onSelect=${openEntry} />
    </div>` : html`<div class="fg-scroll">
      ${error ? html`<div class="fg-empty fg-err">${error}</div>`
        : loading && !entries ? html`<div class="fg-empty">Loading files...</div>`
        : !entries || entries.length === 0 ? html`<div class="fg-empty">Empty folder</div>`
        : filtered.length === 0 ? html`<div class="fg-empty">No matching files</div>`
        : html`<div class="fg-grid">
          ${filtered.map(entry => {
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
