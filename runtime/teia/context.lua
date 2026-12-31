-- The model's context window in tokens: the one number that sizes what the agent sends.
-- From the provider file, asked from a server on this machine or network, or read from the catalog the
-- provider file names in context_url. The user may tell teia to use less (tuning.lua).
local catalog = require("teia.catalog")
local core = require("teia.core")
local effort = require("teia.effort")
local future = require("teia.future")
local prices = require("teia.prices")
local tuning = require("teia.tuning")
local util = require("teia.util")

local M = { timeout_ms = 2000, ttl_ms = 300000, retry_ms = 15000,
  catalog_timeout_ms = 5000, catalog_ttl_ms = 3600000, catalog_retry_ms = 60000 }
local STEP_MS, MAX_BODY = 50, 8 * 1024 * 1024
local MIN_TOKENS, MAX_TOKENS = 256, 2 ^ 27
local BYTES, MIN_OUTPUT, MAX_OUTPUT = 3, 2000, 24000
local cache, catalogs = {}, {}

-- Bytes one tool result may take: a tenth of the window.
function M.budget(window)
  if not window then return MAX_OUTPUT end
  return math.max(MIN_OUTPUT, math.min(MAX_OUTPUT, math.floor(window * BYTES / 10)))
end

local function ipv4(host)
  local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return end
  local out = {}
  for i, part in ipairs({ a, b, c, d }) do
    -- curl reads a leading zero as octal: 010.0.0.1 is not in 10/8.
    if #part > 1 and part:sub(1, 1) == "0" or tonumber(part) > 255 then return end
    out[i] = tonumber(part)
  end
  return out
end

-- Whether the URL is this machine or the local network: no other host is probed.
function M.is_local(url)
  local authority = type(url) == "string" and url:lower():match("^https?://([^/?#]+)")
  if not authority or authority:find("[@\\%%%s]") then return false end
  if authority == "[::1]" or authority:match("^%[::1%]:%d+$") then return true end
  local host = authority:match("^([^:]+)$") or authority:match("^([^:]+):%d*$")
  if not host then return false end
  if host == "localhost" or host:match("^[%w%-%.]+%.local$") then return true end
  local ip = ipv4(host)
  if not ip then return false end
  return ip[1] == 127 or ip[1] == 10 or ip[1] == 192 and ip[2] == 168
    or ip[1] == 172 and ip[2] >= 16 and ip[2] <= 31
end

local function tokens(v)
  return type(v) == "number" and v >= MIN_TOKENS and v <= MAX_TOKENS and v == math.floor(v) and v or nil
end

local function tbl(v) return type(v) == "table" and v or {} end

-- Ollama implies ":latest" when a name has no tag.
local function tagged(name)
  if type(name) ~= "string" then return end
  return name:match("[^/]*$"):find(":", 1, true) and name or name .. ":latest"
end

local function smallest(instances, id)
  local min
  for _, i in ipairs(tbl(instances)) do
    local n = tokens(tbl(tbl(i).config).context_length)
    if n and (not id or i.id == id) and (not min or n < min) then min = n end
  end
  return min
end

-- Ollama lists what is loaded: a list without the model says it has no window yet. It will often
-- load with a small one, unlike the models behind a proxy, which are just as unknown.
-- Only what the server loaded: never max_context_length or n_ctx_train, what the model could do.
local PROBES = {
  { "/api/ps", function(data, model) -- Ollama
    for _, m in ipairs(tbl(data.models)) do
      m = tbl(m)
      if tagged(m.name) == tagged(model) or tagged(m.model) == tagged(model) then return tokens(m.context_length) end
    end
    return nil, type(data.models) == "table" and "unloaded" or nil
  end },
  { "/props", function(data) -- llama.cpp
    return tokens(tbl(data.default_generation_settings).n_ctx)
  end },
  { "/api/v1/models", function(data, model) -- LM Studio
    local entries = tbl(data.models or data.data)
    for _, m in ipairs(entries) do
      local n = smallest(tbl(m).loaded_instances, model)
      if n then return n end
    end
    for _, m in ipairs(entries) do
      m = tbl(m)
      if m.key == model or m.id == model then return smallest(m.loaded_instances) end
    end
  end },
  { "/api/v0/models", function(data, model) -- older LM Studio
    for _, m in ipairs(tbl(data.data)) do
      if tbl(m).id == model then return tokens(m.loaded_context_length) end
    end
  end },
}

-- The body of a 200 answer before the deadline, or nil.
local function get(url, headers, deadline, turn)
  local left = deadline - core.hrtime()
  if left <= 0 or turn and turn.cancelled then return end
  local done, out, size = future.new(), {}, 0
  local req = core.http({
    url = url, headers = headers, connect_ms = math.ceil(left), idle_s = math.ceil(left / 1000),
    on_data = function(s)
      size = size + #s
      if size <= MAX_BODY then out[#out + 1] = s end
    end,
    on_done = function(status, err) done:resolve(not err and status == 200) end,
  })
  local function stop() if not done.done then req:cancel(); done:resolve(false) end end
  local off = turn and turn:on_cancel(stop)
  -- core.timer has no handle: short steps keep an answered probe from leaving a long timer.
  local function watch()
    core.timer(STEP_MS, function()
      if done.done then return end
      if core.hrtime() >= deadline then return stop() end
      watch()
    end)
  end
  watch()
  done:wait_done()
  if off then off() end
  return done.value and table.concat(out) or nil
end

function M.origin(url) return url:lower():match("^https?://[^/?#]+") end

local function headers_of(provider)
  local headers = {}
  if provider.api_key then headers[1] = "Authorization: Bearer " .. provider.api_key end
  for k, v in pairs(provider.headers or {}) do headers[#headers + 1] = k .. ": " .. v end
  return headers
end

-- What the catalog says about each model. OpenRouter also tells what its main upstream takes, which may be less.
-- OpenCode's catalog (models.dev) gives it as limit.context, DeepInfra as metadata.context_length,
-- Anthropic's native one as max_input_tokens (null when it does not say).
local function parse_catalog(data)
  local out = {}
  for _, m in ipairs(tbl(data)) do
    m = tbl(m)
    local n, top = tokens(m.context_length) or tokens(m.context_window) or tokens(tbl(m.limit).context)
      or tokens(tbl(m.metadata).context_length) or tokens(m.max_input_tokens), tokens(tbl(m.top_provider).context_length)
    if type(m.id) == "string" then out[m.id] = n and top and math.min(n, top) or n end
  end
  return next(out) and out or nil
end

-- The effort levels of one model of a catalog, or nil when it says nothing. Each catalog has a shape of its own.
local function model_efforts(m)
  local syn = tbl(m.reasoning_parameters)
  if type(syn.efforts) == "table" then
    local default = syn.default_effort or syn.default
    return { levels = effort.levels(syn.efforts), default = effort.valid(default) and default or nil }
  end
  local ds = tbl(m.effort)
  if type(ds.supported_levels) == "table" then
    -- "none" turns thinking off: it is not listed, but reasoning_effort takes it. levels() drops a repeated one.
    local list = { "none" }
    for _, l in ipairs(ds.supported_levels) do list[#list + 1] = l end
    return { levels = effort.levels(list), default = effort.valid(ds.default_level) and ds.default_level or nil }
  end
  local oc = tbl(tbl(m.capabilities).reasoning)
  if type(oc.effort) == "table" then
    -- The default comes as { type = "effort", value = "high" }; a plain string is taken too.
    local d = oc.default
    if type(d) == "table" then d = type(d.value) == "string" and d.value or nil end
    return { levels = effort.levels(oc.effort), default = effort.valid(d) and d or nil }
  end
  -- One that says it has no reasoning: the page offers no level. A reasoning model with no list keeps the provider's.
  if oc.supported == false then return { levels = core.json_array() } end
  -- Vercel AI Gateway lists its options: a toggle, or the levels reasoning takes.
  if type(m.reasoning_options) == "table" then
    for _, opt in ipairs(m.reasoning_options) do
      local levels = type(opt) == "table" and opt.type == "effort" and effort.levels(opt.values)
      if levels and #levels > 0 then return { levels = levels } end
    end
  end
  -- OpenRouter names reasoning in supported_parameters; Requesty lists reasoning.supported_efforts without it,
  -- and NanoGPT writes that same list as reasoning_efforts at the top, with reasoning.default_effort.
  local r = tbl(m.reasoning)
  local listed = r.supported_efforts
  if type(m.reasoning_efforts) == "table" and #m.reasoning_efforts > 0 then listed = m.reasoning_efforts end
  local levels = effort.levels(listed)
  if #levels > 0 then return { levels = levels, default = effort.valid(r.default_effort) and r.default_effort or nil } end
  if type(m.supported_parameters) ~= "table" then return nil end
  local takes = false
  for _, name in ipairs(m.supported_parameters) do takes = takes or name == "reasoning" or name == "reasoning_effort" end
  -- Without a list, any effort becomes a budget of tokens.
  if takes then levels = effort.levels({ "low", "medium", "high" }) end
  return { levels = takes and levels or core.json_array(), default = takes and effort.valid(r.default_effort) and r.default_effort or nil }
end

-- The reasoning effort of each model, in the catalogs that tell it: OpenRouter, Synthetic, DeepSeek, OpenCode
-- Go (capabilities.reasoning), Requesty, NanoGPT and Vercel (reasoning_options).
local function parse_efforts(data)
  local out = {}
  for _, m in ipairs(tbl(data)) do
    m = tbl(m)
    if type(m.id) == "string" then out[m.id] = model_efforts(m) end
  end
  return next(out) and out or nil
end

-- Resolves the model's window from a parsed catalog, falling back to an optional provider hook.
local function catalog_window(provider, models)
  if type(models) ~= "table" then return nil end
  local n = models[provider.model]
  if n ~= nil then return n end
  if type(provider.context_lookup) == "function" then
    local ok, found = pcall(provider.context_lookup, provider.model, models)
    if ok then return tokens(found) end
  end
  return nil
end

local function disk_key(url)
  return "url-" .. core.sha256(url):sub(1, 16)
end

local function load_disk(url)
  local key = disk_key(url)
  local mt = catalog.mtime("contexts", key)
  if not mt then return nil end
  local age = core.now() - mt
  if age >= M.catalog_ttl_ms then return nil end
  local models = catalog.remembered("contexts", key, tokens)
  if not next(models) then return nil end
  local entry = { ok = true, models = models, at = core.hrtime() - math.max(0, age) }
  catalogs[url] = entry
  return entry
end

-- One request serves all the models. A failure keeps what was known.
local function from_catalog(provider, turn)
  local url = provider.context_url
  local entry = catalogs[url] or load_disk(url)
  if not entry or core.hrtime() - entry.at >= (entry.ok and M.catalog_ttl_ms or M.catalog_retry_ms) then
    -- The key and headers never go to another host.
    local headers = M.origin(url) == M.origin(provider.base_url) and headers_of(provider) or {}
    local ok, list = pcall(function()
      local body = get(url, headers, core.hrtime() + M.catalog_timeout_ms, turn)
      local root = body and core.json_decode(body)
      local list_data = tbl(tbl(root).data)
      local efforts = parse_efforts(list_data)
      if efforts and provider.name then effort.remember("provider-" .. provider.name, efforts) end
      local priced = provider.name and prices.parse(list_data)
      if priced then prices.remember(provider.name, priced) end
      return parse_catalog(list_data)
    end)
    list = ok and list or nil
    if list then catalog.remember("contexts", disk_key(url), list) end
    if not (turn and turn.cancelled and not list) then
      entry = { ok = list ~= nil, models = list or entry and entry.models or {}, at = core.hrtime() }
      catalogs[url] = entry
    end
  end
  return entry and catalog_window(provider, entry.models) or nil
end

-- Reads the catalog, if the provider has one and it is old.
function M.refresh(provider, turn)
  if provider.context_url then from_catalog(provider, turn) end
end

local function probe(provider, root, turn)
  local headers = headers_of(provider)
  local deadline, why = core.hrtime() + M.timeout_ms, nil
  for _, p in ipairs(PROBES) do
    local body = get(root .. p[1], headers, deadline, turn)
    local data = body and core.json_decode(body)
    if type(data) == "table" then
      local n, note = p[2](data, provider.model)
      if n then return n end
      why = why or note
    end
  end
  return nil, why
end

-- All the probed URLs are on the origin of base_url.
local function root_of(provider)
  return type(provider.base_url) == "string" and (provider.base_url:gsub("/+$", ""):gsub("/v1$", "")) or nil
end

local function key_of(root, provider) return root .. "\n" .. tostring(provider.model) end

-- What is already known of the model, without asking. An old answer still serves until the next one.
function M.known(provider)
  if provider.context then return provider.context end
  if provider.context_url then
    local entry = catalogs[provider.context_url] or load_disk(provider.context_url)
    return entry and catalog_window(provider, entry.models) or nil
  end
  local root = root_of(provider)
  local entry = root and cache[key_of(root, provider)]
  return entry and entry.value or nil
end

-- A limit never makes the window larger; with an unknown one it is all there is to go by.
local function limited(provider, n)
  local limit = tuning.of(provider).context
  return limit and math.min(limit, n or limit) or n
end

-- What teia uses of what is already known.
function M.cached(provider) return limited(provider, M.known(provider)) end

local function ask(provider, turn, answered)
  if provider.context then return provider.context end
  if provider.context_url then return from_catalog(provider, turn) end
  local root = root_of(provider)
  if not root or not M.is_local(root) then return nil end
  local key = key_of(root, provider)
  local entry = cache[key]
  if entry and core.hrtime() - entry.at < (entry.value and M.ttl_ms or M.retry_ms)
    and not (answered and entry.why == "unloaded" and not entry.answered) then
    return entry.value, entry.why
  end
  local ok, n, why = pcall(probe, provider, root, turn)
  if not ok then
    io.stderr:write("teia: context probe failed: ", util.printable(tostring(n)), "\n")
    n, why = nil, nil
  end
  if turn and turn.cancelled and not n then return nil end -- a cancelled probe says nothing about the server
  cache[key] = { value = n, why = why, answered = answered, at = core.hrtime() }
  return n, why
end

-- The tokens teia uses, or nil and "unloaded" if the server has not loaded the model. Must run in a coroutine;
-- never raises. answered: the model has just replied, so an earlier "unloaded" is out of date.
function M.window(provider, turn, answered)
  local n, why = ask(provider, turn, answered)
  return limited(provider, n), why
end

function M.forget()
  cache, catalogs = {}, {}
  catalog.forget("contexts")
end

return M
