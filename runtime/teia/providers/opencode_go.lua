local core = require("teia.core")
local util = require("teia.util")

-- Quotas are not part of the OpenAI-compatible API: they live beside it, under /v1/usage, not /openai/v1.
local USAGE_URL = "https://opencode.ai/inference/go/v1/usage"

-- The windows of the plan, in the order the page shows them.
local WINDOWS = { { "rolling", "5h" }, { "weekly", "7d" }, { "monthly", "Monthly" } }

local function parse_usage(body)
  local root = core.json_decode(body or "")
  local u = type(root) == "table" and root.usage
  if type(u) ~= "table" then return nil, "unrecognized opencode go usage response" end
  local windows = {}
  for _, w in ipairs(WINDOWS) do
    local e = u[w[1]]
    local pct = type(e) == "table" and tonumber(e.percent)
    if pct then
      local resets = e.resetsAt
      windows[#windows + 1] = {
        label = w[2],
        used_pct = math.min(100, math.max(0, pct)),
        resets_at = (type(resets) == "string" or type(resets) == "number") and resets or nil,
      }
    end
  end
  if #windows == 0 then return nil, "unrecognized opencode go usage response" end
  return { label = "OpenCode Go", windows = windows, metrics = {} }
end

local function usage(provider, opts)
  if type(provider) ~= "table" or type(provider.api_key) ~= "string" or provider.api_key == "" then
    return nil, "missing OpenCode Go API key"
  end
  local status, body, err = util.http_get(USAGE_URL, {
    "Authorization: Bearer " .. provider.api_key,
    "Accept: application/json",
  }, { idle_s = 10, turn = opts and opts.turn })
  if not status then return nil, err end
  if status ~= 200 then return nil, ("HTTP %d"):format(status) end
  return parse_usage(body)
end

return {
  base_url = "https://opencode.ai/inference/go/openai/v1",
  api_key_env = "OPENCODE_API_KEY",
  description = "OpenCode Go",
  -- Their gateway refuses a generic SDK user agent, and takes a stable id per conversation: no x-opencode-session
  -- header on chat/completions is a 400 MissingSessionID.
  headers = { ["User-Agent"] = "teia/" .. core.version },
  session_header = "x-opencode-session",
  models_url = "https://opencode.ai/inference/go/v1/models", -- public: listed without a key too
  context_url = "https://opencode.ai/inference/go/v1/models", -- also prices the models, in its own format (prices.lua)
  parse_usage = parse_usage,
  usage = usage,
}
