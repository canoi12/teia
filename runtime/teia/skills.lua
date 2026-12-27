-- Global skills: built-in defaults plus user overrides/additions in <config>/skills/.
local config = require("teia.config")
local core = require("teia.core")
local util = require("teia.util")

local M = {}
local MAX_FILE, MAX_SKILLS = 64 * 1024, 50

local BUILTINS = {
  ["orchestration/SKILL.md"] = [[---
name: orchestration
description: Choose between direct tools, parallel delegate calls, and run_lua; discover models/agents and reuse sessions cleanly.
---

# Orchestration

## Discovering Agents & Models
- Use `manage_agents(action="list")` to see configured workers, defaults, and whether binaries are installed.
- Use `list_models` (with optional `agent`, `provider`, `query`) before passing an explicit `model` to `delegate`; never guess model IDs.

## Direct Tools vs Delegation
- Use `read_file`, `search_text`, `find_files`, `list_dir`, `edit_file`, `write_file`, and `run_command` directly for quick inspections, small targeted edits, and single verification commands.
- Use `delegate` for independent tasks that can run in parallel, work suited to a specialized coding agent, or when the user asks for one.
- Use `run_lua` when orchestration requires control flow: sequential dependencies, loops, retries, fan-out over many files, or filtering large outputs.

## Parallelism, Modes & Token Discipline
- Batch independent `delegate` tasks in one call (`tasks=[...]`) so they run in parallel. Never let two concurrent `edit` tasks touch the same files.
- Keep `mode="read"` (default) for research and reviews; request `mode="edit"` only when file modifications are actually needed.
- Give workers exact file paths, symbol names, and line numbers you already verified so they do not waste tokens re-discovering the codebase.
- Use `continue_task=<id>` when following up on an earlier worker's context instead of starting a cold session.
- Verify important claims and diffs by reading the files or `read_task(id=..., section="diff")` before answering.

## Managing Tasks & Workers
- ALWAYS use native tools (`list_tasks`, `read_task`, `cancel_task`, `delete_task`, `manage_agents`) to inspect, cancel, or delete tasks/workers. NEVER use `run_command`, `sqlite3`, or CLI calls for task management.
- To clean up or delete tasks: call `list_tasks` (optionally with `status`) -> if any target task is `running` or `queued`, call `cancel_task(id=...)` first -> call `delete_task(ids=[...])` in a single batch so the user only approves once.
]],
  ["planning/SKILL.md"] = [[---
name: planning
description: Produce evidence-first implementation plans in Canvas PlanWindow section format (and save_plan for bots).
---

# Planning

## Evidence-First Workflow
1. Read the relevant files (`read_file`, `search_text`, `find_files`) before proposing changes.
2. Verify every file path, function/symbol name, config key, and test suite you reference against what is actually in the codebase.
3. Surface ambiguities or trade-offs concisely instead of guessing requirements.

## Required Plan Structure
Format plans cleanly so each `## ` heading maps to a distinct section in Canvas `PlanWindow`:

```markdown
# <Short Descriptive Title>

## 1. Goal & Scope
State the objective, constraints, and what is explicitly out of scope.

## 2. Findings & Architecture
Summarize verified file paths, symbols, data flow, and edge cases found during exploration.

## 3. Implementation Steps
Ordered, concrete steps naming exact files, changes, and invariants to preserve.

## 4. Verification
Exact build, test, and manual verification commands and expected outcomes.
```

## Saving Plans (Bots)
- When acting as a bot and creating or updating a plan for the user, call `save_plan(slug=..., content=...)` with the full Markdown plan so it appears in the Canvas `PlanWindow`.
]],
  ["sketches/SKILL.md"] = [[---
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
]],
  ["teia-self/SKILL.md"] = [[---
name: teia-self
description: Extend or self-program Teia itself: add Lua modules, UI components, self-made tools (save_tool), or MCP tool groups safely.
---

# Extending & Self-Programming Teia

## Architecture (C = Mechanisms, Lua = Policy, Web UI = Preact + htm)
- **C core (`src/`)**: `teia.h`, `main.c`, `process.c`, `http.c`, `json.c`, `db.c`, `fs.c`, `sandbox.c`, `serve.c`. Avoid changing C if Lua can already do it with `teia.core`.
- **Lua runtime (`runtime/teia/`)**:
  - `boot.lua`, `config.lua`, `prefs.lua`, `store.lua`, `agent.lua`, `llm.lua`, `worker.lua`, `acp.lua`, `mcp.lua`
  - `bots.lua`, `skills.lua`, `files.lua`, `delegation.lua`, `changes.lua`, `diff.lua`, `outline.lua`, `search.lua`, `usage.lua`, `models.lua`
  - `tools.lua`, `tools_fs.lua`, `tools_code.lua`, `tools_agents.lua`, `tools_models.lua`, `tools_search.lua`, `tools_lua.lua`, `tools_user.lua`
- **Web backend (`runtime/teia/web/`)**: `ui.lua`, `daemon.lua`, `webchat.lua`, `webchat_acp.lua`, `webchat_cli.lua`, `webchat_plans.lua`, `webchat_sketches.lua`, `webchat_widgets.lua`, `blocks.lua`, `bot_assets.lua`, `files_api.lua`, `voice.lua`.
- **Web UI (`runtime/teia/ui/`, no build step)**: `app.js`, `graph.js`, `physics.js`, `fx.js`, `scene_view.js`, `overlay.js`, `focus.js`, `palette.js`, `chat.js`, `plan.js`, `botdoc.js`, `sketch.js`, `widget.js`, `filetree.js`, `filegrid.js`, `explorer.js`, `highlight.js`, `skills_panel.js`, `settings_panel.js`, `usage.js`, `voice.js`, `app.css`.

## Adding New Capabilities
1. **Quick reusable tool (no rebuild)**: use `save_tool` with a passing `test.lua` (runs inside `teia --sandbox`).
2. **New Lua module**: add `runtime/teia/<name>.lua` (or `runtime/teia/web/<name>.lua` for web-only code; auto-globbed into `embedded.c` by CMake); keep modules small and focused. Core modules (`runtime/teia/`) must never `require("teia.web.*")`.
3. **New Web UI JS file**: add it to `runtime/teia/ui/` (the build copies the directory beside the binary) and to the asset checks (`tests/ui.py`), and import it with a relative path. NEVER use `innerHTML` or `dangerouslySetInnerHTML`.
   To change or extend the page of this user only (no rebuild), write the file under `~/.config/teia/runtime/teia/ui/`, which wins over the shipped one; a look for bots is one file in `themes/teia/bots/` there, a theme of colors is one JSON file in `themes/<scene>/colors/` (`themes/teia/colors/` for the usual canvas), and a scene with drawings of its own is `themes/<name>/`; the user then chooses them in Settings. See "Changing the Interface" in `docs/WEB_UI.md`.
4. **New global skill**: add a built-in entry in `runtime/teia/skills.lua` or save a user skill in `~/.config/teia/skills/<name>/SKILL.md`.

## Security Invariants & Verification
- Never edit `third_party/`. Everything in the repository is in English.
- Every model path goes through `files.resolve`; every delegation through `delegation.plan` and `delegation.authorize`.
- Never leak `docs/` or `history/` filenames/contents into bot system prompts, and never expose API keys.
- Verify UI JS: `for f in runtime/teia/ui/*.js; do node --check "$f" || exit 1; done`
- Build & test: `cmake --build build --target teia -j && ctest --test-dir build --output-on-failure -j3` (also run `build-asan` with `-DTEIA_SANITIZE=ON` if any C file changed).
]],
  ["widgets/SKILL.md"] = [[---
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
]],
}

function M.dir() return config.dir() .. "/skills" end

local inside = util.inside

local function is_link(dir, name)
  for _, e in ipairs(core.scandir(dir) or {}) do
    if e.name == name then return e.type == "link" end
  end
  return false
end

local function clean_rel(path)
  if type(path) ~= "string" or path == "" or path:find("%z") then error("invalid skill path", 0) end
  local rel = path:gsub("^@skills/", "")
  if rel == "" or rel == "@skills" or rel:sub(1, 1) == "/" then error("invalid skill path", 0) end
  for seg in (rel .. "/"):gmatch("([^/]*)/") do
    if seg == "" or seg:sub(1, 1) == "." then error("invalid skill path", 0) end
  end
  return rel
end

local function check_rel(rel)
  if type(rel) ~= "string" or rel == "" or #rel > 80 or rel:find("%z") then error("invalid skill path", 0) end
  if not rel:match("^[%w_-]+%.md$") and not rel:match("^[%w_-]+/SKILL%.md$") then error("invalid skill path", 0) end
  return rel
end

local function check_skills_dir(create)
  local conf, dir = config.dir(), M.dir()
  if is_link(conf, "skills") then error("skills directory is a link", 0) end
  if not core.stat(dir) then
    if not create then return nil end
    assert(core.mkdir(dir))
  end
  local conf_real, dir_real = core.realpath(conf), core.realpath(dir)
  if not conf_real or not dir_real or not util.same_path(dir_real, conf_real .. "/skills") then
    error("skill path escapes skills directory", 0)
  end
  local st = core.stat(dir_real)
  if not st or st.type ~= "dir" then error("skills path is not a directory", 0) end
  return dir_real
end

local function parse_meta(text, rel)
  local fallback = rel:match("^([^/]+)/SKILL%.md$") or rel:match("^([^/]+)%.md$") or rel
  local fm, body = text:match("^%-%-%-\r?\n(.-)\r?\n%-%-%-\r?\n?(.*)$")
  local name = fm and ("\n" .. fm):match("\nname:%s*([^\r\n]+)") or fallback
  local desc = (fm and ("\n" .. fm):match("\ndescription:%s*([^\r\n]+)"))
    or ("\n" .. text):match("\ndescription:%s*([^\r\n]+)")
    or (body or text):match("%S[^\r\n]*") or ""
  name = util.oneline(name:gsub("^[\"'](.-)[\"']$", "%1"), 80)
  desc = util.oneline(desc:gsub("^[\"'](.-)[\"']$", "%1"):gsub("^#+%s*", ""), 200)
  return name ~= "" and name or fallback, desc
end

local function has_escaping_link(base_dir, rel)
  local cur, root = base_dir, core.realpath(base_dir)
  for seg in (rel .. "/"):gmatch("([^/]+)/") do
    local found
    for _, e in ipairs(core.scandir(cur) or {}) do
      if e.name == seg then found = e; break end
    end
    if not found then return false end
    if found.type == "link" then
      local real = core.realpath(cur .. "/" .. seg)
      if not real or not root or not inside(real, root) then return true end
    end
    cur = cur .. "/" .. seg
  end
  return false
end

local function read_user(real, rel)
  local st = core.stat(real)
  if not st or st.type ~= "file" then error("not a regular skill file: " .. rel, 0) end
  if st.size > MAX_FILE then error(("skill file too large (%d bytes, max %d)"):format(st.size, MAX_FILE), 0) end
  local f, err = io.open(real, "rb")
  if not f then error(err, 0) end
  local s = f:read("*a") or ""
  f:close()
  if s:sub(1, 8000):find("%z") then error("binary skill file: " .. rel, 0) end
  return util.utf8(s)
end

function M.list()
  local dir = M.dir()
  local conf_real, root = core.realpath(config.dir()), core.realpath(dir)
  if is_link(config.dir(), "skills") or (root and conf_real and not util.same_path(root, conf_real .. "/skills")) then root = nil end
  local by_path = {}
  local function add_user(rel, full)
    local st, real = core.stat(full), core.realpath(full)
    if st and st.type == "file" and real and inside(real, root) then
      local text = util.utf8(util.read_file(real, MAX_FILE) or "")
      local name, desc = parse_meta(text, rel)
      by_path[rel] = {
        name = name, path = rel, description = desc,
        builtin = false, overridden = BUILTINS[rel] ~= nil, realpath = real,
      }
    end
  end
  if root then
    for _, e in ipairs(core.scandir(dir) or {}) do
      if e.name:sub(1, 1) ~= "." then
        if e.name:match("^[^/]+%.md$") then
          add_user(e.name, dir .. "/" .. e.name)
        else
          local sub = dir .. "/" .. e.name
          local subst, subreal = core.stat(sub), core.realpath(sub)
          if subst and subst.type == "dir" and subreal and inside(subreal, root) then
            add_user(e.name .. "/SKILL.md", sub .. "/SKILL.md")
          end
        end
      end
    end
  end
  for rel, text in pairs(BUILTINS) do
    if not by_path[rel] then
      local name, desc = parse_meta(text, rel)
      by_path[rel] = { name = name, path = rel, description = desc, builtin = true, overridden = false, realpath = nil }
    end
  end
  local out = {}
  for _, item in pairs(by_path) do out[#out + 1] = item end
  table.sort(out, function(a, b) return a.path < b.path end)
  while #out > MAX_SKILLS do out[#out] = nil end
  return out
end

function M.read_info(path)
  local rel = clean_rel(path)
  local dir = M.dir()
  local conf_real, root = core.realpath(config.dir()), core.realpath(dir)
  if root then
    if is_link(config.dir(), "skills") or not conf_real or not util.same_path(root, conf_real .. "/skills") then
      error("skill path escapes skills directory", 0)
    end
    if has_escaping_link(dir, rel) then error("skill path escapes skills directory", 0) end
    local full = dir .. "/" .. rel
    if core.stat(full) then
      local real = core.realpath(full)
      if not real or not inside(real, root) then error("skill path escapes skills directory", 0) end
      local is_builtin = BUILTINS[rel] ~= nil
      return { path = rel, text = read_user(real, rel), builtin = is_builtin, overridden = is_builtin }
    end
  end
  if BUILTINS[rel] then
    return { path = rel, text = BUILTINS[rel], builtin = true, overridden = false }
  end
  error("no such skill: " .. rel, 0)
end

function M.read(path)
  return M.read_info(path).text
end

function M.save(rel, text)
  check_rel(rel)
  if type(text) ~= "string" then error("skill content must be a string", 0) end
  if #text > MAX_FILE then error(("skill file too large (%d bytes, max %d)"):format(#text, MAX_FILE), 0) end
  if text:find("%z") then error("binary skill file: " .. rel, 0) end
  text = util.utf8(text)

  local root = check_skills_dir(false)
  local sub_name = rel:match("^([^/]+)/SKILL%.md$")
  if root then
    if sub_name then
      if is_link(root, sub_name) then error("skill path is a link", 0) end
      local sub = root .. "/" .. sub_name
      if core.stat(sub) then
        local sub_real = core.realpath(sub)
        if not sub_real or not util.same_path(sub_real, root .. "/" .. sub_name) then error("skill path escapes skills directory", 0) end
        local sst = core.stat(sub_real)
        if not sst or sst.type ~= "dir" then error("skill parent is not a directory", 0) end
        if is_link(sub_real, "SKILL.md") then error("skill file is a link", 0) end
      end
    else
      if is_link(root, rel) then error("skill file is a link", 0) end
    end
    local full = root .. "/" .. rel
    if core.stat(full) then
      local real = core.realpath(full)
      if not real or not util.same_path(real, root .. "/" .. rel) then error("skill path escapes skills directory", 0) end
      local fst = core.stat(real)
      if not fst or fst.type ~= "file" then error("not a regular skill file: " .. rel, 0) end
    end
  end

  root = check_skills_dir(true)
  local parent = sub_name and (root .. "/" .. sub_name) or root
  if sub_name then assert(core.mkdir(parent)) end
  local real_parent = core.realpath(parent)
  if not real_parent or not inside(real_parent, root) then error("skill path escapes skills directory", 0) end
  local target = real_parent .. "/" .. (sub_name and "SKILL.md" or rel)
  util.write_file(target, text)
  return { ok = true, path = rel }
end

function M.remove(rel)
  check_rel(rel)
  local root = check_skills_dir(false)
  if not root then error("skill not found: " .. rel, 0) end
  local sub_name = rel:match("^([^/]+)/SKILL%.md$")
  if sub_name then
    if is_link(root, sub_name) then error("skill path is a link", 0) end
    local sub = root .. "/" .. sub_name
    local sub_real = core.realpath(sub)
    if not sub_real or not util.same_path(sub_real, root .. "/" .. sub_name) then error("skill not found: " .. rel, 0) end
    if is_link(sub_real, "SKILL.md") then error("skill file is a link", 0) end
  else
    if is_link(root, rel) then error("skill file is a link", 0) end
  end
  local full = root .. "/" .. rel
  local st = core.stat(full)
  if not st then error("skill not found: " .. rel, 0) end
  local real = core.realpath(full)
  if not real or not util.same_path(real, root .. "/" .. rel) then error("skill path escapes skills directory", 0) end
  if st.type ~= "file" then error("not a regular skill file: " .. rel, 0) end
  local ok, err = os.remove(real)
  if not ok then error(err, 0) end
  if sub_name then util.rmdir(root .. "/" .. sub_name) end
  return { ok = true, path = rel, reset_to_builtin = BUILTINS[rel] ~= nil }
end

function M.prompt_block()
  local lines = { "Global skills (read with read_file when relevant before acting):" }
  for _, s in ipairs(M.list()) do
    lines[#lines + 1] = ("- @skills/%s: %s"):format(util.oneline(s.path, 100), util.oneline(s.description, 200))
  end
  return table.concat(lines, "\n")
end

return M
