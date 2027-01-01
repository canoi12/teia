-- Outer side of run_lua: starts the isolated process and serves its requests.
-- Everything from the child is untrusted and goes through the same rules as the tools.
local bots = require("teia.bots")
local core = require("teia.core")
local delegation = require("teia.delegation")
local files = require("teia.files")
local future = require("teia.future")
local models = require("teia.models")
local outline = require("teia.outline")
local policy = require("teia.policy")
local skills = require("teia.skills")
local symbols = require("teia.symbols")
local tools_code = require("teia.tools_code")
local util = require("teia.util")
local worker = require("teia.worker")

local M = {}
local MAX_SPAWNS, MAX_REQUESTS, MAX_PRINTS, MAX_PRINT, MAX_TEXT = 32, 20000, 500, 24000, 1024 * 1024
local MAX_OUTLINE_BYTES, MAX_CONTEXT = 512 * 1024, 8
local TIMEOUT = 3600
local LUA_HINT = "Hint: read @skills/lua/SKILL.md for Lua 5.1 / LuaJIT syntax and sandbox specifics."

local extra_methods = {}
local RESERVED = {
  read = true, list = true, find = true, search = true, outline = true, symbols = true,
  edit = true, write = true, edit_batch = true, exec = true, agents = true, models = true,
  spawn = true, cancel = true, timer = true, print = true, done = true,
}

function M.register_method(name, fn)
  assert(type(name) == "string" and name:match("^[%w_]+$") and not RESERVED[name], "invalid or reserved method name")
  assert(type(fn) == "function", "method must be a function")
  extra_methods[name] = fn
end

function M.unregister_method(name)
  extra_methods[name] = nil
end

local function strip_nulls(t)
  if type(t) ~= "table" then return t end
  local out = {}
  for k, v in pairs(t) do
    if v ~= core.null then out[k] = type(v) == "table" and strip_nulls(v) or v end
  end
  return out
end
M.strip_nulls = strip_nulls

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

  local function check_code_op()
    if job.test then error("tests cannot modify files or run commands", 0) end
    if job.workflow then error("workflows cannot modify files or run commands directly; use teia.spawn inside flow.step", 0) end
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
    local query, queries
    if a.query ~= nil and a.query ~= core.null and a.queries ~= nil and a.queries ~= core.null then
      error("pass either query or queries, not both", 0)
    end
    if (a.query == nil or a.query == core.null) and (a.queries == nil or a.queries == core.null) then
      error("query or queries is required", 0)
    end
    if a.queries ~= nil and a.queries ~= core.null then
      if type(a.queries) ~= "table" or #a.queries == 0 then error("queries must be a non-empty array of strings", 0) end
      if #a.queries > 16 then error("queries supports at most 16 terms", 0) end
      local n, kcount = #a.queries, 0
      for k, v in pairs(a.queries) do
        kcount = kcount + 1
        if type(k) ~= "number" or k < 1 or k > n or k ~= math.floor(k) then
          error("queries must be an array of non-empty strings", 0)
        end
        if type(v) ~= "string" or v == "" then
          error("queries must contain only non-empty strings", 0)
        end
      end
      if kcount ~= n then error("queries must be an array of non-empty strings", 0) end
      queries = a.queries
    else
      query = str(a.query, "query")
      if query == "" then error("query must not be empty", 0) end
    end
    local context = 0
    if a.context ~= nil and a.context ~= core.null then
      if type(a.context) ~= "number" or a.context ~= math.floor(a.context) or a.context < 0 then
        error(("context must be an integer from 0 to %d"):format(MAX_CONTEXT), 0)
      end
      context = math.min(MAX_CONTEXT, a.context)
    end
    local count = a.count == true
    if count and context > 0 then error("count and context cannot be used together", 0) end
    local limit = 5000
    if a.limit ~= nil and a.limit ~= core.null then
      if type(a.limit) ~= "number" or a.limit ~= math.floor(a.limit) then error("limit must be an integer", 0) end
      limit = math.min(5000, math.max(1, a.limit))
    end
    return core.json_array((files.search(query, {
      root = files.resolve(str(a.path, "path", true), ctx), name = str(a.name, "name", true),
      ignore_case = a.ignore_case == true, regex = a.regex == true, queries = queries,
      context = context, count = count, limit = limit, max_bytes = MAX_TEXT,
    }, ctx)))
  end
  function methods.outline(a)
    local path = str(a.path, "path")
    if path == "@skills" or path:sub(1, 8) == "@skills/" then error("@skills/ files are short; read them with teia.read", 0) end
    local full = files.resolve(path, ctx, "Outline")
    local st, err = core.stat(full)
    if not st then error(err, 0) end
    if st.type ~= "file" then
      error(full .. ": not a regular file" .. (st.type == "dir" and " (it is a directory; use teia.list)" or ""), 0)
    end
    if st.size > MAX_OUTLINE_BYTES then
      error(("%s: file too large (%d bytes; max %d)"):format(full, st.size, MAX_OUTLINE_BYTES), 0)
    end
    local raw = util.read_file(full, MAX_OUTLINE_BYTES)
    if not raw then error(full .. ": cannot read file", 0) end
    if raw:sub(1, 8000):find("%z") then error(full .. ": binary file", 0) end
    local res = outline.extract(raw, full)
    return { lines = res.total_lines, items = core.json_array(res.symbols or {}), truncated = res.truncated, text = outline.format(res) }
  end
  function methods.symbols(a)
    if policy.decide_for(ctx, "read_project", "allow") ~= "allow" then
      error("policy does not allow reading project symbols", 0)
    end
    local roots
    if not ctx.bot then
      if not ctx.cwd or ctx.cwd == "" then error("no project directory", 0) end
      roots = { { name = "project", path = ctx.cwd } }
    else
      roots = bots.roots(ctx.bot)
      if #roots == 0 then
        error("no project is connected to you; the user connects them on the canvas", 0)
      end
    end
    if a.map == true then
      local budget = math.min(tonumber(a.budget) or 4000, 4000)
      if budget < 1 then budget = 1 end
      return symbols.map(roots, budget, { refresh = a.refresh == true, path = str(a.path, "path", true) }) or ""
    end
    local query = str(a.query, "query")
    if not query:match("%S") then error("query is empty", 0) end
    local limit = math.min(20, math.max(1, math.floor(tonumber(a.limit) or 8)))
    local hits = symbols.search(roots, query, { limit = limit, refresh = a.refresh == true })
    return core.json_array(hits)
  end
  function methods.edit(a)
    check_code_op()
    local args = { path = str(a.path, "path") }
    if a.edits ~= nil and a.edits ~= core.null then
      if type(a.edits) ~= "table" then error("edits must be an array", 0) end
      args.edits = strip_nulls(a.edits)
    else
      args.old_text = str(a.old_text, "old_text", true)
      args.new_text = str(a.new_text, "new_text", true)
      if a.replace_all ~= nil and a.replace_all ~= core.null then
        if type(a.replace_all) ~= "boolean" then error("replace_all must be a boolean", 0) end
        args.replace_all = a.replace_all
      end
    end
    return tools_code.edit(args, ctx, { check = true })
  end
  function methods.write(a)
    check_code_op()
    return tools_code.write({ path = str(a.path, "path"), content = str(a.content, "content") }, ctx, { check = true })
  end
  function methods.edit_batch(a)
    check_code_op()
    if type(a.ops) ~= "table" then error("ops must be an array", 0) end
    return tools_code.edit_batch(strip_nulls(a.ops), ctx, { check = true })
  end
  function methods.exec(a)
    check_code_op()
    local timeout
    if a.timeout ~= nil and a.timeout ~= core.null then
      if type(a.timeout) ~= "number" then error("timeout must be a number", 0) end
      timeout = a.timeout
    end
    return tools_code.exec({ command = str(a.command, "command"), cwd = str(a.cwd, "cwd", true), timeout = timeout },
      ctx, { check = true, structured = true })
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

  for name, fn in pairs(extra_methods) do
    if not methods[name] then
      methods[name] = function(a) return fn(a, ctx, job) end
    end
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
