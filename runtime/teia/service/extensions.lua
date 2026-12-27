-- Extensions: a type says what it does and which settings it takes; each use of it is a block of the canvas
-- with settings of its own, connected to a bot (all its conversations), to one conversation, or to nothing,
-- which turns it off. Only the page writes them: no tool and no widget does.
local core = require("teia.core")
local blocks = require("teia.service.blocks")
local store = require("teia.store")
local util = require("teia.util")

local M = {}
local types = {}
local refuse = util.raise

-- t = { name, title, defaults = function() -> settings, check = function(settings) -> settings or refuses }
function M.register(t)
  assert(type(t.name) == "string" and t.title and t.defaults and t.check, "invalid extension")
  types[t.name] = t
end

local function settings_of(r)
  local meta = r.meta and core.json_decode(r.meta)
  return type(meta) == "table" and type(meta.type) == "string" and meta or {}
end

-- The one of a type connected to "bot:N" or "chat:N", read on every use: { id, title, settings } or nil.
-- One that cannot be read is an error: a rule that broke must not look like no rule.
function M.of(parent_key, type_name)
  for _, r in ipairs(store.extensions_of(parent_key)) do
    local meta = settings_of(r)
    if not meta.type or type(meta.settings) ~= "table" then error(('the settings of "%s" cannot be read'):format(r.title), 0) end
    if meta.type == type_name then return { id = r.id, title = r.title, settings = meta.settings } end
  end
end

local function check_parent(workspace_id, pk, type_name, id)
  if pk == nil or pk == core.null or pk == "" then return "workspace:" .. workspace_id end
  local kind, n = tostring(pk):match("^(%a+):(%d+)$")
  n = tonumber(n)
  if kind == "workspace" and n == workspace_id then return pk end
  local owner = kind == "bot" and store.bot(n) or kind == "chat" and store.chat(n)
  if not owner or owner.workspace ~= workspace_id then refuse(400, "connect it to a bot or a conversation of this workspace") end
  for _, r in ipairs(store.extensions_of(pk)) do
    if r.id ~= id and settings_of(r).type == type_name then
      refuse(409, ('"%s" is already connected there'):format(util.utf8(r.title)))
    end
  end
  return kind .. ":" .. n
end

function M.create(workspace_id, b)
  if not store.workspace(workspace_id) then refuse(404, "workspace not found") end
  local t = type(b.type) == "string" and types[b.type] or refuse(400, "unknown extension")
  local settings = t.check(b.settings == nil and t.defaults() or b.settings)
  return blocks.create(workspace_id, { parent_key = check_parent(workspace_id, b.parent_key, t.name),
    title = b.title or t.title, meta = { type = t.name, settings = settings } }, true)
end

function M.update(id, b)
  local r = store.block(id)
  local meta = r and r.kind == "extension" and settings_of(r) or {}
  local t = types[meta.type] or refuse(404, "extension not found")
  local parent = b.parent_key ~= nil and check_parent(r.workspace_id, b.parent_key, t.name, id) or r.parent_key
  local new = b.settings ~= nil and { type = t.name, settings = t.check(b.settings) } or nil
  local out = blocks.update(id, { title = b.title, meta = new }, true)
  if parent ~= r.parent_key then
    store.move_block(id, parent)
    out.parent_key = parent
  end
  return out
end

return M
