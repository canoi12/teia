// Reusable file tree widget: static diff tree or lazy dynamic FS tree.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";

export const FilesIcon = () => html`<svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2 3.5A1.5 1.5 0 0 1 3.5 2h2.2c.38 0 .74.15 1.01.42L7.7 3.4h4.8A1.5 1.5 0 0 1 14 4.9v6.6a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5v-8Z"
    stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
  <path d="M5.5 6.2v4.3M5.5 8.2h2M5.5 10.5h2M9.2 6.5h2.3M9.2 8.5h2.3M9.2 10.5h1.8"
    stroke="currentColor" stroke-width="1.25" stroke-linecap="round" />
</svg>`;

const ChevronIcon = ({ open }) => html`<svg width="11" height="11" viewBox="0 0 16 16" fill="none" aria-hidden="true"
  style=${open ? "transform:rotate(90deg)" : ""}>
  <path d="M6 3.5L10.5 8 6 12.5" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const DirIcon = ({ open }) => html`<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2 4.5A1.5 1.5 0 0 1 3.5 3h2.4c.38 0 .74.15 1 .42L7.9 4.5h4.6A1.5 1.5 0 0 1 14 6v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5v-7Z"
    stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" fill=${open ? "currentColor" : "none"} fill-opacity=${open ? "0.14" : "0"} />
</svg>`;

const FileIcon = () => html`<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M4 2.5h5.2L12.5 5.8v7.7a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1v-10a1 1 0 0 1 1-1Z"
    stroke="currentColor" stroke-width="1.35" stroke-linejoin="round" />
  <path d="M9 2.5v3.5h3.5" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round" />
</svg>`;

const STATUS_TAG = { new: "new", added: "new", deleted: "del", del: "del", renamed: "ren", ren: "ren" };
const STATUS_CLS = { new: "new", added: "new", deleted: "deleted", del: "deleted", renamed: "renamed", ren: "renamed" };

function buildStaticTree(files) {
  const root = { dirs: new Map(), files: [] };
  for (const f of files) {
    const parts = String(f.path || "").split("/").filter(Boolean);
    if (!parts.length) continue;
    let cur = root, prefix = "";
    for (let i = 0; i < parts.length - 1; i++) {
      const name = parts[i];
      prefix = prefix ? `${prefix}/${name}` : name;
      if (!cur.dirs.has(name)) cur.dirs.set(name, { name, path: prefix, dirs: new Map(), files: [] });
      cur = cur.dirs.get(name);
    }
    cur.files.push({ name: parts[parts.length - 1], path: f.path, type: "file", entry: f });
  }
  const byName = (a, b) => {
    const al = a.name.toLowerCase(), bl = b.name.toLowerCase();
    return al < bl ? -1 : al > bl ? 1 : a.name < b.name ? -1 : a.name > b.name ? 1 : 0;
  };
  const flatten = node => [
    ...[...node.dirs.values()].sort(byName).map(d => ({ name: d.name, path: d.path, type: "dir", children: flatten(d) })),
    ...[...node.files].sort(byName),
  ];
  return flatten(root);
}

function ancestorSet(badges) {
  const dirs = new Set();
  if (!badges) return dirs;
  for (const p of Object.keys(badges)) {
    let idx = p.lastIndexOf("/");
    while (idx > 0) {
      const dir = p.slice(0, idx);
      if (dirs.has(dir)) break;
      dirs.add(dir);
      idx = dir.lastIndexOf("/");
    }
  }
  return dirs;
}

function renderBadges(badge) {
  if (!badge) return null;
  const tag = badge.status && badge.status !== "modified" ? STATUS_TAG[badge.status] : null;
  const hasStats = badge.added !== undefined || badge.removed !== undefined;
  return html`
    ${tag && html`<span class=${"diff-status diff-status-" + STATUS_CLS[badge.status]}>${tag}</span>`}
    ${hasStats && html`<span class="diff-stats"><span class="stat-add">+${badge.added || 0}</span> <span class="stat-del">-${badge.removed || 0}</span></span>`}
  `;
}

export function FileTree({ files, scope, id, cwd, badges, refreshKey = 0, selectedPath, onSelect, allLabel, emptyText }) {
  const isStatic = Array.isArray(files);
  const [collapsed, setCollapsed] = useState({});
  const [expanded, setExpanded] = useState({});
  const [cache, setCache] = useState({});
  const rootKey = `${scope || ""}:${id ?? ""}:${cwd || ""}`;
  const targetKey = `${rootKey}:${refreshKey}`;
  const latestTarget = useRef(targetKey);
  const prevRoot = useRef(rootKey);
  latestTarget.current = targetKey;

  const fetchDir = (dirPath, tKey) => {
    const ck = `${tKey}\0${dirPath}`;
    setCache(prev => prev[ck]?.loading ? prev : { ...prev, [ck]: { ...(prev[ck] || {}), loading: true, error: "" } });
    const q = new URLSearchParams({ scope, id: String(id), path: dirPath });
    if (cwd) q.set("cwd", cwd);
    api(`/api/fs/tree?${q.toString()}`).then(
      res => {
        if (latestTarget.current !== tKey) return;
        setCache(prev => ({ ...prev, [ck]: { entries: res.entries || [], loading: false, error: "" } }));
      },
      err => {
        if (latestTarget.current !== tKey) return;
        setCache(prev => ({ ...prev, [ck]: { entries: [], loading: false, error: err.message } }));
      }
    );
  };

  useEffect(() => {
    if (isStatic || !scope || id == null) return;
    let openDirs = expanded;
    if (prevRoot.current !== rootKey) {
      prevRoot.current = rootKey;
      openDirs = {};
      setExpanded({});
    }
    setCache(prev => {
      const next = {};
      for (const k of Object.keys(prev)) if (k.startsWith(targetKey + "\0")) next[k] = prev[k];
      return next;
    });
    fetchDir("", targetKey);
    for (const d of Object.keys(openDirs)) {
      if (openDirs[d]) fetchDir(d, targetKey);
    }
  }, [isStatic, targetKey]);

  const toggleDir = dirPath => {
    if (isStatic) {
      setCollapsed(prev => ({ ...prev, [dirPath]: !prev[dirPath] }));
      return;
    }
    const nextOpen = !expanded[dirPath];
    setExpanded(prev => ({ ...prev, [dirPath]: nextOpen }));
    const ck = `${targetKey}\0${dirPath}`;
    if (nextOpen && !cache[ck]?.entries && !cache[ck]?.loading) fetchDir(dirPath, targetKey);
  };

  const badgedDirs = !isStatic ? ancestorSet(badges) : null;

  const renderNodes = (list, depth) => list.map(node => {
    const indent = `${depth * 14 + 8}px`;
    if (node.type === "dir") {
      const isOpen = isStatic ? !collapsed[node.path] : !!expanded[node.path];
      const state = isStatic ? null : cache[`${targetKey}\0${node.path}`];
      const children = isStatic ? node.children : (state && state.entries) || [];
      return html`<div key=${node.path} class="ft-branch">
        <button type="button" class=${"ft-row ft-dir" + (isOpen ? " open" : "")}
          style=${{ paddingLeft: indent }} aria-expanded=${isOpen} title=${node.path}
          onClick=${() => toggleDir(node.path)}>
          <span class="ft-chevron"><${ChevronIcon} open=${isOpen} /></span>
          <span class="ft-icon"><${DirIcon} open=${isOpen} /></span>
          <span class="ft-name">${node.name}</span>
          ${badgedDirs && badgedDirs.has(node.path) && html`<span class="ft-dot" title="Contains changed files" />`}
          ${state && state.loading && html`<span class="ft-loading">...</span>`}
        </button>
        ${isOpen && (state && state.error
          ? html`<div class="ft-msg ft-err" style=${{ paddingLeft: `${(depth + 1) * 14 + 8}px` }}>${state.error}</div>`
          : !isStatic && (!state || state.loading) && !children.length
            ? html`<div class="ft-msg" style=${{ paddingLeft: `${(depth + 1) * 14 + 8}px` }}>Loading...</div>`
            : children.length === 0
              ? html`<div class="ft-msg" style=${{ paddingLeft: `${(depth + 1) * 14 + 8}px` }}>Empty folder</div>`
              : renderNodes(children, depth + 1))}
      </div>`;
    }
    const entry = isStatic ? node.entry : node;
    const badge = isStatic ? node.entry : (badges && badges[node.path]);
    const isSel = selectedPath === node.path;
    return html`<button key=${node.path} type="button" class=${"ft-row ft-file" + (isSel ? " active" : "")}
      style=${{ paddingLeft: indent }} title=${node.path} onClick=${() => onSelect && onSelect(entry)}>
      <span class="ft-chevron" aria-hidden="true" />
      <span class="ft-icon"><${FileIcon} /></span>
      <span class="ft-name">${node.name}</span>
      ${renderBadges(badge)}
    </button>`;
  });

  if (isStatic) {
    const tree = buildStaticTree(files);
    return html`<div class="ft-tree">
      ${allLabel && files.length > 0 && html`<button type="button"
        class=${"ft-row ft-all" + (!selectedPath ? " active" : "")}
        onClick=${() => onSelect && onSelect(null)}>
        <span class="ft-name">${allLabel}</span>
        <span class="diff-stats">${files.length}</span>
      </button>`}
      ${tree.length > 0 ? renderNodes(tree, 0) : html`<div class="ft-msg">${emptyText || "No files."}</div>`}
    </div>`;
  }

  const rootState = cache[`${targetKey}\0`];
  const entries = rootState && rootState.entries;
  return html`<div class="ft-tree">
    ${rootState && rootState.error
      ? html`<div class="ft-msg ft-err">${rootState.error}</div>`
      : !entries && (!rootState || rootState.loading)
        ? html`<div class="ft-msg">Loading files...</div>`
        : !entries || entries.length === 0
          ? html`<div class="ft-msg">${emptyText || "Empty directory."}</div>`
          : renderNodes(entries, 0)}
  </div>`;
}
