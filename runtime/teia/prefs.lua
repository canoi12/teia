-- Persistent UI preferences stored in <config_dir>/prefs.json.
-- Never touches config.lua and never stores API keys.
local config = require("teia.config")
local core = require("teia.core")
local tools = require("teia.tools")
local util = require("teia.util")

local M = {}
local MAX_BYTES = 64 * 1024
local VOICE_KEYS = { model = true, models_dir = true, lang = true, threads = true, vad = true, bin = true }
local PERMISSIONS_KEYS = { approval_mode = true, max_steps = true }
local AGENT_KEYS = { tool_groups = true }
local APPEARANCE_KEYS = { theme = true }
local WORKERS_KEYS = { close_minutes = { 0, 1440 }, max_finished = { 1, 50 } } -- 0: never by time
local APPROVAL_MODES = { ask = true, edits = true, commands = true, full = true }

function M.expand_home(path)
  if type(path) ~= "string" then return path end
  local home = util.home() or ""
  if home == "" then return path end
  if path == "~" then return home end
  if path:sub(1, 2) == "~/" then return home .. path:sub(2) end
  return path
end

local function is_unset(v) return v == nil or v == core.null end

local function check_path_str(name, v)
  if is_unset(v) or v == "" then return nil end
  if type(v) ~= "string" or #v > 512 or v:find("\0", 1, true) then
    error(("invalid voice.%s"):format(name), 0)
  end
  return v
end

local function validate_voice_field(k, v)
  if not VOICE_KEYS[k] then error(("unknown voice preference: %s"):format(tostring(k)), 0) end
  if k == "model" or k == "models_dir" or k == "bin" then
    return check_path_str(k, v)
  elseif k == "lang" then
    if is_unset(v) or v == "" then return nil end
    if type(v) ~= "string" or #v > 16 or not v:match("^[%w_-]+$") then
      error("invalid voice.lang: use 'auto' or letters, digits, '_' or '-' (max 16 chars)", 0)
    end
    return v
  elseif k == "threads" then
    if is_unset(v) or v == "" then return nil end
    if type(v) ~= "number" or v < 1 or v > 64 or v % 1 ~= 0 then
      error("invalid voice.threads: expected integer between 1 and 64", 0)
    end
    return v
  elseif k == "vad" then
    if is_unset(v) then return nil end
    if type(v) ~= "boolean" then error("invalid voice.vad: expected boolean", 0) end
    return v
  end
end

local function validate_permissions_field(k, v)
  if not PERMISSIONS_KEYS[k] then error(("unknown permissions preference: %s"):format(tostring(k)), 0) end
  if k == "approval_mode" then
    if is_unset(v) or v == "" then return nil end
    if type(v) ~= "string" or not APPROVAL_MODES[v] then
      error("invalid permissions.approval_mode: expected ask, edits, commands, or full", 0)
    end
    return v
  elseif k == "max_steps" then
    if is_unset(v) or v == "" then return nil end
    if type(v) ~= "number" or v < 0 or v > 1000 or v % 1 ~= 0 then
      error("invalid permissions.max_steps: expected integer between 0 (no limit) and 1000", 0)
    end
    return v
  end
end

local function validate_agent_field(k, v)
  if not AGENT_KEYS[k] then error(("unknown agent preference: %s"):format(tostring(k)), 0) end
  if is_unset(v) or v == "" then return nil end
  if v == "auto" or v == "all" then return v end
  local ok, filter = pcall(tools.resolve_groups, v)
  if not ok or type(v) ~= "table" then
    error('invalid agent.tool_groups: expected "auto", "all" or a list of tool group names', 0)
  end
  return #filter.list > 0 and filter.list or nil
end

-- Only the form: whether the theme is there is for the page, which knows where themes live.
local function validate_appearance_field(k, v)
  if not APPEARANCE_KEYS[k] then error(("unknown appearance preference: %s"):format(tostring(k)), 0) end
  if is_unset(v) or v == "" then return nil end
  local scene, colors = tostring(v):match("^([%w_][%w_-]*)/?([%w_-]*)$") -- "teia" or "teia/paper"
  if type(v) ~= "string" or not scene or #scene > 64 or #colors > 64 or v:match("/$") then error("invalid appearance.theme", 0) end
  return v
end

local function validate_workers_field(k, v)
  local range = WORKERS_KEYS[k]
  if not range then error(("unknown workers preference: %s"):format(tostring(k)), 0) end
  if is_unset(v) or v == "" then return nil end
  if type(v) ~= "number" or not (v >= range[1] and v <= range[2]) or v % 1 ~= 0 then
    error(("invalid workers.%s: expected integer between %d and %d"):format(k, range[1], range[2]), 0)
  end
  return v
end

local ALLOWED_SECTIONS = {
  workers = { keys = WORKERS_KEYS, validate = validate_workers_field },
  appearance = { keys = APPEARANCE_KEYS, validate = validate_appearance_field },
  agent = { keys = AGENT_KEYS, validate = validate_agent_field },
  voice = { keys = VOICE_KEYS, validate = validate_voice_field },
  permissions = { keys = PERMISSIONS_KEYS, validate = validate_permissions_field },
}

local function read_raw()
  local raw = util.read_file(config.dir() .. "/prefs.json", MAX_BYTES)
  if not raw then return {} end
  local data = core.json_decode(raw)
  return type(data) == "table" and data or {}
end

local function sanitize_section(sec, raw_sec, expand)
  local spec = ALLOWED_SECTIONS[sec]
  local out = {}
  for k, val in pairs(raw_sec) do
    if spec.keys[k] then
      local ok, clean = pcall(spec.validate, k, val)
      if ok and clean ~= nil then
        out[k] = (expand and sec == "voice" and k == "models_dir") and M.expand_home(clean) or clean
      end
    end
  end
  return out
end

local function sanitize_loaded(raw)
  local out = {}
  for sec in pairs(ALLOWED_SECTIONS) do
    if type(raw[sec]) == "table" then
      out[sec] = sanitize_section(sec, raw[sec], true)
    end
  end
  return out
end

function M.load()
  return sanitize_loaded(read_raw())
end

function M.get(section)
  return M.load()[section] or {}
end

function M.save(patch)
  if type(patch) ~= "table" then error("invalid preferences patch", 0) end
  local raw = read_raw()
  local next_raw = {}
  for sec in pairs(ALLOWED_SECTIONS) do
    if type(raw[sec]) == "table" then
      next_raw[sec] = sanitize_section(sec, raw[sec], false)
    end
  end
  for sec, body in pairs(patch) do
    local spec = ALLOWED_SECTIONS[sec]
    if not spec then error(("unknown preference section: %s"):format(tostring(sec)), 0) end
    if type(body) ~= "table" then error(("%s preferences must be an object"):format(sec), 0) end
    local dst = next_raw[sec] or {}
    for k, val in pairs(body) do
      dst[k] = spec.validate(k, val)
    end
    next_raw[sec] = dst
  end
  local dir = config.dir()
  assert(core.mkdir(dir))
  util.write_file(dir .. "/prefs.json", assert(core.json_encode(next_raw)))
  return sanitize_loaded(next_raw)
end

return M
