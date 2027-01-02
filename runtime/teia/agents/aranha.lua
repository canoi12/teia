-- Aranha: teia's native agent via `teia ask --json --stdin`.
local core = require("teia.core")
local effort = require("teia.effort")
local policy = require("teia.policy")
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

local doing

local function models(opts)
  local future = require("teia.future")
  local config = require("teia.config")
  local models_mod = require("teia.models")
  local list_opts = {
    refresh = opts and opts.refresh,
    turn = opts and opts.turn,
    -- A dead server should cost seconds, not hold the model list.
    idle_s = (opts and opts.idle_s) or 8,
  }
  local out, seen, futures = {}, {}, {}
  doing = out
  for _, p in ipairs(config.providers()) do
    if p.ready then
      local f = future.go(models_mod.of_provider, p.name, list_opts)
      f:on_done(function(done_f)
        if not done_f.value[1] then return end
        local ids = done_f.value[2]
        if type(ids) == "table" then
          for _, id in ipairs(ids) do
            if not seen[id] then
              seen[id] = true
              out[#out + 1] = id
            end
          end
        end
      end)
      futures[#futures + 1] = f
    end
  end
  for _, f in ipairs(futures) do future.wait(f) end
  doing = nil
  if #out == 0 then return nil, "no ready providers with listed models" end
  return out
end

-- The questions of `teia ask --json --approvals`.
local approvals = { read_mode = true } -- a worker that only reads asks too, about files outside and its steps

function approvals.read(line)
  if not line:find('"approval"', 1, true) then return nil end
  local ev = core.json_decode(line)
  if type(ev) ~= "table" or ev.type ~= "approval" or type(ev.question) ~= "string" then return nil end
  local kind = type(ev.kind) == "string" and ev.kind or nil
  -- It only asks to read what is outside the project or looks secret.
  return { id = ev.id, kind = kind, question = ev.question, outside = kind == "read", steps = kind == "steps",
    limit = ev.limit == true }
end

function approvals.answer(req, allow, _why, unlimited)
  return core.json_encode({ id = req.id, allow = allow == true, unlimited = unlimited == true or nil }) .. "\n"
end

function approvals.auto_approve(q, level) return policy.auto_approves(level, q.kind) end

-- The totals so far. What some call did not tell is not known for the whole.
local function set_usage(r, u)
  r.requests = tonumber(u.requests) or r.requests
  r.usage = not u.untold and { input = tonumber(u.input), output = tonumber(u.output), cache_hit = not u.cache_untold and tonumber(u.cache_hit) or nil } or nil
  local cost = not u.cost_untold and u.requests ~= 0 and type(u.cost) == "number" and u.cost == u.cost and math.abs(u.cost) ~= math.huge and u.cost >= 0 and u.cost or nil
  r.cost_usd = cost
end

return {
  approvals = approvals,
  price_ref = function(model) return model end,
  description = "teia's own general-purpose agent (Aranha), always available: reads, edits and runs commands with any configured provider's model",
  models = models,
  models_progress = function() return doing end,
  efforts = effort.of_providers,
  command = function(opts)
    -- A worker is teia again, with these same tools: a model could go on delegating without end.
    if os.getenv("TEIA_ARANHA_WORKER") then
      error("aranha cannot be used here: you are an aranha worker; do the work yourself", 0)
    end
    if opts.max_cost_usd then error("aranha has no cost limit (max_cost_usd)", 0) end
    local argv = { assert(core.exepath()), "ask", "--json", opts.ask and "--approvals" or "--stdin" }
    if opts.mode == "edit" then
      argv[#argv + 1] = (not opts.ask and policy.auto_approves(opts.level, "cmd")) and "--commands" or "--edit"
    else argv[#argv + 1] = "--read-only" end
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
    local steps = opts.max_steps or require("teia.prefs").get("workers").max_steps
    if steps then
      argv[#argv + 1] = "--max-steps"
      argv[#argv + 1] = ("%d"):format(steps)
    end
    return { argv = argv, env = { TEIA_ARANHA_WORKER = "1", TEIA_WORKER_ALONE = opts.alone and "1" or nil }, approvals = opts.ask and true or nil,
      stdin = opts.ask and core.json_encode({ prompt = util.utf8(opts.prompt) }) .. "\n" or opts.prompt }
  end,
  on_line = function(line, r, emit)
    local d = core.json_decode(line)
    if type(d) ~= "table" then return end
    if d.type == "init" then
      if type(d.session_id) == "string" and d.session_id ~= "" then r.session_id = d.session_id end
      if type(d.model) == "string" and d.model ~= "" then r.model = d.model end
      if type(d.effort) == "string" then r.effort = d.effort end -- the one it uses; "" for that of the model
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
    elseif d.type == "retry" and emit then
      local wait = type(d.wait) == "number" and d.wait == d.wait and math.abs(d.wait) ~= math.huge and d.wait >= 0 and d.wait or 0
      local err = type(d.error) == "string" and d.error ~= "" and d.error or "request failed"
      local msg = ("%s; retrying in %.0fs"):format(err, wait)
      emit({
        kind = "error",
        title = "retry",
        detail = util.oneline(msg, 120),
        output = err,
        text = msg,
        status = "error",
      })
    elseif d.type == "usage" and type(d.usage) == "table" then -- after each call, so that one that is stopped has it too
      set_usage(r, d.usage)
      if type(d.context) == "table" then r.context = d.context end
    elseif d.type == "result" then
      if type(d.text) == "string" then r.text = d.text end
      if type(d.session_id) == "string" and d.session_id ~= "" then r.session_id = d.session_id end
      if type(d.model) == "string" and d.model ~= "" then r.model = d.model end
      if type(d.usage) == "table" then set_usage(r, d.usage) end
      if d.error ~= nil and d.error ~= core.null and d.error ~= "" then
        r.error = tostring(d.error)
      end
    end
  end,
}
