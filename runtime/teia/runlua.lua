-- Outer side of run_lua: starts the isolated process and serves its requests.
-- Everything from the child is untrusted and goes through the same rules as the tools.
local core = require("teia.core")
local delegation = require("teia.delegation")
local files = require("teia.files")
local future = require("teia.future")
local models = require("teia.models")
local skills = require("teia.skills")
local util = require("teia.util")
local worker = require("teia.worker")

local M = {}
local MAX_SPAWNS, MAX_REQUESTS, MAX_PRINTS, MAX_PRINT, MAX_TEXT = 32, 20000, 500, 24000, 1024 * 1024
local TIMEOUT = 3600
local LUA_HINT = "Hint: read @skills/lua/SKILL.md for Lua 5.1 / LuaJIT syntax and sandbox specifics."

local function str(v, name, optional)
  if type(v) == "string" or (optional and (v == nil or v == core.null)) then return v ~= core.null and v or nil end
  error(name .. " must be a string", 0)
end

-- job = { code, args = table?, test = string?, timeout = seconds?, allow = list? }; see sandbox.lua.
-- job.allow: only the named methods may be called; an empty list is a pure script (no capability at all).
-- nil keeps every default method. Print, timer and the final notice are never part of it.
-- job.workflow = { methods }: also gives the script `flow` (service/workflows.lua), whose requests go to methods.
-- job.before_spawn(request), job.after_authorize(plan): called for each worker; either may refuse it.
-- Returns { ok, output, value, error }.
function M.run(job, ctx)
  if type(job) == "string" then job = { code = job } end
  local limit = job.timeout or TIMEOUT
  local done = future.new()
  local out, out_size, spawned, requests, prints = {}, 0, 0, 0, 0
  local workers, proc, closed = {}, nil, false
  local stderr = ""

  local function reply(msg)
    if closed then return end
    local s = core.json_encode(msg)
    if not s then s = core.json_encode({ id = msg.id, error = "answer has no JSON representation" }) end
    proc:write(s .. "\n")
  end
  local function finish(r)
    if closed then return end
    closed = true
    proc:kill()
    for _, w in pairs(workers) do w:cancel() end -- whatever the script left running
    if out_size > MAX_PRINT then out[#out + 1] = "[output cut]" end
    r.output = table.concat(out, "\n")
    done:resolve(r)
  end

  local methods = {}
  function methods.read(a)
    local path = str(a.path, "path")
    if path == "@skills" or path:sub(1, 8) == "@skills/" then return skills.read(path) end
    return util.utf8(files.read(files.resolve(path, ctx)))
  end
  function methods.list(a) return core.json_array(files.list(files.resolve(str(a.path, "path", true), ctx))) end
  function methods.find(a)
    return core.json_array((files.find(str(a.name, "name"), files.resolve(str(a.path, "path", true), ctx), ctx, 5000)))
  end
  function methods.search(a)
    return core.json_array((files.search(str(a.query, "query"), {
      root = files.resolve(str(a.path, "path", true), ctx), name = str(a.name, "name", true),
      ignore_case = a.ignore_case == true, limit = 5000, max_bytes = MAX_TEXT,
    }, ctx)))
  end
  function methods.agents()
    local list = {}
    for i, a in ipairs(worker.available()) do list[i] = { name = a.name, description = a.description } end
    return core.json_array(list)
  end
  function methods.models(a)
    local agent = str(a.agent, "agent", true)
    local provider = str(a.provider, "provider", true)
    local query = str(a.query, "query", true)
    local res = models.list({
      agent = agent, provider = provider, query = query,
      refresh = a.refresh == true, turn = ctx.turn,
    })
    if (not agent or agent == "") and (not provider or provider == "") then
      res.providers = core.json_array(res.providers)
      res.agents = core.json_array(res.agents)
      return res
    end
    return core.json_array(res)
  end
  function methods.spawn(a)
    if job.test then error("tests cannot start agents; replace teia.spawn with a stub", 0) end
    if spawned >= MAX_SPAWNS then error(("limit of %d workers per script"):format(MAX_SPAWNS), 0) end
    spawned = spawned + 1
    if job.before_spawn then job.before_spawn(a) end
    local o = delegation.plan(delegation.requests({ a }, ctx)[1], ctx)
    if not delegation.authorize(o, ctx) then
      error(o.mode == "edit" and "the user did not authorize the edit" or "the user did not authorize the delegation", 0)
    end
    if job.after_authorize then job.after_authorize(o) end
    if closed then error("the script has ended", 0) end
    local w = delegation.start(o, ctx)
    workers[w.id] = w
    reply({ worker = w.id }) -- before the answer: the child already knows the worker when it resumes
    w.future:on_done(function()
      local r = w.result
      local text, was_cut = util.cut(r.text or "", MAX_TEXT)
      reply({ worker = w.id, result = {
        id = r.id, agent = r.agent, ok = r.ok, status = r.status, duration = r.duration, cost_usd = r.cost_usd, cost_estimated = r.cost_estimated,
        effort = r.effort, requests = r.requests,
        text = r.text and util.utf8(text) or nil, truncated = was_cut or nil, error = r.error and util.utf8(r.error),
      } })
    end)
    return w.id
  end
  function methods.cancel(a)
    local w = workers[a.task]
    return w ~= nil and w:cancel() or false
  end

  for name, fn in pairs(job.workflow and job.workflow.methods or {}) do methods[name] = fn end

  -- The trusted side decides: a method that is not named never runs, whatever the child asked for.
  local allowed
  if type(job.allow) == "table" then
    allowed = {}
    for k, v in pairs(job.allow) do
      if type(k) == "number" and type(v) == "string" then allowed[v] = true
      elseif type(k) == "string" and v == true then allowed[k] = true end
    end
  end

  local function handle(line)
    if closed then return end
    local msg = core.json_decode(line)
    if type(msg) ~= "table" then return finish({ error = "the isolated process sent an invalid message" }) end
    if msg.m == "print" then
      prints = prints + 1
      if prints > MAX_PRINTS then return finish({ error = "the script printed too many times" }) end
      local s = tostring(msg.text)
      if out_size <= MAX_PRINT then out[#out + 1] = (util.cut(s, MAX_PRINT - out_size)) end
      out_size = out_size + #s + 1
      return
    elseif msg.m == "done" then
      if type(msg.error) == "string" then return finish({ error = msg.error, syntax = msg.syntax == true }) end
      return finish({ ok = true, value = type(msg.value) == "string" and msg.value or nil })
    end
    requests = requests + 1
    if requests > MAX_REQUESTS then return finish({ error = "the script made too many requests" }) end
    if type(msg.id) ~= "number" then return end
    if msg.m == "timer" then
      local ms = math.max(0, math.min(tonumber(msg.ms) or 0, TIMEOUT * 1000))
      return core.timer(ms, function() reply({ id = msg.id }) end)
    end
    if allowed and not allowed[msg.m] then
      return reply({ id = msg.id, error = "this script may not call " .. util.oneline(tostring(msg.m), 60) })
    end
    local fn = methods[msg.m]
    if not fn then return reply({ id = msg.id, error = "unknown request" }) end
    -- In its own coroutine: it can wait for approval without holding up other requests.
    future.go(fn, type(msg.args) == "table" and msg.args or {}):on_done(function(f)
      if f.value[1] then reply({ id = msg.id, value = f.value[2] })
      else reply({ id = msg.id, error = util.utf8(tostring(f.value[2])) }) end
    end)
  end

  local on_out = util.line_splitter(handle)
  local err
  proc, err = core.process({
    argv = { assert(core.exepath()), "--sandbox" }, stdin = true, clean_env = true,
    cwd = util.is_windows and util.tmpdir() or "/",
    env = { TZ = os.getenv("TZ"), TEIA_RUNTIME = core.runtime,
      ASAN_OPTIONS = os.getenv("ASAN_OPTIONS") and "detect_leaks=0" },
    timeout_ms = limit * 1000,
    on_stdout = on_out,
    on_stderr = function(s) stderr = (stderr .. s):sub(-2000) end,
    on_exit = function(exit, signal, reason)
      if closed then return end
      local why = reason == "timeout" and ("the script ran for more than %d seconds"):format(limit)
        or reason and "stopped: " .. reason
        or (signal == 24 or signal == 9) and "the script used too much CPU (infinite loop?)"
        or "the isolated process ended early" .. (stderr ~= "" and ": " .. stderr or (" (code %d, signal %d)"):format(exit, signal))
      finish({ error = why })
    end,
  })
  if not proc then return { error = err, output = "" } end
  proc:write(core.json_encode({ code = util.utf8(job.code), args = job.args, workflow = job.workflow and true or nil,
    test = job.test and util.utf8(job.test) }) .. "\n")
  local off = ctx.turn:on_cancel(function() finish({ error = "cancelled by the user" }) end)
  future.wait(done)
  off()
  return done.value or { error = "teia is stopping", output = "" }
end

-- What the model sees of a result. Raises on failure.
function M.text(r, max)
  max = max or MAX_PRINT
  local parts = {}
  -- Printed lines and the return value share max; each may use what the other leaves.
  local half = math.floor(max / 2)
  local for_value = math.max(half, max - #r.output)
  if r.output ~= "" then
    local out, was_cut = util.cut(r.output, max - math.min(r.value and #r.value or 0, half))
    parts[#parts + 1] = out .. (was_cut and "\n[output cut]" or "")
  end
  if r.value then
    local v, was_cut = util.cut(r.value, for_value)
    parts[#parts + 1] = "[return value]\n" .. v .. (was_cut and "\n[cut]" or "")
  end
  if not r.ok then
    parts[#parts + 1] = r.error
    if r.syntax then parts[#parts + 1] = LUA_HINT end
    error(table.concat(parts, "\n"), 0)
  end
  return #parts > 0 and table.concat(parts, "\n") or "(the script finished without printing anything)"
end

return M
