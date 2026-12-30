-- The subagent watchdog: one shared poller that refreshes a caller's sign of life while the
-- transcripts of its subagents grow, so a parent that prints nothing during a long test is not
-- stopped. It only stat()s paths it already knows; the caller owns the limits and the stop.
local core = require("teia.core")

local M = {}

local DEFAULT_CAP = 3600 -- seconds of parent silence after which growth stops counting
local MAX_POLL_MS, MIN_POLL_MS = 15000, 50
local UNSET = {}

-- o.profile: the agent profile (probe_subagent, and optionally probe_session/discover_subagents).
-- o.quiet_ms / o.idle_ms: the limits in force; at least one is required.
-- o.cap: seconds of parent silence after which growth stops counting, false for no cap.
-- o.session(): the parent session id, or nil.
-- o.entries(): the subagent entries known now.
-- o.heard(): refresh the caller's sign of life.
-- o.stop(): true once the caller is done (turn finished or cancelled).
function M.new(o)
  local profile = o.profile
  if type(profile) ~= "table" or type(profile.probe_subagent) ~= "function" then return nil end
  local limit_ms = o.idle_ms or o.quiet_ms
  if not limit_ms then return nil end
  local poll_ms = math.min(MAX_POLL_MS, math.max(MIN_POLL_MS, math.floor(limit_ms / 4)))
  local cap = o.cap
  if cap == nil then cap = DEFAULT_CAP end
  local cap_ms = cap ~= false and cap * 1000 or nil

  local w = { at_parent = core.hrtime(), stamps = {}, session = nil, session_stamp = UNSET, discovered = {}, stopped = false }

  function w.parent() w.at_parent = core.hrtime() end
  function w.stop() w.stopped = true end

  local function probe(entry)
    local ok, stamp = pcall(profile.probe_subagent, entry, o.discover_opts)
    return ok and type(stamp) == "string" and stamp or nil
  end

  local function entries()
    local out = {}
    if type(o.entries) == "function" then
      local ok, list = pcall(o.entries)
      if ok and type(list) == "table" then
        for i = 1, #list do out[#out + 1] = list[i] end
      end
    end
    local sid = type(o.session) == "function" and o.session() or nil
    if sid ~= w.session then
      w.session, w.session_stamp, w.discovered = sid, UNSET, {}
    end
    if type(sid) == "string" and sid ~= ""
      and type(profile.probe_session) == "function" and type(profile.discover_subagents) == "function" then
      -- Discovery parses the parent transcript: only when its stat changed.
      local ok_s, stamp = pcall(profile.probe_session, sid, o.discover_opts)
      stamp = ok_s and stamp or nil
      if stamp ~= w.session_stamp then
        w.session_stamp = stamp
        local ok_d, list = pcall(profile.discover_subagents, sid, o.discover_opts)
        w.discovered = ok_d and type(list) == "table" and list or {}
      end
      for i = 1, #w.discovered do out[#out + 1] = w.discovered[i] end
    end
    return out
  end

  local function check()
    if w.stopped or core.stopping() then return end
    if type(o.stop) == "function" and o.stop() then return end
    local grew = false
    for _, entry in ipairs(entries()) do
      local path = type(entry) == "table" and entry.log_path or nil
      if type(path) == "string" and path ~= "" then
        local stamp = probe(entry) or false
        local prev = w.stamps[path]
        if prev == nil then
          w.stamps[path] = stamp -- first seen: a baseline, not a sign of life
        elseif prev ~= stamp then
          w.stamps[path] = stamp
          grew = true
        end
      end
    end
    if grew and (not cap_ms or core.hrtime() - w.at_parent < cap_ms) then
      if type(o.heard) == "function" then o.heard() end
    end
    if not w.stopped and not core.stopping() then core.timer(poll_ms, check) end
  end

  core.timer(poll_ms, check)
  return w
end

M.DEFAULT_CAP = DEFAULT_CAP
return M
