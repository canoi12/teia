-- Self-hosted LiteLLM proxy (OpenAI-compatible /v1 endpoints).
local raw = os.getenv("LITELLM_API_BASE")
local base = (raw and raw ~= "" and raw or "http://pinguim.lab:4000"):gsub("/+$", "")
if not base:match("/v1$") then base = base .. "/v1" end

return {
  base_url = base,
  api_key_env = "LITELLM_API_KEY",
  description = "LiteLLM",
}
