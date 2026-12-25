-- Cline Pass subscription. Its models are the cline-pass/... ones; anything else the API accepts
-- (vendor/model) is billed to the prepaid balance and fails with HTTP 402 without one. The generic
-- /models only lists those, so the catalog comes from a separate public endpoint.
return {
  base_url = "https://api.cline.bot/api/v1", api_key_env = "CLINEPASS_API_KEY", description = "Cline Pass",
  models_url = "https://api.cline.bot/api/v1/ai/cline/recommended-models", models_list = "clinePass",
}
