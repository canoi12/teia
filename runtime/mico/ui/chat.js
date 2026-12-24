// The conversation: polls quickly while mico works, slowly when idle.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { Markdown } from "./markdown.js";

const BUSY_MS = 250, IDLE_MS = 2000;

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

function Item({ item }) {
  if (item.role === "user") return html`<div class="user">${item.text}</div>`;
  if (item.role === "assistant") return html`<${Markdown} text=${item.text} />`;
  const failed = (item.result || "").startsWith("error: ");
  return html`<details class=${"tool" + (failed ? " bad" : "")}>
    <summary><b>${item.name}</b> ${summary(item)} ${item.result === undefined ? "..." : failed ? "failed" : ""}</summary>
    <pre>${item.args}</pre>${item.result !== undefined && html`<pre>${item.result}</pre>`}
  </details>`;
}

const EMPTY = { items: [] };

export function Chat({ onTask }) {
  const [list, setList] = useState({ chats: [] });
  const [id, setId] = useState(+sessionStorage.getItem("chat") || null);
  const [chat, setChat] = useState(EMPTY);
  const [model, setModel] = useState("");
  const [models, setModels] = useState([]);
  const [draft, setDraft] = useState("");
  const [problem, setProblem] = useState("");
  const [round, setRound] = useState(0); // restarts polling right after an action
  const [sending, setSending] = useState(false);
  const log = useRef(), pinned = useRef(true), known = useRef({});

  useEffect(() => { api("/api/chats").then(setList, e => setProblem(e.message)); }, [id, chat.busy]);
  useEffect(() => {
    let timer;
    const load = () => api("/api/models").then(r => { setModels(r.models); if (r.loading) timer = setTimeout(load, 700); }, () => {});
    load();
    return () => clearTimeout(timer);
  }, []);

  useEffect(() => {
    sessionStorage.setItem("chat", id || "");
    if (!id) return;
    let timer, stopped = false;
    const poll = async () => {
      let wait = IDLE_MS;
      try {
        const have = known.current.id === id ? known.current : null;
        const next = await api(`/api/chats/${id}${have ? "?rev=" + have.rev : ""}`);
        if (stopped) return;
        next.items = next.items || have.items;
        known.current = next;
        setChat(next);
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
  useEffect(() => { if (chat.lost) setDraft(d => d || chat.lost); }, [chat.lost, chat.busy]);

  const open = next => {
    known.current = {};
    pinned.current = true;
    setChat(EMPTY); setProblem(""); setModel(""); setId(next);
  };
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
    const r = await act("/api/chats" + (id ? "/" + id : ""), { text: draft, model: model || undefined });
    if (r) { setDraft(""); setModel(""); if (!id) setId(r.id); }
    setSending(false);
  };
  const answer = allow => act(`/api/chats/${id}/approve`, { approval: chat.approval.id, allow });
  const current = chat.model || list.model;
  // Progress of the current turn goes with its tool calls, before the answer that follows them.
  const cut = chat.items.findLastIndex(i => i.role !== "assistant") + 1;
  const show = (item, i) => html`<${Item} key=${i} item=${item} />`;

  return html`<section class="chat">
    <nav>
      <select aria-label="Conversation" value=${id || ""} onChange=${e => open(+e.target.value || null)}>
        <option value="">new conversation</option>
        ${id && !list.chats.some(c => c.id === id) && html`<option value=${id}>current</option>`}
        ${list.chats.map(c => html`<option key=${c.id} value=${c.id}>${c.busy ? "● " : ""}${c.title}</option>`)}
      </select>
      <button onClick=${() => open(null)} disabled=${!id}>new</button>
    </nav>
    <div class="log" ref=${log} onScroll=${e => {
      const el = e.currentTarget;
      pinned.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
    }}>
      ${!chat.items.length && !chat.busy && html`<p class="hint">Ask about the project, or for work to hand to the agents.
        <br />${list.cwd}</p>`}
      ${chat.items.slice(0, cut).map(show)}
      ${(chat.log || []).map((line, i) => html`<div class="step" key=${"l" + i}>${withTasks(line, onTask)}</div>`)}
      ${chat.items.slice(cut).map((item, i) => show(item, cut + i))}
      ${chat.live && html`<${Markdown} text=${chat.live} />`}
      ${chat.approval && html`<div class="approval" role="alertdialog" aria-label="Approval">
        <pre>${chat.approval.question}</pre>
        <button class="allow" onClick=${() => answer(true)}>Allow</button>
        <button onClick=${() => answer(false)}>Deny</button>
      </div>`}
      ${chat.busy && !chat.approval && !chat.live && html`<div class="step pulse">working...</div>`}
      ${chat.error && html`<div class="problem">${chat.error}</div>`}
    </div>
    ${(problem || (!current && list.problem)) && html`<div class="problem notice">${problem || list.problem}</div>`}
    <form onSubmit=${e => { e.preventDefault(); send(); }}>
      <textarea aria-label="Message" rows="3" placeholder="Message (Enter sends, Shift+Enter breaks the line)" value=${draft}
        onInput=${e => setDraft(e.target.value)}
        onKeyDown=${e => { if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); send(); } }} />
      <div class="row">
        <input aria-label="Model" list="models" placeholder=${current || "provider/model"} value=${model}
          onInput=${e => setModel(e.target.value)} />
        <datalist id="models">${models.map(m => html`<option key=${m} value=${m} />`)}</datalist>
        ${chat.busy ? html`<button type="button" onClick=${() => act(`/api/chats/${id}/cancel`, {})}>Stop</button>`
          : html`<button disabled=${!draft.trim() || sending}>Send</button>`}
      </div>
    </form>
  </section>`;
}
