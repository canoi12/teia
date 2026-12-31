local core = require("teia.core")

-- OpenCode Console: the pay-as-you-go gateway, beside the Go plan (opencode_go.lua). It has no quota endpoint
-- (`GET /inference/v1/usage` is 404), so there is nothing to parse or probe.
-- The public catalog lists free models too, which the gateway refuses (403) to any client but OpenCode itself.
return {
  base_url = "https://opencode.ai/inference/openai/v1",
  api_key_env = "OPENCODE_API_KEY",
  description = "OpenCode Console",
  -- Their gateway refuses a generic SDK user agent, and takes a stable id per conversation: no x-opencode-session
  -- header on chat/completions is a 400 MissingSessionID.
  headers = { ["User-Agent"] = "teia/" .. core.version },
  session_header = "x-opencode-session",
  models_url = "https://opencode.ai/inference/v1/models", -- public: listed without a key too
  context_url = "https://opencode.ai/inference/v1/models", -- also prices the models, in its own format (prices.lua)
}
