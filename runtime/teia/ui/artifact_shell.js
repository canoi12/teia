// What every canvas artifact window shares: the side-chat state kept in localStorage and the
// tab strip plus body it draws. A window keeps only what its own artifact is.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { CloseIcon } from "./botdoc.js";

export const DEFAULT_TABS = () => [{ tabId: "t1", chatId: null, title: "Chat 1" }];

// The keys already in people's browsers: "teia widget chat:<botId>:<slug>" and its sketch twin.
export function chatStateKey(kind, botId, slug) {
  return kind && botId && slug ? `teia ${kind} chat:${botId}:${slug}` : "";
}

export function maxTabSeq(tabs) {
  let max = 1;
  for (const t of tabs) {
    const m = typeof t.tabId === "string" && t.tabId.match(/^t(\d+)$/);
    if (m) max = Math.max(max, Number(m[1]));
  }
  return max;
}

export function loadChatState(kind, botId, slug) {
  const key = chatStateKey(kind, botId, slug);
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
      ? parsed.activeTabId : tabs[0].tabId;
    return { key, open: Boolean(parsed.open), activeTabId, tabs, nextSeq: maxTabSeq(tabs) };
  } catch {
    return fallback;
  }
}

// Which tab takes over when `tabId` leaves: the neighbour, or the active one unchanged. The last
// tab is never taken (its id is returned).
export function nextTab(state, tabId = state.activeTabId) {
  if (state.tabs.length <= 1 || tabId !== state.activeTabId) return state.activeTabId;
  const idx = state.tabs.findIndex(t => t.tabId === tabId);
  const remaining = state.tabs.filter(t => t.tabId !== tabId);
  const fallback = remaining[Math.min(idx, remaining.length - 1)];
  return fallback ? fallback.tabId : state.activeTabId;
}

// The state after `tabId` closes, or the very same state when it is the last tab.
export function closeTab(state, tabId) {
  if (state.tabs.length <= 1 || !state.tabs.some(t => t.tabId === tabId)) return state;
  return { ...state, tabs: state.tabs.filter(t => t.tabId !== tabId), activeTabId: nextTab(state, tabId) };
}

// The side-chat of one artifact: `chat` is loadChatState's shape, persisted under the same key.
export function useArtifactChat({ kind, botId, slug }) {
  const [chat, setChat] = useState(() => loadChatState(kind, botId, slug));
  const seq = useRef(chat.nextSeq);

  useEffect(() => {
    const key = chatStateKey(kind, botId, slug);
    if (chat.key !== key) {
      const restored = loadChatState(kind, botId, slug);
      seq.current = restored.nextSeq;
      setChat(restored);
    }
  }, [kind, botId, slug]);

  useEffect(() => {
    const key = chatStateKey(kind, botId, slug);
    if (!key || chat.key !== key) return;
    try {
      localStorage.setItem(key, JSON.stringify({
        open: Boolean(chat.open),
        activeTabId: chat.activeTabId,
        tabs: chat.tabs.map(t => ({ tabId: t.tabId, chatId: t.chatId ?? null, title: t.title })),
      }));
    } catch {}
  }, [kind, botId, slug, chat]);

  const addTab = () => {
    const n = ++seq.current;
    const tabId = "t" + n;
    setChat(prev => ({
      ...prev,
      tabs: [...prev.tabs, { tabId, chatId: null, title: "Chat " + n }],
      activeTabId: tabId,
    }));
  };

  const closeTabTab = (e, tabId) => {
    e.stopPropagation();
    setChat(prev => closeTab(prev, tabId));
  };

  const activeTab = chat.tabs.find(t => t.tabId === chat.activeTabId) || chat.tabs[0];
  return {
    chat, setChat, tabs: chat.tabs, activeTab, chatOpen: chat.open,
    addTab, closeTab: closeTabTab,
    selectTab: tabId => setChat(prev => ({ ...prev, activeTabId: tabId })),
    toggleChat: () => setChat(prev => ({ ...prev, open: !prev.open })),
    closeChat: () => setChat(prev => ({ ...prev, open: false })),
    seq,
  };
}

// The tab strip and the body every artifact window shows. `prefix` is "widget" or "sketch": every
// class keeps its name. `onCloseChat` renders the close button only where the window passes it.
export function ArtifactChatPane({ prefix, label, tabs, activeTab, onSelect, onAdd, onCloseTab, onCloseChat, children }) {
  return html`<div class=${prefix + "-chat-tabs"} role="tablist" aria-label=${label + " chat tabs"}>
    ${tabs.map(tab => {
      const active = tab.tabId === activeTab.tabId;
      return html`<div key=${tab.tabId} role="tab" aria-selected=${active} tabindex="0"
        class=${prefix + "-chat-tab" + (active ? " active" : "")}
        onClick=${() => onSelect(tab.tabId)}
        onKeyDown=${e => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); onSelect(tab.tabId); } }}>
        <span class=${prefix + "-chat-tab-title"} title=${tab.title}>${tab.title}</span>
        ${tabs.length > 1 && html`<button type="button" class=${prefix + "-chat-tab-close"}
          aria-label=${"Close " + tab.title} title="Close tab"
          onClick=${e => onCloseTab(e, tab.tabId)}>×</button>`}
      </div>`;
    })}
    <button type="button" class=${prefix + "-chat-tab-add"} aria-label="New chat tab" title="New chat tab"
      onClick=${onAdd}>+</button>
    ${onCloseChat && html`<button type="button" class=${"icon head-btn " + prefix + "-chat-close"} aria-label="Close chat" title="Close chat"
      onClick=${onCloseChat}><${CloseIcon} /></button>`}
  </div>
  <div class=${prefix + "-chat-body"}>${children}</div>`;
}
