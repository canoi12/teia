-- Claude Code: claude -p --output-format stream-json
local core = require("mico.core")

return {
  bin = "claude",
  description = "Claude Code; bom para codigo complexo, revisao e investigacao",
  command = function(o)
    local argv = { "claude", "-p", "--output-format", "stream-json", "--verbose" }
    local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    if o.mode == "read" then
      add("--permission-mode", "dontAsk", "--tools", "Read,Grep,Glob", "--strict-mcp-config")
    else
      add("--permission-mode", "acceptEdits")
    end
    if o.model then add("--model", o.model) end
    if o.session then add("--resume", o.session) end
    if o.max_cost_usd then add("--max-budget-usd", tostring(o.max_cost_usd)) end
    return { argv = argv, stdin = o.prompt }
  end,
  on_line = function(line, r)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if type(ev.session_id) == "string" then r.session_id = ev.session_id end
    if ev.type == "result" then
      if type(ev.result) == "string" then r.text = ev.result end
      r.cost_usd = tonumber(ev.total_cost_usd)
      if type(ev.usage) == "table" then
        local u = ev.usage
        r.usage = {
          input = (u.input_tokens or 0) + (u.cache_creation_input_tokens or 0) + (u.cache_read_input_tokens or 0),
          output = u.output_tokens,
        }
      end
      if ev.is_error == true or (type(ev.subtype) == "string" and ev.subtype ~= "success") then
        r.error = r.text or ev.subtype or "erro do claude"
      end
    end
  end,
}
