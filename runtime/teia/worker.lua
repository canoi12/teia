-- Workers: an external agent running one task in a child process.
local changes = require("teia.changes")
local core = require("teia.core")
local effort = require("teia.effort")
local files = require("teia.files")
local future = require("teia.future")
local policy = require("teia.policy")
local prices = require("teia.prices")
local store = require("teia.store")
local subagent_watch = require("teia.subagent_watch")
local util = require("teia.util")

-- live: id -> worker that did not finish yet. interactive: someone sees the questions of the workers
-- and calls Worker:answer (the page); without that no worker is told that it can ask.
local M = { max_parallel = 4, live = {}, interactive = false }
local profiles = {}
local queue, running = {}, 0

M.QUIET = 60 -- seconds without output that deserve a warning

local MODES = { read = true, edit = true }
local STDERR_TAIL = 4096
local MAX_ACTIVITY, PEEK_MS, MAX_RECENT, MAX_BODY = 80, 3000, 20, 8192
local recent, recent_order = {}, {}

-- profile = {
--   command = function(opts) -> { argv = {...}, stdin = string?, env = {...}? }
--   on_line = function(line, result)   -- optional; without it, all of stdout becomes result.text
-- }
-- opts.mode arrives as "read" or "edit"; the profile must refuse (error) whatever
-- it cannot guarantee.
function M.register(name, profile)
  assert(type(name) == "string" and name ~= "", "invalid agent name")
  assert(type(profile) == "table" and type(profile.command) == "function", "profile needs command(opts)")
  profiles[name] = profile
end

function M.names()
  local out = {}
  for name in pairs(profiles) do out[#out + 1] = name end
  table.sort(out)
  return out
end

function M.profile(name) return profiles[name] end

-- The keys of a profile's `modes` that answer for an approval level of the page or a mode of spawn,
-- best first. "read" has no other: an agent that names no read-only mode is not given one.
local MODE_KEYS = {
  ask = { "ask", "read" },
  edits = { "edits", "edit" },
  commands = { "commands", "edit" },
  full = { "full", "edit" },
  read = { "read" },
  edit = { "edit", "edits" },
}

-- The agent's own ACP mode id for level, or nil if its profile names none.
function M.mode_id(profile, level)
  local modes = profile and profile.modes
  if type(modes) ~= "table" then return nil end
  for _, key in ipairs(MODE_KEYS[level] or {}) do
    if type(modes[key]) == "string" then return modes[key] end
  end
  return nil
end

-- Seconds, or false for no forced end; nil leaves the ACP client's default.
local function valid_grace(v)
  return v == nil or v == false or (type(v) == "number" and v >= 0)
end

-- Agent from the configuration: profile fields on one side, the rest are spawn defaults.
local PROFILE = { bin = true, description = true, command = true, on_line = true, models = true, models_progress = true, parse_models = true,
  efforts = true, parse_efforts = true, effort_in_model = true, model_hint = true,
  commands = true, parse_commands = true, parse_skills = true, images_in_commands = true,
  usage = true, parse_usage = true, price_ref = true, resumed_total = true, acp = true, approvals = true, modes = true, no_read_only = true, separates_shell = true,
  parse_subagent_call = true, parse_subagent_transcript = true, read_subagent = true,
  probe_subagent = true, probe_session = true,
  discover_subagents = true }
local META = { name = true, enabled = true }
local function build_profile(name, conf)
  assert(type(name) == "string" and name ~= "", "invalid agent name")
  local profile = { defaults = {} }
  if type(conf.defaults) == "table" then
    for dk, dv in pairs(conf.defaults) do profile.defaults[dk] = dv end
  end
  for k, v in pairs(conf) do
    if PROFILE[k] then
      profile[k] = v
    elseif not META[k] and not (k == "defaults" and type(v) == "table") then
      profile.defaults[k] = v
    end
  end
  -- Dropped here because the page reads profile.defaults without going through validate().
  if not valid_grace(profile.defaults.cancel_grace) then profile.defaults.cancel_grace = nil end
  if not valid_grace(profile.defaults.subagent_idle_cap) then profile.defaults.subagent_idle_cap = nil end
  if type(profile.command) ~= "function" then
    error(('agent %s: define command(opts) or, for example, base = "claude"'):format(name), 0)
  end
  return profile
end

function M.configure(name, conf)
  M.register(name, build_profile(name, conf))
end

-- Rebuilds profiles from agents_map without touching live workers, queue, or running count.
function M.reload(agents_map)
  local next_profiles = {}
  for name, conf in pairs(agents_map or {}) do
    next_profiles[name] = build_profile(name, conf)
  end
  profiles = next_profiles
end

-- Agents whose binary exists on this machine. An aranha worker cannot start another (agents/aranha.lua).
function M.available()
  local out, nested = {}, os.getenv("TEIA_ARANHA_WORKER") ~= nil
  for _, name in ipairs(M.names()) do
    local p = profiles[name]
    if not (nested and name == "aranha") and (not p.bin or util.which(p.bin)) then out[#out + 1] = { name = name, description = p.description, bin = p.bin, defaults = p.defaults } end
  end
  return out
end

local Worker = {}
Worker.__index = Worker

local pump

local function remember(w)
  if not recent[w.id] then
    recent_order[#recent_order + 1] = w.id
    if #recent_order > MAX_RECENT then
      local old = table.remove(recent_order, 1)
      recent[old] = nil
    end
  end
  recent[w.id] = { activity = w.activity }
end

local function resolve(w)
  remember(w)
  M.live[w.id] = nil
  w.future:resolve(w.result)
end

-- Time spent waiting for the user, which counts for no limit.
local function waited(w)
  return w.waited + (w.asked_at and core.hrtime() - w.asked_at or 0)
end

-- The cost that teia works out, when the agent has not told one. profile.price_ref(model) gives the model as
-- "provider/model". Over ACP, or when a resumed session counts its earlier turns again (resumed_total), the
-- tokens are not surely those of this worker.
local function estimate(w, r)
  local ref = w.profile.price_ref
  if r.cost_usd or not ref or w.opts.acp or w.opts.session and w.profile.resumed_total then return nil end
  local model = r.model or w.seen_model or w.opts.model
  local ok, cost = pcall(function() return model and prices.estimate(ref(model), r.usage) end)
  return ok and cost or nil
end

-- Writes down what r tells of the use of the model, if it changed: the page follows it while the worker runs.
local function note_use(w, r)
  local usage, context = r.usage or {}, r.context or {}
  local now = table.concat({ tostring(r.model), tostring(r.requests), tostring(usage.input), tostring(usage.output), tostring(usage.cache_hit),
    tostring(r.cost_usd), tostring(context.input), tostring(context.output), tostring(context.size or r.context_size) }, " ")
  if now == w.noted then return end
  w.noted = now
  r.cost_estimated = estimate(w, r)
  store.set_task_use(w.id, r)
end

-- The answer is stored first: comparing files may take a while, and teia may stop meanwhile.
local function finish(w, result)
  if w.result then return end
  result.id, result.agent = w.id, w.agent
  result.model = (type(result.model) == "string" and result.model ~= "" and result.model) or w.seen_model or w.opts.model
  result.ok = result.status == "succeeded"
  result.duration = w.started and (core.hrtime() - w.started) / 1000 or 0
  result.effort = w.effort ~= "" and w.effort or nil
  result.cost_estimated = estimate(w, result)
  if w.asked then result.waited = waited(w) / 1000 end
  w.questions = {}
  if w.cleanup then pcall(w.cleanup); w.cleanup = nil end
  w.status, w.result = result.status, result
  local ok, err = pcall(store.end_task, w.id, result)
  if not ok then io.stderr:write("teia: end_task: ", tostring(err), "\n") end
  if not w.before or core.stopping() then return resolve(w) end
  future.go(function()
    result.changes, result.diff = changes.since(w.before)
    if result.changes then store.set_changes(w.id, result.changes, result.diff) end
  end):on_done(function(f)
    if not f.value[1] then io.stderr:write("teia: changes: ", tostring(f.value[2]), "\n") end
    resolve(w)
  end)
end

-- Every path that ends a started worker may call this; only the first one counts.
local function release(w)
  if not w.slot then return end
  w.slot = false
  running = running - 1
end

-- Something raised while starting or ending w. Nothing to do for the result if it already has one.
local function fail(w, err)
  release(w)
  if w.result then return end
  local before = w.before
  w.before = nil
  -- In a task of its own: discard waits if live_diff is still reading the snapshot.
  if before then future.go(changes.discard, before) end
  finish(w, { status = "failed", error = tostring(err) })
end

local function clean_str(s)
  if type(s) ~= "string" or s == "" then return nil end
  local out = util.utf8(util.oneline(s, 300))
  return out ~= "" and out or nil
end

local function clean_body(v, max_len)
  max_len = max_len or MAX_BODY
  local out
  if type(v) == "table" then
    if next(v) == nil then return nil end
    out = core.json_encode(v)
  elseif type(v) == "string" then
    out = util.utf8(v)
    if out:match("^%s*$") then return nil end
  else
    return nil
  end
  if not out or out == "" then return nil end
  if #out > max_len then
    out = util.utf8(util.cut(out, max_len)) .. "\n... (truncated)"
  end
  return out
end

local function record_activity(w, ev)
  if type(ev) ~= "table" then return end
  local id = ev.id ~= nil and clean_str(tostring(ev.id)) or nil
  local title = clean_str(ev.title)
  local detail = clean_str(ev.detail)
  local input = clean_body(ev.input)
  local output = clean_body(ev.output)
  local existing = id and w.activity_by_id[id]
  if existing then
    if ev.status then existing.status = ev.status end
    if detail then existing.detail = detail end
    if title then existing.title = title end
    if input then
      if ev.append and existing.input then
        existing.input = clean_body(existing.input .. input)
      else
        existing.input = input
      end
    end
    if output then
      if ev.append and existing.output then
        existing.output = clean_body(existing.output .. output)
      else
        existing.output = output
      end
    end
    existing.at = core.now()
    return
  end
  local now = core.now()
  local entry = {
    started_at = now,
    at = now,
    id = id,
    kind = ev.kind or "tool",
    title = title or ev.kind or "tool",
    detail = detail,
    input = input,
    output = output,
    status = ev.status or "done",
  }
  w.activity[#w.activity + 1] = entry
  if id then w.activity_by_id[id] = entry end
  if #w.activity > MAX_ACTIVITY then
    local oldest = table.remove(w.activity, 1)
    if oldest.id and w.activity_by_id[oldest.id] == oldest then
      w.activity_by_id[oldest.id] = nil
    end
  end
end

-- Calls stop("timeout" or "idle_timeout") when w passes one of its limits. core.timer has no handle:
-- a timer rearms itself until the end.
local function limit_time(w, stop, idle_only)
  local timeout, idle = w.opts.timeout, w.opts.idle_timeout
  if idle_only then timeout = nil end
  if not timeout and not idle then return end
  local function check()
    if w.result or w.ended then return end
    local now, left = core.hrtime(), math.huge
    if timeout then left = timeout * 1000 - (now - w.started - waited(w)) end
    if left <= 0 then return stop("timeout") end
    if idle then
      local quiet = idle * 1000 - (w.asked_at and 0 or now - w.heard)
      if quiet <= 0 then return stop("idle_timeout") end
      left = math.min(left, quiet)
    end
    core.timer(math.max(1, math.ceil(left)), check)
  end
  check()
end

-- What is left of a question that nobody answers any more.
local function drop_question(w, i)
  local q = table.remove(w.questions, i)
  if #w.questions == 0 then
    w.waited, w.asked_at, w.heard = waited(w), nil, core.hrtime()
    if w.subwatch then w.subwatch:parent() end
  end
  return q
end

-- A question of the agent of w: answered here by its level, or kept until Worker:answer.
local function on_question(w, q)
  local approvals, opts = w.profile.approvals, w.opts
  if q.finished then return w.proc:close_stdin() end
  if q.withdrawn then
    for i, open in ipairs(w.questions) do
      if open.request.id == q.withdrawn then return drop_question(w, i) end
    end
    return
  end
  local function reply(...) return w.proc:write(approvals.answer(q, ...)) end
  if q.refuse then return reply(false, q.refuse) end
  if opts.mode == "read" and not (q.outside or q.steps) then return reply(false, "this task only reads") end
  local level = opts.level or "edits"
  if opts.policy and not q.steps then
    local inp = type(q.input) == "table" and q.input or {}
    local path = inp.file_path or inp.path or inp.notebook_path
    local outside = q.outside or type(path) == "string" and path ~= "" and not files.in_project(path, opts.cwd)
    local decision, cap = policy.decide_question(opts.policy, q.kind, outside)
    if decision == "deny" then return reply(false, "policy denies " .. cap) end
  end
  if M.auto_answer(approvals, q, level, opts.cwd) then return reply(true) end
  local text = util.utf8(util.printable(q.question or ("Allow %s to use %s?\n%s"):format(w.agent, util.oneline(q.name or "a tool", 120), q.text or "")))
  text = util.cap_question(text, MAX_BODY)
  w.asked = (w.asked or 0) + 1
  w.questions[#w.questions + 1] = { id = w.asked, text = text, at = core.now(), limit = q.limit == true, request = q }
  w.asked_at = w.asked_at or core.hrtime()
  if opts.on_ask then opts.on_ask(w, text) end
end

-- The subagent transcripts of a worker, kept whole: w.activity truncates and drops log_path.
local function remember_subagent(w, entry)
  if type(entry) ~= "table" then return end
  local key = entry.id or entry.call_id or (type(entry.log_path) == "string" and entry.log_path or nil)
  if not key then return end
  local cur = w.subagent_by_id[key]
  if not cur then
    cur = { id = entry.id, call_id = entry.call_id, log_path = entry.log_path }
    w.subagent_by_id[key] = cur
    w.subagent_entries[#w.subagent_entries + 1] = cur
  end
  if entry.id and not cur.id then cur.id = entry.id; w.subagent_by_id[entry.id] = cur end
  if entry.call_id and not cur.call_id then cur.call_id = entry.call_id; w.subagent_by_id[entry.call_id] = cur end
  if type(entry.log_path) == "string" and entry.log_path ~= "" then cur.log_path = entry.log_path end
end

-- Feeds w.subagent_entries from a raw event, before w.activity cuts or drops anything.
local function note_subagent_event(w, profile, ev)
  if type(ev) ~= "table" then return end
  local name = ev.title or ev.subagent_title
  local input = ev.input ~= nil and ev.input or ev.subagent_input
  local out = ev.output ~= nil and ev.output or ev.result
  if out == nil then out = ev.subagent_output end
  if type(profile.parse_subagent_call) == "function" then
    local ok, entry = pcall(profile.parse_subagent_call, name, input, out, ev.id, ev.status)
    if ok and type(entry) == "table" then remember_subagent(w, entry) end
  end
  if type(ev.log_path) == "string" and ev.log_path ~= "" then
    remember_subagent(w, { id = ev.subagent_id or ev.id, call_id = ev.id, log_path = ev.log_path })
  end
end

local function start_probe(w)
  local profile, opts = w.profile, w.opts
  if type(profile.probe_subagent) ~= "function" then return end
  w.subwatch = subagent_watch.new({
    profile = profile,
    quiet_ms = opts.quiet and opts.quiet * 1000 or nil,
    idle_ms = opts.idle_timeout and opts.idle_timeout * 1000 or nil,
    cap = opts.subagent_idle_cap,
    session = function() return w.session_id end,
    heard = function() w.heard = core.hrtime() end,
    stop = function() return w.result ~= nil or w.ended == true end,
    entries = function() return w.subagent_entries end,
  })
end

local function launch(w)
  local profile, opts = w.profile, w.opts
  local result, plain, errtail = {}, {}, ""
  local parse_error
  local cmd = w.command
  local asks = cmd.approvals == true
  local probed = type(profile.probe_subagent) == "function"
  local function emit(ev)
    if probed then note_subagent_event(w, profile, ev) end
    record_activity(w, ev)
  end

  local on_out, flush_out = util.line_splitter(function(line)
    store.event(w.id, "stdout", line)
    if not profile.on_line then
      plain[#plain + 1] = line
    elseif not parse_error then
      local ok, err = pcall(profile.on_line, line, result, emit)
      if not ok then
        parse_error = "cannot parse the output: " .. tostring(err)
      elseif type(result.model) == "string" and result.model ~= "" and result.model ~= w.seen_model then
        w.seen_model = result.model
        store.set_task_model(w.id, result.model)
      end
      if type(result.effort) == "string" and result.effort ~= w.effort then
        w.effort = result.effort
        store.set_task_effort(w.id, w.effort)
      end
      note_use(w, result)
      if type(result.session_id) == "string" and result.session_id ~= "" then w.session_id = result.session_id end
    end
    if opts.on_line then
      local ok, err = pcall(opts.on_line, line)
      if not ok then io.stderr:write("teia: on_line: ", tostring(err), "\n") end
    end
    if asks and w.proc then
      local ok, err = pcall(function()
        local q = profile.approvals.read(line)
        if q then on_question(w, q) end
      end)
      if not ok then parse_error = parse_error or "cannot read a question of the agent: " .. tostring(err) end
      if parse_error then w.proc:kill() end -- it would wait for an answer forever
    end
  end)
  local on_err, flush_err = util.line_splitter(function(line)
    store.event(w.id, "stderr", line)
    errtail = (errtail .. line .. "\n"):sub(-STDERR_TAIL)
  end)

  w.started = core.hrtime()
  w.heard = w.started
  local proc, err = core.process({
    argv = util.resolve_argv(cmd.argv), stdin = asks or cmd.stdin, env = cmd.env, cwd = opts.cwd,
    -- One that asks, or one whose subagents keep it alive, is timed by limit_time, which does
    -- not count the wait for the user; C still enforces timeout_ms alone.
    timeout_ms = not asks and opts.timeout and opts.timeout * 1000 or nil,
    idle_ms = not asks and not probed and opts.idle_timeout and opts.idle_timeout * 1000 or nil,
    max_output = opts.max_output,
    on_stdout = function(s) w.heard = core.hrtime(); if w.subwatch then w.subwatch:parent() end; on_out(s) end,
    on_stderr = function(s) w.heard = core.hrtime(); if w.subwatch then w.subwatch:parent() end; on_err(s) end,
    on_exit = function(code, signal, reason)
      w.ended = true
      release(w)
      -- A real timeout or output_limit from C must not become the Lua idle reason.
      reason = reason and (reason == "cancelled" and w.stop_reason or not parse_error and reason) or nil
      flush_out(); flush_err()
      result.exit_code = code
      if not profile.on_line then result.text = table.concat(plain, "\n") end
      if reason then
        result.status = reason
        result.error = reason == "cancelled" and w.why or "stopped by teia: " .. reason
      else
        if parse_error then
          result.error = parse_error
        elseif signal ~= 0 then
          result.error = "process killed by signal " .. signal
        elseif not result.error and code ~= 0 then
          result.error = "exited with code " .. code
        elseif not result.error and profile.on_line and result.text == nil then
          result.error = "the agent finished without a final answer"
        end
        result.status = result.error and "failed" or "succeeded"
      end
      if errtail ~= "" then result.stderr = errtail end
      finish(w, result)
      pump()
    end,
  })
  if not proc then
    release(w)
    return finish(w, { status = "failed", error = err })
  end
  w.proc = proc
  start_probe(w)
  if asks then
    limit_time(w, function(reason)
      if w.stop_reason or w.result or w.ended or w.why then return end
      w.stop_reason = reason
      proc:kill()
    end)
    if not proc:write(cmd.stdin) then
      parse_error = "cannot send the task to the agent"
      proc:kill()
    end
  elseif probed and opts.idle_timeout then
    limit_time(w, function(reason)
      if w.stop_reason or w.result or w.ended or w.why then return end
      w.stop_reason = reason
      proc:kill()
    end, true)
  end
end

local READ_ONLY_KINDS = { read = true, search = true, fetch = true, think = true }

local function map_acp_kind(kind)
  if kind == "edit" or kind == "delete" or kind == "move" then return "edit" end
  if kind == "execute" or kind == "cmd" then return "cmd" end
  if kind == "read" or kind == "search" or kind == "fetch" or kind == "think" then return "read" end
  return "tool"
end

local function map_acp_status(status)
  if status == "completed" then return "done" end
  if status == "failed" or status == "error" then return "error" end
  return "running"
end

local function acp_tool_detail(input, title)
  if type(input) == "table" then
    for _, k in ipairs({ "file_path", "path", "filePath", "command", "cmd", "pattern", "query" }) do
      if type(input[k]) == "string" and input[k] ~= "" then return input[k] end
    end
  elseif type(input) == "string" and input ~= "" then
    return input
  end
  if type(title) == "string" and title ~= "" then return title end
  return nil
end

local function acp_tool_output(output, content)
  if output ~= nil and output ~= core.null then return output end
  if type(content) == "table" and #content > 0 then
    local parts = {}
    for _, block in ipairs(content) do
      if type(block) == "table" then
        if block.type == "content" and type(block.content) == "table" and type(block.content.text) == "string" then
          parts[#parts + 1] = block.content.text
        elseif block.type == "text" and type(block.text) == "string" then
          parts[#parts + 1] = block.text
        elseif block.type == "diff" and type(block.path) == "string" then
          parts[#parts + 1] = "diff: " .. block.path
        end
      end
    end
    return #parts > 0 and table.concat(parts, "\n") or content
  end
  if type(content) == "string" and content ~= "" then return content end
  return nil
end

local function extract_session_model(res)
  if type(res) ~= "table" then return nil end
  if type(res.models) == "table" and type(res.models.currentModelId) == "string" and res.models.currentModelId ~= "" then
    return res.models.currentModelId
  end
  if type(res.model) == "string" and res.model ~= "" then return res.model end
  if type(res.modelId) == "string" and res.modelId ~= "" then return res.modelId end
  if type(res.configOptions) == "table" then
    return require("teia.acp").config_model(res.configOptions)
  end
  return nil
end

local function launch_acp(w)
  -- Lazy require: acp.lua requires teia.worker at load time.
  local acp = require("teia.acp")
  local Turn = require("teia.turn")
  local opts = w.opts
  local result, chunks = {}, {}
  w.started = core.hrtime()
  w.heard = w.started
  w.turn = Turn.new()

  local stop_reason
  w.acp_tools = {}
  limit_time(w, function(reason)
    if w.turn.cancelled or w.result or w.ended or w.why then return end
    stop_reason = reason
    w.turn:cancel()
  end)
  start_probe(w)

  local function emit_acp(ev)
    if type(w.profile.probe_subagent) == "function" then note_subagent_event(w, w.profile, ev) end
    local stored = {
      id = ev.id ~= nil and clean_str(tostring(ev.id)) or nil,
      kind = ev.kind,
      title = clean_str(ev.title),
      detail = clean_str(ev.detail),
      input = clean_body(ev.input),
      output = clean_body(ev.output),
      append = ev.append or nil,
      status = ev.status,
    }
    record_activity(w, stored)
    local line = core.json_encode({ acp_activity = stored })
    if line then
      store.event(w.id, "stdout", line)
      if opts.on_line then
        local ok_l, err_l = pcall(opts.on_line, line)
        if not ok_l then io.stderr:write("teia: on_line: ", tostring(err_l), "\n") end
      end
    end
  end

  local function run_acp()
    local client, err = acp.acquire(w.agent, opts.cwd)
    if not client then return nil, err or "failed to acquire ACP client" end
    if w.turn.cancelled then return nil, "cancelled" end

    local sid, session_res
    if opts.session and client.capabilities and client.capabilities.loadSession then
      local lres = client:load_session(opts.session, opts.cwd)
      if lres then
        sid = opts.session
        session_res = type(lres) == "table" and lres or {}
      end
    end
    if not sid then
      local new_sid, new_res = client:new_session(opts.cwd)
      if not new_sid then return nil, new_res end
      sid, session_res = new_sid, new_res
    end
    result.session_id = sid
    w.session_id = sid
    client.on_context[sid] = function(seen)
      result.context = { input = seen.used ~= 0 and seen.used or nil, size = seen.size } -- 0: no calls yet
      note_use(w, result)
    end
    function w.cleanup() client.on_context[sid] = nil end

    -- Applied on every run, since a resumed session keeps the mode it was left in; before the
    -- model, so that an explicit model wins over one the mode brings. An agent that refuses still
    -- runs, with READ_ONLY_KINDS answering whatever it asks permission for.
    local mode_id = M.mode_id(w.profile, opts.mode)
    if mode_id then
      if w.turn.cancelled then return nil, "cancelled" end
      local ok_mode, moerr = client:set_mode(sid, mode_id)
      store.event(w.id, "stderr", ok_mode and "teia: agent mode: " .. mode_id
        or util.utf8(util.oneline(("teia: agent mode %s not applied: %s"):format(mode_id, tostring(moerr)), 500)))
    end

    local session_model = extract_session_model(session_res)
    local model_applied = false
    if opts.model then
      if w.turn.cancelled then return nil, "cancelled" end
      local ok_m, merr = client:set_model(sid, opts.model)
      if not ok_m then return nil, merr or "failed to set the ACP model" end
      model_applied = true
    end
    if opts.effort then
      if w.turn.cancelled then return nil, "cancelled" end
      local level, eerr = client:set_effort(sid, opts.effort)
      store.event(w.id, "stderr", level and "teia: effort: " .. level
        or util.utf8(util.oneline(("teia: effort %s not applied: %s"):format(tostring(opts.effort), tostring(eerr)), 500)))
      w.effort = effort.record(w.profile, opts.model, level)
      store.set_task_effort(w.id, w.effort)
    end
    if not model_applied and session_model and session_model ~= w.seen_model then
      w.seen_model = session_model
      result.model = session_model
      store.set_task_model(w.id, session_model)
    end

    if w.turn.cancelled then return nil, "cancelled" end
    return client:prompt(sid, opts.prompt, {
      turn = w.turn,
      cancel_grace = opts.cancel_grace,
      -- Any update is a sign of life: a long tool may send only kinds teia does not read.
      on_any_update = function()
        w.heard = core.hrtime()
        if w.subwatch then w.subwatch:parent() end
      end,
      on_config = function(config)
        if config.model == w.seen_model then return end
        w.seen_model = config.model
        result.model = config.model
        store.set_task_model(w.id, config.model)
      end,
      on_text = function(s)
        chunks[#chunks + 1] = s
        emit_acp({ id = "acp-response", kind = "text", title = "response", detail = s, input = s, append = true, status = "done" })
      end,
      on_tool = function(ev)
        -- An update may carry only the result: keep the name and input of its first event.
        local state = w.acp_tools[ev.id]
        if not state then
          state = {}
          w.acp_tools[ev.id] = state
        end
        if ev.title then state.title = ev.title end
        if ev.input ~= nil and ev.input ~= core.null then state.input = ev.input end
        if ev.output ~= nil and ev.output ~= core.null then state.output = ev.output end
        state.status = ev.status or state.status
        emit_acp({
          id = ev.id,
          kind = map_acp_kind(ev.kind),
          title = ev.title,
          detail = acp_tool_detail(ev.input, ev.title),
          input = ev.input,
          output = acp_tool_output(ev.output, ev.content),
          status = map_acp_status(ev.status),
          subagent_title = state.title,
          subagent_input = state.input,
          subagent_output = state.output,
        })
      end,
      on_permission = function(params)
        w.heard = core.hrtime()
        if w.subwatch then w.subwatch:parent() end
        if opts.mode == "edit" then return true end
        local tc = type(params) == "table" and type(params.toolCall) == "table" and params.toolCall or nil
        local kind = (tc and tc.kind) or (type(params) == "table" and params.kind) or nil
        return READ_ONLY_KINDS[kind] == true
      end,
    })
  end

  future.go(function()
    local res, err = run_acp()
    w.ended = true
    release(w)
    if res then
      result.text = res.text or table.concat(chunks)
      if type(res.usage) == "table" then
        local u = res.usage
        local tin = tonumber(u.inputTokens or u.input_tokens or u.prompt_tokens or u.input)
        local tout = tonumber(u.outputTokens or u.output_tokens or u.completion_tokens or u.output)
        if tin or tout then
          result.usage = { input = tin, output = tout }
        end
      end
    elseif #chunks > 0 then
      result.text = table.concat(chunks)
    end
    if stop_reason then
      result.status = stop_reason
      result.error = "stopped by teia: " .. stop_reason
    elseif w.turn.cancelled or err == "cancelled" or (res and res.stop_reason == "cancelled") then
      result.status = "cancelled"
      result.error = w.why or "cancelled"
    elseif not res then
      result.status = "failed"
      result.error = tostring(err or "ACP prompt failed")
    else
      result.status = "succeeded"
    end
    finish(w, result)
    pump()
  end):on_done(function(f)
    w.ended = true
    if not f.value[1] then
      fail(w, f.value[2])
      pump()
    end
  end)
end

local function begin(w)
  store.start_task(w.id)
  local run = w.opts.acp and launch_acp or launch
  if w.opts.mode ~= "edit" then return run(w) end
  future.go(function()
    local before = changes.snapshot(w.opts.cwd)
    if w.result then -- cancelled meanwhile
      if before then changes.discard(before) end
      release(w)
    else
      w.before = before
      run(w)
    end
    pump()
  end):on_done(function(f)
    if not f.value[1] then
      fail(w, f.value[2])
      pump()
    end
  end)
end

local function start(w)
  running, w.slot = running + 1, true
  w.status = "running"
  local ok, err = pcall(begin, w)
  if ok then return end
  -- Raised after the result was stored (a callback of the future, say): not a failure to start.
  if w.result then
    release(w)
    error(err, 0)
  end
  fail(w, err)
end

function pump()
  while running < M.max_parallel and queue[1] and not core.stopping() do
    local w = table.remove(queue, 1)
    if not w.result then start(w) end
  end
end

-- The message for a name that is not an agent. Models often give a provider's name.
function M.unknown_agent(agent)
  local installed = {}
  for _, a in ipairs(M.available()) do installed[#installed + 1] = a.name end
  local list = #installed > 0 and table.concat(installed, ", ") or "(none installed)"
  if agent == nil or agent == "" then return "agent is required; available agents: " .. list end
  agent = tostring(agent)
  local lower = agent:lower()
  local ok, providers = pcall(require("teia.config").providers)
  for _, p in ipairs(ok and profiles.aranha and providers or {}) do
    if p.name:lower() == lower then
      return ('%s is a provider, not an agent: use agent "aranha" with model "%s/<model>" (list_models provider="%s" lists them)')
        :format(agent, p.name, p.name)
    end
  end
  local close = ""
  for _, name in ipairs(installed) do
    if util.near(name:lower(), lower, #lower > 4 and 2 or 1) then close = "; did you mean " .. name .. "?"; break end
  end
  return ("unknown agent: %s (available: %s)%s"):format(agent, list, close)
end

-- Whether a level answers a question of an agent. Without a rule of its own (auto_approve), what an agent
-- still asks with its edits accepted is outside the project or protected: only "full" allows it.
function M.auto_answer(approvals, q, level, cwd)
  if type(approvals.auto_approve) == "function" then return approvals.auto_approve(q, level, cwd) == true end
  return level == "full" or level == "commands" and q.kind == "cmd"
end

-- Whether a worker with these options can ask in the middle of its work. A command replaced in the
-- configuration may not know about questions, so it is tried once.
function M.can_ask(profile, o)
  local a = profile and profile.approvals
  if not M.interactive or o.acp or type(a) ~= "table" or type(a.read) ~= "function" then return false end
  if o.mode ~= "edit" and not a.read_mode then return false end
  if profile.asks == nil then
    local ok, cmd = pcall(profile.command, { prompt = "x", mode = "edit", ask = "edits", cwd = o.cwd })
    profile.asks = ok and cmd.approvals == true
    if ok and type(cmd.cleanup) == "function" then pcall(cmd.cleanup) end
  end
  return profile.asks
end

-- Fills in and checks the options without starting anything. Fails with a clear message.
-- starting: the command is about to run, so it may have what M.spawn removes at the end.
function M.validate(agent, opts, starting)
  local profile = profiles[agent]
  if not profile then error(M.unknown_agent(agent), 0) end
  local o = {}
  for k, v in pairs(profile.defaults or {}) do o[k] = v end
  for k, v in pairs(opts or {}) do o[k] = v end
  if not (opts and opts.effort) then
    -- Over ACP the session tells the levels of its model.
    o.effort = (o.acp == true and effort.wanted or effort.resolve)(agent, profile, effort.model_of(agent, profile, o.model))
  end
  o.mode = o.mode or "read"
  if not MODES[o.mode] then error('mode must be "read" or "edit"', 0) end
  if type(o.prompt) ~= "string" or o.prompt == "" then error("prompt is required", 0) end
  o.cwd = o.cwd or core.cwd()
  if o.timeout == nil then o.timeout = 1800 end -- `false` disables it
  if o.idle_timeout == nil then o.idle_timeout = 600 end
  if o.quiet == nil then o.quiet = M.QUIET end -- only a warning
  if o.subagent_idle_cap == nil then o.subagent_idle_cap = 3600 end
  if opts and not valid_grace(opts.cancel_grace) then error("cancel_grace must be a number >= 0 or false", 0) end
  if not valid_grace(o.cancel_grace) then o.cancel_grace = nil end -- from a profile: unset
  if not valid_grace(o.subagent_idle_cap) then error("subagent_idle_cap must be a number >= 0 or false", 0) end
  if o.acp ~= nil and type(o.acp) ~= "boolean" then error("acp must be a boolean", 0) end
  if o.acp == true then
    if type(profile.acp) ~= "table" or type(profile.acp[1]) ~= "string" or profile.acp[1] == "" then
      error("agent " .. agent .. " does not support ACP", 0)
    end
    if o.max_cost_usd then
      error(agent .. " over ACP has no cost limit (max_cost_usd)", 0)
    end
    -- command(opts), where a profile refuses what it cannot guarantee, does not run over ACP.
    if o.mode == "read" and profile.no_read_only then
      error(agent .. ' has no read-only mode over ACP; use mode = "edit"', 0)
    end
    return o, profile, nil
  end
  o.ask = starting and M.can_ask(profile, o) and "edits" or nil
  return o, profile, profile.command(o)
end

function M.spawn(agent, opts)
  local o, profile, command = M.validate(agent, opts, true)
  local w = setmetatable({
    agent = agent, profile = profile, opts = o, status = "queued",
    seen_model = o.model, effort = effort.record(profile, o.model, o.effort),
    command = command, future = future.new(),
    activity = {}, activity_by_id = {},
    subagent_entries = {}, subagent_by_id = {},
    questions = {}, waited = 0, cleanup = command and command.cleanup,
  }, Worker)
  w.id = store.create_task({ agent = agent, model = o.model, effort = w.effort, mode = o.mode, cwd = o.cwd, prompt = o.prompt, chat = o.chat, by_user = o.by_user, acp = o.acp, delivered = o.delivered })
  M.live[w.id] = w
  queue[#queue + 1] = w
  pump()
  return w
end

function M.activity(id)
  return (M.live[id] and M.live[id].activity) or (recent[id] and recent[id].activity) or nil
end

local REPLAY_SEP = { ["-"] = true, ["_"] = true, [":"] = true }

local function resolve_replay_profile(agent_name)
  local exact = profiles[agent_name]
  if exact then return exact end
  if type(agent_name) ~= "string" then return nil end
  local best, best_len = nil, 0
  for k, p in pairs(profiles) do
    if p.on_line and #agent_name > #k and #k > best_len
      and agent_name:sub(1, #k) == k
      and REPLAY_SEP[agent_name:sub(#k + 1, #k + 1)] then
      best, best_len = p, #k
    end
  end
  return best
end

local function replay_lines(profile, lines)
  local fake = { activity = {}, activity_by_id = {} }
  local r = {}
  local function emit(ev) record_activity(fake, ev) end
  local has_acp = false
  for _, line in ipairs(lines or {}) do
    local ev = type(line) == "string" and line:sub(1, 1) == "{" and core.json_decode(line)
    if type(ev) == "table" and type(ev.acp_activity) == "table" then
      has_acp = true
      record_activity(fake, ev.acp_activity)
    elseif profile and profile.on_line then
      pcall(profile.on_line, line, r, emit)
    end
  end
  return fake.activity, has_acp
end

function M.replay_activity(agent_name, lines)
  local profile = resolve_replay_profile(agent_name)
  local activity, has_acp = replay_lines(profile, lines)
  if has_acp or (profile and profile.on_line) then return activity end
  if profile then return nil end
  for _, name in ipairs(M.names()) do
    local p = profiles[name]
    if p and p.on_line then
      local detected = replay_lines(p, lines)
      if #detected > 0 then return detected end
    end
  end
  return nil
end

function M.forget(id)
  if not recent[id] then return end
  recent[id] = nil
  for i = #recent_order, 1, -1 do
    if recent_order[i] == id then table.remove(recent_order, i) end
  end
end

function M.live_diff(id)
  local w = M.live[id]
  if not w or not w.before or w.result then return nil end
  if not w.peeking and (not w.peek_at or core.hrtime() - w.peek_at >= PEEK_MS) and not core.stopping() then
    w.peeking = true
    w.peek_at = core.hrtime()
    future.go(function()
      local s, d = changes.peek(w.before)
      if s then w.live_changes, w.live_diff = s, d end
    end):on_done(function()
      w.peeking = false
    end)
  end
  return w.live_changes, w.live_diff
end

-- Without timeout: returns the result. When the timeout expires: nil, "timeout" (the worker goes on).
function Worker:wait(timeout)
  if self.future:wait_done(timeout) then return self.result end
  return nil, "timeout"
end

-- The user's answer to one of w.questions. unlimited: also lifts the step limit it is about.
-- Returns false if it is no longer open.
function Worker:answer(id, allow, unlimited)
  for i, q in ipairs(self.questions) do
    if q.id == id then
      drop_question(self, i)
      store.event(self.id, "stderr", ("teia: %s by the user: %s"):format(allow and "allowed" or "denied", util.oneline(q.text, 300)))
      self.proc:write(self.profile.approvals.answer(q.request, allow, nil, allow and q.limit and unlimited or nil))
      return true
    end
  end
  return false
end

-- Seconds since the last output, or nil if it is not running or waits for the user.
function Worker:silence()
  return (self.proc or self.turn) and not self.result and not self.asked_at and (core.hrtime() - self.heard) / 1000 or nil
end

-- why: what the result says, if not that teia stopped it.
function Worker:cancel(why)
  if self.result then return false end
  self.why = why
  if self.proc then return self.proc:kill() end
  if self.turn then
    self.turn:cancel()
    return true
  end
  finish(self, { status = "cancelled", error = why or "cancelled before starting" })
  return true
end

-- When teia exits, tasks that never started need a final state too.
function M.cancel_queued()
  for _, w in pairs(M.live) do
    if not w.proc and not w.turn and not w.result then
      finish(w, { status = "cancelled", error = "teia exited before it started" })
    end
  end
  queue = {}
end

-- Cancels every live worker on exit and records the cancelled state synchronously: the scheduler stops
-- right after, so exit callbacks (the ones of ACP children too) never run and the row would be left
-- 'running'. 'interrupted' is only what store.reap writes for a teia that crashed.
function M.cancel_all(reason)
  M.cancel_queued()
  local why = reason or "teia exited"
  local live = {}
  for _, w in pairs(M.live) do live[#live + 1] = w end
  for _, w in ipairs(live) do
    if not w.result then
      w:cancel(why)
      if not w.result then
        finish(w, { status = "cancelled", error = why })
      end
    end
  end
end

return M
