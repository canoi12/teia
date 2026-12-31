-- Modular configuration, in ~/.config/teia (or $TEIA_CONFIG_DIR; falls back to ~/.config/mico / $MICO_CONFIG_DIR):
--   config.lua            general: { model = "provider/model", max_parallel = 4 }
--   secrets.env           optional NAME=value API keys (fallback; never passed to child processes)
--   providers/<name>.lua  one provider per file
--   agents/<name>.lua     one agent per file
-- Each file returns a table. Named after a built-in, it only overrides the fields
-- given; with `base = "other"`, it starts from another item and creates a new one.
local core = require("teia.core")
local util = require("teia.util")
local M = {}

local function env(name)
  local v = os.getenv(name)
  return v ~= "" and v or nil
end

function M.dir()
  local explicit = env("TEIA_CONFIG_DIR") or env("MICO_CONFIG_DIR")
  if explicit then return explicit end
  local base = env("XDG_CONFIG_HOME") or (util.home() or "") .. "/.config"
  local teia_dir = base .. "/teia"
  if core.stat(teia_dir) then return teia_dir end
  local mico_dir = base .. "/mico"
  if core.stat(mico_dir) then return mico_dir end
  return teia_dir
end

-- Reads secrets.env in Lua only, never modifying the process environment, so child workers
-- cannot inherit these keys. Real environment variables always take precedence.
local secrets_cache
local function secrets()
  local dir = M.dir()
  if secrets_cache and secrets_cache.dir == dir then return secrets_cache.map end
  local map = {}
  local raw = util.read_file(dir .. "/secrets.env", 64 * 1024)
  if raw then
    for line in (raw .. "\n"):gmatch("([^\n]*)\n") do
      line = line:gsub("\r$", ""):gsub("^%s+", "")
      if line ~= "" and line:sub(1, 1) ~= "#" then
        line = line:gsub("^export%s+", "")
        local k, v = line:match("^([A-Za-z_][A-Za-z0-9_]*)%s*=%s*(.-)%s*$")
        if k then
          local q = v:sub(1, 1)
          if #v >= 2 and (q == '"' or q == "'") and v:sub(-1) == q then
            v = v:sub(2, -2)
          end
          if v ~= "" then map[k] = v end
        end
      end
    end
  end
  secrets_cache = { dir = dir, map = map }
  return map
end

local function secret(name) return env(name) or secrets()[name] end
-- Exported for the modules that start a CLI of their own: agents/claude.lua reads ANTHROPIC_API_KEY this way.
M.secret = secret

-- The context window the user declares, in tokens.
local function check_context(v, what)
  if v ~= nil and not (type(v) == "number" and v >= 1024 and v <= 2 ^ 31 and v == math.floor(v)) then
    error(what .. " must be a whole number of tokens, at least 1024", 0)
  end
  return v
end

-- `context` of a provider: one window for all its models, or a table with one for each.
local function check_contexts(v, what)
  if type(v) ~= "table" then return check_context(v, what) end
  for model, n in pairs(v) do
    if type(model) ~= "string" then error(what .. " must be a number, or a table of [model] = number", 0) end
    check_context(n, ("%s[%q]"):format(what, model))
  end
end

local function load_table(path)
  local chunk, err = loadfile(path)
  if not chunk then error("invalid configuration: " .. err, 0) end
  local ok, t = pcall(chunk)
  if not ok then error("invalid configuration: " .. tostring(t), 0) end
  if type(t) ~= "table" then error("invalid configuration: " .. path .. " must return a table", 0) end
  return t
end

local GENERAL = { model = "string", max_parallel = "number", voice = "table", mcp = "table" }
local general
function M.general()
  if general then return general end
  local path = M.dir() .. "/config.lua"
  local t = core.stat(path) and load_table(path) or {}
  for k, v in pairs(t) do
    if not GENERAL[k] then
      error(("%s: unknown field: %s (providers and agents belong in providers/*.lua and agents/*.lua)"):format(path, tostring(k)), 0)
    end
    if type(v) ~= GENERAL[k] then error(("%s: %s must be a %s"):format(path, k, GENERAL[k]), 0) end
  end
  general = t
  return t
end

-- Names of the built-in providers or agents: the files of that directory of the runtime tree.
local function builtin_names(kind)
  local names = {}
  for _, e in ipairs(assert(core.scandir(core.runtime .. "/teia/" .. kind))) do
    local name = e.type ~= "dir" and e.name:match("^([%w_-]+)%.lua$")
    if name then names[#names + 1] = name end
  end
  table.sort(names)
  return names
end

-- Merges built-ins and user files of one kind ("providers" or "agents").
local function collect(kind)
  local builtin, user, out = {}, {}, {}
  for _, name in ipairs(builtin_names(kind)) do builtin[name] = require("teia." .. kind .. "." .. name) end
  local dir = M.dir() .. "/" .. kind
  for _, e in ipairs(core.scandir(dir) or {}) do
    local name = e.name:match("^([%w_-]+)%.lua$")
    if name then user[name] = load_table(dir .. "/" .. name .. ".lua") end
  end
  local function resolve(name, seen)
    if out[name] then return out[name] end
    if seen[name] then error(("%s/%s.lua: circular base"):format(dir, name), 0) end
    seen[name] = true
    local t = {}
    local own = user[name]
    local parent = builtin[name]
    if own and own.base then
      if not (builtin[own.base] or user[own.base]) then
        error(("%s/%s.lua: unknown base: %s"):format(dir, name, tostring(own.base)), 0)
      end
      parent = own.base == name and builtin[name] or resolve(own.base, seen)
    end
    for _, src in ipairs({ parent or {}, own or {} }) do
      for k, v in pairs(src) do if k ~= "base" then t[k] = v end end
    end
    if parent and own and own.base and own.base ~= name and own.enabled == nil then t.enabled = nil end
    t.name = name
    out[name] = t
    return t
  end
  for name in pairs(builtin) do resolve(name, {}) end
  for name in pairs(user) do resolve(name, {}) end
  for name, t in pairs(out) do if t.enabled == false then out[name] = nil end end
  return out
end

local cache = {}
local function all(kind)
  cache[kind] = cache[kind] or collect(kind)
  return cache[kind]
end

-- The providers turned off in Settings. Read lazily: prefs.lua requires this file.
local function turned_off()
  local ok, prefs = pcall(require, "teia.prefs")
  if not ok then return {} end
  local known, section = pcall(prefs.get, "providers")
  local disabled = known and type(section) == "table" and section.disabled
  return type(disabled) == "table" and disabled or {}
end

-- The providers every other module sees: those of `all("providers")` minus the ones turned off in Settings.
local live_providers
local function providers_all()
  if not live_providers then
    local out, off = {}, turned_off()
    for name, p in pairs(all("providers")) do if not off[name] then out[name] = p end end
    live_providers = out
  end
  return live_providers
end

local function sorted_names(t)
  local names = {}
  for name in pairs(t) do names[#names + 1] = name end
  table.sort(names)
  return names
end

function M.builtin_agents()
  local out = {}
  for _, name in ipairs(builtin_names("agents")) do out[name] = true end
  return out
end

function M.agents() return all("agents") end

function M.reload_agents()
  cache.agents = nil
  return M.agents()
end

-- Sorted list for display: { name, base_url, model, description, key_env, ready, price_refs }.
-- include_disabled: also the providers turned off in Settings, each marked disabled = true (Settings itself,
-- which must be able to turn them back on). Providers with enabled = false in their file are in neither.
function M.providers(include_disabled)
  local out, ps = {}, include_disabled and all("providers") or providers_all()
  local off = include_disabled and turned_off() or nil
  for _, name in ipairs(sorted_names(ps)) do
    local p = ps[name]
    out[#out + 1] = { name = name, base_url = p.base_url, model = p.model, description = p.description, efforts = p.efforts,
      context = type(p.context) == "number" and p.context or nil, temperature = type(p.extra) == "table" and p.extra.temperature or nil,
      price_refs = type(p.price_refs) == "table" and p.price_refs or nil,
      key_env = p.api_key_env, ready = not p.api_key_env or secret(p.api_key_env) ~= nil,
      disabled = off and off[name] and true or nil }
  end
  return out
end

function M.reload_providers()
  cache.providers, live_providers = nil, nil
  return M.providers()
end

-- Provider ready to use, without requiring a model. listing: only to list its models, which may
-- not need a key.
function M.provider(name, listing)
  local p = providers_all()[name]
  if not p then
    error(("unknown provider: %s (available: %s)"):format(tostring(name), table.concat(sorted_names(providers_all()), ", ")), 0)
  end
  if type(p.base_url) ~= "string" then error("provider " .. name .. " needs base_url", 0) end
  local out = {}
  for k, v in pairs(p) do out[k] = v end
  check_contexts(p.context, "provider " .. name .. ": context")
  if p.context_url ~= nil and not (type(p.context_url) == "string" and p.context_url:lower():match("^https?://[^/?#]")) then
    error("provider " .. name .. ": context_url must be an http(s) URL", 0)
  end
  if p.api_key_env then
    out.api_key = secret(p.api_key_env)
    if not out.api_key and not (listing and p.models_url) then error(("provider %s needs the environment variable %s"):format(name, p.api_key_env), 0) end
  end
  out.base_url = p.base_url:gsub("/+$", "")
  return out
end

-- "provider/model" (the model may contain /), or just "provider" if it has a default model.
-- Without ref: TEIA_MODEL (or MICO_MODEL), then `model` from config.lua.
function M.model(ref)
  local base = env("TEIA_BASE_URL") or env("MICO_BASE_URL")
  if not ref and base then -- shortcut that needs no files
    local model = env("TEIA_MODEL") or env("MICO_MODEL") or error("TEIA_BASE_URL also requires TEIA_MODEL", 0)
    local window = env("TEIA_CONTEXT")
    window = window and check_context(tonumber(window) or window, "TEIA_CONTEXT")
    return { name = "env", base_url = (base:gsub("/+$", "")), model = model, context = window,
      api_key = secret("TEIA_API_KEY") or secret("MICO_API_KEY"), ref = "env/" .. model }
  end
  ref = ref or env("TEIA_MODEL") or env("MICO_MODEL") or M.general().model
  if not ref then
    error("choose a model in " .. M.dir() .. '/config.lua:\n\n  return { model = "ollama/qwen3:8b" }\n\n'
      .. "or use -m provider/model. See `teia providers` and `teia models <provider>`.", 0)
  end
  local name, model = ref:match("^([^/]+)/(.+)$")
  local p = M.provider(name or ref)
  p.model = model or p.model
  if not p.model then error(("missing model: use %s/<model> (see `teia models %s`)"):format(ref, ref), 0) end
  if type(p.context) == "table" then p.context = p.context[p.model] end
  p.ref = p.name .. "/" .. p.model
  return p
end

return M
