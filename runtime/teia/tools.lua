-- Registry of the tools offered to the model.
local core = require("teia.core")
local policy = require("teia.policy")
local util = require("teia.util")
local M = {}
local tools, order = {}, {}
local checks, check_order = {}, {}

function M.register_check(id, fn)
  assert(type(id) == "string" and id ~= "" and type(fn) == "function", "invalid check")
  if not checks[id] then check_order[#check_order + 1] = id end
  checks[id] = fn
end

function M.unregister_check(id)
  if not checks[id] then return false end
  checks[id] = nil
  for i, v in ipairs(check_order) do if v == id then table.remove(check_order, i); break end end
  return true
end

local function run_checks(name, args, ctx)
  for _, id in ipairs(check_order) do
    local fn = checks[id]
    if fn then fn(name, args, ctx) end
  end
end
local ACCESS = { read = true, write = true, orchestrate = true }
local TOOL_CAPABILITY = {
  read_file = "read_project",
  read_pdf = "read_project",
  list_dir = "read_project",
  find_files = "read_project",
  search_text = "read_project",
  outline_file = "read_project",
  search_knowledge = "read_project",
  edit_file = "write_project",
  write_file = "write_project",
  run_command = "run_command",
}

M.GROUPS = {
  dispatch = { "delegate", "read_task", "list_tasks" },
  orchestration = { "delegate", "list_tasks", "read_task", "cancel_task", "delete_task", "list_models", "manage_agents" },
  plans = { "save_plan", "list_plans", "read_plan" },
  search = { "search_knowledge", "outline_file", "read_file", "read_pdf", "list_dir", "search_text", "find_files" },
  code = { "edit_file", "write_file", "run_command" },
  bot = { "update_memory", "write_own_file", "delete_own_file" },
  basic = { "read_file", "search_text", "find_files", "edit_file", "write_file", "run_command" },
  lua = { "run_lua" },
  user = true,
}

M.GROUP_ORDER = { "dispatch", "orchestration", "search", "code", "basic", "plans", "bot", "lua", "user" }

-- Groups that come from outside the agent, by name. teia mcp does not offer them.
M.ADDED = {}

-- What a conversation can make with a tool of its own, for the prompt: { tool, what }.
M.MAKES = { { "save_plan", "plan" } }

-- For who offers tools on top of the agent, as the editor does with those of its canvas.
-- g = { name, tools = names, makes = { tool, what }?, auto = true?, opt_in = true? }
-- auto: a bot gets it by default when it fits. opt_in: Auto leaves it out; only an explicit list, "all"
-- or the per-conversation picker brings it in. It always stays available to those ways in.
function M.register_group(g)
  assert(type(g.name) == "string" and g.name:match("^[%w_-]+$") and g.name ~= "all", "invalid tool group name")
  assert(not M.GROUPS[g.name], "tool group already registered")
  M.GROUPS[g.name], M.ADDED[g.name] = g.tools, g
  local at = #M.GROUP_ORDER + 1
  for i, name in ipairs(M.GROUP_ORDER) do if name == "bot" then at = i end end
  table.insert(M.GROUP_ORDER, at, g.name)
  if g.makes then M.MAKES[#M.MAKES + 1] = g.makes end
end

-- Drops a group that came from outside; the tools it named stay until their owner unregisters them.
function M.unregister_group(name)
  local g = M.ADDED[name]
  if not g then return false end
  M.GROUPS[name], M.ADDED[name] = nil, nil
  for i = #M.GROUP_ORDER, 1, -1 do
    if M.GROUP_ORDER[i] == name then table.remove(M.GROUP_ORDER, i) end
  end
  if g.makes then
    for i, m in ipairs(M.MAKES) do
      if m == g.makes then table.remove(M.MAKES, i); break end
    end
  end
  return true
end

function M.group_names(groups)
  local out = {}
  for k in pairs(groups or M.GROUPS) do out[#out + 1] = k end
  table.sort(out)
  return table.concat(out, ", ")
end

function M.parse_groups(raw)
  if type(raw) ~= "string" or not raw:match("%S") then return nil end
  local out = {}
  for part in (raw .. ","):gmatch("([^,]*),") do
    local g = part:match("^%s*(.-)%s*$")
    if g ~= "" then out[#out + 1] = g end
  end
  return #out > 0 and out or nil
end

-- offered: the groups a surface has, when not all of them. saved: the list was accepted before, maybe
-- by the editor, whose groups are unknown here: they stay in the list and allow nothing.
function M.resolve_groups(groups, offered, saved)
  offered = offered or M.GROUPS
  if groups == nil then return nil end
  if type(groups) ~= "table" then
    error("tool groups must be a list of group names", 0)
  end
  local total = 0
  for _ in pairs(groups) do total = total + 1 end
  if total ~= #groups then
    error("tool groups must be a list of group names", 0)
  end
  local names, include_user, list, seen = {}, false, {}, {}
  for _, g in ipairs(groups) do
    local spec = type(g) == "string" and (offered[g] or saved and g:match("^[%w_-]+$") and {})
    if not spec then
      error(("unknown tool group: %s (available: %s)"):format(tostring(g), M.group_names(offered)), 0)
    end
    if not seen[g] then
      seen[g] = true
      list[#list + 1] = g
      if spec == true then
        include_user = true
      else
        for _, name in ipairs(spec) do names[name] = true end
      end
    end
  end
  return { names = names, user = include_user, list = list }
end

-- What a conversation or the preference may hold: a list of group names, or {"all"} for no filter.
-- "all" is not a group, so MCP and the group lists do not offer it.
-- Returns the filter (nil: everything) and the list without repeats (nil: nothing chosen).
function M.choose(groups, saved)
  if type(groups) == "table" then
    for _, g in ipairs(groups) do
      if g == "all" then
        if next(groups, next(groups)) ~= nil then error('"all" cannot be combined with other tool groups', 0) end
        return nil, { "all" }
      end
    end
  end
  local filter = M.resolve_groups(groups, nil, saved)
  if not filter or #filter.list == 0 then return nil, nil end
  return filter, filter.list
end

function M.allowed(t, filter)
  if not t then return false end
  if not filter then return true end
  if t.user == true then return filter.user == true end
  return filter.names[t.name] == true
end

-- A filter over every group except the opt-in ones, for Auto: an opt-in group only enters the context
-- when the conversation asks for it by name. A tool outside any group (a self-made one) is kept.
function M.auto_filter(offered)
  offered = offered or M.GROUPS
  local in_group, opt_in, plain = {}, {}, {}
  for name, spec in pairs(offered) do
    if type(spec) == "table" then
      local opt = M.ADDED[name] and M.ADDED[name].opt_in
      for _, tool_name in ipairs(spec) do
        in_group[tool_name] = true
        if opt then opt_in[tool_name] = true else plain[tool_name] = true end
      end
    end
  end
  local names = {}
  for _, name in ipairs(order) do
    if not in_group[name] or plain[name] then names[name] = true end
  end
  return { names = names, user = offered.user ~= nil, list = nil, auto = true }
end

-- The names of the tool groups in play for a conversation, for the skills that belong to one.
-- allowed: what tools.resolve_groups/visible shaped, or nil for every group the surface offers.
-- A group whose tools are all bot-only is not offered outside a bot.
function M.active_groups(allowed, is_bot)
  local set = {}
  if allowed == nil then
    for name, spec in pairs(M.GROUPS) do
      if type(spec) ~= "table" then
        set[name] = true
      else
        local bot_only = true
        for _, tool_name in ipairs(spec) do
          local t = tools[tool_name]
          if t and not t.bot then bot_only = false break end
        end
        if is_bot or not bot_only then set[name] = true end
      end
    end
    return set
  end
  if allowed.user then set.user = true end
  for name, spec in pairs(M.GROUPS) do
    if type(spec) == "table" and not set[name] then
      for _, tool_name in ipairs(spec) do
        local t = tools[tool_name]
        -- The bot-only rule of the nil case below applies to a filter too: a project does not get a
        -- group whose tools all exist only for bots.
        if allowed.names and allowed.names[tool_name] and (is_bot or (t and not t.bot)) then
          set[name] = true
          break
        end
      end
    end
  end
  for _, name in ipairs(allowed.list or {}) do set[name] = true end
  return set
end

-- t = { name, description, parameters = {name = {type, description, ...}}, required = {...},
--       run = function(args, ctx) -> text, access, bot = true? }   bot: only offered to bots
-- access: "read", "write" or "orchestrate". Every built-in declares it; self-made tools do not.
-- The settings only show it: approvals are asked by run.
-- adapt: optional function(parameters, ctx) -> the parameters to offer in that conversation.
-- advice: optional text for the model after the tool fails several times in a row.
-- An error("...", 0) inside run goes back to the model as an error message.
function M.register(t)
  assert(type(t.name) == "string" and t.name:match("^[%w_-]+$"), "invalid tool name")
  assert(type(t.run) == "function", "tool needs run")
  assert(t.access == nil or ACCESS[t.access], "invalid tool access")
  assert(t.capability == nil or policy.CAPABILITIES[t.capability], "invalid tool capability")
  if not tools[t.name] then order[#order + 1] = t.name end
  tools[t.name] = t
end

local function tool_capability(t)
  return t.capability or TOOL_CAPABILITY[t.name]
end

function M.get(name) return tools[name] end

function M.unregister(name)
  if not tools[name] then return false end
  tools[name] = nil
  for i, n in ipairs(order) do
    if n == name then table.remove(order, i); break end
  end
  return true
end

local function is_visible(ctx, t, allowed)
  local cap = tool_capability(t)
  return (not t.bot or (ctx and ctx.bot)) and M.allowed(t, allowed)
    and (not cap or policy.decide_for(ctx, cap) ~= "deny")
end

-- Returns allowed narrowed to tools not denied by ctx's policy, or allowed unchanged when no policy is set.
function M.visible(ctx, allowed)
  if not policy.for_ctx(ctx) then return allowed end
  local names = {}
  for _, name in ipairs(order) do
    if is_visible(ctx, tools[name], allowed) then
      names[name] = true
    end
  end
  return {
    names = names,
    user = allowed == nil or allowed.user == true,
    list = allowed and allowed.list or nil,
    auto = allowed and allowed.auto or nil,
  }
end

function M.specs(ctx)
  ctx = ctx or {}
  local out = {}
  for _, name in ipairs(order) do
    local t = tools[name]
    if is_visible(ctx, t, ctx.allowed_tools) then
      out[#out + 1] = { type = "function", ["function"] = {
        name = name, description = t.description,
        parameters = { type = "object", properties = t.adapt and t.adapt(t.parameters, ctx) or t.parameters or {}, required = core.json_array(t.required or {}) },
      } }
    end
  end
  return out
end

-- Hints go to the model and cost tokens.
local function brief(s)
  local c, cut = util.cut(s, 560)
  return cut and c .. "..." or c
end

-- "path (string, required), limit (integer)": required ones first, in their declared order.
local function signature(t)
  local out, required, rest = {}, {}, {}
  local params = t.parameters or {}
  -- The type, and for an array of objects the fields of its items.
  local function kind(p)
    local items = p and p.items
    if not (items and items.properties) then return p and p.type or "any" end
    local first, others, needed = {}, {}, {}
    for _, k in ipairs(items.required or {}) do needed[k], first[#first + 1] = true, k .. " (required)" end
    for k in pairs(items.properties) do if not needed[k] then others[#others + 1] = k end end
    table.sort(others)
    for _, k in ipairs(others) do first[#first + 1] = k end
    return "array of {" .. table.concat(first, ", ") .. "}"
  end
  for _, k in ipairs(t.required or {}) do
    required[k] = true
    out[#out + 1] = ("%s (%s, required)"):format(k, kind(params[k]))
  end
  for k in pairs(params) do if not required[k] then rest[#rest + 1] = k end end
  table.sort(rest)
  for _, k in ipairs(rest) do out[#out + 1] = ("%s (%s)"):format(k, kind(params[k])) end
  return #out > 0 and brief(table.concat(out, ", ")) or "none"
end

local function available(ctx)
  local names = {}
  for _, s in ipairs(M.specs(ctx)) do names[#names + 1] = s["function"].name end
  return "; available tools: " .. (#names > 0 and brief(table.concat(names, ", ")) or "none")
end

-- Small models often quote numbers and booleans, or encode an array or object twice: take them when
-- nothing is lost.
local function convert(v, want)
  if want == "array" or want == "object" then
    if v:match(want == "array" and "^%s*%[" or "^%s*{") then
      local d = core.json_decode(v)
      if type(d) == "table" then return d end
    end
  elseif want == "boolean" then
    if v == "true" then return true elseif v == "false" then return false end
  elseif want == "integer" or want == "number" then
    if v:match("^%-?%d+$") or want == "number" and v:match("^%-?%d+%.%d+$") then
      local n = tonumber(v)
      if math.abs(n) <= 2 ^ 53 then return n end
    end
  end
  return v
end

local function check(t, args)
  for _, k in ipairs(t.required or {}) do
    if args[k] == nil then error("missing required argument: " .. k .. "; valid arguments: " .. signature(t), 0) end
  end
  for k, v in pairs(args) do
    local p = (t.parameters or {})[k]
    if not p then
      error("unknown argument: " .. brief(tostring(k)) .. "; valid arguments: " .. signature(t), 0)
    end
    if type(v) == "string" then
      v = convert(v, p.type)
      args[k] = v
    end
    local want = (p.type == "integer") and "number" or (p.type == "array" or p.type == "object") and "table" or p.type
    if type(v) ~= want then
      error(("%s must be of type %s, got %s; valid arguments: %s"):format(k, p.type,
        type(v) == "table" and "array or object" or type(v), signature(t)), 0)
    end
  end
end

-- An enum is not enforced here; when the tool refuses a call, say which values it declares.
local function enum_hint(t, args)
  local out = ""
  for k, p in pairs(t.parameters or {}) do
    local v = args[k]
    if p.enum and v ~= nil then
      local listed = false
      for _, e in ipairs(p.enum) do listed = listed or e == v end
      if not listed then out = out .. ("\n%s must be one of: %s"):format(k, table.concat(p.enum, ", ")) end
    end
  end
  return out
end

-- raw is the JSON from the model. Returns text, ok.
function M.call(name, raw, ctx)
  ctx = ctx or {}
  local t = tools[name]
  if not t or t.bot and not ctx.bot then
    return "error: unknown tool: " .. brief(tostring(name)) .. available(ctx), false
  end
  local cap = tool_capability(t)
  if cap and policy.decide_for(ctx, cap) == "deny" then
    return ("error: policy denies %s: tool %s is not allowed"):format(cap, tostring(name)) .. available(ctx), false
  end
  if ctx.allowed_tools and not M.allowed(t, ctx.allowed_tools) then
    return "error: tool not allowed in this conversation: " .. tostring(name) .. available(ctx), false
  end
  local args = raw:match("%S") and core.json_decode(raw) or not raw:match("%S") and {} or nil
  if type(args) ~= "table" then
    return "error: the arguments are not a valid JSON object; send one object with: " .. signature(t), false
  end
  for k, v in pairs(args) do if v == core.null then args[k] = nil end end
  local ok, r = xpcall(function() check(t, args); run_checks(name, args, ctx); return t.run(args, ctx) end, function(e) return tostring(e) end)
  if not ok then
    local refused = r:find("^the user did not authorize") and "\nDo not repeat it; ask the user what to do instead." or ""
    return "error: " .. r .. enum_hint(t, args) .. refused, false
  end
  return tostring(r), true
end

return M
