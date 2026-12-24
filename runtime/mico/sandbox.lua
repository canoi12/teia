-- Inner side of the isolated process (src/sandbox.c). It only talks to the core through
-- JSON lines: requests { id, m, ... } go out; answers { id, value | error } and notices
-- { worker, result } come in. The core (runlua.lua) decides what is allowed.
local core = require("mico.core")
local util = require("mico.util")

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
local future = require("mico.future")
local async = require("mico.async")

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

local mico = {
  go = async.go, sleep = async.sleep, wait_all = async.wait_all, wait_any = async.wait_any,
  json = { encode = core.json_encode, decode = core.json_decode, array = core.json_array, null = core.null },
  read = function(path) return call("read", { path = path }) end,
  list = function(path) return call("list", { path = path }) end,
  find = function(name, path) return call("find", { name = name, path = path }) end,
  search = function(query, opts)
    opts = opts or {}
    return call("search", { query = query, path = opts.path, name = opts.name, ignore_case = opts.ignore_case })
  end,
  agents = function() return call("agents") end,
  models = function(opts)
    opts = opts or {}
    return call("models", { agent = opts.agent, provider = opts.provider, query = opts.query, refresh = opts.refresh })
  end,
  spawn = function(agent, opts)
    if type(opts) ~= "table" then error("usage: mico.spawn(agent, { prompt = ... })", 0) end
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
  mico = mico, print = print_,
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
core.lockdown()

-- { code, args?, test? }. With test, the test is the script and calls the code as tool(args).
local job = core.json_decode(core.read_line() or "null")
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
if not chunk then return finish({ error = clean(err) }) end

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
