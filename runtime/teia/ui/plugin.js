// The window of a plugin: its view, sandboxed, over one JSON document of the bot
// (@me/docs/plugins/<type>/<slug>.json), with the side chat of the other artifacts.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { CloseIcon } from "./botdoc.js";
import { Chat } from "./chat.js";
import { drag } from "./drag.js";
import { useArtifactChat, ArtifactChatPane } from "./artifact_shell.js";
import { WidgetIcon, ReloadIcon, INNER_CSP, FRAME_SCROLLBAR, safeJson } from "./widget.js";

const MAX_DOC_BYTES = 64 * 1024;
const MAX_STATE_BYTES = 32 * 1024;
const MAX_BRIDGE_TEXT = 16000;
const POLL_MS = 2500;
const stateKey = (botId, type, slug) => `teia plugin state:${botId}:${type}:${slug}`;

const ChatIcon = () => html`<${Svg} name="ask" size=${13} />`;

function loadState(key) {
  try {
    const raw = localStorage.getItem(key);
    return raw ? JSON.parse(raw) : null;
  } catch {
    return null;
  }
}

// An empty document is {}. Throws what is wrong with any other.
function parseDoc(text) {
  if (!text.trim()) return {};
  if (new Blob([text]).size > MAX_DOC_BYTES) throw new Error("it is larger than 64 KB");
  return JSON.parse(text);
}

function wrapPluginHtml(rawHtml, plugin, data, state, permissions) {
  const meta = `<meta http-equiv="Content-Security-Policy" content="${INNER_CSP}" />`;
  // Only a plugin granted `chat.ask` gets the side-chat functions; the view of any other has no way to
  // ask or act through the bridge, and the message handler below ignores those messages too.
  const canAsk = Array.isArray(permissions) && permissions.includes("chat.ask");
  const askApi = canAsk
    ? `,ask:function(t){post({type:"teia:plugin:ask",text:String(t==null?"":t)})},action:function(n,p){post({type:"teia:plugin:action",name:String(n==null?"":n),payload:cl(p)})}`
    : "";
  const bridge = `<script>(function(){var A=${safeJson(plugin)};var D=${safeJson(data)};var S=${safeJson(state)};var pending={};var listeners=[];var seq=0;function cl(v){try{return v==null?null:JSON.parse(JSON.stringify(v))}catch(e){return null}}function post(m){try{window.parent.postMessage(m,"*");return true}catch(e){return false}}window.addEventListener("message",function(e){var m=e.data;if(e.source!==window.parent||!m||typeof m!=="object")return;if(m.type==="teia:plugin:saved"){var p=pending[m.id];if(!p)return;delete pending[m.id];if(m.result&&m.result.ok)D=p.next;p.resolve(m.result)}else if(m.type==="teia:plugin:data"){D=m.data;listeners.forEach(function(fn){try{fn(cl(D))}catch(err){console.error(err)}})}});window.teia={plugin:A,data:function(){return cl(D)},onData:function(fn){if(typeof fn==="function")listeners.push(fn)},saveData:function(next){return new Promise(function(resolve){var text;try{text=JSON.stringify(next)}catch(e){}if(typeof text!=="string"){resolve({ok:false,error:"the data is not JSON"});return}var id="s"+(++seq)+"_"+Date.now();pending[id]={resolve:resolve,next:JSON.parse(text)};if(!post({type:"teia:plugin:save",id:id,text:text})){delete pending[id];resolve({ok:false,error:"cannot reach the window"})}})},getState:function(){return cl(S)},saveState:function(d){S=cl(d);post({type:"teia:plugin:state",state:S});return cl(S)}${askApi}}})();<\/script>`;
  const inject = meta + FRAME_SCROLLBAR + bridge;
  const src = String(rawHtml || "");
  if (/<head\b[^>]*>/i.test(src)) return src.replace(/<head\b[^>]*>/i, m => m + inject);
  if (/<html\b[^>]*>/i.test(src)) return src.replace(/<html\b[^>]*>/i, m => m + `<head>${inject}</head>`);
  return `<!DOCTYPE html><html><head><meta charset="utf-8" />${inject}</head><body>${src}</body></html>`;
}

export function PluginWindow({
  botId, type, slug, workspaceId, botModel, defaults, catalog, refreshModels, onBack, onClose, act,
}) {
  const path = `docs/plugins/${type}/${slug}.json`;
  const [view, setView] = useState(null); // { title, html }
  const [docReady, setDocReady] = useState(false); // the document was read and parsed at least once
  const [docProblem, setDocProblem] = useState("");
  const [problem, setProblem] = useState("");
  const [frameUrl, setFrameUrl] = useState("");
  const [toast, setToast] = useState("");
  const [reloadSeq, setReloadSeq] = useState(0);
  const [chatPollSeq, setChatPollSeq] = useState(0);
  const { chat, setChat, tabs, activeTab, chatOpen, addTab, closeTab, selectTab, toggleChat, closeChat, seq } =
    useArtifactChat({ kind: "plugin:" + type, botId, slug });
  const [chatWidth, setChatWidth] = useState(() => {
    try {
      const v = parseInt(localStorage.getItem("teia.widgetChatWidth"), 10);
      return Number.isFinite(v) && v >= 280 ? v : null;
    } catch { return null; }
  });
  const title = (view && view.title) || type;

  const iframeRef = useRef();
  const windowRef = useRef();
  const sideChatRef = useRef();
  const mountedRef = useRef(true);
  const genRef = useRef(0); // of the framed document
  const dataRef = useRef({});
  const textRef = useRef(null); // the document as last read from or written to disk
  const framedRef = useRef(null); // the text the framed document was made with
  const badRef = useRef(false); // what is on disk is not a document: nothing may replace it
  const savingRef = useRef(0);
  const saveSeqRef = useRef(0);
  const saveChainRef = useRef(Promise.resolve());
  const toastTimerRef = useRef(0);
  const chatRef = useRef(chat);
  chatRef.current = chat;
  const pendingAskRef = useRef(new Set());
  const canAskRef = useRef(false); // the plugin may use teia.ask / teia.action through the bridge
  const dispatchRef = useRef();
  // Set every render: the handler below reads the ref, so it never acts on an ask/action the plugin was
  // not granted, even though its listener is registered once.
  canAskRef.current = !!(view && Array.isArray(view.permissions) && view.permissions.includes("chat.ask"));

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      clearTimeout(toastTimerRef.current);
    };
  }, []);

  const post = message => {
    if (iframeRef.current && iframeRef.current.contentWindow) iframeRef.current.contentWindow.postMessage(message, "*");
  };

  const readDoc = async () => {
    // Through the files API, not the 500-file listing: a big bot must not hide this document.
    let r;
    try {
      r = await api(`/api/fs/read?scope=bot&id=${botId}&path=${encodeURIComponent(path)}`);
    } catch (err) {
      if (err.status === 404) return ""; // genuinely missing: an empty document, as before
      throw new Error(`Cannot read @me/${path}: ${err.message}`);
    }
    if (typeof r.text === "string") return r.text;
    if (r.too_large) throw new Error(`Cannot read @me/${path}: it is larger than 256 KB`);
    if (r.binary) throw new Error(`Cannot read @me/${path}: it is not text`);
    throw new Error(`Cannot read @me/${path}: the server gave no text`);
  };

  // Takes what is on disk. False when it is not a document.
  const applyDoc = text => {
    textRef.current = text;
    try {
      dataRef.current = parseDoc(text);
    } catch (err) {
      badRef.current = true;
      setDocReady(false);
      setDocProblem(`Cannot read @me/${path}: ${err.message}`);
      return false;
    }
    badRef.current = false;
    setDocProblem("");
    setDocReady(true);
    return true;
  };

  useEffect(() => {
    let cancelled = false;
    setProblem("");
    (async () => {
      try {
        const v = await api(`/api/plugins/${type}/view`);
        await saveChainRef.current;
        const text = await readDoc();
        if (cancelled) return;
        applyDoc(text);
        setView(v);
      } catch (err) {
        if (cancelled) return;
        setView(null);
        setFrameUrl("");
        setProblem(err.message);
      }
    })();
    return () => { cancelled = true; };
  }, [botId, type, slug, reloadSeq]);

  useEffect(() => {
    if (!view || !docReady) return;
    genRef.current += 1;
    framedRef.current = textRef.current;
    const wrapped = wrapPluginHtml(view.html, { type, slug, title }, dataRef.current, loadState(stateKey(botId, type, slug)), view.permissions);
    let cancelled = false;
    api("/api/widget-frames", { html: wrapped }).then(
      r => { if (!cancelled) setFrameUrl(r.url || ""); },
      err => {
        if (cancelled) return;
        setFrameUrl("");
        setProblem(/too long|too large/.test(err.message)
          ? "The view of this plugin and its document are too large to show (about 160 KB together)."
          : err.message);
      }
    );
    return () => { cancelled = true; };
  }, [view, docReady]);

  // The bot writes the document from the side chat or elsewhere: the plugin is told.
  useEffect(() => {
    if (!view) return;
    let cancelled = false, timer;
    const poll = async () => {
      if (!savingRef.current) {
        const before = saveSeqRef.current;
        try {
          const text = await readDoc();
          // A save made meanwhile is newer than what was read.
          if (!cancelled && !savingRef.current && before === saveSeqRef.current && text !== textRef.current) {
            if (applyDoc(text)) post({ type: "teia:plugin:data", data: dataRef.current });
          }
        } catch {}
      }
      if (!cancelled) timer = setTimeout(poll, POLL_MS);
    };
    timer = setTimeout(poll, POLL_MS);
    return () => { cancelled = true; clearTimeout(timer); };
  }, [view]);

  // The document may have changed while the frame was loading.
  const onFrameLoad = () => {
    if (textRef.current !== framedRef.current && !badRef.current) post({ type: "teia:plugin:data", data: dataRef.current });
  };

  const showToast = msg => {
    clearTimeout(toastTimerRef.current);
    setToast(msg);
    toastTimerRef.current = setTimeout(() => setToast(""), 3200);
  };

  const saveDoc = (id, text) => {
    const gen = genRef.current;
    const reply = result => {
      if (mountedRef.current && genRef.current === gen) post({ type: "teia:plugin:saved", id, result });
    };
    if (typeof text !== "string") return reply({ ok: false, error: "the data is not JSON" });
    if (new Blob([text]).size > MAX_DOC_BYTES) return reply({ ok: false, error: "the data exceeds 64 KB" });
    let next;
    try { next = JSON.parse(text); } catch { return reply({ ok: false, error: "the data is not JSON" }); }
    if (!next || typeof next !== "object") return reply({ ok: false, error: "the data must be an object or an array" });
    if (badRef.current) return reply({ ok: false, error: "the document on disk is not valid JSON; fix it first" });
    savingRef.current += 1;
    saveSeqRef.current += 1;
    // One at a time, so that the last one asked for is the one that stays.
    saveChainRef.current = saveChainRef.current.then(async () => {
      try {
        await api("/api/fs/write", { scope: "bot", id: botId, path, text });
        textRef.current = text;
        dataRef.current = next;
        reply({ ok: true });
      } catch (err) {
        reply({ ok: false, error: err.message || "Save failed" });
        if (mountedRef.current) showToast("Not saved: " + err.message);
      } finally {
        savingRef.current -= 1;
      }
    });
  };

  const dispatch = async (instruction, action) => {
    setChat(prev => prev.open ? prev : { ...prev, open: true });
    await saveChainRef.current;
    const curState = chatRef.current;
    const curTab = curState.tabs.find(t => t.tabId === curState.activeTabId) || curState.tabs[0];
    const startNewTabChat = async tabId => {
      if (pendingAskRef.current.has(tabId)) return;
      pendingAskRef.current.add(tabId);
      try {
        const body = { instruction };
        if (action) body.action = action;
        const r = await api(`/api/bots/${botId}/plugins/${type}/${slug}/ask`, body);
        setChat(prev => ({
          ...prev,
          open: true,
          tabs: prev.tabs.map(t => t.tabId === tabId ? { ...t, chatId: r.chat_id } : t),
        }));
        if (act && act.reload) act.reload();
      } catch (err) {
        setProblem(err.message);
      } finally {
        pendingAskRef.current.delete(tabId);
      }
    };
    if (curTab && !curTab.chatId && !pendingAskRef.current.has(curTab.tabId)) return startNewTabChat(curTab.tabId);
    if (curTab && curTab.chatId) {
      try {
        await api(`/api/chats/${curTab.chatId}`, { text: instruction, workspace: workspaceId });
        setChatPollSeq(n => n + 1);
        return;
      } catch (err) {
        if (!/working|busy/i.test(err.message || "")) {
          setProblem(err.message);
          return;
        }
      }
    }
    const n = ++seq.current;
    const tabId = "t" + n;
    setChat(prev => ({
      ...prev,
      open: true,
      tabs: [...prev.tabs, { tabId, chatId: null, title: "Chat " + n }],
      activeTabId: tabId,
    }));
    await startNewTabChat(tabId);
  };
  dispatchRef.current = dispatch;

  useEffect(() => {
    const onMessage = e => {
      if (!iframeRef.current || e.source !== iframeRef.current.contentWindow) return;
      const msg = e.data;
      if (!msg || typeof msg !== "object" || typeof msg.type !== "string") return;

      if (msg.type === "teia:plugin:save") {
        if (typeof msg.id === "string" && msg.id) saveDoc(msg.id, msg.text);
        return;
      }

      if (msg.type === "teia:plugin:state") {
        let serialized;
        try { serialized = JSON.stringify(msg.state ?? null); } catch { return; }
        if (typeof serialized !== "string" || new Blob([serialized]).size > MAX_STATE_BYTES) {
          setProblem("Plugin state exceeds 32 KB limit");
          return;
        }
        try { localStorage.setItem(stateKey(botId, type, slug), serialized); } catch {}
        return;
      }

      if (msg.type === "teia:plugin:ask") {
        if (!canAskRef.current) return;
        const text = typeof msg.text === "string" ? msg.text.trim() : "";
        if (!text || text.length > MAX_BRIDGE_TEXT) return;
        dispatchRef.current(text, null);
        return;
      }

      if (msg.type === "teia:plugin:action") {
        if (!canAskRef.current) return;
        const name = typeof msg.name === "string" ? msg.name.trim() : "";
        if (!name || name.length > 120) return;
        let payload = "";
        if (msg.payload !== undefined) {
          try { payload = JSON.stringify(msg.payload); } catch { return; }
          if (payload && payload.length > MAX_BRIDGE_TEXT) return;
        }
        showToast("Triggered: " + name);
        dispatchRef.current(payload
          ? `Plugin action "${name}" triggered with payload: ${payload}`
          : `Plugin action "${name}" triggered.`, { name, payload: msg.payload ?? null });
      }
    };
    addEventListener("message", onMessage);
    return () => removeEventListener("message", onMessage);
  }, [botId, type, slug]);

  const startSplitResize = e => {
    if (e.button !== 0) return;
    const sideChatEl = sideChatRef.current;
    if (!sideChatEl) return;
    e.preventDefault();
    const startW = sideChatEl.getBoundingClientRect().width;
    const winWidth = (windowRef.current && windowRef.current.getBoundingClientRect().width) || window.innerWidth;
    const maxW = Math.max(280, Math.min(760, Math.round(winWidth * 0.65)));
    let latestW = Math.max(280, Math.min(maxW, Math.round(startW)));
    drag(e, {
      body: "resizing",
      move: (ev, dx) => {
        latestW = Math.max(280, Math.min(maxW, Math.round(startW - dx)));
        setChatWidth(latestW);
      },
      end: cancelled => {
        if (cancelled) return;
        try { localStorage.setItem("teia.widgetChatWidth", String(latestW)); } catch {}
      },
    });
  };

  const resetSplitWidth = () => {
    setChatWidth(null);
    try { localStorage.removeItem("teia.widgetChatWidth"); } catch {}
  };

  return html`<div ref=${windowRef} class=${"widget-window" + (chatOpen ? " with-chat" : "")}>
    <div class="widget-shell">
      <div class="widget-topbar">
        ${onBack && html`<button type="button" class="fg-back" onClick=${onBack}>← Back to Files</button>`}
        <span class="widget-bar-icon"><${WidgetIcon} /></span>
        <span class="widget-title" title=${`${title} · ${slug}`}>${title} · ${slug}</span>
        ${toast && html`<span class="widget-toast" role="status">${toast}</span>`}
        <div class="widget-top-actions">
          <button type="button" class="widget-btn" title="Reload plugin" aria-label="Reload plugin"
            onClick=${() => setReloadSeq(n => n + 1)}>
            <${ReloadIcon} /><span>Reload</span>
          </button>
          <button type="button" class=${"widget-ask-btn" + (chatOpen ? " active" : "")}
            aria-pressed=${chatOpen} title="Toggle plugin side-chat" onClick=${toggleChat}>
            <${ChatIcon} /><span>Chat</span>
          </button>
          ${onClose && html`<button type="button" class="icon head-btn danger-hover" aria-label="Close" title="Close"
            onClick=${onClose}><${CloseIcon} /></button>`}
        </div>
      </div>

      <div class="widget-main-pane">
        ${problem && html`<div class="notice problem">${problem}</div>`}
        ${docProblem && html`<div class="notice problem">${docProblem}</div>`}
        ${!frameUrl
          ? !problem && !docProblem && html`<div class="widget-empty">Loading plugin...</div>`
          : html`<div class="widget-frame-wrap">
              <iframe ref=${iframeRef} class="widget-frame" sandbox="allow-scripts" src=${frameUrl}
                title=${title} onLoad=${onFrameLoad} />
            </div>`}
      </div>
    </div>

    ${chatOpen && activeTab && html`<div class="widget-split-handle" role="separator" aria-orientation="vertical"
      aria-label="Resize plugin chat" title="Drag to resize (double-click to reset)"
      onPointerDown=${startSplitResize} onDblClick=${resetSplitWidth} />`}
    ${chatOpen && activeTab && html`<div ref=${sideChatRef} class="widget-side-chat" role="complementary" aria-label="Plugin chat"
      style=${chatWidth ? { width: chatWidth + "px" } : undefined}>
      <${ArtifactChatPane} prefix="widget" label="Plugin" tabs=${tabs} activeTab=${activeTab}
        onSelect=${selectTab} onAdd=${addTab} onCloseTab=${closeTab} onCloseChat=${closeChat}>
        <${Chat} key=${activeTab.tabId} window=${"plugin:" + type + ":" + slug + ":" + activeTab.tabId}
          id=${activeTab.chatId} isBot=${true} workspace=${workspaceId}
          start=${"/api/bots/" + botId + "/chats"}
          pluginContext=${{ botId, type, slug, onBeforeAsk: () => saveChainRef.current.then(() => true) }}
          pollSignal=${chatPollSeq}
          defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels}
          onCreated=${newId => {
            const tid = activeTab.tabId;
            setChat(prev => ({
              ...prev,
              tabs: prev.tabs.map(t => t.tabId === tid ? { ...t, chatId: newId } : t),
            }));
            if (act && act.reload) act.reload();
          }}
          onTitle=${(cid, t) => {
            if (t) setChat(prev => ({
              ...prev,
              tabs: prev.tabs.map(tab => tab.chatId === cid ? { ...tab, title: t } : tab),
            }));
          }}
          onTask=${act && act.showTask} />
      </${ArtifactChatPane}>
    </div>`}
  </div>`;
}
