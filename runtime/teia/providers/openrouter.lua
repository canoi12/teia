local core = require("teia.core")
local util = require("teia.util")

local function parse_usage(body)
  local root = core.json_decode(body or "")
  local d = type(root) == "table" and root.data
  if type(d) ~= "table" then return nil, "unrecognized openrouter usage response" end
  local used = tonumber(d.usage)
  local limit = tonumber(d.limit)
  local remaining = tonumber(d.limit_remaining)
  if not used and not limit and not remaining and d.is_free_tier == nil then
    return nil, "unrecognized openrouter usage response"
  end
  local windows, metrics = {}, {}
  if limit and limit > 0 and used then
    windows[#windows + 1] = {
      label = "Credit limit",
      used_pct = math.min(100, math.max(0, (used / limit) * 100)),
    }
  end
  if remaining then metrics[#metrics + 1] = { label = "Remaining", value = ("$%.4f"):format(remaining) } end
  if used then metrics[#metrics + 1] = { label = "Used", value = ("$%.4f"):format(used) } end
  if d.is_free_tier == true then metrics[#metrics + 1] = { label = "Tier", value = "free" } end
  return { label = "OpenRouter", windows = windows, metrics = metrics }
end

local function usage(provider, opts)
  if type(provider) ~= "table" or type(provider.api_key) ~= "string" or provider.api_key == "" then
    return nil, "missing OpenRouter API key"
  end
  local base = (provider.base_url or "https://openrouter.ai/api/v1"):gsub("/+$", "")
  local status, body, err = util.http_get(base .. "/auth/key", {
    "Authorization: Bearer " .. provider.api_key,
    "Accept: application/json",
  }, { idle_s = 10, turn = opts and opts.turn })
  if not status then return nil, err end
  if status ~= 200 then return nil, ("HTTP %d"):format(status) end
  return parse_usage(body)
end

return {
  base_url = "https://openrouter.ai/api/v1",
  api_key_env = "OPENROUTER_API_KEY",
  description = "OpenRouter",
  prompt_cache = "anthropic_models",
  models_url = "https://openrouter.ai/api/v1/models", -- public: listed without a key too
  context_url = "https://openrouter.ai/api/v1/models", -- also the prices (prices.lua)
  parse_usage = parse_usage,
  usage = usage,
}
