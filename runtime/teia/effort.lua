-- Reasoning effort: what the user saved for each agent and model, and what each model takes.
local M = {}

-- From less to more. An agent may name others, which are then used as they are.
local ORDER = { "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra" }
local RANK = {}
for i, level in ipairs(ORDER) do RANK[level] = i end

function M.valid(level) return type(level) == "string" and #level <= 32 and level:match("^[%w_-]+$") ~= nil end

-- profile.efforts() gives, for each model, { levels = {...}, default = level?, id = the model an alias
-- stands for }, and in "*" the levels for a model it does not know. nil: the agent has no such choice.
function M.known(profile)
  local known = profile and type(profile.efforts) == "function" and profile.efforts() or nil
  return type(known) == "table" and known or nil
end

-- "[1m]" and the like choose a variant of the same model.
local function entry(known, model)
  if not model then return known["*"] end
  local e = known[model] or known[(model:gsub("%[.-%]$", ""))]
  return e or known["*"], e and (e.id or (known[model] and model or (model:gsub("%[.-%]$", "")))) or model
end

-- The closest level the model takes, never above the one asked for unless all are.
local function fit(e, level)
  if not e or not e.levels then return level end
  local best, lowest
  for _, l in ipairs(e.levels) do
    if l == level then return level end
    local r = RANK[l]
    if r and (not lowest or r < RANK[lowest]) then lowest = l end
    if r and RANK[level] and r < RANK[level] and (not best or r > RANK[best]) then best = l end
  end
  return best or lowest
end

-- The effort for this agent and model: the one chosen now, or what is saved for the model or for the
-- agent, or the one in its configuration. nil sends nothing, which leaves it to the agent. The second
-- result is the level asked for, when the model does not have it.
function M.resolve(agent, profile, model, chosen)
  local fallback = profile and profile.defaults and profile.defaults.effort or nil
  local known = M.known(profile)
  if not known then return chosen or fallback end
  local e, id = entry(known, model)
  local want = chosen
  if not want then
    local saved = require("teia.prefs").get("efforts")[agent] or {}
    want = saved.models and id and saved.models[id] or saved.default or fallback
  end
  if not want then return nil end
  local got = fit(e, want)
  return got, got ~= want and want or nil
end

return M
