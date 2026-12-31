-- File reading under teia's access rules. Returns data; formatting is up to the caller.
local core = require("teia.core")
local future = require("teia.future")
local policy = require("teia.policy")
local util = require("teia.util")

local M = {}
local MAX_FILE, MAX_VISIT = 2 * 1024 * 1024, 50000
local MAX_CONTEXT = 8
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

local suggest -- defined after walk

-- The user cites a file as "@path" and the model may repeat it so: without the "@" when only that exists.
local function without_at(path, ctx)
  if type(path) ~= "string" or path:sub(1, 1) ~= "@" or path:match("^@me%f[/%z]") or path:match("^@skills%f[/%z]") then return path end
  local ok, full = pcall(M.absolute, path, ctx)
  return ok and core.stat(full) and path or path:sub(2)
end

-- Real path (links resolved), with approval when it leaves the project or looks secret.
function M.resolve(path, ctx, verb)
  path = without_at(path, ctx)
  local cap, ask_in_project = resolve_action(verb)
  if cap and not ask_in_project and policy.decide_for(ctx, cap, "ask") == "deny" then
    error(("policy denies %s: cannot %s %s"):format(cap, verb:lower(), tostring(path)), 0)
  end
  local real, err = core.realpath(M.absolute(path, ctx))
  if not real then
    local ok, hint = pcall(suggest, path or ".", ctx, err)
    error(ok and hint and (err .. "\n" .. hint) or err, 0)
  end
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

-- Visits files depth-first. visit(path, relative) returns true to stop. visit_dir, if given, sees directories.
local function walk(root, ctx, visit, visit_dir)
  local n, stopped = 0, false
  local function go(dir, rel)
    for _, e in ipairs(sorted(dir) or {}) do
      if stopped then return end
      local p, r = dir .. "/" .. e.name, rel .. e.name
      if e.type == "dir" then
        if not SKIP[e.name] then
          if visit_dir then visit_dir(p, r) end
          go(p, r .. "/")
        end
      elseif e.type == "file" then
        n = n + 1
        if n % 200 == 0 then future.sleep(0) end -- yield to the event loop
        if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
        if n > MAX_VISIT or visit(p, r) then stopped = true end
      end
    end
  end
  go(root, "")
  return n > MAX_VISIT
end

local function stem(name) return name:match("^(.+)%.[^.]*$") or name end

-- What to try after a path that does not exist, or nil to keep the plain error. Only for paths inside
-- what the caller may already read without asking: a suggestion names files.
function suggest(path, ctx, err)
  if not (err:find("no such file", 1, true) or err:find("not a directory", 1, true)) then return end
  if policy.decide_for(ctx, "read_project", "allow") ~= "allow" then return end
  local roots = {}
  if ctx.roots then
    for _, r in ipairs(ctx.roots()) do roots[#roots + 1] = { path = r.path, name = r.name } end
    -- With one project its files need no prefix.
    if #roots == 1 then roots[1].name = nil end
    if ctx.home then roots[#roots + 1] = { path = ctx.home, name = "@me" } end
  else
    roots[1] = { path = ctx.cwd }
  end
  local abs = strip_trailing_slash(norm(M.absolute(path, ctx)))
  local parent, base = split_parent_base(abs)
  local inside_one = false
  for _, r in ipairs(roots) do inside_one = inside_one or M.in_project(abs, r.path) end
  if not inside_one then return end

  local lower = base:lower()
  local found = { {}, {}, {} } -- same name, same name in another case, similar name beside it
  local seen = {}
  local function add(rank, root, real, rel)
    local shown = root.name and (root.name .. "/" .. rel) or rel
    if seen[shown] or #found[rank] >= 3 or #shown > 160 or shown:find("%c") or is_secret_path(real) then return end
    seen[shown] = true
    found[rank][#found[rank] + 1] = shown
  end
  for _, r in ipairs(roots) do
    local root = core.realpath(r.path)
    if root then
      local function visit(real, rel)
        local name = rel:match("[^/]*$")
        if name == base then add(1, r, real, rel) elseif name:lower() == lower then add(2, r, real, rel) end
        return #found[1] >= 3
      end
      walk(root, ctx, visit, visit)
      local dir = parent and core.realpath(parent)
      if dir and inside(dir, root) and not is_secret_path(dir) then
        local rel = norm(dir):sub(#norm(root) + 2)
        if rel ~= "" then rel = rel .. "/" end
        for _, e in ipairs(sorted(dir) or {}) do
          local other = e.name:lower()
          if e.type ~= "link" and (stem(other) == stem(lower) or util.near(other, lower, #lower > 4 and 2 or 1)) then
            add(3, r, norm(dir) .. "/" .. e.name, rel .. e.name)
          end
        end
      end
    end
  end

  local out, size = {}, 0
  for _, list in ipairs(found) do
    for _, p in ipairs(list) do
      if #out < 3 and size + #p <= 480 then out[#out + 1], size = p, size + #p end
    end
  end
  if #out > 0 then return "did you mean: " .. table.concat(out, ", ") .. "?" end
  return "find it with find_files or list_dir"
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

-- s as numbered lines from line offset: at most limit lines (nil: no limit) and max bytes, each
-- line cut at width. Says where to go on.
function M.numbered(s, offset, limit, max, width)
  local first = math.max(1, offset or 1)
  limit = limit and math.max(1, limit) or math.huge
  local out, size, n, more = {}, 0, 0, nil
  for l in M.lines(s) do
    n = n + 1
    if n >= first and not more then
      local text, was_cut = util.cut(l, width)
      local row = n .. "\t" .. text .. (was_cut and " [line cut]" or "")
      -- The first line always goes, or the next call would ask for it forever.
      if n >= first + limit or #out > 0 and size + #row > max then
        more = n
      else
        out[#out + 1] = row
        size = size + #row + 1
      end
    end
  end
  if n == 0 then return "(empty file)" end
  if #out == 0 then return ("(the file has only %d lines)"):format(n) end
  if more then out[#out + 1] = ("[continues: use offset=%d; the file has %d lines]"):format(more, n) end
  return table.concat(out, "\n")
end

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

local function compile_glob(pat)
  local toks = {}
  local i, n = 1, #pat
  while i <= n do
    if pat:sub(i, i + 1) == "**" then
      while i <= n and pat:sub(i, i) == "*" do i = i + 1 end
      if i <= n and pat:sub(i, i) == "/" then
        toks[#toks + 1] = { kind = "dstar_slash" }
        i = i + 1
      else
        toks[#toks + 1] = { kind = "dstar" }
      end
    elseif pat:sub(i, i) == "*" then
      while i <= n and pat:sub(i, i) == "*" do i = i + 1 end
      toks[#toks + 1] = { kind = "star" }
    elseif pat:sub(i, i) == "?" then
      toks[#toks + 1] = { kind = "q" }
      i = i + 1
    else
      local j = i
      while j <= n do
        local c = pat:sub(j, j)
        if c == "*" or c == "?" then break end
        j = j + 1
      end
      toks[#toks + 1] = { kind = "lit", val = pat:sub(i, j - 1) }
      i = j
    end
  end
  return toks
end

local function match_glob(toks, str)
  local m, slen = #toks, #str
  local stride = slen + 2
  local memo = {}
  local function step(ti, si)
    local key = ti * stride + si
    if memo[key] then return false end
    if ti > m then
      if si > slen then return true end
      memo[key] = true
      return false
    end
    local t = toks[ti]
    local kind = t.kind
    if kind == "lit" then
      local v = t.val
      local vl = #v
      if si + vl - 1 <= slen and str:sub(si, si + vl - 1) == v then
        if step(ti + 1, si + vl) then return true end
      end
    elseif kind == "q" then
      if si <= slen and str:byte(si) ~= 47 then
        if step(ti + 1, si + 1) then return true end
      end
    elseif kind == "star" then
      if step(ti + 1, si) then return true end
      local k = si
      while k <= slen and str:byte(k) ~= 47 do
        k = k + 1
        if step(ti + 1, k) then return true end
      end
    elseif kind == "dstar" then
      for k = si, slen + 1 do
        if step(ti + 1, k) then return true end
      end
    elseif kind == "dstar_slash" then
      if step(ti + 1, si) then return true end
      local k = si
      while k <= slen do
        local slash = str:find("/", k, true)
        if not slash then break end
        if step(ti + 1, slash + 1) then return true end
        k = slash + 1
      end
    end
    memo[key] = true
    return false
  end
  return step(1, 1)
end

-- List of paths relative to root; second return value: true if it stopped at the limit.
function M.find(name, root, ctx, limit)
  local want = name:gsub("\\", "/"):lower()
  local out = {}
  local is_glob = want:find("[*?]") ~= nil
  local has_slash, matcher
  if is_glob then
    has_slash = want:find("/", 1, true) ~= nil
    if has_slash then want = want:gsub("^%./+", "") end
    matcher = compile_glob(want)
  end
  local partial = walk(root, ctx, function(_, rel)
    local rel_low = rel:lower()
    local hit
    if is_glob then
      local target = has_slash and rel_low or (rel_low:match("[^/]*$") or rel_low)
      hit = match_glob(matcher, target)
    else
      hit = rel_low:find(want, 1, true) ~= nil
    end
    if hit then out[#out + 1] = rel end
    return #out >= limit
  end)
  return out, partial or #out >= limit
end

-- What the page offers after "@". The walk is kept for a while, as it is asked for on every key.
local INDEX_MS, FORGET_MS = 10000, 300000
local indexes = {} -- root -> { list, at, busy }

local function index_of(root)
  local now = core.hrtime()
  for path, x in pairs(indexes) do
    if path ~= root and not x.busy and now - x.at > FORGET_MS then indexes[path] = nil end
  end
  local x = indexes[root]
  if not x then x = { at = 0 }; indexes[root] = x end
  if not x.busy and (not x.list or now - x.at > INDEX_MS) then
    x.busy = true
    future.go(function()
      local list = {}
      local function add(rel, dir)
        if not is_secret_path("/" .. rel) then list[#list + 1] = { path = rel .. (dir and "/" or ""), low = rel:lower(), dir = dir } end
      end
      walk(root, {}, function(_, rel) add(rel) end, function(_, rel) add(rel, true) end)
      return list
    end):on_done(function(f)
      x.busy, x.at, x.list = false, core.hrtime(), f.value[1] and f.value[2] or x.list or {}
    end)
  end
  return x.list
end

-- roots = { { path, prefix } }, prefix being what goes before the paths of that root. Does not wait: returns
-- { { path, dir } }, the best first, and true while a root is still being read for the first time.
-- Files that look secret are left out.
function M.mentions(query, roots, limit)
  local want, found, loading = query:lower(), {}, false
  for _, root in ipairs(roots) do
    local list = index_of(root.path)
    loading = loading or not list
    local before = root.prefix:lower()
    for _, e in ipairs(list or {}) do
      local low, rank = before .. e.low, nil
      if want == "" then rank = not e.low:find("/", 1, true) and 1 or nil
      else
        local at = low:find(want, 1, true)
        if at then
          local base = low:match("[^/]*$")
          local in_base = base:find(want, 1, true)
          rank = (at == 1 or in_base == 1) and 1 or in_base and 2 or 3
        end
      end
      if rank then found[#found + 1] = { path = root.prefix .. e.path, dir = e.dir, rank = rank } end
    end
  end
  table.sort(found, function(a, b)
    if a.rank ~= b.rank then return a.rank < b.rank end
    if want ~= "" and #a.path ~= #b.path then return #a.path < #b.path end
    return a.path < b.path
  end)
  local out = {}
  for i = 1, math.min(limit, #found) do out[i] = { path = found[i].path, dir = found[i].dir } end
  return out, loading
end

-- o = { root, name?, ignore_case?, regex?, limit, max_bytes, queries?, context?, count? }
-- Plain mode (default): returns { { file, line, text } }, hit_limit, secrets_skipped.
-- Context mode (context = 1..8): returns { { file, line, text, context? } }, hit_limit, secrets_skipped
-- (limit caps matching lines; max_bytes caps all emitted lines).
-- Count mode (count = true): returns { { file, count } }, hit_limit, secrets_skipped
-- (limit caps matching files).
function M.search(query, o, ctx)
  local is_regex = o.regex == true
  local icase = o.ignore_case == true
  local function fold(s) return icase and s:lower() or s end
  local terms, regexes = {}, {}
  local function compile_re(pat)
    local re, err = core.regex(pat, icase)
    if not re then error("invalid regex: " .. tostring(err), 0) end
    return re
  end
  if o.queries ~= nil then
    if type(o.queries) ~= "table" or #o.queries == 0 then error("queries is empty", 0) end
    for i = 1, #o.queries do
      local q = o.queries[i]
      if type(q) ~= "string" or q == "" then error("queries must contain non-empty strings", 0) end
      if is_regex then regexes[i] = compile_re(q) else terms[i] = fold(q) end
    end
  else
    if type(query) ~= "string" or query == "" then error("query is empty", 0) end
    if is_regex then regexes[1] = compile_re(query) else terms[1] = fold(query) end
  end

  local context = o.context or 0
  if type(context) ~= "number" or context ~= math.floor(context) or context < 0 or context > MAX_CONTEXT then
    error(("context must be an integer from 0 to %d"):format(MAX_CONTEXT), 0)
  end
  local count_mode = o.count == true
  if count_mode then context = 0 end

  local limit = o.limit or 200
  local max_bytes = o.max_bytes or math.huge
  local name = o.name and o.name:lower()
  local out, size, skipped, matches, scanned_bytes = {}, 0, 0, 0, 0
  local function full() return (count_mode and #out or matches) >= limit or size > max_bytes end
  local function matches_any_literal(fs)
    for i = 1, #terms do
      if fs:find(terms[i], 1, true) then return true end
    end
    return false
  end
  local function line_matches_literal(fs, pos, line_end)
    if pos > line_end then return false end
    for i = 1, #terms do
      local t = terms[i]
      local at = fs:find(t, pos, true)
      if at and at <= line_end - #t + 1 then return true end
    end
    return false
  end
  local function line_matches_regex(l)
    for i = 1, #regexes do
      if regexes[i]:match(l) then return true end
    end
    return false
  end

  local function scan(s, rel)
    if not s then return false end
    if is_regex then
      if count_mode then
        local n = 0
        for l in M.lines(s) do
          if line_matches_regex(l) then n = n + 1 end
        end
        if n > 0 then
          out[#out + 1] = { file = rel, count = n }
          size = size + #rel + #tostring(n) + 2
          if full() then return true end
        end
        return false
      end
      local n, after, last_emitted, ring = 0, 0, 0, {}
      for l in M.lines(s) do
        n = n + 1
        if line_matches_regex(l) then
          if matches >= limit then return true end
          if context > 0 then
            for i = 1, #ring do
              local item = ring[i]
              if item.line > last_emitted then
                out[#out + 1] = { file = rel, line = item.line, text = item.text, context = true }
                size = size + #rel + #item.text
                last_emitted = item.line
                if size > max_bytes then return true end
              end
            end
            ring = {}
          end
          local text = util.utf8((util.cut(l, 300)))
          out[#out + 1] = { file = rel, line = n, text = text }
          matches = matches + 1
          size = size + #rel + #text
          last_emitted = n
          after = context
          if size > max_bytes or (matches >= limit and after == 0) then return true end
        elseif after > 0 then
          local text = util.utf8((util.cut(l, 300)))
          out[#out + 1] = { file = rel, line = n, text = text, context = true }
          size = size + #rel + #text
          last_emitted = n
          after = after - 1
          if size > max_bytes or (matches >= limit and after == 0) then return true end
        elseif context > 0 then
          local text = util.utf8((util.cut(l, 300)))
          ring[#ring + 1] = { line = n, text = text }
          if #ring > context then table.remove(ring, 1) end
        end
      end
      return false
    end

    local fs = fold(s)
    if not matches_any_literal(fs) then return false end
    local len, pos = #s, 1
    if count_mode then
      local n = 0
      while pos <= len do
        local nl = fs:find("\n", pos, true)
        local line_end = nl and (nl - 1) or len
        if line_matches_literal(fs, pos, line_end) then n = n + 1 end
        pos = nl and (nl + 1) or (len + 1)
      end
      if n > 0 then
        out[#out + 1] = { file = rel, count = n }
        size = size + #rel + #tostring(n) + 2
        if full() then return true end
      end
      return false
    end

    local n, after, last_emitted, ring = 0, 0, 0, {}
    while pos <= len do
      local nl = fs:find("\n", pos, true)
      local line_end = nl and (nl - 1) or len
      local next_pos = nl and (nl + 1) or (len + 1)
      n = n + 1
      if line_matches_literal(fs, pos, line_end) then
        if matches >= limit then return true end
        if context > 0 then
          for i = 1, #ring do
            local item = ring[i]
            if item.line > last_emitted then
              out[#out + 1] = { file = rel, line = item.line, text = item.text, context = true }
              size = size + #rel + #item.text
              last_emitted = item.line
              if size > max_bytes then return true end
            end
          end
          ring = {}
        end
        local text = util.utf8((util.cut(s:sub(pos, line_end), 300)))
        out[#out + 1] = { file = rel, line = n, text = text }
        matches = matches + 1
        size = size + #rel + #text
        last_emitted = n
        after = context
        if size > max_bytes or (matches >= limit and after == 0) then return true end
      elseif after > 0 then
        local text = util.utf8((util.cut(s:sub(pos, line_end), 300)))
        out[#out + 1] = { file = rel, line = n, text = text, context = true }
        size = size + #rel + #text
        last_emitted = n
        after = after - 1
        if size > max_bytes or (matches >= limit and after == 0) then return true end
      elseif context > 0 then
        local text = util.utf8((util.cut(s:sub(pos, line_end), 300)))
        ring[#ring + 1] = { line = n, text = text }
        if #ring > context then table.remove(ring, 1) end
      end
      pos = next_pos
    end
    return false
  end

  local function visit(path, rel)
    if full() then return true end
    if name and not rel:lower():find(name, 1, true) then return end
    if secret(path) then skipped = skipped + 1; return end
    local s = slurp(path)
    if s then
      scanned_bytes = scanned_bytes + #s
      if scanned_bytes >= 2 * 1024 * 1024 then
        scanned_bytes = 0
        if coroutine.running() ~= nil then future.sleep(0) end
      end
    end
    return scan(s, rel)
  end

  local partial
  if core.stat(o.root).type == "file" then
    local s = M.read(o.root) -- file requested by name: approval already happened
    partial = scan(s, o.root:match("[^/]*$"))
  else
    partial = walk(o.root, ctx, visit)
  end
  return out, partial or full(), skipped
end

return M
