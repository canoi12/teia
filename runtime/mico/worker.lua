-- Workers: an external agent running one task in a child process.
local changes = require("mico.changes")
local core = require("mico.core")
local future = require("mico.future")
local store = require("mico.store")
local util = require("mico.util")

local M = { max_parallel = 4, live = {} } -- live: id -> worker that did not finish yet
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

-- Agent from the configuration: profile fields on one side, the rest are spawn defaults.
local PROFILE = { bin = true, description = true, command = true, on_line = true, models = true, parse_models = true,
  usage = true, parse_usage = true, acp = true }
local META = { name = true, enabled = true }
local function build_profile(name, conf)
  assert(type(name) == "string" and name ~= "", "invalid agent name")
  local profile = { defaults = {} }
  for k, v in pairs(conf) do
    if PROFILE[k] then profile[k] = v elseif not META[k] then profile.defaults[k] = v end
  end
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

-- Agents whose binary exists on this machine.
function M.available()
  local out = {}
  for _, name in ipairs(M.names()) do
    local p = profiles[name]
    if not p.bin or util.which(p.bin) then out[#out + 1] = { name = name, description = p.description, bin = p.bin, defaults = p.defaults } end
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

-- The answer is stored first: comparing files may take a while, and mico may stop meanwhile.
local function finish(w, result)
  if w.result then return end
  result.id, result.agent = w.id, w.agent
  result.model = (type(result.model) == "string" and result.model ~= "" and result.model) or w.seen_model or w.opts.model
  result.ok = result.status == "succeeded"
  result.duration = w.started and (core.hrtime() - w.started) / 1000 or 0
  w.status, w.result = result.status, result
  store.end_task(w.id, result)
  if not w.before or core.stopping() then return resolve(w) end
  future.go(function()
    result.changes, result.diff = changes.since(w.before)
    if result.changes then store.set_changes(w.id, result.changes, result.diff) end
  end):on_done(function() resolve(w) end)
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

local function launch(w)
  local profile, opts = w.profile, w.opts
  local result, plain, errtail = {}, {}, ""
  local parse_error
  local function emit(ev) record_activity(w, ev) end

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
    end
    if opts.on_line then
      local ok, err = pcall(opts.on_line, line)
      if not ok then io.stderr:write("mico: on_line: ", tostring(err), "\n") end
    end
  end)
  local on_err, flush_err = util.line_splitter(function(line)
    store.event(w.id, "stderr", line)
    errtail = (errtail .. line .. "\n"):sub(-STDERR_TAIL)
  end)

  local cmd = w.command
  w.started = core.hrtime()
  w.heard = w.started
  local proc, err = core.process({
    argv = cmd.argv, stdin = cmd.stdin, env = cmd.env, cwd = opts.cwd,
    timeout_ms = opts.timeout and opts.timeout * 1000,
    idle_ms = opts.idle_timeout and opts.idle_timeout * 1000,
    max_output = opts.max_output,
    on_stdout = function(s) w.heard = core.hrtime(); on_out(s) end,
    on_stderr = function(s) w.heard = core.hrtime(); on_err(s) end,
    on_exit = function(code, signal, reason)
      flush_out(); flush_err()
      running = running - 1
      result.exit_code = code
      if not profile.on_line then result.text = table.concat(plain, "\n") end
      if reason then
        result.status = reason
        result.error = reason == "cancelled" and w.why or "stopped by mico: " .. reason
      else
        if signal ~= 0 then
          result.error = "process killed by signal " .. signal
        elseif parse_error then
          result.error = parse_error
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
    running = running - 1
    return finish(w, { status = "failed", error = err })
  end
  w.proc = proc
end

local function start(w)
  running = running + 1
  w.status = "running"
  store.start_task(w.id)
  if w.opts.mode ~= "edit" then return launch(w) end
  future.go(function()
    local before = changes.snapshot(w.opts.cwd)
    if w.result then -- cancelled meanwhile
      if before then changes.discard(before) end
      running = running - 1
    else
      w.before = before
      launch(w)
    end
    pump()
  end):on_done(function(f)
    if not f.value[1] then finish(w, { status = "failed", error = tostring(f.value[2]) }) end
  end)
end

function pump()
  while running < M.max_parallel and queue[1] and not core.stopping() do
    local w = table.remove(queue, 1)
    if not w.result then start(w) end
  end
end

-- Fills in and checks the options without starting anything. Fails with a clear message.
function M.validate(agent, opts)
  local profile = profiles[agent]
  if not profile then
    error(("unknown agent: %s (available: %s)"):format(tostring(agent), table.concat(M.names(), ", ")), 0)
  end
  local o = {}
  for k, v in pairs(profile.defaults or {}) do o[k] = v end
  for k, v in pairs(opts or {}) do o[k] = v end
  o.mode = o.mode or "read"
  if not MODES[o.mode] then error('mode must be "read" or "edit"', 0) end
  if type(o.prompt) ~= "string" or o.prompt == "" then error("prompt is required", 0) end
  o.cwd = o.cwd or core.cwd()
  if o.timeout == nil then o.timeout = 1800 end -- `false` disables it
  if o.idle_timeout == nil then o.idle_timeout = 600 end
  if o.quiet == nil then o.quiet = M.QUIET end -- only a warning
  return o, profile, profile.command(o)
end

function M.spawn(agent, opts)
  local o, profile, command = M.validate(agent, opts)
  local w = setmetatable({
    agent = agent, profile = profile, opts = o, status = "queued",
    seen_model = o.model,
    command = command, future = future.new(),
    activity = {}, activity_by_id = {},
  }, Worker)
  w.id = store.create_task({ agent = agent, model = o.model, mode = o.mode, cwd = o.cwd, prompt = o.prompt, chat = o.chat, by_user = o.by_user })
  M.live[w.id] = w
  queue[#queue + 1] = w
  pump()
  return w
end

function M.activity(id)
  return (M.live[id] and M.live[id].activity) or (recent[id] and recent[id].activity) or nil
end

function M.replay_activity(agent_name, lines)
  local profile = profiles[agent_name]
  if not profile or not profile.on_line then return nil end
  local fake = { activity = {}, activity_by_id = {} }
  local r = {}
  local function emit(ev) record_activity(fake, ev) end
  for _, line in ipairs(lines or {}) do
    pcall(profile.on_line, line, r, emit)
  end
  return fake.activity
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

-- Seconds since the last output, or nil if it is not running.
function Worker:silence()
  return self.proc and not self.result and (core.hrtime() - self.heard) / 1000 or nil
end

-- why: what the result says, if not that mico stopped it.
function Worker:cancel(why)
  if self.result then return false end
  self.why = why
  if self.proc then return self.proc:kill() end
  finish(self, { status = "cancelled", error = why or "cancelled before starting" })
  return true
end

-- When mico exits, tasks that never started need a final state too.
function M.cancel_queued()
  for _, w in pairs(M.live) do
    if not w.proc and not w.result then finish(w, { status = "cancelled", error = "mico exited before it started" }) end
  end
  queue = {}
end

return M
