-- Anthropic's own API through its OpenAI-compatible layer (/v1/chat/completions, a bearer token is the key).
-- That layer ignores reasoning_effort, and thinking is only its native `thinking` field, which teia cannot set
-- for a level: the provider offers none, so the page shows no choice of effort.
-- Its list of models needs the key, so no models_url: without a key `teia models anthropic` says which
-- variable is missing instead of showing the HTTP 401 of a catalog that is not public. context_url reads
-- max_input_tokens of each model.
return {
  base_url = "https://api.anthropic.com/v1", api_key_env = "ANTHROPIC_API_KEY", description = "Anthropic",
  efforts = {},
  prompt_cache = "anthropic",
  context_url = "https://api.anthropic.com/v1/models",
  -- The API publishes no prices, and names its snapshots otherwise than OpenRouter: the reference catalog
  -- prices them. Only ids that catalog lists: the dateless aliases of models before the 4.6 generation
  -- resolve to the same snapshot as their dated id.
  price_refs = {
    ["claude-fable-5-2"] = "anthropic/claude-fable-5.2",
    ["claude-fable-5-1"] = "anthropic/claude-fable-5.1",
    ["claude-fable-5"] = "anthropic/claude-fable-5",
    ["claude-mythos-5-2"] = "anthropic/claude-mythos-5.2",
    ["claude-mythos-5-1"] = "anthropic/claude-mythos-5.1",
    ["claude-mythos-5"] = "anthropic/claude-mythos-5",
    ["claude-opus-5-6"] = "anthropic/claude-opus-5.6",
    ["claude-opus-5-5"] = "anthropic/claude-opus-5.5",
    ["claude-opus-5"] = "anthropic/claude-opus-5",
    ["claude-opus-4-8"] = "anthropic/claude-opus-4.8",
    ["claude-opus-4-7"] = "anthropic/claude-opus-4.7",
    ["claude-opus-4-6"] = "anthropic/claude-opus-4.6",
    ["claude-opus-4-5-20251101"] = "anthropic/claude-opus-4.5",
    ["claude-opus-4-5"] = "anthropic/claude-opus-4.5",
    ["claude-opus-4-1-20250805"] = "anthropic/claude-opus-4.1",
    ["claude-opus-4-1"] = "anthropic/claude-opus-4.1",
    ["claude-sonnet-5-6"] = "anthropic/claude-sonnet-5.6",
    ["claude-sonnet-5-5"] = "anthropic/claude-sonnet-5.5",
    ["claude-sonnet-5"] = "anthropic/claude-sonnet-5",
    ["claude-sonnet-4-6"] = "anthropic/claude-sonnet-4.6",
    ["claude-sonnet-4-5-20250929"] = "anthropic/claude-sonnet-4.5",
    ["claude-sonnet-4-5"] = "anthropic/claude-sonnet-4.5",
    ["claude-haiku-5-5"] = "anthropic/claude-haiku-5.5",
    ["claude-haiku-4-5-20251001"] = "anthropic/claude-haiku-4.5",
    ["claude-haiku-4-5"] = "anthropic/claude-haiku-4.5",
  },
}
