-- Codex: codex exec --json
local core = require("mico.core")

return {
  bin = "codex",
  description = "Codex; bom para implementacao, depuracao e revisao",
  command = function(o)
    if o.max_cost_usd then error("codex nao oferece limite de custo (max_cost_usd)", 0) end
    local argv = { "codex", "exec", "--json", "--skip-git-repo-check",
      "--sandbox", o.mode == "read" and "read-only" or "workspace-write" }
    if o.model then argv[#argv + 1] = "--model"; argv[#argv + 1] = o.model end
    if o.session then argv[#argv + 1] = "resume"; argv[#argv + 1] = o.session end
    argv[#argv + 1] = "-" -- prompt pela entrada padrao
    return { argv = argv, stdin = o.prompt }
  end,
  on_line = function(line, r)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if ev.type == "thread.started" then
      r.session_id = ev.thread_id
    elseif ev.type == "item.completed" and type(ev.item) == "table" and ev.item.type == "agent_message" then
      r.text = ev.item.text
    elseif ev.type == "turn.completed" then
      r.error = nil -- erros anteriores foram recuperados
      if type(ev.usage) == "table" then
        r.usage = { input = ev.usage.input_tokens, output = ev.usage.output_tokens }
      end
    elseif ev.type == "error" or ev.type == "turn.failed" then
      local e = type(ev.error) == "table" and ev.error or ev
      r.error = tostring(e.message or "erro do codex")
    end
  end,
}
