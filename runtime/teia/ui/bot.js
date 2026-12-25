// The panel of a bot: name, model, soul, memory and the projects it reaches.
import { html, useState, useEffect } from "./vendor/preact.js";
import { api } from "./api.js";
import { nameOf } from "./canvas.js";
import { ModelPicker } from "./picker.js";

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

const FIELDS = ["name", "model", "soul", "memory"];

export function BotPanel({ bot, projects, defaults, catalog, refreshModels, act, onClose }) {
  const [was, setWas] = useState(null); // as it is on the server
  const [form, setForm] = useState({});
  const [note, setNote] = useState("");
  const [removing, setRemoving] = useState(false);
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
  return html`<aside>
    <h2>${bot.name}<button class="icon" aria-label="Close" onClick=${onClose}>×</button></h2>
    <form class="fields" onSubmit=${save}>
      <label>name<input value=${value("name")} onInput=${edit("name")} /></label>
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
      <button type="button" class="bot-plan-btn" onClick=${() => act.openPlan(bot.id, p.slug, p.title)}>Open on canvas</button>
    </div>`)}
    ${!(was.plans || bot.plans || []).length && html`<p>No plans yet. Use Create a plan on the bot header.</p>`}
    <h3>files</h3><pre>${was.dir}</pre>
    ${was.files.map(f => html`<${File} key=${f.path} path=${path} file=${f} />`)}
    ${!was.files.length && html`<p>Documents, skills and old notes of the bot show up here.</p>`}
    <p>${removing
      ? html`<button class="danger" onClick=${remove}>Remove ${bot.name}</button> <button onClick=${() => setRemoving(false)}>Cancel</button><br />
        <small>Its conversations leave the page. Its files stay in the directory above.</small>`
      : html`<button class="danger" onClick=${() => setRemoving(true)}>Remove bot...</button>`}</p>
  </aside>`;
}
