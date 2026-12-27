-- What the user saved for the models of teia's own agent, besides their effort: the most context to use,
-- when to compact and the temperature. For one model ("provider/model") or all of a provider ("provider/*").
local effort = require("teia.effort")

local M = { COMPACT_AT = 75 } -- percent of the context

function M.ref(provider)
  return provider.ref or tostring(provider.name) .. "/" .. tostring(provider.model)
end

-- { context?, compact_at?, temperature? }, each from the model or else from its provider.
function M.of(provider)
  local saved, ref = require("teia.prefs").get("models"), M.ref(provider)
  local out = {}
  for _, from in ipairs({ saved[effort.provider_key(ref)] or {}, saved[ref] or {} }) do
    for k, v in pairs(from) do out[k] = v end
  end
  return out
end

-- The share of the context at which a conversation with this model is compacted.
function M.compact_share(provider) return (M.of(provider).compact_at or M.COMPACT_AT) / 100 end

return M
