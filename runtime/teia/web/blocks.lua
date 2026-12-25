-- Dynamic canvas blocks persisted per workspace and parent entity.
local core = require("teia.core")
local store = require("teia.store")
local util = require("teia.util")

local M = {}

local MAX_PER_WS = 200
local MAX_TITLE = 160
local MAX_BODY = 16000
local MAX_META = 8000

local KINDS = { card = true, note = true, link = true, media = true, checklist = true }
local PARENT_KINDS = { bot = true, project = true, widget = true, sketch = true, block = true, workspace = true }

local function refuse(status, message) error({ status = status, message = message }, 0) end

local function workspace(id) return store.workspace(id) or refuse(404, "workspace not found") end

local function validate_parent_key(pk)
  if type(pk) ~= "string" or pk == "" or #pk > 90 then refuse(400, "invalid parent_key") end
  local pkind, rest = pk:match("^([a-z]+):([%w_:-]+)$")
  if not pkind or not rest or not PARENT_KINDS[pkind] then refuse(400, "invalid parent_key") end
  return pk
end

local function validate_kind(kind)
  if type(kind) ~= "string" or not KINDS[kind] then refuse(400, "invalid block kind") end
  return kind
end

local function validate_title(title)
  if type(title) ~= "string" or title == "" then refuse(400, "title is required") end
  if #title > MAX_TITLE then refuse(400, "title too long") end
  return title
end

local function validate_body(body)
  if body == nil or body == core.null then return nil end
  if type(body) ~= "string" then refuse(400, "body must be a string") end
  if #body > MAX_BODY then refuse(400, "body too long") end
  return body
end

local function validate_meta(meta)
  if meta == nil or meta == core.null then return nil end
  if type(meta) ~= "table" then refuse(400, "meta must be an object") end
  if meta.url ~= nil and meta.url ~= core.null then
    if type(meta.url) ~= "string" or not meta.url:match("^https?://") then
      refuse(400, "meta.url must start with http:// or https://")
    end
  end
  local encoded = core.json_encode(meta)
  if type(encoded) ~= "string" or #encoded > MAX_META then refuse(400, "meta too large") end
  return encoded
end

local function format(r)
  return {
    id = r.id,
    workspace_id = r.workspace_id,
    parent_key = r.parent_key,
    kind = r.kind,
    title = util.utf8(r.title),
    body = r.body and util.utf8(r.body) or "",
    meta = (r.meta and core.json_decode(r.meta)) or nil,
    created_at = r.created_at,
    updated_at = r.updated_at,
  }
end

function M.list(workspace_id)
  workspace(workspace_id)
  local out = {}
  for _, r in ipairs(store.blocks(workspace_id)) do out[#out + 1] = format(r) end
  return { blocks = core.json_array(out) }
end

function M.create(workspace_id, b)
  workspace(workspace_id)
  b = type(b) == "table" and b or {}
  if #store.blocks(workspace_id) >= MAX_PER_WS then refuse(400, "too many blocks in workspace") end
  local parent_key = validate_parent_key(b.parent_key)
  local kind = (b.kind == nil or b.kind == core.null) and "card" or validate_kind(b.kind)
  local title = validate_title(b.title)
  local body = validate_body(b.body)
  local meta_json = validate_meta(b.meta)
  local id = store.create_block(workspace_id, parent_key, kind, title, body, meta_json)
  return format(store.block(id))
end

function M.update(id, b)
  local r = store.block(id) or refuse(404, "block not found")
  b = type(b) == "table" and b or {}
  local kind = (b.kind ~= nil and b.kind ~= core.null) and validate_kind(b.kind) or r.kind
  local title = (b.title ~= nil and b.title ~= core.null) and validate_title(b.title) or r.title
  local body = r.body
  if b.body ~= nil then body = validate_body(b.body) end
  local meta_json = r.meta
  if b.meta ~= nil then meta_json = validate_meta(b.meta) end
  store.update_block(id, kind, title, body, meta_json)
  return format(store.block(id))
end

function M.remove(id)
  local _ = store.block(id) or refuse(404, "block not found")
  store.delete_block(id)
  return { ok = true }
end

function M.clear_parent(workspace_id, parent_key)
  workspace(workspace_id)
  validate_parent_key(parent_key)
  store.delete_blocks_by_parent(workspace_id, parent_key)
  return { ok = true }
end

return M
