-- What the tokens of a worker would cost, for an agent that does not tell its cost. The prices are those that
-- the providers publish in their catalogs of models (context.lua reads them); none is written here.
local catalog = require("teia.catalog")
local config = require("teia.config")

local M = {}

local function tbl(v) return type(v) == "table" and v or {} end

-- The one whose catalog also prices the models of others. It charges what these vendors do, by their host; for
-- open models each host has a price of its own, so they are not here.
local REFERENCE = "openrouter"
local VENDORS = { ["api.openai.com"] = "openai", ["generativelanguage.googleapis.com"] = "google" }
local MAX_PRICE = 0.01 -- dollars for one token: more than that is another unit

local function price(v)
  if type(v) == "string" then
    local dollars = v:match("^%s*%$(%S+)$") -- Synthetic writes its prices with a leading dollar sign
    if dollars then v = dollars end
  end
  v = tonumber(v)
  return v and v >= 0 and v <= MAX_PRICE and v or nil
end

-- Besides the names of OpenRouter, the cached ones come from Synthetic, which writes them as plurals.
local function read(e)
  local input, output = price(e.input), price(e.output)
  return input and output and { input = input, output = output,
    cache_read = price(e.cache_read or e.input_cache_read or e.input_cache_reads),
    cache_write = price(e.cache_write or e.input_cache_write or e.input_cache_writes) } or nil
end

-- OpenCode's catalog writes its prices in dollars for a MILLION tokens, under cost.text: another unit, so each
-- one is divided before the guard of price(), which takes dollars per token. A missing cache price stays nil, and
-- those tokens count as any other input. The multipliers of the catalog are left out: the base price is the one.
local function per_million(v)
  return type(v) == "number" and v == v and v >= 0 and price(v / 1e6) or nil
end

local function text_prices(t)
  local input, output = tbl(t.input), tbl(t.output)
  local i, o = per_million(input.price), per_million(output.price)
  if not i or not o then return nil end
  local cache = tbl(input.cache)
  return { input = i, output = o, cache_read = per_million(cache.read), cache_write = per_million(cache.write) }
end

-- The prices of each model in a decoded catalog, in the format of OpenRouter: dollars per token, as text.
function M.parse(list)
  local out = {}
  for _, m in ipairs(type(list) == "table" and list or {}) do
    local p = type(m) == "table" and type(m.id) == "string" and type(m.pricing) == "table" and m.pricing
    local text = type(m) == "table" and type(m.id) == "string" and type(m.cost) == "table" and type(m.cost.text) == "table"
      and m.cost.text
    if p then
      out[m.id] = read({ input = p.prompt, output = p.completion,
        input_cache_read = p.input_cache_read or p.input_cache_reads,
        input_cache_write = p.input_cache_write or p.input_cache_writes })
    elseif text then
      out[m.id] = text_prices(text)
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
    if p.name == name then
      local host = type(p.base_url) == "string" and p.base_url:lower():match("^https://([^/:]+)")
      local vendor = host and VENDORS[host]
      if vendor then return published(REFERENCE, vendor .. "/" .. model) end
      -- A direct API that publishes no prices names the reference entry of each model of its own.
      local ref_id = type(p.price_refs) == "table" and p.price_refs[model]
      return type(ref_id) == "string" and published(REFERENCE, ref_id) or nil
    end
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
