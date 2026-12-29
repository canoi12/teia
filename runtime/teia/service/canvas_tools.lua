-- What the editor adds to the agent: the tool groups of the canvas, the role they give and the skills
-- that teach them. The tools themselves are in bot_assets.lua and blocks.lua. The agent names none of this.
local instructions = require("teia.instructions")
local skills = require("teia.skills")
local tools = require("teia.tools")

tools.register_group({ name = "widgets", tools = { "list_widgets", "read_widget", "save_widget", "edit_widget" },
  makes = { "save_widget", "widget" }, auto = true })
tools.register_group({ name = "sketches", tools = { "list_sketches", "read_sketch", "save_sketch" }, makes = { "save_sketch", "sketch" } })
tools.register_group({ name = "blocks", tools = { "list_blocks", "save_block", "show_pdf" }, makes = { "save_block", "block" } })

instructions.register_builder({ tools = { "save_widget", "save_sketch", "save_block" },
  role = "Your role in this conversation is interface builder: you turn what the user describes into widgets, sketches and blocks on the canvas. "
    .. "Look at the existing ones before making another, and do not change the project's code." })

skills.register("sketches/SKILL.md", [[---
name: sketches
description: Create, read, and edit Teia structured JSON wireframes/diagrams (@me/docs/sketches/<slug>.sketch.json) with boxes, text, and arrows.
---

# Sketches (Canvas Wireframes & Diagrams)

## File Location & Saving
- Sketches live at `@me/docs/sketches/<slug>.sketch.json` inside the bot's directory.
- As the native `Aranha` bot agent, use `save_sketch(slug=..., title=..., elements=[...])` to create or update a sketch cleanly.
- As an external ACP/CLI agent, read and write `<bot_dir>/docs/sketches/<slug>.sketch.json` directly as valid JSON.
- The Sketch editor auto-refreshes every ~2.5s when the user has no unsaved local edits, so your saved changes appear live beside the chat.

## Exact JSON Schema (v1)
```json
{
  "version": 1,
  "title": "Dashboard Layout",
  "elements": [
    { "id": "e1", "type": "box", "x": 40, "y": 40, "w": 220, "h": 100, "label": "Header", "color": "blue" },
    { "id": "e2", "type": "box", "x": 40, "y": 180, "w": 220, "h": 120, "label": "Sidebar", "color": "slate" },
    { "id": "e3", "type": "text", "x": 320, "y": 60, "label": "Main flow notes", "color": "amber" },
    { "id": "e4", "type": "arrow", "from": "e1", "to": "e2", "label": "navigates", "color": "emerald" }
  ]
}
```

## Element Types & Valid Colors
- **`box`**: `{ id, type: "box", x, y, w, h, label, color }` (typical sizes: `160..280` wide, `72..140` tall).
- **`text`**: `{ id, type: "text", x, y, label, color }` (lightweight label/note).
- **`arrow`**: `{ id, type: "arrow", from: "<id>", to: "<id>", label?, color }` (connects borders of two existing `box` or `text` elements).
- **Valid `color` values**: `"slate"`, `"blue"`, `"emerald"`, `"amber"`, `"purple"`.
- Maximum 200 elements per sketch.

## Layout & Editing Rules
1. Preserve existing element `id`s when modifying a sketch so arrows (`from`/`to`) never break.
2. Keep boxes well-spaced (`40–60px` gaps) and non-overlapping; organize flows left-to-right or top-to-bottom on positive coordinates (`x >= 32, y >= 32`).
3. Use color semantically (e.g. `blue` for UI/frontend, `emerald` for backend/APIs, `amber` for data/storage, `purple` for agents/bots, `slate` for notes/containers).
]], { groups = { "sketches" } })

skills.register("widgets/SKILL.md", [[---
name: widgets
description: Create, read, and update interactive sandboxed HTML/CSS/JS widgets (@me/docs/widgets/<slug>.html) with the window.teia bridge.
---

# Interactive HTML Widgets

## File Location & Saving
- Widgets live at `@me/docs/widgets/<slug>.html` inside the bot's directory (max 64 KB).
- As the native `Aranha` bot agent, use `edit_widget(slug=..., old_text=..., new_text=...)` to change a widget, and `save_widget(slug=..., html=...)` for a new one or a rewrite. `read_widget` shows numbered lines (`offset`, `limit`).
- As an external ACP/CLI agent, read and write `<bot_dir>/docs/widgets/<slug>.html` directly as standalone HTML.
- The Widget window auto-refreshes every ~2.5s when the side-chat is open and there are no unsaved local edits, so your saved updates render live.

## Sandbox Constraints
- Widgets render inside `<iframe sandbox="allow-scripts">` from a `blob:` URL with an opaque null origin and an inner CSP:
  `default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:;`
- Put all HTML, CSS, JS, SVG, and Canvas code inline in one self-contained `.html` file.
- External CDNs, `<script src="https://...">`, `fetch()`, `XMLHttpRequest`, `WebSocket`, and `localStorage` inside the iframe are blocked by the sandbox.
- Prefer a crisp dark theme (`#0f1218` background, `#e6e8eb` text, responsive layout) and include a descriptive `<title>...</title>` tag.

## `window.teia` Bridge API
The host injects `window.teia` (also accessible as `teia`) before your scripts run:
- `teia.projects()`: returns connected projects as `[{ id, name, path }]`.
- `teia.fs.tree(path?, opts?)`: lists a directory in a connected project with **0 LLM tokens** and no approval prompt; returns `Promise<{ path, entries, truncated, project, error? }>` where each entry is `{ name, path, type: "dir"|"file", size? }`. Optional `opts`: `{ project }`.
- `teia.fs.read(path, opts?)`: reads a UTF-8 file (up to 256 KB) in a connected project with **0 LLM tokens** and no approval prompt; returns `Promise<{ path, text?, size?, truncated?, binary?, error? }>`. Optional `opts`: `{ project }`.
- `teia.fs.write(path, text, opts?)`: writes a UTF-8 file (up to 256 KB) in a connected project; returns `Promise<{ ok, path?, size?, error? }>`. Optional `opts`: `{ project }`. Under `"ask"` approval mode, shows an inline host confirmation bar; auto-allowed under `"edits"`, `"commands"`, and `"full"`.
- `teia.openPdf(path | { path, project })`: opens the file in the editor's native PDF window (display only, same read policy as `teia.fs.read`, **0 LLM tokens**, the widget itself cannot read binary); the path may be a .pdf in a connected project or in the bot's own `@me/` directory; returns `Promise<{ ok, name?, size?, error? }>`.
- `teia.tasks()`: returns up to 30 recent delegated tasks belonging to this bot (`Promise<tasks[] | { error }>`) with **0 LLM tokens** and no approval prompt; each task includes `{ id, agent, model?, mode?, status, cwd?, changes?, created_at, started_at?, ended_at?, prompt, chat_id }`.
- `teia.run(cmd, opts)`: runs shell command `cmd` (max 4000 chars) in a connected project with **0 LLM tokens** and returns `Promise<{ ok, exit_code, stdout, stderr, cwd, duration_ms, error? }>`. Optional `opts`: `{ cwd, project, timeout }` (`timeout` 1..120s, default 30s). Respects global approval settings (`ask`/`edits` show an inline host confirmation bar; `commands`/`full` run immediately).
- `teia.ask(prompt)`: opens the docked side-chat and sends `prompt` as an instruction to the bot.
- `teia.action(name, payload)`: triggers a named action (`name`, optional JSON-serializable `payload`) into the docked side-chat with a toast badge.
- `teia.getState()`: returns the persisted JSON state object (or `null`) stored by the host for this widget.
- `teia.saveState(obj)`: persists JSON state (capped at 32 KB) in the host across widget reloads and live updates.
- `teia.blocks.list()`: returns `Promise<{ blocks }>` created by this widget on the Canvas.
- `teia.blocks.create({ title, body?, kind?, meta? })`: spawns a dynamic block on the Canvas attached to this widget. `kind` can be `"card"` (default), `"note"`, `"link"`, `"media"`, or `"checklist"`. `meta` is an optional JSON object (e.g. `{ tag, source, url, color, items: [{ text, done }] }`; `url` must be `http://` or `https://`).
- `teia.blocks.update(id, patch)`: updates an existing block created by this widget (`title`, `body`, `kind`, `meta`).
- `teia.blocks.remove(id)`: removes a block created by this widget.
- `teia.blocks.clear()`: removes all blocks created by this widget.

## Example: Project File Viewer
```html
<div id="tree"></div>
<pre id="viewer">Select a file...</pre>
<script>
  const treeEl = document.getElementById("tree");
  const viewer = document.getElementById("viewer");
  async function loadDir(dir = "") {
    const res = await teia.fs.tree(dir);
    if (res.error) { viewer.textContent = res.error; return; }
    treeEl.replaceChildren(...res.entries.map(e => {
      const b = document.createElement("button");
      b.textContent = (e.type === "dir" ? "[dir] " : "") + e.name;
      b.onclick = async () => {
        if (e.type === "dir") return loadDir(e.path);
        const f = await teia.fs.read(e.path);
        viewer.textContent = f.error || (f.binary ? "(binary file)" : f.text || "");
      };
      return b;
    }));
  }
  loadDir();
</script>
```

## Example: Project Control Panel
```html
<button id="test-btn">Run Tests</button>
<button id="git-btn">Git Status</button>
<pre id="out"></pre>
<script>
  const out = document.getElementById("out");
  async function execCmd(cmd) {
    out.textContent = "$ " + cmd + "\nRunning...";
    const res = await teia.run(cmd);
    out.textContent = res.ok ? (res.stdout || "(ok)") : (res.error || res.stderr || "exit " + res.exit_code);
  }
  document.getElementById("test-btn").onclick = () => execCmd("npm test");
  document.getElementById("git-btn").onclick = () => execCmd("git status -sb");
</script>
```
]], { groups = { "widgets" } })
