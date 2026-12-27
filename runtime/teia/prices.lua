-- What the tokens of a worker would cost, for an agent that does not tell its cost. The prices are those that
-- the providers publish in their catalogs of models (context.lua reads them); none is written here.
local catalog = require("teia.catalog")
local config = require("teia.config")

local M = {}

-- The one whose catalog also prices the models of others. It charges what these vendors do, by their host; for
-- open models each host has a price of its own, so they are not here.
local REFERENCE = "openrouter"
local VENDORS = { ["api.openai.com"] = "openai", ["generativelanguage.googleapis.com"] = "google" }
local MAX_PRICE = 0.01 -- dollars for one token: more than that is another unit

local function price(v)
  v = tonumber(v)
  return v and v >= 0 and v <= MAX_PRICE and v or nil
end

local function read(e)
  local input, output = price(e.input), price(e.output)
  return input and output and { input = input, output = output, cache_read = price(e.cache_read), cache_write = price(e.cache_write) } or nil
end

-- The prices of each model in a decoded catalog, in the format of OpenRouter: dollars per token, as text.
function M.parse(list)
  local out = {}
  for _, m in ipairs(type(list) == "table" and list or {}) do
    local p = type(m) == "table" and type(m.id) == "string" and type(m.pricing) == "table" and m.pricing
    if p then
      out[m.id] = read({ input = p.prompt, output = p.completion, cache_read = p.input_cache_read, cache_write = p.input_cache_write })
    end
  end
  return next(out) and out or nil
end

function M.remember(provider, prices) catalog.remember("prices", "provider-" .. provider, prices) end

local function published(provider, model) return catalog.remembered("prices", "provider-" .. provider, read)[model] end

-- The price of "provider/model", or nil.
function M.of(ref)
  local name, model = tostring(ref or ""):match("^([^/]+)/(.+)$")
  if not name then return nil end
  local own = published(name, model)
  if own then return own end
  for _, p in ipairs(config.providers()) do
    local host = p.name == name and type(p.base_url) == "string" and p.base_url:lower():match("^https://([^/:]+)")
    local vendor = host and VENDORS[host]
    if vendor then return published(REFERENCE, vendor .. "/" .. model) end
  end
end

-- Dollars for usage = { input, output, cache_hit?, cache_write? }, where input has the cached part too. Cached
-- tokens with no price of their own, or that the agent does not tell, count as any other input.
function M.estimate(ref, usage)
  local p = usage and usage.input and usage.output and M.of(ref)
  if not p then return nil end
  local cached = math.min(usage.cache_hit or 0, usage.input)
  local wrote = math.min(usage.cache_write or 0, usage.input - cached)
  return (usage.input - cached - wrote) * p.input + cached * (p.cache_read or p.input)
    + wrote * (p.cache_write or p.input) + usage.output * p.output
end

-- Reads the catalog of reference again if it is old. It is public: without a key for that provider none is sent.
-- Must run in a coroutine. Turning the provider off in the configuration (enabled = false) turns this off too.
function M.refresh()
  local ok, p = pcall(config.provider, REFERENCE, true)
  if ok then require("teia.context").refresh(p) end
end

return M
