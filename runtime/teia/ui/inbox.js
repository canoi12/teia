// What waits for the user, in every workspace: questions of the agents and of their workers, and workers that failed.
import { html, useEffect, useRef, useState } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { CloseIcon, nameOf } from "./canvas.js";
import { usePopoverClose } from "./picker.js";
import { ApprovalButtons, WorkerQuestion } from "./task.js";
import { WorkflowAsk } from "./workflow.js";

const FINE = new Set(["queued", "running", "succeeded", "cancelled"]);
// A worker that was closed or brought back (closed is 1 or 0) has been seen already.
const failed = t => !FINE.has(t.status) && t.closed == null;

function ago(at, now) {
  const m = Math.floor((now - at) / 60000);
  return !at || !now ? "" : m < 1 ? "now" : m < 60 ? m + " min" : m < 1440 ? Math.floor(m / 60) + " h" : Math.floor(m / 1440) + " d";
}

// The workspace and the bot or project of an item. A task that no conversation started may be in several workspaces.
function placeOf(x, home, current) {
  const holds = w => w.projects.includes(x.project);
  const w = home.workspaces.find(w => w.id === x.workspace) || (current && holds(current) ? current : home.workspaces.find(holds)) || home.workspaces[0];
  const bot = w && w.bots.find(b => b.id === x.bot), project = home.projects.find(p => p.id === x.project);
  return {
    workspace: w && w.id,
    board: bot ? "bot:" + bot.id : project ? "project:" + project.id : null,
    name: [home.workspaces.length > 1 && w && w.name, bot ? bot.name : project && nameOf(project.path)].filter(Boolean).join(" / "),
  };
}

export const taskName = t => (t.prompt || "").trim() || `${t.agent} #${t.id}`;
const taskPlace = (t, place) => [`${t.agent} #${t.id}`, place.name].filter(Boolean).join(" · ");

// children: shown under the row.
function Row({ state, place, what, detail, at, now, onOpen, onClose, children }) {
  return html`<li class="inbox-row" style=${{ "--state": state }}>
    <button type="button" class="inbox-open" title=${detail || what} onClick=${onOpen}>
      <span class="focus-task-dot"></span>
      <span class="inbox-what">${what}</span>
      ${detail && html`<span class="inbox-detail">${detail}</span>`}
      <span class="inbox-meta"><span class="inbox-place">${place}</span><span class="inbox-time">${ago(at, now)}</span></span>
    </button>
    ${onClose && html`<button type="button" class="icon" title="Close: it leaves the canvas, and its answer is kept"
      aria-label="Close this worker" onClick=${onClose}><${CloseIcon} /></button>`}
    ${children}
  </li>`;
}

// What waits, for the list and for the notifications. An item: key, which no other ever has; task, chat, or flow and ask; at;
// place, its name; go, the workspace and what to show there.
export function inboxOf(home, tasks, current) {
  const taskItem = (t, kind, at) => {
    const place = placeOf(t, home, current);
    return { key: `task:${t.id}:${kind}:${at}`, task: t, at, place: taskPlace(t, place),
      go: { workspace: place.workspace, what: { board: place.board, task: t.id, chat: place.board ? t.chat_id : null, title: "", cwd: t.cwd } } };
  };
  const chatItem = a => {
    const item = { key: `chat:${a.chat}:${a.approval}:${a.since}`, chat: a, at: a.since };
    // The assistant of the editor is in no workspace: its conversation is in the floating panel.
    if (a.bot && a.bot === home.assistant) return { ...item, place: "Teia", go: { workspace: null, what: { assistant: a.chat } } };
    const place = placeOf(a, home, current);
    return { ...item, place: place.name,
      go: { workspace: place.workspace, what: { board: place.board, chat: a.chat, title: a.title, cwd: a.cwd } } };
  };
  const flowItem = (f, key, at, ask) => {
    const place = placeOf(f, home, current);
    return { key: `flow:${f.id}:${key}`, flow: f, ask, at, place: place.name, go: { workspace: place.workspace, what: { board: place.board, block: f.block } } };
  };
  const flows = home.flows || [];
  return {
    asks: home.active.filter(a => a.activity === "waiting").map(chatItem)
      .concat(tasks.filter(t => t.ask).map(t => taskItem(t, "ask" + t.ask.id, t.ask.at)),
        flows.flatMap(f => f.asks.map(a => flowItem(f, a.id, a.at, a)))).sort((a, b) => a.at - b.at), // the longest wait first
    broken: tasks.filter(failed).sort((a, b) => b.id - a.id).map(t => taskItem(t, "failed", t.ended_at)),
  };
}

// asks, broken: of inboxOf. show: a number that opens the list when it changes. onGo(workspace, what) shows an
// item; onClose(ids) closes workers.
export function Inbox({ asks, broken, now, show, act, onGo, onClose, catalog, refreshModels }) {
  const [open, setOpen] = useState(false);
  const root = useRef();
  usePopoverClose(open, setOpen, root);
  useEffect(() => { if (show) setOpen(true); }, [show]);
  const total = asks.length + broken.length;
  const label = [asks.length && `${asks.length} need${asks.length === 1 ? "s" : ""} your answer`, broken.length && `${broken.length} failed`].filter(Boolean).join(", ");
  const go = item => { setOpen(false); onGo(item.go.workspace, item.go.what); };
  return html`<div class="inbox" ref=${root}>
    <button type="button" class=${"inbox-btn" + (open ? " open" : "") + (asks.length ? " waiting" : broken.length ? " failed" : "")}
      aria-haspopup="dialog" aria-expanded=${open} aria-label=${"Inbox: " + (label || "nothing waits for you")} title=${"Inbox: " + (label || "nothing waits for you")}
      onClick=${() => setOpen(o => !o)}><${Svg} name="inbox" size=${16} />${asks.length ? html`<span>${label}</span>` : total > 0 && html`<span>${total}</span>`}</button>
    ${open && html`<div class="inbox-menu" role="dialog" aria-label="Inbox">
      ${!total && html`<p class="hint">Nothing waits for you.</p>`}
      ${asks.length > 0 && html`<h3>Needs your answer</h3>
        <ul>${asks.map(item => {
          const { key, task: t, chat: a, at, place } = item, open = () => go(item);
          if (item.flow) return html`<${Row} key=${key} state="var(--other)" place=${place} what=${item.flow.title} at=${at} now=${now}
            onOpen=${open}><${WorkflowAsk} flow=${item.flow} ask=${item.ask} act=${act} catalog=${catalog} refreshModels=${refreshModels} /></${Row}>`;
          if (t) return html`<${Row} key=${"task" + t.id} state="var(--other)" place=${place} what=${taskName(t)} at=${at} now=${now}
            onOpen=${open}><${WorkerQuestion} task=${t} act=${act} /></${Row}>`;
          return html`<${Row} key=${a.chat} state="var(--other)" place=${place} what=${a.title} at=${at} now=${now} onOpen=${open}>
            <div key=${key} class="approval" role="group" aria-label=${"Question of " + a.title}>
              <pre tabindex="0">${a.question}</pre>
              ${a.cut && html`<small class="muted">This question is too long to show whole here. Open the conversation to allow it.</small>`}
              <${ApprovalButtons} options=${a.options} form=${a.form} partial=${a.cut || !a.approval} onOpen=${open}
                catalog=${catalog} refreshModels=${refreshModels}
                onAnswer=${(allow, option, form) => act.answerChat(a.chat, { approval: a.approval, allow, option, form })} />
            </div>
          </${Row}>`;
        })}</ul>`}
      ${broken.length > 0 && html`<h3>Failed workers${broken.length > 1 && html`<button type="button" class="link" onClick=${() => onClose(broken.map(b => b.task.id))}>Close all</button>`}</h3>
        <ul>${broken.map(item => {
          const t = item.task;
          return html`<${Row} key=${t.id} state="var(--failed)" place=${item.place}
            what=${taskName(t)} detail=${t.error || t.status} at=${t.ended_at} now=${now}
            onOpen=${() => go(item)} onClose=${() => onClose([t.id])} />`;
        })}</ul>`}
    </div>`}
  </div>`;
}
