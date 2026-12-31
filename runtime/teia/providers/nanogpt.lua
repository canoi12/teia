-- NanoGPT's public catalog carries the metadata that context.lua and prices.lua read (context_length,
-- reasoning_efforts with reasoning.default_effort, and prices for a million tokens) only with detailed=true.
return {
  base_url = "https://nano-gpt.com/api/v1",
  api_key_env = "NANOGPT_API_KEY",
  description = "NanoGPT",
  models_url = "https://nano-gpt.com/api/v1/models?detailed=true", -- public: listed without a key too
  context_url = "https://nano-gpt.com/api/v1/models?detailed=true", -- also prices the models and their efforts
}
