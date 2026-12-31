-- Persistent UI preferences stored in <config_dir>/prefs.json.
-- Never touches config.lua and never stores API keys.
local config = require("teia.config")
local core = require("teia.core")
local effort = require("teia.effort")
local policy = require("teia.policy")
local tools = require("teia.tools")
local util = require("teia.util")

local M = {}
local MAX_BYTES = 64 * 1024
local MODEL_KEYS = { context = { 1024, 2 ^ 27, whole = true }, compact_at = { 50, 90, whole = true }, temperature = { 0, 2 } }
local VOICE_KEYS = { model = true, models_dir = true, lang = true, threads = true, vad = true, bin = true,
  warm = true, terms = true, server = true }
local PERMISSIONS_KEYS = { approval_mode = true, max_steps = true }
local AGENT_KEYS = { tool_groups = true }
local APPEARANCE_KEYS = { theme = true }
-- close_minutes 0: never by time; max_steps 0: no limit, unset: the one of permissions;
-- approval_mode unset: the one of the conversation.
local WORKERS_KEYS = { close_minutes = { 0, 1440 }, max_finished = { 1, 50 }, max_steps = { 0, 1000 }, approval_mode = true }
local DEV_KEYS = { repo = true, prefix = true }
local PROVIDERS_KEYS = { disabled = true }
-- Where a ~ is the home directory: the paths of a section that stand for a place on disk.
local PATH_KEYS = { voice = { models_dir = true }, dev = { repo = true, prefix = true } }

function M.expand_home(path)
  if type(path) ~= "string" then return path end
  local home = util.home() or ""
  if home == "" then return path end
  if path == "~" then return home end
  if path:sub(1, 2) == "~/" then return home .. path:sub(2) end
  return path
end

local function is_unset(v) return v == nil or v == core.null end

local function check_path_str(section, name, v)
  if is_unset(v) or v == "" then return nil end
  if type(v) ~= "string" or #v > 512 or v:find("%c") then
    error(("invalid %s.%s"):format(section, name), 0)
  end
  return v
end

local function validate_voice_field(k, v)
  if not VOICE_KEYS[k] then error(("unknown voice preference: %s"):format(tostring(k)), 0) end
  if k == "model" or k == "models_dir" or k == "bin" or k == "server" then
    return check_path_str("voice", k, v)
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
  elseif k == "vad" or k == "warm" then
    if is_unset(v) then return nil end
    if type(v) ~= "boolean" then error(("invalid voice.%s: expected boolean"):format(k), 0) end
    return v
  elseif k == "terms" then
    if is_unset(v) or v == "" then return nil end
    if type(v) ~= "string" or #v > 400 or v:find("%c") then error("invalid voice.terms: expected up to 400 bytes of text", 0) end
    return v
  end
end

local function validate_permissions_field(k, v)
  if not PERMISSIONS_KEYS[k] then error(("unknown permissions preference: %s"):format(tostring(k)), 0) end
  if k == "approval_mode" then
    if is_unset(v) or v == "" then return nil end
    if type(v) ~= "string" or not policy.LEVELS[v] then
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

-- saved: it was read from the file, where the editor may have written groups that only it has.
local function validate_agent_field(k, v, saved)
  if not AGENT_KEYS[k] then error(("unknown agent preference: %s"):format(tostring(k)), 0) end
  if is_unset(v) or v == "" then return nil end
  if v == "auto" or v == "all" then return v end
  local ok, filter = pcall(tools.resolve_groups, v, nil, saved)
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
  if k == "approval_mode" then
    if type(v) ~= "string" or not policy.LEVELS[v] then
      error("invalid workers.approval_mode: expected ask, edits, commands, or full", 0)
    end
    return v
  end
  if type(v) ~= "number" or not (v >= range[1] and v <= range[2]) or v % 1 ~= 0 then
    error(("invalid workers.%s: expected integer between %d and %d"):format(k, range[1], range[2]), 0)
  end
  return v
end

-- For each agent: { default = level, models = { [model] = level } }.
local function validate_efforts_field(agent, v)
  if type(agent) ~= "string" or #agent > 64 or not agent:match("^[%w_-]+$") then error("invalid agent in efforts", 0) end
  if is_unset(v) then return nil end
  local function check(level, what)
    if is_unset(level) or level == "" then return nil end
    if not effort.valid(level) then error(("invalid effort for %s"):format(what), 0) end
    return level
  end
  if type(v) ~= "table" then error(("invalid efforts.%s: expected an object"):format(agent), 0) end
  local out, count = { default = check(v.default, agent) }, 0
  if not is_unset(v.models) and type(v.models) ~= "table" then error(("invalid efforts.%s.models"):format(agent), 0) end
  for model, level in pairs(is_unset(v.models) and {} or v.models) do
    if type(model) ~= "string" or model == "" or #model > 200 or model:find("%c") then error("invalid model in efforts." .. agent, 0) end
    level = check(level, util.oneline(model, 60))
    if level then
      count = count + 1
      if count > 100 then error(("too many models in efforts.%s"):format(agent), 0) end
      out.models = out.models or {}
      out.models[model] = level
    end
  end
  return next(out) and out or nil
end

-- For "provider/model" or "provider/*", see tuning.lua. compact_at is a percentage: tools and instructions
-- alone may take half of a small window.
local function validate_models_field(ref, v)
  if type(ref) ~= "string" or #ref > 264 or not ref:match("^[%w_-]+/.") or ref:find("%c") then error("invalid model in models: use provider/model or provider/*", 0) end
  if is_unset(v) then return nil end
  local name = util.oneline(ref, 60)
  if type(v) ~= "table" then error(("invalid models.%s: expected an object"):format(name), 0) end
  local out = {}
  for k, n in pairs(v) do
    local range = MODEL_KEYS[k]
    if not range then error(("unknown model preference: %s"):format(tostring(k)), 0) end
    if not is_unset(n) then
      if type(n) ~= "number" or not (n >= range[1] and n <= range[2]) or range.whole and n % 1 ~= 0 then
        error(("invalid %s for %s: expected %s between %d and %d"):format(k, name, range.whole and "a whole number" or "a number", range[1], range[2]), 0)
      end
      out[k] = n
    end
  end
  return next(out) and out or nil
end

local function validate_dev_field(k, v)
  if not DEV_KEYS[k] then error(("unknown dev preference: %s"):format(tostring(k)), 0) end
  return check_path_str("dev", k, v)
end

-- The providers the user turned off in Settings: { [name] = true }. Every other provider is on, so the
-- map only carries the disabled ones and an empty map means the preference is gone.
local function validate_providers_field(k, v)
  if not PROVIDERS_KEYS[k] then error(("unknown providers preference: %s"):format(tostring(k)), 0) end
  if is_unset(v) then return nil end
  if type(v) ~= "table" then error("invalid providers.disabled: expected an object of provider names", 0) end
  local out, count = {}, 0
  for name, on in pairs(v) do
    if type(name) ~= "string" or #name > 64 or not name:match("^[%w_-]+$") then
      error("invalid provider name in providers.disabled: use letters, digits, '_' or '-' (max 64 chars)", 0)
    end
    if on ~= true then error(("invalid providers.disabled.%s: expected true"):format(name), 0) end
    count = count + 1
    if count > 100 then error("too many providers in providers.disabled (max 100)", 0) end
    out[name] = true
  end
  return next(out) and out or nil
end

local ALLOWED_SECTIONS = {
  models = { validate = validate_models_field }, -- one key for each model or provider
  efforts = { validate = validate_efforts_field }, -- one key for each agent
  workers = { keys = WORKERS_KEYS, validate = validate_workers_field },
  appearance = { keys = APPEARANCE_KEYS, validate = validate_appearance_field },
  agent = { keys = AGENT_KEYS, validate = validate_agent_field },
  voice = { keys = VOICE_KEYS, validate = validate_voice_field },
  permissions = { keys = PERMISSIONS_KEYS, validate = validate_permissions_field },
  dev = { keys = DEV_KEYS, validate = validate_dev_field },
  providers = { keys = PROVIDERS_KEYS, validate = validate_providers_field },
}

local function read_raw()
  local raw = util.read_file(config.dir() .. "/prefs.json", MAX_BYTES)
  if not raw then return {} end
  local data = core.json_decode(raw)
  return type(data) == "table" and data or {}
end

local function sanitize_section(sec, raw_sec, expand)
  local spec, paths = ALLOWED_SECTIONS[sec], PATH_KEYS[sec]
  local out = {}
  for k, val in pairs(raw_sec) do
    if not spec.keys or spec.keys[k] then
      local ok, clean = pcall(spec.validate, k, val, true)
      if ok and clean ~= nil then
        out[k] = (expand and paths and paths[k]) and M.expand_home(clean) or clean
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
  local text = assert(core.json_encode(next_raw))
  if #text > MAX_BYTES then error("too many preferences to save", 0) end -- load() would ignore the file
  util.write_file(dir .. "/prefs.json", text)
  return sanitize_loaded(next_raw)
end

return M
