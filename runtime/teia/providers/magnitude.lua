-- Self-hosted Magnitude inference server (OpenAI-compatible /v1 endpoints).
local raw = os.getenv("TEIA_MAGNITUDE_API_BASE")
local base = (raw and raw ~= "" and raw or "http://192.168.1.238:10100/inference/v1"):gsub("/+$", "")
if not base:match("/v1$") then base = base .. "/v1" end

return {
  base_url = base,
  description = "Magnitude",
}
