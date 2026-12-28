// What opens over the message while it is typed: files after "@", commands after "/" at the start.
import { html, useState, useEffect, useLayoutEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { usePopoverPos } from "./picker.js";
import { isTouch } from "./screen.js";

const WAIT_MS = 120, LOADING_MS = 250;

// The piece being typed at the caret: { what, query, from }, or null.
export function tokenAt(text, caret, commands) {
  const before = text.slice(0, caret);
  const command = commands && /^\/(\S*)$/.exec(before);
  if (command) return { what: "commands", query: command[1], from: 0 };
  const file = /(?:^|[\s(])@(?:"([^"\n]*)|([^\s"@]*))$/.exec(before);
  if (!file) return null;
  const query = file[1] ?? file[2];
  return { what: "files", query, from: caret - query.length - (file[1] == null ? 1 : 2) };
}

const has = (text, query) => text.toLowerCase().includes(query.toLowerCase());

// Names that start with it, then the ones that hold it, then the ones that only speak of it.
function pickCommands(items, query) {
  const q = query.toLowerCase();
  const rank = c => {
    const name = c.name.toLowerCase();
    return name.startsWith(q) || name.split(/[:_.-]/).some(part => part.startsWith(q)) ? 0 : name.includes(q) ? 1
      : q.length > 2 && has(c.description || "", q) ? 2 : 3;
  };
  return items.map(c => [rank(c), c]).filter(([r]) => r < 3).sort((a, b) => a[0] - b[0]).map(([, c]) => c);
}

// input: ref of the textarea. url and where say whose files and commands. Returns the popup, what the textarea needs
// (props; look() after its text changed) and onKey(e), true when the key was for the popup.
export function useSuggest({ input, draft, setDraft, commands, url, where }) {
  const [token, setToken] = useState(null);
  const [found, setFound] = useState({ key: "", query: "", items: [], loading: false, problem: "" });
  const [at, setAt] = useState(0);
  const closed = useRef(null); // the token that Escape closed
  const caret = useRef(null); // where it goes once the new text is there
  const popRef = useRef(), listRef = useRef();

  const look = () => {
    const el = input.current;
    let next = el && el.selectionStart === el.selectionEnd ? tokenAt(el.value, el.selectionStart, commands) : null;
    const same = next && closed.current === next.what + next.from;
    if (!same) closed.current = null;
    else next = null;
    setToken(old => old && next && old.what === next.what && old.query === next.query && old.from === next.from ? old : next);
  };

  // All the commands come at once and are filtered here; the files are searched there.
  const what = token && token.what, asked = what === "files" ? token.query : "";
  const key = what ? JSON.stringify([url, what, where]) : "";
  useEffect(() => {
    if (!what) return;
    let timer, stopped = false;
    const ask = async () => {
      try {
        const r = await api(url, { ...where, what, query: asked });
        if (stopped) return;
        setFound({ key, query: asked, items: r.items, loading: r.loading, problem: r.problem || "" });
        if (r.loading) timer = setTimeout(ask, LOADING_MS);
      } catch (e) {
        if (!stopped) setFound({ key, query: asked, items: [], loading: false, problem: e.message });
      }
    };
    setFound(old => old.key === key ? old : { key, query: asked, items: [], loading: true, problem: "" });
    timer = setTimeout(ask, found.key === key ? WAIT_MS : 0);
    return () => { stopped = true; clearTimeout(timer); };
  }, [key, asked]);
  useEffect(() => { setAt(0); }, [key, token && token.query]);

  useLayoutEffect(() => {
    if (caret.current == null || !input.current) return;
    input.current.setSelectionRange(caret.current, caret.current);
    caret.current = null;
    look();
  }, [draft]);

  const current = found.key === key ? found : { items: [], loading: true, problem: "" };
  const builtin = [{ name: "clear", kind: "command", description: "Erase this conversation and start over" }];
  const commandItems = [...builtin, ...current.items.filter(c => c.name !== "clear")];
  const items = !token ? [] : token.what === "commands" ? pickCommands(commandItems, token.query)
    : current.query === token.query ? current.items : current.items.filter(f => has(f.path, token.query)); // until the new ones come
  const note = !token || items.length ? "" : current.problem ? current.problem
    : current.loading ? token.what === "files" ? "Reading the names of the files..." : where.engine ? `Asking ${where.engine} for its commands...` : "" : "";
  const open = items.length > 0 || !!note;
  const down = usePopoverPos(open, popRef, false, true);
  const index = Math.min(at, items.length - 1);
  useEffect(() => {
    const el = listRef.current && listRef.current.children[index];
    if (el) el.scrollIntoView({ block: "nearest" });
  }, [index, open]);

  const choose = item => {
    const el = input.current, text = el.value;
    let end = el.selectionStart, put;
    if (token.what === "commands") put = "/" + item.name + " ";
    else {
      // A directory stays open, to go on inside it.
      const quote = /\s/.test(item.path) ? '"' : "";
      put = "@" + quote + item.path + (item.dir ? "" : quote + " ");
      if (text[token.from + 1] === '"' && !quote && item.dir) put = '@"' + item.path;
    }
    end += /^[^\s"]*"?/.exec(text.slice(end))[0].length;
    if (put.endsWith(" ") && text[end] === " ") end++;
    caret.current = token.from + put.length;
    el.focus();
    const next = text.slice(0, token.from) + put + text.slice(end);
    if (next === text) { el.setSelectionRange(caret.current, caret.current); caret.current = null; look(); }
    else setDraft(next);
  };

  const close = () => { closed.current = token.what + token.from; setToken(null); };

  const onKey = e => {
    if (!open || e.isComposing) return false;
    if (e.key === "Escape") close();
    else if (!items.length) return false;
    else if (e.key === "ArrowDown") setAt((index + 1) % items.length);
    else if (e.key === "ArrowUp") setAt((index + items.length - 1) % items.length);
    else if (e.key === "Tab" && !e.shiftKey) choose(items[index]);
    else if (e.key === "Enter" && !e.shiftKey && !e.ctrlKey && !e.metaKey && !isTouch()
      && !(token.what === "commands" && items[index].name === token.query)) choose(items[index]); // a whole name: Enter sends
    else return false;
    e.preventDefault();
    e.stopPropagation();
    return true;
  };

  const popup = open && html`<div ref=${popRef} class=${"popover popover-suggest" + (down ? " down" : "")} onMouseDown=${e => e.preventDefault()}>
    ${items.length ? html`<div class="popover-list" role="listbox" id="suggest-list" aria-label=${token.what === "files" ? "Files" : "Commands"} ref=${listRef}>
      ${items.map((it, i) => html`<button type="button" role="option" tabindex="-1" key=${it.name || it.path} id=${"suggest-" + i}
        aria-selected=${i === index} class=${"popover-item suggest-item" + (i === index ? " active" : "")}
        title=${it.name ? it.description : it.path} onClick=${() => choose(it)}>
        ${it.name ? html`<b>${"/" + it.name}</b><small>${it.hint ? it.hint + " · " : ""}${it.description}</small>
            ${it.kind !== "command" && html`<small class="suggest-kind">${it.kind}</small>`}`
          : html`<b>${it.path.replace(/\/$/, "").split("/").pop() + (it.dir ? "/" : "")}</b><small>${it.path}</small>`}
      </button>`)}
    </div>` : html`<div class="popover-note" role="status">${note}</div>`}
  </div>`;

  return {
    popup, look, onKey,
    props: {
      onKeyUp: e => { if (/^(Arrow|Home|End|Page)/.test(e.key) && !(open && /^Arrow(Up|Down)$/.test(e.key))) look(); },
      onClick: look, onBlur: () => setToken(null),
      "aria-autocomplete": "list", "aria-expanded": open, "aria-controls": open ? "suggest-list" : undefined,
      "aria-activedescendant": items.length ? "suggest-" + index : undefined,
    },
  };
}
