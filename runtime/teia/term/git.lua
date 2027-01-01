-- Async git branch/dirty probe for the terminal status line.
local core = require("teia.core")
local exec = require("teia.exec")
local future = require("teia.future")

local M = {}

local TTL_S = 10
local cache = {}
local inflight = {}

function M.parse(branch, porcelain)
  if type(branch) ~= "string" then return nil end
  local b = branch:match("^%s*(.-)%s*$")
  if b == "" then return nil end
  local dirty = type(porcelain) == "string" and porcelain:match("%S") ~= nil
  return { branch = b, dirty = dirty }
end

function M.probe(cwd, cb, force)
  if type(cwd) ~= "string" or cwd == "" then
    if cb then cb(nil) end
    return
  end
  local now = core.hrtime() / 1e9
  local entry = cache[cwd]
  if not force and entry and (now - entry.at) < TTL_S then
    if cb then cb(entry.val) end
    return
  end
  if inflight[cwd] then
    if cb then inflight[cwd][#inflight[cwd] + 1] = cb end
    return
  end
  inflight[cwd] = cb and { cb } or {}
  future.go(function()
    local env = { GIT_OPTIONAL_LOCKS = "0", GIT_DIR = false, GIT_WORK_TREE = false }
    local r1 = exec({ "git", "-C", cwd, "rev-parse", "--abbrev-ref", "HEAD" },
      { env = env, timeout = 1.5, max_output = 4096 })
    local res = nil
    if r1 and r1.ok and r1.stdout and r1.stdout:match("%S") then
      local r2 = exec({ "git", "-C", cwd, "status", "--porcelain" },
        { env = env, timeout = 1.5, max_output = 256 * 1024 })
      res = M.parse(r1.stdout, (r2 and r2.ok) and r2.stdout or "")
    end
    cache[cwd] = { val = res, at = core.hrtime() / 1e9 }
    local cbs = inflight[cwd]
    inflight[cwd] = nil
    for _, fn in ipairs(cbs) do fn(res) end
  end)
end

return M
