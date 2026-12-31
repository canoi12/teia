-- What the settings of the editor show: preferences, agents, tools and the groups that hold them.
local closing = require("teia.service.closing")
local config = require("teia.config")
local context = require("teia.context")
local core = require("teia.core")
local effort = require("teia.effort")
local mcp = require("teia.mcp")
local prefs = require("teia.prefs")
local tools = require("teia.tools")
local tuning = require("teia.tuning")
local util = require("teia.util")
local voice = require("teia.service.voice")
local worker = require("teia.worker")

local M = {}

-- What each group costs in a request, for the Tools popover.
function M.tool_groups()
  local by_name, order = {}, {}
  for _, spec in ipairs(tools.specs({ bot = true, home = "", roots = function() return {} end })) do
    local name = spec["function"].name
    order[#order + 1] = name
    by_name[name] = { name = name, tokens = math.ceil(#core.json_encode(spec) / 3),
      bot_only = tools.get(name).bot == true }
  end
  local grouped, groups = {}, {}
  for _, g in ipairs(tools.GROUP_ORDER) do
    local list = core.json_array()
    for _, name in ipairs(order) do
      local member = tools.allowed(tools.get(name), tools.resolve_groups({ g }))
      if member then list[#list + 1], grouped[name] = by_name[name], true end
    end
    groups[#groups + 1] = { name = g, tools = list }
  end
  local other = core.json_array()
  for _, name in ipairs(order) do
    if not grouped[name] then other[#other + 1] = by_name[name] end
  end
  return { default = prefs.get("agent").tool_groups or "auto", groups = core.json_array(groups), other = other }
end

local ACCESS_ORDER = { read = 1, write = 2, orchestrate = 3, user = 4 }

-- The context known for the models with settings of their own, whatever limit they have.
local function known_windows(saved)
  local out = {}
  for ref in pairs(saved) do
    local ok, provider = pcall(config.model, ref)
    out[ref] = ok and not ref:match("/%*$") and context.known(provider) or nil
  end
  return out
end

function M.view()
  local vp = prefs.get("voice")
  local pp = prefs.get("permissions")
  local mp = prefs.get("models")
  local ok, m = pcall(config.model)
  local agents = core.json_array()
  for _, name in ipairs(worker.names()) do
    local p = worker.profile(name)
    if p then
      local has_acp = type(p.acp) == "table" and type(p.acp[1]) == "string" and p.acp[1] ~= ""
      agents[#agents + 1] = {
        name = name,
        bin = p.bin,
        installed = (not p.bin) or (util.which(p.bin) ~= nil),
        acp = has_acp,
        direct = has_acp or (type(p.command) == "function" and type(p.on_line) == "function"),
        default_model = (type(p.defaults) == "table" and p.defaults.model) or nil,
        efforts = effort.known(p),
        description = p.description,
      }
    end
  end

  local all_specs = tools.specs({ bot = true, home = "", roots = function() return {} end })
  local native_tools_list, user_tool_names = {}, {}
  for _, spec in ipairs(all_specs) do
    local f = spec["function"]
    local t = tools.get(f.name)
    local is_user = t and t.user == true
    local access = is_user and "user" or (t and t.access or "write")
    local groups = core.json_array()
    for _, g in ipairs(tools.GROUP_ORDER) do
      if g ~= "basic" and tools.allowed(t, tools.resolve_groups({ g })) then groups[#groups + 1] = g end
    end
    if is_user then user_tool_names[#user_tool_names + 1] = f.name end
    native_tools_list[#native_tools_list + 1] = {
      name = f.name,
      description = util.utf8(f.description or ""),
      access = access,
      bot_only = (t and t.bot == true) or false,
      groups = groups,
    }
  end
  table.sort(user_tool_names)
  table.sort(native_tools_list, function(a, b)
    if a.access ~= b.access then
      local ra, rb = ACCESS_ORDER[a.access] or 9, ACCESS_ORDER[b.access] or 9
      if ra ~= rb then return ra < rb end
      return a.access < b.access
    end
    return a.name < b.name
  end)

  local resolved_mcp = mcp.resolve_groups()
  local enabled_mcp = {}
  for _, g in ipairs(resolved_mcp.list) do enabled_mcp[g] = true end
  local mcp_groups, seen_groups = {}, {}
  local function add_mcp_group(g)
    local spec = mcp.GROUPS[g]
    if not spec or seen_groups[g] then return end
    seen_groups[g] = true
    local gtools
    if spec == true then
      gtools = user_tool_names
    else
      gtools = {}
      for _, name in ipairs(spec) do
        local t = tools.get(name)
        if not (t and (t.web == true or t.user == true)) then
          gtools[#gtools + 1] = name
        end
      end
    end
    mcp_groups[#mcp_groups + 1] = {
      name = g,
      enabled = enabled_mcp[g] == true,
      tools = core.json_array(gtools),
    }
  end
  for _, g in ipairs(tools.GROUP_ORDER) do add_mcp_group(g) end
  local extra_groups = {}
  for g in pairs(mcp.GROUPS) do if not seen_groups[g] then extra_groups[#extra_groups + 1] = g end end
  table.sort(extra_groups)
  for _, g in ipairs(extra_groups) do add_mcp_group(g) end

  return {
    voice = {
      prefs = vp,
      status = voice.status(),
      models = core.json_array(voice.list_models(vp.models_dir)),
    },
    permissions = {
      approval_mode = pp.approval_mode or "ask",
      max_steps = pp.max_steps or 40,
    },
    agent = { tool_groups = prefs.get("agent").tool_groups or "auto" },
    workers = closing.settings(),
    efforts = prefs.get("efforts"),
    models = mp,
    model_windows = known_windows(mp),
    default_compact_at = tuning.COMPACT_AT,
    default_model = ok and m.ref or nil,
    providers = core.json_array(config.providers(true)),
    agents = agents,
    mcp = {
      transport = "stdio",
      command = core.exepath() or "teia",
      default_groups = core.json_array(resolved_mcp.list),
      groups = core.json_array(mcp_groups),
    },
    native_tools = core.json_array(native_tools_list),
  }
end

return M
