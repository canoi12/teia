// The place of the canvas when the active scene has a scene.js, which draws and moves the elements. This
// keeps what is common: labels, open windows, connecting and errors.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { openContextMenu } from "./contextmenu.js";
import { Countdown } from "./closed.js";
import { describeNode, edgeHue, isEdgeActive } from "./elements.js";
import { ActionPill, GraphNode, PlanPopover, buildGraph, canvasMenuItems, nodeMenuItems, openNode } from "./graph.js";
import { dropPart } from "./parts.js";
import { currentTheme, isLight, tint, useTheme } from "./theme.js";

const BARS = ".g-chat-inline-bar, .g-task-inline-bar, .g-bot-inline-bar, .g-proj-inline-bar, .g-widget-inline-bar, .g-block-inline-bar";
const UNMOVED = { x: 0, y: 0, z: 1 }, EDGE = 24, DROP = 90;

const memoryKey = workspaceId => `teia.scene.${currentTheme().scene}.${workspaceId}`;

function recall(key) {
  try { return JSON.parse(localStorage.getItem(key)) || {}; } catch { return {}; }
}

export function SceneView(props) {
  const {
    def, view, graphRef, workspaceId, bots, projects, tasks, chats, blocks, active, planRuns, saved, now, selected,
    expandedChats, expandedTasks, expandedBots, expandedProjects, expandedWidgets, expandedBlocks, hiddenArtifacts, closed,
    approvalMode, again, onChat, order, planPopoverBot, setPlanPopoverBot, defaults, catalog, refreshModels, act,
  } = props;
  const theme = useTheme();
  const stage = useRef(), world = useRef(), wireRef = useRef(), scene = useRef(null), latest = useRef(), places = useRef(new Map()), offsets = useRef(new Map());
  const [actionKey, setActionKey] = useState(null);
  const [ready, setReady] = useState(0); // how many scenes were created: each one needs its first update
  const { nodes, edges } = buildGraph({
    workspaceId, bots, projects, tasks, chats, blocks, active, planRuns, saved,
    expandedChats, expandedTasks, expandedBots, expandedProjects, expandedWidgets, expandedBlocks, hiddenArtifacts, closed,
  });
  latest.current = { nodes, act };

  // Everything that enters the scene goes through here: one that fails gives way to the canvas.
  const call = (name, ...args) => {
    const s = scene.current;
    if (!s || typeof s[name] !== "function") return undefined;
    try {
      return s[name](...args);
    } catch (e) {
      scene.current = null;
      dropPart("scene", def, e);
    }
  };
  const find = id => latest.current.nodes.find(n => n.key === id);

  const elements = nodes.map(n => ({ ...describeNode(n, actionKey || selected), parent: n.parent || null }));
  const byKey = new Map(nodes.map(n => [n.key, n]));
  const links = edges.filter(e => byKey.has(e.a) && byKey.has(e.b)).map(e => ({
    id: e.a + ">" + e.b, kind: (e.cls || "").split(" ")[0].replace(/-link$/, ""), from: e.a, to: e.b, active: isEdgeActive(e, byKey), hue: edgeHue(e, byKey),
  }));
  const state = JSON.stringify([elements, links]);

  useEffect(() => {
    const el = stage.current, key = memoryKey(workspaceId), reduced = matchMedia("(prefers-reduced-motion: reduce)");
    let raf = 0, last = 0, stopped = false;
    const teia = {
      open: id => { const n = find(id); if (n) openNode(n, latest.current.act, setActionKey, setPlanPopoverBot); },
      close: () => { setActionKey(null); setPlanPopoverBot(null); latest.current.act.select(null); },
      connect: (bot, project, on = true) => {
        const b = find(bot), p = find(project);
        if (b && b.kind === "bot" && p && p.kind === "project" && p.id > 0) latest.current.act.connect(b.id, p.id, on);
      },
      memory: recall(key),
      remember: value => { try { localStorage.setItem(key, JSON.stringify(value)); } catch {} },
      tint, isLight,
    };
    const size = () => { const r = el.getBoundingClientRect(); return [Math.max(1, Math.round(r.width)), Math.max(1, Math.round(r.height))]; };
    try {
      scene.current = def.create(el, teia);
      if (!scene.current || typeof scene.current.update !== "function" || typeof scene.current.at !== "function") {
        throw new Error("create() must return { update(elements, links), at(id), ... }");
      }
    } catch (e) {
      scene.current = null;
      dropPart("scene", def, e);
      return;
    }
    const mine = scene.current;
    call("resize", ...size());
    setReady(n => n + 1);

    const place = () => {
      const [w, h] = size(), at = new Map();
      for (const n of latest.current.nodes) {
        const p = call("at", n.key);
        if (scene.current !== mine) return;
        if (p && Number.isFinite(p.x) && Number.isFinite(p.y)) at.set(n.key, p);
      }
      places.current = at;
      let docked = 0;
      for (const box of world.current ? world.current.children : []) {
        const id = box.dataset.at, p = at.get(id);
        if (box.classList.contains("scene-label")) {
          box.hidden = !p || !!p.hidden;
          if (p) box.style.transform = `translate(${Math.round(p.x)}px, ${Math.round(p.y)}px) translate(-50%, 0)`;
          if (p) box.style.opacity = p.fade === undefined ? "" : p.fade;
          continue;
        }
        const card = box.firstElementChild;
        if (!card) continue;
        const cw = card.offsetWidth, ch = card.offsetHeight, off = offsets.current.get(id) || { x: 0, y: 0 };
        // Beside its element, or at the right of the scene, over it.
        const beside = mine.windows === "scene" && p;
        const x = beside ? p.x + cw / 2 + 48 : w - cw / 2 - EDGE - docked * 36, y = beside ? p.y : h / 2 + docked * 28;
        docked++;
        const clamp = (v, half, max) => Math.max(half - Math.max(0, half * 2 - max + EDGE), Math.min(max - half - EDGE / 2, v));
        box.style.transform = `translate(${Math.round(clamp(x + off.x, cw / 2 + EDGE / 2, w))}px, ${Math.round(clamp(y + off.y, ch / 2 + EDGE / 2, h))}px)`;
      }
    };
    const tick = ts => {
      raf = 0;
      if (stopped || scene.current !== mine) return;
      const dt = last ? Math.min(0.1, (ts - last) / 1000) : 1 / 60;
      last = ts;
      call("draw", { time: ts / 1000, dt, light: isLight(), reduced: reduced.matches, tint });
      if (scene.current === mine) place();
      raf = requestAnimationFrame(tick);
    };
    raf = requestAnimationFrame(tick);
    const ro = new ResizeObserver(() => call("resize", ...size()));
    ro.observe(el);
    return () => {
      stopped = true;
      cancelAnimationFrame(raf);
      ro.disconnect();
      if (scene.current === mine) call("destroy");
      else try { mine.destroy && mine.destroy(); } catch {}
      scene.current = null;
      el.replaceChildren();
    };
  }, [def, workspaceId]);

  useEffect(() => { if (ready) call("update", ...JSON.parse(state)); }, [state, ready]);
  useEffect(() => { if (ready) call("theme"); }, [theme, ready]);

  graphRef.current = {
    scene: true,
    fit: () => call("fit"),
    zoom: f => call("zoom", f),
    focus: key => {
      const p = places.current.get(key);
      if (!p || p.hidden) call("focus", key);
    },
    rename: () => {},
    reset: () => { offsets.current.clear(); call("reset"); },
    can: name => !!(scene.current && typeof scene.current[name] === "function"),
  };

  // Windows move by their bar, and the port of a bot connects it to the project where it is dropped.
  const down = e => {
    if (e.button !== 0) return;
    const port = e.target.closest("[data-port]"), bar = e.target.closest(BARS);
    if (!port && (!bar || e.target.closest("button, input, select, textarea, a"))) return;
    const id = port ? port.dataset.port : e.target.closest("[data-at]").dataset.at;
    const start = { x: e.clientX, y: e.clientY, ...(!port && { off: offsets.current.get(id) || { x: 0, y: 0 } }) };
    const near = ev => {
      const r = stage.current.getBoundingClientRect(), x = ev.clientX - r.left, y = ev.clientY - r.top;
      let best = null, d = DROP;
      for (const n of latest.current.nodes) {
        const p = n.kind === "project" && n.id > 0 && places.current.get(n.key);
        if (p && !p.hidden && Math.hypot(p.x - x, p.y - y) < d) { best = n; d = Math.hypot(p.x - x, p.y - y); }
      }
      return best;
    };
    const move = ev => {
      if (!port) return offsets.current.set(id, { x: start.off.x + ev.clientX - start.x, y: start.off.y + ev.clientY - start.y });
      const r = stage.current.getBoundingClientRect(), over = near(ev), p = over && places.current.get(over.key);
      const to = p || { x: ev.clientX - r.left, y: ev.clientY - r.top };
      wireRef.current.setAttribute("d", `M${start.x - r.left},${start.y - r.top} L${to.x},${to.y}`);
    };
    const up = ev => {
      removeEventListener("pointermove", move); removeEventListener("pointerup", up); removeEventListener("pointercancel", up);
      document.body.classList.remove("dragging");
      wireRef.current.setAttribute("d", "");
      const over = port && ev.type === "pointerup" && near(ev), from = port && find(id);
      if (over && from) latest.current.act.connect(from.id, over.id, !(from.projects || []).includes(over.id));
    };
    e.preventDefault();
    addEventListener("pointermove", move); addEventListener("pointerup", up); addEventListener("pointercancel", up);
    document.body.classList.add("dragging");
  };

  const closesAt = id => (byKey.get(id).task || {}).closes_at;
  const open = nodes.filter(n => n.expanded);
  const spot = key => ({ ...(places.current.get(key) || { x: 200, y: 200 }) });
  const actionNode = actionKey && byKey.get(actionKey), planNode = planPopoverBot && byKey.get("bot:" + planPopoverBot);
  return html`<div class="view graph-view scene-view" ref=${view} onPointerDown=${down}
      onContextMenu=${e => openContextMenu(e, canvasMenuItems(act, { isScene: true }))}>
    <div class="scene-stage" ref=${stage}></div>
    <div class="scene-world" ref=${world}>
      ${ready && !(scene.current && scene.current.labels === false) && elements.map(el => html`<button type="button" key=${"label " + el.id} data-at=${el.id}
          class=${`scene-label scene-${el.kind}` + (el.active ? " active" : "") + (el.selected ? " selected" : "")}
          onClick=${() => openNode(byKey.get(el.id), act, setActionKey, setPlanPopoverBot)}
          onContextMenu=${e => { const n = byKey.get(el.id); if (n) openContextMenu(e, nodeMenuItems(n, { act, setPlanPopoverBot })); }}>
        <b>${el.name}</b>
        ${(el.activity || el.status) && html`<small>${el.activity || el.status}</small>`}
        ${closesAt(el.id) && html`<small><${Countdown} at=${closesAt(el.id)} /></small>`}
      </button>`)}
      ${open.map(n => html`<div key=${"window " + n.key} data-at=${n.key} class="scene-window" style=${{ zIndex: 20 + (order[n.key] || 0) }}>
        <${GraphNode} node=${n} pos=${{ x: 0, y: 0, r: n.r }} now=${now} selected=${n.key === selected} actionActive=${false}
          expanded=${true} zOrder=${0} workspaceId=${workspaceId} bots=${bots} projects=${projects} again=${again} onChat=${onChat}
          planPopoverBot=${planPopoverBot} setPlanPopoverBot=${setPlanPopoverBot} defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels}
          approvalMode=${approvalMode} hiddenArtifacts=${hiddenArtifacts} camera=${UNMOVED} act=${act} />
      </div>`)}
    </div>
    <svg class="scene-wire" aria-hidden="true"><path ref=${wireRef} /></svg>
    ${actionNode && html`<${ActionPill} node=${actionNode} pos=${spot(actionKey)} camera=${UNMOVED} viewEl=${view.current}
      planning=${false} onPlanToggle=${on => setPlanPopoverBot(on ? actionNode.id : null)} act=${act} onDismiss=${() => setActionKey(null)} />`}
    ${planNode && html`<${PlanPopover} bot=${{ ...planNode, r: 30 }} pos=${spot(planNode.key)} camera=${UNMOVED}
      defaults=${defaults} catalog=${catalog} refreshModels=${refreshModels} act=${act} onClose=${() => setPlanPopoverBot(null)} />`}
  </div>`;
}
