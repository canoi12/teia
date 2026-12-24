// The conversations of one project. Polls quickly while mico works, slowly when idle.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { Markdown } from "./markdown.js";

const BUSY_MS = 250, IDLE_MS = 2000, LIST_MS = 3000;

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
  const failed = (item.result || "").startsWith("error: ");
  return html`<details class=${"tool" + (failed ? " bad" : "")}>
    <summary><b>${item.name}</b> ${summary(item)} ${item.result === undefined ? (busy ? "..." : "interrupted") : failed ? "failed" : ""}</summary>
    <pre>${item.args}</pre>${item.result !== undefined && html`<pre>${item.result}</pre>`}
  </details>`;
}

const EMPTY = { items: [] };
const MARK = { waiting: "! ", busy: "● " };

function Projects({ projects, project, onProject, onProblem }) {
  const [adding, setAdding] = useState(false);
  const add = async e => {
    e.preventDefault();
    try {
      const { id } = await api("/api/projects", { path: new FormData(e.currentTarget).get("path").trim() });
      setAdding(false);
      onProblem("");
      onProject(id);
    } catch (err) {
      onProblem(err.message);
    }
  };
  if (adding) return html`<form class="add" onSubmit=${add}>
    <input name="path" aria-label="Project directory" placeholder="/full/path/of/the/project" autofocus />
    <button>Add</button>
    <button type="button" onClick=${() => { setAdding(false); onProblem(""); }}>Cancel</button>
  </form>`;
  return html`<nav>
    <select aria-label="Project" value=${project || ""} onChange=${e => onProject(+e.target.value)}>
      ${!project && html`<option value="">no project yet</option>`}
      ${projects.map(p => html`<option key=${p.id} value=${p.id} title=${p.path}>${MARK[p.activity] || ""}${p.path.split("/").pop() || p.path} - ${p.path}</option>`)}
    </select>
    <button onClick=${() => setAdding(true)}>add project</button>
  </nav>`;
}

// id is the open conversation, or null for a new one; the page owns it, so a task can open it too.
export function Chat({ projects, defaults, project, onProject, id, setId, onTask }) {
  const [chats, setChats] = useState([]);
  const [chat, setChat] = useState(EMPTY);
  const [model, setModel] = useState("");
  const [models, setModels] = useState([]);
  const [draft, setDraft] = useState("");
  const [problem, setProblem] = useState("");
  const [round, setRound] = useState(0); // restarts polling right after an action
  const [sending, setSending] = useState(false);
  const log = useRef(), pinned = useRef(true), known = useRef({});

  // The list also changes on its own: other conversations go on working.
  useEffect(() => {
    if (!project) return;
    let timer, stopped = false;
    const load = async () => {
      try {
        const r = await api(`/api/projects/${project}/chats`);
        if (!stopped) setChats(r.chats);
      } catch (e) {
        if (!stopped) setProblem(e.message);
      }
      if (!stopped) timer = setTimeout(load, LIST_MS);
    };
    load();
    return () => { stopped = true; clearTimeout(timer); };
  }, [project, id, chat.busy]);
  useEffect(() => {
    let timer;
    const load = () => api("/api/models").then(r => { setModels(r.models); if (r.loading) timer = setTimeout(load, 700); }, () => {});
    load();
    return () => clearTimeout(timer);
  }, []);

  useEffect(() => {
    known.current = {};
    pinned.current = true;
    setChat(EMPTY); setProblem(""); setModel("");
  }, [project, id]);
  useEffect(() => {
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
    if (!draft.trim() || chat.busy || sending || !project) return;
    setSending(true);
    pinned.current = true;
    known.current = {};
    const r = await act(id ? `/api/chats/${id}` : `/api/projects/${project}/chats`, { text: draft, model: model || undefined });
    if (r) { setDraft(""); setModel(""); if (!id) setId(r.id); }
    setSending(false);
  };
  const answer = allow => act(`/api/chats/${id}/approve`, { approval: chat.approval.id, allow });
  const current = chat.model || defaults.model;
  // Progress of the current turn goes with its tool calls, before the answer that follows them.
  const cut = chat.items.findLastIndex(i => i.role !== "assistant") + 1;
  const show = (item, i) => html`<${Item} key=${i} item=${item} busy=${chat.busy} />`;

  return html`<section class="chat">
    <${Projects} projects=${projects} project=${project} onProject=${onProject} onProblem=${setProblem} />
    <nav>
      <select aria-label="Conversation" value=${id || ""} onChange=${e => setId(+e.target.value || null)}>
        <option value="">new conversation</option>
        ${id && !chats.some(c => c.id === id) && html`<option value=${id}>current</option>`}
        ${chats.map(c => html`<option key=${c.id} value=${c.id}>${MARK[c.activity] || ""}${c.title}</option>`)}
      </select>
      <button onClick=${() => setId(null)} disabled=${!id}>new</button>
    </nav>
    <div class="log" ref=${log} onScroll=${e => {
      const el = e.currentTarget;
      pinned.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
    }}>
      ${!chat.items.length && !chat.busy && html`<p class="hint">Ask about the project, or for work to hand to the agents.
        ${!project && html`<br />Add the directory of a project to start.`}</p>`}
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
    ${(problem || (!current && defaults.problem)) && html`<div class="problem notice">${problem || defaults.problem}</div>`}
    <form onSubmit=${e => { e.preventDefault(); send(); }}>
      <textarea aria-label="Message" rows="3" placeholder="Message (Enter sends, Shift+Enter breaks the line)" value=${draft}
        onInput=${e => setDraft(e.target.value)}
        onKeyDown=${e => { if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); send(); } }} />
      <div class="row">
        <input aria-label="Model" list="models" placeholder=${current || "provider/model"} value=${model}
          onInput=${e => setModel(e.target.value)} />
        <datalist id="models">${models.map(m => html`<option key=${m} value=${m} />`)}</datalist>
        ${chat.busy ? html`<button type="button" onClick=${() => act(`/api/chats/${id}/cancel`, {})}>Stop</button>`
          : html`<button disabled=${!draft.trim() || sending || !project}>Send</button>`}
      </div>
    </form>
  </section>`;
}
