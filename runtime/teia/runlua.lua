-- Outer side of run_lua: starts the isolated process and serves its requests.
-- Everything from the child is untrusted and goes through the same rules as the tools.
local core = require("teia.core")
local delegation = require("teia.delegation")
local files = require("teia.files")
local future = require("teia.future")
local models = require("teia.models")
local policy = require("teia.policy")
local util = require("teia.util")
local worker = require("teia.worker")

local M = {}
local MAX_SPAWNS, MAX_REQUESTS, MAX_PRINTS, MAX_PRINT, MAX_TEXT = 32, 20000, 500, 24000, 1024 * 1024
local TIMEOUT = 3600

local function str(v, name, optional)
  if type(v) == "string" or (optional and (v == nil or v == core.null)) then return v ~= core.null and v or nil end
  error(name .. " must be a string", 0)
end

-- job = { code, args = table?, test = string?, timeout = seconds? }; see sandbox.lua.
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
  function methods.read(a) return util.utf8(files.read(files.resolve(str(a.path, "path"), ctx))) end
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
    local o = delegation.plan(a, ctx)
    local cap = o.mode == "edit" and "delegate_edit" or "delegate_read"
    local decision = policy.decide_for(ctx, cap, o.mode == "edit" and "ask" or "allow")
    if decision == "deny" then
      error(("policy denies %s: cannot spawn %s in %s mode"):format(cap, o.agent, o.mode), 0)
    end
    if ctx.policy == nil then
      if not delegation.authorize(o, ctx) then error("the user did not authorize the edit", 0) end
    elseif decision == "ask" then
      if o.mode == "edit" then
        if not delegation.authorize(o, ctx) then error("the user did not authorize the edit", 0) end
      else
        delegation.authorize(o, ctx)
        if not ctx.approve(("Allow %s to read in %s?\n%s"):format(o.agent, o.cwd, o.prompt), "read") then
          error("the user did not authorize the delegation", 0)
        end
      end
    else
      o.cwd = files.resolve(o.cwd, ctx, "Delegate to " .. o.agent .. " in")
      if files.own(o.cwd, ctx) then error("agents cannot work in your own directory; write there with write_own_file", 0) end
    end
    if closed then error("the script has ended", 0) end
    local w = delegation.start(o, ctx)
    workers[w.id] = w
    reply({ worker = w.id }) -- before the answer: the child already knows the worker when it resumes
    w.future:on_done(function()
      local r = w.result
      local text, was_cut = util.cut(r.text or "", MAX_TEXT)
      reply({ worker = w.id, result = {
        id = r.id, agent = r.agent, ok = r.ok, status = r.status, duration = r.duration, cost_usd = r.cost_usd,
        text = r.text and util.utf8(text) or nil, truncated = was_cut or nil, error = r.error and util.utf8(r.error),
      } })
    end)
    return w.id
  end
  function methods.cancel(a)
    local w = workers[a.task]
    return w ~= nil and w:cancel() or false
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
      if type(msg.error) == "string" then return finish({ error = msg.error }) end
      return finish({ ok = true, value = type(msg.value) == "string" and msg.value or nil })
    end
    requests = requests + 1
    if requests > MAX_REQUESTS then return finish({ error = "the script made too many requests" }) end
    if type(msg.id) ~= "number" then return end
    if msg.m == "timer" then
      local ms = math.max(0, math.min(tonumber(msg.ms) or 0, TIMEOUT * 1000))
      return core.timer(ms, function() reply({ id = msg.id }) end)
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
    env = { TZ = os.getenv("TZ"), TEIA_RUNTIME = os.getenv("TEIA_RUNTIME"), MICO_RUNTIME = os.getenv("MICO_RUNTIME"),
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
  proc:write(core.json_encode({ code = util.utf8(job.code), args = job.args, test = job.test and util.utf8(job.test) }) .. "\n")
  local off = ctx.turn:on_cancel(function() finish({ error = "cancelled by the user" }) end)
  done:wait_done()
  off()
  return done.value
end

-- What the model sees of a result. Raises on failure.
function M.text(r)
  local parts = {}
  if r.output ~= "" then parts[#parts + 1] = r.output end
  if r.value then
    local v, was_cut = util.cut(r.value, 24000)
    parts[#parts + 1] = "[return value]\n" .. v .. (was_cut and "\n[cut]" or "")
  end
  if not r.ok then
    parts[#parts + 1] = r.error
    error(table.concat(parts, "\n"), 0)
  end
  return #parts > 0 and table.concat(parts, "\n") or "(the script finished without printing anything)"
end

return M
