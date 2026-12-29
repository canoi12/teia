-- Extensions: a type says what it does and which settings it takes; each use of it is a block of the canvas
-- with settings of its own, connected to a bot (all its conversations), to one conversation, to a workspace, or to nothing,
-- which turns it off. The user can also turn one off where it is: meta.off, which keeps its settings and its place. Only the page writes them, or a chat tool when the type opts in via tool_write; widgets and save_block never do.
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
--   fields = { { key, type, label?, default?, options? }, ... }?      so the page can build its form
--   plugin = string?      the plugin that contributed the type; absent means a built-in
--   builtin = true?      a built-in type cannot be unregistered or replaced
--   hook = string?      when the extension runs (e.g. "delegate", "tool_call", "workflow")
--   saved = function(block)?
--   describe = function(settings, body) -> string?      pure legible rendering for chat tools and write approvals
--   tool_write = true | { check = function(settings, old_settings) -> settings or refuses }?      allow chat tool writes (requires describe)
--   tool_hint = string?      what to tell the model instead when the type has its own tools
--   change_note = function(old_settings, new_settings) -> string? }      optional short note shown in write approvals
function M.register(t)
  assert(type(t.name) == "string" and t.title and t.defaults and t.check, "invalid extension")
  assert(t.describe == nil or type(t.describe) == "function", "describe must be a function")
  assert(t.hook == nil or type(t.hook) == "string", "hook must be a string")
  if t.tool_write then assert(type(t.describe) == "function", "tool_write requires describe") end
  if types[t.name] then error(("extension type already registered: %s"):format(t.name), 0) end
  types[t.name] = t
end

-- Drops a type. A built-in can never be unregistered: only plugins contribute replaceable types.
function M.unregister(name)
  local t = types[name]
  if not t then return false end
  if t.builtin then error(("cannot unregister built-in extension type: %s"):format(name), 0) end
  types[name] = nil
  return true
end

function M.spec(name)
  return types[name]
end

function M.types()
  local out = {}
  for _, t in pairs(types) do
    out[#out + 1] = { name = t.name, title = t.title, fields = t.fields or core.json_array(),
      plugin = t.plugin, builtin = t.builtin == true, hook = t.hook }
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

local function get_type(name)
  return type(name) == "string" and types[name] or refuse(400, ('unknown extension "%s"'):format(tostring(name)))
end

local function settings_of(r)
  local meta = r.meta and core.json_decode(r.meta)
  return type(meta) == "table" and type(meta.type) == "string" and meta or {}
end

local function read_meta(r)
  local meta = settings_of(r)
  if not meta.type or type(meta.settings) ~= "table" then error(('the settings of "%s" cannot be read'):format(r.title), 0) end
  return meta
end

-- seen: what get or get_any gave before the user was asked. If it changed since then nothing is written, so
-- that an answer never undoes an edit made meanwhile.
local function check_seen(seen, r)
  for _, k in ipairs(seen and { "title", "body", "meta", "parent_key" } or {}) do
    if seen[k] ~= r[k] then
      refuse(409, ('"%s" changed while waiting for approval; nothing was saved. Read it again and redo the change on what it is now'):format(util.utf8(r.title)))
    end
  end
end

-- The one of a type that is on at "bot:N", "chat:N" or "all:N", read on every use: { id, title, settings } or nil.
-- One that cannot be read is an error: a rule that broke must not look like no rule.
function M.of(parent_key, type_name)
  for _, r in ipairs(store.extensions_of(parent_key)) do
    local meta = settings_of(r).off == true and {} or read_meta(r)
    if meta.type == type_name then return { id = r.id, title = r.title, settings = meta.settings } end
  end
end

local function target_hint(t)
  local parts = { "to a bot" }
  if not t.bots then parts[#parts + 1] = "to a conversation" end
  if t.workspace then parts[#parts + 1] = "to all:<workspace>" end
  local last = table.remove(parts)
  local where = #parts == 0 and last or #parts == 1 and parts[1] .. " or " .. last or table.concat(parts, ", ") .. ", or " .. last
  return ("a %s can be connected %s"):format(t.title:lower(), where)
end

-- off: one that is off takes nobody's place.
local function check_parent(workspace_id, pk, t, id, off)
  if pk == nil or pk == core.null or pk == "" then return "workspace:" .. workspace_id end
  local kind, n = tostring(pk):match("^(%a+):(%d+)$")
  n = tonumber(n)
  local why
  if not kind or not n then
    why = ('"%s" is not a target like bot:<id>, chat:<id>, all:<workspace>, or workspace:<workspace>'):format(util.oneline(tostring(pk), 60))
  elseif kind == "workspace" then
    if n == workspace_id then return pk end
    why = ("%s belongs to another workspace (use workspace:%d to turn it off)"):format(pk, workspace_id)
  elseif kind == "all" then
    if not t.workspace then
      why = ("%s cannot be connected to a whole workspace"):format(t.title:lower())
    elseif n ~= workspace_id then
      why = ("%s belongs to another workspace (use all:%d)"):format(pk, workspace_id)
    end
  elseif kind == "bot" then
    local owner = store.bot(n)
    if not owner then why = ("%s was not found"):format(pk)
    elseif owner.workspace ~= workspace_id then why = ("%s belongs to another workspace"):format(pk) end
  elseif kind == "chat" then
    if t.bots then
      why = ("%s is a conversation"):format(pk)
    else
      local owner = store.chat(n)
      if not owner then why = ("%s was not found"):format(pk)
      elseif owner.workspace ~= workspace_id then why = ("%s belongs to another workspace"):format(pk) end
    end
  else
    why = ('"%s" is not a valid target'):format(util.oneline(tostring(pk), 60))
  end
  if why then refuse(400, ("%s; %s"):format(target_hint(t), why)) end
  local norm = kind .. ":" .. n
  for _, r in ipairs((t.many or off) and {} or store.extensions_of(norm)) do
    local other = settings_of(r)
    if r.id ~= id and other.type == t.name and other.off ~= true then
      refuse(409, ('"%s" (#%d) is already connected to %s; update it instead, or turn it off first'):format(
        util.utf8(r.title), r.id, norm))
    end
  end
  return norm
end

function M.check_target(workspace_id, pk, type_name, id, off)
  return check_parent(workspace_id, pk, get_type(type_name), id, off)
end

-- The text of the types that have one.
local function body_of(t, body)
  if body == nil or body == core.null then return nil end
  if not t.body then refuse(400, "this extension has no text") end
  return t.body(body)
end

-- What create and update would keep, checked before the user is asked.
function M.checked(type_name, body, settings)
  local t = get_type(type_name)
  return { body = body_of(t, body), settings = t.check(settings == nil and t.defaults() or settings) }
end

function M.create(workspace_id, b)
  if not store.workspace(workspace_id) then refuse(404, "workspace not found") end
  local t = get_type(b.type)
  local c = M.checked(t.name, b.body, b.settings)
  local out = blocks.create(workspace_id, { parent_key = check_parent(workspace_id, b.parent_key, t), body = c.body,
    title = b.title or t.title, meta = { type = t.name, settings = c.settings } }, true)
  if t.saved then t.saved(out) end
  return out
end

-- b = { title?, body?, settings?, parent_key?, off = boolean? }. seen: what get or get_any gave before the user was
-- asked; if it changed since then nothing is written, so that an answer never undoes an edit made meanwhile.
function M.update(id, b, seen)
  local r = store.block(id)
  local meta = r and r.kind == "extension" and settings_of(r) or {}
  local t = types[meta.type]
  -- A rule whose type is gone (its plugin was revoked or changed) can only be turned off: only { off = true }
  -- is accepted, keeping its type, settings, title, text and place, so it stays paused if the plugin comes back.
  if not t then
    if not (r and r.kind == "extension" and type(meta.type) == "string" and type(b) == "table") then refuse(404, "extension not found") end
    for k in pairs(b) do if k ~= "off" then refuse(404, "extension not found") end end
    if b.off ~= true then refuse(404, "extension not found") end
    check_seen(seen, r)
    local paused = {}
    for k, v in pairs(meta) do paused[k] = v end
    paused.off = true
    return blocks.update(id, { meta = paused }, true)
  end
  check_seen(seen, r)
  if b.off ~= nil and type(b.off) ~= "boolean" then refuse(400, "off must be true or false") end
  local was_off, off = meta.off == true, b.off
  if off == nil then off = was_off end
  local parent = r.parent_key
  if b.parent_key ~= nil or was_off and not off then
    parent = check_parent(r.workspace_id, b.parent_key == nil and parent or b.parent_key, t, id, off)
  end
  local new = (b.settings ~= nil or off ~= was_off) and
    { type = t.name, settings = b.settings ~= nil and t.check(b.settings) or meta.settings, off = off or nil } or nil
  local out = blocks.update(id, { title = b.title, meta = new, body = body_of(t, b.body) }, true)
  if parent ~= r.parent_key then
    store.move_block(id, parent)
    out.parent_key = parent
  end
  if t.saved then t.saved(out) end
  return out
end

-- One block of a type: { id, title, body, workspace_id, parent_key, settings, off, meta }, or nil.
function M.get(id, type_name)
  local r = store.block(id)
  local meta = r and r.kind == "extension" and settings_of(r) or {}
  if meta.type ~= type_name or type(meta.settings) ~= "table" then return nil end
  r.settings, r.off = meta.settings, meta.off == true
  return r
end

-- One extension instance by id, whatever its type: { id, title, body, workspace_id, parent_key, type, settings, off, meta }, or nil.
-- One whose meta/settings cannot be read errors: a rule that broke must not look like no rule.
function M.get_any(id, type_name)
  local r = store.block(id)
  if not r or r.kind ~= "extension" then return nil end
  local meta = read_meta(r)
  if type_name ~= nil and meta.type ~= type_name then return nil end
  return { id = r.id, title = r.title, body = r.body, workspace_id = r.workspace_id, parent_key = r.parent_key,
    type = meta.type, settings = meta.settings, off = meta.off == true, meta = r.meta }
end

return M
