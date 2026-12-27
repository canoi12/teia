-- Model discovery tool for teia's providers and external agents.
local models = require("teia.models")
local tools = require("teia.tools")

tools.register({
  name = "list_models", access = "read",
  description = "Lists the model ids of an agent or of a provider of teia. "
    .. "Without arguments, lists the providers and the agents.",
  parameters = {
    agent = { type = "string", description = "e.g. aranha, pi, codex, claude" },
    provider = { type = "string", description = "Provider of teia or, with agent, one of its own" },
    query = { type = "string", description = "Part of the id; needs agent or provider" },
    refresh = { type = "boolean", description = "Do not use the list of the last 5 minutes" },
  },
  run = function(a, ctx) return models.format_tool(a, ctx) end,
})
