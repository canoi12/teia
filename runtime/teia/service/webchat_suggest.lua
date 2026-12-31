-- What the page offers while the user types: files after "@", commands after "/" at the start.
local agent = require("teia.agent")
local bots = require("teia.bots")
local commands = require("teia.commands")
local core = require("teia.core")
local files = require("teia.files")
local future = require("teia.future")
local policy = require("teia.policy")
local tools = require("teia.tools")
local util = require("teia.util")
local webchat_assets = require("teia.service.webchat_assets")

local MAX_FILES, MAX_QUERY = 30, 200
local FRESH_MS, FORGET_MS = 60000, 1800000
local refuse = util.raise
local known = {} -- agent and directory -> { items, problem, at, busy }

-- Paths as the one who answers takes them: an external agent works in one directory and knows no names of projects.
local function roots_of(target)
  if not target.bot then return { { path = target.cwd, prefix = "" } } end
  local out, list = {}, bots.roots(target.bot)
  for _, r in ipairs(list) do
    local st = r.path and core.stat(r.path)
    if st and st.type == "dir" then
      local prefix = target.engine and (r.path == target.cwd and "" or r.path .. "/") or #list > 1 and r.name .. "/" or ""
      out[#out + 1] = { path = r.path, prefix = prefix }
    end
  end
  return out
end

local function of_teia(id, target, groups)
  local c, b = target.chat, target.bot
  local ok, pol = pcall(policy.resolve, { chat = c and c.policy, bot = b and b.policy, bot_name = b and b.name })
  if not ok then refuse(400, tostring(pol)) end
  local saved = false -- a stored list, unlike one from the request, may name groups unknown here
  if groups == nil and c and c.tool_groups then groups = tools.parse_groups(c.tool_groups) end
  if groups == nil and b and b.tool_groups then
    groups = tools.parse_groups(b.tool_groups)
    saved = groups ~= nil
  end
  if type(groups) ~= "table" or #groups == 0 then
    groups = agent.active_groups(id) -- what the bot or the preference took, if known
    saved = groups ~= nil
  end
  local fine, allowed = pcall(tools.choose, groups, saved)
  if not fine then refuse(400, tostring(allowed)) end
  return commands.list({ bot = b, policy = pol, allowed_tools = allowed })
end

-- Asked in the background; the page asks again while loading.
local function of_agent(name, cwd)
  local now, key = core.hrtime(), name .. "\0" .. cwd
  for k, x in pairs(known) do
    if k ~= key and not x.busy and now - x.at > FORGET_MS then known[k] = nil end
  end
  local x = known[key]
  if not x then x = { at = 0 }; known[key] = x end
  if not x.busy and (not (x.items or x.problem) or now - x.at > FRESH_MS) then
    x.busy = true
    future.go(commands.of_agent, name, cwd):on_done(function(f)
      x.busy, x.at = false, core.hrtime()
      local items, err = f.value[1] and f.value[2], f.value[1] and f.value[3] or f.value[2]
      if items then
        x.items, x.problem = {}, nil
        for i, c in ipairs(items) do
          x.items[i] = { name = util.oneline(c.name, 100), kind = "command",
            description = type(c.description) == "string" and util.oneline(c.description, 200) or "",
            hint = type(c.hint) == "string" and c.hint ~= "" and util.oneline(c.hint, 80) or nil }
        end
      else
        x.problem = util.oneline(tostring(err), 200)
      end
    end)
  end
  return x
end

-- body = { what = "files" | "commands", query?, engine?, cwd?, tool_groups? }; the rest says where, as for a message.
return function(resolve_target)
  return function(id, place, body)
    local engine = webchat_assets.is_external_engine(body.engine) and body.engine or nil
    local target = resolve_target(id, place, { engine = engine, opts = { cwd = body.cwd } })
    if body.what == "files" then
      local query = body.query or ""
      if type(query) ~= "string" or #query > MAX_QUERY then refuse(400, "invalid query") end
      local items, loading = files.mentions(query, roots_of(target), MAX_FILES)
      return { items = core.json_array(items), loading = loading }
    elseif body.what == "commands" then
      if not target.engine then return { items = core.json_array(of_teia(id, target, body.tool_groups)), loading = false } end
      local x = of_agent(target.engine, target.cwd)
      return { items = core.json_array(x.items or {}), loading = x.busy and not x.items, problem = x.problem }
    end
    refuse(400, "unknown kind of suggestion")
  end
end
