// The part of Markdown that models use most. Builds elements, never markup: text stays text.
import { html } from "./vendor/preact.js";
import { CopyButton } from "./copy.js";
import { highlightText, normalizeLang } from "./highlight.js";

function inline(text) {
  const out = [];
  let last = 0;
  for (const m of text.matchAll(/(`+)([^`]|[^`][^]*?[^`])\1(?!`)|\*\*(\S(?:[^]*?\S)?)\*\*|(?<![\w*])\*([^\s*](?:[^*\n]*[^\s*])?)\*(?![\w*])|\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)\)/g)) {
    if (m.index > last) out.push(text.slice(last, m.index));
    if (m[2] !== undefined) out.push(html`<code>${m[2]}</code>`);
    else if (m[3] !== undefined) out.push(html`<b>${inline(m[3])}</b>`);
    else if (m[4] !== undefined) out.push(html`<i>${inline(m[4])}</i>`);
    else out.push(html`<a href=${m[6]} title=${m[6]} target="_blank" rel="noopener noreferrer">${m[5]}</a>`);
    last = m.index + m[0].length;
  }
  if (last < text.length) out.push(text.slice(last));
  return out;
}

const cells = line => line.trim().replace(/^\||\|$/g, "").split("|").map(c => c.trim());
const ITEM = /^(\s*)(?:[-*+]|(\d+)[.)])\s+(.*)$/;

export function Markdown({ text, onToggleCheck }) {
  const lines = text.split("\n"), out = [];
  let i = 0, paragraph = [], checkCount = 0;
  const flush = () => {
    if (paragraph.length) out.push(html`<p>${inline(paragraph.join("\n"))}</p>`);
    paragraph = [];
  };
  while (i < lines.length) {
    const line = lines[i];
    const fence = line.match(/^\s*(```+|~~~+)(.*)$/);
    if (fence) {
      flush();
      const lang = normalizeLang(fence[2]);
      const code = [];
      for (i++; i < lines.length && !lines[i].trim().startsWith(fence[1]); i++) code.push(lines[i]);
      i++;
      const source = code.join("\n");
      out.push(html`<div class="code-block"><pre><code>${highlightText(source, lang)}</code></pre>
        <${CopyButton} text=${source} label="Copy code" cls="copy-btn" /></div>`);
      continue;
    }
    const heading = line.match(/^#{1,6}\s+(.*)$/), item = line.match(ITEM);
    if (heading) {
      flush();
      out.push(html`<h4>${inline(heading[1])}</h4>`);
    } else if (item) {
      flush();
      const cb = !item[2] && item[3].match(/^\[([ xX])\]\s+(.*)$/);
      if (cb) {
        const isDone = cb[1] === "x" || cb[1] === "X";
        const idx = checkCount++;
        out.push(html`<div class="item item-check" style=${{ marginLeft: Math.min(item[1].length, 12) * 8 + "px" }}>
          <label class=${"md-check" + (isDone ? " done" : "") + (onToggleCheck ? " interactive" : "")}>
            <input type="checkbox" checked=${isDone} disabled=${!onToggleCheck}
              onChange=${onToggleCheck ? () => onToggleCheck(idx) : undefined} />
            <span>${inline(cb[2])}</span>
          </label>
        </div>`);
      } else {
        out.push(html`<div class="item" style=${{ marginLeft: Math.min(item[1].length, 12) * 8 + "px" }}>
          <span>${item[2] ? item[2] + "." : "•"}</span><div>${inline(item[3])}</div></div>`);
      }
    } else if (line.includes("|") && /^[\s|:-]*-[\s|:-]*$/.test(lines[i + 1] || "") && lines[i + 1].includes("|")) {
      flush();
      const head = cells(line), rows = [];
      for (i += 2; i < lines.length && lines[i].includes("|"); i++) rows.push(cells(lines[i]));
      out.push(html`<div class="scroll"><table><tr>${head.map(c => html`<th>${inline(c)}</th>`)}</tr>
        ${rows.map(r => html`<tr>${r.map(c => html`<td>${inline(c)}</td>`)}</tr>`)}</table></div>`);
      continue;
    } else if (!line.trim()) flush();
    else paragraph.push(line);
    i++;
  }
  flush();
  return html`<div class="md">${out}</div>`;
}
