return {
  base_url = "https://api.deepseek.com/v1", api_key_env = "DEEPSEEK_API_KEY", description = "DeepSeek",
  efforts = { "none", "low", "high", "max" },
  reasoning_turn_only = true,
  context_url = "https://api.deepseek.com/v1/models",
  -- The direct API publishes no prices, and names its snapshots otherwise than OpenRouter: the reference
  -- catalog prices them. The legacy flash ids are billed at the price of Flash.
  price_refs = {
    ["deepseek-flash"] = "deepseek/deepseek-v4.1-flash-1214",
    ["deepseek-v4-flash"] = "deepseek/deepseek-v4.1-flash-1214",
    ["deepseek-v4-flash-vision-exp"] = "deepseek/deepseek-v4.1-flash-1214",
    ["deepseek-v4-pro"] = "deepseek/deepseek-v4-pro-0813",
  },
}
