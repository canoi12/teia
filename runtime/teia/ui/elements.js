// What the files of a theme see of the elements: plain values with the names of docs/WEB_UI.md.
import { kindName, nodeSize } from "./links.js";

// A number from 0 to 2 pi that stays the same for a key.
export function hashSeed(key) {
  let h = 2166136261;
  for (let i = 0; i < key.length; i++) h = Math.imul(h ^ key.charCodeAt(i), 16777619);
  return ((h >>> 0) / 4294967295) * Math.PI * 2;
}

function isNodeActive(n) {
  if (!n) return false;
  if (n.kind === "bot") return n.activity === "busy" || n.activity === "waiting";
  if (n.kind === "chat") return n.activity === "busy";
  if (n.kind === "task") return !!(n.task && n.task.status === "running");
  return n.kind === "planrun" && !!n.busy;
}

export function isEdgeActive(e, nodeByKey) {
  if (typeof e.active === "boolean") return e.active;
  const cls = e.cls || "";
  if (cls.includes("widget-link") || cls.includes("sketch-link") || cls.includes("block-link")) return false;
  if (cls.includes("plan-flow") || cls.includes("plan-target")) return cls.includes("active");
  const nb = nodeByKey.get(e.b);
  if (cls.includes("chat-link") || cls.includes("wt-link")) return !!(nb && nb.kind === "chat" && nb.activity === "busy");
  if (cls.includes("task-link") || cls.includes("session")) return !!(nb && nb.kind === "task" && nb.task && nb.task.status === "running");
  if (cls.includes("access")) return false;
  return isNodeActive(nb);
}

export function edgeHue(e, nodeByKey) {
  if (Number.isFinite(e.hue)) return e.hue;
  const cls = e.cls || "";
  if (cls.includes("plan-flow")) return 152;
  if (cls.includes("widget-link")) return 170;
  const na = nodeByKey.get(e.a);
  if (na && na.kind === "bot" && Number.isFinite(na.hue)) return na.hue;
  return 211;
}

export function describeNode(n, selected) {
  return {
    id: n.key, kind: kindName(n.kind), name: n.name || n.title || n.label || (n.task && n.task.agent) || (n.block && n.block.title) || "",
    ...nodeSize(n), expanded: !!n.expanded, active: isNodeActive(n) || !!n.preyActive, activity: n.activity || null,
    status: n.task ? n.task.status : null, caught: !!n.caught, selected: n.key === selected, hue: Number.isFinite(n.hue) ? n.hue : 210,
  };
}
