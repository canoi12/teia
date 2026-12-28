-- The artifact types the editor can show, listed in one place so the page and the service do not
-- each keep their own. A type registers itself when it loads: bot_assets.lua registers widgets
-- and sketches, which is where their document paths and tools already live.
local M = {}

local by_id, order = {}, {}

-- t: { id, title, modal, doc, tools = { ... }, max_bytes?, builtin? }
function M.register(t)
  assert(type(t) == "table" and type(t.id) == "string" and t.id ~= "", "a block type needs an id")
  assert(not by_id[t.id], "block type already registered: " .. t.id)
  by_id[t.id] = t
  order[#order + 1] = t.id
  return t
end

function M.get(id)
  return by_id[id]
end

function M.list()
  local out = {}
  for _, id in ipairs(order) do out[#out + 1] = by_id[id] end
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

return M
