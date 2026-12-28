-- Scoped file tree, read, and write operations for the UI file explorer.
local bots = require("teia.bots")
local changes = require("teia.changes")
local core = require("teia.core")
local store = require("teia.store")
local util = require("teia.util")

local MAX_FILE = 256 * 1024
local MAX_ENTRIES = 500
local BINARY_PROBE = 8192

local M = {}

local refuse = util.raise
local function join(dir, name) return dir == "/" and ("/" .. name) or (dir .. "/" .. name) end

local inside = util.inside

local function parse_id(id)
  if type(id) == "string" then
    if not id:match("^%d+$") then refuse(400, "invalid id") end
    return tonumber(id)
  end
  if type(id) ~= "number" or id % 1 ~= 0 or id < 1 then refuse(400, "invalid id") end
  return id
end

local function valid_project_cwd(proj_path, cwd)
  if type(cwd) ~= "string" or cwd:find("%z") then refuse(400, "invalid cwd") end
  local real_proj = core.realpath(proj_path) or proj_path
  local real_cwd = core.realpath(cwd)
  if util.same_path(cwd, proj_path) or (real_cwd and util.same_path(real_cwd, real_proj)) then return real_cwd or proj_path end
  local wts = coroutine.running() ~= nil and changes.worktrees_for(proj_path) or changes.worktrees_cached(proj_path)
  for _, wt in ipairs(wts) do
    local wpath = wt.path
    if wpath and wpath ~= "" then
      local real_wt = core.realpath(wpath) or wpath
      if util.same_path(cwd, wpath) or (real_cwd and util.same_path(real_cwd, real_wt)) then return real_cwd or wpath end
    end
  end
  return nil
end

local function resolve_root(scope, id, cwd)
  if cwd == "" then cwd = nil end
  if scope == "project" then
    local p = store.project(parse_id(id)) or refuse(404, "project not found")
    local target = p.path
    if cwd ~= nil then
      target = valid_project_cwd(p.path, cwd) or refuse(400, "cwd is not a worktree of this project")
    end
    local root = core.realpath(target)
    local st = root and core.stat(root)
    if not st or st.type ~= "dir" then refuse(404, "project directory not found") end
    return root
  elseif scope == "bot" then
    if cwd ~= nil then refuse(400, "cwd is only supported for project scope") end
    local b = store.bot(parse_id(id)) or refuse(404, "bot not found")
    local dir = bots.dir(b)
    if not core.stat(dir) then core.mkdir(dir) end
    local root = core.realpath(dir)
    local st = root and core.stat(root)
    if not st or st.type ~= "dir" then refuse(404, "bot directory not found") end
    return root
  end
  refuse(400, "invalid scope")
end

local function resolve_under(root, rel, for_write)
  if rel == nil then rel = "" end
  if type(rel) ~= "string" then refuse(400, "path must be a string") end
  if rel:find("%z") then refuse(400, "invalid path") end
  if rel:sub(1, 1) == "/" then refuse(400, "path must be relative") end
  if for_write and rel:sub(-1) == "/" then refuse(400, "invalid file path") end

  local parts = {}
  for seg in rel:gmatch("[^/]+") do
    if seg == ".." then refuse(400, "path traversal is not allowed") end
    if seg ~= "." then parts[#parts + 1] = seg end
  end

  local cur, clean_rel = root, table.concat(parts, "/")
  local missing = false
  for i, seg in ipairs(parts) do
    local is_last = (i == #parts)
    local next_path = join(cur, seg)
    if for_write then
      if not missing then
        if util.is_link(cur, seg) then refuse(403, "cannot write through a symlink") end
        local real = core.realpath(next_path)
        if real then
          if not util.same_path(real, next_path) or not inside(real, root) then refuse(403, "cannot write through a symlink") end
          local st = core.stat(real)
          if not is_last and (not st or st.type ~= "dir") then refuse(400, "parent path is not a directory") end
          if is_last and st and st.type ~= "file" then refuse(400, "target is not a regular file") end
          cur = real
        else
          missing = true
          cur = next_path
        end
      else
        cur = next_path
      end
    else
      local real = core.realpath(next_path)
      if not real then refuse(404, "path not found") end
      if not inside(real, root) then refuse(403, "path escapes root") end
      cur = real
    end
  end
  return cur, clean_rel
end

M.resolve_under = resolve_under

-- Root, absolute path and stat of a file to read: the same checks the explorer and the PDF viewer need.
function M.resolve_read(scope, id, cwd, rel)
  if type(rel) ~= "string" or rel == "" then refuse(400, "path is required") end
  local root = resolve_root(scope, id, cwd)
  local full, clean_rel = resolve_under(root, rel, false)
  if clean_rel == "" then refuse(400, "path is required") end
  local st = core.stat(full)
  if not st then refuse(404, "file not found") end
  return full, clean_rel, root, st
end

-- Whether path lies inside root, with the order the caller reads it in.
function M.inside(root, path) return inside(path, root) end

function M.tree(scope, id, cwd, rel)
  local root = resolve_root(scope, id, cwd)
  local full, clean_rel = resolve_under(root, rel, false)
  local st = core.stat(full)
  if not st then refuse(404, "directory not found") end
  if st.type ~= "dir" then refuse(400, "path is not a directory") end
  local list, err = core.scandir(full)
  if not list then refuse(400, err or "cannot read directory") end

  local entries = {}
  for _, e in ipairs(list) do
    if e.name ~= ".git" then
      local child = join(full, e.name)
      local kind, size
      if e.type == "dir" then
        kind = "dir"
      elseif e.type == "file" then
        local fst = core.stat(child)
        if fst and fst.type == "file" then kind, size = "file", fst.size end
      elseif e.type == "link" then
        local real = core.realpath(child)
        if real and inside(real, root) then
          local lst = core.stat(real)
          if lst and lst.type == "dir" then kind = "dir"
          elseif lst and lst.type == "file" then kind, size = "file", lst.size end
        end
      end
      if kind then
        local entry_rel = clean_rel == "" and e.name or (clean_rel .. "/" .. e.name)
        local item = { name = util.utf8(e.name), path = util.utf8(entry_rel), type = kind }
        if size ~= nil then item.size = size end
        entries[#entries + 1] = item
      end
    end
  end

  table.sort(entries, function(a, b)
    if a.type ~= b.type then return a.type == "dir" end
    local al, bl = a.name:lower(), b.name:lower()
    if al ~= bl then return al < bl end
    return a.name < b.name
  end)
  if #entries > MAX_ENTRIES then
    for i = #entries, MAX_ENTRIES + 1, -1 do entries[i] = nil end
  end
  return { root = util.utf8(root), path = util.utf8(clean_rel), entries = core.json_array(entries) }
end

function M.read(scope, id, cwd, rel)
  local full, clean_rel, _, st = M.resolve_read(scope, id, cwd, rel)
  if st.type ~= "file" then refuse(400, "not a regular file") end
  if st.size > MAX_FILE then
    return { path = util.utf8(clean_rel), too_large = true, size = st.size }
  end
  local raw = util.read_file(full, MAX_FILE)
  if not raw then refuse(400, "cannot read file") end
  if raw:sub(1, BINARY_PROBE):find("%z") then
    return { path = util.utf8(clean_rel), binary = true, size = st.size }
  end
  return { path = util.utf8(clean_rel), text = util.utf8(raw), size = st.size }
end

function M.write(scope, id, cwd, rel, text)
  if type(rel) ~= "string" or rel == "" then refuse(400, "path is required") end
  if type(text) ~= "string" then refuse(400, "text must be a string") end
  if #text > MAX_FILE then refuse(400, ("file exceeds maximum size of %d bytes"):format(MAX_FILE)) end
  local root = resolve_root(scope, id, cwd)
  local full, clean_rel = resolve_under(root, rel, true)
  if clean_rel == "" then refuse(400, "path is required") end
  if scope == "bot" and (clean_rel == "soul.md" or clean_rel == "memory.md") and #text > bots.max_text then
    refuse(400, ("the %s can have up to %d bytes"):format(clean_rel, bots.max_text))
  end
  local out = util.utf8(text)
  if scope == "bot" and (clean_rel == "soul.md" or clean_rel == "memory.md") and #out > bots.max_text then
    refuse(400, ("the %s can have up to %d bytes"):format(clean_rel, bots.max_text))
  end

  local parent, name = full:match("^(.*)[/\\]([^/\\]+)$")
  if not parent or parent == "" then
    parent = "/"
  elseif util.is_windows and parent:match("^[A-Za-z]:$") then
    parent = parent .. "/"
  end
  if not core.stat(parent) then
    local ok, err = core.mkdir(parent)
    if not ok then refuse(400, err or "cannot create parent directory") end
  end
  local real_parent = core.realpath(parent)
  if not real_parent or not util.same_path(real_parent, parent) or not inside(real_parent, root) then
    refuse(403, "cannot write through a symlink")
  end
  if util.is_link(parent, name) then
    refuse(403, "cannot write through a symlink")
  end
  local st = core.stat(full)
  if st and st.type ~= "file" then refuse(400, "target is not a regular file") end
  util.write_file(full, out)
  return { ok = true, path = util.utf8(clean_rel), size = #out }
end

return M
