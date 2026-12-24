-- Model discovery tool for mico's providers and external agents.
local models = require("mico.models")
local tools = require("mico.tools")

tools.register({
  name = "list_models",
  description = "Lists available models for mico's LLM providers or external agents. "
    .. "Call with no arguments to see configured providers and installed agents, "
    .. "or pass agent and/or provider (and optional query) to list model IDs.",
  parameters = {
    agent = { type = "string", description = "Agent name (e.g., pi, opencode, codex, claude)" },
    provider = { type = "string", description = "Provider name (for mico providers, or sub-provider filter when agent is set)" },
    query = { type = "string", description = "Case-insensitive substring filter (requires agent or provider)" },
    refresh = { type = "boolean", description = "Bypass the 5-minute cache and fetch fresh models" },
  },
  run = function(a, ctx) return models.format_tool(a, ctx) end,
})
