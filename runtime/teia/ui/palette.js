// Command palette (Ctrl+K / Cmd+K): jump to conversations, bots, projects, worktrees, workspaces, or actions.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import {
  BotAvatar, BranchIcon, ChatPlusIcon, Dot, FolderIcon, SlidersIcon,
  nameOf, shortModel, wtLabel,
} from "./canvas.js";
import { PlanIcon } from "./plan.js";
import { SketchIcon } from "./sketch.js";
import { WidgetIcon } from "./widget.js";

const SearchIcon = () => html`<${Svg} name="search" size=${16} />`;

const WorkspaceIcon = () => html`<${Svg} name="workspace" size=${15} />`;

const ActionIcon = () => html`<${Svg} name="action" size=${15} />`;

const ChatBubbleIcon = () => html`<${Svg} name="chat" size=${15} />`;

const PluginDocIcon = () => html`<${Svg} name="block-extension" size=${15} />`;

function matchScore(item, terms) {
  if (!terms.length) return 1;
  const title = (item.title || "").toLowerCase();
  const hay = `${title} ${(item.subtitle || "").toLowerCase()} ${item.group.toLowerCase()}`;
  let total = 0;
  for (const term of terms) {
    if (hay.includes(term)) {
      total += title.startsWith(term) ? 4 : title.includes(term) ? 3 : 2;
      continue;
    }
    let hi = 0, ti = 0;
    while (hi < hay.length && ti < term.length) {
      if (hay[hi] === term[ti]) ti++;
      hi++;
    }
    if (ti < term.length) return 0;
    total += 1;
  }
  return total;
}

const GROUP_ORDER = ["Plans", "Sketches", "Widgets", "Plugins", "Conversations", "Bots", "Projects & Worktrees", "Workspaces", "Actions"];

export function Palette({
  open, onClose, home, workspace, mode,
  onSwitchMode, onSelectChat, onNewChat, onSelectBoard, onSelectWorkspace, onOpenPlan, onNewPlan, onOpenSketch, onNewSketch, onOpenWidget, onNewWidget, onOpenPlugin, onNewPluginDoc, onOpenUsage, onOpenSkills, onOpenSettings, onCanvasAction,
}) {
  const [query, setQuery] = useState("");
  const [activeIdx, setActiveIdx] = useState(0);
  const [recentChats, setRecentChats] = useState([]);
  const [loading, setLoading] = useState(false);
  const inputRef = useRef();
  const listRef = useRef();

  useEffect(() => {
    if (!open) return;
    setQuery("");
    setActiveIdx(0);
    requestAnimationFrame(() => inputRef.current && inputRef.current.focus());
  }, [open]);

  useEffect(() => {
    if (!open || !workspace) return;
    let cancelled = false;
    setLoading(true);
    const projMap = new Map(home.projects.map(p => [p.id, p]));
    const reqs = [
      ...workspace.bots.map(b =>
        api(`/api/bots/${b.id}/chats`).then(r => (r.chats || []).map(c => ({
          ...c,
          board: "bot:" + b.id,
          ownerKind: "bot",
          ownerId: b.id,
          ownerName: b.name,
          wtName: "",
        })), () => [])),
      ...workspace.projects.map(pid => {
        const p = projMap.get(pid);
        if (!p) return Promise.resolve([]);
        return api(`/api/workspaces/${workspace.id}/projects/${pid}/chats`).then(r => (r.chats || []).map(c => {
          const wt = c.cwd && (p.worktrees || []).find(w => w.path === c.cwd);
          return {
            ...c,
            board: "project:" + pid,
            ownerKind: "project",
            ownerId: pid,
            ownerName: nameOf(p.path),
            wtName: wt ? wtLabel(wt) : "",
          };
        }), () => []);
      }),
    ];
    Promise.all(reqs).then(groups => {
      if (cancelled) return;
      const seen = new Set(), merged = [];
      for (const c of groups.flat()) {
        if (seen.has(c.id)) continue;
        seen.add(c.id);
        merged.push(c);
      }
      merged.sort((a, b) => b.id - a.id);
      setRecentChats(merged);
      setLoading(false);
    });
    return () => { cancelled = true; };
  }, [open, workspace?.id]);

  useEffect(() => {
    if (!open || !listRef.current) return;
    const el = listRef.current.querySelector(".palette-item.active");
    if (el) el.scrollIntoView({ block: "nearest" });
  }, [open, activeIdx, query, recentChats.length]);

  if (!open) return null;

  const activeMap = new Map(home.active.map(a => [a.chat, a.activity]));
  const items = [];

  for (const c of recentChats) {
    const actState = activeMap.get(c.id) || c.activity;
    items.push({
      id: "chat:" + c.id,
      group: "Conversations",
      title: c.title || "(no text)",
      subtitle: [c.ownerName, c.wtName].filter(Boolean).join(" · "),
      activity: actState,
      icon: html`<${ChatBubbleIcon} />`,
      run: () => onSelectChat({ board: c.board, chat: c.id, title: c.title || "", cwd: c.cwd }),
    });
  }

  if (workspace) {
    for (const b of workspace.bots) {
      for (const p of b.plans || []) {
        items.push({
          id: `plan:${b.id}:${p.slug}`,
          group: "Plans",
          title: `Open plan: ${p.title || p.slug}`,
          subtitle: `${b.name} · ${p.path}`,
          icon: html`<${PlanIcon} />`,
          run: () => onOpenPlan(b.id, p.slug, p.title),
        });
      }
      for (const s of b.sketches || []) {
        items.push({
          id: `sketch:${b.id}:${s.slug}`,
          group: "Sketches",
          title: `Open sketch: ${s.title || s.slug}`,
          subtitle: `${b.name} · ${s.path}`,
          icon: html`<${SketchIcon} />`,
          run: () => onOpenSketch(b.id, s.slug, s.title),
        });
      }
      for (const w of b.widgets || []) {
        items.push({
          id: `widget:${b.id}:${w.slug}`,
          group: "Widgets",
          title: `Open widget: ${w.title || w.slug}`,
          subtitle: `${b.name} · ${w.path}`,
          icon: html`<${WidgetIcon} />`,
          run: () => onOpenWidget(b.id, w.slug, w.title),
        });
      }
      for (const d of b.plugin_docs || []) {
        items.push({
          id: `plugin:${b.id}:${d.type}:${d.slug}`,
          group: "Plugins",
          title: `Open ${d.type}: ${d.title || d.slug}`,
          subtitle: `${b.name} · ${d.path}`,
          icon: html`<${PluginDocIcon} />`,
          run: () => onOpenPlugin(b.id, d.type, d.slug, d.title),
        });
      }
      items.push({
        id: "bot-chat:" + b.id,
        group: "Bots",
        title: `New chat with ${b.name}`,
        subtitle: b.model ? shortModel(b.model) : "bot",
        icon: html`<${BotAvatar} name=${b.name} id=${b.id} color=${b.color} avatar=${b.avatar} avatarUrl=${b.avatar_url} />`,
        run: () => onNewChat("bot:" + b.id),
      });
      items.push({
        id: "bot-plan:" + b.id,
        group: "Bots",
        title: `New plan with ${b.name}`,
        subtitle: "Draft a Markdown plan on the canvas",
        icon: html`<${PlanIcon} />`,
        run: () => onNewPlan(b.id),
      });
      items.push({
        id: "bot-sketch:" + b.id,
        group: "Bots",
        title: `New sketch with ${b.name}`,
        subtitle: "Create a structured JSON canvas sketch",
        icon: html`<${SketchIcon} />`,
        run: () => onNewSketch(b.id),
      });
      items.push({
        id: "bot-widget:" + b.id,
        group: "Bots",
        title: `New widget with ${b.name}`,
        subtitle: "Create an interactive HTML widget on the canvas",
        icon: html`<${WidgetIcon} />`,
        run: () => onNewWidget(b.id),
      });
      for (const p of (home.plugins || [])) {
        items.push({
          id: `bot-plugin:${b.id}:${p.id}`,
          group: "Bots",
          title: `New ${p.title || p.id} with ${b.name}`,
          subtitle: `Create a document of ${p.id} on the canvas`,
          icon: html`<${PluginDocIcon} />`,
          run: () => onNewPluginDoc(b.id, p.id),
        });
      }
      items.push({
        id: "bot-settings:" + b.id,
        group: "Bots",
        title: `${b.name} settings`,
        subtitle: "Soul, memory & projects",
        icon: html`<${SlidersIcon} />`,
        run: () => onSelectBoard("bot:" + b.id, { details: true }),
      });
    }

    const projects = workspace.projects.map(pid => home.projects.find(p => p.id === pid)).filter(Boolean);
    for (const p of projects) {
      const pname = nameOf(p.path);
      const wts = p.worktrees || [];
      if (wts.length > 0) {
        for (const wt of wts) {
          const branch = wtLabel(wt);
          items.push({
            id: `wt-chat:${p.id}:${wt.path}`,
            group: "Projects & Worktrees",
            title: `New chat in ${pname} (${branch})`,
            subtitle: wt.path,
            badge: wt.main ? "main" : "",
            icon: html`<${BranchIcon} />`,
            run: () => onNewChat("project:" + p.id, wt.path),
          });
        }
      } else {
        items.push({
          id: `proj-chat:${p.id}`,
          group: "Projects & Worktrees",
          title: `New chat in ${pname}`,
          subtitle: p.path,
          icon: html`<${ChatPlusIcon} />`,
          run: () => onNewChat("project:" + p.id),
        });
      }
      if (mode === "canvas") {
        items.push({
          id: `proj-focus:${p.id}`,
          group: "Projects & Worktrees",
          title: `Focus ${pname}`,
          subtitle: p.path,
          icon: html`<${FolderIcon} />`,
          run: () => onSelectBoard("project:" + p.id),
        });
      }
    }
  }

  for (const w of home.workspaces) {
    const isCurrent = workspace && w.id === workspace.id;
    items.push({
      id: "ws:" + w.id,
      group: "Workspaces",
      title: w.name,
      subtitle: `${w.bots.length} bot${w.bots.length === 1 ? "" : "s"} · ${w.projects.length} project${w.projects.length === 1 ? "" : "s"}`,
      badge: isCurrent ? "current" : "",
      icon: html`<${WorkspaceIcon} />`,
      run: () => onSelectWorkspace(w.id),
    });
  }

  items.push({
    id: "act:mode",
    group: "Actions",
    title: mode === "canvas" ? "Switch to Chat mode" : "Switch to Canvas mode",
    subtitle: mode === "canvas" ? "Sidebar + focused conversation" : "Spatial board & task cards",
    icon: html`<${ActionIcon} />`,
    run: () => onSwitchMode(mode === "canvas" ? "chat" : "canvas"),
  });
  items.push({
    id: "act:usage",
    group: "Actions",
    title: "Open Usage & Quotas",
    subtitle: "Provider quotas & token usage",
    icon: html`<${ActionIcon} />`,
    run: () => onOpenUsage(),
  });
  items.push({
    id: "act:skills",
    group: "Actions",
    title: "Open Skills & Tools",
    subtitle: "Global skills & self-made tools",
    icon: html`<${ActionIcon} />`,
    run: () => onOpenSkills(),
  });
  items.push({
    id: "act:settings",
    group: "Actions",
    title: "Open Settings",
    subtitle: "Voice (Whisper) & preferences",
    icon: html`<${ActionIcon} />`,
    run: () => onOpenSettings(),
  });
  if (mode === "canvas") {
    items.push({
      id: "act:fit",
      group: "Actions",
      title: "See everything",
      subtitle: "Fit entire canvas in view",
      icon: html`<${ActionIcon} />`,
      run: () => onCanvasAction("fit"),
    });
    items.push({
      id: "act:tidy",
      group: "Actions",
      title: "Tidy up canvas",
      subtitle: "Forget positions and arrange again",
      icon: html`<${ActionIcon} />`,
      run: () => onCanvasAction("tidy"),
    });
  }

  const terms = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
  const grouped = [];
  for (const groupName of GROUP_ORDER) {
    const matches = items
      .filter(it => it.group === groupName)
      .map(it => ({ it, score: matchScore(it, terms) }))
      .filter(x => x.score > 0);
    if (terms.length) matches.sort((a, b) => b.score - a.score);
    if (matches.length) grouped.push({ name: groupName, items: matches.map(x => x.it) });
  }
  const flat = grouped.flatMap(g => g.items);
  const clampedIdx = flat.length ? Math.min(activeIdx, flat.length - 1) : 0;

  const exec = item => {
    onClose();
    item.run();
  };

  const onKeyDown = e => {
    if (e.key === "ArrowDown") {
      e.preventDefault();
      if (flat.length) setActiveIdx((clampedIdx + 1) % flat.length);
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      if (flat.length) setActiveIdx((clampedIdx - 1 + flat.length) % flat.length);
    } else if (e.key === "Enter") {
      if (flat[clampedIdx]) {
        e.preventDefault();
        exec(flat[clampedIdx]);
      }
    } else if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      onClose();
    }
  };

  let flatIndex = 0;
  return html`<div class="palette-backdrop" onMouseDown=${e => { if (e.target === e.currentTarget) onClose(); }}>
    <div class="palette" role="dialog" aria-modal="true" aria-label="Command palette" onKeyDown=${onKeyDown}>
      <div class="palette-head">
        <${SearchIcon} />
        <input ref=${inputRef} class="palette-input" type="text"
          aria-label="Search conversations, bots, projects, workspaces, and actions"
          placeholder="Jump to a conversation, bot, project, worktree, or action..."
          value=${query}
          onInput=${e => { setQuery(e.currentTarget.value); setActiveIdx(0); }} />
        <kbd class="palette-esc">Esc</kbd>
      </div>
      <div class="palette-list" ref=${listRef} role="listbox">
        ${grouped.map(g => html`<div key=${g.name}>
          <div class="palette-group">${g.name}</div>
          ${g.items.map(item => {
            const idx = flatIndex++;
            const isActive = idx === clampedIdx;
            return html`<button key=${item.id} type="button" role="option" aria-selected=${isActive}
              class=${"palette-item" + (isActive ? " active" : "")}
              onMouseEnter=${() => setActiveIdx(idx)}
              onClick=${() => exec(item)}>
              <span class="palette-item-icon">${item.icon}</span>
              <span class="palette-item-main">
                ${item.activity && html`<${Dot} activity=${item.activity} />`}
                <span class="palette-item-title">${item.title}</span>
                ${item.badge && html`<span class="palette-badge">${item.badge}</span>`}
              </span>
              ${item.subtitle && html`<span class="palette-item-sub" title=${item.subtitle}>${item.subtitle}</span>`}
            </button>`;
          })}
        </div>`)}
        ${!flat.length && html`<div class="palette-empty">${loading ? "Loading conversations..." : "No matching commands."}</div>`}
      </div>
      <div class="palette-foot">
        <span><kbd>↑</kbd><kbd>↓</kbd> navigate</span>
        <span><kbd>Enter</kbd> select</span>
        <span><kbd>Esc</kbd> close</span>
      </div>
    </div>
  </div>`;
}
