-- Global skills: built-in defaults plus user overrides/additions in <config>/skills/.
local config = require("teia.config")
local core = require("teia.core")
local util = require("teia.util")

local M = {}
local MAX_FILE, MAX_SKILLS = 64 * 1024, 50
-- Plugin skills come last and only up to their own small budget, so they never push another out.
local MAX_PLUGIN_SKILLS = 8

local BUILTINS = {
  ["lua/SKILL.md"] = [=[---
name: lua
description: Lua 5.1 / LuaJIT quick reference: syntax pitfalls, tables, patterns, and teia sandbox specifics.
---

# Lua 5.1 / LuaJIT Quick Reference

## Syntax Pitfalls (vs Lua 5.3+ / JS / Python)
- Fails in both Lua 5.1 and LuaJIT: `//` (neither comment nor integer division — use `--` / `--[[ ... ]]` and `math.floor(a / b)`), `++`/`--`, `+` for string concatenation (use `..`), and `#` for comments (`#` is the length operator).
- Stick to portable Lua 5.1 even where a newer LuaJIT build accepts extensions: use `~=` (not `!=`), `x = x + 1` (not `+=`), `if ... then ... end` or `goto` (not `continue`), global `unpack(t, i, j)` (not `table.unpack`), and `loadstring`/`setfenv`/`getfenv` (not `load(s, ..., env)`).
- No bitwise operators (`&`, `|`, `~`, `<<`, `>>`): use LuaJIT's `bit` library (`bit.band`, `bit.bor`, `bit.bxor`, `bit.bnot`, `bit.lshift`, `bit.rshift`, `bit.arshift`).
- Varargs use `...` and `select("#", ...)` (not `arg`).

## Scope, Truthiness & Tables
- Variables are global unless declared `local`. Functions have a ~200 local / 60 upvalue limit: group related state in a table if needed.
- Only `false` and `nil` are falsy; `0`, `""`, and `{}` are truthy.
- Arrays are 1-indexed. `#t` is undefined on tables with `nil` holes; `ipairs` stops at the first `nil`; `pairs` iteration order is arbitrary.
- Append to arrays with `t[#t + 1] = v`. Build strings in loops with `table.concat(parts, sep)` instead of repeated `..`.

## Lua Patterns (NOT Regex)
- Escape character is `%` (not `\`): `%d` digit, `%w` alnum, `%s` space, `%a` letter, `%p` punct, `%u`/`%l` upper/lower, `%.`, `%-`, `%%`. Magic characters: `^$()%.[]*+-?`.
- Quantifiers: `*` (0+), `+` (1+), `-` (non-greedy 0+), `?` (0 or 1). No `a|b` alternation, no `(group)?`, no `{m,n}`.
- Frontier pattern `%f[set]` works in LuaJIT (e.g., `%f[%w]foo%f[%W]` for word boundaries).
- Use `string.find(s, needle, 1, true)` for plain literal searches.
- In `string.gsub(s, pat, repl)`, escape `%` as `%%` in dynamic replacement strings, or pass `function() return repl end`.

## Errors & Sandbox (`run_lua` / `save_tool` / workflows)
- Use `local ok, res = pcall(fn, ...)` for error handling; `error("msg", 0)` omits the `file:line:` prefix.
- The sandbox provides pure Lua libs (`string`, `table`, `math`, `bit`, `coroutine`, `os.time`/`date`/`clock`/`difftime`) and `teia.*` (`read`, `list`, `find`, `search`, `outline`, `symbols`, `edit`, `write`, `edit_batch`, `exec`, `agents`, `models`, `mcp_list`, `mcp_call`, `spawn`, `go`, `sleep`, `wait_all`, `wait_any`, `json`). `load(s, name)` only accepts text and an optional chunk name (no `env` argument). There is no `io`, `os.execute`, `require`, `dofile`, or `package.loadlib`.
- JSON: an empty `{}` encodes as JSON object `{}` — use `teia.json.array()` for JSON `[]`. JSON `null` decodes to `teia.json.null` (a truthy userdata; check `v == teia.json.null`).
]=],
  ["orchestration/SKILL.md"] = [[---
name: orchestration
description: Choose between direct tools, parallel delegate calls, and run_lua; discover models/agents and reuse sessions cleanly.
---

# Orchestration

## Discovering Agents & Models
- Use `manage_agents(action="list")` to see configured workers, defaults, and whether binaries are installed.
- Use `list_models` (with optional `agent`, `provider`, `query`) before passing an explicit `model` to `delegate`; never guess model IDs.

## Direct Tools vs Delegation
- Use `read_file`, `read_pdf`, `search_text`, `find_files`, `list_dir`, `outline_file`, `search_knowledge`, `edit_file`, `write_file`, and `run_command` directly for quick inspections, small targeted edits, and single verification commands.
- Use `delegate` for independent tasks that can run in parallel, work suited to a specialized coding agent, or when the user asks for one.
- Use `run_lua` when orchestration requires control flow: sequential dependencies, loops, retries, fan-out over many files, or filtering large outputs.

## Parallelism, Modes & Token Discipline
- Batch independent `delegate` tasks in one call (`tasks=[...]`, 1 to 8 tasks) so they run in parallel. Never let two concurrent `edit` tasks touch the same files.
- When a model filter is connected to the conversation, every task of a `delegate` call must carry `kind` (one of the filter's kinds), and the user then picks agent, model and effort per task in the question. Never fire separate `delegate` calls just to vary agents: naming an agent or model only preselects the "suggested" option.
- `mode` defaults to `read`, except in a conversation whose policy can only orchestrate, where it defaults to `edit`. Use `read` for research and reviews and `edit` only when file modifications are actually needed.
- Each task also accepts `effort`, `acp`, `timeout` and `idle_timeout`.
- Give workers exact file paths, symbol names, and line numbers you already verified so they do not waste tokens re-discovering the codebase.
- Use `continue_task=<id>` when following up on an earlier worker's context instead of starting a cold session.
- Verify important claims and diffs by reading the files or `read_task(id=..., section="diff")` before answering. `read_task(id=..., section="status")` gives the agent, duration, cost and wait time.

## Managing Tasks & Workers
- ALWAYS use native tools (`list_tasks`, `read_task`, `cancel_task`, `delete_task`, `manage_agents`) to inspect, cancel, or delete tasks/workers. NEVER use `run_command`, `sqlite3`, or CLI calls for task management.
- To clean up or delete tasks: call `list_tasks` (optionally with `status`) -> if any target task is `running` or `queued`, call `cancel_task(id=...)` first -> call `delete_task(ids=[...])` in a single batch so the user only approves once.
- `cancel_task` refuses a task started by another teia process.
- `delete_task` takes `id` or `ids` (1 to 50 at once) and ALWAYS asks the user: in `teia ask` and other runs with nobody to ask, it fails.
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
A checklist, one `- [ ]` item per concrete step, in order, naming exact files, changes, and invariants to preserve.
- [ ] First step
- [ ] Second step

## 4. Verification
Exact build, test, and manual verification commands and expected outcomes.
```

Keep the steps as `- [ ]` items: checked and unchecked items drive the plan's progress bar and its per-section Run button.

## Saving Plans (Bots)
- When acting as a bot and creating or updating a plan for the user, call `save_plan(slug=..., content=...)` with the full Markdown plan so it appears in the Canvas `PlanWindow`. `save_plan` is for bots only, needs the `write_home` capability (it may ask for approval) and writes `@me/docs/plans/<slug>.md`.
]],
  ["pdf/SKILL.md"] = [[---
name: pdf
description: Read the text of a PDF the user points at, page by page, and say when it is a scan.
---

# Reading a PDF

- Use `read_pdf` when the user points at a `.pdf` file (a report, a paper, a contract) and asks about its content, before answering anything about it.
- The text comes from poppler's `pdftotext`, run for the pages you choose. `read_pdf` is a read like any other: its result costs context, so read what the task needs, not the whole file.

## Choosing pages
- Start with a small range to see the shape of the document (the default is the first 5 pages). The first line of the result gives the pages read and, when `pdfinfo` is installed, the total page count.
- Read 1 to 20 pages per call, and favourite ranges and lists like `10-20` or `1,4,9-12`. Never dump a whole book: read a range, then use what you learned to choose the next one.
- Large result? A note says how many characters were dropped; ask for a smaller range to read the rest.

## A scanned PDF has no text
- When a page is a picture (a scan, a photographed document), `pdftotext` finds no text and `read_pdf` says so. State this limitation to the user instead of guessing the content, and say what would be needed (an OCR step) rather than inventing an answer.
]],
  ["teia-self/SKILL.md"] = [[---
name: teia-self
description: Extend or self-program Teia itself: add Lua modules, UI components, self-made tools (save_tool), or MCP tool groups safely.
---

# Extending & Self-Programming Teia

## Architecture (C = Mechanisms, Lua = Policy, Web UI = Preact + htm)
- **C core (`src/`)**: processes, HTTP, JSON, SQLite, files, sandbox and server; the full map is in `AGENTS.md`. Avoid changing C if Lua can already do it with `teia.core`.
- **Lua runtime (`runtime/teia/`)**: the agent, which runs alone: its loop, providers, workers, store and model tools; the full map is in `AGENTS.md`.
- **Editor service (`runtime/teia/service/`)**: what the editor keeps and does (conversations, workers, canvas tools); it uses only the agent. The full map is in `AGENTS.md`.
- **Web server (`runtime/teia/web/`)**: routes, access checks, daemon and phones; it uses the service. The full map is in `AGENTS.md`.
- **Web UI (`runtime/teia/ui/`, no build step)**: the page: canvas, conversation windows, panels and themes; the full map is in `AGENTS.md`.

## Adding New Capabilities
1. **Quick reusable tool (no rebuild)**: use `save_tool` with a passing `test.lua` (runs inside `teia --sandbox`).
2. **New Lua module**: add `runtime/teia/<name>.lua` (or `runtime/teia/service/<name>.lua` for the editor and `runtime/teia/web/<name>.lua` for the web server; the build copies it beside the binary); keep modules small and focused. To iterate without a rebuild, `TEIA_RUNTIME=$PWD/runtime build/teia ...` loads the Lua from disk and `teia --check` loads everything before a reload; rebuild before finishing, because the tests use the copy in `build/runtime`. The agent (`runtime/teia/`) must never require `teia.service.*` or `teia.web.*`, nor the service `teia.web.*` (`tests/layers.py`).
3. **New Web UI JS file**: add it to `runtime/teia/ui/` (the build copies the directory beside the binary) and to the asset checks (`tests/ui.py`), and import it with a relative path. NEVER use `innerHTML` or `dangerouslySetInnerHTML`.
   To change or extend the page of this user only (no rebuild), write the file under `~/.config/teia/runtime/teia/ui/`, which wins over the shipped one; a look for bots is one file in `themes/teia/bots/` there, a theme of colors is one JSON file in `themes/<scene>/colors/` (`themes/teia/colors/` for the usual canvas), and a scene with drawings of its own is `themes/<name>/`; the user then chooses them in Settings. See "Changing the Interface" in `docs/WEB_UI.md`.
4. **New global skill**: add a built-in entry in `runtime/teia/skills.lua` or save a user skill in `~/.config/teia/skills/<name>/SKILL.md`. Service layers register theirs with `skills.register(rel, text, { groups = { ... } })`; the skill only reaches a conversation that has one of those tool groups (see `service/extensions_guide.lua` and `service/canvas_tools.lua`).
5. **Model-facing tools**: each declares `capability` in `tools.register`; without it a policy can never deny the tool. `write_prompt_state` gates what reaches later prompts (memory, skills) and what saves things that run later (`save_tool`, and the editor's tools for extensions and workflows), and can never be `allow` (`docs/CONFIGURATION.md`, "Permission Policy").
6. **Tool groups for other agents**: group tools with `tools.register_group` (`tools.lua`) and expose them with `teia mcp --groups` (`docs/CLI.md`).

## Security Invariants & Verification
- Never edit `third_party/`. Everything in the repository is in English.
- Every model path goes through `files.resolve`; every delegation through `delegation.plan` and `delegation.authorize`.
- Never leak `docs/` or `history/` filenames/contents into bot system prompts, and never expose API keys.
- Verify UI JS: `for f in runtime/teia/ui/*.js; do node --input-type=module --check < "$f" || exit 1; done`
- For Lua 5.1 / LuaJIT syntax, patterns, and sandbox specifics, read `@skills/lua/SKILL.md`.
- Build & test: `cmake -S . -B build && cmake --build build --target teia -j && ctest --test-dir build --output-on-failure -j3` (also run `build-asan` with `-DTEIA_SANITIZE=ON` if any C file changed).
]],
}

-- The tool groups each built-in skill belongs to, any-of. A skill without an entry is always on,
-- like a user skill. The service layers add theirs with opts.groups; keeping this apart leaves the
-- BUILTINS literals above as plain text.
local BUILTIN_GROUPS = {
  ["lua/SKILL.md"] = { "lua", "workflows" },
  ["orchestration/SKILL.md"] = { "dispatch", "orchestration", "lua" },
  ["planning/SKILL.md"] = { "search", "plans" },
  ["pdf/SKILL.md"] = { "search" },
}

-- For who adds tools to the agent: the skill that teaches them. rel: "name/SKILL.md".
function M.register(rel, text, opts)
  BUILTINS[rel] = text
  BUILTIN_GROUPS[rel] = text ~= nil and opts and opts.groups or nil
end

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

local function active(item, active_groups)
  if not item.groups then return true end
  if active_groups == nil or active_groups == true then return true end
  for _, g in ipairs(item.groups) do
    if active_groups[g] then return true end
  end
  return false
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

function M.list(opts)
  opts = opts or {}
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
        -- An override keeps the groups of the built-in: a widget skill stays a widget skill.
        groups = BUILTINS[rel] and BUILTIN_GROUPS[rel] or nil,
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
      by_path[rel] = { name = name, path = rel, description = desc, builtin = true, overridden = false,
        realpath = nil, groups = BUILTIN_GROUPS[rel] }
    end
  end
  local out = {}
  for _, item in pairs(by_path) do
    if active(item, opts.active_groups) then out[#out + 1] = item end
  end
  table.sort(out, function(a, b) return a.path < b.path end)
  local plain, plugin = {}, {}
  for _, item in ipairs(out) do
    if item.path:sub(1, 8) == "plugins/" then plugin[#plugin + 1] = item else plain[#plain + 1] = item end
  end
  while #plain > MAX_SKILLS do plain[#plain] = nil end
  while #plugin > MAX_PLUGIN_SKILLS do plugin[#plugin] = nil end
  for _, item in ipairs(plugin) do plain[#plain + 1] = item end
  return plain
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
      return { path = rel, text = read_user(real, rel), builtin = is_builtin, overridden = is_builtin,
        groups = is_builtin and BUILTIN_GROUPS[rel] or nil }
    end
  end
  if BUILTINS[rel] then
    return { path = rel, text = BUILTINS[rel], builtin = true, overridden = false, groups = BUILTIN_GROUPS[rel] }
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

function M.prompt_block(opts)
  local lines = { "Global skills (read with read_file when relevant before acting):" }
  for _, s in ipairs(M.list(opts)) do
    lines[#lines + 1] = ("- @skills/%s: %s"):format(util.oneline(s.path, 100), util.oneline(s.description, 200))
  end
  return table.concat(lines, "\n")
end

return M
