-- The Vercel AI Gateway's public catalog lists language, image, video, speech, embedding and other models; only
-- type == "language" speaks chat completions. Its prices are per-token text strings, in dollars for one token.
return {
  base_url = "https://ai-gateway.vercel.sh/v1",
  api_key_env = "AI_GATEWAY_API_KEY",
  description = "Vercel AI Gateway",
  models_url = "https://ai-gateway.vercel.sh/v1/models", -- public: listed without a key too
  context_url = "https://ai-gateway.vercel.sh/v1/models", -- also prices the models and their efforts
  models_filter = function(m) return m.type == "language" end,
}
