-- Futures and the coroutine scheduler. C only knows callbacks; the part that
-- "looks synchronous" happens entirely here.
local core = require("teia.core")

local M = {}
local tasks = setmetatable({}, { __mode = "k" }) -- coroutines created by M.go
local ready, draining = {}, false

local Future = {}
Future.__index = Future
M.Future = Future

function M.new()
  return setmetatable({ done = false, callbacks = {} }, Future)
end

-- FIFO queue: head points at the next item, tail at the last.
local head, tail = 1, 0
local function enqueue(fn, arg)
  tail = tail + 1
  ready[tail] = { fn = fn, arg = arg }
end

-- A message without "file:line:" came from error(msg, 0): it is for the user, no traceback.
local function trace(e)
  if type(e) ~= "string" or not e:find("^[^\n]-:%d+: ") then return e end
  return debug.traceback(e, 2)
end

local function run_ready()
  while head <= tail and not core.stopping() do
    local item = ready[head]
    ready[head] = nil
    head = head + 1
    item.fn(item.arg)
  end
end

local function drain()
  if draining then return end
  draining = true
  -- The caller may be under a pcall and go on living: never leave `draining` set.
  local ok, err = xpcall(run_ready, trace)
  draining = false
  if not ok then error(err, 0) end
end

function Future:on_done(fn)
  if self.done then enqueue(fn, self); drain() else self.callbacks[#self.callbacks + 1] = fn end
end

function Future:resolve(value)
  if self.done then return end
  self.done, self.value = true, value
  for _, fn in ipairs(self.callbacks) do enqueue(fn, self) end
  self.callbacks = nil
  drain()
end

-- Suspends the current coroutine until `subscribe` calls wake(value).
local function suspend(subscribe)
  local co = coroutine.running()
  if not co or not tasks[co] then
    error("this function can only wait inside a teia task (teia.go)", 3)
  end
  local woken = false
  subscribe(function(value)
    if woken then return end
    woken = true
    enqueue(function() M.resume(co, value) end)
    drain()
  end)
  return coroutine.yield()
end

function M.resume(co, value)
  local ok, err = coroutine.resume(co, value)
  if not ok then error(err, 0) end -- M.go already catches task errors; this is a bug
end

-- Waits for a future for up to `timeout` seconds. true if it finished.
function Future:wait_done(timeout)
  if self.done then return true end
  return suspend(function(wake)
    self:on_done(function() wake(true) end)
    if timeout then core.timer(timeout * 1000, function() wake(false) end) end
  end)
end

-- Waits for a future from wherever it is called: inside a task the scheduler suspends the coroutine,
-- elsewhere (a request handler answering in the same request) the event loop runs until it is done.
-- Returns the future's value.
function M.wait(f)
  if f.done then return f.value end
  local co = coroutine.running()
  if co and tasks[co] then
    f:wait_done()
  else
    while not f.done and not core.stopping() do core.pump() end
  end
  return f.value
end

function M.sleep(seconds)
  suspend(function(wake) core.timer(seconds * 1000, wake) end)
end

-- Runs fn in a coroutine. The future's value is { ok, ... } or { false, err }.
function M.go(fn, ...)
  local future, args, n = M.new(), { ... }, select("#", ...)
  local co = coroutine.create(function()
    future:resolve({ xpcall(function() return fn(unpack(args, 1, n)) end, trace) })
  end)
  tasks[co] = true
  enqueue(function() M.resume(co) end)
  drain()
  return future
end

return M
