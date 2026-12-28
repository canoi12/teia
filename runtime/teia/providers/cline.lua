-- Cline Pass subscription. Its models are the cline-pass/... ones; anything else the API accepts
-- (vendor/model) is billed to the prepaid balance and fails with HTTP 402 without one. The generic
-- /models only lists those, so the catalog comes from a separate public endpoint.
local function match_suffix(models, suffix)
  local found, matched
  for id, win in pairs(models) do
    if type(id) == "string" and #id >= #suffix and id:sub(-#suffix) == suffix then
      if matched and found ~= win then return nil, true end
      found, matched = win, true
    end
  end
  return found, matched
end

-- Maps cline-pass/<slug> to vendor/<slug> in the Cline catalog when unambiguous.
local function context_lookup(model, models)
  local slug = type(model) == "string" and model:match("^cline%-pass/(.+)$")
  if not slug or type(models) ~= "table" then return nil end
  local win, matched = match_suffix(models, "/" .. slug)
  if matched then return win end
  local base = slug:match("^(.+)%-%d%d%d%d+$")
  if base then return (match_suffix(models, "/" .. base)) end
  return nil
end

return {
  base_url = "https://api.cline.bot/api/v1", api_key_env = "CLINEPASS_API_KEY", description = "Cline Pass",
  models_url = "https://api.cline.bot/api/v1/ai/cline/recommended-models", models_list = "clinePass",
  -- Catalog lists vendor/model entries; context_lookup maps cline-pass/<slug> when unambiguous.
  context_url = "https://api.cline.bot/api/v1/ai/cline/models",
  context_lookup = context_lookup,
}
