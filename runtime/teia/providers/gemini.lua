return {
  base_url = "https://generativelanguage.googleapis.com/v1beta/openai",
  api_key_env = "GEMINI_API_KEY",
  description = "Google Gemini",
  efforts = { "minimal", "low", "medium", "high" },
  context_url = "https://openrouter.ai/api/v1/models",
  context_lookup = function(model, models)
    return models["google/" .. model]
  end,
}
