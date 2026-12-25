-- Registry of the tools offered to the model.
local core = require("teia.core")
local M = {}
local tools, order = {}, {}

-- t = { name, description, parameters = {name = {type, description, ...}}, required = {...},
--       run = function(args, ctx) -> text, bot = true? }   bot: only offered to bots
-- An error("...", 0) inside run goes back to the model as an error message.
function M.register(t)
  assert(type(t.name) == "string" and t.name:match("^[%w_-]+$"), "invalid tool name")
  assert(type(t.run) == "function", "tool needs run")
  if not tools[t.name] then order[#order + 1] = t.name end
  tools[t.name] = t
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
  local out = {}
  for _, name in ipairs(order) do
    local t = tools[name]
    if not t.bot or ctx.bot then out[#out + 1] = { type = "function", ["function"] = {
      name = name, description = t.description,
      parameters = { type = "object", properties = t.parameters or {}, required = core.json_array(t.required or {}) },
    } } end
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
  local t = tools[name]
  if not t or t.bot and not ctx.bot then return "error: unknown tool: " .. tostring(name), false end
  local args = raw:match("%S") and core.json_decode(raw) or not raw:match("%S") and {} or nil
  if type(args) ~= "table" then return "error: the arguments are not a valid JSON object", false end
  for k, v in pairs(args) do if v == core.null then args[k] = nil end end
  local ok, r = xpcall(function() check(t, args); return t.run(args, ctx) end, function(e) return tostring(e) end)
  if not ok then return "error: " .. r, false end
  return tostring(r), true
end

return M
