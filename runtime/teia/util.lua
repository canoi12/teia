local bit = require("bit")
local core = require("teia.core")
local M = {}

local status_error_mt = {
  __tostring = function(self) return self.message end,
}

-- Structured error carrying an HTTP status while stringifying as a plain message.
function M.status_error(status, message)
  return setmetatable({ status = status, message = tostring(message) }, status_error_mt)
end

function M.raise(status, message)
  error(M.status_error(status, message), 0)
end

function M.is_status_error(err)
  return type(err) == "table" and type(err.status) == "number" and type(err.message) == "string"
end

M.is_windows = (os and os.getenv and os.getenv("OS") == "Windows_NT") or false
M.is_macos = (not M.is_windows) and core.stat ~= nil and (core.stat("/System/Library") ~= nil)

function M.home()
  if M.is_windows then
    local u = os.getenv("USERPROFILE")
    if u and u ~= "" then return u end
  end
  local h = os.getenv("HOME")
  if h and h ~= "" then return h end
  local u = os.getenv("USERPROFILE")
  if u and u ~= "" then return u end
  return nil
end

function M.tmpdir()
  local keys = M.is_windows and { "TEMP", "TMP", "TMPDIR" } or { "TMPDIR", "TEMP", "TMP" }
  for _, k in ipairs(keys) do
    local v = os.getenv(k)
    if v and v ~= "" then return v end
  end
  return "/tmp"
end

-- Replaces bytes that are not valid UTF-8; JSON does not accept them.
function M.utf8(s)
  if core.json_encode(s) then return s end
  local out, i, n = {}, 1, #s
  while i <= n do
    local b = s:byte(i)
    local len = b < 0x80 and 1 or b >= 0xC2 and b < 0xE0 and 2 or b >= 0xE0 and b < 0xF0 and 3 or b >= 0xF0 and b < 0xF5 and 4
    local c = len and s:sub(i, i + len - 1)
    if c and #c == len and core.json_encode(c) then
      out[#out + 1] = c
      i = i + len
    else
      out[#out + 1] = "\239\191\189"
      i = i + 1
    end
  end
  return table.concat(out)
end

-- Text from models and workers must not send escape sequences to the terminal.
function M.printable(s)
  return (tostring(s):gsub("[%z\1-\8\11-\31\127]", ""):gsub("\194[\128-\159]", ""))
end

-- Cuts to at most n bytes without splitting a character.
function M.cut(s, n)
  if #s <= n then return s, false end
  while n > 0 and s:byte(n + 1) >= 0x80 and s:byte(n + 1) < 0xC0 do n = n - 1 end
  return s:sub(1, n), true
end

-- What the user is asked to allow, cut to n bytes. A cut one says so at its start.
local CAPPED = "(showing only the first "
function M.cap_question(text, n)
  if #text <= n then return text end
  return ("%s%d of %d bytes)\n"):format(CAPPED, n, #text) .. M.cut(text, n)
end

function M.is_capped(text) return text:find(CAPPED, 1, true) ~= nil end

function M.oneline(s, n)
  local c, was_cut = M.cut(M.printable(s or ""):gsub("%s+", " "), n)
  return was_cut and c .. "..." or c
end

function M.fence_for(s)
  local max_run = 2
  for ticks in tostring(s or ""):gmatch("(`+)") do
    if #ticks > max_run then max_run = #ticks end
  end
  return string.rep("`", max_run + 1)
end

-- Last part of a path, whichever separator the platform uses.
function M.basename(path)
  return tostring(path or ""):match("([^/\\]+)$") or ""
end

-- path is root or inside it, with the separators and case the platform resolves.
function M.inside(path, root)
  if type(path) ~= "string" or type(root) ~= "string" then return false end
  if M.is_windows then path, root = path:gsub("\\", "/"):lower(), root:gsub("\\", "/"):lower() end
  if path == root or root == "/" then return true end
  if M.is_windows then
    if root:match("^[a-z]:/$") then return path:sub(1, #root) == root end
    return path:sub(1, #root + 1) == root .. "/"
  end
  return path:sub(1, #root + 1) == root .. "/"
end

-- Paths are compared as the platform resolves them: realpath() uses \ and ignores case on Windows.
function M.same_path(a, b)
  if type(a) ~= "string" or type(b) ~= "string" then return false end
  if M.is_windows then return a:gsub("/", "\\"):lower() == b:gsub("/", "\\"):lower() end
  return a == b
end

function M.path_key(p)
  if type(p) ~= "string" then return p end
  return M.is_windows and p:gsub("/", "\\"):lower() or p
end

function M.is_link(dir, name)
  for _, e in ipairs(core.scandir(dir) or {}) do
    if e.name == name then return e.type == "link" end
  end
  return false
end

function M.decode_json_object(raw)
  if type(raw) == "table" then return raw end
  if type(raw) ~= "string" or raw == "" then return nil end
  local direct = core.json_decode(raw)
  if type(direct) == "table" then return direct end
  local pos = 1
  while true do
    local s = raw:find("{", pos, true)
    if not s then break end
    local e = #raw
    while e > s do
      local close = raw:sub(1, e):find("}[^}]*$")
      if not close or close < s then break end
      local ok, decoded = pcall(core.json_decode, raw:sub(s, close))
      if ok and type(decoded) == "table" then return decoded end
      e = close - 1
    end
    pos = s + 1
  end
  return nil
end

function M.truncate_summary(s, max_len)
  if type(s) ~= "string" then return nil end
  local trimmed = s:match("^%s*(.-)%s*$")
  if not trimmed or trimmed == "" then return nil end
  local cut_s, was_cut = M.cut(M.utf8(trimmed), max_len or 500)
  return was_cut and (cut_s .. "...") or cut_s
end

local function split_parent_base(path)
  local dir, base = path:match("^(.*)[/\\]([^/\\]+)$")
  if not dir then return nil, path end
  if dir == "" then dir = "/" end
  return dir, base
end

local function has_link_under(path, root_real)
  local cur = path
  while cur do
    local cur_real = core.realpath(cur)
    if cur_real and M.same_path(cur_real, root_real) then return false end
    local dir, base = split_parent_base(cur)
    if not dir or dir == cur then break end
    if M.is_link(dir, base) then return true end
    cur = dir
  end
  return false
end

-- Resolves "." and ".." without touching the filesystem: a path outside the root is refused
-- before any stat, so a path a model made up is never looked at.
local function lexical_path(path)
  local prefix, rest
  if path:match("^[A-Za-z]:[/\\]") then
    prefix, rest = path:sub(1, 2):gsub("\\", "/") .. "/", path:sub(4)
  elseif path:sub(1, 1) == "/" then
    prefix, rest = "/", path:sub(2)
  else
    return nil
  end
  local parts = {}
  for part in rest:gmatch("[^/\\]+") do
    if part == ".." then
      if #parts == 0 then return nil end
      table.remove(parts)
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return prefix .. table.concat(parts, "/")
end

-- Confines a log path inside allowed_root and rejects symlinks, traversal, or wrong filenames.
function M.safe_subagent_path(log_path, allowed_root, pattern)
  if type(log_path) ~= "string" or log_path == "" or type(allowed_root) ~= "string" or allowed_root == "" then
    return nil, false
  end
  if log_path:find("\0", 1, true) then return nil, false end
  if log_path:sub(1, 1) ~= "/" and not log_path:match("^[A-Za-z]:[/\\]") then return nil, false end
  if pattern and not log_path:match(pattern) then return nil, false end
  if ("/" .. log_path .. "/"):find("[/\\]%.%.[/\\]") then return nil, false end
  local root_real = core.realpath(allowed_root)
  if not root_real then return nil, false end
  local norm = lexical_path(log_path)
  local norm_root = allowed_root:gsub("[/\\]+$", "")
  if not norm or not (M.inside(norm, norm_root) or M.inside(norm, root_real)) then return nil, false end
  local st = core.stat(log_path)
  if st then
    if st.type ~= "file" then return nil, false end
    local dir, base = split_parent_base(log_path)
    if not dir or M.is_link(dir, base) then return nil, false end
    local real_path = core.realpath(log_path)
    if not real_path or not M.inside(real_path, root_real) then return nil, false end
    if has_link_under(dir, root_real) then return nil, false end
    return real_path, true, st.size, st.mtime
  end
  local anc = split_parent_base(log_path)
  while anc do
    local ast = core.stat(anc)
    if ast then
      if ast.type ~= "dir" then return nil, false end
      local real_anc = core.realpath(anc)
      if not real_anc or not M.inside(real_anc, root_real) then return nil, false end
      if has_link_under(anc, root_real) then return nil, false end
      return nil, true
    end
    local parent = split_parent_base(anc)
    if not parent or parent == anc then break end
    anc = parent
  end
  return nil, false
end

function M.read_tail(path, size, max_bytes)
  if size <= max_bytes then
    return M.read_file(path, max_bytes)
  end
  local f = io.open(path, "rb")
  if not f then return nil end
  f:seek("set", size - max_bytes)
  local s = f:read("*a")
  f:close()
  if not s then return nil end
  local nl = s:find("\n", 1, true)
  return nl and s:sub(nl + 1) or s
end

-- Joins chunks and delivers complete lines.
function M.line_splitter(fn)
  local parts = {}
  return function(chunk)
    local from = 1
    while true do
      local nl = chunk:find("\n", from, true)
      if not nl then break end
      parts[#parts + 1] = chunk:sub(from, nl - 1)
      fn((table.concat(parts):gsub("\r$", "")))
      parts, from = {}, nl + 1
    end
    if from <= #chunk then parts[#parts + 1] = chunk:sub(from) end
  end, function()
    if parts[1] then fn(table.concat(parts)); parts = {} end
  end
end

function M.which(bin)
  if M.is_windows then
    local has_ext = bin:match("%.[^/\\]+$") ~= nil
    local exts = { "" }
    if not has_ext then
      local pathext = os.getenv("PATHEXT")
      if pathext and pathext ~= "" then
        for ext in pathext:gmatch("[^;]+") do exts[#exts + 1] = ext:lower() end
      else
        exts = { "", ".exe", ".cmd", ".bat" }
      end
    end
    for dir in (os.getenv("PATH") or ""):gmatch("[^;]+") do
      dir = dir:gsub("[/\\]+$", "")
      for _, ext in ipairs(exts) do
        local p = dir .. "/" .. bin .. ext
        local st = core.stat(p)
        -- cmd.exe fails when its own path has /: hand out a Windows path.
        if st and st.type == "file" then return (p:gsub("/", "\\")) end
      end
    end
    return nil
  end
  for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
    local st = core.stat(dir .. "/" .. bin)
    if st and st.type == "file" then return dir .. "/" .. bin end
  end
end

local function unwrap_node_cmd(cmd_path)
  local s = M.read_file(cmd_path, 4096)
  if not s or not s:lower():find("node", 1, true) then return nil end
  local lower = s:lower()
  local rel
  for _, pat in ipairs({
    '"%%_prog%%"%s+"%%~?dp0%%?[/\\]()([^"\r\n]+%.[cm]?js)()"%s+%%%*',
    '[%s&|@]node%s+"%%~?dp0%%?[/\\]()([^"\r\n]+%.[cm]?js)()"%s+%%%*',
    '^node%s+"%%~?dp0%%?[/\\]()([^"\r\n]+%.[cm]?js)()"%s+%%%*',
    '[%s&|@]node%.exe%s+"%%~?dp0%%?[/\\]()([^"\r\n]+%.[cm]?js)()"%s+%%%*',
    '^node%.exe%s+"%%~?dp0%%?[/\\]()([^"\r\n]+%.[cm]?js)()"%s+%%%*',
    '"[^"\r\n]*[/\\]node%.exe"%s+"%%~?dp0%%?[/\\]()([^"\r\n]+%.[cm]?js)()"%s+%%%*',
  }) do
    local _, e, p1, _, p2 = lower:find(pat)
    if p1 and p2 then
      local after = lower:sub(e + 1, e + 1)
      if after == "" or after == " " or after == "\t" or after == "\r" or after == "\n" then
        rel = s:sub(p1, p2 - 1)
        break
      end
    end
  end
  if not rel then return nil end
  local dir = (cmd_path:match("^(.*)[/\\][^/\\]+$") or "."):gsub("[/\\]+$", "")
  local script = (dir .. "\\" .. rel):gsub("/", "\\")
  local st = core.stat(script)
  if not st or st.type ~= "file" then return nil end
  local node_bin = (dir .. "\\node.exe"):gsub("/", "\\")
  local nst = core.stat(node_bin)
  if not nst or nst.type ~= "file" then node_bin = M.which("node") end
  if not node_bin then return nil end
  return node_bin, script
end

-- On Windows, uv_spawn does not search PATHEXT or run .cmd/.bat directly.
function M.resolve_argv(argv)
  if not M.is_windows or type(argv) ~= "table" or type(argv[1]) ~= "string" or argv[1] == "" then
    return argv
  end
  local bin = argv[1]
  local resolved = (not bin:find("[/\\]")) and M.which(bin) or bin
  if resolved:lower():match("%.cmd$") or resolved:lower():match("%.bat$") then
    local node_bin, script = unwrap_node_cmd(resolved)
    local out = node_bin and { node_bin, script } or { "cmd.exe", "/C", (resolved:gsub("/", "\\")) }
    for i = 2, #argv do out[#out + 1] = argv[i] end
    return out
  end
  if resolved ~= bin then
    local out = { (resolved:gsub("/", "\\")) }
    for i = 2, #argv do out[#out + 1] = argv[i] end
    return out
  end
  return argv
end

function M.random_hex(n)
  local bytes = assert(core.random(n or 16))
  return (bytes:gsub(".", function(c) return ("%02x"):format(c:byte()) end))
end

-- Whole content of a small regular file, or nil.
function M.read_file(path, max)
  local st = core.stat(path)
  if not st or st.type ~= "file" or st.size > max then return nil end
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- Files of the runtime tree that the source tree keeps elsewhere: where the build puts each one
-- comes first, then where TEIA_RUNTIME=$PWD/runtime finds it.
local RUNTIME_FILES = {
  ["extensions.md"] = { "teia/extensions.md", "../docs/EXTENSIONS.md" },
  ["preact.js"] = { "teia/ui/vendor/preact.js", "../third_party/htm/standalone.module.js" },
}

function M.runtime_file(name)
  local tried = {}
  for _, rel in ipairs(RUNTIME_FILES[name] or error("unknown runtime file: " .. tostring(name))) do
    local path = core.runtime .. "/" .. rel
    local s = M.read_file(path, 1024 * 1024)
    if s then return s end
    tried[#tried + 1] = path
  end
  error(("cannot read %s, tried %s"):format(name, table.concat(tried, " and ")), 0)
end

-- Atomic for readers and keeps the mode; raises on failure.
function M.write_file(path, s)
  assert(core.replace_file(path, s))
end

-- Removes an empty directory; os.remove cannot do it on Windows.
function M.rmdir(path)
  return core.rmdir(path) and true or false
end

function M.fmt_tokens(n)
  n = tonumber(n) or 0
  if n >= 1e6 then return ("%.1fM"):format(n / 1e6) end
  if n >= 1e4 then return ("%.0fk"):format(n / 1e3) end
  if n >= 1e3 then return ("%.1fk"):format(n / 1e3) end
  return ("%d"):format(math.floor(n + 0.5))
end

-- What the agent told, or "~" and what teia worked out, or "-".
function M.fmt_cost(told, estimated)
  local v = told or estimated
  return v and ("%s$%.4f"):format(told and "" or "~", v) or "-"
end

-- Performs an HTTP GET inside a teia task; supports opts.turn cancellation.
function M.http_get(url, headers, opts)
  if opts and opts.turn and opts.turn.cancelled then return nil, nil, "cancelled" end
  local future = require("teia.future")
  local done, out = future.new(), {}
  local req = core.http({
    url = url, method = "GET", headers = headers,
    idle_s = (opts and opts.idle_s) or 10,
    on_data = function(s) out[#out + 1] = s end,
    on_done = function(status, err) done:resolve({ status = status, err = err }) end,
  })
  local off = opts and opts.turn and opts.turn:on_cancel(function() req:cancel(); done:resolve({ cancelled = true }) end)
  done:wait_done()
  if off then off() end
  if done.value.cancelled then return nil, nil, "cancelled" end
  if done.value.err then return nil, nil, done.value.err end
  return done.value.status, table.concat(out)
end

-- Whether a and b differ by at most max edits.
function M.near(a, b, max)
  if math.abs(#a - #b) > max or #a > 100 then return false end
  local prev = {}
  for j = 0, #b do prev[j] = j end
  for i = 1, #a do
    local cur = { [0] = i }
    for j = 1, #b do
      cur[j] = math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a:byte(i) == b:byte(j) and 0 or 1))
    end
    prev = cur
  end
  return prev[#b] <= max
end

local B64 = {}
do
  local alpha = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  for i = 1, #alpha do B64[alpha:byte(i)] = i - 1 end
  B64[string.byte("=")] = 64
end

function M.base64_decode(str)
  if type(str) ~= "string" then error("invalid base64: expected string", 0) end
  local n = #str
  if n == 0 then return "" end
  if n % 4 ~= 0 then error("invalid base64: bad length", 0) end
  local out, k = {}, 0
  for i = 1, n, 4 do
    local a, b, c, d = str:byte(i, i + 3)
    local va, vb, vc, vd = B64[a], B64[b], B64[c], B64[d]
    if not va or not vb or not vc or not vd or va == 64 or vb == 64 then
      error("invalid base64: bad character", 0)
    end
    if vc == 64 then
      if vd ~= 64 or i + 3 ~= n then error("invalid base64: bad padding", 0) end
      k = k + 1
      out[k] = string.char(bit.bor(bit.lshift(va, 2), bit.rshift(vb, 4)))
    elseif vd == 64 then
      if i + 3 ~= n then error("invalid base64: bad padding", 0) end
      k = k + 1
      out[k] = string.char(
        bit.bor(bit.lshift(va, 2), bit.rshift(vb, 4)),
        bit.band(bit.bor(bit.lshift(vb, 4), bit.rshift(vc, 2)), 0xff)
      )
    else
      k = k + 1
      out[k] = string.char(
        bit.bor(bit.lshift(va, 2), bit.rshift(vb, 4)),
        bit.band(bit.bor(bit.lshift(vb, 4), bit.rshift(vc, 2)), 0xff),
        bit.band(bit.bor(bit.lshift(vc, 6), vd), 0xff)
      )
    end
  end
  return table.concat(out)
end

return M
