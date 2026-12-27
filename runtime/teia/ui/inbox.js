// What waits for the user, in every workspace: questions of the agents and of their workers, and workers that failed.
import { html, useRef, useState } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { CloseIcon, nameOf } from "./canvas.js";
import { usePopoverClose } from "./picker.js";
import { ApprovalButtons, WorkerQuestion } from "./task.js";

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

const taskName = t => (t.prompt || "").trim() || `${t.agent} #${t.id}`;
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

// onGo(workspace, what) shows an item; onClose(ids) closes workers.
export function Inbox({ home, tasks, now, current, act, onGo, onClose }) {
  const [open, setOpen] = useState(false);
  const root = useRef();
  usePopoverClose(open, setOpen, root);
  const asks = home.active.filter(a => a.activity === "waiting").map(a => ({ ...a, at: a.since }))
    .concat(tasks.filter(t => t.ask).map(t => ({ ...t, task: t, at: t.ask.at }))).sort((a, b) => a.at - b.at); // the longest wait first
  const broken = tasks.filter(failed).sort((a, b) => b.id - a.id);
  const total = asks.length + broken.length;
  const label = [asks.length && `${asks.length} need${asks.length === 1 ? "s" : ""} your answer`, broken.length && `${broken.length} failed`].filter(Boolean).join(", ");
  const go = (place, what) => { setOpen(false); onGo(place.workspace, { board: place.board, ...what }); };
  const goTask = (t, place) => go(place, { task: t.id, chat: place.board ? t.chat_id : null, title: "", cwd: t.cwd });
  return html`<div class="inbox" ref=${root}>
    <button type="button" class=${"inbox-btn" + (open ? " open" : "") + (asks.length ? " waiting" : broken.length ? " failed" : "")}
      aria-haspopup="dialog" aria-expanded=${open} aria-label=${"Inbox: " + (label || "nothing waits for you")} title=${"Inbox: " + (label || "nothing waits for you")}
      onClick=${() => setOpen(o => !o)}><${Svg} name="inbox" size=${16} />${asks.length ? html`<span>${label}</span>` : total > 0 && html`<span>${total}</span>`}</button>
    ${open && html`<div class="inbox-menu" role="dialog" aria-label="Inbox">
      ${!total && html`<p class="hint">Nothing waits for you.</p>`}
      ${asks.length > 0 && html`<h3>Needs your answer</h3>
        <ul>${asks.map(a => {
          const place = placeOf(a, home, current), t = a.task;
          if (t) return html`<${Row} key=${"task" + t.id} state="var(--other)" place=${taskPlace(t, place)} what=${taskName(t)} at=${a.at} now=${now}
            onOpen=${() => goTask(t, place)}><${WorkerQuestion} task=${t} act=${act} /></${Row}>`;
          const show = () => go(place, { chat: a.chat, title: a.title, cwd: a.cwd });
          return html`<${Row} key=${a.chat} state="var(--other)" place=${place.name} what=${a.title} at=${a.at} now=${now} onOpen=${show}>
            <div key=${a.approval} class="approval" role="group" aria-label=${"Question of " + a.title}>
              <pre tabindex="0">${a.question}</pre>
              ${a.cut && html`<small class="muted">This question is too long to show whole here. Open the conversation to allow it.</small>`}
              <${ApprovalButtons} options=${a.options} partial=${a.cut} onOpen=${show}
                onAnswer=${(allow, option) => act.answerChat(a.chat, { approval: a.approval, allow, ...(option === undefined ? {} : { option }) })} />
            </div>
          </${Row}>`;
        })}</ul>`}
      ${broken.length > 0 && html`<h3>Failed workers${broken.length > 1 && html`<button type="button" class="link" onClick=${() => onClose(broken.map(t => t.id))}>Close all</button>`}</h3>
        <ul>${broken.map(t => {
          const place = placeOf(t, home, current);
          return html`<${Row} key=${t.id} state="var(--failed)" place=${taskPlace(t, place)}
            what=${taskName(t)} detail=${t.error || t.status} at=${t.ended_at} now=${now}
            onOpen=${() => goTask(t, place)} onClose=${() => onClose([t.id])} />`;
        })}</ul>`}
    </div>`}
  </div>`;
}
