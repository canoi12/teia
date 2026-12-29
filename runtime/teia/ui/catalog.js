// The things a bot can create, from one catalog: the native block types the editor ships and the
// installed plugins the user approved. /api/home says which exist and how they are named; the page keeps
// only the small, explicit mapping from an entry to the call that creates it. A new native plugin needs
// its own creation call here, and no edit in the places that offer the list.
import { hasIcon } from "./theme.js";

// The native block types this page knows how to create, by id. A native type it does not know is
// skipped, so the catalog and the page never drift apart.
const NATIVE = {
  sketch: { asksTitle: true, create: (act, botId, title, back) => act.createSketch(botId, title, back) },
  widget: { asksTitle: true, create: (act, botId, title, back) => act.createWidget(botId, title, back) },
};

const FALLBACK_ICON = "block-extension";
const lowerFirst = s => s ? s.charAt(0).toLowerCase() + s.slice(1) : s;
// An icon the active theme does not have would draw nothing: keep the catalog honest and fall back.
const iconFor = name => name && hasIcon(name) ? name : FALLBACK_ICON;

// One entry per native block type and one per approved installed plugin, in the order the catalog lists
// them. Each entry: { id, kind, title, label, description, icon, asksTitle, onSelect(botId, back),
// create(botId, title, back) }. onSelect creates it without a title; create passes the title a form asked.
export function botCatalog(home, act) {
  const out = [];
  for (const t of (home && home.block_types) || []) {
    if (t.trust !== "native") continue;
    const native = NATIVE[t.id];
    if (!native) continue;
    const title = t.title || t.id;
    out.push({
      id: t.id,
      kind: "native",
      title,
      label: "New " + lowerFirst(title),
      description: t.description || "",
      icon: iconFor(t.icon),
      asksTitle: !!native.asksTitle,
      onSelect: (botId, back) => native.create(act, botId, null, back),
      create: (botId, title, back) => native.create(act, botId, title, back),
    });
  }
  for (const p of (home && home.plugins) || []) {
    if (!p || !p.id) continue;
    const title = p.title || p.id;
    out.push({
      id: p.id,
      kind: "plugin",
      title,
      label: "New " + title,
      description: p.description || "",
      icon: iconFor(p.icon),
      asksTitle: false,
      onSelect: (botId, back) => act.createPluginDoc(botId, p.id, null, back),
      create: (botId, title, back) => act.createPluginDoc(botId, p.id, title, back),
    });
  }
  return out;
}
