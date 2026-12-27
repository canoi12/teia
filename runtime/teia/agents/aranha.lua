-- Aranha: teia's native agent via `teia ask --json --stdin`.
local core = require("teia.core")
local effort = require("teia.effort")
local util = require("teia.util")

-- Refused here, before a worker starts: "provider/model", or a provider that has a default model.
local function check_model(ref)
  local name = ref:match("^([^/]+)/.+") or ref
  local names = {}
  for _, p in ipairs(require("teia.config").providers()) do
    if p.name == name and (name ~= ref or p.model) then return end
    names[#names + 1] = p.name
  end
  error(('aranha cannot use model "%s": give it as "provider/model" (providers: %s)'):format(ref, table.concat(names, ", ")), 0)
end

local function models(opts)
  local config = require("teia.config")
  local models_mod = require("teia.models")
  local out, seen = {}, {}
  for _, p in ipairs(config.providers()) do
    if p.ready then
      local ids = models_mod.of_provider(p.name, opts)
      if type(ids) == "table" then
        for _, id in ipairs(ids) do
          if not seen[id] then
            seen[id] = true
            out[#out + 1] = id
          end
        end
      end
    end
  end
  if #out == 0 then return nil, "no ready providers with listed models" end
  return out
end

return {
  description = "teia's own general-purpose agent (Aranha), always available: reads, edits and runs commands with any configured provider's model",
  models = models,
  efforts = effort.of_providers,
  -- `teia ask --json --edit` auto-approves kind="edit" only, leaving run_command refused.
  separates_shell = true,
  command = function(opts)
    -- A worker is teia again, with these same tools: a model could go on delegating without end.
    if os.getenv("TEIA_ARANHA_WORKER") then
      error("aranha cannot be used here: you are an aranha worker; do the work yourself", 0)
    end
    if opts.max_cost_usd then error("aranha has no cost limit (max_cost_usd)", 0) end
    local argv = { assert(core.exepath()), "ask", "--json", "--stdin" }
    if opts.mode == "edit" then argv[#argv + 1] = "--edit" end
    if opts.model and opts.model ~= "" then
      check_model(opts.model)
      argv[#argv + 1] = "-m"
      argv[#argv + 1] = opts.model
    end
    if opts.effort then
      if not effort.valid(opts.effort) then error("invalid effort", 0) end
      argv[#argv + 1] = "--effort"
      argv[#argv + 1] = opts.effort
    end
    if opts.session and opts.session ~= "" then
      argv[#argv + 1] = "--session"
      argv[#argv + 1] = tostring(opts.session)
    end
    return { argv = argv, stdin = opts.prompt, env = { TEIA_ARANHA_WORKER = "1" } }
  end,
  on_line = function(line, r, emit)
    local d = core.json_decode(line)
    if type(d) ~= "table" then return end
    if d.type == "init" then
      if type(d.session_id) == "string" and d.session_id ~= "" then r.session_id = d.session_id end
      if type(d.model) == "string" and d.model ~= "" then r.model = d.model end
    elseif d.type == "tool" and emit then
      local name = type(d.name) == "string" and d.name ~= "" and d.name or "tool"
      emit({
        kind = "tool",
        name = name,
        title = name,
        detail = util.oneline(tostring(d.args or ""), 120),
        input = d.args,
        status = "done",
      })
    elseif d.type == "tool_error" and emit then
      local name = type(d.name) == "string" and d.name ~= "" and d.name or "tool"
      local msg = name .. ": " .. tostring(d.error or "")
      emit({
        kind = "error",
        title = name,
        detail = msg,
        output = d.error,
        text = msg,
        status = "error",
      })
    elseif d.type == "result" then
      if type(d.text) == "string" then r.text = d.text end
      if type(d.session_id) == "string" and d.session_id ~= "" then r.session_id = d.session_id end
      if type(d.model) == "string" and d.model ~= "" then r.model = d.model end
      if type(d.usage) == "table" then r.usage = d.usage end
      if d.error ~= nil and d.error ~= core.null and d.error ~= "" then
        r.error = tostring(d.error)
      end
    end
  end,
}
