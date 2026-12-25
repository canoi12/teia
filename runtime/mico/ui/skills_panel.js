// Global Skills & Self-made Tools Manager side panel.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { highlightText } from "./highlight.js";

export const SkillsIcon = () => html`<svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M2.5 3.25A1.5 1.5 0 0 1 4 2h3.25a1.5 1.5 0 0 1 1.5 1.5v10a1.5 1.5 0 0 0-1.5-1.25H4a1.5 1.5 0 0 1-1.5-1.5v-7.5Z"
    stroke="currentColor" stroke-width="1.45" stroke-linejoin="round" />
  <path d="M13.5 5.75v5a1.5 1.5 0 0 1-1.5 1.5H9.5a1.5 1.5 0 0 0-1.5 1.25v-10A1.5 1.5 0 0 1 9.5 2h.75"
    stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round" />
  <path d="M12.5 1.5v3M11 3h3" stroke="currentColor" stroke-width="1.35" stroke-linecap="round" />
</svg>`;

const RefreshIcon = () => html`<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
  <path d="M13.5 8a5.5 5.5 0 1 1-1.45-3.73" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
  <path d="M13.5 2.5v3.2h-3.2" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
</svg>`;

const slugify = s => (s || "").toLowerCase().replace(/[^a-z0-9_-]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 50) || "skill";
const skillBadge = s => s.builtin ? ["built-in", "builtin"] : s.overridden ? ["override", "override"] : ["custom", "custom"];

export function SkillsPanel({ onClose }) {
  const [tab, setTab] = useState("skills");
  const [skills, setSkills] = useState([]);
  const [skillsErr, setSkillsErr] = useState("");
  const [selSkill, setSelSkill] = useState(null);
  const [skillData, setSkillData] = useState(null);
  const [skillLoading, setSkillLoading] = useState(false);
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState("");
  const [saving, setSaving] = useState(false);
  const [creating, setCreating] = useState(false);
  const [newName, setNewName] = useState("");
  const [newBody, setNewBody] = useState("");
  const [confirmSkillDel, setConfirmSkillDel] = useState(false);

  const [tools, setTools] = useState([]);
  const [toolsErr, setToolsErr] = useState("");
  const [selTool, setSelTool] = useState(null);
  const [toolData, setToolData] = useState(null);
  const [toolLoading, setToolLoading] = useState(false);
  const [toolFile, setToolFile] = useState("run.lua");
  const [confirmToolDel, setConfirmToolDel] = useState(false);

  const editRef = useRef();
  const sReq = useRef(0);
  const tReq = useRef(0);

  const loadSkills = async () => {
    try {
      const r = await api("/api/skills");
      setSkills(r.skills || []);
      setSkillsErr("");
    } catch (e) { setSkillsErr(e.message); }
  };

  const loadTools = async () => {
    try {
      const r = await api("/api/tools");
      setTools(r.tools || []);
      setToolsErr("");
    } catch (e) { setToolsErr(e.message); }
  };

  const openSkill = async path => {
    const seq = ++sReq.current;
    setSelSkill(path);
    setSkillData(null);
    setSkillLoading(true);
    setSkillsErr("");
    setEditing(false);
    setConfirmSkillDel(false);
    try {
      const r = await api(`/api/skills/read?path=${encodeURIComponent(path)}`);
      if (sReq.current !== seq) return;
      setSkillData(r);
      setDraft(r.text || "");
    } catch (e) {
      if (sReq.current === seq) setSkillsErr(e.message);
    } finally {
      if (sReq.current === seq) setSkillLoading(false);
    }
  };

  const openTool = async name => {
    const seq = ++tReq.current;
    setSelTool(name);
    setToolData(null);
    setToolLoading(true);
    setToolsErr("");
    setConfirmToolDel(false);
    try {
      const r = await api(`/api/tools/read?name=${encodeURIComponent(name)}`);
      if (tReq.current !== seq) return;
      setToolData(r);
    } catch (e) {
      if (tReq.current === seq) setToolsErr(e.message);
    } finally {
      if (tReq.current === seq) setToolLoading(false);
    }
  };

  useEffect(() => { loadSkills(); loadTools(); }, []);
  useEffect(() => { if (editing && editRef.current) editRef.current.focus(); }, [editing]);

  const refresh = () => {
    if (tab === "skills") { loadSkills(); if (selSkill && !editing) openSkill(selSkill); }
    else { loadTools(); if (selTool) openTool(selTool); }
  };

  const saveSkill = async () => {
    if (!selSkill || saving) return;
    setSaving(true);
    setSkillsErr("");
    try {
      await api("/api/skills/save", { path: selSkill, text: draft });
      setEditing(false);
      await loadSkills();
      await openSkill(selSkill);
    } catch (e) { setSkillsErr(e.message); }
    finally { setSaving(false); }
  };

  const createSkill = async e => {
    e.preventDefault();
    const rawName = newName.trim();
    if (!rawName || saving) return;
    const slug = slugify(rawName);
    const path = `${slug}/SKILL.md`;
    const body = newBody.trim();
    const text = body.startsWith("---")
      ? newBody
      : `---\nname: ${slug}\ndescription: \n---\n\n# ${rawName}\n${body ? "\n" + body + "\n" : ""}`;
    setSaving(true);
    setSkillsErr("");
    try {
      await api("/api/skills/save", { path, text });
      setCreating(false);
      setNewName("");
      setNewBody("");
      await loadSkills();
      await openSkill(path);
    } catch (err) { setSkillsErr(err.message); }
    finally { setSaving(false); }
  };

  const removeSkill = async () => {
    if (!selSkill || saving) return;
    setSaving(true);
    setSkillsErr("");
    try {
      const res = await api("/api/skills/remove", { path: selSkill });
      setConfirmSkillDel(false);
      setEditing(false);
      await loadSkills();
      if (res.reset_to_builtin) await openSkill(selSkill);
      else { setSelSkill(null); setSkillData(null); }
    } catch (e) { setSkillsErr(e.message); }
    finally { setSaving(false); }
  };

  const removeTool = async () => {
    if (!selTool || saving) return;
    setSaving(true);
    setToolsErr("");
    try {
      await api("/api/tools/remove", { name: selTool });
      setConfirmToolDel(false);
      setSelTool(null);
      setToolData(null);
      await loadTools();
    } catch (e) { setToolsErr(e.message); }
    finally { setSaving(false); }
  };

  const dirty = editing && skillData && draft !== skillData.text;
  const toolText = !toolData ? "" : toolFile === "tool.json" ? toolData.tool_json
    : toolFile === "test.lua" ? toolData.test_lua : toolData.run_lua;

  return html`<aside class="wide skills-panel">
    <h2>
      <span>Skills & Tools</span>
      <span class="explorer-head-actions">
        <button type="button" class="icon" title="Refresh" aria-label="Refresh" onClick=${refresh}><${RefreshIcon} /></button>
        <button type="button" class="icon" aria-label="Close" onClick=${onClose}>×</button>
      </span>
    </h2>
    <div class="task-tabs skills-tabs" role="tablist">
      <button type="button" role="tab" aria-selected=${tab === "skills"}
        class=${tab === "skills" ? "task-tab active" : "task-tab"} onClick=${() => setTab("skills")}>
        Skills <span class="skills-count">${skills.length}</span>
      </button>
      <button type="button" role="tab" aria-selected=${tab === "tools"}
        class=${tab === "tools" ? "task-tab active" : "task-tab"} onClick=${() => setTab("tools")}>
        Tools <span class="skills-count">${tools.length}</span>
      </button>
      ${tab === "skills" && html`<button type="button" class="explorer-btn skills-new-btn"
        onClick=${() => { setCreating(v => !v); setSkillsErr(""); }}>${creating ? "Cancel" : "+ New skill"}</button>`}
    </div>

    ${tab === "skills" && html`
      ${skillsErr && html`<div class="explorer-err">${skillsErr}</div>`}
      ${creating && html`<form class="skills-new-form" onSubmit=${createSkill}>
        <input type="text" placeholder="Skill name (e.g. code-review)" value=${newName}
          onInput=${e => setNewName(e.currentTarget.value)} required />
        <textarea rows="3" placeholder="Optional initial Markdown instructions..." value=${newBody}
          onInput=${e => setNewBody(e.currentTarget.value)} />
        <div class="skills-new-actions">
          <small class="hint">${newName.trim() ? `@skills/${slugify(newName.trim())}/SKILL.md` : ""}</small>
          <button type="submit" class="explorer-btn primary" disabled=${saving || !newName.trim()}>Create</button>
        </div>
      </form>`}
      <div class="skills-list">
        ${skills.map(s => {
          const [label, kind] = skillBadge(s);
          return html`<button key=${s.path} type="button"
            class=${selSkill === s.path ? "skill-item active" : "skill-item"}
            onClick=${() => openSkill(s.path)}>
            <div class="skill-item-head">
              <b>${s.name}</b>
              <span class=${"skill-badge " + kind}>${label}</span>
              <small class="skill-path">${s.path}</small>
            </div>
            ${s.description && html`<div class="skill-desc">${s.description}</div>`}
          </button>`;
        })}
      </div>
      <div class="explorer-viewer skills-viewer">
        ${!selSkill ? html`<div class="explorer-hint">Select a skill to view or edit</div>` : html`
          <div class="explorer-bar">
            <span class="explorer-path" title=${selSkill}>
              <span class="explorer-path-text">${selSkill}</span>
              ${dirty && html`<span class="explorer-dirty" title="Unsaved changes" aria-hidden="true" />`}
            </span>
            <div class="explorer-bar-actions">
              ${skillData && !editing && html`<button type="button" class="explorer-btn" onClick=${() => { setDraft(skillData.text || ""); setEditing(true); }}>Edit</button>`}
              ${editing && html`
                <button type="button" class="explorer-btn primary" disabled=${saving || !dirty} onClick=${saveSkill}>${saving ? "Saving..." : "Save"}</button>
                <button type="button" class="explorer-btn" disabled=${saving} onClick=${() => { setEditing(false); setDraft(skillData?.text || ""); }}>Cancel</button>
              `}
              ${skillData && skillData.overridden && html`<button type="button" class="explorer-btn" disabled=${saving} onClick=${removeSkill}>Reset to default</button>`}
              ${skillData && !skillData.builtin && !skillData.overridden && (!confirmSkillDel
                ? html`<button type="button" class="explorer-btn danger-outline" disabled=${saving} onClick=${() => setConfirmSkillDel(true)}>Delete</button>`
                : html`
                  <button type="button" class="explorer-btn danger-outline" disabled=${saving} onClick=${removeSkill}>Confirm delete</button>
                  <button type="button" class="explorer-btn" disabled=${saving} onClick=${() => setConfirmSkillDel(false)}>Keep</button>
                `)}
            </div>
          </div>
          ${skillLoading ? html`<div class="explorer-hint">Loading skill...</div>`
            : editing ? html`<textarea ref=${editRef} class="explorer-edit" value=${draft} spellcheck="false"
                onInput=${e => { setSkillsErr(""); setDraft(e.currentTarget.value); }}
                onKeyDown=${e => {
                  if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "s") { e.preventDefault(); if (!saving && dirty) saveSkill(); }
                }} />`
            : html`<pre class="explorer-code">${skillData ? skillData.text : ""}</pre>`}
        `}
      </div>
    `}

    ${tab === "tools" && html`
      ${toolsErr && html`<div class="explorer-err">${toolsErr}</div>`}
      <div class="skills-list">
        ${tools.length === 0
          ? html`<p class="hint skills-empty">No self-made tools installed yet. Ask mico to build a tool with save_tool.</p>`
          : tools.map(t => html`<button key=${t.name} type="button"
              class=${selTool === t.name ? "skill-item active" : "skill-item"}
              onClick=${() => openTool(t.name)}>
              <div class="skill-item-head">
                <b>${t.name}</b>
                <small class="skill-path">${Object.keys(t.parameters || {}).length} params</small>
              </div>
              ${t.description && html`<div class="skill-desc">${t.description}</div>`}
            </button>`)}
      </div>
      <div class="explorer-viewer skills-viewer">
        ${!selTool ? html`<div class="explorer-hint">Select a tool to inspect its source</div>` : html`
          <div class="explorer-bar">
            <span class="explorer-path"><span class="explorer-path-text">${selTool}</span></span>
            <div class="skills-subtabs">
              ${["run.lua", "test.lua", "tool.json"].map(f => html`<button key=${f} type="button"
                class=${toolFile === f ? "explorer-btn primary" : "explorer-btn"}
                onClick=${() => setToolFile(f)}>${f}</button>`)}
            </div>
            <div class="explorer-bar-actions">
              ${!confirmToolDel
                ? html`<button type="button" class="explorer-btn danger-outline" disabled=${saving} onClick=${() => setConfirmToolDel(true)}>Remove</button>`
                : html`
                  <button type="button" class="explorer-btn danger-outline" disabled=${saving} onClick=${removeTool}>Confirm</button>
                  <button type="button" class="explorer-btn" disabled=${saving} onClick=${() => setConfirmToolDel(false)}>Cancel</button>
                `}
            </div>
          </div>
          ${toolLoading ? html`<div class="explorer-hint">Loading tool...</div>`
            : !toolText ? html`<div class="explorer-hint">(${toolFile} is empty)</div>`
            : html`<pre class="explorer-code">${highlightText(toolText, toolFile === "tool.json" ? "json" : "lua")}</pre>`}
        `}
      </div>
    `}
  </aside>`;
}
