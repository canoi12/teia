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
  if type(e) ~= "table" then return nil end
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

-- Requesty's pricing is a list of tiers, the cheapest prompt threshold first, with floats in dollars for one
-- token; cached_price is what a cached read costs and caching_price what writing it costs. The base tier is used.
local function requesty_prices(tiers)
  local t = tbl(tiers[1])
  local i, o = price(t.input_price), price(t.output_price)
  if not i or not o then return nil end
  return { input = i, output = o, cache_read = price(t.cached_price), cache_write = price(t.caching_price) }
end

-- Chutes and NanoGPT write their prices as numbers for a MILLION tokens under pricing.prompt/completion; a number
-- there is the discriminator, since OpenRouter and Synthetic write text in dollars for one token. NanoGPT names
-- its cached prices for a thousand tokens (cacheReadInputPer1kTokens), Chutes' input_cache_read is for a million.
local function million_prices(p)
  local i, o = per_million(p.prompt), per_million(p.completion)
  if not i or not o then return nil end
  local function per_thousand(v)
    return type(v) == "number" and v == v and v >= 0 and price(v / 1e3) or nil
  end
  return { input = i, output = o,
    cache_read = per_million(p.input_cache_read) or per_thousand(p.cacheReadInputPer1kTokens),
    cache_write = per_million(p.input_cache_write) or per_thousand(p.cacheWriteInputPer1kTokens) }
end

-- DeepInfra puts the prices in metadata, in dollars for a million tokens, under input_tokens/output_tokens.
local function metadata_prices(meta)
  local i, o = per_million(meta.input_tokens), per_million(meta.output_tokens)
  if not i or not o then return nil end
  return { input = i, output = o, cache_read = per_million(meta.cache_read_tokens), cache_write = nil }
end

-- The prices of each model in a decoded catalog, in the format of OpenRouter: dollars per token.
function M.parse(list)
  local out = {}
  for _, m in ipairs(type(list) == "table" and list or {}) do
    if type(m) == "table" and type(m.id) == "string" then
      local p = type(m.pricing) == "table" and m.pricing
      local text = type(m.cost) == "table" and type(m.cost.text) == "table" and m.cost.text
      local meta = type(m.metadata) == "table" and type(m.metadata.pricing) == "table" and m.metadata.pricing
      if p then
        if type(p[1]) == "table" then out[m.id] = requesty_prices(p)
        elseif type(p.prompt) == "number" or type(p.completion) == "number" then out[m.id] = million_prices(p)
        else
          -- OpenRouter and Synthetic use prompt/completion, Vercel input/output; all text in dollars for one token.
          out[m.id] = read({ input = p.prompt or p.input, output = p.completion or p.output,
            input_cache_read = p.input_cache_read or p.input_cache_reads,
            input_cache_write = p.input_cache_write or p.input_cache_writes })
        end
      elseif text then
        out[m.id] = text_prices(text)
      elseif meta then
        out[m.id] = metadata_prices(meta)
      end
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
