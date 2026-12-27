-- Extensions: a type says what it does and which settings it takes; each use of it is a block of the canvas
-- with settings of its own, connected to a bot (all its conversations), to one conversation, to a workspace, or to nothing,
-- which turns it off. Only the page writes them: no tool and no widget does.
local core = require("teia.core")
local blocks = require("teia.service.blocks")
local store = require("teia.store")
local util = require("teia.util")

local M = {}
local types = {}
local refuse = util.raise

-- t = { name, title, defaults = function() -> settings, check = function(settings) -> settings or refuses,
--   body = function(text) -> text or refuses?      it also has a text, such as code
--   many = true?      several can be connected to the same place; bots = true?      only to bots
--   workspace = true?      it can be connected to a whole workspace, as "all:N"
--   saved = function(block)? }
function M.register(t)
  assert(type(t.name) == "string" and t.title and t.defaults and t.check, "invalid extension")
  types[t.name] = t
end

local function settings_of(r)
  local meta = r.meta and core.json_decode(r.meta)
  return type(meta) == "table" and type(meta.type) == "string" and meta or {}
end

-- The one of a type connected to "bot:N", "chat:N" or "all:N", read on every use: { id, title, settings } or nil.
-- One that cannot be read is an error: a rule that broke must not look like no rule.
function M.of(parent_key, type_name)
  for _, r in ipairs(store.extensions_of(parent_key)) do
    local meta = settings_of(r)
    if not meta.type or type(meta.settings) ~= "table" then error(('the settings of "%s" cannot be read'):format(r.title), 0) end
    if meta.type == type_name then return { id = r.id, title = r.title, settings = meta.settings } end
  end
end

local function check_parent(workspace_id, pk, t, id)
  if pk == nil or pk == core.null or pk == "" then return "workspace:" .. workspace_id end
  local kind, n = tostring(pk):match("^(%a+):(%d+)$")
  n = tonumber(n)
  if kind == "workspace" and n == workspace_id then return pk end
  local owner = kind == "all" and t.workspace and n == workspace_id and { workspace = n } or kind == "bot" and store.bot(n) or kind == "chat" and not t.bots and store.chat(n)
  if not owner or owner.workspace ~= workspace_id then refuse(400, t.bots and "connect it to a bot of this workspace" or "connect it to a bot or a conversation of this workspace") end
  for _, r in ipairs(t.many and {} or store.extensions_of(pk)) do
    if r.id ~= id and settings_of(r).type == t.name then
      refuse(409, ('"%s" is already connected there'):format(util.utf8(r.title)))
    end
  end
  return kind .. ":" .. n
end

-- The text of the types that have one.
local function body_of(t, body)
  if body == nil or body == core.null then return nil end
  if not t.body then refuse(400, "this extension has no text") end
  return t.body(body)
end

-- What create and update would keep, checked before the user is asked.
function M.checked(type_name, body, settings)
  local t = types[type_name]
  return { body = body_of(t, body), settings = t.check(settings) }
end

function M.create(workspace_id, b)
  if not store.workspace(workspace_id) then refuse(404, "workspace not found") end
  local t = type(b.type) == "string" and types[b.type] or refuse(400, "unknown extension")
  local settings = t.check(b.settings == nil and t.defaults() or b.settings)
  local out = blocks.create(workspace_id, { parent_key = check_parent(workspace_id, b.parent_key, t), body = body_of(t, b.body),
    title = b.title or t.title, meta = { type = t.name, settings = settings } }, true)
  if t.saved then t.saved(out) end
  return out
end

function M.update(id, b)
  local r = store.block(id)
  local meta = r and r.kind == "extension" and settings_of(r) or {}
  local t = types[meta.type] or refuse(404, "extension not found")
  local parent = b.parent_key ~= nil and check_parent(r.workspace_id, b.parent_key, t, id) or r.parent_key
  local new = b.settings ~= nil and { type = t.name, settings = t.check(b.settings) } or nil
  local out = blocks.update(id, { title = b.title, meta = new, body = body_of(t, b.body) }, true)
  if parent ~= r.parent_key then
    store.move_block(id, parent)
    out.parent_key = parent
  end
  if t.saved then t.saved(out) end
  return out
end

-- One block of a type: { id, title, body, workspace_id, parent_key, settings }, or nil.
function M.get(id, type_name)
  local r = store.block(id)
  local meta = r and r.kind == "extension" and settings_of(r) or {}
  if meta.type ~= type_name or type(meta.settings) ~= "table" then return nil end
  r.settings = meta.settings
  return r
end

return M
