-- Takes finished workers off the canvas. Closing only hides: the answer, the diff and the session stay,
-- and the page can show the worker again.
local core = require("teia.core")
local prefs = require("teia.prefs")
local store = require("teia.store")

local M = {}
local MINUTES, MAX_FINISHED = 2, 10
local BY_TIME = { succeeded = true, cancelled = true } -- a failure waits for the user, or for the limit
local seen = {} -- id -> when a page last had it open; its time counts from there

function M.settings()
  local p = prefs.get("workers")
  return { close_minutes = p.close_minutes or MINUTES, max_finished = p.max_finished or MAX_FINISHED,
    approval_mode = p.approval_mode, max_steps = p.max_steps }
end

-- When the time of a task ends, or nil if time does not close it. The limit may close it sooner.
local function closes_at(t, s)
  if t.closed or s.close_minutes == 0 or not BY_TIME[t.status] then return nil end
  return math.max(t.ended_at or 0, seen[t.id] or 0) + s.close_minutes * 60000
end

-- open: set of the ids that the page asking has open. Returns a function that gives the time when
-- a task will close, for those that are not open. Runs only when a page asks, so nothing closes
-- while a hidden page, which does not ask, still has it open.
function M.sweep(open)
  local now, s = core.now(), M.settings()
  for id in pairs(open) do seen[id] = now end
  local rows, kept = store.closable_tasks(), {}
  local function owner(t) return t.chat_id or t.cwd or "" end
  for _, t in ipairs(rows) do
    if open[t.id] then kept[owner(t)] = (kept[owner(t)] or 0) + 1 end
  end
  for _, t in ipairs(rows) do
    if not open[t.id] then
      local o = owner(t)
      local at = closes_at(t, s)
      if at and now >= at or (kept[o] or 0) >= s.max_finished then
        seen[t.id] = nil
        store.set_closed(t.id, 1)
      else
        kept[o] = (kept[o] or 0) + 1
      end
    end
  end
  return function(t) return not open[t.id] and closes_at(t, s) or nil end
end

return M
