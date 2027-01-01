-- What teia's own agent is told in every request without having to look for it: the AGENTS.md of
-- the project and the role that the tools of the conversation give it. Every request pays for this.
local files = require("teia.files")
local policy = require("teia.policy")
local util = require("teia.util")

local M = { file = "AGENTS.md", max = 16000 }
local MAX_FILE = 1024 * 1024

local ROLES = {
  orchestrator = "Your role in this conversation is orchestrator: you coordinate and delegate the implementation. "
    .. "Split the work, give each agent a clear task, check what comes back and tell the user the result. "
    .. "You do not change the project yourself; what you can answer without an agent, answer directly.",
  coder = "Your role in this conversation is coder: you do the implementation yourself. "
    .. "Read the relevant code before editing, prefer targeted edit_file changes over rewriting whole files with write_file, "
    .. "batch independent edits, chain dependent commands with &&, "
    .. "keep the change focused on what was asked, and run the project's build or tests to verify before saying it is done.",
  reader = "Your role in this conversation is reader: you investigate, explain and review. "
    .. "You cannot change files here; when a change is needed, say what and where.",
  code_mode = "Your role in this conversation is code mode: do all reading, searching, editing, and verification via Lua 5.1 scripts in run_lua. "
    .. "Minimize round-trips — never spend a separate run_lua call per file: "
    .. "(1) read/search everything you need in one script, "
    .. "(2) apply all file changes with one teia.edit_batch(...) and run the build/tests via teia.exec(...) in the same script. "
    .. "Filter data in Lua and print only concise summaries or failures; read @skills/lua/SKILL.md via teia.read if unsure about Lua 5.1 / LuaJIT specifics.",
  code_mode_readonly = "Your role in this conversation is code mode (read-only): inspect and analyze the project via Lua 5.1 scripts in run_lua. "
    .. "You cannot change files or run commands here; when a change is needed, say what and where. "
    .. "Filter data in Lua and print only concise summaries — never dump whole large files to stdout.",
}

-- The role of a conversation chosen to make something with tools added to the agent: { tools = names, role = text }.
local builders = {}
function M.register_builder(b) builders[#builders + 1] = b end

local function builder(offers)
  for _, b in ipairs(builders) do
    for _, name in ipairs(b.tools) do if offers(name) then return b end end
  end
end

-- offers(name): whether this turn has the tool. chosen: the user picked the tools; what Auto left
-- out to save context says nothing about the role.
function M.role(ctx, offers, chosen)
  local edits = offers("edit_file") or offers("write_file")
  if offers("delegate") then
    local coordinates = not edits and (chosen or policy.orchestrates(policy.for_ctx(ctx)))
    return coordinates and ROLES.orchestrator or nil
  end
  if not chosen then return nil end
  local builds = builder(offers)
  if edits then return not builds and ROLES.coder or nil end
  if builds then return builds.role end
  if offers("run_lua") and not offers("read_file") and not offers("run_command") then
    local ro = policy.decide_for(ctx, "write_project", "ask") == "deny"
      and policy.decide_for(ctx, "run_command", "ask") == "deny"
    return ro and ROLES.code_mode_readonly or ROLES.code_mode
  end
  if offers("read_file") and not offers("run_command") and not offers("run_lua") then return ROLES.reader end
end

-- The text of the file in a directory, only if it really is inside it.
local function read(dir)
  local path = dir .. "/" .. M.file
  if not files.in_project(path, dir) then return nil end
  local text = util.read_file(path, MAX_FILE)
  text = text and util.utf8(text):gsub("%s+$", "")
  return text and text:match("%S") and text or nil
end

-- limit: bytes for all the projects of a bot together. nil if there is nothing to say.
function M.project(ctx, limit, can_read)
  if policy.decide_for(ctx, "read_project") ~= "allow" then return nil end
  local found = {}
  for _, root in ipairs(ctx.roots and ctx.roots() or { { path = ctx.cwd } }) do
    -- A worktree repeats the file of its project.
    local text = not root.worktree and read(root.path)
    if text then found[#found + 1] = { name = root.name, text = text } end
  end
  local out, left = {}, math.min(limit, M.max)
  for i, f in ipairs(found) do
    local text, cut = util.cut(f.text, math.floor(left / (#found - i + 1)))
    if cut then text = text:match("^(.*)\n") or text end
    left = left - #text
    local path = (f.name and f.name .. "/" or "") .. M.file
    out[#out + 1] = ("Instructions of the project, from %s. Follow them when working in it; what the user says wins:\n%s\n[%s]"):format(
      path, text, cut and ("%s cut here: %d of %d bytes%s"):format(path, #text, #f.text,
        can_read and "; read the rest with read_file when the work needs it" or "") or "end of " .. path)
  end
  return #out > 0 and table.concat(out, "\n\n") or nil
end

return M
