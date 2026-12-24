-- Bots: orchestrators with a soul and a memory of their own, connected to some projects.
-- Soul and memory are text files in <config>/bots/<dir>/, for the user to read and edit; the rest is in the store.
local config = require("mico.config")
local core = require("mico.core")
local store = require("mico.store")
local tools = require("mico.tools")
local util = require("mico.util")

local M = {}
M.max_text = 16000 -- both go in every request to the model
local MAX_FILE, MAX_NOTE = 64000, 1000

function M.dir(bot) return config.dir() .. "/bots/" .. bot.dir end

-- what: "soul" or "memory"
function M.read(bot, what)
  local path = M.dir(bot) .. "/" .. what .. ".md"
  if not core.stat(path) then return "" end
  return util.utf8(util.read_file(path, MAX_FILE) or error("cannot use " .. path .. " (not a file, or too large)", 0))
end

function M.write(bot, what, text)
  if #text > M.max_text then error(("the %s can have up to %d bytes"):format(what, M.max_text), 0) end
  assert(core.mkdir(M.dir(bot)))
  local path = M.dir(bot) .. "/" .. what .. ".md"
  util.write_file(core.realpath(path) or path, text)
end

function M.create(workspace, name)
  local base = name:lower():gsub("[^a-z0-9]+", "-"):gsub("^%-", ""):sub(1, 40):gsub("%-$", "")
  if base == "" then base = "bot" end
  local dir, n = base, 1
  while store.bot_dir_used(dir) or core.stat(M.dir({ dir = dir })) do
    n = n + 1
    dir = base .. "-" .. n
  end
  assert(core.mkdir(M.dir({ dir = dir })))
  return store.create_bot(workspace, name, dir)
end

-- What the bot reaches: { { name, path } }. Asked again on every use, so cutting a line takes effect at once.
function M.roots(bot)
  local out, used = {}, {}
  for i, p in ipairs(store.bot_projects(bot.id)) do
    local base = p.path:match("[^/]+$") or "root"
    local name, n = base, 1
    while used[name] do n = n + 1; name = base .. "-" .. n end
    used[name] = true
    out[i] = { name = name, path = p.path }
  end
  return out
end

-- The part of the system prompt that makes this bot different from the others.
function M.prompt(bot)
  local projects = {}
  for i, r in ipairs(M.roots(bot)) do projects[i] = ("- %s: %s"):format(r.name, r.path) end
  local soul, memory = M.read(bot, "soul"), M.read(bot, "memory")
  local cut
  memory, cut = util.cut(memory, M.max_text)
  return table.concat({
    "Your name is " .. bot.name .. ".",
    "",
    "Projects connected to you, the only places you can read or delegate work in:",
    #projects > 0 and table.concat(projects, "\n") or "(none; ask the user to connect one on the canvas)",
    #projects > 1 and "Start relative paths with the project's name, and give cwd when you delegate." or "Relative paths start at the project.",
    "",
    "Your soul, written by the user. It says who you are and how you work:",
    soul:match("%S") and (util.cut(soul, M.max_text)) or "(empty)",
    "",
    "Your memory, kept between conversations. Change it with update_memory, only when the user asks you to remember or forget something:",
    memory:match("%S") and memory .. (cut and "\n[cut: the file is too long]" or "") or "(empty)",
  }, "\n")
end

tools.register({
  name = "update_memory", bot = true,
  description = "Adds a note to your memory, which you will see in every future conversation, or removes one. "
    .. "Only when the user asks. The user approves each change.",
  parameters = {
    add = { type = "string", description = "The note, complete enough to make sense later" },
    remove = { type = "string", description = "Part of the text of the one line to remove" },
  },
  run = function(a, ctx)
    local note = a.add and util.oneline(util.utf8(a.add), MAX_NOTE):match("^%s*(.-)%s*$")
    if (not note or note == "") and not (a.remove and a.remove:match("%S")) then error("say what to add or remove", 0) end
    if note == "" then note = nil end
    -- Looks at the file again after the approval: it may have changed meanwhile.
    local function change()
      local kept, gone = {}, {}
      for line in (M.read(ctx.bot, "memory"):gsub("%s*$", "") .. "\n"):gmatch("([^\n]*)\n") do
        if a.remove and line:find(a.remove, 1, true) then gone[#gone + 1] = line else kept[#kept + 1] = line end
      end
      if a.remove and #gone ~= 1 then error(("%d lines of the memory contain that text; it must be exactly one"):format(#gone), 0) end
      if note then kept[#kept + 1] = "- " .. note end
      return table.concat(kept, "\n"):gsub("^\n+", "") .. "\n", gone[1]
    end
    local text, gone = change()
    if #text > M.max_text then error("the memory is full; the user must shorten it", 0) end
    if not ctx.approve(("Change the memory of %s?%s%s"):format(ctx.bot.name,
      gone and "\nForget: " .. gone or "", note and "\nRemember: " .. note or ""), "memory") then
      error("the user did not authorize the change; the memory is the same", 0)
    end
    if ctx.turn.cancelled then error("cancelled", 0) end
    local now, gone_now = change()
    if gone_now ~= gone then error("the memory changed meanwhile; try again", 0) end
    M.write(ctx.bot, "memory", now)
    return "done"
  end,
})

return M
