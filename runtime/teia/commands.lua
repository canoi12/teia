-- What a message can start with: "/name", a skill or a tool in the agent of teia, or a command that an external
-- agent has.
local acp = require("teia.acp")
local bots = require("teia.bots")
local skills = require("teia.skills")
local tools = require("teia.tools")
local util = require("teia.util")
local worker = require("teia.worker")

local MAX_SKILL = 64 * 1024 -- as in skills.lua

local M = {}

local function name_of(path)
  return ((path:match("([^/]+)/SKILL%.md$") or path:match("([^/]+)%.md$") or path):gsub("%s+", "-"))
end

-- For a conversation of teia: { { name, description, kind = "skill" | "tool", path? } }, each name once. The skills
-- of a bot come before the global ones, and skills before tools. ctx is the one of the tools.
function M.list(ctx)
  local out, seen = {}, {}
  local function add(item)
    if not seen[item.name] then
      seen[item.name] = true
      out[#out + 1] = item
    end
  end
  for _, s in ipairs(ctx.bot and bots.skills(ctx.bot) or {}) do
    add({ name = name_of(s.path), description = s.description, kind = "skill", path = "@me/" .. s.path })
  end
  for _, s in ipairs(skills.list({ active_groups = tools.active_groups(ctx.allowed_tools, ctx.bot ~= nil) })) do
    add({ name = name_of(s.path), description = s.description, kind = "skill", path = "@skills/" .. s.path })
  end
  for _, spec in ipairs(tools.specs(ctx)) do
    local f = spec["function"]
    add({ name = f.name, description = util.oneline(f.description or "", 200), kind = "tool" })
  end
  return out
end

-- What the model gets after a message that starts with one of them, or nil. ctx.max_output: the most bytes of a skill.
function M.extra(text, ctx)
  local name = text:match("^/(%S+)")
  if not name then return end
  for _, c in ipairs(M.list(ctx)) do
    if c.name == name then
      if c.kind == "tool" then return ("[The user asks you to use the tool %s for this message.]"):format(name) end
      local rel = c.path:match("^@me/(.*)$")
      local ok, body = pcall(function()
        if not rel then return skills.read(c.path) end
        return util.read_file((bots.file(ctx.bot, rel)), MAX_SKILL) or error("too large", 0)
      end)
      if not ok then
        ctx.notify(("! skill %s not read: %s"):format(name, util.oneline(tostring(body), 200)))
        return
      end
      local cut
      body, cut = util.cut(util.utf8(body), ctx.max_output)
      return ("[The user called the skill %s (%s) for this message. Its instructions:]\n%s%s"):format(name, c.path, body,
        cut and "\n[cut: read the rest with read_file]" or "")
    end
  end
  local t = tools.get(name)
  if t and (ctx.bot or not t.bot) then
    ctx.notify(("! the tool %s is not offered in this conversation; choose it in Tools"):format(name))
  end
end

-- For a direct conversation with an external agent: { { name, description, hint? } }, or nil, err. Only what the agent
-- itself has. May start it, and takes a while.
function M.of_agent(name, cwd)
  local profile = worker.profile(name)
  if not profile then return nil, worker.unknown_agent(name) end
  if profile.commands then return profile.commands(cwd) end
  if acp.supported(name) then return acp.commands(name, cwd) end
  return nil, ("agent %s does not tell its commands"):format(name)
end

return M
