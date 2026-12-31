return {
  base_url = "https://api.openai.com/v1",
  api_key_env = "OPENAI_API_KEY",
  description = "OpenAI",
  context_url = "https://openrouter.ai/api/v1/models",
  context_lookup = function(model, models)
    return models["openai/" .. model] or models["openai/" .. model:gsub("%-%d%d%d%d%-%d%d%-%d%d$", "")]
  end,
}
