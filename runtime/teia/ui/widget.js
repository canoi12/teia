// Interactive sandboxed HTML/CSS/JS Widget window backed by @me/docs/widgets/<slug>.html.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";
import { CloseIcon } from "./botdoc.js";
import { ConfirmDelete } from "./canvas.js";
import { Chat } from "./chat.js";
import { drag } from "./drag.js";

const MAX_STATE_BYTES = 32 * 1024;
const MAX_BRIDGE_TEXT = 16000;
const INNER_CSP = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:;";
const DEFAULT_TABS = () => [{ tabId: "t1", chatId: null, title: "Chat 1" }];
const widgetChatKey = (botId, slug) => `teia widget chat:${botId}:${slug}`;
const widgetStateKey = (botId, slug) => `teia widget state:${botId}:${slug}`;

export const WidgetIcon = () => html`<${Svg} name="widget" size=${15} />`;

export const ReloadIcon = () => html`<${Svg} name="refresh" size=${13} />`;

const ChatIcon = () => html`<${Svg} name="ask" size=${13} />`;

function maxTabSeq(tabs) {
  let max = 1;
  for (const t of tabs) {
    const m = typeof t.tabId === "string" && t.tabId.match(/^t(\d+)$/);
    if (m) max = Math.max(max, Number(m[1]));
  }
  return max;
}

function loadChatState(botId, slug) {
  const key = botId && slug ? widgetChatKey(botId, slug) : "";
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

function loadWidgetState(botId, slug) {
  if (!botId || !slug) return null;
  try {
    const raw = localStorage.getItem(widgetStateKey(botId, slug));
    return raw ? JSON.parse(raw) : null;
  } catch {
    return null;
  }
}

function safeJson(v) {
  return JSON.stringify(v ?? null)
    .replace(/</g, "\\u003c")
    .replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029");
}

function wrapWidgetHtml(rawHtml, initialState, projects) {
  const safeState = safeJson(initialState ?? null);
  const safeProjects = safeJson(Array.isArray(projects) ? projects : []);
  const meta = `<meta http-equiv="Content-Security-Policy" content="${INNER_CSP}" />`;
  const scrollbarStyle = `<style>*{scrollbar-width:thin;scrollbar-color:rgba(255,255,255,.16) transparent;}*::-webkit-scrollbar{width:8px;height:8px;}*::-webkit-scrollbar-track{background:transparent;}*::-webkit-scrollbar-thumb{background:rgba(255,255,255,.16);border-radius:999px;border:2px solid transparent;background-clip:content-box;}*::-webkit-scrollbar-thumb:hover{background:rgba(255,255,255,.30);border:2px solid transparent;background-clip:content-box;}*::-webkit-scrollbar-corner{background:transparent;}</style>`;
  const bridge = `<script>(function(){var S=${safeState};var P=${safeProjects};var pending={};var seq=0;function cl(v){try{return v==null?null:JSON.parse(JSON.stringify(v))}catch(e){return null}}window.addEventListener("message",function(e){var m=e.data;if(!m||typeof m!=="object"||(m.type!=="teia:reply"&&m.type!=="teia:run:result"))return;var cb=pending[m.id];if(!cb)return;delete pending[m.id];cb(m.result)});function req(type,payload,onErr){return new Promise(function(resolve){var id="r"+(++seq)+"_"+Date.now();pending[id]=resolve;try{var m={type:type,id:id};if(payload){for(var k in payload)m[k]=payload[k]}window.parent.postMessage(m,"*")}catch(e){delete pending[id];resolve(onErr?onErr(e):{error:String(e)})}})}window.teia={ask:function(t){try{window.parent.postMessage({type:"teia:ask",text:String(t==null?"":t)},"*")}catch(e){}},action:function(n,p){try{window.parent.postMessage({type:"teia:action",name:String(n==null?"":n),payload:cl(p)},"*")}catch(e){}},getState:function(){return cl(S)},saveState:function(d){S=cl(d);try{window.parent.postMessage({type:"teia:saveState",state:S},"*")}catch(e){}return cl(S)},projects:function(){return cl(P)||[]},run:function(cmd,opts){return req("teia:run",{cmd:String(cmd==null?"":cmd),opts:cl(opts)},function(e){return{ok:false,exit_code:-1,stdout:"",stderr:"",error:String(e)}})},fs:{tree:function(path,opts){if(path&&typeof path==="object"){opts=path;path=""}return req("teia:fs:tree",{path:path==null?"":String(path),opts:cl(opts)})},read:function(path,opts){return req("teia:fs:read",{path:path==null?"":String(path),opts:cl(opts)})},write:function(path,text,opts){return req("teia:fs:write",{path:path==null?"":String(path),text:text==null?"":String(text),opts:cl(opts)},function(e){return{ok:false,error:String(e)}})}},openPdf:function(path,opts){if(path&&typeof path==="object"){opts=path;path=opts.path}var p={path:path==null?"":String(path)};if(opts&&typeof opts==="object"&&opts.project!=null)p.project=opts.project;return req("teia:pdf:open",p,function(e){return{ok:false,error:String(e)}})},tasks:function(){return req("teia:tasks",{})},blocks:{list:function(){return req("blocks",{action:"list"})},create:function(opts){var p={action:"create"},c=cl(opts);if(c&&typeof c==="object")for(var k in c)p[k]=c[k];return req("blocks",p)},update:function(id,patch){var p={action:"update",id:id},c=cl(patch);if(c&&typeof c==="object")for(var k in c)p[k]=c[k];return req("blocks",p)},remove:function(id){return req("blocks",{action:"remove",id:id})},clear:function(){return req("blocks",{action:"clear"})}}}})();<\/script>`;
  const inject = meta + scrollbarStyle + bridge;
  const src = String(rawHtml || "");
  if (/<head\b[^>]*>/i.test(src)) return src.replace(/<head\b[^>]*>/i, m => m + inject);
  if (/<html\b[^>]*>/i.test(src)) return src.replace(/<html\b[^>]*>/i, m => m + `<head>${inject}</head>`);
  return `<!DOCTYPE html><html><head><meta charset="utf-8" />${inject}</head><body>${src}</body></html>`;
}

function resolveFrameProject(p, opts) {
  const projs = Array.isArray(p.projects) ? p.projects : [];
  const projSpec = opts && opts.project !== undefined && opts.project !== null && opts.project !== ""
    ? opts.project
    : p.defaultProject;
  let matched = null;
  if (projSpec !== undefined && projSpec !== null && projSpec !== "") {
    matched = projs.find(x => String(x.id) === String(projSpec) || x.path === projSpec || x.name === projSpec) || null;
  } else {
    matched = projs[0] || null;
  }
  const projectLabel = opts && opts.cwd
    ? (matched ? `${matched.name}: ${opts.cwd}` : String(opts.cwd))
    : (matched ? matched.name : (projSpec ? String(projSpec) : (projs[0] ? projs[0].name : "")));
  return { projs, projSpec, matched, projectLabel };
}

export function WidgetFrame({
  botId, slug, htmlContent, title, reloadSeq = 0,
  projects = [], defaultProject = "", approvalMode = "ask",
  onAsk, onAction, onProblem, onToast, act,
}) {
  const [frameUrl, setFrameUrl] = useState("");
  const [confirmQueue, setConfirmQueue] = useState([]);
  const [activeRun, setActiveRun] = useState(null);

  const iframeRef = useRef();
  const timersRef = useRef(new Set());
  const mountedRef = useRef(true);
  const genRef = useRef(0);
  const propsRef = useRef({ projects, defaultProject, approvalMode, onAsk, onAction, onProblem, onToast, act });
  propsRef.current = { projects, defaultProject, approvalMode, onAsk, onAction, onProblem, onToast, act };

  const projectsKey = JSON.stringify(projects || []);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      for (const t of timersRef.current) clearTimeout(t);
      timersRef.current.clear();
    };
  }, []);

  useEffect(() => {
    genRef.current += 1;
    setConfirmQueue([]);
    setActiveRun(null);
    for (const t of timersRef.current) clearTimeout(t);
    timersRef.current.clear();
    const wrapped = wrapWidgetHtml(htmlContent, loadWidgetState(botId, slug), projectsRefSafe(projectsKey));
    // Served, not a blob: blob documents inherit this page's policy, which forbids the inline
    // script and style a widget is made of.
    let cancelled = false;
    api("/api/widget-frames", { html: wrapped }).then(
      r => { if (!cancelled) setFrameUrl(r.url || ""); },
      err => {
        if (cancelled) return;
        setFrameUrl("");
        if (propsRef.current.onProblem) propsRef.current.onProblem(err.message || "Cannot show the widget");
      }
    );
    return () => { cancelled = true; };
  }, [botId, slug, htmlContent, reloadSeq, projectsKey]);

  const reply = (id, result) => {
    if (iframeRef.current && iframeRef.current.contentWindow) {
      iframeRef.current.contentWindow.postMessage({ type: "teia:reply", id, result }, "*");
    }
  };

  const applyProjectOpt = (body, opts) => {
    const proj = opts && opts.project !== undefined && opts.project !== null && opts.project !== ""
      ? opts.project
      : propsRef.current.defaultProject;
    if (proj !== undefined && proj !== null && proj !== "") body.project = proj;
  };

  const executeRun = async (id, cmd, opts, confirmed, label) => {
    const gen = genRef.current;
    try {
      const body = { cmd, confirmed: Boolean(confirmed) };
      if (opts && opts.cwd !== undefined && opts.cwd !== null && opts.cwd !== "") {
        body.cwd = String(opts.cwd);
      }
      applyProjectOpt(body, opts);
      if (opts && typeof opts.timeout === "number" && Number.isFinite(opts.timeout)) {
        body.timeout = opts.timeout;
      }
      const startRes = await api(`/api/bots/${botId}/widgets/${slug}/run`, body);
      if (!mountedRef.current || genRef.current !== gen) return;
      const runId = startRes.run_id;
      const runCwd = startRes.cwd || label;
      setActiveRun({ id, runId, cmd, cwd: runCwd });

      const poll = async () => {
        if (!mountedRef.current || genRef.current !== gen) return;
        try {
          const r = await api(`/api/widget-runs/${runId}`);
          if (!mountedRef.current || genRef.current !== gen) return;
          if (r.status === "done") {
            setActiveRun(cur => (cur && cur.runId === runId ? null : cur));
            reply(id, {
              ok: Boolean(r.ok),
              exit_code: r.exit_code ?? -1,
              stdout: r.stdout || "",
              stderr: r.stderr || "",
              cwd: r.cwd || runCwd || "",
              duration_ms: r.duration_ms ?? 0,
              ...(r.error ? { error: r.error } : {}),
            });
            return;
          }
          const timer = setTimeout(() => {
            timersRef.current.delete(timer);
            poll();
          }, 250);
          timersRef.current.add(timer);
        } catch (err) {
          if (!mountedRef.current || genRef.current !== gen) return;
          setActiveRun(cur => (cur && cur.runId === runId ? null : cur));
          reply(id, { ok: false, exit_code: -1, stdout: "", stderr: "", error: err.message || "Failed to poll run" });
        }
      };
      const timer = setTimeout(() => {
        timersRef.current.delete(timer);
        poll();
      }, 250);
      timersRef.current.add(timer);
    } catch (err) {
      if (!mountedRef.current || genRef.current !== gen) return;
      reply(id, { ok: false, exit_code: -1, stdout: "", stderr: "", error: err.message || "Command failed" });
    }
  };

  const executeWrite = async (id, path, text, opts, confirmed) => {
    const gen = genRef.current;
    try {
      const body = { path, text, confirmed: Boolean(confirmed) };
      applyProjectOpt(body, opts);
      const r = await api(`/api/bots/${botId}/widgets/${slug}/fs/write`, body);
      if (!mountedRef.current || genRef.current !== gen) return;
      reply(id, { ok: Boolean(r.ok), path: r.path || path, size: r.size ?? 0 });
    } catch (err) {
      if (!mountedRef.current || genRef.current !== gen) return;
      reply(id, { ok: false, error: err.message || "Write failed" });
    }
  };

  useEffect(() => {
    const onMessage = e => {
      if (!iframeRef.current || e.source !== iframeRef.current.contentWindow) return;
      const msg = e.data;
      if (!msg || typeof msg !== "object" || typeof msg.type !== "string") return;
      const p = propsRef.current;

      if (msg.type === "teia:saveState") {
        let serialized;
        try { serialized = JSON.stringify(msg.state ?? null); } catch { return; }
        if (typeof serialized !== "string" || new Blob([serialized]).size > MAX_STATE_BYTES) {
          if (p.onProblem) p.onProblem("Widget state exceeds 32 KB limit");
          return;
        }
        try { localStorage.setItem(widgetStateKey(botId, slug), serialized); } catch {}
        return;
      }

      if (msg.type === "teia:ask") {
        const text = typeof msg.text === "string" ? msg.text.trim() : "";
        if (!text || text.length > MAX_BRIDGE_TEXT) return;
        if (p.onAsk) p.onAsk(text);
        return;
      }

      if (msg.type === "teia:action") {
        const name = typeof msg.name === "string" ? msg.name.trim() : "";
        if (!name || name.length > 120) return;
        let payloadStr = "";
        if (msg.payload !== undefined) {
          try { payloadStr = JSON.stringify(msg.payload); } catch { return; }
          if (payloadStr && payloadStr.length > MAX_BRIDGE_TEXT) return;
        }
        if (p.onToast) p.onToast("Triggered: " + name);
        const instruction = payloadStr
          ? `Widget action "${name}" triggered with payload: ${payloadStr}`
          : `Widget action "${name}" triggered.`;
        if (p.onAction) p.onAction(instruction, { name, payload: msg.payload ?? null });
        return;
      }

      const id = typeof msg.id === "string" ? msg.id : "";
      if (!id) return;
      const opts = msg.opts && typeof msg.opts === "object" ? msg.opts : {};

      if (msg.type === "blocks" || msg.method === "blocks") {
        const params = msg.params && typeof msg.params === "object" ? msg.params : { ...msg };
        delete params.type;
        delete params.method;
        delete params.id;
        const action = params.action;
        const gen = genRef.current;
        api(`/api/bots/${botId}/widgets/${slug}/blocks`, params).then(
          res => {
            if (!mountedRef.current || genRef.current !== gen) return;
            if ((action === "create" || action === "update" || action === "remove" || action === "clear") && p.act && p.act.reloadBlocks) {
              p.act.reloadBlocks();
            }
            reply(id, res);
          },
          err => {
            if (!mountedRef.current || genRef.current !== gen) return;
            reply(id, { ok: false, error: err.message || "Blocks request failed" });
          }
        );
        return;
      }

      if (msg.type === "teia:tasks") {
        const gen = genRef.current;
        api(`/api/bots/${botId}/widgets/${slug}/tasks`).then(
          r => {
            if (!mountedRef.current || genRef.current !== gen) return;
            reply(id, Array.isArray(r.tasks) ? r.tasks : []);
          },
          err => {
            if (!mountedRef.current || genRef.current !== gen) return;
            reply(id, { error: err.message || "Failed to load tasks" });
          }
        );
        return;
      }

      if (msg.type === "teia:fs:tree") {
        const { projs } = resolveFrameProject(p, opts);
        if (!projs.length) {
          reply(id, { error: "No projects connected to this bot" });
          return;
        }
        const gen = genRef.current;
        const body = {};
        if (typeof msg.path === "string" && msg.path !== "") body.path = msg.path;
        applyProjectOpt(body, opts);
        api(`/api/bots/${botId}/widgets/${slug}/fs/tree`, body).then(
          r => {
            if (!mountedRef.current || genRef.current !== gen) return;
            reply(id, {
              path: r.path || "",
              entries: Array.isArray(r.entries) ? r.entries : [],
              truncated: Boolean(r.truncated),
              project: r.project || null,
            });
          },
          err => {
            if (!mountedRef.current || genRef.current !== gen) return;
            reply(id, { error: err.message || "Failed to list files" });
          }
        );
        return;
      }

      if (msg.type === "teia:fs:read") {
        const { projs } = resolveFrameProject(p, opts);
        if (!projs.length) {
          reply(id, { error: "No projects connected to this bot" });
          return;
        }
        const path = typeof msg.path === "string" ? msg.path : "";
        if (!path) {
          reply(id, { error: "Path is required" });
          return;
        }
        const gen = genRef.current;
        const body = { path };
        applyProjectOpt(body, opts);
        api(`/api/bots/${botId}/widgets/${slug}/fs/read`, body).then(
          r => {
            if (!mountedRef.current || genRef.current !== gen) return;
            reply(id, {
              path: r.path || path,
              ...(r.text !== undefined ? { text: r.text } : {}),
              size: r.size ?? 0,
              truncated: Boolean(r.too_large || r.truncated),
              binary: Boolean(r.binary),
            });
          },
          err => {
            if (!mountedRef.current || genRef.current !== gen) return;
            reply(id, { error: err.message || "Failed to read file" });
          }
        );
        return;
      }

      if (msg.type === "teia:pdf:open") {
        const { projs } = resolveFrameProject(p, opts);
        if (!projs.length) {
          reply(id, { ok: false, error: "No projects connected to this bot" });
          return;
        }
        const path = typeof msg.path === "string" ? msg.path : "";
        if (!path) {
          reply(id, { ok: false, error: "Path is required" });
          return;
        }
        const gen = genRef.current;
        const body = { path };
        applyProjectOpt(body, { project: msg.project });
        api(`/api/bots/${botId}/widgets/${slug}/pdf`, body).then(
          r => {
            if (!mountedRef.current || genRef.current !== gen) return;
            reply(id, { ok: true, name: r.name, size: r.size });
            const back = { kind: "widget", key: `widget:${botId}-${slug}`, botId, slug, title: title || slug };
            if (p.act && p.act.openPdf) {
              p.act.openPdf(r.scope, r.id, r.cwd, r.path, r.name || r.path, back);
            }
          },
          err => {
            if (!mountedRef.current || genRef.current !== gen) return;
            reply(id, { ok: false, error: err.message || "Cannot open the PDF" });
          }
        );
        return;
      }

      if (msg.type === "teia:fs:write") {
        const { projs, projectLabel } = resolveFrameProject(p, opts);
        if (!projs.length) {
          reply(id, { ok: false, error: "No projects connected to this bot" });
          return;
        }
        const path = typeof msg.path === "string" ? msg.path : "";
        if (!path) {
          reply(id, { ok: false, error: "Path is required" });
          return;
        }
        if (typeof msg.text !== "string") {
          reply(id, { ok: false, error: "Text must be a string" });
          return;
        }
        if (p.approvalMode === "edits" || p.approvalMode === "commands" || p.approvalMode === "full") {
          executeWrite(id, path, msg.text, opts, false);
        } else {
          setConfirmQueue(prev => [...prev, { kind: "write", id, path, text: msg.text, opts, projectLabel }]);
        }
        return;
      }

      if (msg.type === "teia:run") {
        const cmd = typeof msg.cmd === "string" ? msg.cmd : "";
        if (!cmd.trim() || cmd.length > 4000) {
          reply(id, {
            ok: false,
            exit_code: -1,
            stdout: "",
            stderr: "",
            error: !cmd.trim() ? "Command cannot be empty" : "Command exceeds 4000 character limit",
          });
          return;
        }
        const { projs, projectLabel } = resolveFrameProject(p, opts);
        if (!projs.length) {
          reply(id, {
            ok: false,
            exit_code: -1,
            stdout: "",
            stderr: "",
            error: "No projects connected to this bot",
          });
          return;
        }
        if (p.approvalMode === "commands" || p.approvalMode === "full") {
          executeRun(id, cmd, opts, false, projectLabel);
        } else {
          setConfirmQueue(prev => [...prev, { kind: "run", id, cmd, opts, projectLabel }]);
        }
      }
    };
    addEventListener("message", onMessage);
    return () => removeEventListener("message", onMessage);
  }, [botId, slug]);

  const pendingConfirm = confirmQueue[0] || null;
  const approvePending = () => {
    if (!pendingConfirm) return;
    const item = pendingConfirm;
    setConfirmQueue(prev => prev.slice(1));
    if (item.kind === "write") {
      executeWrite(item.id, item.path, item.text, item.opts, true);
    } else {
      executeRun(item.id, item.cmd, item.opts, true, item.projectLabel);
    }
  };
  const cancelPending = () => {
    if (!pendingConfirm) return;
    const item = pendingConfirm;
    setConfirmQueue(prev => prev.slice(1));
    if (item.kind === "write") {
      reply(item.id, { ok: false, error: "Cancelled by user" });
    } else {
      reply(item.id, { ok: false, exit_code: -1, stdout: "", stderr: "", error: "Cancelled by user" });
    }
  };
  const stopActiveRun = async () => {
    if (!activeRun) return;
    try {
      await api(`/api/widget-runs/${activeRun.runId}/cancel`, {});
    } catch (err) {
      if (propsRef.current.onProblem) propsRef.current.onProblem(err.message);
    }
  };

  return html`<div class="widget-frame-wrap">
    ${pendingConfirm && html`<div class="widget-confirm-bar" role="alertdialog"
      aria-label=${pendingConfirm.kind === "write" ? "Confirm widget file write" : "Confirm widget command"}>
      ${pendingConfirm.kind === "write"
        ? html`<code class="widget-confirm-cmd" title=${pendingConfirm.path}>Write ${pendingConfirm.path}</code>`
        : html`<code class="widget-confirm-cmd" title=${pendingConfirm.cmd}>$ ${pendingConfirm.cmd}</code>`}
      <span class="widget-confirm-cwd" title=${pendingConfirm.projectLabel}>${pendingConfirm.projectLabel}</span>
      <button type="button" class="widget-btn primary" onClick=${approvePending}>
        ${pendingConfirm.kind === "write" ? "Write" : "Run"}
      </button>
      <button type="button" class="widget-btn" onClick=${cancelPending}>Cancel</button>
    </div>`}
    ${activeRun && html`<div class="widget-running-bar" role="status">
      <span class="widget-running-dot" aria-hidden="true"></span>
      <code class="widget-confirm-cmd" title=${activeRun.cmd}>Running: $ ${activeRun.cmd}</code>
      <span class="widget-confirm-cwd" title=${activeRun.cwd}>${activeRun.cwd}</span>
      <button type="button" class="widget-btn" onClick=${stopActiveRun}>Stop</button>
    </div>`}
    ${frameUrl && html`<iframe ref=${iframeRef} class="widget-frame" sandbox="allow-scripts" src=${frameUrl} title=${title} />`}
  </div>`;
}

function projectsRefSafe(key) {
  try {
    const parsed = JSON.parse(key);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

export function WidgetWindow({
  botId, slug, workspaceId, botModel, defaults, catalog, refreshModels,
  projects = [], approvalMode = "ask", onBack, onClose, act,
}) {
  const [title, setTitle] = useState(slug || "Widget");
  const [savedHtml, setSavedHtml] = useState("");
  const [draft, setDraft] = useState("");
  const [mode, setMode] = useState("preview"); // "preview" | "code"
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [problem, setProblem] = useState("");
  const [toast, setToast] = useState("");
  const [reloadSeq, setReloadSeq] = useState(0);
  const [chatPollSeq, setChatPollSeq] = useState(0);
  const [chatState, setChatState] = useState(() => loadChatState(botId, slug));
  const [defaultProject, setDefaultProject] = useState(() => (projects && projects[0] ? projects[0].id : ""));
  const [chatWidth, setChatWidth] = useState(() => {
    try {
      const v = parseInt(localStorage.getItem("teia.widgetChatWidth"), 10);
      return Number.isFinite(v) && v >= 280 ? v : null;
    } catch { return null; }
  });

  const codeRef = useRef();
  const windowRef = useRef();
  const sideChatRef = useRef();
  const lastRemoteRef = useRef("");
  const nextTabSeq = useRef(chatState.nextSeq);
  const toastTimerRef = useRef(0);
  const chatStateRef = useRef(chatState);
  chatStateRef.current = chatState;
  const pendingAskRef = useRef(new Set());

  const chatOpen = chatState.open;
  const tabs = chatState.tabs;
  const activeTabId = chatState.activeTabId;
  const dirty = draft !== savedHtml;
  const editing = mode === "code";

  useEffect(() => {
    if (!projects || !projects.length) {
      if (defaultProject !== "") setDefaultProject("");
    } else if (!projects.some(p => String(p.id) === String(defaultProject))) {
      setDefaultProject(projects[0].id);
    }
  }, [JSON.stringify(projects || [])]);

  useEffect(() => {
    const key = botId && slug ? widgetChatKey(botId, slug) : "";
    if (chatState.key !== key) {
      const restored = loadChatState(botId, slug);
      nextTabSeq.current = restored.nextSeq;
      setChatState(restored);
    }
  }, [botId, slug]);

  useEffect(() => {
    const key = botId && slug ? widgetChatKey(botId, slug) : "";
    if (!key || chatState.key !== key) return;
    try {
      localStorage.setItem(key, JSON.stringify({
        open: Boolean(chatState.open),
        activeTabId: chatState.activeTabId,
        tabs: chatState.tabs.map(t => ({ tabId: t.tabId, chatId: t.chatId ?? null, title: t.title })),
      }));
    } catch {}
  }, [botId, slug, chatState]);

  useEffect(() => () => clearTimeout(toastTimerRef.current), []);

  useEffect(() => {
    if (!botId || !slug) return;
    let cancelled = false;
    setLoading(true);
    setProblem("");
    api(`/api/bots/${botId}/widgets/${slug}`).then(
      r => {
        if (cancelled) return;
        const h = typeof r.html === "string" ? r.html : "";
        lastRemoteRef.current = h;
        setTitle(r.title || slug);
        setSavedHtml(h);
        setDraft(h);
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

  // Live auto-refresh while side-chat is open and there are no unsaved local edits or code editing.
  useEffect(() => {
    if (!botId || !slug || !chatOpen || dirty || loading || editing) return;
    let cancelled = false, timer;
    const poll = async () => {
      try {
        const r = await api(`/api/bots/${botId}/widgets/${slug}`);
        if (cancelled) return;
        const h = typeof r.html === "string" ? r.html : "";
        if (h !== lastRemoteRef.current) {
          lastRemoteRef.current = h;
          setTitle(r.title || slug);
          setSavedHtml(h);
          setDraft(h);
        }
      } catch {}
      if (!cancelled) timer = setTimeout(poll, 2500);
    };
    timer = setTimeout(poll, 2500);
    return () => { cancelled = true; clearTimeout(timer); };
  }, [botId, slug, chatOpen, dirty, loading, editing]);

  const showToast = msg => {
    clearTimeout(toastTimerRef.current);
    setToast(msg);
    toastTimerRef.current = setTimeout(() => setToast(""), 3200);
  };

  const save = async () => {
    if (saving) return false;
    setSaving(true);
    setProblem("");
    try {
      const r = await api(`/api/bots/${botId}/widgets/${slug}`, { html: draft });
      lastRemoteRef.current = draft;
      setSavedHtml(draft);
      if (r.title) setTitle(r.title);
      if (act && act.reload) await act.reload();
      return true;
    } catch (err) {
      setProblem(err.message);
      return false;
    } finally {
      setSaving(false);
    }
  };

  const reloadWidget = async () => {
    if (!dirty) {
      try {
        const r = await api(`/api/bots/${botId}/widgets/${slug}`);
        const h = typeof r.html === "string" ? r.html : "";
        lastRemoteRef.current = h;
        setTitle(r.title || slug);
        setSavedHtml(h);
        setDraft(h);
        setProblem("");
      } catch (e) {
        setProblem(e.message);
      }
    }
    setReloadSeq(n => n + 1);
  };

  useEffect(() => {
    const onKey = e => {
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "s") {
        e.preventDefault();
        save();
      }
    };
    addEventListener("keydown", onKey);
    return () => removeEventListener("keydown", onKey);
  });

  const dispatchFromWidget = async (instruction, action) => {
    setChatState(prev => prev.open ? prev : { ...prev, open: true });
    if (dirty) {
      const ok = await save();
      if (!ok) return;
    }
    const curState = chatStateRef.current;
    const curTab = curState.tabs.find(t => t.tabId === curState.activeTabId) || curState.tabs[0];
    const startNewTabChat = async tabId => {
      if (pendingAskRef.current.has(tabId)) return false;
      pendingAskRef.current.add(tabId);
      try {
        const body = { instruction };
        if (action) body.action = action;
        const r = await api(`/api/bots/${botId}/widgets/${slug}/ask`, body);
        setChatState(prev => ({
          ...prev,
          open: true,
          tabs: prev.tabs.map(t => t.tabId === tabId ? { ...t, chatId: r.chat_id } : t),
        }));
        if (r && r.chat_id && act && act.registerArtifactChat) {
          act.registerArtifactChat(r.chat_id, { botId, kind: "widget", slug, title: title || slug });
        }
        if (act && act.reload) act.reload();
        return true;
      } catch (err) {
        setProblem(err.message);
        return false;
      } finally {
        pendingAskRef.current.delete(tabId);
      }
    };
    if (curTab && !curTab.chatId && !pendingAskRef.current.has(curTab.tabId)) {
      await startNewTabChat(curTab.tabId);
      return;
    }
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
    const n = ++nextTabSeq.current;
    const tabId = "t" + n;
    setChatState(prev => ({
      ...prev,
      open: true,
      tabs: [...prev.tabs, { tabId, chatId: null, title: "Chat " + n }],
      activeTabId: tabId,
    }));
    await startNewTabChat(tabId);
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
  const byteLen = new Blob([draft]).size;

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
      <span class="widget-title" title=${title}>${title}</span>
      ${dirty && html`<span class="widget-dirty" title="Unsaved changes" aria-label="Unsaved changes" />`}
      ${toast && html`<span class="widget-toast" role="status">${toast}</span>`}
      <div class="widget-top-actions">
        ${projects && projects.length > 1 && html`<select class="widget-proj-select" aria-label="Default project"
          title="Default project for widget commands" value=${String(defaultProject)}
          onChange=${e => setDefaultProject(Number(e.currentTarget.value) || e.currentTarget.value)}>
          ${projects.map(p => html`<option key=${p.id} value=${String(p.id)}>${p.name}</option>`)}
        </select>`}
        <div class="widget-seg" role="group" aria-label="Widget view mode">
          <button type="button" class=${mode === "preview" ? "active" : ""} onClick=${() => setMode("preview")}>Preview</button>
          <button type="button" class=${mode === "code" ? "active" : ""} onClick=${() => {
            setMode("code");
            requestAnimationFrame(() => codeRef.current && codeRef.current.focus({ preventScroll: true }));
          }}>Code</button>
        </div>
        <button type="button" class="widget-btn" title="Reload widget" aria-label="Reload widget" onClick=${reloadWidget}>
          <${ReloadIcon} /><span>Reload</span>
        </button>
        ${(dirty || mode === "code") && html`<button type="button" class=${"widget-btn" + (dirty ? " primary" : "")}
          disabled=${saving || !dirty} title="Save widget (Ctrl+S)" onClick=${save}>
          ${saving ? "Saving..." : "Save"}
        </button>`}
        <button type="button" class=${"widget-ask-btn" + (chatOpen ? " active" : "")}
          aria-pressed=${chatOpen} title="Toggle widget side-chat"
          onClick=${() => setChatState(prev => ({ ...prev, open: !prev.open }))}>
          <${ChatIcon} /><span>Chat</span>
        </button>
        ${act && act.removeWidget && html`<${ConfirmDelete} cls="head-btn" label="Delete widget" resetKey=${slug}
          onConfirm=${() => act.removeWidget(botId, slug)} />`}
        ${onClose && html`<button type="button" class="icon head-btn danger-hover" aria-label="Close" title="Close"
          onClick=${onClose}><${CloseIcon} /></button>`}
      </div>
      </div>

      <div class="widget-main-pane">
        ${problem && html`<div class="notice problem">${problem}</div>`}
        ${loading
          ? html`<div class="widget-empty">Loading widget...</div>`
          : mode === "preview"
            ? html`<${WidgetFrame}
                botId=${botId}
                slug=${slug}
                htmlContent=${dirty ? draft : savedHtml}
                title=${title}
                reloadSeq=${reloadSeq}
                projects=${projects}
                defaultProject=${defaultProject}
                approvalMode=${approvalMode}
                onAsk=${text => dispatchFromWidget(text, null)}
                onAction=${(instruction, action) => dispatchFromWidget(instruction, action)}
                onProblem=${setProblem}
                onToast=${showToast}
                act=${act} />`
            : html`<div class="widget-code-wrap">
                <textarea ref=${codeRef} class="widget-code-editor" spellcheck="false" value=${draft}
                  onInput=${e => { setProblem(""); setDraft(e.currentTarget.value); }} />
                <div class="widget-code-foot">
                  <span>@me/docs/widgets/${slug}.html · ${byteLen} / 65536 B</span>
                  ${dirty && html`<button type="button" class="widget-btn" onClick=${() => setDraft(savedHtml)}>Revert</button>`}
                </div>
              </div>`}
      </div>
    </div>

    ${chatOpen && activeTab && html`<div class="widget-split-handle" role="separator" aria-orientation="vertical"
      aria-label="Resize widget chat" title="Drag to resize (double-click to reset)"
      onPointerDown=${startSplitResize} onDblClick=${resetSplitWidth} />`}
    ${chatOpen && activeTab && html`<div ref=${sideChatRef} class="widget-side-chat" role="complementary" aria-label="Widget chat"
      style=${chatWidth ? { width: chatWidth + "px" } : undefined}>
      <div class="widget-chat-tabs" role="tablist" aria-label="Widget chat tabs">
        ${tabs.map(tab => {
          const active = tab.tabId === activeTab.tabId;
          return html`<div key=${tab.tabId} role="tab" aria-selected=${active} tabindex="0"
            class=${"widget-chat-tab" + (active ? " active" : "")}
            onClick=${() => setChatState(prev => ({ ...prev, activeTabId: tab.tabId }))}
            onKeyDown=${e => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); setChatState(prev => ({ ...prev, activeTabId: tab.tabId })); } }}>
            <span class="widget-chat-tab-title" title=${tab.title}>${tab.title}</span>
            ${tabs.length > 1 && html`<button type="button" class="widget-chat-tab-close"
              aria-label=${"Close " + tab.title} title="Close tab"
              onClick=${e => closeTab(e, tab.tabId)}>×</button>`}
          </div>`;
        })}
        <button type="button" class="widget-chat-tab-add" aria-label="New chat tab" title="New chat tab"
          onClick=${addTab}>+</button>
        <button type="button" class="icon head-btn widget-chat-close" aria-label="Close chat" title="Close chat"
          onClick=${() => setChatState(prev => ({ ...prev, open: false }))}><${CloseIcon} /></button>
      </div>
      <div class="widget-chat-body">
        <${Chat} key=${activeTab.tabId} window=${"widget:" + slug + ":" + activeTab.tabId}
          id=${activeTab.chatId} isBot=${true} workspace=${workspaceId}
          start=${"/api/bots/" + botId + "/chats"}
          widgetContext=${{ botId, slug, onBeforeAsk: dirty ? save : null }}
          pollSignal=${chatPollSeq}
          defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels}
          onCreated=${newId => {
            const tid = activeTab.tabId;
            setChatState(prev => ({
              ...prev,
              tabs: prev.tabs.map(t => t.tabId === tid ? { ...t, chatId: newId } : t),
            }));
            if (act && act.registerArtifactChat) act.registerArtifactChat(newId, { botId, kind: "widget", slug, title: title || slug });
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
  </div>`;
}
