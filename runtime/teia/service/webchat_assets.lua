-- Shared CRUD, field validation, and bot prompt dispatch for bot assets (plans, sketches, widgets).
local bots = require("teia.bots")
local core = require("teia.core")
local util = require("teia.util")

local M = {}

function M.check_strings(tbl, fields)
  for _, name in ipairs(fields) do
    local v = tbl[name]
    if v ~= nil and type(v) ~= "string" then
      util.raise(400, name .. " must be a string")
    end
  end
end

function M.require_nonempty_string(val, message)
  if type(val) ~= "string" or not val:match("%S") then
    util.raise(400, message)
  end
  return val
end

function M.is_external_engine(engine)
  return type(engine) == "string" and engine ~= "" and engine ~= "teia" and engine ~= "mico" and engine ~= "aranha"
end

function M.send_prompt(deps, bot_id, bot_row, b, prompt, forward_send_opts)
  local is_acp = M.is_external_engine(b.engine)
  local ref = (b.model ~= nil and b.model ~= "") and b.model or (not is_acp and bot_row.model or nil)
  local send_opts = { engine = b.engine, effort = b.effort }
  if forward_send_opts then
    send_opts.approval_mode = b.approval_mode
    send_opts.worker_level = b.worker_level
    send_opts.max_steps = b.max_steps
    send_opts.images = b.images
    send_opts.delegate_agent = b.delegate_agent
    send_opts.delegate_model = b.delegate_model
  end
  return deps.send(nil, { bot = bot_id }, prompt, ref, send_opts)
end

function M.crud(deps, spec)
  local bot = deps.bot
  local list_key = spec.list_key
  local not_found = spec.not_found

  local api = {}

  function api.list(bot_id)
    return { [list_key] = core.json_array(spec.list(bot(bot_id))) }
  end

  function api.get(bot_id, slug)
    return spec.read(bot(bot_id), slug)
  end

  function api.read_existing(bot_id, slug)
    local bot_row = bot(bot_id)
    local item = spec.read(bot_row, slug)
    if not item.exists then util.raise(404, not_found) end
    return bot_row, item
  end

  function api.resolve_slug(bot_row, raw_slug, seed)
    if raw_slug and raw_slug ~= "" then
      return bots.slugify(raw_slug, spec.fallback)
    end
    return spec.unique_slug(bot_row, seed)
  end

  function api.remove(bot_id, slug)
    spec.remove(bot(bot_id), slug)
    if spec.on_remove then spec.on_remove(bot_id, slug) end
    return { ok = true }
  end

  return api
end

return M
