-- Registry of the tools offered to the model.
local core = require("teia.core")
local policy = require("teia.policy")
local M = {}
local tools, order = {}, {}
local ACCESS = { read = true, write = true, orchestrate = true }
local TOOL_CAPABILITY = {
  read_file = "read_project",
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
  -- The sketch, widget and block tools exist only where the web modules are loaded.
  plans = { "save_plan", "list_plans", "read_plan", "list_sketches", "read_sketch", "save_sketch",
    "list_widgets", "read_widget", "save_widget", "list_blocks", "save_block" },
  search = { "search_knowledge", "outline_file", "read_file", "list_dir", "search_text", "find_files" },
  code = { "edit_file", "write_file", "run_command" },
  bot = { "update_memory", "write_own_file", "delete_own_file" },
  lua = { "run_lua" },
  user = true,
}

M.GROUP_ORDER = { "dispatch", "orchestration", "search", "code", "plans", "bot", "lua", "user" }

function M.group_names()
  local out = {}
  for k in pairs(M.GROUPS) do out[#out + 1] = k end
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

function M.resolve_groups(groups)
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
    local spec = type(g) == "string" and M.GROUPS[g]
    if not spec then
      error(("unknown tool group: %s (available: %s)"):format(tostring(g), M.group_names()), 0)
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

function M.allowed(t, filter)
  if not t then return false end
  if not filter then return true end
  if t.user == true then return filter.user == true end
  return filter.names[t.name] == true
end

-- t = { name, description, parameters = {name = {type, description, ...}}, required = {...},
--       run = function(args, ctx) -> text, access, bot = true? }   bot: only offered to bots
-- access: "read", "write" or "orchestrate". Every built-in declares it; self-made tools do not.
-- The settings only show it: approvals are asked by run.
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

function M.specs(ctx)
  ctx = ctx or {}
  local out = {}
  for _, name in ipairs(order) do
    local t = tools[name]
    local cap = tool_capability(t)
    if (not t.bot or ctx.bot) and M.allowed(t, ctx.allowed_tools)
      and (not cap or policy.decide_for(ctx, cap) ~= "deny") then
      out[#out + 1] = { type = "function", ["function"] = {
        name = name, description = t.description,
        parameters = { type = "object", properties = t.parameters or {}, required = core.json_array(t.required or {}) },
      } }
    end
  end
  return out
end

local function check(t, args)
  for _, k in ipairs(t.required or {}) do
    if args[k] == nil then error("missing required argument: " .. k, 0) end
  end
  for k, v in pairs(args) do
    local p = (t.parameters or {})[k]
    if not p then error("unknown argument: " .. tostring(k), 0) end
    local want = (p.type == "integer") and "number" or (p.type == "array" or p.type == "object") and "table" or p.type
    if type(v) ~= want then error(("%s must be of type %s"):format(k, p.type), 0) end
  end
end

-- raw is the JSON from the model. Returns text, ok.
function M.call(name, raw, ctx)
  ctx = ctx or {}
  local t = tools[name]
  if not t or t.bot and not ctx.bot then return "error: unknown tool: " .. tostring(name), false end
  if ctx.allowed_tools and not M.allowed(t, ctx.allowed_tools) then
    return "error: tool not allowed in this conversation: " .. tostring(name), false
  end
  local cap = tool_capability(t)
  if cap and policy.decide_for(ctx, cap) == "deny" then
    return ("error: policy denies %s: tool %s is not allowed"):format(cap, tostring(name)), false
  end
  local args = raw:match("%S") and core.json_decode(raw) or not raw:match("%S") and {} or nil
  if type(args) ~= "table" then return "error: the arguments are not a valid JSON object", false end
  for k, v in pairs(args) do if v == core.null then args[k] = nil end end
  local ok, r = xpcall(function() check(t, args); return t.run(args, ctx) end, function(e) return tostring(e) end)
  if not ok then return "error: " .. r, false end
  return tostring(r), true
end

return M
