// Appearance tab of Settings: the scene and its theme.
import { html, useState, useEffect } from "./vendor/preact.js";
import { CopyPath } from "./canvas.js";
import { brokenParts } from "./parts.js";
import { SAFE, loadTheme, setTheme, themeOf, useTheme } from "./theme.js";

// A small drawing of the page in the colors of a theme.
const ThemePreview = ({ colors: c }) => html`<span class="theme-preview" style=${{ background: c.bg, borderColor: c.line }} aria-hidden="true">
  <span style=${{ background: c.card, borderColor: c.line }}>
    <i style=${{ background: c.fg, width: "70%" }}></i>
    <i style=${{ background: c.dim, width: "45%" }}></i>
  </span>
  <span class="theme-dots">${["accent", "ok", "warn", "err", "alt"].map(k => html`<i key=${k} style=${{ background: c[k] }}></i>`)}</span>
</span>`;

const THEME_EXAMPLE = `{
  "name": "My theme",
  "scheme": "dark",
  "colors": { "bg": "#101418", "card": "#1a2027", "accent": "#ffb347" }
}`;

export function AppearancePane({ onError }) {
  const { dir, scene, active, scenes } = useTheme(), [busy, setBusy] = useState(false), [asking, setAsking] = useState(null);
  useEffect(() => { loadTheme(); }, []); // one may have been added meanwhile
  const pick = async id => {
    setBusy(true); setAsking(null); onError("");
    try { await setTheme(id); } catch (e) { onError(e.message); } finally { setBusy(false); }
  };
  const here = scenes.find(s => s.id === scene);
  return html`<div class="settings-form">
    ${SAFE && html`<p class="settings-hint">This is the safe page: it keeps the original look. Your choice is for the normal page.</p>`}
    <section class="settings-section">
      <div class="settings-section-head">
        <h3>Scene</h3>
        <span class="settings-count">${scenes.length} installed</span>
      </div>
      <small class="settings-hint">What the canvas looks like: how bots, projects and threads are drawn.</small>
      <div class="theme-list" role="radiogroup" aria-label="Scene">
        ${scenes.map(s => html`<div key=${s.id}>
          <button type="button" role="radio" aria-checked=${s.id === scene} disabled=${busy} class=${"theme-opt scene-opt" + (s.id === scene ? " active" : "")}
            onClick=${() => { if (s.id !== scene) s.code ? setAsking(s.id) : pick(themeOf(s)); }}>
            <span class="theme-name">${s.name}</span>
            <span class="settings-count">${s.themes.length} ${s.themes.length === 1 ? "theme" : "themes"}</span>
          </button>
          ${asking === s.id && html`<div class="theme-warn">
            <span>This scene has code. It can do everything this page can: read conversations, start agents and approve edits.</span>
            <button type="button" class="explorer-btn primary" disabled=${busy} onClick=${() => pick(themeOf(s))}>Use it</button>
            <button type="button" class="explorer-btn" onClick=${() => setAsking(null)}>Cancel</button>
          </div>`}
          ${s.id === scene && brokenParts().map(({ name, error }) => html`<div key=${name} class="settings-err">${error.url.replace(/^.*themes\//, "")}: ${error.message}</div>`)}
        </div>`)}
      </div>
      ${dir && html`<details class="settings-help">
        <summary>Add a scene</summary>
        <p>Put its folder here. It is a folder with a <code>theme.json</code> and the files that draw:</p>
        <${CopyPath} path=${dir + "/"} />
        <p>Then press Refresh at the top of this panel. What it does not draw stays as in Teia.</p>
      </details>`}
    </section>

    ${here && html`<section class="settings-section">
      <div class="settings-section-head">
        <h3>Themes of ${here.name}</h3>
        <span class="settings-count">${here.themes.length} installed</span>
      </div>
      <small class="settings-hint">The colors and fonts of the whole page. Each scene has its own, and remembers the last one you used.</small>
      <div class="theme-grid" role="radiogroup" aria-label="Theme">
        ${here.themes.map(t => html`<button key=${t.id} type="button" role="radio" aria-checked=${t.id === active} disabled=${busy}
          class=${"theme-opt theme-tile" + (t.id === active ? " active" : "")} onClick=${() => pick(t.id)}>
          <${ThemePreview} colors=${t.colors} />
          <span class="theme-name">${t.name}</span>
        </button>`)}
      </div>
      ${here.themes.flatMap(t => t.problems.map(p => html`<div key=${t.id + p} class="settings-err">${t.name}: ${p}</div>`))}
      ${dir && html`<details class="settings-help">
        <summary>Add a theme to ${here.name}</summary>
        <p>Save a file such as <code>my-theme.json</code> here:</p>
        <${CopyPath} path=${`${dir}/${here.id}/colors/`} />
        <pre>${THEME_EXAMPLE}</pre>
        <p>Then press Refresh at the top of this panel. Anything you leave out comes from ${here.name},
        from the chain its <code>theme.json</code> declares with <code>"extends"</code>, and finally from Base.</p>
      </details>`}
    </section>`}
  </div>`;
}
