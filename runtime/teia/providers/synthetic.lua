local core = require("teia.core")
local util = require("teia.util")

-- Quotas are not part of the OpenAI-compatible API: they live under /v2 on the same host, not /openai/v1.
local QUOTAS_URL = "https://api.synthetic.new/v2/quotas"

local function parse_usage(body)
  local root = core.json_decode(body or "")
  local sub = type(root) == "table" and root.subscription
  if type(sub) ~= "table" then return nil, "unrecognized synthetic usage response" end
  local requests = tonumber(sub.requests)
  local limit = tonumber(sub.limit)
  if not requests and not limit then return nil, "unrecognized synthetic usage response" end
  local windows, metrics = {}, {}
  if limit and limit > 0 and requests then
    local renews = sub.renewsAt
    windows[#windows + 1] = {
      label = "Subscription",
      used_pct = math.min(100, math.max(0, (requests / limit) * 100)),
      resets_at = (type(renews) == "string" or type(renews) == "number") and renews or nil,
    }
  end
  if requests then metrics[#metrics + 1] = { label = "Requests", value = tostring(requests) } end
  if limit then metrics[#metrics + 1] = { label = "Limit", value = tostring(limit) } end
  return { label = "Synthetic", windows = windows, metrics = metrics }
end

local function usage(provider, opts)
  if type(provider) ~= "table" or type(provider.api_key) ~= "string" or provider.api_key == "" then
    return nil, "missing Synthetic API key"
  end
  local status, body, err = util.http_get(QUOTAS_URL, {
    "Authorization: Bearer " .. provider.api_key,
    "Accept: application/json",
  }, { idle_s = 10, turn = opts and opts.turn })
  if not status then return nil, err end
  if status ~= 200 then return nil, ("HTTP %d"):format(status) end
  return parse_usage(body)
end

return {
  base_url = "https://api.synthetic.new/openai/v1",
  api_key_env = "SYNTHETIC_API_KEY",
  description = "Synthetic",
  models_url = "https://api.synthetic.new/openai/v1/models", -- public: listed without a key too
  context_url = "https://api.synthetic.new/openai/v1/models", -- also prices the models, in its own format (prices.lua)
  parse_usage = parse_usage,
  usage = usage,
}
