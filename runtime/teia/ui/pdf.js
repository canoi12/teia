// Native PDF window: the browser's own viewer in a same-origin iframe. Display only.
import { html, useState, useEffect } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api, withToken } from "./api.js";
import { CloseIcon } from "./botdoc.js";
import { ReloadIcon } from "./widget.js";
import { formatSize } from "./canvas.js";

const PdfIcon = () => html`<${Svg} name="file" size=${15} />`;

export function PdfWindow({ scope, id, cwd, path, title, onBack, onClose }) {
  const [url, setUrl] = useState("");
  const [name, setName] = useState("");
  const [size, setSize] = useState(null);
  const [loading, setLoading] = useState(true);
  const [problem, setProblem] = useState("");
  const [reloadSeq, setReloadSeq] = useState(0);

  // Posts to /api/pdf so a rewritten file or an expired URL is fixed by pressing Reload again.
  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setProblem("");
    const body = { scope, id, path };
    if (cwd) body.cwd = cwd;
    api("/api/pdf", body).then(
      r => {
        if (cancelled) return;
        setUrl(r.url || "");
        setName(r.name || "");
        setSize(r.size ?? null);
        setLoading(false);
      },
      e => {
        if (cancelled) return;
        setUrl("");
        setProblem(e.message || "Cannot open the PDF");
        setLoading(false);
      }
    );
    return () => { cancelled = true; };
  }, [scope, id, cwd, path, reloadSeq]);

  const reload = () => setReloadSeq(n => n + 1);
  const src = url ? withToken(url) : "";

  return html`<div class="widget-shell">
    <div class="widget-topbar">
      ${onBack && html`<button type="button" class="fg-back" onClick=${onBack}>← Back</button>`}
      <span class="widget-bar-icon"><${PdfIcon} /></span>
      <span class="widget-title" title=${title || path}>${title || path}</span>
      ${size != null && html`<span class="explorer-size">${formatSize(size)}</span>`}
      <div class="widget-top-actions">
        <button type="button" class="widget-btn" title="Open again: a rewritten file or an expired link is fixed here"
          onClick=${reload}><${ReloadIcon} /><span>Reload</span></button>
        <button type="button" class="widget-btn" disabled=${!src}
          onClick=${() => window.open(src, "_blank", "noopener")}>Open in new tab</button>
        ${onClose && html`<button type="button" class="icon head-btn danger-hover" aria-label="Close" title="Close"
          onClick=${onClose}><${CloseIcon} /></button>`}
      </div>
    </div>
    <div class="widget-main-pane">
      ${problem ? html`<div class="fg-empty fg-err">${problem}</div>`
        : loading ? html`<div class="fg-empty">Loading PDF...</div>`
        : html`<iframe class="pdf-frame" src=${src} title=${name || title || "PDF"} />`}
    </div>
  </div>`;
}
