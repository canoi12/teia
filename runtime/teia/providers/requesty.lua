-- Requesty's router. Its public catalog lists chat models (api == "chat"), with the prices of each one and the
-- levels of reasoning it takes in reasoning.supported_efforts.
return {
  base_url = "https://router.requesty.ai/v1",
  api_key_env = "REQUESTY_API_KEY",
  description = "Requesty",
  models_url = "https://router.requesty.ai/v1/models", -- public: listed without a key too
  context_url = "https://router.requesty.ai/v1/models", -- also prices the models and their efforts (context.lua, prices.lua)
  models_filter = function(m) return m.api == "chat" end,
}
