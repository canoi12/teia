-- File reading under teia's access rules. Returns data; formatting is up to the caller.
local core = require("teia.core")
local future = require("teia.future")
local policy = require("teia.policy")
local util = require("teia.util")

local M = {}
local MAX_FILE, MAX_VISIT = 2 * 1024 * 1024, 50000
local SKIP = {}
for _, d in ipairs({ ".git", ".hg", ".svn", "node_modules", "target", "build", "dist", "__pycache__", ".venv", "venv", ".cache" }) do SKIP[d] = true end

local function norm(p)
  return util.is_windows and p:gsub("\\", "/") or p
end

-- What is read goes to the provider; anything that looks secret needs approval first.
local function secret(path)
  path = norm(path)
  if util.is_windows then path = path:lower() end
  local name = path:match("[^/]*$"):lower()
  if name:match("^%.env") and not name:match("example$") and not name:match("sample$") then return true end
  return name:match("%.pem$") or name:match("%.key$") or name:match("^id_%w+$") or name:match("credentials")
    or name:match("^secrets?%.") or name == ".netrc" or name == ".npmrc" or name == ".pgpass"
    or path:find("/.ssh/", 1, true) or path:find("/.gnupg/", 1, true) or path:find("/.aws/", 1, true)
end

M.secret = secret

local inside = util.inside

local function strip_trailing_slash(p)
  if p == "/" then return p end
  if util.is_windows and p:match("^[A-Za-z]:[/\\]$") then return p end
  return (p:gsub("[/\\]+$", ""))
end

local function split_parent_base(p)
  local dir, base = p:match("^(.*)[/\\]([^/\\]+)$")
  if not dir then return nil, p end
  if dir == "" then dir = "/" end
  return dir, base
end

local function is_secret_path(p)
  local clean = strip_trailing_slash(p)
  if secret(clean) then return true end
  local norm_p = util.is_windows and clean:gsub("\\", "/"):lower() or clean
  return (norm_p .. "/"):find("/.ssh/", 1, true) ~= nil
    or (norm_p .. "/"):find("/.gnupg/", 1, true) ~= nil
    or (norm_p .. "/"):find("/.aws/", 1, true) ~= nil
end

-- Checks that path stays inside cwd (even when parent directories do not exist yet)
-- without crossing symlinks out of cwd or touching secret files.
function M.in_project(path, cwd)
  if type(path) ~= "string" or path == "" or path:find("\0", 1, true) then return false end
  if type(cwd) ~= "string" or cwd == "" or cwd:find("\0", 1, true) then return false end
  if path:sub(1, 1) == "@" or path == "~" or path:sub(1, 2) == "~/" or path:sub(1, 2) == "~\\" then
    return false
  end
  local root = core.realpath(cwd)
  if not root then return false end

  local is_abs = path:sub(1, 1) == "/" or (util.is_windows and path:match("^[A-Za-z]:[/\\]"))
  local cand = strip_trailing_slash(is_abs and path or (root .. "/" .. path))

  local real = core.realpath(cand)
  if real then
    return inside(real, root) and not is_secret_path(real) and not is_secret_path(cand)
  end

  local slash_path = cand:gsub("\\", "/")
  local prefix, rest = "", slash_path
  if util.is_windows and slash_path:match("^[A-Za-z]:/") then
    prefix = slash_path:sub(1, 3)
    rest = slash_path:sub(4)
  elseif slash_path:sub(1, 1) == "/" then
    prefix = "/"
    rest = slash_path:sub(2)
  end
  local parts = {}
  for seg in rest:gmatch("[^/]+") do
    if seg == ".." then
      if #parts == 0 then return false end
      local cur = prefix .. table.concat(parts, "/")
      local pdir, pbase = split_parent_base(cur)
      if pdir and pbase and util.is_link(pdir, pbase) then return false end
      local cur_real = core.realpath(cur)
      if cur_real and not inside(cur_real, root) then return false end
      parts[#parts] = nil
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end
  local norm_cand = strip_trailing_slash(prefix .. table.concat(parts, "/"))

  local cur, tail = norm_cand, {}
  while cur and cur ~= "" do
    local pdir, pbase = split_parent_base(cur)
    if pdir and pbase and util.is_link(pdir, pbase) then return false end
    if core.stat(cur) then
      local real_anc = core.realpath(cur)
      if not real_anc or not inside(real_anc, root) then return false end
      local full_real = #tail > 0 and (strip_trailing_slash(real_anc) .. "/" .. table.concat(tail, "/")) or real_anc
      return not is_secret_path(full_real) and not is_secret_path(norm_cand)
    end
    if not pdir or cur == pdir then break end
    table.insert(tail, 1, pbase)
    cur = pdir
  end
  return false
end

-- A relative path is relative to the project. With several (a bot), it starts with the name of one;
-- "@me/" is the directory of the bot.
function M.absolute(path, ctx)
  path = path or "."
  if path:find("%z") then error("invalid path", 0) end
  if path:sub(1, 2) == "~/" then path = (util.home() or "") .. path:sub(2) end
  if path:sub(1, 1) == "/" or path:match("^[A-Za-z]:[/\\]") then return path end
  if ctx.home and (path == "@me" or path:sub(1, 4) == "@me/") then return ctx.home .. path:sub(4) end
  if not ctx.roots then return ctx.cwd .. "/" .. path end
  local roots, names = ctx.roots(), {}
  if #roots == 0 then error("no project is connected to you; the user connects them on the canvas", 0) end
  local first, rest = path:gsub("^%./+", ""):match("^([^/]*)/?(.*)$")
  for i, r in ipairs(roots) do
    names[i] = r.name
    if first == r.name and (#roots > 1 or not core.stat(r.path .. "/" .. path)) then return r.path .. "/" .. rest end
  end
  if #roots == 1 then return roots[1].path .. "/" .. path end
  error("start the path with the name of a project: " .. table.concat(names, ", "), 0)
end

-- The directory of the bot itself, which it reads like a project ("@me/...").
function M.own(real, ctx)
  local home = ctx.home and core.realpath(ctx.home)
  return home and inside(real, home)
end

local function allowed(real, ctx)
  if not ctx.roots then return inside(real, assert(core.realpath(ctx.cwd))) end
  if M.own(real, ctx) then return true end
  for _, r in ipairs(ctx.roots()) do
    local root = core.realpath(r.path)
    if root and inside(real, root) then return true end
  end
  -- What a bot reaches is what the user connected; there is no question to say yes to by accident.
  error(real .. " is not in a project connected to you", 0)
end

local function resolve_action(verb)
  if verb == "Edit" or verb == "Write" then return "write_project", false end
  if verb == "Run command in" then return "run_command", false end
  if type(verb) == "string" and verb:sub(1, 12) == "Delegate to " then return nil, false end
  return "read_project", true
end

-- Real path (links resolved), with approval when it leaves the project or looks secret.
function M.resolve(path, ctx, verb)
  local cap, ask_in_project = resolve_action(verb)
  if cap and not ask_in_project and policy.decide_for(ctx, cap, "ask") == "deny" then
    error(("policy denies %s: cannot %s %s"):format(cap, verb:lower(), tostring(path)), 0)
  end
  local real, err = core.realpath(M.absolute(path, ctx))
  if not real then error(err, 0) end
  real = norm(real)
  local why = not allowed(real, ctx) and "outside the project" or secret(real) and "looks like it holds secrets"
  if why then
    local decision = policy.decide_for(ctx, "read_outside", "ask")
    if decision == "deny" then
      error(("policy denies read_outside: cannot %s %s (%s)"):format((verb or "read"):lower(), real, why), 0)
    end
    if decision == "ask" and not ctx.approve(("%s %s (%s)?"):format(verb or "Read", real, why), "read") then
      error("the user did not authorize access to " .. real .. " (" .. why .. ")", 0)
    end
  elseif cap and ask_in_project then
    local decision = policy.decide_for(ctx, cap, "allow")
    if decision == "deny" then
      error(("policy denies %s: cannot %s %s"):format(cap, (verb or "read"):lower(), real), 0)
    end
    if decision == "ask" and not ctx.approve(("%s %s?"):format(verb or "Read", real), "read") then
      error("the user did not authorize access to " .. real, 0)
    end
  end
  return real
end

local function sorted(dir)
  local list, err = core.scandir(dir)
  if not list then return nil, err end
  table.sort(list, function(a, b) return a.name < b.name end)
  return list
end

-- Visits files depth-first. visit(path, relative) returns true to stop.
local function walk(root, ctx, visit)
  local n, stopped = 0, false
  local function go(dir, rel)
    for _, e in ipairs(sorted(dir) or {}) do
      if stopped then return end
      local p, r = dir .. "/" .. e.name, rel .. e.name
      if e.type == "dir" then
        if not SKIP[e.name] then go(p, r .. "/") end
      elseif e.type == "file" then
        n = n + 1
        if n % 200 == 0 then future.sleep(0) end -- yield to the event loop
        if ctx.turn.cancelled then error("cancelled", 0) end
        if n > MAX_VISIT or visit(p, r) then stopped = true end
      end
    end
  end
  go(root, "")
  return n > MAX_VISIT
end

local function slurp(path)
  local st, err = core.stat(path)
  if not st then return nil, err end
  if st.type ~= "file" then return nil, "not a regular file" end
  if st.size > MAX_FILE then return nil, ("file too large (%d bytes)"):format(st.size) end
  local f, e = io.open(path, "rb")
  if not f then return nil, e end
  local s = f:read("*a") or ""
  f:close()
  if s:sub(1, 8000):find("%z") then return nil, "binary file" end
  return s
end

function M.lines(s) return (s == "" or s:sub(-1) == "\n") and s:gmatch("([^\n]*)\n") or (s .. "\n"):gmatch("([^\n]*)\n") end

-- The functions below take paths already approved by M.resolve.
function M.read(path)
  local s, err = slurp(path)
  if not s then error(path .. ": " .. err, 0) end
  return s
end

function M.list(path)
  local list, err = sorted(path)
  if not list then error(err, 0) end
  return list
end

-- List of paths relative to root; second return value: true if it stopped at the limit.
function M.find(name, root, ctx, limit)
  local want, out = name:lower(), {}
  local partial = walk(root, ctx, function(_, rel)
    if rel:lower():find(want, 1, true) then out[#out + 1] = rel end
    return #out >= limit
  end)
  return out, partial or #out >= limit
end

-- o = { root, name?, ignore_case?, limit, max_bytes }
-- Returns { { file, line, text } }, hit_limit, secrets_skipped.
function M.search(query, o, ctx)
  if query == "" then error("query is empty", 0) end
  local function fold(s) return o.ignore_case and s:lower() or s end
  local q, name = fold(query), o.name and o.name:lower()
  local out, size, skipped = {}, 0, 0
  local function full() return #out >= o.limit or size > o.max_bytes end
  local function visit(path, rel)
    if name and not rel:lower():find(name, 1, true) then return end
    if secret(path) then skipped = skipped + 1; return end
    local s = slurp(path)
    if not s or not fold(s):find(q, 1, true) then return end
    local n = 0
    for l in M.lines(s) do
      n = n + 1
      if fold(l):find(q, 1, true) then
        local text = util.utf8((util.cut(l, 300)))
        out[#out + 1] = { file = rel, line = n, text = text }
        size = size + #rel + #text
        if full() then return true end
      end
    end
  end
  local partial
  if core.stat(o.root).type == "file" then
    local s = M.read(o.root) -- file requested by name: approval already happened
    local n = 0
    for l in M.lines(s) do
      n = n + 1
      if fold(l):find(q, 1, true) and not full() then
        out[#out + 1] = { file = o.root:match("[^/]*$"), line = n, text = util.utf8((util.cut(l, 300))) }
      end
    end
  else
    partial = walk(o.root, ctx, visit)
  end
  return out, partial or full(), skipped
end

return M
