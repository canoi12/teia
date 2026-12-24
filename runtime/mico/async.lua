-- Concurrency for scripts; used in the core and inside run_lua. A worker here is
-- any table with { id, agent, status, result, future }.
local core = require("mico.core")
local future = require("mico.future")
local M = { sleep = future.sleep }
function M.warn(s) io.stderr:write(s, "\n") end

-- Concurrent Lua tasks: local t = mico.go(fn, ...); t:wait() returns fn's results.
local Task = {}
Task.__index = Task
function M.go(fn, ...)
  local t = setmetatable({ future = future.go(fn, ...), seen = false }, Task)
  t.future:on_done(function(f)
    -- An error nobody waited for must not vanish silently.
    if not f.value[1] and not t.seen then
      M.warn("mico: error in mico.go: " .. tostring(f.value[2]))
    end
  end)
  return t
end
function Task:wait(timeout)
  self.seen = true
  if not self.future:wait_done(timeout) then return nil, "timeout" end
  local v = self.future.value
  if not v[1] then error(v[2], 0) end
  return unpack(v, 2, table.maxn(v))
end

local function remaining(deadline)
  return deadline and math.max(0, (deadline - core.hrtime()) / 1000)
end
local function deadline_of(opts)
  return opts and opts.timeout and core.hrtime() + opts.timeout * 1000
end

-- Results in list order. Workers that did not finish in time have ok = false and
-- their current status; second return value: true if all finished.
function M.wait_all(workers, opts)
  local deadline, results, all = deadline_of(opts), {}, true
  for i, w in ipairs(workers) do
    if w.future:wait_done(remaining(deadline)) then
      results[i] = w.result
    else
      all = false
      results[i] = { ok = false, id = w.id, agent = w.agent, status = w.status }
    end
  end
  return results, all
end

-- First to finish: result, worker. Or nil, "timeout".
function M.wait_any(workers, opts)
  assert(#workers > 0, "wait_any needs at least one worker")
  local any = future.new()
  for _, w in ipairs(workers) do
    w.future:on_done(function() any:resolve(w) end)
  end
  if not any:wait_done(opts and opts.timeout) then return nil, "timeout" end
  return any.value.result, any.value
end

return M
