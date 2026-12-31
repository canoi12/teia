-- What the user may change of the page: <config dir>/runtime/teia/ui/ wins file by file over the tree
-- teia ships. This is a page concern, so it lives in the service layer: the web server and the editor
-- tools that change the page both read it from here. Lua modules under teia.* are not overridable; a
-- change to those needs the repository and `teia dev install`.
--
-- The tools that write here run with everything the page can do (the session token included), so every
-- path is validated as strictly as the server does: plain names, a text extension, no link anywhere in
-- the config chain, and the real path inside the user tree.
local config = require("teia.config")
local core = require("teia.core")
local exec = require("teia.exec")
local util = require("teia.util")

local M = {}

-- Serving page assets keeps its own large cap; a tool write is much smaller.
M.MAX_FILE = 8 * 1024 * 1024
M.MAX_WRITE = 256 * 1024
M.MAX_LIST = 500
-- The extensions a tool may write: the rest stay servable (they are files of the page like any other)
-- but never go through the tools.
M.TEXT = { html = true, js = true, css = true, json = true, svg = true }
M.TYPES = {
  html = "text/html; charset=utf-8", js = "text/javascript; charset=utf-8", css = "text/css; charset=utf-8",
  json = "application/json; charset=utf-8", png = "image/png", jpg = "image/jpeg", webp = "image/webp", svg = "image/svg+xml",
  woff2 = "font/woff2", woff = "font/woff", ttf = "font/ttf",
}

function M.root() return config.dir() .. "/runtime/teia/ui" end
function M.shipped() return core.runtime .. "/teia/ui" end

-- The trees read for the page, in the order they win. safe: only what teia ships.
function M.trees(safe)
  if safe then return { M.shipped() } end
  return { M.root(), M.shipped() }
end

-- Only plain names: no "..", no hidden files (".git" included), nothing a platform would read in
-- another way. The same rule the server applies when it serves a file.
function M.plain(path)
  if type(path) ~= "string" or path == "" or path:find("%z") then return false end
  for part in (path .. "/"):gmatch("([^/]*)/") do
    if not part:match("^[%w_][%w_%-%.]*$") then return false end
  end
  return true
end

function M.extension(path)
  return type(path) == "string" and (path:match("%.(%w+)$") or "") or ""
end

-- A link may not lead out of the tree: these files are served without a token.
function M.read_in(tree, path)
  local root, real = core.realpath(tree), core.realpath(tree .. "/" .. path)
  if not root or not real or not util.inside(real, root) then return nil end
  return util.read_file(real, M.MAX_FILE)
end

-- The content of a file of the provided tree, only when it is a regular file of a served type.
local function in_tree(tree, path)
  if not M.TYPES[M.extension(path)] then return nil end
  return M.read_in(tree, path)
end

-- The content of a file of the page and its Content-Type, or nil. The user tree wins file by file.
function M.read(path, safe)
  if not M.plain(path) or not M.TYPES[M.extension(path)] then return nil end
  for _, tree in ipairs(M.trees(safe)) do
    local body = M.read_in(tree, path)
    if body then return body, M.TYPES[M.extension(path)] end
  end
end

-- The user's own copy alone, or nil.
function M.user_content(path)
  if not M.plain(path) then return nil end
  return in_tree(M.root(), path)
end

local function present(tree, path)
  local root, real = core.realpath(tree), core.realpath(tree .. "/" .. path)
  if not root or not real or not util.inside(real, root) then return nil end
  local st = core.stat(real)
  if not st or st.type ~= "file" then return nil end
  return st
end

-- "user", "overridden", "shipped", or nil when the path is in neither tree. A shipped file with a
-- copy of the user says overridden; the size of what is served follows the same order.
function M.origin(path)
  if not M.plain(path) then return nil end
  local user, shipped = present(M.root(), path), present(M.shipped(), path)
  if user then return shipped and "overridden" or "user", user end
  if shipped then return "shipped", shipped end
  return nil
end

-- The three directories that lead to the user tree must not be links, or a write would land outside
-- the config directory. Like confine_tools_root in tools_user.lua.
local function chain_link()
  local conf = config.dir()
  return util.is_link(conf, "runtime") or util.is_link(conf .. "/runtime", "teia")
    or util.is_link(conf .. "/runtime/teia", "ui")
end

-- The real path of the user tree when it exists, checked to be exactly the config one.
local function root_real()
  if chain_link() then error("the interface directory is a link", 0) end
  local conf, real = config.dir(), core.realpath(M.root())
  if not real then return nil end
  local conf_real = core.realpath(conf)
  if not conf_real or not util.same_path(real, conf_real .. "/runtime/teia/ui") then
    error("interface path escapes its directory", 0)
  end
  local st = core.stat(real)
  if not st or st.type ~= "dir" then error("interface path is not a directory", 0) end
  return real
end

-- The user tree, created when missing.
local function ensure_root()
  local conf = config.dir()
  if not core.stat(conf) then assert(core.mkdir(conf)) end
  if chain_link() then error("the interface directory is a link", 0) end
  local root = M.root()
  if not core.stat(root) then assert(core.mkdir(root)) end
  return root_real() or error("cannot create the interface directory", 0)
end

local function split(path)
  local out = {}
  for part in (path .. "/"):gmatch("([^/]*)/") do
    if part ~= "" then out[#out + 1] = part end
  end
  return out
end

-- Walks the plain path under root, creating the directories that are missing. Refuses a link at any
-- level and a file where a directory is needed.
local function target(root, rel)
  local cur = root
  local parts = split(rel)
  for i, name in ipairs(parts) do
    local full, last = cur .. "/" .. name, i == #parts
    -- A link is refused whether or not it resolves: a dangling one would be replaced, not followed.
    if util.is_link(cur, name) then error("cannot write through a link: " .. name, 0) end
    local st = core.stat(full)
    if st then
      local real = core.realpath(full)
      if not real or not util.inside(real, root) then error("interface path escapes its directory", 0) end
      if last then
        if st.type ~= "file" then error(rel .. " is not a regular file", 0) end
      elseif st.type ~= "dir" then
        error(rel .. " is not a directory", 0)
      end
      cur = real
    elseif last then
      cur = full
    else
      assert(core.mkdir(full))
      cur = core.realpath(full) or full
    end
  end
  return cur
end

-- Validates a tool write before it is put to the user, so a write that cannot work is never asked.
-- Returns the extension. Raises with a message for the model.
function M.check_write(path, text)
  if type(text) ~= "string" then error("content must be a string", 0) end
  if not M.plain(path) then error("invalid page path: use plain names, without \"..\" or hidden parts", 0) end
  local ext = M.extension(path)
  if not M.TEXT[ext] then
    error(("only text files can be written (html, js, css, json, svg): %s"):format(path), 0)
  end
  if path == "sw.js" then
    error("sw.js is always served from the tree teia ships and cannot be overridden", 0)
  end
  if #text > M.MAX_WRITE then
    error(("a page file can have up to %d bytes (%d written)"):format(M.MAX_WRITE, #text), 0)
  end
  if ext == "json" then
    local value, err = core.json_decode(text)
    if value == nil then error(("invalid JSON in %s: %s"):format(path, util.oneline(tostring(err or "cannot parse"), 200)), 0) end
  end
  return ext
end

-- History, so a change can be compared or restored. Optional: works without git installed. Only the
-- file touched is staged and committed, so a repository the user already keeps there is not touched.
local function commit(path, message)
  local root = M.root()
  if not core.stat(root) or util.is_link(root, ".git") or not util.which("git") then return false end
  local function git(...)
    return exec({ "git", "-C", root, "-c", "user.name=teia", "-c", "user.email=teia@localhost",
      "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", ... }, {
      timeout = 20, env = { GIT_DIR = false, GIT_WORK_TREE = false, GIT_INDEX_FILE = false } })
  end
  if not core.stat(root .. "/.git") and not git("init", "-q").ok then return false end
  return git("add", "-A", "--", path).ok and git("commit", "-q", "-m", message, "--", path).ok
end

-- An in-memory counter, starting at 1 (0 is falsy in the page): it changes on every write and revert,
-- so the page can show that a reload would pick the change up. Never a database write per poll.
local rev = 1
function M.rev() return rev end

-- Writes a text file in the user tree. Validates again here: what the caller checked could have moved.
function M.write(path, text)
  M.check_write(path, text)
  text = util.utf8(text)
  local root = ensure_root()
  local full = target(root, path)
  util.write_file(full, text)
  rev = rev + 1
  local committed = commit(path, "Interface override: " .. path)
  return { path = path, bytes = #text, commit = committed }
end

-- Deletes the user's copy so the shipped one shows again, and prunes the empty directories it left.
function M.revert(path)
  if not M.plain(path) then error("invalid page path: use plain names, without \"..\" or hidden parts", 0) end
  if path == "sw.js" then error("sw.js is always served from the tree teia ships", 0) end
  local root = root_real()
  if not root then error("nothing to revert: " .. path, 0) end
  local full = root .. "/" .. path
  local st = core.stat(full)
  if not st then error("nothing to revert: " .. path, 0) end
  if st.type ~= "file" then error(path .. " is not a regular file", 0) end
  local cur = root
  for _, part in ipairs(split(path)) do
    if util.is_link(cur, part) then error("cannot revert through a link: " .. part, 0) end
    cur = cur .. "/" .. part
  end
  local real = core.realpath(full)
  if not real or not util.inside(real, root) then error("interface path escapes its directory", 0) end
  local ok, err = os.remove(real)
  if not ok then error(tostring(err or ("cannot remove " .. path)), 0) end
  -- realpath gives the platform separators, so split on both: a Windows path has no forward slash.
  local parent = real:match("^(.*)[/\\][^/\\]+$")
  while parent and not util.same_path(parent, root) and util.inside(parent, root) do
    local entries = core.scandir(parent)
    if entries and #entries > 0 then break end
    util.rmdir(parent)
    parent = parent:match("^(.*)[/\\][^/\\]+$")
  end
  rev = rev + 1
  local committed = commit(path, "Interface override reverted: " .. path)
  return { path = path, commit = committed }
end

-- The real path of a directory of the page, or nil when missing or reached through a link.
local function dir_real(tree, dir)
  local root = core.realpath(tree)
  if not root then return nil end
  local full = tree .. (dir ~= "" and ("/" .. dir) or "")
  local real = core.realpath(full)
  if not real or not util.inside(real, root) then return nil end
  local cur = tree
  for _, part in ipairs(split(dir)) do
    if util.is_link(cur, part) then return nil end
    cur = cur .. "/" .. part
  end
  local st = core.stat(real)
  if not st or st.type ~= "dir" then return nil end
  return real
end

-- Every file of the page under dir, with its state and the size of what is served. Both trees are
-- merged, so a file that exists only in the user tree is listed too. Dot entries and files the page
-- would not serve are skipped; the list is capped. Returns the array and whether it was truncated.
function M.list(dir)
  dir = dir or ""
  if dir ~= "" and not M.plain(dir) then error("invalid directory: use plain names, without hidden parts", 0) end
  local files = {}
  local function walk(tree, label)
    local base = dir_real(tree, dir)
    if not base then return end
    local function rec(full, rel)
      for _, e in ipairs(core.scandir(full) or {}) do
        if e.name:sub(1, 1) ~= "." then
          local r = rel == "" and e.name or (rel .. "/" .. e.name)
          local path = dir == "" and r or (dir .. "/" .. r)
          if e.type == "dir" then
            rec(full .. "/" .. e.name, r)
          elseif e.type == "file" and M.TYPES[M.extension(e.name)] then
            -- scandir gives names and types only; the size of what is served comes from stat.
            local st = core.stat(full .. "/" .. e.name)
            local f = files[path]
            if not f then f = {}; files[path] = f end
            f[label] = { name = e.name, size = st and st.size or 0 }
          end
        end
      end
    end
    rec(base, "")
  end
  walk(M.root(), "user")
  walk(M.shipped(), "shipped")
  local out = {}
  for path, f in pairs(files) do
    local state = f.user and (f.shipped and "overridden" or "user") or "shipped"
    out[#out + 1] = { path = path, state = state, size = (f.user or f.shipped).size }
  end
  table.sort(out, function(a, b) return a.path < b.path end)
  local truncated = #out > M.MAX_LIST
  while #out > M.MAX_LIST do out[#out] = nil end
  return out, truncated
end

return M
