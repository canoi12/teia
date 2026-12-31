-- DeepInfra's public catalog carries context_length and prices under metadata, and tags that tell chat models
-- from the embedding, image, speech and video ones (metadata.tags has "chat" for those that speak chat).
local function chat(m)
  local tags = type(m.metadata) == "table" and m.metadata.tags
  for _, tag in ipairs(type(tags) == "table" and tags or {}) do
    if tag == "chat" then return true end
  end
  return false
end

return {
  base_url = "https://api.deepinfra.com/v1/openai",
  api_key_env = "DEEPINFRA_API_KEY",
  description = "DeepInfra",
  models_url = "https://api.deepinfra.com/v1/openai/models", -- public: listed without a key too
  context_url = "https://api.deepinfra.com/v1/openai/models", -- also prices the models (prices.lua)
  models_filter = chat,
}
