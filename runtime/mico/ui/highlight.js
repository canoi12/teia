// Lightweight, zero-dependency, XSS-safe syntax highlighter rendering Preact text/span nodes.
import { html } from "./vendor/preact.js";

const S = str => new Set(str.split(" "));

const LANG_ALIASES = {
  lua: "lua",
  js: "js", mjs: "js", cjs: "js", jsx: "js", ts: "js", tsx: "js", javascript: "js", typescript: "js",
  py: "py", python: "py",
  rs: "rust", rust: "rust",
  c: "c", h: "c", cpp: "c", cc: "c", cxx: "c", hpp: "c", "c++": "c",
  go: "go", golang: "go",
  json: "json", jsonc: "json",
  sh: "sh", bash: "sh", zsh: "sh", shell: "sh",
  css: "css", scss: "css",
  sql: "sql", sqlite: "sql",
};

const GRAMMARS = {
  lua: {
    lineCmt: "--",
    kw: S("local function end if then else elseif for in do while repeat until return and or not nil true false break"),
    types: S("require pairs ipairs pcall error assert tostring tonumber type table string math"),
  },
  js: {
    lineCmt: "//", blockCmt: true, backtick: true,
    kw: S("import export from const let var function return if else for while of in async await try catch finally throw new class extends type interface true false null undefined switch case default break continue"),
  },
  py: {
    lineCmt: "#",
    kw: S("def class import from as return if elif else for in while with try except finally raise yield async await lambda pass break continue and or not is None True False"),
  },
  rust: {
    lineCmt: "//", blockCmt: true,
    kw: S("fn let mut pub struct enum trait impl use mod match if else for in while loop return async await where const static type true false self Self crate super ref move"),
  },
  c: {
    lineCmt: "//", blockCmt: true,
    kw: S("static const struct enum union typedef true false NULL if else for while do switch case default return break continue sizeof class namespace template nullptr"),
    types: S("void int char size_t uint8_t uint32_t uint64_t int64_t bool auto"),
  },
  go: {
    lineCmt: "//", blockCmt: true, backtick: true, rawBacktick: true,
    kw: S("package import func type struct interface var const return if else for range switch case default go defer chan select map nil true false"),
  },
  json: {
    kw: S("true false null"),
  },
  sh: {
    lineCmt: "#", wsBeforeCmt: true,
    kw: S("if then else elif fi for in do done while case esac function local export return exit set"),
  },
  css: {
    blockCmt: true,
    kw: new Set(),
  },
  sql: {
    lineCmt: "--", ci: true,
    kw: S("SELECT FROM WHERE INSERT INTO VALUES UPDATE SET DELETE CREATE TABLE INDEX JOIN LEFT ON ORDER BY LIMIT AND OR NOT NULL AS GROUP"),
  },
};

export function normalizeLang(hint) {
  if (typeof hint !== "string") return null;
  const tok = hint.trim().toLowerCase().replace(/^[.{]+/, "").split(/[\s,{};]+/)[0];
  return LANG_ALIASES[tok] || null;
}

export function langFromPath(path) {
  if (typeof path !== "string") return null;
  const base = path.split("/").pop() || "";
  const dot = base.lastIndexOf(".");
  return dot > 0 ? normalizeLang(base.slice(dot + 1)) : null;
}

export function tokenizeLine(line, lang) {
  if (!line) return [];
  const g = GRAMMARS[lang];
  if (!g) return [{ type: null, text: line }];

  const out = [];
  const push = (type, text) => {
    if (!text) return;
    const prev = out[out.length - 1];
    if (type === null && prev && prev.type === null) prev.text += text;
    else out.push({ type, text });
  };

  let i = 0;
  const n = line.length;
  while (i < n) {
    const ch = line[i];

    if (g.lineCmt && line.startsWith(g.lineCmt, i) && (!g.wsBeforeCmt || i === 0 || /\s/.test(line[i - 1]))) {
      push("cmt", line.slice(i));
      break;
    }

    if (g.blockCmt && ch === "/" && line[i + 1] === "*") {
      const end = line.indexOf("*/", i + 2);
      const to = end >= 0 ? end + 2 : n;
      push("cmt", line.slice(i, to));
      i = to;
      continue;
    }

    if (ch === '"' || ch === "'" || (g.backtick && ch === "`")) {
      let j = i + 1;
      const esc = !(g.rawBacktick && ch === "`");
      while (j < n) {
        if (esc && line[j] === "\\") { j += 2; continue; }
        if (line[j] === ch) { j++; break; }
        j++;
      }
      const isJsonProp = lang === "json" && ch === '"' && /^\s*:/.test(line.slice(j));
      push(isJsonProp ? "prop" : "str", line.slice(i, j));
      i = j;
      continue;
    }

    if (lang === "c" && ch === "#" && !/\S/.test(line.slice(0, i))) {
      const m = line.slice(i).match(/^#\s*[A-Za-z_]\w*/);
      if (m) { push("op", m[0]); i += m[0].length; continue; }
    }

    if (lang === "py" && ch === "@") {
      const m = line.slice(i).match(/^@[A-Za-z_][\w.]*/);
      if (m) { push("prop", m[0]); i += m[0].length; continue; }
    }

    if (lang === "sh" && ch === "$") {
      const m = line.slice(i).match(/^\$(?:\{[A-Za-z_]\w*\}|[A-Za-z_]\w*|[0-9@#?*!$])/);
      if (m) { push("prop", m[0]); i += m[0].length; continue; }
    }

    if (lang === "css") {
      if (ch === "@") {
        const m = line.slice(i).match(/^@[a-zA-Z-]+/);
        if (m) { push("kw", m[0]); i += m[0].length; continue; }
      }
      if (ch === "#") {
        const m = line.slice(i).match(/^#[0-9a-fA-F]{3,8}\b/);
        if (m) { push("num", m[0]); i += m[0].length; continue; }
      }
      if ((ch >= "0" && ch <= "9") || (ch === "." && line[i + 1] >= "0" && line[i + 1] <= "9")) {
        const m = line.slice(i).match(/^(?:\d+(?:\.\d+)?|\.\d+)(?:[a-zA-Z%]+)?/);
        if (m) { push("num", m[0]); i += m[0].length; continue; }
      }
      if (ch === "." && /[A-Za-z_-]/.test(line[i + 1] || "")) {
        const m = line.slice(i).match(/^\.[A-Za-z_-][A-Za-z0-9_-]*/);
        if (m) { push("prop", m[0]); i += m[0].length; continue; }
      }
      if (ch === "-" || ch === "_" || (ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z")) {
        const m = line.slice(i).match(/^(?:--|-?[A-Za-z_])[A-Za-z0-9_-]*/);
        if (m) {
          const j = i + m[0].length;
          const type = /^\s*:/.test(line.slice(j)) ? "prop" : line[j] === "(" ? "fn" : null;
          push(type, m[0]);
          i = j;
          continue;
        }
      }
      push(null, ch);
      i++;
      continue;
    }

    if (ch >= "0" && ch <= "9") {
      const m = line.slice(i).match(/^(?:0[xXbBoO][0-9a-fA-F_]+|\d[\d_]*(?:\.[\d_]+)?(?:[eE][+-]?\d+)?)/);
      if (m) { push("num", m[0]); i += m[0].length; continue; }
    }

    if (ch === "_" || (ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z")) {
      const m = line.slice(i).match(/^[A-Za-z_][A-Za-z0-9_]*/);
      const word = m[0], j = i + word.length;
      const key = g.ci ? word.toUpperCase() : word;
      let type = null;
      if (g.kw.has(key)) type = "kw";
      else if (g.types && g.types.has(word)) type = "type";
      else if (line[j] === "(") type = "fn";
      push(type, word);
      i = j;
      continue;
    }

    push(null, ch);
    i++;
  }
  return out;
}

export function highlightLine(line, lang) {
  if (!line || !GRAMMARS[lang]) return line || "";
  const tokens = tokenizeLine(line, lang);
  if (tokens.length === 1 && !tokens[0].type) return tokens[0].text;
  return tokens.map(t => t.type ? html`<span class=${"tok-" + t.type}>${t.text}</span>` : t.text);
}

export function highlightText(text, lang, maxChars = 60000) {
  if (!text || !lang || !GRAMMARS[lang] || text.length > maxChars) return text;
  const lines = text.split("\n");
  const out = [];
  for (let i = 0; i < lines.length; i++) {
    if (i > 0) out.push("\n");
    const rendered = highlightLine(lines[i], lang);
    if (Array.isArray(rendered)) out.push(...rendered);
    else if (rendered) out.push(rendered);
  }
  return out;
}
