-- `teia reload`: the daemon starts again in its place, with what is on disk now. The process keeps its id, and
-- with that its port and token. Nothing is lost by waiting: it happens once nobody is working, unless asked for now.
local core = require("teia.core")
local exec = require("teia.exec")
local future = require("teia.future")
local teia = require("teia")
local util = require("teia.util")
local voice = require("teia.service.voice")
local webchat = require("teia.service.webchat")
local worker = require("teia.worker")
local workflows = require("teia.service.workflows")

local M = {}
local POLL_MS, FORGET_MS = 300, 10000 -- who asked for it asks how it goes; when it stops asking, it gave up
local job -- { now, state = "checking" | "waiting" | "restarting" | "failed", error, seen }
local busy_hook -- another part of the web server at work, which must not require us and make a cycle

-- Whether a reload job exists. A caller that would lose its work asks before starting something else.
function M.busy() return job ~= nil and job.state ~= "failed" end

-- Registers the label of what that other part is doing, or nil when it is not. It must answer nil
-- while a reload it asked for is running, or the two would wait for each other forever.
function M.register_busy(fn) busy_hook = fn end

-- What a stop would lose, in words.
local function working()
  local out = core.json_array()
  for _, a in ipairs(webchat.active()) do
    out[#out + 1] = ('conversation %d%s%s'):format(a.chat, a.title and a.title ~= "" and (' "%s"'):format(util.oneline(a.title, 60)) or "",
      a.activity == "waiting" and ", which waits for your answer" or "")
  end
  for id, w in pairs(worker.live) do
    out[#out + 1] = ("worker #%d (%s)%s"):format(id, w.agent, #w.questions > 0 and ", which waits for your answer" or "")
  end
  -- One that only waits for an answer (flow.ask) is in the database and goes on after.
  for _, r in ipairs(workflows.active()) do
    if r.status == "running" then out[#out + 1] = ('workflow "%s"'):format(util.oneline(r.title, 60)) end
  end
  if voice.busy() then out[#out + 1] = "a voice recording" end
  if busy_hook then
    local label = busy_hook()
    if label then out[#out + 1] = label end
  end
  return out
end

-- The new code runs as another process: if it cannot start, this one goes on as it was.
local function problem()
  local r = exec({ assert(core.exepath()), "--check" }, { timeout = 120, max_output = 1024 * 1024 })
  if r.ok then return nil end
  local why = (r.stderr ~= "" and r.stderr or r.error or r.reason or ("it ended with code %d"):format(r.code)):gsub("%s+$", "")
  return util.utf8((util.cut(why, 4000)))
end

local function go(j)
  repeat
    j.state = "checking"
    j.error = problem()
    if j.error then j.state = "failed"; return end
    while not j.now and #working() > 0 do
      j.state = "waiting"
      if core.hrtime() - j.seen > FORGET_MS then job = nil; return end
      teia.sleep(POLL_MS / 1000)
    end
    -- What is on disk may have changed during the wait, and somebody may have started something during the check.
  until j.state == "checking"
  j.state = "restarting"
  core.restart()
end

-- b.now: stop who is working. Asking again tells how it goes: { state, error?, working }.
function M.request(b)
  if not core.restart then util.raise(409, "teia cannot reload itself on this system: stop it and start it again") end
  if not job or job.state == "failed" and b.start then
    if not b.start then util.raise(409, "the reload was given up") end
    job = { state = "checking" }
    local j = job
    j.seen, j.now = core.hrtime(), b.now == true
    future.go(go, j):on_done(function(f)
      if not f.value[1] then j.state, j.error = "failed", util.utf8(tostring(f.value[2])) end
    end)
  end
  job.seen = core.hrtime()
  job.now = job.now or b.now == true
  return { state = job.state, error = job.error, working = working() }
end

return M
