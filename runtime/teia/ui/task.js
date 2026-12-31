// The panel of a task: what it did, and starting it again or going on from it.
import { WorkerPickAsk, WorkersForm } from "./extensions.js";
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { callsText, costText, effortText, formatTokens, silent, shortModel, timeText } from "./canvas.js";
import { FileTree } from "./filetree.js";
import { highlightLine, langFromPath } from "./highlight.js";

export const active = t => t.status === "running" || t.status === "queued";

const estimated = t => "estimated by teia from published API prices" + (t.tokens_cached === undefined ? "; at most, as the cached part is not known" : "");

// What a worker took of the model: how full its context is, its tokens and its cost. What is not known is said.
function WorkerUse({ task: t }) {
  const share = t.context_used !== undefined && t.context_size ? Math.min(100, t.context_used * 100 / t.context_size) : null;
  const nothing = active(t) ? "not told yet" : "no data";
  return html`<dl class="task-use">
    <div><dt>Context</dt><dd title="What it holds after the last call to the model">${t.context_used === undefined ? nothing : html`
      ${share != null && html`<span class="ctx-mini" aria-hidden="true"><i style=${{ width: share + "%" }} /></span>`}
      ${formatTokens(t.context_used)}${share == null ? " · size not known" : ` of ${formatTokens(t.context_size)} (${share > 0 && share < 1 ? "<1" : Math.round(share)}%)`}`}</dd></div>
    <div><dt>Tokens</dt><dd>${t.tokens_in === undefined ? nothing : html`${formatTokens(t.tokens_in)} in${
      t.tokens_cached > 0 ? ` (${formatTokens(t.tokens_cached)} from cache)` : ""} · ${t.tokens_out === undefined ? "out not told" + (active(t) ? " yet" : "") : formatTokens(t.tokens_out) + " out"}`}</dd></div>
    <div><dt>Cost</dt><dd>${costText(t) || nothing}${costText(t) && html` <small>${t.cost_usd !== undefined ? "told by " + t.agent : estimated(t)}</small>`}</dd></div>
  </dl>`;
}

// The answers to a question of a conversation: those the agent gave, or Allow and Deny. partial: the question is
// not all on screen, so it can only be denied or opened. form: the question of an extension, answered with what the
// user chose. onAnswer(allow, option, picks) resolves to false if it failed. catalog and refreshModels may be
// missing: the forms then list the agents of the question and the models of each agent alone.
export function ApprovalButtons({ options, form, partial, onAnswer, onOpen, catalog, refreshModels }) {
  const [busy, setBusy] = useState(false);
  const answer = async (allow, option, picks) => {
    setBusy(true);
    if (!await onAnswer(allow, option, picks)) setBusy(false);
  };
  if (form && !partial) {
    return form.type === "worker-pick"
      ? html`<${WorkerPickAsk} form=${form} catalog=${catalog} refreshModels=${refreshModels} busy=${busy}
          onAnswer=${(allow, picks) => answer(allow, undefined, picks)} />`
      : html`<${WorkersForm} form=${form} busy=${busy} onAnswer=${(allow, picks) => answer(allow, undefined, picks)} />`;
  }
  const named = !partial && Array.isArray(options) && options.length > 0;
  return html`<div class="approval-actions">
    ${named ? options.map(opt => {
      const kind = opt.kind || "";
      const cls = kind.startsWith("allow") ? "allow" : kind.startsWith("reject") ? "danger-outline" : "";
      return html`<button type="button" key=${opt.id} class=${cls} disabled=${busy}
        onClick=${() => answer(!kind.startsWith("reject"), opt.id)}>${opt.label}</button>`;
    }) : html`${partial ? html`<button type="button" onClick=${onOpen}>Open the conversation</button>`
      : html`<button type="button" class="allow" disabled=${busy} onClick=${() => answer(true)}>Allow</button>`}
      <button type="button" disabled=${busy} onClick=${() => answer(false)}>Deny</button>`}
  </div>`;
}

// What a worker asks in the middle of its work, for its panel and for the inbox.
export function WorkerQuestion({ task, act }) {
  const [busy, setBusy] = useState(false);
  const { id, question, limit, more } = task.ask;
  useEffect(() => setBusy(false), [id]);
  const answer = async (allow, unlimited) => {
    setBusy(true);
    if (!await act.answerTask(task.id, { question: id, allow, ...(unlimited ? { unlimited } : {}) })) setBusy(false);
  };
  return html`<div class="approval" role="group" aria-label=${`Question of ${task.agent} #${task.id}`}>
    <pre>${question}</pre>
    <div class="approval-actions">
      <button type="button" class="allow" disabled=${busy} onClick=${() => answer(true)}>${limit ? "Continue" : "Allow"}</button>
      ${limit && html`<button type="button" disabled=${busy} title="Do not ask about steps again in this task" onClick=${() => answer(true, true)}>Continue without a limit</button>`}
      <button type="button" disabled=${busy} onClick=${() => answer(false)}>${limit ? "Stop" : "Deny"}</button>
      ${more > 0 && html`<small class="muted">${more} more after this</small>`}
    </div>
  </div>`;
}

// Details of the selected task; polls every 900ms while running and refreshes on state changes.
function useDetail(task) {
  const [detail, setDetail] = useState(null);
  const running = task.status === "running";
  const version = `${task.id} ${task.status} ${task.model || ""} ${task.changes || ""}`;
  useEffect(() => {
    let stale = false, timer;
    const load = async () => {
      try {
        const d = await api("/api/tasks/" + task.id);
        if (!stale) setDetail(d);
      } catch {}
      if (!stale && running) timer = setTimeout(load, 900);
    };
    load();
    return () => { stale = true; clearTimeout(timer); };
  }, [version]);
  return detail && detail.id === task.id ? detail : null;
}

const Section = ({ title, text }) => text ? html`<h3>${title}</h3><pre>${text}</pre>` : null;

const kind = l => /^(diff |index |--- |\+\+\+ |new file|deleted file|old mode|new mode|similarity|rename )/.test(l) ? "file"
  : l[0] === "+" ? "add" : l[0] === "-" ? "del" : l[0] === "@" ? "at" : "";
const diffGitPath = line => {
  const rest = line.slice(11);
  const half = (rest.length - 3) / 2;
  if (rest.length > 3 && (rest.length - 3) % 2 === 0 && rest.slice(half, half + 3) === " b/" && rest.slice(0, half) === rest.slice(half + 3)) {
    return rest.slice(0, half);
  }
  const idx = rest.lastIndexOf(" b/");
  return idx >= 0 ? rest.slice(idx + 3) : rest;
};

// Neighbour lines of the same kind share an element: a long diff would be thousands.
function Diff({ text }) {
  const parts = [];
  const canHighlight = text.length <= 60000;
  let curLang = null;
  for (const l of text.split("\n")) {
    if (canHighlight) {
      if (l.startsWith("diff --git ")) curLang = langFromPath(diffGitPath(l));
      else if (l.startsWith("+++ b/")) curLang = langFromPath(l.slice(6));
    }
    const k = kind(l);
    let last = parts[parts.length - 1];
    if (!last || last.k !== k) {
      last = { k, nodes: [] };
      parts.push(last);
    }
    if (canHighlight && curLang && (k === "add" || k === "del" || (k === "" && l[0] === " "))) {
      last.nodes.push(l[0]);
      const hi = highlightLine(l.slice(1), curLang);
      if (Array.isArray(hi)) last.nodes.push(...hi);
      else if (hi) last.nodes.push(hi);
      last.nodes.push("\n");
    } else {
      last.nodes.push(l + "\n");
    }
  }
  return html`<pre class="diff">${parts.map((p, i) => html`<span key=${i} class=${p.k}>${p.nodes}</span>`)}</pre>`;
}

export function parseDiff(text) {
  if (!text) return [];
  const files = [];
  let cur = null, inHunk = false, lines = [];
  const flush = () => {
    if (!cur) return;
    cur.patch = lines.join("\n");
    if (!cur.path) cur.path = cur.headerPath || "unknown";
    delete cur.headerPath;
    files.push(cur);
  };
  for (const line of text.split("\n")) {
    if (line.startsWith("diff --git ")) {
      flush();
      inHunk = false;
      lines = [line];
      const headerPath = diffGitPath(line);
      cur = { path: "", headerPath, added: 0, removed: 0, status: "modified", patch: "" };
      continue;
    }
    if (!cur) continue;
    lines.push(line);
    if (line.startsWith("@@ ")) { inHunk = true; continue; }
    if (!inHunk) {
      if (line.startsWith("new file mode ")) cur.status = "new";
      else if (line.startsWith("deleted file mode ")) cur.status = "deleted";
      else if (line.startsWith("rename from ") || line.startsWith("rename to ")) {
        if (cur.status === "modified") cur.status = "renamed";
        if (line.startsWith("rename to ")) cur.path = line.slice(10);
      } else if (line.startsWith("+++ b/")) cur.path = line.slice(6);
      else if (line.startsWith("--- a/") && !cur.path) cur.path = line.slice(6);
    } else {
      if (line[0] === "+") cur.added++;
      else if (line[0] === "-") cur.removed++;
    }
  }
  flush();
  return files;
}

const ACTIVITY_KINDS = new Set(["edit", "cmd", "read", "text", "error"]);
const kindClass = k => ACTIVITY_KINDS.has(k) ? k : "read";

const formatBody = s => {
  if (typeof s !== "string") return s == null ? "" : String(s);
  const t = s.trimStart();
  if (t.startsWith("{") || t.startsWith("[")) {
    try { return JSON.stringify(JSON.parse(t), null, 2); } catch {}
  }
  return s;
};

const formatDuration = ev => {
  if (!ev.started_at || !ev.at || ev.at <= ev.started_at) return null;
  const ms = ev.at - ev.started_at;
  return ms < 1000 ? `${ms}ms` : `${(ms / 1000).toFixed(1)}s`;
};

const ActivitySection = ({ label, text }) => html`<div class="activity-section">
  <div class="activity-label">${label}</div>
  <pre class="activity-pre">${text}</pre>
</div>`;

// what: "repeat" or "continue"
function Again({ task, what, onStart, onCancel }) {
  const [prompt, setPrompt] = useState("");
  const [edit, setEdit] = useState(task.mode === "edit");
  const [note, setNote] = useState("");
  const [busy, setBusy] = useState(false);
  const first = useRef();
  useEffect(() => { first.current.focus(); }, []);
  const start = async e => {
    e.preventDefault();
    setBusy(true);
    try {
      onStart((await api(`/api/tasks/${task.id}/${what}`, what === "repeat" ? {} : { prompt, mode: edit ? "edit" : "read" })).id);
    } catch (err) {
      setNote(err.message);
      setBusy(false);
    }
  };
  return html`<form class="fields again" onSubmit=${start}>
    ${what === "repeat"
      ? html`<p>Start ${task.agent} again with the same prompt${task.mode === "edit" ? ". It may edit files in this directory:" : ", only to read, in:"}</p><pre>${task.cwd}</pre>`
      : html`<label>what to do next, in the same session<textarea ref=${first} rows="4" value=${prompt} onInput=${e => setPrompt(e.currentTarget.value)} /></label>
        <label class="check"><input type="checkbox" checked=${edit} onChange=${e => setEdit(e.currentTarget.checked)} />it may edit files</label>`}
    <div class="row"><button ref=${what === "repeat" ? first : null} disabled=${busy || what === "continue" && !prompt.trim()}>${what === "repeat" ? "Repeat" : "Continue"}</button>
      <button type="button" onClick=${onCancel}>Cancel</button><small class="problem">${note}</small></div>
  </form>`;
}

export function TaskPanel({ task, now, what, act, onChat, onClose, inline = false, onExpandSide }) {
  const detail = useDetail(task, now);
  const t = { ...task, ...detail, prompt: detail ? detail.prompt : task.prompt };
  const activity = t.activity || [];
  const files = parseDiff(t.diff);
  const startedActive = useRef(active(task));
  const [picked, setPicked] = useState(null);
  const [selectedFile, setSelectedFile] = useState(null);
  const [removing, setRemoving] = useState(false);
  const [expanded, setExpanded] = useState({});
  const listRef = useRef();
  const pinnedRef = useRef(true);

  useEffect(() => { setRemoving(false); setExpanded({}); setSelectedFile(null); }, [task.id]);

  const hasDiff = files.length > 0 || (t.changes && t.changes !== "no files changed");
  const tab = picked || (startedActive.current ? "activity" : hasDiff ? "files" : "details");
  const activeFile = selectedFile && files.find(f => f.path === selectedFile);
  const lastEv = activity[activity.length - 1];

  useEffect(() => {
    const el = listRef.current;
    if (el && pinnedRef.current && tab === "activity") {
      el.scrollTop = el.scrollHeight;
    }
  }, [activity.length, tab, lastEv && lastEv.status, lastEv && lastEv.detail]);

  const onScroll = () => {
    const el = listRef.current;
    if (!el) return;
    pinnedRef.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
  };

  const untold = active(t) ? "not told yet" : "not told by " + t.agent;
  const status = [t.status, "time: " + timeText(t, now), t.mode && "mode: " + t.mode, t.model && "model: " + t.model,
    "effort: " + effortText(t), "model calls: " + (t.requests === undefined ? untold : t.requests),
    "cost: " + (t.cost_usd !== undefined ? `${costText(t)}, told by ${t.agent}` : t.cost_estimated !== undefined ? `${costText(t)}, ${estimated(t)}` : untold),
    "tokens in: " + (t.tokens_in ?? untold), "tokens in, from cache: " + (t.tokens_cached ?? untold), "tokens out: " + (t.tokens_out ?? untold),
    "context: " + (t.context_used ?? untold), "context size: " + (t.context_size ?? untold), t.cwd].filter(Boolean).join("\n");

  const body = html`
    ${!inline && html`<h2>
      <span class="task-panel-title">
        <span class="task-panel-id">#${t.id} ${t.agent}</span>
        <span class=${"task-panel-model" + (t.model ? "" : " muted")} title=${t.model || "Agent default model"}>
          ${t.model ? shortModel(t.model) : "default"}
        </span>
      </span>
      <button class="icon" aria-label="Close the details" onClick=${onClose}>×</button>
    </h2>`}
    <p class="task-measures">${[effortText(t), t.started_at && timeText(t, now), callsText(t) || !active(t) && "model calls not told"].filter(Boolean).join(" · ")}</p>
    <${WorkerUse} task=${t} />
    ${task.ask && html`<${WorkerQuestion} task=${task} act=${act} />`}
    ${task.quiet && html`<p class="quiet">${silent(task)}. It may be stuck, or thinking for long.</p>`}
    <div class="row">
      ${active(task) ? html`<button class="danger" onClick=${() => act.cancelTask(task.id)}>Cancel this task</button>`
        : html`<button onClick=${() => act.again(task.id, "repeat")}>Repeat</button>
          ${task.session_id && html`<button onClick=${() => act.again(task.id, "continue")}>Continue</button>`}
          ${removing
            ? html`<button class="danger" onClick=${async () => { if (await act.removeTask(task.id)) onClose(); else setRemoving(false); }}>Delete #${task.id}</button>
              <button onClick=${() => setRemoving(false)}>Cancel</button>`
            : html`<button class="danger" onClick=${() => setRemoving(true)}>Remove</button>`}
          ${task.closed === 1 ? html`<button title="Back on the canvas until you close it" onClick=${() => act.reopenTask(task.id)}>Bring back</button>`
            : html`<button title="Off the canvas; the answer and the diff are kept" onClick=${() => act.closeTask(task.id)}>Close worker</button>`}`}
      ${task.chat_id && html`<button onClick=${() => onChat(task)}>Go to its conversation</button>`}
    </div>
    ${what && detail && !active(task) && html`<${Again} key=${what} task=${t} what=${what} onStart=${act.started} onCancel=${() => act.again(task.id, null)} />`}
    <div class="task-tabs" role="tablist">
      <button role="tab" aria-selected=${tab === "activity"} class=${"task-tab" + (tab === "activity" ? " active" : "")}
        onClick=${() => setPicked("activity")}>
        ${active(task) && html`<i class="dot"></i>`}Activity${activity.length > 0 ? ` (${activity.length})` : ""}
      </button>
      <button role="tab" aria-selected=${tab === "files"} class=${"task-tab" + (tab === "files" ? " active" : "")}
        onClick=${() => setPicked("files")}>
        Files${files.length > 0 ? ` (${files.length})` : ""}${t.live_diff && html`<span class="live-tag">live</span>`}
      </button>
      <button role="tab" aria-selected=${tab === "details"} class=${"task-tab" + (tab === "details" ? " active" : "")}
        onClick=${() => setPicked("details")}>Details</button>
    </div>
    ${tab === "activity" && html`<div class="activity-list" ref=${listRef} onScroll=${onScroll}>
      ${activity.length === 0
        ? html`<p class="hint">${active(task) ? "Waiting for agent activity..." : "No structured activity recorded."}${t.events && t.events.length ? " Inspect Details → raw output (tail) for logs." : ""}</p>`
        : activity.map((ev, i) => {
          const key = ev.id || i;
          const isOpen = !!expanded[key];
          const dur = formatDuration(ev);
          const textBody = ev.input || ev.detail;
          return html`<div key=${key} class=${"activity-item" + (isOpen ? " open" : "")}>
            <button type="button" class="activity-head" aria-expanded=${isOpen}
              onClick=${() => setExpanded(prev => ({ ...prev, [key]: !prev[key] }))}>
              <span class="activity-caret" aria-hidden="true">${isOpen ? "▾" : "▸"}</span>
              <span class=${"kind-badge kind-" + kindClass(ev.kind)}>${ev.kind || "tool"}</span>
              <b class="activity-title">${ev.title || ""}</b>
              ${ev.detail && html`<code class="activity-detail" title=${ev.detail}>${ev.detail}</code>`}
              ${dur && html`<span class="activity-dur">${dur}</span>`}
              <span class="activity-state">
                ${ev.status === "running" ? html`<i class="dot" title="running"></i>`
                  : ev.status === "error" ? html`<span class="activity-status error" title="error">!</span>`
                  : html`<span class="activity-status done" title="done">✓</span>`}
              </span>
            </button>
            ${isOpen && html`<div class="activity-body">
              ${ev.kind === "text"
                ? (textBody ? html`<${ActivitySection} label="Response" text=${textBody} />`
                  : html`<p class="hint">No additional details recorded.</p>`)
                : (ev.detail || ev.input || ev.output) ? html`
                  ${ev.detail && (!ev.input || !String(ev.input).includes(ev.detail)) && html`<${ActivitySection} label="Detail" text=${ev.detail} />`}
                  ${ev.input && html`<${ActivitySection} label="Input" text=${formatBody(ev.input)} />`}
                  ${ev.output && html`<${ActivitySection} label=${ev.status === "error" ? "Error" : "Output"} text=${formatBody(ev.output)} />`}
                ` : html`<p class="hint">No additional details recorded.</p>`}
            </div>`}
          </div>`;
        })}
    </div>`}
    ${tab === "files" && html`<div class="files-tab">
      ${t.changes && html`<p class="changes-summary" title="Compares the repository before and after the task, so it includes whatever else changed there meanwhile">${t.changes}${t.live_diff ? " (live)" : " in the repository while it ran"}</p>`}
      ${files.length > 0 ? html`
        <${FileTree} files=${files} selectedPath=${selectedFile}
          onSelect=${f => setSelectedFile(f ? f.path : null)} allLabel="All files" />
        <${Diff} text=${activeFile ? activeFile.patch : t.diff} />
      ` : t.diff ? html`<${Diff} text=${t.diff} />`
        : html`<p class="hint">${t.mode === "read" ? "Read-only task" : active(task) ? "Waiting for file changes..." : "No files changed."}</p>`}
    </div>`}
    ${tab === "details" && html`<div class="details-tab">
      <${Section} title="status" text=${status} />
      <${Section} title="prompt" text=${t.prompt} />
      <${Section} title="answer" text=${t.text} />
      <${Section} title="error" text=${t.error} />
      ${t.events && t.events.length > 0 && html`<details class="raw-events">
        <summary>raw output (tail)</summary>
        <pre>${t.events.map(e => `${e.stream}  ${e.line}`).join("\n")}</pre>
      </details>`}
    </div>`}
  `;
  return inline
    ? html`<div class="task-panel task-panel-inline">${body}</div>`
    : html`<aside class="wide task-panel">${body}</aside>`;
}
