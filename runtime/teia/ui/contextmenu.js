// Right-click context menu and lightweight prompt modal for the web UI.
import { html, useEffect, useLayoutEffect, useRef, useState } from "./vendor/preact.js";
import { copyText } from "./copy.js";
import { useBack } from "./back.js";
import { Svg } from "./theme.js";

let menuState = null;
let promptState = null;
const menuListeners = new Set();
const promptListeners = new Set();

function notifyMenu() {
  for (const fn of menuListeners) fn(menuState);
}

function notifyPrompt() {
  for (const fn of promptListeners) fn(promptState);
}

function cleanItems(items) {
  if (!Array.isArray(items)) return [];
  const out = [];
  for (const item of items) {
    if (!item) continue;
    if (item.sep) {
      if (out.length && !out[out.length - 1].sep) out.push({ sep: true });
      continue;
    }
    out.push(item);
  }
  while (out.length && out[out.length - 1].sep) out.pop();
  return out;
}

export function openContextMenu(event, items) {
  if (!event || event.shiftKey) return;
  // Fields and links keep the menu of the browser: paste, spelling, copy the address.
  if (event.target && event.target.closest && event.target.closest("input, textarea, select, a[href], [contenteditable='true']")) return;
  if (window.getSelection && window.getSelection().toString().trim().length > 0) return;

  const cleaned = cleanItems(items);
  if (!cleaned.some(i => !i.sep)) return;

  event.preventDefault();
  event.stopPropagation();
  menuState = { x: event.clientX, y: event.clientY, items: cleaned };
  notifyMenu();
}

export function closeContextMenu() {
  if (!menuState) return;
  menuState = null;
  notifyMenu();
}

export function openPromptModal({ title, placeholder = "", defaultValue = "", action = "Create", hint = "", options = null, submit }) {
  promptState = { title, placeholder, defaultValue, action, hint, options, submit };
  notifyPrompt();
}

function closePromptModal() {
  if (!promptState) return;
  promptState = null;
  notifyPrompt();
}

export function taskMenuItems(task, actions = {}) {
  if (!task) return [];
  const working = task.status === "running" || task.status === "queued";
  const items = [];
  if (actions.onOpen) items.push({ label: "Open details", icon: "expand", onSelect: actions.onOpen });
  if (working && actions.onCancel) {
    items.push({ label: "Stop worker", icon: "stop", danger: true, onSelect: actions.onCancel });
  }
  if (!working) {
    if (actions.onRepeat) items.push({ label: "Repeat", icon: "repeat", onSelect: actions.onRepeat });
    if (task.session_id && actions.onContinue) items.push({ label: "Continue session", icon: "continue", onSelect: actions.onContinue });
    if (actions.onClose) items.push({ label: "Close from canvas", icon: "close", onSelect: actions.onClose });
    if (actions.onReopen) items.push({ label: "Bring back", icon: "undo", onSelect: actions.onReopen });
  }
  items.push({ sep: true });
  if (task.prompt) items.push({ label: "Copy prompt", icon: "file", onSelect: () => copyText(task.prompt) });
  items.push({ label: `Copy ID (#${task.id})`, icon: "action", onSelect: () => copyText("#" + task.id) });
  // The server refuses to delete a worker before it stops.
  if (!working && actions.onDelete) {
    items.push({ sep: true });
    items.push({ label: "Delete worker", icon: "trash", danger: true, confirm: true, onSelect: actions.onDelete });
  }
  return cleanItems(items);
}

function PromptDialog({ prompt }) {
  const [value, setValue] = useState(prompt.defaultValue || "");
  const [err, setErr] = useState("");
  const [busy, setBusy] = useState(false);
  const inputRef = useRef(null);
  useBack(true, () => { if (busy) return true; closePromptModal(); return false; });

  useEffect(() => {
    setValue(prompt.defaultValue || "");
    setErr("");
    setBusy(false);
    inputRef.current?.focus();
    inputRef.current?.select();
    const onKey = e => {
      if (e.key !== "Escape") return;
      e.preventDefault();
      e.stopImmediatePropagation();
      if (!busy) closePromptModal();
    };
    addEventListener("keydown", onKey, true);
    return () => removeEventListener("keydown", onKey, true);
  }, [prompt]);

  const onSubmit = async e => {
    e.preventDefault();
    if (busy) return;
    setBusy(true);
    setErr("");
    try {
      await prompt.submit(value.trim());
      closePromptModal();
    } catch (ex) {
      setErr(ex && ex.message ? ex.message : String(ex));
    } finally {
      setBusy(false);
    }
  };

  const hasOptions = Array.isArray(prompt.options) && prompt.options.length > 0;
  const listId = hasOptions ? "ctx-prompt-options" : undefined;

  return html`<div class="ctx-prompt-backdrop" onPointerDown=${e => { if (e.target === e.currentTarget && !busy) closePromptModal(); }}>
    <form class="ctx-prompt" role="dialog" aria-modal="true" aria-label=${prompt.title} onSubmit=${onSubmit}>
      <h2>${prompt.title}</h2>
      ${prompt.hint && html`<p class="ctx-prompt-hint">${prompt.hint}</p>`}
      <input ref=${inputRef} type="text" value=${value} placeholder=${prompt.placeholder || ""} list=${listId}
        disabled=${busy} onInput=${e => setValue(e.currentTarget.value)} />
      ${hasOptions && html`<datalist id="ctx-prompt-options">
        ${prompt.options.map(opt => html`<option key=${opt} value=${opt} />`)}
      </datalist>`}
      ${err && html`<p class="ctx-prompt-err" role="alert">${err}</p>`}
      <div class="ctx-prompt-actions">
        <button type="button" disabled=${busy} onClick=${closePromptModal}>Cancel</button>
        <button type="submit" class="ctx-prompt-submit" disabled=${busy}>${prompt.action || "Create"}</button>
      </div>
    </form>
  </div>`;
}

export function ContextMenuHost() {
  const [menu, setMenu] = useState(menuState);
  const [prompt, setPrompt] = useState(promptState);
  const [pos, setPos] = useState({ x: 0, y: 0 });
  const [focused, setFocused] = useState(-1);
  const [confirming, setConfirming] = useState(-1);
  const menuRef = useRef(null);
  useBack(!!menu, () => closeContextMenu());

  useEffect(() => {
    const onMenu = next => setMenu(next);
    const onPrompt = next => setPrompt(next);
    menuListeners.add(onMenu);
    promptListeners.add(onPrompt);
    return () => {
      menuListeners.delete(onMenu);
      promptListeners.delete(onPrompt);
    };
  }, []);

  useEffect(() => {
    setFocused(-1);
    setConfirming(-1);
    if (menu) setPos({ x: menu.x, y: menu.y });
  }, [menu]);

  useLayoutEffect(() => {
    if (!menu || !menuRef.current) return;
    const rect = menuRef.current.getBoundingClientRect();
    const pad = 8;
    const x = Math.max(pad, Math.min(menu.x, window.innerWidth - rect.width - pad));
    const y = Math.max(pad, Math.min(menu.y, window.innerHeight - rect.height - pad));
    if (x !== pos.x || y !== pos.y) setPos({ x, y });
  }, [menu]);

  const activate = idx => {
    if (!menu) return;
    const item = menu.items[idx];
    if (!item || item.sep || item.disabled) return;
    if (item.confirm && confirming !== idx) {
      setConfirming(idx);
      setFocused(idx);
      return;
    }
    closeContextMenu();
    if (typeof item.onSelect === "function") item.onSelect();
  };

  useEffect(() => {
    if (!menu) return;
    const onPointerDown = e => {
      if (menuRef.current && menuRef.current.contains(e.target)) return;
      closeContextMenu();
    };
    const onClose = () => closeContextMenu();
    const onKey = e => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopImmediatePropagation();
        closeContextMenu();
        return;
      }
      if (e.key === "ArrowDown" || e.key === "ArrowUp") {
        e.preventDefault();
        e.stopImmediatePropagation();
        const enabled = [];
        menu.items.forEach((it, i) => { if (!it.sep && !it.disabled) enabled.push(i); });
        if (!enabled.length) return;
        setFocused(cur => {
          const posIdx = enabled.indexOf(cur);
          if (posIdx === -1) return e.key === "ArrowDown" ? enabled[0] : enabled[enabled.length - 1];
          const next = (posIdx + (e.key === "ArrowDown" ? 1 : -1) + enabled.length) % enabled.length;
          return enabled[next];
        });
        return;
      }
      if (e.key === "Enter" && focused >= 0) {
        e.preventDefault();
        e.stopImmediatePropagation();
        activate(focused);
      }
    };
    addEventListener("pointerdown", onPointerDown, true);
    addEventListener("wheel", onClose, { passive: true, capture: true });
    addEventListener("resize", onClose);
    addEventListener("blur", onClose);
    addEventListener("keydown", onKey, true);
    return () => {
      removeEventListener("pointerdown", onPointerDown, true);
      removeEventListener("wheel", onClose, { capture: true });
      removeEventListener("resize", onClose);
      removeEventListener("blur", onClose);
      removeEventListener("keydown", onKey, true);
    };
  }, [menu, focused, confirming]);

  return html`
    ${menu && html`<div ref=${menuRef} class="ctx-menu" role="menu" style=${{ left: pos.x + "px", top: pos.y + "px" }}
      onContextMenu=${e => e.preventDefault()}>
      ${menu.items.map((item, idx) => item.sep
        ? html`<div key=${"sep-" + idx} class="ctx-sep" role="separator" />`
        : html`<button key=${idx + "-" + item.label} type="button" role="menuitem"
            class=${"ctx-item" + (item.danger ? " danger" : "") + (confirming === idx ? " confirming" : "") + (focused === idx ? " focused" : "")}
            disabled=${!!item.disabled}
            onPointerEnter=${() => setFocused(idx)}
            onClick=${e => {
              e.stopPropagation();
              if (confirming !== idx && confirming !== -1) setConfirming(-1);
              activate(idx);
            }}>
            <span class="ctx-item-icon">${item.icon ? html`<${Svg} name=${item.icon} size=${14} />` : null}</span>
            <span class="ctx-item-label">${confirming === idx ? `${item.label} — click again` : item.label}</span>
          </button>`)}
    </div>`}
    ${prompt && html`<${PromptDialog} key=${prompt.title} prompt=${prompt} />`}
  `;
}
