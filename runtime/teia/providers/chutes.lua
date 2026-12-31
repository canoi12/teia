-- Chutes publishes its catalog without a key: context_length, supported_features ("reasoning") and its prices
-- as numbers in dollars for a million tokens under pricing.prompt/completion.
return {
  base_url = "https://llm.chutes.ai/v1",
  api_key_env = "CHUTES_API_KEY",
  description = "Chutes",
  models_url = "https://llm.chutes.ai/v1/models", -- public: listed without a key too
  context_url = "https://llm.chutes.ai/v1/models", -- also prices the models (prices.lua)
}
