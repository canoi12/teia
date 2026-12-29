// The panel of a bot: name, model, soul, memory and the projects it reaches.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { BOT_COLORS, BOT_ICONS, BotAvatar, BotIconSvg, ConfirmDelete, botHue, formatSize, nameOf } from "./canvas.js";
import { CopyButton } from "./copy.js";
import { botCatalog } from "./catalog.js";
import { FileTree } from "./filetree.js";
import { Markdown } from "./markdown.js";
import { botStyles, defaultBotStyle, dropBotStyle } from "./bot_styles.js";
import { ModelPicker } from "./picker.js";
import { isLight, loadTheme, tint, useTheme } from "./theme.js";

const FIELDS = ["name", "label", "color", "avatar", "avatar_url", "style", "model", "soul", "memory"];

// The plans, sketches, widgets or plugin documents of the bot. Without onOpen or onRemove the row
// does not offer it. Both receive the whole item, so a plugin document can name its plugin too.
function AssetList({ kind, items, empty, onOpen, onRemove }) {
  return html`${items.map(item => html`<div key=${item.path} class="bot-plan-row">
    ${onOpen ? html`<button type="button" class="link bot-plan-open" title=${item.path}
        onClick=${() => onOpen(item)}>${item.title || item.slug}</button>
      <button type="button" class="bot-plan-btn" onClick=${() => onOpen(item)}>Open</button>`
      : html`<span class="bot-plan-open" title=${item.path}>${item.title || item.slug}</span>`}
    ${onRemove && html`<${ConfirmDelete} label=${`Delete ${item.path}`} resetKey=${item.path}
      onConfirm=${() => onRemove(item)} />`}
  </div>`)}
  ${!items.length && html`<p>${empty}</p>`}`;
}

// The other files of the directory of the bot: a tree, or what matches the filter, and the chosen one.
function BotFiles({ path, files, attempt, refreshLists }) {
  const [query, setQuery] = useState("");
  const [shown, setShown] = useState({}); // { path, text, error } of the chosen file
  const wanted = useRef(); // an answer for another file comes too late
  const file = files.find(f => f.path === shown.path);
  const show = chosen => { wanted.current = chosen; setShown({ path: chosen }); };
  const open = async f => {
    show(f.path);
    let answer;
    try {
      answer = { text: (await api(path + "/files", { path: f.path })).text };
    } catch (e) {
      answer = { error: e.message };
    }
    if (wanted.current === f.path) setShown({ path: f.path, ...answer });
  };
  const remove = gone => attempt(async () => {
    await api(path + "/files/remove", { path: gone });
    if (wanted.current === gone) show();
    await refreshLists();
  });
  const needle = query.trim().toLowerCase();
  const matches = files.filter(f => f.path.toLowerCase().includes(needle));
  return html`<input class="bot-files-filter" type="search" placeholder="filter files" aria-label="Filter files"
      value=${query} onInput=${e => setQuery(e.currentTarget.value)} />
    <div hidden=${!!needle}><${FileTree} files=${files} startFolded selectedPath=${shown.path} onSelect=${open} /></div>
    ${needle && html`<div class="ft-tree bot-matches">
        ${matches.map(f => html`<button key=${f.path} type="button" class=${"ft-row ft-file" + (f.path === shown.path ? " active" : "")}
          onClick=${() => open(f)}><span class="ft-name">${f.path}</span></button>`)}
        ${!matches.length && html`<div class="ft-msg">No matching files.</div>`}
      </div>`}
    ${file && html`<div key=${file.path} class="bot-preview">
      <div class="bot-preview-head"><span>${file.path}</span><small>${formatSize(file.size)}</small>
        ${shown.text !== undefined && html`<${CopyButton} text=${shown.text} label="Copy content" cls="copy-btn" />`}
        <${ConfirmDelete} label="Delete file" resetKey=${file.path} onConfirm=${() => remove(file.path)} /></div>
      ${shown.error ? html`<p class="problem">${shown.error}</p>`
        : shown.text === undefined ? html`<p>Loading...</p>`
        : html`<div class="bot-preview-body">${/\.md$/i.test(file.path)
          ? html`<${Markdown} text=${shown.text} />` : html`<pre>${shown.text}</pre>`}</div>`}
    </div>`}`;
}

// A canvas style as it looks at rest, in the color of the bot.
const PREVIEW = 72;
function StylePreview({ style, name, hue }) {
  const ref = useRef(), theme = useTheme();
  useEffect(() => {
    const canvas = ref.current, dpr = window.devicePixelRatio || 1;
    canvas.width = canvas.height = PREVIEW * dpr; // also clears it
    const ctx = canvas.getContext("2d"), scale = PREVIEW * dpr / (style.radius * 3.4);
    ctx.translate(canvas.width / 2, canvas.height / 2);
    ctx.scale(scale, scale);
    try {
      style.draw(ctx, { name, hue, radius: style.radius, activity: null },
        { time: 0, seed: 1, light: isLight(), tint, active: false, reduced: true, motion: { x: 0, y: 0 }, busy: { nodes: 0, links: 0 }, zoom: 1, dt: 0 });
    } catch (e) {
      dropBotStyle(style, e);
    }
  }, [style, hue, theme]);
  return html`<canvas ref=${ref} aria-hidden="true" />`;
}

function resizeAvatarFile(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onerror = () => reject(new Error("could not read image file"));
    reader.onload = () => {
      const img = new Image();
      img.onerror = () => reject(new Error("unsupported image file"));
      img.onload = () => {
        const size = 128;
        const c = document.createElement("canvas");
        c.width = size; c.height = size;
        const ctx = c.getContext("2d");
        const side = Math.min(img.width, img.height);
        const sx = (img.width - side) / 2, sy = (img.height - side) / 2;
        ctx.drawImage(img, sx, sy, side, side, 0, 0, size, size);
        let url = c.toDataURL("image/webp", 0.86);
        if (!url.startsWith("data:image/webp;base64,")) url = c.toDataURL("image/png");
        if (url.length > 128 * 1024) url = c.toDataURL("image/jpeg", 0.82);
        if (url.length > 128 * 1024) reject(new Error("image is too large after resizing"));
        else resolve(url);
      };
      img.src = reader.result;
    };
    reader.readAsDataURL(file);
  });
}

// Same decisions on both sides, whatever the key order the server used.
const samePolicy = (a, b) => !!a && !!b && Object.keys({ ...a, ...b }).every(k => a[k] === b[k]);

// What the bot may do without asking: a preset picker and what it means for each capability.
// Saved at once, since it is not a text field and a bot in use should not wait for Save.
function PolicyPicker({ was, path, onSaved, setNote }) {
  const [info, setInfo] = useState(null);
  const [saving, setSaving] = useState(false);
  useEffect(() => { api("/api/policy/presets").then(setInfo).catch(e => setNote(e.message)); }, []);
  if (!info) return null;
  const current = info.presets.find(p => samePolicy(p.policy, was.policy));
  const custom = was.policy && !current;
  const choose = async e => {
    const preset = info.presets.find(p => p.id === e.currentTarget.value);
    setNote("");
    setSaving(true);
    try {
      onSaved(await api(path, { policy: preset ? preset.policy : null }));
    } catch (err) {
      setNote(err.message);
    } finally {
      setSaving(false);
    }
  };
  const shown = current || (custom ? { policy: was.policy, description: "A custom policy set through the API." } : null);
  return html`<div class="bot-policy">
    <label>policy
      <select disabled=${saving} value=${current ? current.id : custom ? "custom" : ""} onChange=${choose}>
        <option value="">No policy (per conversation)</option>
        ${info.presets.map(p => html`<option key=${p.id} value=${p.id}>${p.label}</option>`)}
        ${custom && html`<option value="custom" disabled>Custom</option>`}
      </select></label>
    ${was.policy_error && html`<small class="problem">${was.policy_error}</small>`}
    <small>${shown ? shown.description : "Each conversation chooses its own approval level."}</small>
    ${shown && html`<dl class="bot-policy-caps">
      ${info.capabilities.map(c => html`<div key=${c}><dt>${c}</dt><dd>${shown.policy[c] || "ask"}</dd></div>`)}
    </dl>`}
  </div>`;
}

export function BotPanel({ bot, projects, defaults, catalog, refreshModels, act, onClose }) {
  const [was, setWas] = useState(null); // as it is on the server
  const [form, setForm] = useState({});
  const [note, setNote] = useState("");
  const [removing, setRemoving] = useState(false);
  const fileRef = useRef();
  // Connected projects come first, as they were when the panel opened: a click must not move the rows.
  const connectedFirst = useRef(new Set(bot.projects)).current;
  useTheme();
  useEffect(() => { loadTheme(); }, []); // a style may have been added meanwhile
  const styles = botStyles();
  const path = "/api/bots/" + bot.id;
  const changed = was ? FIELDS.filter(f => form[f] !== undefined && form[f] !== (was[f] || "")) : [];
  const attempt = async fn => {
    try {
      await fn();
    } catch (e) {
      setNote(e.message);
    }
  };
  // Only the lists: a newer soul or memory in `was` would let Save overwrite what the bot wrote meanwhile.
  const refreshLists = async () => {
    const r = await api(path);
    setWas(prev => prev ? { ...prev, plans: r.plans, sketches: r.sketches, widgets: r.widgets, plugin_docs: r.plugin_docs, files: r.files } : r);
  };
  // The bot may write to its memory while this is open: show it, unless there are edits to lose.
  useEffect(() => {
    if (changed.length) return;
    let timer, stopped = false;
    const load = async () => {
      await attempt(async () => { const r = await api(path); if (!stopped) setWas(r); });
      if (!stopped) timer = setTimeout(load, 3000);
    };
    load();
    return () => { stopped = true; clearTimeout(timer); };
  }, [changed.length > 0]);
  if (!was) return html`<aside><h2>${bot.name}<button class="icon" aria-label="Close" onClick=${onClose}>×</button></h2>
    <p class="problem">${note}</p></aside>`;

  const value = f => form[f] !== undefined ? form[f] : was[f] || "";
  const edit = f => e => { setNote(""); setForm({ ...form, [f]: e.currentTarget.value }); };
  const limits = was.limits || {};
  // The server counts bytes with #text, so count with the same unit; only near the limit is it useful.
  const withBytes = (name, limit) => {
    const n = new TextEncoder().encode(value(name)).length;
    return html`<span>${name}${n >= limit * 0.75 && html`<small> · ${n}/${limit} bytes</small>`}</span>`;
  };
  const save = e => {
    e.preventDefault();
    attempt(async () => {
      const body = { was: { soul: was.soul, memory: was.memory } };
      for (const f of changed) body[f] = form[f];
      setWas(await api(path, body));
      setForm({});
      setNote("saved");
      await act.reload();
    });
  };
  const remove = () => attempt(async () => {
    await api(path + "/remove", {});
    onClose();
    await act.reload();
  });
  const onPickImage = async e => {
    const file = e.currentTarget.files && e.currentTarget.files[0];
    e.currentTarget.value = "";
    if (!file) return;
    setNote("");
    try {
      const url = await resizeAvatarFile(file);
      setForm(f => ({ ...f, avatar: "image", avatar_url: url }));
    } catch (err) {
      setNote(err.message);
    }
  };
  const curAvatar = value("avatar") || "spider";
  const curStyle = value("style") || defaultBotStyle();
  const curAvatarUrl = value("avatar_url");
  const previewName = value("name") || bot.name;
  const hue = botHue(bot.id, previewName, value("color") || null);
  const previewLetter = ((previewName || "").trim().match(/[a-zA-Z0-9]/) || ["?"])[0].toUpperCase();
  const rows = [...projects].sort((a, b) =>
    connectedFirst.has(b.id) - connectedFirst.has(a.id) || nameOf(a.path).localeCompare(nameOf(b.path)));
  const plans = was.plans || bot.plans || [];
  const sketches = was.sketches || bot.sketches || [];
  const widgets = was.widgets || bot.widgets || [];
  const pluginDocs = was.plugin_docs || bot.plugin_docs || [];
  // The creation buttons on the bot card come from the catalog; name them from there, not by hand.
  const createEntries = botCatalog(defaults, act);
  const createHint = (id, text) => {
    const entry = createEntries.find(x => x.id === id);
    return entry ? `${text} Use + ${entry.title} on the bot card.` : text;
  };
  // Plans, sketches, widgets and plugin documents have their own lists, with Open and Delete.
  const listed = new Set([...plans, ...sketches, ...widgets, ...pluginDocs].map(item => item.path));
  const files = was.files.filter(f => !listed.has(f.path));
  const formId = "bot-form-" + bot.id; // Save sits outside the form, at the end of the panel
  return html`<aside>
    <h2 class="bot-panel-head">
      <${BotAvatar} name=${previewName} id=${bot.id} color=${value("color")} avatar=${curAvatar} avatarUrl=${curAvatarUrl} />
      <span class="bot-panel-title">
        <span>${bot.name}</span>
        ${value("label") && html`<small class="bot-label-pill">${value("label")}</small>`}
      </span>
      <button class="icon" aria-label="Close" onClick=${onClose}>×</button>
    </h2>
    <form id=${formId} class="fields" onSubmit=${save}>
      <label>name<input value=${value("name")} onInput=${edit("name")} /></label>
      <label>label<input value=${value("label")} maxLength=${64} placeholder="Short role or tag (e.g. Orchestrator, Frontend)" onInput=${edit("label")} /></label>
      <div class="field-group">
        <span class="field-label">avatar</span>
        <div class="bot-avatars" role="radiogroup" aria-label="Bot avatar">
          ${BOT_ICONS.map(ic => html`<button key=${ic.id} type="button"
            class=${"bot-icon-btn" + (curAvatar === ic.id ? " active" : "")}
            title=${ic.label} aria-label=${ic.label}
            onClick=${() => { setNote(""); setForm({ ...form, avatar: ic.id }); }}>
            <${BotIconSvg} id=${ic.id} size=${15} />
          </button>`)}
          <button type="button" class=${"bot-avatar-opt" + (curAvatar === "letter" ? " active" : "")}
            onClick=${() => { setNote(""); setForm({ ...form, avatar: "letter" }); }}>
            <span class="bot-avatar-opt-letter">${previewLetter}</span><span>Initial</span>
          </button>
          <button type="button" class=${"bot-avatar-opt" + (curAvatar === "image" ? " active" : "")}
            onClick=${() => fileRef.current && fileRef.current.click()}>
            ${curAvatarUrl
              ? html`<img class="bot-avatar-opt-thumb" src=${curAvatarUrl} alt="" /><span>Change image</span>`
              : html`<span>Upload image…</span>`}
          </button>
          <input ref=${fileRef} type="file" accept="image/png,image/jpeg,image/webp" hidden onChange=${onPickImage} />
        </div>
      </div>
      <div class="field-group">
        <span class="field-label">canvas style</span>
        <div class="bot-avatars" role="radiogroup" aria-label="Bot canvas style">
          ${styles.map(s => html`<button key=${s.id} type="button" role="radio" aria-checked=${curStyle === s.id}
            class=${"bot-style-opt" + (curStyle === s.id ? " active" : "")} title=${s.error || s.label}
            onClick=${() => { setNote(""); setForm({ ...form, style: s.id }); }}>
            <${StylePreview} style=${s.look} name=${previewName} hue=${hue} /><span>${s.label}</span>
          </button>`)}
        </div>
        ${styles.filter(s => s.error).map(s => html`<p key=${s.id} class="problem">${s.label}: ${s.error}</p>`)}
      </div>
      <div class="field-group">
        <span class="field-label">color</span>
        <div class="bot-colors" role="radiogroup" aria-label="Bot color">
          <button type="button"
            class=${"bot-swatch bot-swatch-auto" + (!value("color") ? " active" : "")}
            title="Automatic color"
            style=${{ "--swatch": `hsl(${botHue(bot.id, value("name") || bot.name)} 75% 58%)` }}
            onClick=${() => { setNote(""); setForm({ ...form, color: "" }); }}>Auto</button>
          ${BOT_COLORS.map(hex => html`<button key=${hex} type="button"
            class=${"bot-swatch" + (value("color").toLowerCase() === hex ? " active" : "")}
            style=${{ background: hex }}
            title=${hex} aria-label=${"Color " + hex}
            onClick=${() => { setNote(""); setForm({ ...form, color: hex }); }} />`)}
          <label class=${"bot-swatch bot-swatch-custom" + (value("color") && !BOT_COLORS.includes(value("color").toLowerCase()) ? " active" : "")}
            title="Custom color"
            style=${value("color") ? { background: value("color") } : undefined}>
            <input type="color" aria-label="Custom bot color"
              value=${value("color") || "#5aa9ff"}
              onInput=${e => { setNote(""); setForm({ ...form, color: e.currentTarget.value.toLowerCase() }); }} />
            <span>+</span>
          </label>
        </div>
      </div>
      <label>model
        <div class="bot-model">
          <input list="models" value=${value("model")} placeholder=${defaults.model || "provider/model"} onInput=${edit("model")} />
          <${ModelPicker} value=${value("model")} placeholder=${defaults.model || "provider/model"}
            models=${catalog && catalog.models} loading=${catalog && catalog.loading} onRefresh=${refreshModels}
            align="right" down=${true} label="Bot model"
            onSelect=${m => { setNote(""); setForm({ ...form, model: m }); }} />
        </div>
      </label>
      <label>${withBytes("soul", limits.text || 16000)}<textarea rows="9" value=${value("soul")} onInput=${edit("soul")}
        placeholder="Who this bot is and how it works: role, priorities, tone, which agent to use for what..." /></label>
      <label>${withBytes("memory", limits.long_memory || 6000)}<textarea rows="9" value=${value("memory")} onInput=${edit("memory")}
        placeholder="One note per line. Ask the bot to remember something, or write here." /></label>
    </form>
    <h3>permissions</h3>
    <${PolicyPicker} was=${was} path=${path} setNote=${setNote} onSaved=${r => { setWas(prev => prev ? { ...prev, policy: r.policy ?? null, policy_error: r.policy_error ?? null } : r); act.reload(); }} />
    <h3>projects it can use</h3>
    ${rows.map(p => html`<label key=${p.id} class="check bot-project" title=${p.path}><input type="checkbox" checked=${bot.projects.includes(p.id)}
      onChange=${e => act.connect(bot.id, p.id, e.currentTarget.checked)} /><span>${nameOf(p.path)}<small>${p.path}</small></span></label>`)}
    ${!projects.length && html`<p>This workspace has no projects yet.</p>`}
    <details class="bot-section"><summary>plans · ${plans.length}</summary>
      <${AssetList} kind="plan" items=${plans} empty="No plans yet. Use + Plan on the bot card."
        onOpen=${act.openPlan && (item => act.openPlan(bot.id, item.slug, item.title))}
        onRemove=${act.removePlan && (item => attempt(() => act.removePlan(bot.id, item.slug).then(refreshLists)))} />
    </details>
    <details class="bot-section"><summary>sketches · ${sketches.length}</summary>
      <${AssetList} kind="sketch" items=${sketches} empty=${createHint("sketch", "No sketches yet.")}
        onOpen=${act.openSketch && (item => act.openSketch(bot.id, item.slug, item.title))}
        onRemove=${act.removeSketch && (item => attempt(() => act.removeSketch(bot.id, item.slug).then(refreshLists)))} />
    </details>
    <details class="bot-section"><summary>widgets · ${widgets.length}</summary>
      <${AssetList} kind="widget" items=${widgets} empty=${createHint("widget", "No widgets yet.")}
        onOpen=${act.openWidget && (item => act.openWidget(bot.id, item.slug, item.title))}
        onRemove=${act.removeWidget && (item => attempt(() => act.removeWidget(bot.id, item.slug).then(refreshLists)))} />
    </details>
    <details class="bot-section"><summary>plugins · ${pluginDocs.length}</summary>
      <${AssetList} kind="plugin document" items=${pluginDocs} empty="No plugin documents yet. Use a + button on the bot card, if a plugin is approved."
        onOpen=${act.openPlugin && (item => act.openPlugin({ botId: bot.id, type: item.type, slug: item.slug, title: item.title }))}
        onRemove=${act.removePluginDoc && (item => attempt(() => act.removePluginDoc(bot.id, item.type, item.slug).then(refreshLists)))} />
    </details>
    <details class="bot-section"><summary>files · ${files.length}</summary>
      <pre>${was.dir}</pre>
      ${was.truncated && html`<p><small>Showing the first ${was.files.length} files; anything hidden is also missing from the bot's skill list.</small></p>`}
      ${files.length > 0 ? html`<${BotFiles} path=${path} files=${files} attempt=${attempt} refreshLists=${refreshLists} />`
        : html`<p>${was.files.length ? "Plans, sketches, widgets and plugin documents are listed above; nothing else here yet."
          : "Documents, skills and old notes of the bot show up here."}</p>`}
    </details>
    <p>${removing
      ? html`<button class="danger" onClick=${remove}>Remove ${bot.name}</button> <button onClick=${() => setRemoving(false)}>Cancel</button><br />
        <small>Its conversations leave the page. Its files stay in its directory.</small>`
      : html`<button class="danger" onClick=${() => setRemoving(true)}>Remove bot...</button>`}</p>
    ${(changed.length > 0 || note) && html`<div class=${"row" + (changed.length ? " bot-savebar" : "")}><button form=${formId} disabled=${!changed.length}>Save</button>
      ${changed.length > 0 && html`<button type="button" onClick=${() => { setForm({}); setNote(""); }}>Discard changes</button>`}
      <small class=${note === "saved" ? "" : "problem"} title=${note}>${note}</small></div>`}
  </aside>`;
}
