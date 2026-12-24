// The panel of a bot: name, model, soul, memory and the projects it reaches.
import { html, useState, useEffect } from "./vendor/preact.js";
import { api } from "./api.js";
import { nameOf } from "./canvas.js";

const FIELDS = ["name", "model", "soul", "memory"];

export function BotPanel({ bot, projects, defaults, act, onClose }) {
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
      <label>model<input list="models" value=${value("model")} placeholder=${defaults.model || "provider/model"} onInput=${edit("model")} /></label>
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
    <h3>files</h3><pre>${was.dir}</pre>
    <p>${removing
      ? html`<button class="danger" onClick=${remove}>Remove ${bot.name}</button> <button onClick=${() => setRemoving(false)}>Cancel</button><br />
        <small>Its conversations leave the page. Soul and memory stay in the directory above.</small>`
      : html`<button class="danger" onClick=${() => setRemoving(true)}>Remove bot...</button>`}</p>
  </aside>`;
}
