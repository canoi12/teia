-- Dynamic canvas blocks persisted per workspace and parent entity.
local core = require("teia.core")
local policy = require("teia.policy")
local store = require("teia.store")
local tools = require("teia.tools")
local util = require("teia.util")
require("teia.service.canvas_tools")

local M = {}

local MAX_PER_WS = 200
local MAX_TITLE = 160
local MAX_BODY = 16000
local MAX_META = 8000

local KINDS = { card = true, note = true, link = true, media = true, checklist = true }
local PARENT_KINDS = { bot = true, project = true, widget = true, sketch = true, block = true, workspace = true }

-- An extension (extensions.lua) is a block that only its own functions may write: neither tools nor widgets.
local EXTENSION = "extension"

local refuse = util.raise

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

M.on_remove = {} -- functions called after a block is gone

function M.list(workspace_id)
  workspace(workspace_id)
  local out = {}
  for _, r in ipairs(store.blocks(workspace_id)) do out[#out + 1] = format(r) end
  return { blocks = core.json_array(out) }
end

-- extension: called by extensions.lua, which checked the rest.
function M.create(workspace_id, b, extension)
  workspace(workspace_id)
  b = type(b) == "table" and b or {}
  if #store.blocks(workspace_id) >= MAX_PER_WS then refuse(400, "too many blocks in workspace") end
  local parent_key = extension and b.parent_key or validate_parent_key(b.parent_key)
  local kind = extension and EXTENSION or (b.kind == nil or b.kind == core.null) and "card" or validate_kind(b.kind)
  local title = validate_title(b.title)
  local body = validate_body(b.body)
  local meta_json = validate_meta(b.meta)
  local id = store.create_block(workspace_id, parent_key, kind, title, body, meta_json)
  return format(store.block(id))
end

function M.update(id, b, extension)
  local r = store.block(id) or refuse(404, "block not found")
  b = type(b) == "table" and b or {}
  if r.kind == EXTENSION and not extension then refuse(403, "only the user changes an extension, in its own form") end
  local kind = not extension and (b.kind ~= nil and b.kind ~= core.null) and validate_kind(b.kind) or r.kind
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
  for _, fn in ipairs(M.on_remove) do fn() end
  return { ok = true }
end

function M.clear_parent(workspace_id, parent_key)
  workspace(workspace_id)
  validate_parent_key(parent_key)
  store.delete_blocks_by_parent(workspace_id, parent_key)
  return { ok = true }
end

local function call_or_error(fn, ...)
  local ok, res = pcall(fn, ...)
  if not ok then
    error(type(res) == "table" and res.message or tostring(res), 0)
  end
  return res
end

tools.register({
  name = "list_blocks", access = "read", bot = true, web = true,
  description = "Lists dynamic canvas blocks (cards, notes, links, media, checklists) in the bot's workspace, optionally filtered by parent_key.",
  parameters = {
    parent_key = { type = "string", description = "Optional parent_key filter, e.g. \"bot:1\" or \"project:2\"" },
  },
  run = function(a, ctx)
    if not ctx.bot then error("list_blocks is only available to bots", 0) end
    local filter = a.parent_key and a.parent_key ~= "" and call_or_error(validate_parent_key, a.parent_key) or nil
    local res = call_or_error(M.list, ctx.bot.workspace)
    local out = {}
    for _, blk in ipairs(res.blocks or {}) do
      if blk.kind ~= EXTENSION and (not filter or blk.parent_key == filter) then
        local extra = {}
        if type(blk.meta) == "table" then
          if type(blk.meta.url) == "string" and blk.meta.url ~= "" then extra[#extra + 1] = "url=" .. blk.meta.url end
          if type(blk.meta.tag) == "string" and blk.meta.tag ~= "" then extra[#extra + 1] = "tag=" .. blk.meta.tag end
        end
        local suffix = #extra > 0 and (" [" .. table.concat(extra, ", ") .. "]") or ""
        out[#out + 1] = ("- #%d (%s, %s): %s%s"):format(blk.id, blk.kind, blk.parent_key, blk.title, suffix)
      end
    end
    return #out > 0 and table.concat(out, "\n") or "(no blocks yet)"
  end,
})

tools.register({
  name = "save_block", access = "write", capability = "write_home", bot = true, web = true,
  description = "Creates or updates a dynamic block (card, note, link, media, or checklist) on the workspace canvas.",
  parameters = {
    id = { type = "integer", description = "Existing block ID to update; omit to create a new block" },
    parent_key = { type = "string", description = "Parent entity key, defaults to \"bot:<id>\"" },
    kind = { type = "string", description = "Block kind: card, note, link, media, or checklist (default: card)" },
    title = { type = "string", description = "Block title" },
    body = { type = "string", description = "Optional block body text or Markdown" },
    meta = { type = "object", description = "Optional metadata object (e.g. { url, tag })" },
  },
  required = { "title" },
  run = function(a, ctx)
    if not ctx.bot then error("save_block is only available to bots", 0) end
    local decision = policy.decide_for(ctx, "write_home", "allow")
    if decision == "deny" then
      error("policy denies write_home: cannot save block", 0)
    end
    if a.id ~= nil then
      if math.floor(a.id) ~= a.id then error("id must be an integer", 0) end
      local existing = store.block(a.id)
      if not existing or existing.workspace_id ~= ctx.bot.workspace then
        error("block not found in workspace", 0)
      end
      if decision == "ask" then
        if not ctx.approve(("Update block on %s (%s)?"):format(existing.parent_key, tostring(a.title or "")), "write") then
          error("the user did not authorize saving block; nothing was saved", 0)
        end
        if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
      end
      local blk = call_or_error(M.update, a.id, {
        kind = a.kind,
        title = a.title,
        body = a.body,
        meta = a.meta,
      })
      return ("updated block #%d (%s, %s): %s"):format(blk.id, blk.kind, blk.parent_key, blk.title)
    end
    local parent_key = (a.parent_key and a.parent_key ~= "") and a.parent_key or ("bot:" .. ctx.bot.id)
    if decision == "ask" then
      if not ctx.approve(("Create block on %s (%s)?"):format(parent_key, tostring(a.title or "")), "write") then
        error("the user did not authorize saving block; nothing was saved", 0)
      end
      if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
    end
    local blk = call_or_error(M.create, ctx.bot.workspace, {
      parent_key = parent_key,
      kind = a.kind,
      title = a.title,
      body = a.body,
      meta = a.meta,
    })
    return ("saved block #%d (%s, %s): %s"):format(blk.id, blk.kind, blk.parent_key, blk.title)
  end,
})

return M
