// Searchable popovers for selecting the agent (Aranha or external) and its model.
import { html, useState, useEffect, useLayoutEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";

const MAX_SHOW = 120;
const agentCache = new Map(); // agent name -> { models, providers, default, listable }

export const shortModel = id => (id ? id.split("/").pop() : "");

export const SpiderIcon = ({ size = 15 } = {}) => html`<svg width=${size} height=${size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <circle cx="8" cy="5.5" r="1.4" stroke="currentColor" stroke-width="1.4" />
  <ellipse cx="8" cy="10" rx="2.2" ry="2.7" stroke="currentColor" stroke-width="1.4" />
  <path d="M6.8 4.9 4.5 3.2 3.1 1.7M9.2 4.9 11.5 3.2 12.9 1.7M6.5 6 3.6 5.3 1.8 4.2M9.5 6 12.4 5.3 14.2 4.2M6.1 7.6 3.2 8.2 1.6 9.8M9.9 7.6 12.8 8.2 14.4 9.8M6.2 9.8 3.8 11.7 2.6 14.1M9.8 9.8 12.2 11.7 13.4 14.1"
    stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const ModelIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M8 1.5L9.7 6.3L14.5 8L9.7 9.7L8 14.5L6.3 9.7L1.5 8L6.3 6.3L8 1.5Z" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" />
</svg>`;

const AgentIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <rect x="2.5" y="3.5" width="11" height="9" rx="2" stroke="currentColor" stroke-width="1.4" />
  <circle cx="6" cy="8" r="1" fill="currentColor" />
  <circle cx="10" cy="8" r="1" fill="currentColor" />
  <path d="M8 1.5V3.5" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" />
</svg>`;

export const ChevronIcon = () => html`<svg width="12" height="12" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M4.5 6.5L8 10L11.5 6.5" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

export function usePopoverClose(open, setOpen, rootRef) {
  useEffect(() => {
    if (!open) return;
    const onDown = e => {
      if (rootRef.current && !rootRef.current.contains(e.target)) setOpen(false);
    };
    const onKey = e => {
      if (e.key === "Escape") { e.stopPropagation(); setOpen(false); }
    };
    addEventListener("pointerdown", onDown, true);
    addEventListener("keydown", onKey, true);
    return () => {
      removeEventListener("pointerdown", onDown, true);
      removeEventListener("keydown", onKey, true);
    };
  }, [open]);
}

// Clamp an open .popover horizontally inside the viewport and any clipping ancestor,
// and flip vertically if it would overflow the top/bottom edge. fit: also cap the height to the room
// on that side, for a popover that scrolls inside.
export function usePopoverPos(open, popRef, down = false, fit = false) {
  const [flipped, setFlipped] = useState(false);

  useLayoutEffect(() => {
    if (!open) { setFlipped(false); return; }
    const el = popRef.current;
    if (!el) return;

    const place = () => {
      el.style.transform = "";
      if (fit) el.style.maxHeight = "";
      const rect = el.getBoundingClientRect();
      if (!rect.width && !rect.height) return;

      let minLeft = 8;
      let maxRight = window.innerWidth - 8;
      let minTop = 8;
      let maxBottom = window.innerHeight - 8;
      let p = el.parentElement;
      while (p && p !== document.body && p !== document.documentElement) {
        const cs = getComputedStyle(p);
        if (cs.overflowX === "hidden" || cs.overflowX === "clip") {
          const pr = p.getBoundingClientRect();
          minLeft = Math.max(minLeft, pr.left + 6);
          maxRight = Math.min(maxRight, pr.right - 6);
        }
        if (cs.overflowY === "hidden" || cs.overflowY === "clip") {
          const pr = p.getBoundingClientRect();
          minTop = Math.max(minTop, pr.top + 6);
          maxBottom = Math.min(maxBottom, pr.bottom - 6);
        }
        p = p.parentElement;
      }

      let dxScreen = 0;
      if (rect.right > maxRight) dxScreen = maxRight - rect.right;
      if (rect.left + dxScreen < minLeft) dxScreen = minLeft - rect.left;
      if (dxScreen) {
        const scale = el.offsetWidth > 0 ? rect.width / el.offsetWidth : 1;
        el.style.transform = `translateX(${(dxScreen / scale).toFixed(1)}px)`;
      }

      if (!flipped) {
        const anchor = el.parentElement && el.parentElement.getBoundingClientRect();
        if (anchor) {
          if (!down && rect.top < minTop && (maxBottom - anchor.bottom) > (anchor.top - minTop)) {
            setFlipped(true);
          } else if (down && rect.bottom > maxBottom && (anchor.top - minTop) > (maxBottom - anchor.bottom)) {
            setFlipped(true);
          }
        }
      }

      const anchor = fit && el.parentElement && el.parentElement.getBoundingClientRect();
      if (anchor) {
        const room = (down !== flipped ? maxBottom - anchor.bottom : anchor.top - minTop) - 6;
        const scale = el.offsetWidth > 0 ? rect.width / el.offsetWidth : 1;
        el.style.maxHeight = Math.max(160, room / scale).toFixed(0) + "px";
      }
    };

    place();
    addEventListener("resize", place);
    return () => removeEventListener("resize", place);
  }, [open, down, flipped]);

  return down ? !flipped : flipped;
}

function splitProviders(models) {
  const counts = new Map();
  for (const m of models || []) {
    const i = m.indexOf("/");
    if (i > 0) {
      const p = m.slice(0, i);
      counts.set(p, (counts.get(p) || 0) + 1);
    }
  }
  return [...counts.entries()].sort((a, b) => a[0].localeCompare(b[0]));
}

export function useAgentModels(agent) {
  const [state, setState] = useState({ agent: "", entry: null, loading: false, error: "" });
  const timerRef = useRef();
  const reqRef = useRef(0);

  const load = (name, refresh = false) => {
    clearTimeout(timerRef.current);
    const seq = ++reqRef.current;
    if (!name) {
      setState({ agent: "", entry: null, loading: false, error: "" });
      return;
    }
    if (!refresh && agentCache.has(name)) {
      setState({ agent: name, entry: agentCache.get(name), loading: false, error: "" });
      return;
    }
    setState({ agent: name, entry: null, loading: true, error: "" });
    const poll = async doRefresh => {
      try {
        const r = await api(`/api/agents/${encodeURIComponent(name)}/models${doRefresh ? "?refresh=1" : ""}`);
        if (reqRef.current !== seq) return;
        if (r.loading) {
          timerRef.current = setTimeout(() => poll(false), 250);
          return;
        }
        agentCache.set(name, r);
        setState({ agent: name, entry: r, loading: false, error: "" });
      } catch (e) {
        if (reqRef.current !== seq) return;
        setState({ agent: name, entry: null, loading: false, error: e.message });
      }
    };
    poll(refresh);
  };

  useEffect(() => {
    load(agent, false);
    return () => {
      reqRef.current++;
      clearTimeout(timerRef.current);
    };
  }, [agent]);

  if (!agent) return { entry: null, loading: false, error: "", refresh: () => {} };
  const refresh = () => load(agent, true);
  if (state.agent === agent) return { entry: state.entry, loading: state.loading, error: state.error, refresh };
  if (agentCache.has(agent)) return { entry: agentCache.get(agent), loading: false, error: "", refresh };
  return { entry: null, loading: true, error: "", refresh };
}

export function AgentSelect({ value, agents, directAcp, locked, lockedTag, down, onSelect }) {
  const [open, setOpen] = useState(false);
  const rootRef = useRef();
  const popRef = useRef();

  usePopoverClose(open, setOpen, rootRef);
  const effectiveDown = usePopoverPos(open, popRef, !!down);

  if (locked) {
    const tag = lockedTag || "ACP";
    return html`<div class="picker">
      <span class="pill active locked" title=${`Direct ${tag} chat: ${value}`}>
        <${AgentIcon} />
        <span class="pill-text">${value}</span>
        <span class=${tag === "ACP" ? "acp-tag" : "cli-tag"}>${tag}</span>
      </span>
    </div>`;
  }

  const choose = a => {
    onSelect(a);
    setOpen(false);
  };

  const selected = (agents || []).find(a => a.name === value);
  // In a conversation that exists the choice is the preferred worker, and Aranha can be one too.
  const workers = (agents || []).filter(a => !directAcp || a.name !== "aranha");
  const isAcp = !!(directAcp && selected && selected.acp);
  const isCli = !!(directAcp && selected && selected.direct && !selected.acp);
  const title = value
    ? (isAcp ? `Direct ACP chat: ${value}` : isCli ? `Direct CLI chat: ${value}` : `Agent: ${value}`)
    : "Agent: Aranha (orchestrator, chooses the workers)";

  return html`<div class="picker" ref=${rootRef}>
    <button type="button" class=${"pill" + (value ? " active" : "")} aria-label="Agent"
      aria-expanded=${open} title=${title} onClick=${() => setOpen(o => !o)}>
      ${value ? html`<${AgentIcon} />` : html`<${SpiderIcon} size=${14} />`}
      <span class="pill-text">${value === "aranha" ? "Aranha worker" : value || "Aranha"}</span>
      ${isAcp && html`<span class="acp-tag">ACP</span>`}
      ${isCli && html`<span class="cli-tag">CLI</span>`}
      <${ChevronIcon} />
    </button>
    ${open && html`<div ref=${popRef} class=${"popover popover-narrow" + (effectiveDown ? " down" : "")} role="dialog" aria-label="Choose agent">
      <div class="popover-list">
        <button type="button" class=${"popover-item agent-item" + (!value ? " active" : "")}
          title=${directAcp ? "Aranha — Native agent" : "Aranha — Chooses a worker for each task"} onClick=${() => choose("")}>
          <div class="agent-item-head">
            <${SpiderIcon} size=${14} />
            <b>Aranha</b>
          </div>
          <small>${directAcp ? "Native agent: works itself and delegates" : "Chooses a worker for each task"}</small>
        </button>
        ${workers.map(a => html`<button type="button" key=${a.name}
          class=${"popover-item agent-item" + (value === a.name ? " active" : "")}
          title=${a.description ? `${a.name} — ${a.description}` : a.name}
          onClick=${() => choose(a.name)}>
          <div class="agent-item-head">
            <b>${a.name === "aranha" ? "Aranha worker" : a.name}</b>
            ${directAcp && a.acp && html`<span class="acp-tag">ACP</span>`}
            ${directAcp && a.direct && !a.acp && html`<span class="cli-tag">CLI</span>`}
          </div>
          ${a.description && html`<small>${a.description}</small>`}
        </button>`)}
      </div>
    </div>`}
  </div>`;
}

export function ModelPicker({
  value, placeholder, models, providers, loading, error,
  listable = true, defaultLabel = "Use default", onSelect, onRefresh, align, down, label
}) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [prov, setProv] = useState("");
  const rootRef = useRef();
  const popRef = useRef();
  const searchRef = useRef();

  usePopoverClose(open, setOpen, rootRef);
  const effectiveDown = usePopoverPos(open, popRef, !!down);
  useEffect(() => {
    if (open) {
      setQuery("");
      setProv("");
      requestAnimationFrame(() => searchRef.current && searchRef.current.focus({ preventScroll: true }));
    }
  }, [open]);

  const list = models || [];
  const providerList = providers || splitProviders(list).map(([name, count]) => ({ name, count }));
  const activeProv = prov && providerList.some(p => p.name === prov) ? prov : "";
  const q = query.trim().toLowerCase();
  const filtered = list.filter(m =>
    (!activeProv || m.startsWith(activeProv + "/")) && (!q || m.toLowerCase().includes(q)));
  const shown = filtered.slice(0, MAX_SHOW);
  const shownValue = value || placeholder || "";
  const hasDefault = placeholder && placeholder !== "default" && placeholder !== "provider/model";
  const canList = listable !== false;

  const choose = m => {
    onSelect(m);
    setOpen(false);
  };

  const onEnter = e => {
    if (e.key !== "Enter") return;
    e.preventDefault();
    e.stopPropagation();
    const raw = query.trim();
    if (!raw) {
      if (canList && filtered.length === 1) choose(filtered[0]);
      return;
    }
    if (canList) {
      const exact = list.find(m => m.toLowerCase() === raw.toLowerCase());
      if (exact) { choose(exact); return; }
      if (filtered.length === 1) { choose(filtered[0]); return; }
    }
    choose(raw);
  };

  return html`<div class="picker" ref=${rootRef}>
    <button type="button" class=${"pill" + (value ? " active" : "")} aria-label=${label || "Model"}
      aria-expanded=${open} title=${shownValue || label || "Model"} onClick=${() => setOpen(o => !o)}>
      <${ModelIcon} />
      <span class="pill-text">${shortModel(shownValue) || "default"}</span>
      <${ChevronIcon} />
    </button>
    ${open && html`<div ref=${popRef} class=${"popover" + (align === "right" ? " right" : "") + (effectiveDown ? " down" : "")} role="dialog" aria-label=${label || "Choose model"}>
      <div class="popover-head">
        <input ref=${searchRef} type="text" placeholder="Filter or type model..." value=${query}
          onInput=${e => setQuery(e.currentTarget.value)} onKeyDown=${onEnter} />
        ${onRefresh && html`<button type="button" class="icon refresh" title="Refresh models" aria-label="Refresh models"
          onClick=${() => onRefresh()}>↻</button>`}
      </div>
      ${error && html`<div class="popover-note problem">${error}</div>`}
      ${canList && providerList.length > 1 && html`<div class="chips">
        <button type="button" class=${"chip" + (!activeProv ? " active" : "")} onClick=${() => setProv("")}>All (${list.length})</button>
        ${providerList.map(p => html`<button type="button" key=${p.name}
          class=${"chip" + (activeProv === p.name ? " active" : "")} onClick=${() => setProv(p.name)}>${p.name} (${p.count})</button>`)}
      </div>`}
      <div class="popover-list">
        ${(value || (!q && !loading)) && html`<button type="button"
          class=${"popover-item" + (value ? " dim" : " active")} title=${placeholder || defaultLabel}
          onClick=${() => choose("")}>${defaultLabel}${hasDefault ? ` (${shortModel(placeholder)})` : ""}</button>`}
        ${loading && !list.length && html`<div class="popover-note">Loading models...</div>`}
        ${!loading && !error && !canList && html`<div class="popover-note">No model catalog${hasDefault ? ` (default: ${placeholder})` : ""}</div>`}
        ${!loading && !error && canList && !filtered.length && html`<div class="popover-note">${query.trim()
          ? `Press Enter to use "${query.trim()}"` : "No models"}</div>`}
        ${!loading && !canList && query.trim() && html`<div class="popover-note">Press Enter to use "${query.trim()}"</div>`}
        ${canList && shown.map(m => html`<button type="button" key=${m} title=${m}
          class=${"popover-item" + (m === value ? " active" : "")} onClick=${() => choose(m)}>${m}</button>`)}
        ${canList && filtered.length > MAX_SHOW && html`<div class="popover-note">Showing ${MAX_SHOW} of ${filtered.length} — type to narrow</div>`}
      </div>
    </div>`}
  </div>`;
}
