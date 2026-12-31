// The page: projects, conversations and tasks on a canvas. Preact + htm, no build step.
// Text from the database is only ever rendered as text, never as markup.
import { html, render, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg, loadTheme, useTheme } from "./theme.js";
import { REMOTE, api } from "./api.js";
import { drag } from "./drag.js";
import { useBack } from "./back.js";
import { fitKeyboard, isNarrow, isPhone } from "./screen.js";
import { Dot, nameOf, summary, zoomAt } from "./canvas.js";
import { ChevronIcon, usePopoverClose } from "./picker.js";
import { GraphCanvas } from "./graph.js";
import { SceneView } from "./scene_view.js";
import { part } from "./parts.js";
import { GraphOverlay } from "./overlay.js";
import { BotPanel } from "./bot.js";
import { Choice, ClosedPanel, askClosing, askDeleting, closedByOwner } from "./closed.js";
import { ContextMenuHost, openPromptModal } from "./contextmenu.js";
import { TeiaBot, openAssistant } from "./teia_bot.js";
import { ExplorerPanel } from "./explorer.js";
import { TaskPanel } from "./task.js";
import { UsagePanel } from "./usage.js";
import { SkillsIcon, SkillsPanel } from "./skills_panel.js";
import { SettingsIcon, SettingsPanel } from "./settings_panel.js";
import { invalidateVoiceStatus } from "./voice.js";
import { Sidebar } from "./sidebar.js";
import { FocusView } from "./focus.js";
import { Palette } from "./palette.js";
import { Inbox, inboxOf } from "./inbox.js";
import { isPaused } from "./extensions.js";
import { forgetToolCosts } from "./chat.js";
import { useHiddenInbox, useNotifications } from "./notify.js";
import { pair } from "./pair.js";
import { PhoneIcon, PhonePanel } from "./phone.js";

const ChatModeIcon = () => html`<${Svg} name="mode-chat" size=${14} />`;

const CanvasModeIcon = () => html`<${Svg} name="mode-canvas" size=${14} />`;

const SearchIcon = () => html`<${Svg} name="search" size=${14} />`;

const isMac = typeof navigator !== "undefined" && /Mac|iPhone|iPad|iPod/i.test(navigator.platform || "");

const UsageIcon = () => html`<${Svg} name="usage" size=${16} />`;

const MinusIcon = () => html`<${Svg} name="minus" size=${14} />`;

const PlusIcon = () => html`<${Svg} name="plus" size=${14} />`;

const FitViewIcon = () => html`<${Svg} name="fit-view" size=${15} />`;

const GridIcon = () => html`<${Svg} name="tidy-up" size=${15} />`;

const SpreadIcon = () => html`<${Svg} name="spread" size=${14} />`;

// Asks again for as long as the page is open.
// path: a string, or a function asked every time. The last value returned asks again now.
function usePoll(path, ms, initial) {
  const [data, setData] = useState(initial);
  const [problem, setProblem] = useState("");
  const again = useRef(() => {});
  useEffect(() => {
    let timer, stopped = false, last = 0;
    const poll = async () => {
      const mine = ++last; // an answer to an older question is dropped
      try {
        const r = await api(typeof path === "function" ? path() : path);
        if (stopped || mine !== last) return;
        setData(r);
        setProblem("");
      } catch (e) {
        if (!stopped && mine === last) setProblem(e.message);
      }
      if (!stopped && mine === last && !document.hidden) {
        clearTimeout(timer);
        timer = setTimeout(poll, ms);
      }
    };
    const onVis = () => {
      clearTimeout(timer);
      if (!document.hidden && !stopped) poll();
    };
    document.addEventListener("visibilitychange", onVis);
    again.current = onVis;
    poll();
    return () => {
      stopped = true;
      clearTimeout(timer);
      document.removeEventListener("visibilitychange", onVis);
    };
  }, []);
  return [data, problem, setData, () => again.current()];
}

// The conversation exists before it has a message: the row is made when its window opens, so the window
// has its key at once, and the page and the sidebar talk about the same one. 0 when it could not be made.
async function newChatRow(workspace, board, cwd, onProblem) {
  const [kind, id] = (board || "").split(":");
  const path = kind === "bot" ? `/api/bots/${id}/chats/new` : `/api/workspaces/${workspace}/projects/${id}/chats/new`;
  try {
    const r = await api(path, cwd ? { cwd } : {});
    return (r && r.id) || 0;
  } catch (e) {
    if (onProblem) onProblem(e.message);
    return 0;
  }
}

// Saved positions and open windows. Changes show at once and are stored when `save` is called.
function useLayout(workspace, onProblem) {
  const [saved, setSaved] = useState(null);
  const [chats, setChats] = useState({}); // window key -> { board, title }
  const [plans, setPlans] = useState({}); // plan key -> { board, bot, slug, title, chatId }
  const [docs, setDocs] = useState({}); // doc key -> { board, bot, what }
  const [blocks, setBlocks] = useState([]);
  const now = useRef({}), dirty = useRef(new Set());
  const path = `/api/workspaces/${workspace}/layout`;
  const reloadBlocks = () => api(`/api/workspaces/${workspace}/blocks`).then(
    r => {
      const list = Array.isArray(r.blocks) ? r.blocks : [];
      setBlocks(list);
      return list;
    },
    e => { onProblem(e.message); return []; }
  );
  useEffect(() => {
    let timer, stopped = false;
    const load = () => api(path).then(r => {
      if (stopped) return;
      now.current = r.items;
      setChats(Object.fromEntries(Object.entries(r.chats).map(([id, c]) => ["chat:" + id,
        { board: c.bot ? "bot:" + c.bot : "project:" + c.project, title: c.title, cwd: c.cwd, artifact: c.artifact || null }])));
      setPlans(prev => {
        const next = {};
        for (const [k, p] of Object.entries(r.plans || {})) {
          next[k] = { ...(prev[k] || {}), board: "bot:" + p.bot, bot: p.bot, slug: p.slug, title: p.title };
        }
        return next;
      });
      setDocs(() => {
        const next = {};
        for (const [k, d] of Object.entries(r.docs || {})) {
          next[k] = { board: "bot:" + d.bot, bot: d.bot, what: d.what };
        }
        return next;
      });
      setBlocks(Array.isArray(r.blocks) ? r.blocks : []);
      setSaved(now.current);
    }, e => { if (!stopped) { onProblem(e.message); timer = setTimeout(load, 2000); } });
    load();
    return () => { stopped = true; clearTimeout(timer); };
  }, []);
  const save = () => {
    const items = {};
    for (const key of dirty.current) items[key] = now.current[key] || null;
    dirty.current.clear();
    if (Object.keys(items).length) api(path, { items }).then(() => onProblem(""), e => onProblem("layout not saved: " + e.message));
  };
  // A patch of null forgets the item.
  const change = (patches, store = true) => {
    const next = { ...now.current };
    for (const [key, patch] of Object.entries(patches)) {
      if (patch) next[key] = { ...next[key], ...patch }; else delete next[key];
      dirty.current.add(key);
    }
    now.current = next;
    setSaved(next);
    if (store) save();
  };
  return { saved, now, chats, setChats, plans, setPlans, docs, setDocs, blocks, setBlocks, reloadBlocks, change, save };
}

function storedCamera(key) {
  try {
    const c = JSON.parse(localStorage.getItem(key));
    return [c.x, c.y, c.z].every(Number.isFinite) && c.z > 0 ? c : null;
  } catch {
    return null;
  }
}

function storedSpread() {
  const v = parseFloat(localStorage.getItem("teia graph spread") ?? localStorage.getItem("mico graph spread"));
  return Number.isFinite(v) ? Math.max(0.7, Math.min(2, v)) : 1;
}

// The canvas of one workspace. request is what the sidebar or palette asked to see: { board?, chat?, title?, create?, details?, task?, focusKey?, action? }.
function AsideResizeHandle({ onResize, onReset }) {
  const onPointerDown = e => {
    if (e.button !== 0) return;
    const asideEl = e.currentTarget.nextElementSibling;
    if (!asideEl) return;
    e.preventDefault();
    const startW = asideEl.getBoundingClientRect().width;
    const maxW = Math.max(280, Math.round(window.innerWidth * 0.72));
    let latestW = Math.max(280, Math.min(maxW, Math.round(startW)));
    drag(e, {
      body: "resizing",
      move: (ev, dx) => {
        latestW = Math.max(280, Math.min(maxW, Math.round(startW - dx)));
        onResize(latestW);
      },
      end: cancelled => {
        if (cancelled) return;
        try { localStorage.setItem("teia.asideWidth", String(latestW)); } catch {}
      },
    });
  };
  return html`<div class="aside-resize-handle" role="separator" aria-orientation="vertical"
    aria-label="Resize side panel" title="Drag to resize (double-click to reset)"
    onPointerDown=${onPointerDown} onDblClick=${onReset} />`;
}

function SidebarResizeHandle({ onResize, onReset }) {
  const onPointerDown = e => {
    if (e.button !== 0) return;
    const sideEl = e.currentTarget.previousElementSibling;
    if (!sideEl) return;
    e.preventDefault();
    const startW = sideEl.getBoundingClientRect().width;
    const minW = 200;
    const maxW = Math.max(260, Math.min(520, Math.round(window.innerWidth * 0.48)));
    let latestW = Math.max(minW, Math.min(maxW, Math.round(startW)));
    drag(e, {
      body: "resizing",
      move: (ev, dx) => {
        latestW = Math.max(minW, Math.min(maxW, Math.round(startW + dx)));
        onResize(latestW);
      },
      end: cancelled => {
        if (cancelled) return;
        try { localStorage.setItem("teia.sideWidth", String(latestW)); } catch {}
      },
    });
  };
  return html`<div class="side-resize-handle" role="separator" aria-orientation="vertical"
    aria-label="Resize sidebar" title="Drag to resize (double-click to reset)"
    onPointerDown=${onPointerDown} onDblClick=${onReset} />`;
}

function Workspace({ workspace, home, tasks, closed, now, catalog, refreshModels, ruleTypes, request, onDone, onOpen, onFocusChat, onChatTitle, onRemoveChat, choose, onWatch, ask, reload, onProblem, onAsideResize, onAsideReset }) {
  const id = workspace.id, cameraKey = "camera " + id;
  const { saved, now: current, chats, setChats, plans, setPlans, docs, setDocs, blocks, setBlocks, reloadBlocks, change, save } = useLayout(id, onProblem);
  const seenBlocks = useRef(workspace.blocks);
  useEffect(() => { // a bot may have made or changed one
    if (seenBlocks.current !== workspace.blocks) { seenBlocks.current = workspace.blocks; reloadBlocks(); }
  }, [workspace.blocks]);
  const [camera, setCamera] = useState(storedCamera(cameraKey) || { x: 40, y: 20, z: 1 });
  const [spread, setSpread] = useState(storedSpread);
  const [selected, setSelected] = useState(null);
  const [explorer, setExplorer] = useState(null);
  useTheme();
  const sceneDef = part("scene"); // the scene of the theme may bring its own place for the elements
  const [again, setAgain] = useState(null); // what the panel of a task is asking about
  const selectPanel = val => {
    setSelected(prev => {
      const next = typeof val === "function" ? val(prev) : val;
      if (next) {
        setExplorer(null);
        if (isPhone()) setModal(null); // the panel would cover it
      }
      return next;
    });
  };
  const [order, setOrder] = useState({});
  const [expandedChats, setExpandedChats] = useState({});
  const [expandedTasks, setExpandedTasks] = useState({});
  const [expandedBots, setExpandedBots] = useState({});
  const [expandedProjects, setExpandedProjects] = useState({});
  const [expandedWidgets, setExpandedWidgets] = useState({});
  const [expandedBlocks, setExpandedBlocks] = useState({});
  const hiddenKey = "teia.hidden." + id;
  const [hiddenArtifacts, setHiddenArtifacts] = useState(() => {
    try { return JSON.parse(localStorage.getItem(hiddenKey) || "{}") || {}; } catch { return {}; }
  });
  const setArtifactHidden = (key, hide) => setHiddenArtifacts(prev => {
    const next = { ...prev };
    if (hide) next[key] = true; else delete next[key];
    try { localStorage.setItem(hiddenKey, JSON.stringify(next)); } catch {}
    return next;
  });
  const toggleArtifactHidden = key => setHiddenArtifacts(prev => {
    const next = { ...prev };
    if (next[key]) delete next[key]; else next[key] = true;
    try { localStorage.setItem(hiddenKey, JSON.stringify(next)); } catch {}
    return next;
  });
  const watched = [...new Set([...Object.keys(expandedTasks), selected || ""].filter(k => k.startsWith("task:")).map(k => k.slice(5)))].join();
  useEffect(() => onWatch(watched), [watched]);
  const [planPopoverBot, setPlanPopoverBot] = useState(null);
  const [modal, setModal] = useState(null);
  const openModal = m => {
    if (isPhone()) { // a panel would stay over it
      setSelected(null);
      setExplorer(null);
    }
    setModal(m);
  };
  // A plugin window must not outlive the approval of the plugin it shows: home reports who is approved now,
  // so a revoke (here or in another tab, which syncs at once) closes the window instead of letting it save.
  // A change on disk does not until a scan: home reads the module's approved cache, moved only by opening
  // Settings -> Plugins, a package tool call, a rule check or this window's Reload, not by a file watcher.
  useEffect(() => {
    if (!modal || modal.kind !== "plugin" || !Array.isArray(home.plugins)) return;
    if (!home.plugins.some(p => p.id === modal.type)) setModal(null);
  }, [modal, home.plugins]);
  // True when it went back to the window before, as its arrow does: a layer is still open.
  useBack(!!modal, () => { if (modal && modal.back) { openModal(modal.back); return true; } setModal(null); return false; });
  useBack(!!selected, () => setSelected(null)); // on a phone the panel takes the whole screen
  useBack(!!explorer, () => setExplorer(null));
  const view = useRef(), graphRef = useRef(), top = useRef(0), first = useRef(!storedCamera(cameraKey)), syncedInitial = useRef(false);
  const cameraRef = useRef(camera), pendingFocusRef = useRef(null);
  cameraRef.current = camera;
  const projects = home.projects.filter(p => workspace.projects.includes(p.id));

  const show = (b, most, x = 60, y = 40) => {
    const r = view.current.getBoundingClientRect();
    const z = Math.max(0.15, Math.min(most, (r.width - x) / b.w, (r.height - y) / b.h));
    setCamera({ x: (r.width - b.w * z) / 2 - b.x * z, y: (r.height - b.h * z) / 2 - b.y * z, z });
  };
  const fitGraph = (most = 1) => {
    if (graphRef.current && graphRef.current.scene) return graphRef.current.fit();
    const b = graphRef.current && graphRef.current.bounds();
    if (b) show(b, most);
  };
  const showNode = key => {
    if (sceneDef) return graphRef.current && graphRef.current.focus(key);
    const b = graphRef.current && graphRef.current.nodeBox(key);
    if (b) show(b, 1);
  };
  useEffect(() => { if (!first.current) localStorage.setItem(cameraKey, JSON.stringify(camera)); }, [camera]);
  useEffect(() => { localStorage.setItem("teia graph spread", String(spread)); }, [spread]);
  useEffect(() => { // a workspace never seen here starts with everything in view
    if (!first.current || !saved) return;
    if (!workspace.bots.length && !projects.length) return;
    first.current = false;
    fitGraph(1);
  }, [!!saved, workspace.bots.length, projects.length]);
  useEffect(() => { if (saved) onOpen(new Set(Object.keys(saved).filter(k => saved[k].open))); }, [saved]);
  useEffect(() => {
    if (!saved || syncedInitial.current) return;
    syncedInitial.current = true;
    const latest = Object.keys(saved)
      .filter(k => saved[k] && saved[k].open && chats[k])
      .sort((a, b) => (saved[b].at || 0) - (saved[a].at || 0))[0];
    if (latest) {
      const c = chats[latest];
      onFocusChat(id, { key: latest, id: +latest.slice(5), board: c.board, title: c.title || "", cwd: c.cwd }, true);
    }
  }, [saved]);

  // What opens and closes the cards of one kind. On a small screen the view goes to the card that opened.
  const cards = (set, opened) => [
    key => { set(prev => prev[key] ? prev : { ...prev, [key]: true }); if (opened) opened(key); },
    key => set(prev => {
      if (!prev[key]) return prev;
      const { [key]: _, ...rest } = prev;
      return rest;
    }),
  ];
  const inFront = key => { raise(key); if (isNarrow()) focusChatNode(key); };
  const [expandChat, collapseChat] = cards(setExpandedChats);
  const [expandTask, collapseTask] = cards(setExpandedTasks, inFront);
  const [expandBot, collapseBot] = cards(setExpandedBots, inFront);
  const [expandProject, collapseProject] = cards(setExpandedProjects, inFront);
  const [expandWidget, collapseWidget] = cards(setExpandedWidgets, inFront);
  const [expandBlock, collapseBlock] = cards(setExpandedBlocks, inFront);
  // On a small screen a conversation takes the whole of it.
  const showChat = (key, chatId, board, title, cwd) => {
    if (isNarrow()) return openModal({ kind: "chat", key, id: chatId, board, title, cwd });
    setModal(null);
    expandChat(key);
    focusChatNode(key);
  };
  const focusChatNode = key => { pendingFocusRef.current = key; };
  useEffect(() => {
    const key = pendingFocusRef.current;
    if (!key || !saved) return;
    if (sceneDef && graphRef.current) { pendingFocusRef.current = null; return graphRef.current.focus(key); }
    const box = graphRef.current && graphRef.current.nodeBox(key);
    if (!box && expandedTasks[key] && !tasks.some(t => "task:" + t.id === key)) return; // closed: it is on its way
    pendingFocusRef.current = null;
    if (!box || !view.current) return;
    if (isNarrow()) {
      const center = () => { const b = graphRef.current && graphRef.current.cardBox(key); if (b && view.current) show(b, 1, 16, 16); };
      center();
      // The cards around it push it for a moment: once more, unless the user moved the view meanwhile.
      setTimeout(() => { const placed = cameraRef.current; setTimeout(() => { if (cameraRef.current === placed) center(); }, 550); }, 50);
      return;
    }
    const r = view.current.getBoundingClientRect();
    const cx = box.x + box.w / 2, cy = box.y + box.h / 2;
    const c = cameraRef.current;
    const sx = cx * c.z + c.x, sy = cy * c.z + c.y;
    const padX = Math.min(r.width * 0.35, (box.w * c.z) / 2);
    const padY = Math.min(r.height * 0.35, (box.h * c.z) / 2);
    const off = sx - padX < 0 || sx + padX > r.width || sy - padY < 0 || sy + padY > r.height || c.z < 0.6;
    if (!off) return;
    if (c.z < 0.6 || box.w * c.z > r.width - 40 || box.h * c.z > r.height - 40) {
      show(box, 1);
    } else {
      setCamera(cur => ({ ...cur, x: r.width / 2 - cx * cur.z, y: r.height / 2 - cy * cur.z }));
    }
  });
  const raise = key => {
    if (order[key] !== top.current || !top.current) setOrder(o => ({ ...o, [key]: ++top.current }));
    if (key.startsWith("chat:") && chats[key]) {
      const c = chats[key];
      onFocusChat(id, { key, id: +key.slice(5), board: c.board, title: c.title || "", cwd: c.cwd });
    }
  };
  const openWindow = (key, board, title, patch, cwd) => {
    setChats(c => ({ ...c, [key]: { board, title, cwd } }));
    change({
      [key]: { open: true, min: false, at: Date.now(), ...patch },
      ...(current.current[board] || {}).min && { [board]: { min: false } },
    });
    if (order[key] !== top.current || !top.current) setOrder(o => ({ ...o, [key]: ++top.current }));
    onFocusChat(id, { key, id: +key.slice(5), board, title: title || "", cwd });
  };
  const act = {
    change, save, raise, select: selectPanel,
    collapseChat,
    expandTask,
    collapseTask,
    openTaskSide: taskId => {
      collapseTask("task:" + taskId);
      selectPanel("task:" + taskId);
    },
    expandBot,
    collapseBot,
    expandProject,
    collapseProject,
    expandWidget,
    collapseWidget,
    expandBlock,
    collapseBlock,
    reloadBlocks,
    createBlock: async payload => {
      const r = await api(`/api/workspaces/${id}/blocks`, payload || {});
      const created = (r && r.block) ? r.block : (r && r.id ? r : null);
      if (created) {
        setBlocks(prev => [...prev.filter(b => b.id !== created.id), created]);
        return created;
      }
      await reloadBlocks();
      return r;
    },
    updateBlock: async (blockId, patch) => {
      const r = await api(`/api/blocks/${blockId}`, patch || {});
      const updated = (r && r.block) ? r.block : (r && r.id ? r : null);
      if (updated) {
        setBlocks(prev => prev.map(b => b.id === blockId ? updated : b));
        return updated;
      }
      await reloadBlocks();
      return r;
    },
    removeBlock: async blockId => {
      await api(`/api/blocks/${blockId}/remove`, {});
      setBlocks(prev => prev.filter(b => b.id !== blockId));
      collapseBlock("block:" + blockId);
      return true;
    },
    // Opens the one connected to parentKey, or makes one there; without parentKey, a new one that is off.
    openExtension: async (type, parentKey = "") => {
      const here = parentKey && type !== "workflow" ? blocks.filter(b => b.kind === "extension" && b.parent_key === parentKey && b.meta && b.meta.type === type) : [];
      const there = here.find(b => !isPaused(b)) || here[0];
      const block = there || await act.createExtension({ type, parent_key: parentKey });
      if (!block) return;
      expandBlock("block:" + block.id);
      setTimeout(() => act.fitView(), 500); // its form is tall: once the canvas made room for it
    },
    createExtension: async payload => {
      try {
        const created = await api(`/api/workspaces/${id}/extensions`, payload);
        setBlocks(prev => [...prev.filter(b => b.id !== created.id), created]);
        return created;
      } catch (e) { onProblem(e.message); return null; }
    },
    duplicateExtension: async block => {
      const copy = await act.createExtension({ type: block.meta.type, title: block.title, settings: block.meta.settings, body: block.body || undefined });
      if (copy) expandBlock("block:" + copy.id);
    },
    updateExtension: async (blockId, patch) => { // whoever calls it shows what went wrong
      const updated = await api(`/api/extensions/${blockId}`, patch);
      setBlocks(prev => prev.map(b => b.id === blockId ? updated : b));
    },
    toggleExtension: async block => {
      try { await act.updateExtension(block.id, { off: !isPaused(block) }); } catch (e) { onProblem(e.message); }
    },
    startChatFromBlock: block => {
      const pk = block && typeof block.parent_key === "string" ? block.parent_key : "";
      let board = null;
      if (pk.startsWith("bot:")) {
        const bid = +pk.slice(4);
        if (workspace.bots.some(b => b.id === bid)) board = pk;
      } else if (pk.startsWith("widget:") || pk.startsWith("sketch:")) {
        const bid = +pk.split(":")[1];
        if (workspace.bots.some(b => b.id === bid)) board = "bot:" + bid;
      }
      if (!board) {
        if (workspace.bots.length) board = "bot:" + workspace.bots[0].id;
        else if (projects.length) board = "project:" + projects[0].id;
      }
      if (board) act.newChat(board);
    },
    toggleArtifactHidden,
    setArtifactHidden,
    registerArtifactChat: (chatId, info) => {
      if (!chatId || !info) return;
      const key = "chat:" + chatId;
      const artKey = `${info.kind}:${info.botId}:${info.slug}`;
      setChats(prev => ({
        ...prev,
        [key]: {
          board: "bot:" + info.botId,
          title: (info.title || info.slug) + " · chat",
          artifact: { kind: info.kind, slug: info.slug, title: info.title || info.slug },
        },
      }));
      setArtifactHidden(artKey, false);
    },
    removePlan: async (botId, slug) => {
      const ok = await ask(`/api/bots/${botId}/plans/${slug}/remove`, {});
      if (!ok) return false;
      const pKey = `plan:${botId}-${slug}`;
      setPlans(p => { const n = { ...p }; delete n[pKey]; return n; });
      change({ [pKey]: null });
      setModal(m => (m && m.kind === "plan" && m.botId === botId && m.slug === slug) ? null : m);
      return true;
    },
    removeSketch: async (botId, slug) => {
      const ok = await ask(`/api/bots/${botId}/sketches/${slug}/remove`, {});
      if (!ok) return false;
      setArtifactHidden(`sketch:${botId}:${slug}`, false);
      setModal(m => (m && m.kind === "sketch" && m.botId === botId && m.slug === slug) ? null : m);
      return true;
    },
    removeWidget: async (botId, slug) => {
      const ok = await ask(`/api/bots/${botId}/widgets/${slug}/remove`, {});
      if (!ok) return false;
      const wKey = `widget:${botId}:${slug}`;
      collapseWidget(wKey);
      setArtifactHidden(wKey, false);
      setModal(m => (m && m.kind === "widget" && m.botId === botId && m.slug === slug) ? null : m);
      return true;
    },
    removePluginDoc: async (botId, type, slug) => {
      const ok = await ask(`/api/bots/${botId}/plugins/${type}/${slug}/remove`, {});
      if (!ok) return false;
      setModal(m => (m && m.kind === "plugin" && m.botId === botId && m.type === type && m.slug === slug) ? null : m);
      return true;
    },
    expandToModal: node => {
      collapseChat(node.key);
      raise(node.key);
      openModal({
        kind: "chat",
        key: node.key,
        id: node.chatId ?? null,
        board: node.board,
        title: node.title || "",
        cwd: node.cwd,
      });
    },
    openExplorer: target => {
      setSelected(null);
      if (isPhone()) setModal(null);
      setExplorer(cur => cur && cur.scope === target.scope && cur.id === target.id && (cur.cwd || null) === (target.cwd || null)
        ? null : target);
    },
    title: (chatId, title) => {
      setChats(c => (c["chat:" + chatId] || {}).title === title ? c : { ...c, ["chat:" + chatId]: { ...c["chat:" + chatId], title } });
      onChatTitle(chatId, title);
    },
    newChat: async (board, cwd) => {
      const chatId = await newChatRow(id, board, cwd, onProblem);
      if (chatId) act.openChat(board, chatId, "", cwd);
    },
    openChat: (board, chatId, title, cwd) => {
      const key = "chat:" + chatId;
      const prev = chats[key];
      const finalTitle = title ?? (prev && prev.title) ?? "";
      const finalCwd = cwd ?? (prev && prev.cwd);
      openWindow(key, board, finalTitle, (current.current[key] || {}).open && { at: current.current[key].at }, finalCwd);
      showChat(key, chatId, board, finalTitle, finalCwd);
    },
    openChatNode: node => {
      if (node.chatId) act.openChat(node.board, node.chatId, node.title, node.cwd);
      else {
        raise(node.key);
        showChat(node.key, null, node.board, node.title || "", node.cwd);
      }
    },
    created: (key, chatId) => {
      const prev = chats[key] || {};
      const nextKey = "chat:" + chatId;
      // The window already has the key of its conversation: there is nothing to rename, only to fill in.
      if (nextKey === key) return;
      const place = current.current[key];
      if (graphRef.current && graphRef.current.rename) graphRef.current.rename(key, nextKey);
      setChats(c => {
        const next = { ...c, [nextKey]: { board: prev.board, title: "", cwd: prev.cwd } };
        delete next[key];
        return next;
      });
      change({
        [key]: null,
        [nextKey]: { open: true, min: false, at: Date.now(), ...place },
        ...(current.current[prev.board] || {}).min && { [prev.board]: { min: false } },
      });
      setOrder(o => {
        const next = { ...o, [nextKey]: ++top.current };
        delete next[key];
        return next;
      });
      onFocusChat(id, { key: nextKey, id: chatId, board: prev.board, title: "", cwd: prev.cwd });
      setExpandedChats(ex => {
        if (!ex[key]) return ex;
        const next = { ...ex };
        delete next[key];
        next[nextKey] = "steady";
        return next;
      });
      setModal(m => m && m.key === key ? { kind: "chat", key: nextKey, id: chatId, board: prev.board, title: "", cwd: prev.cwd } : m);
    },
    closeChat: async key => {
      const chatId = +key.slice(5);
      const mine = tasks.filter(t => "chat:" + t.chat_id === key);
      const answer = await askClosing(choose, mine);
      if (!answer) return;
      if (answer === "stop") {
        if ((home.active || []).some(a => a.chat === chatId)) await ask(`/api/chats/${chatId}/cancel`, {});
        else for (const t of mine.filter(t => t.status === "running" || t.status === "queued")) await ask(`/api/tasks/${t.id}/cancel`, {});
      }
      // A conversation nobody wrote in leaves with its window: the sidebar keeps no empty names.
      let removed = false;
      try { removed = (await api(`/api/chats/${chatId}/discard`, {})).removed === true; } catch {}
      if (removed) {
        setChats(c => { const next = { ...c }; delete next[key]; return next; });
        change({ [key]: null }, false);
      } else {
        change({ [key]: { open: false } });
      }
      collapseChat(key);
      setSelected(s => s === "closed:" + key ? null : s);
      setModal(m => m && m.key === key ? null : m);
      const remaining = Object.keys(current.current)
        .filter(k => k !== key && current.current[k] && current.current[k].open && chats[k])
        .sort((a, b) => (current.current[b].at || 0) - (current.current[a].at || 0))[0];
      if (remaining) {
        const c = chats[remaining];
        onFocusChat(id, { key: remaining, id: +remaining.slice(5), board: c.board, title: c.title || "", cwd: c.cwd });
      } else {
        onFocusChat(id, null);
      }
    },
    removeChat: async chatId => {
      const key = "chat:" + chatId;
      if (!await onRemoveChat(chatId)) return false;
      setChats(c => {
        if (!c[key]) return c;
        const next = { ...c };
        delete next[key];
        return next;
      });
      collapseChat(key);
      setModal(m => m && m.key === key ? null : m);
      change({ [key]: null }, false);
      setSelected(s => s === "closed:" + key ? null : s);
      return true;
    },
    openBotFiles: (botId, title) => {
      const b = workspace.bots.find(x => x.id === botId);
      openModal({ kind: "files", scope: "bot", id: botId, title: title || (b && b.name) || "Files" });
    },
    openPlan: (botId, slug, title, chatId, back = null) => {
      const key = `plan:${botId}-${slug}`;
      const board = "bot:" + botId;
      const finalTitle = title || (plans[key] && plans[key].title) || slug;
      const finalChat = chatId ?? (plans[key] && plans[key].chatId);
      setPlans(prev => ({
        ...prev,
        [key]: {
          ...(prev[key] || {}),
          board,
          bot: botId,
          slug,
          title: finalTitle,
          chatId: finalChat,
        },
      }));
      const existing = current.current[key] || {};
      change({
        [key]: { open: true, min: false, at: existing.open && existing.at ? existing.at : Date.now() },
        ...(current.current[board] || {}).min && { [board]: { min: false } },
      });
      raise(key);
      openModal({ kind: "plan", key, botId, slug, title: finalTitle, chatId: finalChat, back });
    },
    createPlan: async (botId, goal, opts = {}, back = null) => {
      const body = { goal };
      if (opts.engine) body.engine = opts.engine;
      if (opts.model) body.model = opts.model;
      const r = await api(`/api/bots/${botId}/plans`, body);
      act.openPlan(botId, r.slug, r.title, r.chat_id, back);
      await reload();
      return r;
    },
    executePlan: async (botId, slug, opts = {}) => {
      const body = {};
      if (opts.engine) body.engine = opts.engine;
      if (opts.model) body.model = opts.model;
      if (opts.notes) body.notes = opts.notes;
      if (opts.section) body.section = opts.section;
      const r = await api(`/api/bots/${botId}/plans/${slug}/execute`, body);
      await reload();
      setModal(m => m && m.kind === "plan" ? null : m);
      return r;
    },
    closePlan: key => {
      change({ [key]: { open: false } });
      setModal(m => m && m.key === key ? null : m);
    },
    openSketch: (botId, slug, title, back = null) => {
      openModal({
        kind: "sketch",
        key: `sketch:${botId}-${slug}`,
        botId,
        slug,
        title: title || slug,
        back,
      });
    },
    createSketch: async (botId, title, back = null) => {
      const body = {};
      if (title && title.trim()) body.title = title.trim();
      const r = await api(`/api/bots/${botId}/sketches`, body);
      act.openSketch(botId, r.slug, r.title, back);
      await reload();
      return r;
    },
    openWidget: (botId, slug, title, back = null) => {
      collapseWidget(`widget:${botId}:${slug}`);
      openModal({
        kind: "widget",
        key: `widget:${botId}-${slug}`,
        botId,
        slug,
        title: title || slug,
        back,
      });
    },
    createWidget: async (botId, title, back = null) => {
      const body = {};
      if (title && title.trim()) body.title = title.trim();
      const r = await api(`/api/bots/${botId}/widgets`, body);
      act.openWidget(botId, r.slug, r.title, back);
      await reload();
      return r;
    },
    createPluginDoc: async (botId, type, title, back = null) => {
      const body = {};
      if (title && title.trim()) body.title = title.trim();
      const r = await api(`/api/bots/${botId}/plugins/${type}`, body);
      act.openPlugin({ botId, type: r.type, slug: r.slug, title: r.title, back });
      await reload();
      return r;
    },
    openPlugin: ({ botId, type, slug, title, back = null }) => {
      openModal({ kind: "plugin", key: `plugin:${botId}-${type}-${slug}`, botId, type, slug, title: title || slug, back });
    },
    openPdf: (scope, id, cwd, path, title, back = null) => {
      openModal({ kind: "pdf", key: `pdf:${scope}:${id}:${path}`, scope, id, cwd, path, title: title || path, back });
    },
    openDoc: (botId, what, back = null) => {
      const key = `doc:${botId}-${what}`;
      const board = "bot:" + botId;
      setDocs(prev => ({
        ...prev,
        [key]: { board, bot: botId, what },
      }));
      const existing = current.current[key] || {};
      change({
        [key]: { open: true, min: false, at: existing.open && existing.at ? existing.at : Date.now() },
        ...(current.current[board] || {}).min && { [board]: { min: false } },
      });
      raise(key);
      openModal({ kind: "doc", key, botId, what, back });
    },
    closeDoc: key => {
      change({ [key]: { open: false } });
      setModal(m => m && m.key === key ? null : m);
    },
    showTask: taskId => {
      const key = "task:" + taskId;
      expandTask(key);
      focusChatNode(key);
    },
    removeProject: project => ask(`/api/workspaces/${id}/projects/${project}/remove`, {}),
    createBot: () => openPromptModal({
      title: "New bot",
      placeholder: "Bot name",
      action: "Create",
      submit: async name => {
        if (!name) throw new Error("Bot name is required.");
        const r = await api(`/api/workspaces/${id}/bots`, { name });
        await reload();
        if (r && r.id) selectPanel("bot:" + r.id);
      },
    }),
    addProject: () => openPromptModal({
      title: "Add project",
      placeholder: "/full/path/of/the/project",
      action: "Add",
      options: home.projects.map(p => p.path),
      submit: async path => {
        if (!path) throw new Error("Project path is required.");
        await api("/api/projects", { path, workspace: id });
        await reload();
      },
    }),
    fitView: () => fitGraph(1),
    tidy: () => tidy(),
    resetZoom: () => { if (!sceneDef) zoom(1 / camera.z); },
    promptNewBlock: (parentKey = "") => openPromptModal({
      title: "New note",
      placeholder: "Note title",
      action: "Create",
      submit: async title => {
        await act.createBlock({ ...(parentKey ? { parent_key: parentKey } : {}), kind: "note", title: title || "New note", body: "" });
      },
    }),
    connect: (bot, project, connected) => ask(`/api/bots/${bot}/projects`, { project, connected }),
    reload,
    cancelTask: task => ask(`/api/tasks/${task}/cancel`, {}),
    answerTask: (task, body) => ask(`/api/tasks/${task}/answer`, body),
    answerFlow: (run, body) => ask(`/api/workflows/runs/${run}/answer`, body),
    removeTask: async task => {
      if (!await ask(`/api/tasks/${task}/remove`, {})) return false;
      collapseTask("task:" + task);
      setSelected(s => s === "task:" + task ? null : s);
      return true;
    },
    removeClosed: async group => {
      if (!group) return false;
      const body = group.chat ? { chat: group.chat } : { cwds: (group.dirs || []).filter(d => d && d.trim()) };
      if (!body.chat && !body.cwds.length) return false;
      try {
        const res = await api("/api/closed-tasks/remove", body);
        onProblem("");
        for (const tid of res.deleted || []) {
          collapseTask("task:" + tid);
          setSelected(s => s === "task:" + tid ? null : s);
        }
        await reload();
        return true;
      } catch (e) {
        onProblem(e.message);
        return false;
      }
    },
    removeClosedKey: key => act.removeClosed(closed.get(key)),
    closeTask: async task => {
      if (!await ask(`/api/tasks/${task}/close`, {})) return false;
      collapseTask("task:" + task);
      setSelected(s => s === "task:" + task ? null : s);
      return true;
    },
    reopenTask: task => ask(`/api/tasks/${task}/reopen`, {}),
    showClosed: owner => selectPanel("closed:" + owner),
    // what: "repeat", "continue" or null. The panel asks before starting anything.
    again: (task, what) => {
      if (!expandedTasks["task:" + task]) selectPanel("task:" + task);
      setAgain(what && { id: task, what });
    },
    started: task => {
      setAgain(null);
      if (selected && selected.startsWith("task:")) selectPanel("task:" + task);
      else act.showTask(task);
    },
  };
  useEffect(() => {
    if (!request || !saved) return;
    if (request.action === "fit") { onDone(); fitGraph(1); return; }
    if (request.action === "tidy") { onDone(); tidy(); return; }
    if (request.task) {
      onDone();
      setModal(null);
      selectPanel("task:" + request.task);
      showNode("task:" + request.task);
      return;
    }
    const hasBoard = workspace.bots.some(b => "bot:" + b.id === request.board) || projects.some(p => "project:" + p.id === request.board);
    if (!hasBoard) return;
    onDone();
    if (request.block) {
      showNode("block:" + request.block);
      expandBlock("block:" + request.block);
    } else if (request.focusKey && chats[request.focusKey]) {
      setModal(null);
      raise(request.focusKey);
      if (!isNarrow()) {
        expandChat(request.focusKey);
        focusChatNode(request.focusKey);
      }
    } else if (request.newPlan) {
      showNode(request.board);
      setPlanPopoverBot(+request.board.split(":")[1]);
    } else if (request.plan) {
      act.openPlan(request.plan.bot, request.plan.slug, request.plan.title, request.plan.chatId);
    } else if (request.sketch) {
      act.openSketch(request.sketch.bot, request.sketch.slug, request.sketch.title);
    } else if (request.widget) {
      act.openWidget(request.widget.bot, request.widget.slug, request.widget.title);
    } else if (request.plugin) {
      act.openPlugin(request.plugin);
    } else if (request.create) act.newChat(request.board, request.cwd);
    else if (request.chat && request.behind) openWindow("chat:" + request.chat, request.board, request.title || "", undefined, request.cwd); // open, it would cover the canvas
    else if (request.chat) act.openChat(request.board, request.chat, request.title || "", request.cwd);
    else {
      showNode(request.board);
    }
    if (request.details) selectPanel(request.board);
  });
  const tidy = () => {
    // Sizes and what is open stay; only positions go.
    change(Object.fromEntries(Object.entries(current.current).map(([key, item]) => {
      const { x, y, ...rest } = item;
      return [key, Object.keys(rest).length ? { ...rest, x: undefined, y: undefined } : null];
    })));
    if (graphRef.current) graphRef.current.reset();
    fitGraph(1);
  };
  const zoom = f => {
    if (sceneDef) return graphRef.current.zoom(f);
    const r = view.current.getBoundingClientRect();
    setCamera(c => zoomAt(c, f, r.width / 2, r.height / 2));
  };
  const bot = selected && workspace.bots.find(b => "bot:" + b.id === selected);
  const task = selected && tasks.find(t => "task:" + t.id === selected);
  const closedOwner = selected && selected.startsWith("closed:") && selected.slice(7);
  const openTaskChat = t => {
    const c = chats["chat:" + t.chat_id];
    const b = (c && c.board) || (t.project ? "project:" + t.project : null);
    if (b) act.openChat(b, t.chat_id, (c && c.title) || "", (c && c.cwd) || t.cwd);
  };

  return html`<div class="stage">
      <${sceneDef ? SceneView : GraphCanvas} key=${sceneDef ? "scene" : "canvas"} def=${sceneDef} view=${view} graphRef=${graphRef} workspaceId=${id}
        bots=${workspace.bots} projects=${projects} tasks=${tasks} closed=${closed} chats=${chats} blocks=${blocks}
        active=${home.active} flows=${home.flows} planRuns=${home.plan_runs || []} saved=${saved || {}} now=${now} selected=${selected}
        expandedChats=${expandedChats} expandedTasks=${expandedTasks} expandedBots=${expandedBots}
        expandedProjects=${expandedProjects} expandedWidgets=${expandedWidgets} expandedBlocks=${expandedBlocks} hiddenArtifacts=${hiddenArtifacts}
        approvalMode=${home.approval_mode || "ask"}
        again=${again} onChat=${openTaskChat} order=${order}
        planPopoverBot=${planPopoverBot} setPlanPopoverBot=${setPlanPopoverBot} spread=${spread}
        defaults=${home} catalog=${catalog} refreshModels=${refreshModels} ruleTypes=${ruleTypes}
        camera=${camera} setCamera=${setCamera} act=${act} />
      ${saved && !workspace.projects.length && !workspace.bots.length && html`<p class="welcome">Add a project to this workspace to start, and a bot to work on it.</p>`}
      <div class="tools" data-pick="canvas tools">
        <span class="group">
          <button type="button" class="tool-icon" aria-label="Zoom out" title="Zoom out" onClick=${() => zoom(1 / 1.25)}><${MinusIcon} /></button>
          ${!sceneDef && html`<button type="button" title="Back to 100%" onClick=${() => zoom(1 / camera.z)}>${Math.round(camera.z * 100)}%</button>`}
          <button type="button" class="tool-icon" aria-label="Zoom in" title="Zoom in" onClick=${() => zoom(1.25)}><${PlusIcon} /></button>
        </span>
        ${!sceneDef && html`<div class="spread-ctrl" title="Node spacing">
          <${SpreadIcon} />
          <input type="range" min="0.7" max="2" step="0.1" value=${spread}
            title="Node spacing" aria-label="Node spacing"
            onInput=${e => setSpread(parseFloat(e.currentTarget.value))} />
        </div>`}
        <button type="button" class="tool-icon" aria-label="See everything" title="See everything" onClick=${() => fitGraph(1)}><${FitViewIcon} /></button>
        <button type="button" class="tool-icon" aria-label="Tidy up" title="Tidy up — forget positions and arrange everything again" onClick=${tidy}><${GridIcon} /></button>
      </div>
      <${GraphOverlay} modal=${modal} workspace=${workspace} home=${home} tasks=${tasks} closed=${closed} now=${now} selected=${selected}
        catalog=${catalog} refreshModels=${refreshModels} chats=${chats} plans=${plans} docs=${docs}
        planRuns=${home.plan_runs || []} act=${act} onNavigate=${openModal} onClose=${() => setModal(null)} />
    </div>
    ${(explorer || bot || task || closedOwner) && html`<${AsideResizeHandle} onResize=${onAsideResize} onReset=${onAsideReset} />`}
    ${explorer && html`<${ExplorerPanel} scope=${explorer.scope} id=${explorer.id} cwd=${explorer.cwd || null}
      title=${explorer.title}
      onOpenPlan=${(slug, t) => act.openPlan(explorer.id, slug, t)}
      onOpenSketch=${(slug, t) => act.openSketch(explorer.id, slug, t)}
      onOpenWidget=${(slug, t) => act.openWidget(explorer.id, slug, t)}
      onOpenPdf=${file => act.openPdf(file.scope, file.id, file.cwd, file.path, file.title, null)}
      onOpenPlugin=${(type, slug) => act.openPlugin({ botId: explorer.id, type, slug })}
      onClose=${() => setExplorer(null)} />`}
    ${bot && html`<${BotPanel} key=${bot.id} bot=${bot} projects=${projects} defaults=${home} catalog=${catalog} refreshModels=${refreshModels} act=${act} onClose=${() => setSelected(null)} />`}
    ${task && html`<${TaskPanel} key=${task.id} task=${task} now=${now} act=${act} what=${again && again.id === task.id && again.what} onClose=${() => setSelected(null)}
      onChat=${openTaskChat} />`}
    ${closedOwner && html`<${ClosedPanel} key=${closedOwner} group=${closed.get(closedOwner)} now=${now}
      onOpen=${modal || isPhone() ? act.openTaskSide : act.showTask} onReopen=${act.reopenTask} onDelete=${act.removeTask}
      onDeleteAll=${act.removeClosed} onClose=${() => setSelected(null)} />`}`;
}

// Tasks that no conversation started and whose directory is in no workspace show in the first one.
function tasksOf(tasks, home, workspace) {
  const somewhere = new Set(home.workspaces.flatMap(w => w.projects));
  const projectForCwd = cwd => {
    if (!cwd) return 0;
    const p = home.projects.find(q => q.path === cwd || (q.worktrees || []).some(wt => wt.path === cwd));
    return p ? p.id : 0;
  };
  return tasks.flatMap(t => {
    const proj = t.project || (!t.chat_id && projectForCwd(t.cwd)) || 0;
    return t.chat_id || somewhere.has(proj) ? [proj !== t.project ? { ...t, project: proj } : t]
      : workspace.id === home.workspaces[0].id ? [{ ...t, project: 0 }] : [];
  });
}

function WorkspaceSwitcher({ workspaces, current, active, onSelect, onCreate }) {
  const [open, setOpen] = useState(false);
  const [creating, setCreating] = useState(false);
  const [name, setName] = useState("");
  const [busy, setBusy] = useState(false);
  const rootRef = useRef(), inputRef = useRef();
  usePopoverClose(open, v => { setOpen(v); if (!v) { setCreating(false); setName(""); } }, rootRef);
  useEffect(() => {
    if (creating) requestAnimationFrame(() => inputRef.current && inputRef.current.focus({ preventScroll: true }));
  }, [creating]);
  if (!current) return null;
  const curAct = summary(active.filter(a => a.workspace === current.id));
  const submit = async e => {
    e.preventDefault();
    const v = name.trim();
    if (!v || busy) return;
    setBusy(true);
    try {
      await onCreate(v);
      setOpen(false);
      setCreating(false);
      setName("");
    } finally {
      setBusy(false);
    }
  };
  return html`<div class="ws-switch" ref=${rootRef}>
    <button type="button" class=${"ws-btn" + (open ? " open" : "")} aria-haspopup="menu" aria-expanded=${open} data-pick="workspace switcher"
      title=${"Workspace: " + current.name} onClick=${() => setOpen(o => !o)}>
      <${Dot} activity=${curAct} />
      <span class="ws-btn-name">${current.name}</span>
      <${ChevronIcon} />
    </button>
    ${open && html`<div class="ws-menu" role="menu" aria-label="Workspaces">
      <div class="ws-menu-list">
        ${workspaces.map(w => {
          const wAct = summary(active.filter(a => a.workspace === w.id));
          const isCur = w.id === current.id;
          return html`<button key=${w.id} type="button" role="menuitemradio" aria-checked=${isCur}
            class=${"ws-menu-item" + (isCur ? " active" : "")}
            onClick=${() => { setOpen(false); if (!isCur) onSelect(w.id); }}>
            <${Dot} activity=${wAct} />
            <span class="ws-menu-name">${w.name}</span>
            <small class="ws-menu-meta">${w.bots.length}b · ${w.projects.length}p</small>
          </button>`;
        })}
      </div>
      <div class="ws-menu-foot">
        ${creating ? html`<form class="ws-menu-form" onSubmit=${submit}
            onKeyDown=${e => { if (e.key === "Escape") { e.stopPropagation(); setCreating(false); setName(""); } }}>
          <input ref=${inputRef} type="text" placeholder="Workspace name" value=${name}
            onInput=${e => setName(e.currentTarget.value)} />
          <button type="submit" disabled=${busy || !name.trim()}>${busy ? "..." : "Create"}</button>
        </form>` : html`<button type="button" class="ws-menu-add" onClick=${() => setCreating(true)}>+ New workspace</button>`}
      </div>
    </div>`}
  </div>`;
}

// On a phone the header has no room for a button for each panel.
function MoreMenu({ panel, onPick }) {
  const [open, setOpen] = useState(false);
  const rootRef = useRef();
  usePopoverClose(open, setOpen, rootRef);
  const rows = [
    ["usage", "Usage & Quotas", UsageIcon],
    ["skills", "Skills & Tools", SkillsIcon],
    !REMOTE && ["phone", "Phone access", PhoneIcon],
    ["settings", "Settings", SettingsIcon],
  ].filter(Boolean);
  return html`<div class="header-menu narrow-only" ref=${rootRef}>
    <button type="button" class=${"usage-btn narrow-only" + (open ? " active" : "")} aria-haspopup="menu" aria-expanded=${open}
      aria-label="More" title="More" onClick=${() => setOpen(o => !o)}><${Svg} name="more" size=${16} /></button>
    ${open && html`<div class="ws-menu header-menu-pop" role="menu" aria-label="More">
      <div class="ws-menu-list">
        ${rows.map(([key, label, RowIcon]) => html`<button key=${key} type="button" role="menuitem"
          class=${"ws-menu-item" + (panel === key ? " active" : "")}
          onClick=${() => { setOpen(false); onPick(key); }}><${RowIcon} /><span class="ws-menu-name">${label}</span></button>`)}
      </div>
    </div>`}
  </div>`;
}

function App() {
  const watched = useRef(""); // the tasks open on the page: the server neither closes them nor leaves them out
  const statePath = () => "/api/state" + (watched.current && "?open=" + watched.current);
  const [{ tasks, now, closed = [], run, ui_rev: uiRev }, offline, setState, pollState] = usePoll(statePath, 1500, { tasks: [], now: 0 });
  const firstRun = useRef();
  firstRun.current = firstRun.current || run;
  const firstUiRev = useRef();
  if (firstUiRev.current == null) firstUiRev.current = uiRev;
  const watch = ids => {
    if (watched.current === ids) return;
    watched.current = ids;
    pollState();
  };
  const [asking, setAsking] = useState(null);
  const choose = q => new Promise(resolve => setAsking({ ...q, done: id => { setAsking(null); resolve(id); } }));
  const [home, , setHome] = usePoll("/api/home", 2000, { workspaces: [], projects: [], active: [], flows: [] });
  const [ruleTypes, setRuleTypes] = useState([]);
  const { scene } = useTheme();
  useEffect(() => { api("/api/home").then(setHome).catch(() => {}); }, [scene]); // the looks of the bots depend on it
  useEffect(() => { api("/api/rule-types").then(r => setRuleTypes(r.types || []), () => {}); }, []); // an extension type per rule of an approved plugin
  // The approved plugins home reports decide who contributes rule types: refetch them only when the set
  // changed, not on every two-second poll. A revoke in another tab lands here on the next poll; a change on
  // disk does not, because home reads the approved cache, which only a scan (Settings -> Plugins, a package
  // tool call, a rule check or the window's Reload) moves, not a file watcher.
  const pluginSig = (home.plugins || []).map(p => p.id + ":" + (p.checksum || "")).join(",");
  const pluginSigRef = useRef(undefined);
  useEffect(() => {
    if (pluginSigRef.current === undefined) { pluginSigRef.current = pluginSig; return; }
    if (pluginSigRef.current === pluginSig) return;
    pluginSigRef.current = pluginSig;
    // The groups the composer offers changed with the plugins: drop the cached tool list too.
    forgetToolCosts();
    api("/api/rule-types").then(r => setRuleTypes(r.types || []), () => {});
  }, [pluginSig]);
  const [catalog, setCatalog] = useState({ models: [], providers: [], agents: [], loading: false });
  const [problem, setProblem] = useState("");
  const [chosen, setChosen] = useState(+localStorage.getItem("workspace"));
  const [mode, setMode] = useState(() => {
    const last = localStorage.getItem("teia view") ?? localStorage.getItem("mico view") ?? (isNarrow() ? "chat" : "canvas");
    return last === "chat" ? "chat" : "canvas";
  });
  const [paletteOpen, setPaletteOpen] = useState(false);
  const [focusByWs, setFocusByWs] = useState({});
  const [request, setRequest] = useState(null);
  const [open, setOpen] = useState(new Set()); // windows of the workspace on screen
  const [chatListVersion, setChatListVersion] = useState(0);
  const [listOpen, setListOpen] = useState(true); // the sidebar where it covers the conversation: small screens
  const [sidePanel, setSidePanel] = useState(null); // null | "usage" | "skills" | "phone" | "settings"
  useBack(!!sidePanel, () => setSidePanel(null));
  useBack(paletteOpen, () => setPaletteOpen(false));
  useBack(mode === "chat" && listOpen && isNarrow(), () => setListOpen(false)); // only there it covers the conversation
  const [asideWidth, setAsideWidth] = useState(() => {
    try {
      const v = parseInt(localStorage.getItem("teia.asideWidth"), 10);
      return Number.isFinite(v) && v >= 280 ? v : null;
    } catch { return null; }
  });
  const resetAsideWidth = () => {
    setAsideWidth(null);
    try { localStorage.removeItem("teia.asideWidth"); } catch {}
  };
  const [sideWidth, setSideWidth] = useState(() => {
    try {
      const v = parseInt(localStorage.getItem("teia.sideWidth"), 10);
      return Number.isFinite(v) && v >= 200 ? v : null;
    } catch { return null; }
  });
  const resetSideWidth = () => {
    setSideWidth(null);
    try { localStorage.removeItem("teia.sideWidth"); } catch {}
  };
  const modelsTimer = useRef();
  const workspace = home.workspaces.find(w => w.id === chosen) || home.workspaces[0];
  const focusChat = workspace ? focusByWs[workspace.id] || null : null;
  useBack(mode === "chat" && !!workspace && !!focusChat && isPhone(), () => setFocusChat(workspace.id, null));

  // On a small screen, what lies over a conversation goes away when one is asked for.
  const uncover = () => {
    if (isPhone()) setSidePanel(null);
    if (isNarrow()) setListOpen(false);
  };
  useEffect(() => { if (sidePanel && isNarrow()) setListOpen(false); }, [sidePanel]);

  const setFocusChat = (wsId, chatObj, onlyIfEmpty = false) => {
    if (chatObj && !onlyIfEmpty) uncover();
    setFocusByWs(prev => {
      if (onlyIfEmpty && prev[wsId]) return prev;
      if (chatObj === null) {
        if (!prev[wsId]) return prev;
        const next = { ...prev };
        delete next[wsId];
        return next;
      }
      const cur = prev[wsId];
      if (cur && cur.key === chatObj.key && cur.id === chatObj.id && cur.board === chatObj.board
          && cur.title === chatObj.title && cur.cwd === chatObj.cwd) return prev;
      return { ...prev, [wsId]: chatObj };
    });
  };
  const clearFocusedChat = chatId => {
    setFocusByWs(prev => {
      let changed = false;
      const next = {};
      for (const [wsId, fc] of Object.entries(prev)) {
        if (fc && (fc.id === chatId || fc.key === "chat:" + chatId)) {
          changed = true;
        } else {
          next[wsId] = fc;
        }
      }
      return changed ? next : prev;
    });
  };
  const updateChatTitle = (chatId, title) => {
    setFocusByWs(prev => {
      let changed = false;
      const next = {};
      for (const [wsId, fc] of Object.entries(prev)) {
        if (fc && fc.id === chatId && fc.title !== title) {
          next[wsId] = { ...fc, title };
          changed = true;
        } else {
          next[wsId] = fc;
        }
      }
      return changed ? next : prev;
    });
  };

  const loadModels = (refresh = false) => {
    clearTimeout(modelsTimer.current);
    api(refresh ? "/api/models?refresh=1" : "/api/models").then(r => {
      setCatalog({ models: r.models || [], providers: r.providers || [], agents: r.agents || [], efforts: r.efforts || null, default: r.default || "", loading: !!r.loading });
      if (r.loading) modelsTimer.current = setTimeout(() => loadModels(false), 700);
    }, () => {});
  };
  useEffect(() => {
    loadModels(false);
    return () => clearTimeout(modelsTimer.current);
  }, []);
  useEffect(() => {
    const onKey = e => {
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        setPaletteOpen(v => !v);
      } else if (e.key === "Escape" && paletteOpen) {
        e.preventDefault();
        setPaletteOpen(false);
      }
    };
    addEventListener("keydown", onKey);
    return () => removeEventListener("keydown", onKey);
  }, [paletteOpen]);

  const switchMode = next => {
    if (next === mode) return;
    localStorage.setItem("teia view", next);
    if (next === "canvas" && workspace && focusChat && focusChat.id) {
      setRequest({ workspace: workspace.id, board: focusChat.board, chat: focusChat.id, title: focusChat.title, cwd: focusChat.cwd, behind: isNarrow() });
    }
    setMode(next);
  };

  const reloadAll = async () => {
    const [h, s, r] = await Promise.all([api("/api/home"), api(statePath()), api("/api/rule-types")]);
    setHome(h);
    setState(s);
    setRuleTypes(r.types || []);
  };
  const onChatRemoved = async chatId => {
    clearFocusedChat(chatId);
    setChatListVersion(v => v + 1);
    await reloadAll();
  };

  const act = {
    problem: setProblem,
    reload: reloadAll,
    ask: async (path, body) => {
      try {
        await api(path, body);
        setProblem("");
        await act.reload();
        return true;
      } catch (e) {
        if (e.status === 409) await act.reload().catch(() => {}); // the page showed something that is over
        setProblem(e.message);
        return false;
      }
    },
    answerTask: (task, body) => act.ask(`/api/tasks/${task}/answer`, body),
    answerFlow: (run, body) => act.ask(`/api/workflows/runs/${run}/answer`, body),
    answerChat: (chat, body) => act.ask(`/api/chats/${chat}/approve`, body),
    closeTasks: async ids => {
      try {
        for (const task of ids) await api(`/api/tasks/${task}/close`, {});
        setProblem("");
      } catch (e) {
        setProblem(e.message);
      }
      await act.reload();
    },
    removeChat: async chatId => {
      if (!chatId) return false;
      const gone = closed.find(c => c.chat_id === chatId);
      const workers = await askDeleting(choose, tasks.filter(t => t.chat_id === chatId), gone ? gone.n : 0);
      if (!workers) return false;
      try {
        await api(`/api/chats/${chatId}/remove`, { workers });
        setProblem("");
        await onChatRemoved(chatId);
        return true;
      } catch (e) {
        setProblem(e.message);
        return false;
      }
    },
    go: async (id, what) => {
      if (what && what.assistant) return openAssistant(what.assistant);
      localStorage.setItem("workspace", id);
      setChosen(id);
      if (what) uncover();
      if (mode === "chat" && what) {
        if (what.canvas || what.plan || what.newPlan || what.sketch || what.widget || what.plugin || what.block) {
          localStorage.setItem("teia view", "canvas");
          setMode("canvas");
          setRequest({ ...what, workspace: id });
          return;
        }
        if (what.chat) {
          setFocusChat(id, { key: "chat:" + what.chat, id: what.chat, board: what.board, title: what.title || "", cwd: what.cwd });
          setRequest(what.details || what.task || isPhone() ? { ...what, workspace: id } : null);
          return;
        }
        if (what.create) {
          const chatId = await newChatRow(id, what.board, what.cwd, setProblem);
          if (chatId) setFocusChat(id, { key: "chat:" + chatId, id: chatId, board: what.board, title: "", cwd: what.cwd });
          setRequest(what.details || isPhone() ? { ...what, workspace: id } : null);
          return;
        }
      }
      setRequest(what ? { ...what, workspace: id } : null);
    },
  };
  useEffect(() => { // the project asked for by `teia open`
    const project = +sessionStorage.getItem("project");
    if (!workspace || !project) return;
    sessionStorage.removeItem("project");
    const holds = w => w.projects.includes(project);
    const found = holds(workspace) ? workspace : home.workspaces.find(holds);
    if (found) act.go(found.id, { board: "project:" + project });
  }, [!!workspace]);

  const hidden = useHiddenInbox(), [showInbox, setShowInbox] = useState(0);
  const newer = hidden && hidden.now > now; // until the page is seen and asks again
  const inbox = inboxOf(newer ? { ...home, active: hidden.active, flows: hidden.flows } : home, newer ? hidden.tasks : tasks, workspace);
  useNotifications([...inbox.asks, ...inbox.broken], home.workspaces.length > 0 ? now : 0, go => {
    if (go.workspace || go.what?.assistant) act.go(go.workspace, go.what);
    else setShowInbox(n => n + 1);
  });

  // The list leaves the screen when something was chosen in it.
  const listAct = { ...act, go: (wsId, what) => { if (what) setListOpen(false); act.go(wsId, what); } };

  return html`
    <header>
      ${mode === "chat" && html`<button type="button" class="usage-btn list-btn" aria-label="Conversations" title="Conversations"
        aria-expanded=${listOpen} onClick=${() => setListOpen(v => !v)}><${Svg} name="menu" size=${16} /></button>`}
      <span class="brand"><${Svg} name="app" size=${18} /><strong>teia</strong></span>
      <${WorkspaceSwitcher} workspaces=${home.workspaces} current=${workspace} active=${home.active}
        onSelect=${wsId => act.go(wsId)}
        onCreate=${async name => {
          const r = await api("/api/workspaces", { name });
          await act.reload();
          act.go(r.id);
        }} />
      <div class="mode-switch" role="group" aria-label="View mode" data-pick="view mode">
        <button type="button" class=${mode === "chat" ? "active" : ""} aria-pressed=${mode === "chat"}
          title="Chat focus mode" onClick=${() => switchMode("chat")}>
          <${ChatModeIcon} /><span>Chat</span>
        </button>
        <button type="button" class=${mode === "canvas" ? "active" : ""} aria-pressed=${mode === "canvas"}
          title="Canvas mode" onClick=${() => switchMode("canvas")}>
          <${CanvasModeIcon} /><span>Canvas</span>
        </button>
      </div>
      ${(offline || problem) && html`<span class="problem">${offline || problem}</span>`}
      ${run !== firstRun.current && html`<button type="button" class="explorer-btn primary" title="teia started again, maybe in another version. Text you have not sent is lost."
        onClick=${() => location.reload()}>Reload the page</button>`}
      ${uiRev != null && uiRev !== firstUiRev.current && !location.pathname.startsWith("/safe/") && html`<button type="button" class="explorer-btn primary" title="The interface changed under <config dir>/runtime/teia/ui/. Reload to use it."
        onClick=${() => location.reload()}>Reload the page</button>`}
      <button type="button" class="cmd-btn" aria-label="Command palette" title="Command palette (Ctrl+K)"
        onClick=${() => setPaletteOpen(true)}>
        <${SearchIcon} />
        <kbd>${isMac ? "⌘K" : "Ctrl+K"}</kbd>
      </button>
      <${Inbox} ...${inbox} now=${now} show=${showInbox} act=${act} onGo=${act.go} onClose=${act.closeTasks}
        catalog=${catalog} refreshModels=${() => loadModels(true)} />
      <button type="button" class=${"usage-btn wide-only" + (sidePanel === "skills" ? " active" : "")}
        aria-label="Skills & Tools" title="Skills & Tools"
        onClick=${() => setSidePanel(v => v === "skills" ? null : "skills")}><${SkillsIcon} /></button>
      <button type="button" class=${"usage-btn wide-only" + (sidePanel === "usage" ? " active" : "")}
        aria-label="Usage & Quotas" title="Usage & Quotas"
        onClick=${() => setSidePanel(v => v === "usage" ? null : "usage")}><${UsageIcon} /></button>
      ${!REMOTE && html`<button type="button" class=${"usage-btn wide-only" + (sidePanel === "phone" ? " active" : "")}
        aria-label="Phone access" title="Phone access"
        onClick=${() => setSidePanel(v => v === "phone" ? null : "phone")}><${PhoneIcon} /></button>`}
      <button type="button" class=${"usage-btn wide-only" + (sidePanel === "settings" ? " active" : "")}
        aria-label="Settings" title="Settings"
        onClick=${() => setSidePanel(v => v === "settings" ? null : "settings")}><${SettingsIcon} /></button>
      <${MoreMenu} panel=${sidePanel} onPick=${key => setSidePanel(v => v === key ? null : key)} />
    </header>
    <main style=${asideWidth || sideWidth ? {
      ...(asideWidth ? { "--aside-w": asideWidth + "px" } : null),
      ...(sideWidth ? { "--side-w": sideWidth + "px" } : null),
    } : undefined}>
      ${workspace && mode === "chat" && html`
        ${listOpen && html`<div class="side-shade" onClick=${() => setListOpen(false)} />`}
        <${Sidebar} home=${home} current=${workspace.id} act=${listAct} open=${listOpen} fullMobile=${!focusChat} isOpen=${id => focusChat?.id === id} chatListVersion=${chatListVersion} />
        <${SidebarResizeHandle} onResize=${setSideWidth} onReset=${resetSideWidth} />
        <${FocusView} key=${workspace.id} workspace=${workspace} home=${home} tasks=${tasksOf(tasks, home, workspace)}
          closed=${closedByOwner(tasksOf(closed, home, workspace))} onWatch=${watch} now=${now}
          catalog=${catalog} refreshModels=${() => loadModels(true)}
          activeChat=${focusChat}
          request=${request && request.workspace === workspace.id ? request : null} onDone=${() => setRequest(null)}
          onFocusChat=${chatObj => setFocusChat(workspace.id, chatObj)}
          onBack=${() => setFocusChat(workspace.id, null)}
          onNewChat=${async (board, cwd) => {
            const chatId = await newChatRow(workspace.id, board, cwd, setProblem);
            if (chatId) setFocusChat(workspace.id, { key: "chat:" + chatId, id: chatId, board, title: "", cwd });
          }}
          onCreated=${(key, chatId) => {
            setFocusByWs(prev => {
              const cur = prev[workspace.id];
              if (!cur || cur.key !== key) return prev;
              const nextKey = "chat:" + chatId;
              if (nextKey === cur.key) return prev; // the row was there from the start
              return { ...prev, [workspace.id]: { ...cur, key: nextKey, id: chatId, title: "" } };
            });
            act.reload();
          }}
          onTitle=${updateChatTitle}
          onRemoveChat=${act.removeChat}
          ask=${act.ask} reload=${act.reload} onProblem=${setProblem} />`}
      ${workspace && mode === "canvas" && html`
        <${Workspace} key=${workspace.id} workspace=${workspace} home=${home} tasks=${tasksOf(tasks, home, workspace)}
          closed=${closedByOwner(tasksOf(closed, home, workspace))} onWatch=${watch} now=${now}
          catalog=${catalog} refreshModels=${() => loadModels(true)} ruleTypes=${ruleTypes}
          request=${request && request.workspace === workspace.id ? request : null} onDone=${() => setRequest(null)}
          onOpen=${setOpen} onFocusChat=${setFocusChat} onChatTitle=${updateChatTitle} onRemoveChat=${act.removeChat} choose=${choose}
          ask=${act.ask} reload=${act.reload} onProblem=${setProblem}
          onAsideResize=${setAsideWidth} onAsideReset=${resetAsideWidth} />`}
      ${sidePanel && html`<${AsideResizeHandle} onResize=${setAsideWidth} onReset=${resetAsideWidth} />`}
      ${sidePanel === "usage" && html`<${UsagePanel} onClose=${() => setSidePanel(null)} />`}
      ${sidePanel === "skills" && html`<${SkillsPanel} onClose=${() => setSidePanel(null)} />`}
      ${sidePanel === "phone" && html`<${PhonePanel} onClose=${() => setSidePanel(null)} />`}
      ${sidePanel === "settings" && html`<${SettingsPanel} onClose=${() => setSidePanel(null)} onSaved=${() => { invalidateVoiceStatus(); reloadAll(); }} />`}
    </main>
    <${Palette} open=${paletteOpen} onClose=${() => setPaletteOpen(false)} home=${home} workspace=${workspace} mode=${mode} act=${act}
      onSwitchMode=${switchMode}
      onSelectChat=${c => workspace && act.go(workspace.id, c)}
      onNewChat=${(board, cwd) => workspace && act.go(workspace.id, { board, create: true, cwd })}
      onSelectBoard=${(board, extra) => workspace && act.go(workspace.id, { board, ...extra })}
      onSelectWorkspace=${wsId => act.go(wsId)}
      onOpenPlan=${(botId, slug, title) => workspace && act.go(workspace.id, { board: "bot:" + botId, plan: { bot: botId, slug, title } })}
      onNewPlan=${botId => workspace && act.go(workspace.id, { board: "bot:" + botId, newPlan: true })}
      onOpenSketch=${(botId, slug, title) => workspace && act.go(workspace.id, { board: "bot:" + botId, sketch: { bot: botId, slug, title } })}
      onOpenWidget=${(botId, slug, title) => workspace && act.go(workspace.id, { board: "bot:" + botId, widget: { bot: botId, slug, title } })}
      onOpenPlugin=${(botId, type, slug, title) => workspace && act.go(workspace.id, { board: "bot:" + botId, plugin: { bot: botId, type, slug, title } })}
      onOpenUsage=${() => setSidePanel("usage")}
      onOpenSkills=${() => setSidePanel("skills")}
      onOpenSettings=${() => setSidePanel("settings")}
      onCanvasAction=${action => workspace && setRequest({ workspace: workspace.id, action })} />
    ${asking && html`<${Choice} ask=${asking} />`}
    <${ContextMenuHost} />
    <${TeiaBot} home=${home} catalog=${catalog} refreshModels=${() => loadModels(true)}
      onTask=${task => workspace && act.go(workspace.id, { task })} />
    <datalist id="models">${catalog.models.map(m => html`<option key=${m} value=${m} />`)}</datalist>`;
}

fitKeyboard();
await pair();
await loadTheme(); // the icons are part of the first drawing
render(html`<${App} />`, document.body);
