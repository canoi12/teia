// A conversation. Polls quickly while mico works, slowly when idle.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { Markdown } from "./markdown.js";
import { AgentSelect, ModelPicker, useAgentModels } from "./picker.js";

const BUSY_MS = 250, IDLE_MS = 3000;

// "#12" in a progress line opens that task on the board.
const withTasks = (line, onTask) => line.split(/(#\d+)/).map(part =>
  /^#\d+$/.test(part) ? html`<button class="link" onClick=${() => onTask(+part.slice(1))}>${part}</button>` : part);

function summary({ name, args }) {
  try {
    const a = JSON.parse(args);
    if (name === "delegate") return a.tasks.map(t => t.agent || "#" + t.continue_task).join(", ");
    return a.path || a.query || a.name || (a.id && "#" + a.id) || "";
  } catch {
    return "";
  }
}

function Item({ item, busy }) {
  if (item.role === "user") return html`<div class="user">${item.text}</div>`;
  if (item.role === "assistant") return html`<${Markdown} text=${item.text} />`;
  if (item.role === "summary") {
    return html`<details class="summary-card"><summary>Compacted context</summary><${Markdown} text=${item.text} /></details>`;
  }
  const failed = (item.result || "").startsWith("error: ");
  return html`<details class=${"tool" + (failed ? " bad" : "")}>
    <summary><b>${item.name}</b> ${summary(item)} ${item.result === undefined ? (busy ? "..." : "interrupted") : failed ? "failed" : ""}</summary>
    <pre>${item.args}</pre>${item.result !== undefined && html`<pre>${item.result}</pre>`}
  </details>`;
}

const EMPTY = { items: [] };
let born; // the conversation just created here, whose window replaces the one being typed in
const drafts = new Map(); // text not sent yet, kept while a window is minimized

const formatTokens = n => n >= 1e6 ? (n / 1e6).toFixed(1).replace(/\.0$/, "") + "M"
  : n >= 1000 ? (n / 1000).toFixed(1).replace(/\.0$/, "") + "k" : String(n);
const usageTitle = u => {
  const parts = [`Context: ${u.input.toLocaleString("en-US")} input`];
  if (u.output != null) parts.push(`${u.output.toLocaleString("en-US")} output`);
  if (u.cache_hit != null) {
    const pct = u.input > 0 ? Math.round((u.cache_hit / u.input) * 100) : 0;
    const miss = u.cache_miss ?? Math.max(0, u.input - u.cache_hit);
    parts.push(`${u.cache_hit.toLocaleString("en-US")} cache hit (${pct}%)`);
    parts.push(`${miss.toLocaleString("en-US")} cache miss`);
  } else if (u.cache_miss != null) {
    parts.push(`${u.cache_miss.toLocaleString("en-US")} cache miss`);
  }
  if (u.reasoning > 0) parts.push(`${u.reasoning.toLocaleString("en-US")} reasoning`);
  return parts.join(" · ") + " tokens";
};

const SendIcon = () => html`<svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M8 12.5V3.5M8 3.5L4 7.5M8 3.5L12 7.5" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;
const StopIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <rect x="4" y="4" width="8" height="8" rx="1.5" fill="currentColor" />
</svg>`;
const CompactIcon = () => html`<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M8 2v4.5M8 6.5L5.5 4M8 6.5L10.5 4M8 14V9.5M8 9.5L5.5 12M8 9.5L10.5 12M3 8h10" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

// The inside of a conversation window. id is null until the first message creates the conversation.
export function Chat({ window: key, id, isBot, workspace, start, defaults, catalog, refreshModels, onCreated, onTitle, onTask }) {
  const [chat, setChat] = useState(EMPTY);
  const [model, setModel] = useState("");
  const [delegateAgent, setDelegateAgent] = useState("");
  const [delegateModel, setDelegateModel] = useState("");
  const [draft, setText] = useState(drafts.get(key) || "");
  const [problem, setProblem] = useState("");
  const [round, setRound] = useState(0); // restarts polling right after an action
  const [sending, setSending] = useState(false);
  const log = useRef(), pinned = useRef(true), known = useRef({});
  const input = useRef(), delegateDirty = useRef(false);
  const pickerAgent = chat.engine || delegateAgent;
  const agentModels = useAgentModels(pickerAgent);
  const selectedAgentObj = (catalog && catalog.agents || []).find(a => a.name === delegateAgent);
  const acpEngine = chat.engine || (!id && !isBot && selectedAgentObj && selectedAgentObj.acp ? delegateAgent : "");
  useEffect(() => { if (!id || id === born) input.current.focus({ preventScroll: true }); }, []);
  const setDraft = text => { drafts.set(key, text); setText(text); };

  useEffect(() => {
    const el = input.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = Math.min(el.scrollHeight, 160) + "px";
  }, [draft]);

  useEffect(() => {
    if (!id) return;
    let timer, stopped = false;
    const poll = async () => {
      let wait = IDLE_MS;
      try {
        const have = known.current.id === id ? known.current : null;
        const next = await api(`/api/chats/${id}${have ? "?rev=" + have.rev : ""}`);
        if (stopped) return;
        if (next.items) onTitle(id, next.title); else next.items = have.items;
        known.current = next;
        setChat(next);
        if (!delegateDirty.current) {
          setDelegateAgent(next.engine || next.delegate_agent || "");
          setDelegateModel((next.engine ? next.model : next.delegate_model) || "");
        }
        if (next.busy) wait = BUSY_MS;
        setProblem("");
      } catch (e) {
        if (stopped) return;
        setProblem(e.message);
      }
      timer = setTimeout(poll, wait);
    };
    poll();
    return () => { stopped = true; clearTimeout(timer); };
  }, [id, round]);

  // Follow new text only while the reader is at the end.
  useEffect(() => { if (pinned.current) log.current.scrollTop = log.current.scrollHeight; });
  useEffect(() => { if (chat.lost && !drafts.get(key)) setDraft(chat.lost); }, [chat.lost, chat.busy]);

  const act = async (path, body) => {
    try {
      const r = await api(path, body);
      setProblem("");
      setRound(n => n + 1);
      return r;
    } catch (e) {
      setProblem(e.message);
    }
  };
  const send = async () => {
    if (!draft.trim() || chat.busy || sending) return;
    setSending(true);
    pinned.current = true;
    known.current = {};
    const body = { text: draft, workspace };
    if (acpEngine) {
      if (!id) body.engine = acpEngine;
      if (delegateModel) body.model = delegateModel;
    } else {
      if (model) body.model = model;
      if (!id || delegateDirty.current) {
        if (delegateAgent || id) {
          body.delegate_agent = delegateAgent;
          body.delegate_model = delegateModel;
        }
      }
    }
    const r = await act(id ? `/api/chats/${id}` : start, body);
    if (r) {
      setDraft("");
      setModel("");
      delegateDirty.current = false;
      if (!id) { born = r.id; return onCreated(r.id); }
    }
    setSending(false);
  };
  const answer = allow => act(`/api/chats/${id}/approve`, { approval: chat.approval.id, allow });
  const current = chat.model || defaults.model;
  const effectiveModel = model || (chat.model && chat.model !== defaults.model ? chat.model : "");
  // Progress of the current turn goes with its tool calls, before the answer that follows them.
  const cut = chat.items.findLastIndex(i => i.role !== "assistant") + 1;
  const show = (item, i) => html`<${Item} key=${i} item=${item} busy=${chat.busy} />`;

  return html`<section class="chat">
    <div class="log" ref=${log} onScroll=${e => {
      const el = e.currentTarget;
      pinned.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
    }}>
      ${!chat.items.length && !chat.busy && html`<p class="hint">Ask about the code, or for work to hand to the agents.</p>`}
      ${chat.items.slice(0, cut).map(show)}
      ${(chat.log || []).map((line, i) => html`<div class="step" key=${"l" + i}>${withTasks(line, onTask)}</div>`)}
      ${chat.items.slice(cut).map((item, i) => show(item, cut + i))}
      ${chat.busy && (chat.live_tools || []).map((tl, i) => html`<${Item} key=${"lt" + (tl.id || i)}
        item=${{ role: "tool", name: tl.name, args: tl.args || "{}", result: tl.result }} busy=${chat.busy} />`)}
      ${chat.live && html`<${Markdown} text=${chat.live} />`}
      ${chat.approval && html`<div class="approval" role="alertdialog" aria-label="Approval">
        <pre>${chat.approval.question}</pre>
        <button class="allow" onClick=${() => answer(true)}>Allow</button>
        <button onClick=${() => answer(false)}>Deny</button>
      </div>`}
      ${chat.busy && !chat.approval && !chat.live && html`<div class="step pulse">working...</div>`}
      ${chat.error && html`<div class="problem">${chat.error}</div>`}
    </div>
    ${(problem || (!current && defaults.problem)) && html`<div class="problem notice">${problem || defaults.problem}</div>`}
    <form class="composer" onSubmit=${e => { e.preventDefault(); send(); }}>
      <textarea ref=${input} aria-label="Message" rows="2" placeholder="Message (Enter sends, Shift+Enter breaks the line)" value=${draft}
        onInput=${e => setDraft(e.target.value)}
        onKeyDown=${e => { if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); send(); } }} />
      <div class="composer-bar">
        <div class="composer-left">
          <${AgentSelect} value=${chat.engine || delegateAgent} agents=${catalog && catalog.agents}
            directAcp=${!id && !isBot} locked=${!!chat.engine}
            onSelect=${a => { delegateDirty.current = true; setDelegateAgent(a); setDelegateModel(""); }} />
          ${!pickerAgent
            ? html`<${ModelPicker} key="mico" value=${effectiveModel} placeholder=${defaults.model || "provider/model"}
                models=${catalog && catalog.models} loading=${catalog && catalog.loading}
                onRefresh=${refreshModels} label="mico model" defaultLabel="Use default"
                onSelect=${m => setModel(m || (chat.model && defaults.model ? defaults.model : ""))} />`
            : html`<${ModelPicker} key=${pickerAgent} value=${delegateModel}
                placeholder=${(agentModels.entry && agentModels.entry.default) || "default"}
                models=${agentModels.entry && agentModels.entry.models}
                providers=${agentModels.entry && agentModels.entry.providers}
                loading=${agentModels.loading} error=${agentModels.error}
                listable=${agentModels.entry ? agentModels.entry.listable : true}
                onRefresh=${agentModels.refresh} label=${pickerAgent + " model"} defaultLabel="Agent default"
                onSelect=${m => { delegateDirty.current = true; setDelegateModel(m); }} />`}
        </div>
        <div class="composer-right">
          ${chat.usage && chat.usage.input > 0 && html`<span class="ctx-badge" title=${usageTitle(chat.usage)}>
            ${formatTokens(chat.usage.input)} ctx${chat.usage.cache_hit > 0
              ? html` · <span class="ctx-cache">${Math.round((chat.usage.cache_hit / chat.usage.input) * 100)}% cache</span>`
              : ""}
          </span>`}
          ${id && !chat.engine && !chat.busy && chat.items.length >= 2 && html`<button type="button" class="compact-btn"
            title="Compact conversation context to free up the context window"
            disabled=${sending}
            onClick=${() => act(`/api/chats/${id}/compact`, {})}><${CompactIcon} /><span>Compact</span></button>`}
          ${chat.busy
            ? html`<button type="button" class="stop-btn" aria-label="Stop" title="Stop"
                onClick=${() => act(`/api/chats/${id}/cancel`, {})}><${StopIcon} /></button>`
            : html`<button type="submit" class="send-btn" aria-label="Send" title="Send"
                disabled=${!draft.trim() || sending}><${SendIcon} /></button>`}
        </div>
      </div>
    </form>
  </section>`;
}
