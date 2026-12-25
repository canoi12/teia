// The panel of a bot: name, model, soul, memory and the projects it reaches.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { BOT_COLORS, BOT_ICONS, BotAvatar, BotIconSvg, ConfirmDelete, botHue, nameOf } from "./canvas.js";
import { ModelPicker, SpiderIcon } from "./picker.js";

// One file of the directory of the bot: opens to show its text, and can be deleted.
function File({ path, file }) {
  const [text, setText] = useState(null);
  const [asking, setAsking] = useState(false);
  const [gone, setGone] = useState(false);
  const attempt = fn => fn().catch(e => setText(e.message));
  const toggle = () => text !== null ? setText(null)
    : attempt(async () => setText((await api(path + "/files", { path: file.path })).text));
  const remove = () => attempt(async () => { await api(path + "/files/remove", { path: file.path }); setGone(true); });
  if (gone) return null;
  return html`<div class="file">
    <button class="link" aria-expanded=${text !== null} onClick=${toggle}>${file.path}</button>
    ${asking ? html`<button class="danger" onClick=${remove}>Delete for good</button><button onClick=${() => setAsking(false)}>Cancel</button>`
      : html`<button class="icon" aria-label=${"Delete " + file.path} onClick=${() => setAsking(true)}>×</button>`}
    ${text !== null && html`<pre>${text}</pre>`}
  </div>`;
}

const FIELDS = ["name", "color", "avatar", "avatar_url", "style", "model", "soul", "memory"];

const WebStyleIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <circle cx="8" cy="8" r="2.2" stroke="currentColor" stroke-width="1.25" />
  <circle cx="8" cy="8" r="5.5" stroke="currentColor" stroke-width="1.1" stroke-dasharray="2.6 1.8" />
  <path d="M8 1.5v13M1.5 8h13M3.4 3.4l9.2 9.2M12.6 3.4l-9.2 9.2" stroke="currentColor" stroke-width="1.1" stroke-linecap="round" />
</svg>`;

const OrbStyleIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <circle cx="8" cy="8" r="5.5" stroke="currentColor" stroke-width="1.4" />
  <path d="M5.6 5.8a3.2 3.2 0 0 1 2.8-1.4" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" />
</svg>`;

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

export function BotPanel({ bot, projects, defaults, catalog, refreshModels, act, onClose }) {
  const [was, setWas] = useState(null); // as it is on the server
  const [form, setForm] = useState({});
  const [note, setNote] = useState("");
  const [removing, setRemoving] = useState(false);
  const fileRef = useRef();
  const path = "/api/bots/" + bot.id;
  const changed = was ? FIELDS.filter(f => form[f] !== undefined && form[f] !== (was[f] || "")) : [];
  const attempt = async fn => {
    try {
      await fn();
    } catch (e) {
      setNote(e.message);
    }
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
  const curStyle = value("style") || "web";
  const curAvatarUrl = value("avatar_url");
  const previewName = value("name") || bot.name;
  const previewLetter = ((previewName || "").trim().match(/[a-zA-Z0-9]/) || ["?"])[0].toUpperCase();
  return html`<aside>
    <h2 class="bot-panel-head">
      <${BotAvatar} name=${previewName} id=${bot.id} color=${value("color")} avatar=${curAvatar} avatarUrl=${curAvatarUrl} />
      <span>${bot.name}</span>
      <button class="icon" aria-label="Close" onClick=${onClose}>×</button>
    </h2>
    <form class="fields" onSubmit=${save}>
      <label>name<input value=${value("name")} onInput=${edit("name")} /></label>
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
          <button type="button" class=${"bot-avatar-opt" + (curStyle === "web" ? " active" : "")}
            onClick=${() => { setNote(""); setForm({ ...form, style: "web" }); }}>
            <${WebStyleIcon} /><span>Web</span>
          </button>
          <button type="button" class=${"bot-avatar-opt" + (curStyle === "spider" ? " active" : "")}
            onClick=${() => { setNote(""); setForm({ ...form, style: "spider" }); }}>
            <${SpiderIcon} size=${14} /><span>Spider</span>
          </button>
          <button type="button" class=${"bot-avatar-opt" + (curStyle === "orb" ? " active" : "")}
            onClick=${() => { setNote(""); setForm({ ...form, style: "orb" }); }}>
            <${OrbStyleIcon} /><span>Orb</span>
          </button>
        </div>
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
      <label>soul<textarea rows="9" value=${value("soul")} onInput=${edit("soul")}
        placeholder="Who this bot is and how it works: role, priorities, tone, which agent to use for what..." /></label>
      <label>memory<textarea rows="9" value=${value("memory")} onInput=${edit("memory")}
        placeholder="One note per line. Ask the bot to remember something, or write here." /></label>
      <div class="row"><button disabled=${!changed.length}>Save</button>
        ${changed.length > 0 && html`<button type="button" onClick=${() => { setForm({}); setNote(""); }}>Discard changes</button>`}
        <small class=${note === "saved" ? "" : "problem"}>${note}</small></div>
    </form>
    <h3>projects it can use</h3>
    ${projects.map(p => html`<label key=${p.id} class="check" title=${p.path}><input type="checkbox" checked=${bot.projects.includes(p.id)}
      onChange=${e => act.connect(bot.id, p.id, e.currentTarget.checked)} />${nameOf(p.path)}</label>`)}
    ${!projects.length && html`<p>This workspace has no projects yet.</p>`}
    <h3>plans</h3>
    ${(was.plans || bot.plans || []).map(p => html`<div key=${p.slug} class="bot-plan-row">
      <button type="button" class="link bot-plan-open" title=${p.path}
        onClick=${() => act.openPlan(bot.id, p.slug, p.title)}>${p.title || p.slug}</button>
      <button type="button" class="bot-plan-btn" onClick=${() => act.openPlan(bot.id, p.slug, p.title)}>Open</button>
      ${act.removePlan && html`<${ConfirmDelete} label="Delete plan" resetKey=${p.slug}
        onConfirm=${() => act.removePlan(bot.id, p.slug).then(() => api(path).then(setWas).catch(() => {}))} />`}
    </div>`)}
    ${!(was.plans || bot.plans || []).length && html`<p>No plans yet. Use + Plan on the bot card.</p>`}
    <h3>sketches</h3>
    ${(was.sketches || bot.sketches || []).map(sk => html`<div key=${sk.slug} class="bot-plan-row">
      <button type="button" class="link bot-plan-open" title=${sk.path}
        onClick=${() => act.openSketch(bot.id, sk.slug, sk.title)}>${sk.title || sk.slug}</button>
      <button type="button" class="bot-plan-btn" onClick=${() => act.openSketch(bot.id, sk.slug, sk.title)}>Open</button>
      ${act.removeSketch && html`<${ConfirmDelete} label="Delete sketch" resetKey=${sk.slug}
        onConfirm=${() => act.removeSketch(bot.id, sk.slug).then(() => api(path).then(setWas).catch(() => {}))} />`}
    </div>`)}
    ${!(was.sketches || bot.sketches || []).length && html`<p>No sketches yet. Use + Sketch on the bot card.</p>`}
    <h3>widgets</h3>
    ${(was.widgets || bot.widgets || []).map(wg => html`<div key=${wg.slug} class="bot-plan-row">
      <button type="button" class="link bot-plan-open" title=${wg.path}
        onClick=${() => act.openWidget(bot.id, wg.slug, wg.title)}>${wg.title || wg.slug}</button>
      <button type="button" class="bot-plan-btn" onClick=${() => act.openWidget(bot.id, wg.slug, wg.title)}>Open</button>
      ${act.removeWidget && html`<${ConfirmDelete} label="Delete widget" resetKey=${wg.slug}
        onConfirm=${() => act.removeWidget(bot.id, wg.slug).then(() => api(path).then(setWas).catch(() => {}))} />`}
    </div>`)}
    ${!(was.widgets || bot.widgets || []).length && html`<p>No widgets yet. Use + Widget on the bot card.</p>`}
    <h3>files</h3><pre>${was.dir}</pre>
    ${was.files.map(f => html`<${File} key=${f.path} path=${path} file=${f} />`)}
    ${!was.files.length && html`<p>Documents, skills and old notes of the bot show up here.</p>`}
    <p>${removing
      ? html`<button class="danger" onClick=${remove}>Remove ${bot.name}</button> <button onClick=${() => setRemoving(false)}>Cancel</button><br />
        <small>Its conversations leave the page. Its files stay in the directory above.</small>`
      : html`<button class="danger" onClick=${() => setRemoving(true)}>Remove bot...</button>`}</p>
  </aside>`;
}
