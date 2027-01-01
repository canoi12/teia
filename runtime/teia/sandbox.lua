-- Inner side of the isolated process (src/sandbox.c). It only talks to the core through
-- JSON lines: requests { id, m, ... } go out; answers { id, value | error } and notices
-- { worker, result } come in. The core (runlua.lua) decides what is allowed.
local core = require("teia.core")
local util = require("teia.util")

local pending, workers, seq, live = {}, {}, 0, 0

local function clean(v)
  if type(v) == "string" then return util.utf8(v) end
  return v
end
local function send(msg)
  local s, err = core.json_encode(msg)
  if not s then error(err, 0) end
  core.write_line(s)
end
local function request(msg, fn)
  seq = seq + 1
  msg.id = seq
  send(msg)
  pending[seq] = fn
end

-- Same scheduler as the core; here even timers arrive as messages.
core.stopping = function() return false end
core.timer = function(ms, fn) request({ m = "timer", ms = ms }, function() fn() end) end
local future = require("teia.future")
local async = require("teia.async")

local function call(method, args)
  local f = future.new()
  request({ m = method, args = args }, function(r) f:resolve(r) end)
  f:wait_done()
  if f.value.error then error(f.value.error, 0) end
  return f.value.value
end

local function print_(...)
  local parts = {}
  for i = 1, select("#", ...) do
    local v = select(i, ...)
    -- "table: 0x..." tells the model nothing; show the contents when possible.
    local mt = type(v) == "table" and getmetatable(v)
    local plain = type(v) == "table" and not (type(mt) == "table" and mt.__tostring)
    parts[i] = plain and core.json_encode(v) or tostring(v)
  end
  send({ m = "print", text = clean(table.concat(parts, "\t")) })
end
async.warn = print_

local Worker = {}
Worker.__index = Worker
function Worker:wait(timeout)
  if self.future:wait_done(timeout) then return self.result end
  return nil, "timeout"
end
function Worker:cancel()
  if self.result then return false end
  return call("cancel", { task = self.id })
end

local function copy(t, skip)
  local out = {}
  for k, v in pairs(t) do if k ~= skip then out[k] = v end end
  return out
end

local teia = {
  go = async.go, sleep = async.sleep, wait_all = async.wait_all, wait_any = async.wait_any,
  json = { encode = core.json_encode, decode = core.json_decode, array = core.json_array, null = core.null },
  read = function(path) return call("read", { path = path }) end,
  list = function(path) return call("list", { path = path }) end,
  find = function(name, path) return call("find", { name = name, path = path }) end,
  search = function(query, opts)
    if type(query) == "table" and opts == nil then
      opts = query
      query = opts.query
    else
      opts = opts or {}
    end
    return call("search", {
      query = query, queries = opts.queries, path = opts.path, name = opts.name,
      ignore_case = opts.ignore_case, regex = opts.regex, context = opts.context,
      count = opts.count, limit = opts.limit,
    })
  end,
  outline = function(path) return call("outline", { path = path }) end,
  symbols = function(query, opts)
    if type(query) == "table" and opts == nil then
      opts = query
      query = opts.query
    else
      opts = opts or {}
    end
    return call("symbols", {
      query = query, limit = opts.limit, refresh = opts.refresh,
      map = opts.map, path = opts.path, budget = opts.budget,
    })
  end,
  edit = function(path, old_or_edits, new_text, opts)
    if type(old_or_edits) == "table" then
      return call("edit", { path = path, edits = old_or_edits })
    end
    return call("edit", { path = path, old_text = old_or_edits, new_text = new_text, replace_all = opts and opts.replace_all })
  end,
  write = function(path, content) return call("write", { path = path, content = content }) end,
  edit_batch = function(ops) return call("edit_batch", { ops = ops }) end,
  exec = function(command, opts)
    return call("exec", { command = command, cwd = opts and opts.cwd, timeout = opts and opts.timeout })
  end,
  agents = function() return call("agents") end,
  models = function(opts)
    opts = opts or {}
    return call("models", { agent = opts.agent, provider = opts.provider, query = opts.query, refresh = opts.refresh })
  end,
  mcp_list = function(server) return call("mcp_list", { server = server }) end,
  mcp_call = function(server, tool, args) return call("mcp_call", { server = server, tool = tool, args = args }) end,
  spawn = function(agent, opts)
    if type(opts) ~= "table" then error("usage: teia.spawn(agent, { prompt = ... })", 0) end
    local args = copy(opts)
    args.agent = agent
    local id = call("spawn", args)
    -- The end notice may have arrived before this coroutine resumed.
    local w = workers[id]
    w.agent = w.agent or agent
    return w
  end,
}

local function worker_of(id)
  if not workers[id] then
    workers[id] = setmetatable({ id = id, status = "running", future = future.new() }, Worker)
    live = live + 1
  end
  return workers[id]
end

local env = {
  teia = teia, print = print_,
  assert = assert, error = error, ipairs = ipairs, pairs = pairs, next = next, pcall = pcall, xpcall = xpcall,
  select = select, tonumber = tonumber, tostring = tostring, type = type, unpack = unpack,
  rawget = rawget, rawset = rawset, rawequal = rawequal, setmetatable = setmetatable, getmetatable = getmetatable,
  string = copy(string, "dump"), table = copy(table), math = copy(math), bit = copy(bit), coroutine = copy(coroutine),
  os = { time = os.time, date = os.date, clock = os.clock, difftime = os.difftime },
}
env._G = env
local function load_text(s, name)
  if type(s) ~= "string" then return nil, "load only accepts text" end
  if s:byte(1) == 27 then return nil, "bytecode is not allowed" end
  local fn, err = loadstring(s, name or "=script")
  return fn and setfenv(fn, env), err
end
env.load, env.loadstring = load_text, load_text

package.loadlib, os.execute = nil, nil -- extra defense; the guarantee is the lockdown
os.date() -- loads the time zone while files can still be opened
-- From here on nothing can be required for the first time: the files are out of reach.
core.lockdown()

-- What a workflow has besides: its steps are kept, so when it goes on from a pause it runs from the start and
-- each finished step only gives back what it gave before.
local function flow_api()
  local flow = {}
  local function name_of(name)
    if type(name) ~= "string" or name == "" then error("each step needs a name", 0) end
    return clean(name)
  end
  function flow.step(name, fn)
    name = name_of(name)
    if type(fn) ~= "function" then error("usage: flow.step(name, function() ... end)", 0) end
    local r = call("flow_begin", { name = name })
    if r.done then
      if r.error then error(r.error, 0) end
      return r.value
    end
    local ran, v = pcall(fn)
    if ran then
      if type(v) == "string" then v = clean(v) end
      local s, err = core.json_encode({ v = v })
      if s then
        call("flow_end", { id = r.id, value = s })
        return core.json_decode(s).v -- the same that it gives when it is not run again
      end
      v = ("the result of the step cannot be kept: %s"):format(err)
    end
    v = clean(tostring(v))
    call("flow_end", { id = r.id, error = v })
    error(v, 0)
  end
  function flow.ask(name, question, options)
    return call("flow_ask", { name = name_of(name), question = clean(tostring(question)), options = options })
  end
  function flow.bot(name, prompt, data)
    if data ~= nil and type(data) ~= "string" then data = core.json_encode(data, true) or tostring(data) end
    return call("flow_bot", { name = name_of(name), prompt = clean(prompt), data = clean(data) })
  end
  function flow.fetch(url) return call("flow_fetch", { url = url }) end
  function flow.recall() return call("flow_recall") end
  function flow.remember(v) call("flow_remember", { value = v }) end
  return flow
end

-- { code, args?, test?, workflow? }. With test, the test is the script and calls the code as tool(args).
local job = core.json_decode(core.read_line() or "null")
if job.workflow then env.flow = flow_api() end
local finished = false
local function finish(msg)
  finished = true
  msg.m = "done"
  send(msg)
end

local function load_tool()
  return load_text("local args = ...; " .. job.code, "=tool") -- same line, so error positions match
end
local chunk, err, calls
if job.test then
  chunk, err = load_tool()
  if chunk then chunk, err = load_text(job.test, "=test") end
  calls = 0
  env.tool = function(args)
    calls = calls + 1
    return load_tool()(args or {})
  end
elseif job.args then
  chunk, err = load_tool()
else
  chunk, err = load_text(job.code, "=script")
end
if not chunk then return finish({ error = clean(err), syntax = true }) end

future.go(chunk, job.args):on_done(function(f)
  local v = f.value
  if not v[1] then return finish({ error = clean(tostring(v[2])) }) end
  if calls == 0 then return finish({ error = "the test never called tool(args)" }) end
  local ret = v[2]
  if ret == nil then return finish({}) end
  if type(ret) ~= "string" then
    local s, e = core.json_encode(ret, true)
    ret = s or ("[return value has no JSON representation: " .. e .. "]")
  end
  finish({ value = clean(ret) })
end)

while not finished do
  if next(pending) == nil and live == 0 then
    return finish({ error = "the script is waiting for something that will never happen" })
  end
  local line = core.read_line()
  if not line then return end
  local msg = core.json_decode(line)
  if msg.worker then
    local w = worker_of(msg.worker)
    if msg.result and not w.result then
      w.agent, w.result, w.status = msg.result.agent, msg.result, msg.result.status
      live = live - 1
      w.future:resolve(w.result)
    end
  elseif pending[msg.id] then
    local fn = pending[msg.id]
    pending[msg.id] = nil
    fn(msg)
  end
end
