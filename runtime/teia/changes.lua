-- What changed in a git repository while a task ran, as a diff between two snapshots.
-- Snapshots use an index and an object directory of their own, so the repository is only read.
local core = require("teia.core")
local exec = require("teia.exec")
local files = require("teia.files")
local future = require("teia.future")
local util = require("teia.util")

local M = {}
local MAX_DIFF, MAX_OUTPUT, MAX_INDEX = 200000, 2 * 1024 * 1024, 64 * 1024 * 1024
local FLAGS = { "core.fsmonitor=false", "core.hooksPath=/dev/null", "core.quotePath=false", "advice.addEmbeddedRepo=false" }

local function git(dir, env, args, timeout, turn)
  local argv = { "git", "-C", dir }
  for _, f in ipairs(FLAGS) do argv[#argv + 1] = "-c"; argv[#argv + 1] = f end
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  env.GIT_DIR, env.GIT_WORK_TREE = false, false
  return exec(argv, { env = env, timeout = timeout, max_output = MAX_OUTPUT, turn = turn })
end

local function remove_tree(path)
  if util.is_windows and coroutine.running() ~= nil and not core.stopping() then
    -- Git marks object files read-only, which makes os.remove fail on Windows.
    local win = path:gsub("/", "\\"):gsub("\\+$", "")
    exec({ "cmd.exe", "/c", "attrib", "-r", "/s", "/d", win .. "\\*" }, { timeout = 10 })
    exec({ "cmd.exe", "/c", "rmdir", "/s", "/q", win }, { timeout = 10 })
    if not core.stat(path) then return end
  end
  for _, e in ipairs(core.scandir(path) or {}) do
    if e.type == "dir" then remove_tree(path .. "/" .. e.name) else os.remove(path .. "/" .. e.name) end
  end
  util.rmdir(path)
end

-- Every file that is not ignored, as a tree. Too slow or impossible: nil.
local function tree(snap, timeout)
  if not git(snap.top, snap.env, { "add", "-A", "--", "." }, timeout).ok then return nil end
  local r = git(snap.top, snap.env, { "write-tree" }, timeout)
  return r.ok and r.stdout:match("^%x+") or nil
end

local function diff_snap(snap, timeout)
  local after = tree(snap, timeout)
  local r = after and git(snap.top, snap.env,
    { "diff-tree", "-r", "-M", "--numstat", "-p", "--no-color", "--no-ext-diff", "--no-textconv", snap.tree, after }, timeout)
  if not r or (not r.ok and r.reason ~= "output_limit") then return nil end
  if r.stdout == "" then return "no files changed", nil end
  local head, patch = r.stdout:match("^(.-\n)\n(.*)$")
  local files, added, removed = 0, 0, 0
  for a, d in (head or r.stdout):gmatch("([%d-]+)\t([%d-]+)\t[^\n]*\n") do
    files, added, removed = files + 1, added + (tonumber(a) or 0), removed + (tonumber(d) or 0)
  end
  local text, was_cut = util.cut(util.utf8(patch or ""), MAX_DIFF)
  if was_cut or not r.ok then text = text .. "\n[cut: the diff is too long]\n" end
  return ("%d file%s, +%d -%d"):format(files, files == 1 and "" or "s", added, removed), text
end

function M.discard(snap)
  if not snap or snap.discarded then return end
  snap.discarded = true
  if snap.busy then snap.busy:wait_done() end
  remove_tree(snap.tmp)
end

-- Non-destructive snapshot diff while a task is still running.
function M.peek(snap)
  if not snap or snap.discarded or snap.busy then return nil end
  snap.busy = future.new()
  local ok, summary, patch = pcall(diff_snap, snap, 10)
  local f = snap.busy
  snap.busy = nil
  f:resolve(true)
  if ok and not snap.discarded then return summary, patch end
  return nil
end

-- nil when there is nothing to compare: no git, not a repository, or it takes too long.
function M.snapshot(cwd)
  if not util.which("git") then return nil end
  local r = git(cwd, {}, { "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-path", "index", "--git-path", "objects" }, 10)
  local top, index, objects = r.stdout:match("^([^\n]+)\n([^\n]+)\n([^\n]+)\n$")
  if not r.ok or not top then return nil end
  local tmp = util.tmpdir() .. "/teia-" .. util.random_hex()
  local snap = { top = top, tmp = tmp, env = {
    GIT_INDEX_FILE = tmp .. "/index", GIT_OBJECT_DIRECTORY = tmp .. "/objects", GIT_ALTERNATE_OBJECT_DIRECTORIES = objects,
  } }
  local ok, res = pcall(function()
    if not core.mkdir(tmp .. "/objects") then return nil end
    local known = util.read_file(index, MAX_INDEX) -- saves reading the files that did not change
    if known then util.write_file(tmp .. "/index", known) end
    snap.tree = tree(snap, 10)
    return snap.tree and snap or nil
  end)
  if ok and res then return res end
  M.discard(snap)
  if not ok then error(res, 0) end
  return nil
end

-- Returns a summary and the diff (nil if nothing changed), or nil. The snapshot cannot be used again.
function M.since(snap)
  if not snap or snap.discarded then return nil end
  if snap.busy then snap.busy:wait_done() end
  if snap.discarded then return nil end
  local summary, patch = diff_snap(snap, 30)
  M.discard(snap)
  return summary, patch
end

-- A line whose path looks secret is dropped: `git status` lists an untracked .env.
local function any_secret(text)
  if not text or text == "" then return false end
  if files.secret(text) or files.secret("/" .. text) then return true end
  local a, b = text:match("^(.-) %-> (.*)$")
  if not a then a, b = text:match("^(.-) => (.*)$") end
  return a and (any_secret(a) or any_secret(b)) or false
end

local function drop_secret_lines(text, is_stat)
  local out = {}
  for line in (text:gsub("\r\n", "\n"):gsub("\r", "\n") .. "\n"):gmatch("([^\n]*)\n") do
    if line ~= "" then
      local secret = false
      if is_stat then
        local path = line:match("^(.-)%s+|")
        secret = path and any_secret(path) or false
      elseif line:sub(1, 2) ~= "##" then
        secret = any_secret(line:sub(4))
      end
      if not secret then out[#out + 1] = line end
    end
  end
  return table.concat(out, "\n")
end

-- What the working tree already holds when a turn starts, one short block, or nil.
-- Must run inside a future.go coroutine. `turn` is threaded to exec, which kills it on cancellation.
function M.state(cwd, timeout, turn)
  if type(cwd) ~= "string" or cwd == "" or not util.which("git") then return nil end
  -- Both commands would refresh the index of the repository on disk: keep them from writing it.
  local env = { GIT_OPTIONAL_LOCKS = "0" }
  local status = git(cwd, env, { "status", "--short", "--branch" }, timeout or 10, turn)
  if not status.ok then return nil end
  -- A repository with no commit yet fails on HEAD: keep the status alone.
  local diff = git(cwd, env, { "-c", "diff.autoRefreshIndex=false", "diff", "--stat", "HEAD" }, timeout or 10, turn)
  local status_text = drop_secret_lines(status.stdout, false)
  local diff_text = diff.ok and drop_secret_lines(diff.stdout, true) or ""
  if status_text:gsub("^##[^\n]*\n?", ""):match("^%s*$") and diff_text == "" then return nil end
  local blocks = {}
  if status_text ~= "" then blocks[#blocks + 1] = status_text end
  if diff_text ~= "" then blocks[#blocks + 1] = diff_text end
  local text, cut = util.cut(table.concat(blocks, "\n"), 4000)
  if cut then text = text .. "\n[cut: the working tree state is too long]" end
  return text
end

-- Parses `git worktree list --porcelain` output into an array of worktree descriptors.
function M.parse_worktrees(text)
  local out = {}
  if type(text) ~= "string" or text == "" then return out end
  local cur
  local function flush()
    if cur and cur.path then
      cur.main = #out == 0
      out[#out + 1] = cur
    end
    cur = nil
  end
  for line in (text:gsub("\r\n", "\n"):gsub("\r", "\n") .. "\n"):gmatch("([^\n]*)\n") do
    if line == "" then
      flush()
    else
      local path = line:match("^worktree (.+)$")
      if path then
        flush()
        cur = { path = path }
      elseif cur then
        local sha = line:match("^HEAD (%x+)")
        local ref = line:match("^branch (.+)$")
        if sha then cur.head = sha:sub(1, 7)
        elseif ref then cur.branch = ref:match("^refs/heads/(.+)$") or ref:match("^refs/(.+)$") or ref
        elseif line == "detached" then cur.detached = true
        elseif line == "bare" then cur.bare = true
        elseif line == "locked" or line:match("^locked ") then cur.locked = true
        elseif line == "prunable" or line:match("^prunable ") then cur.prunable = true
        end
      end
    end
  end
  flush()
  return out
end

local WT_TTL_MS = 15000
local wt_cache = {} -- cwd -> { at, list, loading }

local function wt_fresh(entry)
  return entry and entry.at and (core.hrtime() - entry.at < WT_TTL_MS)
end

-- Lists git worktrees for `cwd`. Must run inside a future.go coroutine.
function M.worktrees(cwd)
  local out = {}
  if type(cwd) == "string" and cwd ~= "" and util.which("git") then
    local st = core.stat(cwd)
    if st and st.type == "dir" then
      local r = git(cwd, {}, { "worktree", "list", "--porcelain" }, 15)
      if r.ok then
        out = M.parse_worktrees(r.stdout)
        -- git prints Windows paths with /; callers compare them with realpath().
        if util.is_windows then
          for _, w in ipairs(out) do w.path = w.path:gsub("/", "\\") end
        end
      end
    end
  end
  if type(cwd) == "string" and cwd ~= "" then
    wt_cache[cwd] = { at = core.hrtime(), list = out, loading = false }
  end
  return out
end

-- Non-blocking cached lookup; refreshes stale entries in the background.
function M.worktrees_cached(cwd, refresh)
  if type(cwd) ~= "string" or cwd == "" then return {}, false end
  local entry = wt_cache[cwd]
  if not entry then
    entry = { at = nil, list = {}, loading = false }
    wt_cache[cwd] = entry
  end
  if (not wt_fresh(entry) or refresh) and not entry.loading and not core.stopping() then
    entry.loading = true
    future.go(function()
      local ok = pcall(M.worktrees, cwd)
      if not ok and wt_cache[cwd] == entry then
        entry.at = core.hrtime()
        entry.loading = false
      end
    end)
  end
  local cur = wt_cache[cwd]
  return cur.list or {}, cur.loading
end

-- Returns cached worktrees if fresh, or fetches them synchronously inside a coroutine.
function M.worktrees_for(cwd)
  if type(cwd) ~= "string" or cwd == "" then return {} end
  local entry = wt_cache[cwd]
  if wt_fresh(entry) then return entry.list end
  if coroutine.running() ~= nil and not core.stopping() then
    return M.worktrees(cwd)
  end
  return entry and entry.list or {}
end

return M
