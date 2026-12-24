-- Codex: codex exec --json
local core = require("mico.core")
local exec = require("mico.exec")
local util = require("mico.util")

-- Without this note, codex often takes "read-only" to mean it cannot even read, and gives up.
local READ_NOTE = "Use your shell tool (cat, ls, rg) to read whatever files you need; "
  .. "the sandbox only blocks writes.\n\n"

local function parse_models(text)
  local d = core.json_decode(text or "")
  if type(d) ~= "table" or type(d.models) ~= "table" then
    return nil, "codex returned unrecognized model catalog"
  end
  local seen, listed, all = {}, {}, {}
  for _, m in ipairs(d.models) do
    if type(m) == "table" and type(m.slug) == "string" and m.slug ~= "" and not seen[m.slug] then
      seen[m.slug] = true
      all[#all + 1] = m.slug
      if m.visibility == "list" then listed[#listed + 1] = m.slug end
    end
  end
  local out = #listed > 0 and listed or all
  if #out == 0 then return nil, "codex listed no models" end
  return out
end

local function models(opts)
  local r = exec({ "codex", "debug", "models" }, { timeout = 15, turn = opts and opts.turn })
  if r.reason == "cancelled" then return nil, "cancelled" end
  if r.ok then
    local ids = parse_models(r.stdout)
    if ids and #ids > 0 then return ids end
  end
  local codex_home = os.getenv("CODEX_HOME")
  if not codex_home or codex_home == "" then codex_home = (os.getenv("HOME") or "") .. "/.codex" end
  local raw = util.read_file(codex_home .. "/models_cache.json", 4 * 1024 * 1024)
  if raw then return parse_models(raw) end
  return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or "could not list codex models", 200)
end

return {
  bin = "codex",
  description = "Codex; good at implementation, debugging and review",
  parse_models = parse_models,
  models = models,
  command = function(o)
    if o.max_cost_usd then error("codex has no cost limit (max_cost_usd)", 0) end
    local argv = { "codex", "exec", "--json", "--skip-git-repo-check",
      "--sandbox", o.mode == "read" and "read-only" or "workspace-write" }
    if o.model then argv[#argv + 1] = "--model"; argv[#argv + 1] = o.model end
    if o.session then argv[#argv + 1] = "resume"; argv[#argv + 1] = o.session end
    argv[#argv + 1] = "-" -- prompt on standard input
    return { argv = argv, stdin = (o.mode == "read" and READ_NOTE or "") .. o.prompt }
  end,
  on_line = function(line, r, emit)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if ev.type == "thread.started" then
      r.session_id = ev.thread_id
    elseif (ev.type == "item.started" or ev.type == "item.completed") and type(ev.item) == "table" then
      local it = ev.item
      if ev.type == "item.completed" and it.type == "agent_message" then
        r.text = it.text
      end
      if emit then
        local st = ev.type == "item.started" and "running" or (it.status == "failed" and "error" or "done")
        if it.type == "command_execution" then
          emit({ id = it.id, kind = "cmd", title = "bash", detail = it.command, status = st })
        elseif it.type == "file_change" then
          local paths
          if type(it.changes) == "table" then
            local list = {}
            for _, c in ipairs(it.changes) do
              local p = type(c) == "string" and c or (type(c) == "table" and type(c.path) == "string" and c.path)
              if p then list[#list + 1] = p end
            end
            if #list > 0 then paths = table.concat(list, ", ") end
          end
          emit({ id = it.id, kind = "edit", title = "file_change", detail = paths or it.path, status = st })
        elseif it.type == "agent_message" and ev.type == "item.completed" and type(it.text) == "string" and it.text ~= "" then
          emit({ id = it.id, kind = "text", title = "response", detail = it.text, status = "done" })
        end
      end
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
