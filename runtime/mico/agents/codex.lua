-- Codex: codex exec --json
local core = require("mico.core")

-- Without this note, codex often takes "read-only" to mean it cannot even read, and gives up.
local READ_NOTE = "Use your shell tool (cat, ls, rg) to read whatever files you need; "
  .. "the sandbox only blocks writes.\n\n"

return {
  bin = "codex",
  description = "Codex; good at implementation, debugging and review",
  command = function(o)
    if o.max_cost_usd then error("codex has no cost limit (max_cost_usd)", 0) end
    local argv = { "codex", "exec", "--json", "--skip-git-repo-check",
      "--sandbox", o.mode == "read" and "read-only" or "workspace-write" }
    if o.model then argv[#argv + 1] = "--model"; argv[#argv + 1] = o.model end
    if o.session then argv[#argv + 1] = "resume"; argv[#argv + 1] = o.session end
    argv[#argv + 1] = "-" -- prompt on standard input
    return { argv = argv, stdin = (o.mode == "read" and READ_NOTE or "") .. o.prompt }
  end,
  on_line = function(line, r)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if ev.type == "thread.started" then
      r.session_id = ev.thread_id
    elseif ev.type == "item.completed" and type(ev.item) == "table" and ev.item.type == "agent_message" then
      r.text = ev.item.text
    elseif ev.type == "turn.completed" then
      r.error = nil -- earlier errors were recovered from
      if type(ev.usage) == "table" then
        r.usage = { input = ev.usage.input_tokens, output = ev.usage.output_tokens }
      end
    elseif ev.type == "error" or ev.type == "turn.failed" then
      local e = type(ev.error) == "table" and ev.error or ev
      r.error = tostring(e.message or "codex error")
    end
  end,
}
