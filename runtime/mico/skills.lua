-- Global skills: built-in defaults plus user overrides/additions in <config>/skills/.
local config = require("mico.config")
local core = require("mico.core")
local util = require("mico.util")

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
- Use `delegate` for substantial code changes, multi-file investigations, or tasks suited to a specialized coding agent.
- Use `run_lua` when orchestration requires control flow: sequential dependencies, loops, retries, fan-out over many files, or filtering large outputs.

## Parallelism, Modes & Token Discipline
- Batch independent `delegate` tasks in one call (`tasks=[...]`) so they run in parallel. Never let two concurrent `edit` tasks touch the same files.
- Keep `mode="read"` (default) for research and reviews; request `mode="edit"` only when file modifications are actually needed.
- Give workers exact file paths, symbol names, and line numbers you already verified so they do not waste tokens re-discovering the codebase.
- Use `continue_task=<id>` when following up on an earlier worker's context instead of starting a cold session.
- Verify important claims and diffs by reading the files or `read_task(id=..., section="diff")` before answering.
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
}

function M.dir() return config.dir() .. "/skills" end

local function inside(path, root)
  return path == root or root == "/" or path:sub(1, #root + 1) == root .. "/"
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
  local root = core.realpath(dir)
  local by_path = {}
  local function add_user(rel, full)
    local st, real = core.stat(full), core.realpath(full)
    if st and st.type == "file" and real and inside(real, root) then
      local text = util.utf8(util.read_file(real, MAX_FILE) or "")
      local name, desc = parse_meta(text, rel)
      by_path[rel] = { name = name, path = rel, description = desc, builtin = false, realpath = real }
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
      by_path[rel] = { name = name, path = rel, description = desc, builtin = true, realpath = nil }
    end
  end
  local out = {}
  for _, item in pairs(by_path) do out[#out + 1] = item end
  table.sort(out, function(a, b) return a.path < b.path end)
  while #out > MAX_SKILLS do out[#out] = nil end
  return out
end

function M.read(path)
  local rel = clean_rel(path)
  local dir = M.dir()
  local root = core.realpath(dir)
  if root then
    if has_escaping_link(dir, rel) then error("skill path escapes skills directory", 0) end
    local full = dir .. "/" .. rel
    if core.stat(full) then
      local real = core.realpath(full)
      if not real or not inside(real, root) then error("skill path escapes skills directory", 0) end
      return read_user(real, rel)
    end
  end
  if BUILTINS[rel] then return BUILTINS[rel] end
  error("no such skill: " .. rel, 0)
end

function M.prompt_block()
  local lines = { "Global skills (read with read_file when relevant before acting):" }
  for _, s in ipairs(M.list()) do
    lines[#lines + 1] = ("- @skills/%s: %s"):format(util.oneline(s.path, 100), util.oneline(s.description, 200))
  end
  return table.concat(lines, "\n")
end

return M
