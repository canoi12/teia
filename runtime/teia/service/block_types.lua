-- The artifact types the editor can show, listed in one place so the page and the service do not
-- each keep their own. A type registers itself when it loads: bot_assets.lua registers widgets
-- and sketches, which is where their document paths and tools already live. A native entry here is
-- also what the page reads as a built-in plugin: always trusted, never approved or revoked.
local M = {}

local by_id, order = {}, {}
local TRUSTS = { native = true, installed = true }

-- t: { id, title, modal, doc, tools = { ... }, max_bytes?, builtin?, icon?,
--      trust? = "native" | "installed", group?, skill?, plugin?, description? }
-- trust defaults to "native". group is the tool group that teaches the type and gates its skill;
-- skill is the skill path it ships, e.g. "widgets/SKILL.md"; plugin is the id of the native plugin
-- it belongs to when that differs from the type id. icon is the name the page resolves to an icon;
-- the page falls back to a generic one when the name is unknown there.
function M.register(t)
  assert(type(t) == "table" and type(t.id) == "string" and t.id ~= "", "a block type needs an id")
  assert(not by_id[t.id], "block type already registered: " .. t.id)
  t.trust = t.trust or "native"
  if t.icon ~= nil then
    assert(type(t.icon) == "string" and t.icon:match("^[%w%-]+$"), "a block type icon must be a plain name: " .. tostring(t.icon))
  end
  assert(TRUSTS[t.trust], "block type trust must be native or installed: " .. t.id)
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
