-- Reasoning effort: what the user saved for each agent and model, and what each model takes.
local core = require("teia.core")
local util = require("teia.util")

local M = {}

-- From less to more. An agent may name others, which are then used as they are.
local ORDER = { "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra" }
local RANK = { off = 1 }
for i, level in ipairs(ORDER) do RANK[level] = i end
local USUAL = { "low", "medium", "high" }
local MAX_CATALOG = 4 * 1024 * 1024

function M.valid(level) return type(level) == "string" and #level <= 32 and level:match("^[%w_-]+$") ~= nil end

-- The valid ones of a list, from less to more.
function M.levels(list)
  local out, at = core.json_array(), {}
  for i, l in ipairs(type(list) == "table" and list or {}) do
    if M.valid(l) and not at[l] then out[#out + 1], at[l] = l, i end
  end
  table.sort(out, function(a, b)
    local ra, rb = RANK[a] or 99, RANK[b] or 99
    if ra ~= rb then return ra < rb end
    return at[a] < at[b]
  end)
  return out
end

-- Some catalogs are only told by a command or a request: the last answer is kept in a file beside the
-- database, for whoever needs a level before asking again. source: the agent, or "provider-<name>".
local memory = {}

local function catalog_file(source)
  local db = require("teia.store").path()
  local dir = db ~= ":memory:" and db:match("^(.*)[/\\]") or nil
  return dir and source:match("^[%w_-]+$") and ("%s/efforts-%s.json"):format(dir, source) or nil
end

function M.remember(source, models)
  memory[source] = models
  local file = catalog_file(source)
  local text = file and core.json_encode(models)
  if text and #text <= MAX_CATALOG then pcall(util.write_file, file, text) end -- only a cache
end

function M.remembered(source)
  if memory[source] then return memory[source] end
  local file, out = catalog_file(source), {}
  local ok, text = pcall(util.read_file, file or "", MAX_CATALOG)
  for model, e in pairs(ok and text and core.json_decode(text) or {}) do
    if type(model) == "string" and type(e) == "table" and type(e.levels) == "table" then
      out[model] = { levels = M.levels(e.levels), default = M.valid(e.default) and e.default or nil }
    end
  end
  memory[source] = out
  return out
end

function M.forget() memory = {} end

-- profile.efforts() gives, for each model, { levels = {...}, default = level?, id = the model an alias
-- stands for }, in "provider/*" the levels for the other models of a provider, and in "*" those for a
-- model it does not know. nil: the agent has no such choice.
function M.known(profile)
  local known = profile and type(profile.efforts) == "function" and profile.efforts() or nil
  return type(known) == "table" and known or nil
end

-- The models of teia's own agent: what the providers publish, or what their files say.
function M.of_providers()
  local out = { ["*"] = { levels = USUAL } }
  for _, p in ipairs(require("teia.config").providers()) do
    out[p.name .. "/*"] = { levels = p.efforts and M.levels(p.efforts) or USUAL }
    for model, e in pairs(M.remembered("provider-" .. p.name)) do out[p.name .. "/" .. model] = e end
  end
  return out
end

-- What stands for all the models of its provider.
function M.provider_key(model)
  local name = model and model:match("^([^/]+)/.")
  return name and name .. "/*" or nil
end

-- "[1m]" and the like choose a variant of the same model.
local function entry(known, model)
  if not model then return known["*"] end
  local base = model:gsub("%[.-%]$", "")
  local e = known[model] or known[base]
  return e or known[M.provider_key(model)] or known["*"], e and (e.id or (known[model] and model or base)) or model
end

-- The closest level of the list, never above the one asked for unless all are. nil if it is empty.
-- Less effort is not none: reasoning is only turned off when that was asked for, or is all there is.
function M.fit(levels, level)
  local best, lowest, off
  for _, l in ipairs(levels) do
    if l == level then return level end
    local r = RANK[l]
    if r == 1 then r, off = nil, l end
    if r and (not lowest or r < RANK[lowest]) then lowest = l end
    if r and RANK[level] and r < RANK[level] and (not best or r > RANK[best]) then best = l end
  end
  if RANK[level] == 1 and off then return off end
  return best or lowest or off
end

-- The effort asked for with this agent and model: the one chosen now, or what is saved for the model,
-- for its provider or for the agent, or the one in the configuration of the agent. nil: none.
-- profile.effort_in_model(model) gives the level that a name already sets, or nil.
function M.wanted(agent, profile, model, chosen)
  local fallback = profile and profile.defaults and profile.defaults.effort or nil
  local known = M.known(profile)
  if chosen or not known then return chosen or fallback end
  if model and profile.effort_in_model and profile.effort_in_model(model) then return nil end
  local _, id = entry(known, model)
  local saved = require("teia.prefs").get("efforts")[agent] or {}
  local models = saved.models or {}
  return id and (models[id] or models[M.provider_key(id)]) or saved.default or fallback
end

-- The level to send for it. nil sends nothing, which leaves it to the agent. The second result is the
-- level asked for, when the model does not have it.
function M.resolve(agent, profile, model, chosen)
  local want = M.wanted(agent, profile, model, chosen)
  local known = M.known(profile)
  if not want or not known then return want end
  local got
  if not (model and profile.effort_in_model and profile.effort_in_model(model)) then
    local e = entry(known, model)
    if e and e.levels then got = M.fit(e.levels, want) else got = want end
  end
  return got, got ~= want and want or nil
end

-- The model that runs when none is named, as far as teia knows.
function M.model_of(agent, profile, model)
  if model and model ~= "" then return model end
  model = profile and profile.defaults and profile.defaults.model or nil
  if model or agent ~= "aranha" then return model end
  local ok, p = pcall(require("teia.config").model)
  return ok and p.ref or nil
end

-- For the user, when a model does not have the level asked for.
function M.unavailable(who, asked, level)
  return ("%s has no effort %s: %s"):format(who, asked, level and "using " .. level or "it has no levels")
end

-- Whether a level can be offered for this agent and model: true, or nil and why not. One whose levels nobody
-- told yet takes any.
function M.accepts(agent, profile, model, level)
  local known = M.known(profile)
  if not known then return nil, agent .. " has no reasoning effort to choose" end
  model = M.model_of(agent, profile, model)
  if model and profile.effort_in_model and profile.effort_in_model(model) then return nil, "the name of the model " .. model .. " already sets its effort" end
  if not M.valid(level) then return nil, "invalid effort" end
  local e = entry(known, model)
  local levels = e and e.levels or {}
  if #levels == 0 then
    if e and e ~= known["*"] then return nil, model .. " has no levels of effort" end
    return true
  end
  for _, l in ipairs(levels) do if l == level then return true end end
  return nil, ("%s has no effort %s; it takes %s"):format(model or agent, level, table.concat(levels, ", "))
end

-- The level for a worker asked to use one: the closest that its model has, and what to tell when that is another.
-- Over ACP the session knows the levels, and fits it.
function M.for_worker(agent, profile, model, asked, acp)
  if not M.valid(asked) then error("invalid effort", 0) end
  if not M.known(profile) then error(agent .. " has no reasoning effort to choose", 0) end
  model = M.model_of(agent, profile, model)
  if model and profile.effort_in_model and profile.effort_in_model(model) then
    return nil, ("effort %s not used: the name of the model sets it"):format(asked)
  end
  if acp then return asked end
  local level, missing = M.resolve(agent, profile, model, asked)
  return level, missing and M.unavailable(model or agent, missing, level) or nil
end

-- What to write down for a worker started with this level: the one in the name of its model comes first.
-- "" when none was chosen, so the agent uses its own; nil when the name sets one and its profile does not say which.
function M.record(profile, model, level)
  local named = model and profile and profile.effort_in_model and profile.effort_in_model(model)
  if named then return M.valid(named) and named or nil end
  return level or ""
end

return M
