// The workers of a conversation in a column beside it, in Focus mode and in the window over the canvas.
import { html, useEffect, useRef, useState } from "./vendor/preact.js";
import { ClosedButton, Countdown, isLeaving } from "./closed.js";
import { openContextMenu, taskMenuItems } from "./contextmenu.js";
import { Svg } from "./theme.js";
import { Icon, measures, notice, shortModel, taskColor } from "./canvas.js";

const FOLD = "fold workers";
const working = t => t.status === "running" || t.status === "queued";

function Worker({ task: t, now, selected, act, onOpen }) {
  const live = working(t), ended = !live && t.status !== "succeeded"; // told in words, not by color alone
  const prompt = (t.prompt || "").trim().replace(/\s+/g, " ");
  const again = what => { onOpen(t.id); act.again(t.id, what); };
  const row = useRef();
  useEffect(() => { if (selected) row.current.scrollIntoView({ block: "nearest", inline: "nearest" }); }, [selected]);
  return html`<button ref=${row} type="button" class=${"worker-row" + (selected ? " active" : "") + (isLeaving(t) ? " leaving" : "")}
    style=${{ "--state": taskColor(t) }} aria-pressed=${selected}
    title=${`${t.agent} #${t.id}${t.model ? " · " + t.model : ""} · ${t.status} · ${measures(t, now)}\n\n${t.prompt || ""}`}
    onClick=${() => selected ? act.select(null) : onOpen(t.id)}
    onContextMenu=${e => openContextMenu(e, taskMenuItems(t, {
      onOpen: () => onOpen(t.id),
      onCancel: () => act.cancelTask(t.id),
      onRepeat: () => again("repeat"),
      onContinue: () => again("continue"),
      onClose: () => act.closeTask(t.id),
      onDelete: () => act.removeTask(t.id),
    }))}>
    <span class=${"focus-task-dot" + (t.status === "running" ? " live" : "")}></span>
    <span class="worker-prompt">${prompt || `${t.agent} #${t.id}`}</span>
    <span class="worker-who">${t.agent} #${t.id}${t.model ? " · " + shortModel(t.model) : ""}</span>
    <span class="worker-measures">${measures(t, now)}</span>
    <span class="worker-meta">
      <span class=${ended ? "g-task-end" : ""}>${notice(t) || t.status}</span>
      ${t.closes_at && html`<span class="worker-time"><${Countdown} at=${t.closes_at} /></span>`}
    </span>
  </button>`;
}

// act: select, again, cancelTask, closeTask, removeTask. onOpen shows the panel of a worker.
export function WorkersColumn({ tasks, closed, now, selected, act, onOpen, onClosed }) {
  const [open, setOpen] = useState(localStorage.getItem(FOLD) !== "1");
  if (!tasks.length && !closed) return null;
  const toggle = () => { localStorage.setItem(FOLD, open ? "1" : "0"); setOpen(!open); };
  const busy = tasks.filter(working).length;
  const count = `${tasks.length} worker${tasks.length === 1 ? "" : "s"}${busy ? `, ${busy} working` : ""}`;
  return html`<section class=${"workers" + (open ? "" : " folded")} aria-label="Workers of this conversation">
    <div class="workers-head">
      <${Icon} cls="head-btn" label=${(open ? "Hide the workers" : "Show the workers") + " (" + count + ")"} onClick=${toggle}>
        <${Svg} name=${open ? "chevron-right" : "agents"} size=${15} />
      </${Icon}>
      ${open && html`<h3>Workers</h3>`}
      <span class="workers-count" title=${count}>${busy > 0 && html`<i class="dot" />`}${tasks.length}</span>
    </div>
    ${open && html`<div class="workers-list">
      ${[...tasks].sort((a, b) => b.id - a.id).map(t => html`<${Worker} key=${t.id} task=${t} now=${now}
        selected=${selected === "task:" + t.id} act=${act} onOpen=${onOpen} />`)}
      <${ClosedButton} n=${closed} onClick=${onClosed} />
    </div>`}
  </section>`;
}
