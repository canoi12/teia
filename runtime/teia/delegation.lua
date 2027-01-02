-- Delegation rules, shared by the delegate tool and run_lua.
local config = require("teia.config")
local core = require("teia.core")
local effort = require("teia.effort")
local events = require("teia.events")
local files = require("teia.files")
local future = require("teia.future")
local policy = require("teia.policy")
local store = require("teia.store")
local util = require("teia.util")
local worker = require("teia.worker")
local M = {}

local function separates_shell(prof)
  return prof ~= nil and (prof.separates_shell == true or (prof.defaults and prof.defaults.separates_shell == true))
end

-- The approval level of the workers of a conversation, and whether it is their own instead of the
-- conversation's. ctx.worker_level is the one chosen for them; ctx.approval_mode, the conversation's.
-- One that orchestrates has nothing to lend: its workers edit, and ask for the rest.
local function worker_level(ctx, pol)
  if ctx.worker_level then return ctx.worker_level, true end
  if policy.orchestrates(pol) then return "edits", true end
  if pol then
    local commands = policy.decide(pol, "run_command") == "allow" and policy.decide(pol, "delegate_command") == "allow"
    return commands and "commands" or "edits", false
  end
  return ctx.approval_mode or "ask", false
end

local function effective_policy(pol, mode, shell_granted)
  if mode == "read" then
    return policy.merge(pol, { write_project = "deny", run_command = "deny" })
  end
  if shell_granted then
    return policy.merge(pol, { run_command = "allow" })
  end
  return policy.merge(pol)
end

local function unenforced_capabilities(prof, pol, mode, is_acp, asks)
  if not pol then return {} end
  local d_write = policy.decide(pol, "write_project")
  local d_cmd = policy.decide(pol, "run_command")
  local cant = {}
  if mode == "read" then
    if prof and prof.no_read_only then
      if d_write == "deny" then cant[#cant + 1] = "write_project" end
      if d_cmd == "deny" then cant[#cant + 1] = "run_command" end
    end
  else
    if d_write == "deny" then cant[#cant + 1] = "write_project" end
    if d_cmd == "deny" and (is_acp or not (separates_shell(prof) or asks)) then
      cant[#cant + 1] = "run_command"
    end
  end
  return cant
end

local FIELDS = { agent = "string", prompt = "string", mode = "string", cwd = "string", model = "string", effort = "string",
  continue_task = "number", timeout = "number", idle_timeout = "number", acp = "boolean", background = "boolean" }

-- An earlier task, by id. A bot only knows its own.
function M.task(id, ctx)
  local t = store.query("SELECT t.*, c.bot_id FROM tasks t LEFT JOIN chats c ON c.id = t.chat_id WHERE t.id = ?", id)[1]
  if not t or ctx.bot and t.bot_id ~= ctx.bot.id then error(("task %d not found"):format(id), 0) end
  return t
end

-- Model request -> worker.spawn options. Only what is in FIELDS gets through.
function M.plan(t, ctx)
  if os.getenv("TEIA_WORKER_ALONE") then error("this worker cannot start others: do the work yourself", 0) end
  if type(t) ~= "table" then error("each task must be an object", 0) end
  local o = {}
  for k, want in pairs(FIELDS) do
    local v = t[k]
    if v ~= nil and v ~= core.null and v ~= "" then
      if type(v) ~= want then error(("%s must be a %s"):format(k, want), 0) end
      if want == "number" and v <= 0 then error(k .. " must be positive", 0) end
      o[k] = v
    end
  end
  if o.background == nil then o.background = (ctx.chat and events.listening(ctx.chat)) == true or nil end
  if o.background == true and not (ctx.chat and events.listening(ctx.chat)) then
    error("background tasks need a front end listening for results; call delegate without background", 0)
  end
  o.mode = o.mode or ctx and policy.orchestrates(policy.for_ctx(ctx)) and "edit" or "read"
  local kept -- a session goes on with its effort
  if o.continue_task then
    local old = M.task(o.continue_task, ctx)
    if not old.session_id then error(("task %d has no session to continue"):format(o.continue_task), 0) end
    if not o.effort and old.effort ~= "" and (not o.model or o.model == old.model) and effort.known(worker.profile(old.agent)) then
      kept = old.effort
    end
    o.agent, o.session, o.cwd, o.model = old.agent, old.session_id, old.cwd, o.model or old.model
    if o.acp == nil and old.acp ~= nil then o.acp = old.acp == 1 end
    o.continue_task = nil
  else
    if not o.agent then o.agent = ctx and ctx.delegate_agent or worker.profile("aranha") and "aranha" or nil end
    if not o.model and ctx and ctx.delegate_model and o.agent == ctx.delegate_agent then o.model = ctx.delegate_model end
  end
  -- Aranha has no model of its own: with no default configured, it works with the conversation's.
  if o.agent == "aranha" and not o.model and ctx.model and not (worker.profile("aranha") or { defaults = {} }).defaults.model
    and not pcall(config.model) then
    o.model = ctx.model
  end
  o.cwd = files.absolute(o.cwd, ctx)
  local profile = worker.profile(o.agent)
  if profile and (o.effort or kept) then
    o.asked_effort = o.effort
    o.effort, o.effort_note = effort.for_worker(o.agent, profile, o.model, o.effort or kept, o.acp)
    if kept then o.effort_note = nil end
  end
  worker.validate(o.agent, o)
  return o
end

-- Whoever runs the agent may have a say in its workers. Choosers are a named registry, run by increasing
-- priority (and by id on a tie). A chooser's active(ctx) says whether it applies; kinds(ctx) lists the kinds
-- of task to tell apart, { { name, when, options? }, ... }, or nil; choose(tasks, ctx) gets the requests of
-- one call together before they are planned and returns them, maybe with another agent and model. Both may
-- wait, and refuse with error("reason", 0), told to who asked. `active` defaults to `kinds`.
-- strict: an error reading a chooser propagates instead of trying the next one. kinds uses false (a broken
-- one reads as nil); requests and the gates use true (a broken one refuses instead of being skipped).
local choosers = {}
local function chooser_ids()
  local ids = {}
  for id in pairs(choosers) do ids[#ids + 1] = id end
  table.sort(ids, function(a, b)
    local pa, pb = choosers[a].priority, choosers[b].priority
    if pa ~= pb then return pa < pb end
    return a < b
  end)
  return ids
end
function M.register_chooser(id, spec)
  assert(type(id) == "string" and id ~= "", "invalid chooser")
  assert(type(spec) == "table" and type(spec.kinds) == "function" and type(spec.choose) == "function", "invalid chooser")
  local priority = spec.priority == nil and 100 or spec.priority
  assert(type(priority) == "number", "invalid chooser")
  local active = spec.active == nil and spec.kinds or spec.active
  assert(type(active) == "function", "invalid chooser")
  choosers[id] = { priority = priority, active = active, kinds = spec.kinds, choose = spec.choose }
end
function M.unregister_chooser(id)
  if not choosers[id] then return false end
  choosers[id] = nil
  return true
end
function M.active_chooser(ctx, strict)
  for _, id in ipairs(chooser_ids()) do
    local spec = choosers[id]
    if strict then
      if spec.active(ctx) then return id, spec end
    else
      local ok, on = pcall(spec.active, ctx)
      if ok and on then return id, spec end
    end
  end
end
function M.kinds(ctx)
  local _, spec = M.active_chooser(ctx, false)
  if not spec then return nil end
  local ok, list = pcall(spec.kinds, ctx)
  return ok and list or nil
end

-- Gates and checks are named registries, so several may contribute to a plan. A gate sees each plan at the
-- start and may set o.alone = true (which keeps an aranha worker from starting others) or refuse it. A check
-- sees the plan once its cwd is resolved and the policy has run, never approved anything for the user, and may
-- only refuse. ctx.by_user: the user started it on the page. Neither lets anything through: the policy and the
-- questions below still apply. Registration is idempotent, so calling it again replaces that id's function.
local gates, gate_order = {}, {}
function M.register_gate(id, fn)
  assert(type(id) == "string" and id ~= "" and type(fn) == "function", "invalid gate")
  if not gates[id] then gate_order[#gate_order + 1] = id end
  gates[id] = fn
end
function M.unregister_gate(id)
  if not gates[id] then return false end
  gates[id] = nil
  for i, v in ipairs(gate_order) do if v == id then table.remove(gate_order, i); break end end
  return true
end
local function run_gates(o, ctx)
  for _, id in ipairs(gate_order) do
    local fn = gates[id]
    if fn then fn(o, ctx) end
  end
end

local checks, check_order = {}, {}
function M.register_check(id, fn)
  assert(type(id) == "string" and id ~= "" and type(fn) == "function", "invalid check")
  if not checks[id] then check_order[#check_order + 1] = id end
  checks[id] = fn
end
function M.unregister_check(id)
  if not checks[id] then return false end
  checks[id] = nil
  for i, v in ipairs(check_order) do if v == id then table.remove(check_order, i); break end end
  return true
end
local function run_checks(o, ctx)
  for _, id in ipairs(check_order) do
    local fn = checks[id]
    if fn then fn(o, ctx) end
  end
end

-- Every request of a model goes through here before M.plan.
function M.requests(tasks, ctx)
  local _, spec = M.active_chooser(ctx, true)
  if not spec then return tasks end
  return spec.choose(tasks, ctx)
end

-- Who is about to work, for the user: with the effort, when it was asked for.
local function who(o) return o.agent .. (o.asked_effort and o.effort and (" (effort %s)"):format(o.effort) or "") end

local function check_agent_policy(pol, o, prof, is_edit, non_sep, shell)
  if not is_edit and prof and prof.no_read_only and policy.decide(pol, "write_project") == "deny" then
    error(("policy denies write_project: cannot delegate in read mode to %s, which has no read-only mode (use another agent or allow write_project)"):format(o.agent), 0)
  end
  local cmd_decision = shell and policy.decide(pol, "delegate_command") or nil
  if cmd_decision == "deny" and non_sep then
    error(("policy denies delegate_command: cannot delegate an edit to %s, which cannot separate edits from shell execution"):format(o.agent), 0)
  end
  return cmd_decision
end

-- Working outside the project needs approval in any mode (files.resolve asks or fails).
function M.authorize(o, ctx)
  run_gates(o, ctx)
  local pol = policy.for_ctx(ctx)
  local is_edit = o.mode == "edit"
  local prof = worker.profile(o.agent)
  -- One that asks before each command separates them too.
  local non_sep = is_edit and (o.acp or not (separates_shell(prof) or worker.can_ask(prof, o)))
  local level, own = worker_level(ctx, pol)
  local shell = non_sep or is_edit and own and policy.auto_approves(level, "cmd")
  o.level = level == "ask" and "edits" or level -- whoever lets it start lets it edit
  if pol ~= nil then
    local cap = is_edit and "delegate_edit" or "delegate_read"
    local decision = policy.decide(pol, cap)
    if decision == "deny" then
      error(("policy denies %s: cannot delegate to %s in %s mode"):format(cap, o.agent, o.mode), 0)
    end
    local cmd_decision = check_agent_policy(pol, o, prof, is_edit, non_sep, shell)
    o.cwd = files.resolve(o.cwd, ctx, "Delegate to " .. o.agent .. " in")
    if files.own(o.cwd, ctx) then error("agents cannot work in your own directory; write there with write_own_file", 0) end
    local prev_agent = o.agent
    run_checks(o, ctx)
    if o.agent ~= prev_agent then
      prof = worker.profile(o.agent)
      non_sep = is_edit and (o.acp or not (separates_shell(prof) or worker.can_ask(prof, o)))
      shell = non_sep or is_edit and own and policy.auto_approves(level, "cmd")
      cmd_decision = check_agent_policy(pol, o, prof, is_edit, non_sep, shell)
    end
    local ask_cmd = cmd_decision == "ask"
    if decision == "ask" or ask_cmd then
      local q = is_edit
        and (ask_cmd
          and ("Allow %s to edit files in %s? This agent can also run shell commands.\n%s"):format(who(o), o.cwd, o.prompt)
          or ("Allow %s to edit files in %s?\n%s"):format(who(o), o.cwd, o.prompt))
        or ("Allow %s to read in %s?\n%s"):format(who(o), o.cwd, o.prompt)
      local kind = shell and "cmd" or (is_edit and "edit" or "read")
      if not ctx.approve(q, kind) then return false end
    end
    -- A level of its own replaces the policy, except for what delegations may never do.
    o.policy = effective_policy(own and policy.preset(o.level) or pol, o.mode, non_sep)
    if is_edit and not non_sep and policy.decide(pol, "delegate_command") == "deny" then
      o.policy = policy.merge(o.policy, { run_command = "deny" })
    end
    return true
  end
  o.cwd = files.resolve(o.cwd, ctx, "Delegate to " .. o.agent .. " in")
  if files.own(o.cwd, ctx) then error("agents cannot work in your own directory; write there with write_own_file", 0) end
  local prev_agent = o.agent
  run_checks(o, ctx)
  if o.agent ~= prev_agent then
    prof = worker.profile(o.agent)
    non_sep = is_edit and (o.acp or not (separates_shell(prof) or worker.can_ask(prof, o)))
  end
  local q = non_sep
    and ("Allow %s to edit files in %s? This agent can also run shell commands.\n%s"):format(who(o), o.cwd, o.prompt)
    or ("Allow %s to edit files in %s?\n%s"):format(who(o), o.cwd, o.prompt)
  if not is_edit or own and policy.auto_approves(level, non_sep and "cmd" or "edit") then return true end
  -- With a level of their own, that of the conversation does not answer for them.
  return ctx.approve(q, own and "worker" or non_sep and "cmd" or "edit")
end

-- Starts it, reports on screen and cancels it along with the turn (unless background).
function M.start(o, ctx)
  if ctx.turn.cancelled then error("cancelled", 0) end
  local bg = o.background == true
  o.chat = ctx.chat -- not one of FIELDS: a model cannot choose it
  o.delivered = bg and 0 or nil
  local pol = o.policy or policy.for_ctx(ctx)
  if pol ~= nil and o.policy == nil then
    o.policy = effective_policy(pol, o.mode)
  end
  local function notify(text)
    if bg and ctx.chat and events.notify(ctx.chat, { kind = "notice", text = text }) then return end
    ctx.notify(text)
  end
  o.on_ask = function(w, text)
    notify(("? #%d %s needs your answer: %s"):format(w.id, w.agent, util.oneline(text, 120)))
  end
  local w = worker.spawn(o.agent, o)
  local cant = unenforced_capabilities(w.profile, o.policy, o.mode, o.acp, w.command and w.command.approvals)
  if #cant > 0 then
    store.event(w.id, "stderr", ("teia: policy warning: %s (%s) cannot enforce %s"):format(
      o.agent, o.acp and "acp" or o.mode, table.concat(cant, ", ")))
  end
  local off = not bg and ctx.turn:on_cancel(function() w:cancel() end) or nil
  if o.effort_note then ctx.notify(("! #%d %s"):format(w.id, o.effort_note)) end
  ctx.notify(("-> #%d %s (%s): %s"):format(w.id, who(o), o.mode, util.oneline(o.prompt, 90)))
  local limit = w.opts.quiet
  if limit then
    future.go(function()
      local told = false
      while not w.future:wait_done(math.max(0.2, limit / 4)) do
        local s = w:silence() or 0
        if s >= limit and not told then
          notify(("! #%d %s: no output for %.0fs, it may be stuck%s"):format(w.id, o.agent, s,
            w.opts.idle_timeout and ("; stops by itself after %.0fs without output"):format(w.opts.idle_timeout) or ""))
        end
        told = s >= limit
      end
    end)
  end
  w.future:on_done(function()
    if off then off() end
    local r = w.result
    local line = ("<- #%d %s: %s in %.0fs%s%s"):format(r.id, r.agent, r.status, r.duration,
      (r.cost_usd or r.cost_estimated) and ", " .. util.fmt_cost(r.cost_usd, r.cost_estimated) or "", r.error and " - " .. util.oneline(r.error, 120) or "")
    if bg and ctx.chat and events.notify(ctx.chat, { kind = "task", id = r.id, status = r.status, agent = r.agent, text = line }) then
      return
    end
    ctx.notify(line)
  end)
  return w
end

return M
